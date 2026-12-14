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
//  - a minimum out on every pass: the note at the pool's marginal price (after its swap fee) less maxImpactBps, so the
//    page signs any round whose size moves the price by at most maxImpactBps, and none that moves it more. (A minimum
//    from the note's solo price would refuse ordinary rounds: a round clears at the price of its total.) The
//    coordinator cuts rounds to a smaller impact than this, so an honest round is never declined for its size. Pass
//    minOut to add a fixed floor too.
//  - the round's fee checked against the page's OWN relay quote, for a batch of feeOrders (the page's number, not the
//    coordinator's), before joining and again before every signature: at most 1.5x the quote (re-read each time; a
//    failed read keeps the last good one, and with none the page neither joins nor signs).
//  - the round checked against the live pool before signing, and the note each pass would make handed to
//    onState({ step: 'signing', outNote }) BEFORE the order is sent, so the page can keep it whatever happens next.
//  - 'settled' only when the named transaction holds this page's note or the note is spent; otherwise the deadline is
//    waited out.

const json = (v) => JSON.stringify(v, (_, x) => (typeof x === 'bigint' ? x.toString() : x));
const big = (r) => r && Object.fromEntries(Object.entries(r).map(([k, v]) => [k, ['reserveA', 'reserveB', 'priceNum', 'priceDen', 'total', 'fee', 'deadline', 'amountIn'].includes(k) ? BigInt(v) : v]));
const wait = (ms, signal) => new Promise((ok, no) => { const t = setTimeout(ok, ms); signal?.addEventListener('abort', () => { clearTimeout(t); no(new Error('stopped')); }, { once: true }); });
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
  const post = (path, b) => call(path, { method: 'POST', headers: { 'content-type': 'application/json' }, body: json(b) });
  const until = Date.now() + maxWaitMs;

  let token = null;
  // the note's nullifier: what tells whether a batch spent it (a note from a deposit doesn't carry one yet)
  const nullifier = note.nullifier ?? trade.pool.nativeNu(note.owner, note.secret, note.leaf ?? trade.pool.leaf(note.asset, note.cx, note.cy, note.owner));
  const outs = new Map(); // pass → the note that pass's order makes
  const memos = new Map(); // pass → the memo this page sealed for it
  // the page's own relay quote per order, for a batch of feeOrders: the round's fee may be at most 1.5x it. Re-read
  // each time; a failed read keeps the last good quote, and with none this throws (the caller does not join or sign).
  let ownFee = null, quoteFails = 0;
  const feeCap = async () => {
    try { ownFee = BigInt((await trade.quoteRelayFees({ orders: feeOrders, side, bufferBps: 5000 })).orderFee); }
    catch (e) { if (ownFee == null) throw e; }
    return ownFee * 3n / 2n;
  };
  try {
  // 1. join an open round
  while (!token) {
    if (Date.now() > until) return { status: 'timeout' };
    const v = await get('/round');
    if (v.phase === 'join') {
      const fee = BigInt(v.fee), value = BigInt(note.value);
      if (fee * 10000n > value * BigInt(maxFeeBps)) return { status: 'out', why: `the round's fee is more than ${maxFeeBps / 100}% of this note: swap it alone` };
      // the fee against the page's own quote (the coordinator could set it anywhere under the 10% cap)
      let cap;
      try { cap = await feeCap(); quoteFails = 0; }
      catch (e) {
        if (++quoteFails >= 3) return { status: 'out', why: `could not read the relay's quote to check the round's fee (${e.message}): try again, or swap it alone` };
        await wait(pollMs, signal); continue;
      }
      if (fee > cap) return { status: 'out', why: `the round's fee (${fee}) is more than 1.5x the relay's quote (${ownFee}): swap it alone` };
      try { token = (await post('/join', { ticket: trade.orderTicket({ note, roundId: v.roundId }) })).token; onState({ step: 'joined', roundId: v.roundId, count: v.count + 1, fee: BigInt(v.fee) }); }
      catch (e) { if (!TRANSIENT.test(e.message)) return { status: 'out', why: e.message }; }
    } else onState({ step: 'waiting for the next round', phase: v.phase });
    if (!token) await wait(pollMs, signal);
  }

  // 2. sign each pass the coordinator prices; 3. wait for the result
  let lastPass = 0, lastDeadline = 0; // the latest deadline signed (chain seconds): the batch can land until then
  // give up only once the wait is over AND (nothing was signed, or the chain is 5 minutes past every signed deadline)
  const overdue = async () => Date.now() > until && (!outs.size || (await clock()) > lastDeadline + 300);
  // once anything is signed, the batch can land until its deadline: never give up before then, and check the note after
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
    if (spent) return { status: 'settled', txHash: null, outNote: outs.get(lastPass) ?? null, outNotes: [...outs.values()], landed: null, why: 'the note was spent by the batch: refresh the balance' };
    return { status: why === 'timeout' ? 'timeout' : 'out', why, ...(spent == null ? { unsure: true } : {}) };
  };
  for (;;) {
    if (await overdue()) { if (!outs.size) await post('/leave', { token }).catch(() => {}); return afterSigning('timeout'); }
    let v;
    try { v = await get('/order', { 'x-order-token': token }); }
    catch (e) { if (outs.size) { await wait(pollMs, signal); continue; } throw e; } // the coordinator is unreachable: keep waiting out the deadline
    if (v.phase === 'sign' && !v.signed && v.round && Number(v.round.pass) !== lastPass) {
      const round = big(v.round);
      let s;
      try {
        // the fee this pass would sign, against the page's own quote again (a round's fee can change after joining)
        const maxFee = await feeCap();
        // the minimum: this note at the pool's marginal price, less maxImpactBps (signOrder checks the round's reserves
        // are the pool's right now, and its price the clearing price of its total), and never under the caller's minOut
        const net = BigInt(note.value) - round.fee;
        let floor = net > 0n ? trade.marginalOut(side, net, round.reserveA, round.reserveB) * BigInt(10000 - maxImpactBps) / 10000n : 0n;
        if (minOut != null && BigInt(minOut) > floor) floor = BigInt(minOut);
        s = await trade.signOrder({ walletPriv, note, round, minOut: floor, maxFee, now: await clock(), maxFeeBps, checkPool });
      }
      catch (e) {
        const m = String(e.message || e);
        if (!m.startsWith('order:') || /not the pool's right now/.test(m)) { await wait(pollMs, signal); continue; } // an RPC hiccup, or the pool moved (the coordinator re-prices)
        // this page won't sign that round (past the minimum, a bad price, fee or deadline): decline, no penalty, and stop
        await post('/leave', { token }).catch(() => {});
        return afterSigning(m);
      }
      outs.set(Number(round.pass), s.outNote);
      memos.set(Number(round.pass), s.order.memo);
      onState({ step: 'signing', pass: Number(round.pass), outNote: s.outNote }); // keep it now: it is the note this order makes
      if (Number(round.deadline) > lastDeadline) lastDeadline = Number(round.deadline);
      try {
        await post('/sign', { token, order: s.order });
        lastPass = Number(round.pass);
        onState({ step: 'signed', pass: lastPass, amountOut: s.amountOut, count: round.count });
      } catch (e) {
        // no answer (the network, or a busy server): the order may have been taken; keep watching, and sign again if
        // the coordinator shows this pass unsigned. Only a definite refusal ends it.
        if (e.status == null || e.status === 429 || e.status >= 500) { await wait(pollMs, signal); continue; }
        if (!/another pass|not waiting for signatures|try again in a moment/.test(e.message)) return afterSigning(e.message);
      }
    } else if (v.phase === 'done') {
      // the batch that landed may be an earlier pass than the last one signed: look for each candidate note
      let hit = null;
      if (v.result?.txHash) {
        for (const [pass, n] of [...outs.entries()].sort((a, b) => b[0] - a[0])) {
          const l = await trade.orderLanded(n, v.result.txHash).catch(() => ({ landed: null }));
          if (l.landed) { hit = { outNote: n, pass, ...l }; break; }
        }
      }
      onState({ step: 'settled', txHash: v.result?.txHash });
      // the memo on chain should be the one this page sealed (the note is the page's either way: it holds the keys)
      if (hit) return { status: 'settled', txHash: v.result.txHash, outNote: hit.outNote, landed: true, memoOnChain: hit.memo ?? null, leafIndex: hit.leafIndex ?? null, block: hit.block ?? null,
        memoMatches: hit.memo == null ? null : String(hit.memo).toLowerCase() === String(memos.get(hit.pass)).toLowerCase() };
      // this page's note is not in the named transaction (or none was named): believe 'settled' only if the note really
      // is spent. Unspent: an order of ours can still land until its deadline, so wait that out before calling it untouched
      {
        let spent = null;
        try { spent = await trade.nullifierSpent(nullifier); } catch { spent = null; }
        if (spent === false) return afterSigning('the coordinator says the round settled, but this note is not spent');
      }
      return { status: 'settled', txHash: v.result?.txHash ?? null, outNote: outs.get(lastPass) ?? null, outNotes: [...outs.values()], landed: null, why: 'refresh the balance to find the note' };
    } else if (v.phase === 'out' || v.phase === 'unknown') {
      // (a restarted coordinator, or a ticket dropped while an order of ours was out: afterSigning waits out the deadline)
      return afterSigning(v.why || 'the coordinator no longer has this order');
    } else onState({ step: v.phase === 'send' ? 'sending' : 'waiting for the round', count: v.count });
    await wait(pollMs, signal);
  }
  } catch (e) {
    // the buyer stopped (the page's Leave button aborts `signal`): tell the coordinator, so nobody is struck for it
    if (signal?.aborted) {
      // (a leave while the round is being priced is refused for a moment: retry it, or the ticket stays and is struck)
      for (let k = 0; token && k < 30; k++) {
        const r = await fetchImpl(base + '/leave', { method: 'POST', headers: { 'content-type': 'application/json' }, body: json({ token }) }).catch(() => null);
        const b = r ? await r.json().catch(() => ({})) : {};
        if (r && r.ok) break;
        if (r && !/try again in a moment/.test(String(b.error || ''))) break;
        await new Promise((ok) => setTimeout(ok, Math.max(pollMs, 250)));
      }
      if (!outs.size) return { status: 'out', why: 'you left the round' };
      // signed already: the order can still land until its deadline; the note says which
      let spent = null;
      try { spent = await trade.nullifierSpent(nullifier); } catch { spent = null; }
      return spent ? { status: 'settled', txHash: null, outNote: null, outNotes: [...outs.values()], landed: null, why: 'the round settled: refresh the balance' }
        : { status: 'out', why: 'you left the round after signing; the order is void once its deadline passes', unsure: true };
    }
    throw e;
  }
}
