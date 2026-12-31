# Archive: audit brief

Archive is a series of 512 NFTs (1-of-1s), each held privately inside Tacit's pool on Ethereum mainnet. Each piece is its
own small contract that Tacit's `ConfidentialPool` treats as a **CDP controller**: minting a piece is opening a Tacit
CDP position whose collateral is TAC/cETH LP shares (the "backing") and whose debt is one unit of the piece's own
private asset (the NFT, held as a private note). The controller can only accept or reject what the pool asks; it never
holds funds. A paid sale (tickets, a block-hash random draw, waves) decides who may mint which piece, and every mint
also mints an ERC-20 reward (ARCHV) to the minter. ARCHV has a time-based trading tax on its own Uniswap V2 pool. A
public notice board (`ArchiveBoard`) records listings and bids for resales; it holds nothing. A ticket market
(`ArchiveTicketMarket`, new) sells unminted tickets for ETH, escrowing the buyer's ETH until the ticket reaches them.

The series is live on Ethereum mainnet (deployed December 2; sale `0x38fb67B3cae065D1a7C284C9ccE6Bf08d2138e4a`, sold
out). Those contracts can't change. The ticket market was deployed against that sale on December 3:
`0xFe14F246C0277DfB0192b6Af824b30C2Cabdcd51` (block 26552510, 7,200 / 21,600-block windows), built from this branch's
source as committed with the seventh review's changes, and verified on Sourcify (full match).

The code under review is the latest commit on `main` of
[github.com/mylesdaughtry/archive-contracts](https://github.com/mylesdaughtry/archive-contracts) (a folder copy carries
`AUDIT-SHA256.txt` instead: the SHA-256 of every in-scope file). Tacit is at commit `71237ff`. Dependencies are copied
into `contracts/lib/` (no submodules), so a plain `git clone` builds and tests.

## This round: ArchivePayouts (new, not deployed)

`contracts/src/ArchivePayouts.sol` pays ETH to the wallets backing Archive pieces, in rounds. It stands alone: no other
contract calls it and it calls none (other than sending ETH). Nothing of it is deployed yet, so everything can change.

**How it works.** The artist opens round `n` with `openRound(round, root, total, listHash)`, funding `total` in full from
the ETH sent plus `spare`. The list is a merkle tree over `leafOf(wallet, amount)` (hashed twice). For 180 days anyone can
send `claim(wallet, claims)`; the ETH always goes to `wallet`, once per round. After that anyone can `close` the round and
its leftover goes to `spare`, which only a later round can use. No owner functions besides opening rounds, no upgrade.

**The list rule (off chain).** Every wallet that minted a piece whose backing is still locked, weighted by the LP shares
locked, at most 50,000,000 shares a piece (backing has no upper limit and can be redeemed after 24 hours). It is read at one
block, chosen before a payout is made public. A piece resold privately still pays the wallet that minted it, because its
current holder isn't public. The list tool and the page that claims are not in this repository (shared on request).

**Trust.** The artist decides who is on a list. Once a round is open, nobody should be able to change it, drain it or stop a
listed wallet from claiming.

**Properties we want confirmed**
1. The balance always covers every open round's unclaimed part plus `spare`, in any order of open, claim and close.
2. No wallet is paid twice for a round, and no proof works for another wallet, amount or round's root.
3. A list that adds up to more than its round can't touch another round's ETH.
4. ETH leaves an open round only through a claim from that round's list. The artist can't change or end it early.
5. Reentry from a paid wallet (the artist's included, or an EIP-7702 account) gains nothing.
6. The same `openRound` sent twice opens one round.

**Known and accepted**
- `spare` is the artist's to allocate: a later round can list any wallet. The comments say so.
- The contract can't check that a list adds up to `total`, or that the published file matches `listHash`.
- A wrong root locks a round's ETH for 180 days, then it returns to `spare`. There is no cancel, on purpose.
- If the artist's key is lost, open rounds still pay, but `spare` stays in the contract.
- A wallet that refuses ETH can't be paid elsewhere. ETH forced in by `selfdestruct` is never counted or paid out.
- One claim for several rounds is all or nothing.

**Already reviewed.** Three internal reviews (December 15), answered in this commit: naming the round so a resend can't open
a second one; `listHash` and the ETH sent in `RoundOpened`; comments that overstated the guarantee; a dry run of
`DeployPayouts.s.sol` now writes `.dryrun.json`, and on mainnet the script refuses any other artist address.

**Files:** `contracts/src/ArchivePayouts.sol`, `contracts/script/DeployPayouts.s.sol`,
`contracts/test/ArchivePayouts.t.sol` (13 tests: `forge test --match-contract ArchivePayouts`).

## Next round: WITNESS, contracts and trading code

WITNESS (WIT) is a confidential meme token on Tacit's minted-asset rail: `Witness.sol` is a capped ERC-20 whose only
minter is Tacit's `ConfidentialPool`, and holders receive WIT only as private notes inside that pool. Its market is a
confidential WIT/cETH pool. The design record is `contracts/WITNESS-SPEC.md` (read its first box: older sections
describe superseded plans). WITNESS code is on the `witness` branch.

**Deployed and immutable (mainnet, December 10, dormant):** `Witness` `0xFBA0c16c438153bAf330fB080903e8b34F7f84F9`
and `WitnessCurve` `0x1591280011DE4E03Fd4780e0FBb13cF30F9224bc` (seed release + merkle airdrop). Nothing has been
released from it. **Not deployed:** `WitnessSale` (the fixed-price backer sale, which deploys its own
`WitnessReserve` timelock) and `WitnessArt` (an onchain 1-of-1 drawn from 180 days of the pool's public readings).

**The last review** (IMD, December 13, commit `289986b`: 1 medium, 7 low, 2 info) is answered in the commit after it:
- `WitnessArt`: a dust market can no longer start the 180-day window (minimum reserves, `MIN_WIT_RESERVE` /
  `MIN_ETH_RESERVE`); the constructor requires an initialised pair with WIT on one side (`BadPair`); a quiet day paints
  no ink; today is not drawn as a missed day until it is over; the header no longer claims the readings cannot be
  moved (the day's first caller can trade in the same transaction). The bin cut that can light more than the target
  share is kept deliberately and documented at the cut.
- `WitnessSale`: `buy()` reverts `PoolRetired` once WIT's pool (read from `Witness.MINTER` at deploy) names a
  successor; every buy is rounded down to whole pool units (1e10 wei) with the rest returned, and the caps must be
  whole units. Retirement is deliberately NOT treated as a failed sale (Tacit has said this pool generation will not
  be retired; the guard is the backstop).
- `WitnessCurve` (cannot change): `test/WitnessAirdropTree.t.sol` rebuilds the live `AIRDROP_ROOT` from the committed
  tree's leaves and checks they sum to exactly `AIRDROP_TOTAL` (3,150,000e8), are non-zero and index-unique, and that
  every published proof verifies. The tree file itself (`deployments/witness-airdrop-15pct.json`) lists holder wallets
  and stays out of the repo, so those tests skip on a clean clone.
- The `DepositExists` front-run on `claimAirdrop` (info) is handled client-side when claiming is wired: the copied
  deposit funds the claimant's own note.

**In scope:**
1. `contracts/src/Witness.sol`, `WitnessCurve.sol`, `WitnessSale.sol`, `WitnessReserve.sol`, `WitnessArt.sol`;
   `contracts/script/DeployWitness.s.sol`, `DeployWitnessSale.s.sol`, `DeployTestLaunch.s.sol`; their tests.
2. **New this round: the off-chain trading code** in `mint/` (spec §17): `witness-trade.js` (swaps, wraps, the relay
   fee and tip logic), `witness-coordinator.js` + `coordinator-server.mjs` (the multi-buyer batch coordinator and its
   HTTP front), `witness-batch-client.js` (the buyer's side of a round, run in the browser), `tacit-lite.js`,
   `chain.js`, `pool-records.js`, `witness-config.js`, and three test files. The coordinator is built but not hosted,
   and the page that loads it is not published. Its two internal reviews and the rules it must keep are in spec §17.9.

**What we most want checked in the trading code:** that no buyer's spend key or note secret ever leaves the buyer's
side; that a signed order cannot be replayed after its deadline or run in another pool; that one buyer cannot make a
round record someone else's order as settled, or strike an honest buyer; that the fee charged is exactly one fee per
order per round, bounded by the relay's own quote; and that a relay error can never lose or double-spend a note.

**Out of scope:** the Archive contracts (reviewed in the rounds below); Tacit's pool and SDK. `mint/vendor/` is not
republished here: `mint/vendor/tacit/NOTICE` and `mint/vendor/tacit-trade/NOTICE` name the upstream commits of
github.com/z0r0z/tacit to copy `dapp/` from (and the two wallet files carrying small hand-ported upstream fixes).

**Running it:** `cd contracts && forge test` (fork tests need `MAINNET_RPC_URL` with archive access). For the trading
code, copy Tacit's `dapp/` files into `mint/vendor/` as the NOTICE files say, then
`cd mint && node --test witness-coordinator.test.mjs witness-fees.test.mjs witness-trade.test.mjs` (53 pass, 1
skipped: the live-network test, enabled with `WITNESS_LIVE=1`).

## Previous round: the ticket market, after its second review

The fourth outside review (IMD, December 1) was of commit `7fae358`; its fixes are in `1b23edc`, which is what mainnet
runs. The fifth (IMD, December 2 to 3) was the ticket market's first, of commit `b270a1f`: 2 medium, 3 low and 2 info,
all fixed in `0ceb3c3`. The sixth (IMD, December 3) re-reviewed it at `b253521`: 2 medium, 2 low and 1 info. One is
fixed in the contract (a buyer can no longer hold two open deals on one ticket); the other three findings are limits of
the design the market can't close on-chain, now described as they really are, with the rules the mint page follows; the
info is fixed in the tests (see "Sixth review" under "Already reviewed"). The seventh (IMD, December 3) re-reviewed it
at `e8b0261`: nothing above info. Its three info findings: a missing test (added), and an on-chain option for each of
two kept limits (low 3 and low 4), left as limits (see "Seventh review"). Since `e8b0261` the market's source changed
in its header comment only, and `ReceiptProof.sol` only by the formatter. **The code for this round is on the
`ticket-market` branch.**

1. **`ArchiveTicketMarket.sol` (changed since the fifth review) and `ReceiptProof.sol`. The main focus.**
   `ArchiveSale` (immutable, deployed) moves a ticket only by `transferTicket` (the holder offers it) and `acceptTicket`
   (the receiver takes it, from its own transaction), so no contract can hold a ticket in escrow. The market escrows
   the buyer's ETH instead:
   - **List and buy.** `list` (the holder, an unminted ticket, up to 30 days; not while a deal of theirs for that ticket
     is open), `unlist`, `buy` (the exact price, from a wallet; the seller must still hold it, unminted, with no offer to
     anyone but this buyer; not while the buyer is the buyer or the seller in another open deal for that ticket). A
     deal is keyed by (ticket, seller): one open deal per seller per ticket, and one per buyer per ticket (`buying`), so
     one delivery can't settle two deals, and a deal that can't close blocks only its own parties.
   - **The seller is paid within the payment window**, `PAY_BLOCKS` (21,600 blocks, ~3 days) after the purchase:
     `release` (the buyer holds the ticket now) or `releaseWithProof`: a receipt proof of `ArchiveSale`'s own
     `TicketTransferred(ticket, seller, buyer)` log, in a block from the purchase block to the end of the window, and
     never while the seller holds the ticket again. The header is checked with Solady's `BlockHashLib` (BLOCKHASH for 256
     blocks, then EIP-2935's history for 8191); the receipt comes out of the header's receipts trie by a
     Merkle-Patricia proof (`ReceiptProof.get`), and the log is matched exactly (`ReceiptProof.hasLog`).
   - **The buyer is refunded** by `refund` (more than 7,200 blocks after the purchase, the seller still holds the ticket,
     and has no offer of it to the buyer standing unless it's minted), `refundWithProof` (a receipt proof of
     `TicketTransferred(ticket, seller, X)` with X not the buyer, in a block strictly after the purchase block, while the
     buyer doesn't hold it and no offer to the buyer is standing unless it's minted), or the seller's `cancel` (the
     seller still holds it, with no offer to the buyer standing unless minted).
   - **The design rule: a refund never rests on a missing proof.** Whoever accepts a ticket writes that transaction's
     receipt, and an EIP-7702 account can log enough in it that no transaction can carry the proof (EIP-7825's 2^24 gas
     cap, EIP-7623's calldata floor). So each proof only pays the party the transfer works against, and making a
     receipt unprovable only blocks the other side's proof: the ETH stays locked, and neither side gets it. A seller
     who hides a transfer elsewhere that way can still be paid for a delivery inside the payment window, never later.
   - No owner, no fee, no pause, no upgrade. Payouts use Solady's `forceSafeTransferETH`.
2. **`DeployTicketMarket.s.sol`:** deploys it against `SALE` if that's set, else the sale in
   `deployments/archive-<chain id>.json` (read only when `SALE` isn't set), after checking that address is an
   `ArchiveSale` with ticket transfers.
3. **The fourth review's fixes (`1b23edc`, already deployed).** Please confirm each is closed:
   - **`ArchiveSale.setOpen(true)`** also requires every piece to ask this sale (`SALE()`) and to share N° 001's
     minimum, backing pool, hold, redeem window, minter and supply (`_settingsOf`), so a piece the artist made another
     way can't open the sale. The first opening costs ~6.95M gas at 512 pieces (well under 2^24), once.
   - **`ArchiveToken._swapBack`** marks the block only when the swap succeeds: a sell made inside the pair's own flash
     swap (pool locked, so the router's swap fails) no longer uses up the block's batch. `_swapping` still keeps the
     swap from re-entering.
   - **`ArchiveToken._shareOut`:** while fewer than 1 ARCHV can earn, the one-block wait restarts at the current block,
     so queued ETH can't be shared out later in the same block over balances that arrived in it.
   - **`DeployArchive.s.sol`:** the resume check reads every existing piece (and requires 1-of-1s), not just the first;
     the deployments file escapes `NAME` and `DESCRIPTION` (a quote or line break used to break it).


Please confirm the sixth review's medium 2 is closed (two open deals for one buyer on one ticket, and the mirrored
buy-back by a seller with an open deal: `test/audit6/`), that the new `buying` marker is set and cleared on every path
(`buy`; `_close`, `cancel`), and that the three findings kept as limits are now described as they are (below and in the
contract header). The fifth review's seven findings stay closed (`test/audit5/`).

Please try hardest to break properties 12 and 13 below: take a buyer's ETH without delivering, get a ticket and a
refund, get paid while keeping the ticket, get paid for a delivery after the payment window, or make `ReceiptProof`
accept a value or a log that isn't in the block.

**Already decided and accepted for the market** (please don't re-report, but do say if one is worse than described):
- **Freezes with no gain.** A buyer who accepts the ticket and hides it behind an unprovable receipt, or a seller who
  sends it elsewhere behind one, leaves the ETH in the market for good. The party who unlocks it (the seller can't
  `cancel` once the ticket has left; the buyer could hand the ticket back) could demand a side payment. A seller's
  hold on the deal ends with the payment window: a delivery after it earns nothing, by `release` or by proof.
- **The buyer's accept is the delivery, and it can land after the payment window.** ArchiveSale's offers never expire
  and the market can't end one, so an offer made in time but accepted after the window pays no one: the buyer has the
  ticket and the ETH stays here for good. The buyer, not the seller, picks that block (sixth review, medium 1). The
  seller's defence: an offer still unaccepted at the end of the window is taken back (`transferTicket(ticket,
  address(0))`) and the deal cancelled, in block openedAt + `PAY_BLOCKS` at the latest; the buyer is refunded and can
  no longer accept. The mint page calls a sale off that way (take back the offer, then `cancel`), shows a seller whose
  offer waits that deadline (with an alert from 600 blocks before it), and won't send a buyer's accept from 50 blocks
  before the window's end, rechecked on-chain right before sending. Not done on-chain: recording a timely offer and then paying a later direct
  seller-to-buyer delivery (the judge's suggestion) would let a seller record an offer, take it back, park the ticket
  behind an unprovable receipt and re-offer whenever it suits them, which is the fifth review's medium 2 again.
- **A transfer elsewhere in the purchase's own block can't refund.** The market can't order two events inside one
  block, so `refundWithProof` counts only blocks after the purchase's (the fifth review's low 3). A seller who lands a
  transfer elsewhere behind the buy, in its block (a bundle, or a lower tip), freezes the ETH with no unprovable
  receipt (sixth review, low 3). The deal can still close: the ticket reaches the buyer inside the window (the seller
  is paid), or comes back to the seller's address (`cancel`, or `refund` after 7,200 blocks), or that address sends it
  elsewhere in a later block (`refundWithProof`; both refund the buyer). A freeze with no gain. The page tells a buyer whose purchase block holds such a transfer after the purchase's own log
  that the deal is frozen and how it can end, rather than have them wait for a refund, and suggests sending purchases
  through a private transaction service (a seller who is or pays the block's builder can still do it).
- **After a transfer anywhere but to the buyer, the deal is closed before anything else.** The buyer is then owed the
  refund (for the proof's 8191 blocks). If the ticket reaches the buyer while the deal is open, the buyer can accept it,
  move it on and still take the refund: the market keeps no record of a delivery (sixth review, low 4; the fifth
  review's low 4 closed only the other order). So nobody offers the ticket to the buyer until the deal is closed:
  `refundWithProof` first (anyone can call it; the page's "send a ticket" does that first when the receiver is the
  buyer of an open deal for it, and refuses the seller's own send after such a move: the seller calls the sale off). A hand-over to itself (ArchiveSale lets a holder offer
  a ticket to its own address) counts as such a transfer, like a `cancel`.
- **Proofs have a window of ~27 hours** after the transfer (8191 blocks). The mint page builds and submits them.
- **Process rules the mint page enforces, not the contract:** the seller offers the ticket only to the buyer's own
  address (a transfer to any other wallet, even one the buyer names, lets the buyer take the ETH back); not before the
  purchase (an offer made first is the buyer's to take); and not within 600 blocks of the refund opening (an offer
  landing after a refund is the buyer's to accept). The page rechecks the deal and the time right before sending, and
  shows the seller the deadline to collect.
- **`release` is path-blind:** inside the payment window it pays the seller whenever the buyer holds the ticket, however
  it got there.
- **Small things:** a listing comes back to life if its ticket returns to the old seller; a frozen deal stops only its
  own parties (its seller listing or buying that ticket here, its buyer buying it again); a seller can make a buyer's
  `refund` call revert by offering just before it and withdrawing just after (the buyer can accept instead), and for
  `refundWithProof` that flicker has a deadline: kept up until the proof's 8191 blocks pass, it ends that refund (the
  buyer can still accept); for `releaseWithProof`, a
  `TicketTransferred(seller, buyer)` earlier in the purchase block counts (only if the buyer handed the ticket back and
  bought it in that block); `refundWithProof` counts only blocks after the purchase's.

**Already decided and accepted for the rest** (unchanged from the last round): ARCHV trades
untaxed anywhere other than its own V2 pair, including on Tacit (by decision) and on Uniswap v3/v4; removing V2
liquidity is taxed as a buy unless exempt (and before launch only `removeLiquidity` to the owner works, not the `...ETH`
versions); the swap-back sells with no minimum output in small batches, at most one a block; the owner can exempt
addresses; ETH queued for holders waits while less than 1 ARCHV can earn it. See "Known limits" below.

## Scope

| File | Code lines | Priority | What it does |
|---|---|---|---|
| `contracts/src/ArchiveTicketMarket.sol` | 177 | **high (this round)** | **New: the ticket market** (changed since the fifth review). Listings, purchases (ETH escrowed), `release` / `releaseWithProof` to the seller, `refund` / `refundWithProof` / `cancel` to the buyer. Reads `ArchiveSale.ticket` and `offeredTo`; holds ETH only for open deals. |
| `contracts/src/ReceiptProof.sol` | 170 | **high (this round)** | **New:** strict RLP reading, a Merkle-Patricia proof walk (32-byte references only), and a receipt's log search (status, typed receipts, exact topics, or all but a differing last). Tested on real mainnet receipts of every type. |
| `contracts/script/DeployTicketMarket.s.sol` | 28 | low | **New:** deploys the market for the deployed sale. |
| `contracts/src/ShieldedEdition.sol` | 139 | **high** | Base CDP controller: supply cap, collateral check, mint/close/liquidate/top-up hooks (`onlyPool`), redeem window, `tx.origin` minter gate. |
| `contracts/src/ArchiveEdition.sol` | 212 | **high** | One piece: LP-share collateral, fee-index snapshot at mint, growth/files/backing views, `MIN_HOLD` before redeem, the sale hooks in `_afterMint`, live `tokenURI()`. |
| `contracts/src/ArchiveSale.sol` | 270 | **high** | Tickets at a price (wallets only), the draw (lazy Fisher–Yates on the next block's hash, read from EIP-2935's history for 8191 blocks, then a fixed fallback), waves (`waveCap`), two-step ticket handover (`transferTicket` offers, `acceptTicket` takes, from the receiver's own transaction), `mayMint` / `onPieceMinted` for pieces, artist controls (opening only once priced and every piece is this sale's, with the same settings), `withdraw`. |
| `contracts/src/ArchiveToken.sol` | 307 | **high** | Solady ERC-20 minted only via the sale, once per piece, scaled by backing up to `MAX_SHARES`, plus a reserve share to the artist. Its Uniswap V2 pair (adopted if it exists), `seedLiquidity`, `launch()` (only once seeded), the time-based trading tax, the burn, the ETH swap-back (once a block) and the pro-rata ETH dividends (queued, shared out a block late; `claim`). **Reviewed in the third review; this round: its fixes.** |
| `contracts/src/ArchiveFactory.sol` | 56 | medium | CREATE2 deploys of pieces (salt = artist ‖ seed), `archiveOf(artist, seed)`. |
| `contracts/script/DeployArchive.s.sol` | 390 | medium | Deploys renderer, factory, sale, token (CREATE2), links the token, deploys 512 pieces 4 per transaction; resumable; refuses mismatched settings; on mainnet, refuses a broadcaster other than `ARTIST`. |
| `contracts/src/ArchiveRenderer.sol` | 496 | low | View-only on-chain SVG renderer (assembly). Can't move value; worth checking it can't revert or run out of gas for any seed 1–512 / file count. |
| `contracts/src/ArchiveBoard.sol` | 26 | low | **New (Dec 1): the public notice board** (listings, bids, replies, published redeem keys). One function that emits a log after checking the number is in the series, the kind and the size. No value, no storage, no owner. Worth confirming it can't hold or block anything. |
| `mint/app.js`, `mint/tacit-lite.js`, `mint/pool-records.js`, `mint/chain.js`, `mint/config.js` | ~2,100 (JS) | optional; **sale and board code recommended** | Not in the public repository (shared on request). The mint page: wallet connection, Tacit sign-in (the signature *is* the user's Tacit key), proof requests, the zap transaction, the redeem, and **(new, Dec 1) the private sale by link**: offer/countersign/settle over Tacit's OP_OTC, the buyer's payment (wrap), per-sale key derivation, the redeem-key handover and its encrypted storage/backup, witnesses rebuilt from chain logs and checked against the pool's root; and **the board**: reading and checking posts, listing, replies, standing bids (Tacit's OP_BID: presigned by the buyer, filled by the holder), publishing a piece's redeem key. Wallet-side code that moves value; worth a look for key handling and what each side checks before paying or filling. |

**Out of scope (external, assumed correct):** Tacit's `ConfidentialPool`, SP1 proof program, relay and router;
Solady; forge-std. `ShieldedEditionFactory.sol` and the `art/` folder aren't used by the series.

## How it works

- **Mint.** The collector buys a ticket (`ArchiveSale.buy`), the next block's hash draws their number (`draw`), then
  one transaction: Tacit's router swaps ETH→TAC, adds liquidity, shields the LP shares, and settles one proof
  (`OP_WRAP_CDP_MINT`). The pool calls `ShieldedEdition.onCdpMint` → `ArchiveEdition._afterMint`, which requires
  `ArchiveSale.mayMint(tx.origin)` (the ticket holder) and then calls `ArchiveSale.onPieceMinted(tx.origin, shares)`,
  which records the mint once and calls `ArchiveToken.reward`.
- **Hold and redeem.** `onCdpClose` → `_beforeRedeem` refuses until `MIN_HOLD` (24 h) after mint; the holder burns the
  note and signs with the position key; the pool releases the LP shares to them.
- **Transfer / sale / gift** are pool-only operations on the private note; no controller is called.
- **Art** follows the pool's fee index (`sqrt(rA·rB)/totalShares`) since the piece's mint: one file per 1%.

## Roles and trust

- **Pool** (`POOL`): the only caller of the CDP hooks.
- **Artist** (deployer): sets the sale's price, open/closed, wave cap and payout; links the token once, before any mint.
  Also chooses every piece's config at deploy (it can deploy any seed with any settings until that seed exists).
- **Anyone:** `draw`, `withdraw` (pays the payout address only), mint if they hold the drawn ticket.
- **`tx.origin`:** the pool doesn't tell the controller who receives the mint, so the sale binds a mint to the ticket
  holder's own transaction.

## Properties we want confirmed

1. Each piece mints at most once (`MAX_SUPPLY = 1`; redeemed units can't be re-minted).
2. Only the holder of a piece's drawn ticket can mint it, and only a genuine piece of this series can use the sale.
3. Tokens are minted only through a real backed mint, at most once per piece, never more than the cap allows.
4. A minted piece's backing can be redeemed by note + position key after the hold, and by nobody else; no path lets the
   artist, the sale or the token touch it.
5. A hook can't be made to revert a mint that should succeed (e.g. through the token or sale), except as documented.
6. The draw can't be chosen or predicted by the buyer (a block builder can steer it: see the known limits), and every
   number is drawn once.
7. Waves: no ticket is sold past `waveCap`; the cap can't drop below what's sold.
8. Sale ETH only ever goes to `payout`.
9. The deploy script never links a wrong token, never mixes settings across a resumed run, and every transaction fits
   EIP-7825's 2^24 gas cap after forge's padding.
10. The token's tax: only trades with `PAIR` are taxed, at exactly `taxBps` for the time since launch; the split is
    burn 56.25% / holders 37.5% / team 6.25% of each tax; nothing trades before launch except the owner's (or an exempt
    address's) liquidity moves; the swap-back can't be used to block or redirect a trade, or forced more than once a
    block; dividends are never more than the ETH received, follow balances exactly across transfers, mints and burns,
    go only to balances held before the block's first movement, and exclude the pool and the token; nothing can make a
    later mint's reward revert; the owner can't change rates, split or pool, or exempt the pool.
11. The board (`ArchiveBoard`) holds nothing and changes nothing but its log: it can't receive value, keep state, or
    block, move or delay a trade, a mint or a redeem. A published redeem key gives nobody a way to take a piece's
    backing (liquidation and top-ups revert; a redeem must burn the note).

12. **The ticket market:** a buyer's ETH goes to the seller only if, within the payment window, the ticket went from
    that seller to that buyer from the purchase on (or the buyer holds it), and never while the seller holds it again;
    it goes back to the buyer only if the ticket is still with the seller a day on, went from the seller to someone
    else after the purchase, or the seller calls the deal off holding it, and never while an offer of it (unminted) to
    the buyer stands; no deal's ETH can pay another deal or anyone but its buyer and seller; one delivery settles at
    most one deal; nobody gets both the ticket and the ETH (the one known case, a delivery while a deal stays open after
    a stray transfer, is under the accepted limits); one seller's dead deal never stops another holder listing or
    selling the ticket; a receiver that refuses ETH or re-enters can't block or double a payout.
13. **`ReceiptProof`:** given a genuine receipts root, `get` returns only a value genuinely stored under the key, and
    `hasLog` reports only a log genuinely in that receipt, from a successful transaction; `BlockHashLib.verifyBlock` and
    `toShortHeader` read the same header, so the root is that block's.

## Known limits (accepted, documented)

- **`tx.origin` gate.** A contract the ticket holder calls while their drawn piece is unminted could submit a settle
  that mints it to someone else (who must put up the backing). The loss is the ticket; the page tells holders to mint
  promptly.
- **Randomness** comes from the next block's hash. The builder of that block can steer it, not just bias it: it controls
  the block's contents, so it can make any remaining number come up for a ticket, at almost no cost (the third-round
  internal review showed this). Funds are never at stake, only which piece a ticket gets; the series accepts that
  rather than use a VRF, and the page says only that the buyer can't know or choose the number. The hash is read from the EVM for 256
  blocks, then from EIP-2935's history contract for 8191 (~27 h), so a late draw gets the same number. A ticket nobody
  draws for longer gets a fixed fallback number (known in advance, never a fresh roll): its holder can at most prefer
  that one known number by keeping everyone from drawing for 27 hours. Purchases and new waves draw what's pending, but
  once a wave is full or the sale is closed nothing does, so the artist (or anyone) calls `draw` after each wave sells
  out and on closing (`LAUNCH.md`). A lapsed ticket's fallback also changes the numbers left for later pending tickets.
- **Relay dependence.** Mints need Tacit's relay to prove `wrapcdpmint` (it does today) within its daily budget; top-ups
  are refused by the relay for non-cBTC collateral, so pieces can't be backed later.
- **Privacy.** Mints and redeems are public (a 1-of-1 is a "crowd of one"); ownership and transfers are private.
  The board is public by design: a post shows the address that made it, and a board trade's settle shows who sent it,
  so listing from the holding wallet links it to the piece. Private sales by link stay private.
- **Board posts are unchecked on-chain.** Anyone can post anything about any number; the page verifies every post
  against the chain (notes in the pool and unspent, keys that open the position, signatures, deadlines) and ignores the
  rest. A `WITHDRAW` hides only posts by its own sender.
- **The ticket market** (see "This round"): spiteful freezes with no gain, a late accept that pays no one, a
  ~27-hour proof window, and seller rules the mint page enforces (offer only to the buyer, only after the purchase, not
  near the refund opening; take back an unaccepted offer and cancel by the end of the payment window; after a stray
  transfer, close the deal before anything else).
- **The token** is speculative: nothing backs it. Its tax applies only to the Uniswap V2 pair it creates: a pool
  elsewhere (Uniswap v3/v4, before or after launch) would trade untaxed. Removing liquidity from the pair is taxed as a
  buy unless the owner exempts the remover. The swap-back sells with no minimum output (sandwichable), which is why its
  batches are small. Holder ETH that a contract can't claim stays in the token. The owner can exempt any address but
  the pool. **ARCHV on Tacit is allowed, untaxed** (decided December 1): anyone can register it in Tacit's pool
  (`registerWrappedAuto`), open a Tacit pool for it and trade it there, publicly or privately, with no ARCHV tax; a
  fork test confirms it, including before launch. A Uniswap v4 hook taking the tax in ETH (as the artist's QuoPull does, after its audit flagged transfer
  taxes on v4) was considered; the V2 transfer tax was kept (decided December 1) for its simplicity and V2 support.

## Already reviewed

An independent review of the December 1 changes (token, sale hooks, waves, deploy script) found one real bug and three
smaller issues; all four are fixed and covered by tests:
1. `setToken` accepted any address and could never be undone (a wrong link would brick every mint) → it now requires
   an `ArchiveToken` whose `SALE` is this sale.
2. A ticket drawn 256+ blocks late used a hash its holder could see in advance → re-anchored to a fresh block
   (superseded: the second review showed the re-anchor itself was a re-roll; see below).
3. A resumed deploy didn't check existing pieces' settings → it now refuses a mismatch.
4. A rerun reset a price or wave changed by hand → price and first wave apply only before the sale starts.

A second, automated review (IMD, December 1, of commit `438f7db`: flow, economics, math; the permissions reviewer
couldn't clone) found no way to steal, lose or freeze backing, and confirmed with failing tests:
1. **Medium: a holder could re-roll their number.** It's public once the deciding block exists; declining it by not
   drawing for 256 blocks got a re-anchor and a fresh number → the hash now comes from EIP-2935's history contract for
   8191 blocks, then a fixed fallback (no fresh roll); a failed history read reverts rather than falling back (no
   gas-starving into the fallback); `setWaveCap` draws pending tickets. Tests: `ArchiveSale.t.sol` "late draws", and a
   fork test of the live history contract.
2. **Low: a redeem window shorter than the hold would lock the backing forever** (not the shipped settings) → the
   `ArchiveEdition` constructor and the deploy script's preflight refuse `0 < REDEEM_WINDOW <= MIN_HOLD`.
3. **Low: a contract wallet's ticket could never be minted** (the mint checks `tx.origin`) → `buy` requires
   `msg.sender == tx.origin`, and `transferTicket` only hands tickets to plain wallets or EIP-7702 accounts.
4. **Info: docs disagreed with the settings** (hold "7 days", token cap "1.85B shares ≈ 1 ETH") → corrected to 24 hours
   and 9.25B shares ≈ 5 ETH (up to 10M + 2.5M reserve tokens per piece); the script's default cap is now 1,000× the
   minimum.

A third automated review (IMD, December 1, of commit `8a7cf7d`: math, flow, permissions, economics, then a judge who
reproduced and merged) found 3 medium, 3 low and 2 info, all in the token and the ticket handover, all confirmed and
fixed. Its three proofs are in `test/audit3/` and pass; the rest are in `test/ArchiveTokenAudit3.t.sol` and the fork
tests.
1. **Medium: a lone holder could overflow the dividend accounting and stop every later mint** (eligible supply pushed
   to 1 wei, then distribute and claim back) → ETH waits while less than 1 ARCHV can earn it; `SafeCastLib` casts.
2. **Medium: anyone could create the pair at the token's predictable address first, so the token couldn't deploy** →
   the constructor adopts an existing pair. Fork test on the real V2 factory.
3. **Medium: a 0-token "sell" forced swap-back batches, many per transaction, and borrowed ARCHV could take holders'
   ETH within one transaction** → one swap-back a block, only on a sell of at least 0.01% of supply; holders' ETH is
   shared out a block late, over balances held before that block's first movement.
4. **Low: 1 wei of WETH and `sync()` before seeding blocked the router's `addLiquidityETH`, and a split workaround could
   be front-run** → `seedLiquidity` adds the first liquidity in one call. Fork test with the grief on real V2.
5. **Low: ARCHV sent to `address(0)` kept earning ETH nobody could claim** → transfers to `address(0)` revert.
6. **Low: a ticket could still be handed to an undeployed smart account** → two-step handover; the receiver accepts
   from its own transaction.
7. **Info: before launch the router's `removeLiquidityETH*` can't pull liquidity** → documented (use `removeLiquidity`
   to the owner).
8. **Info: ETH sent by the router outside a swap-back was booked nowhere** → refused.

An internal review (our own fused method, December 1, of commit `1132df4`: 12 blind specialists, adversarial
verification with throwaway PoCs against the real pool, then a synthesis against this brief) found nothing critical,
high or medium: 9 low and 4 info. Fixed (item 5 above): the sale's open check (N2), the deploy's `DESCRIPTION` check
(N3), the launch check (N5), the `ARTIST` check (N6), the randomness and late-fallback wording, and the README's stale
defaults (N10). Not changed, for now:
- **N1, low:** after launch, adding liquidity through the router is a taxed sell that can run the swap-back partway
  through the add, so the LP gets slightly less liquidity than the router computed (roughly the batch's share of the
  pool). LPs can add in a block with nothing pending, or be exempted.
- **N4, low:** the deploy writes its manifest during simulation, keyed by chain id; a partial broadcast lists every
  piece. The open check (N2) covers a partial series on-chain; `LAUNCH.md` has the real deploy run in a fresh shell.
- **N7, low:** `tokenURI()` needs up to ~28M gas for a grown piece, over EIP-7825's per-transaction cap, so it's for
  off-chain reads (`eth_call`) only; an on-chain caller can't read a piece past ~63 files.
- **N8, low (page):** enough board spam would slow the page's board to a crawl (it checks every post); private sales are
  unaffected.
- **N9, low:** the deploy's numeric settings have no unit or range checks (today's values are correct).
- **N11, info:** anyone can deploy a look-alike piece through the shared factory; the canonical lookup is
  `ArchiveSale.pieceOf` / `archiveOf(ARTIST, seed)`, which the page uses.
- **N12, info:** the script's CREATE2 deploys can be front-run, to waste gas only.
- **N13, info:** no invariant tests or recorded static-analysis run yet.

A fourth automated review (IMD, December 1, of commit `7fae358`: economics, flow, permissions, math; the judge didn't
finish, so we checked each finding against the code ourselves) found 4 low and nothing critical, high or medium, and
confirmed the third review's fixes, the guards and the board. All four are fixed; its two proofs are in
`test/audit4/` and pass, the rest are in `test/ArchiveAudit4.t.sol`, and a dry run checked the deployments file.
1. **Low (two reviewers): `setOpen` checked only that each number had a piece**, not that it was this sale's: a piece
   the artist made by hand (no sale, another minimum) still opened the sale, and the resume check read only the first
   piece → `setOpen` checks every piece's sale and settings; the script checks every existing piece.
2. **Low: a sell inside the pair's lock made the swap-back fail but still used up the block's batch** → the block is
   marked only on success.
3. **Low: while fewer than 1 ARCHV could earn, queued ETH could be shared out mid-block** to a balance that arrived in
   that block → the wait restarts at that block.
4. **Low: a quote or line break in `NAME`/`DESCRIPTION` broke the deployments file** (and so `verify-archive.sh`) →
   escaped.

Leads the reviewers dropped: the swap-back sells just ahead of the seller's own trade (a tight slippage limit can
revert that one trade); the script narrows integer settings before range checks (close to N9 above); Solady's ERC-20
gives Permit2 an unlimited allowance by default (a holder still has to sign a Permit2 permit; the pool's and the
token's own ARCHV can't be moved that way).

Two internal reviews of the ticket market (December 2, independent reviewers with throwaway PoCs against the real
`ArchiveSale`) found, and we fixed before this round:
1. **Critical (first design): a buyer could hide a delivery and take the refund** by bloating the accept
   transaction's receipt past any provable size (EIP-7702 logs); the refund then rested on the seller's missing proof
   → redesign: refunds need the ticket still with the seller, or a proof that it went elsewhere.
2. **High (first design): an offer landing after a refund request could be accepted, moved on and refunded in one
   block** → gone with the redesign (no refund while the ticket isn't with the seller).
3. **High (first design): an offer to the buyer followed by the seller minting froze the refund** (the offer can then
   never be accepted or withdrawn) → `refund` and `cancel` ignore the offer once the ticket is minted.
4. **Medium: `cancel` with an offer to the buyer standing let the buyer accept it after the refund** → `cancel` needs the
   ticket with the seller and no offer to the buyer.
5. **Medium/low: process mistakes** (offering to another wallet, offering late, offering before the purchase) → the
   page's rules above, documented. **Gas:** `ReceiptProof.str` copies with `mcopy` (a byte loop cost ~285 gas a byte).

**Fifth review** (IMD, December 2 to 3, of commit `b270a1f`: the ticket market's first outside review; three reviewers
and a judge). It found 2 medium, 3 low and 2 info, and nothing critical or high. All are fixed. The reviewers' proofs,
adapted to the fixed contract, are in `test/audit5/` and pass (each now shows the attack refused); the rest are tests in
`ArchiveTicketMarket.t.sol` and `ReceiptProof.t.sol`.
1. **Medium: `releaseWithProof` paid a seller who held the ticket again.** A seller who delivered, got the ticket back
   and still held it could be paid by proof of the first delivery → refused while the seller holds it (`WithSeller`).
2. **Medium (info for the judge): the seller kept an open-ended option on the deal.** A seller who parked the ticket
   elsewhere behind an unprovable receipt could deliver whenever it suited them, months later, at the old price
   (`release` was path-blind and had no end) → the payment window: `release` and `releaseWithProof` pay only for a
   delivery within `PAY_BLOCKS` (~3 days) of the purchase.
3. **Low: a transfer earlier in the purchase block counted for a refund by proof** (it may have come before the
   purchase) → `refundWithProof` needs a block strictly after the purchase's.
4. **Low: `refundWithProof` ignored a standing offer to the buyer,** unlike `refund` and `cancel`: after a stray
   transfer, the buyer could take the refund and then accept the ticket → refused while that offer stands
   (`OfferedToBuyer`).
5. **Low: a dead deal blocked the ticket for every later holder.** A 1-wei self-deal, an ordinary transfer and 8191
   blocks left a deal nobody could close, and `list` refused that ticket for good → deals are keyed by (ticket, seller),
   so it blocks only that seller.
6. **Info: `SALE=0x…` didn't work without the deployments file** (the default was read first) → read only when `SALE`
   isn't set.
7. **Info: the proof fixtures didn't cover every trie shape** → they now include branch, even and odd leaf and even and
   odd extension nodes, and one-, two- and three-byte keys (blocks of 2 to 40, 129 to 144 and 257+ transactions), and a
   test checks the coverage.

**Sixth review** (IMD, December 3, of commit `b253521`: the ticket market's re-review; four reviewers and a judge).
2 medium, 2 low and 1 info, nothing critical or high. The judge's attached proof and the other cases are in
`test/audit6/` (12 pass).
1. **Medium: the buyer's accept, not the seller's offer, set the delivery block,** so a timely offer accepted after the
   payment window left the seller unpaid and the ETH locked, at no cost to the buyer → a limit of the design (offers
   never expire), now described as such, with the seller's defence (take the offer back and cancel by the end of the
   window) in the contract header and the page. The suggested on-chain checkpoint was not taken: it reopens the fifth
   review's medium 2 (see the accepted limits). On record: `test_limit_an_accept_after_the_payment_window_pays_no_one`,
   the defence and the last-block control.
2. **Medium: with deals keyed by (ticket, seller), a buyer could open a second deal on a ticket beside a stuck one, and
   one delivery paid both sellers** (and, mirrored, a seller with an open deal could buy the ticket back so `refund`
   paid its old buyer) → fixed: `buy` refuses a buyer who is already the buyer (`buying`) or the seller of an open deal
   for that ticket. Anyone else can still buy it, so a dead deal still blocks only its own parties.
3. **Low: a transfer elsewhere behind the buy, in the purchase's own block, can never refund,** with no unprovable
   receipt needed → a limit (no ordering inside a block), now listed as such with the page's response. On record.
4. **Low: the fifth review's low 4 was closed in one order only:** after a stray transfer (even a hand-over to itself),
   a buyer who accepts the ticket, moves it on and then takes the refund by proof gets both → a limit (the market
   keeps no delivery record): the rule is to close the deal (`refundWithProof`) before the ticket goes anywhere near the
   buyer, which the page does; a hand-over to itself counts as a transfer elsewhere. On record, both orders.
5. **Info: the EIP-2935 test depended on the toolchain shipping the history contract** (it failed on forge 1.7.1) →
   the test puts mainnet's runtime code at the history address itself and writes the block's slot, so it runs the
   history path on any Foundry version; a new test shows a proof older than 256 blocks fails closed
   (`BlockHashMismatch`) when the history contract is missing.

**Seventh review** (IMD, December 3, of commit `e8b0261`: the ticket market's third pass; reviewers and a judge).
Nothing critical, high, medium or low; three info. It confirmed the sixth review's medium 2 closed (a random walk of
1,500 runs of 160 calls against the real `ArchiveSale`, checked against a model: the `buying` marker is true exactly while
that wallet is the buyer of an open deal), found no way to break properties 12 or 13 outside the accepted limits, found
the three kept limits described accurately and no worse than stated, and found the earlier fixes holding.
1. **Info: `cancel` clearing the `buying` marker wasn't pinned by a test** (with that line removed, all 43 market tests
   still passed) → `test/audit7/SeventhReview.t.sol` pins it: after a cancel the marker is clear and the same buyer
   buys the ticket again. With the line removed, it fails ("cleared by cancel").
2. **Info: the same-block limit (sixth review, low 3) has an on-chain fix:** prove the market's own `Bought` receipt
   in the purchase block too and order the two by receipt index, refusing a second purchase of one seller's ticket in
   one block → not taken for now: it adds a second receipt proof and a storage write to every `buy` to close a freeze
   with no gain that needs the seller to order transactions inside the purchase block; the page's rule stands (a buyer
   whose purchase block holds such a transfer is told, and purchases go through a private transaction service). Kept
   as an option for a later version. Its wording note is fixed: the header and the accepted limits now say the freeze
   also ends if the ticket comes back to the seller's address or is sent elsewhere from it in a later block.
3. **Info: the delivered-buyer limit (sixth review, low 4) has an on-chain option:** refund only on the ticket's whole
   proven way from the seller to its current holder, with no hop to the buyer → not taken (the judge calls it a design
   change with costs): every hop needs a proof within 8,191 blocks of its own block, hiding any hop defeats it at
   today's cost, and it doesn't cover a hand-over to another wallet of the buyer's. The rule stands: close the deal
   (`refundWithProof`) before the ticket goes near the buyer, which the page does first.
   Also from this review: `forge fmt --check` failed on `ReceiptProof.sol` (one signature to wrap): formatted. The
   deployed contracts' sources are left as verified on Etherscan.

## Tests

```
cd contracts
forge test                                                   # all local tests
forge test --match-path 'test/{ReceiptProof,ArchiveTicketMarket}.t.sol'      # this round: 38 pass
forge test --match-path 'test/audit5/*'                                       # the fifth review's proofs: 5 pass
forge test --match-path 'test/audit6/*'                                       # the sixth review's cases: 12 pass
forge test --match-path 'test/audit7/*'                                       # the seventh review's test: 1 pass
RENDERER_PARITY_ALL=true forge test --match-path test/ArchiveRenderer.t.sol   # renderer = JS art for all 512 seeds
MAINNET_RPC_URL=<archive RPC> forge test --match-path 'test/fork/*'          # 17 pass on a mainnet fork (block 26,529,800)
```

- `forge test` (forge 1.8.4): 182 pass, 33 skipped (the mainnet-fork tests, without `MAINNET_RPC_URL`). The EIP-2935
  test puts mainnet's history contract code in place itself, so it doesn't depend on the Foundry version (also run as
  forge 1.7.1 sees it, with no code at that address).
- Local tests deploy Tacit's real `ConfidentialPool` and public AMM source; the SP1 verifier is the only stand-in.
- Several tests settle the **exact output of Tacit's pinned proof program** (mainnet ELF, sha256 `f7bc327d…`) for this
  code's own pieces: the mint, an LP-backed mint, and a piece's whole life (transfer, OTC sale, stealth gift, redeem).
  `tools/` has the generators and execute-only runners.
- One real Groth16 proof from Tacit's live relay settled through mainnet's real verifier on a fork (November 30).
- **The ticket market:** `ReceiptProof.t.sol` checks real mainnet proofs (`fixtures/receipt_proofs.json`: receipts of
  types 0, 2, 3 and 4, one-, two- and three-byte trie keys, every node shape, each block's header against its real
  hash) and tampering of every kind. `ArchiveTicketMarket.t.sol` runs every path against the real `ArchiveSale`,
  building receipt proofs from the logs it really emits. The mint page's flow (list, buy, send, accept, collect, a
  moved-on ticket paid by proof, a refund, a diverted ticket refunded by proof, calling off, too late to send, a
  delivery after the payment window) also ran end to end on a local mainnet fork with real block headers and receipts,
  after the fifth review's fixes. `tools/receipt-fixtures.mjs` regenerates the fixtures with the mint page's
  `receipt-proof.js` (not in this repository; shared on request).

## Build

solc 0.8.36, via-IR, optimizer runs 1, `bytecode_hash = "none"`, no CBOR metadata (`contracts/foundry.toml`).
`contracts/build/verify/*.standard-input.json` recompile to exactly the bytecode in `contracts/build/bytecode/`.

## Deploy settings (contracts/script/archive.env)

Minimum backing 9.25M LP shares (≈ 0.005 ETH), one file per +1% earned, ticket $5 in ETH, first wave 128, hold 24 h,
token 10,000 per piece at the minimum, counted up to 9.25B shares (≈ 5 ETH), 25% reserve to the artist. Token tax (in
code): sells 90% → −10/min → 10%, buys 20% → 10% after a minute, 10% until 24 h, then 4%; split 1.5 / 2.25 / 0.25 of 4
(holders ETH / burn / team ETH). `TOKEN_TEAM` defaults to the artist, `TOKEN_ROUTER` to mainnet's Uniswap V2 router.
