# WITNESS (WIT) — build spec (rev 5: registerMinted asset + launch-config hardening)

A confidential, Tacit-native token in the Archive family. Private by default, fair-launched from
one immutable distributor, its whole market a confidential WIT/cETH AMM pool, and wired to grow
the 512 Archive pieces.

> **Read this first (2026-12-13, for reviewers).** This file is the design record, written as the build went, so
> older sections describe superseded plans. What is current:
> - **Deployed (mainnet, 2026-12-10, dormant):** `Witness` (WIT) `0xFBA0c16c438153bAf330fB080903e8b34F7f84F9` and
>   `WitnessCurve` `0x1591280011DE4E03Fd4780e0FBb13cF30F9224bc`. Immutable. Not opened: no seed, no airdrop drip.
> - **Not deployed:** `WitnessSale` (with the `WitnessReserve` it deploys) and `WitnessArt`.
> - **Supply split is now set by the backer sale, not §2's 85 / 15.** At a full 3.3 ETH raise: pool 6,600,000,
>   backers 8,250,000, airdrop 3,150,000 (unchanged, `WitnessCurve`), reserve 3,000,000 (timelocked). The seed's
>   17,850,000 from §2 is what the artist hands the sale. `WitnessSale.sol`'s header and `DeployWitnessSale.s.sol`
>   are the authority for these numbers.
> - **§17 (batching and relay fees) is current** and describes the off-chain code now published under `mint/`.

> **Rev 4 — current design.** §1-§8 describe the shipping design: WIT is a REGISTERED pool-minted
> canonical asset (via `registerMinted`), cUSD's own asset class — NOT a controller-derived CDP debt
> asset. The second IMD audit proved the derived asset can never be registered (so it could never
> trade); §13 records that re-architecture in full. §9-§10 are rev-1/rev-2 notes kept for history;
> §11 is the locked launch, §12-§14 the audit record.

> **Why rev 2.** Rev 1's two-sided bonding curve held an ETH reserve in the controller and paid
> sellers back from it. That is NOT expressible on Tacit: verified on mainnet, cETH is native ETH
> (`underlying == 0`) and TAC is pool-minted, and `farmEscrow` (ConfidentialPool line 1656) rejects
> both, so a controller cannot custody and pay out ETH. The fix is simpler, not harder: the market
> is a confidential WIT/cETH AMM pool, whose constant-product curve IS the bonding curve. The pool
> custodies the ETH. Random allocation is also dropped (deterministic, size-freely buys).

## 1. What it is

- **Hard cap:** 21,000,000 WIT. Enforced by the chain.
- **Asset:** a **registered pool-minted canonical asset** (`registerMinted`), WIT's `ASSET_ID` —
  `poolMinted = true`, the same asset class as Tacit's own tacUSD/TAC/tacBTC. The pool is the sole
  minter; our `Witness.sol` ERC20 names the pool as `MINTER`.
- **Public token, private holding.** `Witness.sol` is a real 18-dec WIT ERC20, but it only
  materializes on **exit** (unwrap). Holders hold **confidential in-pool notes**; balances and
  holders are private. In-pool WIT trades at 8-dec granularity (u64-safe; `UNIT_SCALE = 1e10`).
- **Our contract, Tacit's rails.** `WitnessCurve.sol` is our own immutable code with no admin or
  Tacit backdoor. It registers WIT permissionlessly; the pool supplies privacy, proofs, settlement,
  and the AMM. Same relationship the 512 ArchiveEdition contracts already have — and the first
  non-protocol asset on Tacit's minted-asset rail.
- **Its market is a confidential WIT/cETH AMM pool.** The AMM's constant-product curve is the
  bonding curve: buy (cETH→WIT, price rises), sell (WIT→cETH, price falls), any size, two-sided
  natively. The POOL holds the cETH and WIT reserves — the distributor never custodies cETH.

## 2. Supply (21,000,000)

The whole 21,000,000 is **preminted once to the distributor** (`WitnessCurve`) at deploy; it is then
released in exactly two tranches that sum to the cap (no treasury tranche, no team allocation):

| Tranche | Amount | Purpose |
|---|---|---|
| AMM seed (the curve) | 17,850,000 (85%) | Released via `authorizeSeed` → artist wraps + pairs 100% into the WIT/cETH LP (locked) |
| Airdrop | 3,150,000 (15%) | Confidential claim (`claimAirdrop` → `wrap`), weighted by each wallet's backing, released as a drip |

`SEED_AMOUNT + AIRDROP_TOTAL == HARD_CAP` exactly (constructor-enforced). See §11 for the locked split.

## 3. Sole issuer + cap

- The **pool** is the only minter of the WIT asset (`Witness.MINTER == pool`, immutable). Because the
  full 21,000,000 is preminted to the distributor, the pool can only ever mint back value previously
  **burned on wrap** — total WIT can never exceed the cap.
- `Witness.mint` is pool-only and reverts if it would exceed `CAP`; the distributor tracks released
  supply and every release emits an event.
- No mint authority, no owner, no upgrade.

## 4. The market: confidential WIT/cETH AMM (the curve)

- **Buy** = swap cETH→WIT; **sell** = swap WIT→cETH. Constant-product price rises as WIT is bought,
  falls as it is sold. Deterministic, size freely, speculate.
- **No distributor cETH custody:** the pool holds the cETH and WIT reserves. The payout wall that
  killed rev 1 never applies.
- **Launch dynamic:** seeded at a low start price; early buyers get the low price, it climbs as
  the 10.5M fills. Fair-launch speculation preserved.
- **Floor:** the pool's liquidity depth (seeded deep), not a contract guarantee.
- **Fully confidential swaps:** holders and trade sizes hidden.

## 5. Fees → your revenue + the Archive feed

- The WIT/cETH pool is created at **`feeBps = 200`** (2% swap fee) with **`protocolFeeBps = 5000`**
  (50% of the fee skimmed to the protocol recipient). Net: **1% stays in the LP** (benefits LPs /
  deepens the pool), **1% is skimmed** in cETH on every swap — the native creator-fee primitive.
- Your revenue and the Archive feed are funded from that 1% skim, split **0.75% Archive / 0.25%
  revenue**.
- **Routing = manual, one-way.** A pool skim has ONE recipient, so the split + the Archive slice into
  `lpPoolId` are done off-chain: skim → artist wallet, artist tops up the Archive feed via
  `mint/keeper/witness-topup.mjs` (one-way; can only add value). No keeper, no automated custody.

## 6. Archive feed effect (unchanged)

- Value left in `lpPoolId` reserves raises `feeIndex = sqrt(reserveA·reserveB)/totalShares`,
  growing every minted piece at once (each measured against its own `mintIndex`). One-way: WIT
  can only add value to the Archive reserves, never pull from them.

## 7. Weighted airdrop to still-backing holders

- **Eligibility:** the 126 still-backing wallets (public onchain data). Committed as a merkle root.
- **Allocation (weighted by backing):** each wallet's WIT = (its backing shares ÷ total) × the
  airdrop pool, from the fixed 2026-12-09 snapshot (`still-backing-126.csv`). Ungameable.
- **Claim:** `claimAirdrop(proof, index, allocation, amount, commit)` verifies the leaf + drip + per-leaf cap,
  then `pool.wrap(ASSET_ID, amount·UNIT_SCALE, commit)` — burning the distributor's WIT into a
  confidential note bound to the claimant's commitment (they never hold the public token). Released as
  a drip via `advanceAirdrop` (see §11). Amount, balance, and every later transfer are private; the
  eligibility root and that a leaf was claimed are public.

## 8. Open mechanics to fork-test (audit targets)

All now fork-tested against the live mainnet pool (6 fork tests green — see §14):

1. **Registration** — `registerMinted(WIT)` lands on the live pool (`poolMinted = true`).
2. **AMM seed** — `authorizeSeed` releases 17.85M WIT; the artist seeds the **WIT/cETH** pair
   (`createPair` + LP add) at a dust start price; LP shares locked so launch liquidity can't be pulled.
3. **Weighted airdrop claim** — `claimAirdrop` → `pool.wrap` mints a confidential WIT note from the
   merkle root; leaf-keyed, drip-gated, per-leaf capped.
4. **Cap** — premint == `CAP`; seed + airdrop == `HARD_CAP` exactly; the pool can only mint back
   burned value, so supply never exceeds 21,000,000.
5. **Fee routing** — manual one-way top-up of the 0.75% Archive slice into `lpPoolId`.

## 9. Dropped from rev 1

- Random allocation (deterministic, size-freely buys instead).
- Controller-held ETH reserve + surplus-draw sell payout (not expressible; the AMM replaces it).
- Two-sided bonding-curve math in the controller (the AMM's constant product replaces it).

## 10. Build order

1. Spec rev 2 (this).
2. Rework `WitnessCurve.sol` — mint + AMM seed + weighted airdrop + fee config (the rev 1 curve
   math and sell body are removed).
3. Fork tests for the open mechanics above.
4. Site: swap UI (the AMM) + price tracker.
5. quopull-audit fused run.
6. Report + go-live steps (user signs all deploys).

## 11. Launch & fairness (locked in 2026-12-10)

Fair launch, every unit accounted for, nothing to a team:

- **Supply 21,000,000, split 85 / 15.**
  - **Seed = 17,850,000 WIT (85%)** = `HARD_CAP − airdrop`. This is `SEED_AMOUNT`, the constructor arg.
  - **Airdrop = 3,150,000 WIT (15%)** to the 126 backing wallets (`deployments/witness-airdrop-15pct.json`).
  - Total minted reaches **exactly 21,000,000** when every wallet claims. Nothing is left unminted; nothing goes to a team.
- **Seed → 100% into the WIT/cETH LP.** The artist mints the seed and pairs all 17.85M into the pool
  against a **dust cETH amount (~$100)**, so price starts near zero (~$0.0000056/WIT) and buyers drive
  it up the constant-product curve. The artist retains **no** WIT.
- **LP locked 6 months, relockable.** The LP position is time-locked so liquidity cannot be pulled for
  at least 6 months; the lock can be renewed. Likely mechanism: a stealth-lock on the LP shares with a
  6-month deadline (relock = lock again). **VERIFY** the exact lock primitive on LP shares at seeding.
- **Airdrop releases as a DRIP, not a cliff.** `advanceAirdrop(bps)` raises the claimable fraction of
  every allocation monotonically (0 → 100%) as published FDV milestones are hit. Wallets claim each new
  tranche as it unlocks; `claimed[wallet]` tracks the running total. Tranches **scale up** (small early,
  larger later), so little releases while the pool is thin and more once depth and price are higher.
  Allocations stay fixed and proven by `AIRDROP_ROOT`. The schedule is published policy (tunable without
  touching the contract, the contract only takes a bps level); current draft:

  | FDV | tranche | cumulative (bps to set) | WIT |
  |---|---|---|---|
  | $250k | 2% | 200 | 63,000 |
  | $1M | 6% | 800 | 189,000 |
  | $2.5M | 12% | 2,000 | 378,000 |
  | $5M | 20% | 4,000 | 630,000 |
  | $10M | 25% | 6,500 | 787,500 |
  | $25M | 35% | 10,000 | 1,102,500 |

  Note (honest): even dripped, a tranche is large vs the dust-seeded pool's WIT reserve, so it smooths
  and spreads selling rather than fully absorbing it. Bigger seed or smaller airdrop are the levers if
  full absorption is wanted. Reaching $25M FDV needs only ~$46k net buying (pool depth ≪ FDV at a dust seed).
- **Fee feed = manual, one-way.** No automated keeper. The artist contributes into the Archive pieces'
  pool via `mint/keeper/witness-topup.mjs` (one-way; lifts feeIndex; can never withdraw).

Fairness properties (3 contract-enforced, the 4th enforced by the launch steps above):
- No owner, no admin, no pause, no rescue; no `mint()` anyone can call. (enforced)
- Supply minted ONLY via `authorizeSeed` (once, exactly `SEED_AMOUNT`) + `claimAirdrop` (merkle-proven). (enforced)
- `minted` public + monotonic + capped; every mint emits `Minted`. (enforced)
- No team allocation: seed 100% into the locked LP, 0 retained. (enforced by the launch steps + on-chain verifiable once seeded)

## 12. Audit fixes — IMD, rev 3 (2026-12-10)

An external IMD audit of commit `eabdb28` returned 1 high, 2 medium, 6 low, 1 info. All addressed:

- **HIGH — u64 units.** A sentinel-2 mint carries the amount as a u64 (OP_SURPLUS_DRAW reads `amount: u64`),
  so an 18-decimal supply (2.1e25) was permanently unmintable. **WIT is now 8-decimal** (the Bitcoin model):
  `HARD_CAP = 21_000_000e8 = 2.1e15`, which fits u64. The airdrop merkle tree was **rebuilt in 8-decimal
  units** (new root `0x09b6e35d86db8308d096a7a02397822752165916c2df6abc634739cee0705f64`), and the
  constructor + claims **reject any authorization > type(uint64).max**.
- **MED — claim race.** `claimAirdrop` now takes an explicit `amount` (what the caller's note commits to)
  and authorizes exactly that (≤ claimable), so an `advanceAirdrop` landing first can't strand the claim.
- **MED — pool retirement.** `authorizeSeed` / `reauthorizeSeed` / `claimAirdrop` revert (`PoolRetired`)
  while `POOL.successor() != 0` (fail-open if the pool lacks the function), so entitlements aren't consumed
  into a retired pool generation.
- **LOW — cap binding.** `AIRDROP_TOTAL` is a constructor arg; `SEED_AMOUNT + AIRDROP_TOTAL ≤ HARD_CAP` is
  checked at deploy, and a running `airdropAuthorized` sum caps total claims at `AIRDROP_TOTAL`.
- **LOW — drip underflow / duplicate leaves.** `claimAirdrop` guards `unlocked ≤ claimed` with
  `NothingToClaim` (no bare subtraction). The 126-wallet tree has unique wallets.
- **LOW — destination reuse.** A permanent `usedDest` flag prevents re-authorizing any destination, even
  after it has been minted (no duplicate note leaves sharing a nullifier).
- **LOW — seed re-bind + NatSpec.** `reauthorizeSeed` lets the artist move the still-unminted seed to a fresh
  leaf; NatSpec says "note leaf" (not "commitment"); `ClaimAuthorized` emits the tranche `amount`.
- **LOW — grief.** `advanceAirdrop` requires `seeded` first, so the seed destination is reserved before any
  claim and can't be blocked via the drip.
- **LOW/INFO — fairness wording + tests.** The header splits contract-enforced guarantees from the artist's
  commitments (seed→LP, LP lock, drip schedule). The test harness now asserts every mint amount fits u64, so
  the high finding can't silently pass again. 33 unit tests + 4 fork tests.

## 13. Re-architecture — IMD rev 3 re-audit, rev 4 (2026-12-10)

The IMD re-audit of commit `4c46eb0` confirmed the u64 HIGH fixed, but found a deeper HIGH: WIT's
**derived** debt id (`keccak("tacit-cdp-debt-v1" ‖ controller)`) can be minted but can never be
**registered** in the pool. The asset registry keys on an ERC20 address (`ReflectionLib._evmAssetId`),
and `ensurePair` / `_payout` revert `NotRegistered` for any unregistered id — so the WIT/cETH AMM could
never be created, and WIT could never trade, be withdrawn, or pay a fee. The derived-asset design was
untradeable. (A CDP debt id IS registerable, but only at the pool's construction, for the engine's cUSD
— see `ConfidentialPool`'s constructor pinning `cusdId` to the tacUSD canonical token. A third-party
controller cannot reach that path.)

**Fix: WIT is now a registered pool-minted canonical asset — cUSD's own asset class.**

- **`Witness.sol`** — a capped ERC20 (18-dec, `CAP = 21,000,000e18`), MINTER = the pool, the **entire
  21,000,000 preminted once to the distributor** at deploy. `mint` is pool-only and capped on current
  supply; since the premint already equals CAP, the pool can only ever mint back value it previously
  burned on wrap. No owner, no team mint, no hidden supply.
- **`WitnessCurve.sol`** — no longer an `ICdpController`. In its constructor it deploys `Witness`
  (premint to itself), then calls `pool.registerMinted(token, "WITNESS", "WIT", 8)` → WIT's registered
  `ASSET_ID`. In-pool WIT is 8-dec (u64-safe; `UNIT_SCALE = 1e10`, underlying = value·1e10).
- **Distribution.** `authorizeSeed()` (one-time, artist) transfers `SEED_AMOUNT` of the public token to
  the artist, who wraps + pairs + locks the LP. `claimAirdrop(proof, allocation, amount, commit)` verifies
  the proof + drip + per-wallet cap, then `pool.wrap(ASSET_ID, amount·UNIT_SCALE, commit)` — burning the
  distributor's WIT into a confidential note bound to the claimant's commitment. The claimant never holds
  the public token; the claim lands as a private note they settle.
- **Supply is exact.** The constructor now requires `SEED_AMOUNT + AIRDROP_TOTAL == HARD_CAP` (not just
  `≤`), so nothing is stranded and `maxSupply()` / `undistributed()` report exactly.

**What this resolves from the re-audit.** The new HIGH (registration) is fixed by construction. The
MED (retirement strand) and LOW (dest squatting) largely dissolve: distribution is an atomic wrap in the
claim tx, there are no deferred pending-mint authorizations to strand, and a pool-minted asset can still
be wrapped in a retired generation. The dup-leaf LOW is handled by the one-leaf-per-wallet tree builder;
the `remainingCap` LOW is replaced by the exact-sum rule. The pool lineage-steward power is documented as
a trust assumption (guarding it would be able to brick claims).

**What changes in the story.** The "repurposed CDP debt asset / from a lending primitive" framing is
dropped (it is exactly what couldn't trade). WIT is now "the first confidential meme on Ethereum, a
Tacit-native confidential asset on the protocol's own minted-asset rails." Privacy, fair launch, the
drip airdrop, and the Archive feed are unchanged.

**Fee split (deploy config).** The WIT/cETH pool is created at `feeBps = 200` (2% swap fee) with
`protocolFeeBps = 5000` (50% of the LP fee skimmed to the protocol recipient). Net: 1% stays in the LP,
1% is skimmed; of the skim, 0.75% Archive / 0.25% revenue is routed by the manual one-way top-up.

**Tests.** 29 unit tests (mock pool implementing `registerMinted` + `wrap`, plus direct `Witness` cap
tests) + 5 fork tests (live-pool `registerMinted`, the **`createPair(WIT, …)` refutation of the audit
HIGH**, seed release, real-pool wrap). All green.

## 14. Re-audit fixes — IMD rev 4, `ae2f928` (2026-12-10)

The IMD re-audit of `ae2f928` returned **0 high / 0 medium**, confirming the registration fix on the live
pool (`createPair(WIT, cETH)` valid, supply under cap). 4 lows + 1 info, all addressed:

- **LOW — dup leaf per wallet.** `claimed` is now keyed by **merkle leaf**, not wallet, so a wallet with
  two backing leaves drips both in full (one-leaf wallets are unchanged). No reliance on the off-chain
  builder for correctness.
- **LOW — zero root + non-zero airdrop.** The constructor now reverts `BadRoot` unless
  `(airdropRoot == 0) == (airdropTotal == 0)`, so an airdrop share can never be locked behind an
  unverifiable zero root. (The leaves-sum-to-total invariant stays an off-chain property; the deploy
  script documents it.)
- **LOW — `undistributed()` over-report.** Now counter-based: `(seeded ? 0 : SEED) + AIRDROP_TOTAL -
  airdropAuthorized`. WIT transferred or unwrapped INTO the distributor (which no path can release) is
  no longer counted, and sub-unit remainders can't be dropped.
- **LOW — pool-generation pinning.** The constructor **refuses to deploy into an already-retired pool**
  (`successor() != 0` → `PoolRetired`). A retirement after deploy is documented in full (trading/LP-add
  revert, WIT can't be re-registered on the successor, claims still settle but exit to public WIT) in the
  contract header and `Witness.MINTER`'s NatSpec — a trust/lifecycle property of Tacit's immutable pools,
  not guarded (guarding claims would be able to brick them).
- **INFO — test gaps.** Added: a real **WIT/cETH** fork pair at the launch fee tier (feeBps 200,
  protocolFeeBps 5000); a `DepositExists` branch in the mock pool + a commit-reuse test (the real pool
  rejects a repeated deposit; a fresh commit still works); dup-leaf, zero-root, retired-pool, and
  undistributed-exact unit tests; and `script/DeployWitness.s.sol`, which deploys with the launch split
  and asserts the premint + exact-sum post-conditions.

**Tests now:** 35 unit + 6 fork. The pool lineage-steward power and the leaves-sum-to-AIRDROP_TOTAL
builder invariant remain documented trust/operational assumptions, by design.

## 15. Re-audit fixes — IMD rev 4 re-audit (`4339bf8`), rev 5 (2026-12-10)

Four independent IMD agents re-audited `4339bf8`: **0 critical / 0 high / 0 medium** (one agent's
"medium" on the fee recipient was downgraded to low by the other three — it fails closed). All findings
live in the launch config / deploy script, not the token logic. The three lows + info items, addressed:

- **A — launch fee pool was a dead slot.** The runbook and the fork test created the WIT/cETH pair with
  recipient `(0x00, 0x0)`, which is not a valid secp256k1 key (x=0 is off-curve), so the pool's proof
  program can never fund or swap it — the 17.85M seed could never be paired. Fixed: `DeployWitness.s.sol`
  now takes the skim recipient from config (`SKIM_PREFIX` ∈ {2,3}, `SKIM_X` ∈ (0, p)) and refuses an
  invalid/placeholder key; the runbook `createPair(..., SKIM_PREFIX, SKIM_X, 5000)` no longer names a zero
  key; the fork test uses a **real** valid recipient (secp256k1 G) and asserts the real-key slot is a
  distinct pool id from the dead zero slot. The **production recipient key is a deploy input the artist
  supplies** (a compressed pubkey they control); the 0.75/0.25 Archive/rev split is done off-chain from
  that one key. The guest's full on-curve check is not executed here (no proof run).
- **B — identical `(wallet, allocation)` leaves collided.** Two byte-identical leaves shared one claim
  counter, stranding the second allocation. Fixed by adding a per-leaf **index** to the preimage:
  `leaf = keccak(keccak(abi.encode(index, wallet, allocation)))`, and `claimAirdrop` takes `index`. Every
  tree entry is now a distinct leaf, so a wallet may hold several (even equal) and each drips in full. The
  126-wallet tree was **rebuilt** with indices; **new root `0x955abdaadfada1b60d5fcaef5c9b39d54cbef50f6d1f719401eddc62ce1851ca`**
  (sum still == 3,150,000e8, every leaf distinct, self-verified against the contract's convention).
- **C — deploy script pinned nothing + no per-allocation guard.** `AIRDROP_ROOT`/`POOL`/`ARTIST` were
  unchecked env values, and a stale 18-dec root could let one wallet drain the airdrop. Fixed:
  `DeployWitness.s.sol` pins the mainnet `POOL` on chain 1, requires `AIRDROP_ROOT == EXPECTED_ROOT` (the
  committed tree), requires the broadcasting wallet to be `ARTIST`, and re-asserts the split. And a cheap
  on-chain guard — `claimAirdrop` reverts `AllocationTooLarge` when `allocation > AIRDROP_TOTAL` — makes a
  wrong-units (1e10x) tree **fail closed** instead of paying out.
- **INFO (documented, not patched):** the 2% / 50%-skim tier binds only the artist's one pool slot —
  anyone can open no-skim WIT/cETH pools and the public AMM routes to those, so the skim is collected only
  on confidential swaps through the artist's slot (accepted trust assumption, in the deploy-script header).
  And "time-lock the LP" is verifiable only if the LP-share note is locked to a published nothing-up-my-
  sleeve key with the opening published (the construction is now written into the runbook).

**Tests now:** **36 unit + 6 fork**, all green (unit incl. the identical-allocation dup-leaf test, the
`AllocationTooLarge` guard, and the real-root claim against the rebuilt root; fork incl. the real-recipient
WIT/cETH pair asserting it differs from the dead zero slot, run against the live mainnet pool). The skim
recipient key, the leaves-sum-to-total builder invariant, and the pool lineage-steward power remain the
documented deploy-time / operational assumptions.

## 16. Re-audit fixes — IMD rev 5 re-audit (`f748ca0`), rev 6 (2026-12-10)

IMD re-audited the rev-5 fixes at `f748ca0`: **0 critical / 0 high / 0 medium**, 4 low + 3 info. Every
finding was that a rev-5 fix claimed more than it did; none is a fund-loss path in the deploy itself.
Verified against the code, then addressed:

- **#1 — off-curve skim x passed.** `_checkSkimRecipient` tested prefix ∈ {2,3} and 0 < x < p but never that
  x is on secp256k1, so ~half of all x (e.g. x=5) passed though no compressed pubkey has them — the exact
  dead-slot class re-audit A was meant to stop. Fixed: added an on-curve test via Euler's criterion
  (`x^3 + 7` is a QR mod p ⟺ `(x^3+7)^((p-1)/2) == 1`), computed through the 0x05 modexp precompile.
- **#2 — (0x00,0x0) placeholder not refused + recipient bound to nothing.** The unset branch only logged and
  let the deploy proceed, and the validated key was consumed by nothing (createPair is run off-script).
  Fixed: on chain 1 the skim recipient is now **required** (no silent pass), and the function/header are
  honest that this is a **preflight** of the key the artist will pass to `createPair` off-script, not a
  binding. (createPair genuinely cannot run in-script — it needs a confidential-AMM client.)
- **#3 — `AllocationTooLarge` is not fail-closed for wrong units.** The guard bounds ONE leaf against the
  whole airdrop; a k-times tree with every leaf ≤ AIRDROP_TOTAL still pays out. The rev-5 comment overclaimed
  "fails CLOSED". Fixed the comment to state the true scope and point to the off-chain root pin as the real
  guarantee. **Not** adopted: a Merkle-sum tree (changes the leaf/proof format and would invalidate the
  committed root + the mint page — out of scope, economics locked).
- **#4 — committed root not recomputable in-repo (OPEN, awaiting decision).** The tree behind `EXPECTED_ROOT`
  is git-ignored (`deployments/*`) and `sum(allocations) == AIRDROP_TOTAL` is checked nowhere in-repo. The
  allocation tree is **deliberately not published** (it reveals who gets what). Option on the table: a test
  that reads the LOCAL tree, recomputes the root + sum, and asserts both — publishes nothing, data file stays
  local. Pending the artist's call.
- **#5 / #7 — the deploy pins and the drip edges had no tests.** Added `test/DeployWitness.t.sol`: etches a
  stub pool at the mainnet address and asserts every pin (wrong POOL on chain 1, wrong root, broadcaster !=
  ARTIST, prefix out of range, x = 0, off-curve x, unset-on-mainnet) reverts and the pinned values deploy.
  Added unit tests pinning the `AllocationTooLarge` boundary (allocation == AIRDROP_TOTAL is claimable — the
  guard is strict `>`) and that the drip rounds DOWN (sample leaf at 1 bps unlocks exactly 97925370).
- **#6 — `PRIVATE_KEY` header never read.** `run()` uses no-arg `vm.startBroadcast()` (the forge signer), so
  the documented `PRIVATE_KEY` env var did nothing and, with the broadcaster==ARTIST pin, running that way
  reverts. Fixed the header to `--ledger / --account / --private-key`; no raw key is read from the env.

**Tests now:** **38 unit + 9 deploy-pin + 6 fork**, all green (fork via the live mainnet pool; the
WitnessCurve change this round was comment-only, so its bytecode is unchanged from `f748ca0`). The skim
recipient key, the leaves-sum-to-total builder invariant, and the pool lineage-steward power remain the
documented deploy-time / operational assumptions.

## 17. Trading through Tacit's relay: batching and relay fees (2026-12-13)

Live tests on Tacit's mainnet relay (`api.tacit.finance`), using a throwaway test token, not WIT.

### 17.1 What batching does (proven live)

- The relay batches only **settle-mode** jobs (it proves AND sends). Prove-only jobs are never batched.
- One settle carried **15 deposits** (`0x3cea1415…2d5d`).
- One settle carried **one swap with 16 buyers at one price plus 13 deposits** (`0xefb5afdf…ee76`, settled
  in 63 s). This is the launch shape: buyers and the next round's deposits in one proof.
- **Separate swaps cannot share a settle.** Each swap pins the pool's reserves, so the second one fails with
  `PoolReserveMismatch`. A batch needs ONE swap carrying every buyer's order at the fee-clearing price
  (`swapNotes` in `mint/witness-trade.js`, all from one spend root). The code accepts up to 256, but the relay
  caps a job at 256 KB and each order is about 3.5-4 KB, so the real ceiling is about 60; the relay's margin
  argues for **at most 32 per round** (17.8). The page needs a coordinator that gathers a round's buyers into
  that one swap, in **two signing rounds** (17.9).

### 17.2 The shared free allowance, and why buyers should pay

Free relayed settles come from a **daily allowance shared by every Tacit user** (resets 00:00 UTC). The
deposit class is 40 a day, raised 4x (to 160) only while gas is under 0.06 gwei. Anyone can see it at
`GET https://api.tacit.finance/relay/economics` (`sponsorship.classes.wrap`).

Our 32-job test used most of the 2026-12-13 deposit allowance (61 used of 40 at 20:22 UTC), so other
users' free deposits were refused until the reset. Nobody lost funds: refused users were pointed to sending
the deposit themselves. The test script now stops at the first refusal of that kind.

**Launch rule: every WIT job pays its own relay fee.** A job that carries a fee is never counted against
the free allowance, so a launch day can't be blocked by other projects using it up (or by us).

### 17.3 How buyers pay

1. **Deposit tip.** The buyer deposits through Tacit's public tip contract (ETH:
   `0x000000D218B03db5837943b0b05DeA2965AE956e`) with the tip in the same transaction, and the relay job
   carries that `depositTx`. The relay checks the tip on chain. Live quote:
   `GET /confidential/quote?asset=cETH&amountWei=<deposit>` → `recommendedWrapTipWei`.
   - A tip counts if it is at least **half** of the relay's quote **when the job reaches the relay** (it reads the
     deposit receipt then, not at settle), so paying the full quote leaves room for gas to roughly double.
   - The job must be sent **after the deposit is mined**, with `depositTx`. Sent earlier, or without it, the relay
     counts the deposit as unpaid and charges the free allowance; resending later does not help (the job id
     ignores `depositTx`). `settle()` now refuses a tipped job without `depositTx` and checks the receipt first.
   - The quote is capped at **3% of the deposit** (`amountWei`), so small deposits are protected.
2. **Swap fee.** Each buyer's order in the batched swap has a `fee` field (our tests set it to 0, which is
   why the test swap counted as free). The settle program only accepts a fee with **at most 2 significant
   digits** (5300, 6400, 51000; never 5288); off that ladder the proof panics with no output. The page rounds up. The relay's minimum for one relayed job is **$0.50** (it rises above
   that only when gas is far above today's). The whole batched swap is one job, so its buyers **share** that
   minimum.
3. **Take-out (a seller leaving to ETH).** Relayed: the same $0.50 minimum. Or the seller sends the settle
   themselves for gas only (about 335,000 gas), using a free relay proof (20 per connection, 150 in total
   per day).

### 17.4 What it adds per transaction (live, 2026-12-13 20:30 UTC: gas 0.10 gwei, ETH ≈ $1,478)

| Fee | ETH | USD |
|---|---|---|
| Deposit tip (Tacit's quote) | 0.0000926 | $0.14 |
| Swap fee, buyer's share in a 16-buyer batch | ≈ 0.000021 | ≈ $0.03 |
| Swap fee, a buyer alone in the batch | ≈ 0.00034 | $0.50 |
| Take-out, relayed | ≈ 0.00034 | $0.50 |
| Take-out, sent by the seller | ≈ 0.0000335 gas | ≈ $0.05 |

**A buy, all in:** about **0.000114 ETH ($0.17)** in a 16-buyer batch, about **0.00043 ETH ($0.64)** for a
buyer alone. As a share of the buy:

| Buy | In a 16-buyer batch | Alone |
|---|---|---|
| 0.005 ETH | 2.3% | 8.6% |
| 0.02 ETH | 0.6% | 2.2% |
| 0.05 ETH | 0.2% | 0.9% |

These are on top of the WIT pool's own 2% swap fee, which is separate and unchanged.

How the deposit tip moves with gas (same formula as Tacit's quote: 593,000 gas plus the prove cost, plus 10%):

| Gas | Deposit tip |
|---|---|
| 0.06 gwei | ≈ 0.000065 ETH |
| 0.10 gwei | ≈ 0.000093 ETH |
| 0.5 gwei | ≈ 0.00035 ETH |
| 1 gwei | ≈ 0.00068 ETH (capped at 3% of the deposit: 0.00015 on a 0.005 ETH buy) |

The page should read Tacit's live quote at the moment of each buy, not charge a fixed amount: anything paid
above the cost goes to Tacit's relay and does not come back. The swap-fee share is worked out from the relay's
code and its published minimum; it is **not yet confirmed with a live paid batch**.

### 17.5 What paying fixes

- Buys no longer depend on the shared free allowance (17.2).
- Only a **relayed take-out** gets the looser submit limit (30 at once, then 1 per 10 s, when the relay's fee
  floor is on). Swaps do NOT: the relay names no fee asset for a swap (`feeAssetOf('swap')` is null), so a
  batched swap, paid or not, stays on 15 at once, 1 per 15 s. Tipped deposits stay on 15 too.
- **The relay cannot price a swap fee at all today.** Its API gate lets swap fees through unchecked, and its
  pool pricer would not find the WIT pool anyway (it looks only at 30/100/5 bps pools). A non-zero fee still
  keeps the swap off the free allowance. Whether Tacit's settle service (source not public) accepts or
  refuses an unpriced swap fee is **not confirmed**: ask Tacit before launch, especially for sells paid in WIT.
  **Confirmed live 2026-12-14 on the Test pool:** the relay took both kinds in settle mode and sent them itself
  (sender 0x7a0f…4331). A 4-order buy with a tETH fee on every order settled in one swap (0x4e9d8fbc…6c5b, block
  26629891; the relay's balance rose by exactly the 0.000016 ETH of fees, net of gas). A 4-order sell with the fee in
  the token (feeAsset set) settled in one swap (0x5431e79a…74fa, block 26629895; four 3.1 TEST fee mints to the relay).
  All 8 outputs landed. Script: mint/dev/relay-paid-batch.mjs (private).
- Gas moving between deposit and settle is covered (the half-of-quote rule).

### 17.6 What paying does NOT fix

- **The relay can be down, paused, or not sending settles.** The page should read the relay's status and
  offer the buyer a way to send the settle themselves.
- **Price moves.** A batch pins the pool's reserves, so ANY trade on the pool before it lands fails the whole
  batch, however small. Each buyer signs an exact amount out, so the minimum never trims an order: it only
  decides whether the buyer's page agrees to sign again at the new price.
- **Proof or batch errors**, like the reserve mismatch from separate swaps. The single combined swap fixes
  that, not the fee.
- **Paid jobs are NOT proved sooner** (checked in the relay's queue code). The queue ignores fees. Its order:
  a swap refused because the pool moved gets one place at the front (for 10 minutes); then swaps and other
  reserve-pinning jobs (a 2-minute head start); then everything else by arrival, **taking turns by sender**
  (the sender is the submitting network: the same IPv4 /24 or IPv6 /64). Limits: 32 waiting jobs per sender, 512 in total.
  - Launch implication: if one coordinator submits every job from one connection, all of it is one sender,
    held to 32 waiting and the per-connection submit limit. Buyers should submit their own deposits from
    their own connections; the coordinator submits only the one batched swap per round.

### 17.7 Built (2026-12-13, `mint/witness-trade.js`, local only)

- **Tipped deposits**: `buildWrap({tip, tipRecipient})` sends one transaction to the tip contract (amount +
  tip). Refuses: a tip address the relay does not count, a non-ETH deposit, another pool, a market whose ETH
  asset is not tETH, a negative tip, a tip address with a zero tip.
- **Fees on orders**: `swapNotes({fee})`, one value or one per order, on the ladder, at most 10% of the order
  by default (`maxFeeBps`); the price clears on inputs net of fees. A sell batch paying fees in WIT carries
  `feeAsset` (the WIT token) so a relay settling through Tacit's relayer contract collects them.
- **Take-out fee**: `unwrap({fee})`, also capped at 10% of the note.
- **Quote**: `quoteRelayFees({amountWei, orders, side})` reads Tacit's public quote and returns the tip, each
  order's share (+50% buffer by default) and a take-out fee (quoted for a take-out's own size). It refuses a
  zero floor, a zero tip, a floor above 0.003 ETH, a tip above 5% of the deposit, and an unknown tip address.
- **Settle**: `settle(job, {depositTx})` (settle mode) and `submit(job, {depositTx})` (prove mode) refuse a
  tipped job without its deposit tx; `settle` waits for the receipt and checks the tip log first.

### 17.8 Tests and simulations (2026-12-13)

- **Unit**: 19 pass (`mint/witness-fees.test.mjs`, `mint/witness-trade.test.mjs`).
- **Local mainnet copy** (`mint/dev/fees-e2e.mjs`, Tacit's real tip contract and settle program, proof check
  stubbed): 8 and 32 orders, all checks pass. Each tip matches the relay's rule (and stops counting at 2.1x
  the quote); a plain deposit, a wrong address and a tip under half are not counted; the relay receives each
  `depositTx` and the sell's fee token; the settler receives exactly the buy fees in ETH (8 orders: 0.000512)
  and the sell fees in WIT (560); the take-out pays 0.00051; the pool moves exactly, including the 1% skim.
  Measured swap gas: about 500,000 + 54,000 per order.
- **Monte Carlo** (`mint/dev/fees-montecarlo.mjs`, 20,000 rounds per case). Solid results: the relay cost per
  buyer falls roughly as 1/n (about 2.45% of a typical buy alone, 0.78% at 32 per round, on top of the 2% pool
  fee and the price impact); a tip is counted about 99% of the time if `depositTx` is sent; a minimum set from
  a buyer's solo quote fails 24-100% of batched orders, so buyers must agree to the batch's own price; one
  batch moves a 3.3 ETH pool about 6% at 4 buyers and about 32% at 16. **Not solid** (they rest on a guess at
  Tacit's unpublished settle gate, and swing from 97% to 72% under plausible changes): relay acceptance
  rates, refusals versus buffer, sell acceptance, and whether the relay profits past 32 orders.

### 17.9 Audit (3 reviews, 2026-12-13) and what the coordinator must do

Fixed in code: the items in 17.7 (tip sent too early or without its tx, unbounded relay quote, zero quotes
building free jobs, take-out quoted at batch size, tip silently dropped on a wrap-swap, forwarder asset not
checked, WIT fee token not declared, stub accepting empty output).

Rules for the multi-buyer coordinator (built to these, see below):
1. **No keys leave the buyer's browser.** `swapNotes` signs every order with one wallet: fine for tests, but a
   coordinator built on it would hold every buyer's spend key. Each buyer builds and signs their own order;
   the coordinator only assembles public pieces and submits.
2. **Every order has a short deadline** (one per round, rounded to 10 minutes). With no deadline, a signed order
   is a standing order anyone holding it could run later, or in a copy pool that skips the artist's skim.
3. **Two signing rounds**: buyers commit amounts; the coordinator publishes the reserves, the set and the price;
   each buyer checks it and signs. A dropout or any pool trade means everyone signs again, so: a timeout of
   seconds, check every note is unspent and the reserves unchanged just before sending, ban repeat dropouts,
   and let a buyer swap alone after a few failed rounds.
4. **One fee per order per round**, fixed from the quote (not from the count, which changes on a dropout).
5. **Privacy is limited**: deposits show the buyer's address and amount, and a batch's total move can be
   matched to them. Don't claim batching hides size; prefer fixed deposit sizes and mixing rounds.
6. **After settle**, each buyer checks its own new note and memo on chain (the coordinator picks the memos).

**The coordinator: built 2026-12-13, published for review under mint/ (not hosted). Wired into the page the same day, DORMANT:
`cfg.coordinator` is empty, so the page shows no round option until a hosted coordinator's URL is set there.**
- `mint/witness-coordinator.js`: the round (join, pricing, sign, send, done), strikes, fee, recovery.
- `mint/coordinator-server.mjs`: the HTTP front (`/v1/:side/round|join|order|sign|leave`), 127.0.0.1 by default,
  per-address rate limits, 64 KB bodies.
- `mint/witness-batch-client.js`: the page's side (`batchSwap`): join, check and sign in the browser, wait, verify.
- In `mint/witness-trade.js`: `orderTicket`, `checkTicket`, `signOrder`, `checkSignedOrder`, `assembleSwap`,
  `settleBatch`, `orderLanded`, `chainTime`.
- `mint/dev/coordinator-e2e.mjs`: the fork test (K buyers, each with its own key and tipped deposit, a leaver and a
  ghost, the coordinator as its own process, the local relay in settle mode).

How it behaves now (after both audits):
- A ticket carries the note's key (`nk`, which the relay sees for any swap anyway) and the block that inserted the
  note. The coordinator checks the key owns the note, the note is in that block's inserts, it is not spent, and it
  is no older than about 7 days (50,400 blocks; older notes: move to a fresh note first). So nobody can enter a
  note they sent but don't own, and every ticket costs a real deposit.
- Phases lock: nothing joins or signs while a round is being priced or sent. A leave then is queued and applied the
  moment that step ends, with no strike (an order already handed to the relay may still settle; the page is told).
- Pass numbers never repeat within a round, so a page never skips a new pass it hasn't signed.
- A relay error does not mean nothing landed. After any send error, and before every later send, the coordinator
  checks the notes: if a send of ours landed, its orders are recorded as settled with the transaction it finds
  on chain, and nobody is struck for a spend that was ours.
- If the next round can't open (the fee quote fails), the next tick tries again; results stay readable by token.
- The fee is re-read whenever a round goes back to taking orders. Notes the new fee puts over 10% leave with no
  strike; a failed quote keeps the old fee.
- At most 4 notes per key and 4 per network (client address) in a round (MAX_PER_KEY / MAX_PER_SOURCE). Not
  signing is a strike on the key and the network; declining is free once per network per round, then a strike on
  the network; a note that declined can't rejoin that round. Bans: key at 2 strikes, network at 4. Design limit: a key is per note, so a key ban does not bind a wallet; the network cap and
  the cost of a real deposit are what make griefing cost something.
- A memo must be exactly a sealed memo (169 bytes), so a full round stays inside the relay's 256 KiB job. Every
  amount must fit a JSON number (2^53), checked at the ticket and the order, so the op always assembles.
- `signOrder` refuses a deadline more than 30 minutes out and, by default, refuses to sign without an rpc to check
  the round's reserves against the live pool.
- The server: rate limits are one counter per address a minute (constant memory), the order token travels in an
  `x-order-token` header (never in a URL or access log), and the strike and result maps are capped.
- The page's minimum on every pass is the higher of two, each the note at the pool's marginal price (after its fee)
  less `maxImpactBps` (15% on the page): at the pool as the page read it right before the join that put it in this
  round, and at the round's own reserves (`minOut` adds a fixed floor). The first bounds the price itself, the round's
  size plus any move since joining, whoever moved it: a pool pushed between joining and pricing is refused, not
  followed (IMD 40f5c1d #2). The second bounds the round's own size when the price has risen since. The page's read
  is signed into its ticket (with the note's opening proof), and the coordinator holds the page to that same read, so
  the two never anchor on different reads (IMD 9f014bd #2); a reloaded page's new ticket brings its new read. Nothing
  rejoins by itself, so no anchor outlives the round it was read for (regression check of 5ebef8e).
- The coordinator keeps rounds under 12% (`MAX_IMPACT_BPS`, 1 to 14%, at least 1% under the page's 15%, refused at
  start otherwise: IMD 9f014bd #5): at join a note is taken only if `minOrders` notes its size would fit on the pool
  as it is then (a bigger note is told to swap alone), so any `minOrders` tickets always fit together and no early
  ticket can crowd a round below `minOrders` (IMD 40f5c1d #1). The pool read a ticket signs may be no tighter than
  the pool as the coordinator reads it at join (by half the room between the cap and the page's 15%; a tighter one
  is answered "try again" and the page reads again), and a ticket sent again with a new read is held to the same
  bound, so a fresh ticket's page signs any round under the cap and its read decides nothing for anyone else (IMD
  8093c10 #1). At pricing a ticket the pool has since made too big leaves. Each page then has a level: the largest
  round total it would sign (its minimum above, checked 0.5% inside). The pass is the largest set of tickets whose
  total is under every member's level and under the cap, the earliest in join order among sets that large, so no
  set of tickets that would all sign together is bigger, and no ticket's minimum holds the round back (IMD 9f014bd
  #4, 2804cd4 #1, 8093c10 #1, #2; checked against every subset in random rounds). Tickets with an order in a send
  that can still land are fitted the same way, first in order (#9). The rest wait in the round as standby, take a
  place if a later pass has one (a member declines, is dropped or leaves), and are told to join the next round when
  it settles (IMD 92e745b #2, 9f014bd #9). A ticket no round of `minOrders` could take (its page refuses even alone,
  or with `minOrders` - 1 of the smallest notes a round takes) leaves with no strike, so it can't hold a place. If
  fewer than `minOrders` fit, the round waits for more joins before pricing again, re-reading its fee each window
  like any waiting round (8093c10 #8). Pages are not made to decline for a market move or a round's size, so no
  network is struck for either. A round full of tickets no pass can come from sheds those outside the best fit (no
  strike), so held reads can't shut new joiners out; the fee is re-read before every pass (2026-12-14 audit).
- The page checks the round's fee against its OWN relay quote, for its own batch size (4), before joining and again
  before every signature (`signOrder` `maxFee`): at most 1.5x. A sell's quote (in WIT) is priced at the pool it
  joined at, so a pushed pool can't raise the cap (IMD 40f5c1d #2). A quote it cannot read keeps the last good one;
  with none it neither joins nor signs (IMD 92e745b #1). The server refuses to start with `MIN_ORDERS` under 3, which
  no default page could join (IMD 40f5c1d #12). The page is handed each pass's new note before the order goes out
  (so it can keep it), and checks the memo on chain is the one it sealed.
- Joining is safe to retry in any phase: the same note joining again gets its existing token back, so a lost answer
  as the round prices strikes nobody (IMD 92e745b #5, 40f5c1d #3). Before anything else, in any phase, a page asks
  once whether its note is already in the round (a probe join, which never joins anything new); the ask counts only
  once answered, so a failed read retries it (IMD 9f014bd #6, #8). A reloaded page gets its token back before any fee
  check can turn it away, and learns from the coordinator the last pass and deadline its note signed (`lastSigned`,
  shown to that ticket only, in any phase), so it waits that order out like any other; the deadline it is told is
  capped at 30 minutes from now. Leave with no token yet (a join or a reloaded page's probe still out, or Leave
  before either) withdraws the note: a note already in gets its token back, is marked as left this round (so another
  copy of its join can't land) and is left; one not in yet (still being checked, or not yet arrived) is marked, and
  that join is refused at its last check (which has no await before the insert). The page asks until answered: no
  answer (unreachable, 429, 5xx, a body that is not an answer, or busy) asks again; a refusal (a ticket for a round
  that is over) ends it at once. Marks are capped. Nobody is struck for a join whose answer never arrived (IMD
  9f014bd #7, 2804cd4 #2, 8093c10 #3 to #7).
- A send is recorded as settled only from the chain: its notes all spent AND the spending block holding its output
  notes, the transaction named from the chain. That holds for the relay's "settled" too (its word alone settles
  nothing: IMD 40f5c1d #11), and notes each spent some other way are never a landing (#6). A failed read while
  looking (the spent read, the settle-transaction lookup, or a node that has the notes spent but not yet their
  spending block) throws and the round backs off and re-prices with no strikes, never "not spent" or "not this send"
  (IMD 92e745b #4, 40f5c1d #7). A send stays open (its tickets "pending": kept in the next pass, exempt from the
  fee check and back-off) only while it can still land: until the chain is 5 minutes past its deadline (#8), and
  only while the pool still has the reserves it was priced at (a batch pins them; IMD 9f014bd #1). A send that can't
  land now is still credited if it did (it may be what moved the pool, with the node a block behind). Open sends are
  checked while the round waits for orders too, so a batch that lands late is found and a dropped buyer's strike
  taken back whether or not the round prices again (#10).
- A leave that arrives while the round is being priced is applied as a plain leave before the pass is fitted (the
  leaver saw no price): no pass is voided by it, it is not a free decline (IMD 40f5c1d #9), it bars the note from
  that round, and the places it held go to the next tickets in join order (IMD 9f014bd #3).
- The page retries network errors and busy answers (a sign whose answer is lost included), declines only a round it
  actually refuses, retries a leave the coordinator is too busy for, and once it has signed anything it never calls
  the note untouched (whatever the coordinator says, an answer of the wrong shape included) until the note is spent
  or the chain passes the last signed deadline (+5 minutes) (IMD 40f5c1d #5). A "settled" whose transaction does not
  hold this page's note (or names none) is believed only if the note reads spent; unspent, or a read that failed,
  waits out the deadline (IMD 92e745b #3, 40f5c1d #4). Chain time throughout.
- Privacy limits (by design, not fixed): a buyer sees the round's total and count, so a buyer who stays through a
  dropout can work out the dropout's exact amount, and sybils in a small round can work out the rest. The total is
  needed to check the price. The coordinator learns each note's leaf and value at join and its `nk` at join and
  signing, so it can recognise that note's later spend even if the buyer declined. Other buyers learn the round's total, so
  with sybil notes filling the rest of a small round an attacker can work out one buyer's exact amount.
- Not attributed: an assembly or relay failure strikes nobody (it can't be pinned on one order). The checks above
  remove the known ways one order could cause one; a round that keeps failing falls back to taking orders.
- Sends overlap (a pass the relay timed out on can land after a later one is sent). A send counts as landed only when
  EVERY note in it is spent (one buyer can only spend their own note, so one spent note proves nothing and earns that
  buyer a strike), and it is credited to the send whose output notes are in the spending block. Every order in it is
  recorded as settled, including any dropped since, and a strike given for it is taken back. A ticket with an order
  in an unresolved send is never dropped (fee rise, pricing back-off).
- Strikes lapse a day after the last one. Pricing that fails backs off 30 s; after 3 failed scans back to the notes
  (not pool reads), the oldest droppable note leaves with no strike.
- Deadlines are rounded to 10 minutes but never more than 28 minutes out, so a page whose clock runs a block or two
  behind still sees them inside its 30.
- The server takes POSTs only as JSON and only from listed origins (another site can't make a visitor's browser join
  and take strikes on the visitor's address), keys IPv6 clients by their /64, and warns at start when bound to
  loopback without TRUST_PROXY=1 (behind a proxy every client would otherwise be one network).

Tests: 53 unit tests pass (`node --test witness-coordinator.test.mjs witness-fees.test.mjs witness-trade.test.mjs`,
34 of them on the coordinator, covering every finding of both audit rounds). Fork: `K=6 node dev/coordinator-e2e.mjs` ALL CHECKS PASSED
(4 buyers in one settle transaction, each opens its own memo, the ghost struck and dropped, no secrets sent);
`K=8 node dev/fees-e2e.mjs` ALL CHECKS PASSED (against the stub in plain mode; in settle mode the stub settles first).

Audits of the coordinator (2026-12-13): a liveness review (5 high, 4 medium, lows) and a security review (6 medium,
5 low, 2 privacy notes; four overlap the liveness ones). All fixed as above, except the design limits named above
(key bans per note, the privacy limits, unattributed assembly failures). The round id is not rotated on a fallback
(the audit's suggestion): passes never repeat and decliners can't rejoin, which covers the same attacks.

Second round (2026-12-13, two fresh blind reviewers, each finding proved with a probe):
- Security: one buyer spending their own note after a failed send could get the round recorded as settled for
  everyone with no strike (high); another site could make visitors' browsers join and get their addresses banned;
  without TRUST_PROXY every client was one network; an old note could stall pricing and burn reads every tick; the
  round total leaks one buyer's amount to sybils (documented).
- Liveness: a sign whose answer was lost, and an "out" after signing, made the page give up while its order could
  still land (high x2); deadlines could fall just past a lagging page's 30 minutes; a late-landing earlier pass was
  credited to the wrong pass and its dropped buyer kept a strike; a leave during pricing was lost; a short pool
  outage dropped an honest note; two join checks ran before the reads only.
- All fixed as above, and every probe rerun against the fixed code. Page wiring: a round option in the swap box
  (on by default when a coordinator is configured), a Leave button, 2% default slippage in a round; devnet buy and
  sell through rounds both settled.

Internal audit (2026-12-14, 16 blind reviewers, 34 merged findings, each verified against the code with a test;
all confirmed: 1 high, 15 medium, 14 low, 4 info). All fixed, each with a regression test that fails without it:
- Server: a request target that does not parse is a 400 (it ended the process). Every number in the env must be a
  whole number in range (JOIN_MS=120_000 was NaN and switched off the clock and every cap). MIN_ORDERS is 4 or more
  (with 3 the fee sits a few percent under the page's 1.5x cap, so a small gas dip shut every page out). A page's
  order, sign and leave requests count on its order token, so a neighbour on the same network can't spend its budget
  and get it struck. x-forwarded-for is read only from the proxy itself; an address with a port counts as its address;
  TRUST_PROXY=1 with a public BIND and no TRUSTED_PROXIES is refused. The proof check of a join gets at most 300 ms
  of CPU a second, so a flood of made-up tickets slows joins but never signing, leaving or the round's clock.
- Fit: a set as big as the one kept replaces it only if it is earlier in join order (a later read no longer wins a
  tie); a level whose largest set fails the exact check by rounding tries one fewer; a ticket over the 10% fee cap is
  never put in a pass (pending ones wait, the rest leave); a round full of tickets no pass can come from sheds those
  outside the best fit, with no strike; the fee is re-read before every pass; a page that has not checked in for 10
  minutes leaves at pricing, with no strike.
- Sends: a send is credited only when ALL its output notes are in the spending block (two sends of the same total
  make the same output note for a member in both); a round that ended with a send unresolved is still checked; a
  note dropped and back carries its strikes and old token, so a late landing takes back the right strike.
- Page: no answer to a join, a probe, a leave or an order read is never taken as "out" or as an end: it asks again,
  and any stop before signing gets the note out of the round first (withdraw, then leave, each until answered);
  a page out of time leaves, signed or not; a page that can't read the relay quote declines (free); a pass number is
  signed once (shown again, the same order is sent again); a retried join that lost the race to pricing gets its
  token; the page keeps each round output it signs for (nothing secret: the wallet key rebuilds it) and the balance
  counts it, so a coordinator changing the memo (not under the order's signature) can't hide a note from this page.
- The signed pool read is bound as u64 (the pool's width), and a withdraw mark of a join still being checked is never
  the one a flood of marks evicts.

IMD review of 6b50f8c (job 5b9cdddf, 2026-12-14: 3 medium, 11 low; none can move or lose funds). Fixed before launch:
- Each strike records the pass it was given for. When an order signed in pass P lands, only strikes for passes after
  P are taken back (given while that order was already on its way). A note that stalls pass 1, rejoins and settles in
  pass 2 keeps its strike, on its key and on the network it stalled from.
- A page whose /sign gets a definite refusal leaves the round before waiting out its deadline, and Leave pressed
  during that wait takes the Leave path (a status, a /leave) instead of failing.
- A page whose reads fail at signing (its RPC, the quote, a field it can't read) declines after three in a row
  (free), not struck at signBy. A lagging node ("not the pool's right now") is still waited out.
- A kept round output is counted only if its value is what its commitment opens to under the wallet's blinding.
Accepted for launch, to revisit if seen live (a coordinator restart clears strikes, bans and tokens): the shared
proof-check budget (probes and withdraws share it with new joins), per-token rate buckets outliving their ticket,
the per-address join limit shared by probes and withdraws, a late landing found outside send() not ending the
round, the stale-page window (10 minutes) and its sweep before sends are closed, a decline's network strike not
taken back on a late landing, a concurrent join copy refused after the first joined, a cross-round orphan landing
not clearing the open round's tickets, later small tickets displacing an earlier one at the size cap, and
TRUSTED_PROXIES entries matched as exact strings.

Ask Tacit before launch: how its settle service prices a swap fee (ETH and WIT), what happens to a mixed batch
when one member fails, which proving lane a swap uses, and whether the swap signature can bind the pool id.

Still to do: wiring `batchSwap` into the page (with the relay-status check and the self-send fallback), hosting
the coordinator server, Tacit's answers, then one live paid batch on the TEST pool to confirm 17.4.
