// A buyer's (or seller's) side of a batched round, for the page: join the coordinator's round with one note, sign when
// the round is priced (every check is in witness-trade.js signOrder, done here in the browser), and wait for the result.
// The wallet key and the note's opening never leave this file's caller: the coordinator gets a ticket and a signed order.
//
//   const r = await batchSwap({ url, side: 'buy', trade, walletPriv, note, minOut, onState })
//   r.status: 'settled'  r.txHash (null if found by the note being spent), r.outNote (the note it made; r.outNotes: every
//                        pass's candidate when the transaction is unknown: refresh the balance), r.landed
//             'out'      r.why (declined, dropped, a bad round): no order was made, the note is untouched
//             'timeout'  never signed: the note is untouched
// After signing, this waits until the order's deadline has passed before giving up, and then checks whether the note
// was spent (the batch may have landed while the coordinator was unreachable).
// Protections on the page's side:
//  - a minimum out on every pass, the higher of two: the note at the pool's marginal price (after its swap fee) as read
//    right before the join that put it in this round, less maxImpactBps; and the same at the round's own reserves,
//    less maxImpactBps. The first bounds the price itself (the round's size plus any move since joining, whoever moved
//    it: a pool pushed between joining and pricing is refused, not followed); the second bounds the round's own size if
//    the price has risen since. (A minimum from the note's solo price would refuse ordinary rounds: a round clears at
//    the price of its total.) The coordinator keeps rounds under a smaller impact, and takes out (no strike) a ticket
//    whose page would refuse a move since it joined, so an honest page is not made to decline. Pass minOut to add a
//    fixed floor too.
//  - the round's fee checked against the page's OWN relay quote, for a batch of feeOrders (the page's number, not the
//    coordinator's), before joining and again before every signature: at most 1.5x the quote (re-read each time; a
//    failed read keeps the last good one, and with none the page neither joins nor signs). A sell's quote is in WIT
//    at the pool's price: it is taken at the pool the page joined at.
//  - the round checked against the live pool before signing, and the note each pass would make handed to
//    onState({ step: 'signing', outNote }) BEFORE the order is sent, so the page can keep it whatever happens next.
//  - 'settled' only when the named transaction holds this page's note or the note reads spent; anything else
//    (unspent, or a read that failed) waits out the deadline. Once anything is signed, nothing the coordinator sends
//    (an answer of the wrong shape included) ends the wait early.
//  - before anything else, in any phase, the page asks once (a probe, which joins nothing new) whether its note is
//    already in the round: a page reloaded mid-round gets its token back before any check of its own can turn it away,
//    and learns the pass and deadline it signed before (lastSigned), so it waits that order out like any other. The
//    probe counts only once the coordinator answers it.
//  - every ticket signs the pool the page read right before joining; the coordinator holds the page to that same read,
//    so it can take out (no strike) any order the page would refuse instead of making the page decline.
//  - a round full for its size or for the prices pages joined at keeps the order as standby: the page waits, and signs
//    if a later pass has a place for it.
//  - Leave with no token yet (a join or a reloaded page's probe still out, or Leave before either) withdraws the note,
//    asking until answered: a note the coordinator has gets its token back and is left; one it is still checking (or
//    has not seen yet) is marked as left this round, so that join is refused when it finishes. Nobody is struck for it.

const json = (v) => JSON.stringify(v, (_, x) => (typeof x === 'bigint' ? x.toString() : x));
const big = (r) => r && Object.fromEntries(Object.entries(r).map(([k, v]) => [k, ['reserveA', 'reserveB', 'priceNum', 'priceDen', 'total', 'fee', 'deadline', 'amountIn'].includes(k) ? BigInt(v) : v]));
const wait = (ms, signal) => new Promise((ok, no) => {
  if (signal?.aborted) return no(new Error('stopped')); // (a listener added after the abort would never fire)
  const t = setTimeout(ok, ms); signal?.addEventListener('abort', () => { clearTimeout(t); no(new Error('stopped')); }, { once: true });
});
// the coordinator's answers that mean "not now" (retry), not "no"
const TRANSIENT = /try again in a moment|not taking orders|full|for another round|no round is open/;

export async function batchSwap({ url, side, trade, walletPriv, note, minOut = null, maxImpactBps = 1500, maxFeeBps = 1000, feeOrders = 4, checkPool = true, chainNow = null,
  fetchImpl = globalThis.fetch.bind(globalThis), pollMs = 2000, maxWaitMs = 20 * 60_000, onState = () => {}, signal } = {}) {
  const base = `${String(url).replace(/\/$/, '')}/v1/${side}`;
  // the chain's clock (a round's deadline is chain time), else this machine's
  const clock = chainNow || (async () => { try { return await trade.chainTime(); } catch { return Math.floor(Date.now() / 1000); } });
  // one request, retried through network errors and 429s with backoff; a 4xx answer is returned to the caller as an error
  async function call(path, init) {
    for (let k = 0; ; k++) {
      let r = null, b = null;
      try { r = await fetchImpl(base + path, { ...init, signal }); b = await r.json(); }
      catch (e) { if (signal?.aborted) throw e; if (k < 6) { await wait(pollMs * (k + 1), signal); continue; } throw e; }
      if ((r.status === 429 || r.status >= 500) && k < 6) { await wait(pollMs * (k + 2), signal); continue; }
      if (!r.ok) throw Object.assign(new Error(b?.error || `HTTP ${r.status}`), { status: r.status });
      return b;
    }
  }
  const get = (path, headers = {}) => call(path, { headers });
  // (a body with an order token sends it as x-order-token too: the server counts a page's requests on its token)
  const post = (path, b) => call(path, { method: 'POST', headers: { 'content-type': 'application/json', ...(typeof b?.token === 'string' ? { 'x-order-token': b.token } : {}) }, body: json(b) });
  const until = Date.now() + maxWaitMs;

  let token = null, inFlight = null, lastTicket = null, lastRoundId = null; // (lastTicket: the newest ticket sent, a probe's included)
  // the note's nullifier: what tells whether a batch spent it (a note from a deposit doesn't carry one yet)
  const nullifier = note.nullifier ?? trade.pool.nativeNu(note.owner, note.secret, note.leaf ?? trade.pool.leaf(note.asset, note.cx, note.cy, note.owner));
  const outs = new Map(); // pass → the note that pass's order makes (null: signed by an earlier copy of this page)
  const memos = new Map(); // pass → the memo this page sealed for it
  const isObj = (v) => v != null && typeof v === 'object' && !Array.isArray(v);
  // the pool as read right before the join that put this note in the round: every pass must give at least the note's
  // worth there, less maxImpactBps, and a sell's fee quote is priced there
  let joinPool = null;
  // the page's own relay quote per order, for a batch of feeOrders: the round's fee may be at most 1.5x it. Re-read
  // each time; a failed read keeps the last good quote, and with none this throws (the caller does not join or sign).
  let ownFee = null, quoteFails = 0, signQuoteFails = 0, signReadFails = 0;
  const feeCap = async (at = joinPool) => {
    try { ownFee = BigInt((await trade.quoteRelayFees({ orders: feeOrders, side, bufferBps: 5000, ...(side === 'sell' && at ? { reserves: at } : {}) })).orderFee); }
    catch (e) { if (ownFee == null) throw e; }
    return ownFee * 3n / 2n;
  };
  // the minimum this note takes at reserves r: its worth at r's marginal price, less maxImpactBps
  const worthAt = (net, r) => (net > 0n ? trade.marginalOut(side, net, BigInt(r.reserveA), BigInt(r.reserveB)) * BigInt(10000 - maxImpactBps) / 10000n : 0n);

  const sent = new Map(); // pass → the order this page signed for it
  let lastPass = 0, lastDeadline = 0; // the latest deadline signed (chain seconds): the batch can land until then
  // give up only once the wait is over AND (nothing was signed, or the chain is 5 minutes past every signed deadline)
  // a pass signed for this note by an earlier copy of this page (reloaded, then given the same token back): an order of
  // ours is out, so wait out its deadline like any other (in any phase). Seen in an order view or a token answer.
  const alreadySigned = async (ls) => {
    if (!isObj(ls) || outs.has(Number(ls.pass))) return;
    const d = Number(ls.deadline), pass = Number(ls.pass);
    if (!(Number.isSafeInteger(pass) && pass > 0)) return;
    outs.set(pass, null); lastPass = Math.max(lastPass, pass);
    const far = (await clock()) + 1800; // a page never signs a deadline more than 30 minutes out: never wait longer
    lastDeadline = Math.max(lastDeadline, Number.isFinite(d) && d > 0 && d < far ? d : far);
    onState({ step: 'already signed', pass });
  };
  const overdue = async () => Date.now() > until && (!outs.size || (await clock()) > lastDeadline + 300);
  const candidates = () => [...outs.values()].filter(Boolean);
  // once anything is signed, an order of ours can land until the last signed deadline: whatever the coordinator says,
  // wait that out (watching the note, which answers early if it is spent) before calling the note untouched
  const afterSigning = async (why) => {
    if (!outs.size) return { status: why === 'timeout' ? 'timeout' : 'out', why };
    let spent = null;
    for (;;) {
      try { spent = await trade.nullifierSpent(nullifier); } catch { spent = null; }
      if (spent) break;
      if ((await clock()) > lastDeadline + 300) break;
      onState({ step: 'waiting out the deadline', deadline: lastDeadline });
      await wait(pollMs * 3, signal);
    }
    if (spent) return { status: 'settled', txHash: null, outNote: outs.get(lastPass) ?? null, outNotes: candidates(), landed: null, why: 'the note was spent by the batch: refresh the balance' };
    return { status: why === 'timeout' ? 'timeout' : 'out', why, ...(spent == null ? { unsure: true } : {}) };
  };

  // Get this note out of the round, as far as this page can tell, asking until answered: the Leave button, and any way
  // this page stops before signing (so a ticket it may have in the round is never left to be struck).
  async function getOut() {
    // no token yet (a join still out, a reloaded page's probe still out, or Leave before either): the coordinator may
    // have this note in the round, or may still be checking a join of it. Withdraw it (not cancellable): a note in the
    // round gets its token back, so the leave below reaches it; one not in is marked as left this round, so a join of
    // it can't land later. Asked until answered: no answer (unreachable, 429, 5xx, a body that is not an answer, or
    // busy) asks again; a refusal (a ticket for a round that is over, a bad ticket) means no join of it can land
    // (the withdraw names the note and round only, no pool read: a page that is leaving holds itself to nothing)
    const named = inFlight || lastTicket;
    let leaving = token || !named ? null : trade.orderTicket({ note, roundId: named.roundId });
    const pause = (k) => new Promise((ok) => setTimeout(ok, Math.min(5000, Math.max(pollMs, 250) * Math.min(k, 4))));
    let answered = !!token, leftOk = !token, queued = false;
    // no ticket sent yet: the round now, asked until answered (else the last round this page saw)
    for (let k = 0; !token && !leaving && k < 60; k++) {
      if (k) await pause(k);
      let r, v;
      try { r = await fetchImpl(base + '/round', { headers: {} }); } catch { continue; }
      try { v = await r.json(); } catch { v = undefined; }
      if (!r.ok || !isObj(v)) continue;
      if (typeof v.roundId === 'string' && ['join', 'pricing', 'sign', 'send'].includes(v.phase)) leaving = trade.orderTicket({ note, roundId: v.roundId });
      else answered = true; // no open round: nothing to leave
      break;
    }
    if (!token && !leaving && !answered && lastRoundId) leaving = trade.orderTicket({ note, roundId: lastRoundId });
    for (let k = 0; !token && leaving && k < 60; k++) {
      if (k) await pause(k);
      let r, b;
      try { r = await fetchImpl(base + '/join', { method: 'POST', headers: { 'content-type': 'application/json' }, body: json({ ticket: leaving, probe: true, withdraw: true }) }); }
      catch { continue; } // unreachable
      try { b = await r.json(); } catch { b = undefined; }
      if (r.ok && isObj(b)) { answered = true; if (typeof b.token === 'string' && b.token) { token = b.token; leftOk = false; await alreadySigned(b.lastSigned); } break; } // in (leave it), or marked
      if (r.status === 429 || r.status >= 500 || !isObj(b)) continue; // no answer (a proxy's error page, a rate limit)
      const err = String(b.error || '');
      if (/try again in a moment/.test(err) && !/no round is open/.test(err)) continue; // busy
      answered = true; break; // refused: this ticket can't be taken (its round is over, or no round is open), so no join of it lands
    }
    // the leave, asked until answered the same way (a leave queued while the round is priced or sent may still see
    // an order of ours land)
    for (let k = 0; token && !leftOk && k < 60; k++) {
      if (k) await pause(k);
      const r = await fetchImpl(base + '/leave', { method: 'POST', headers: { 'content-type': 'application/json', 'x-order-token': token }, body: json({ token }) }).catch(() => null);
      if (!r) continue;
      let b; try { b = await r.json(); } catch { b = undefined; }
      if (r.status === 429 || r.status >= 500 || !isObj(b)) continue;
      leftOk = true; queued = r.ok && b.queued === true; break;
    }
    // an order of ours may be out: the token's order view says (a reloaded page may not have read it yet)
    let orderRead = !token || outs.size > 0;
    for (let k = 0; !orderRead && k < 3; k++) {
      if (k) await pause(k);
      try { const r = await fetchImpl(base + '/order', { headers: { 'x-order-token': token } }); const v = await r.json(); if (r.ok && isObj(v)) { await alreadySigned(v.lastSigned); orderRead = true; } } catch { /* ask again */ }
    }
    return { answered, leftOk, queued, orderRead };
  }
  // a stop before any order is signed: a join with no definite answer may have landed, so get it out first
  let maybeIn = false;
  const quit = async (res) => { if (maybeIn && !token) await getOut().catch(() => {}); return res; };

  try {
  // 1. join an open round. First, in whatever phase, ask once whether this note is already in the round (a page
  // reloaded mid-round gets its token back, and with it any order it signed, before any check of its own could turn
  // it away): a probe joins nothing new. It counts as asked only once the coordinator answers it.
  let probed = false;
  while (!token) {
    if (Date.now() > until) return quit({ status: 'timeout' });
    const v = await get('/round');
    if (isObj(v) && typeof v.roundId === 'string') lastRoundId = v.roundId;
    const probe = isObj(v) && !probed && ['join', 'pricing', 'sign', 'send'].includes(v.phase);
    if (isObj(v) && (v.phase === 'join' || probe)) {
      // the pool right now: the price this join is made at (read before every attempt, signed into its ticket, kept
      // only for the one that works). The coordinator holds the page to the same read.
      let pool;
      try {
        const p = await trade.readPool();
        if (!p || !(BigInt(p.reserveA) > 0n && BigInt(p.reserveB) > 0n)) throw new Error('the pool has no liquidity');
        pool = { reserveA: BigInt(p.reserveA), reserveB: BigInt(p.reserveB) };
      } catch (e) {
        if (probe) { await wait(pollMs, signal); continue; }
        if (++quoteFails >= 3) return quit({ status: 'out', why: `could not read the relay's quote or the pool to check the round (${e.message}): try again, or swap it alone` });
        await wait(pollMs, signal); continue;
      }
      const ticket = trade.orderTicket({ note, roundId: v.roundId, pool });
      if (probe) {
        lastTicket = ticket;
        try {
          const j = await post('/join', { ticket, probe: true });
          probed = true;
          if (isObj(j) && typeof j.token === 'string' && j.token) { token = j.token; joinPool = pool; onState({ step: 'rejoined', roundId: v.roundId }); await alreadySigned(j.lastSigned); await feeCap(pool).catch(() => {}); break; }
        } catch (e) {
          if (signal?.aborted) throw e;
          // (an answer: a refusal. No answer, which asks again: unreachable, 429, 5xx, or a body that is not one)
          if (e.status >= 400 && e.status < 500 && e.status !== 429 && !TRANSIENT.test(e.message)) probed = true;
        }
        if (!probed) { await wait(pollMs, signal); continue; }
        if (v.phase !== 'join') { await wait(pollMs, signal); continue; }
      }
      // a round taking orders: its fee against the 10% cap and against the page's own quote (the coordinator could set
      // it anywhere under the cap)
      const fee = BigInt(v.fee), value = BigInt(note.value);
      if (fee * 10000n > value * BigInt(maxFeeBps)) return quit({ status: 'out', why: `the round's fee is more than ${maxFeeBps / 100}% of this note: swap it alone` });
      let cap;
      try { cap = await feeCap(pool); quoteFails = 0; }
      catch (e) {
        if (++quoteFails >= 3) return quit({ status: 'out', why: `could not read the relay's quote or the pool to check the round (${e.message}): try again, or swap it alone` });
        await wait(pollMs, signal); continue;
      }
      if (fee > cap) return quit({ status: 'out', why: `the round's fee (${fee}) is more than 1.5x the relay's quote (${ownFee}): swap it alone` });
      inFlight = lastTicket = ticket; // (a Leave while this is out: the coordinator may have taken it; see the abort handler)
      try {
        const j = await post('/join', { ticket });
        if (!isObj(j) || typeof j.token !== 'string' || !j.token) throw new Error('the coordinator sent no token; try again in a moment');
        token = j.token; joinPool = pool; onState({ step: 'joined', roundId: v.roundId, count: v.count + 1, fee: BigInt(v.fee) });
      } catch (e) {
        if (signal?.aborted) throw e;
        // no answer (unreachable, 429, 5xx, a body that is not one): the join may have landed, so ask again, in any
        // phase, and get it out if this page stops before it learns its token
        if (e.status == null || e.status === 429 || e.status >= 500) { maybeIn = true; probed = false; }
        else if (!TRANSIENT.test(e.message)) { inFlight = null; return quit({ status: 'out', why: e.message }); }
      }
      inFlight = null;
    } else onState({ step: 'waiting for the next round', phase: v?.phase });
    if (!token) await wait(pollMs, signal);
  }

  // 2. sign each pass the coordinator prices; 3. wait for the result
  for (;;) {
    // (out of time: leave either way, so the coordinator never prices this note into a pass it will not sign)
    if (await overdue()) { if (!outs.size) await getOut().catch(() => {}); else await post('/leave', { token }).catch(() => {}); return await afterSigning('timeout'); }
    let v;
    try { v = await get('/order', { 'x-order-token': token }); }
    // no answer (unreachable, 429, 5xx, a body that is not one): keep asking until the page's own time is up, then
    // leave (before signing) or wait out the deadline (after)
    catch (e) { if (outs.size || e.status == null || e.status === 429 || e.status >= 500) { await wait(pollMs, signal); continue; } throw e; }
    // an answer of the wrong shape is no answer
    if (!isObj(v)) { await wait(pollMs, signal); continue; }
    await alreadySigned(v.lastSigned);
    const vPass = isObj(v.round) ? Number(v.round.pass) : NaN;
    if (v.phase === 'sign' && !v.signed && isObj(v.round) && Number.isSafeInteger(vPass) && vPass > 0 && vPass !== lastPass) {
      // a pass this page signed already is sent again as it was, never signed anew (one order per pass number: a pass
      // shown again with other terms must not make a second order whose note would replace the first's here)
      const again = sent.get(vPass);
      if (again) {
        try { await post('/sign', { token, order: again }); lastPass = Math.max(lastPass, vPass); }
        catch (e) { if (!(e.status == null || e.status === 429 || e.status >= 500) && !/another pass|not waiting for signatures|try again in a moment/.test(e.message)) { await getOut().catch(() => {}); return await afterSigning(e.message); } }
        await wait(pollMs, signal); continue;
      }
      let round, s, joinBinds = false;
      try {
        round = big(v.round);
        // the fee this pass would sign, against the page's own quote again (a round's fee can change after joining).
        // A page that can't read the quote three times running declines (free) rather than wait to be struck
        let maxFee;
        try { maxFee = await feeCap(); signQuoteFails = 0; }
        catch (e) { if (++signQuoteFails >= 3) throw new Error(`order: could not read the relay's quote to check this round's fee (${e.message}); nothing was signed`); throw e; }
        // the minimum: the note's worth at the price when it joined and at the round's own reserves, each less
        // maxImpactBps, the higher of the two (signOrder checks the round's reserves are the pool's right now, and its
        // price the clearing price of its total), and never under the caller's minOut
        const net = BigInt(note.value) - round.fee;
        const atRound = worthAt(net, round), atJoin = worthAt(net, joinPool);
        let floor = atJoin > atRound ? atJoin : atRound;
        joinBinds = atJoin > atRound;
        if (minOut != null && BigInt(minOut) > floor) { floor = BigInt(minOut); joinBinds = false; }
        s = await trade.signOrder({ walletPriv, note, round, minOut: floor, maxFee, now: await clock(), maxFeeBps, checkPool });
        signReadFails = 0;
      }
      catch (e) {
        let m = String(e.message || e);
        // the pool moved, or this page's node lags it: wait (the coordinator re-prices; a lagging node catches up)
        if (/not the pool's right now/.test(m)) { await wait(pollMs, signal); continue; }
        // a read that failed (the page's RPC down or rate limited, the relay's quote, a field it can't read): asked again,
        // and after three in a row the page declines (free) rather than wait out signMs and be struck
        if (!m.startsWith('order:')) {
          if (++signReadFails < 3) { await wait(pollMs, signal); continue; }
          m = `order: could not read the pool to check this round (${m}); nothing was signed`;
        }
        if (joinBinds && /below your minimum/.test(m)) m = `order: the price is more than ${maxImpactBps / 100}% worse than when you joined (the round's size and any move since); nothing was signed for this round. Check the price and try again`;
        // this page won't sign that round (past the minimum, a bad price, fee or deadline): decline, no penalty, and stop
        await getOut().catch(() => {});
        return await afterSigning(m);
      }
      sent.set(Number(round.pass), s.order);
      outs.set(Number(round.pass), s.outNote);
      memos.set(Number(round.pass), s.order.memo);
      onState({ step: 'signing', pass: Number(round.pass), outNote: s.outNote, deadline: Number(round.deadline) }); // keep it now: it is the note this order makes
      if (Number(round.deadline) > lastDeadline) lastDeadline = Number(round.deadline);
      try {
        await post('/sign', { token, order: s.order });
        lastPass = Number(round.pass);
        onState({ step: 'signed', pass: lastPass, amountOut: s.amountOut, count: round.count });
      } catch (e) {
        // no answer (the network, or a busy server): the order may have been taken; keep watching, and sign again if
        // the coordinator shows this pass unsigned. Only a definite refusal ends it.
        if (e.status == null || e.status === 429 || e.status >= 500) { await wait(pollMs, signal); continue; }
        // a definite refusal: this page will not get the order in, so leave (the ticket would be struck at signBy)
        if (!/another pass|not waiting for signatures|try again in a moment/.test(e.message)) { await getOut().catch(() => {}); return await afterSigning(e.message); }
      }
    } else if (v.phase === 'done') {
      // the batch that landed may be an earlier pass than the last one signed: look for each candidate note
      let hit = null;
      const txHash = isObj(v.result) && typeof v.result.txHash === 'string' ? v.result.txHash : null;
      if (txHash) {
        for (const [pass, n] of [...outs.entries()].filter(([, n]) => n).sort((a, b) => b[0] - a[0])) {
          const l = await trade.orderLanded(n, txHash).catch(() => ({ landed: null }));
          if (l?.landed) { hit = { outNote: n, pass, ...l }; break; }
        }
      }
      // the memo on chain should be the one this page sealed (the note is the page's either way: it holds the keys)
      if (hit) {
        onState({ step: 'settled', txHash });
        return { status: 'settled', txHash, outNote: hit.outNote, landed: true, memoOnChain: hit.memo ?? null, leafIndex: hit.leafIndex ?? null, block: hit.block ?? null,
          memoMatches: hit.memo == null ? null : String(hit.memo).toLowerCase() === String(memos.get(hit.pass)).toLowerCase() };
      }
      // this page's note is not in the named transaction (or none was named, or the read failed): believe 'settled'
      // only if the note reads spent. Unspent OR unread: an order of ours can still land until its deadline, so wait
      // that out (afterSigning keeps reading the note) before calling it untouched
      let spent = null;
      try { spent = await trade.nullifierSpent(nullifier); } catch { spent = null; }
      if (spent !== true) return await afterSigning(spent === false ? 'the coordinator says the round settled, but this note is not spent' : 'the coordinator says the round settled, but this page could not read the note to confirm it');
      onState({ step: 'settled', txHash });
      return { status: 'settled', txHash, outNote: outs.get(lastPass) ?? null, outNotes: candidates(), landed: null, why: 'refresh the balance to find the note' };
    } else if (v.phase === 'out' || v.phase === 'unknown') {
      // (a restarted coordinator, or a ticket dropped while an order of ours was out: afterSigning waits out the deadline)
      return await afterSigning(v.why || 'the coordinator no longer has this order');
    } else onState({ step: v.standby ? 'standby' : v.phase === 'send' ? 'sending' : 'waiting for the round', count: v.count });
    await wait(pollMs, signal);
  }
  } catch (e) {
    // the buyer stopped (the page's Leave button aborts `signal`): tell the coordinator, so nobody is struck for it
    if (signal?.aborted) {
      const { answered, leftOk, queued, orderRead } = await getOut();
      if ((!answered || !leftOk) && !outs.size) return { status: 'out', why: 'this page could not reach the coordinator to confirm the leave; the note may still be in the round', unsure: true };
      if (queued && !orderRead && !outs.size) return { status: 'out', why: 'you left the round as it was being sent; an order of yours may still land: refresh the balance', unsure: true };
      if (!outs.size) return { status: 'out', why: 'you left the round' };
      // signed already: the order can still land until its deadline; the note says which
      let spent = null;
      try { spent = await trade.nullifierSpent(nullifier); } catch { spent = null; }
      return spent ? { status: 'settled', txHash: null, outNote: null, outNotes: candidates(), landed: null, why: 'the round settled: refresh the balance' }
        : { status: 'out', why: 'you left the round after signing; the order is void once its deadline passes', unsure: true };
    }
    // anything else after signing (a bug, an answer this page can't handle): never call the note untouched early
    if (outs.size) return afterSigning(`stopped: ${e.message}`);
    // before signing: get the note out of the round first (a ticket left there would be struck)
    if (token || maybeIn || inFlight) await getOut().catch(() => {});
    throw e;
  }
}
