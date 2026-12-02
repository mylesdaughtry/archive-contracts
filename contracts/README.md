# Shielded Edition — private-ownership NFTs on Tacit

A 1-of-1 (or fixed edition) whose art is public on Ethereum and whose ownership lives as a private note inside Tacit's
ConfidentialPool. It uses Tacit's "controller" extension point: any contract can be a controller, the pool gives it
its own private asset (`keccak256("tacit-cdp-debt-v1" ‖ controller)`), and calls it on every mint and redeem.

- **Mint**: lock collateral (e.g. 0.01 ETH) in a position, receive the edition unit as a private note.
- **Hold / send / sell**: an ordinary shielded note. Owner, transfers and private-trade prices are hidden.
- **Redeem**: burn the unit, get the collateral back (optionally only within a window).

## Archive: liquidity-backed 1-of-1s (`ArchiveEdition`)

An Archive is minted against **LP-share notes** of one Tacit AMM pool (the live TAC/cETH 0.30% pool) instead of plain
ETH. Swap fees stay in the pool's reserves, so the locked shares keep earning; whoever redeems gets back shares worth
more.

The art grows from fees earned, not price: `feeIndex = sqrt(reserveA · reserveB) / totalShares` rises only when value
stays in the reserves. The contract snapshots it at mint; `growthBps(position)` and `filesEarned(position)` (seed file
+ one per `BPS_PER_FILE`, capped at `MAX_FILES`) drive the renderer. `backing(position)` reports the backing now and the
earned slice.

**The series is 512 pieces, each its own 1-of-1 contract** (`MAX_SUPPLY = 1`, so each piece has its own private asset).

- `SEED` (N° 001–512, never 0) seeds the piece's archivist, so N° 058 always looks like N° 058.
- `position()`, `files()` and `earnedBps()` answer "how is this piece doing?" without looking up an id first. They
  read 0 before mint and after redeem.
- `tokenURI()` is live: the image is drawn by the shared `RENDERER` from `(SEED, files(), earnedBps())`, with the
  number, files, volumes bound, earnings and status (Unminted / Held / Redeemed) as attributes. Editions
  (`MAX_SUPPLY > 1`) keep the fixed deploy-time metadata.
- `ArchiveFactory.createSeries(config, seeds, name, description)` deploys many pieces in one transaction, salted by
  seed, so every piece's address (and private asset id) is known before deploy. Seeds are unique per artist
  (`SeedTaken`), and `archiveOf(artist, seed)` finds a piece by number.

### The paid, random mint (`ArchiveSale`)

Every piece points at one `ArchiveSale` and accepts a mint only from the wallet holding its ticket:

1. **Buy.** A collector pays the artist's `price` and gets a ticket. The ETH is the artist's (`withdraw`).
2. **Draw.** Once the block after the purchase exists, its hash draws a random number not yet drawn (a lazy
   Fisher–Yates over 1–512, in purchase order). The buyer can't know or choose it when buying (the builder of that block
   could steer it; see AUDIT.md, known limits). Anyone can call
   `draw`; each `buy` and each new wave (`setWaveCap`) also draw older pending tickets. A ticket's number is fixed once its
   deciding block exists, however late the draw: the hash comes from the EVM for 256 blocks, then from EIP-2935's
   history contract for 8191 (~27 h). Only a ticket nobody draws for longer gets a fixed fallback number, never a fresh
   roll, so nobody can re-roll by waiting. Tickets are for wallets only (`buy` needs `msg.sender == tx.origin`), since
   the mint is checked against `tx.origin`.
3. **Mint, one proof, one transaction.** The collector's page asks Tacit's relay to prove a `wrapcdpmint`
   (OP_WRAP_CDP_MINT): it locks a pending LP-share deposit behind the drawn piece and mints the piece in one settle.
   The proof can be made before the deposit exists (the deposit id is fixed by lp-share id, shares and commit), so the
   collector then sends one transaction: add liquidity, `shieldShares(poolId, shares, commit)`, `settle`. The piece
   checks `tx.origin` is its ticket holder (`ArchiveSale.mayMint`); anyone else's settle reverts `NotYourPiece`.

Why `wrapcdpmint` and not a plain `cdpmint`: Tacit's relay refuses to prove a plain `cdpmint` whose collateral isn't
cBTC (`worker-relay/src/lib/cdp-precheck.js`, built for its own cUSD engine); it doesn't gate `wrapcdpmint`. Tacit's
pinned proof program accepts a `wrapcdpmint` with LP-share collateral for an Archive (`test/ArchiveWrapMint.t.sol`).
Tickets can be handed on before the piece is minted, in two steps: the holder offers (`transferTicket`) and the
receiver accepts from its own wallet (`acceptTicket`, `msg.sender == tx.origin`), so a ticket never lands on an address
that couldn't mint. The sale starts closed at price 0; the artist
sets the price and opens it.

**Waves.** `waveCap` (artist-only `setWaveCap`) is how many tickets may be sold so far; `buy` past it reverts
`WaveSoldOut`, and `waveRemaining()` says what's left. The artist raises it wave by wave (it can't go below what's
sold or above `SIZE`; 0 lifts it). The series uses waves of 128 a day so mints stay within the ~150 free proofs a day
Tacit's relay makes for all its users.

### The series token (`ArchiveToken`)

A public ERC-20 (solady) with a trading tax, minted in the **same settle** as the piece: right after `mayMint` says yes, the piece
calls `ArchiveSale.onPieceMinted(tx.origin, shares)`, which records the mint (once per piece; anything that isn't a
genuine piece of this series gets `NotPiece`) and, if the artist linked a token, calls `ArchiveToken.reward`:

- the minter gets `PER_MINIMUM × min(shares, MAX_SHARES) / minimum shares`: 10,000 tokens at the minimum backing, more
  for more, counted up to `MAX_SHARES` (9.25B shares ≈ 5 ETH on December 1: up to 10M tokens, plus 2.5M reserve), because tokens stay with the minter after
  a redeem and an uncapped reward would pay for "back 100 ETH, take the tokens, redeem";
- `RESERVE` (the artist) gets `RESERVE_BPS` (25%) more, to pair with ETH when the pool opens.

Only the sale can mint, and the sale links a token once and only before the first mint (`setToken`, artist-only; it
accepts only an `ArchiveToken` whose `SALE` is this sale, since a wrong link could never be undone).

**Trading and the tax.** The token makes its Uniswap V2 ARCHV/WETH pair when it's deployed (`PAIR`; it adopts the pair if someone created it
first). The owner adds the first liquidity with `seedLiquidity` (ARCHV and ETH into the pool, LP minted to the owner,
in one call). Nothing trades
until the owner (the artist) adds the first liquidity and calls `launch()`, which refuses until the pool is seeded. Only trades with `PAIR` are taxed (out of
it = buy, into it = sell); wallet transfers never are. From launch: sells 90%, 10 points less each minute, 10% from
minute 8; buys 20%, then 10% from minute 1; both 10% until 24 hours, then 4% for good (`taxBps`). Every tax splits
1.5 / 2.25 / 0.25 of 4: 56.25% burned at once; 37.5% (holders) and 6.25% (`TEAM`) kept as ARCHV and sold for ETH on
later sells, in batches of at most 0.2% of supply once 0.01% has built up (`_swapBack`; a failed swap never blocks the
sell). Holders' ETH is queued and shared pro rata over the balances held at the first token movement or claim in a later
block, before that movement (so a flash loan or a sandwich earns nothing), over every balance except the pool's and the
contract's, and only once at least 1 ARCHV can earn it; it's taken with `claim()`. Anyone can add ETH for holders with
`distribute()`, and `payTeam()` sends the team's. The swap-back runs at most once a block and only on a sell of at
least 0.01% of supply.
The owner can only launch (once), exempt addresses from the tax (never the pool; e.g. a community liquidity pot), and
renounce after launch; rates, split and pool are fixed in code. There is no pause. ARCHV can also be listed and traded
on Tacit (anyone can register it and open a pool there); those trades pay no ARCHV tax, by decision (December 1). The minter is the ticket holder, whom the sale already makes public, so the token adds
no privacy leak; later owners of the piece get nothing from it.

### The board (`ArchiveBoard`)

Owners are private, so a buyer can't find who holds a piece to ask. `ArchiveBoard` is the series' public notice board:
`post(number, kind, data)` records who posted what about which number, as a log, and nothing else. Kinds: `KEY` (a
piece's redeem key, published so bids can be filled), `ASK` (a holder's offer at a price, the same payload as a private
offer link), `REPLY` (a buyer's countersigned answer to an ask), `BID` (a buyer's funded, presigned standing bid, Tacit's
OP_BID), `WITHDRAW` (takes down the sender's own earlier posts). It holds no ETH or tokens, has no storage and no owner,
and checks only that the number is in the series (`SALE.SIZE()`), the kind is known and the payload is at most 4 KB. It
can't move, block or delay anything: trades settle in Tacit's pool. The mint page treats every post as untrusted and
checks it against the chain before showing it. Publishing a redeem key is safe because the key can't act alone: the
piece refuses liquidation and top-ups, and a redeem must burn the piece's note.

## Files

| | |
|---|---|
| `src/ShieldedEdition.sol` | The controller: supply cap, collateral price, redeem window, optional minter gate, on-chain SVG + `tokenURI()`, never liquidatable. |
| `src/ShieldedEditionFactory.sol` | Deploys one edition per artwork at a CREATE2 address. |
| `src/ArchiveEdition.sol` | Liquidity-backed 1-of-1: LP-share collateral, fee-index snapshot, `SEED`, growth / files / backing views, live `tokenURI()`. |
| `src/ArchiveToken.sol` | The series token: ERC-20 minted through the sale at each mint, scaled by backing up to a cap, plus the artist's reserve; its Uniswap V2 pool, launch, trading tax and ETH for holders. |
| `test/ArchiveToken.t.sol` | The token's minting: amounts, the cap, the reserve, once per piece, only the sale mints, linked once before any mint. |
| `test/ArchiveTokenTax.t.sol` | 12 tests: the tax schedule minute by minute, nothing trades before launch, the split and burn, the kept tax sold for ETH (6 : 1 holders : team), pro-rata claims across transfers (shared out a block late), a failed swap never blocks a sell, the owner's powers. |
| `test/ArchiveTokenAudit3.t.sol` | The third review's token fixes: a balance held within one block earns no ETH; one swap-back a block, never on a tiny sell; no transfers to address(0); stray router ETH refused; ETH waits while too few tokens can earn it. |
| `test/audit3/` | The third review's three proofs, as its auditors wrote them (each failed on `8a7cf7d` and passes now). |
| `src/ArchiveFactory.sol` | Deploys Archives one at a time or as a series; unique seeds per artist; one shared renderer. |
| `src/ArchiveSale.sol` | The paid, random mint: tickets, the block-hash draw, and `mayMint` for each piece's gate. |
| `src/ArchiveRenderer.sol` | On-chain port of `art/render-archive.mjs`: draws a piece's token image from (seed, files, earned). Deployed once for the whole series. |
| `src/ArchiveBoard.sol` | The series' public notice board (listings, bids, replies, published redeem keys): a log only; holds nothing. |
| `test/ArchiveBoard.t.sol` | 7 tests: a post's log, every kind, numbers outside the series and unknown kinds refused, the size limit, no value and no storage, a fuzz of all three. |
| `test/ShieldedEditionPool.t.sol` | 20 tests against Tacit's real `ConfidentialPool` source. |
| `test/ShieldedEditionGuest.t.sol` | 3 tests that settle the output of Tacit's real proof program. |
| `test/ArchiveLiquidity.t.sol` | 11 tests on the real pool + Tacit's real public AMM (real liquidity, swaps and fees). |
| `test/ArchiveGuest.t.sol` | An LP-backed mint executed by Tacit's real proof program, settled, then grown by real trades. |
| `test/ArchiveSeries.t.sol` | 8 tests: seeds, unique numbering, `createSeries` addresses, 1-of-1 views, live `tokenURI()`. |
| `test/ArchiveSale.t.sol` | 22 tests: payment, sell-out, waves, the draw (timing, every number once, late draws keep their number, the fallback, a failed history read), wallets only, only the ticket holder mints, ticket hand-on, look-alike pieces refused, payout. |
| `test/ArchiveWrapMint.t.sol` | The mint page's path with Tacit's real proof program: buy, draw, shield, then ONE `wrapcdpmint` settle mints the piece. |
| `test/ArchiveLifecycle.t.sol` | The rest of a piece's life with the real proof program: transfer, sale, gift, redeem (`fixtures/lifecycle_*`). |
| `test/ArchiveRenderer.t.sol` | Renderer parity with the JS art (a 12-seed sample; all 512 with `RENDERER_PARITY_ALL=true`), SVG bytes, gas, size. |
| `test/fork/ArchiveMainnetFork.t.sol` | 13 tests on a fork of Ethereum mainnet: Tacit's deployed pool and AMM, the live TAC/cETH pool. |
| `fixtures/` | Mint inputs built with Tacit's dapp code, and the proof program's public output for each. `fork_*` is bound to the live pool. `renderer_parity.json` is what the JS art draws for every seed. |
| `tools/gen-renderer-parity.mjs` | Regenerates `renderer_parity.json` from `../art/render-archive.mjs` (run from `contracts/`, ~50 s). |
| `tools/gen-*-mint-fixture.mjs` | Fixture generators. Copy into the Tacit repo's `tests/` folder and run there (they import `../dapp`, `../node_modules`). |
| `tools/gen-archive-wrap-mint-fixture.mjs` | Builds a `wrapcdpmint` for a piece (deterministic keys) and the `depositCommit` to shield with. |
| `tools/guest-exec/` | Executes (does not prove) Tacit's pinned proof program and writes its public output: `guest-exec` for `cdpmint`, `wrap_mint` for `wrapcdpmint`, and `wrap`, `transfer`, `otc`, `stealth_lock`, `stealth_claim`, `cdp_close` (copied from Tacit's harnesses with the proving tail replaced). |
| `tools/gen-archive-lifecycle-fixtures.mjs` | Builds the transfer → sale → gift → redeem witnesses from the mint fixture's keys, replaying the pool's trees. |
| `tools/feeindex-history.mjs` | Samples the live TAC/cETH fee index once a day since the pool was created. Output: `../analysis/`. |
| `script/DeployArchive.s.sol` | Deploys the renderer, the factory, the sale and the 512 pieces. Resumable; see **Deploying** below. |
| `build/` | ABIs (`build/abi/`) and creation/runtime bytecode with compiler settings (`build/bytecode/`). |
| `deployments/` | Where the deploy script records every piece's seed, address, asset id and constructor arguments. |

## Setup

The dependencies are copied into `lib/` (see `lib/README.md`), so a plain clone builds:

```
lib/forge-std   github.com/foundry-rs/forge-std @ 15b2df92a0             src/
lib/solady      github.com/Vectorized/solady    @ ca783f2414 (v0.1.27)   src/
lib/tacit       github.com/z0r0z/tacit          @ 71237ffffe             the contracts/ files the build reads
```

solc 0.8.36 (forge downloads it on the first build).

```
forge test                                                   # 126 pass; 16 full-parity tests skip
RENDERER_PARITY_ALL=true forge test --match-path test/ArchiveRenderer.t.sol                       # 21 pass, ~3 min
MAINNET_RPC_URL=<archive RPC> forge test --match-path 'test/fork/*' -vv   # 17 pass
```

The fork is pinned to block 26,529,800 (`FORK_BLOCK` overrides it), so the RPC must serve historical state.
`https://eth.drpc.org` does, with no key. `ethereum-rpc.publicnode.com` refuses historical state without a token.
The series-deploy test deploys all 512 pieces in one test (~1.1B gas), which `foundry.toml`'s `gas_limit` allows.

### Regenerating a proof-program fixture

An Archive's address is part of what the proof program commits to, so any change to `ArchiveEdition`, its constructor
arguments or the test setup moves the address and the fixture must be rebuilt:

1. The generator only needs `@noble/hashes@1.8.0` and `@noble/secp256k1@2.3.0` (Tacit's lockfile versions). Install
   them in their own folder (`upstream/tacit-node`: `npm init -y && npm i --ignore-scripts <both>`), clone Tacit at
   `71237ff` to `upstream/tacit-repo`, symlink its `node_modules` to `../tacit-node/node_modules`, and copy the
   generator into `upstream/tacit-repo/tests/`. (`upstream/` is git-ignored.)
2. `CONTROLLER=<archive address> COLL_ASSET=<lpShareId> [CHAIN_BINDING=…] [COLL_VALUE=…] OUT=<fixtures/…_op.json> node <generator>`
3. `cd tools/guest-exec && cargo build --release` (needs `protoc`), then
   `OP_FILE=<…_op.json> PV_OUT=<…_pv.hex> ./target/release/guest-exec`.

The pipeline reproduces the shipped Shielded Edition fixture byte for byte (1,120,555 cycles).

The lifecycle fixtures follow the wrap-mint fixture (same piece, same keys): print the inputs with
`forge test --match-test test_lifecycle_inputs -vv`, run `tools/gen-archive-lifecycle-fixtures.mjs` the same way with
those values and `OUT_DIR=<contracts/fixtures>`, then for each step
`OP_FILE=fixtures/lifecycle_<step>_op.json PV_OUT=fixtures/lifecycle_<step>_pv.hex ./target/release/<runner>` with
`1_wrap`→`wrap`, `2_transfer`→`transfer`, `3_sale`→`otc`, `4_gift_lock`→`stealth_lock`, `5_gift_claim`→`stealth_claim`,
`6_redeem`→`cdp_close`.

## Deploying

`script/DeployArchive.s.sol` deploys one `ArchiveRenderer`, one `ArchiveFactory`, the `ArchiveSale` and the
`ArchiveToken` at CREATE2 addresses (so every piece's address and private asset id are known in advance), links the
token to the sale, deploys the `ArchiveBoard` (`USE_BOARD`, on by default), then deploys pieces N° 001–512 with
`createSeries`.

- **Two settings have no default** because they can never change once a piece exists: `SHARES_PER_PIECE` (the
  minimum LP shares behind each piece) and `BPS_PER_FILE` (fee growth per new file). On November 30, 20M TAC/cETH
  shares were worth about 0.0057 ETH + 8.35 TAC (≈ 0.01 ETH); the script prints what the value you pick is worth.
- **The sale:** deployed with the series (`USE_SALE=true` by default) and set on every piece. `PRICE` (wei) sets the
  price; it starts closed, and the artist opens it with `cast send <sale> "setOpen(bool)" true`, which refuses until
  the price is set and every piece exists, asks this sale and shares N° 001's settings (and the price can't go to 0
  while open). On a rerun the sale
  is read back from an existing piece, so new pieces can't point at a second sale.
- **The series' values are decided** (November 30; updated December 1) and saved in `script/archive.env`. A collector
  pays about 0.008 ETH in all at the minimum: `SHARES_PER_PIECE=9250000` is the backing (≈ 0.005 ETH on December 1, the
  practical floor of the one-transaction mint;
  it is the minimum, and a collector may lock more at mint: the piece keeps, values and earns on all of it),
  `PRICE=2964000000000000` is the $5 ticket (0.002964 ETH at ETH = $1,686.68, to the artist; the sale prices in ETH,
  so re-check it on deploy day or change it later with `setPrice`), and `BPS_PER_FILE=100` sets the pace (one
  file per +1%: an archive fills in about 1–3 years at recent volume). The backing is fixed in shares, so its ETH value
  moves with TAC: re-check the share count on deploy day. Load them with `set -a; source script/archive.env; set +a`
  before the commands below. The share count doesn't change the batching: 512 pieces, 136 transactions, every batch fits.
- **Waves:** `WAVE_CAP` sets the first wave at deploy (`archive.env`: 128); raise it later with
  `cast send <sale> "setWaveCap(uint256)" 256 --account <keystore>`, then 384, then 512.
- **The token** (`USE_TOKEN=true` by default, with the sale): `TOKEN_NAME`/`TOKEN_SYMBOL` ("Archive"/ARCHV in
  `archive.env`, decided December 1), `TOKEN_PER_MINIMUM` (10,000 × 10^18), `TOKEN_MAX_SHARES` (9,250,000,000 ≈ 5 ETH on December 1;
  defaults to 1,000 × `SHARES_PER_PIECE`), `TOKEN_RESERVE_BPS` (2,500). All fixed once deployed. On a rerun the sale's
  linked token is reused.
- **Hold:** `MIN_HOLD` (seconds; `archive.env`: 86,400 = 24 hours, the default) is how long a piece's backing must stay
  in after its mint before it can be redeemed (`ArchiveEdition.MIN_HOLD`, `unlocksAt()`; an early redeem reverts
  `HeldUntil(unlocksAt)`). Fixed once deployed. The 2-piece test series (`archive-test.env`) uses 600.
- **Optional:** `NAME`, `DESCRIPTION`, `REDEEM_WINDOW` (seconds, 0 = forever), `MINTER` (instead of the sale),
  `FIRST_SEED`/`LAST_SEED`, `CHUNK` (default 4), `SALT`, and `RENDERER`/`FACTORY` to reuse existing ones. Off
  mainnet, `POOL` and `LP_POOL_ID` are required.
- **4 pieces per transaction.** Mainnet caps a transaction at 2^24 = 16,777,216 gas (EIP-7825, live since Fusaka),
  and forge sends each transaction with its gas estimate padded (measured ~1.46× the gas used). A piece uses ~2.27M
  gas (5 fit until the redeem hold was added; a 5-piece batch is now 11.34M, over the 11.22M that fits after padding).
  The script measures every batch in simulation and refuses one that wouldn't fit. With `--gas-estimate-multiplier 100`
  and `GAS_ESTIMATE_MULTIPLIER=100` it allows 6.
- **It resumes.** Pieces the broadcasting artist already has are skipped and an existing renderer/factory/sale/token
  is reused, so after a failed or partial run, run the same command again. A rerun refuses settings that differ from
  every existing piece's (minimum, pace, redeem window, pool, sale, name, description), and applies `PRICE`/`WAVE_CAP` only before the
  sale starts, so it never undoes a price or wave changed by hand.
- **Cost:** 136 transactions (renderer, factory, sale, price, wave, token, token link, board, 128 batches), ~1.17B gas: about
  0.07–0.12 ETH at December 1's 0.06–0.1 gwei base fees; forge asks for up to ~0.2–0.3 ETH up front for gas-price swings.
  The whole run is one simulation of ~1.1B gas, past Foundry's default 2^30 limit, so `foundry.toml` sets
  `gas_limit = 4000000000` (the simulation only: every transaction sent stays under 2^24).
- **Output:** `deployments/archive-<chainid>.json` (`.dryrun.json` without `--broadcast`) lists every piece's seed,
  address, asset id and ABI-encoded constructor arguments; `broadcast/` holds forge's receipts.

```
# 1. dry run against live mainnet (sends nothing)
SHARES_PER_PIECE=<n> BPS_PER_FILE=<n> forge script script/DeployArchive.s.sol --fork-url <RPC> --sender <artist>

# 2. Sepolia (Tacit's Sepolia pool: 0x000000003eD19c48531bd397F66800004F8A18c2; pick a live LP pool on it)
POOL=<pool> LP_POOL_ID=<poolId> SHARES_PER_PIECE=<n> BPS_PER_FILE=<n> \
  forge script script/DeployArchive.s.sol --rpc-url <sepolia RPC> --account <keystore> --broadcast

# 3. mainnet, same command with a mainnet RPC (POOL and LP_POOL_ID default to the live TAC/cETH pool)
```

Use a keystore (`cast wallet import`) or `--ledger`; never put a private key in a file or shell history. The
broadcasting address becomes each piece's `ARTIST`, so on mainnet the script requires `ARTIST=<that address>` and
refuses to run from any other wallet. Verify the renderer and factory with `forge verify-contract`;
each piece is an `ArchiveEdition`, verified with its `constructorArgs` from the deployments file.

**Tested:** a dry run against live mainnet on December 1 with `archive.env` (512 pieces and the token, 135
transactions, the largest batch 9.09M gas against 11.22M allowed), and, at 256 pieces, real broadcasts to a local
fork of mainnet: a partial run (seeds 1–20), a resumed full run, and a repeat that found nothing left to do. Every gas
limit sent stayed under 2^24.

## How it was tested

Locally the tests deploy Tacit's actual `ConfidentialPool` and `TacitPublicAmm` source (the way Tacit's own settle tests
do). On the fork they run against Tacit's **deployed** pool (`0x000000000Ed1eabD231Be41d93b719056F7febFC`), AMM and
the live TAC/cETH pool, with live reserves and real TAC. In both, the SP1 proof check is the only stand-in: it accepts
any proof, so most settles carry hand-built public values. Three mints and a piece's whole life after mint (transfer,
sale, gift, redeem) instead carry the exact output of Tacit's real
proof program (pinned mainnet ELF `elf/cxfer-guest`, sha256 `f7bc327d…`, vkey `0x006cd47f…`), executed, not proven.

### Local (80, plus 16 opt-in)

| Claim | Result |
|---|---|
| The pool accepts a third-party controller and derives the same asset id | ✅ |
| Tacit's real proof program accepts a 1-unit mint (ETH collateral, and LP-share collateral) | ✅ (1.12M cycles each) |
| Supply cap holds (1-of-1, edition of 50); redeemed units can't be re-minted | ✅ |
| Wrong collateral / underpaid mint is refused; never liquidatable; no top-ups | ✅ |
| Redeem works inside the window, refused after, refused twice | ✅ |
| A private transfer settle names neither the edition's asset id nor its contract | ✅ |
| Relay fee in the edition or in LP shares reverts (`NotRegistered`) → holders self-submit | ✅ |
| 80 real AMM swaps → fee growth → new files; a price move alone files nothing; others' liquidity doesn't dilute | ✅ |
| Redeem returns the same shares, now worth more; the archive empties | ✅ |
| Seed stored and announced; 0 refused; no repeated seed per artist; `archiveOf` finds a piece | ✅ |
| `createSeries`: one piece per seed at the CREATE2 address predicted from its seed | ✅ |
| `position()` / `files()` / `earnedBps()` follow mint → trades → redeem | ✅ |
| `tokenURI()` live: N° 007 / 058 / 256 / 512 naming, files, earnings, Unminted → Held → Redeemed | ✅ |
| The sale: exact payment, sell-out at its size, waves (capped, raised by the artist, never below what's sold), artist-only price/open/payout/wave, payout to the artist | ✅ |
| The draw waits for the next block, draws every number exactly once, and keeps a late ticket's number (EIP-2935 history, 8191 blocks), then a fixed fallback, never a re-roll | ✅ |
| Only the ticket holder's own transaction mints the drawn piece; undrawn pieces can't be minted; tickets can be handed on | ✅ |
| A look-alike piece (another artist, same number, same sale) can't use a ticket | ✅ |
| **Tacit's real proof program accepts a `wrapcdpmint` for an Archive** (LP-share deposit as collateral), and its output mints the piece in one settle for the ticket holder | ✅ (822,850 cycles) |
| **A piece's whole life with the real proof program** (`test/ArchiveLifecycle.t.sol`): after that mint, a private transfer (`OP_TRANSFER`), a private sale for cETH (`OP_OTC`), a gift (`OP_STEALTH_LOCK` then `OP_STEALTH_CLAIM`) and a redeem (`OP_CDP_CLOSE`), each spending the note the step before created against the pool's real tree roots; replays fail; the redeem returns every LP share as a note and empties the archive | ✅ (wrap 164k, transfer 17.4M, sale 998k, lock 566k, claim 17.8M, redeem 1.43M cycles) |
| Backing above the minimum is kept, valued and earns in proportion; the art keeps the same pace | ✅ |

### Renderer

| Claim | Result |
|---|---|
| Pixels match the float JS renderer: palette, every file 0–99, all five covers, the collection at 1–5 volumes, and the drawn archive at 1, 2, 20, 21, 41, 61, 76, 81 and 100 files, for **all 512 seeds** | ✅ 0 mismatches |
| `renderer_parity.json` regenerated independently from `art/render-archive.mjs` | ✅ byte-identical |
| 37 SVGs (empty, partial, sealed, > 100 files) match a reference built from the JS pixels, byte for byte | ✅ |
| `tokenSvg` gas: 0.15M empty, 6.7M at 21 files, 19.2M at 76, 24.6M worst (99 files); `tokenURI()` peaks ~24.9M, under geth's 50M `eth_call` cap | ✅ |
| Runtime size 12,696 B (EIP-170 limit 24,576 B); a token SVG is 5–11 KB | ✅ |

The SVG markup differs from the JS (each pixel image is a nested `<svg>` in integer units, one path of runs per
colour), not the look. It uses `MCOPY`, so it needs Cancun or later (mainnet has it).

### Mainnet fork (13), block 26,529,800

| Claim | Result |
|---|---|
| `feeIndex()` reads the live TAC/cETH reserves | ✅ |
| The live pool keys a shielded LP deposit by the same lp-share id the Archive requires | ✅ |
| A mint settles on the live pool and snapshots the live fee index | ✅ |
| **The real proof program's mint output, bound to the live pool, settles on it** | ✅ (1,119,323 cycles) |
| The live pool rejects a wrong debt asset id (`BadCdpController`) | ✅ |
| Second mint of the 1-of-1 / plain-cETH collateral refused | ✅ |
| Live trades file new work: 46.9 ETH of volume earned one file at 54.8 ETH TVL | ✅ |
| Redeem on the live pool returns shares worth more; status → Redeemed | ✅ |
| Relay fee in LP shares, withdrawing the Archive, liquidating it: all refused by the live pool | ✅ |
| All 512 pieces deploy: 2.27M gas each, 4 per transaction under mainnet's 2^24 per-transaction cap (EIP-7825) | ✅ |
| **The paid random mint on the live pool:** buy, draw, then only the ticket holder's settle mints (deposit as collateral); the artist is paid | ✅ |

## Not yet tested

- A live mainnet/Sepolia settle. (A real Groth16 proof from Tacit's relay has been verified on a mainnet fork.)
- Whether Tacit's wallet scanner lists a custom asset.
- A settle on mainnet itself. (Tacit's live relay proved a `wrapcdpmint` for an Archive in 119.5 s, and that real
  Groth16 proof settled through mainnet's real verifier on a fork: see `../mint/README.md`.) The relay's prove budgets
  (150 a day across all users, 20 a day per IP, per its code) would pace a 512-piece mint over at least four days.
- The protocol-fee skim actually paying out (it happens inside private swaps).

## Design notes and limits

- **Fee-free mints only.** A relay fee would be carved out of the 1 unit; Tacit's dapp refuses this
  (`buildCdpMintOp: a nonzero fee mints the debt note short…`). The minter submits the settle and pays gas.
- **Redeem needs two things:** the edition note *and* the position owner's key (published pubkey, private key kept
  by the minter). After a sale, pass the position key with the piece or the buyer can't redeem.
- **Redeem window:** Tacit intends a voluntary close to have no controller veto. Setting `REDEEM_WINDOW > 0` uses the
  veto anyway: after the window, the collateral stays locked behind the piece for good. `0` = always redeemable.
- **Minter gate** is a `tx.origin` check (the pool doesn't tell the controller who receives the mint). So a contract
  a ticket holder calls while holding an undrawn-or-unminted ticket could submit a settle that mints the holder's
  piece to the contract's owner (who must put up the backing). The loss is the ticket; the page tells holders to mint
  promptly.
- **No TAC farming.** Tacit's FarmManager (`0x000031C4…DE24`) pays TAC only to LP shares bonded into *its* positions;
  an Archive's shares sit in the Archive's position, and a position has one controller. At the fork block 99.87% of
  TAC/cETH LP shares were farming, and epoch 1 paid that pool 554 TAC/day until 2026-12-19, so locking shares in an
  Archive gives that up.
- **Pace:** the series uses `BPS_PER_FILE = 100` (one file per +1%; 100 files need ~99% fee growth), which fills an
  archive in about 1–3 years at the live pool's recent volume (see `../analysis/`). 25 would fill it in months.
- **Quantum:** proofs (Groth16/BN254) and the pool's note memos (secp256k1 ECDH) are not post-quantum. A future
  quantum attacker could forge proofs (clone the piece, take collateral) and decrypt recorded memos (ownership
  history). Keep collateral small.
- Unaudited. Don't deploy with real value yet.
