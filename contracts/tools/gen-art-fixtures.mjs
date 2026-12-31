#!/usr/bin/env node
// The two witnesses of CDP-TO-ART.md's worked example, for a ShieldedEdition backed by ETH:
//
//   art_1_mint     OP_WRAP_CDP_MINT   an ETH deposit (ConfidentialPool.wrap) → a position + the 1-unit artwork note
//   art_2_redeem   OP_CDP_CLOSE       the artwork note is burned → the position closes, the ETH comes back as a note
//
// Built with Tacit's own dapp modules, the way its fixture generators are (@ 71237ff).
// Read it as the shortest description of what a mint page has to build. The keys are derived from fixed text so the
// output is reproducible: a real page must make them at random and keep them on the collector's device.
//
// Run from the Tacit repo's tests/ folder (it imports ../node_modules and ../dapp), with the values
// `forge test --match-contract ArtInsteadOfALoan --match-test test_fixture_inputs -vv` prints:
//   CONTROLLER=0x… CHAIN_BINDING=0x… OUT_DIR=…/contracts/fixtures node gen-art-fixtures.mjs
// then: OP_FILE=…/art_1_mint_op.json   PV_OUT=…/art_1_mint_pv.hex   ./target/release/wrap_mint
//       OP_FILE=…/art_2_redeem_op.json PV_OUT=…/art_2_redeem_pv.hex ./target/release/cdp_close
import { keccak_256 } from '../node_modules/@noble/hashes/sha3.js';
import * as secp from '../node_modules/@noble/secp256k1/index.js';
import { createHash } from 'node:crypto';
import { writeFileSync } from 'node:fs';
import { G, signSchnorr, SECP_N } from '../dapp/bulletproofs.js';
import { makeConfidentialPool } from '../dapp/confidential-pool.js';
import { makeConfidentialCdp } from '../dapp/confidential-cdp.js';

const sha256 = (b) => new Uint8Array(createHash('sha256').update(Buffer.from(b)).digest());
const keccak256 = (b) => keccak_256(b);
const pool = makeConfidentialPool({ secp, keccak256, sha256 });
const cdp = makeConfidentialCdp({ keccak256, pool, signSchnorr });

const beHex = (n) => '0x' + BigInt(n).toString(16).padStart(64, '0');
const hx = (b) => '0x' + Buffer.from(b).toString('hex');
const det = (tag) => (BigInt(hx(keccak_256(new TextEncoder().encode('cdp-to-art-' + tag)))) % SECP_N) || 1n;
const need = (k) => { if (!process.env[k]) throw new Error(`set ${k}`); return process.env[k]; };

const CONTROLLER = need('CONTROLLER').toLowerCase(); // the artwork's contract
const CHAIN_BINDING = need('CHAIN_BINDING'); // keccak256(chainId ‖ pool)
const BACKING_ASSET = process.env.BACKING_ASSET || '0x3cba71e1114af183cdeacc6b8457a474d17529fd28704480ca799d0d03126f34'; // ETH
const BACKING = BigInt(process.env.BACKING || 1_000_000); // 0.01 ETH
const OUT_DIR = process.env.OUT_DIR || '.';
const ZERO32 = '0x' + '00'.repeat(32);
const CONTROLLER32 = '0x' + '00'.repeat(12) + CONTROLLER.slice(2);
const write = (name, obj) => { writeFileSync(`${OUT_DIR}/${name}_op.json`, JSON.stringify(obj, null, 2) + '\n'); console.log('wrote', name); };

// What the collector keeps. To redeem you need all of it: the artwork note's secret and blinding, AND the position key.
const POSITION_KEY = det('position-key'); // public half goes onchain; the private half signs the redeem
const NK = beHex(det('art-secret')); // spends the artwork note
const artBlinding = beHex(det('art-blinding'));
const depositBlinding = beHex(det('deposit-blinding'));

const POSITION_OWNER = hx(G.multiply(POSITION_KEY).toRawBytes(true).slice(1));
const HOLDER = pool.nkToOwner(NK);
const ART = cdp.debtAssetId(CONTROLLER); // keccak256("tacit-cdp-debt-v1" ‖ contract): the "debt" asset IS the artwork
const UNITS = 1n;
const FEE = 0n; // a relay fee would come out of the one unit, so the collector sends the settle

// ── 1. mint ──
const dep = pool.commitXY(BACKING, depositBlinding);
const depositId = pool.depositId(BACKING_ASSET, BACKING, dep.cx, dep.cy, POSITION_OWNER);
const art = pool.commitXY(UNITS - FEE, artBlinding);

// The collateral signature binds the exact artwork note, so nobody relaying it can swap in a note of their own.
const depCtx = pool.intentContext('tacit-wrap-cdp-mint-collateral-v1', CHAIN_BINDING, BACKING_ASSET, depositId,
  [[dep.cx, dep.cy, POSITION_OWNER], [CONTROLLER32, ZERO32, POSITION_OWNER], [ZERO32, ZERO32, POSITION_OWNER], [art.cx, art.cy, HOLDER]],
  [BACKING, UNITS, FEE, 1n]);
const depSig = pool.openingSigma(BACKING, depositBlinding, depCtx, pool.deriveOpeningNonce(depositBlinding, depCtx, 'wrap'));
const artCtx = pool.intentContext('tacit-cdp-mint-debt-v1', CHAIN_BINDING, ART, ZERO32,
  [[art.cx, art.cy, HOLDER], [CONTROLLER32, ZERO32, POSITION_OWNER], [ZERO32, ZERO32, POSITION_OWNER]], [UNITS, FEE]);
const artSig = pool.openingSigma(UNITS - FEE, artBlinding, artCtx, pool.deriveOpeningNonce(artBlinding, artCtx, 'cdp-debt'));

write('art_1_mint', {
  op: 'wrapcdpmint', chainBinding: CHAIN_BINDING, controller: CONTROLLER, owner: POSITION_OWNER,
  debtValue: Number(UNITS), nonce: ZERO32, rateSnapshot: ZERO32, // no interest, so no rate
  legs: [{ asset: BACKING_ASSET, value: Number(BACKING), cx: dep.cx, cy: dep.cy, sigR: depSig.R, sigZ: depSig.z }],
  fee: Number(FEE), debt: { cx: art.cx, cy: art.cy, debtOwner: HOLDER, sigR: artSig.R, sigZ: artSig.z },
  debtAsset: ART, depositCommit: pool.depositCommit(dep.cx, dep.cy, POSITION_OWNER), depositId,
});

// ── 2. redeem ── (the pool's two trees, replayed: this example is the first thing in a fresh pool)
const notes = new pool.Tree(), positions = new pool.Tree();
const artIndex = notes.insert(pool.leaf(ART, art.cx, art.cy, HOLDER));
const positionLeaf = cdp.positionLeaf(CONTROLLER, ART, cdp.basketRoot([cdp.basketLeg(BACKING_ASSET, BACKING)]), UNITS, ZERO32, POSITION_OWNER, ZERO32);
const positionIndex = positions.insert(positionLeaf);
const ETH_OWNER = pool.nkToOwner(beHex(det('returned-eth-secret')));
const close = cdp.buildCdpCloseOp({
  chainBinding: CHAIN_BINDING, controller: CONTROLLER, owner: POSITION_OWNER, ownerPriv: beHex(POSITION_KEY),
  debtValue: UNITS, nonce: ZERO32, rateSnapshot: ZERO32, basket: [{ asset: BACKING_ASSET, value: BACKING }],
  positionIndex, positionPath: positions.rootAndPath(positionIndex).path,
  spendRoot: notes.root(), cdpPositionRoot: positions.root(), fee: 0n,
  releaseBlindings: [beHex(det('returned-eth-blinding'))], releaseOwners: [ETH_OWNER],
  debtNotes: [{ cx: art.cx, cy: art.cy, value: UNITS, owner: HOLDER, blinding: artBlinding, nk: NK, leafIndex: artIndex, path: notes.rootAndPath(artIndex).path }],
});
write('art_2_redeem', { ...close, expected: { positionLeaf, released: [pool.leaf(BACKING_ASSET, close.legs[0].cx, close.legs[0].cy, ETH_OWNER)] } });
