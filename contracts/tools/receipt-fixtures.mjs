// Real mainnet receipt proofs for test/ReceiptProof.t.sol. Three blocks, so every shape of a receipts-trie proof is
// covered: one of more than 256 transactions (three-byte keys from index 256, and the even extension nodes they bring);
// one of 129-144 (an odd extension); and a small one (fewer than 128: leaves with odd paths). From each, receipts at the edges of the key
// sizes and one of each transaction type, each with its proof, its encoded value, one of its logs, the block's header
// and hash, and the shapes its proof walks. Read-only; writes fixtures/receipt_proofs.json.
//   node tools/receipt-fixtures.mjs [rpc]
import { writeFileSync } from 'node:fs';
import { encodeHeader, receiptsTrie, encodeReceipt } from '../../mint/receipt-proof.js';
import { bytesToHex, hexToBytes } from '../../mint/tacit-lite.js';

const RPC = process.argv[2] || 'https://ethereum-rpc.publicnode.com';
const call = async (method, params) => {
  const r = await fetch(RPC, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }) }).then((x) => x.json());
  if (r.error) throw new Error(r.error.message);
  return r.result;
};
const hex = (b) => '0x' + bytesToHex(b);
const txCount = async (n) => Number(await call('eth_getBlockTransactionCountByNumber', ['0x' + n.toString(16)]));

// Minimal RLP walk, to say what each proof node is: a branch, an extension (even/odd path) or a leaf (even/odd path).
function item(b, at) {
  const p = b[at];
  if (p < 0x80) return { list: false, start: at, len: 1 };
  if (p < 0xb8) return { list: false, start: at + 1, len: p - 0x80 };
  if (p < 0xc0) { const ll = p - 0xb7; let len = 0; for (let i = 0; i < ll; i++) len = len * 256 + b[at + 1 + i]; return { list: false, start: at + 1 + ll, len }; }
  if (p < 0xf8) return { list: true, start: at + 1, len: p - 0xc0 };
  const ll = p - 0xf7; let len = 0; for (let i = 0; i < ll; i++) len = len * 256 + b[at + 1 + i];
  return { list: true, start: at + 1 + ll, len };
}
function shape(nodeHex) {
  const b = hexToBytes(nodeHex.slice(2)), top = item(b, 0), kids = [];
  for (let p = top.start; p < top.start + top.len;) { const it = item(b, p); kids.push(it); p = it.start + it.len; }
  if (kids.length === 17) return 'branch';
  const flag = b[kids[0].start] >> 4;
  return ['extension-even', 'extension-odd', 'leaf-even', 'leaf-odd'][flag];
}

const head = Number(await call('eth_blockNumber', []));
let big = null, small = null, odd = null; // odd: 129-144 transactions, whose keys 0x8180-0x818f share one nibble (an odd extension)
for (let n = head - 20; n > head - 3000 && (!big || !small || !odd); n--) {
  const c = await txCount(n);
  if (!big && c >= 257) big = n;
  else if (!small && c >= 2 && c <= 40) small = n;
  else if (!odd && c >= 129 && c <= 144) odd = n;
}
if (!big || !small || !odd) throw new Error(`missing a block shape in the last 3000: big ${big}, small ${small}, odd ${odd}`);
const cases = [];
for (const [n, picks] of [[big, (len) => [0, 1, 127, 128, 255, 256, len - 1]], [odd, (len) => [0, 127, 128, len - 1]], [small, (len) => [0, 1, Math.floor(len / 2), len - 1]]]) {
  const tag = '0x' + n.toString(16);
  const [block, receipts] = await Promise.all([call('eth_getBlockByNumber', [tag, false]), call('eth_getBlockReceipts', [tag])]);
  receipts.sort((a, b) => Number(a.transactionIndex) - Number(b.transactionIndex));
  const header = hex(encodeHeader(block));
  const trie = receiptsTrie(receipts);
  if (trie.root !== block.receiptsRoot.toLowerCase()) throw new Error(`block ${n}: root mismatch`);
  const want = new Set(picks ? picks(receipts.length) : [0, 1, Math.floor(receipts.length / 2), receipts.length - 1]);
  for (const t of [0, 2, 3, 4]) { const i = receipts.findIndex((r) => Number(r.type) === t && r.logs.length); if (i >= 0) want.add(i); }
  for (const i of [...want].filter((i) => i >= 0 && i < receipts.length).sort((a, b) => a - b)) {
    const r = receipts[i];
    const { key, proof } = trie.proof(i);
    const log = r.logs[0] || null;
    cases.push({
      blockNumber: n, blockHash: block.hash, header, root: block.receiptsRoot, index: i, type: Number(r.type), status: Number(r.status),
      key, keyBytes: (key.length - 2) / 2, shapes: proof.map(shape), proof, receipt: hex(encodeReceipt(r)),
      hasLog: !!log, emitter: log ? log.address : '0x0000000000000000000000000000000000000000', topics: log ? log.topics : [],
    });
  }
}
writeFileSync(new URL('../fixtures/receipt_proofs.json', import.meta.url), JSON.stringify({ rpc: RPC.replace(/\/\/.*@/, '//'), cases }, null, 1));
const seen = new Set(cases.flatMap((c) => c.shapes));
console.log(`${cases.length} cases from blocks ${big} (257+ transactions), ${odd} (129-144) and ${small} (2-40); types ${[...new Set(cases.map((c) => c.type))].join(',')}; key bytes ${[...new Set(cases.map((c) => c.keyBytes))].join(',')}; shapes ${[...seen].join(', ')}`);
