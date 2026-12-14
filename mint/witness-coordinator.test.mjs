// node --test mint/witness-coordinator.test.mjs
// The batch coordinator with several separate wallets: tickets, pricing, each buyer signing in its own "browser", dropouts
// and re-pricing, tampering, bans, and the assembled OP_SWAP (checked by Tacit's verifyBatch inside assembleSwap and by the
// guest's stdin writer). The pool, the tree, the relay and the clock are local stubs: nothing is sent anywhere.
import test from 'node:test';
import assert from 'node:assert/strict';
import { keccak_256, bytesToHex } from './vendor/tacit/vendor/tacit-deps.min.js';
import { makeWitnessTrade, WITNESS_MARKET as M } from './witness-trade.js';
import { makeCoordinator } from './witness-coordinator.js';
import { treeWitness, ZEROS } from './tacit-lite.js';
import { stdinFor } from './vendor/tacit-trade/sp1-stdin.js';
import { solveClearing, clearingPriceBperA } from './vendor/tacit-trade/confidential-swap.js';

const POOL = '0x000000000Ed1eabD231Be41d93b719056F7febFC';
const E = 10n ** 10n;
const lc = (x) => String(x).toLowerCase();
const noNet = () => { throw new Error('test: no network'); };
const memoHashes = (memos) => memos.map((m) => '0x' + bytesToHex(keccak_256(Buffer.from(String(m).replace(/^0x/, ''), 'hex'))));
const WALLETS = ['11', '22', '33', '44', '55', '66', '77', '88', '99', 'aa', 'bb', 'cc'].map((b) => '0x' + b.repeat(32));
const FEE = 13_000n;

// one trade module per buyer (as each browser has its own), and one for the coordinator
const buyerTrade = () => makeWitnessTrade({ chainId: 31337, pool: POOL, fetchImpl: noNet });

function world({ values, side = 'buy', reserves = { init: true, reserveA: 330_000_000n, reserveB: 660_000_000_000_000n }, co: coOpts = {} } = {}) {
  const clock = { ms: 1_000_000, chainSecs: 1_800_000_000 };
  const T = buyerTrade();
  // each wallet's note: tETH deposits for a buy round, WIT notes (made by a swap) for a sell round
  let notes = values.map((v, i) => T.buildWrap({ walletPriv: WALLETS[i], amountWei: v * E, index: 1 }).note);
  if (side === 'sell') {
    notes = notes.map((n, i) => {
      const outKeys = T.deriveOutput(WALLETS[i], T.noteAnchor(n), 'swapOut', 0);
      const c = T.pool.commitXY(values[i] * 1000n, outKeys.blindingHex);
      const owner = T.pool.nkToOwner(outKeys.nk);
      return { asset: M.witAsset, value: values[i] * 1000n, blinding: outKeys.blindingHex, secret: outKeys.nk, owner, cx: c.cx, cy: c.cy, leaf: T.pool.leaf(M.witAsset, c.cx, c.cy, owner) };
    });
  }
  notes = notes.map((n, i) => ({ ...n, block: 200 + i })); // note i was inserted in block 200 + i
  const leaves = ['0x' + 'ab'.repeat(32), ...notes.map((n) => n.leaf)];
  // blocks the chain has inserts in: the notes' own, plus settles the tests add (block → { tx, leaves })
  const blocks = new Map(notes.map((n) => [n.block, { tx: '0x' + n.block.toString(16).padStart(64, '0'), leaves: [n.leaf] }]));
  // the relay stub lands what it calls settled (its notes spent, its output notes inserted, in a block of their own):
  // the coordinator checks the chain, not the relay's word
  const state = { reserves: { ...reserves }, spent: new Set(), spentAt: new Map(), blocks, sent: [], quotes: 0, fee: FEE, nextBlock: 250, hooks: {} };
  state.landJob = (job, tx = '0x' + 'cd'.repeat(32), b = state.nextBlock++) => {
    for (const nu of job.nullifiers) { state.spent.add(lc(nu)); state.spentAt.set(lc(nu), b); }
    state.blocks.set(b, { tx, leaves: job.leaves });
    return tx;
  };
  state.relay = async (job) => ({ status: 'settled', txHash: state.landJob(job) });
  const records = {
    witnessFrom: async (c, kind, from, to, targets) => {
      if (state.hooks.witness) await state.hooks.witness(from);
      const missing = targets.filter((x) => !leaves.some((l) => lc(l) === lc(x)));
      if (missing.length) return { missing };
      const w = treeWitness({ count: 0, edge: ZEROS, leaves, targets });
      return { root: w.root, path: (leaf) => w.paths[lc(leaf)] ?? w.paths[leaf] };
    },
    spent: async (nu) => { if (state.hooks.spent) await state.hooks.spent(nu); return state.spent.has(lc(nu)); },
    spentAt: async (c, nu, from, to) => state.spentAt.get(lc(nu)) ?? null,
    inserts: async (c, kind, from, to) => { const out = []; for (let b = from; b <= to; b++) if (state.blocks.has(b)) out.push({ block: b, ...state.blocks.get(b) }); return out; },
  };
  const chain = { call: async (m) => (m === 'eth_blockNumber' ? '0x100' : m === 'eth_getBlockByNumber' ? { timestamp: '0x' + clock.chainSecs.toString(16) } : noNet()) };
  const CT = buyerTrade();
  const trade = { ...CT,
    readPool: async () => ({ init: true, ...state.reserves }),
    quoteRelayFees: async () => { state.quotes++; if (state.hooks.quote) await state.hooks.quote(); return { orderFee: state.fee }; },
    settleBatch: async (job, opts) => { state.sent.push({ job, opts }); return state.relay(job); },
  };
  const logs = [];
  const co = makeCoordinator({ trade, records, chain, side, minOrders: 3, maxOrders: 8, joinMs: 60_000, signMs: 30_000, now: () => clock.ms, log: (m) => logs.push(m), pause: async () => {}, verifyMsPerSec: 1e9, ...coOpts });
  return { co, notes, clock, state, logs, T, trade };
}
// a buyer's browser: join, then sign whatever the coordinator shows
async function joinAll(w, which) {
  const v = w.co.publicView();
  const out = [];
  for (const i of which) out.push((await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: v.roundId }), { source: `10.0.0.${i}` })).token);
  return out;
}
async function signAll(w, tokens, which, { minOut = 0n } = {}) {
  const out = [];
  for (const [k, i] of which.entries()) {
    const view = w.co.orderView(tokens[k]);
    assert.equal(view.phase, 'sign');
    const s = await buyerTrade().signOrder({ walletPriv: WALLETS[i], note: w.notes[i], round: view.round, minOut, now: w.clock.chainSecs, checkPool: false });
    out.push(s);
    w.co.sign(tokens[k], s.order);
  }
  return out;
}

test('happy path: 4 wallets, one round, one OP_SWAP at the clearing price; no key ever reaches the coordinator', async () => {
  const values = [500_000n, 1_000_000n, 2_000_000n, 750_000n];
  const w = world({ values });
  await w.co.tick(); // opens
  assert.equal(w.co.publicView().phase, 'join');
  assert.equal(w.co.publicView().fee, FEE);
  const tokens = await joinAll(w, [0, 1, 2, 3]);
  await w.co.tick();
  assert.equal(w.co.publicView().phase, 'join', 'not priced before the join window ends');
  w.clock.ms += 61_000;
  await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign');
  const view = w.co.orderView(tokens[1]);
  assert.equal(view.round.amountIn, values[1], 'each buyer sees its own amount');
  assert.equal(view.round.count, 4);
  assert.ok(!JSON.stringify(view, (_, x) => (typeof x === 'bigint' ? x.toString() : x)).includes(w.notes[0].leaf.slice(2)), 'and nothing of anyone else\'s');
  assert.equal(view.round.deadline % 600n, 0n, 'one deadline, rounded to 10 minutes');
  assert.ok(view.round.deadline > BigInt(w.clock.chainSecs) + 1200n - 1n && view.round.deadline <= BigInt(w.clock.chainSecs) + 1800n);
  const signed = await signAll(w, tokens, [0, 1, 2, 3]);
  await w.co.tick(); // all signed: sends
  assert.equal(w.state.sent.length, 1);
  const job = w.state.sent[0].job;
  assert.equal(job.op.intents.length, 4);
  assert.equal(job.lockMemos.length, 5, 'four buyer memos and the protocol-fee lock\'s');
  assert.equal(job.lockMemos[4], '0x');
  assert.ok(stdinFor('swap', { ...job.op, memoHashes: memoHashes(job.lockMemos) }).length > 0, 'the guest\'s input writer takes it');
  const net = values.reduce((s, v) => s + v - FEE, 0n);
  const cp = clearingPriceBperA(solveClearing(net, 0n, 330_000_000n, 660_000_000_000_000n, 200));
  assert.deepEqual([BigInt(job.op.priceNum), BigInt(job.op.priceDen)], [cp.priceNum, cp.priceDen]);
  job.op.intents.forEach((it, i) => {
    assert.equal(BigInt(it.fee), FEE);
    assert.equal(BigInt(it.deadline), view.round.deadline);
    assert.equal(lc(job.leaves[i]), lc(signed[i].outNote.leaf), 'each buyer\'s own output note, in order');
    assert.equal(job.lockMemos[i], signed[i].order.memo, 'with its own sealed memo');
  });
  // each buyer can open its own memo (it is sealed to its own key), and the note it kept is the one the batch makes
  for (const [i, s] of signed.entries()) assert.equal(s.outNote.value, BigInt(job.op.intents[i].amountOut));
  // nothing secret left any browser: no wallet key, no note blinding, no output key
  const seen = JSON.stringify([...w.state.sent.map((x) => x.job.op), ...signed.map((s) => s.order)]).toLowerCase();
  for (const [i, n] of w.notes.entries()) {
    assert.ok(!seen.includes(WALLETS[i].slice(2)), 'no wallet key');
    assert.ok(!seen.includes(BigInt(n.blinding).toString(16).padStart(64, '0')), 'no note blinding');
    assert.ok(!seen.includes(lc(signed[i].outNote.secret).slice(2)), 'no output key');
    assert.ok(!seen.includes(BigInt(signed[i].outNote.blinding).toString(16).padStart(64, '0')), 'no output blinding');
  }
  assert.equal(w.co.publicView().last.txHash, '0x' + 'cd'.repeat(32));
  assert.equal(w.co.orderView(tokens[2]).phase, 'done');
  assert.equal(w.co.publicView().phase, 'join', 'the next round opened');
});

test('a dropout: the rest re-price and sign again; the old signatures are refused; the dropout gets a strike', async () => {
  const values = [500_000n, 1_000_000n, 2_000_000n, 750_000n, 900_000n];
  const w = world({ values });
  await w.co.tick();
  const tokens = await joinAll(w, [0, 1, 2, 3, 4]);
  w.clock.ms += 61_000; await w.co.tick();
  const first = await signAll(w, tokens.slice(0, 4), [0, 1, 2, 3]); // wallet 4 never signs
  w.clock.ms += 31_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign');
  assert.equal(w.co.publicView().pass, 2);
  assert.equal(w.co.orderView(tokens[4]).phase, 'out');
  assert.equal(w.co._strikeCount('owner:' + lc(w.notes[4].owner)), 1);
  assert.throws(() => w.co.sign(tokens[0], first[0].order), /another pass/);
  const v2 = w.co.orderView(tokens[0]).round;
  assert.equal(v2.count, 4);
  assert.equal(v2.total, values.slice(0, 4).reduce((s, v) => s + v - FEE, 0n));
  await signAll(w, tokens.slice(0, 4), [0, 1, 2, 3]);
  await w.co.tick();
  assert.equal(w.state.sent.length, 1);
  assert.equal(w.state.sent[0].job.op.intents.length, 4);
});

test('a buyer declines a price past its minimum: no strike, the rest re-price at once', async () => {
  const w = world({ values: [500_000n, 1_000_000n, 2_000_000n, 750_000n] });
  await w.co.tick();
  const tokens = await joinAll(w, [0, 1, 2, 3]);
  w.clock.ms += 61_000; await w.co.tick();
  const view = w.co.orderView(tokens[3]);
  await assert.rejects(buyerTrade().signOrder({ walletPriv: WALLETS[3], note: w.notes[3], round: view.round, minOut: 10n ** 15n, now: w.clock.chainSecs, checkPool: false }), /below your minimum/);
  w.co.leave(tokens[3]);
  await w.co.tick();
  assert.equal(w.co.publicView().pass, 2);
  assert.equal(w.co._strikeCount('owner:' + lc(w.notes[3].owner)) ?? 0, 0);
  assert.equal(w.co.orderView(tokens[3]).why, 'declined');
});

test('the pool moves or a note is spent before sending: re-price (pool) or drop with a strike (note)', async () => {
  const w = world({ values: [500_000n, 1_000_000n, 2_000_000n, 750_000n] });
  await w.co.tick();
  const tokens = await joinAll(w, [0, 1, 2, 3]);
  w.clock.ms += 61_000; await w.co.tick();
  const s = await signAll(w, tokens, [0, 1, 2, 3]);
  w.state.reserves.reserveA += 1000n; // someone traded
  await w.co.tick();
  assert.equal(w.state.sent.length, 0);
  assert.equal(w.co.publicView().pass, 2);
  const s2 = await signAll(w, tokens, [0, 1, 2, 3]);
  void s;
  // wallet 1 spends its note elsewhere before the send
  const nu = w.co._state().signed.get(lc(w.notes[1].leaf)).nullifier;
  w.state.spent.add(lc(nu));
  await w.co.tick();
  assert.equal(w.state.sent.length, 0);
  assert.equal(w.co.orderView(tokens[1]).why, 'spent');
  assert.equal(w.co._strikeCount('owner:' + lc(w.notes[1].owner)), 1);
  void s2;
});

test('tampering: every changed field is refused, and one wallet cannot sign for another\'s ticket', async () => {
  const w = world({ values: [500_000n, 1_000_000n, 2_000_000n] });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  // tickets
  const tk = w.T.orderTicket({ note: w.notes[0], roundId: rid });
  await assert.rejects(w.co.join({ ...tk, amountIn: '600000' }), /did not check/, 'a ticket claiming another amount');
  await assert.rejects(w.co.join({ ...tk, roundId: '0x' + '00'.repeat(32) }), /another round/);
  await assert.rejects(w.co.join({ ...tk, asset: M.witAsset }), /takes tETH/);
  assert.throws(() => w.T.orderTicket({ note: { ...w.notes[1], blinding: '0x' + '01'.repeat(32) }, roundId: rid }), /does not open/, 'no ticket without the note\'s opening');
  const stolen = w.T.orderTicket({ note: w.notes[1], roundId: rid });
  await assert.rejects(w.co.join({ ...stolen, cx: w.notes[2].cx, cy: w.notes[2].cy, owner: w.notes[2].owner, leaf: undefined, amountIn: '2000000' }), /did not check|does not own/, 'a ticket for someone else\'s note');
  const tokens = await joinAll(w, [0, 1, 2]);
  // the same note again (a retry after a lost answer): one ticket, the same token (IMD 5)
  assert.equal((await w.co.join(tk)).token, tokens[0]);
  assert.equal(w.co.publicView().count, 3);
  w.clock.ms += 61_000; await w.co.tick();
  const view = w.co.orderView(tokens[0]);
  const good = (await buyerTrade().signOrder({ walletPriv: WALLETS[0], note: w.notes[0], round: view.round, now: w.clock.chainSecs, checkPool: false })).order;
  for (const [k, v] of [['amountOut', (BigInt(good.amountOut) + 1n).toString()], ['fee', '12000'], ['deadline', '0'],
    ['outOwner', '0x' + '22'.repeat(32)], ['memo', 'zz'], ['pokZv', good.pokZr], ['changeKernelZ', good.pokZv], ['minOut', (BigInt(good.amountOut) + 1n).toString()]]) {
    assert.throws(() => w.co.sign(tokens[0], { ...good, [k]: v }), /order:/, `a changed ${k}`);
  }
  // wallet 1's correctly signed order sent with wallet 0's token
  const other = (await buyerTrade().signOrder({ walletPriv: WALLETS[1], note: w.notes[1], round: w.co.orderView(tokens[1]).round, now: w.clock.chainSecs, checkPool: false })).order;
  assert.throws(() => w.co.sign(tokens[0], other), /not the note this order joined with/);
  w.co.sign(tokens[0], good);
});

test('a buyer\'s page refuses a bad round: wrong price, fee over 10%, a far or past deadline, another pool, its amount changed', async () => {
  const w = world({ values: [500_000n, 1_000_000n, 2_000_000n] });
  await w.co.tick();
  const tokens = await joinAll(w, [0, 1, 2]);
  w.clock.ms += 61_000; await w.co.tick();
  const r = w.co.orderView(tokens[0]).round;
  const sign = (round) => buyerTrade().signOrder({ walletPriv: WALLETS[0], note: w.notes[0], round, now: w.clock.chainSecs, checkPool: false });
  await assert.rejects(sign({ ...r, priceNum: r.priceNum + 1n }), /not the clearing price/);
  await assert.rejects(sign({ ...r, total: r.total * 2n }), /not the clearing price/);
  await assert.rejects(sign({ ...r, fee: 60_000n }), /more than 10%/);
  await assert.rejects(sign({ ...r, fee: 13_001n }), /ladder/);
  await assert.rejects(sign({ ...r, deadline: BigInt(w.clock.chainSecs) + 7200n }), /next 30 minutes/);
  await assert.rejects(sign({ ...r, deadline: 0n }), /next 30 minutes/, 'never a no-expiry order');
  await assert.rejects(sign({ ...r, poolId: '0x' + '00'.repeat(32) }), /another pool/);
  await assert.rejects(sign({ ...r, amountIn: 1n }), /another amount/);
  await assert.rejects(sign({ ...r, side: 'sell' }), /not what the round trades/);
  await assert.doesNotReject(sign(r));
});

test('two rounds without signing: the key is turned away', async () => {
  const w = world({ values: [500_000n, 1_000_000n, 2_000_000n, 750_000n] });
  for (let round = 0; round < 2; round++) {
    if (round === 0) await w.co.tick();
    const tokens = await joinAll(w, round === 0 ? [0, 1, 2, 3] : [3]);
    void tokens;
    if (round === 1) break;
    w.clock.ms += 61_000; await w.co.tick();
    w.clock.ms += 31_000; await w.co.tick(); // nobody signs: all dropped, below minOrders → back to join
  }
  assert.equal(w.co._strikeCount('owner:' + lc(w.notes[3].owner)), 1);
  // second strike
  const s = w.co._state();
  w.clock.ms += 61_000;
  for (const i of [0, 1, 2]) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: s.id }));
  await w.co.tick(); // priced with 4 (3 + wallet 3's re-join)
  w.clock.ms += 31_000; await w.co.tick();
  assert.equal(w.co._strikeCount('owner:' + lc(w.notes[3].owner)), 2);
  await assert.rejects(w.co.join(w.T.orderTicket({ note: w.notes[3], roundId: w.co._state().id })), /too often/);
});

test('a sell round: WIT notes, fees in WIT, the WIT token named for the relay', async () => {
  const w = world({ values: [500_000n, 1_000_000n, 2_000_000n], side: 'sell' });
  await w.co.tick();
  const tokens = await joinAll(w, [0, 1, 2]);
  w.clock.ms += 61_000; await w.co.tick();
  await signAll(w, tokens, [0, 1, 2]);
  await w.co.tick();
  const job = w.state.sent[0].job;
  assert.equal(job.feeAsset, M.witToken);
  assert.ok(job.op.intents.every((it) => it.direction === 1));
});

test('the relay refuses: the round re-prices, then falls back to taking orders with the same tickets', async () => {
  const w = world({ values: [500_000n, 1_000_000n, 2_000_000n] });
  w.state.relay = async () => { throw new Error('PoolReserveMismatch'); };
  await w.co.tick();
  const tokens = await joinAll(w, [0, 1, 2]);
  w.clock.ms += 61_000; await w.co.tick();
  for (let pass = 1; pass <= 3; pass++) {
    assert.equal(w.co.publicView().pass, pass);
    await signAll(w, tokens, [0, 1, 2]);
    await w.co.tick();
  }
  assert.equal(w.state.sent.length, 3);
  assert.equal(w.co.publicView().phase, 'join');
  assert.equal(w.co.publicView().count, 3, 'tickets kept');
  assert.ok(w.state.sent.every((x) => x.opts.timeoutMs <= 1800_000), 'never waits past the orders\' deadline');
});

// ---- the liveness and security audits (2026-12-13): one test per finding ----
import { batchSwap } from './witness-batch-client.js';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const V4 = [500_000n, 1_000_000n, 2_000_000n, 750_000n];
async function toSign(w, which = [0, 1, 2, 3]) {
  await w.co.tick();
  const tokens = await joinAll(w, which);
  w.clock.ms += 61_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign');
  return tokens;
}
// the relay "lands" a job: its nullifiers spent in block `b`, its output notes inserted there by tx `tx`
function land(w, job, b = undefined, tx = '0x' + 'ee'.repeat(32)) { return w.state.landJob(job, tx, b); }
// an in-process "HTTP" for witness-batch-client, routed the way coordinator-server.mjs routes (bigint → string)
function fetchFor(co, { failOnce = {} } = {}) {
  const js = (v) => JSON.parse(JSON.stringify(v, (_, x) => (typeof x === 'bigint' ? x.toString() : x)));
  const resp = (code, b) => ({ status: code, ok: code === 200, json: async () => b });
  return async (url, init = {}) => {
    const u = new URL(url); const what = u.pathname.split('/').pop();
    if (failOnce[what]) { failOnce[what]--; throw new TypeError('fetch failed'); }
    try {
      if (!init.method) return resp(200, js(what === 'round' ? co.publicView() : co.orderView(init.headers?.['x-order-token'])));
      const b = JSON.parse(init.body);
      if (what === 'join') return resp(200, js(await co.join(b.ticket, { source: 'page', probe: b.probe === true, withdraw: b.withdraw === true })));
      if (what === 'sign') return resp(200, js(co.sign(b.token, b.order)));
      if (what === 'leave') return resp(200, js(co.leave(b.token)));
    } catch (e) { return resp(400, { error: e.message }); }
  };
}
// a page's trade module: its own keys, reading the same (stubbed) pool and relay quote as the coordinator
// (and the same stub chain: its own spent read, and the receipt lookup for a named transaction)
function pageTrade(w) {
  const t = buyerTrade(); t.readPool = w.trade.readPool; t.quoteRelayFees = w.trade.quoteRelayFees;
  t.nullifierSpent = async (nu) => w.state.spent.has(lc(nu));
  t.orderLanded = async (n, tx) => {
    for (const [b, x] of w.state.blocks) if (lc(x.tx) === lc(tx) && x.leaves.some((l) => lc(l) === lc(n.leaf))) return { landed: true, block: b, memo: null };
    return { landed: false };
  };
  return t;
}
async function drive(w, promises, { stepMs = 31_000, rounds = 40 } = {}) {
  let done = false; Promise.allSettled(promises).then(() => { done = true; });
  for (let k = 0; k < rounds && !done; k++) { await sleep(15); w.clock.ms += stepMs; await w.co.tick(); }
  return Promise.all(promises);
}

test('H1: the next round fails to open after a settle: the round is not stuck, the next tick opens it, results stay readable', async () => {
  const w = world({ values: V4 });
  const tokens = await toSign(w);
  await signAll(w, tokens, [0, 1, 2, 3]);
  let fail = true;
  w.state.hooks.quote = async () => { if (fail) { fail = false; throw new Error('quote: down'); } };
  await w.co.tick();
  assert.equal(w.state.sent.length, 1);
  assert.equal(w.co.publicView().phase, 'closed');
  assert.equal(w.co.orderView(tokens[0]).phase, 'done');
  await w.co.tick();
  assert.equal(w.co.publicView().phase, 'join', 'opened on the next tick');
  assert.equal(w.co.orderView(tokens[2]).result.txHash, '0x' + 'cd'.repeat(32));
});

test('H2: pass numbers are never reused in a round, and a buyer\'s page signs every new pass (no false strikes)', async () => {
  const w = world({ values: [...V4, 900_000n] });
  const tokens = await toSign(w, [0, 1, 2]);
  assert.equal(w.co.publicView().pass, 1);
  w.co.leave(tokens[2]); // declines: 2 < minOrders, back to taking orders
  await w.co.tick();
  assert.equal(w.co.publicView().phase, 'join');
  await assert.rejects(w.co.join(w.T.orderTicket({ note: w.notes[2], roundId: w.co.publicView().roundId })), /declined/, 'a decliner can\'t come back into the same round');
  const more = await joinAll(w, [3]);
  w.clock.ms += 61_000; await w.co.tick();
  assert.equal(w.co.publicView().pass, 2, 'the next pass is 2, not 1 again');
  await signAll(w, [tokens[0], tokens[1], more[0]], [0, 1, 3]);
  await w.co.tick();
  assert.equal(w.state.sent.length, 1);
  assert.equal(w.co._strikes.size, 0);
  // the page: two buyers through batchSwap while a third joins, declines, and a fourth makes the round
  const w2 = world({ values: [...V4, 900_000n] });
  await w2.co.tick();
  const page = (i) => batchSwap({ url: 'http://co', side: 'buy', trade: pageTrade(w2), checkPool: false, walletPriv: WALLETS[i], note: w2.notes[i], fetchImpl: fetchFor(w2.co), pollMs: 2, chainNow: async () => w2.clock.chainSecs, maxWaitMs: 20_000 });
  const pages = [page(0), page(1)];
  await sleep(40);
  const g = (await w2.co.join(w2.T.orderTicket({ note: w2.notes[2], roundId: w2.co.publicView().roundId }), { source: 'g' })).token;
  w2.clock.ms += 61_000; await w2.co.tick();
  await sleep(60);
  w2.co.leave(g); await w2.co.tick();
  await w2.co.join(w2.T.orderTicket({ note: w2.notes[3], roundId: w2.co.publicView().roundId }), { source: 'h' });
  const t3 = w2.co._state().tickets.get(lc(w2.notes[3].leaf)).token;
  w2.clock.ms += 61_000; await w2.co.tick();
  await signAll(w2, [t3], [3]);
  const res = await drive(w2, pages, { stepMs: 1000 });
  assert.deepEqual(res.map((r) => r.status), ['settled', 'settled']);
  assert.ok(res.every((r) => r.landed === null || r.landed === true));
  assert.equal(w2.co._strikes.size, 0, 'no honest buyer struck');
});

test('H3 + M1 + live #5: nothing joins or signs mid-pricing or mid-send; a leave then is queued and applied after (no strike)', async () => {
  const w = world({ values: [...V4, 900_000n, 800_000n] });
  await w.co.tick();
  const tokens = await joinAll(w, [0, 1, 2, 3, 5]);
  let joinErr = null, leaveRes = null;
  const rid = w.co.publicView().roundId;
  const origPool = w.trade.readPool;
  w.trade.readPool = async () => { // during price(): a late join and a leave
    if (w.co._state().phase === 'pricing' && !joinErr) {
      joinErr = await w.co.join(w.T.orderTicket({ note: w.notes[4], roundId: rid })).then(() => 'joined', (e) => e.message);
      leaveRes = w.co.leave(tokens[4]);
    }
    return origPool();
  };
  w.clock.ms += 61_000; await w.co.tick();
  assert.match(joinErr, /try again in a moment/);
  assert.deepEqual(leaveRes, { left: true, queued: true });
  assert.equal(w.co._state().tickets.has(lc(w.notes[5].leaf)), false, 'the queued leave is applied once pricing ends');
  assert.equal(w.co._strikes.size, 0);
  await w.co.tick(); // re-prices without it
  assert.equal(w.co._state().snapshot.count, 4);
  await signAll(w, tokens.slice(0, 4), [0, 1, 2, 3]);
  let leaveMid = null;
  w.state.hooks.spent = async () => { if (!leaveMid) leaveMid = w.co.leave(tokens[3]); };
  await w.co.tick();
  assert.deepEqual(leaveMid, { left: true, queued: true });
  assert.equal(w.state.sent.length, 1);
  assert.equal(w.state.sent[0].job.nullifiers.length, 4);
  assert.equal(w.co.orderView(tokens[3]).phase, 'done', 'the order was already on its way: it settled, and the buyer is told so');
  assert.equal(w.co._strikes.size, 0);
});

test('live #1: a signed order whose answer was lost keeps watching, and settles with the batch', async () => {
  const w = world({ values: V4 });
  await w.co.tick();
  let signCalls = 0; const base = fetchFor(w.co);
  const fetchImpl = async (url, init = {}) => {
    if (/\/sign$/.test(url) && ++signCalls <= 8) { if (signCalls === 1) await base(url, init); throw new TypeError('fetch failed'); }
    return base(url, init);
  };
  const T0 = pageTrade(w);
  const page = batchSwap({ url: 'http://co', side: 'buy', trade: T0, checkPool: false, walletPriv: WALLETS[0], note: w.notes[0], fetchImpl, pollMs: 2, chainNow: async () => w.clock.chainSecs, maxWaitMs: 20_000 });
  for (let k = 0; k < 100 && w.co.publicView().count === 0; k++) await sleep(5);
  const others = await joinAll(w, [1, 2, 3]);
  w.clock.ms += 61_000; await w.co.tick();
  for (let k = 0; k < 200 && !w.co._state().signed.has(lc(w.notes[0].leaf)); k++) await sleep(5);
  await signAll(w, others, [1, 2, 3]);
  w.state.relay = async (job) => ({ status: 'settled', txHash: land(w, job) });
  await w.co.tick();
  const r = await page;
  assert.equal(r.status, 'settled');
  assert.ok(signCalls >= 1);
});

test('live #2: a page told "out" after signing waits out the signed deadline before calling the note untouched', async () => {
  const w = world({ values: V4 });
  await w.co.tick();
  const T0 = pageTrade(w); let checks = 0;
  T0.nullifierSpent = async (nu) => { checks++; return w.state.spent.has(lc(nu)); };
  const page = batchSwap({ url: 'http://co', side: 'buy', trade: T0, checkPool: false, walletPriv: WALLETS[0], note: w.notes[0], fetchImpl: fetchFor(w.co), pollMs: 2, chainNow: async () => w.clock.chainSecs, maxWaitMs: 20_000 });
  for (let k = 0; k < 100 && w.co.publicView().count === 0; k++) await sleep(5);
  const others = await joinAll(w, [1, 2, 3]);
  w.clock.ms += 61_000; await w.co.tick();
  for (let k = 0; k < 200 && !w.co._state().signed.has(lc(w.notes[0].leaf)); k++) await sleep(5);
  await signAll(w, others, [1, 2, 3]);
  let job1 = null;
  w.state.relay = async (job) => { job1 = job; throw new Error('relay: timed out'); }; // pending, not landed
  await w.co.tick();
  // the coordinator drops the page's ticket for some other reason (a fee rise is blocked while pending, so force it)
  const st = w.co._state(); const t0 = [...st.tickets.values()].find((t) => lc(t.leaf) === lc(w.notes[0].leaf));
  st.tickets.delete(lc(t0.leaf));
  let settled = false; page.then(() => { settled = true; });
  await sleep(100);
  assert.equal(settled, false, 'still waiting: the signed pass can land until its deadline');
  land(w, job1); // pass 1 lands late
  const r = await page;
  assert.equal(r.status, 'settled');
  assert.ok(checks > 1);
});

test('live #3: the deadline is never more than 28 minutes out', async () => {
  for (const extra of [0, 1, 120, 300, 599]) {
    const w = world({ values: V4 });
    w.clock.chainSecs += extra; w.clock.ms += extra * 1000; // (the deadline is from the chain's clock)
    await toSign(w);
    const snap = w.co._state().snapshot;
    assert.ok(Number(snap.deadline) - w.clock.chainSecs <= 1680, `${Number(snap.deadline) - w.clock.chainSecs}`);
    if (extra === 120) assert.equal(Number(snap.deadline) - w.clock.chainSecs, 1680, 'rounded up, then held under 28 minutes');
    assert.ok(Number(snap.deadline) - w.clock.chainSecs >= 900);
  }
});

test('live #4: a later pass landing after an earlier one was sent credits the right pass, takes back the dropped buyer\'s strike', async () => {
  const w = world({ values: [...V4, 900_000n] });
  await w.co.tick();
  const tokens = await joinAll(w, [0, 1, 2, 3, 4]);
  w.clock.ms += 61_000; await w.co.tick();
  await signAll(w, tokens, [0, 1, 2, 3, 4]);
  let job1 = null;
  w.state.relay = async (job) => { job1 = job; throw new Error('relay: timed out'); };
  await w.co.tick();             // pass 1 pending
  await w.co.tick();             // re-priced: pass 2
  await signAll(w, tokens.slice(0, 4), [0, 1, 2, 3]);
  w.clock.ms += 61_000; await w.co.tick(); // buyer 4 missed pass 2: dropped with a strike? (no: its pass-1 order is pending)
  if (w.co._state()?.phase === 'sign') { await signAll(w, tokens, [0, 1, 2, 3, 4].filter((i) => w.co._state().tickets.has(lc(w.notes[i].leaf)))); }
  // pass 1 lands first; the next send finds the notes spent
  const tx1 = land(w, job1);
  w.state.relay = async () => ({ status: 'failed', error: 'NullifierSpent' });
  await w.co.tick();
  const h = w.co._history()[0];
  assert.equal(h.result.txHash, tx1);
  assert.equal(h.result.pass, 1);
  for (let i = 0; i < 5; i++) assert.equal(w.co.orderView(tokens[i]).result?.txHash, tx1, `buyer ${i}`);
  assert.equal(w.co._strikeCount('owner:' + lc(w.notes[4].owner)), 0);
});

test('H3: a leave during the sign tick\'s pool read re-prices instead of sending without that order', async () => {
  const w = world({ values: V4 });
  const tokens = await toSign(w);
  await signAll(w, tokens, [0, 1, 2]);
  const read = w.trade.readPool;
  let once = true;
  w.trade.readPool = async () => { const r = await read(); if (once) { once = false; w.co.leave(tokens[0]); } return r; };
  await signAll(w, [tokens[3]], [3]);
  await w.co.tick();
  assert.equal(w.state.sent.length, 0);
  assert.equal(w.co.publicView().pass, 2);
});

test('H4: the relay answers with an error but the batch landed: recorded as settled with its transaction, no re-price, no strikes', async () => {
  const w = world({ values: V4 });
  const tokens = await toSign(w);
  await signAll(w, tokens, [0, 1, 2, 3]);
  let tx;
  w.state.relay = async (job) => { tx = land(w, job); throw new Error('relay: status read timed out'); };
  await w.co.tick();
  assert.equal(w.state.sent.length, 1);
  for (const t of tokens) { const v = w.co.orderView(t); assert.equal(v.phase, 'done'); assert.equal(v.result.txHash, tx); }
  assert.equal(w.co._strikes.size, 0);
  assert.equal(w.co.publicView().phase, 'join', 'the next round is open');
});

test('H4: a send that failed lands later: the next pass finds it and records it, no strikes for our own spend', async () => {
  const w = world({ values: V4 });
  const tokens = await toSign(w);
  await signAll(w, tokens, [0, 1, 2, 3]);
  let first;
  w.state.relay = async (job) => { first = job; return { status: 'failed', error: 'proving timed out' }; };
  await w.co.tick();
  assert.equal(w.co.publicView().pass, 2, 're-priced');
  const tx = land(w, first); // ...but the first job did land
  await signAll(w, tokens, [0, 1, 2, 3]);
  w.state.relay = async () => assert.fail('must not send again');
  await w.co.tick();
  for (const t of tokens) assert.equal(w.co.orderView(t).result.txHash, tx);
  assert.equal(w.co._strikes.size, 0);
  // and the page: an order whose result names pass 1's notes finds its note among its earlier passes
});

test('H5 + security: a ticket needs the note\'s key and its real block; fakes, other people\'s notes, and old or future blocks are turned away', async () => {
  const w = world({ values: V4, co: { maxLookbackBlocks: 100 } });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  const n = w.notes[0];
  const tk = w.T.orderTicket({ note: n, roundId: rid });
  await assert.rejects(w.co.join({ ...tk, block: undefined }), /block is needed/);
  await assert.rejects(w.co.join({ ...tk, block: 201 }), /not in the block/);
  await assert.rejects(w.co.join({ ...tk, block: 999 }), /future/);
  const { nk, ...noKey } = tk;
  await assert.rejects(w.co.join(noKey), /nk must be/, 'whoever sent the note (opening, no key) can\'t enter it');
  await assert.rejects(w.co.join({ ...tk, nk: w.notes[1].secret }), /does not own/);
  assert.throws(() => w.T.orderTicket({ note: { ...n, block: undefined }, roundId: rid }), /block is needed/);
  // a made-up note (a real ticket for a note the pool never inserted)
  const fake = w.T.buildWrap({ walletPriv: WALLETS[6], amountWei: 800_000n * E, index: 9 }).note;
  await assert.rejects(w.co.join(w.T.orderTicket({ note: { ...fake, block: 203 }, roundId: rid })), /not in the block/);
  // too old to rebuild a path for (head 256, lookback 55 → before 201: note 0, in block 200)
  const old = world({ values: V4, co: { maxLookbackBlocks: 55 } });
  await old.co.tick();
  await assert.rejects(old.co.join(old.T.orderTicket({ note: old.notes[0], roundId: old.co.publicView().roundId })), /move it to a fresh note/);
  // already spent
  w.state.spent.add(lc(n.nullifier ?? w.T.pool.nativeNu(n.owner, n.secret, n.leaf)));
  await assert.rejects(w.co.join(w.T.orderTicket({ note: n, roundId: rid })), /already spent/);
});

test('H5: a ticket the tree doesn\'t have at pricing leaves with a reason, the rest go on', async () => {
  const w = world({ values: V4 });
  await w.co.tick();
  const tokens = await joinAll(w, [0, 1, 2, 3]);
  // the tree no longer has note 3 (a reorg dropped its block): the witness reports it missing
  const r = w.co._state();
  const t = r.tickets.get(lc(w.notes[3].leaf));
  r.tickets.delete(lc(w.notes[3].leaf));
  const ghost = '0x' + '77'.repeat(32);
  r.tickets.set(ghost, { ...t, leaf: ghost });
  w.clock.ms += 61_000; await w.co.tick();
  assert.equal(w.co.orderView(tokens[3]).why, 'not in the tree');
  assert.equal(w.co.publicView().phase, 'join');
  await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign', 'the other three price on the next tick');
  assert.equal(w.co._state().snapshot.count, 3);
  assert.equal(w.co._strikes.size, 0);
});

test('M2: the fee is re-read when a round waits; notes it now puts over 10% leave without a strike; a failed quote keeps the old fee', async () => {
  const w = world({ values: [140_000n, 1_000_000n, 2_000_000n] });
  await w.co.tick();
  const tokens = await joinAll(w, [0, 1]);
  w.state.fee = 15_000n; // the relay's fee rose: 15000 is over 10% of 140000
  w.clock.ms += 61_000; await w.co.tick();
  assert.equal(w.co.publicView().fee, 15_000n);
  assert.match(w.co.orderView(tokens[0]).why, /fee rose/);
  assert.equal(w.co.orderView(tokens[1]).phase, 'join');
  w.state.hooks.quote = async () => { throw new Error('quote: down'); };
  w.clock.ms += 61_000; await w.co.tick();
  assert.equal(w.co.publicView().fee, 15_000n, 'kept');
  assert.equal(w.co._strikes.size, 0);
});

test('M4: tickets per network are capped, and a network that keeps not signing is turned away whatever key it uses', async () => {
  const w = world({ values: [...V4, 900_000n, 600_000n] });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  for (const i of [0, 1, 2, 3]) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: '1.2.3.4' });
  await assert.rejects(w.co.join(w.T.orderTicket({ note: w.notes[4], roundId: rid }), { source: '1.2.3.4' }), /one network/);
  // five joins from one network at once (each awaits its reads): still only four get in
  const w3 = world({ values: [...V4, 900_000n] });
  await w3.co.tick();
  const r3 = await Promise.allSettled([0, 1, 2, 3, 4].map((i) => w3.co.join(w3.T.orderTicket({ note: w3.notes[i], roundId: w3.co.publicView().roundId }), { source: '1.2.3.4' })));
  assert.equal(r3.filter((x) => x.status === 'fulfilled').length, 4);
  w.co._strikes.set('source:5.6.7.8', 4);
  await assert.rejects(w.co.join(w.T.orderTicket({ note: w.notes[5], roundId: rid }), { source: '5.6.7.8' }), /too often/);
  await w.co.join(w.T.orderTicket({ note: w.notes[5], roundId: rid }), { source: '9.9.9.9' });
});

test('security: a memo that is not exactly a sealed memo (169 bytes) is refused (a full round stays inside the relay\'s job size)', async () => {
  const w = world({ values: V4 });
  const tokens = await toSign(w);
  const view = w.co.orderView(tokens[0]);
  const s = await buyerTrade().signOrder({ walletPriv: WALLETS[0], note: w.notes[0], round: view.round, now: w.clock.chainSecs, checkPool: false });
  assert.throws(() => w.co.sign(tokens[0], { ...s.order, memo: '0x' + 'ab'.repeat(513) }), /memo/);
  assert.throws(() => w.co.sign(tokens[0], { ...s.order, memo: s.order.memo + 'ab' }), /sealed memo/, 'not one byte over a sealed memo');
  w.co.sign(tokens[0], s.order);
});

test('M3 + client: network errors are retried; after signing, a lost coordinator is waited out and the note checked on chain', async () => {
  const w = world({ values: V4 });
  await w.co.tick();
  const chainNow = async () => w.clock.chainSecs;
  const failOnce = { join: 2, order: 3, sign: 1 };
  const pages = [0, 1, 2, 3].map((i) => batchSwap({ url: 'http://co', side: 'buy', trade: pageTrade(w), checkPool: false, walletPriv: WALLETS[i], note: w.notes[i], fetchImpl: fetchFor(w.co, { failOnce: i === 0 ? failOnce : {} }), pollMs: 2, chainNow, maxWaitMs: 20_000 }));
  const res = await drive(w, pages, { stepMs: 2000 });
  assert.deepEqual(res.map((r) => r.status), ['settled', 'settled', 'settled', 'settled']);
  // a coordinator that forgets the order after the page signed (a restart): the page waits, then finds the note spent
  const w2 = world({ values: V4 });
  await w2.co.tick();
  let forget = false, nk = null;
  const base = fetchFor(w2.co);
  const fetchImpl = async (url, init) => (forget && /\/order/.test(url) ? { status: 200, ok: true, json: async () => ({ phase: 'unknown' }) } : base(url, init));
  const T0 = pageTrade(w2);
  const spentSet = new Set();
  T0.nullifierSpent = async (nu) => spentSet.has(lc(nu));
  nk = lc(T0.pool.nativeNu(w2.notes[0].owner, w2.notes[0].secret, w2.notes[0].leaf));
  const p = batchSwap({ url: 'http://co', side: 'buy', trade: T0, checkPool: false, walletPriv: WALLETS[0], note: { ...w2.notes[0], nullifier: nk }, fetchImpl, pollMs: 2, chainNow: async () => w2.clock.chainSecs, maxWaitMs: 300 });
  await sleep(20);
  for (const i of [1, 2, 3]) await w2.co.join(w2.T.orderTicket({ note: w2.notes[i], roundId: w2.co.publicView().roundId }));
  w2.clock.ms += 61_000; await w2.co.tick();
  for (let k = 0; k < 50 && !w2.co._state().signed.has(lc(w2.notes[0].leaf)); k++) await sleep(5);
  assert.ok(w2.co._state().signed.has(lc(w2.notes[0].leaf)), 'the page signed');
  forget = true;
  await sleep(400);
  assert.equal(await Promise.race([p.then(() => 'returned'), sleep(5).then(() => 'waiting')]), 'waiting', 'note unspent: waits out the deadline');
  spentSet.add(nk); // the batch landed while the coordinator was gone: the page sees the spend and is done
  const r = await p;
  assert.equal(r.status, 'settled');
  assert.equal(r.txHash, null);
  assert.ok(r.outNotes.length >= 1);
});

test('security M1: declines are free once per network per round, then strike the network; a decliner can\'t rejoin', async () => {
  const w = world({ values: [...V4, 900_000n, 600_000n, 800_000n] });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  const j = async (i, source) => (await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source })).token;
  const honest = [await j(0, 'a'), await j(1, 'b'), await j(2, 'c')];
  const g1 = await j(3, 'grief'), g2 = await j(4, 'grief'), g3 = await j(5, 'grief');
  w.clock.ms += 61_000; await w.co.tick();
  w.co.leave(g1); await w.co.tick(); // free
  assert.equal(w.co._strikeCount('source:grief'), 0);
  w.co.leave(g2); await w.co.tick();
  w.co.leave(g3); await w.co.tick();
  assert.equal(w.co._strikeCount('source:grief'), 2);
  await assert.rejects(j(3, 'elsewhere'), /declined/);
  assert.equal(w.co._strikeCount('owner:' + lc(w.notes[0].owner)), 0, 'honest buyers untouched');
  void honest;
});

test('security L5 + L3: amounts past 2^53 are refused at the ticket; signOrder caps deadlines at 30 minutes and needs an rpc to check the pool', async () => {
  const w = world({ values: V4 });
  await w.co.tick();
  const tk = w.T.orderTicket({ note: w.notes[0], roundId: w.co.publicView().roundId });
  await assert.rejects(w.co.join({ ...tk, amountIn: String(2n ** 53n) }), /out of range/);
  const tokens = await toSign(w, [1, 2, 3]);
  const view = w.co.orderView(tokens[0]);
  await assert.rejects(buyerTrade().signOrder({ walletPriv: WALLETS[1], note: w.notes[1], round: view.round, now: w.clock.chainSecs }), /no rpc/);
  await assert.rejects(buyerTrade().signOrder({ walletPriv: WALLETS[1], note: w.notes[1], round: { ...view.round, deadline: BigInt(w.clock.chainSecs) + 1801n }, now: w.clock.chainSecs, checkPool: false }), /next 30 minutes/);
});

test('security M6 + L2 + M5 (page): a default minimum, the fee checked against the page\'s own quote, the note kept before signing, the memo compared', async () => {
  // fee over 1.5x the page's own quote: the page stays out
  const w = world({ values: V4 });
  await w.co.tick();
  const cheap = pageTrade(w); cheap.quoteRelayFees = async () => ({ orderFee: 8_000n });
  const r = await batchSwap({ url: 'http://co', side: 'buy', trade: cheap, checkPool: false, walletPriv: WALLETS[0], note: w.notes[0], fetchImpl: fetchFor(w.co), pollMs: 2, chainNow: async () => w.clock.chainSecs, maxWaitMs: 2000 });
  assert.equal(r.status, 'out'); assert.match(r.why, /1.5x/);
  // a normal round: every order carries a non-zero minimum, each page is handed its note before sending, memos match
  const w2 = world({ values: V4 });
  await w2.co.tick();
  const kept = new Map();
  const pages = [0, 1, 2, 3].map((i) => batchSwap({ url: 'http://co', side: 'buy', trade: Object.assign(pageTrade(w2), { orderLanded: async (n) => ({ landed: true, memo: w2.co._state()?.signed?.get(lc(w2.notes[i].leaf))?.memo ?? kept.get(i).memo, leafIndex: 1 }) }),
    checkPool: false, walletPriv: WALLETS[i], note: w2.notes[i], fetchImpl: fetchFor(w2.co), pollMs: 2, chainNow: async () => w2.clock.chainSecs, maxWaitMs: 20_000,
    onState: (st) => { if (st.step === 'signing') kept.set(i, { outNote: st.outNote, memo: null }); } }));
  // record each memo as signed (what the chain would carry)
  const origSign = w2.co.sign;
  w2.co.sign = (t, o) => { const r2 = origSign(t, o); for (const [i, k] of kept) if (lc(w2.notes[i].leaf) === lc(o.leaf)) k.memo = o.memo; return r2; };
  for (let k = 0; k < 400 && w2.state.sent.length === 0; k++) { await sleep(10); w2.clock.ms += 2000; await w2.co.tick(); }
  const job = w2.state.sent[0].job;
  assert.ok(job, 'sent');
  const res = await drive(w2, pages, { stepMs: 2000 });
  assert.deepEqual(res.map((x) => x.status), ['settled', 'settled', 'settled', 'settled']);
  assert.equal(kept.size, 4, 'every page got its note before the order went out');
  assert.ok(res.every((x) => x.memoMatches === true));
  const intents = job.op.intents;
  assert.equal(intents.length, 4);
  assert.ok(intents.every((it) => BigInt(it.minOut) > 0n), 'a default minimum on every order');
});

test('page: the Leave button (an aborted signal) before signing leaves the round, with no strike', async () => {
  const w = world({ values: V4 });
  await w.co.tick();
  const ctl = new AbortController();
  const p = batchSwap({ url: 'http://co', side: 'buy', trade: pageTrade(w), checkPool: false, walletPriv: WALLETS[0], note: w.notes[0], fetchImpl: fetchFor(w.co), pollMs: 2, chainNow: async () => w.clock.chainSecs, maxWaitMs: 20_000, signal: ctl.signal });
  for (let k = 0; k < 100 && w.co.publicView().count === 0; k++) await sleep(5);
  assert.equal(w.co.publicView().count, 1, 'joined');
  ctl.abort();
  const r = await p;
  assert.equal(r.status, 'out'); assert.match(r.why, /left/);
  assert.equal(w.co.publicView().count, 0, 'out of the round');
  assert.equal(w.co._strikes.size, 0);
});

test('page: a sell round with the default minimum settles (the minimum uses the sell side of the price)', async () => {
  const w = world({ values: V4, side: 'sell' });
  await w.co.tick();
  const pages = [0, 1, 2, 3].map((i) => batchSwap({ url: 'http://co', side: 'sell', trade: pageTrade(w), checkPool: false, walletPriv: WALLETS[i], note: w.notes[i], fetchImpl: fetchFor(w.co), pollMs: 2, chainNow: async () => w.clock.chainSecs, maxWaitMs: 20_000 }));
  const res = await drive(w, pages, { stepMs: 2000 });
  assert.deepEqual(res.map((r) => r.status), ['settled', 'settled', 'settled', 'settled'], JSON.stringify(res.map((r) => r.why)));
  assert.ok(w.state.sent[0].job.op.intents.every((it) => BigInt(it.minOut) > 0n));
});

// ---- the blind security review (2026-12-13, second round) ----
const nuOf = (w, i) => w.T.pool.nativeNu(w.notes[i].owner, w.notes[i].secret, w.notes[i].leaf);
test('review #1: one buyer spending its own note after a failed send cannot get the round recorded as settled; it is struck', async () => {
  const w = world({ values: V4 });
  const tokens = await toSign(w);
  await signAll(w, tokens, [0, 1, 2, 3]);
  w.state.relay = async () => { w.state.spent.add(lc(nuOf(w, 3))); return { status: 'failed', error: 'NullifierSpent' }; };
  await w.co.tick();
  await signAll(w, tokens, [0, 1, 2]);
  try { w.co.sign(tokens[3], (await buyerTrade().signOrder({ walletPriv: WALLETS[3], note: w.notes[3], round: w.co.orderView(tokens[3]).round, now: w.clock.chainSecs, checkPool: false })).order); } catch { /* fine either way */ }
  w.state.relay = async (job) => ({ status: 'settled', txHash: land(w, job, undefined, '0x' + 'ab'.repeat(32)) });
  await w.co.tick();
  for (const i of [0, 1, 2]) assert.notEqual(w.co.orderView(tokens[i]).result?.txHash ?? 'none', null, `wallet ${i} is not told 'settled' with no transaction`);
  assert.equal(w.co.orderView(tokens[3]).why, 'spent');
  assert.equal(w.co._strikeCount('owner:' + lc(w.notes[3].owner)), 1);
  // the three honest orders re-price and settle on their own
  if (w.co.publicView().phase === 'sign') { await signAll(w, tokens.slice(0, 3), [0, 1, 2]); await w.co.tick(); }
  for (const i of [0, 1, 2]) assert.equal(w.co.orderView(tokens[i]).result?.txHash, '0x' + 'ab'.repeat(32));
});

test('review #1 (page): "settled" with no transaction is believed only if the note is spent', async () => {
  const w = world({ values: V4 });
  await w.co.tick();
  const T0 = pageTrade(w); T0.nullifierSpent = async () => false;
  // (an unspent note after signing: the page waits out the order's deadline before calling it untouched)
  const p = batchSwap({ url: 'http://co', side: 'buy', trade: T0, checkPool: false, walletPriv: WALLETS[0], note: w.notes[0], fetchImpl: async (url, init) => (/\/order/.test(url) && w.co._state()?.signed?.size ? { status: 200, ok: true, json: async () => ({ phase: 'done', result: { status: 'settled', txHash: null } }) } : fetchFor(w.co)(url, init)), pollMs: 2, chainNow: async () => w.clock.chainSecs, maxWaitMs: 20_000,
    onState: (st) => { if (st.step === 'waiting out the deadline') w.clock.chainSecs += 3000; } });
  for (let k = 0; k < 100 && w.co.publicView().count === 0; k++) await sleep(5);
  for (const i of [1, 2, 3]) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: w.co.publicView().roundId }));
  w.clock.ms += 61_000; await w.co.tick();
  const r = await p;
  assert.equal(r.status, 'out'); assert.match(r.why, /not spent/);
});

test('review #2: strikes lapse after a day', async () => {
  const w = world({ values: [...V4, 900_000n] });
  await w.co.tick();
  w.co._strikes.set('source:1.1.1.1', { n: 4, at: w.clock.ms });
  await assert.rejects(w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: w.co.publicView().roundId }), { source: '1.1.1.1' }), /too often/);
  w.clock.ms += 24 * 3600_000 + 1;
  await w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: w.co.publicView().roundId }), { source: '1.1.1.1' });
});

test('review #4 + live #6: failing reads back off; only a failing scan back to the notes drops the oldest one (no strike)', async () => {
  const w = world({ values: [...V4, 900_000n] });
  await w.co.tick();
  await joinAll(w, [0, 1, 2, 3]);
  // the pool read fails: back off, never drop anyone
  const real = w.trade.readPool; let calls = 0;
  w.trade.readPool = async () => { calls++; throw new Error('rpc: down'); };
  w.clock.ms += 61_000;
  for (let k = 0; k < 10; k++) { await w.co.tick(); w.clock.ms += 2_000; }
  assert.equal(calls, 1, 'backs off instead of re-reading every tick');
  for (let k = 0; k < 4; k++) { w.clock.ms += 31_000; await w.co.tick(); }
  assert.equal(w.co.publicView().count, 4, 'a pool outage drops nobody');
  // the scan back to the oldest note fails: after 3 tries that note leaves, with no strike
  w.trade.readPool = real;
  w.state.hooks.witness = async () => { throw new Error('logs: range too large'); };
  for (let k = 0; k < 3; k++) { w.clock.ms += 31_000; await w.co.tick(); }
  assert.equal(w.co.publicView().count, 3);
  assert.equal(w.co._strikes.size, 0);
  w.state.hooks.witness = null; w.clock.ms += 31_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign');
});

// ---- IMD review of 92e745b (job d08e69c8, 2026-12-14): one test per finding, from the report's own probes ----

test('IMD 1 (P1): a round fee that rises after joining past 1.5x the page\'s own quote is declined at signing', async () => {
  const w = world({ values: V4 });
  await w.co.tick();
  const T2 = pageTrade(w); T2.quoteRelayFees = async () => ({ orderFee: 13_000n }); // the page's own quote stays at 13,000
  let why = null;
  const p = batchSwap({ url: 'http://co', side: 'buy', trade: T2, checkPool: false, walletPriv: WALLETS[2], note: w.notes[2], fetchImpl: fetchFor(w.co), pollMs: 2, chainNow: async () => w.clock.chainSecs, maxWaitMs: 20_000,
    onState: (st) => { if (st.step === 'waiting out the deadline') why = 'signed'; } });
  for (let k = 0; k < 200 && w.co.publicView().count === 0; k++) await sleep(5);
  assert.equal(w.co.publicView().count, 1, 'joined at 13,000');
  w.state.fee = 60_000n; // the coordinator's quote jumps (3% of the 2,000,000 note: the ticket stays)
  w.clock.ms += 61_000; await w.co.tick(); // not enough orders: back to join, refreshFee
  assert.equal(w.co.publicView().fee, 60_000n);
  for (const i of [1, 3]) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: w.co.publicView().roundId }));
  w.clock.ms += 61_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign');
  const r = await p;
  assert.equal(r.status, 'out'); assert.match(r.why, /above this page's cap \(19500/);
  assert.equal(why, null);
  assert.equal(w.state.sent.length, 0, 'nothing sent with the page\'s order');
});

test('IMD 1 (P6): a relay quote the page cannot read means no join (fails closed), never an unchecked fee', async () => {
  const w = world({ values: V4, co: { maxFeeBps: 1000 } });
  w.state.fee = 190_000n; // 9.5% of the 2,000,000 note: under the 10% cap, 14.6x an honest quote
  await w.co.tick();
  const T2 = pageTrade(w); let reads = 0;
  T2.quoteRelayFees = async () => { reads++; throw new Error('HTTP 429'); };
  const r = await batchSwap({ url: 'http://co', side: 'buy', trade: T2, checkPool: false, walletPriv: WALLETS[2], note: w.notes[2], fetchImpl: fetchFor(w.co), pollMs: 2, chainNow: async () => w.clock.chainSecs, maxWaitMs: 20_000 });
  assert.equal(r.status, 'out'); assert.match(r.why, /could not read the relay's quote/);
  assert.equal(reads, 3, 'retried before giving up');
  assert.equal(w.co.publicView().count, 0, 'never joined');
  // and the page sizes its own quote: it asks for its own batch size, not the coordinator's minOrders
  const asked = [];
  const T3 = pageTrade(w); T3.quoteRelayFees = async (o) => { asked.push(o.orders); return { orderFee: 13_000n }; };
  const r3 = await batchSwap({ url: 'http://co', side: 'buy', trade: T3, checkPool: false, walletPriv: WALLETS[2], note: w.notes[2], fetchImpl: fetchFor(w.co), pollMs: 2, chainNow: async () => w.clock.chainSecs, maxWaitMs: 2000 });
  assert.equal(r3.status, 'out'); assert.match(r3.why, /1.5x/);
  assert.deepEqual([...new Set(asked)], [4]);
});

test('IMD 2 (P4): four 0.1 ETH buyers on the 3.3 ETH launch pool settle with the defaults; nobody is struck', async () => {
  const w = world({ values: [10_000_000n, 10_000_000n, 10_000_000n, 10_000_000n], co: { minOrders: 4 } });
  await w.co.tick();
  const pages = [0, 1, 2, 3].map((i) => batchSwap({ url: 'http://co', side: 'buy', trade: pageTrade(w), checkPool: false, walletPriv: WALLETS[i], note: w.notes[i], fetchImpl: fetchFor(w.co), pollMs: 2, chainNow: async () => w.clock.chainSecs, maxWaitMs: 20_000 }));
  const res = await drive(w, pages, { stepMs: 2000 });
  assert.deepEqual(res.map((r) => r.status), ['settled', 'settled', 'settled', 'settled'], JSON.stringify(res.map((r) => r.why)));
  assert.equal(w.state.sent.length, 1);
  assert.equal(w.state.sent[0].job.op.intents.length, 4);
  assert.equal(w.co._strikes.size, 0);
});

test('IMD 2: a round is cut to the coordinator\'s price-impact cap (join order, the rest standby, no strikes); a note too big for a round is told to swap alone at join', async () => {
  // 3.3 ETH pool, a 9% cap, rounds of 2: a 0.6 ETH note is refused at join; three 0.1 ETH notes fit (8.2%), the 4th and 5th are cut
  const w = world({ values: [10_000_000n, 10_000_000n, 10_000_000n, 10_000_000n, 10_000_000n, 60_000_000n], co: { minOrders: 2, maxImpactBps: 900 } });
  await w.co.tick();
  await assert.rejects(w.co.join(w.T.orderTicket({ note: w.notes[5], roundId: w.co.publicView().roundId })), /too large for a round.*swap it alone/);
  const tokens = await joinAll(w, [0, 1, 2, 3, 4]);
  w.clock.ms += 61_000; await w.co.tick();
  const snap = w.co._state().snapshot;
  assert.ok(snap, 'priced');
  assert.ok(w.trade.batchImpactBps('buy', snap.total, snap.reserveA, snap.reserveB) <= 900);
  const cut = tokens.filter((t) => w.co.orderView(t).standby === true); // (kept as standby: a place may open in a later pass)
  assert.deepEqual([snap.count, cut.length], [3, 2]);
  assert.equal(w.co._strikes.size, 0);
  // a page with a 10% limit signs what a 9% coordinator priced
  for (const [k, t] of tokens.entries()) {
    const v = w.co.orderView(t);
    if (v.phase !== 'sign' || !v.round) continue; // (standby: not in this pass)
    const n = w.notes[k], T = pageTrade(w);
    const floor = T.marginalOut('buy', BigInt(n.value) - v.round.fee, v.round.reserveA, v.round.reserveB) * 9000n / 10000n;
    await T.signOrder({ walletPriv: WALLETS[k], note: n, round: v.round, minOut: floor, now: w.clock.chainSecs, checkPool: false });
  }
});

test('IMD 3 (P2): a "done" naming a transaction without this page\'s note, with the note unspent, is not called settled', async () => {
  const w = world({ values: V4 });
  await w.co.tick();
  const T0 = pageTrade(w); T0.nullifierSpent = async () => false; T0.orderLanded = async () => ({ landed: false });
  const p = batchSwap({ url: 'http://co', side: 'buy', trade: T0, checkPool: false, walletPriv: WALLETS[0], note: w.notes[0],
    fetchImpl: async (url, init) => (/\/order/.test(url) && w.co._state()?.signed?.size ? { status: 200, ok: true, json: async () => ({ phase: 'done', result: { status: 'settled', txHash: '0x' + '99'.repeat(32) } }) } : fetchFor(w.co)(url, init)),
    pollMs: 2, chainNow: async () => w.clock.chainSecs, maxWaitMs: 20_000, onState: (st) => { if (st.step === 'waiting out the deadline') w.clock.chainSecs += 3000; } });
  for (let k = 0; k < 100 && w.co.publicView().count === 0; k++) await sleep(5);
  for (const i of [1, 2, 3]) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: w.co.publicView().roundId }));
  w.clock.ms += 61_000; await w.co.tick();
  const r = await p;
  assert.equal(r.status, 'out'); assert.match(r.why, /not spent/);
});

test('IMD 4 (P3): one failed spent-read while resolving a send that landed strikes nobody; the next tick records it', async () => {
  const w = world({ values: V4 });
  const tokens = await toSign(w);
  await signAll(w, tokens, [0, 1, 2, 3]);
  let first;
  w.state.relay = async (job) => { first = job; return { status: 'failed', error: 'proving timed out' }; };
  await w.co.tick();
  const tx = land(w, first);
  await signAll(w, tokens, [0, 1, 2, 3]);
  w.state.relay = async () => assert.fail('must not send again');
  let calls = 0;
  w.state.hooks.spent = async () => { if (++calls === 5) throw new Error('429 rate limited'); }; // the first read inside resolveLanded
  await w.co.tick();
  assert.equal(w.co._strikes.size, 0, 'nobody struck on a failed read');
  for (const t of tokens) assert.notEqual(w.co.orderView(t).phase, 'out');
  w.state.hooks.spent = null;
  for (let k = 0; k < 4 && !w.co.orderView(tokens[0]).result; k++) { w.clock.ms += 2000; await w.co.tick(); if (w.co.publicView().phase === 'sign') await signAll(w, tokens, [0, 1, 2, 3]); }
  for (const t of tokens) assert.equal(w.co.orderView(t).result?.txHash, tx);
  assert.equal(w.co._strikes.size, 0);
  assert.equal(w.co._history().length, 1);
});

test('IMD 5 (P5): a lost /join answer is retried and gets the same token back; the page signs and nobody is struck', async () => {
  const w = world({ values: V4 });
  await w.co.tick();
  // the coordinator stores the ticket, then the answer is lost
  const base = fetchFor(w.co); let lost = 1;
  const fetchImpl = async (url, init) => { const r = await base(url, init); if (/\/join$/.test(url) && lost) { lost--; throw new TypeError('fetch failed'); } return r; };
  const p = batchSwap({ url: 'http://co', side: 'buy', trade: pageTrade(w), checkPool: false, walletPriv: WALLETS[2], note: w.notes[2], fetchImpl, pollMs: 2, chainNow: async () => w.clock.chainSecs, maxWaitMs: 20_000 });
  const others = [0, 1, 3].map((i) => batchSwap({ url: 'http://co', side: 'buy', trade: pageTrade(w), checkPool: false, walletPriv: WALLETS[i], note: w.notes[i], fetchImpl: base, pollMs: 2, chainNow: async () => w.clock.chainSecs, maxWaitMs: 20_000 }));
  const res = await drive(w, [p, ...others], { stepMs: 2000 });
  assert.deepEqual(res.map((r) => r.status), ['settled', 'settled', 'settled', 'settled'], JSON.stringify(res.map((r) => r.why)));
  assert.equal(w.co._strikes.size, 0);
  // directly: the same ticket twice is one ticket and one token
  const w2 = world({ values: V4 });
  await w2.co.tick();
  const tk = w2.T.orderTicket({ note: w2.notes[0], roundId: w2.co.publicView().roundId });
  const a = await w2.co.join(tk), b = await w2.co.join(tk);
  assert.equal(a.token, b.token);
  assert.equal(w2.co.publicView().count, 1);
});

// ---- IMD review of 40f5c1d (job 64fd8a01, 2026-12-14): one test per finding, from the report's own reproductions ----
const SERVER = { minOrders: 4, maxOrders: 32, joinMs: 120_000, signMs: 45_000 }; // coordinator-server.mjs's defaults
const tenth = (n) => Array(n).fill(10_000_000n); // 0.1 ETH notes
const pageOf = (w, i, extra = {}) => batchSwap({ url: 'http://co', side: extra.side || 'buy', trade: extra.trade || pageTrade(w), checkPool: false, walletPriv: WALLETS[i], note: w.notes[i],
  fetchImpl: extra.fetchImpl || fetchFor(w.co), pollMs: 2, chainNow: async () => w.clock.chainSecs, maxWaitMs: 20_000, ...extra });

test('IMD2 1: a note too big to share a round is refused at join, so early joiners can\'t crowd the round below minOrders', async () => {
  // case 1: a 0.4 ETH note first (4 like it would move the 3.3 ETH pool past 12%), then four 0.1 ETH notes
  const w = world({ values: [40_000_000n, ...tenth(4)], co: SERVER });
  await w.co.tick();
  await assert.rejects(w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: w.co.publicView().roundId }), { source: 'big' }), /too large for a round/);
  await joinAll(w, [1, 2, 3, 4]);
  w.clock.ms += 121_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign'); assert.equal(w.co.publicView().count, 4);
  // case 2, all honest: whatever joins, any minOrders tickets in a round fit together, so a round that has them prices
  const w2 = world({ values: [15_000_000n, 15_000_000n, 15_000_000n, 5_000_000n, 5_000_000n, 5_000_000n, 5_000_000n], co: SERVER });
  await w2.co.tick();
  for (const i of [0, 1, 2]) await assert.rejects(w2.co.join(w2.T.orderTicket({ note: w2.notes[i], roundId: w2.co.publicView().roundId }), { source: `s${i}` }), /too large/);
  await joinAll(w2, [3, 4, 5, 6]);
  w2.clock.ms += 121_000; await w2.co.tick();
  assert.equal(w2.co.publicView().phase, 'sign');
  // the pool moves after joining (a sell halves the ETH side): a ticket now too big leaves at pricing, no strike
  const w3 = world({ values: [...tenth(3), 2_000_000n, 2_000_000n, 2_000_000n], co: { minOrders: 3 } });
  await w3.co.tick();
  const t3 = await joinAll(w3, [0, 1, 2, 3, 4, 5]);
  w3.state.reserves = { reserveA: 165_000_000n, reserveB: 1_320_000_000_000_000n };
  w3.clock.ms += 61_000; await w3.co.tick();
  assert.match(w3.co.orderView(t3[0]).why, /pool moved since you joined.*too large/);
  assert.equal(w3.co.publicView().phase, 'sign'); assert.equal(w3.co.publicView().count, 3);
  assert.equal(w3.co._strikes.size, 0);
});

test('IMD2 1: a page past the round size waits as standby, and is told to join the next round when it settles (nothing signed, no strike)', async () => {
  const w = world({ values: tenth(5), co: { minOrders: 3 } }); // 3 x 0.1 = 8.2%, 4 = 10.6%, 5 = 12.9%: the 5th waits
  await w.co.tick();
  const others = await joinAll(w, [0, 1, 2, 3]);
  const steps = [];
  const p = pageOf(w, 4, { onState: (st) => steps.push(st.step) });
  for (let k = 0; k < 200 && w.co.publicView().count < 5; k++) await sleep(5);
  w.clock.ms += 61_000; await w.co.tick();
  for (let k = 0; k < 200 && !steps.includes('standby'); k++) await sleep(5);
  assert.ok(steps.includes('standby'), steps.join(' | '));
  await signAll(w, others, [0, 1, 2, 3]);
  await w.co.tick();
  const r = await p;
  assert.equal(r.status, 'out'); assert.match(r.why, /settled without this order; join the next round/);
  assert.equal(w.co._history()[0].result.count, 4);
  assert.equal(w.co._strikes.size, 0);
});

test('IMD2 2: a pool pushed between joining and pricing is refused: the coordinator takes the tickets out, and a page refuses on its own', async () => {
  const w = world({ values: tenth(4), co: SERVER });
  await w.co.tick();
  const pages = [0, 1, 2, 3].map((i) => pageOf(w, i));
  for (let k = 0; k < 400 && w.co.publicView().count < 4; k++) await sleep(5);
  // a 3.3 ETH buy before pricing: the pool doubles on the ETH side (WIT about 4x dearer)
  w.state.reserves = { reserveA: 660_000_000n, reserveB: 333_333_333_333_334n };
  w.clock.ms += 121_000; await w.co.tick();
  const res = await Promise.all(pages);
  assert.deepEqual(res.map((r) => r.status), ['out', 'out', 'out', 'out']);
  for (const r of res) assert.match(r.why, /price moved more than 14.5% from when you joined/);
  assert.equal(w.state.sent.length, 0, 'nothing signed, nothing sent');
  assert.equal(w.co._strikes.size, 0, 'taken out by the coordinator: no page declined, nobody struck');
  // and a page that read the pool tighter than it is (a stale or pushed read): the coordinator turns that join away
  // ("try again"), the page reads again and joins on the pool as it is, and the round settles (no decline, no strike)
  const w3 = world({ values: tenth(4), co: SERVER });
  await w3.co.tick();
  const T3 = pageTrade(w3); let reads = 0;
  T3.readPool = async () => (reads++ < 1 ? { init: true, reserveA: 300_000_000n, reserveB: 720_000_000_000_000n } : w3.trade.readPool());
  const seen = [];
  const f3 = fetchFor(w3.co), fetch3 = async (url, init) => { const r = await f3(url, init); if (/\/join$/.test(url) && !r.ok) seen.push((await r.json()).error); return { ...r, json: async () => (r.ok ? r.json() : { error: seen.at(-1) }) }; };
  const p3 = pageOf(w3, 0, { trade: T3, fetchImpl: fetch3 });
  for (let k = 0; k < 400 && w3.co.publicView().count < 1; k++) await sleep(5);
  assert.match(seen[0] || '', /moved since your page read it/);
  const o3 = [1, 2, 3].map((i) => pageOf(w3, i));
  const r3 = await drive(w3, [p3, ...o3], { stepMs: 31_000 });
  assert.deepEqual(r3.map((r) => r.status), ['settled', 'settled', 'settled', 'settled']);
  assert.equal(w3.co._strikes.size, 0);
  // control: the same pool not pushed settles (and a price that rose since joining is no reason to refuse)
  const w2 = world({ values: tenth(4), co: SERVER });
  await w2.co.tick();
  const pages2 = [0, 1, 2, 3].map((i) => pageOf(w2, i));
  for (let k = 0; k < 400 && w2.co.publicView().count < 4; k++) await sleep(5);
  w2.state.reserves = { reserveA: 320_000_000n, reserveB: 680_625_000_000_000n }; // a small sell: WIT a little cheaper
  const res2 = await drive(w2, pages2, { stepMs: 31_000 });
  assert.deepEqual(res2.map((r) => r.status), ['settled', 'settled', 'settled', 'settled'], JSON.stringify(res2.map((r) => r.why)));
});

test('IMD2 2: a sell page prices its own fee quote at the pool it joined at, not the pool as it moved since', async () => {
  const w = world({ values: V4, side: 'sell' });
  await w.co.tick();
  const asked = [];
  const T = pageTrade(w); T.quoteRelayFees = async (o) => { asked.push(o.reserves ? [o.reserves.reserveA, o.reserves.reserveB] : null); return { orderFee: FEE }; };
  const ctl = new AbortController();
  const p = pageOf(w, 0, { side: 'sell', trade: T, signal: ctl.signal });
  for (let k = 0; k < 200 && w.co.publicView().count < 1; k++) await sleep(5);
  const joined = [330_000_000n, 660_000_000_000_000n];
  const others = await joinAll(w, [1, 2]);
  w.state.reserves = { reserveA: 326_700_000n, reserveB: 666_666_666_666_667n }; // a sell since: WIT 2% cheaper
  w.clock.ms += 61_000; await w.co.tick();
  for (let k = 0; k < 400 && !w.co._state()?.signed?.has(lc(w.notes[0].leaf)) && !(await Promise.race([p.then(() => true), sleep(1).then(() => false)])); k++);
  assert.ok(asked.length >= 2);
  for (const a of asked) assert.deepEqual(a, joined, 'every quote at the joined pool');
  ctl.abort(); await p.catch(() => {});
  void others;
});

test('IMD2 3: a lost /join answer retried after the round priced gets the same token, and the page signs (nobody struck)', async () => {
  const w = world({ values: V4, co: { maxOrders: 4 } });
  await w.co.tick();
  const tokens = await joinAll(w, [0, 1, 2]);
  const tk = w.T.orderTicket({ note: w.notes[3], roundId: w.co.publicView().roundId });
  const a = await w.co.join(tk, { source: '10.0.0.3' }); // stored; the answer is "lost"
  await w.co.tick(); // full: priced
  assert.equal(w.co.publicView().phase, 'sign');
  assert.equal((await w.co.join(tk, { source: '10.0.0.3' })).token, a.token);
  // end to end: the page's first /join answer is lost as the round prices; it retries, signs, and settles
  const w2 = world({ values: V4, co: { maxOrders: 4 } });
  await w2.co.tick();
  const others = await joinAll(w2, [0, 1, 2]);
  const base = fetchFor(w2.co); let lost = true;
  const fetchImpl = async (url, init) => { const r = await base(url, init); if (/\/join$/.test(url) && lost && !/"probe":true/.test(init.body)) { lost = false; await w2.co.tick(); throw new TypeError('fetch failed'); } return r; };
  const p = pageOf(w2, 3, { fetchImpl });
  for (let k = 0; k < 400 && !w2.co._state()?.signed?.has(lc(w2.notes[3].leaf)); k++) await sleep(5);
  assert.ok(w2.co._state().signed.has(lc(w2.notes[3].leaf)), 'the page got its token back and signed');
  await signAll(w2, others, [0, 1, 2]);
  await w2.co.tick();
  assert.equal((await p).status, 'settled');
  assert.equal(w2.co._strikes.size, 0);
  void tokens;
});

test('IMD2 3: a reloaded page whose note already signed this pass waits out the deadline instead of calling it untouched', async () => {
  const w = world({ values: V4 });
  const tokens = await toSign(w);
  await signAll(w, tokens, [0]); // an earlier copy of the page signed for note 0
  let forget = false;
  const base = fetchFor(w.co);
  const fetchImpl = async (url, init) => (forget && /\/order/.test(url) ? { status: 200, ok: true, json: async () => ({ phase: 'unknown' }) } : base(url, init));
  const steps = [];
  const p = pageOf(w, 0, { fetchImpl, onState: (st) => steps.push(st.step) });
  for (let k = 0; k < 400 && !steps.includes('already signed'); k++) await sleep(5);
  assert.ok(steps.includes('already signed'), steps.join(' | '));
  forget = true; // the coordinator now forgets the order (a restart)
  await sleep(100);
  assert.equal(await Promise.race([p.then(() => 'returned'), sleep(5).then(() => 'waiting')]), 'waiting', 'an order of this note is out: wait');
  w.clock.chainSecs += 3600; // past the deadline, note unspent: now it may say so
  const r = await p;
  assert.equal(r.status, 'out');
});

test('IMD2 4: "done" with the page\'s spent-read failing is never reported settled', async () => {
  // case 1: nothing signed
  const T = pageTrade(world({ values: V4 }));
  T.orderLanded = async () => ({ landed: false }); T.nullifierSpent = async () => { throw new Error('HTTP 429'); };
  const resp = (b) => ({ status: 200, ok: true, json: async () => b });
  const fake = async (url) => (/\/round/.test(url) ? resp({ phase: 'join', fee: '13000', roundId: '0x' + '01'.repeat(32), count: 0 })
    : /\/join/.test(url) ? resp({ token: 't' }) : resp({ phase: 'done', result: { status: 'settled', txHash: '0x' + '99'.repeat(32) } }));
  const w0 = world({ values: V4 });
  const r1 = await batchSwap({ url: 'http://co', side: 'buy', trade: T, checkPool: false, walletPriv: WALLETS[0], note: w0.notes[0], fetchImpl: fake, pollMs: 2, chainNow: async () => w0.clock.chainSecs, maxWaitMs: 20_000 });
  assert.equal(r1.status, 'out');
  // case 2: signed pass 1; then a false "done" and the read fails: wait out the deadline, then "out", unsure
  const w = world({ values: V4 });
  await w.co.tick();
  const T2 = pageTrade(w); T2.orderLanded = async () => ({ landed: false }); T2.nullifierSpent = async () => { throw new Error('HTTP 429'); };
  const base = fetchFor(w.co);
  const fetchImpl = async (url, init) => (/\/order/.test(url) && w.co._state()?.signed?.size ? resp({ phase: 'done', result: { status: 'settled', txHash: '0x' + '99'.repeat(32) } }) : base(url, init));
  const p = pageOf(w, 0, { trade: T2, fetchImpl, onState: (st) => { if (st.step === 'waiting out the deadline') w.clock.chainSecs += 3000; } });
  for (let k = 0; k < 100 && w.co.publicView().count === 0; k++) await sleep(5);
  for (const i of [1, 2, 3]) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: w.co.publicView().roundId }));
  w.clock.ms += 61_000; await w.co.tick();
  const r2 = await p;
  assert.equal(r2.status, 'out'); assert.equal(r2.unsure, true);
  assert.equal(w.state.sent.length, 0);
});

test('IMD2 5: after signing, an answer of the wrong shape never ends the wait early', async () => {
  for (const bad of [null, 'round', { phase: 'sign', signed: false, round: { pass: 99, fee: 'x' } }]) {
    const w = world({ values: V4 });
    await w.co.tick();
    const base = fetchFor(w.co);
    const resp = (b) => ({ status: 200, ok: true, json: async () => b });
    const fetchImpl = async (url, init) => (/\/order/.test(url) && w.co._state()?.signed?.has(lc(w.notes[0].leaf)) ? resp(bad) : base(url, init));
    const p = pageOf(w, 0, { fetchImpl, maxWaitMs: 1500 });
    for (let k = 0; k < 100 && w.co.publicView().count === 0; k++) await sleep(5);
    for (const i of [1, 2, 3]) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: w.co.publicView().roundId }));
    w.clock.ms += 61_000; await w.co.tick();
    for (let k = 0; k < 200 && !w.co._state().signed.has(lc(w.notes[0].leaf)); k++) await sleep(5);
    await sleep(60);
    assert.equal(await Promise.race([p.then(() => 'returned', (e) => 'threw: ' + e.message), sleep(5).then(() => 'waiting')]), 'waiting', JSON.stringify(bad));
    w.state.spent.add(lc(nuOf(w, 0))); // the batch landed; once its wait is over the page reads the note
    w.clock.chainSecs += 3600;
    assert.equal((await p).status, 'settled');
  }
});

test('IMD2 6: notes each spent elsewhere after a refused send are not recorded as that send settling', async () => {
  const w = world({ values: [...V4, ...V4], co: { maxPasses: 1 } });
  w.state.relay = async () => ({ status: 'failed', error: 'refused' });
  await w.co.tick();
  const t1 = await joinAll(w, [0, 1, 2, 3]);
  w.clock.ms += 61_000; await w.co.tick();
  await signAll(w, t1, [0, 1, 2, 3]);
  await w.co.tick();
  assert.equal(w.co._history().length, 0);
  for (const t of t1) w.co.leave(t);
  for (const i of [0, 1, 2, 3]) { // each swapped alone, in a block of its own
    w.state.spent.add(lc(nuOf(w, i))); w.state.spentAt.set(lc(nuOf(w, i)), 300 + i);
    w.state.blocks.set(300 + i, { tx: '0x' + (300 + i).toString(16).padStart(64, '0'), leaves: ['0x' + (i + 1).toString(16).repeat(64)] });
  }
  const t2 = await joinAll(w, [4, 5, 6, 7]);
  w.clock.ms += 61_000; await w.co.tick();
  await signAll(w, t2, [4, 5, 6, 7]);
  await w.co.tick();
  assert.equal(w.co._history().length, 0, 'no settle recorded');
  assert.equal(w.co.publicView().last, null);
  assert.equal(w.co.orderView(t1[0]).phase, 'out');
});

test('IMD2 7: a failed read while finding the settle transaction re-prices; the batch is later credited to the pass that landed', async () => {
  const w = world({ values: V4 });
  const tokens = await toSign(w);
  await signAll(w, tokens, [0, 1, 2, 3]);
  let job1 = null;
  w.state.relay = async (job) => { job1 ??= job; return { status: 'failed', error: 'timed out' }; };
  await w.co.tick(); // pass 1 sent, failed; pass 2 priced
  await signAll(w, tokens, [0, 1, 2]);
  w.clock.ms += 31_000; await w.co.tick(); // note 3 struck and dropped; pass 3
  assert.equal(w.co._strikeCount('owner:' + lc(w.notes[3].owner)), 1);
  await signAll(w, tokens, [0, 1, 2]);
  let tx1 = null, failOnce = true;
  const spentAt = w.state.spentAt.get.bind(w.state.spentAt);
  w.state.relay = async () => { tx1 = land(w, job1, undefined, '0x' + 'f1'.repeat(32)); return { status: 'failed', error: 'timed out' }; };
  const rec = w.co; void rec;
  // the records stub's spentAt fails once
  const origGet = w.state.spentAt.get;
  w.state.spentAt.get = function (k) { if (tx1 && failOnce) { failOnce = false; throw new Error('HTTP 429'); } return origGet.call(this, k); };
  await w.co.tick();
  for (let k = 0; k < 6 && !w.co.orderView(tokens[0]).result; k++) { w.clock.ms += 16_000; await w.co.tick(); }
  const h = w.co._history()[0];
  assert.deepEqual([h.result.txHash, h.result.count, h.result.pass], [tx1, 4, 1]);
  assert.equal(w.co.orderView(tokens[3]).phase, 'done', 'the dropped buyer\'s order settled, and it is told so');
  assert.equal(w.co._strikes.size, 0, 'and its strike is taken back');
  void spentAt;
});

test('IMD2 8: a send past its deadline stops being pending: the size cut applies again', async () => {
  const w = world({ values: tenth(4), co: { maxPasses: 1, minOrders: 2 } });
  w.state.relay = async () => ({ status: 'failed', error: 'refused' });
  const tokens = await toSign(w);
  await signAll(w, tokens, [0, 1, 2, 3]);
  await w.co.tick(); // refused: back to join, the send unresolved
  w.clock.chainSecs += 7200; // its deadline is long past
  w.state.reserves = { reserveA: 165_000_000n, reserveB: 330_000_000_000_000n };
  w.clock.ms += 61_000; await w.co.tick(); await w.co.tick();
  assert.ok(w.co._state().attempts.every((a) => a.done), 'closed');
  const snap = w.co._state().snapshot;
  if (snap) assert.ok(w.trade.batchImpactBps('buy', snap.total, snap.reserveA, snap.reserveB) <= 1200);
  assert.equal(w.co._strikes.size, 0);
});

test('IMD2 9: leaves posted while the round is priced are plain leaves: no pass voided, no free declines', async () => {
  const w = world({ values: Array(7).fill(1_000_000n) });
  await w.co.tick();
  const rid = w.co.publicView().roundId; const tokens = [];
  for (const i of [0, 1, 2]) tokens.push((await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: '6.6.6.6' })).token);
  for (const i of [3, 4, 5, 6]) tokens.push((await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: `10.0.0.${i}` })).token);
  let once = true;
  w.state.hooks.witness = async () => { if (once) { once = false; for (const t of tokens.slice(0, 3)) assert.deepEqual(w.co.leave(t), { left: true, queued: true }); } };
  w.clock.ms += 61_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign');
  assert.equal(w.co.publicView().pass, 1);
  assert.equal(w.co._state().snapshot.count, 4, 'the pass is built without the leavers');
  assert.equal(w.co._state().needsReprice, false, 'and is not void');
  assert.equal(w.co.orderView(tokens[0]).why, 'left');
  await signAll(w, tokens.slice(3), [3, 4, 5, 6]);
  await w.co.tick();
  assert.equal(w.state.sent.length, 1);
});

test('IMD2 10: a batch that lands after the relay\'s error is found while the round waits under minOrders', async () => {
  const w = world({ values: [...V4, 900_000n], co: { minOrders: 4 } });
  const tokens = await toSign(w);
  await signAll(w, tokens, [0, 1, 2, 3]);
  let job1 = null;
  w.state.relay = async (job) => { job1 ??= job; return { status: 'failed', error: 'timed out' }; };
  await w.co.tick(); // pass 2 priced
  const tx1 = land(w, job1, undefined, '0x' + 'a1'.repeat(32));
  await signAll(w, tokens, [0, 1, 2]);
  w.clock.ms += 31_000; await w.co.tick(); // note 3 dropped with a strike: 3 < minOrders, back to join
  for (let k = 0; k < 4; k++) { w.clock.ms += 16_000; await w.co.tick(); }
  assert.equal(w.co._history()[0]?.result.txHash, tx1);
  for (const t of tokens) assert.equal(w.co.orderView(t).phase, 'done');
  assert.equal(w.co._strikes.size, 0);
});

test('IMD2 11: the relay\'s "settled" alone does not settle a round: its notes must be spent, its outputs on chain', async () => {
  const w = world({ values: V4 });
  const tokens = await toSign(w);
  await signAll(w, tokens, [0, 1, 2, 3]);
  w.state.relay = async () => ({ status: 'settled', txHash: '0x' + 'ab'.repeat(32) }); // lands nothing
  await w.co.tick();
  assert.equal(w.co.publicView().last, null);
  assert.notEqual(w.co.orderView(tokens[0]).phase, 'done');
  assert.match(w.co._state().lastError, /not spent on chain/);
  // then it really lands (a later pass): recorded with the chain's transaction
  await signAll(w, tokens, [0, 1, 2, 3]);
  w.state.relay = async (job) => ({ status: 'settled', txHash: land(w, job, undefined, '0x' + 'cd'.repeat(32)) });
  await w.co.tick();
  assert.equal(w.co.orderView(tokens[0]).result.txHash, '0x' + 'cd'.repeat(32));
});

test('IMD2 12: the server refuses to start with MIN_ORDERS under 3 or MAX_IMPACT_BPS at the page\'s 1500', async () => {
  const { spawnSync } = await import('node:child_process');
  const { fileURLToPath } = await import('node:url');
  const run = (extra) => spawnSync(process.execPath, [fileURLToPath(new URL('./coordinator-server.mjs', import.meta.url))], { env: { ...process.env, RPC: 'http://127.0.0.1:1', RELAY: 'http://127.0.0.1:1', PORT: '0', ...extra }, encoding: 'utf8', timeout: 10_000 });
  for (const [env, msg] of [[{ MIN_ORDERS: '3' }, /MIN_ORDERS must be 4/], [{ MIN_ORDERS: '2' }, /MIN_ORDERS must be 4/], [{ MIN_ORDERS: '1' }, /MIN_ORDERS/], [{ MAX_IMPACT_BPS: '1500' }, /MAX_IMPACT_BPS/]]) {
    const r = run(env);
    assert.equal(r.status, 1); assert.match(r.stderr, msg);
  }
});

// ---- regression check of 5ebef8e (2026-12-14): a fresh read of the diff against the earlier guarantees ----

test('regression: round N\'s own batch moves the price; cut pages are told to rejoin, and pages that join N+1 after it sign (no declines, no strikes)', async () => {
  const w = world({ values: tenth(8), co: { minOrders: 3 } });
  // the relay lands the batch AND the pool moves the way a real buy batch moves it
  w.state.relay = async (job) => {
    const tx = w.state.landJob(job);
    const snap = w.co._state().snapshot;
    const pr = w.trade.batchPrice('buy', snap.total, snap.reserveA, snap.reserveB);
    w.state.reserves = { reserveA: snap.reserveA + snap.total, reserveB: snap.reserveB - snap.total * pr.priceNum / pr.priceDen };
    return { status: 'settled', txHash: tx };
  };
  await w.co.tick();
  const others = await joinAll(w, [0, 1, 2, 3]);
  const cut = [4, 5].map((i) => pageOf(w, i));
  for (let k = 0; k < 400 && w.co.publicView().count < 6; k++) await sleep(5);
  w.clock.ms += 61_000; await w.co.tick();
  await signAll(w, others, [0, 1, 2, 3]);
  await w.co.tick(); // N lands (about 10% impact), the pool moves, N+1 opens
  const rc = await Promise.all(cut);
  assert.deepEqual(rc.map((r) => r.status), ['out', 'out']);
  for (const r of rc) assert.match(r.why, /join the next round/);
  // the two cut buyers join again (fresh pages, the price read now), with a third: N+1 prices after N's move and settles
  const next = [4, 5, 6].map((i) => pageOf(w, i));
  const res = await drive(w, next, { stepMs: 31_000 });
  assert.deepEqual(res.map((r) => r.status), ['settled', 'settled', 'settled'], JSON.stringify(res.map((r) => r.why)));
  assert.equal(w.co._strikes.size, 0);
});

test('regression: a market move since joining: tickets wait if they would still sign alone, leave (no strike) if not; a small one settles', async () => {
  const w = world({ values: tenth(4), co: SERVER });
  await w.co.tick();
  const pages = [0, 1, 2, 3].map((i) => pageOf(w, i)); // all four from one network ('page'): a second decline would be a strike
  for (let k = 0; k < 400 && w.co.publicView().count < 4; k++) await sleep(5);
  // a 0.2 ETH buy: WIT ~12% dearer. Each page would still sign alone, but no round of 3 clears inside their limits:
  // nobody is out or struck, the tickets wait in the round
  w.state.reserves = { reserveA: 350_000_000n, reserveB: 622_285_714_285_715n };
  w.clock.ms += 121_000; await w.co.tick();
  assert.deepEqual([w.co.publicView().phase, w.co.publicView().count, w.state.sent.length], ['join', 4, 0]);
  assert.equal(w.co._strikes.size, 0);
  // a 0.4 ETH buy: WIT ~26% dearer, past every page's limit even alone: out with no strike
  w.state.reserves = { reserveA: 370_000_000n, reserveB: 588648648648649n };
  w.clock.ms += 121_000; await w.co.tick();
  const res = await Promise.all(pages);
  assert.deepEqual(res.map((r) => r.status), ['out', 'out', 'out', 'out']);
  for (const r of res) assert.match(r.why, /price moved/);
  assert.equal(w.co._strikes.size, 0, 'no page declined');
  // 2% move: the round goes ahead
  const w2 = world({ values: tenth(4), co: SERVER });
  await w2.co.tick();
  const pages2 = [0, 1, 2, 3].map((i) => pageOf(w2, i));
  for (let k = 0; k < 400 && w2.co.publicView().count < 4; k++) await sleep(5);
  w2.state.reserves = { reserveA: 333_300_000n, reserveB: 653_465_346_534_654n };
  const res2 = await drive(w2, pages2, { stepMs: 31_000 });
  assert.deepEqual(res2.map((r) => r.status), ['settled', 'settled', 'settled', 'settled'], JSON.stringify(res2.map((r) => r.why)));
  assert.equal(w2.co._strikes.size, 0);
});

test('regression: a page reloaded after a later pass was priced learns the pass it signed before and waits it out', async () => {
  const w = world({ values: [...V4, 900_000n] });
  await w.co.tick();
  const tokens = await joinAll(w, [0, 1, 2, 3, 4]);
  w.clock.ms += 61_000; await w.co.tick();
  await signAll(w, tokens, [0, 1, 2, 3]); // note 4 never signs
  w.clock.ms += 31_000; await w.co.tick(); // note 4 dropped: pass 2, which note 0 has not signed
  assert.equal(w.co.publicView().pass, 2);
  const base = fetchFor(w.co); let forget = false;
  const fetchImpl = async (url, init) => (forget && /\/order/.test(url) ? { status: 200, ok: true, json: async () => ({ phase: 'unknown' }) } : base(url, init));
  const steps = [];
  const T = pageTrade(w); T.signOrder = async () => { throw new Error('order: test page signs nothing'); };
  const p = pageOf(w, 0, { fetchImpl, trade: T, onState: (st) => steps.push(st.step + (st.pass ? ':' + st.pass : '')) });
  for (let k = 0; k < 400 && !steps.includes('already signed:1'); k++) await sleep(5);
  assert.ok(steps.includes('already signed:1'), steps.join(' | '));
  const r = Promise.race([p.then(() => 'returned'), sleep(60).then(() => 'waiting')]);
  assert.equal(await r, 'waiting', 'pass 1 can still land: the page does not call the note untouched');
  w.clock.chainSecs += 3600;
  assert.equal((await p).status, 'out');
});

test('regression: a node that has the notes spent but not yet their spending block strikes nobody; the landing is recorded once it catches up', async () => {
  const w = world({ values: V4 });
  const tokens = await toSign(w);
  await signAll(w, tokens, [0, 1, 2, 3]);
  let job1 = null;
  w.state.relay = async (job) => { job1 = job; return { status: 'failed', error: 'timed out' }; };
  await w.co.tick(); // pass 2
  land(w, job1, 400, '0x' + 'b1'.repeat(32));
  const lag = new Map(w.state.spentAt); for (const nu of job1.nullifiers) w.state.spentAt.delete(lc(nu)); // the node lags on the block search
  await signAll(w, tokens, [0, 1, 2, 3]);
  w.state.relay = async () => assert.fail('must not send: the notes are spent');
  await w.co.tick();
  assert.equal(w.co._strikes.size, 0, 'no strike on a lagging read');
  assert.equal(w.co._history().length, 0);
  w.state.spentAt = lag; // caught up
  for (let k = 0; k < 4 && !w.co.orderView(tokens[0]).result; k++) { w.clock.ms += 16_000; await w.co.tick(); }
  assert.equal(w.co.orderView(tokens[0]).result?.txHash, '0x' + 'b1'.repeat(32));
  assert.equal(w.co._strikes.size, 0);
});

// ---- IMD 9f014bd (job 94ed1e04): one anchor for the page and the coordinator, a join-order fit with standby ----

// would a default page (15%) sign this pass for ticket t? (its note's worth at its signed join pool and at the round)
const pageWould = (w, t, snap) => {
  const net = t.amountIn - snap.fee, T = w.trade;
  const got = T.batchOut('buy', net, snap.priceNum, snap.priceDen);
  const floor = (r) => T.marginalOut('buy', net, r.reserveA, r.reserveB) * 8500n / 10000n;
  return got >= floor(snap) && got >= floor(t.joinPool);
};
const passOf = (w) => { const st = w.co._state(); return st?.passLeaves ? [...st.tickets.values()].filter((t) => st.passLeaves.has(lc(t.leaf))) : []; };
const rBAt = (rA) => (330_000_000n * 660_000_000_000_000n) / rA + 1n; // the launch pool after a buy that brings tETH to rA

test('IMD3 1: a relay error, then a market move: the unresolved send can not land on the moved pool, so its orders are fitted like any other (no page declines, nobody struck)', async () => {
  const w = world({ values: tenth(4), co: SERVER });
  await w.co.tick();
  const ctl = new AbortController(), steps = [];
  const pages = [0, 1, 2, 3].map((i) => pageOf(w, i, { signal: ctl.signal, onState: (st) => steps.push(st.step) })); // one network
  for (let k = 0; k < 400 && w.co.publicView().count < 4; k++) await sleep(5);
  w.clock.ms += 121_000; await w.co.tick();
  for (let k = 0; k < 400 && w.co._state().signed.size < 4; k++) await sleep(5);
  assert.equal(w.co._state().signed.size, 4);
  w.state.relay = async () => { w.state.reserves = { reserveA: 345_000_000n, reserveB: rBAt(345_000_000n) }; return { status: 'failed', error: 'timed out' }; };
  await w.co.tick(); // the send fails, the pool has moved: re-priced
  for (let k = 0; k < 6; k++) { await sleep(30); w.clock.ms += 31_000; await w.co.tick(); }
  assert.ok(w.co._state().attempts[0].stale, 'the send priced on the old pool is stale');
  for (let k = 0; k < 3; k++) { const s = w.co._state().snapshot; if (s) for (const t of passOf(w)) assert.ok(pageWould(w, t, s), 'every order in a pass is one its page signs'); }
  assert.equal(w.co._strikes.size, 0, 'nobody struck');
  assert.ok(!w.logs.some((l) => /declined/.test(l)), w.logs.filter((l) => /declined/.test(l)).join(' | '));
  ctl.abort(); await Promise.allSettled(pages);
});

test('IMD3 1: a stale send that did land (the node lagging on its notes) is still credited once the node catches up', async () => {
  const w = world({ values: tenth(4), co: { minOrders: 3 } });
  const tokens = await toSign(w);
  await signAll(w, tokens, [0, 1, 2, 3]);
  let job1 = null, lag = null;
  w.state.relay = async (job) => {
    job1 = job; w.state.landJob(job, '0x' + 'c1'.repeat(32)); // it landed, and moved the pool
    w.state.reserves = { reserveA: 370_000_000n, reserveB: rBAt(370_000_000n) };
    lag = new Set(w.state.spent); for (const nu of job.nullifiers) w.state.spent.delete(lc(nu)); // the node has not seen it yet
    return { status: 'failed', error: 'timed out' };
  };
  await w.co.tick();
  assert.ok(w.co._state().attempts[0].stale);
  assert.equal(w.co._history().length, 0);
  w.state.spent = lag; // caught up
  for (let k = 0; k < 4 && !w.co._history().length; k++) { w.clock.ms += 16_000; await w.co.tick(); }
  assert.equal(w.co._history()[0]?.result.txHash, '0x' + 'c1'.repeat(32));
  assert.equal(w.co._strikes.size, 0); void job1;
});

test('IMD3 2: the ticket signs the pool the page read before joining; the coordinator holds it to that read, so a trade between the two reads makes no page decline', async () => {
  const R0 = { init: true, reserveA: 330_000_000n, reserveB: 660_000_000_000_000n };
  const w = world({ values: Array(4).fill(8_000_000n), co: SERVER });
  w.state.reserves = { reserveA: 345_000_000n, reserveB: rBAt(345_000_000n) }; // a market buy landed after the pages read
  await w.co.tick();
  const ctl = new AbortController(), outs = [];
  const pages = [0, 1, 2, 3].map((i) => { const T = pageTrade(w); T.readPool = async () => R0; return pageOf(w, i, { trade: T, signal: ctl.signal }).then((r) => { outs.push(r); return r; }); });
  for (let k = 0; k < 400 && w.co.publicView().count < 4; k++) await sleep(5);
  for (const t of w.co._state().tickets.values()) assert.deepEqual(t.joinPool, { reserveA: R0.reserveA, reserveB: R0.reserveB }, 'the page\'s own read');
  for (let k = 0; k < 4; k++) { w.clock.ms += 121_000; await w.co.tick(); await sleep(30); }
  assert.equal(w.co._strikes.size, 0);
  assert.ok(!outs.some((r) => /15% worse/.test(r.why || '')), 'no page refused a pass');
  ctl.abort(); await Promise.allSettled(pages);
  // a reloaded page's new ticket brings its new read; a ticket whose read was changed after signing does not check
  const w2 = world({ values: V4 });
  await w2.co.tick();
  const rid = w2.co.publicView().roundId;
  await w2.co.join(w2.T.orderTicket({ note: w2.notes[0], roundId: rid, pool: R0 }));
  const R1 = { reserveA: 331_000_000n, reserveB: 657_000_000_000_000n };
  const again = await w2.co.join(w2.T.orderTicket({ note: w2.notes[0], roundId: rid, pool: R1 }), { probe: true });
  assert.equal(again.existing, true);
  assert.deepEqual(w2.co._state().tickets.get(lc(w2.notes[0].leaf)).joinPool, R1);
  const tk = w2.T.orderTicket({ note: w2.notes[1], roundId: rid, pool: R0 });
  await assert.rejects(w2.co.join({ ...tk, pool: { reserveA: '1', reserveB: '1' } }), /did not check/);
  await assert.rejects(w2.co.join({ ...tk, pool: { reserveA: '0', reserveB: '5' } }), /two positive reserves/);
  assert.deepEqual(await w2.co.join(w2.T.orderTicket({ note: w2.notes[2], roundId: rid, pool: R0 }), { probe: true }), { roundId: rid, token: null }, 'a probe joins nothing');
  assert.equal(w2.co.publicView().count, 1);
});

test('IMD3 3: leaves queued while pricing are applied before the fit and bar the note from the round: holding places shuts nobody out', async () => {
  const w = world({ values: tenth(8), co: { minOrders: 4, maxOrders: 8 } });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  const atk = [];
  for (const i of [0, 1, 2, 3]) atk.push((await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: `6.6.6.${i}` })).token);
  await joinAll(w, [4, 5, 6, 7]);
  let once = true;
  w.state.hooks.witness = async () => { if (once) { once = false; for (const t of atk) assert.deepEqual(w.co.leave(t), { left: true, queued: true }); } };
  w.clock.ms += 61_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign');
  const pass = passOf(w).map((t) => lc(t.leaf));
  assert.deepEqual(pass.sort(), [4, 5, 6, 7].map((i) => lc(w.notes[i].leaf)).sort(), 'the honest four are priced');
  await assert.rejects(w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: rid }), { source: '6.6.6.0' }), /declined|not taking orders/);
  for (const i of [0, 1, 2, 3]) assert.ok(w.co._state().declined.has(lc(w.notes[i].leaf)), 'the leavers are barred from this round');
  assert.equal(w.co._strikes.size, 0);
});

test('IMD3 4: a market move trims the round in join order instead of emptying it: the largest prefix every page signs is priced, the rest wait', async () => {
  const w = world({ values: Array(12).fill(3_500_000n), co: { minOrders: 4, maxOrders: 32 } });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  for (let i = 0; i < 12; i++) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: `10.1.0.${i}` });
  w.state.reserves = { reserveA: 340_000_000n, reserveB: rBAt(340_000_000n) }; // a 0.1 ETH buy since: WIT ~6% dearer
  w.clock.ms += 61_000; await w.co.tick();
  const snap = w.co._state().snapshot;
  assert.ok(snap, 'priced');
  assert.ok(snap.count >= 8 && snap.count < 12, `a trimmed round (${snap.count})`);
  for (const t of passOf(w)) assert.ok(pageWould(w, t, snap));
  const pass = new Set(passOf(w).map((t) => lc(t.leaf)));
  assert.deepEqual(w.notes.map((n) => pass.has(lc(n.leaf))), w.notes.map((_, i) => i < snap.count), 'in join order');
  const standby = [...w.co._state().tickets.values()].filter((t) => !pass.has(lc(t.leaf)));
  for (const t of standby) assert.equal(w.co.orderView(t.token).standby, true);
  assert.equal(w.co._strikes.size, 0);
});

test('IMD3 5: maxImpactBps must leave room under the page\'s limit: refused by makeCoordinator and by the server', async () => {
  assert.throws(() => world({ values: V4, co: { maxImpactBps: 1450 } }), /maxImpactBps must be 1 to 1400/);
  assert.doesNotThrow(() => world({ values: V4, co: { maxImpactBps: 1400 } }));
  const { spawnSync } = await import('node:child_process');
  const { fileURLToPath } = await import('node:url');
  const r = spawnSync(process.execPath, [fileURLToPath(new URL('./coordinator-server.mjs', import.meta.url))], { env: { ...process.env, RPC: 'http://127.0.0.1:1', RELAY: 'http://127.0.0.1:1', PORT: '0', MAX_IMPACT_BPS: '1450' }, encoding: 'utf8', timeout: 10_000 });
  assert.equal(r.status, 1); assert.match(r.stderr, /MAX_IMPACT_BPS must be 1 to 1400/);
});

test('IMD3 6: a page reloaded while the round is back in join with its signed send open asks first, gets its token, and waits that order out (fee checks never turn it away first)', async () => {
  const w = world({ values: V4, co: { maxPasses: 1 } });
  const tokens = await toSign(w);
  await signAll(w, tokens, [0, 1, 2, 3]);
  w.state.relay = async () => ({ status: 'failed', error: 'proving timed out' });
  w.state.fee = 20_000n;
  await w.co.tick();
  assert.equal(w.co.publicView().phase, 'join');
  assert.equal(w.co.publicView().fee, 20_000n);
  const T = pageTrade(w); T.quoteRelayFees = async () => ({ orderFee: 13_000n }); // cap 19,500: under the round's fee
  const steps = [];
  const p = pageOf(w, 0, { trade: T, maxWaitMs: 300, onState: (st) => steps.push(st.step) });
  for (let k = 0; k < 400 && !steps.includes('already signed'); k++) await sleep(5);
  assert.ok(steps.includes('rejoined') && steps.includes('already signed'), steps.join(' | '));
  await sleep(400); // (past the page's own wait: only the signed deadline holds it now)
  assert.equal(await Promise.race([p.then(() => 'returned'), sleep(60).then(() => 'waiting')]), 'waiting', 'pass 1 can still land');
  w.clock.chainSecs += 3600;
  const r = await p;
  assert.ok(['timeout', 'out'].includes(r.status) && !r.txHash, JSON.stringify(r));
});

test('IMD3 7: Leave while the join is still out asks for the note\'s token and leaves it: nobody is struck', async () => {
  const w = world({ values: V4 });
  await w.co.tick();
  const ctl = new AbortController(), base = fetchFor(w.co);
  let cut = false;
  const fetchImpl = async (url, init) => {
    const r = await base(url, init);
    if (/\/join$/.test(url) && !cut && !/"probe":true/.test(init.body)) { cut = true; ctl.abort(); throw Object.assign(new Error('aborted'), { name: 'AbortError' }); } // joined; the answer never arrives
    return r;
  };
  const res = await pageOf(w, 0, { fetchImpl, signal: ctl.signal });
  assert.equal(res.status, 'out'); assert.match(res.why, /left the round/);
  assert.equal(w.co.publicView().count, 0, 'the ticket the coordinator took was left');
  const tokens = await joinAll(w, [1, 2, 3]);
  w.clock.ms += 61_000; await w.co.tick();
  await signAll(w, tokens, [1, 2, 3]);
  await w.co.tick();
  assert.equal(w.co._strikes.size, 0);
});

test('IMD3 8: a failed pool read does not use up a reloaded page\'s probe: it asks again, gets its token and signs (no strike)', async () => {
  const w = world({ values: V4 });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  await w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: rid }), { source: 'page' }); // its first page died
  const tokens = await joinAll(w, [1, 2, 3]);
  w.clock.ms += 61_000; await w.co.tick();
  await signAll(w, tokens, [1, 2, 3]);
  const T = pageTrade(w); let fail = true;
  T.readPool = async () => { if (fail) { fail = false; throw new Error('rpc: 503'); } return w.trade.readPool(); };
  const p = pageOf(w, 0, { trade: T });
  for (let k = 0; k < 400 && !w.co._state()?.signed?.has(lc(w.notes[0].leaf)); k++) await sleep(5);
  assert.ok(w.co._state().signed.has(lc(w.notes[0].leaf)), 'signed after the second ask');
  await w.co.tick();
  assert.equal((await p).status, 'settled');
  assert.equal(w.co._strikes.size, 0);
});

test('IMD3 9: tickets past the cap wait as standby; when the ones that filled it decline, they are priced in the next pass', async () => {
  const w = world({ values: tenth(8), co: { minOrders: 4, maxOrders: 8 } });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  const atk = [];
  for (const i of [0, 1, 2, 3]) atk.push((await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: `6.6.6.${i}` })).token);
  const honest = await joinAll(w, [4, 5, 6, 7]);
  w.clock.ms += 61_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign');
  for (const t of honest) assert.equal(w.co.orderView(t).standby, true);
  for (const t of atk) w.co.leave(t); // each from its own network: free declines
  await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign');
  assert.deepEqual(passOf(w).map((t) => lc(t.leaf)).sort(), [4, 5, 6, 7].map((i) => lc(w.notes[i].leaf)).sort());
  await signAll(w, honest, [4, 5, 6, 7]);
  await w.co.tick();
  assert.equal(w.co._history()[0].result.count, 4);
  assert.equal(w.co._strikes.size, 0);
});

// ---- IMD 2804cd4 (job 304035ca): no ticket's minimum holds a round back; Leave reaches a join still being checked ----

const tightRead = (w, net, total) => { // the largest reserveB at which a page holding `net` still signs a round of `total`
  const r = w.state.reserves, T = w.trade;
  const cp = T.batchPrice('buy', total, r.reserveA, r.reserveB), got = T.batchOut('buy', net, cp.priceNum, cp.priceDen) * 10000n;
  let lo = r.reserveB, hi = r.reserveB * 2n;
  while (lo < hi) { const m = (lo + hi + 1n) / 2n; if (got >= T.marginalOut('buy', net, r.reserveA, m) * 8550n) lo = m; else hi = m - 1n; }
  return { reserveA: r.reserveA, reserveB: lo };
};
const leavesOf = (w, ids) => ids.map((i) => lc(w.notes[i].leaf)).sort();
// a ticket's held read set as if the market had moved since it joined (a read the coordinator would no longer take at
// join; fit() must cope with it all the same)
const holdRead = (w, i, pool) => { w.co._state().tickets.get(lc(w.notes[i].leaf)).joinPool = pool; };

test('IMD4 1 / IMD5: a signed pool read tighter than the pool now is turned away at join (try again), and a reloaded page cannot tighten its held read past it either', async () => {
  const w = world({ values: Array(5).fill(10_000_000n), co: SERVER });
  await w.co.tick();
  const rid = w.co.publicView().roundId, net = w.notes[0].value - FEE;
  const tp = tightRead(w, net, net);
  await assert.rejects(w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: rid, pool: tp }), { source: '6.6.6.6' }), /moved since your page read it; try again in a moment/);
  assert.equal(w.co.publicView().count, 0);
  // a read a little off (a block behind) is taken
  const near = { reserveA: w.state.reserves.reserveA, reserveB: w.state.reserves.reserveB * 1005n / 1000n };
  const tk = await w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: rid, pool: near }), { source: '6.6.6.6' });
  assert.ok(tk.token);
  // re-sending the ticket with a tight read: refused, the held read stays; a looser one is taken
  await assert.rejects(w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: rid, pool: tp }), { probe: true }), /moved since your page read it/);
  assert.deepEqual(w.co._state().tickets.get(lc(w.notes[0].leaf)).joinPool, near);
  const loose = { reserveA: w.state.reserves.reserveA, reserveB: w.state.reserves.reserveB * 9n / 10n };
  assert.equal((await w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: rid, pool: loose }), { probe: true })).token, tk.token);
  assert.deepEqual(w.co._state().tickets.get(lc(w.notes[0].leaf)).joinPool, loose);
});

test('IMD4 1: honest, no attacker: a page that joined before a market move waits, and the ones that joined after price (any move)', async () => {
  for (const X of [336_000_000n, 340_000_000n, 346_000_000n, 350_000_000n, 352_000_000n, 353_000_000n]) {
    const w = world({ values: Array(5).fill(10_000_000n), co: SERVER });
    await w.co.tick();
    const rid = w.co.publicView().roundId;
    await w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: rid, pool: { ...w.state.reserves } }), { source: '10.0.0.0' });
    w.state.reserves = { reserveA: X, reserveB: rBAt(X) };
    for (let i = 1; i <= 4; i++) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid, pool: { ...w.state.reserves } }), { source: `10.0.0.${i}` });
    w.clock.ms += 121_000; await w.co.tick();
    assert.equal(w.co.publicView().phase, 'sign', `move to ${X}: priced on the first window`);
    const snap = w.co._state().snapshot;
    assert.ok(snap.count >= 4, `${X}: ${snap.count}`);
    for (const t of passOf(w)) assert.ok(pageWould(w, t, snap), `${X}: every page in the pass signs`);
    assert.equal(w.co._strikes.size, 0);
  }
});

test('IMD4 2: Leave while a slow join is still being checked: the withdraw marks the note, the join is refused when it finishes, nobody struck', async () => {
  const w = world({ values: V4, co: { minOrders: 3 } });
  await w.co.tick();
  const ctl = new AbortController(), base = fetchFor(w.co);
  let slow = true, joined = null;
  w.state.hooks.spent = async () => { if (slow) { slow = false; await sleep(1500); } }; // the join's spent read hangs
  const fetchImpl = async (url, init) => {
    if (/\/join$/.test(url) && !/"probe":true/.test(init.body)) {
      joined = base(url, init).catch((e) => e); // reaches the coordinator; the page never hears back
      await sleep(10); ctl.abort(); throw Object.assign(new Error('aborted'), { name: 'AbortError' });
    }
    return base(url, init);
  };
  const res = await pageOf(w, 0, { fetchImpl, signal: ctl.signal, pollMs: 2 });
  assert.equal(res.status, 'out'); assert.match(res.why, /left the round/);
  const late = await joined;
  assert.match(String((await late.json()).error || ''), /left this round/, 'the late join is refused');
  assert.equal(w.co.publicView().count, 0);
  const tokens = await joinAll(w, [1, 2, 3]);
  w.clock.ms += 61_000; await w.co.tick();
  await signAll(w, tokens, [1, 2, 3]);
  await w.co.tick();
  assert.equal(w.co._history()[0].result.count, 3);
  assert.equal(w.co._strikes.size, 0);
  // the mark is per round: the next round takes the note
  const r2 = w.co.publicView().roundId;
  assert.ok((await w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: r2 }), { source: 'page' })).token);
});

test('IMD4 2: the withdraw is asked until answered: busy answers and a rate limit do not end it early', async () => {
  const w = world({ values: V4, co: { minOrders: 3 } });
  await w.co.tick();
  const ctl = new AbortController(), base = fetchFor(w.co);
  let refusals = 3, joined = null;
  const fetchImpl = async (url, init) => {
    if (/\/join$/.test(url) && /"withdraw":true/.test(init.body) && refusals-- > 0) return new Response(JSON.stringify({ error: 'too many joins; slow down' }), { status: 429 });
    if (/\/join$/.test(url) && !/"probe":true/.test(init.body)) { joined = base(url, init).catch((e) => e); await sleep(1); ctl.abort(); throw Object.assign(new Error('aborted'), { name: 'AbortError' }); }
    return base(url, init);
  };
  const res = await pageOf(w, 0, { fetchImpl, signal: ctl.signal, pollMs: 2 });
  assert.equal(res.status, 'out');
  await joined;
  assert.equal(refusals, -1, 'asked past the three refusals');
  assert.equal(w.co.publicView().count, 0, 'the join that went in was left by its token');
  assert.equal(w.co._strikes.size, 0);
});

// ---- IMD 8093c10 (job 4c894d92): an exact fit, bounded reads, the withdraw and Leave paths, the fee while waiting ----

test('IMD5 1a: two tight tickets joined first do not hold the round: they wait, the rest price', async () => {
  const w = world({ values: Array(8).fill(1_000_000n), co: SERVER });
  await w.co.tick();
  const rid = w.co.publicView().roundId, net = w.notes[0].value - FEE, tp = tightRead(w, net, net);
  for (let i = 0; i < 8; i++) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: i < 2 ? '6.6.6.6' : `10.0.0.${i}` });
  holdRead(w, 0, tp); holdRead(w, 1, tp);
  w.clock.ms += 121_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign');
  assert.deepEqual(passOf(w).map((t) => lc(t.leaf)).sort(), leavesOf(w, [2, 3, 4, 5, 6, 7]));
  assert.equal(w.co._strikes.size, 0);
});

test('IMD5 1b: tight tickets behind an honest one do not hold the round either', async () => {
  const w = world({ values: [1_000_000n, 5_000_000n, 5_000_000n, ...Array(6).fill(1_000_000n)], co: SERVER });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  for (let i = 0; i < 9; i++) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: `10.0.0.${i}` });
  const big = w.notes[1].value - FEE, tp = tightRead(w, big, big + 987_000n + 493_500n);
  holdRead(w, 1, tp); holdRead(w, 2, tp);
  w.clock.ms += 121_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign');
  const snap = w.co._state().snapshot;
  assert.ok(snap.count >= 7, `${snap.count}`);
  for (const t of passOf(w)) assert.ok(pageWould(w, t, snap));
});

test('IMD5 1c: honest: two (or three) pages that joined before a market move wait; the pages that joined after it price on the first window', async () => {
  for (const [X, old] of [[348_000_000n, 2], [350_000_000n, 2], [352_000_000n, 2], [346_000_000n, 3]]) {
    const w = world({ values: tenth(8), co: SERVER });
    await w.co.tick();
    const rid = w.co.publicView().roundId;
    for (let i = 0; i < old; i++) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid, pool: { ...w.state.reserves } }), { source: `10.0.0.${i}` });
    w.state.reserves = { reserveA: X, reserveB: rBAt(X) };
    for (let i = old; i < 8; i++) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid, pool: { ...w.state.reserves } }), { source: `10.0.0.${i}` });
    w.clock.ms += 121_000; await w.co.tick();
    assert.equal(w.co.publicView().phase, 'sign', `${X}/${old}`);
    const snap = w.co._state().snapshot;
    assert.ok(snap.count >= 4);
    for (const t of passOf(w)) assert.ok(pageWould(w, t, snap), `${X}/${old}`);
  }
});

test('IMD5 1d: four tickets tight to a round of exactly themselves (and one tight to alone) do not take the round from seven others', async () => {
  const w = world({ values: Array(12).fill(1_000_000n), co: SERVER });
  await w.co.tick();
  const rid = w.co.publicView().roundId, net = w.notes[0].value - FEE;
  for (let i = 0; i < 12; i++) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: i < 4 ? '6.6.6.6' : i === 4 ? '6.6.6.7' : `10.0.0.${i}` });
  for (const i of [0, 1, 2, 3]) holdRead(w, i, tightRead(w, net, 4n * net));
  holdRead(w, 4, tightRead(w, net, net));
  w.clock.ms += 121_000; await w.co.tick();
  const pass = passOf(w).map((t) => lc(t.leaf));
  assert.ok(pass.length >= 7, `${pass.length}`);
  for (const i of [5, 6, 7, 8, 9, 10, 11]) assert.ok(pass.includes(lc(w.notes[i].leaf)), `honest ${i} priced`);
  assert.ok(!pass.includes(lc(w.notes[4].leaf)), 'the one tight to alone is gone or waits');
});

test('IMD5 1: a ticket no round of minOrders could ever take leaves (no strike), so it can not hold a place', async () => {
  const w = world({ values: Array(5).fill(1_000_000n), co: SERVER });
  await w.co.tick();
  const rid = w.co.publicView().roundId, net = w.notes[0].value - FEE;
  for (let i = 0; i < 5; i++) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: `10.0.0.${i}` });
  holdRead(w, 0, tightRead(w, net, net)); // signs alone, nothing bigger
  const tok0 = w.co._state().tickets.get(lc(w.notes[0].leaf)).token;
  w.clock.ms += 121_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign');
  assert.equal(w.co.orderView(tok0).phase, 'out');
  assert.match(w.co.orderView(tok0).why, /price moved/);
  assert.equal(w.co._strikes.size, 0);
});

test('IMD5 2: a large ticket from before a market move does not keep four that fit from pricing', async () => {
  const P0 = { reserveA: 330_000_000n, reserveB: 660_000_000_000_000n }, P1 = { reserveA: 350_000_000n, reserveB: rBAt(350_000_000n) };
  const w = world({ values: [7_000_000n, 2_800_000n, 3_500_000n, 2_800_000n, 2_800_000n], co: SERVER });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  const join = (i, pool) => w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid, pool: { ...pool } }), { source: `10.0.0.${i}` });
  await join(0, P0); await join(1, P0);
  w.state.reserves = { ...P1 };
  await join(2, P1); await join(3, P1); await join(4, P1);
  w.clock.ms += 121_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign');
  assert.deepEqual(passOf(w).map((t) => lc(t.leaf)).sort(), leavesOf(w, [1, 2, 3, 4]));
  for (const t of passOf(w)) assert.ok(pageWould(w, t, w.co._state().snapshot));
});

test('IMD5 fit: the pass is the largest set of tickets that would all sign together (checked against every subset, random rounds)', async () => {
  let seed = 7; const rnd = (n) => { seed = (seed * 1103515245 + 12345) % 2147483648; return seed % n; };
  const T = buyerTrade();
  // the coordinator's own test of a set: under the cap, and every page's minimum (0.5% inside its 15%) met at its
  // held read and at the pool now
  const signsAll = (w, set) => {
    if (!set.length) return true;
    const r = w.state.reserves, total = set.reduce((x, t) => x + t.amountIn - FEE, 0n);
    if (T.batchImpactBps('buy', total, r.reserveA, r.reserveB) > 1200) return false;
    const cp = T.batchPrice('buy', total, r.reserveA, r.reserveB);
    return set.every((t) => {
      const n = t.amountIn - FEE, got = T.batchOut('buy', n, cp.priceNum, cp.priceDen) * 10000n;
      return got >= T.marginalOut('buy', n, r.reserveA, r.reserveB) * 8550n && got >= T.marginalOut('buy', n, t.joinPool.reserveA, t.joinPool.reserveB) * 8550n;
    });
  };
  let priced = 0;
  for (let run = 0; run < 40; run++) {
    const k = 6 + rnd(6);
    const w = world({ values: Array.from({ length: k }, () => BigInt(1_000_000 + rnd(8) * 1_000_000)), co: SERVER });
    await w.co.tick();
    const rid = w.co.publicView().roundId;
    for (let i = 0; i < k; i++) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: `10.${run}.0.${i}` });
    for (let i = 0; i < k; i++) if (rnd(2) === 0) { const n = w.notes[i].value - FEE; holdRead(w, i, tightRead(w, n, n * BigInt(1 + rnd(6)))); }
    const ts = [...w.co._state().tickets.values()];
    let best = 0;
    for (let m = 1; m < 1 << ts.length; m++) { const set = ts.filter((_, i) => m & (1 << i)); if (set.length > best && signsAll(w, set)) best = set.length; }
    w.clock.ms += 121_000; await w.co.tick();
    const snap = w.co._state().snapshot;
    if (best < 4) { assert.ok(!snap, `run ${run}: no set of 4 signs, so no pass`); continue; }
    assert.ok(snap, `run ${run}: a set of ${best} would sign, so the round prices`);
    priced++;
    assert.equal(passOf(w).length, best, `run ${run}: the pass is the largest set`);
    assert.ok(signsAll(w, passOf(w)), `run ${run}: every page in the pass signs`);
  }
  assert.ok(priced >= 10, `${priced} rounds priced`);
});

test('IMD5 3: a withdraw of a note already in marks it too: a later copy of the same join is refused', async () => {
  const w = world({ values: V4, co: { minOrders: 3 } });
  await w.co.tick();
  const T0 = w.T.orderTicket({ note: w.notes[0], roundId: w.co.publicView().roundId });
  await w.co.join(T0, { source: 'page' });
  const wd = await w.co.join(T0, { source: 'page', probe: true, withdraw: true });
  w.co.leave(wd.token);
  await assert.rejects(w.co.join(T0, { source: 'page' }), /left this round/);
  assert.equal(w.co.publicView().count, 0);
});

test('IMD5 4: the withdraw asks again after a proxy error page (502) or an answer that is not one', async () => {
  for (const bad of [() => new Response('<html>502 Bad Gateway</html>', { status: 502 }), () => new Response('null', { status: 200 })]) {
    const w = world({ values: V4, co: { minOrders: 3 } });
    await w.co.tick();
    const ctl = new AbortController(), base = fetchFor(w.co);
    let slow = true, joined = null, once = true, asks = 0;
    w.state.hooks.spent = async () => { if (slow) { slow = false; await sleep(800); } };
    const fetchImpl = async (url, init) => {
      if (/\/join$/.test(url) && /"withdraw":true/.test(init.body)) { asks++; if (once) { once = false; return bad(); } }
      if (/\/join$/.test(url) && !/"probe":true/.test(init.body)) { joined = base(url, init); await sleep(10); ctl.abort(); throw Object.assign(new Error('aborted'), { name: 'AbortError' }); }
      return base(url, init);
    };
    const res = await pageOf(w, 0, { fetchImpl, signal: ctl.signal, pollMs: 2 });
    assert.equal(res.status, 'out');
    assert.ok(asks >= 2, 'asked again');
    assert.match(String((await (await joined).json()).error || ''), /left this round/);
    assert.equal(w.co.publicView().count, 0);
  }
});

test('IMD5 5: the withdraw of a ticket for a round that is over stops at once (no five minutes of asks)', async () => {
  const w = world({ values: V4, co: { minOrders: 3 } });
  await w.co.tick();
  const ctl = new AbortController(), base = fetchFor(w.co);
  let asks = 0, release;
  const held = new Promise((ok) => { release = ok; });
  const fetchImpl = async (url, init) => {
    if (/\/join$/.test(url) && /"withdraw":true/.test(init.body)) asks++;
    if (/\/join$/.test(url) && !/"probe":true/.test(init.body)) { await held; ctl.abort(); throw Object.assign(new Error('aborted'), { name: 'AbortError' }); }
    return base(url, init);
  };
  const p = pageOf(w, 0, { fetchImpl, signal: ctl.signal, pollMs: 2000 });
  await sleep(20);
  const tokens = await joinAll(w, [1, 2, 3]);
  w.clock.ms += 61_000; await w.co.tick();
  await signAll(w, tokens, [1, 2, 3]); await w.co.tick();
  assert.equal(w.co._history()[0].result.status, 'settled');
  const t0 = Date.now(); release();
  const res = await p;
  assert.equal(res.status, 'out');
  assert.equal(asks, 1);
  assert.ok(Date.now() - t0 < 1500, `${Date.now() - t0} ms`);
});

test('IMD5 6: Leave on a reloaded page while its probe is out (or before it) still leaves its ticket: a decline, no strike', async () => {
  for (const when of ['probe', 'round']) {
    const w = world({ values: V4, co: { minOrders: 3 } });
    const tokens = await toSign(w);
    await signAll(w, tokens.slice(1), [1, 2, 3]);
    const ctl = new AbortController(), base = fetchFor(w.co);
    let cut = false;
    const fetchImpl = async (url, init = {}) => {
      if (!cut && ((when === 'probe' && /\/join$/.test(url) && /"probe":true/.test(init.body) && !/withdraw/.test(init.body)) || (when === 'round' && /\/round$/.test(url)))) {
        cut = true; ctl.abort(); throw Object.assign(new Error('aborted'), { name: 'AbortError' });
      }
      return base(url, init);
    };
    const res = await pageOf(w, 0, { fetchImpl, signal: ctl.signal, pollMs: 2 });
    assert.equal(res.status, 'out', when);
    assert.notEqual(w.co.orderView(tokens[0]).phase, 'sign', `${when}: the ticket was left`);
    w.clock.ms += 31_000; await w.co.tick();
    assert.equal(w.co._strikes.size, 0, when);
  }
});

test('IMD5 7: withdraw marks are capped', async () => {
  const w = world({ values: V4, co: { minOrders: 3 } });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  for (let i = 0; i < 10_050; i++) w.co._state().withdrawn.add('0x' + i.toString(16).padStart(64, '0'));
  const note = { ...w.T.buildWrap({ walletPriv: WALLETS[0], amountWei: 1_000_000n * E, index: 999 }).note, block: 1 };
  await w.co.join(w.T.orderTicket({ note, roundId: rid }), { probe: true, withdraw: true });
  assert.ok(w.co._state().withdrawn.size <= 10_000);
  assert.ok(w.co._state().withdrawn.has(lc(note.leaf)), 'the newest mark is kept');
});

test('IMD5 8: a round waiting with tickets that do not fit together still re-reads its fee each window', async () => {
  const w = world({ values: tenth(4), co: SERVER });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  for (let i = 0; i < 4; i++) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid, pool: { ...w.state.reserves } }), { source: `10.0.0.${i}` });
  w.state.reserves = { reserveA: 350_000_000n, reserveB: rBAt(350_000_000n) };
  w.clock.ms += 121_000; await w.co.tick();
  w.state.fee = 6_500n;
  for (let k = 0; k < 3; k++) { w.clock.ms += 121_000; await w.co.tick(); }
  assert.equal(w.co.publicView().fee, 6_500n);
});

test('IMD5 9: a ticket with an order in an open send is fitted like any other: its minimum does not keep later tickets out', async () => {
  const w = world({ values: Array(10).fill(1_000_000n), co: SERVER });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  for (let i = 0; i < 4; i++) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: `10.0.0.${i}` });
  const tok = (i) => w.co._state().tickets.get(lc(w.notes[i].leaf)).token;
  w.clock.ms += 121_000; await w.co.tick();
  w.state.relay = async () => ({ status: 'failed', error: 'prover down' });
  for (let k = 0; k < 6 && w.co.publicView().phase === 'sign'; k++) { await signAll(w, [0, 1, 2, 3].map(tok), [0, 1, 2, 3]); await w.co.tick(); }
  assert.equal(w.co.publicView().phase, 'join', 'back to taking orders, its sends still open');
  assert.ok(w.co._state().attempts.some((a) => !a.done && !a.stale));
  const net = w.notes[0].value - FEE;
  holdRead(w, 0, tightRead(w, net, 4n * net)); // (as a re-sent read would have set it before the bound)
  for (let i = 4; i < 10; i++) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: `10.0.0.${i}` });
  w.state.relay = async (job) => ({ status: 'settled', txHash: w.state.landJob(job) });
  w.clock.ms += 121_000; await w.co.tick();
  const snap = w.co._state().snapshot;
  assert.ok(snap);
  assert.ok(snap.count >= 9, `${snap.count}: the tight pending ticket waits, the rest price`);
  for (const t of passOf(w)) assert.ok(pageWould(w, t, snap));
  assert.equal(w.co._strikes.size, 0);
});

// ---- internal 20-agent audit of the 8093c10 fixes (2026-12-14) ----

test('AUD gone: queued leavers at pricing leave a lone honest ticket in place, waiting', async () => {
  const w = world({ values: Array(4).fill(10_000_000n), co: SERVER });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  const honest = (await w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: rid }), { source: '10.0.0.1' })).token;
  const atk = [];
  for (const i of [1, 2, 3]) atk.push((await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: '6.6.6.6' })).token);
  let once = true;
  w.state.hooks.witness = async () => { if (once) { once = false; for (const t of atk) w.co.leave(t); } };
  w.clock.ms += 121_000; await w.co.tick();
  const v = w.co.orderView(honest);
  assert.equal(v.phase, 'join', `honest ticket ejected: ${v.why}`);
  assert.equal(w.co._strikes.size, 0);
});
test('AUD gone: small honest notes, one leaves during pricing: the other three wait', async () => {
  const w = world({ values: Array(4).fill(150_000n), co: SERVER });
  await w.co.tick();
  const rid = w.co.publicView().roundId; const toks = [];
  for (const i of [0, 1, 2, 3]) toks.push((await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: `10.0.0.${i}` })).token);
  let once = true;
  w.state.hooks.witness = async () => { if (once) { once = false; w.co.leave(toks[3]); } };
  w.clock.ms += 121_000; await w.co.tick();
  for (const t of toks.slice(0, 3)) { const v = w.co.orderView(t); assert.equal(v.phase, 'join', `ejected: ${v.why}`); }
});
test('AUD withdraw: withdraw of a note already in is answered with its token at once; left, no strike', async () => {
  const w = world({ values: V4, co: { minOrders: 3 } }); await w.co.tick();
  const rid = w.co.publicView().roundId, P0 = { ...w.state.reserves };
  await w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: rid, pool: P0 }), { source: '10.0.0.0' });
  const P1 = { reserveA: P0.reserveA, reserveB: P0.reserveB * 103n / 100n }, P2 = { reserveA: P0.reserveA, reserveB: P1.reserveB * 100n / 102n };
  w.state.reserves = { ...P1 };
  const ctl = new AbortController(), base = fetchFor(w.co); let withdraws = 0;
  const fetchImpl = async (url, init = {}) => {
    if (/\/join$/.test(url) && /"probe":true/.test(init.body) && !/withdraw/.test(init.body)) { w.state.reserves = { ...P2 }; ctl.abort(); throw Object.assign(new Error('aborted'), { name: 'AbortError' }); }
    if (/\/join$/.test(url) && /withdraw/.test(init.body)) withdraws++;
    return base(url, init); };
  const res = await pageOf(w, 0, { fetchImpl, signal: ctl.signal, pollMs: 2 });
  assert.match(res.why, /you left the round/); assert.equal(withdraws, 1);
  assert.ok(!w.co._state().tickets.has(lc(w.notes[0].leaf)));
  assert.equal(w.co._strikeCount('owner:' + lc(w.notes[0].owner)) ?? 0, 0);
});

test('AUD server: a request target that does not parse is a 400; the process stays up', async () => {
  const net = await import('node:net');
  const { spawn } = await import('node:child_process');
  const { fileURLToPath } = await import('node:url');
  const port = 18000 + Math.floor(Math.random() * 2000);
  const p = spawn(process.execPath, [fileURLToPath(new URL('./coordinator-server.mjs', import.meta.url))], { env: { ...process.env, RPC: 'http://127.0.0.1:1', RELAY: 'http://127.0.0.1:1', PORT: String(port) } });
  let out = ''; p.stdout.on('data', (c) => { out += c; });
  let exited = null; p.on('exit', (c) => { exited = c; });
  try {
    for (let i = 0; i < 100 && !out.includes('[coordinator] http'); i++) await sleep(50);
    const raw = (text) => new Promise((ok) => { const s = net.connect(port, '127.0.0.1', () => s.write(text)); let d = ''; s.on('data', (c) => { d += c; }); s.on('close', () => ok(d)); s.on('error', () => ok(d)); setTimeout(() => { s.destroy(); ok(d); }, 1500); });
    for (const target of ['//x:99999/v1/buy/round', '//a@', '//[', '//%5B']) assert.match(await raw(`GET ${target} HTTP/1.1\r\nHost: x\r\n\r\n`), /^HTTP\/1\.1 400/, target);
    await sleep(200);
    assert.equal(exited, null, 'still running');
    assert.equal((await fetch(`http://127.0.0.1:${port}/v1/buy/round`)).status, 200);
  } finally { p.kill(); await sleep(100); }
});

test('AUD leave: Leave with a token asks /leave until answered (a 429 or a proxy 502 does not end it); the ticket is left, no strike', async () => {
  for (const bad of [() => new Response(JSON.stringify({ error: 'too many requests; slow down' }), { status: 429 }), () => new Response('<html>502</html>', { status: 502 })]) {
    const w = world({ values: V4, co: { minOrders: 3 } });
    await w.co.tick();
    const ctl = new AbortController(), base = fetchFor(w.co);
    let once = true, leaves = 0, joined = false;
    const fetchImpl = async (url, init = {}) => {
      if (/\/leave$/.test(url)) { leaves++; if (once) { once = false; return bad(); } }
      const r = await base(url, init);
      if (/\/join$/.test(url) && r.ok && !joined) { joined = true; setTimeout(() => ctl.abort(), 5); }
      return r;
    };
    const res = await pageOf(w, 0, { fetchImpl, signal: ctl.signal, pollMs: 2 });
    assert.equal(res.status, 'out'); assert.match(res.why, /you left the round/);
    assert.equal(leaves, 2);
    assert.equal(w.co.publicView().count, 0);
  }
});

test('AUD probe: a reloaded page whose probes go unanswered (429s past its retries) asks again, gets its token, signs; no strike', async () => {
  const w = world({ values: V4, co: { minOrders: 3 } });
  const tokens = await toSign(w);
  await signAll(w, tokens.slice(1), [1, 2, 3]);
  const base = fetchFor(w.co); let refuse = 7;
  const fetchImpl = async (url, init = {}) => {
    if (/\/join$/.test(url) && refuse > 0) { refuse--; return new Response(JSON.stringify({ error: 'too many joins; slow down' }), { status: 429 }); }
    return base(url, init);
  };
  const p = pageOf(w, 0, { fetchImpl, pollMs: 2 });
  for (let k = 0; k < 600 && !w.co._state()?.signed?.has(lc(w.notes[0].leaf)); k++) await sleep(5);
  assert.ok(w.co._state().signed.has(lc(w.notes[0].leaf)), 'signed after asking again');
  await w.co.tick();
  assert.equal((await p).status, 'settled');
  assert.equal(w.co._strikes.size, 0);
});

test('AUD leave: Leave on a reloaded page before its first /round answer, with the next /round reads failing, still leaves its ticket (no strike)', async () => {
  for (const bad of [() => new Response('<html>502</html>', { status: 502 }), () => new Response(JSON.stringify({ error: 'too many requests; slow down' }), { status: 429 }), () => { throw new TypeError('fetch failed'); }]) {
    const w = world({ values: V4, co: { minOrders: 3 } });
    const tokens = await toSign(w);
    await signAll(w, tokens.slice(1), [1, 2, 3]);
    const ctl = new AbortController(), base = fetchFor(w.co);
    let rounds = 0;
    const fetchImpl = async (url, init = {}) => {
      if (/\/round$/.test(url)) { rounds++; if (rounds === 1) { ctl.abort(); throw Object.assign(new Error('aborted'), { name: 'AbortError' }); } if (rounds <= 3) return bad(); }
      return base(url, init);
    };
    const res = await pageOf(w, 0, { fetchImpl, signal: ctl.signal, pollMs: 2 });
    assert.equal(res.status, 'out');
    assert.notEqual(w.co.orderView(tokens[0]).phase, 'sign');
    w.clock.ms += 31_000; await w.co.tick();
    assert.equal(w.co._strikes.size, 0);
  }
});

test('AUD leave: a reloaded page that leaves while its earlier copy\'s order is out does not call the note untouched', async () => {
  const w = world({ values: V4, co: { minOrders: 3 } });
  const tokens = await toSign(w);
  await signAll(w, tokens, [0, 1, 2, 3]);
  w.state.relay = async () => { throw new Error('relay: timed out'); }; // sent; may still land
  await w.co.tick();
  const ctl = new AbortController(), base = fetchFor(w.co);
  let first = true;
  const fetchImpl = async (url, init = {}) => { if (first && /\/round$/.test(url)) { first = false; ctl.abort(); throw Object.assign(new Error('aborted'), { name: 'AbortError' }); } return base(url, init); };
  const res = await pageOf(w, 0, { fetchImpl, signal: ctl.signal, pollMs: 2 });
  assert.ok(res.status !== 'out' || res.unsure, JSON.stringify(res));
});

test('AUD fit: a sell-side rounding hole (the k smallest just over the cap, another set of k under it) does not stall the round', async () => {
  const a = 22959183027n, d = 22959183029n, e = 22959183030n;
  const w = world({ values: [a, a, a, d, e], side: 'sell', co: { minOrders: 3, maxOrders: 8 } });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  for (const i of [0, 1, 2, 3, 4]) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: `10.0.0.${i}` });
  w.clock.ms += 61_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign');
});

test('AUD fit: equal-size passes go to the earlier joiners (tickets from before a small move are not passed over for later ones)', async () => {
  const w = world({ values: tenth(8), co: SERVER });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  for (let i = 0; i < 4; i++) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid, pool: { ...w.state.reserves } }), { source: `10.0.0.${i}` });
  w.state.reserves = { reserveA: 336_000_000n, reserveB: rBAt(336_000_000n) };
  for (let i = 4; i < 8; i++) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid, pool: { ...w.state.reserves } }), { source: `10.0.0.${i}` });
  w.clock.ms += 121_000; await w.co.tick();
  assert.deepEqual(passOf(w).map((t) => lc(t.leaf)).sort(), leavesOf(w, [0, 1, 2, 3]));
});

test('AUD full: a round full of tickets no pass can come from sheds those it can not price (no strike), so it takes new joins', async () => {
  const w = world({ values: tenth(8), co: { ...SERVER, maxOrders: 8 } });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  for (let i = 0; i < 8; i++) await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: `10.0.0.${i}` });
  const n = w.notes[0].value - FEE, minNet = (FEE * 10000n + 999n) / 1000n - FEE;
  for (let i = 0; i < 8; i++) holdRead(w, i, tightRead(w, n, n + 3n * minNet + 1n)); // each could share a round of tiny notes, not of these
  const toks = [...w.co._state().tickets.values()].map((t) => t.token);
  w.clock.ms += 121_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'join');
  assert.ok(w.co.publicView().count <= 1, `${w.co.publicView().count}`);
  assert.ok(toks.filter((t) => /cannot be priced together/.test(w.co.orderView(t).why || '')).length >= 7);
  assert.equal(w.co._strikes.size, 0);
});

test('AUD fees: a ticket over the 10% fee cap is never put in a pass (even with an open send); it waits, then leaves; nobody is struck', async () => {
  const w = world({ values: [150_000n, 150_000n, ...tenth(4)], co: { minOrders: 4, maxPasses: 1 } });
  await w.co.tick();
  const tokens = await joinAll(w, [0, 1, 2, 3, 4, 5]);
  w.clock.ms += 61_000; await w.co.tick();
  await signAll(w, tokens, [0, 1, 2, 3, 4, 5]);
  w.state.relay = async () => ({ status: 'failed', error: 'prover down' });
  w.state.fee = 16_000n; // 10.7% of the small notes
  await w.co.tick(); // the send fails; back to join with the new fee; the small ones are pending
  assert.equal(w.co.publicView().fee, 16_000n);
  w.state.relay = async (job) => ({ status: 'settled', txHash: w.state.landJob(job) });
  w.clock.ms += 61_000; await w.co.tick();
  if (w.co.publicView().phase === 'sign') assert.deepEqual(passOf(w).map((t) => lc(t.leaf)).sort(), leavesOf(w, [2, 3, 4, 5]));
  assert.equal(w.co._strikes.size, 0);
});

test('AUD join: a retried copy of a join that is still being checked when the round prices gets the token (not "busy"), and the page signs', async () => {
  const w = world({ values: V4, co: { minOrders: 4 } });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  const T0 = w.T.orderTicket({ note: w.notes[0], roundId: rid });
  let hold = null;
  w.state.hooks.spent = async () => { if (hold) await hold; };
  const first = await w.co.join(T0, { source: 'page' });
  let release; hold = new Promise((ok) => { release = ok; });
  const second = w.co.join(T0, { source: 'page' }).catch((e) => e); // its reads hang
  await sleep(5); hold = null;
  await joinAll(w, [1, 2, 3]);
  w.clock.ms += 61_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign');
  release();
  const r2 = await second;
  assert.equal(r2.token, first.token, String(r2.message || ''));
});

test('AUD page: before signing, the order view failing past the page\'s retries (502s) does not end the page: it keeps asking, signs, settles; no strike', async () => {
  const w = world({ values: V4, co: { minOrders: 4 } });
  await w.co.tick();
  const base = fetchFor(w.co); let bad = 0;
  const fetchImpl = async (url, init = {}) => { if (/\/order$/.test(url) && bad < 9) { bad++; return new Response('<html>502</html>', { status: 502 }); } return base(url, init); };
  const p = pageOf(w, 0, { fetchImpl, pollMs: 2 });
  for (let k = 0; k < 400 && w.co.publicView().count < 1; k++) await sleep(5);
  const tokens = await joinAll(w, [1, 2, 3]);
  w.clock.ms += 61_000; await w.co.tick();
  for (let k = 0; k < 600 && !w.co._state()?.signed?.has(lc(w.notes[0].leaf)); k++) await sleep(5);
  await signAll(w, tokens, [1, 2, 3]);
  await w.co.tick();
  assert.equal((await p).status, 'settled');
  assert.equal(w.co._strikes.size, 0);
});

test('AUD page: a join whose answers are all lost (past the page\'s retries) is not called "out": the page asks again, gets its token, signs', async () => {
  const w = world({ values: V4, co: { minOrders: 4 } });
  await w.co.tick();
  const base = fetchFor(w.co); let lost = 0;
  const fetchImpl = async (url, init = {}) => {
    const r = await base(url, init);
    if (/\/join$/.test(url) && !/"probe":true/.test(init.body) && lost < 7) { lost++; throw new TypeError('fetch failed'); } // it landed; the answers never arrive
    return r;
  };
  const p = pageOf(w, 0, { fetchImpl, pollMs: 2 });
  for (let k = 0; k < 600 && w.co.publicView().count < 1; k++) await sleep(5);
  const tokens = await joinAll(w, [1, 2, 3]);
  w.clock.ms += 61_000; await w.co.tick();
  for (let k = 0; k < 800 && !w.co._state()?.signed?.has(lc(w.notes[0].leaf)); k++) await sleep(5);
  assert.ok(w.co._state().signed.has(lc(w.notes[0].leaf)), 'signed');
  await signAll(w, tokens, [1, 2, 3]);
  await w.co.tick();
  assert.equal((await p).status, 'settled');
  assert.equal(w.co._strikes.size, 0);
});

test('AUD rejoin: a note dropped (struck) and back in the round gets that strike taken back when its earlier send lands', async () => {
  const w = world({ values: V4, co: { minOrders: 3, maxPasses: 2 } });
  const tokens = await toSign(w);
  await signAll(w, tokens, [0, 1, 2, 3]);
  w.state.relay = async () => ({ status: 'failed', error: 'proving timed out' });
  await w.co.tick();
  await signAll(w, tokens.slice(1), [1, 2, 3]);
  w.clock.ms += 31_000; await w.co.tick();
  const o0 = 'owner:' + lc(w.notes[0].owner);
  assert.equal(w.co._strikeCount(o0), 1);
  if (w.co._state().phase !== 'join') { w.clock.ms += 31_000; await w.co.tick(); }
  const tok2 = (await w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: w.co.publicView().roundId }), { source: '10.0.0.0' })).token;
  w.state.landJob(w.state.sent[0].job);
  w.clock.ms += 20_000; await w.co.tick();
  w.clock.ms += 20_000; await w.co.tick();
  assert.ok(w.co._history().find((x) => x.result.pass === 1), 'pass 1 credited');
  assert.equal(w.co._strikeCount(o0), 0);
  assert.equal(w.co.orderView(tokens[0]).phase, 'done', 'the old page finds the result too');
  assert.equal(w.co.orderView(tok2).phase, 'done');
});

test('AUD credit: a send is credited only with ALL its output notes in the spending block (a same-total send sharing some is not)', async () => {
  const w = world({ values: [500_000n, 1_000_000n, 2_000_000n, 750_000n, 750_000n] });
  await w.co.tick(); const rid = w.co.publicView().roundId; const tk = [];
  for (const i of [0, 1, 2, 3]) tk[i] = (await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: `10.0.0.${i}` })).token;
  w.clock.ms += 61_000; await w.co.tick();
  const jobs = []; w.state.relay = async (job) => { jobs.push(job); return { status: 'failed', error: 'relay: timed out' }; };
  await signAll(w, [0, 1, 2, 3].map((i) => tk[i]), [0, 1, 2, 3]); await w.co.tick();
  await signAll(w, [0, 1, 2, 3].map((i) => tk[i]), [0, 1, 2, 3]); await w.co.tick();
  await signAll(w, [0, 1, 2].map((i) => tk[i]), [0, 1, 2]); w.clock.ms += 31_000; await w.co.tick();
  tk[4] = (await w.co.join(w.T.orderTicket({ note: w.notes[4], roundId: rid }), { source: '10.0.0.4' })).token;
  w.clock.ms += 61_000; await w.co.tick();
  await signAll(w, [0, 1, 2, 4].map((i) => tk[i]), [0, 1, 2, 4]); await w.co.tick();
  const X = jobs[0];
  land(w, X, undefined, '0x' + 'a1'.repeat(32));
  const nuF = [...w.co._state().byNu.values()].find((t) => lc(t.leaf) === lc(w.notes[4].leaf)).nullifier;
  w.state.spent.add(lc(nuF)); w.state.spentAt.set(lc(nuF), 999); w.state.blocks.set(999, { tx: '0x' + '99'.repeat(32), leaves: ['0x' + '77'.repeat(32)] });
  for (let k = 0; k < 4; k++) { w.clock.ms += 31_000; await w.co.tick(); }
  assert.notEqual(w.co.orderView(tk[4]).phase, 'done', 'F is not credited with X');
  assert.equal(w.co.orderView(tk[3]).phase, 'done', 'E (in X) is');
  assert.equal(w.co._strikeCount('owner:' + lc(w.notes[3].owner)), 0, 'and its strike is taken back');
});

test('AUD orphan: a send that lands after its round ended (a later pass settled) is still found and credited', async () => {
  const w = world({ values: tenth(8), co: { minOrders: 3 } });
  await w.co.tick(); const rid = w.co.publicView().roundId; const tk = [];
  for (const i of [0, 1, 2, 3]) tk[i] = (await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: `10.0.0.${i}` })).token;
  w.clock.ms += 61_000; await w.co.tick(); await signAll(w, [0, 1, 2, 3].map((i) => tk[i]), [0, 1, 2, 3]);
  let real = null;
  w.state.relay = async (job) => { w.state.landJob(job, '0x' + 'c1'.repeat(32)); w.state.reserves = { reserveA: 370_000_000n, reserveB: rBAt(370_000_000n) };
    real = new Set(w.state.spent); for (const nu of job.nullifiers) w.state.spent.delete(lc(nu)); return { status: 'failed', error: 'timed out' }; };
  await w.co.tick();
  for (const i of [4, 5, 6]) tk[i] = (await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid, pool: { reserveA: 370_000_000n, reserveB: rBAt(370_000_000n) } }), { source: `10.0.0.${i}` })).token;
  w.state.relay = async (job) => ({ status: 'settled', txHash: w.state.landJob(job, '0x' + 'c2'.repeat(32)) });
  for (let k = 0; k < 4 && !w.co._history().length; k++) { w.clock.ms += 61_000; await w.co.tick();
    if (w.co.publicView().phase === 'sign') { const ins = [0, 1, 2, 3, 4, 5, 6].filter((i) => w.co.orderView(tk[i]).round); await signAll(w, ins.map((i) => tk[i]), ins); await w.co.tick(); } }
  w.state.spent = new Set([...real, ...w.state.spent]); // the node catches up: X's notes read spent
  for (let k = 0; k < 4; k++) { w.clock.ms += 16_000; await w.co.tick(); }
  assert.ok(w.co._history().some((h) => h.result.txHash === '0x' + 'c1'.repeat(32)), 'X credited');
  assert.equal(w.co.orderView(tk[0]).phase, 'done');
});

test('AUD cpu: proof checks are held to a CPU budget a second (a flood of made-up tickets is turned away as busy, not verified)', async () => {
  const w = world({ values: V4, co: { verifyMsPerSec: 0 } });
  await w.co.tick();
  await assert.rejects(w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: w.co.publicView().roundId }), { source: 'x' }), /try again in a moment/);
  await assert.rejects(w.co.join({ roundId: '0x' + '00'.repeat(32) }, { source: 'x' }), /for another round/, 'a ticket for another round is refused before the budget');
});

test('AUD config: the server refuses numbers it can not read (JOIN_MS=120_000, SIGN_MS=45, RATE_GET=abc)', async () => {
  const { spawnSync } = await import('node:child_process');
  const { fileURLToPath } = await import('node:url');
  const run = (extra) => spawnSync(process.execPath, [fileURLToPath(new URL('./coordinator-server.mjs', import.meta.url))], { env: { ...process.env, RPC: 'http://127.0.0.1:1', RELAY: 'http://127.0.0.1:1', PORT: '0', ...extra }, encoding: 'utf8', timeout: 10_000 });
  for (const [env, re] of [[{ JOIN_MS: '120_000' }, /JOIN_MS must be a whole number/], [{ SIGN_MS: '45' }, /SIGN_MS must be/], [{ RATE_GET: 'abc' }, /RATE_GET must be/], [{ MAX_ORDERS: '0' }, /MAX_ORDERS must be/]]) {
    const r = run(env);
    assert.notEqual(r.status, 0); assert.match(r.stderr, re);
  }
});

test('AUD quote: a reloaded page that can not read the relay quote declines the pass (free) instead of waiting to be struck', async () => {
  const w = world({ values: V4, co: { minOrders: 3 } }); await w.co.tick();
  const rid = w.co.publicView().roundId;
  await w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: rid }), { source: 'page' });
  const tokens = await joinAll(w, [1, 2, 3]); w.clock.ms += 61_000; await w.co.tick();
  await signAll(w, tokens, [1, 2, 3]);
  const T = pageTrade(w); T.quoteRelayFees = async () => { throw new Error('quote: 503'); };
  const p = pageOf(w, 0, { trade: T, pollMs: 2 });
  const r = await p;
  assert.match(r.why, /could not read the relay's quote/);
  w.clock.ms += 31_000; await w.co.tick();
  assert.equal(w.co._strikeCount('owner:' + lc(w.notes[0].owner)), 0);
});

test('AUD pass: a pass number shown again with other terms is not signed a second time (the first order is sent again)', async () => {
  const w = world({ values: V4, co: { minOrders: 4 } });
  await w.co.tick();
  const base = fetchFor(w.co); let swap = false, signs = 0;
  const fetchImpl = async (url, init = {}) => {
    if (/\/sign$/.test(url) && ++signs <= 7) { if (signs === 1) await base(url, init); if (signs === 7) swap = true; throw new TypeError('fetch failed'); } // taken; every answer is lost
    const r = await base(url, init);
    if (swap && /\/order$/.test(url)) { const v = await r.json(); if (v.round) { v.signed = false; v.round.total = String(BigInt(v.round.total) + 1000n); } return new Response(JSON.stringify(v), { status: 200 }); }
    return r;
  };
  const steps = [];
  const p = pageOf(w, 0, { fetchImpl, pollMs: 2, onState: (s) => steps.push(s.step) });
  for (let k = 0; k < 400 && w.co.publicView().count < 1; k++) await sleep(5);
  const tokens = await joinAll(w, [1, 2, 3]);
  w.clock.ms += 61_000; await w.co.tick();
  for (let k = 0; k < 400 && !swap; k++) await sleep(5);
  await sleep(150); swap = false;
  assert.equal(steps.filter((s) => s === 'signing').length, 1, 'one order for pass 1');
  await signAll(w, tokens, [1, 2, 3]);
  await w.co.tick();
  assert.equal((await Promise.race([p, sleep(20_000).then(() => ({ status: 'still running' }))])).status, 'settled');
});

test('AUD reserves: a pool read wider than u64 is refused (the signature binds 8 bytes)', () => {
  const w = world({ values: V4 });
  const T = w.T;
  assert.throws(() => T.orderTicket({ note: w.notes[0], roundId: '0x' + '11'.repeat(32), pool: { reserveA: 1n << 64n, reserveB: 5n } }), /two positive reserves/);
});

test('AUD xff: TRUST_PROXY=1 with a public BIND and no TRUSTED_PROXIES is refused', async () => {
  const { spawnSync } = await import('node:child_process');
  const { fileURLToPath } = await import('node:url');
  const r = spawnSync(process.execPath, [fileURLToPath(new URL('./coordinator-server.mjs', import.meta.url))], { env: { ...process.env, RPC: 'http://127.0.0.1:1', RELAY: 'http://127.0.0.1:1', PORT: '0', TRUST_PROXY: '1', BIND: '0.0.0.0' }, encoding: 'utf8', timeout: 10_000 });
  assert.notEqual(r.status, 0); assert.match(r.stderr, /TRUSTED_PROXIES/);
});

test('AUD liveness: a ticket whose page stopped checking in leaves at pricing (no strike); a polling page stays', async () => {
  const w = world({ values: V4.concat([900_000n]), co: { minOrders: 4, staleMs: 300_000 } });
  await w.co.tick();
  const tokens = await joinAll(w, [0, 1, 2, 3, 4]);
  for (let k = 0; k < 5; k++) { w.clock.ms += 61_000; for (const t of tokens.slice(0, 4)) w.co.orderView(t); } // page 4 is gone
  w.clock.ms += 61_000; for (const t of tokens.slice(0, 4)) w.co.orderView(t);
  await w.co.tick();
  assert.equal(w.co.orderView(tokens[4]).phase, 'out');
  assert.match(w.co.orderView(tokens[4]).why, /stopped checking in/);
  assert.equal(w.co.publicView().phase, 'sign');
  assert.equal(w.co._strikes.size, 0);
});

test('AUD K10: the relay says settled and the notes are spent, but in a block without this send\'s outputs: not credited', async () => {
  const w = world({ values: V4 });
  const tokens = await toSign(w);
  await signAll(w, tokens, [0, 1, 2, 3]);
  w.state.relay = async (job) => { w.state.landJob({ nullifiers: job.nullifiers, leaves: ['0x' + '77'.repeat(32)] }, '0x' + 'ab'.repeat(32)); return { status: 'settled', txHash: '0x' + 'ab'.repeat(32) }; };
  await w.co.tick();
  assert.equal(w.co._history().length, 0, 'nothing credited');
  assert.notEqual(w.co.orderView(tokens[0]).phase, 'done');
});

test('AUD K7: a re-join with a tighter read is refused while the pool read fails (the held read stays)', async () => {
  const w = world({ values: Array(5).fill(10_000_000n), co: SERVER });
  await w.co.tick();
  const rid = w.co.publicView().roundId, net = w.notes[0].value - FEE;
  const tp = tightRead(w, net, net);
  const near = { reserveA: w.state.reserves.reserveA, reserveB: w.state.reserves.reserveB * 1005n / 1000n };
  await w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: rid, pool: near }), { source: '6.6.6.6' });
  const real = w.trade.readPool;
  w.trade.readPool = async () => { throw new Error('rpc: down'); };
  await assert.rejects(w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: rid, pool: tp }), { probe: true }), /moved since your page read it/);
  w.trade.readPool = real;
  assert.deepEqual(w.co._state().tickets.get(lc(w.notes[0].leaf)).joinPool, near);
});

test('AUD K5: a ticket whose only open send is stale (the pool moved) is not exempt: over the fee cap, it leaves', async () => {
  const w = world({ values: [150_000n, 150_000n, ...tenth(4)], co: { minOrders: 4, maxPasses: 1 } });
  await w.co.tick();
  const tokens = await joinAll(w, [0, 1, 2, 3, 4, 5]);
  w.clock.ms += 61_000; await w.co.tick();
  await signAll(w, tokens, [0, 1, 2, 3, 4, 5]);
  w.state.relay = async () => { w.state.reserves = { reserveA: 345_000_000n, reserveB: rBAt(345_000_000n) }; return { status: 'failed', error: 'timed out' }; };
  w.state.fee = 16_000n;
  await w.co.tick();
  w.state.relay = async (job) => ({ status: 'settled', txHash: w.state.landJob(job) });
  w.clock.ms += 61_000; await w.co.tick();
  assert.ok(w.co._state().attempts[0].stale);
  assert.ok(!w.co._state().tickets.has(lc(w.notes[0].leaf)));
  assert.match(w.co.orderView(tokens[0]).why || '', /fee rose/);
  assert.equal(w.co._strikes.size, 0);
});

test('AUD K4: a ticket whose page refuses a round of itself and minOrders-1 of the smallest notes (but takes minOrders-2) is gone', async () => {
  const w = world({ values: tenth(4), co: SERVER });
  await w.co.tick();
  await joinAll(w, [0, 1, 2, 3]);
  const n = w.notes[0].value - FEE, minNet = (FEE * 10000n + 999n) / 1000n - FEE;
  holdRead(w, 0, tightRead(w, n, n + 2n * minNet + minNet / 2n));
  const tok0 = w.co._state().tickets.get(lc(w.notes[0].leaf)).token;
  w.clock.ms += 121_000; await w.co.tick();
  assert.ok(!w.co._state().tickets.has(lc(w.notes[0].leaf)));
  assert.match(w.co.orderView(tok0).why || '', /price moved/);
  assert.equal(w.co._strikes.size, 0);
});

test('AUD fee: every pass is priced at the relay quote now (a drop between joining and pricing prices lower); it settles, no strike', async () => {
  const w = world({ values: V4, co: { minOrders: 4 } });
  await w.co.tick();
  const tokens = await joinAll(w, [0, 1, 2, 3]);
  w.state.fee = 8_000n;
  w.clock.ms += 61_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign');
  assert.equal(w.co._state().snapshot.fee, 8_000n);
  await signAll(w, tokens, [0, 1, 2, 3]);
  await w.co.tick();
  assert.equal(w.co.orderView(tokens[0]).phase, 'done');
  assert.equal(w.co._strikes.size, 0);
});

test('AUD kept: a round output the page recorded (nothing secret) is rebuilt from the wallet key and counted, whatever memo the batch carried', async () => {
  const w = world({ values: V4 });
  const tokens = await toSign(w);
  const signed = await signAll(w, tokens, [0, 1, 2, 3]);
  const o = signed[0].outNote;
  const rec = { anchor: w.T.noteAnchor(w.notes[0]), asset: o.asset, value: String(o.value), cx: o.cx, cy: o.cy, leaf: o.leaf };
  const n = w.T.keptNote(WALLETS[0], rec);
  assert.equal(lc(n.secret), lc(o.secret)); assert.equal(BigInt(n.blinding), BigInt(o.blinding)); assert.equal(n.nullifier, o.nullifier ?? n.nullifier);
  assert.equal(w.T.keptNote(WALLETS[1], rec), null, 'another wallet gets nothing');
  const events = [{ leaf: o.leaf, leafIndex: 7, memo: '0x' + 'ab'.repeat(169), block: 300 }]; // a memo this wallet can't open
  const none = await w.T.witBalance({ walletPriv: WALLETS[0], events, spent: async () => false });
  const got = await w.T.witBalance({ walletPriv: WALLETS[0], events, spent: async () => false, kept: [rec] });
  const all = (h) => [...h.wit.notes, ...h.eth.notes];
  assert.equal(all(none).length, 0);
  assert.equal(all(got).length, 1); assert.equal(all(got)[0].value, BigInt(o.value)); assert.equal(all(got)[0].block, 300);
  const spentNow = await w.T.witBalance({ walletPriv: WALLETS[0], events, spent: async () => true, kept: [rec] });
  assert.equal(all(spentNow).length, 0, 'spent: not counted');
  const notIn = await w.T.witBalance({ walletPriv: WALLETS[0], events: [], spent: async () => false, kept: [rec] });
  assert.equal(all(notIn).length, 0, 'not on chain: not counted');
});

test('AUD bar a: a leave queued while pricing bars the note when the round falls back to join', async () => {
  const w = world({ values: tenth(4), co: { minOrders: 4, maxOrders: 8 } });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  const toks = [];
  for (const i of [0, 1, 2, 3]) toks.push((await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: `10.0.0.${i}` })).token);
  let once = true;
  w.state.hooks.witness = async () => { if (once) { once = false; assert.deepEqual(w.co.leave(toks[3]), { left: true, queued: true }); } };
  w.clock.ms += 61_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'join');
  assert.equal(w.co.publicView().count, 3);
  await assert.rejects(w.co.join(w.T.orderTicket({ note: w.notes[3], roundId: rid }), { source: '10.0.0.3' }), /declined/);
  assert.equal(w.co._strikes.size, 0);
});
test('AUD bar b: a leave queued before the first fit is applied when too few fit', async () => {
  const w = world({ values: tenth(4), co: { minOrders: 4, maxOrders: 8 } });
  await w.co.tick();
  const rid = w.co.publicView().roundId;
  const toks = [];
  for (const i of [0, 1, 2, 3]) toks.push((await w.co.join(w.T.orderTicket({ note: w.notes[i], roundId: rid }), { source: `10.0.0.${i}` })).token);
  const read = w.trade.readPool; let once = true;
  w.trade.readPool = async () => { if (once && w.co._state().phase === 'pricing') { once = false; assert.deepEqual(w.co.leave(toks[3]), { left: true, queued: true }); } return read(); };
  w.clock.ms += 61_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'join');
  assert.equal(w.co.publicView().count, 3, 'the leaver no longer holds a place');
  assert.equal(w.co._state().tickets.has(lc(w.notes[3].leaf)), false);
  await assert.rejects(w.co.join(w.T.orderTicket({ note: w.notes[3], roundId: rid }), { source: '10.0.0.3' }), /declined/);
});

// ---- the page's own protections (internal audit, 2026-12-14) ----
test('AUD page C16: a coordinator pricing on a pool pushed since the page joined is refused by the page (join-read floor), and the page leaves', async () => {
  const w = world({ values: tenth(4), co: SERVER });
  await w.co.tick();
  // a second coordinator on the pushed pool (WIT ~4x dearer) prices the same notes: its view is what the page is shown
  const w2 = world({ values: tenth(4), co: SERVER, reserves: { init: true, reserveA: 660_000_000n, reserveB: 333_333_333_333_334n } });
  w2.clock.chainSecs = w.clock.chainSecs;
  await w2.co.tick(); const t2 = await joinAll(w2, [0, 1, 2, 3]);
  w2.clock.ms += 121_000; await w2.co.tick(); assert.equal(w2.co.publicView().phase, 'sign');
  const base = fetchFor(w.co); const steps = []; let leaves = 0;
  const fetchImpl = async (url, init = {}) => {
    if (/\/order$/.test(url) && !init.method) return { status: 200, ok: true, json: async () => JSON.parse(JSON.stringify(w2.co.orderView(t2[0]), (_, x) => (typeof x === 'bigint' ? x.toString() : x))) };
    if (/\/leave$/.test(url)) leaves++;
    return base(url, init);
  };
  const stop = new AbortController();
  const r = await pageOf(w, 0, { fetchImpl, signal: stop.signal, onState: (s) => { steps.push(s.step); if (s.step === 'signing') stop.abort(); } });
  assert.ok(!steps.includes('signing'), 'nothing signed: ' + steps.join(' | '));
  assert.equal(r.status, 'out'); assert.match(r.why, /worse than when you joined/);
  assert.equal(leaves, 1, 'the refusing page tells the coordinator');
});

test('AUD page P15: a page that refuses a round (its own minOut) leaves it, so nobody is struck and the rest settle', async () => {
  const w = world({ values: V4 });
  await w.co.tick();
  const pages = [0, 1, 2].map((i) => pageOf(w, i));
  const refuser = pageOf(w, 3, { minOut: 10n ** 30n });
  const res = await drive(w, [...pages, refuser]);
  assert.deepEqual(res.map((r) => r.status), ['settled', 'settled', 'settled', 'out']);
  assert.equal(w.co._strikes.size, 0, 'the refusing page is not struck');
});

test('AUD page C3: the withdraw asks again after a busy answer ("try again in a moment"): the join that landed is left, no strike', async () => {
  const w = world({ values: V4, co: { minOrders: 3 } });
  await w.co.tick();
  const ctl = new AbortController(), base = fetchFor(w.co);
  let busy = 3, joined = null;
  const fetchImpl = async (url, init) => {
    if (/\/join$/.test(url) && /"withdraw":true/.test(init.body) && busy-- > 0) return { status: 400, ok: false, json: async () => ({ error: 'join: try again in a moment' }) };
    if (/\/join$/.test(url) && !/"probe":true/.test(init.body)) { joined = base(url, init).catch((e) => e); await joined; ctl.abort(); throw Object.assign(new Error('aborted'), { name: 'AbortError' }); }
    return base(url, init);
  };
  const res = await pageOf(w, 0, { fetchImpl, signal: ctl.signal, pollMs: 2 });
  assert.equal(res.status, 'out');
  assert.equal(busy, -1, 'asked past the busy answers');
  assert.equal(w.co.publicView().count, 0, 'the join that went in was left');
});

test('AUD page P6: a /sign whose answers are all lost (past the retries, never reaching the coordinator) is signed again; settles, no strike', async () => {
  const w = world({ values: V4 });
  await w.co.tick();
  let lost = 7;
  const base = fetchFor(w.co);
  const f0 = async (url, init = {}) => { if (/\/sign$/.test(url) && lost-- > 0) throw new TypeError('fetch failed'); return base(url, init); };
  const pages = [0, 1, 2, 3].map((i) => pageOf(w, i, i === 0 ? { fetchImpl: f0 } : {}));
  for (let k = 0; k < 400 && w.co.publicView().count < 4; k++) await sleep(5);
  w.clock.ms += 61_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign');
  for (let k = 0; k < 1000 && (w.co._state()?.signed?.size ?? 0) < 4; k++) await sleep(5);
  assert.ok(lost < 0, 'the lost answers were hit');
  assert.equal(w.co._state().signed.size, 4, 'page 0 signed again after its answers were lost');
  await w.co.tick();
  const res = await Promise.all(pages);
  assert.deepEqual(res.map((r) => r.status), ['settled', 'settled', 'settled', 'settled'], JSON.stringify(res.map((r) => r.why)));
  assert.equal(w.co._strikes.size, 0);
});

test('AUD page P14: with checkPool on, a lagging RPC ("not the pool\'s right now") is waited out, not declined', async () => {
  const w = world({ values: V4 });
  await w.co.tick();
  let lag = 2;
  const W = (v) => BigInt(v).toString(16).padStart(64, '0');
  const rpc = async (m) => {
    if (m !== 'eth_call') throw new Error('test: ' + m);
    const r = lag-- > 0 ? { reserveA: w.state.reserves.reserveA + 7n, reserveB: w.state.reserves.reserveB } : w.state.reserves;
    return '0x' + W(1) + W(1) + W(2) + W(r.reserveA) + W(r.reserveB) + W(30) + W(1000);
  };
  const T0 = makeWitnessTrade({ chainId: 31337, pool: POOL, fetchImpl: noNet, rpc });
  const pt = pageTrade(w); T0.readPool = pt.readPool; T0.quoteRelayFees = pt.quoteRelayFees; T0.nullifierSpent = pt.nullifierSpent; T0.orderLanded = pt.orderLanded;
  const p0 = pageOf(w, 0, { trade: T0, checkPool: true });
  const others = [1, 2, 3].map((i) => pageOf(w, i));
  for (let k = 0; k < 400 && w.co.publicView().count < 4; k++) await sleep(5);
  w.clock.ms += 61_000; await w.co.tick();
  for (let k = 0; k < 1000 && (w.co._state()?.signed?.size ?? 0) < 4; k++) await sleep(5);
  assert.ok(lag < 0, 'the lagging read was hit: ' + lag);
  assert.equal(w.co._state().signed.size, 4, 'page 0 signed once its RPC caught up');
  await w.co.tick();
  const res = await Promise.all([p0, ...others]);
  assert.deepEqual(res.map((r) => r.status), ['settled', 'settled', 'settled', 'settled'], JSON.stringify(res.map((r) => r.why)));
  assert.equal(w.co._strikes.size, 0);
});

test('AUD page P4: a lastSigned deadline far in the future is capped at 30 minutes: the page does not wait past it', async () => {
  const w = world({ values: V4 });
  let now = w.clock.chainSecs, reads = 0;
  const chainNow = async () => { if (++reads > 2000) throw new Error('still waiting'); now += 60; return now; };
  const fetchImpl = async (url, init = {}) => {
    const ok = (b) => ({ status: 200, ok: true, json: async () => b });
    if (/\/round$/.test(url)) return ok({ phase: 'sign', roundId: '0x' + 'ab'.repeat(32), fee: '13000', count: 4 });
    if (/\/join$/.test(url)) return ok({ roundId: '0x' + 'ab'.repeat(32), token: 'tk', lastSigned: { pass: 1, deadline: String(now + 10 ** 9) } });
    return ok({ phase: 'out', why: 'gone' });
  };
  const r = await pageOf(w, 0, { fetchImpl, chainNow });
  assert.equal(r.status, 'out');
  assert.ok(reads < 200, `waited ${reads} reads`);
});

test('IMD6 1: a note that stalls pass 1, rejoins and settles in pass 2 keeps its strike (only strikes after the settled pass are taken back)', async () => {
  const w = world({ values: V4, co: { minOrders: 4 } });
  const tokens = await toSign(w);
  await signAll(w, tokens.slice(1), [1, 2, 3]);
  w.clock.ms += 31_000; await w.co.tick(); // note 0 did not sign: struck, dropped; 3 left, back to join
  const o0 = 'owner:' + lc(w.notes[0].owner), s0 = 'source:10.0.0.0';
  assert.equal(w.co._strikeCount(o0), 1); assert.equal(w.co._strikeCount(s0), 1);
  assert.equal(w.co.publicView().phase, 'join');
  const rid = w.co.publicView().roundId;
  const tok0 = (await w.co.join(w.T.orderTicket({ note: w.notes[0], roundId: rid }), { source: '10.0.0.9' })).token; // back, from another network
  w.clock.ms += 61_000; await w.co.tick();
  assert.equal(w.co.publicView().phase, 'sign'); assert.equal(w.co.publicView().pass, 2);
  await signAll(w, [tok0, ...tokens.slice(1)], [0, 1, 2, 3]);
  await w.co.tick();
  assert.equal(w.co.orderView(tok0).phase, 'done', 'pass 2 settled');
  assert.equal(w.co._strikeCount(o0), 1, 'the key keeps the strike for stalling pass 1');
  assert.equal(w.co._strikeCount(s0), 1, 'and so does the network it stalled from');
});

test('IMD6 6: a definite /sign refusal makes the page leave (no strike); Leave pressed while it waits out the deadline still resolves', async () => {
  const w = world({ values: V4 });
  await w.co.tick();
  const base = fetchFor(w.co), ctl = new AbortController();
  let leaves = 0, refused = 0;
  const f0 = async (url, init = {}) => {
    if (/\/sign$/.test(url)) { refused++; return { status: 400, ok: false, json: async () => ({ error: 'order: the output signature did not check' }) }; }
    if (/\/leave$/.test(url)) leaves++;
    return base(url, init);
  };
  const p0 = pageOf(w, 0, { fetchImpl: f0, signal: ctl.signal });
  const others = [1, 2, 3].map((i) => pageOf(w, i));
  for (let k = 0; k < 400 && w.co.publicView().count < 4; k++) await sleep(5);
  w.clock.ms += 61_000; await w.co.tick();
  for (let k = 0; k < 1000 && !leaves; k++) await sleep(5);
  assert.equal(refused, 1); assert.ok(leaves >= 1, 'the refused page left');
  ctl.abort();
  const r0 = await p0; // resolves (not "stopped")
  assert.equal(r0.status, 'out', JSON.stringify(r0));
  const res = await drive(w, others);
  assert.deepEqual(res.map((r) => r.status), ['settled', 'settled', 'settled'], JSON.stringify(res.map((r) => r.why)));
  assert.equal(w.co._strikeCount('owner:' + lc(w.notes[0].owner)), 0, 'not struck');
});

test('IMD6 7: a page whose pool read keeps failing at signing declines after three tries (free) instead of being struck', async () => {
  const w = world({ values: V4 });
  await w.co.tick();
  const t0 = pageTrade(w);
  let calls = 0;
  t0.signOrder = async () => { calls++; throw new Error('rpc: 503 Service Unavailable'); };
  const p0 = pageOf(w, 0, { trade: t0 });
  const others = [1, 2, 3].map((i) => pageOf(w, i));
  const res = await drive(w, [p0, ...others], { stepMs: 5_000, rounds: 80 }); // (a real page has signMs for its three tries)
  assert.equal(calls, 3);
  assert.equal(res[0].status, 'out'); assert.match(res[0].why, /could not read the pool/);
  assert.deepEqual(res.slice(1).map((r) => r.status), ['settled', 'settled', 'settled'], JSON.stringify(res.map((r) => r.why)));
  assert.equal(w.co._strikes.size, 0, 'nobody struck');
});

test('IMD6 14: a kept record whose value is not what its commitment opens to is not counted', async () => {
  const w = world({ values: V4 });
  const tokens = await toSign(w);
  const signed = await signAll(w, tokens, [0, 1, 2, 3]);
  const o = signed[0].outNote;
  const rec = { anchor: w.T.noteAnchor(w.notes[0]), asset: o.asset, value: String(o.value), cx: o.cx, cy: o.cy, leaf: o.leaf };
  assert.ok(w.T.keptNote(WALLETS[0], rec), 'the genuine record');
  const bad = { ...rec, value: String(BigInt(o.value) * 9n) };
  assert.equal(w.T.keptNote(WALLETS[0], bad), null, 'an edited value');
  const events = [{ leaf: o.leaf, leafIndex: 7, memo: '0x' + 'ab'.repeat(169), block: 300 }];
  const h = await w.T.witBalance({ walletPriv: WALLETS[0], events, spent: async () => false, kept: [bad] });
  assert.equal(h.wit.notes.length + h.eth.notes.length, 0);
});

test('Fly: FLY_PROXY=1 reads the client as the entry before Fly\'s own at the end of x-forwarded-for, ignores Fly-Client-IP, and runs only on Fly', async () => {
  const { spawn, spawnSync } = await import('node:child_process');
  const { fileURLToPath } = await import('node:url');
  const file = fileURLToPath(new URL('./coordinator-server.mjs', import.meta.url));
  const base = { ...process.env, RPC: 'http://127.0.0.1:1', RELAY: 'http://127.0.0.1:1' };
  for (const extra of [{ FLY_PROXY: '1' }, { FLY_PROXY: '1', FLY_APP_NAME: 'x', TRUST_PROXY: '1' }]) {
    const r = spawnSync(process.execPath, [file], { env: { ...base, PORT: '0', ...extra }, encoding: 'utf8', timeout: 10_000 });
    assert.equal(r.status, 1); assert.match(r.stderr, /FLY_PROXY=1 runs only inside a Fly Machine/);
  }
  const port = 20000 + Math.floor(Math.random() * 20000);
  const p = spawn(process.execPath, [file], { env: { ...base, PORT: String(port), FLY_PROXY: '1', FLY_APP_NAME: 'x', LOG_SOURCES: '1' } });
  let out = ''; p.stdout.on('data', (d) => { out += d; });
  try {
    for (let k = 0; k < 100 && !/http:\/\//.test(out); k++) await sleep(50);
    const get = (h) => fetch(`http://127.0.0.1:${port}/v1/buy/round`, { headers: h }).then((r) => r.text());
    await get({ 'x-forwarded-for': '6.6.6.6, 203.0.113.7, 66.241.1.1', 'fly-client-ip': '7.7.7.7' }); // a client-made entry first, then Fly's two
    await get({ 'x-forwarded-for': '2001:db8:1:2:3:4:5:6, 66.241.1.1' });
    await get({ 'x-forwarded-for': '6.6.6.6' }); // one entry: not Fly's shape, the socket's own address counts
    for (let k = 0; k < 40 && (out.match(/source /g) || []).length < 3; k++) await sleep(50);
    const seen = [...out.matchAll(/source (\S+)/g)].map((m) => m[1]);
    assert.deepEqual(seen, ['203.0.113.7', '2001:db8:1:2::/64', '127.0.0.1']);
  } finally { p.kill(); }
});
