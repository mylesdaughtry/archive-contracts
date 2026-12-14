// The WIT batch coordinator: gathers a round of buyers (or sellers) into ONE OP_SWAP at one price, so a round shares one
// relay settle and one relay fee (contracts/WITNESS-SPEC.md §17.9). It never holds a key that can spend. Each order is
// signed in the buyer's own browser (witness-trade.js signOrder) and the coordinator only checks, assembles and submits
// public pieces.
//
// A round, one direction only (buys and sells are separate rounds):
//   join     buyers send a ticket (a proof they hold the note and its key, for this round, and the block that inserted
//            it, which is checked) and get a private token. The round prices when it is full (maxOrders) or when joinMs
//            has passed with at least minOrders tickets. With fewer it waits (re-reading the fee each time); a buyer can
//            leave at any time and swap alone.
//   pricing  (brief, nothing joins or leaves) the pool is read, the notes' tree paths built, the deadline (rounded to 10
//            minutes) and the price for the round's total set.
//   sign     each buyer (by token) sees the round plus their own amount, never another order, checks it and signs.
//            A buyer may decline (no strike, but not back into this round); the rest re-price at once. If the pool
//            moves, the round re-prices at once (no strikes). When every order is in, or signMs runs out, anyone who did
//            not sign is dropped with a strike and the rest re-price (a new pass: everyone signs again).
//   send     (nothing joins or leaves) no note may be spent and the pool must not have moved; the swap is assembled,
//            checked the way the settle program checks it, and handed to the relay to prove and send. Neither the
//            relay's "settled" nor its error is taken on its word: a send is recorded as settled only when its notes
//            read spent AND the spending block holds its output notes (the transaction is named from the chain). A
//            send that did not land stays open until the chain is past its deadline (+5 minutes), and is checked
//            while the round waits for orders too, so a batch that lands late is always found.
//   done     the transaction hash is kept for every buyer in the round's history; the next round opens.
// Passes are numbered for the life of a round (never reused), so a buyer's page never mistakes a new pass for one it
// signed. A send that fails re-prices while passes remain (maxPasses per try), else the round goes back to join with
// the same tickets. Every order carries the round's deadline, so a signed order the coordinator did not use stops
// being valid within the hour.
//
// Bans: strikes are kept per note key (owner) and per source address (the server's client address). Not signing is a
// strike on both; declining is free once per network per round, then a strike on the network. A note key is per
// note, so a key ban does not bind a wallet: the per-source cap and ban, and the need for a real note in the tree
// (a deposit and its relay tip) for every ticket, are what make griefing cost something. That is a design limit.
// A note that declined can't rejoin the same round (the round id stays the same through re-pricing; passes don't).
//
// The fee: fixed per order for a round, from Tacit's quote for a batch of minOrders (so a dropout never changes it and a
// round of minOrders or more covers the relay's floor), re-read whenever the round goes back to taking orders. Checked on
// the buyer's side against the 10% cap, and against 1.5x the buyer's page's own relay quote.
//
// The size: a round clears every order at the price of its total, so a big round costs every member price impact. A
// page refuses a round that moves the price more than its limit (witness-batch-client maxImpactBps, 15% by default),
// so the coordinator keeps rounds under maxImpactBps (12% by default, under the page's, with room for rounding):
//  - at join, a note is taken only if minOrders notes its size would fit (on the pool as it is then); a bigger note is
//    told to swap alone. So any minOrders tickets in a round always fit together, and no early ticket can crowd the
//    round below minOrders.
//  - at pricing, a ticket the pool has since made too big leaves (no strike). Then the pass is fitted in join order: a
//    ticket is in if, with it, the total stays under maxImpactBps AND every page in the pass would sign the price (a
//    default page's minimum is its note's worth, less its 15%, at the round's reserves and at the pool its ticket
//    signed when joining, the same read the page holds itself to; checked 0.5% inside). No ticket's minimum holds the
//    round back: if one already in is what keeps later tickets out, it waits instead and the pass is fitted again
//    without it, whenever that makes the pass bigger. The rest wait in the round as standby and take a place if a
//    later pass has one (a member declines, is dropped, or leaves); when the round settles they are told to join the
//    next one. A ticket its page would refuse even alone, at the pool now (the market moved past its limit since it
//    joined), leaves with no strike.
//  - leaves sent while the round is being priced are applied before the pass is fitted, and bar the note from this
//    round, so holding places and leaving at pricing shuts nobody out.
//  - a send of ours priced on reserves the pool no longer has can't land (a batch pins its reserves): its orders are
//    fitted like any other (it is still credited if it is what moved the pool).
// An honest round is then never declined for its size or a market move, and nobody can get others struck or shut out
// by adding size. maxImpactBps must be at least 1% under the page's limit.
//
// Joining is safe to retry, in any phase: the same note joining again (a lost answer, then a retry, or a reloaded page)
// gets its existing token back, and the pool read its new ticket signed. A join marked probe only looks: a note not in
// the round gets no token. One marked withdraw (a page whose buyer pressed Leave while its join was out) gets the token
// if the note is in (the page leaves with it), or else marks the note as left this round, so a join of it still being
// checked, or not yet arrived, is refused and nobody is struck for it. Only its key holder can make the ticket, so the token goes to nobody else.

import { feeLadderUp } from './witness-trade.js';

const lc = (h) => String(h).toLowerCase();
const rid = (rand) => '0x' + Array.from(rand(32), (b) => b.toString(16).padStart(2, '0')).join('');
const defaultRand = (n) => globalThis.crypto.getRandomValues(new Uint8Array(n));
const MAP_CAP = 10_000;
const capMap = (m) => { while (m.size > MAP_CAP) m.delete(m.keys().next().value); };
const BUSY = 'the round is being priced or sent; try again in a moment';
const LEFT = 'this note left this round; join the next round';

export function makeCoordinator({
  trade, records, chain, side = 'buy',
  minOrders = 4, maxOrders = 32, joinMs = 120_000, signMs = 45_000, maxPasses = 3,
  deadlineSecs = 1200, bufferBps = 5000, maxFeeBps = 1000, maxImpactBps = 1200, pageMaxImpactBps = 1500, strikesToBan = 2, sourceStrikesToBan = 4,
  maxTicketsPerOwner = 4, maxTicketsPerSource = 4, freeDeclinesPerSource = 1, maxLookbackBlocks = 50_400, strikeTtlMs = 24 * 3600_000,
  priceBackoffMs = 30_000, maxPriceFailures = 3, attemptCheckMs = 15_000, deadlineMarginSecs = 300, confirmTries = 4, confirmWaitMs = 3_000,
  settleOpts = {}, now = () => Date.now(), rand = defaultRand, log = () => {}, pause = (ms) => new Promise((ok) => setTimeout(ok, ms)),
} = {}) {
  if (!['buy', 'sell'].includes(side)) throw new Error('coordinator: side is buy or sell');
  if (!(minOrders >= 1 && maxOrders >= minOrders && maxOrders <= 48)) throw new Error('coordinator: 1 <= minOrders <= maxOrders <= 48');
  const strikes = new Map(); // 'owner:<key>' or 'source:<addr>' → { n, at }: strikes lapse strikeTtlMs after the last one
  const gone = new Map(); // token → why it left the round (left, declined, dropped, spent, fee rose)
  let round = null, busy = false, history = [];

  const chainNow = async () => Number(BigInt((await chain.call('eth_getBlockByNumber', ['latest', false])).timestamp));
  const headBlock = async () => Number(BigInt(await chain.call('eth_blockNumber', [])));
  const strikeKey = (kind, v) => `${kind}:${lc(v)}`;
  function strike(t, why) {
    t.struck = [...(t.struck || []), ...[strikeKey('owner', t.owner), ...(t.source ? [strikeKey('source', t.source)] : [])]];
    for (const k of [strikeKey('owner', t.owner), ...(t.source ? [strikeKey('source', t.source)] : [])]) addStrike(k);
    capMap(strikes);
    log(`strike for ${t.owner.slice(0, 10)}${t.source ? ' (' + t.source + ')' : ''}: ${why}`);
  }
  // a strike count that lapses: a network address changes hands, and a ban must not outlive the abuse
  const strikeCount = (k) => { const v = strikes.get(k); if (v == null) return 0; if (typeof v === 'number') return v; if (now() - v.at > strikeTtlMs) { strikes.delete(k); return 0; } return v.n; };
  function addStrike(k) { strikes.set(k, { n: strikeCount(k) + 1, at: now() }); capMap(strikes); }
  // a strike given in error (the order it was for turned out to have settled) is taken back
  function unstrike(t) {
    for (const k of t.struck || []) { const n = strikeCount(k); if (n <= 1) strikes.delete(k); else strikes.set(k, { n: n - 1, at: strikes.get(k).at }); }
    t.struck = [];
  }
  // tickets with an order in a send that has not been resolved yet: never dropped (that order may still land). A send
  // is resolved when it lands, or when the chain is past its deadline without it (checkAttempts closes it then)
  // a send that can still land: not resolved, and the pool still as it priced (a batch pins the reserves it was priced at,
  // so once the pool moves it cannot land; it stays creditable if it is what moved the pool)
  const pending = (t) => round.attempts.some((a) => !a.done && !a.stale && a.nullifiers.has(lc(t.nullifier)));
  // the orders in the current pass (the rest wait as standby for a place)
  const inPass = (t) => !!round.passLeaves?.has(lc(t.leaf));
  const passTickets = () => tickets().filter(inPass);
  // would minOrders notes of this size move the pool's price past the cap? (then this note can't share a round)
  if (!(maxImpactBps > 0 && maxImpactBps <= pageMaxImpactBps - 100)) throw new Error(`coordinator: maxImpactBps must be 1 to ${pageMaxImpactBps - 100} (a full round must clear inside the page's limit with room for a move)`);
  const tooBig = (amountIn, fee, r) => trade.batchImpactBps(side, BigInt(minOrders) * (amountIn - fee), r.reserveA, r.reserveB) > maxImpactBps;
  const TOO_BIG = `this note is too large for a round on the pool's current size (${minOrders} like it would move the price more than ${maxImpactBps / 100}%); swap it alone`;
  const banned = (owner, source) => strikeCount(strikeKey('owner', owner)) >= strikesToBan
    || (source ? strikeCount(strikeKey('source', source)) >= sourceStrikesToBan : false);
  const out = (t, why) => { gone.set(t.token, why); capMap(gone); round.tickets.delete(lc(t.leaf)); };
  const tickets = () => [...round.tickets.values()];

  /// The fee each order pays this round (pool units of the input asset), from Tacit's live quote for a batch of minOrders.
  async function roundFee() {
    const q = await trade.quoteRelayFees({ orders: minOrders, side, bufferBps });
    return BigInt(q.orderFee);
  }
  /// Re-read the fee (on failure keep the old one). Tickets the new fee puts over the cap leave, with no strike.
  async function refreshFee() {
    let fee;
    try { fee = await roundFee(); } catch (e) { log(`fee re-read failed, keeping ${round.fee}: ${e.message}`); return; }
    if (!round || fee === round.fee) return;
    log(`fee ${round.fee} → ${fee}`);
    round.fee = fee;
    for (const t of tickets()) if (!pending(t) && (t.amountIn <= fee || fee * 10000n > t.amountIn * BigInt(maxFeeBps))) out(t, 'the relay fee rose past 10% of this note');
  }

  async function open() {
    const fee = await roundFee();
    round = { id: rid(rand), side, fee, phase: 'join', openedAt: now(), closesAt: now() + joinMs, tickets: new Map(), pass: 0, tries: 0,
      snapshot: null, signed: new Map(), witness: null, attempts: [], byNu: new Map(), declined: new Set(), declinesBy: new Map(), withdrawn: new Set(), needsReprice: false, result: null };
    log(`round ${round.id.slice(0, 10)} open: ${side}, fee ${fee} per order`);
    return publicView();
  }

  /// A buyer joins with a ticket (trade.orderTicket). `source`: the client's address (the server passes it). Returns
  /// { roundId, token }: keep the token, it is how this buyer sees the priced round and sends the signed order.
  async function join(ticket, { source = null, probe = false, withdraw = false } = {}) {
    if (!round) throw new Error('join: no round is open yet; try again in a moment');
    const r = round;
    const t = trade.checkTicket(ticket, { roundId: r.id, side });
    // already in: a retry after a lost answer, or a reloaded page, in ANY phase (the round may have priced meanwhile;
    // without its token the page could neither sign nor leave, and would be struck). The ticket proves the key, so hand
    // back the same token, and take the pool read this ticket signed: it is the one that page now holds its minimum to
    const again = r.tickets.get(lc(t.leaf));
    if (again && lc(again.owner) === lc(t.owner)) { if (t.joinPool) again.joinPool = t.joinPool; return { roundId: r.id, token: again.token, existing: true }; }
    // a probe only looks for a note already in the round (a reloaded page asks before any check of its own): never joins
    // a withdraw (Leave while this note's join was out, not in yet): marked as left this round, so a join of it still
    // being checked, or not yet arrived, is refused (the last check and the insert have no await between them)
    if (withdraw) { r.withdrawn.add(lc(t.leaf)); return { roundId: r.id, token: null, withdrawn: true }; }
    if (probe) return { roundId: r.id, token: null };
    if (r.withdrawn.has(lc(t.leaf))) throw new Error(`join: ${LEFT}`);
    if (r.phase !== 'join') throw new Error(r.phase === 'sign' ? 'join: the round is not taking orders right now; try the next one' : `join: ${BUSY}`);
    if (banned(t.owner, source)) throw new Error('join: this key or network left rounds without signing too often, so it is not taken');
    if (r.declined.has(lc(t.leaf))) throw new Error('join: this note declined this round\'s price; join the next round');
    if (t.amountIn <= r.fee) throw new Error('join: the note is not larger than the round\'s fee');
    if (r.fee * 10000n > t.amountIn * BigInt(maxFeeBps)) throw new Error(`join: the round's fee is more than ${maxFeeBps / 100}% of this note; swap it alone instead`);
    // the note must really be in the tree, in the block the ticket names, and not too old to rebuild a path for
    const head = await headBlock();
    if (t.block > head) throw new Error('join: that block is in the future');
    if (t.block < head - maxLookbackBlocks) throw new Error('join: the note is older than this coordinator reads back; move it to a fresh note first (a merge to yourself)');
    const ins = await records.inserts(chain, 'note', t.block, t.block);
    if (!ins.some((x) => x.leaves.some((l) => lc(l) === lc(t.leaf)))) throw new Error('join: the note is not in the block the ticket names');
    if (await records.spent(t.nullifier).catch(() => false)) throw new Error('join: that note is already spent');
    // the size: minOrders notes like this one must fit under the cap (see the top of this file)
    const pool = await trade.readPool();
    if (!pool || !(pool.reserveA > 0n && pool.reserveB > 0n)) throw new Error('join: the pool has no liquidity; try again in a moment');
    if (tooBig(t.amountIn, r.fee, pool)) throw new Error(`join: ${TOO_BIG}`);
    // every limit is checked after the last read, with nothing awaited before the ticket goes in (joins run concurrently)
    if (round !== r || r.phase !== 'join') throw new Error(`join: ${BUSY}`);
    const dup = r.tickets.get(lc(t.leaf)); // (joined meanwhile by a concurrent retry of the same ticket)
    if (dup) { if (lc(dup.owner) === lc(t.owner)) { if (t.joinPool) dup.joinPool = t.joinPool; return { roundId: r.id, token: dup.token, existing: true }; } throw new Error('join: this note is already in the round'); }
    if (r.tickets.size >= maxOrders) throw new Error('join: the round is full; try the next one');
    if (banned(t.owner, source)) throw new Error('join: this key or network left rounds without signing too often, so it is not taken');
    if (r.declined.has(lc(t.leaf))) throw new Error('join: this note declined this round\'s price; join the next round');
    if (r.withdrawn.has(lc(t.leaf))) throw new Error(`join: ${LEFT}`);
    if (t.amountIn <= r.fee || r.fee * 10000n > t.amountIn * BigInt(maxFeeBps)) throw new Error(`join: the round's fee is more than ${maxFeeBps / 100}% of this note; swap it alone instead`);
    if (tickets().filter((x) => lc(x.owner) === lc(t.owner)).length >= maxTicketsPerOwner) throw new Error('join: too many notes from one key in this round');
    if (source && tickets().filter((x) => x.source === source).length >= maxTicketsPerSource) throw new Error('join: too many notes from one network in this round');
    const token = rid(rand);
    // the pool the page joined at: the read its ticket signed (what its minimum is from), else this coordinator's own
    const tk = { ...t, token, source, joinPool: t.joinPool || { reserveA: pool.reserveA, reserveB: pool.reserveB } };
    r.tickets.set(lc(t.leaf), tk); r.byNu.set(lc(t.nullifier), tk);
    log(`join ${t.leaf.slice(0, 10)} (${t.amountIn}), ${r.tickets.size} in the round`);
    return { roundId: r.id, token };
  }
  const byToken = (token) => (round && tickets().find((t) => t.token === token)) || null;

  /// A buyer leaves. Before pricing: simply out. While signing: a decline (the price is past their minimum, or they
  /// changed their mind): no strike, the rest re-price at once, and the note can't come back into this round. Not while
  /// the round is being priced or sent.
  function leave(token) {
    const t = byToken(token);
    if (!t) return { left: false };
    // mid-pricing or mid-send: queued, and applied (no strike) as soon as that step ends. A send already handed to the
    // relay can still land; then the order settled and the leave is moot.
    // (barred from coming back into this round: a leave queued while pricing can't be used to hold places and rejoin)
    if (round.phase === 'pricing' || round.phase === 'send') { t.leaving = true; round.declined.add(lc(t.leaf)); return { left: true, queued: true }; }
    if (round.phase === 'sign' && inPass(t)) {
      round.declined.add(lc(t.leaf)); round.needsReprice = true; out(t, 'declined');
      // a decline is free once per network per round; past that each one is a strike on the network (not the key):
      // leaving one note per pass would otherwise stall a round for nothing
      if (t.source) {
        const n = (round.declinesBy.get(t.source) || 0) + 1;
        round.declinesBy.set(t.source, n);
        if (n > freeDeclinesPerSource) { addStrike(strikeKey('source', t.source)); log(`strike for ${t.source}: declined ${n} times this round`); }
      }
    }
    else out(t, 'left');
    return { left: true };
  }

  /// Leaves that came in while the round was being priced or sent: out now, with no strike. In 'sign' the rest
  /// re-price without them.
  function applyQueuedLeaves() {
    const ts = tickets().filter((t) => t.leaving);
    for (const t of ts) { if (round.phase === 'sign' && inPass(t)) round.needsReprice = true; round.declined.add(lc(t.leaf)); out(t, 'left'); }
    return ts.length;
  }

  /// Would this ticket's page sign a pass at clearing price `cp` on reserves `r`? A default page's minimum is its note's
  /// worth at the pool its ticket signed and at the round's reserves, each less pageMaxImpactBps; checked 0.5% inside.
  function pageTakes(t, cp, r) {
    const net = t.amountIn - round.fee;
    if (net <= 0n) return false;
    const got = trade.batchOut(side, net, cp.priceNum, cp.priceDen) * 10000n, k = BigInt(10000 - pageMaxImpactBps + 50);
    if (got < trade.marginalOut(side, net, r.reserveA, r.reserveB) * k) return false;
    return !t.joinPool || got >= trade.marginalOut(side, net, t.joinPool.reserveA, t.joinPool.reserveB) * k;
  }
  /// The round's pass, in join order (orders in a send that can still land first: they stay): a ticket is in if, with
  /// it, the total stays under maxImpactBps AND every page in it would sign the price; otherwise it waits as standby
  /// for a place (a later pass, if one opens). A ticket whose page would refuse even alone, at the pool now (the
  /// market moved past its page's limit since it joined), can't be priced this round: `gone`, out with no strike.
  /// No ticket's minimum holds the round back: tickets already in whose pages refused a bigger pass ("binders": a
  /// minimum tighter than the others', from a pool read before a market move, or crafted) wait instead, and the pass
  /// is fitted again without them, as long as that makes it bigger. (A page's minimum only falls as the total does,
  /// so each fit is a valid pass.)
  function fit(r) {
    const all = tickets().filter((t) => !t.leaving);
    const order = [...all.filter(pending), ...all.filter((t) => !pending(t))];
    const gone = new Set();
    const once = (skip) => {
      const kept = [], binders = new Set();
      let sum = 0n;
      for (const t of order) {
        if (skip.has(t)) continue;
        const s = sum + t.amountIn - round.fee;
        if (pending(t)) { kept.push(t); sum = s; continue; }
        if (trade.batchImpactBps(side, s, r.reserveA, r.reserveB) > maxImpactBps) continue;
        const cp = trade.batchPrice(side, s, r.reserveA, r.reserveB);
        if (!pageTakes(t, cp, r)) {
          if (!pageTakes(t, trade.batchPrice(side, t.amountIn - round.fee, r.reserveA, r.reserveB), r)) gone.add(t);
          continue;
        }
        const no = kept.filter((u) => !pageTakes(u, cp, r));
        if (no.length) { for (const u of no) if (!pending(u)) binders.add(u); continue; }
        kept.push(t); sum = s;
      }
      return { kept, binders };
    };
    let skip = new Set(), best = once(skip);
    while (best.binders.size) {
      const more = new Set([...skip, ...best.binders]);
      const next = once(more);
      if (next.kept.length <= best.kept.length) break;
      skip = more; best = next;
    }
    return { kept: best.kept, gone: [...gone] };
  }
  const MOVED = `the price moved more than ${(pageMaxImpactBps - 50) / 100}% from when you joined; join again at the new price`;

  /// Price the round: read the pool, build every note's path, set the deadline and the price for the total. Nothing
  /// joins or leaves meanwhile (phase 'pricing').
  async function price() {
    round.phase = 'pricing';
    // too few orders fit: wait for more (or smaller) joins before pricing again, rather than re-reading every tick
    const notEnough = () => { round.phase = 'join'; round.passLeaves = null; round.closesAt = now() + joinMs; round.priceAfter = round.closesAt; applyQueuedLeaves(); return false; };
    try {
      // our earlier sends first: one that landed settles its tickets, one past its deadline stops being pending
      await checkAttempts();
      const r = await trade.readPool();
      if (!r || !(r.reserveA > 0n && r.reserveB > 0n)) throw new Error('price: the pool has no liquidity');
      // a send priced on other reserves can't land now (it stays creditable if it already did)
      for (const a of round.attempts) if (!a.done && (a.reserveA !== r.reserveA || a.reserveB !== r.reserveB)) a.stale = true;
      // a ticket the pool has made too big since it joined leaves (see the top of this file)
      for (const t of tickets()) if (!pending(t) && tooBig(t.amountIn, round.fee, r)) out(t, `the pool moved since you joined: ${TOO_BIG}`);
      let f = fit(r);
      for (const t of f.gone) out(t, MOVED);
      if (f.kept.length < minOrders) return notEnough();
      // every ticket's path (standby too: one may take a place in this pass)
      const cands = tickets().filter((t) => !t.leaving);
      const head = await headBlock();
      let w;
      try { w = await records.witnessFrom(chain, 'note', Math.min(...cands.map((t) => t.block)), head, cands.map((t) => t.leaf)); }
      catch (e) { throw Object.assign(e, { scan: true }); } // the long read back to the oldest note
      if (w.missing) {
        for (const m of w.missing) { const t = round.tickets.get(lc(m)); if (t) out(t, 'not in the tree'); }
        round.phase = 'join';
        applyQueuedLeaves();
        return false;
      }
      const pathed = new Set(cands.map((t) => lc(t.leaf)));
      // rounded to 10 minutes, and never past 28 minutes out: a page checks it is within 30 by its own clock, which
      // may run a block or two behind this one
      const tc = await chainNow();
      let dl = Math.ceil((tc + deadlineSecs) / 600) * 600;
      if (dl > tc + 1680) dl -= 600;
      const deadline = BigInt(dl);
      // (no await from here to 'sign') leaves that came in while pricing go now, as plain leaves (barred from this
      // round), and the pass is fitted again without them and with any pool read a reloaded page's ticket signed since
      applyQueuedLeaves();
      f = fit(r);
      for (const t of f.gone) out(t, MOVED);
      const kept = f.kept.filter((t) => pathed.has(lc(t.leaf)));
      if (kept.length !== f.kept.length || kept.length < minOrders) return notEnough();
      const total = kept.reduce((s, t) => s + t.amountIn - round.fee, 0n);
      const p = trade.batchPrice(side, total, r.reserveA, r.reserveB);
      round.pass += 1; round.tries += 1;
      round.witness = { root: w.root, path: w.path };
      round.passLeaves = new Set(kept.map((t) => lc(t.leaf)));
      round.snapshot = { id: round.id, pass: round.pass, side, poolId: trade.poolId, reserveA: r.reserveA, reserveB: r.reserveB,
        priceNum: p.priceNum, priceDen: p.priceDen, total, count: kept.length, fee: round.fee, deadline };
      round.signed = new Map();
      round.needsReprice = false;
      round.phase = 'sign';
      round.signBy = now() + signMs;
      const standby = round.tickets.size - kept.length;
      log(`round ${round.id.slice(0, 10)} pass ${round.pass}: ${kept.length} orders${standby ? ` (${standby} standby)` : ''}, total ${total}, price ${p.priceNum}/${p.priceDen}`);
      return true;
    } catch (e) { if (round.phase === 'pricing') round.phase = 'join'; applyQueuedLeaves(); throw e; }
  }

  /// What one buyer sees: the round, priced, with their own amount (and nothing of anyone else's), or the result.
  function orderView(token) {
    const past = history.find((h) => h.tokens.includes(token));
    if (past) return { phase: 'done', roundId: past.id, included: true, result: past.result };
    const t = byToken(token);
    if (!t) return gone.has(token) ? { phase: 'out', why: gone.get(token) } : { phase: 'unknown' };
    const base = { roundId: round.id, phase: round.phase, fee: round.fee, count: round.tickets.size, closesAt: round.closesAt, ...(t.lastSigned ? { lastSigned: t.lastSigned } : {}) };
    if ((round.phase === 'sign' || round.phase === 'send') && round.snapshot) {
      // standby: in the round, not in this pass (it was full for the pool's size or for the prices pages joined at);
      // it takes a place if a later pass of this round has one, and is told to join the next round otherwise
      if (!inPass(t)) return { ...base, standby: true };
      return { ...base, signed: round.signed.has(lc(t.leaf)), signBy: round.signBy, round: { ...round.snapshot, amountIn: t.amountIn } };
    }
    return base;
  }

  /// A buyer's signed order for the current pass.
  function sign(token, order) {
    const t = byToken(token);
    if (!t) throw new Error('sign: unknown order (it may have been dropped)');
    if (round.phase !== 'sign' || round.needsReprice) throw new Error('sign: the round is not waiting for signatures');
    if (Number(order?.pass) !== round.pass || lc(order?.roundId) !== lc(round.id)) throw new Error('sign: signed for another pass; sign the current one');
    if (!inPass(t)) throw new Error('sign: this order is waiting for a place in the round, not in this pass');
    const it = trade.checkSignedOrder(order, { round: round.snapshot, ticket: t });
    round.signed.set(lc(t.leaf), it);
    t.lastSigned = { pass: round.pass, deadline: round.snapshot.deadline }; // (shown to this ticket only: a reloaded page learns its order is out)
    return { accepted: true, waitingFor: passTickets().filter((x) => !round.signed.has(lc(x.leaf))).length };
  }

  /// The transaction that settled one of our sends (its notes are spent): the block that spent the first note, and the
  /// insert in that block carrying the send's output notes. null only when that block was read and holds none of them
  /// (the notes were spent some other way); a failed read, or a spending block not found yet, throws, and is never taken
  /// as "not this send".
  async function attemptTx(a) {
    const head = await headBlock();
    const b = await records.spentAt(chain, [...a.nullifiers][0], a.fromBlock, head);
    if (b == null) throw new Error('the note reads spent but its spending block is not found yet (the node lags)');
    const ins = await records.inserts(chain, 'note', b, b);
    const hit = ins.find((x) => x.leaves.some((l) => a.outLeaves.has(lc(l))));
    return hit ? hit.tx : null;
  }
  async function allSpent(a) {
    for (const nu of a.nullifiers) if (!(await records.spent(nu))) return false;
    return true;
  }
  /// Record the tickets of a send that landed as settled (in history, so their pages find the result), and take them
  /// out of the round.
  function landed(a, txHash, why) {
    // every order in that send, including any dropped from the round since (it settled after all: no strike)
    const ts = [...a.nullifiers].map((nu) => round.byNu.get(nu)).filter(Boolean);
    a.done = true;
    for (const b of round.attempts) if (b !== a && [...b.nullifiers].some((nu) => a.nullifiers.has(nu))) b.done = true; // can't land now
    history.unshift({ id: round.id, result: { status: 'settled', txHash, count: a.count, pass: a.pass, ...(why ? { note: why } : {}) }, tokens: ts.map((t) => t.token) });
    history = history.slice(0, 50);
    for (const t of ts) { round.tickets.delete(lc(t.leaf)); gone.delete(t.token); unstrike(t); }
    log(`round ${round.id.slice(0, 10)} pass ${a.pass}: ${ts.length} orders settled${txHash ? ' in ' + txHash : ''}${why ? ' (' + why + ')' : ''}`);
  }

  /// Which of our sends landed, if any: a send whose notes are all spent AND whose output notes are in the spending
  /// block (sends overlap: an earlier pass can land after a later one was sent). Notes that are each spent some other
  /// way are not a landing, so nothing is credited without its transaction. A failed read throws (never read as "not
  /// spent" or "not this send": either would strike or mis-credit buyers); tick() then re-prices, no strikes.
  async function resolveLanded() {
    for (const a of [...round.attempts].reverse()) {
      if (a.done || !(await allSpent(a))) continue;
      const tx = await attemptTx(a);
      if (tx) return { a, tx };
    }
    return null;
  }
  /// Record every send of ours that landed (each one found once, with its transaction).
  async function recordLanded(why) {
    let n = 0;
    for (let hit; (hit = await resolveLanded()); n++) landed(hit.a, hit.tx, why);
    return n;
  }
  /// The round's unresolved sends: record any that landed, then close any the chain is past the deadline of (it can't
  /// land now), so its tickets stop being "pending" (exempt from the size cut, the fee check and the back-off). The
  /// chain's time is read FIRST: a batch that landed before then is in the spent reads that follow.
  async function checkAttempts() {
    if (!round.attempts.some((a) => !a.done)) return;
    const tc = await chainNow();
    await recordLanded('found on chain after the relay answered with an error');
    for (const a of round.attempts) {
      if (!a.done && tc > Number(a.deadline) + deadlineMarginSecs) { a.done = true; log(`pass ${a.pass}: past its deadline and not on chain; closed`); }
    }
  }

  /// Send the signed pass. The phase is 'send' from the first line, so nothing joins, leaves or signs meanwhile.
  async function send() {
    round.phase = 'send';
    const snap = round.snapshot;
    const ts = passTickets();
    const orders = ts.map((t) => round.signed.get(lc(t.leaf)));
    // a spent note fails the whole batch. Spent by one of our own earlier sends (the relay answered with an error but
    // the batch landed): those orders are settled. Spent anywhere else: dropped with a strike.
    const spent = [];
    for (const t of ts) if (await records.spent(t.nullifier)) spent.push(t);
    if (spent.length) {
      // an earlier send of ours landed only if EVERY note in it is spent and its output notes are on chain (one buyer
      // can spend only their own note, so one spent note proves nothing: that is the griefer's move, and it gets the
      // strike below)
      await recordLanded('found on chain after the relay answered with an error');
      for (const t of spent) if (round.tickets.has(lc(t.leaf))) { strike(t, 'note spent elsewhere mid-round'); out(t, 'spent'); }
      return round.tickets.size ? 'reprice' : 'done';
    }
    const live = await trade.readPool();
    if (!live || live.reserveA !== snap.reserveA || live.reserveB !== snap.reserveB) { log('the pool moved after pricing'); return 'reprice'; }
    const tNow = BigInt(await chainNow());
    if (tNow + 120n >= snap.deadline) { log('too close to the deadline'); return 'reprice'; }
    let job;
    try { job = trade.assembleSwap({ round: snap, orders, root: round.witness.root, pathOf: (leaf) => round.witness.path(leaf) }); }
    catch (e) { log(`assembly failed: ${e.message}`); round.lastError = String(e.message || e); return 'reprice'; }
    const attempt = { pass: snap.pass, count: orders.length, fromBlock: await headBlock(), deadline: snap.deadline, reserveA: snap.reserveA, reserveB: snap.reserveB,
      nullifiers: new Set(orders.map((o) => lc(o.nullifier))), outLeaves: new Set(job.leaves.map(lc)) };
    round.attempts.push(attempt);
    log(`sending ${orders.length} orders to the relay`);
    try {
      // wait no longer than the orders stay valid
      const st = await trade.settleBatch(job, { timeoutMs: Math.max(60_000, Number(snap.deadline - tNow - 60n) * 1000), ...settleOpts });
      if (!st || st.status !== 'settled' || !st.txHash) throw new Error(`relay: ${st?.status || 'no answer'}${st?.error ? ': ' + st.error : ''}`);
      // the relay's "settled" is checked on chain: the notes spent (an RPC a block behind gets a few tries), and the
      // spending block holding this send's output notes
      for (let k = 1; !(await allSpent(attempt)); k++) {
        if (k >= confirmTries) throw new Error(`relay: said settled in ${st.txHash}, but the notes are not spent on chain`);
        await pause(confirmWaitMs);
      }
      const tx = await attemptTx(attempt);
      if (!tx) throw new Error(`relay: said settled in ${st.txHash}, but this send's notes are not in the block that spent them`);
      if (lc(tx) !== lc(st.txHash)) log(`the relay named ${st.txHash}; the chain says ${tx}`);
      landed(attempt, tx, null);
      round.result = { status: 'settled', txHash: tx };
      return 'done';
    } catch (e) {
      log(`send failed: ${e.message}`);
      round.lastError = String(e.message || e);
      // the batch (or an earlier one of ours) may have landed all the same (a wait that timed out, a status read that
      // failed). A failed read here throws to tick(), which re-prices with no strikes.
      if (await recordLanded('found on chain after the relay answered with an error')) return round.tickets.size ? 'reprice' : 'done';
      return 'reprice';
    }
  }

  /// Move the round along. Call every second or two (the server does).
  async function tick() {
    if (busy) return publicView();
    busy = true;
    try {
      if (!round || !['join', 'sign'].includes(round.phase)) {
        if (round && !['pricing', 'send'].includes(round.phase)) round = null;
        if (!round) await open();
        return publicView();
      }
      if (round.phase === 'join') {
        // a send of ours the relay answered with an error may land later, whether or not the round prices again: look
        // for it while waiting too (every attemptCheckMs), so its buyers are told and a dropped buyer's strike is taken back
        if (round.attempts.some((a) => !a.done) && now() >= (round.checkAfter || 0)) {
          round.checkAfter = now() + attemptCheckMs;
          try { await checkAttempts(); } catch (e) { log(`could not check earlier sends (next time): ${e.message}`); }
        }
        const n = round.tickets.size;
        if (round.priceAfter && now() < round.priceAfter) return publicView(); // a pricing read failed: wait before trying again
        if (n >= maxOrders || (now() >= round.closesAt && n >= minOrders)) {
          try { const ok = await price(); round.priceFails = 0; if (ok) round.priceAfter = 0; }
          catch (e) {
            // a read failed (often a long scan back to an old note): back off, and after a few failures drop the note
            // furthest back, with no strike, so one old ticket can't hold the round or burn reads every tick
            round.priceAfter = now() + priceBackoffMs;
            if (e.scan) round.priceFails = (round.priceFails || 0) + 1; // a pool read that fails says nothing about the notes
            log(`pricing failed${e.scan ? ` (${round.priceFails})` : ''}: ${e.message}`);
            const droppable = tickets().filter((t) => !pending(t));
            if (round.priceFails >= maxPriceFailures && droppable.length) {
              const oldest = droppable.reduce((a, b) => (b.block < a.block ? b : a));
              out(oldest, 'the coordinator could not read back to this note; move it to a fresh note first (a merge to yourself)');
              round.priceFails = 0;
            }
          }
        }
        else if (now() >= round.closesAt) { round.closesAt = now() + joinMs; await refreshFee(); } // not enough yet: keep waiting
        return publicView();
      }
      // sign
      if (round.needsReprice) { await reprice(); return publicView(); }
      // the pool moved since pricing: buyers' pages refuse to sign a stale round, so re-price now (no strikes)
      const live = await trade.readPool();
      if (round.phase !== 'sign') return publicView();
      if (round.needsReprice) { await reprice(); return publicView(); }
      if (!live || live.reserveA !== round.snapshot.reserveA || live.reserveB !== round.snapshot.reserveB) { log('the pool moved while signing'); await reprice(); return publicView(); }
      const ts = passTickets();
      const all = ts.every((t) => round.signed.has(lc(t.leaf)));
      if (!all && now() < round.signBy) return publicView();
      const missing = ts.filter((t) => !round.signed.has(lc(t.leaf)));
      for (const t of missing) { strike(t, 'did not sign'); out(t, 'dropped: did not sign in time'); }
      if (missing.length || !ts.length) { await reprice(); return publicView(); }
      let r;
      try { r = await send(); } catch (e) { log(`send stopped: ${e.message}`); round.lastError = String(e.message || e); r = 'reprice'; } // (a read failed before or after the relay)
      if (r !== 'done') { round.phase = 'join'; applyQueuedLeaves(); } // whoever asked to leave mid-send and did not settle
      if (r === 'done') {
        log(`round ${round.id.slice(0, 10)} done`);
        // (none left, unless an earlier send landed late with fewer orders: those pages are told to join the next round)
        for (const t of tickets()) out(t, 'the round settled without this order; join the next round');
        round = null;
        try { await open(); } catch (e) { log(`opening the next round failed (retried next tick): ${e.message}`); }
      } else await reprice();
      return publicView();
    } finally { busy = false; }
  }
  async function reprice() {
    round.snapshot = null; round.signed = new Map(); round.witness = null; round.needsReprice = false; round.passLeaves = null;
    round.phase = 'join';
    if (round.tickets.size >= minOrders && round.tries < maxPasses) {
      // a read that fails here (the pool, an earlier send's notes) backs off like any pricing failure: no strikes, and
      // the next tick in 'join' tries again
      try { return await price(); } catch (e) { round.priceAfter = now() + priceBackoffMs; log(`pricing failed: ${e.message}`); return false; }
    }
    round.tries = 0; round.closesAt = now() + joinMs;
    log(`round ${round.id.slice(0, 10)} back to taking orders (${round.tickets.size} kept)`);
    await refreshFee();
    return false;
  }

  /// What anyone can see: the round's state and size, never an order.
  function publicView() {
    if (!round) return { phase: 'closed', last: history[0] ? { roundId: history[0].id, ...history[0].result } : null };
    return { roundId: round.id, side, phase: round.phase, fee: round.fee, count: round.tickets.size, minOrders, maxOrders,
      closesAt: round.closesAt, pass: round.pass, ...(round.phase === 'sign' ? { signBy: round.signBy } : {}),
      last: history[0] ? { roundId: history[0].id, ...history[0].result } : null };
  }

  return { open, join, leave, sign, tick, orderView, publicView, _state: () => round, _strikes: strikes, _strikeCount: strikeCount, _history: () => history };
}

export { feeLadderUp };
