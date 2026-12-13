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
// Protections on the page's side: a minimum out by default (what the note would get alone at join, less
// maxSlippageBps; pass minOut to choose another), the round's fee checked against the page's own relay quote (at most
// 1.5x), the round checked against the live pool before signing, and the note each pass would make handed to
// onState({ step: 'signing', outNote }) BEFORE the order is sent, so the page can keep it whatever happens next.

const json = (v) => JSON.stringify(v, (_, x) => (typeof x === 'bigint' ? x.toString() : x));
const big = (r) => r && Object.fromEntries(Object.entries(r).map(([k, v]) => [k, ['reserveA', 'reserveB', 'priceNum', 'priceDen', 'total', 'fee', 'deadline', 'amountIn'].includes(k) ? BigInt(v) : v]));
const wait = (ms, signal) => new Promise((ok, no) => { const t = setTimeout(ok, ms); signal?.addEventListener('abort', () => { clearTimeout(t); no(new Error('stopped')); }, { once: true }); });
// the coordinator's answers that mean "not now" (retry), not "no"
const TRANSIENT = /try again in a moment|not taking orders|full|for another round|no round is open/;

export async function batchSwap({ url, side, trade, walletPriv, note, minOut = null, maxSlippageBps = 500, maxFeeBps = 1000, checkPool = true, chainNow = null,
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
  try {
  // 1. join an open round
  while (!token) {
    if (Date.now() > until) return { status: 'timeout' };
    const v = await get('/round');
    if (v.phase === 'join') {
      const fee = BigInt(v.fee), value = BigInt(note.value);
      if (fee * 10000n > value * BigInt(maxFeeBps)) return { status: 'out', why: `the round's fee is more than ${maxFeeBps / 100}% of this note: swap it alone` };
      // the fee against the page's own quote for the same batch (the coordinator could set it anywhere under the cap)
      let own = null;
      try { own = BigInt((await trade.quoteRelayFees({ orders: Number(v.minOrders) || 4, side, bufferBps: 5000 })).orderFee); } catch { own = null; }
      if (own != null && fee * 2n > own * 3n) return { status: 'out', why: `the round's fee (${fee}) is more than 1.5x the relay's quote (${own}): swap it alone` };
      // a minimum out by default: this note alone at the pool's price now, less maxSlippageBps
      if (minOut == null) {
        let r = null;
        try { r = await trade.readPool(); } catch { r = null; }
        if (!r || !(r.reserveA > 0n && r.reserveB > 0n)) return { status: 'out', why: 'could not read the pool to set a minimum; try again, or pass minOut' };
        const p = trade.batchPrice(side, value - fee, BigInt(r.reserveA), BigInt(r.reserveB));
        // the price is always B per A (WIT per tETH): a buy gets net x num / den, a sell net x den / num
        const alone = side === 'buy' ? (value - fee) * BigInt(p.priceNum) / BigInt(p.priceDen) : (value - fee) * BigInt(p.priceDen) / BigInt(p.priceNum);
        minOut = alone * BigInt(10000 - maxSlippageBps) / 10000n;
      }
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
      try { s = await trade.signOrder({ walletPriv, note, round, minOut: BigInt(minOut), now: await clock(), maxFeeBps, checkPool }); }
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
      // no transaction found for it: believe 'settled' only if this note really is spent
      if (!v.result?.txHash) {
        let spent = null;
        try { spent = await trade.nullifierSpent(nullifier); } catch { spent = null; }
        if (spent === false) return { status: 'out', why: 'the coordinator says the round settled, but this note is not spent: nothing happened to it' };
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
