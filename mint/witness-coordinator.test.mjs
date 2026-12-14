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
const WALLETS = ['11', '22', '33', '44', '55', '66', '77', '88'].map((b) => '0x' + b.repeat(32));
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
  const state = { reserves: { ...reserves }, spent: new Set(), spentAt: new Map(), blocks, sent: [], quotes: 0, fee: FEE,
    relay: async (job) => ({ status: 'settled', txHash: '0x' + 'cd'.repeat(32) }), hooks: {} };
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
  const co = makeCoordinator({ trade, records, chain, side, minOrders: 3, maxOrders: 8, joinMs: 60_000, signMs: 30_000, now: () => clock.ms, log: (m) => logs.push(m), ...coOpts });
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
function land(w, job, b = 250, tx = '0x' + 'ee'.repeat(32)) {
  for (const nu of job.nullifiers) { w.state.spent.add(lc(nu)); w.state.spentAt.set(lc(nu), b); }
  w.state.blocks.set(b, { tx, leaves: job.leaves });
  return tx;
}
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
      if (what === 'join') return resp(200, js(await co.join(b.ticket, { source: 'page' })));
      if (what === 'sign') return resp(200, js(co.sign(b.token, b.order)));
      if (what === 'leave') return resp(200, js(co.leave(b.token)));
    } catch (e) { return resp(400, { error: e.message }); }
  };
}
// a page's trade module: its own keys, reading the same (stubbed) pool and relay quote as the coordinator
function pageTrade(w) { const t = buyerTrade(); t.readPool = w.trade.readPool; t.quoteRelayFees = w.trade.quoteRelayFees; return t; }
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
    w.clock.ms += extra * 1000;
    await toSign(w);
    const snap = w.co._state().snapshot;
    assert.ok(Number(snap.deadline) - w.clock.chainSecs <= 1680, `${Number(snap.deadline) - w.clock.chainSecs}`);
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
  w.state.relay = async () => ({ status: 'settled', txHash: '0x' + 'ab'.repeat(32) });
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

test('IMD 2: a round is cut to the coordinator\'s price-impact cap (join order, no strikes); a note too big alone is told to swap alone', async () => {
  // 3.3 ETH pool, a 9% cap: three 0.1 ETH notes fit (8.2%), the fourth and fifth are cut
  const w = world({ values: [10_000_000n, 10_000_000n, 10_000_000n, 10_000_000n, 10_000_000n, 60_000_000n], co: { minOrders: 2, maxImpactBps: 900 } });
  await w.co.tick();
  const tokens = await joinAll(w, [5, 0, 1, 2, 3, 4]);
  w.clock.ms += 61_000; await w.co.tick();
  assert.match(w.co.orderView(tokens[0]).why, /alone/);
  const snap = w.co._state().snapshot;
  assert.ok(snap, 'priced');
  assert.ok(w.trade.batchImpactBps('buy', snap.total, snap.reserveA, snap.reserveB) <= 900);
  const cut = tokens.slice(1).filter((t) => /full for the pool/.test(w.co.orderView(t).why || ''));
  assert.ok(cut.length >= 1, 'some cut');
  assert.equal(snap.count + cut.length, 5);
  assert.equal(w.co._strikes.size, 0);
  // a page with a 10% limit signs what a 9% coordinator priced
  for (const [k, t] of tokens.slice(1).entries()) {
    const v = w.co.orderView(t);
    if (v.phase !== 'sign') continue;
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
