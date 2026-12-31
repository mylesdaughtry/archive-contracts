// node --test mint/witness-fees.test.mjs
// The relay-fee pieces of witness-trade.js: the tipped deposit (WrapTipForwarder.wrapWithTip), a fee on every order of a
// batched OP_SWAP (checked by Tacit's own verifyBatch and the guest's stdin), the live fee quote (a stubbed relay), and
// settle-mode submission carrying the deposit tx. Nothing is sent anywhere: every fetch is a local stub.
import test from 'node:test';
import assert from 'node:assert/strict';
import { keccak_256, bytesToHex } from './vendor/tacit/vendor/tacit-deps.min.js';
import { makeWitnessTrade, WITNESS_MARKET, WRAP_TIP_FORWARDER, TIP_RECIPIENTS, onFeeLadder, feeLadderUp } from './witness-trade.js';
import { treeWitness, ZEROS } from './tacit-lite.js';
import { stdinFor } from './vendor/tacit-trade/sp1-stdin.js';
import { solveClearing, clearingPriceBperA } from './vendor/tacit-trade/confidential-swap.js';

const POOL = '0x000000000Ed1eabD231Be41d93b719056F7febFC';
const WALLET = '0x' + '11'.repeat(32);
const E = 10n ** 10n;
const lc = (x) => String(x).toLowerCase();
const noNet = () => { throw new Error('test: no network'); };
const reserves = { init: true, reserveA: 330_000_000n, reserveB: 660_000_000_000_000n, totalShares: 14_764_823_060n }; // 3.3 tETH / 6.6M WIT
const memoHashes = (memos) => memos.map((m) => '0x' + bytesToHex(keccak_256(Buffer.from(String(m).replace(/^0x/, ''), 'hex'))));
const t = makeWitnessTrade({ chainId: 31337, pool: POOL, relayBase: 'https://relay.invalid', fetchImpl: noNet });
const sel = (sig) => bytesToHex(keccak_256(new TextEncoder().encode(sig))).slice(0, 8);

test('tipped deposit: one tx to the WrapTipForwarder, amount + tip, at the note\'s commit', () => {
  const amountWei = 5n * 10n ** 15n, tip = 92_566_573_565_013n;
  const w = t.buildWrap({ walletPriv: WALLET, amountWei, index: 7, tip, tipRecipient: TIP_RECIPIENTS[0] });
  assert.equal(w.tx.to, WRAP_TIP_FORWARDER);
  assert.equal(w.tx.value, amountWei + tip);
  assert.equal(w.tx.tip, tip);
  const d = w.tx.data.slice(2);
  assert.equal(d.slice(0, 8), sel('wrapWithTip(bytes32,uint256,address)'));
  assert.equal(d.slice(0, 8), 'fc24c435', 'the selector Tacit\'s own page sends');
  assert.equal('0x' + d.slice(8, 72), lc(w.commit));
  assert.equal(BigInt('0x' + d.slice(72, 136)), amountWei, 'the amount the relay matches against op.value x unitScale');
  assert.equal('0x' + d.slice(160, 200), lc(TIP_RECIPIENTS[0]));
  assert.equal(d.length, 8 + 64 * 3);
  // the note is the same note a plain wrap makes: only the tx differs
  const plain = t.buildWrap({ walletPriv: WALLET, amountWei, index: 7 });
  assert.equal(plain.tx.to, POOL);
  assert.equal(plain.tx.value, amountWei);
  assert.deepEqual(plain.job.op, w.job.op);
  assert.equal(plain.commit, w.commit);
  assert.equal(plain.note.leaf, w.note.leaf);
  // what the relay checks in wrapTipPaid: commit = keccak(cx‖cy‖owner), amount = op.value x 1e10
  const op = w.job.op;
  assert.equal(lc(w.commit), '0x' + bytesToHex(keccak_256(Buffer.from([op.cx, op.cy, op.owner].map((x) => x.slice(2)).join(''), 'hex'))));
  assert.equal(BigInt(op.value) * E, amountWei);
});

test('tipped deposit refuses: an unknown tip address, a WIT deposit, a pool the forwarder does not serve, a zero tip addr', () => {
  assert.throws(() => t.buildWrap({ walletPriv: WALLET, amountWei: 10n ** 16n, index: 1, tip: 1n, tipRecipient: '0x' + '99'.repeat(20) }), /counts/);
  assert.throws(() => t.buildWrap({ walletPriv: WALLET, amountWei: 10n ** 16n, index: 1, tip: 1n, tipRecipient: null }), /counts/);
  assert.throws(() => t.buildWrap({ walletPriv: WALLET, asset: WITNESS_MARKET.witAsset, amountWei: 10n ** 16n, index: 1, tip: 1n, tipRecipient: TIP_RECIPIENTS[0] }), /only a tETH/);
  const dev = makeWitnessTrade({ chainId: 31337, pool: '0x' + '77'.repeat(20), fetchImpl: noNet });
  assert.throws(() => dev.buildWrap({ walletPriv: WALLET, amountWei: 10n ** 16n, index: 1, tip: 1n, tipRecipient: TIP_RECIPIENTS[0] }), /mainnet pool only/);
  assert.equal(dev.buildWrap({ walletPriv: WALLET, amountWei: 10n ** 16n, index: 1 }).tx.to, '0x' + '77'.repeat(20), 'untipped still works anywhere');
});

test('buy passes the tip to its wrap', async () => {
  const b = await t.buy({ walletPriv: WALLET, amountWei: 10n ** 16n, index: 2, reserves, tip: 10n ** 13n, tipRecipient: TIP_RECIPIENTS[1] });
  assert.equal(b.txs[0].to, WRAP_TIP_FORWARDER);
  assert.equal(b.txs[0].value, 10n ** 16n + 10n ** 13n);
});

// N tETH notes in one tree, for a batched buy.
function notesInTree(values) {
  const ws = values.map((v, i) => t.buildWrap({ walletPriv: WALLET, amountWei: v * E, index: 100 + i }));
  const leaves = ['0x' + 'ab'.repeat(32), ...ws.map((w) => w.note.leaf)];
  const wit = treeWitness({ count: 0, edge: ZEROS, leaves, targets: ws.map((w) => w.note.leaf) });
  const paths = ws.map((w) => ({ root: wit.root, ...wit.paths[w.note.leaf] ?? wit.paths[lc(w.note.leaf)] }));
  return { notes: ws.map((w) => w.note), paths };
}

test('batched swap: every order pays a fee, the price clears on inputs net of fees, verifyBatch and the guest stdin accept it', async () => {
  const values = [500_000n, 1_000_000n, 2_000_000n, 3_000_000n, 750_000n]; // 0.005 .. 0.03 tETH
  const { notes, paths } = notesInTree(values);
  assert.ok(paths.every((p) => Array.isArray(p.path)), 'paths built');
  const fees = [1_300n, 2_000n, 2_000n, 2_000n, 1_300n]; // on the settle program's ladder
  const r = await t.swapNotes({ walletPriv: WALLET, notes, paths, reserves, fee: fees }); // verifyBatch runs inside
  const net = values.reduce((s, v, i) => s + v - fees[i], 0n);
  const cp = clearingPriceBperA(solveClearing(net, 0n, reserves.reserveA, reserves.reserveB, 200));
  assert.deepEqual([r.priceNum, r.priceDen], [cp.priceNum, cp.priceDen]);
  assert.deepEqual(r.fees, fees);
  assert.equal(r.feeTotal, fees.reduce((a, b) => a + b, 0n));
  r.job.op.intents.forEach((it, i) => {
    assert.equal(BigInt(it.fee), fees[i]);
    assert.equal(BigInt(it.amountIn), values[i], 'the whole note goes in; the fee comes off it');
  });
  assert.ok(stdinFor('swap', { ...r.job.op, memoHashes: memoHashes(r.job.memos) }).length > 0);
  // the same batch with no fee pays more out, at a price solved on the gross inputs
  const r0 = await t.swapNotes({ walletPriv: WALLET, notes, paths, reserves });
  assert.ok(r0.amountsOut.every((a, i) => a > r.amountsOut[i]));
  assert.equal(r0.feeTotal, 0n);
  // one value for every order
  const r1 = await t.swapNotes({ walletPriv: WALLET, notes, paths, reserves, fee: 990n });
  assert.ok(r1.job.op.intents.every((it) => BigInt(it.fee) === 990n));
  await assert.rejects(t.swapNotes({ walletPriv: WALLET, notes, paths, reserves, fee: 999n }), /ladder/, 'off the ladder: refused before proving');
  // refusals
  await assert.rejects(t.swapNotes({ walletPriv: WALLET, notes, paths, reserves, fee: [1n, 2n] }), /one fee per note/);
  await assert.rejects(t.swapNotes({ walletPriv: WALLET, notes, paths, reserves, fee: values[0] }), /below its value/);
  await assert.rejects(t.swapNotes({ walletPriv: WALLET, notes, paths, reserves, fee: -1n }), /below its value/);
});

// A stubbed relay: answers /confidential/quote with `quote` and records what it was asked.
function stubRelay(quote) {
  const seen = [];
  const fetchImpl = async (url, init = {}) => {
    seen.push({ url: String(url), init });
    if (String(url).includes('/confidential/quote')) return { ok: true, status: 200, json: async () => quote };
    if (String(url).includes('/confidential/submit')) {
      return { ok: true, status: 200, headers: { get: () => 'application/json' }, json: async () => ({ ok: true, jobId: 'j1', status: 'settled', txHash: '0x' + 'aa'.repeat(32) }), text: async () => JSON.stringify({ ok: true, jobId: 'j1', status: 'settled', txHash: '0x' + 'aa'.repeat(32) }) };
    }
    throw new Error('stub: unexpected ' + url);
  };
  return { seen, fetchImpl };
}
const LIVE = { gasAwareFloorUnits: '33838', recommendedWrapTipWei: '92566573565013', recommendedProveTipWei: '26137932524713', recommendedTipRecipient: TIP_RECIPIENTS[0], tipSplitter: TIP_RECIPIENTS[1] };

test('quoteRelayFees: the deposit tip, each order\'s share of the batch floor (+buffer), the take-out fee', async () => {
  const s = stubRelay(LIVE);
  const q = makeWitnessTrade({ pool: POOL, relayBase: 'https://relay.stub/', fetchImpl: s.fetchImpl });
  const b = await q.quoteRelayFees({ amountWei: 5n * 10n ** 15n, orders: 16, side: 'buy', reserves, bufferBps: 2500 });
  const u = new URL(s.seen.find((x) => x.url.includes('effects=17')).url);
  assert.ok(s.seen.some((x) => new URL(x.url).searchParams.get('effects') === '2'), 'the take-out is quoted for its own size (effects 2)');
  assert.equal(u.pathname, '/confidential/quote');
  assert.equal(u.searchParams.get('asset'), 'cETH');
  assert.equal(u.searchParams.get('effects'), '17', 'one effect per order plus one, as passesFloor counts');
  assert.equal(u.searchParams.get('amountWei'), '5000000000000000');
  assert.equal(b.tipWei, 92_566_573_565_013n);
  assert.equal(b.tipRecipient, TIP_RECIPIENTS[0]);
  const buffered = (33_838n * 12_500n + 9_999n) / 10_000n; // 42298
  assert.equal(b.takeOutFee, 43_000n, '42298 rounded up onto the ladder');
  assert.equal(b.orderFee, 2_700n, 'ceil(42298 / 16) = 2644, rounded up onto the ladder');
  assert.ok(b.orderFee * 16n >= 33_838n, 'the orders together clear the floor');
  assert.equal(b.orderFeeAsset, WITNESS_MARKET.ethAsset);
  // a sell's fee is in WIT, worth the same at spot less the relay's 20% haircut
  const s2 = await q.quoteRelayFees({ orders: 4, side: 'sell', reserves, bufferBps: 2500 });
  const ethShare = (buffered + 3n) / 4n;
  const rawWit = (ethShare * reserves.reserveB * 10_000n + reserves.reserveA * 8_000n - 1n) / (reserves.reserveA * 8_000n);
  assert.equal(s2.orderFee, feeLadderUp(rawWit));
  assert.ok(onFeeLadder(s2.orderFee) && s2.orderFee >= rawWit);
  assert.ok(s2.orderFee * reserves.reserveA * 8n >= ethShare * reserves.reserveB * 10n, 'covers the share after the haircut');
  assert.equal(s2.orderFeeAsset, WITNESS_MARKET.witAsset);
  assert.equal(s2.tipWei, undefined, 'no deposit, no tip');
});

test('quoteRelayFees refuses: an unknown tip address, a tip over 5% of the deposit, no floor, bad order counts', async () => {
  const bad = makeWitnessTrade({ pool: POOL, relayBase: 'https://r', fetchImpl: stubRelay({ ...LIVE, recommendedTipRecipient: '0x' + '99'.repeat(20) }).fetchImpl });
  await assert.rejects(bad.quoteRelayFees({ amountWei: 10n ** 16n, reserves }), /does not know/);
  const ok = makeWitnessTrade({ pool: POOL, relayBase: 'https://r', fetchImpl: stubRelay(LIVE).fetchImpl });
  await assert.rejects(ok.quoteRelayFees({ amountWei: 10n ** 15n, reserves }), /more than 5%/, '0.0000926 on 0.001 ETH is 9.3%');
  await assert.doesNotReject(ok.quoteRelayFees({ amountWei: 2n * 10n ** 15n, reserves }), '4.6% passes');
  const noFloor = makeWitnessTrade({ pool: POOL, relayBase: 'https://r', fetchImpl: stubRelay({ ...LIVE, gasAwareFloorUnits: null }).fetchImpl });
  await assert.rejects(noFloor.quoteRelayFees({ reserves }), /no settle floor/);
  await assert.rejects(ok.quoteRelayFees({ orders: 0 }), /1 to 256/);
  await assert.rejects(ok.quoteRelayFees({ orders: 257 }), /1 to 256/);
  await assert.rejects(ok.quoteRelayFees({ side: 'lp' }), /buy or sell/);
});

test('settle: settle mode (no prove-only flag), with the deposit tx for a tipped wrap', async () => {
  const s = stubRelay(LIVE);
  const q = makeWitnessTrade({ pool: POOL, relayBase: 'https://relay.stub', fetchImpl: s.fetchImpl });
  const w = q.buildWrap({ walletPriv: WALLET, amountWei: 10n ** 16n, index: 9, tip: 10n ** 13n, tipRecipient: TIP_RECIPIENTS[0] });
  const dep = '0x' + 'bc'.repeat(32);
  const r = await q.settle(w.job, { depositTx: dep, timeoutMs: 1000 });
  assert.equal(r.status, 'settled');
  const sub = s.seen.find((x) => x.url.includes('/confidential/submit'));
  const body = JSON.parse(sub.init.body);
  assert.equal(body.type, 'wrap');
  assert.equal(body.depositTx, dep);
  assert.notEqual(body.mode, 'prove', 'settle mode: the relay proves AND sends, so it can batch it');
  await assert.rejects(q.settle(w.job, { depositTx: '0x1234' }), /tx hash/);
  await assert.rejects(q.settle(w.job, {}), /needs its depositTx/, 'a tipped deposit without its tx would be counted unpaid');
  assert.throws(() => q.submit(w.job, {}), /needs its depositTx/);
  assert.equal(w.job.tipped.tip, 10n ** 13n);
  assert.equal(lc(w.job.tipped.tipRecipient), lc(TIP_RECIPIENTS[0]));
});

test('fee ladder: at most two significant digits, rounded up, never down', () => {
  for (const v of [0n, 1n, 9n, 10n, 99n, 100n, 110n, 990n, 1_000n, 5_300n, 33_000n, 10n ** 12n, 99n * 10n ** 15n]) assert.ok(onFeeLadder(v), `${v} is on`);
  for (const v of [101n, 111n, 999n, 1_337n, 5_288n, 33_838n, 10n ** 12n + 1n]) assert.ok(!onFeeLadder(v), `${v} is off`);
  const cases = [[0n, 0n], [7n, 7n], [99n, 99n], [100n, 100n], [101n, 110n], [999n, 1_000n], [5_288n, 5_300n], [33_838n, 34_000n], [42_298n, 43_000n], [99_001n, 100_000n]];
  for (const [x, y] of cases) assert.equal(feeLadderUp(x), y, `${x} -> ${y}`);
  // a sweep: always on the ladder, never below, and less than 10% above (the price of the privacy rule)
  for (let x = 1n; x < 200_000n; x += 37n) {
    const y = feeLadderUp(x);
    assert.ok(onFeeLadder(y) && y >= x && (y - x) * 10n < x + 10n, `${x} -> ${y}`);
  }
  assert.throws(() => feeLadderUp(-1n), /negative/);
  assert.throws(() => t.unwrap({ walletPriv: WALLET, note: { asset: WITNESS_MARKET.ethAsset, value: 10n ** 6n }, paths: {}, recipient: '0x' + '42'.repeat(20), fee: 33_838n }), /ladder/);
});

test('audit fixes: zero, huge and missing quotes are refused; fee-to-value caps; the WIT fee token; wrapswap and asset guards', async () => {
  const mk = (quote) => makeWitnessTrade({ pool: POOL, relayBase: 'https://r', fetchImpl: stubRelay(quote).fetchImpl });
  await assert.rejects(mk({ ...LIVE, gasAwareFloorUnits: '0' }).quoteRelayFees({ reserves }), /zero settle floor/);
  await assert.rejects(mk({ ...LIVE, gasAwareFloorUnits: '900000' }).quoteRelayFees({ reserves }), /above this page's limit/, '0.009 ETH floor');
  await assert.rejects(mk({ ...LIVE, recommendedWrapTipWei: '0' }).quoteRelayFees({ amountWei: 10n ** 16n, reserves }), /zero tip/);
  await assert.doesNotReject(mk({ ...LIVE, gasAwareFloorUnits: '250000' }).quoteRelayFees({ reserves, maxFloorWei: 10n ** 16n }), 'the limit is a parameter');
  // default buffer is 50%
  const d = await mk(LIVE).quoteRelayFees({ orders: 1, reserves });
  assert.equal(d.bufferBps, 5000);
  assert.equal(d.orderFee, 51_000n, '33838 x 1.5 = 50757, onto the ladder');
  // builders refuse a zero tip with a tip address, a negative tip, a tip on a wrap-swap, and a non-tETH forwarder market
  assert.throws(() => t.buildWrap({ walletPriv: WALLET, amountWei: 10n ** 16n, index: 1, tip: 0n, tipRecipient: TIP_RECIPIENTS[0] }), /no tip/);
  assert.throws(() => t.buildWrap({ walletPriv: WALLET, amountWei: 10n ** 16n, index: 1, tip: -1n }), /negative/);
  await assert.rejects(t.buy({ walletPriv: WALLET, amountWei: 10n ** 16n, index: 2, reserves, mode: 'wrapswap', tip: 1n, tipRecipient: TIP_RECIPIENTS[0] }), /wrap-swap cannot carry|fee-switch/);
  // fee caps against the note's value (10% by default)
  const { notes, paths } = notesInTree([100_000n, 200_000n]);
  await assert.rejects(t.swapNotes({ walletPriv: WALLET, notes, paths, reserves, fee: 11_000n }), /more than 10%/);
  await assert.doesNotReject(t.swapNotes({ walletPriv: WALLET, notes, paths, reserves, fee: 11_000n, maxFeeBps: 2000 }));
  const big = notesInTree([1_000_000n]);
  assert.throws(() => t.unwrap({ walletPriv: WALLET, note: big.notes[0], paths: big.paths[0], recipient: '0x' + '42'.repeat(20), fee: 110_000n }), /more than 10%/);
  // a sell whose orders pay in WIT names the WIT token for relaySettle; a buy names none
  const buy = await t.swapNotes({ walletPriv: WALLET, notes, paths, reserves, fee: 990n });
  assert.equal(buy.job.feeAsset, undefined);
});

test('the WIT fee token rides on a sell batch', async () => {
  // a WIT note: build a buy's output note, put it in a tree, sell it with a fee
  const { notes, paths } = notesInTree([1_000_000n]);
  const b = await t.swapNotes({ walletPriv: WALLET, notes, paths, reserves });
  const leaves = ['0x' + 'ab'.repeat(32), b.outNotes[0].leaf];
  const wit = treeWitness({ count: 0, edge: ZEROS, leaves, targets: [b.outNotes[0].leaf] });
  const p = wit.paths[b.outNotes[0].leaf] ?? wit.paths[lc(b.outNotes[0].leaf)];
  const r2 = { ...reserves, reserveA: reserves.reserveA + 1_000_000n, reserveB: reserves.reserveB - b.amountsOut[0] };
  const s = await t.swapNotes({ walletPriv: WALLET, notes: b.outNotes, paths: [{ root: wit.root, ...p }], reserves: r2, fee: 5_900_000_000n });
  assert.equal(s.job.feeAsset, WITNESS_MARKET.witToken);
  const s0 = await t.swapNotes({ walletPriv: WALLET, notes: b.outNotes, paths: [{ root: wit.root, ...p }], reserves: r2 });
  assert.equal(s0.job.feeAsset, undefined, 'no fee, no token');
});
