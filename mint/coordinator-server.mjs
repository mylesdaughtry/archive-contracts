#!/usr/bin/env node
// The WIT batch coordinator as a small HTTP service: one buy coordinator and one sell coordinator (mint/witness-coordinator.js).
// It holds no key and sends no transaction of its own: it reads the chain, and hands each assembled batch to the relay to
// prove and send. Run it anywhere that stays up during trading (it keeps its state in memory; a restart only means the
// current round starts over, and every signed order it held expires at its deadline).
//
//   RPC=<mainnet rpc> RELAY=https://api.tacit.finance ORIGINS=https://witness.mylesdaughtry.com node mint/coordinator-server.mjs
//
// Env: PORT (8790), BIND (127.0.0.1; put a TLS proxy in front), POOL, MIN_ORDERS (4; 4 or more: the fee is split over
// MIN_ORDERS and a page caps it at 1.5x its own quote for 4, so 3 leaves almost no room for the relay's floor to move), MAX_ORDERS (32), JOIN_MS (120000),
// SIGN_MS (45000), MAX_IMPACT_BPS (1200: a round's price impact cap; 1 to 1400, at least 1% under the page's 1500), RATE_GET / RATE_POST / RATE_JOIN (per address a minute), MAX_PER_SOURCE / MAX_PER_KEY (notes per address /
// per key in a round, 4), ORIGINS (comma list allowed by CORS), SIDES (buy,sell), TRUST_PROXY (1 behind ONE proxy that appends
// the client address, bare or ip:port, as the last x-forwarded-for entry; read only from a loopback peer or one in
// TRUSTED_PROXIES, and refused with a public BIND and no TRUSTED_PROXIES), RATE_GET/POST/JOIN and RATE_TOKEN_GET/POST
// (per minute: per network, and per order token for a page's own order, sign and leave), FLY_PROXY (1 on Fly.io: the client is
// the entry before Fly's own at the end of x-forwarded-for; needs FLY_APP_NAME, not with TRUST_PROXY), LOG_SOURCES (1 logs
// each request's network, to check that reading after a deploy). Every number must be whole.
//
// GET  /v1/:side/round            the round's public state (phase, size, fee; never an order)
// POST /v1/:side/join  {ticket, probe?, withdraw?} → { roundId, token }  (witness-trade orderTicket; probe: only find a note
//   already in; withdraw: the buyer left while this join was out: the token if the note is in, else it can't join this round)
// GET  /v1/:side/order  (header x-order-token)  this buyer's view: the priced round with their own amount, or the result
//                                 (the token never goes in a URL, so it stays out of access logs)
// POST /v1/:side/sign  {token, order}                         (witness-trade signOrder)
// POST /v1/:side/leave {token}
import { isIP } from 'node:net';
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
// every number is a whole number in range, or the coordinator refuses to start (a typo such as JOIN_MS=120_000 is NaN,
// which would switch off the clock, the caps and the rate limits; SIGN_MS=45 would strike every page)
function intEnv(name, def, lo, hi) {
  const raw = env[name];
  if (raw === undefined || raw === '') return def;
  const v = /^\s*\d+\s*$/.test(raw) ? Number(raw.trim()) : NaN;
  if (!(Number.isSafeInteger(v) && v >= lo && v <= hi)) { console.error(`coordinator: ${name} must be a whole number from ${lo} to ${hi} (got ${JSON.stringify(raw)})`); process.exit(1); }
  return v;
}
const opts = { minOrders: intEnv('MIN_ORDERS', 4, 0, 1e9), maxOrders: intEnv('MAX_ORDERS', 32, 1, 48), joinMs: intEnv('JOIN_MS', 120_000, 10_000, 3_600_000), signMs: intEnv('SIGN_MS', 45_000, 10_000, 600_000),
  maxTicketsPerSource: intEnv('MAX_PER_SOURCE', 4, 1, 48), maxTicketsPerOwner: intEnv('MAX_PER_KEY', 4, 1, 48),
  maxImpactBps: intEnv('MAX_IMPACT_BPS', 1200, 0, 1e9) };
// limits coupled to the page's defaults (witness-batch-client): refuse to start with ones no default page can use.
// The round fee is the relay quote split over MIN_ORDERS; a page accepts at most 1.5x its own quote for a batch of 4.
// With 3 the fee sits only a few percent under that cap (the relay's floor moves with gas), so every page could be shut
// out by a small dip; 4 or more keeps the full 50%. A cap at or over the page's 15% gets rounds declined.
if (!(Number.isInteger(opts.minOrders) && opts.minOrders >= 4)) { console.error('coordinator: MIN_ORDERS must be 4 or more (the round fee is quoted for MIN_ORDERS orders and a page caps it at 1.5x its own quote for 4; with 3 a few percent of gas drift shuts every page out)'); process.exit(1); }
if (!(Number.isInteger(opts.maxImpactBps) && opts.maxImpactBps > 0 && opts.maxImpactBps <= 1400)) { console.error('coordinator: MAX_IMPACT_BPS must be 1 to 1400 (at least 1% under the page\'s 1500)'); process.exit(1); }
const coords = Object.fromEntries((env.SIDES || 'buy,sell').split(',').map((side) => [side, makeCoordinator({ trade, records, chain, side, ...opts,
  log: (m) => console.log(`[${new Date().toISOString()}] ${side}: ${m}`) })]));

// light per-address limits a minute (one network can hold several buyers): RATE_GET 240, RATE_POST 60, RATE_JOIN 12
const RATE = { get: intEnv('RATE_GET', 240, 1, 100_000), post: intEnv('RATE_POST', 60, 1, 100_000), join: intEnv('RATE_JOIN', 12, 1, 100_000), tokget: intEnv('RATE_TOKEN_GET', 120, 1, 100_000), tokpost: intEnv('RATE_TOKEN_POST', 30, 1, 100_000) };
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
// (an address with a port, IPv4 "a.b.c.d:port" or "[v6]:port", counts as its address; anything that is not an address
// returns null, and the socket's own address is used)
function sourceOf(ip) {
  let a = String(ip || '').trim();
  const v4port = a.match(/^(\d{1,3}(?:\.\d{1,3}){3}):\d{1,5}$/), v6port = a.match(/^\[([^\]]+)\](?::\d{1,5})?$/);
  if (v4port) a = v4port[1]; else if (v6port) a = v6port[1];
  a = a.replace(/%.*$/, '').replace(/^::ffff:(?=\d+\.)/i, '');
  if (!isIP(a)) return null;
  if (isIP(a) === 4) return a;
  const [head, tail = ''] = a.split('::');
  const h = head ? head.split(':') : [], t = tail ? tail.split(':') : [];
  const full = [...h, ...Array(Math.max(0, 8 - h.length - t.length)).fill('0'), ...t];
  return full.slice(0, 4).map((x) => (x || '0').toLowerCase().replace(/^0+(?=.)/, '')).join(':') + '::/64';
}
// x-forwarded-for is read only from the proxy itself (a loopback peer, or one listed in TRUSTED_PROXIES): with a public
// BIND and no list, any client could name its own address and walk past every cap
const LOOPBACK = /^(127\.|::1$|::ffff:127\.|localhost$)/;
const TRUSTED_PROXIES = (env.TRUSTED_PROXIES || '').split(',').map((x) => x.trim()).filter(Boolean);
const fromProxy = (a) => LOOPBACK.test(String(a || '')) || TRUSTED_PROXIES.includes(String(a || '').replace(/^::ffff:/i, ''));
if (env.TRUST_PROXY === '1' && !LOOPBACK.test(BIND) && !TRUSTED_PROXIES.length) { console.error('coordinator: TRUST_PROXY=1 with a non-loopback BIND lets any client pick its own address; bind to loopback or set TRUSTED_PROXIES'); process.exit(1); }
// On Fly.io (FLY_PROXY=1): Fly's proxy connects from addresses that change, so no list can name it. Its x-forwarded-for
// always ends with the app's own Fly address, and the entry before that is the address Fly accepted the connection
// from: a client can put anything in FRONT of the list, never after what Fly appends. Only inside a Fly Machine
// (FLY_APP_NAME is set by Fly), whose port is reachable only through that proxy; never together with TRUST_PROXY.
const FLY = env.FLY_PROXY === '1';
if (FLY && (!env.FLY_APP_NAME || env.TRUST_PROXY === '1')) { console.error('coordinator: FLY_PROXY=1 runs only inside a Fly Machine (FLY_APP_NAME set) and not with TRUST_PROXY=1'); process.exit(1); }
const flyClient = (xff) => { const l = String(xff || '').split(',').map((x) => x.trim()).filter(Boolean); return l.length >= 2 ? sourceOf(l[l.length - 2]) : null; };
if (!FLY && env.TRUST_PROXY !== '1' && /^(127\.|::1$|localhost$)/.test(BIND)) {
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

// a backstop: nothing a request does may end the process (all state is in memory: a crash resets every round)
process.on('unhandledRejection', (e) => console.log(`[${new Date().toISOString()}] unhandled: ${(e && e.stack) || e}`));

createServer(async (req, res) => {
  const origin = req.headers.origin || '';
  if (req.method === 'OPTIONS') {
    const h = { 'access-control-allow-methods': 'GET, POST', 'access-control-allow-headers': 'content-type, x-order-token', 'access-control-max-age': '600' };
    if (ORIGINS.includes(origin)) Object.assign(h, { 'access-control-allow-origin': origin, vary: 'origin' });
    res.writeHead(204, h); return res.end();
  }
  // trust a proxy's x-forwarded-for only when told one is in front (TRUST_PROXY=1), else anyone could dodge the limits
  const xff = env.TRUST_PROXY === '1' && fromProxy(req.socket.remoteAddress) && req.headers['x-forwarded-for'];
  const ip = (FLY ? flyClient(req.headers['x-forwarded-for']) : xff && sourceOf(String(xff).split(',').pop())) || sourceOf(req.socket.remoteAddress) || 'unknown';
  if (env.LOG_SOURCES === '1') console.log(`[coordinator] ${req.method} ${String(req.url).slice(0, 40)} source ${ip}`); // (to check the address reading after a deploy; off by default)
  const kind = req.method === 'GET' ? 'get' : 'post';
  try {
    // (a request target URL can't parse, e.g. "//x:99999/...", is a 400: never a throw outside this try, which would
    // end the process and every round with it)
    let url;
    try { url = new URL(req.url, 'http://x'); } catch { if (limited(ip, kind, RATE[kind])) return send(res, 429, { error: 'too many requests; slow down' }, origin); return send(res, 400, { error: 'bad request target' }, origin); }
    const m = url.pathname.match(/^\/v1\/(buy|sell)\/(round|join|order|sign|leave)$/);
    const co = m && coords[m[1]], what = m && m[2];
    // a page holding an order token is counted on that token (order, sign, leave), so others on its network (a shared
    // NAT, a /64) can't spend its budget and get it struck for not signing; anything else counts on the network
    const token = String(req.headers['x-order-token'] || '');
    const own = co && ['order', 'sign', 'leave'].includes(what) && token && co.orderView(token).phase !== 'unknown';
    if (own ? limited(`tok:${token}`, kind, RATE[`tok${kind}`]) : limited(ip, kind, RATE[kind])) return send(res, 429, { error: 'too many requests; slow down' }, origin);
    if (!co) return send(res, 404, { error: 'not found' }, origin);
    if (req.method === 'GET' && what === 'round') return send(res, 200, co.publicView(), origin);
    if (req.method === 'GET' && what === 'order') return send(res, 200, co.orderView(String(req.headers['x-order-token'] || '')), origin);
    if (req.method !== 'POST') return send(res, 405, { error: 'method' }, origin);
    // another site's page must not be able to make a visitor's browser join (the visitor's address would take the
    // strikes): only listed origins, and only JSON bodies, which a cross-site form or a no-preflight fetch can't send
    if (origin && !ORIGINS.includes(origin)) return send(res, 403, { error: 'origin not allowed' }, origin);
    if (!/^application\/json\b/i.test(String(req.headers['content-type'] || ''))) return send(res, 415, { error: 'send JSON (content-type: application/json)' }, origin);
    const b = await body(req);
    if (what === 'join') { if (limited(ip, 'join', RATE.join)) return send(res, 429, { error: 'too many joins; slow down' }, origin); return send(res, 200, await co.join(b.ticket, { source: ip, probe: b.probe === true, withdraw: b.withdraw === true }), origin); }
    // (the token counted is the one acted on)
    if ((what === 'sign' || what === 'leave') && token && String(b.token || '') !== token) return send(res, 400, { error: 'the x-order-token header and the body\'s token differ' }, origin);
    if (what === 'sign') return send(res, 200, co.sign(String(b.token || ''), b.order), origin);
    if (what === 'leave') return send(res, 200, co.leave(String(b.token || '')), origin);
    return send(res, 404, { error: 'not found' }, origin);
  } catch (e) {
    try { return send(res, e.code === 413 ? 413 : 400, { error: String(e.message || e).slice(0, 300) }, origin); } catch { res.destroy(); }
  }
}).listen(PORT, BIND, () => console.log(`[coordinator] http://${BIND}:${PORT} sides ${Object.keys(coords).join(', ')}; pool ${POOL}; relay ${env.RELAY}`));

for (const [side, co] of Object.entries(coords)) {
  const loop = async () => { try { await co.tick(); } catch (e) { console.log(`[${new Date().toISOString()}] ${side}: tick error: ${e.message}`); } setTimeout(loop, 2000); };
  loop();
}
