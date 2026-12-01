#!/usr/bin/env node
// OP_WRAP_CDP_MINT witness for an Archive: lock a pending LP-share deposit (made by ConfidentialPool.shieldShares)
// as the piece's collateral and mint its 1-unit note, in ONE proof and ONE settle. This is the mint page's path:
// Tacit's relay proves `wrapcdpmint` (its cBTC-only precheck applies to plain `cdpmint`), and the proof can be made
// before the deposit exists, because the deposit id is fixed by (lp-share id, shares, commit).
//
// Derived from Tacit's tests/gen-confidential-wrapcdpmint-fixture.mjs @ 71237ff, with deterministic keys and the
// controller, collateral asset, chain binding and share count taken from the environment.
//
// Run from the Tacit repo's tests/ folder (it imports ../node_modules and ../dapp):
//   CONTROLLER=0x… COLL_ASSET=0x<lpShareId> CHAIN_BINDING=0x… COLL_VALUE=<shares> OUT=…/wrap_mint_op.json \
//     node gen-archive-wrap-mint-fixture.mjs
// The output also carries `depositCommit` (pass it to shieldShares) and the `depositId` the settle will consume.
import { keccak_256 } from '../node_modules/@noble/hashes/sha3.js';
import * as secp from '../node_modules/@noble/secp256k1/index.js';
import { createHash } from 'node:crypto';
import { writeFileSync } from 'node:fs';
import { G } from '../dapp/bulletproofs.js';
import { makeConfidentialPool } from '../dapp/confidential-pool.js';

const sha256 = (b) => new Uint8Array(createHash('sha256').update(Buffer.from(b)).digest());
const pool = makeConfidentialPool({ secp, keccak256: keccak_256, sha256 });
const beHex = (n) => '0x' + n.toString(16).padStart(64, '0');
const hx = (b) => '0x' + Buffer.from(b).toString('hex');
const hexToBytes = (h) => Uint8Array.from(Buffer.from(String(h).replace(/^0x/, ''), 'hex'));
const det = (tag) => BigInt(hx(keccak_256(new TextEncoder().encode('archive-wrap-mint-' + tag)))) % (2n ** 250n);

const need = (k) => { if (!process.env[k]) throw new Error(`set ${k}`); return process.env[k]; };
const CONTROLLER = need('CONTROLLER').toLowerCase().replace(/^0x/, '');
const CONTROLLER32 = '0x' + '00'.repeat(12) + CONTROLLER;
const COLL_ASSET = need('COLL_ASSET');
const CHAIN_BINDING = need('CHAIN_BINDING');
const COLL_VALUE = BigInt(need('COLL_VALUE')); // LP shares locked behind the piece
const DEBT_VALUE = 1n; // one piece
const FEE = 0n; // self-submitted
const NONCE32 = '0x' + '00'.repeat(32);
const RATE_SNAPSHOT32 = process.env.RATE_SNAPSHOT || NONCE32; // the Archive has no rate; the guest only carries it

// The position owner (published, signs the redeem) and the piece note's spend secret (kept by the holder).
const OWNER = '0x' + Buffer.from(G.multiply(det('position-owner')).toRawBytes(true).slice(1)).toString('hex');
const DEBT_NK = beHex(det('piece-nk'));
const collBlind = det('collateral');
const debtBlind = det('piece');

const coll = pool.commitXY(COLL_VALUE, beHex(collBlind));
const depositCommit = pool.depositCommit(coll.cx, coll.cy, OWNER);
const depId = pool.depositId(COLL_ASSET, COLL_VALUE, coll.cx, coll.cy, OWNER);
const debtAsset = hx(keccak_256(Uint8Array.from([...new TextEncoder().encode('tacit-cdp-debt-v1'), ...hexToBytes('0x' + CONTROLLER)])));
const debt = pool.commitXY(DEBT_VALUE - FEE, beHex(debtBlind));
const debtOwner = pool.nkToOwner(DEBT_NK);

const collCtx = pool.intentContext('tacit-wrap-cdp-mint-collateral-v1', CHAIN_BINDING, COLL_ASSET, depId,
  [[coll.cx, coll.cy, OWNER], [CONTROLLER32, NONCE32, OWNER], [RATE_SNAPSHOT32, NONCE32, OWNER], [debt.cx, debt.cy, debtOwner]],
  [COLL_VALUE, DEBT_VALUE, FEE, 1n]);
const collSig = pool.openingSigma(COLL_VALUE, beHex(collBlind), collCtx, pool.deriveOpeningNonce(beHex(collBlind), collCtx, 'wrap'));
if (!pool.verifyOpeningSigma(coll.cx, coll.cy, COLL_VALUE, collSig.R, collSig.z, collCtx)) throw new Error('collateral sigma self-verify failed');

const debtCtx = pool.intentContext('tacit-cdp-mint-debt-v1', CHAIN_BINDING, debtAsset, NONCE32,
  [[debt.cx, debt.cy, debtOwner], [CONTROLLER32, NONCE32, OWNER], [RATE_SNAPSHOT32, NONCE32, OWNER]], [DEBT_VALUE, FEE]);
const debtSig = pool.openingSigma(DEBT_VALUE - FEE, beHex(debtBlind), debtCtx, pool.deriveOpeningNonce(beHex(debtBlind), debtCtx, 'cdp-debt'));
if (!pool.verifyOpeningSigma(debt.cx, debt.cy, DEBT_VALUE - FEE, debtSig.R, debtSig.z, debtCtx)) throw new Error('piece sigma self-verify failed');

const fixture = {
  op: 'wrapcdpmint',
  chainBinding: CHAIN_BINDING,
  controller: '0x' + CONTROLLER, owner: OWNER,
  debtValue: Number(DEBT_VALUE),
  nonce: NONCE32,
  rateSnapshot: RATE_SNAPSHOT32,
  legs: [{ asset: COLL_ASSET, value: Number(COLL_VALUE), cx: coll.cx, cy: coll.cy, sigR: collSig.R, sigZ: collSig.z }],
  fee: Number(FEE),
  debt: { cx: debt.cx, cy: debt.cy, debtOwner, sigR: debtSig.R, sigZ: debtSig.z },
  debtAsset, depositCommit, depositId: depId,
};
const out = process.env.OUT || 'wrap_mint_op.json';
writeFileSync(out, JSON.stringify(fixture, null, 2) + '\n');
console.log('wrote', out, `(${COLL_VALUE} LP shares → 1 piece; deposit ${depId})`);
