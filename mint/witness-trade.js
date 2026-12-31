// WIT trading on Tacit's confidential pool, for the WITNESS site: seed the WIT/tETH pool, buy WIT with ETH, find the
// WIT and tETH notes a wallet holds, sell WIT, and take tETH back out as ETH. Every step is built the way Tacit's own app
// builds it (dapp/confidential-pool-ux.js and dapp/confidential-swap-coordinator.js @ upstream HEAD 122da90; the live
// program vkey is unchanged since 71237ff), from Tacit's own primitives in vendor/tacit/ (71237ff, unmodified) and
// vendor/tacit-trade/ (122da90, unmodified). This file only constructs them. It submits nothing by itself: each builder
// returns the wallet transactions to send and the relay job; `submit` hands a job to the relay when the page asks.
//
// WHY BUY AND SELL USE OP_SWAP, NOT WRAPSWAP OR ROUTE. The WIT/tETH pool is a fee-switch pool: it was created with
// createPair(tETH, WIT, 200, 0x02, SKIM_X, 5000), so its id is the 6-argument keccak(lo‖hi‖fee‖recipient33‖pfBps)
// (0x5980…394f), not keccak(lo‖hi‖fee) (0x556d…0f3f). Upstream's one-click OP_WRAP_SWAP refuses it ("protocolFeeBps MUST
// be 0 — the guest sends fee-switch pools down OP_SWAP instead", contracts/sp1/confidential/harnesses/exec-wrapswap.rs),
// and OP_SWAP_ROUTE's hops carry no protocol-fee fields (exec-route.rs, dapp/sp1-stdin.js `route`), so a route can only
// name the 3-argument pool, which does not exist. OP_SWAP (exec-swap.rs) reads protocolFeeBps + the 33-byte recipient and
// derives the 6-argument id, so a buy is a wrap (OP_WRAP: ETH → a tETH note) and then an OP_SWAP of that note, and a sell
// is an OP_SWAP of a WIT note and then an unwrap. `buy({ mode: 'wrapswap' })` still builds upstream's buildWrapSwap for a
// no-skim market (protocolFeeBps 0), and refuses this one. OP_WRAP_LP (the seed) does read the protocol-fee fields.
//
// CHAIN BINDING. The pool's CHAIN_BINDING is keccak(chainid=1 ‖ pool), fixed at deploy, and every op must carry it. So ops
// always bind chain 1 (`bindChainId`, default 1), whatever `chainId` says: `chainId` is the chain the wallet sends on
// (the txs carry it), which on a local fork of mainnet is the fork's own id. Binding the fork's id would make every proof
// fail on the forked pool.
import { secp, keccak_256, sha256, hmac, bytesToHex, hexToBytes } from './vendor/tacit/vendor/tacit-deps.min.js';
import { makeConfidentialPool } from './vendor/tacit/confidential-pool.js';
import { makeConfidentialMemo } from './vendor/tacit/confidential-memo.js';
import { makeRecoveryGuard } from './vendor/tacit/confidential-recovery-guard.js';
import { makeConfidentialRelay } from './vendor/tacit/confidential-relay.js';
import { makeConfidentialTransfer } from './vendor/tacit/confidential-transfer.js';
import { deriveOutputKeys } from './vendor/tacit/confidential-recovery.js';
import { SECP_N } from './vendor/tacit/bulletproofs.js';
import { randomScalar } from './vendor/tacit/bulletproofs-plus.js';
import { makeConfidentialSwap, solveClearing, clearingPriceBperA } from './vendor/tacit-trade/confidential-swap.js';
import { makeConfidentialLp } from './vendor/tacit-trade/confidential-lp.js';

const hex = (b) => bytesToHex(b);
const strip = (h) => String(h).replace(/^0x/, '');
const lc = (h) => String(h).toLowerCase();
const ZERO32 = '0x' + '00'.repeat(32);
const ZERO_RCPT_HEX = '0x' + '00'.repeat(33);
const U64_MAX = (1n << 64n) - 1n;
const JSON_MAX = BigInt(Number.MAX_SAFE_INTEGER); // the relay job's op carries amounts as JSON numbers
const SEALED_MEMO_BYTES = 169; // sealOwn's memo for one output (guard.sealMemosForOutputs), the same for every value
const word = (v) => (typeof v === 'bigint' ? v.toString(16) : strip(v)).padStart(64, '0');
const beHex = (n) => '0x' + BigInt(n).toString(16).padStart(64, '0');
const selector = (sig) => hex(keccak_256(new TextEncoder().encode(sig))).slice(0, 8);
const topic = (sig) => '0x' + hex(keccak_256(new TextEncoder().encode(sig)));

/// The live WITNESS market (Ethereum mainnet). Pool values are 8-decimal units; both underlyings are 18-decimal, so
/// unitScale is 1e10 on both sides (ConfidentialPool.assets(): tETH underlying 0x0, WIT pool-minted, read 2026-12-12).
export const WITNESS_MARKET = Object.freeze({
  poolId: '0x5980d8247a7f0cb7019b8e2227e3275ebc6c75260c6a32e9632ccd1a7b2b394f',
  ethAsset: '0x3cba71e1114af183cdeacc6b8457a474d17529fd28704480ca799d0d03126f34', // tETH, the pool's assetA (lower id)
  witAsset: '0xc55f302823220160c6a5fa345e6e211bc1add2edf30e8a090c63d813d2b9ff39', // WIT, assetB
  witToken: '0xFBA0c16c438153bAf330fB080903e8b34F7f84F9',
  feeBps: 200,
  protocolFeeBps: 5000,
  // createPair's (rcptPrefix ‖ rcptX): the artist's Tacit account key (contracts/LAUNCH-RUNBOOK.md, SKIM_PREFIX/SKIM_X).
  protocolFeeRecipient: '0x02bc4644b1e0076fc5900416f3790e660bcaf3832144bc409f02531bfe8a063189',
  ethUnitScale: 10n ** 10n,
  witUnitScale: 10n ** 10n,
  // WIT is pool-minted (registerMinted): wrap() burns the caller's WIT itself (Witness.burn is MINTER-only), so no
  // approve is needed. An escrow-backed token would need approve(pool, amount) first.
  witPoolMinted: true,
});

// RELAY FEES. Every job the page hands Tacit's relay to settle pays its own way, so WIT trading never draws on the relay's
// free daily allowance (shared by every Tacit user; see contracts/WITNESS-SPEC.md §17):
//  - a deposit tips through Tacit's WrapTipForwarder (contracts/src/WrapTipForwarder.sol): one tx wraps the ETH into the
//    pool at the note's commit and pays the tip to the relay. The relay reads the WrappedWithTip log from the deposit tx
//    (worker/src/index.js wrapTipPaid) and counts the tip if it is at least half its own quote at settle time.
//  - a swap order carries `fee` (in its input asset), taken from its input before the swap (confidential-swap.js
//    buildIntent: swapIn = amountIn - fee). One batched swap is one relay job, so its orders share one settle floor.
//  - a relayed take-out carries `fee` in tETH, carved from the note.
// The forwarder wraps only the pool's native-ETH asset (its ASSET_ID, read on chain 2026-12-13: tETH 0x3cba…6f34, POOL the
// live pool). The tip goes to an address Tacit's relay counts: its ops multisig is always counted; the splitter is what
// Tacit's own page pays. The quote must name one of these two or nothing is built (as Tacit's own page refuses).
export const WRAP_TIP_FORWARDER = '0x000000D218B03db5837943b0b05DeA2965AE956e';
export const TIP_RECIPIENTS = Object.freeze(['0x006CD14F36F65eCbB29b2519cCBe63A0DC8549F2', '0xf5eBBE5Db610F64D29A0dC5e9534074Af12834F9']);
/// Tacit's settle program refuses a relay fee that is not on its coarse ladder: at most two significant digits (d x 10^k,
/// d in 1..99), so a fee cannot fingerprint who paid it ("relay fee must be on the coarse ladder", found on the local
/// mainnet copy 2026-12-13; dapp/crossout-ux.js feeLadder). `onFeeLadder` checks; `feeLadderUp` rounds up onto it.
export const onFeeLadder = (v) => { let x = BigInt(v); if (x < 0n) return false; while (x >= 100n) { if (x % 10n !== 0n) return false; x /= 10n; } return true; };
export function feeLadderUp(v) {
  const x = BigInt(v);
  if (x < 0n) throw new Error('fee: negative');
  if (x <= 99n) return x;
  let s = 1n;
  while (x / s >= 100n) s *= 10n;
  return ((x + s - 1n) / s) * s; // ceil to two significant digits (100 x s is 1 x 10s: still on the ladder)
}
export const TIP_FORWARDER_POOL = '0x000000000Ed1eabD231Be41d93b719056F7febFC'; // WrapTipForwarder.POOL()
export const TIP_FORWARDER_ASSET = '0x3cba71e1114af183cdeacc6b8457a474d17529fd28704480ca799d0d03126f34'; // WrapTipForwarder.ASSET_ID() (tETH)
export const T_WRAPPED_WITH_TIP = topic('WrappedWithTip(bytes32,uint256,uint256,address)');
export const T_WRAP = topic('Wrap(bytes32,bytes32,uint256)');
export const T_LEAVES = topic('LeavesInserted(uint256,bytes32[],bytes[])');
export const NULLIFIER_SLOT = 70; // ConfidentialPool.nullifierSpent (tacit-lite.js NULLIFIER_SLOT)

export function makeWitnessTrade({ chainId = 1, pool: poolAddress, relayBase, rpc, fetchImpl, market = WITNESS_MARKET, bindChainId = 1, logSpan = 2000 } = {}) {
  if (!/^0x[0-9a-fA-F]{40}$/.test(String(poolAddress || ''))) throw new Error('witness-trade: pool must be an address');
  const M = { ...WITNESS_MARKET, ...market };
  const pool = makeConfidentialPool({ secp, keccak256: keccak_256, sha256 });
  const memo = makeConfidentialMemo({ secp, sha256, keccak256: keccak_256 });
  const ct = makeConfidentialTransfer({ keccak256: keccak_256 });
  const swap = makeConfidentialSwap({ keccak256: keccak_256, pool });
  const lp = makeConfidentialLp({ keccak256: keccak_256, pool, kernelSign: (a) => ct.kernelSign(a), rangeProve: (...a) => ct.rangeProve(...a) });
  const ownKeys = new Map();
  const guard = makeRecoveryGuard({ memo, openKeyFor: (pub) => ownKeys.get(lc(pub)) || null });
  let relay = null; // built on first submit, so constructing this module never needs a fetch
  const relayOf = () => relay || (relay = makeConfidentialRelay({ base: relayBase, others: [], fetchImpl: fetchImpl || globalThis.fetch.bind(globalThis), guard }));
  const freshEph = () => randomScalar();

  // The market's two assets in the pool's canonical order, and its pool id, checked against what createPair made.
  const [assetA, assetB] = BigInt(M.ethAsset) < BigInt(M.witAsset) ? [M.ethAsset, M.witAsset] : [M.witAsset, M.ethAsset];
  const pid = lp.poolIdWithProtocolFee(assetA, assetB, M.feeBps, M.protocolFeeBps ? M.protocolFeeRecipient : ZERO_RCPT_HEX, M.protocolFeeBps);
  if (lc(pid) !== lc(M.poolId)) throw new Error(`witness-trade: the market's fields give pool ${pid}, not ${M.poolId}`);
  const lpAsset = lp.lpShareId(pid);
  const unitScaleOf = (asset) => (lc(asset) === lc(M.ethAsset) ? BigInt(M.ethUnitScale) : lc(asset) === lc(M.witAsset) ? BigInt(M.witUnitScale) : null);
  const protoFields = () => ({ protocolFeeBps: Number(M.protocolFeeBps), protocolFeeRecipient: M.protocolFeeBps ? M.protocolFeeRecipient : ZERO_RCPT_HEX });

  // ── chain reads ──
  const call = typeof rpc === 'function' ? rpc
    : rpc && typeof rpc.call === 'function' ? (m, p) => rpc.call(m, p)
      : typeof rpc === 'string' ? jsonRpc(rpc, fetchImpl) : null;
  const need = () => { if (!call) throw new Error('witness-trade: no rpc given for chain reads'); return call; };
  const ethCall = (to, data) => need()('eth_call', [{ to, data }, 'latest']);

  /// ConfidentialPool.pools(poolId) → the pool's state, or null when the slot is not created. (pool-ux poolReserves)
  async function readPool() {
    const h = strip(await ethCall(poolAddress, '0x' + selector('pools(bytes32)') + word(M.poolId)));
    if (h.length < 64 * 7) return null;
    const w = (i) => BigInt('0x' + h.slice(i * 64, i * 64 + 64));
    if (w(0) === 0n) return null;
    return { init: true, assetA: '0x' + h.slice(64, 128), assetB: '0x' + h.slice(128, 192), reserveA: w(3), reserveB: w(4), feeBps: Number(w(5)), totalShares: w(6) };
  }
  /// ConfidentialPool.assets(assetId).poolMinted: whether wrap() burns the token (no approve) or escrows it (approve first).
  async function poolMinted(asset) {
    const h = strip(await ethCall(poolAddress, '0x' + selector('assets(bytes32)') + word(asset)));
    return BigInt('0x' + (h.slice(4 * 64, 5 * 64) || '0')) !== 0n;
  }
  const reservesOr = async (r) => r || readPool();

  // ── keys (pool-ux identity / chainBindingHex / deriveOutput, as tacit-lite.js has them) ──
  function identity(walletPriv) {
    const priv = walletPriv instanceof Uint8Array ? walletPriv : hexToBytes(strip(walletPriv).padStart(64, '0'));
    const pub = secp.getPublicKey(priv, true);
    ownKeys.set('0x' + hex(pub), '0x' + hex(priv));
    const tag = new TextEncoder().encode('tacit-evm-cnote-secret-v1');
    const buf = new Uint8Array(priv.length + tag.length); buf.set(priv); buf.set(tag, priv.length);
    const secret = '0x' + hex(keccak_256(buf));
    return { priv, pubHex: '0x' + hex(pub), owner: pool.nkToOwner(secret), secret };
  }
  function chainBindingHex() {
    const cid = BigInt(bindChainId).toString(16).padStart(64, '0');
    return '0x' + hex(keccak_256(hexToBytes(cid + strip(poolAddress).toLowerCase().padStart(40, '0'))));
  }
  const deriveOutput = (walletPriv, anchor, role, index = 0) => deriveOutputKeys({ hmac, sha256, curveOrder: SECP_N }, walletPriv, anchor, role, index);
  /// pool-ux _noteAnchor: a spent note's nullifier anchors the keys of what spending it makes (route/swap outputs).
  const noteAnchor = (n) => pool.nativeNu(n.owner, n.secret, pool.leaf(n.asset, n.cx, n.cy, n.owner));
  const noteFacts = (n) => { const leaf = pool.leaf(n.asset, n.cx, n.cy, n.owner); return { leaf, nullifier: pool.nativeNu(n.owner, n.secret, leaf) }; };

  // ── wallet calldata ──
  const wrapCalldata = (asset, amountWei, commit) => '0x' + selector('wrap(bytes32,uint256,bytes32)') + word(asset) + word(BigInt(amountWei)) + word(commit);
  const approveCalldata = (spender, amount) => '0x' + selector('approve(address,uint256)') + word(strip(spender).toLowerCase()) + word(BigInt(amount));
  const wrapTx = (asset, amountWei, commit, label) => ({ chainId: Number(chainId), to: poolAddress, value: lc(asset) === lc(M.ethAsset) ? BigInt(amountWei) : 0n, data: wrapCalldata(asset, amountWei, commit), label })
  /// WrapTipForwarder.wrapWithTip(commit, amount, tipRecipient), value = amount + tip: the same pending deposit as
  /// pool.wrap(tETH, amount, commit), plus the relay's tip, in one tx.
  const tippedWrapCalldata = (amountWei, commit, tipRecipient) => '0x' + selector('wrapWithTip(bytes32,uint256,address)') + word(commit) + word(BigInt(amountWei)) + word(strip(tipRecipient).toLowerCase());
  function tippedWrapTx(amountWei, commit, tip, tipRecipient, label) {
    const t = BigInt(tip);
    if (t <= 0n) throw new Error('wrap: a tipped deposit needs a tip above zero');
    if (!TIP_RECIPIENTS.some((a) => lc(a) === lc(tipRecipient))) throw new Error('wrap: the tip must go to an address Tacit\'s relay counts');
    if (lc(poolAddress) !== lc(TIP_FORWARDER_POOL)) throw new Error('wrap: the tip forwarder deposits into the mainnet pool only');
    if (lc(M.ethAsset) !== lc(TIP_FORWARDER_ASSET)) throw new Error('wrap: the tip forwarder deposits tETH only, and this market\'s ETH asset is not tETH');
    return { chainId: Number(chainId), to: WRAP_TIP_FORWARDER, value: BigInt(amountWei) + t, data: tippedWrapCalldata(amountWei, commit, tipRecipient), label, tip: t };
  };

  /// The first wrap index this wallet has not used for `asset` (pool-ux nextWrapIndex): an index whose deposit id, at any
  /// amount ever wrapped of the asset, is among the pool's Wrap events is taken. Reusing one would re-derive the same note.
  async function nextWrapIndex({ walletPriv, asset = M.ethAsset, fromBlock = 0, toBlock = 'latest', events = null, reserved = [] } = {}) {
    const id = identity(walletPriv);
    const scale = unitScaleOf(asset);
    const logs = events || await getLogs({ topics: [T_WRAP, null, '0x' + word(asset)], fromBlock, toBlock });
    const ids = new Set(), values = new Set();
    for (const l of logs) {
      const depositId = l.depositId || l.topics?.[1];
      const amount = l.amount != null ? BigInt(l.amount) : BigInt(l.data);
      ids.add(lc(depositId));
      if (amount % scale === 0n) values.add(amount / scale);
    }
    const taken = new Set(reserved.map(Number));
    for (let i = 0; ; i++) {
      if (taken.has(i)) continue;
      const { secret, blinding } = pool.deriveNote(id.priv, asset, i);
      const owner = pool.nkToOwner(secret), bl = beHex(blinding);
      const used = [...values].some((v) => { const { cx, cy } = pool.commitXY(v, bl); return ids.has(lc(pool.depositId(asset, v, cx, cy, owner))); });
      if (!used) return i;
    }
  }

  // pool-ux _depositLeg: one public deposit, keyed by the wallet's wrap index for the asset.
  function depositLeg(id, asset, amountWei, index) {
    const scale = unitScaleOf(asset);
    if (scale == null) throw new Error(`witness-trade: ${asset} is not one of this market's assets`);
    const deposit = BigInt(amountWei);
    if (deposit <= 0n || deposit % scale !== 0n) throw new Error(`witness-trade: amount ${deposit} is not a positive multiple of ${scale} wei (the pool's unit)`);
    const value = deposit / scale;
    if (value > U64_MAX) throw new Error('witness-trade: value exceeds u64');
    if (!Number.isInteger(Number(index)) || Number(index) < 0) throw new Error('witness-trade: a wrap index is required (nextWrapIndex)');
    const { secret, blinding: bn } = pool.deriveNote(id.priv, asset, Number(index));
    const owner = pool.nkToOwner(secret);
    const blinding = beHex(bn);
    const { cx, cy } = pool.commitXY(value, blinding);
    return { asset, deposit, value, secret, blinding, cx, cy, owner, index: Number(index), commit: pool.depositCommit(cx, cy, owner), depositId: pool.depositId(asset, value, cx, cy, owner) };
  }
  function sealOwn(walletPriv, outputs, leaves) {
    const memos = guard.sealMemosForOutputs({ outputs, ephRand: freshEph });
    guard.assertOutputsRecoverable({ leaves, outputs, memos });
    return memos;
  }
  const noteOut = (o, leaf) => ({ asset: o.asset, value: BigInt(o.value), blinding: o.blinding, secret: o.secret, owner: o.owner, cx: o.cx, cy: o.cy, leaf, nullifier: pool.nativeNu(o.owner, o.secret, leaf) });

  // ── quotes ──
  function quoteDir(inAsset, value, reserves, { fee = 0n, slippageBps = 100, minOut = null } = {}) {
    if (!reserves) throw new Error('witness-trade: the pool is not created');
    const rA = BigInt(reserves.reserveA), rB = BigInt(reserves.reserveB);
    if (!(rA > 0n && rB > 0n)) throw new Error('witness-trade: the pool has no liquidity yet (seed it first)');
    const v = BigInt(value), f = BigInt(fee);
    if (!(f < v)) throw new Error('witness-trade: fee >= input');
    if (!onFeeLadder(f)) throw new Error(`witness-trade: fee ${f} is off the settle program's ladder (at most 2 significant digits)`);
    const swapIn = v - f;
    const aToB = lc(inAsset) === lc(assetA);
    const [rIn, rOut] = aToB ? [rA, rB] : [rB, rA];
    const formula = pool.getAmountOut(swapIn, rIn, rOut, M.feeBps); // pool-ux _route.getAmountOut (same formula)
    // What the OP_SWAP will actually pay: the swap coordinator's fee-clearing price for a batch of one, then clearOut.
    const { priceNum, priceDen } = clearingPriceBperA(solveClearing(aToB ? swapIn : 0n, aToB ? 0n : swapIn, rA, rB, M.feeBps));
    const { amountOut } = swap.clearOut(aToB ? 'A->B' : 'B->A', swapIn, priceNum, priceDen);
    const floor = minOut != null ? BigInt(minOut) : (amountOut * (10000n - BigInt(slippageBps))) / 10000n;
    return { inAsset, outAsset: aToB ? assetB : assetA, value: v, fee: f, swapIn, amountOut, getAmountOut: formula, priceNum, priceDen, minOut: floor, reserveA: rA, reserveB: rB, feeBps: M.feeBps };
  }
  /// What `amountWei` of ETH buys now (pool units of WIT), and the least the buyer takes at `slippageBps`.
  async function quoteBuy({ amountWei, reserves = null, fee = 0n, slippageBps = 100, minOut = null } = {}) {
    const scale = BigInt(M.ethUnitScale), w = BigInt(amountWei);
    if (w <= 0n || w % scale !== 0n) throw new Error(`witness-trade: amount must be a positive multiple of ${scale} wei`);
    const q = quoteDir(M.ethAsset, w / scale, await reservesOr(reserves), { fee, slippageBps, minOut });
    return { ...q, amountWei: w, outWei: q.amountOut * BigInt(M.witUnitScale) };
  }
  /// What `value` pool units of WIT sell for now (pool units of tETH).
  async function quoteSell({ value, reserves = null, fee = 0n, slippageBps = 100, minOut = null } = {}) {
    const q = quoteDir(M.witAsset, value, await reservesOr(reserves), { fee, slippageBps, minOut });
    return { ...q, outWei: q.amountOut * BigInt(M.ethUnitScale) };
  }

  // ── 1. seed: both deposits straight into liquidity (pool-ux _wrapLpOnce, OP_WRAP_LP = 32) ──
  const LP_MAX_DONATION_BPS = 50n;
  function assertLpInRatio({ addA, addB, reserveA, reserveB, sharesPre, maxDonationBps = LP_MAX_DONATION_BPS }) { // pool-ux assertLpInRatio
    const S = BigInt(sharesPre);
    if (S === 0n) return;
    const a = BigInt(addA), b = BigInt(addB), rA = BigInt(reserveA), rB = BigInt(reserveB);
    const minted = lp.lpAddShares(S, a, b, rA, rB);
    const ceilDiv = (x, y) => (x + y - 1n) / y;
    const lostA = a - ceilDiv(minted * rA, S), lostB = b - ceilDiv(minted * rB, S);
    const over = (lost, add, r) => lost > ceilDiv(r, S) && lost * 10000n > add * BigInt(maxDonationBps);
    if (over(lostA, a, rA) || over(lostB, b, rB)) throw new Error(`seed: off-ratio contribution (${lostA > 0n ? lostA : 0n} tETH, ${lostB > 0n ? lostB : 0n} WIT units would go to the existing LPs)`);
  }
  /// The artist seeds (or adds to) the pool from plain ETH and public WIT. Returns the wallet txs (two wraps, plus an
  /// approve if WIT were escrow-backed), the relay job (type 'wraplp') that turns both pending deposits into pool
  /// liquidity and one LP-share note, and that note. Send the txs first; the job consumes the two deposits.
  async function seedPool({ walletPriv, ethWei, witWei, ethIndex, witIndex, reserves = null, fee = 0n, deadline = 0n, maxDonationBps, witMinted = null } = {}) {
    const id = identity(walletPriv);
    const legs = [depositLeg(id, M.ethAsset, ethWei, ethIndex), depositLeg(id, M.witAsset, witWei, witIndex)];
    const [A, B] = BigInt(legs[0].asset) < BigInt(legs[1].asset) ? legs : [legs[1], legs[0]];
    const res = await reservesOr(reserves);
    if (!res) throw new Error('seed: the pool slot is not created (createPair first)');
    const rA = BigInt(res.reserveA), rB = BigInt(res.reserveB), sharesPre = BigInt(res.totalShares);
    if (BigInt(fee) >= A.value) throw new Error('seed: fee >= A contribution');
    if (!onFeeLadder(fee)) throw new Error('seed: fee is off the settle program\'s ladder (at most 2 significant digits)');
    const addA = A.value - BigInt(fee);
    assertLpInRatio({ addA, addB: B.value, reserveA: rA, reserveB: rB, sharesPre, maxDonationBps });
    const dShares = sharesPre === 0n ? lp.isqrt(addA * B.value) - lp.MINIMUM_LIQUIDITY : lp.lpAddShares(sharesPre, addA, B.value, rA, rB);
    if (dShares <= 0n) throw new Error('seed: contribution below one share');

    const shareKeys = deriveOutput(walletPriv, A.depositId, 'lpShare', 0);
    const rShares = shareKeys.blindingHex;
    const sC = pool.commitXY(dShares, rShares);
    const cb = chainBindingHex();
    const shareOwner = pool.nkToOwner(shareKeys.nk);
    // Upstream binds _lp.poolId(a, b, fee) here, which for its no-skim pools is this pool id; for a fee-switch pool the
    // id the LP share and the guest bind is the 6-argument one (confidential-lp.js addCtx: poolIdWithProtocolFee).
    const ctx = pool.intentContext('tacit-wrap-lp-v1', cb, assetA, assetB,
      [[A.cx, A.cy, A.owner], [B.cx, B.cy, B.owner], [sC.cx, sC.cy, shareOwner], [lpAsset, pid, shareOwner]],
      [A.value, B.value, dShares, BigInt(deadline), BigInt(fee)]);
    const sigOf = (leg, tag) => pool.openingSigma(leg.value, leg.blinding, ctx, pool.deriveOpeningNonce(leg.blinding, ctx, tag));
    const aSig = sigOf(A, 'wrap-lp-a'), bSig = sigOf(B, 'wrap-lp-b');
    const sSig = pool.openingSigma(dShares, rShares, ctx, pool.deriveOpeningNonce(rShares, ctx, 'wrap-lp-share'));
    const op = {
      op: 32, chainBinding: cb, spendRoot: ZERO32, assetA, assetB, feeBps: Number(M.feeBps), ...protoFields(),
      reserveAPre: rA.toString(), reserveBPre: rB.toString(), sharesPre: sharesPre.toString(),
      a: { value: A.value.toString(), cx: A.cx, cy: A.cy, owner: A.owner, sigR: aSig.R, sigZ: aSig.z },
      b: { value: B.value.toString(), cx: B.cx, cy: B.cy, owner: B.owner, sigR: bSig.R, sigZ: bSig.z },
      share: { cx: sC.cx, cy: sC.cy, owner: shareOwner, sigR: sSig.R, sigZ: sSig.z },
      opDeadline: BigInt(deadline).toString(), deadline: BigInt(deadline).toString(), fee: BigInt(fee).toString(),
      depositIds: [A.depositId, B.depositId],
    };
    const shareLeaf = pool.leaf(lpAsset, sC.cx, sC.cy, shareOwner);
    const outputs = [{ value: dShares.toString(), blinding: rShares, secret: shareKeys.nk, asset: lpAsset, owner: shareOwner, cx: sC.cx, cy: sC.cy, ownerPub: id.pubHex }];
    const memos = sealOwn(walletPriv, outputs, [shareLeaf]);

    const wit = lc(A.asset) === lc(M.witAsset) ? A : B, eth = wit === A ? B : A;
    const minted = witMinted != null ? !!witMinted : M.witPoolMinted;
    const txs = [wrapTx(eth.asset, eth.deposit, eth.commit, 'Wrap ETH into the pool (pending deposit)')];
    if (!minted) txs.push({ chainId: Number(chainId), to: M.witToken, value: 0n, data: approveCalldata(poolAddress, wit.deposit), label: 'Approve the pool to take the WIT' });
    txs.push(wrapTx(wit.asset, wit.deposit, wit.commit, 'Wrap WIT into the pool (pending deposit; the pool burns it)'));
    return {
      txs, job: { type: 'wraplp', op, leaves: [shareLeaf], outputs, memos },
      shareNote: noteOut(outputs[0], shareLeaf), dShares, lpAsset, poolId: pid, firstMint: sharesPre === 0n,
      deposits: [{ asset: A.asset, index: A.index, depositId: A.depositId, value: A.value }, { asset: B.asset, index: B.index, depositId: B.depositId, value: B.value }],
      reserves: { reserveA: rA, reserveB: rB, totalShares: sharesPre },
    };
  }

  // ── 2. buy ──
  // pool-ux _wrapOf: one deposit turned into a note of its own value (OP_WRAP), keyed by the wallet's wrap index.
  /// `tip` (wei) + `tipRecipient`: deposit through the WrapTipForwarder so the relay is paid for the settle (tETH only).
  /// Send the job with `settle(job, { depositTx })`, the deposit's tx hash, so the relay can find the tip.
  function buildWrap({ walletPriv, asset = M.ethAsset, amountWei, index, tip = 0n, tipRecipient = null }) {
    if (BigInt(tip) < 0n) throw new Error('wrap: a negative tip');
    if (BigInt(tip) === 0n && tipRecipient != null) throw new Error('wrap: a tip address with no tip (a zero quote?): nothing would be paid');
    if (BigInt(tip) > 0n && lc(asset) !== lc(M.ethAsset)) throw new Error('wrap: only a tETH deposit can carry a tip');
    const id = identity(walletPriv);
    const D = depositLeg(id, asset, amountWei, index);
    const leaf = pool.leaf(asset, D.cx, D.cy, D.owner);
    const cb = chainBindingHex();
    const wrapCtx = pool.intentContext('tacit-wrap-intent-v1', cb, asset, D.depositId, [[D.cx, D.cy, D.owner]], [D.value]);
    const wrapSig = pool.openingSigma(D.value, D.blinding, wrapCtx, pool.deriveOpeningNonce(D.blinding, wrapCtx, 'wrap'));
    const outputs = [{ value: D.value.toString(), blinding: D.blinding, secret: D.secret, asset, owner: D.owner, cx: D.cx, cy: D.cy, ownerPub: id.pubHex }];
    const memos = sealOwn(walletPriv, outputs, [leaf]);
    const op = { chainBinding: cb, asset, value: D.value.toString(), cx: D.cx, cy: D.cy, owner: D.owner, sigR: wrapSig.R, sigZ: wrapSig.z };
    const tx = BigInt(tip) > 0n
      ? tippedWrapTx(D.deposit, D.commit, tip, tipRecipient, 'Wrap ETH into the pool, tipping the relay (pending deposit)')
      : wrapTx(asset, D.deposit, D.commit, 'Wrap ETH into the pool (pending deposit)');
    const tipped = BigInt(tip) > 0n ? { tip: BigInt(tip), tipRecipient: tx.data && '0x' + tx.data.slice(-40), commit: D.commit, amountWei: BigInt(D.deposit) } : null;
    return { tx, job: { type: 'wrap', op, leaves: [leaf], outputs, memos, ...(tipped ? { tipped } : {}) }, note: noteOut(outputs[0], leaf), depositId: D.depositId, commit: D.commit, index: D.index, tip: BigInt(tip) };
  }
  // pool-ux buildWrapSwap (OP_WRAP_SWAP = 33), for a no-skim market only (see the top of this file).
  function buildWrapSwap({ walletPriv, amountWei, index, reserves, minOut, fee = 0n, deadline = 0n }) {
    if (Number(M.protocolFeeBps) !== 0) throw new Error('buy: OP_WRAP_SWAP cannot trade a fee-switch pool (exec-wrapswap.rs: protocolFeeBps must be 0); use the wrap + swap path');
    const id = identity(walletPriv);
    const D = depositLeg(id, M.ethAsset, amountWei, index);
    const inAsset = M.ethAsset, outAsset = M.witAsset;
    const lo = BigInt(inAsset) < BigInt(outAsset);
    const rA = BigInt(reserves.reserveA), rB = BigInt(reserves.reserveB);
    if (BigInt(fee) >= D.value) throw new Error('wrap-swap: fee >= input');
    if (!onFeeLadder(fee)) throw new Error('wrap-swap: fee is off the settle program\'s ladder (at most 2 significant digits)');
    const swapIn = D.value - BigInt(fee);
    const [rIn, rOut] = lo ? [rA, rB] : [rB, rA];
    const amountOut = pool.getAmountOut(swapIn, rIn, rOut, M.feeBps);
    if (amountOut < BigInt(minOut)) throw new Error('wrap-swap: quote below minOut');
    const outKeys = deriveOutput(walletPriv, D.depositId, 'swapOut', 0);
    const rOutBl = outKeys.blindingHex;
    const oC = pool.commitXY(amountOut, rOutBl);
    const cb = chainBindingHex();
    const direction = lo ? 0 : 1;
    const outOwner = pool.nkToOwner(outKeys.nk);
    const ctx = pool.intentContext('tacit-wrap-swap-v1', cb, assetA, assetB,
      [[D.cx, D.cy, D.owner], [oC.cx, oC.cy, outOwner], [D.depositId, pid, outOwner]],
      [BigInt(direction), D.value, amountOut, BigInt(minOut), BigInt(deadline), BigInt(fee)]);
    const dSig = pool.openingSigma(D.value, D.blinding, ctx, pool.deriveOpeningNonce(D.blinding, ctx, 'wrap-swap-in'));
    const oSig = pool.openingSigma(amountOut, rOutBl, ctx, pool.deriveOpeningNonce(rOutBl, ctx, 'wrap-swap-out'));
    const op = {
      op: 33, chainBinding: cb, spendRoot: ZERO32, assetA, assetB, feeBps: Number(M.feeBps), ...protoFields(),
      reserveAPre: rA.toString(), reserveBPre: rB.toString(), direction,
      amountIn: D.value.toString(), fee: BigInt(fee).toString(),
      deposit: { cx: D.cx, cy: D.cy, owner: D.owner, sigR: dSig.R, sigZ: dSig.z },
      minOut: BigInt(minOut).toString(),
      out: { cx: oC.cx, cy: oC.cy, owner: outOwner, sigR: oSig.R, sigZ: oSig.z },
      opDeadline: BigInt(deadline).toString(), deadline: BigInt(deadline).toString(),
      depositIds: [D.depositId],
    };
    const outLeaf = pool.leaf(outAsset, oC.cx, oC.cy, outOwner);
    const outputs = [{ value: amountOut.toString(), blinding: rOutBl, secret: outKeys.nk, asset: outAsset, owner: outOwner, cx: oC.cx, cy: oC.cy, ownerPub: id.pubHex }];
    const memos = sealOwn(walletPriv, outputs, [outLeaf]);
    return { tx: wrapTx(M.ethAsset, D.deposit, D.commit, 'Wrap ETH into the pool (pending deposit)'), job: { type: 'wrapswap', op, leaves: [outLeaf], outputs, memos }, note: noteOut(outputs[0], outLeaf), amountOut, depositId: D.depositId, index: D.index };
  }
  /// Buy WIT with `amountWei` of plain ETH. On this (fee-switch) market it is two steps: `buy` returns the quote, minOut,
  /// the wrap tx, the 'wrap' job that makes the tETH note (`ethNote`), and `then`: call `swapNote({ note: ethNote, paths,
  /// minOut })` once that note is in the tree, for the 'swap' job that pays the WIT note. On a no-skim market,
  /// `mode: 'wrapswap'` builds upstream's single OP_WRAP_SWAP instead (job type 'wrapswap', `witNote` final).
  async function buy({ walletPriv, amountWei, index, reserves = null, slippageBps = 100, minOut = null, fee = 0n, deadline = 0n, mode = null, tip = 0n, tipRecipient = null } = {}) {
    const res = await reservesOr(reserves);
    const quote = await quoteBuy({ amountWei, reserves: res, fee, slippageBps, minOut });
    const m = mode || (Number(M.protocolFeeBps) === 0 ? 'wrapswap' : 'wrap+swap');
    if (m === 'wrapswap') {
      if (BigInt(tip) > 0n) throw new Error('buy: a wrap-swap cannot carry a deposit tip (it is one relayed op: pay its `fee` instead)');
      const w = buildWrapSwap({ walletPriv, amountWei, index, reserves: res, minOut: quote.minOut, fee, deadline });
      return { mode: m, quote: { ...quote, amountOut: w.amountOut }, minOut: quote.minOut, txs: [w.tx], job: w.job, witNote: w.note, index: w.index };
    }
    if (m !== 'wrap+swap') throw new Error(`buy: unknown mode ${m}`);
    const w = buildWrap({ walletPriv, asset: M.ethAsset, amountWei, index, tip, tipRecipient });
    return { mode: m, quote, minOut: quote.minOut, txs: [w.tx], job: w.job, ethNote: w.note, index: w.index, then: 'swapNote' };
  }

  // ── 4. swap one whole note (OP_SWAP = 6, a batch of one; dapp/confidential-swap-coordinator.js flush + toOpFixture) ──
  /// Spend `note` (a tETH note to buy, a WIT note to sell) for a note of the other asset. `paths` = { root, index, path }
  /// of the note in the pool's note tree (a root the pool knows). The whole note is swapped (upstream's builder makes no
  /// change). The output's keys hang off the spent note's nullifier (pool-ux route: deriveOutput(anchor, 'swapOut')), and
  /// it carries a recovery memo sealed to this wallet. `feeLocks`: how many protocol-fee lock leaves the guest appends
  /// (one empty memo each, after the note memos; the pool checks memos.length == leaves + lockLeaves). See the report.
  async function swapNote({ walletPriv, note, paths, reserves = null, minOut = null, slippageBps = 100, fee = 0n, deadline = 0n, feeLocks = null } = {}) {
    const id = identity(walletPriv);
    const inAsset = note.asset;
    if (![lc(assetA), lc(assetB)].includes(lc(inAsset))) throw new Error('swap: the note is not tETH or WIT');
    const value = BigInt(note.value);
    const c = pool.commitXY(value, note.blinding);
    if (lc(c.cx) !== lc(note.cx) || lc(c.cy) !== lc(note.cy)) throw new Error('swap: the note does not open to its value');
    if (lc(pool.nkToOwner(note.secret)) !== lc(note.owner)) throw new Error('swap: the note\'s key does not own it');
    const res = await reservesOr(reserves);
    const q = quoteDir(inAsset, value, res, { fee, slippageBps, minOut });
    const direction = lc(inAsset) === lc(assetA) ? 'A->B' : 'B->A';
    const rA = q.reserveA, rB = q.reserveB;

    const outKeys = deriveOutput(walletPriv, noteAnchor(note), 'swapOut', 0);
    const outOwner = pool.nkToOwner(outKeys.nk);
    const inNote = { owner: note.owner, nk: note.secret, secret: note.secret, leafIndex: Number(paths.index), path: paths.path, blinding: note.blinding };
    const it = swap.buildIntent({ direction, amountIn: value, priceNum: q.priceNum, priceDen: q.priceDen, minOut: q.minOut, rInSecp: BigInt(note.blinding),
      rOutSecp: BigInt(outKeys.blindingHex), inNote, outOwner, deadline: BigInt(deadline), fee: BigInt(fee), assetA, assetB });
    if (it.amountOut < it.minOut) throw new Error(`swap: quote ${it.amountOut} is below minOut ${it.minOut}`);
    it.inNk = note.secret;
    it.changeKernel = ct.kernelSign({ inputs: [{ value: it.amountIn, blinding: it._r.rIn }], outputs: [], fee: it.amountIn, outLeaves: [] });
    const batch = swap.buildBatch({ assetA, assetB, chainBinding: chainBindingHex(), feeBps: M.feeBps, reserveAPre: rA, reserveBPre: rB, priceNum: q.priceNum, priceDen: q.priceDen, intents: [it], spendRoot: paths.root });
    // Every guest check upstream mirrors, before a proof is asked for (membership, both openings, clearing, min_out,
    // conservation, the declared price). Its settlement uses the 3-argument pool id and leaves out the protocol cut.
    const checked = swap.verifyBatch(batch, { merkleRootFrom: pool.merkleRootFrom });
    const safe = (x, what) => { const n = Number(x); if (!Number.isSafeInteger(n) || BigInt(n) !== BigInt(x)) throw new Error(`swap: ${what} is too large for the op's JSON numbers`); return n; };
    const ptHex = (P) => (typeof P === 'string' ? P : '0x' + hex(P.toRawBytes(true)));
    const scHex = (v) => (typeof v === 'string' ? v : beHex(v));
    const op = { // toOpFixture, with the fee-switch pool's fields (exec-swap.rs reads them right after feeBps)
      chainBinding: batch.chainBinding, spendRoot: batch.spendRoot,
      assetA, assetB, feeBps: Number(M.feeBps), ...protoFields(),
      reserveAPre: safe(rA, 'reserveA'), reserveBPre: safe(rB, 'reserveB'),
      priceNum: safe(batch.priceNum, 'priceNum'), priceDen: safe(batch.priceDen, 'priceDen'),
      intents: [{
        direction: it.dirByte,
        inputs: [{ cx: it.in.cx, cy: it.in.cy, owner: it.in.owner, leafIndex: Number(it.in.leafIndex), path: it.in.path, nk: it.inNk, pokR: it.inPok.R, pokZv: it.inPok.zV, pokZr: it.inPok.zR }],
        amountIn: safe(it.amountIn, 'amountIn'), fee: safe(it.fee ?? 0n, 'fee'), amountOut: safe(it.amountOut, 'amountOut'), rem: safe(it.rem, 'rem'),
        minOut: safe(it.minOut, 'minOut'), deadline: safe(it.deadline, 'deadline'),
        outCx: it.out.cx, outCy: it.out.cy, outOwner: it.out.owner, outSigR: it.outSig.R, outSigZ: it.outSig.z,
        change: [], changeKernelR: ptHex(it.changeKernel.R), changeKernelZ: scHex(it.changeKernel.z),
      }],
    };
    const outAsset = q.outAsset;
    const outLeaf = pool.leaf(outAsset, it.out.cx, it.out.cy, outOwner);
    if (lc(outLeaf) !== lc(checked.leaves[0])) throw new Error('swap: self-check leaf mismatch');
    const outputs = [{ value: it.amountOut.toString(), blinding: outKeys.blindingHex, secret: outKeys.nk, asset: outAsset, owner: outOwner, cx: it.out.cx, cy: it.out.cy, ownerPub: id.pubHex }];
    const noteMemos = sealOwn(walletPriv, outputs, [outLeaf]);
    const locks = feeLocks != null ? Number(feeLocks) : (Number(M.protocolFeeBps) > 0 ? 1 : 0);
    const memos = [...noteMemos, ...Array.from({ length: locks }, () => '0x')];
    return {
      quote: q, minOut: it.minOut, amountOut: it.amountOut,
      job: { type: 'swap', op, leaves: [outLeaf], outputs, memos, feeLocks: locks },
      outNote: noteOut(outputs[0], outLeaf), spentNullifier: checked.nullifiers[0], poolId: pid,
    };
  }
  /// Swap several notes of one key, all the same direction, in ONE OP_SWAP at the batch's fee-clearing price (the shape a
  /// batch coordinator settles: many orders, one price, one reserve pin). Separate one-order swaps cannot share a settle,
  /// since each pins the reserves it was quoted against. `minOut`: one value for all, or one per note. Every path must
  /// come from one witness (one root). Returns the 'swap' job and one output note per input, in order.
  /// `fee`: each order's relay fee in its input asset (pool units), one value for all or one per note. It comes off the
  /// order's input before the swap, so the clearing price is solved on the inputs net of fees (as verifyBatch checks).
  async function swapNotes({ walletPriv, notes, paths, reserves = null, minOut = null, deadline = 0n, feeLocks = null, fee = 0n, maxFeeBps = 1000 } = {}) {
    const id = identity(walletPriv);
    if (!notes || !notes.length || notes.length > 256) throw new Error('swap: 1 to 256 notes');
    if (paths.length !== notes.length) throw new Error('swap: one path per note');
    const inAsset = notes[0].asset;
    if (![lc(assetA), lc(assetB)].includes(lc(inAsset)) || notes.some((n) => lc(n.asset) !== lc(inAsset))) throw new Error('swap: the notes must all be tETH or all be WIT');
    if (paths.some((p) => lc(p.root) !== lc(paths[0].root))) throw new Error('swap: the notes must be proven against one root');
    const res = await reservesOr(reserves);
    if (!res) throw new Error('witness-trade: the pool is not created');
    const rA = BigInt(res.reserveA), rB = BigInt(res.reserveB);
    const aToB = lc(inAsset) === lc(assetA), direction = aToB ? 'A->B' : 'B->A', outAsset = aToB ? assetB : assetA;
    if (Array.isArray(fee) && fee.length !== notes.length) throw new Error('swap: one fee per note');
    const fees = notes.map((n, i) => {
      const f = BigInt(Array.isArray(fee) ? fee[i] : fee);
      if (f < 0n || f >= BigInt(n.value)) throw new Error(`swap: note ${i + 1}'s fee must be below its value`);
      if (f * 10000n > BigInt(n.value) * BigInt(maxFeeBps)) throw new Error(`swap: note ${i + 1}'s fee is more than ${Number(maxFeeBps) / 100}% of it`);
      if (!onFeeLadder(f)) throw new Error(`swap: note ${i + 1}'s fee ${f} is off the settle program's ladder (at most 2 significant digits; feeLadderUp gives ${feeLadderUp(f)})`);
      return f;
    });
    const total = notes.reduce((t, n, i) => t + BigInt(n.value) - fees[i], 0n);
    const { priceNum, priceDen } = clearingPriceBperA(solveClearing(aToB ? total : 0n, aToB ? 0n : total, rA, rB, M.feeBps));
    const intents = [], outputs = [];
    for (const [i, note] of notes.entries()) {
      const value = BigInt(note.value);
      const c = pool.commitXY(value, note.blinding);
      if (lc(c.cx) !== lc(note.cx) || lc(c.cy) !== lc(note.cy)) throw new Error(`swap: note ${i + 1} does not open to its value`);
      if (lc(pool.nkToOwner(note.secret)) !== lc(note.owner)) throw new Error(`swap: the key does not own note ${i + 1}`);
      const outKeys = deriveOutput(walletPriv, noteAnchor(note), 'swapOut', 0);
      const outOwner = pool.nkToOwner(outKeys.nk);
      const inNote = { owner: note.owner, nk: note.secret, secret: note.secret, leafIndex: Number(paths[i].index), path: paths[i].path, blinding: note.blinding };
      const mo = Array.isArray(minOut) ? minOut[i] : (minOut ?? 0n);
      const it = swap.buildIntent({ direction, amountIn: value, priceNum, priceDen, minOut: BigInt(mo), rInSecp: BigInt(note.blinding),
        rOutSecp: BigInt(outKeys.blindingHex), inNote, outOwner, deadline: BigInt(deadline), fee: fees[i], assetA, assetB });
      if (it.amountOut < it.minOut) throw new Error(`swap: note ${i + 1} would get ${it.amountOut}, below its minimum ${it.minOut}`);
      it.inNk = note.secret;
      it.changeKernel = ct.kernelSign({ inputs: [{ value: it.amountIn, blinding: it._r.rIn }], outputs: [], fee: it.amountIn, outLeaves: [] });
      intents.push(it);
      outputs.push({ value: it.amountOut.toString(), blinding: outKeys.blindingHex, secret: outKeys.nk, asset: outAsset, owner: outOwner, cx: it.out.cx, cy: it.out.cy, ownerPub: id.pubHex });
    }
    const batch = swap.buildBatch({ assetA, assetB, chainBinding: chainBindingHex(), feeBps: M.feeBps, reserveAPre: rA, reserveBPre: rB, priceNum, priceDen, intents, spendRoot: paths[0].root });
    const checked = swap.verifyBatch(batch, { merkleRootFrom: pool.merkleRootFrom });
    const safe = (x, what) => { const n = Number(x); if (!Number.isSafeInteger(n) || BigInt(n) !== BigInt(x)) throw new Error(`swap: ${what} is too large for the op's JSON numbers`); return n; };
    const ptHex = (P) => (typeof P === 'string' ? P : '0x' + hex(P.toRawBytes(true)));
    const scHex = (v) => (typeof v === 'string' ? v : beHex(v));
    const op = {
      chainBinding: batch.chainBinding, spendRoot: batch.spendRoot,
      assetA, assetB, feeBps: Number(M.feeBps), ...protoFields(),
      reserveAPre: safe(rA, 'reserveA'), reserveBPre: safe(rB, 'reserveB'),
      priceNum: safe(batch.priceNum, 'priceNum'), priceDen: safe(batch.priceDen, 'priceDen'),
      intents: intents.map((it) => ({
        direction: it.dirByte,
        inputs: [{ cx: it.in.cx, cy: it.in.cy, owner: it.in.owner, leafIndex: Number(it.in.leafIndex), path: it.in.path, nk: it.inNk, pokR: it.inPok.R, pokZv: it.inPok.zV, pokZr: it.inPok.zR }],
        amountIn: safe(it.amountIn, 'amountIn'), fee: safe(it.fee ?? 0n, 'fee'), amountOut: safe(it.amountOut, 'amountOut'), rem: safe(it.rem, 'rem'),
        minOut: safe(it.minOut, 'minOut'), deadline: safe(it.deadline, 'deadline'),
        outCx: it.out.cx, outCy: it.out.cy, outOwner: it.out.owner, outSigR: it.outSig.R, outSigZ: it.outSig.z,
        change: [], changeKernelR: ptHex(it.changeKernel.R), changeKernelZ: scHex(it.changeKernel.z),
      })),
    };
    const leaves = outputs.map((o) => pool.leaf(outAsset, o.cx, o.cy, o.owner));
    leaves.forEach((l, i) => { if (lc(l) !== lc(checked.leaves[i])) throw new Error('swap: self-check leaf mismatch'); });
    const noteMemos = sealOwn(walletPriv, outputs, leaves);
    const locks = feeLocks != null ? Number(feeLocks) : (Number(M.protocolFeeBps) > 0 ? 1 : 0);
    const memos = [...noteMemos, ...Array.from({ length: locks }, () => '0x')];
    return {
      priceNum, priceDen, amountsOut: intents.map((it) => it.amountOut), fees, feeTotal: fees.reduce((t, f) => t + f, 0n),
      // the public token a relay must declare to collect these fees through TacitRelayer.relaySettle (ETH: none)
      job: { type: 'swap', op, leaves, outputs, memos, feeLocks: locks, ...(fees.some((f) => f > 0n) && lc(inAsset) === lc(M.witAsset) ? { feeAsset: M.witToken } : {}) },
      outNotes: outputs.map((o, i) => noteOut(o, leaves[i])), poolId: pid,
    };
  }
  // ── batched swaps with many owners (the coordinator: mint/witness-coordinator.js; rules: WITNESS-SPEC.md §17.9) ──
  // Every key stays in the buyer's browser. A buyer hands the coordinator only public pieces: the note's commitment and
  // owner, its value, `nk` (which the settle program needs to derive the nullifier, and which the relay already sees for
  // any swap), the signatures, and its own sealed memo. The coordinator can't change a signed order (the signature binds
  // the exact amount out, minimum, fee, deadline and output note), can't spend the note (that needs the blinding), and
  // can't read the buyer's other notes. Two rounds: a buyer joins with a ticket (proof it holds the note, for this round
  // only); the coordinator prices the round; each buyer checks the price and signs; the coordinator assembles one OP_SWAP.
  const SWAP_TAG = 'tacit-swap-intent-v1', JOIN_TAG = 'witness-batch-join-v1';
  const ROUND_ID = /^0x[0-9a-fA-F]{64}$/;
  const sideAsset = (side) => (side === 'buy' ? M.ethAsset : side === 'sell' ? M.witAsset : null);
  const ptHexOf = (P) => (typeof P === 'string' ? P : '0x' + hex(P.toRawBytes(true)));
  const scHexOf = (v) => (typeof v === 'string' ? v : beHex(v));
  const safeNum = (x, what) => { const n = Number(x); if (!Number.isSafeInteger(n) || BigInt(n) !== BigInt(x)) throw new Error(`batch: ${what} is too large for the op's JSON numbers`); return n; };
  const isHex = (h, bytes) => new RegExp(`^0x[0-9a-fA-F]{${bytes * 2}}$`).test(String(h));
  const swapCtx = (it) => pool.intentContext(SWAP_TAG, chainBindingHex(), assetA, assetB,
    [[it.in.cx, it.in.cy, it.in.owner], [it.out.cx, it.out.cy, it.out.owner]],
    [BigInt(it.dirByte), it.amountIn, it.amountOut, it.minOut, BigInt(it.deadline), BigInt(it.fee)]); // = confidential-swap.js intentCtx
  // (with the pool the page read right before joining, when it sends one: signed with the note, so the coordinator
  // models the page's minimum from the same read the page uses, and nobody else can change it)
  const joinCtx = (roundId, asset, cx, cy, owner, value, at = null) => pool.intentContext(JOIN_TAG, chainBindingHex(), asset, roundId, [[cx, cy, owner]],
    at ? [BigInt(value), BigInt(at.reserveA), BigInt(at.reserveB)] : [BigInt(value)]);
  // (u64, the pool's own width: the signature binds each reserve as 8 bytes, so a wider value would pass as its low 8)
  const RESERVE_RE = /^[1-9]\d{0,19}$/;
  const RESERVE = { test: (x) => RESERVE_RE.test(String(x)) && BigInt(x) < (1n << 64n) };
  /// The fee-clearing price of a one-direction batch whose inputs net of fees total `total` (pool units of the input asset).
  function batchPrice(side, total, reserveA, reserveB) {
    const inAsset = sideAsset(side);
    if (!inAsset) throw new Error('batch: side is buy or sell');
    const aToB = lc(inAsset) === lc(assetA);
    return clearingPriceBperA(solveClearing(aToB ? BigInt(total) : 0n, aToB ? 0n : BigInt(total), BigInt(reserveA), BigInt(reserveB), M.feeBps));
  }
  /// What `net` (input-asset units) gets at the pool's marginal price after its swap fee: a trade of zero size.
  function marginalOut(side, net, reserveA, reserveB) {
    const inAsset = sideAsset(side);
    if (!inAsset) throw new Error('batch: side is buy or sell');
    const aToB = lc(inAsset) === lc(assetA);
    const [rIn, rOut] = aToB ? [BigInt(reserveA), BigInt(reserveB)] : [BigInt(reserveB), BigInt(reserveA)];
    if (!(rIn > 0n && rOut > 0n)) throw new Error('batch: the pool is empty');
    return BigInt(net) * rOut * (10000n - BigInt(M.feeBps)) / (rIn * 10000n);
  }
  /// What one order of `net` (input-asset units) gets at a round's clearing price (B per A as priceNum/priceDen).
  function batchOut(side, net, priceNum, priceDen) {
    const aToB = lc(sideAsset(side)) === lc(assetA);
    return aToB ? BigInt(net) * BigInt(priceNum) / BigInt(priceDen) : BigInt(net) * BigInt(priceDen) / BigInt(priceNum);
  }
  /// How far (bps, rounded up) a one-direction batch of `total` clears below the pool's marginal price after the fee:
  /// the price impact of the round's size. The same for every order in the round (they all clear at one price), so the
  /// coordinator caps a round with it and a page bounds what it signs with it (WITNESS-SPEC §17.9).
  function batchImpactBps(side, total, reserveA, reserveB) {
    const t = BigInt(total);
    if (t <= 0n) return 0;
    const p = batchPrice(side, t, reserveA, reserveB);
    const aToB = lc(sideAsset(side)) === lc(assetA);
    const got = aToB ? t * p.priceNum / p.priceDen : t * p.priceDen / p.priceNum; // the price is B per A
    const m = marginalOut(side, t, reserveA, reserveB);
    if (m === 0n) return 10000;
    return got >= m ? 0 : Number(ceilDiv((m - got) * 10000n, m));
  }
  function ownedNote(note, what) {
    const c = pool.commitXY(BigInt(note.value), note.blinding);
    if (lc(c.cx) !== lc(note.cx) || lc(c.cy) !== lc(note.cy)) throw new Error(`${what}: the note does not open to its value`);
    if (lc(pool.nkToOwner(note.secret)) !== lc(note.owner)) throw new Error(`${what}: the note's key does not own it`);
    if (![lc(assetA), lc(assetB)].includes(lc(note.asset))) throw new Error(`${what}: the note is not tETH or WIT`);
    return pool.leaf(note.asset, note.cx, note.cy, note.owner);
  }

  /// BUYER, round 1: a ticket to join round `roundId` with `note` (spent whole). It proves the sender holds the note's
  /// opening and states its value, bound to this round only (a different tag from a swap's, so it can't be reused as one),
  /// and carries the note's `nk`, so only its owner can join with it: someone who knows a note's opening without its key
  /// (whoever sent it) cannot put it in a round and get its owner struck. The coordinator sees `nk` at signing anyway, as
  /// the relay does for any swap. No blinding. `note.block` (the block that inserted the note) is required: the
  /// coordinator checks the note is in that block.
  function orderTicket({ note, roundId, pool: at = null }) {
    if (!ROUND_ID.test(String(roundId))) throw new Error('ticket: round id must be 32 bytes of hex');
    if (note.block == null) throw new Error('ticket: the note\'s block is needed (where the pool inserted it)');
    const leaf = ownedNote(note, 'ticket');
    const anchor = at ? { reserveA: BigInt(at.reserveA).toString(), reserveB: BigInt(at.reserveB).toString() } : null;
    if (anchor && !(RESERVE.test(anchor.reserveA) && RESERVE.test(anchor.reserveB))) throw new Error('ticket: the pool read must be two positive reserves');
    const ctx = joinCtx(roundId, note.asset, note.cx, note.cy, note.owner, note.value, anchor);
    const sig = pool.openingSigma(BigInt(note.value), BigInt(note.blinding), ctx, pool.deriveOpeningNonce(BigInt(note.blinding), ctx, 'witness-batch-join'));
    return { roundId, asset: note.asset, leaf, cx: note.cx, cy: note.cy, owner: note.owner, nk: note.secret, amountIn: BigInt(note.value).toString(), sigR: ptHexOf(sig.R), sigZ: scHexOf(sig.z), block: Number(note.block),
      ...(anchor ? { pool: anchor } : {}) };
  }
  /// The chain's time (the latest block's timestamp, seconds): what a round's deadline is measured against.
  async function chainTime() { return Number(BigInt((await need()('eth_getBlockByNumber', ['latest', false])).timestamp)); }
  /// COORDINATOR: check a ticket for round `roundId` on side `side`. Returns { leaf, asset, amountIn, owner, block }.
  function checkTicket(t, { roundId, side }) {
    if (!t || typeof t !== 'object') throw new Error('ticket: missing');
    if (lc(t.roundId) !== lc(roundId)) throw new Error('ticket: for another round');
    if (lc(t.asset) !== lc(sideAsset(side))) throw new Error(`ticket: a ${side} round takes ${side === 'buy' ? 'tETH' : 'WIT'} notes`);
    for (const k of ['cx', 'cy', 'owner', 'nk']) if (!isHex(t[k], 32)) throw new Error(`ticket: ${k} must be 32 bytes of hex`);
    if (lc(pool.nkToOwner(t.nk)) !== lc(t.owner)) throw new Error('ticket: that key does not own the note');
    if (!/^\d{1,20}$/.test(String(t.amountIn))) throw new Error('ticket: amountIn must be a whole number');
    const amountIn = BigInt(t.amountIn);
    if (amountIn <= 0n || amountIn > JSON_MAX) throw new Error('ticket: amountIn out of range');
    const leaf = pool.leaf(t.asset, t.cx, t.cy, t.owner);
    if (t.leaf != null && lc(t.leaf) !== lc(leaf)) throw new Error('ticket: leaf does not match the note');
    let at = null;
    if (t.pool != null) {
      if (typeof t.pool !== 'object' || !RESERVE.test(String(t.pool.reserveA)) || !RESERVE.test(String(t.pool.reserveB))) throw new Error('ticket: the pool read must be two positive reserves');
      at = { reserveA: BigInt(t.pool.reserveA), reserveB: BigInt(t.pool.reserveB) };
    }
    const ctx = joinCtx(roundId, t.asset, t.cx, t.cy, t.owner, amountIn, at);
    let ok = false;
    try { ok = pool.verifyOpeningSigma(t.cx, t.cy, amountIn, String(t.sigR), String(t.sigZ), ctx); } catch { ok = false; }
    if (!ok) throw new Error('ticket: the proof that you hold this note did not check');
    const block = Number(t.block);
    if (!(Number.isSafeInteger(block) && block > 0)) throw new Error('ticket: the note\'s block is needed');
    return { leaf, asset: t.asset, amountIn, owner: t.owner, cx: t.cx, cy: t.cy, block, nullifier: pool.nativeNu(t.owner, t.nk, leaf), joinPool: at };
  }

  /// BUYER, round 2: sign this wallet's order in the coordinator's priced round. `round` (what the coordinator showed this
  /// buyer): { id, pass, side, poolId, reserveA, reserveB, priceNum, priceDen, total, count, fee, deadline }. Everything is
  /// checked before anything is signed: the pool, the side, the fee (on the ladder, at most `maxFeeBps` of the note), the
  /// deadline (in the future, at most `maxDeadlineSecs` away), that the price IS the fee-clearing price of the round's
  /// total (the settle program refuses any other), that the reserves are the pool's right now (when an rpc is set), and
  /// that the note gets at least `minOut`. `maxFee` (optional): the most this page pays per order, from its own relay
  /// quote; a round fee above it is refused. `now`: the chain's time in seconds. Returns { order } (public, for the
  /// coordinator) and { outNote } (private: keep it; it is the note this order makes).
  async function signOrder({ walletPriv, note, round, minOut = 0n, now, maxDeadlineSecs = 1800, maxFeeBps = 1000, maxFee = null, checkPool = true } = {}) {
    const id = identity(walletPriv);
    const leaf = ownedNote(note, 'order');
    if (!round || typeof round !== 'object') throw new Error('order: no round');
    if (lc(round.poolId) !== lc(pid)) throw new Error('order: the round is for another pool');
    const inAsset = sideAsset(round.side);
    if (!inAsset || lc(inAsset) !== lc(note.asset)) throw new Error('order: this note is not what the round trades');
    const value = BigInt(note.value), fee = BigInt(round.fee);
    if (round.amountIn != null && BigInt(round.amountIn) !== value) throw new Error('order: the round lists another amount for this note');
    if (fee < 0n || fee >= value) throw new Error('order: the round\'s fee is not below the note');
    if (fee * 10000n > value * BigInt(maxFeeBps)) throw new Error(`order: the round's fee is more than ${Number(maxFeeBps) / 100}% of this note`);
    if (maxFee != null && fee > BigInt(maxFee)) throw new Error(`order: the round's fee (${fee}) is above this page's cap (${BigInt(maxFee)}, 1.5x its own relay quote)`);
    if (!onFeeLadder(fee)) throw new Error('order: the round\'s fee is off the settle program\'s ladder');
    const rA = BigInt(round.reserveA), rB = BigInt(round.reserveB), total = BigInt(round.total);
    if (!(rA > 0n && rB > 0n)) throw new Error('order: the round names an empty pool');
    if (total < value - fee || Number(round.count) < 1) throw new Error('order: the round\'s total leaves this order out');
    const want = batchPrice(round.side, total, rA, rB);
    if (BigInt(round.priceNum) !== want.priceNum || BigInt(round.priceDen) !== want.priceDen) throw new Error('order: the round\'s price is not the clearing price of its total');
    const deadline = BigInt(round.deadline), t = BigInt(now ?? NaN);
    if (deadline <= t + 60n || deadline > t + BigInt(maxDeadlineSecs)) throw new Error(`order: the round's deadline is not in the next ${Math.round(Number(maxDeadlineSecs) / 60)} minutes`);
    if (checkPool) {
      if (!call) throw new Error('order: no rpc to check the round against the pool (checkPool: false only in tests)');
      const live = await readPool();
      if (!live || live.reserveA !== rA || live.reserveB !== rB) throw new Error('order: the round\'s reserves are not the pool\'s right now (it moved: wait for the next pass)');
    }
    const aToB = lc(inAsset) === lc(assetA), direction = aToB ? 'A->B' : 'B->A', outAsset = aToB ? assetB : assetA;
    const outKeys = deriveOutput(walletPriv, noteAnchor(note), 'swapOut', 0);
    const outOwner = pool.nkToOwner(outKeys.nk);
    const inNote = { owner: note.owner, nk: note.secret, secret: note.secret, leafIndex: 0, path: [], blinding: note.blinding };
    const it = swap.buildIntent({ direction, amountIn: value, priceNum: want.priceNum, priceDen: want.priceDen, minOut: BigInt(minOut), rInSecp: BigInt(note.blinding),
      rOutSecp: BigInt(outKeys.blindingHex), inNote, outOwner, deadline, fee, assetA, assetB });
    if (it.amountOut < it.minOut) throw new Error(`order: the round gives ${it.amountOut}, below your minimum ${it.minOut}`);
    swap.buildBatch({ assetA, assetB, chainBinding: chainBindingHex(), feeBps: M.feeBps, reserveAPre: rA, reserveBPre: rB, priceNum: want.priceNum, priceDen: want.priceDen, intents: [it], spendRoot: ZERO32 }); // signs inPok + outSig
    const kernel = ct.kernelSign({ inputs: [{ value, blinding: it._r.rIn }], outputs: [], fee: value, outLeaves: [] });
    const output = { value: it.amountOut.toString(), blinding: outKeys.blindingHex, secret: outKeys.nk, asset: outAsset, owner: outOwner, cx: it.out.cx, cy: it.out.cy, ownerPub: id.pubHex };
    const outLeaf = pool.leaf(outAsset, it.out.cx, it.out.cy, outOwner);
    const [memo] = sealOwn(walletPriv, [output], [outLeaf]);
    const order = {
      roundId: round.id, pass: Number(round.pass ?? 0), leaf, direction: it.dirByte,
      cx: it.in.cx, cy: it.in.cy, owner: it.in.owner, nk: note.secret,
      pokR: ptHexOf(it.inPok.R), pokZv: scHexOf(it.inPok.zV), pokZr: scHexOf(it.inPok.zR),
      amountIn: value.toString(), fee: fee.toString(), amountOut: it.amountOut.toString(), rem: it.rem.toString(), minOut: it.minOut.toString(), deadline: deadline.toString(),
      outCx: it.out.cx, outCy: it.out.cy, outOwner, outSigR: ptHexOf(it.outSig.R), outSigZ: scHexOf(it.outSig.z),
      changeKernelR: ptHexOf(kernel.R), changeKernelZ: scHexOf(kernel.z), memo,
    };
    return { order, outNote: noteOut(output, outLeaf), amountOut: it.amountOut, price: want };
  }

  /// COORDINATOR: check one signed order against the round it was signed for and the ticket it joined with. Everything
  /// the settle program will check for this order alone (both openings, the change kernel, the clearing amount, the
  /// minimum, the key), plus that it says what the round says. Returns the order in the shape assembleSwap takes.
  function checkSignedOrder(o, { round, ticket }) {
    const fail = (m) => { throw new Error('order: ' + m); };
    if (!o || typeof o !== 'object') fail('missing');
    for (const k of ['cx', 'cy', 'owner', 'nk', 'outCx', 'outCy', 'outOwner']) if (!isHex(o[k], 32)) fail(`${k} must be 32 bytes of hex`);
    for (const k of ['pokZv', 'pokZr', 'outSigZ', 'changeKernelZ']) if (!isHex(o[k], 32)) fail(`${k} must be 32 bytes of hex`);
    for (const k of ['pokR', 'outSigR', 'changeKernelR']) if (!isHex(o[k], 33)) fail(`${k} must be a compressed point`);
    for (const k of ['amountIn', 'fee', 'amountOut', 'rem', 'minOut', 'deadline']) if (!/^\d{1,20}$/.test(String(o[k]))) fail(`${k} must be a whole number`);
    // exactly a sealed memo's size: no padding a job past the relay's 256 KiB limit
    if (!/^0x([0-9a-fA-F]{2})+$/.test(String(o.memo)) || (String(o.memo).length - 2) / 2 !== SEALED_MEMO_BYTES) fail(`memo must be a sealed memo (${SEALED_MEMO_BYTES} bytes)`);
    const N = (k) => BigInt(o[k]);
    const inAsset = sideAsset(round.side), aToB = lc(inAsset) === lc(assetA), outAsset = aToB ? assetB : assetA;
    if (Number(o.direction) !== (aToB ? 0 : 1)) fail('wrong direction for this round');
    const leaf = pool.leaf(inAsset, o.cx, o.cy, o.owner);
    if (lc(leaf) !== lc(ticket.leaf)) fail('not the note this order joined with');
    if (N('amountIn') !== BigInt(ticket.amountIn)) fail('not the amount this order joined with');
    if (N('fee') !== BigInt(round.fee)) fail('not the round\'s fee');
    if (N('deadline') !== BigInt(round.deadline)) fail('not the round\'s deadline');
    for (const k of ['amountIn', 'amountOut', 'minOut', 'rem']) if (N(k) < 0n || N(k) > JSON_MAX) fail('amount out of range');
    const swapIn = N('amountIn') - N('fee');
    if (swapIn <= 0n) fail('fee >= input');
    const { amountOut, rem } = swap.clearOut(aToB ? 'A->B' : 'B->A', swapIn, BigInt(round.priceNum), BigInt(round.priceDen));
    if (amountOut !== N('amountOut') || rem !== N('rem')) fail('not the round\'s clearing amount');
    if (N('amountOut') < N('minOut')) fail('below its own minimum');
    if (lc(pool.nkToOwner(o.nk)) !== lc(o.owner)) fail('its nk does not own the note');
    const it = {
      direction: aToB ? 'A->B' : 'B->A', dirByte: aToB ? 0 : 1,
      in: { cx: o.cx, cy: o.cy, owner: o.owner, nk: o.nk }, amountIn: N('amountIn'), fee: N('fee'), amountOut, rem, minOut: N('minOut'), deadline: N('deadline'),
      out: { cx: o.outCx, cy: o.outCy, owner: o.outOwner }, inPok: { R: o.pokR, zV: o.pokZv, zR: o.pokZr }, outSig: { R: o.outSigR, z: o.outSigZ },
      changeKernel: { R: o.changeKernelR, z: o.changeKernelZ }, memo: o.memo,
    };
    const ctx = swapCtx(it);
    let ok = false;
    try { ok = pool.verifyOpeningPokBlind(it.in.cx, it.in.cy, it.inPok.R, it.inPok.zV, it.inPok.zR, ctx); } catch { ok = false; }
    if (!ok) fail('the input signature did not check');
    try { ok = pool.verifyOpeningSigma(it.out.cx, it.out.cy, it.amountOut, it.outSig.R, it.outSig.z, ctx); } catch { ok = false; }
    if (!ok) fail('the output signature did not check');
    try { ok = ct.verifyKernel({ inC: [ct.pointOf(o.cx, o.cy)], outC: [], fee: it.amountIn, kernel: { R: ct.pointFromHex(o.changeKernelR), z: BigInt(o.changeKernelZ) } }); } catch { ok = false; }
    if (!ok) fail('the change kernel did not check (the note may not hold that amount)');
    it.leaf = leaf;
    it.nullifier = pool.nativeNu(o.owner, o.nk, leaf);
    it.outLeaf = pool.leaf(outAsset, o.outCx, o.outCy, o.outOwner);
    return it;
  }

  /// COORDINATOR: one OP_SWAP from checked orders (checkSignedOrder), with every note's path against one root
  /// (`pathOf(leaf)` → { index, path }). Runs every check the settle program mirrors (membership, openings, clearing,
  /// conservation, the declared price) before anything is sent. The memos are the buyers' own, in order, then one empty
  /// memo per protocol-fee lock. Returns the job for settleBatch.
  function assembleSwap({ round, orders, root, pathOf, feeLocks = null }) {
    if (!orders || !orders.length || orders.length > 64) throw new Error('batch: 1 to 64 orders');
    const seen = new Set();
    for (const it of orders) { if (seen.has(lc(it.nullifier))) throw new Error('batch: one note twice'); seen.add(lc(it.nullifier)); }
    const rA = BigInt(round.reserveA), rB = BigInt(round.reserveB);
    const intents = orders.map((it) => {
      const p = pathOf(it.leaf);
      if (!p) throw new Error('batch: a note has no path in the tree');
      return { ...it, in: { ...it.in, leafIndex: Number(p.index), path: p.path } };
    });
    const batch = { assetA, assetB, chainBinding: chainBindingHex(), feeBps: Number(M.feeBps), poolId: swap.poolId(assetA, assetB, M.feeBps), spendRoot: root,
      priceNum: BigInt(round.priceNum), priceDen: BigInt(round.priceDen), reserveAPre: rA, reserveBPre: rB, intents };
    const checked = swap.verifyBatch(batch, { merkleRootFrom: pool.merkleRootFrom });
    const op = {
      chainBinding: batch.chainBinding, spendRoot: root, assetA, assetB, feeBps: Number(M.feeBps), ...protoFields(),
      reserveAPre: safeNum(rA, 'reserveA'), reserveBPre: safeNum(rB, 'reserveB'),
      priceNum: safeNum(batch.priceNum, 'priceNum'), priceDen: safeNum(batch.priceDen, 'priceDen'),
      intents: intents.map((it) => ({
        direction: it.dirByte,
        inputs: [{ cx: it.in.cx, cy: it.in.cy, owner: it.in.owner, leafIndex: Number(it.in.leafIndex), path: it.in.path, nk: it.in.nk, pokR: it.inPok.R, pokZv: it.inPok.zV, pokZr: it.inPok.zR }],
        amountIn: safeNum(it.amountIn, 'amountIn'), fee: safeNum(it.fee, 'fee'), amountOut: safeNum(it.amountOut, 'amountOut'), rem: safeNum(it.rem, 'rem'),
        minOut: safeNum(it.minOut, 'minOut'), deadline: safeNum(it.deadline, 'deadline'),
        outCx: it.out.cx, outCy: it.out.cy, outOwner: it.out.owner, outSigR: it.outSig.R, outSigZ: it.outSig.z,
        change: [], changeKernelR: it.changeKernel.R, changeKernelZ: it.changeKernel.z,
      })),
    };
    checked.leaves.forEach((l, i) => { if (lc(l) !== lc(intents[i].outLeaf)) throw new Error('batch: self-check leaf mismatch'); });
    const locks = feeLocks != null ? Number(feeLocks) : (Number(M.protocolFeeBps) > 0 ? 1 : 0);
    const lockMemos = [...intents.map((it) => it.memo), ...Array.from({ length: locks }, () => '0x')];
    const sell = lc(sideAsset(round.side)) === lc(M.witAsset);
    return { type: 'swap', op, leaves: checked.leaves, lockMemos, nullifiers: checked.nullifiers, feeLocks: locks,
      ...(sell && BigInt(round.fee) > 0n ? { feeAsset: M.witToken } : {}) };
  }
  /// COORDINATOR: hand an assembled batch to the relay to prove and send (settle mode). `prove: true` asks for the proof
  /// only, for the coordinator to send itself (the fallback when the relay is up but not sending).
  function settleBatch(job, { prove = false, ...waitOpts } = {}) {
    const spec = { type: 'swap', op: job.op, lockMemos: job.lockMemos, ...(job.feeAsset ? { feeAsset: job.feeAsset } : {}) };
    return prove ? relayOf().prove(spec, waitOpts) : relayOf().settle(spec, waitOpts);
  }
  /// BUYER, after a batch lands: did this transaction insert my note? (The coordinator chose the memos; the note itself
  /// is known from the order, so a buyer keeps it either way.)
  /// Returns { landed, memo, block, leafIndex }: `memo` is what the chain recorded for the note (compare with the order's).
  async function orderLanded(outNote, txHash) {
    const r = await need()('eth_getTransactionReceipt', [txHash]);
    if (!r || r.status !== '0x1') return { landed: false };
    for (const l of r.logs || []) {
      if (lc(l.address) !== lc(poolAddress) || lc((l.topics || [])[0]) !== lc(T_LEAVES)) continue;
      const hit = decodeLeaves(l).find((x) => lc(x.leaf) === lc(outNote.leaf));
      if (hit) return { landed: true, memo: hit.memo, block: hit.block, leafIndex: hit.leafIndex };
    }
    return { landed: false };
  }

  /// Merge 1 to 10 notes of one asset (one key) into ONE note of their total: OP_TRANSFER to self, no fee (the dapp's
  /// merge size is 10 inputs, bridge-all.js MAX_MERGE_INPUTS). Every path must come from one witness (one root).
  function merge({ walletPriv, notes, paths }) {
    if (!notes || !notes.length || notes.length > 10) throw new Error('merge: 1 to 10 notes');
    if (!paths || paths.length !== notes.length) throw new Error('merge: one path per note');
    const asset = notes[0].asset;
    if (notes.some((n) => lc(n.asset) !== lc(asset))) throw new Error('merge: all notes must be one asset');
    const root = paths[0].root;
    if (paths.some((p) => lc(p.root) !== lc(root))) throw new Error('merge: the notes must be proven against one root');
    const id = identity(walletPriv);
    notes.forEach((n, i) => {
      const c = pool.commitXY(BigInt(n.value), n.blinding);
      if (lc(c.cx) !== lc(n.cx) || lc(c.cy) !== lc(n.cy)) throw new Error(`merge: note ${i + 1} does not open to its value`);
      if (lc(pool.nkToOwner(n.secret)) !== lc(n.owner)) throw new Error(`merge: the key does not own note ${i + 1}`);
      if (lc(pool.merkleRootFrom(pool.leaf(asset, n.cx, n.cy, n.owner), Number(paths[i].index), paths[i].path)) !== lc(root)) throw new Error(`merge: note ${i + 1}'s path does not reach the root`);
    });
    const total = notes.reduce((t, n) => t + BigInt(n.value), 0n);
    const keys = deriveOutput(walletPriv, noteAnchor(notes[0]), 'send', 0);
    const owner = pool.nkToOwner(keys.nk);
    const t = ct.buildTransfer({
      inputs: notes.map((n) => ({ value: BigInt(n.value), blinding: BigInt(n.blinding) })),
      outputs: [{ value: total, blinding: BigInt(keys.blindingHex), owner }], fee: 0n, assetId: asset, domain: 'transfer',
    });
    if (!ct.verifyTransfer(t)) throw new Error('merge: self-verify failed');
    const { cx, cy } = pool.commitXY(total, keys.blindingHex);
    const op = {
      chainBinding: chainBindingHex(), spendRoot: root, asset,
      inputs: notes.map((n, i) => ({ cx: n.cx, cy: n.cy, owner: n.owner, nk: n.secret, leafIndex: Number(paths[i].index), path: paths[i].path, secret: n.secret })),
      outputs: [{ cx, cy, owner }],
      rangeProof: '0x' + hex(t.rangeProof), fee: '0',
      kernel: { R: '0x' + hex(t.kernel.R.toRawBytes(true)), z: beHex(t.kernel.z) },
    };
    const leaf = pool.leaf(asset, cx, cy, owner);
    if (lc(leaf) !== lc(t.outLeaves[0])) throw new Error('merge: self-check leaf mismatch');
    const outputs = [{ value: total.toString(), blinding: keys.blindingHex, secret: keys.nk, asset, owner, cx, cy, ownerPub: id.pubHex }];
    const memos = sealOwn(walletPriv, outputs, [leaf]);
    return { job: { type: 'transfer', op, leaves: [leaf], outputs, memos }, note: noteOut(outputs[0], leaf), total };
  }
  /// Sell a WIT note for tETH: the 'swap' job above, from the WIT side. Then `unwrap` the tETH note it makes.
  async function sell(args = {}) {
    if (lc(args.note?.asset) !== lc(M.witAsset)) throw new Error('sell: pass a WIT note');
    const r = await swapNote(args);
    return { ...r, ethNote: r.outNote, outWei: r.amountOut * BigInt(M.ethUnitScale) };
  }

  /// Take a whole tETH note out as ETH to `recipient` (pool-ux buildUnwrap, OP_UNWRAP; job type 'unwrap'). fee 0 =
  /// self-settled (the page's wallet sends the settle); a relayed exit carries the relay's fee, carved from the note.
  function unwrap({ walletPriv, note, paths, recipient, fee = 0n, ttlSecs = 3600, now = Date.now(), maxFeeBps = 1000 } = {}) {
    identity(walletPriv);
    if (lc(note.asset) !== lc(M.ethAsset)) throw new Error('unwrap: pass a tETH note');
    const to = '0x' + strip(recipient).toLowerCase();
    if (!/^0x[0-9a-f]{40}$/.test(to)) throw new Error('unwrap: recipient must be an address');
    const value = BigInt(note.value), f = BigInt(fee);
    if (f >= value) throw new Error('unwrap: fee >= note');
    if (!onFeeLadder(f)) throw new Error(`unwrap: fee ${f} is off the settle program's ladder (at most 2 significant digits)`);
    if (f * 10000n > value * BigInt(maxFeeBps)) throw new Error(`unwrap: the fee is more than ${Number(maxFeeBps) / 100}% of the note (send the take-out yourself instead)`);
    const cb = chainBindingHex();
    const deadline = ttlSecs > 0 ? BigInt(Math.ceil((Math.floor(now / 1000) + ttlSecs) / 600) * 600) : 0n; // pool-ux coarseDeadline
    const ctx = pool.intentContext('tacit-unwrap-intent-v1', cb, note.asset, '0x' + '0'.repeat(24) + strip(to), [[note.cx, note.cy, note.owner]], [value, f, deadline]);
    const sig = pool.openingSigma(value, note.blinding, ctx, pool.deriveOpeningNonce(note.blinding, ctx, 'unwrap'));
    const op = {
      chainBinding: cb, spendRoot: paths.root, asset: note.asset, cx: note.cx, cy: note.cy, owner: note.owner,
      leafIndex: Number(paths.index), path: paths.path, nk: note.secret, secret: note.secret, value: String(value),
      recipient: to, fee: f.toString(), deadline: deadline.toString(), sigR: sig.R, sigZ: sig.z,
    };
    return { job: { type: 'unwrap', op, leaves: [], outputs: null, memos: [] }, payoutWei: (value - f) * BigInt(M.ethUnitScale), recipient: to, deadline, spentNullifier: noteFacts(note).nullifier };
  }

  // ── 3. what a wallet holds ──
  /// The notes `walletPriv` can open among `events` ([{ leaf, leafIndex, memo }], LeavesInserted unrolled), unspent
  /// per `spent(nullifier)`: Tacit's own memo scan (confidential-memo.js scan, the recovery every wallet runs), kept to
  /// this market's assets and its LP share.
  async function notesIn({ walletPriv, events, spent = null }) {
    const id = identity(walletPriv);
    const keep = new Set([lc(M.ethAsset), lc(M.witAsset), lc(lpAsset)]);
    const found = memo.scan('0x' + hex(id.priv), events, [], (n, leaf) => pool.nativeNu(n.owner, n.secret, leaf))
      .filter((n) => n.secret != null && keep.has(lc(n.asset)));
    const out = [];
    const blockOf = new Map(events.map((e) => [lc(e.leaf), e.block ?? null]));
    for (const n of found) if (!spent || !(await spent(n.nullifier))) out.push({ ...n, value: BigInt(n.value), blinding: beHex(n.blinding), block: n.block ?? blockOf.get(lc(n.leaf)) ?? null });
    return out;
  }
  /// A round order's output note, rebuilt from what a page kept of it (nothing secret: { anchor, asset, value, cx, cy,
  /// leaf }) and the wallet key: its keys come from the input note's anchor, so it is found whatever memo the batch
  /// carried (the memo is not under the order's signature). null if the record does not match this wallet.
  function keptNote(walletPriv, rec) {
    try {
      const k = deriveOutput(walletPriv, rec.anchor, 'swapOut', 0);
      const owner = pool.nkToOwner(k.nk);
      const leaf = pool.leaf(rec.asset, rec.cx, rec.cy, owner);
      if (lc(leaf) !== lc(rec.leaf)) return null;
      // the leaf binds the commitment, not the value: the record's value must be the one the commitment opens to
      // under this wallet's blinding (a stale or edited record is not counted at a value its note does not hold)
      const c = pool.commitXY(BigInt(rec.value), k.blindingHex);
      if (lc(c.cx) !== lc(rec.cx) || lc(c.cy) !== lc(rec.cy)) return null;
      return noteOut({ value: rec.value, blinding: k.blindingHex, secret: k.nk, asset: rec.asset, owner, cx: rec.cx, cy: rec.cy }, leaf);
    } catch { return null; }
  }
  /// What this wallet holds in the market: its unspent WIT, tETH and LP-share notes, with totals (pool units and wei).
  /// Reads LeavesInserted from `fromBlock` (or takes `events`) and checks each note's nullifier in the pool's storage.
  /// `kept`: round outputs a page recorded (keptNote), counted when on chain and unspent, as the memo scan may miss them.
  async function witBalance({ walletPriv, fromBlock = 0, toBlock = 'latest', events = null, spent = null, kept = [] } = {}) {
    const evs = events || (await getLogs({ topics: [T_LEAVES], fromBlock, toBlock })).flatMap(decodeLeaves);
    const notes = await notesIn({ walletPriv, events: evs, spent: spent || nullifierSpent });
    const at = new Map(evs.map((e) => [lc(e.leaf), e]));
    const keep = new Set([lc(M.ethAsset), lc(M.witAsset), lc(lpAsset)]);
    for (const rec of kept || []) {
      const n = keptNote(walletPriv, rec);
      if (!n || !keep.has(lc(n.asset)) || !at.has(lc(n.leaf)) || notes.some((x) => lc(x.leaf) === lc(n.leaf))) continue;
      if (await (spent || nullifierSpent)(n.nullifier)) continue;
      notes.push({ ...n, block: at.get(lc(n.leaf)).block ?? null, kept: true });
    }
    const group = (asset, scale) => { const ns = notes.filter((n) => lc(n.asset) === lc(asset)); const value = ns.reduce((t, n) => t + n.value, 0n); return { value, wei: scale == null ? null : value * BigInt(scale), notes: ns }; };
    return { wit: group(M.witAsset, M.witUnitScale), eth: group(M.ethAsset, M.ethUnitScale), lp: group(lpAsset, null), seen: new Set(at.keys()) };
  }
  async function nullifierSpent(nullifier) {
    const slot = '0x' + hex(keccak_256(hexToBytes(word(nullifier) + word(BigInt(NULLIFIER_SLOT)))));
    return BigInt(await need()('eth_getStorageAt', [poolAddress, slot, 'latest']) || '0x0') !== 0n;
  }
  // Blocks per log request. The site's own RPC serves at most 5,000 and some free ones far fewer, so this starts at the
  // page's setting and, when a span is refused, drops (to a floor of 50) for the rest of the visit, as the site's
  // other log reads do. Each span is retried once at the floor before giving up, so one flaky reply is not fatal.
  let span = Math.max(50, Math.floor(Number(logSpan) || 2000));
  async function getLogs({ topics, fromBlock, toBlock }) {
    const c = need();
    const toN = async (b) => (b === 'latest' ? BigInt(await c('eth_blockNumber', [])) : BigInt(b));
    const hi = await toN(toBlock), out = [];
    const get = (a, b) => c('eth_getLogs', [{ address: poolAddress, topics, fromBlock: '0x' + a.toString(16), toBlock: '0x' + b.toString(16) }]);
    for (let lo = BigInt(fromBlock); lo <= hi;) {
      const end = lo + BigInt(span) - 1n < hi ? lo + BigInt(span) - 1n : hi;
      try { out.push(...await get(lo, end)); lo = end + 1n; }
      catch (e) {
        if (span > 50) { span = Math.max(50, Math.floor(span / 4)); continue; }
        await new Promise((ok) => setTimeout(ok, 1200));
        out.push(...await get(lo, end)); lo = end + 1n;
      }
    }
    return out;
  }

  // ── relay fees ──
  const ceilDiv = (a, b) => (a + b - 1n) / b;
  // A sell's fee is paid in WIT. Tacit's relay names no fee asset for an OP_SWAP at all (relay-quote.js feeAssetOf:
  // 'swap' -> null), so its API gate lets swap fees through unpriced, and its pool pricer only finds 3-argument pools
  // at 30/100/5 bps, never this 200 bps fee-switch pool. So nothing on the relay values a WIT fee today. We size it
  // conservatively ourselves: the ETH share, converted at pool spot, plus 25% (spot less a 20% haircut), so it is worth
  // at least the floor if the relay ever does price it through a pool. Whether Tacit's settle service accepts an
  // unpriced WIT fee is NOT confirmed (its source is not public): see contracts/WITNESS-SPEC.md §17.
  const SELL_FEE_HAIRCUT_BPS = 2000n;
  const FETCH_MS = 20_000;
  async function readQuote(params) {
    const f = fetchImpl || globalThis.fetch.bind(globalThis);
    const q = new URLSearchParams({ asset: 'cETH', ...params });
    const res = await f(`${String(relayBase).replace(/\/$/, '')}/confidential/quote?${q}`, { signal: AbortSignal.timeout(FETCH_MS) });
    if (!res.ok) throw new Error(`fees: the relay could not quote (HTTP ${res.status})`);
    const j = await res.json();
    if (!/^\d+$/.test(String(j.gasAwareFloorUnits ?? ''))) throw new Error('fees: the relay quoted no settle floor');
    return j;
  }
  /// What the relay asks, right now, for: a tipped deposit of `amountWei` (tip in wei, and where it goes), each order's
  /// share of one batched swap of `orders` orders (`orderFee`, pool units of the order's input asset: tETH to buy, WIT to
  /// sell), and a relayed take-out (`takeOutFee`, tETH units, quoted for a take-out's own size). Read from GET
  /// /confidential/quote (the same quote Tacit's own page reads). `bufferBps` is added on top of the swap and take-out
  /// floors so a fee still clears if gas moves before the settle (the relay holds a job to the floor when it settles it,
  /// not when it is queued; dev/fees-montecarlo.mjs: 25% -> ~3% of batches refused when gas jumps, 50% -> under 1%).
  /// The deposit tip needs no buffer: the relay counts a tip that is at least half its quote at settle time.
  /// The relay's answer is external input: a zero floor or tip, or a floor above `maxFloorWei`, is refused, not used.
  async function quoteRelayFees({ amountWei = null, orders = 1, side = 'buy', reserves = null, bufferBps = 5000, maxTipBps = 500, maxFloorWei = 3n * 10n ** 15n } = {}) {
    if (!relayBase) throw new Error('fees: no relay given');
    const n = BigInt(orders);
    if (n < 1n || n > 256n) throw new Error('fees: 1 to 256 orders');
    if (!['buy', 'sell'].includes(side)) throw new Error('fees: side is buy or sell');
    const sane = (floor) => {
      if (floor <= 0n) throw new Error('fees: the relay quoted a zero settle floor, so nothing will be built');
      if (floor * BigInt(M.ethUnitScale) > BigInt(maxFloorWei)) throw new Error(`fees: the relay's settle floor (${floor} units) is above this page's limit`);
      return floor;
    };
    const buf = (x) => ceilDiv(x * (10000n + BigInt(bufferBps)), 10000n);
    const p = { effects: String(n + 1n) };
    if (amountWei != null) p.amountWei = BigInt(amountWei).toString();
    const [j, jOut] = await Promise.all([readQuote(p), readQuote({ effects: '2' })]); // a take-out is one fee leg: effects 2
    const floor = sane(BigInt(j.gasAwareFloorUnits));
    const out = { floorUnits: floor, bufferBps: Number(bufferBps), takeOutFee: feeLadderUp(buf(sane(BigInt(jOut.gasAwareFloorUnits)))), orders: Number(n), side };
    let orderFee = ceilDiv(buf(floor), n);
    if (side === 'sell') {
      const r = await reservesOr(reserves);
      if (!r) throw new Error('fees: the pool is not created');
      const ethIsA = lc(assetA) === lc(M.ethAsset);
      const rEth = BigInt(ethIsA ? r.reserveA : r.reserveB), rWit = BigInt(ethIsA ? r.reserveB : r.reserveA);
      if (!(rEth > 0n && rWit > 0n)) throw new Error('fees: the pool has no liquidity');
      orderFee = ceilDiv(orderFee * rWit * 10000n, rEth * (10000n - SELL_FEE_HAIRCUT_BPS));
    }
    out.orderFee = feeLadderUp(orderFee); // the settle program refuses a fee off its coarse ladder
    out.orderFeeAsset = side === 'buy' ? M.ethAsset : M.witAsset;
    if (amountWei != null) {
      if (!/^\d+$/.test(String(j.recommendedWrapTipWei ?? ''))) throw new Error('fees: the relay quoted no deposit tip');
      const named = String(j.recommendedTipRecipient || '');
      const to = TIP_RECIPIENTS.find((a) => lc(a) === lc(named));
      if (!to) throw new Error('fees: the relay named a tip address this page does not know, so nothing will be built');
      const tip = BigInt(j.recommendedWrapTipWei);
      if (tip <= 0n) throw new Error('fees: the relay quoted a zero tip, so nothing will be built');
      if (tip * 10000n > BigInt(amountWei) * BigInt(maxTipBps)) throw new Error(`fees: the relay asked more than ${Number(maxTipBps) / 100}% of this deposit as its tip`);
      out.tipWei = tip;
      out.tipRecipient = to;
    }
    return out;
  }
  /// Has `depositTx` landed, and does it carry the tip the relay looks for (worker/src/index.js wrapTipPaid): a
  /// WrappedWithTip log from the forwarder for this job's commit, to the tip address, for exactly this deposit? Waits for
  /// the receipt (the relay reads it when the job arrives; a job sent before the deposit is mined is counted as unpaid).
  async function checkTippedDeposit(job, depositTx, { waitMs = 120_000, pollMs = 2_000 } = {}) {
    const t = job.tipped;
    const until = Date.now() + waitMs;
    let r = null;
    for (;;) {
      r = await need()('eth_getTransactionReceipt', [depositTx]);
      if (r || Date.now() > until) break;
      await new Promise((ok) => setTimeout(ok, pollMs));
    }
    if (!r) throw new Error('settle: the tipped deposit is not mined yet: send the job once it is, or the relay counts it as unpaid');
    if (r.status !== '0x1') throw new Error('settle: the tipped deposit reverted');
    const want = [lc(T_WRAPPED_WITH_TIP), lc(t.commit), '0x' + strip(t.tipRecipient).toLowerCase().padStart(64, '0')];
    const hit = (r.logs || []).find((l) => lc(l.address) === lc(WRAP_TIP_FORWARDER)
      && want.every((x, i) => lc((l.topics || [])[i]) === x)
      && BigInt('0x' + strip(l.data).slice(0, 64)) === t.amountWei
      && BigInt('0x' + strip(l.data).slice(64, 128)) === t.tip);
    if (!hit) throw new Error('settle: that transaction is not this deposit\'s tipped wrap');
    return true;
  }
  /// Hand a job to the relay to prove AND send (settle mode): the only mode the relay batches. A tipped deposit must pass
  /// `depositTx` (its tx hash); with an rpc, the deposit is checked mined and tipped first. Resolves once the settle lands.
  async function settle(job, { depositTx = null, ...waitOpts } = {}) {
    const { type, op, leaves = [], outputs = null, memos = [] } = job;
    if (depositTx != null && !/^0x[0-9a-fA-F]{64}$/.test(String(depositTx))) throw new Error('settle: depositTx must be a tx hash');
    if (job.tipped) {
      if (!depositTx) throw new Error('settle: a tipped deposit needs its depositTx, or the relay counts it as unpaid');
      if (call) await checkTippedDeposit(job, depositTx, waitOpts);
    }
    const extra = { ...(depositTx ? { depositTx } : {}), ...(job.feeAsset ? { feeAsset: job.feeAsset } : {}) };
    if (outputs && memos.length > leaves.length) {
      guard.assertOutputsRecoverable({ leaves, outputs, memos: memos.slice(0, leaves.length) });
      return relayOf().settle({ type, op, leaves, lockMemos: memos, ...extra }, waitOpts);
    }
    return relayOf().settle({ type, op, leaves, ...(outputs ? { outputs } : {}), memos, ...extra }, waitOpts);
  }

  /// Hand a job to the relay in prove mode (the page sends the settle), as tacit-lite does. A swap's memo list runs past
  /// its leaves (the protocol-fee lock's empty memo), so its note memos are checked here and the list goes as it is.
  function submit(job, { depositTx = null, ...waitOpts } = {}) {
    const { type, op, leaves = [], outputs = null, memos = [] } = job;
    if (job.tipped && !depositTx) throw new Error('submit: a tipped deposit needs its depositTx, or the relay counts it as unpaid');
    const extra = { ...(depositTx ? { depositTx } : {}), ...(job.feeAsset ? { feeAsset: job.feeAsset } : {}) };
    if (outputs && memos.length > leaves.length) {
      guard.assertOutputsRecoverable({ leaves, outputs, memos: memos.slice(0, leaves.length) });
      return relayOf().prove({ type, op, leaves, lockMemos: memos, ...extra }, waitOpts);
    }
    return relayOf().prove({ type, op, leaves, ...(outputs ? { outputs } : {}), memos, ...extra }, waitOpts);
  }

  return {
    market: M, poolId: pid, lpAsset, assetA, assetB, pool, memo, guard, swap, lp, relay: relayOf,
    identity, chainBindingHex, deriveOutput, noteAnchor, noteFacts, wrapCalldata, approveCalldata,
    readPool, poolMinted, nextWrapIndex, quoteBuy, quoteSell,
    seedPool, buy, buildWrap, buildWrapSwap, swapNote, swapNotes, merge, sell, unwrap,
    notesIn, witBalance, keptNote, nullifierSpent, submit, settle, quoteRelayFees, checkTippedDeposit, tippedWrapCalldata,
    orderTicket, checkTicket, signOrder, checkSignedOrder, assembleSwap, settleBatch, orderLanded, batchPrice, batchOut, marginalOut, batchImpactBps, chainTime,
  };
}

/// One LeavesInserted log → [{ leaf, leafIndex, memo }] (memos past the leaves are lock-leaf memos, dropped).
export function decodeLeaves(log) {
  const h = strip(log.data);
  const w = (i) => BigInt('0x' + h.slice(i * 64, i * 64 + 64));
  const first = BigInt(log.topics[1]);
  const lAt = Number(w(0) / 32n), mAt = Number(w(1) / 32n);
  const nL = Number(w(lAt));
  const leaves = Array.from({ length: nL }, (_, k) => '0x' + h.slice((lAt + 1 + k) * 64, (lAt + 2 + k) * 64));
  const nM = Number(w(mAt));
  const memos = Array.from({ length: nM }, (_, k) => {
    const at = mAt + 1 + Number(w(mAt + 1 + k) / 32n);
    const len = Number(w(at));
    return '0x' + h.slice((at + 1) * 64, (at + 1) * 64 + len * 2);
  });
  const block = log.blockNumber != null ? Number(BigInt(log.blockNumber)) : null; // where to rebuild the note's path from
  return leaves.map((leaf, k) => ({ leaf, leafIndex: Number(first) + k, memo: memos[k] || '0x', block }));
}

function jsonRpc(url, fetchImpl) {
  let id = 0;
  return async (method, params) => {
    const f = fetchImpl || globalThis.fetch.bind(globalThis);
    const r = await (await f(url, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ jsonrpc: '2.0', id: ++id, method, params }) })).json();
    if (r.error) throw Object.assign(new Error(r.error.message || 'RPC error'), { data: r.error.data });
    return r.result;
  };
}
