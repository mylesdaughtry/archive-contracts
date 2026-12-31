// Mainnet configuration for the WITNESS (WIT) site. Same shape and safety as the Archive mint config: on a page served
// from localhost / 127.0.0.1 ONLY, any value can be overridden by a URL query parameter of the same name (so the local
// test can point at an anvil fork). The hosted page ignores them, so a link can never swap in another pool or curve.
//
// WIT is a confidential, Tacit-native token: a pool-minted canonical asset (cUSD's own asset class), registered via
// registerMinted. Its market IS a confidential WIT/cETH AMM pool (constant-product = the bonding curve); the pool
// custodies the ETH, the distributor never does. This file points the site at the shared Tacit rails (pool/amm/router)
// plus the WIT-specific pieces: the WitnessCurve distributor, the WIT token, its registered asset id, and the WIT/cETH
// pool id. Those are EMPTY until deploy + seed; the site runs a clean pre-launch state until they are set.
export const MAINNET = {
  chainId: 1,
  // The site's own reader (api/rpc.js): the artist's Alchemy plan, its key kept on the server. Reads only.
  rpc: '/api/rpc',
  rpcFallbacks: ['https://ethereum-rpc.publicnode.com', 'https://rpc.mevblocker.io', 'https://eth.drpc.org', 'https://gateway.tenderly.co/public/mainnet'],

  // ── Shared Tacit rails (contracts/deployments/1.json @ 71237ff) ──
  pool: '0x000000000Ed1eabD231Be41d93b719056F7febFC',
  amm: '0x00000000E36C7EC997CC59DCda9E03673B448119',
  router: '0x000000005dA3E3B73726af3c774Deeb9472D4992',
  // cETH is Tacit's native confidential ETH (underlying 0x0): the other side of the WIT/cETH pool.
  cethAsset: '0x3cba71e1114af183cdeacc6b8457a474d17529fd28704480ca799d0d03126f34',
  relayBase: 'https://api.tacit.finance',
  // The batch coordinator (coordinator-server.mjs): buyers or sellers swap together in one round, one shared relay
  // settle, each paying the round's relay fee from their note. Empty = off: every swap is sent alone from the wallet,
  // as before. Tacit's live relay settled paid batches (buy and sell) on 2026-12-14 (WITNESS-SPEC.md §17.5).
  coordinator: 'https://wit-coordinator.fly.dev',
  // Chainlink ETH/USD (8 decimals): only to show dollar amounts next to ETH. Empty hides them.
  ethUsdFeed: '0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419',

  // ── Opening window (UI only) ──
  // The DEADLINE the mint opens BY, as an ISO 8601 instant (e.g. '2026-12-20T15:00:00Z') or unix seconds.
  // After deploy the contract is dormant; the artist opens it at a RANDOM moment BEFORE this time (set it to
  // the next top of the hour after you deploy), so the exact open block cannot be sniped. No WIT circulates
  // until then, so this is a coordination promise, not an onchain gate. Empty = no clock (the page shows its
  // normal "Opens at launch" copy). The clock hides itself the instant the WIT/cETH pool is actually seeded
  // (marketLive), whenever in the window that happens.
  openTime: '',

  // ── WITNESS (WIT) — set at deploy ──
  // The WitnessCurve distributor (contracts/src/WitnessCurve.sol). Empty = not deployed yet; the site shows pre-launch.
  witnessCurve: '0x1591280011DE4E03Fd4780e0FBb13cF30F9224bc',
  // The WIT canonical ERC20 (contracts/src/Witness.sol), deployed by the distributor. Empty = read witnessCurve.TOKEN()
  // at runtime once the curve is set, or paste it here after deploy.
  witToken: '0xFBA0c16c438153bAf330fB080903e8b34F7f84F9',
  // WIT's registered pool asset id (from registerMinted; the pool's _evmAssetId of the WIT token). Empty = read
  // witnessCurve.ASSET_ID() at runtime once the curve is set (witnessAsset() in the app), or paste it here after deploy.
  witAsset: '0xc55f302823220160c6a5fa345e6e211bc1add2edf30e8a090c63d813d2b9ff39',
  // The confidential WIT/cETH AMM pool id (the market = the curve). Empty = not seeded yet; trading UI stays disabled.
  witPoolId: '0x5980d8247a7f0cb7019b8e2227e3275ebc6c75260c6a32e9632ccd1a7b2b394f',
  // The WIT/cETH pool swap fee: 2% total (feeBps 200). At deploy the pool is created with protocolFeeBps 5000
  // (half the LP fee skimmed), so 1% stays in the LP and 1% is skimmed (0.75% Archive / 0.25% revenue via the manual top-up).
  witFeeBps: 200,
  // Where the page starts reading the pool's note records to find a wallet's private WIT and tETH: the block the
  // WIT curve was deployed in (2026-12-10), before which no WIT note can exist. Reads only.
  witTradeFromBlock: 26602453,
  // The artist's wallet: the only account shown the one-time "Seed the pool" step (the test network shows it to any account).
  artist: '0xa20beb377b1c0326c62D0AF7F5a1a79F1DF54AbC',
  // The backing-weighted airdrop: the onchain merkle root (contracts/deployments/witness-airdrop-15pct.json) and the
  // manifest the site reads to look up a wallet's allocation + proof. Root is shown for verification; the contract holds it.
  airdropRoot: '0x955abdaadfada1b60d5fcaef5c9b39d54cbef50f6d1f719401eddc62ce1851ca',
  airdropManifest: './witness-airdrop.json',

  // ── The backer sale (contracts/src/WitnessSale.sol) ──
  // Empty address = not deployed yet; the Back tab shows a waiting state instead of a buy form.
  // Backers pay saleWitPerEth; the pool is seeded at salePoolRate per raised ETH, so the curve opens
  // 1.25x above what backers paid. These are display copies of the contract's immutables: the UI reads
  // the real values onchain and will say so loudly if they ever disagree.
  witnessSale: '',
  witnessArt: '', // WitnessArt (the 1-of-1). Empty until deployed: the page shows the 90-day preview
  saleWitPerEth: 2500000, // 1 ETH = 2,500,000 WIT for backers
  salePoolRate: 2000000, // the pool is paired at 2,000,000 WIT per raised ETH
  saleSoftCap: '1', // ETH. The launch milestone: crossing it starts the clock
  saleHardCap: '3.3', // ETH. Closes the sale the instant it is reached
  saleWalletCap: '0.25', // ETH per address. 625,000 WIT, about 2.98% of supply

  // ── Fixed facts (shown in copy) ──
  // Distribution at a FULL 3.3 ETH raise (the backer sale replaced the old dust-seed plan):
  //   8,250,000 (39.3%) backers, bought at 2,500,000 per ETH
  //   6,600,000 (31.4%) paired into the WIT/cETH pool at 2,000,000 per raised ETH (the public float)
  //   3,150,000 (15.0%) backing-weighted airdrop to Archive holders
  //   3,000,000 (14.3%) reserve, timelocked 180 days (includes the former 1% founder earmark, withdrawn 2026-12-13)
  //           0 ( 0.0%) artist / team allocation
  // A weaker raise leaves MORE in the reserve, not less, because the reserve is the remainder.
  hardCapWit: 21000000, // 21,000,000 WIT hard cap
  airdropWit: 3150000, // 15% to the 126 backing wallets (deployments/witness-airdrop-15pct.json)
  seedWit: 17850000, // 85% seed = HARD_CAP − airdrop; paired 100% into the LP at deploy (SEED_AMOUNT constructor arg)
  // Airdrop drip: tranches unlock as FDV milestones are hit (artist calls advanceAirdrop(bps)). Scales up —
  // small early, larger later. Published policy, tunable without touching the contract. `bps` = cumulative.
  // net = approx net buying to reach that FDV from the dust seed (cETH = sqrt(k·price)); price = per WIT.
  // Recomputed for the 0.02 cETH launch seed (start ~$0.0000016/WIT, ~$34 FDV). `net` = approx cETH buying to
  // reach each FDV (USD at ETH ~$1,460); the pool is thin at a dust seed, so milestones come on modest volume.
  // `price` = FDV / 21,000,000, independent of the seed.
  airdropDrip: [
    // `net` recomputed for the BACKER-SALE pool (6,600,000 WIT against 3.3 ETH, ~$4,818 depth), not the
    // old dust seed: net = depth * (sqrt(FDV / openFDV) - 1), openFDV ~$15,330. A deeper pool needs more
    // buying to move the same distance, so every one of these went UP by 6-8x. Understating them would
    // have promised milestones far cheaper than they are.
    { fdv: '$250k', pct: 2, bps: 200, net: '$15k', price: '$0.012' },
    { fdv: '$1M', pct: 8, bps: 800, net: '$34k', price: '$0.048' },
    { fdv: '$2.5M', pct: 20, bps: 2000, net: '$57k', price: '$0.119' },
    { fdv: '$5M', pct: 40, bps: 4000, net: '$82k', price: '$0.238' },
    { fdv: '$10M', pct: 65, bps: 6500, net: '$118k', price: '$0.476' },
    { fdv: '$25M', pct: 100, bps: 10000, net: '$190k', price: '$1.19' },
  ],

  // Blocks per log request to start with; a refusal lowers it for the rest of the visit.
  logSpan: 2000,
  explorer: 'https://etherscan.io',
  // "Powered by Archive": the sibling site, linked in the footer.
  archiveSite: 'https://archive.mylesdaughtry.com',
  proofState: '', // local test can force 'open' | 'limited'
  dev: false,
  // LOCAL TEST NETWORK ONLY (a mainnet copy on chain 31337, see dev/devnet.sh). Turns on the test bar at the
  // bottom of the page. Like dev, it is refused unless the rpc is on this computer.
  devnet: false,
  devnetPool: '', // the stand-in market the test art reads
  devnetSnap: '', // the chain snapshot "Reset" returns to
};

// Only a page served from this computer (the local test) takes overrides.
const LOCAL_HOST = /^(127\.0\.0\.1|localhost|\[::1\])$/;

export function loadConfig(
  search = typeof location !== 'undefined' ? location.search : '',
  host = typeof location !== 'undefined' ? location.hostname : '',
) {
  const q = new URLSearchParams(search);
  const cfg = { ...MAINNET };
  if (!LOCAL_HOST.test(host)) return cfg;
  for (const k of Object.keys(cfg)) {
    if (!q.has(k)) continue;
    const v = q.get(k);
    cfg[k] = Array.isArray(MAINNET[k]) ? v.split(',').filter(Boolean) : typeof MAINNET[k] === 'number' ? Number(v) : typeof MAINNET[k] === 'boolean' ? v === '1' || v === 'true' : v;
  }
  // A local test chain never falls back to mainnet providers.
  if (/^https?:\/\/(127\.0\.0\.1|localhost)(:\d+)?\b/.test(cfg.rpc)) {
    if (!q.has('rpcFallbacks')) cfg.rpcFallbacks = [];
  }
  if (cfg.dev && !/^https?:\/\/(127\.0\.0\.1|localhost)(:\d+)?\b/.test(cfg.rpc)) cfg.dev = false;
  if (cfg.devnet && !/^https?:\/\/(127\.0\.0\.1|localhost)(:\d+)?\b/.test(cfg.rpc)) cfg.devnet = false;
  // Nothing on a test network may reach Tacit's real relay: a trade or claim built against a local chain
  // must fail here, not be submitted for real.
  // The local stand-in relay (mint/dev/relay-stub.mjs) is allowed; anything else is replaced by a dead address.
  if (cfg.devnet && !/^https?:\/\/(127\.0\.0\.1|localhost)(:\d+)?\b/.test(cfg.relayBase)) cfg.relayBase = 'http://127.0.0.1:9';
  if (cfg.devnet && cfg.coordinator && !/^https?:\/\/(127\.0\.0\.1|localhost)(:\d+)?\b/.test(cfg.coordinator)) cfg.coordinator = '';
  return cfg;
}
