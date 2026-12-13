// The slice of Tacit's dapp SDK the mint page needs, wired the way Tacit's own app wires it
// (vendor/tacit/confidential-pool-ux.js @ 71237ff: identity(), chainBindingHex(), deriveOutput(), the recovery guard
// and the relay), without the app's indexer, workers and snapshot machinery. Every cryptographic step is Tacit's code
// in vendor/tacit/, unmodified; this file only constructs it.
import { secp, keccak_256, sha256, hmac, bytesToHex, hexToBytes } from './vendor/tacit/vendor/tacit-deps.min.js';
import { makeConfidentialPool } from './vendor/tacit/confidential-pool.js';
import { makeConfidentialCdp } from './vendor/tacit/confidential-cdp.js';
import { makeConfidentialMemo } from './vendor/tacit/confidential-memo.js';
import { makeRecoveryGuard } from './vendor/tacit/confidential-recovery-guard.js';
import { makeConfidentialRelay } from './vendor/tacit/confidential-relay.js';
import { makeConfidentialDefiActions } from './vendor/tacit/confidential-defi-actions.js';
import { derivePositionOwnerPriv, deriveOutputKeys } from './vendor/tacit/confidential-recovery.js';
import { signSchnorr, SECP_N } from './vendor/tacit/bulletproofs.js';
import { randomScalar } from './vendor/tacit/bulletproofs-plus.js';
import { makeEvmWallet } from './vendor/tacit/evm-wallet.js';
import { prfBytesToScalar } from './vendor/tacit/prf-wallet.js';
import { zapPlanFor, zapSettleCalldata } from './vendor/tacit/lp-zap.js';
import { makeConfidentialOtc } from './vendor/tacit/confidential-otc.js';
import { makeConfidentialBid } from './vendor/tacit/confidential-bid.js';
import { makeConfidentialTransfer } from './vendor/tacit/confidential-transfer.js';
import { makeConfidentialStealth } from './vendor/tacit/confidential-stealth.js';
import { makeConfidentialAirdrop } from './vendor/tacit/confidential-airdrop.js';

export { zapPlanFor, zapSettleCalldata, bytesToHex, hexToBytes, keccak_256 };

const hex = (b) => bytesToHex(b);
const ZERO32 = '0x' + '00'.repeat(32);
const strip = (h) => String(h).replace(/^0x/, '');

export function makeTacitLite({ chainId, pool: poolAddress, relayBase, fetchImpl }) {
  const pool = makeConfidentialPool({ secp, keccak256: keccak_256, sha256 });
  const memo = makeConfidentialMemo({ secp, sha256, keccak256: keccak_256 });
  const cdp = makeConfidentialCdp({ keccak256: keccak_256, pool, signSchnorr });
  const ownKeys = new Map();
  const guard = makeRecoveryGuard({ memo, openKeyFor: (pub) => ownKeys.get(String(pub).toLowerCase()) || null });
  const relay = makeConfidentialRelay({ base: relayBase, others: [], fetchImpl: fetchImpl || globalThis.fetch.bind(globalThis), guard });

  // pool-ux identity(): the note-owner keys a Tacit wallet derives from its wallet key.
  function identity(walletPriv) {
    const priv = walletPriv instanceof Uint8Array ? walletPriv : hexToBytes(strip(walletPriv).padStart(64, '0'));
    const pub = secp.getPublicKey(priv, true);
    ownKeys.set('0x' + hex(pub), '0x' + hex(priv));
    const tag = new TextEncoder().encode('tacit-evm-cnote-secret-v1');
    const buf = new Uint8Array(priv.length + tag.length); buf.set(priv); buf.set(tag, priv.length);
    const secret = '0x' + hex(keccak_256(buf));
    return { priv, pubHex: '0x' + hex(pub), owner: pool.nkToOwner(secret), secret };
  }

  // pool-ux chainBindingHex(): keccak(chainid ‖ pool), what every proof is bound to.
  function chainBindingHex() {
    const cid = BigInt(chainId).toString(16).padStart(64, '0');
    const addr = strip(poolAddress).toLowerCase().padStart(40, '0');
    return '0x' + hex(keccak_256(hexToBytes(cid + addr)));
  }

  // pool-ux deriveOutput(): per-output keys (nk + blinding) re-derivable from the wallet key.
  const deriveOutput = (walletPriv, anchor, role, index = 0) =>
    deriveOutputKeys({ hmac, sha256, curveOrder: SECP_N }, walletPriv, anchor, role, index);

  // The position key, as Tacit's app derives it (btc-borrow.js): one per (wallet, controller, key nonce). Its x-only
  // public key is published as the position owner; the private key signs the redeem.
  function positionKey(walletPriv, controller, keyNonce = 0) {
    const ownerPriv = strip(derivePositionOwnerPriv({ hmac, sha256, curveOrder: secp.CURVE.n }, walletPriv, controller, keyNonce));
    const owner = '0x' + hex(secp.getPublicKey(hexToBytes(ownerPriv.padStart(64, '0')), true).slice(1));
    return { ownerPriv: '0x' + ownerPriv.padStart(64, '0'), owner };
  }

  const defi = (walletPriv) => makeConfidentialDefiActions({
    pool, cdp, farm: null, relay, id: identity(walletPriv), chainBindingHex, secp, ephRand: () => randomScalar(),
  });

  // The Archive mint: one OP_WRAP_CDP_MINT that locks `shares` LP shares (deposited by shieldShares to the returned
  // commit) behind the piece `controller` and mints its 1-unit note to this wallet. Keys are all re-derivable.
  function mintKeys(walletPriv, controller) {
    const { owner: positionOwner, ownerPriv } = positionKey(walletPriv, controller, 0);
    const piece = deriveOutput(walletPriv, positionOwner, 'cdpDebt', 0);
    const collateral = deriveOutput(walletPriv, positionOwner, 'lpShare', 0);
    return { positionOwner, positionOwnerPriv: ownerPriv, debtNk: piece.nk, debtBlinding: piece.blindingHex, collateralBlinding: collateral.blindingHex };
  }

  async function proveMint({ walletPriv, controller, lpShareId, shares, waitOpts }) {
    const k = mintKeys(walletPriv, controller);
    return defi(walletPriv).proveWrapCdpMint({
      controller, debtValue: 1n, rateSnapshot: '0x' + '00'.repeat(32),
      deposits: [{ asset: lpShareId, value: BigInt(shares), blinding: k.collateralBlinding }],
      debtBlinding: k.debtBlinding, positionOwner: k.positionOwner, debtNk: k.debtNk, waitOpts,
    });
  }

  // ── Holdings ──
  // A piece held privately is one note of the piece's debt asset, value 1, plus the position key that unlocks its backing.
  // `holding` = { nk, blinding, positionKey }: everything a holder needs besides the chain.
  //   - The minter's: all three re-derived from its wallet key and the piece (mintKeys).
  //   - A buyer's: nk and blinding re-derived from its wallet key and the sale's nonce (saleKeys), and the position key
  //     handed over by the seller (it was derived from the minter's wallet, so nobody else can re-derive it).
  function mintedHolding(walletPriv, controller) {
    const k = mintKeys(walletPriv, controller);
    return { nk: k.debtNk, blinding: k.debtBlinding, positionKey: k.positionOwnerPriv };
  }
  function boughtHolding(walletPriv, nonce, positionKey) {
    const s = saleKeys(walletPriv, nonce);
    return { nk: s.send.nk, blinding: s.receive.blindingHex, positionKey };
  }
  /// The x-only public key a position key publishes as the position's owner.
  const positionOwnerOf = (positionKey) => '0x' + hex(secp.getPublicKey(hexToBytes(strip(positionKey).padStart(64, '0')), true).slice(1));
  function noteOf(controller, holding) {
    const debtAsset = cdp.debtAssetId(controller);
    const { cx, cy } = pool.commitXY(1n, holding.blinding);
    const owner = pool.nkToOwner(holding.nk);
    const leaf = pool.leaf(debtAsset, cx, cy, owner);
    return { debtAsset, cx, cy, owner, leaf, nullifier: pool.nativeNu(owner, holding.nk, leaf) };
  }

  // ── Redeem ──
  // What identifies a held piece in the pool: the position leaf its mint opened (and that leaf's nullifier, which the
  // piece contract records), and the piece's own note leaf.
  /// The position a position key opens on `controller` when it holds `shares` LP shares: its leaf, and the nullifier the
  /// piece contract records for it (ArchiveEdition.position()). A key that gives the piece's recorded nullifier is the key.
  function positionFacts(controller, lpShareId, shares, positionKey) {
    const basketRootHex = cdp.basketRoot([cdp.basketLeg(lpShareId, BigInt(shares))]);
    const positionLeaf = cdp.positionLeaf(controller, cdp.debtAssetId(controller), basketRootHex, 1n, ZERO32, positionOwnerOf(positionKey), ZERO32);
    return { positionLeaf, positionNullifier: cdp.positionNullifier(positionLeaf) };
  }
  function redeemFacts(controller, lpShareId, shares, holding) {
    const n = noteOf(controller, holding);
    return { ...positionFacts(controller, lpShareId, shares, holding.positionKey), noteLeaf: n.leaf, noteNullifier: n.nullifier, debtAsset: n.debtAsset, cx: n.cx, cy: n.cy };
  }

  // The redeem (OP_CDP_CLOSE), built by Tacit's own closeCdp and proved by the relay in prove mode; the holder sends the
  // settle. `witness`: the piece note's and the position's paths, each against a root the pool knows. The backing comes
  // back as one TAC/cETH LP-share note to this wallet, keyed like Tacit's own CDP releases ('cdpRelease', anchored on the
  // position's owner) and with a recovery memo sealed to this wallet, so Tacit's wallet finds it too.
  async function proveRedeem({ walletPriv, controller, lpShareId, shares, witness, holding, waitOpts }) {
    const f = redeemFacts(controller, lpShareId, shares, holding);
    const positionOwner = positionOwnerOf(holding.positionKey);
    const rel = deriveOutput(walletPriv, positionOwner, 'cdpRelease', 0);
    return defi(walletPriv).closeCdp({
      controller, debtValue: 1n, rateSnapshot: ZERO32,
      basket: [{ asset: lpShareId, value: BigInt(shares) }],
      positionIndex: witness.position.index, positionPath: witness.position.path,
      spendRoot: witness.note.root, cdpPositionRoot: witness.position.root,
      releaseBlindings: [rel.blindingHex], releaseNks: [rel.nk],
      debtNotes: [{ cx: f.cx, cy: f.cy, value: 1n, owner: pool.nkToOwner(holding.nk), blinding: holding.blinding, nk: holding.nk, leafIndex: witness.note.index, path: witness.note.path }],
      positionOwner, positionOwnerPriv: '0x' + strip(holding.positionKey).padStart(64, '0'),
      selfSettle: async (r) => r, // prove only: the page sends the settle from the holder's wallet
      waitOpts,
    });
  }

  // ── Private sale (Tacit's OP_OTC) ──
  // A three-step handshake, as in Tacit's own OTC tab: the seller (maker) offers its piece note for `price` cETH; the buyer
  // (taker) countersigns; the seller signs last, has the relay prove the swap, and sends the settle. One proof swaps the
  // two notes atomically: the piece arrives only if the payment leaves, and the reverse.
  //
  // Every key on both sides comes from the sale's own random `nonce` and that side's wallet key, so it's fresh for this
  // sale and re-derivable: the buyer's payment note and the piece it receives ('send' / 'receive'), the seller's ETH
  // ('receive'). Each leg reveals its note's nk to the other side (the proof needs both), and a received note shares its
  // leg's nk, so per-sale keys keep that from exposing anything else. Spending a note also needs its blinding, which
  // never leaves its owner.
  const otc = makeConfidentialOtc({ keccak256: keccak_256, pool });
  const saleAnchor = (nonce) => '0x' + hex(keccak_256(new Uint8Array([...new TextEncoder().encode('archive-sale-v1'), ...hexToBytes(strip(nonce).padStart(64, '0'))])));
  function saleKeys(walletPriv, nonce) {
    const a = saleAnchor(nonce);
    return { send: deriveOutput(walletPriv, a, 'send', 0), receive: deriveOutput(walletPriv, a, 'receive', 0) };
  }
  const ephRand = () => randomScalar();
  function sealOwn(walletPriv, note) {
    const id = identity(walletPriv);
    const outputs = [{ ...note, ownerPub: id.pubHex }];
    const memos = guard.sealMemosForOutputs({ outputs, ephRand });
    guard.assertOutputsRecoverable({ leaves: [pool.leaf(note.asset, note.cx, note.cy, note.owner)], outputs, memos });
    return { memo: memos[0], output: outputs[0] };
  }

  /// The buyer's payment: `amountWei` of ETH moved into Tacit as one cETH note keyed for this sale. Built like Tacit's
  /// buildWrap (an on-chain wrap() deposit, then an OP_WRAP proof that turns the deposit into a note), with this sale's
  /// keys instead of the wallet's running wrap index, and a recovery memo so Tacit's wallet sees the note too.
  function buildPayment({ walletPriv, nonce, ethAsset, amountWei, unitScale = 10n ** 10n }) {
    const amount = BigInt(amountWei);
    if (amount <= 0n || amount % unitScale !== 0n) throw new Error('payment: amount not aligned to the pool\'s unit');
    const value = amount / unitScale;
    const k = saleKeys(walletPriv, nonce).send;
    const owner = pool.nkToOwner(k.nk);
    const { cx, cy } = pool.commitXY(value, k.blindingHex);
    const leaf = pool.leaf(ethAsset, cx, cy, owner);
    const commit = pool.depositCommit(cx, cy, owner);
    const depositId = pool.depositId(ethAsset, value, cx, cy, owner);
    const cb = chainBindingHex();
    const ctx = pool.intentContext('tacit-wrap-intent-v1', cb, ethAsset, depositId, [[cx, cy, owner]], [value]);
    const sig = pool.openingSigma(value, k.blindingHex, ctx, pool.deriveOpeningNonce(k.blindingHex, ctx, 'wrap'));
    const sealed = sealOwn(walletPriv, { value, blinding: k.blindingHex, secret: k.nk, asset: ethAsset, owner, cx, cy });
    return {
      leaf, commit, depositId, value, amount,
      wrapOp: { chainBinding: cb, asset: ethAsset, value: value.toString(), cx, cy, owner, sigR: sig.R, sigZ: sig.z },
      outputs: [sealed.output], memos: [sealed.memo],
    };
  }
  const provePayment = (built, { depositTx, ...waitOpts } = {}) =>
    relay.prove({ type: 'wrap', op: built.wrapOp, leaves: [built.leaf], outputs: built.outputs, memos: built.memos, ...(depositTx ? { depositTx } : {}) }, waitOpts);

  /// The payment note of sale (or bid) `nonce`, `price` pool units of cETH, from its wallet's keys: what buildPayment made.
  function paymentNote(walletPriv, nonce, ethAsset, price) {
    const k = saleKeys(walletPriv, nonce).send;
    const owner = pool.nkToOwner(k.nk);
    const { cx, cy } = pool.commitXY(BigInt(price), k.blindingHex);
    const leaf = pool.leaf(ethAsset, cx, cy, owner);
    return { asset: ethAsset, value: BigInt(price), blinding: k.blindingHex, secret: k.nk, owner, cx, cy, leaf, nullifier: pool.nativeNu(owner, k.nk, leaf) };
  }
  /// Take a payment note back out of Tacit as ETH to `recipient`: Tacit's buildUnwrap (pool-ux @ 71237ff), self-settled
  /// (no relay fee; the wallet sends the settle). `paths` = { root, index, path } of the note in the pool's note tree.
  /// Spending it also voids the reply or bid it funded: the seller's settle needs this same note.
  function proveReclaim({ walletPriv, nonce, ethAsset, price, recipient, paths, waitOpts, ttlSecs = 6 * 3600 }) {
    const n = paymentNote(walletPriv, nonce, ethAsset, price);
    const cb = chainBindingHex();
    const to = '0x' + strip(recipient).toLowerCase();
    if (!/^0x[0-9a-f]{40}$/.test(to)) throw new Error('reclaim: recipient must be an address');
    const deadline = BigInt(Math.ceil((Math.floor(Date.now() / 1000) + ttlSecs) / 600) * 600); // pool-ux coarseDeadline
    const ctx = pool.intentContext('tacit-unwrap-intent-v1', cb, n.asset, '0x' + '0'.repeat(24) + strip(to), [[n.cx, n.cy, n.owner]], [n.value, 0n, deadline]);
    const sig = pool.openingSigma(n.value, n.blinding, ctx, pool.deriveOpeningNonce(n.blinding, ctx, 'unwrap'));
    const op = {
      chainBinding: cb, spendRoot: paths.root, asset: n.asset, cx: n.cx, cy: n.cy, owner: n.owner,
      leafIndex: Number(paths.index), path: paths.path, nk: n.secret, secret: n.secret, value: String(n.value),
      recipient: to, fee: '0', deadline: deadline.toString(), sigR: sig.R, sigZ: sig.z,
    };
    return relay.prove({ type: 'unwrap', op, memos: [] }, waitOpts);
  }

  /// Step 1, the seller: an offer of the piece note in `holding` for `price` (pool units of cETH) until `deadline`. Carries
  /// the seller's leg unsigned (its notes' commitments and nk; it signs last, over the buyer's notes too), where its note
  /// went into the pool (`block`, so the buyer can check it's there), and the position key for the buyer.
  function makeOffer({ walletPriv, controller, holding, block, price, deadline, ethAsset, nonce }) {
    const r = saleKeys(walletPriv, nonce).receive;
    const n = noteOf(controller, holding);
    const leg = otc.buildLeg({ owner: n.owner, nk: holding.nk, inAmount: 1n, inR: BigInt(holding.blinding), inLeafIndex: 0, inPath: [], give: 1n, recvValue: BigInt(price), recvR: BigInt(r.blindingHex) });
    return {
      v: 1, chainBinding: chainBindingHex(), piece: controller, assetA: n.debtAsset, assetB: ethAsset, vA: '1', vB: String(price), deadline: String(deadline), nonce,
      maker: { owner: leg.owner, nk: holding.nk, in: { cx: leg.in.cx, cy: leg.in.cy }, recv: { cx: leg.recv.cx, cy: leg.recv.cy }, block: Number(block) },
      positionKey: '0x' + strip(holding.positionKey).padStart(64, '0'),
    };
  }

  /// What a buyer's page checks in an offer before paying, from the offer alone (the chain checks come on top: the
  /// note is in the pool and unspent, the position key opens the piece's live position, the price and deadline). Also
  /// reads a reply (which has no position key).
  function readOffer(offer) {
    const fail = (m) => { throw new Error(`This link isn't a valid offer: ${m}.`); };
    if (!offer || offer.v !== 1) fail('unknown format');
    if (String(offer.chainBinding).toLowerCase() !== chainBindingHex().toLowerCase()) fail('it was made for another chain or pool');
    if (String(offer.assetA).toLowerCase() !== cdp.debtAssetId(offer.piece).toLowerCase()) fail('what it sells is not the piece it names');
    if (BigInt(offer.vA) !== 1n) fail('it sells more than one unit');
    if (!(BigInt(offer.vB) > 0n)) fail('it has no price');
    const m = offer.maker;
    if (!m || String(pool.nkToOwner(m.nk)).toLowerCase() !== String(m.owner).toLowerCase()) fail('the seller\'s keys don\'t match');
    const makerLeaf = pool.leaf(offer.assetA, m.in.cx, m.in.cy, m.owner);
    return { makerLeaf, makerNullifier: pool.nativeNu(m.owner, m.nk, makerLeaf), positionOwner: offer.positionKey ? positionOwnerOf(offer.positionKey) : null };
  }
  const makerCtxLeg = (m) => ({ owner: m.owner, in: { cx: m.in.cx, cy: m.in.cy }, recv: { cx: m.recv.cx, cy: m.recv.cy }, change: null });

  /// Step 2, the buyer: countersign, spending the payment note (exactly the price, so no change) and receiving the piece
  /// into a note of its own. Returns the reply for the seller: the offer (less the position key, which the seller has)
  /// with the buyer's signed leg and a recovery memo sealed to the buyer, so Tacit's wallet finds the piece too.
  function countersign({ walletPriv, offer }) {
    const s = saleKeys(walletPriv, offer.nonce);
    const owner = pool.nkToOwner(s.send.nk);
    const vA = BigInt(offer.vA), vB = BigInt(offer.vB);
    const t = otc.buildLeg({ owner, nk: s.send.nk, inAmount: vB, inR: BigInt(s.send.blindingHex), inLeafIndex: 0, inPath: [], give: vB, recvValue: vA, recvR: BigInt(s.receive.blindingHex) });
    const ctx = otc.composeCtx({ assetA: offer.assetA, assetB: offer.assetB, chainBinding: offer.chainBinding, vA, vB, maker: makerCtxLeg(offer.maker), taker: t, deadline: BigInt(offer.deadline) });
    otc.signLegs(t, ctx, 'taker');
    const { memo } = sealOwn(walletPriv, { value: vA, blinding: s.receive.blindingHex, secret: s.send.nk, asset: offer.assetA, owner, cx: t.recv.cx, cy: t.recv.cy });
    const { positionKey, ...rest } = offer;
    return {
      ...rest,
      taker: { owner, nk: s.send.nk, in: { cx: t.in.cx, cy: t.in.cy, sig: t.in.sig }, recv: { cx: t.recv.cx, cy: t.recv.cy, sig: t.recv.sig }, memo },
    };
  }
  /// The leaves the buyer's notes are (its payment, and the piece it receives once the sale settles).
  function takerLeaves(reply) {
    const t = reply.taker;
    return { pay: pool.leaf(reply.assetB, t.in.cx, t.in.cy, t.owner), piece: pool.leaf(reply.assetA, t.recv.cx, t.recv.cy, t.owner),
      payNullifier: pool.nativeNu(t.owner, t.nk, pool.leaf(reply.assetB, t.in.cx, t.in.cy, t.owner)) };
  }

  /// What a posted reply says was paid, checked from the reply alone: the buyer signed an opening of its payment note at
  /// exactly that price (and of its piece note at one unit), under the deal's terms. A copy of a real reply with another
  /// price fails here. Returns the price and the buyer's leaves; whether it settled is the chain's to say.
  function readSale(reply) {
    readOffer(reply);
    const T = reply.taker, vA = BigInt(reply.vA), vB = BigInt(reply.vB);
    if (!T?.in?.sig || !T?.recv?.sig) throw new Error('Not a valid reply: unsigned.');
    const leg = (x) => ({ owner: x.owner, in: { cx: x.in.cx, cy: x.in.cy }, recv: { cx: x.recv.cx, cy: x.recv.cy }, change: null });
    const ctx = otc.composeCtx({ assetA: reply.assetA, assetB: reply.assetB, chainBinding: reply.chainBinding, vA, vB, maker: leg(reply.maker), taker: leg(T), deadline: BigInt(reply.deadline ?? 0) });
    if (!pool.verifyOpeningSigma(T.in.cx, T.in.cy, vB, T.in.sig.R, T.in.sig.z, ctx) || !pool.verifyOpeningSigma(T.recv.cx, T.recv.cy, vA, T.recv.sig.R, T.recv.sig.z, ctx))
      throw new Error('Not a valid reply: its signatures don\'t hold.');
    return { price: vB, ...takerLeaves(reply) };
  }

  /// Step 3, the seller: sign last and have the relay prove the swap (prove mode; the seller sends the settle). `paths`:
  /// both input notes' paths against one root the pool knows ({ root, maker: {index, path}, taker: {index, path} }).
  /// Everything is checked here first with Tacit's own verifyOtc, the buyer's signatures included.
  async function proveSale({ walletPriv, reply, holding, paths, waitOpts }) {
    const r = saleKeys(walletPriv, reply.nonce).receive;
    const vA = BigInt(reply.vA), vB = BigInt(reply.vB), deadline = BigInt(reply.deadline);
    const n = noteOf(reply.piece, holding);
    const m = otc.buildLeg({ owner: n.owner, nk: holding.nk, inAmount: 1n, inR: BigInt(holding.blinding), inLeafIndex: paths.maker.index, inPath: paths.maker.path, give: vA, recvValue: vB, recvR: BigInt(r.blindingHex) });
    const same = (a, b) => String(a).toLowerCase() === String(b).toLowerCase();
    if (!same(m.owner, reply.maker.owner) || !same(m.in.cx, reply.maker.in.cx) || !same(m.in.cy, reply.maker.in.cy) || !same(m.recv.cx, reply.maker.recv.cx) || !same(m.recv.cy, reply.maker.recv.cy))
      throw new Error('This reply answers an offer made by another wallet, or for another piece. Nothing was sent.');
    const T = reply.taker;
    const t = { owner: T.owner, nk: T.nk, in: { cx: T.in.cx, cy: T.in.cy, amount: vB, leafIndex: paths.taker.index, path: paths.taker.path, sig: T.in.sig },
      recv: { cx: T.recv.cx, cy: T.recv.cy, amount: vA, sig: T.recv.sig }, change: null };
    const ctx = otc.composeCtx({ assetA: reply.assetA, assetB: reply.assetB, chainBinding: reply.chainBinding, vA, vB, maker: m, taker: t, deadline });
    otc.signLegs(m, ctx, 'maker');
    const deal = otc.assembleOtc({ assetA: reply.assetA, assetB: reply.assetB, vA, vB, chainBinding: reply.chainBinding, spendRoot: paths.root, maker: m, taker: t, deadline });
    const { leaves } = otc.verifyOtc(deal, { merkleRootFrom: pool.merkleRootFrom }); // [buyer's piece, seller's ETH]
    const mine = sealOwn(walletPriv, { value: vB, blinding: r.blindingHex, secret: holding.nk, asset: reply.assetB, owner: m.owner, cx: m.recv.cx, cy: m.recv.cy });
    // The buyer's piece note is seed-derived on the buyer's side (its page re-derives the keys); the memo the buyer sealed
    // rides along for Tacit's wallet. The seller's own memo is checked against its own key by the guard.
    const outputs = [{ seedDerived: true }, mine.output];
    const p = await relay.prove({ type: 'otc', op: otc.toWireOp(deal), leaves, outputs, memos: [T.memo, mine.memo] }, waitOpts);
    return { ...p, leaves };
  }

  const evmWallet = () => makeEvmWallet({ secp, sha256, keccak256: keccak_256, bytesToHex, hexToBytes, prfBytesToScalar, netName: 'mainnet' });

  // ── Standing bids (Tacit's OP_BID), for the board ──
  // A buyer funds a bid in advance (a cETH note of exactly the price, moved in like a private sale's payment) and
  // presigns it with Tacit's own presignBidGrid; the presigned bid is public (posted to the board). Any holder of the piece
  // can fill it later with the buyer offline: the holder signs its own leg, the relay proves the swap, the holder sends the
  // settle. What the buyer receives is keyed by a bid secret only the buyer can derive (from its wallet and the bid), so
  // the filler never learns how to spend it. One fill, the whole piece: min = max = increment = 1.
  const bidLib = makeConfidentialBid({ keccak256: keccak_256, pool });
  const BID_BUYER_TAG = 'tacit-bid-buyer-v1'; // confidential-bid.js's buyer intent tag (to check a posted bid's signatures)
  const toBig = (x) => (typeof x === 'bigint' ? x : BigInt(x));
  const jsonSafe = (o) => JSON.parse(JSON.stringify(o, (_, v) => (typeof v === 'bigint' ? v.toString() : v)));
  function bidKeys(walletPriv, nonce, ethAsset, price) {
    const s = saleKeys(walletPriv, nonce); // the funding note is a sale payment's note (buildPayment, same nonce)
    const seed = deriveOutput(walletPriv, saleAnchor(nonce), 'claim', 0).blindingHex;
    const owner = pool.nkToOwner(s.send.nk);
    const { cx, cy } = pool.commitXY(BigInt(price), s.send.blindingHex);
    const bidSecret = pool.deriveBidSecret(seed, cx, cy);
    return { fund: s.send, owner, fundCx: cx, fundCy: cy, bidSecret };
  }
  const bidRecvBlinding = (bidSecret, assetA) => '0x' + pool.deriveNote(bidSecret, assetA, 1).blinding.toString(16).padStart(64, '0');

  /// The buyer: a presigned bid of `price` (pool units of cETH) for the piece `controller` until `deadline`, funded by
  /// this sale nonce's payment note (already in the pool, from `fundBlock`). Returns the board post: the shareable bid
  /// (no secrets), where its funding note went in, and a recovery memo for the piece it would receive.
  function makeBid({ walletPriv, controller, nonce, price, deadline, ethAsset, fundBlock }) {
    const k = bidKeys(walletPriv, nonce, ethAsset, price);
    const assetA = cdp.debtAssetId(controller);
    const b = bidLib.buildBid({ assetA, assetB: ethAsset, minFill: 1n, maxFill: 1n, price: BigInt(price), increment: 1n, chainBinding: chainBindingHex(), spendRoot: ZERO32,
      buyerOwner: k.owner, nk: k.fund.nk, fundRSecp: k.fund.blindingHex, fundLeafIndex: 0, fundPath: [], bidSecret: k.bidSecret });
    b.deadline = BigInt(deadline);
    const shared = bidLib.toShareableBid(bidLib.presignBidGrid(b));
    const recv = shared.grid['1'].buyerRecvA;
    const { memo } = sealOwn(walletPriv, { value: 1n, blinding: bidRecvBlinding(k.bidSecret, assetA), secret: k.fund.nk, asset: assetA, owner: k.owner, cx: recv.cx, cy: recv.cy });
    return { v: 1, piece: controller, nonce, fundBlock: Number(fundBlock), bid: jsonSafe(shared), recvMemo: memo };
  }

  /// What any page checks in a posted bid from the post alone (the chain checks come on top: the funding note is in the
  /// pool at fundBlock and unspent, the deadline): the asset is the piece's, one unit at one price, the buyer's
  /// presigned signatures hold. Returns the leaves and nullifier to look for.
  function readBid(post, ethAsset) {
    const fail = (m) => { throw new Error(`Not a valid bid: ${m}.`); };
    const b = post?.bid;
    if (!post || post.v !== 1 || !b || !b.fund || !b.grid?.['1']) fail('unknown format');
    if (String(b.chainBinding).toLowerCase() !== chainBindingHex().toLowerCase()) fail('made for another chain or pool');
    if (String(b.assetA).toLowerCase() !== cdp.debtAssetId(post.piece).toLowerCase()) fail('not for the piece it names');
    if (String(b.assetB).toLowerCase() !== String(ethAsset).toLowerCase()) fail('not paid in ETH');
    const price = toBig(b.price);
    if (toBig(b.minFill) !== 1n || toBig(b.maxFill) !== 1n || toBig(b.increment) !== 1n || !(price > 0n) || toBig(b.vFund) !== price) fail('not one piece at one price');
    if (String(pool.nkToOwner(b.fund.nk)).toLowerCase() !== String(b.buyerOwner).toLowerCase()) fail('its keys don\'t match');
    const g = b.grid['1'], recv = g.buyerRecvA;
    const ctx = pool.intentContext(BID_BUYER_TAG, b.chainBinding, b.assetA, b.assetB, [[b.fund.cx, b.fund.cy, b.buyerOwner], [recv.cx, recv.cy, b.buyerOwner]], [1n, 1n, price, 1n, 1n, toBig(b.deadline ?? 0)]);
    if (!pool.verifyOpeningSigma(b.fund.cx, b.fund.cy, price, g.fundSig.R, g.fundSig.z, ctx) || !pool.verifyOpeningSigma(recv.cx, recv.cy, 1n, recv.sig.R, recv.sig.z, ctx)) fail('its signatures don\'t hold');
    const fundLeaf = pool.leaf(b.assetB, b.fund.cx, b.fund.cy, b.buyerOwner);
    return { price, deadline: Number(toBig(b.deadline ?? 0)), fundLeaf, fundNullifier: pool.nativeNu(b.buyerOwner, b.fund.nk, fundLeaf), recvLeaf: pool.leaf(b.assetA, recv.cx, recv.cy, b.buyerOwner) };
  }
  const shareableOf = (b) => ({ ...b, minFill: toBig(b.minFill), maxFill: toBig(b.maxFill), price: toBig(b.price), increment: toBig(b.increment), vFund: toBig(b.vFund), deadline: toBig(b.deadline ?? 0) });

  /// The holder: fill a posted bid with the piece note in `holding`. `paths`: the holder's note and the bid's funding
  /// note against one root ({ root, seller: {index, path}, fund: {index, path} }). Checked with Tacit's verifyBid first;
  /// the relay proves it (prove mode) and the holder sends the settle.
  async function proveBidFill({ walletPriv, post, holding, paths, ethAsset, waitOpts }) {
    readBid(post, ethAsset);
    const r = saleKeys(walletPriv, post.nonce).receive;
    const n = noteOf(post.piece, holding);
    const filled = bidLib.fillPresignedBid(shareableOf(post.bid), { chosenF: 1n, sellerOwner: n.owner, sellerNk: holding.nk, sellerInAmount: 1n,
      sellerInRSecp: holding.blinding, sellerInLeafIndex: paths.seller.index, sellerInPath: paths.seller.path, sellerRecvRSecp: r.blindingHex, fee: 0n });
    filled.spendRoot = paths.root;
    filled.fund = { ...filled.fund, leafIndex: paths.fund.index, path: paths.fund.path };
    const { leaves } = bidLib.verifyBid(filled, { merkleRootFrom: pool.merkleRootFrom }); // [buyer's piece, holder's ETH]
    const mine = sealOwn(walletPriv, { value: filled.pay, blinding: r.blindingHex, secret: holding.nk, asset: filled.assetB, owner: n.owner, cx: filled.sellerRecvB.cx, cy: filled.sellerRecvB.cy });
    const p = await relay.prove({ type: 'bid', op: bidLib.toWireOp(filled), leaves, outputs: [{ seedDerived: true }, mine.output], memos: [post.recvMemo || '0x', mine.memo] }, waitOpts);
    return { ...p, leaves };
  }

  /// The buyer's note for a piece won by its bid (nonce): re-derived from its wallet key and the bid.
  function bidHolding(walletPriv, post, ethAsset, positionKey) {
    const k = bidKeys(walletPriv, post.nonce, ethAsset, toBig(post.bid.price));
    return { nk: k.fund.nk, blinding: bidRecvBlinding(k.bidSecret, cdp.debtAssetId(post.piece)), positionKey };
  }
  /// Whether a posted bid is this wallet's (its funding note is keyed by this wallet and the bid's nonce).
  const isMyBid = (walletPriv, post, ethAsset) => String(bidKeys(walletPriv, post.nonce, ethAsset, toBig(post.bid.price)).owner).toLowerCase() === String(post.bid.buyerOwner).toLowerCase();


  // ── Gifts (Tacit's private send: OP_STEALTH_LOCK, then OP_STEALTH_CLAIM or, after the deadline, OP_STEALTH_REFUND) ──
  // The giver locks its piece note under a one-time key that a gift key opens, and hands the gift key over in a link,
  // with the piece's redeem key. Whoever holds the link claims the note into a note of its own, until the deadline; after
  // it, the giver can take an unclaimed gift back. Built as Tacit's own private send builds it (pool-ux _stealthBuild @
  // 71237ff): the lock memo is the recipient's part (sealed to the gift key's public key) and the sender's tail (sealed to
  // the giver's Tacit key), so Tacit's app lists the lock too and can refund it. The gift key and everything else the giver
  // needs are re-derived from its wallet key and the gift's random nonce.
  const ct = makeConfidentialTransfer({ keccak256: keccak_256 });
  const stealth = makeConfidentialStealth({ keccak256: keccak_256, secp, signSchnorr, curveOrder: SECP_N, pool, transfer: ct });
  const drop = makeConfidentialAirdrop({ stealth, secp, sha256, keccak256: keccak_256, curveOrder: SECP_N, pool, transfer: ct });
  const giftAnchor = (nonce) => '0x' + hex(keccak_256(new Uint8Array([...new TextEncoder().encode('archive-gift-v1'), ...hexToBytes(strip(nonce).padStart(64, '0'))])));
  const keyBytes = (k) => hexToBytes(strip(k).padStart(64, '0'));
  function giftKeys(walletPriv, nonce) {
    const a = giftAnchor(nonce);
    const k0 = deriveOutput(walletPriv, a, 'send', 0), k1 = deriveOutput(walletPriv, a, 'send', 1);
    return { giftKey: k0.nk, ephemeralPriv: k0.blindingHex, lBlinding: k1.blindingHex, refundPriv: k1.nk };
  }
  const GIFT_FIELDS = ['piece', 'nonce', 'giftKey', 'ephemeralPub', 'lBlinding', 'refundPub', 'positionKey'];
  /// The lock a gift link names, from the link alone: its leaf, its nullifier (spent once, by the claim or the refund) and
  /// the one-time key that signs the claim. Throws on a link that isn't a gift's.
  function readGift(g) {
    const fail = (m) => { throw new Error(`This link isn't a valid gift: ${m}.`); };
    if (!g || g.v !== 1) fail('unknown format');
    if (String(g.chainBinding).toLowerCase() !== chainBindingHex().toLowerCase()) fail('it was made for another chain or pool');
    for (const f of GIFT_FIELDS) if (!/^0x[0-9a-fA-F]{40,66}$/.test(String(g[f] || ''))) fail(`its ${f} is missing or cut off`);
    const deadline = BigInt(g.deadline || 0);
    if (!(deadline > 0n)) fail('it has no claim-by time');
    let L;
    try {
      const asset = cdp.debtAssetId(g.piece);
      const { cx: lCx, cy: lCy } = pool.commitXY(1n, g.lBlinding);
      const { oneTimePriv, ownerPub } = stealth.recoverOneTimeKey({ recipientSpendPriv: g.giftKey, ephemeralPub: g.ephemeralPub });
      const lockLeaf = stealth.stealthLockLeafBlind(asset, lCx, lCy, ownerPub, deadline, g.refundPub);
      L = { asset, lCx, lCy, ownerPub, oneTimePriv, deadline, lockLeaf, lockNullifier: pool.nullifier(lockLeaf) };
    } catch { fail('its keys don\'t fit together'); }
    return { ...L, positionOwner: positionOwnerOf(g.positionKey) };
  }
  /// Step 1, the giver: lock the piece note in `holding` until `deadline` (unix seconds). `paths` = { root, index, path }
  /// of the note in the pool's note tree. Returns the op, its lock memo, and the link (less where the lock landed, which the
  /// page adds once it settles).
  /// A gift's link, re-derived by the wallet that gave it (from the piece, the nonce, the deadline and the redeem key).
  function giftLinkFor({ walletPriv, controller, nonce, deadline, positionKey }) {
    const k = giftKeys(walletPriv, nonce);
    const giftPub = '0x' + hex(secp.getPublicKey(keyBytes(k.giftKey), true));
    const { ephemeralPub } = stealth.oneTimeAddress({ recipientSpendPub: giftPub, ephemeralPriv: k.ephemeralPriv });
    const refundPub = '0x' + hex(secp.getPublicKey(keyBytes(k.refundPriv), true).slice(1));
    return {
      v: 1, chainBinding: chainBindingHex(), piece: controller, nonce, deadline: BigInt(deadline).toString(), giftKey: k.giftKey, ephemeralPub, lBlinding: k.lBlinding, refundPub,
      positionKey: '0x' + strip(positionKey).padStart(64, '0'),
    };
  }
  /// Whether `walletPriv` gave this gift (so it can take it back after the deadline).
  const isMyGift = (walletPriv, gift) => giftLinkFor({ walletPriv, controller: gift.piece, nonce: gift.nonce, deadline: gift.deadline, positionKey: gift.positionKey }).refundPub.toLowerCase() === String(gift.refundPub).toLowerCase();
  function makeGift({ walletPriv, controller, holding, paths, deadline, nonce }) {
    const k = giftKeys(walletPriv, nonce);
    const n = noteOf(controller, holding);
    const giftPub = '0x' + hex(secp.getPublicKey(keyBytes(k.giftKey), true));
    const { ephemeralPub, ownerPub } = stealth.oneTimeAddress({ recipientSpendPub: giftPub, ephemeralPriv: k.ephemeralPriv });
    const refundPub = '0x' + hex(secp.getPublicKey(keyBytes(k.refundPriv), true).slice(1));
    const cb = chainBindingHex(), dl = BigInt(deadline);
    const op = stealth.buildStealthLock({
      chainBinding: cb, asset: n.debtAsset, locker: n.owner, refundPub, ownerPub, amount: 1n, deadline: dl, spendRoot: paths.root,
      nNote: { cx: n.cx, cy: n.cy, blinding: holding.blinding, leafIndex: Number(paths.index), path: paths.path, secret: holding.nk }, lBlinding: k.lBlinding,
    });
    const id = identity(walletPriv);
    const memoHex = drop.sealStealthMemo({ recipientSpendPub: giftPub, ephemeralPriv: k.ephemeralPriv, asset: n.debtAsset, amount: 1n, lBlinding: k.lBlinding, deadline: dl, refundPub })
      + strip(drop.sealStealthSenderTail({ senderPriv: '0x' + hex(id.priv), ephemeralPub, asset: n.debtAsset, amount: 1n, lBlinding: k.lBlinding, deadline: dl, refundPriv: k.refundPriv, ownerPub, recipientPub: giftPub }));
    const link = giftLinkFor({ walletPriv, controller, nonce, deadline: dl, positionKey: holding.positionKey });
    if (readGift(link).lockLeaf.toLowerCase() !== String(op.lockLeaf).toLowerCase()) throw new Error('gift: the link would not open this lock');
    return { op, memo: memoHex, lockLeaf: op.lockLeaf, noteNullifier: n.nullifier, link };
  }
  const proveGift = (g, waitOpts) => relay.prove({ type: 'stealthlock', op: g.op, lockMemos: [g.memo], memos: [g.memo] }, waitOpts);

  /// The note a claimed gift becomes, the claimer's: re-derived from its wallet key and the gift's nonce.
  function giftHolding(walletPriv, nonce, positionKey) {
    const c = deriveOutput(walletPriv, giftAnchor(nonce), 'claim', 0);
    return { nk: c.nk, blinding: c.blindingHex, positionKey };
  }
  /// The note a gift taken back becomes, the giver's.
  function takenBackHolding(walletPriv, nonce, positionKey) {
    const b = deriveOutput(walletPriv, giftAnchor(nonce), 'refund', 0);
    return { nk: b.nk, blinding: b.blindingHex, positionKey };
  }
  /// Step 2, whoever holds the link: claim the lock into a note of its own (no relay fee; the page sends the settle).
  /// `witness` = { root, index, path } of the lock in the pool's lock tree.
  function proveClaim({ walletPriv, gift, witness, waitOpts }) {
    const L = readGift(gift);
    const h = giftHolding(walletPriv, gift.nonce, gift.positionKey);
    const mOwner = pool.nkToOwner(h.nk);
    const claim = stealth.buildStealthClaim({
      chainBinding: chainBindingHex(), asset: L.asset, lCx: L.lCx, lCy: L.lCy, ownerPub: L.ownerPub, amount: 1n, deadline: L.deadline, locker: gift.refundPub,
      lBlinding: gift.lBlinding, lockSetRoot: witness.root, lIndex: Number(witness.index), lPath: witness.path, oneTimePriv: L.oneTimePriv, mOwner, fee: 0n, mBlinding: h.blinding,
    });
    const leaf = pool.leaf(L.asset, claim.mCx, claim.mCy, mOwner);
    const sealed = sealOwn(walletPriv, { value: 1n, blinding: h.blinding, secret: h.nk, asset: L.asset, owner: mOwner, cx: claim.mCx, cy: claim.mCy });
    return relay.prove({ type: 'stealthclaim', op: { ...claim, mRange: '0x' + hex(claim.mRange) }, leaves: [leaf], outputs: [sealed.output], memos: [sealed.memo] }, waitOpts)
      .then((p) => ({ ...p, leaf }));
  }
  /// After the deadline, the giver: take an unclaimed gift back into a note of its own.
  function proveTakeBack({ walletPriv, gift, witness, waitOpts }) {
    const L = readGift(gift);
    const k = giftKeys(walletPriv, gift.nonce);
    if (('0x' + hex(secp.getPublicKey(keyBytes(k.refundPriv), true).slice(1))).toLowerCase() !== String(gift.refundPub).toLowerCase()) throw new Error('This gift was made by another wallet: only the wallet that gave it can take it back.');
    const h = takenBackHolding(walletPriv, gift.nonce, gift.positionKey);
    const refundOwner = pool.nkToOwner(h.nk);
    const r = stealth.buildStealthRefund({
      chainBinding: chainBindingHex(), asset: L.asset, lCx: L.lCx, lCy: L.lCy, ownerPub: L.ownerPub, amount: 1n, deadline: L.deadline, locker: gift.refundPub,
      lockerPriv: k.refundPriv, refundOwner, lockSetRoot: witness.root, lIndex: Number(witness.index), lPath: witness.path, lBlinding: gift.lBlinding, fee: 0n, oBlinding: h.blinding,
    });
    const leaf = pool.leaf(L.asset, r.oCx, r.oCy, refundOwner);
    const sealed = sealOwn(walletPriv, { value: 1n, blinding: h.blinding, secret: h.nk, asset: L.asset, owner: refundOwner, cx: r.oCx, cy: r.oCy });
    return relay.prove({ type: 'stealthrefund', op: { ...r, oRange: '0x' + hex(r.oRange) }, leaves: [leaf], outputs: [sealed.output], memos: [sealed.memo] }, waitOpts)
      .then((p) => ({ ...p, leaf }));
  }

  // ── Whitelist registration for drops (Tacit's OP_TRANSFER) ── v2
  // A self-transfer of the piece note that proves the wallet currently holds the piece (only the holder can spend its
  // note) and keeps it (the CDP position is untouched; the note is re-noted to the holder under a deterministic
  // registration anchor). The settle's one memo is a COMMITMENT keccak(tag ‖ W ‖ salt): the drop wallet W never goes on
  // the public chain. After the self-transfer, the holder hands the artist a RECEIPT — { piece, the SPENT note's keys,
  // W, salt } — and the artist verifies it against the chain: recompute the spent note's leaf/nullifier from its keys,
  // confirm that nullifier is spent (so the holder really held the piece), and confirm the settle's memo opens to W.
  // The receipt reveals only the SPENT note's keys (the note is consumed, so they are harmless) and NEVER the position
  // key that controls the backing. A non-holder cannot forge it: the only spendable note of a piece's debt asset is the
  // piece itself (value 1, holder-owned) — there is no publicly recomputable note of that asset to borrow (v1's beacon,
  // which was world-spendable, is gone). The memo commitment binds W to this settle, so a copied receipt can't swap W.
  const REG_TAG = '7702'; // "wl" v2 registration-memo tag (v1 '7701', the forgeable beacon scheme, is retired)
  const regFetch = fetchImpl || globalThis.fetch.bind(globalThis);
  const registerAnchor = (controller, epoch) => '0x' + hex(keccak_256(hexToBytes(strip(chainBindingHex()) + strip(controller).padStart(64, '0') + BigInt(epoch).toString(16).padStart(64, '0'))));
  /// The note a piece lives in after its `epoch`-th registration: re-derivable from the wallet alone (no stored secret).
  function registerHolding(walletPriv, controller, epoch, positionKey) {
    const k = deriveOutput(walletPriv, registerAnchor(controller, epoch), 'send', 0);
    return { nk: k.nk, blinding: k.blindingHex, positionKey, epoch };
  }
  /// The registration memo: a commitment keccak(tag ‖ piece ‖ epoch ‖ W ‖ salt). It binds the PIECE and EPOCH as well as
  /// the wallet, so a memo from one settle/piece/epoch can't be reused for another, and the epoch can't be spoofed. The
  /// wallet stays off the public chain (only the artist, with (W, salt) from the receipt, can re-derive and match it).
  function registerCommit(controller, epoch, whitelistAddress, salt) {
    const p = strip(controller).toLowerCase().padStart(40, '0');
    const e = BigInt(epoch).toString(16).padStart(64, '0');
    const w = strip(whitelistAddress).toLowerCase();
    if (!/^[0-9a-f]{40}$/.test(w)) throw new Error('register: the wallet to whitelist must be an address');
    const s = strip(salt).toLowerCase().padStart(64, '0');
    if (!/^[0-9a-f]{64}$/.test(s)) throw new Error('register: salt must be 32 bytes');
    return '0x' + hex(keccak_256(hexToBytes(REG_TAG + p + e + w + s)));
  }
  /// Verify a registration receipt the way the artist does (pure, given chain reads). `read` = { spent(nullifier)→bool,
  /// settleMemos(nullifier)→[memoHex] (ONLY the memos of the exact settle tx that spent that nullifier — NOT block-wide),
  /// isPiece(piece)→bool, redeemed(piece)→bool }. Returns { ok, wallet, piece, epoch, reason }. ok only when the receipt
  /// opens to a genuine, un-redeemed piece the holder proved they held, whose spending settle commits to (piece,epoch,W).
  async function verifyReceipt(r, read) {
    try {
      if (!r || r.v !== 2) return { ok: false, reason: 'not a v2 receipt' };
      const piece = '0x' + strip(r.piece).toLowerCase(), wallet = '0x' + strip(r.wallet).toLowerCase();
      if (!/^0x[0-9a-f]{40}$/.test(piece) || !/^0x[0-9a-f]{40}$/.test(wallet)) return { ok: false, reason: 'bad piece/wallet' };
      const epoch = Number(r.epoch);
      if (!Number.isInteger(epoch) || epoch < 1) return { ok: false, reason: 'bad epoch', piece, wallet };
      if (!(await read.isPiece(piece))) return { ok: false, reason: 'not an Archive piece', piece, wallet };
      const n = noteOf(piece, { nk: r.nk, blinding: r.blinding }); // the spent note, re-derived from the receipt's keys (a value-1 debtAsset(piece) note)
      if (!(await read.spent(n.nullifier))) return { ok: false, reason: 'the piece note was never spent (holding not proven)', piece, wallet };
      // The commitment must be in the SAME settle that spent this nullifier (tx-scoped), and it binds piece+epoch+W — so a
      // copied receipt can't be re-pointed at another block/settle, and the wallet/epoch can't be swapped.
      const want = registerCommit(piece, epoch, wallet, r.salt);
      const memos = (await read.settleMemos(n.nullifier)) || [];
      if (!memos.some((m) => String(m).toLowerCase() === want.toLowerCase())) return { ok: false, reason: 'the settle that spent the note does not commit to (piece, epoch, wallet) (receipt tampered or wrong settle)', piece, wallet };
      if (await read.redeemed(piece)) return { ok: false, reason: 'piece redeemed', piece, wallet };
      return { ok: true, piece, wallet, epoch };
    } catch (e) { return { ok: false, reason: 'verify error: ' + (e?.message || e) }; }
  }
  async function submitTransfer(op, memos, waitOpts = {}) {
    const sub = await (await regFetch(`${relayBase}/confidential/submit`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ type: 'transfer', op, memos, mode: 'prove' }) })).json();
    if (!sub.jobId) throw new Error(`register: the relay rejected it (${JSON.stringify(sub).slice(0, 200)})`);
    const end = Date.now() + (waitOpts.timeoutMs || 10 * 60e3);
    for (;;) {
      const st = await (await regFetch(`${relayBase}/confidential/status?id=${sub.jobId}`)).json();
      if (st.status === 'proven') return { publicValues: st.publicValues, proof: st.proof || '0x', memos: st.memos || memos };
      if (st.status === 'failed') throw new Error(`register: the proof failed (${String(st.error).slice(0, 200)})`);
      if (Date.now() > end) throw new Error('register: the proof did not finish in time');
      await new Promise((r) => setTimeout(r, waitOpts.intervalMs || 300));
    }
  }
  /// Register `whitelistAddress` for drops, proving `holding` of the piece `controller`. `paths` = { root, index, path }
  /// of the piece note in the pool's note tree. `epoch` is this piece's next free registration index (1 the first time).
  /// `salt` is a fresh 32-byte random value (binds W privately). Returns the proof to send, the re-noted piece, and the
  /// receipt the holder hands the artist. For privacy the settle should be relay-submitted (the relay sends it, paid by a
  /// fee) so the holder's wallet never appears on-chain; this builder is submission-agnostic (the caller sends the proof).
  async function proveRegister({ walletPriv, controller, whitelistAddress, holding, paths, epoch = 1, salt, waitOpts }) {
    const n = noteOf(controller, holding);
    const reg = registerHolding(walletPriv, controller, epoch, holding.positionKey);
    const outOwner = pool.nkToOwner(reg.nk);
    const { cx: outCx, cy: outCy } = pool.commitXY(1n, reg.blinding);
    const outLeaf = pool.leaf(n.debtAsset, outCx, outCy, outOwner);
    const t = ct.buildTransfer({
      inputs: [{ value: 1n, blinding: BigInt(holding.blinding) }],
      outputs: [{ value: 1n, blinding: BigInt(reg.blinding), owner: outOwner }], // the re-noted piece, back to the holder (no beacon)
      fee: 0n, assetId: n.debtAsset, domain: 'transfer',
    });
    const op = {
      chainBinding: chainBindingHex(), spendRoot: paths.root, asset: n.debtAsset,
      inputs: [{ cx: n.cx, cy: n.cy, owner: n.owner, leafIndex: Number(paths.index), path: paths.path, secret: holding.nk }],
      outputs: [{ cx: outCx, cy: outCy, owner: outOwner }],
      rangeProof: '0x' + hex(t.rangeProof), fee: '0',
      kernel: { R: '0x' + hex(t.kernel.R.toRawBytes(true)), z: '0x' + BigInt(t.kernel.z).toString(16).padStart(64, '0') },
    };
    const saltHex = '0x' + strip(salt).toLowerCase().padStart(64, '0');
    const memo = registerCommit(controller, epoch, whitelistAddress, saltHex);
    const proven = await submitTransfer(op, [memo], waitOpts);
    // The receipt the holder hands the artist. It reveals only the SPENT note's keys (safe: it is consumed here) — never
    // holding.positionKey, which controls the backing.
    const receipt = { v: 2, piece: '0x' + strip(controller).toLowerCase(), nk: holding.nk, blinding: holding.blinding, wallet: '0x' + strip(whitelistAddress).toLowerCase(), salt: saltHex, epoch };
    return { ...proven, outLeaf, reg: { nk: reg.nk, blinding: reg.blinding }, epoch, spentNullifier: n.nullifier, spentLeaf: n.leaf, memo, receipt, wallet: receipt.wallet };
  }

  return {
    pool, cdp, memo, guard, relay, otc, identity, chainBindingHex, deriveOutput, positionKey, mintKeys, proveMint, evmWallet,
    mintedHolding, boughtHolding, positionOwnerOf, noteOf, positionFacts, redeemFacts, proveRedeem,
    saleKeys, buildPayment, provePayment, paymentNote, proveReclaim, makeOffer, readOffer, countersign, takerLeaves, readSale, proveSale,
    makeBid, readBid, proveBidFill, bidHolding, isMyBid,
    makeGift, proveGift, readGift, giftLinkFor, isMyGift, giftHolding, takenBackHolding, proveClaim, proveTakeBack,
    registerAnchor, registerHolding, registerCommit, verifyReceipt, proveRegister, REG_TAG,
  };
}

/// keccak256(poolId ‖ "lp"): the pool's LP-share asset id.
export function lpShareId(poolId) {
  return '0x' + hex(keccak_256(hexToBytes(strip(poolId).padStart(64, '0') + '6c70')));
}

/// The most LP shares `wei` of ETH can back through the one-transaction zap (`zapPlanFor` with `settles`), never fewer
/// than `min`, against reserves `ra` (ETH) / `rb`, with `total` shares. Returns { shares, plan } for that count, or null
/// if the pool can't be sized. The zap's cost rises with the share count, so a binary search finds the largest count
/// whose plan fits; a count with no plan of its own (rare: see lp-zap.js) is skipped by looking one share lower.
export function sharesForEth({ wei, min, ra, rb, total, feeBps = 30n }) {
  const W = BigInt(wei), lo0 = BigInt(min);
  const planAt = (s) => {
    for (let d = 0n; d < 64n && s - d >= lo0; d++) {
      const p = zapPlanFor({ shares: s - d, ra, rb, total, feeBps, settles: true });
      if (p) return { shares: s - d, plan: p };
    }
    return null;
  };
  const floor = planAt(lo0);
  if (!floor) return null;
  if (floor.plan.value >= W) return floor;
  // Upper bound: shares scale about linearly with value, so start from the floor's ratio and double until it overshoots.
  let lo = lo0, hi = lo0 * W / floor.plan.value + 1n;
  for (let p = planAt(hi); p && p.plan.value <= W; p = planAt(hi)) { lo = p.shares; hi *= 2n; }
  while (hi - lo > 1n) {
    const mid = (lo + hi) / 2n;
    const p = planAt(mid);
    if (p && p.plan.value <= W) lo = p.shares > lo ? p.shares : mid; else hi = mid;
  }
  return planAt(lo);
}

/// What `shares` of the pool are worth in wei of ETH at the pool's own price (both legs, the TAC leg priced in ETH),
/// before any swap: what a zap's extra cost (swap fee and price impact) is measured against.
export function sharesWorthWei({ shares, ra, total, unitA = 10n ** 10n }) {
  return 2n * BigInt(shares) * BigInt(ra) * unitA / BigInt(total);
}


// ───────────── membership witnesses ─────────────
// Spending a note (or closing a position) proves it is in the pool's note tree (or CDP-position tree) against a root the
// pool has known; the pool remembers every root it has had (everKnownRoot). Instead of rebuilding a tree from launch
// (every log since the pool's deploy), the page rebuilds it from a recent point: the tree's leaf count and right edge as
// the pool stored them at the end of the block before that point (ConfidentialPool storage: note count slot 3, root 4,
// edge 37–68; CDP count 128, root 129, edge 130–161), then every leaf inserted since, as ConfidentialPool._insertTreeLeaf
// inserts them. The result is checked against the pool's own count and root at the last block read.
// The lock tree (stealth and adaptor locks): count slot 84, root 85, edge 86–117 (lockNextLeafIndex, lockRoot,
// lockFilledSubtrees), the slots Tacit's own app reads (pool-ux LOCK_COUNT_SLOT / LOCK_ROOT_SLOT @ 71237ff).
export const TREE_SLOTS = Object.freeze({ note: { count: 3, root: 4, edge: 37 }, cdp: { count: 128, root: 129, edge: 130 }, lock: { count: 84, root: 85, edge: 86 } });
/// ConfidentialPool's internal mappings (read by storage slot; they have no getters): spent nullifiers.
export const NULLIFIER_SLOT = 70;
/// ConfidentialPool.lockSpent: a lock's nullifier, once claimed or refunded (pool-ux LOCK_SPENT_SLOT @ 71237ff).
export const LOCK_SPENT_SLOT = 119;
const DEPTH = 32;
const h2 = (a, b) => '0x' + hex(keccak_256(hexToBytes(strip(a).padStart(64, '0') + strip(b).padStart(64, '0'))));
const norm = (x) => '0x' + strip(x).padStart(64, '0').toLowerCase();
export const ZEROS = (() => { const z = ['0x' + '00'.repeat(32)]; for (let i = 1; i < DEPTH; i++) z.push(h2(z[i - 1], z[i - 1])); return z; })();

/// The tree after `leaves` (in order) are appended to one of `count` leaves whose right edge is `edge` (the pool's
/// filled-subtree slots): its leaf count and root, and for each of `targets` (leaves among `leaves`) its index and path
/// against that root. Nodes left of the new leaves are complete subtrees, and the only ones a new leaf's path or the root
/// needs are the edge's: at each level, the left sibling of the first new node when that node is a right child.
export function treeWitness({ count, edge, leaves, targets = [] }) {
  const E = edge.map(norm);
  let lo = BigInt(count);
  let nodes = leaves.map(norm);
  const want = targets.map((t) => {
    const i = nodes.indexOf(norm(t));
    if (i < 0) throw new Error(`treeWitness: ${t} is not among the leaves`);
    return { leaf: norm(t), index: lo + BigInt(i), path: [] };
  });
  for (let lvl = 0; lvl < DEPTH; lvl++) {
    const at = (k) => {
      if (k < lo) {
        if (k === lo - 1n && (lo & 1n) === 1n) return E[lvl];
        throw new Error('treeWitness: a node left of the edge was needed');
      }
      const j = Number(k - lo);
      return j < nodes.length ? nodes[j] : ZEROS[lvl];
    };
    for (const w of want) w.path.push(at((w.index >> BigInt(lvl)) ^ 1n));
    const hi = lo + BigInt(nodes.length); // first index past the new nodes at this level
    const next = [];
    for (let k = lo >> 1n; k <= (hi - 1n) >> 1n; k++) next.push(h2(at(2n * k), at(2n * k + 1n)));
    lo >>= 1n; nodes = next;
  }
  if (lo !== 0n || nodes.length !== 1) throw new Error('treeWitness: the tree is deeper than 32 levels');
  return {
    count: BigInt(count) + BigInt(leaves.length), root: nodes[0],
    paths: Object.fromEntries(want.map((w) => [w.leaf, { index: Number(w.index), path: w.path }])),
  };
}
