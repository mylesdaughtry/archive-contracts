// Samples the live Tacit TAC/cETH 0.30% pool's fee index (sqrt(rA*rB)/shares, the same number ArchiveEdition reads)
// once a day from the pool's creation to now. Read-only eth_calls against a public archive RPC.
//   node feeindex-history.mjs <outCsv>        (RPC=<archive RPC>, default https://eth.drpc.org)
import { writeFileSync } from 'node:fs';

const RPC = process.env.RPC || 'https://eth.drpc.org';
const POOL = '0x000000000Ed1eabD231Be41d93b719056F7febFC';
const PID = '248497bf6f943cd2b39a04bf5841056c58dfd7ef196188cb4f0ac1fd11dc7c00';

const out = process.argv[2] || 'feeindex.csv';

let id = 0;
async function rpc(method, params, tries = 6) {
  for (let t = 0; t < tries; t++) {
    try {
      const r = await fetch(RPC, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ jsonrpc: '2.0', id: ++id, method, params }) });
      const j = await r.json();
      if (j.error) throw new Error(JSON.stringify(j.error));
      return j.result;
    } catch (e) {
      if (t === tries - 1) throw e;
      await new Promise((s) => setTimeout(s, 800 * (t + 1)));
    }
  }
}

const isqrt = (n) => { if (n < 2n) return n; let x = BigInt(Math.floor(Math.sqrt(Number(n)))); while (x * x > n) x--; while ((x + 1n) * (x + 1n) <= n) x++; return x; };

let selector;
async function pools(block) {
  const data = selector + PID;
  const res = await rpc('eth_call', [{ to: POOL, data }, '0x' + block.toString(16)]);
  if (!res || res.length < 2 + 64 * 7) return { init: false, rA: 0n, rB: 0n, fee: 0n, s: 0n }; // contract not deployed yet
  const w = (i) => BigInt('0x' + res.slice(2 + 64 * i, 2 + 64 * (i + 1)));
  return { init: w(0) === 1n, rA: w(3), rB: w(4), fee: w(5), s: w(6) };
}
async function blockTime(b) { return Number(BigInt((await rpc('eth_getBlockByNumber', ['0x' + b.toString(16), false])).timestamp)); }

// SEL = the 4-byte selector of pools(bytes32): `cast sig 'pools(bytes32)'` = 0xb5217bb4.
selector = process.env.SEL || '0xb5217bb4';
if (!selector) throw new Error('set SEL');

const head = Number(BigInt(await rpc('eth_blockNumber', [])));
// Find the first block where the pool is initialised (binary search over the last ~2 years).
let lo = head - 5_300_000, hi = head;
if ((await pools(lo)).init) throw new Error('pool older than search window');
while (hi - lo > 1) { const mid = Math.floor((lo + hi) / 2); if ((await pools(mid)).init) hi = mid; else lo = mid; }
const created = hi;
console.error('pool created at block', created);

const rows = ['block,timestamp,reserveETH,reserveTAC,totalShares,feeIndex1e18'];
const DAY = 7200;
const blocks = [];
for (let b = created; b < head; b += DAY) blocks.push(b);
blocks.push(head);
for (const b of blocks) {
  const p = await pools(b);
  if (!p.init || p.s === 0n) continue;
  const idx = isqrt(p.rA * p.rB) * 10n ** 18n / p.s;
  const ts = await blockTime(b);
  rows.push([b, ts, p.rA, p.rB, p.s, idx].join(','));
  if (rows.length % 20 === 0) console.error(rows.length - 1, 'samples');
}
writeFileSync(out, rows.join('\n') + '\n');
console.error('wrote', out, rows.length - 1, 'samples');
