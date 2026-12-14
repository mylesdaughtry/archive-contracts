#!/usr/bin/env node
// The WIT batch coordinator as a small HTTP service: one buy coordinator and one sell coordinator (mint/witness-coordinator.js).
// It holds no key and sends no transaction of its own: it reads the chain, and hands each assembled batch to the relay to
// prove and send. Run it anywhere that stays up during trading (it keeps its state in memory; a restart only means the
// current round starts over, and every signed order it held expires at its deadline).
//
//   RPC=<mainnet rpc> RELAY=https://api.tacit.finance ORIGINS=https://witness.mylesdaughtry.com node mint/coordinator-server.mjs
//
// Env: PORT (8790), BIND (127.0.0.1; put a TLS proxy in front), POOL, MIN_ORDERS (4; 3 or more, or no default page can
// join: the fee is split over MIN_ORDERS and a page caps it at 1.5x its own quote for 4), MAX_ORDERS (32), JOIN_MS (120000),
// SIGN_MS (45000), MAX_IMPACT_BPS (1200: a round's price impact cap; 1 to 1400, at least 1% under the page's 1500), RATE_GET / RATE_POST / RATE_JOIN (per address a minute), MAX_PER_SOURCE / MAX_PER_KEY (notes per address /
// per key in a round, 4), ORIGINS (comma list allowed by CORS), SIDES (buy,sell), TRUST_PROXY (1 behind a proxy that sets
// x-forwarded-for).
//
// GET  /v1/:side/round            the round's public state (phase, size, fee; never an order)
// POST /v1/:side/join  {ticket, probe?, withdraw?} → { roundId, token }  (witness-trade orderTicket; probe: only find a note
//   already in; withdraw: the buyer left while this join was out: the token if the note is in, else it can't join this round)
// GET  /v1/:side/order  (header x-order-token)  this buyer's view: the priced round with their own amount, or the result
//                                 (the token never goes in a URL, so it stays out of access logs)
// POST /v1/:side/sign  {token, order}                         (witness-trade signOrder)
// POST /v1/:side/leave {token}
import { createServer } from 'node:http';
import { makeWitnessTrade } from './witness-trade.js';
import { makeCoordinator } from './witness-coordinator.js';
import { makeChain } from './chain.js';
import { makePoolRecords } from './pool-records.js';

const env = process.env;
const PORT = Number(env.PORT || 8790), BIND = env.BIND || '127.0.0.1';
const POOL = env.POOL || '0x000000000Ed1eabD231Be41d93b719056F7febFC';
if (!env.RPC || !env.RELAY) { console.error('coordinator: set RPC and RELAY'); process.exit(1); }
const ORIGINS = (env.ORIGINS || '').split(',').map((s) => s.trim()).filter(Boolean);
const chain = makeChain({ rpc: env.RPC });
const records = makePoolRecords({ pool: POOL, chain });
const trade = makeWitnessTrade({ pool: POOL, rpc: env.RPC, relayBase: env.RELAY, bindChainId: 1 });
const opts = { minOrders: Number(env.MIN_ORDERS || 4), maxOrders: Number(env.MAX_ORDERS || 32), joinMs: Number(env.JOIN_MS || 120_000), signMs: Number(env.SIGN_MS || 45_000),
  maxTicketsPerSource: Number(env.MAX_PER_SOURCE || 4), maxTicketsPerOwner: Number(env.MAX_PER_KEY || 4),
  maxImpactBps: Number(env.MAX_IMPACT_BPS || 1200) };
// limits coupled to the page's defaults (witness-batch-client): refuse to start with ones no default page can use.
// The round fee is the relay quote split over MIN_ORDERS; a page accepts at most 1.5x its own quote for a batch of 4,
// so MIN_ORDERS 2 or 1 (2x, 4x) would be refused by every page. A cap at or over the page's 15% gets rounds declined.
if (!(Number.isInteger(opts.minOrders) && opts.minOrders >= 3)) { console.error('coordinator: MIN_ORDERS must be 3 or more (the page refuses a fee above 1.5x its own quote for 4 orders)'); process.exit(1); }
if (!(Number.isInteger(opts.maxImpactBps) && opts.maxImpactBps > 0 && opts.maxImpactBps <= 1400)) { console.error('coordinator: MAX_IMPACT_BPS must be 1 to 1400 (at least 1% under the page\'s 1500)'); process.exit(1); }
const coords = Object.fromEntries((env.SIDES || 'buy,sell').split(',').map((side) => [side, makeCoordinator({ trade, records, chain, side, ...opts,
  log: (m) => console.log(`[${new Date().toISOString()}] ${side}: ${m}`) })]));

// light per-address limits a minute (one network can hold several buyers): RATE_GET 240, RATE_POST 60, RATE_JOIN 12
const RATE = { get: Number(env.RATE_GET || 240), post: Number(env.RATE_POST || 60), join: Number(env.RATE_JOIN || 12) };
// one counter per address and kind per minute (a fixed window): constant memory per address, however fast it sends
const hits = new Map();
function limited(ip, kind, max) {
  const k = `${ip}|${kind}`, t = Date.now();
  let h = hits.get(k);
  if (!h || t - h.start >= 60_000) { h = { start: t, n: 0 }; hits.set(k, h); }
  h.n += 1;
  if (hits.size > 100_000) for (const key of hits.keys()) { hits.delete(key); if (hits.size <= 50_000) break; } // a flood of addresses
  return h.n > max;
}
setInterval(() => { const t = Date.now(); for (const [k, h] of hits) if (t - h.start >= 60_000) hits.delete(k); }, 60_000).unref();

// The client's network for caps and strikes: an IPv4 address, or an IPv6 address's /64 (one home or server gets a
// whole /64, so a full IPv6 address would let one client rotate past every cap).
function sourceOf(ip) {
  const a = ip.replace(/^::ffff:/i, '');
  if (!a.includes(':')) return a;
  const [head, tail = ''] = a.split('::');
  const h = head ? head.split(':') : [], t = tail ? tail.split(':') : [];
  const full = [...h, ...Array(Math.max(0, 8 - h.length - t.length)).fill('0'), ...t];
  return full.slice(0, 4).map((x) => (x || '0').toLowerCase().replace(/^0+(?=.)/, '')).join(':') + '::/64';
}
if (env.TRUST_PROXY !== '1' && /^(127\.|::1$|localhost$)/.test(BIND)) {
  console.warn('[coordinator] WARNING: bound to loopback without TRUST_PROXY=1. Behind a proxy every client then counts as ONE network:');
  console.warn('[coordinator]          one shared ticket cap, and one client\'s strikes ban everyone. Set TRUST_PROXY=1 behind a proxy that sets x-forwarded-for.');
}

const json = (v) => JSON.stringify(v, (_, x) => (typeof x === 'bigint' ? x.toString() : x));
function send(res, code, body, origin) {
  const h = { 'content-type': 'application/json', 'cache-control': 'no-store' };
  if (origin && ORIGINS.includes(origin)) Object.assign(h, { 'access-control-allow-origin': origin, vary: 'origin' });
  res.writeHead(code, h); res.end(json(body));
}
async function body(req) {
  let n = 0; const parts = [];
  for await (const c of req) { n += c.length; if (n > 64 * 1024) throw Object.assign(new Error('body too large'), { code: 413 }); parts.push(c); }
  return JSON.parse(Buffer.concat(parts).toString('utf8') || '{}');
}

createServer(async (req, res) => {
  const origin = req.headers.origin || '';
  if (req.method === 'OPTIONS') {
    const h = { 'access-control-allow-methods': 'GET, POST', 'access-control-allow-headers': 'content-type, x-order-token', 'access-control-max-age': '600' };
    if (ORIGINS.includes(origin)) Object.assign(h, { 'access-control-allow-origin': origin, vary: 'origin' });
    res.writeHead(204, h); return res.end();
  }
  // trust a proxy's x-forwarded-for only when told one is in front (TRUST_PROXY=1), else anyone could dodge the limits
  const ip = sourceOf(String((env.TRUST_PROXY === '1' && req.headers['x-forwarded-for']) || req.socket.remoteAddress || '').split(',').pop().trim());
  if (limited(ip, req.method === 'GET' ? 'get' : 'post', req.method === 'GET' ? RATE.get : RATE.post)) return send(res, 429, { error: 'too many requests; slow down' }, origin);
  const url = new URL(req.url, 'http://x');
  const m = url.pathname.match(/^\/v1\/(buy|sell)\/(round|join|order|sign|leave)$/);
  if (!m || !coords[m[1]]) return send(res, 404, { error: 'not found' }, origin);
  const co = coords[m[1]], what = m[2];
  try {
    if (req.method === 'GET' && what === 'round') return send(res, 200, co.publicView(), origin);
    if (req.method === 'GET' && what === 'order') return send(res, 200, co.orderView(String(req.headers['x-order-token'] || '')), origin);
    if (req.method !== 'POST') return send(res, 405, { error: 'method' }, origin);
    // another site's page must not be able to make a visitor's browser join (the visitor's address would take the
    // strikes): only listed origins, and only JSON bodies, which a cross-site form or a no-preflight fetch can't send
    if (origin && !ORIGINS.includes(origin)) return send(res, 403, { error: 'origin not allowed' }, origin);
    if (!/^application\/json\b/i.test(String(req.headers['content-type'] || ''))) return send(res, 415, { error: 'send JSON (content-type: application/json)' }, origin);
    const b = await body(req);
    if (what === 'join') { if (limited(ip, 'join', RATE.join)) return send(res, 429, { error: 'too many joins; slow down' }, origin); return send(res, 200, await co.join(b.ticket, { source: ip, probe: b.probe === true, withdraw: b.withdraw === true }), origin); }
    if (what === 'sign') return send(res, 200, co.sign(String(b.token || ''), b.order), origin);
    if (what === 'leave') return send(res, 200, co.leave(String(b.token || '')), origin);
    return send(res, 404, { error: 'not found' }, origin);
  } catch (e) {
    return send(res, e.code === 413 ? 413 : 400, { error: String(e.message || e).slice(0, 300) }, origin);
  }
}).listen(PORT, BIND, () => console.log(`[coordinator] http://${BIND}:${PORT} sides ${Object.keys(coords).join(', ')}; pool ${POOL}; relay ${env.RELAY}`));

for (const [side, co] of Object.entries(coords)) {
  const loop = async () => { try { await co.tick(); } catch (e) { console.log(`[${new Date().toISOString()}] ${side}: tick error: ${e.message}`); } setTimeout(loop, 2000); };
  loop();
}
