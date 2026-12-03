// Real mainnet receipt proofs for test/ReceiptProof.t.sol: for two blocks, receipts at the first, second, middle and
// last index (a two-byte trie key past 127) and one of each transaction type, each with its proof, its encoded value,
// one of its logs, and the block's header and hash. Read-only; writes fixtures/receipt_proofs.json.
//   node tools/receipt-fixtures.mjs [rpc]
import { writeFileSync } from 'node:fs';
import { encodeHeader, receiptsTrie, encodeReceipt } from '../../mint/receipt-proof.js';
import { bytesToHex } from '../../mint/tacit-lite.js';

const RPC = process.argv[2] || 'https://ethereum-rpc.publicnode.com';
const call = async (method, params) => {
  const r = await fetch(RPC, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }) }).then((x) => x.json());
  if (r.error) throw new Error(r.error.message);
  return r.result;
};
const hex = (b) => '0x' + bytesToHex(b);
const head = Number(await call('eth_blockNumber', []));
const cases = [];
for (const n of [head - 20, head - 300]) {
  const tag = '0x' + n.toString(16);
  const [block, receipts] = await Promise.all([call('eth_getBlockByNumber', [tag, false]), call('eth_getBlockReceipts', [tag])]);
  receipts.sort((a, b) => Number(a.transactionIndex) - Number(b.transactionIndex));
  const header = hex(encodeHeader(block));
  const trie = receiptsTrie(receipts);
  if (trie.root !== block.receiptsRoot.toLowerCase()) throw new Error(`block ${n}: root mismatch`);
  const want = new Set([0, 1, Math.floor(receipts.length / 2), receipts.length - 1]);
  for (const t of [0, 2, 3, 4]) { const i = receipts.findIndex((r) => Number(r.type) === t && r.logs.length); if (i >= 0) want.add(i); }
  for (const i of [...want].sort((a, b) => a - b)) {
    const r = receipts[i];
    const { key, proof } = trie.proof(i);
    const log = r.logs[0] || null;
    cases.push({
      blockNumber: n, blockHash: block.hash, header, root: block.receiptsRoot, index: i, type: Number(r.type), status: Number(r.status),
      key, proof, receipt: hex(encodeReceipt(r)),
      hasLog: !!log, emitter: log ? log.address : '0x0000000000000000000000000000000000000000', topics: log ? log.topics : [],
    });
  }
}
writeFileSync(new URL('../fixtures/receipt_proofs.json', import.meta.url), JSON.stringify({ rpc: RPC.replace(/\/\/.*@/, '//'), cases }, null, 1));
console.log(`${cases.length} cases from blocks ${head - 20} and ${head - 300}; types ${[...new Set(cases.map((c) => c.type))].join(',')}; key lengths ${[...new Set(cases.map((c) => (c.key.length - 2) / 2))].join(',')}`);
