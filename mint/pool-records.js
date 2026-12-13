// What the mint page reads from the chain about notes, positions and the board, straight from the chain (no indexer):
// whether a note is spent, the leaves inserted over a block range, a membership witness rebuilt from a recent point and
// checked against the pool's own root, the block a piece was minted in, and the series board's posts. Used by app.js and
// by the dev/ smoke tests.
import { sel, word, b32, strip, topic } from './chain.js';
import { treeWitness, TREE_SLOTS, NULLIFIER_SLOT, LOCK_SPENT_SLOT, keccak_256, bytesToHex, hexToBytes } from './tacit-lite.js';

export const T_LEAVES = topic('LeavesInserted(uint256,bytes32[],bytes[])');
export const T_CDP = topic('CdpPositionInserted(bytes32)');
export const T_LOCKS = topic('LockLeavesInserted(uint256,bytes32[])');
export const T_POSTED = topic('Posted(uint32,uint8,address,bytes)');
/// ArchiveBoard's post kinds.
export const KIND = Object.freeze({ key: 1, ask: 2, reply: 3, bid: 4, withdraw: 5 });
export const norm = (x) => '0x' + strip(x).padStart(64, '0').toLowerCase();
const hexN = (n) => '0x' + Number(n).toString(16);

/// LeavesInserted's data: (bytes32[] leaves, bytes[] memos).
export function decodeInsert(data) {
  const d = strip(data), w = (i) => Number(BigInt('0x' + d.slice(i * 64, i * 64 + 64)));
  const lo = w(0) / 32, n = w(lo), leaves = [];
  for (let i = 0; i < n; i++) leaves.push('0x' + d.slice((lo + 1 + i) * 64, (lo + 2 + i) * 64));
  const mo = w(1) / 32, m = w(mo), memos = [];
  for (let i = 0; i < m; i++) { const at = mo + 1 + w(mo + 1 + i) / 32, len = w(at); memos.push('0x' + d.slice((at + 1) * 64, (at + 1) * 64 + len * 2)); }
  return { leaves, memos };
}

/// The spent-note nullifiers a settle's publicValues commit to (ConfidentialPool.PublicValues.nullifiers, field 4). Lets a
/// caller identify WHICH settle spent a given nullifier (tx-scoping), instead of trusting block-wide memos.
export function pvNullifiers(publicValues) {
  const h = strip(publicValues);
  const at = (i) => BigInt('0x' + h.slice(i * 64, i * 64 + 64));
  const has = (i) => (i + 1) * 64 <= h.length; // word i is fully present — guard EVERY at() so OOB returns [] not a throw
  if (!has(0) || at(0) !== 32n) return []; // not a PublicValues ABI encoding
  if (!has(4)) return [];
  const off = at(4); // version(1) chainBinding(2) spendRoot(3) nullifiers(4): the array's offset from the tuple start
  if (off % 32n) return [];
  const i = 1 + Number(off / 32n); // +1 for the leading tuple-offset word
  if (!has(i)) return [];
  const n = Number(at(i));
  if (n < 0 || n > 4096 || (i + 1 + n) * 64 > h.length) return [];
  return Array.from({ length: n }, (_, k) => '0x' + h.slice((i + 1 + k) * 64, (i + 2 + k) * 64));
}

/// LockLeavesInserted's data: (bytes32[] lockLeaves).
export function decodeLockInsert(data) {
  const d = strip(data), w = (i) => Number(BigInt('0x' + d.slice(i * 64, i * 64 + 64)));
  const lo = w(0) / 32, n = w(lo), leaves = [];
  for (let i = 0; i < n; i++) leaves.push('0x' + d.slice((lo + 1 + i) * 64, (lo + 2 + i) * 64));
  return { leaves };
}
/// ConfidentialPool.settle(bytes publicValues, bytes proof, bytes[] memos).
export function settleCalldata(pv, proof, memos) {
  const enc = (h) => { const x = strip(h); return word(x.length / 2) + x.padEnd(Math.ceil(x.length / 64) * 64, '0'); };
  const a = enc(pv), b = enc(proof), items = (memos || []).map(enc);
  let off = items.length * 32, heads = '';
  for (const it of items) { heads += word(off); off += it.length / 2; }
  const arr = word(items.length) + heads + items.join('');
  const o1 = 96, o2 = o1 + a.length / 2, o3 = o2 + b.length / 2;
  return '0x' + sel('settle(bytes,bytes,bytes[])') + word(o1) + word(o2) + word(o3) + a + b + arr;
}

/// ArchiveBoard.post(uint32 number, uint8 kind, bytes data), with `obj` as compact JSON.
export function postCalldata(number, kind, obj) {
  const bytes = new TextEncoder().encode(JSON.stringify(obj));
  const hexd = [...bytes].map((b) => b.toString(16).padStart(2, '0')).join('');
  return '0x' + sel('post(uint32,uint8,bytes)') + word(number) + word(kind) + word(96) + word(bytes.length) + hexd.padEnd(Math.ceil(hexd.length / 64) * 64, '0');
}
/// A Posted log's data (bytes) as the JSON object it carries, or null.
function postData(data) {
  try {
    const d = strip(data), len = Number(BigInt('0x' + d.slice(64, 128)));
    const bytes = Uint8Array.from(d.slice(128, 128 + len * 2).match(/../g) || [], (h) => parseInt(h, 16));
    const o = JSON.parse(new TextDecoder().decode(bytes));
    return o && typeof o === 'object' ? o : null;
  } catch { return null; }
}

// A block explorer's Etherscan-style log API, for long block ranges: free RPC plans refuse them (drpc's serves 100 blocks
// at a time; publicnode's, recent blocks only). Blockscout's is free, keyless and open to pages on any site. Empty = RPC only.
let LOGS_API = '', apiRestUntil = 0;
export function useLogsApi(url) { LOGS_API = url || ''; }
const logId = (l) => `${l.transactionHash}:${Number(BigInt(l.logIndex))}`;

/// Logs from the explorer's API, in RPC form. Up to 1000 per call: the next call starts again at the last block seen (its
/// logs dedupe). Throws on anything odd, and the caller reads the range from the RPC instead.
async function apiLogs(address, topics, from, to) {
  const out = new Map();
  for (let a = from, calls = 0; ; calls++) {
    if (calls >= 40) throw new Error('logs api: too many pages');
    const q = new URLSearchParams({ module: 'logs', action: 'getLogs', address, fromBlock: String(a), toBlock: String(to) });
    topics.forEach((t, i) => { if (t) q.set(`topic${i}`, t); if (t && i > 0 && topics[0]) q.set(`topic0_${i}_opr`, 'and'); });
    const r = await fetch(`${LOGS_API}?${q}`, { referrerPolicy: 'no-referrer' });
    // Too many requests from this visitor (its free allowance is about 10 per half hour): leave it alone for a while.
    if (r.status === 429) { apiRestUntil = Date.now() + 10 * 60e3; throw new Error('logs api: busy (429)'); }
    if (!r.ok) throw new Error(`logs api ${r.status}`);
    const j = await r.json();
    if (!Array.isArray(j?.result) || (j.status !== '1' && !/no logs found/i.test(j.message || ''))) throw new Error(`logs api: ${j?.message || 'no result'}`);
    for (const l of j.result) {
      if (String(l.address).toLowerCase() !== address.toLowerCase()) throw new Error('logs api: a log from another address');
      out.set(logId(l), { ...l, topics: (l.topics || []).filter((t) => t != null) });
    }
    if (j.result.length < 1000) break;
    const last = Number(BigInt(j.result[j.result.length - 1].blockNumber));
    if (last <= a) throw new Error('logs api: one block holds over 1000 logs');
    a = last;
  }
  return [...out.values()];
}

/// Logs from the RPC in spans it will serve: the first span found by trying (from `c.logSpan`, a hint the page sets for an
/// RPC whose limit it knows, and which a refusal lowers), the rest a few at a time, each retried once.
async function rpcLogs(c, address, topics, from, to) {
  const get = (a, b) => c.call('eth_getLogs', [{ address, topics, fromBlock: hexN(a), toBlock: hexN(b) }]);
  const retry = async (a, b) => { try { return await get(a, b); } catch { await new Promise((ok) => setTimeout(ok, 1200)); return get(a, b); } };
  const logs = [];
  let span = c.logSpan || 5000, a = from;
  while (a <= to) {
    const b = Math.min(to, a + span - 1);
    try { logs.push(...await get(a, b)); a = b + 1; break; }
    catch (e) { if (span > 50) { span = Math.max(50, Math.floor(span / 4)); c.logSpan = span; continue; } throw e; }
  }
  const spans = [];
  for (let x = a; x <= to; x += span) spans.push([x, Math.min(to, x + span - 1)]);
  for (let i = 0; i < spans.length; i += 6) for (const got of await Promise.all(spans.slice(i, i + 6).map(([x, y]) => retry(x, y)))) logs.push(...got);
  return logs;
}

/// Logs of `topics` at `address` in blocks [from, to], in order. A long range comes from the explorer's API, except its
/// last 64 blocks (an explorer can lag a little behind the chain), which, like any short range, come from the RPC.
const RECENT = 64;
export async function logsIn(c, address, topics, from, to) {
  if (to < from) return [];
  let logs = [], rpcFrom = from;
  if (LOGS_API && to - from > 2000 && Date.now() > apiRestUntil) {
    try { logs = await apiLogs(address, topics, from, to - RECENT); rpcFrom = to - RECENT + 1; }
    catch (e) { console.warn('logs api, reading from the RPC instead:', e.message); logs = []; }
  }
  const seen = new Set(logs.map(logId));
  for (const l of await rpcLogs(c, address, topics, rpcFrom, to)) if (!seen.has(logId(l))) logs.push(l);
  return logs.sort((x, y) => Number(BigInt(x.blockNumber) - BigInt(y.blockNumber)) || Number(BigInt(x.logIndex) - BigInt(y.logIndex)));
}

/// The board's posts in blocks [from, to], oldest first: { number, kind, by, data (the JSON, or null), block, id }.
/// Untrusted: every caller checks a post against the chain before using it.
export async function boardPosts(c, board, from, to) {
  const logs = await logsIn(c, board, [T_POSTED], from, to);
  return logs.map((l) => ({
    number: Number(BigInt(l.topics[1])), kind: Number(BigInt(l.topics[2])), by: '0x' + strip(l.topics[3]).slice(24).toLowerCase(),
    data: postData(l.data), block: Number(BigInt(l.blockNumber)), id: `${l.transactionHash}:${Number(BigInt(l.logIndex))}`,
  }));
}

/// `chain`: a makeChain() for current reads. History (old storage, old logs) is read from the chain each call is given,
/// so the page can point those at an archive RPC.
export function makePoolRecords({ pool, chain }) {
  const nullifierSlot = (nullifier) => '0x' + bytesToHex(keccak_256(hexToBytes(b32(nullifier) + word(NULLIFIER_SLOT))));
  /// Whether the pool has recorded `nullifier` as spent (ConfidentialPool.nullifierSpent, read by its storage slot).
  async function spent(nullifier) {
    return BigInt(await chain.call('eth_getStorageAt', [pool, nullifierSlot(nullifier), 'latest'])) !== 0n;
  }
  /// The block in [from, to] that spent `nullifier` (a binary search of its storage slot through history on `c`, about 20
  /// reads), or null if it wasn't spent by `to`. A sale's or a filled bid's new notes go into the pool in that block.
  async function spentAt(c, nullifier, from, to) {
    const slot = nullifierSlot(nullifier);
    const by = async (n) => BigInt(await c.call('eth_getStorageAt', [pool, slot, hexN(n)])) !== 0n;
    if (!(await by(to))) return null;
    let lo = from, hi = to;
    while (lo < hi) { const mid = Math.floor((lo + hi) / 2); if (await by(mid)) hi = mid; else lo = mid + 1; }
    return lo;
  }

  /// Whether the pool has recorded a lock's nullifier as spent (claimed or refunded: ConfidentialPool.lockSpent).
  async function lockSpent(nullifier) {
    const slot = '0x' + bytesToHex(keccak_256(hexToBytes(b32(nullifier) + word(LOCK_SPENT_SLOT))));
    return BigInt(await chain.call('eth_getStorageAt', [pool, slot, 'latest'])) !== 0n;
  }

  /// The pool's inserts into one tree (note, CDP or lock) in blocks [from, to], in order: [{ block, first, leaves, memos }].
  /// Read in spans an RPC will serve (smaller when it refuses one).
  async function inserts(c, kind, from, to) {
    const logs = await logsIn(c, pool, [kind === 'note' ? T_LEAVES : kind === 'lock' ? T_LOCKS : T_CDP], from, to);
    return logs.map((l) => ({ block: Number(BigInt(l.blockNumber)), tx: l.transactionHash,
      ...(kind === 'note' ? { first: BigInt(l.topics[1]), ...decodeInsert(l.data) } : kind === 'lock' ? { first: BigInt(l.topics[1]), ...decodeLockInsert(l.data), memos: [] } : { leaves: [l.topics[1]], memos: [] }) }));
  }

  /// A tree (note, CDP or lock) rebuilt from the end of block `from - 1` through block `to` (tacit-lite.js treeWitness), checked
  /// against the pool's own leaf count and root at `to`: { root, path(leaf) }, or { missing } listing targets that
  /// weren't inserted in that range.
  async function witnessFrom(c, kind, from, to, targets) {
    const s = TREE_SLOTS[kind];
    const at = (slot, b) => c.call('eth_getStorageAt', [pool, hexN(slot), hexN(b)]);
    const [count, ...edge] = await Promise.all([at(s.count, from - 1), ...[...Array(32).keys()].map((i) => at(s.edge + i, from - 1))]);
    const ins = await inserts(c, kind, from, to);
    if (kind === 'note' || kind === 'lock') {
      let next = BigInt(count);
      for (const x of ins) { if (x.first !== next) throw new Error('The pool\'s records came back with a gap, so nothing was sent. Try again in a minute.'); next += BigInt(x.leaves.length); }
    }
    const all = ins.flatMap((x) => x.leaves);
    const missing = targets.filter((t) => !all.some((l) => norm(l) === norm(t)));
    if (missing.length) return { missing };
    const w = treeWitness({ count: BigInt(count), edge, leaves: all, targets });
    const [cN, rootN] = await Promise.all([at(s.count, to), at(s.root, to)]);
    if (BigInt(cN) !== w.count || norm(rootN) !== w.root) throw new Error('The pool\'s records didn\'t add up, so nothing was sent. Try again in a minute.');
    return { root: w.root, path: (leaf) => w.paths[norm(leaf)] };
  }

  /// The block whose timestamp is `ts` (post-merge every block has its own second), by binary search.
  async function blockAt(c, ts) {
    const head = await c.call('eth_getBlockByNumber', ['latest', false]);
    let hi = Number(BigInt(head.number));
    const tsOf = async (n) => Number(BigInt((await c.call('eth_getBlockByNumber', [hexN(n), false])).timestamp));
    let lo = Math.max(0, hi - Math.ceil((Number(BigInt(head.timestamp)) - ts) / 12) - 2000);
    while (lo < hi) { const mid = Math.floor((lo + hi) / 2); if ((await tsOf(mid)) < ts) lo = mid + 1; else hi = mid; }
    return lo;
  }
  /// The block a piece was minted in: the one, at or just after its recorded mint time, that inserted its position.
  async function mintBlockOf(c, mintedAt, positionLeaf) {
    const first = await blockAt(c, mintedAt);
    for (let N = first; N < first + 4; N++) {
      const logs = await c.call('eth_getLogs', [{ address: pool, topics: [T_CDP, norm(positionLeaf)], fromBlock: hexN(N), toBlock: hexN(N) }]);
      if (logs.length) return N;
    }
    throw new Error('Couldn\'t find the piece\'s mint block. Nothing was sent.');
  }

  return { spent, spentAt, lockSpent, inserts, witnessFrom, blockAt, mintBlockOf };
}
