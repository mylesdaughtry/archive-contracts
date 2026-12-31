// node --test mint/witness-trade.test.mjs
// Builds every op of witness-trade.js against fixed inputs and checks it the way Tacit's own code checks it: the opening
// sigmas against their intent contexts (confidential-pool.js verifyOpeningSigma / verifyOpeningPokBlind), deposit ids
// and commits, OP_SWAP's verifyBatch (run inside swapNote), the recovery memos opening to their leaves with the wallet
// key (confidential-memo.js openMemo), getAmountOut at 200 bps against the constant-product formula, and every op through
// sp1-stdin.js stdinFor (the guest's program input, field for field as each harness writes it). Nothing is sent: the
// relay's fetch throws if touched and the only rpc is a local stub. WITNESS_LIVE=1 adds one read of the live pool.
import test from 'node:test';
import assert from 'node:assert/strict';
import { keccak_256, bytesToHex, hexToBytes } from './vendor/tacit/vendor/tacit-deps.min.js';
import { makeWitnessTrade, WITNESS_MARKET, decodeLeaves, T_LEAVES } from './witness-trade.js';
import { treeWitness, ZEROS } from './tacit-lite.js';
import { stdinFor } from './vendor/tacit-trade/sp1-stdin.js';

const POOL = '0x000000000Ed1eabD231Be41d93b719056F7febFC';
const noNet = () => { throw new Error('test: no network'); };
const WALLET = '0x' + '11'.repeat(32);
const OTHER = '0x' + '22'.repeat(32);
const E = 10n ** 10n;
const lc = (x) => String(x).toLowerCase();
const strip = (h) => String(h).replace(/^0x/, '');
const memoHashes = (memos) => memos.map((m) => '0x' + bytesToHex(keccak_256(hexToBytes(strip(m)))));
const stdinOk = (job) => stdinFor(job.type, { ...job.op, memoHashes: memoHashes(job.memos) });
const reserves = { init: true, reserveA: 330_000_000n, reserveB: 660_000_000_000_000n, totalShares: 14_764_823_060n }; // 3.3 tETH / 6.6M WIT

const t = makeWitnessTrade({ chainId: 31337, pool: POOL, relayBase: 'https://relay.invalid', fetchImpl: noNet });
const { pool, memo } = t;

const opens = (leaf, m, priv = WALLET) => memo.openMemo(priv, leaf, m);

test('market: the fee-switch pool id, the LP asset, and chain 1 binding on any chain', () => {
  assert.equal(t.poolId, WITNESS_MARKET.poolId);
  const [lo, hi] = [WITNESS_MARKET.ethAsset, WITNESS_MARKET.witAsset];
  const threeArg = '0x' + bytesToHex(keccak_256(hexToBytes(strip(lo) + strip(hi) + (200).toString(16).padStart(64, '0'))));
  assert.notEqual(threeArg, t.poolId, 'the WIT pool is not the 3-argument (no-skim) id');
  assert.equal(t.assetA, WITNESS_MARKET.ethAsset, 'tETH is assetA');
  assert.equal(t.lpAsset, '0x' + bytesToHex(keccak_256(hexToBytes(strip(t.poolId) + '6c70'))));
  const cb1 = '0x' + bytesToHex(keccak_256(hexToBytes((1n).toString(16).padStart(64, '0') + strip(POOL).toLowerCase())));
  assert.equal(t.chainBindingHex(), cb1, 'binds chain 1 though constructed with chainId 31337');
  assert.throws(() => makeWitnessTrade({ pool: POOL, market: { protocolFeeBps: 0 } }), /give pool/);
});

test('getAmountOut at 200 bps, and the OP_SWAP clearing for a batch of one', async () => {
  const f = (x, rIn, rOut) => (rOut * x * 9800n) / (rIn * 10000n + x * 9800n);
  for (const wei of [10n ** 16n, 10n ** 17n, 10n ** 18n, 5n * 10n ** 18n]) {
    const q = await t.quoteBuy({ amountWei: wei, reserves });
    assert.equal(q.getAmountOut, f(wei / E, reserves.reserveA, reserves.reserveB));
    assert.equal(q.amountOut, q.getAmountOut, 'the uniform clearing price of a batch of one pays exactly getAmountOut');
    assert.equal(q.minOut, (q.amountOut * 9900n) / 10000n, '1% default slippage');
    assert.equal(q.outWei, q.amountOut * E);
  }
  // 1 ETH into 3.3 ETH / 6.6M WIT at 2%: 660000000000000 * 1e8 * 9800 / (330000000 * 10000 + 1e8 * 9800)
  assert.equal((await t.quoteBuy({ amountWei: 10n ** 18n, reserves })).amountOut, 151_121_495_327_102n);
  const s = await t.quoteSell({ value: 10n ** 14n, reserves, slippageBps: 50 });
  assert.equal(s.amountOut, f(10n ** 14n, reserves.reserveB, reserves.reserveA));
  assert.equal(s.minOut, (s.amountOut * 9950n) / 10000n);
  await assert.rejects(t.quoteBuy({ amountWei: 10n ** 18n, reserves: { reserveA: 0n, reserveB: 0n, totalShares: 0n } }), /no liquidity/);
  await assert.rejects(t.quoteBuy({ amountWei: 10n ** 18n + 1n, reserves }), /multiple/);
});

test('seedPool: OP_WRAP_LP from plain ETH + WIT into the empty fee-switch pool', async () => {
  const ethWei = 33n * 10n ** 17n, witWei = 6_600_000n * 10n ** 18n;
  const empty = { init: true, reserveA: 0n, reserveB: 0n, totalShares: 0n };
  const s = await t.seedPool({ walletPriv: WALLET, ethWei, witWei, ethIndex: 0, witIndex: 0, reserves: empty });
  const op = s.job.op;
  assert.equal(s.job.type, 'wraplp');
  assert.equal(op.op, 32);
  assert.equal(op.protocolFeeBps, 5000);
  assert.equal(op.protocolFeeRecipient, WITNESS_MARKET.protocolFeeRecipient);
  assert.equal(op.chainBinding, t.chainBindingHex());
  // first mint: isqrt(A·B) − MINIMUM_LIQUIDITY
  const A = ethWei / E, B = witWei / E;
  assert.equal(s.dShares, t.lp.isqrt(A * B) - 1000n);
  assert.ok(s.firstMint);
  // deposits: ids and commits as the pool's wrap() records them, in the wallet's calldata
  const id = t.identity(WALLET);
  for (const [leg, asset, idx] of [[op.a, WITNESS_MARKET.ethAsset, 0], [op.b, WITNESS_MARKET.witAsset, 0]]) {
    const { secret, blinding } = pool.deriveNote(id.priv, asset, idx);
    assert.equal(leg.owner, pool.nkToOwner(secret));
    const c = pool.commitXY(BigInt(leg.value), '0x' + blinding.toString(16).padStart(64, '0'));
    assert.deepEqual([c.cx, c.cy], [leg.cx, leg.cy]);
  }
  const depA = pool.depositId(op.assetA, BigInt(op.a.value), op.a.cx, op.a.cy, op.a.owner);
  const depB = pool.depositId(op.assetB, BigInt(op.b.value), op.b.cx, op.b.cy, op.b.owner);
  assert.deepEqual(op.depositIds, [depA, depB]);
  assert.equal(s.txs.length, 2, 'WIT is pool-minted: no approve');
  assert.equal(s.txs[0].value, ethWei);
  assert.equal(s.txs[0].data, t.wrapCalldata(op.assetA, ethWei, pool.depositCommit(op.a.cx, op.a.cy, op.a.owner)));
  assert.equal(s.txs[1].value, 0n);
  assert.equal(s.txs[1].data, t.wrapCalldata(op.assetB, witWei, pool.depositCommit(op.b.cx, op.b.cy, op.b.owner)));
  assert.equal(s.txs[0].data.slice(0, 10), '0x' + bytesToHex(keccak_256(new TextEncoder().encode('wrap(bytes32,uint256,bytes32)'))).slice(0, 8));
  // the three opening sigmas, over the wrap-lp intent context
  const ctx = pool.intentContext('tacit-wrap-lp-v1', op.chainBinding, op.assetA, op.assetB,
    [[op.a.cx, op.a.cy, op.a.owner], [op.b.cx, op.b.cy, op.b.owner], [op.share.cx, op.share.cy, op.share.owner], [t.lpAsset, t.poolId, op.share.owner]],
    [A, B, s.dShares, 0n, 0n]);
  assert.ok(pool.verifyOpeningSigma(op.a.cx, op.a.cy, A, op.a.sigR, op.a.sigZ, ctx));
  assert.ok(pool.verifyOpeningSigma(op.b.cx, op.b.cy, B, op.b.sigR, op.b.sigZ, ctx));
  assert.ok(pool.verifyOpeningSigma(op.share.cx, op.share.cy, s.dShares, op.share.sigR, op.share.sigZ, ctx));
  assert.ok(!pool.verifyOpeningSigma(op.share.cx, op.share.cy, s.dShares + 1n, op.share.sigR, op.share.sigZ, ctx), 'a wrong value fails');
  // the LP-share note: re-derivable from the wallet key, and its memo opens to its leaf
  const k = t.deriveOutput(WALLET, depA, 'lpShare', 0);
  assert.equal(s.shareNote.owner, pool.nkToOwner(k.nk));
  assert.equal(s.job.leaves[0], pool.leaf(t.lpAsset, op.share.cx, op.share.cy, op.share.owner));
  const o = opens(s.job.leaves[0], s.job.memos[0]);
  assert.equal(BigInt(o.value), s.dShares);
  assert.equal(opens(s.job.leaves[0], s.job.memos[0], OTHER), null);
  assert.ok(stdinOk(s.job).length > 0);
  // an escrow-backed WIT would need an approve first
  const s2 = await t.seedPool({ walletPriv: WALLET, ethWei, witWei, ethIndex: 0, witIndex: 0, reserves: empty, witMinted: false });
  assert.equal(s2.txs.length, 3);
  assert.equal(s2.txs[1].to, WITNESS_MARKET.witToken);
  // a later add: in ratio is fine, far off ratio is refused
  const more = await t.seedPool({ walletPriv: WALLET, ethWei: 10n ** 17n, witWei: 200_000n * 10n ** 18n, ethIndex: 1, witIndex: 1, reserves });
  assert.equal(more.dShares, t.lp.lpAddShares(reserves.totalShares, 10n ** 7n, 2n * 10n ** 13n, reserves.reserveA, reserves.reserveB));
  await assert.rejects(t.seedPool({ walletPriv: WALLET, ethWei: 10n ** 18n, witWei: 10n ** 18n, ethIndex: 1, witIndex: 1, reserves }), /off-ratio/);
});

// The whole round trip: buy (wrap, then swap the tETH note), sell (swap the WIT note), unwrap the tETH it pays.
const flow = (async () => {
  const amountWei = 10n ** 17n;
  const b = await t.buy({ walletPriv: WALLET, amountWei, index: 3, reserves });
  const filler = ['0x' + 'ab'.repeat(32), '0x' + 'cd'.repeat(32)];
  const tree1 = [...filler, b.ethNote.leaf];
  const w1 = treeWitness({ count: 0, edge: ZEROS, leaves: tree1, targets: [b.ethNote.leaf] });
  const p1 = { root: w1.root, ...Object.values(w1.paths)[0] };
  const s1 = await t.swapNote({ walletPriv: WALLET, note: b.ethNote, paths: p1, reserves, minOut: b.minOut });
  // the WIT note it makes, now in the tree; sold back
  const tree2 = [...tree1, s1.outNote.leaf];
  const w2 = treeWitness({ count: 0, edge: ZEROS, leaves: tree2, targets: [s1.outNote.leaf] });
  const p2 = { root: w2.root, ...Object.values(w2.paths)[0] };
  const r2 = { ...reserves, reserveA: reserves.reserveA + b.ethNote.value, reserveB: reserves.reserveB - s1.amountOut };
  const s2 = await t.sell({ walletPriv: WALLET, note: s1.outNote, paths: p2, reserves: r2 });
  const tree3 = [...tree2, s2.ethNote.leaf];
  const w3 = treeWitness({ count: 0, edge: ZEROS, leaves: tree3, targets: [s2.ethNote.leaf] });
  const p3 = { root: w3.root, ...Object.values(w3.paths)[0] };
  const u = t.unwrap({ walletPriv: WALLET, note: s2.ethNote, paths: p3, recipient: '0x' + '42'.repeat(20), now: 1_765_000_000_000 });
  return { b, s1, s2, u, p1, p2, p3, r2, tree3 };
})();

test('buy: the wrap (OP_WRAP) that makes the tETH note', async () => {
  const { b } = await flow;
  assert.equal(b.mode, 'wrap+swap');
  assert.equal(b.job.type, 'wrap');
  const op = b.job.op;
  const id = t.identity(WALLET);
  const { secret } = pool.deriveNote(id.priv, WITNESS_MARKET.ethAsset, 3);
  assert.equal(op.owner, pool.nkToOwner(secret));
  const depositId = pool.depositId(op.asset, BigInt(op.value), op.cx, op.cy, op.owner);
  const ctx = pool.intentContext('tacit-wrap-intent-v1', op.chainBinding, op.asset, depositId, [[op.cx, op.cy, op.owner]], [BigInt(op.value)]);
  assert.ok(pool.verifyOpeningSigma(op.cx, op.cy, BigInt(op.value), op.sigR, op.sigZ, ctx));
  assert.equal(b.txs[0].value, 10n ** 17n);
  assert.equal(b.txs[0].data, t.wrapCalldata(op.asset, 10n ** 17n, pool.depositCommit(op.cx, op.cy, op.owner)));
  assert.equal(BigInt(opens(b.job.leaves[0], b.job.memos[0]).value), 10n ** 7n);
  assert.ok(stdinOk(b.job).length > 0);
  await assert.rejects(t.buy({ walletPriv: WALLET, amountWei: 10n ** 17n, index: 0, reserves, mode: 'wrapswap' }), /fee-switch/);
});

test('buy: OP_SWAP of the tETH note for WIT, with the fee-switch fields and the fee-lock memo', async () => {
  const { b, s1, p1 } = await flow;
  const op = s1.job.op, it = op.intents[0];
  assert.equal(s1.job.type, 'swap');
  assert.equal(op.protocolFeeBps, 5000);
  assert.equal(op.protocolFeeRecipient, WITNESS_MARKET.protocolFeeRecipient);
  assert.equal(it.direction, 0, 'tETH (A) → WIT (B)');
  assert.equal(BigInt(it.amountIn), b.ethNote.value, 'the whole note');
  assert.equal(BigInt(it.amountOut), b.quote.amountOut);
  assert.ok(BigInt(it.amountOut) >= BigInt(it.minOut));
  assert.equal(BigInt(it.minOut), b.minOut);
  // the input: in the tree at the root it names, and its blind PoK + the output sigma over the swap intent context
  assert.equal(pool.merkleRootFrom(b.ethNote.leaf, p1.index, p1.path), op.spendRoot);
  const ctx = pool.intentContext('tacit-swap-intent-v1', op.chainBinding, op.assetA, op.assetB,
    [[it.inputs[0].cx, it.inputs[0].cy, it.inputs[0].owner], [it.outCx, it.outCy, it.outOwner]],
    [0n, BigInt(it.amountIn), BigInt(it.amountOut), BigInt(it.minOut), 0n, 0n]);
  assert.ok(pool.verifyOpeningPokBlind(it.inputs[0].cx, it.inputs[0].cy, it.inputs[0].pokR, it.inputs[0].pokZv, it.inputs[0].pokZr, ctx));
  assert.ok(pool.verifyOpeningSigma(it.outCx, it.outCy, BigInt(it.amountOut), it.outSigR, it.outSigZ, ctx));
  // upstream's own verifyBatch over the batch read back from the wire op: it holds, and a tampered amount fails it
  const fromWire = (amountOut) => ({
    assetA: op.assetA, assetB: op.assetB, chainBinding: op.chainBinding, feeBps: op.feeBps, spendRoot: op.spendRoot, poolId: t.poolId,
    priceNum: BigInt(op.priceNum), priceDen: BigInt(op.priceDen), reserveAPre: BigInt(op.reserveAPre), reserveBPre: BigInt(op.reserveBPre),
    intents: [{ direction: 'A->B', dirByte: 0, in: { ...it.inputs[0] }, inPok: { R: it.inputs[0].pokR, zV: it.inputs[0].pokZv, zR: it.inputs[0].pokZr },
      out: { cx: it.outCx, cy: it.outCy, owner: it.outOwner }, outSig: { R: it.outSigR, z: it.outSigZ },
      amountIn: BigInt(it.amountIn), fee: BigInt(it.fee), amountOut, rem: BigInt(it.rem), minOut: BigInt(it.minOut), deadline: BigInt(it.deadline) }],
  });
  const v = t.swap.verifyBatch(fromWire(BigInt(it.amountOut)), { merkleRootFrom: pool.merkleRootFrom });
  assert.deepEqual(v.leaves, s1.job.leaves);
  assert.deepEqual(v.nullifiers, [b.ethNote.nullifier]);
  assert.throws(() => t.swap.verifyBatch(fromWire(BigInt(it.amountOut) + 1n), { merkleRootFrom: pool.merkleRootFrom }), /opening|clearing/);
  assert.equal(s1.spentNullifier, b.ethNote.nullifier);
  // the WIT note: keyed off the spent note (route's anchor), memo opens to it with the wallet key only
  const k = t.deriveOutput(WALLET, t.noteAnchor(b.ethNote), 'swapOut', 0);
  assert.equal(s1.outNote.owner, pool.nkToOwner(k.nk));
  assert.equal(s1.outNote.asset, WITNESS_MARKET.witAsset);
  assert.equal(s1.job.leaves[0], pool.leaf(WITNESS_MARKET.witAsset, it.outCx, it.outCy, it.outOwner));
  assert.equal(BigInt(opens(s1.job.leaves[0], s1.job.memos[0]).value), BigInt(it.amountOut));
  assert.equal(s1.job.memos.length, 2, 'note memo, then one empty memo for the protocol-fee lock leaf');
  assert.equal(s1.job.memos[1], '0x');
  assert.ok(stdinOk(s1.job).length > 0);
  // the no-change conservation kernel exec-swap.rs reads unconditionally
  assert.ok(t.swap && it.changeKernelR.length === 68 && it.changeKernelZ.length === 66);
  await assert.rejects(t.swapNote({ walletPriv: WALLET, note: { ...b.ethNote, value: b.ethNote.value + 1n }, paths: p1, reserves }), /does not open/);
  await assert.rejects(t.swapNote({ walletPriv: WALLET, note: b.ethNote, paths: { ...p1, root: '0x' + '00'.repeat(31) + '01' }, reserves }), /membership/);
  await assert.rejects(t.swapNote({ walletPriv: WALLET, note: b.ethNote, paths: p1, reserves, minOut: BigInt(it.amountOut) + 1n }), /below minOut/);
});

test('sell: OP_SWAP of the WIT note for tETH, then OP_UNWRAP to an address', async () => {
  const { s1, s2, u, p3, r2 } = await flow;
  const it = s2.job.op.intents[0];
  assert.equal(it.direction, 1, 'WIT (B) → tETH (A)');
  assert.equal(BigInt(it.amountIn), s1.outNote.value);
  assert.equal(BigInt(it.amountOut), (await t.quoteSell({ value: s1.outNote.value, reserves: r2 })).getAmountOut);
  assert.equal(s2.ethNote.asset, WITNESS_MARKET.ethAsset);
  assert.equal(s2.outWei, BigInt(it.amountOut) * E);
  assert.ok(stdinOk(s2.job).length > 0);
  await assert.rejects(t.sell({ walletPriv: WALLET, note: s2.ethNote, paths: p3, reserves }), /WIT note/);
  // the unwrap
  const op = u.job.op;
  assert.equal(u.job.type, 'unwrap');
  assert.equal(op.recipient, '0x' + '42'.repeat(20));
  assert.equal(BigInt(op.value), s2.ethNote.value);
  assert.equal(u.payoutWei, s2.ethNote.value * E);
  assert.equal(op.deadline, String(Math.ceil((1_765_000_000 + 3600) / 600) * 600));
  assert.equal(pool.merkleRootFrom(s2.ethNote.leaf, op.leafIndex, op.path), op.spendRoot);
  const ctx = pool.intentContext('tacit-unwrap-intent-v1', op.chainBinding, op.asset, '0x' + '0'.repeat(24) + '42'.repeat(20), [[op.cx, op.cy, op.owner]], [BigInt(op.value), 0n, BigInt(op.deadline)]);
  assert.ok(pool.verifyOpeningSigma(op.cx, op.cy, BigInt(op.value), op.sigR, op.sigZ, ctx));
  assert.equal(pool.nkToOwner(op.nk), op.owner);
  assert.ok(stdinOk(u.job).length > 0);
  const relayed = t.unwrap({ walletPriv: WALLET, note: s2.ethNote, paths: p3, recipient: '0x' + '42'.repeat(20), fee: 100n });
  assert.equal(relayed.payoutWei, (s2.ethNote.value - 100n) * E);
});

test('wrapswap: upstream buildWrapSwap, for a no-skim market only', async () => {
  const [lo, hi] = [WITNESS_MARKET.ethAsset, WITNESS_MARKET.witAsset];
  const plain = '0x' + bytesToHex(keccak_256(hexToBytes(strip(lo) + strip(hi) + (200).toString(16).padStart(64, '0'))));
  const t0 = makeWitnessTrade({ pool: POOL, relayBase: 'https://relay.invalid', fetchImpl: noNet, market: { poolId: plain, protocolFeeBps: 0 } });
  const b = await t0.buy({ walletPriv: WALLET, amountWei: 10n ** 17n, index: 0, reserves });
  assert.equal(b.mode, 'wrapswap');
  const op = b.job.op;
  assert.equal(op.op, 33);
  assert.equal(op.protocolFeeBps, 0);
  assert.equal(op.protocolFeeRecipient, '0x' + '00'.repeat(33));
  assert.equal(BigInt(b.quote.amountOut), pool.getAmountOut(10n ** 7n, reserves.reserveA, reserves.reserveB, 200));
  const depositId = op.depositIds[0];
  assert.equal(depositId, pool.depositId(lo, BigInt(op.amountIn), op.deposit.cx, op.deposit.cy, op.deposit.owner));
  const amountOut = BigInt(b.quote.amountOut);
  const ctx = pool.intentContext('tacit-wrap-swap-v1', op.chainBinding, op.assetA, op.assetB,
    [[op.deposit.cx, op.deposit.cy, op.deposit.owner], [op.out.cx, op.out.cy, op.out.owner], [depositId, plain, op.out.owner]],
    [0n, BigInt(op.amountIn), amountOut, BigInt(op.minOut), 0n, 0n]);
  assert.ok(pool.verifyOpeningSigma(op.deposit.cx, op.deposit.cy, BigInt(op.amountIn), op.deposit.sigR, op.deposit.sigZ, ctx));
  assert.ok(pool.verifyOpeningSigma(op.out.cx, op.out.cy, amountOut, op.out.sigR, op.out.sigZ, ctx));
  assert.equal(b.witNote.owner, pool.nkToOwner(t0.deriveOutput(WALLET, depositId, 'swapOut', 0).nk));
  assert.equal(BigInt(opens(b.job.leaves[0], b.job.memos[0]).value), amountOut);
  assert.ok(stdinOk(b.job).length > 0);
});

test('witBalance: the wallet finds its own WIT / tETH / LP notes by memo, and drops spent ones', async () => {
  const { b, s1, s2 } = await flow;
  const seed = await t.seedPool({ walletPriv: WALLET, ethWei: 10n ** 17n, witWei: 200_000n * 10n ** 18n, ethIndex: 1, witIndex: 1, reserves });
  const theirs = await t.buy({ walletPriv: OTHER, amountWei: 10n ** 16n, index: 0, reserves });
  const jobs = [b.job, s1.job, s2.job, seed.job, theirs.job];
  // as the pool emits them: LeavesInserted(firstLeafIndex, leaves, memos), the swap's lock memo past its leaves
  const enc = (first, leaves, memos) => {
    const w = (v) => BigInt(v).toString(16).padStart(64, '0');
    const words = memos.map((m) => { const h = strip(m); return w(h.length / 2) + h.padEnd(Math.ceil(h.length / 64) * 64, '0'); });
    let off = memos.length * 32; const heads = words.map((x) => { const o = off; off += x.length / 2; return w(o); });
    const L = w(leaves.length) + leaves.map((l) => strip(l)).join('');
    const Mm = w(memos.length) + heads.join('') + words.join('');
    return { topics: [T_LEAVES, '0x' + w(first)], data: '0x' + w(64) + w(64 + L.length / 2) + L + Mm };
  };
  let at = 7;
  const events = jobs.flatMap((j) => { const e = decodeLeaves(enc(at, j.leaves, j.memos)); at += j.leaves.length; return e; });
  assert.equal(events.length, 5);
  assert.equal(events[1].memo, s1.job.memos[0], 'the lock memo is not paired with a note leaf');
  const spentSet = new Set([b.ethNote.nullifier, s1.outNote.nullifier].map(lc)); // bought tETH swapped, the WIT sold
  const bal = await t.witBalance({ walletPriv: WALLET, events, spent: async (n) => spentSet.has(lc(n)) });
  assert.equal(bal.wit.notes.length, 0);
  assert.equal(bal.eth.notes.length, 1);
  assert.equal(bal.eth.value, s2.ethNote.value);
  assert.equal(bal.eth.wei, s2.ethNote.value * E);
  assert.equal(bal.eth.notes[0].leafIndex, 9);
  assert.equal(bal.eth.notes[0].nullifier, s2.ethNote.nullifier);
  assert.equal(bal.eth.notes[0].secret, s2.ethNote.secret);
  assert.equal(bal.lp.value, seed.dShares);
  const all = await t.witBalance({ walletPriv: WALLET, events, spent: async () => false });
  assert.equal(all.wit.value, s1.outNote.value);
  assert.equal(all.eth.value, b.ethNote.value + s2.ethNote.value);
  const other = await t.witBalance({ walletPriv: OTHER, events, spent: async () => false });
  assert.equal(other.eth.value, theirs.ethNote.value);
  assert.equal(other.wit.notes.length + other.lp.notes.length, 0);
  // a note found by scan is spendable as is: it swaps
  const n = all.wit.notes[0];
  const w = treeWitness({ count: 0, edge: ZEROS, leaves: [n.leaf], targets: [n.leaf] });
  const r = await t.sell({ walletPriv: WALLET, note: n, paths: { root: w.root, ...Object.values(w.paths)[0] }, reserves });
  assert.ok(r.amountOut > 0n);
});

test('nextWrapIndex skips indices whose deposits the pool already holds; nullifierSpent reads slot 70', async () => {
  const id = t.identity(WALLET), asset = WITNESS_MARKET.ethAsset;
  const dep = (i, v) => { const { secret, blinding } = pool.deriveNote(id.priv, asset, i); const owner = pool.nkToOwner(secret); const { cx, cy } = pool.commitXY(v, '0x' + blinding.toString(16).padStart(64, '0')); return { depositId: pool.depositId(asset, v, cx, cy, owner), amount: v * E }; };
  const events = [dep(0, 5n), dep(1, 7n), { depositId: '0x' + '99'.repeat(32), amount: 3n * E }];
  assert.equal(await t.nextWrapIndex({ walletPriv: WALLET, asset, events }), 2);
  assert.equal(await t.nextWrapIndex({ walletPriv: WALLET, asset, events, reserved: [2] }), 3);
  const calls = [];
  const t2 = makeWitnessTrade({ pool: POOL, relayBase: 'https://relay.invalid', fetchImpl: noNet, rpc: async (m, p) => { calls.push([m, p]); return '0x01'; } });
  assert.equal(await t2.nullifierSpent('0x' + 'aa'.repeat(32)), true);
  const slot = '0x' + bytesToHex(keccak_256(hexToBytes('aa'.repeat(32) + (70).toString(16).padStart(64, '0'))));
  assert.deepEqual(calls[0], ['eth_getStorageAt', [POOL, slot, 'latest']]);
});

test('live (WITNESS_LIVE=1): the pool slot and both assets as the market says', { skip: !process.env.WITNESS_LIVE }, async () => {
  const tl = makeWitnessTrade({ pool: POOL, relayBase: 'https://relay.invalid', rpc: 'https://ethereum-rpc.publicnode.com' });
  const p = await tl.readPool();
  assert.ok(p && p.init);
  assert.equal(lc(p.assetA), lc(WITNESS_MARKET.ethAsset));
  assert.equal(lc(p.assetB), lc(WITNESS_MARKET.witAsset));
  assert.equal(p.feeBps, 200);
  assert.equal(await tl.poolMinted(WITNESS_MARKET.witAsset), true);
  assert.equal(await tl.poolMinted(WITNESS_MARKET.ethAsset), false);
  console.log('live pool', p);
});
