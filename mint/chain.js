// Minimal JSON-RPC reads, ABI encoding and wallet sends for the mint page (no external libraries).
import { keccak_256, bytesToHex } from './vendor/tacit/vendor/tacit-deps.min.js';

const enc = new TextEncoder();
export const strip = (h) => String(h).replace(/^0x/, '');
export const word = (v) => BigInt(v).toString(16).padStart(64, '0');
export const addrWord = (a) => strip(a).toLowerCase().padStart(64, '0');
export const b32 = (h) => strip(h).toLowerCase().padStart(64, '0');
export const sel = (sig) => bytesToHex(keccak_256(enc.encode(sig))).slice(0, 8);
export const topic = (sig) => '0x' + bytesToHex(keccak_256(enc.encode(sig)));
export const wordAt = (hex, i) => BigInt('0x' + (strip(hex).slice(i * 64, i * 64 + 64) || '0'));
export const addrAt = (hex, i) => '0x' + strip(hex).slice(i * 64 + 24, i * 64 + 64);
export const b32At = (hex, i) => '0x' + strip(hex).slice(i * 64, i * 64 + 64);

/// A provider turning a request away, as opposed to a real answer: for load or plan limits (free public endpoints do), or
/// because it doesn't serve that request at all (old state or old logs behind a key, a pruned node, a short log range, an
/// endpoint that has closed). Another provider may serve it, so the next one is tried; its wording is never shown.
export const BUSY = new RegExp([
  'rate.?limit', 'too many requests', 'paid plan', 'upgrade (to|your)', 'capacity', 'throttl', 'quota', 'request limit',
  'exceeded (the |your )?(daily|monthly|compute|request)',
  'personal token', 'api.?key', 'archive (request|data|state|node|access)', 'pruned', 'missing trie node',
  'insufficient changesets', 'history (is )?(not available|unavailable)', 'state (is )?(not available|unavailable)',
  'block range', 'blocks range', 'limited to \\d', 'no longer available', 'contact sales', 'not (supported|whitelisted|allowed) on this',
].join('|'), 'i');
/// What a person sees when every provider is busy: never a provider's own wording.
export const BUSY_TEXT = 'The network is busy right now. Nothing was lost: try again in a minute.';

/// JSON-RPC reads from `rpc`, falling back to `fallbacks` in turn when one is busy (rate limited, down, unreachable, or
/// refusing that kind of request), which is then skipped for a minute. A real answer (a revert, bad parameters) is never
/// retried elsewhere.
export function makeChain({ rpc, fallbacks = [] }) {
  let id = 0;
  // A site-relative reader ('/api/rpc') only exists for the hosted page; a script run outside a browser skips it.
  const usable = (u) => u && (!u.startsWith('/') || typeof location !== 'undefined');
  const urls = [rpc, ...fallbacks.filter((u) => u !== rpc)].filter(usable);
  const restUntil = new Map();
  async function callAt(url, method, params) {
    let res;
    // A provider that doesn't answer in 20 s counts as busy (one free endpoint hangs on old state instead of refusing).
    const signal = typeof AbortSignal !== 'undefined' && AbortSignal.timeout ? AbortSignal.timeout(20e3) : undefined;
    try { res = await fetch(url, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ jsonrpc: '2.0', id: ++id, method, params }), signal }); }
    catch (e) { throw Object.assign(new Error('unreachable'), { busy: true, cause: e }); }
    // Turned away (rate limited, down, no access, not there) is busy; a real answer comes back 200 (or 400: bad parameters).
    if (res.status === 429 || res.status >= 500 || [401, 403, 404].includes(res.status)) throw Object.assign(new Error(`busy (${res.status})`), { busy: true });
    let j;
    try { j = await res.json(); } catch (e) { throw Object.assign(new Error('unreadable answer'), { busy: true, cause: e }); }
    if (j.error) {
      const e = Object.assign(new Error(j.error.message || 'RPC error'), { data: j.error.data, code: j.error.code });
      if (j.error.data == null && BUSY.test(String(j.error.message))) e.busy = true;
      throw e;
    }
    return j.result;
  }
  async function call(method, params) {
    const now = Date.now();
    const open = urls.filter((u) => !((restUntil.get(u) || 0) > now));
    let last;
    for (const url of open.length ? open : urls) {
      try { return await callAt(url, method, params); }
      catch (e) {
        if (!e.busy) throw e;
        restUntil.set(url, Date.now() + 60e3);
        last = e;
      }
    }
    throw Object.assign(new Error(BUSY_TEXT), { busy: true, cause: last });
  }
  const ethCall = (to, data, from) => call('eth_call', [{ to, data: '0x' + strip(data), ...(from ? { from } : {}) }, 'latest']);
  const read = (to, sig, args = '') => ethCall(to, sel(sig) + args);
  const blockNumber = async () => Number(BigInt(await call('eth_blockNumber', [])));
  const code = (a) => call('eth_getCode', [a, 'latest']);
  async function receipt(hash, { every = 1500, timeout = 15 * 60e3 } = {}) {
    const end = Date.now() + timeout;
    for (;;) {
      const r = await call('eth_getTransactionReceipt', [hash]);
      if (r) { if (r.status !== '0x1') throw new Error('The transaction was mined but reverted.'); return r; }
      if (Date.now() > end) throw new Error('Still waiting for the transaction to be mined.');
      await new Promise((ok) => setTimeout(ok, every));
    }
  }
  /// Many view calls bundled into a few eth_calls through Multicall3: [{ to, sig, args }] → each call's return data (hex),
  /// or null where that call reverted. 200 calls per eth_call, 8 eth_calls at a time. Where Multicall3 can't be used, the
  /// calls go one by one instead (same results).
  async function many(calls, { size = 200, parallel = 8 } = {}) {
    const out = new Array(calls.length).fill(null);
    const starts = [];
    for (let i = 0; i < calls.length; i += size) starts.push(i);
    const one = async (c) => { try { return await read(c.to, c.sig, c.args || ''); } catch { return null; } };
    const group = async (i) => {
      const part = calls.slice(i, i + size);
      let got;
      try { got = decodeAggregate3(await ethCall(MULTICALL3, encodeAggregate3(part.map((c) => ({ to: c.to, data: sel(c.sig) + strip(c.args || '') }))))); }
      catch { got = null; }
      if (!got || got.length !== part.length) got = await Promise.all(part.map(one));
      got.forEach((r, j) => { out[i + j] = r; });
    };
    for (let k = 0; k < starts.length; k += parallel) await Promise.all(starts.slice(k, k + parallel).map(group));
    return out;
  }
  return { call, ethCall, read, many, blockNumber, code, receipt };
}

// Multicall3: the same address on every chain (and so on a local fork of mainnet).
export const MULTICALL3 = '0xcA11bde05977b3631167028862bE2a173976CA11';
const pad32 = (h) => h + '0'.repeat((64 - (h.length % 64)) % 64);
/// aggregate3((address target, bool allowFailure, bytes callData)[]), every call allowed to fail.
export function encodeAggregate3(calls) {
  const tuples = calls.map(({ to, data }) => { const d = strip(data); return addrWord(to) + word(1) + word(0x60) + word(d.length / 2) + pad32(d); });
  let off = tuples.length * 32;
  const heads = tuples.map((t) => { const h = word(off); off += t.length / 2; return h; });
  return sel('aggregate3((address,bool,bytes)[])') + word(0x20) + word(tuples.length) + heads.join('') + tuples.join('');
}
/// aggregate3's (bool success, bytes returnData)[] → each call's return data, or null where it failed.
export function decodeAggregate3(ret) {
  const h = strip(ret), at = (b) => Number(BigInt('0x' + (h.slice(b * 2, b * 2 + 64) || '0')));
  const arr = at(0), n = at(arr), base = arr + 32, out = [];
  for (let i = 0; i < n; i++) {
    const t = base + at(base + i * 32), ok = at(t) === 1, d = t + at(t + 32), len = at(d);
    out.push(ok ? '0x' + h.slice((d + 32) * 2, (d + 32 + len) * 2) : null);
  }
  return out;
}

/// Send a transaction from the connected EIP-1193 wallet after checking it would succeed.
export async function sendFrom(provider, chain, { from, to, data, value = 0n }) {
  const tx = { from, to, data: '0x' + strip(data), ...(value ? { value: '0x' + BigInt(value).toString(16) } : {}) };
  try { await chain.call('eth_call', [tx, 'latest']); }
  catch (e) { throw new Error(`Nothing was sent: it would fail as it stands (${revertReason(e)}).`); }
  const hash = await provider.request({ method: 'eth_sendTransaction', params: [tx] });
  return { hash, receipt: () => chain.receipt(hash) };
}

const ERRORS = {
  // WitnessSale. None of these were mapped, so a failed action on the WITNESS page showed a hex code
  // ("error 0x3b036449"), found pressing Claim during the claim grace on a fork rehearsal.
  [sel('ClaimsNotOpen()')]: 'claims are not open yet', [sel('SaleNotOpen()')]: 'the sale is not open',
  [sel('WalletCapExceeded()')]: 'this wallet is already at its cap', [sel('Underfunded()')]: 'the sale does not hold its WIT yet, so it refuses buys',
  [sel('NotSucceeded()')]: 'the sale has not closed successfully', [sel('NotFailed()')]: 'the sale has not failed, so there is nothing to refund',
  [sel('NothingToClaim()')]: 'there is nothing here for this wallet', [sel('AlreadyDone()')]: 'this was already done',
  [sel('ZeroValue()')]: 'the amount is zero', [sel('NotArtist()')]: 'only the artist can do this',
  [sel('NotWithdrawn()')]: 'the raise has not been withdrawn yet', [sel('TransferFailed()')]: 'a transfer failed',
  [sel('PoolRetired()')]: 'the pool this sale seeds has been retired, so the sale takes no more buys',
  [sel('SaleClosed()')]: 'the sale is closed', [sel('WrongPayment()')]: 'the payment is not the price', [sel('SoldOut()')]: 'sold out',
  [sel('NotHolder()')]: 'not your ticket', [sel('NotYourPiece()')]: 'this wallet does not hold the ticket for this piece',
  [sel('SoldOut()')]: 'sold out', [sel('BadCollateral()')]: 'the backing is not enough LP shares',
  [sel('WaveSoldOut()')]: 'this wave is sold out', [sel('HistoryUnavailable()')]: 'the block history could not be read; try again',
  [sel('NotAWallet()')]: 'tickets are for wallets only: a contract or smart wallet could never mint its piece',
  [sel('AlreadyMinted()')]: 'this ticket\'s piece is already minted', [sel('UnknownTicket()')]: 'there is no such ticket',
  // ArchiveTicketMarket
  [sel('NotListed()')]: 'the ticket isn\'t listed (anymore)', [sel('ListingClosed()')]: 'the listing has closed', [sel('OwnTicket()')]: 'that\'s your own ticket',
  [sel('OfferedElsewhere()')]: 'the seller has offered the ticket to another wallet', [sel('DealOpen()')]: 'someone has already bought it',
  [sel('NotDelivered()')]: 'the buyer doesn\'t hold the ticket', [sel('TooSoon()')]: 'too soon: the wait isn\'t over', [sel('NoDeal()')]: 'no open purchase for this ticket',
  [sel('HeldByBuyer()')]: 'the buyer holds the ticket, so the seller gets paid instead', [sel('OfferedToBuyer()')]: 'the ticket is on offer to the buyer: accept it instead',
  [sel('NoTransfer()')]: 'that block doesn\'t show the ticket going from the seller to the buyer', [sel('BlockBeforeDeal()')]: 'that block is from before the purchase',
  [sel('BlockHashMismatch()')]: 'that block is too old for the chain to check (more than about 27 hours)', [sel('BadProof()')]: 'the proof doesn\'t match the block',
  [sel('NotSeller()')]: 'only the seller can call the sale off', [sel('NotBuyer()')]: 'only the buyer can ask for a refund', [sel('AlreadyAsked()')]: 'a refund is already requested',
  [sel('NotAsked()')]: 'no refund was requested', [sel('BadPrice()')]: 'that price won\'t work', [sel('BadTime()')]: 'that closing time won\'t work',
  // ArchiveChat, ArchiveVote
  [sel('Empty()')]: 'the message is empty', [sel('TooLong()')]: 'the message is too long (500 bytes at most)',
  [sel('Closed()')]: 'the vote has closed', [sel('NoSuchChoice()')]: 'there is no such choice',
};
export function revertReason(e) {
  // A cancelled signature is not a failure, it is the user deciding not to send. Without this, dismissing
  // a wallet popup surfaces raw provider jargon ("MetaMask Tx Signature: User denied...") styled as an
  // error, which reads as "something broke" for the single most common thing a user does.
  const code = e?.code ?? e?.cause?.code ?? e?.error?.code;
  const msg = String(e?.message || e?.cause?.message || '');
  if (code === 4001 || code === 'ACTION_REJECTED' || /user (denied|rejected)|rejected the request/i.test(msg)) {
    return 'Cancelled in your wallet. Nothing was sent.';
  }
  const data = typeof e?.data === 'string' ? e.data : e?.data?.data;
  if (data && data.length >= 10) return ERRORS[strip(data).slice(0, 8)] || `error ${data.slice(0, 10)}`;
  return e?.message || String(e);
}
