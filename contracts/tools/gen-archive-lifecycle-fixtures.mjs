#!/usr/bin/env node
// Witnesses for a piece's whole life after its mint, each step spending what the step before created:
//
//   0 mint (A, fixtures/wrap_mint_op.json)   → piece note P0 (A), position (A's key)
//   1 wrap (C)            OP_WRAP            → C's cETH note W
//   2 transfer A→B        OP_TRANSFER        → piece note P1 (B)
//   3 private sale B→C    OP_OTC             → piece note P2 (C), cETH note to B
//   4 gift C→D, lock      OP_STEALTH_LOCK    → lock leaf for D's one-time key
//   5 gift, claim (D)     OP_STEALTH_CLAIM   → piece note P3 (D)
//   6 redeem (D)          OP_CDP_CLOSE       → the LP shares, released to D (D holds A's position key, passed on
//                                               with the piece as the README describes)
//
// The note tree, the lock tree and the CDP-position tree are replayed here exactly as the pool builds them (a fresh
// pool in the test harness), so every spend proves membership against a root the pool really has. Each op is built
// with Tacit's own dapp modules, the way Tacit's fixture generators build them (tests/gen-confidential-*-fixture.mjs,
// tests/gen-cxfer-fullop-fixture.mjs, tests/confidential-cdp-op.mjs @ 71237ff), with deterministic keys.
//
// Run from the Tacit repo's tests/ folder (it imports ../node_modules and ../dapp), with the values
// `forge test --match-test test_lifecycle_inputs -vv` prints:
//   CONTROLLER=0x… COLL_ASSET=0x… ETH_ASSET=0x… CHAIN_BINDING=0x… COLL_VALUE=100000 ETH_VALUE=2000000 \
//     OUT_DIR=…/contracts/fixtures node gen-archive-lifecycle-fixtures.mjs
// then run each op through the matching tools/guest-exec runner (see the README).
import { keccak_256 } from '../node_modules/@noble/hashes/sha3.js';
import * as secp from '../node_modules/@noble/secp256k1/index.js';
import { createHash } from 'node:crypto';
import { writeFileSync } from 'node:fs';
import { G, signSchnorr, SECP_N } from '../dapp/bulletproofs.js';
import { makeConfidentialPool } from '../dapp/confidential-pool.js';
import { makeConfidentialCdp } from '../dapp/confidential-cdp.js';
import { makeConfidentialTransfer } from '../dapp/confidential-transfer.js';
import { makeConfidentialOtc } from '../dapp/confidential-otc.js';
import { makeConfidentialStealth } from '../dapp/confidential-stealth.js';

const sha256 = (b) => new Uint8Array(createHash('sha256').update(Buffer.from(b)).digest());
const keccak256 = (b) => keccak_256(b);
const pool = makeConfidentialPool({ secp, keccak256, sha256 });
const cdp = makeConfidentialCdp({ keccak256, pool, signSchnorr });
const ct = makeConfidentialTransfer({ keccak256 });
const otcMod = makeConfidentialOtc({ keccak256, pool });
const stealth = makeConfidentialStealth({ keccak256, secp, signSchnorr, curveOrder: SECP_N, pool, transfer: ct });

const beHex = (n) => '0x' + BigInt(n).toString(16).padStart(64, '0');
const hx = (b) => '0x' + Buffer.from(b).toString('hex');
const hexToBytes = (h) => Uint8Array.from(Buffer.from(String(h).replace(/^0x/, ''), 'hex'));
const ptHex = (P) => hx(P.toRawBytes(true));
const xy = (P) => { const a = P.toAffine(); return { cx: beHex(a.x), cy: beHex(a.y) }; };
const need = (k) => { if (!process.env[k]) throw new Error(`set ${k}`); return process.env[k]; };

// The mint's keys, exactly as tools/gen-archive-wrap-mint-fixture.mjs derives them.
const detMint = (tag) => BigInt(hx(keccak_256(new TextEncoder().encode('archive-wrap-mint-' + tag)))) % (2n ** 250n);
// Everyone else's keys for the rest of the life.
const det = (tag) => (BigInt(hx(keccak_256(new TextEncoder().encode('archive-lifecycle-' + tag)))) % SECP_N) || 1n;

const CONTROLLER = need('CONTROLLER').toLowerCase();
const COLL_ASSET = need('COLL_ASSET');
const ETH_ASSET = need('ETH_ASSET');
const CHAIN_BINDING = need('CHAIN_BINDING');
const COLL_VALUE = BigInt(need('COLL_VALUE'));
const ETH_VALUE = BigInt(need('ETH_VALUE'));
const OUT_DIR = process.env.OUT_DIR || '.';
const ZERO32 = '0x' + '00'.repeat(32);
const PIECE = cdp.debtAssetId(CONTROLLER);
const files = [];
const write = (name, obj) => {
  const p = `${OUT_DIR}/lifecycle_${name}_op.json`;
  writeFileSync(p, JSON.stringify(obj, null, 2) + '\n');
  files.push(p);
  console.log('wrote', p);
};

const notes = new pool.Tree(); // the pool's note tree, replayed
const cdpTree = new pool.Tree(); // its CDP-position tree
const locks = new pool.Tree(); // its lock tree

// ── 0. the mint (already settled by the test from fixtures/wrap_mint_pv.hex): A's piece note + A's position ──
const A_NK = beHex(detMint('piece-nk'));
const A = pool.nkToOwner(A_NK);
const pieceBlindA = detMint('piece');
const P0 = pool.commitXY(1n, beHex(pieceBlindA));
const p0Index = notes.insert(pool.leaf(PIECE, P0.cx, P0.cy, A));
const POSITION_PRIV = detMint('position-owner');
const POSITION_OWNER = hx(G.multiply(POSITION_PRIV).toRawBytes(true).slice(1));
const basket = [{ asset: COLL_ASSET, value: COLL_VALUE }];
const positionLeaf = cdp.positionLeaf(CONTROLLER, PIECE, cdp.basketRoot([cdp.basketLeg(COLL_ASSET, COLL_VALUE)]), 1n, ZERO32, POSITION_OWNER, ZERO32);
const posIndex = cdpTree.insert(positionLeaf);

// ── 1. C wraps ETH into a note (C pays for the piece with it in step 3) ──
const C_NK = beHex(det('carol-nk'));
const C = pool.nkToOwner(C_NK);
const wBlind = beHex(det('carol-eth'));
const W = pool.commitXY(ETH_VALUE, wBlind);
const wDepositId = pool.depositId(ETH_ASSET, ETH_VALUE, W.cx, W.cy, C);
{
  const ctx = pool.intentContext('tacit-wrap-intent-v1', CHAIN_BINDING, ETH_ASSET, wDepositId, [[W.cx, W.cy, C]], [ETH_VALUE]);
  const sig = pool.openingSigma(ETH_VALUE, wBlind, ctx, pool.deriveOpeningNonce(wBlind, ctx, 'wrap'));
  if (!pool.verifyOpeningSigma(W.cx, W.cy, ETH_VALUE, sig.R, sig.z, ctx)) throw new Error('wrap sigma self-verify failed');
  write('1_wrap', { op: 'wrap', chainBinding: CHAIN_BINDING, asset: ETH_ASSET, value: ETH_VALUE.toString(), cx: W.cx, cy: W.cy, owner: C,
    sigR: sig.R, sigZ: sig.z, depositCommit: pool.depositCommit(W.cx, W.cy, C), expected: { leaves: [pool.leaf(ETH_ASSET, W.cx, W.cy, C)], depositId: wDepositId } });
}
const wIndex = notes.insert(pool.leaf(ETH_ASSET, W.cx, W.cy, C));

// ── 2. A transfers the piece to B, privately ──
const B_NK = beHex(det('bob-nk'));
const B = pool.nkToOwner(B_NK);
const pieceBlindB = det('bob-piece');
let p1Index, P1;
{
  const t = ct.buildTransfer({ inputs: [{ value: 1n, blinding: pieceBlindA }], outputs: [{ value: 1n, blinding: pieceBlindB, owner: B }], assetId: PIECE, domain: 'transfer' });
  if (!ct.verifyTransfer(t)) throw new Error('transfer self-verify failed');
  const inC = xy(t.inC[0]);
  if (inC.cx !== P0.cx || inC.cy !== P0.cy) throw new Error('transfer input does not open the minted piece note');
  P1 = xy(t.outC[0]);
  const spendRoot = notes.root();
  const { path } = notes.rootAndPath(p0Index);
  write('2_transfer', {
    op: 'transfer', chainBinding: CHAIN_BINDING, spendRoot, asset: PIECE,
    inputs: [{ cx: P0.cx, cy: P0.cy, owner: A, leafIndex: p0Index, path, nk: A_NK, secret: A_NK }],
    outputs: [{ cx: P1.cx, cy: P1.cy, owner: B }],
    rangeProof: hx(t.rangeProof), kernel: { R: ptHex(t.kernel.R), z: beHex(t.kernel.z) },
    expected: { nullifiers: [pool.nativeNullifier(A_NK, pool.leaf(PIECE, P0.cx, P0.cy, A))], leaves: [pool.leaf(PIECE, P1.cx, P1.cy, B)] },
  });
  p1Index = notes.insert(pool.leaf(PIECE, P1.cx, P1.cy, B));
}

// ── 3. B sells the piece to C for ETH_VALUE of cETH, in one private atomic swap ──
const pieceBlindC = det('carol-piece');
let P2, p2Index;
{
  const spendRoot = notes.root();
  const otc = otcMod.buildOtc({
    assetA: PIECE, assetB: ETH_ASSET, vA: 1, vB: Number(ETH_VALUE), chainBinding: CHAIN_BINDING, spendRoot,
    maker: { owner: B, nk: B_NK, inAmount: 1, inR: pieceBlindB, inLeafIndex: p1Index, inPath: notes.rootAndPath(p1Index).path,
             recvR: det('bob-eth'), changeR: null },
    taker: { owner: C, nk: C_NK, inAmount: Number(ETH_VALUE), inR: BigInt(wBlind), inLeafIndex: wIndex, inPath: notes.rootAndPath(wIndex).path,
             recvR: pieceBlindC, changeR: null },
    nonces: { maker: { in: det('m-in-n'), recv: det('m-recv-n'), change: det('m-change-n') },
              taker: { in: det('t-in-n'), recv: det('t-recv-n'), change: det('t-change-n') } },
  });
  const { nullifiers, leaves } = otcMod.verifyOtc(otc, { merkleRootFrom: pool.merkleRootFrom });
  const { feeA: _a, feeB: _b, ...wire } = otcMod.toWireOp(otc);
  write('3_sale', { op: 'otc', ...wire, deadline: Number(otc.deadline ?? 0), expected: { nullifiers, leaves } });
  P2 = pool.commitXY(1n, beHex(pieceBlindC));
  const p2Leaf = pool.leaf(PIECE, P2.cx, P2.cy, C);
  if (!leaves.includes(p2Leaf)) throw new Error('the sale does not give C the piece note expected');
  for (const lf of leaves) { const i = notes.insert(lf); if (lf === p2Leaf) p2Index = i; }
}

// ── 4–5. C gifts the piece to D through a stealth lock; D claims it with the one-time key ──
const D_SPEND_PRIV = beHex(det('dave-spend'));
const D_SPEND_PUB = hx(secp.ProjectivePoint.BASE.multiply(BigInt(D_SPEND_PRIV)).toRawBytes(true));
const { ephemeralPub, ownerPub } = stealth.oneTimeAddress({ recipientSpendPub: D_SPEND_PUB, ephemeralPriv: beHex(det('gift-ephemeral')) });
const { oneTimePriv } = stealth.recoverOneTimeKey({ recipientSpendPriv: D_SPEND_PRIV, ephemeralPub });
const REFUND_PUB = hx(secp.ProjectivePoint.BASE.multiply(det('carol-refund')).toRawBytes(true).slice(1));
const DEADLINE = 2_000_000_000n;
const lBlind = beHex(det('gift-lock'));
let lockLeaf;
{
  const spendRoot = notes.root();
  const nNote = { cx: P2.cx, cy: P2.cy, blinding: beHex(pieceBlindC), leafIndex: p2Index, path: notes.rootAndPath(p2Index).path, secret: C_NK };
  const lock = stealth.buildStealthLock({ chainBinding: CHAIN_BINDING, asset: PIECE, locker: C, refundPub: REFUND_PUB, ownerPub, amount: 1n, deadline: DEADLINE, spendRoot, nNote, lBlinding: lBlind });
  lockLeaf = lock.lockLeaf;
  write('4_gift_lock', {
    op: 'stealthlock', chainBinding: CHAIN_BINDING, spendRoot, asset: PIECE, locker: C, ownerPub, refundPub: REFUND_PUB, deadline: Number(DEADLINE),
    nCx: P2.cx, nCy: P2.cy, nIndex: p2Index, nPath: nNote.path, nk: lock.nk,
    lCx: lock.lCx, lCy: lock.lCy, kernelR: lock.kernelR, kernelZ: lock.kernelZ, inPokR: lock.inPokR, inPokZv: lock.inPokZv, inPokZr: lock.inPokZr,
    expected: { nullifier: pool.nativeNullifier(C_NK, pool.leaf(PIECE, P2.cx, P2.cy, C)), lockLeaf },
  });
}
const lIndex = locks.insert(lockLeaf);
const D_NK = beHex(det('dave-nk'));
const D = pool.nkToOwner(D_NK);
const pieceBlindD = beHex(det('dave-piece'));
let P3, p3Index;
{
  const { cx: lCx, cy: lCy } = pool.commitXY(1n, lBlind);
  const { root: lockSetRoot, path: lPath } = locks.rootAndPath(lIndex);
  const claim = stealth.buildStealthClaim({ chainBinding: CHAIN_BINDING, asset: PIECE, lCx, lCy, ownerPub, amount: 1n, deadline: DEADLINE,
    locker: REFUND_PUB, lBlinding: lBlind, lockSetRoot, lIndex, lPath, oneTimePriv, mOwner: D, fee: 0n, mBlinding: pieceBlindD });
  P3 = { cx: claim.mCx, cy: claim.mCy };
  write('5_gift_claim', {
    op: 'stealthclaim', chainBinding: CHAIN_BINDING, lockSetRoot, asset: PIECE, lCx, lCy, ownerPub, deadline: Number(DEADLINE), locker: REFUND_PUB,
    lIndex, lPath, mCx: claim.mCx, mCy: claim.mCy, mOwner: D, fee: 0, kernelR: claim.kernelR, kernelZ: claim.kernelZ,
    mRange: hx(claim.mRange), ownerSig: claim.ownerSig,
    expected: { lockNullifier: pool.nullifier(lockLeaf), leaves: [pool.leaf(PIECE, claim.mCx, claim.mCy, D)] },
  });
  p3Index = notes.insert(pool.leaf(PIECE, P3.cx, P3.cy, D));
}

// ── 6. D redeems: burns the piece, closes the position with A's position key, takes the LP shares ──
{
  const LP_NK = beHex(det('dave-lp-nk'));
  const op = cdp.buildCdpCloseOp({
    chainBinding: CHAIN_BINDING, controller: CONTROLLER, owner: POSITION_OWNER, ownerPriv: beHex(POSITION_PRIV), debtValue: 1n, nonce: ZERO32,
    rateSnapshot: ZERO32, basket, positionIndex: posIndex, positionPath: cdpTree.rootAndPath(posIndex).path,
    spendRoot: notes.root(), cdpPositionRoot: cdpTree.root(), fee: 0n,
    releaseBlindings: [beHex(det('dave-lp'))], releaseOwners: [pool.nkToOwner(LP_NK)],
    debtNotes: [{ cx: P3.cx, cy: P3.cy, value: 1n, owner: D, blinding: pieceBlindD, nk: D_NK, leafIndex: p3Index, path: notes.rootAndPath(p3Index).path }],
  });
  if (op.debts[0].owner.toLowerCase() !== D.toLowerCase()) throw new Error('redeem burns the wrong note');
  write('6_redeem', { ...op, expected: { positionLeaf, positionNullifier: hx(keccak_256(Buffer.concat([Buffer.from('tacit-cdp-position-v1'), hexToBytes(positionLeaf), Buffer.from('spent')]))),
    released: [pool.leaf(COLL_ASSET, op.legs[0].cx, op.legs[0].cy, pool.nkToOwner(LP_NK))] } });
}
console.log(`notes ${notes.root()} · cdp ${cdpTree.root()} · locks ${locks.root()}`);
