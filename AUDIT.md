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
out). Those contracts can't change. The ticket market is not deployed yet: it would be deployed against that sale.

The code under review is the latest commit on `main` of
[github.com/mylesdaughtry/archive-contracts](https://github.com/mylesdaughtry/archive-contracts) (a folder copy carries
`AUDIT-SHA256.txt` instead: the SHA-256 of every in-scope file). Tacit is at commit `71237ff`. Dependencies are copied
into `contracts/lib/` (no submodules), so a plain `git clone` builds and tests.

## This round: the ticket market, after its first review

The fourth outside review (IMD, December 1) was of commit `7fae358`; its fixes are in `1b23edc`, which is what mainnet
runs. The fifth (IMD, December 2 to 3) was the ticket market's first, of commit `b270a1f`: 2 medium, 3 low and 2 info,
all fixed in this round (see "Fifth review" under "Already reviewed"). Nothing else in `src/` changed, and
`ReceiptProof.sol` didn't change either. **The code for this round is on the `ticket-market` branch.**

1. **`ArchiveTicketMarket.sol` (changed since the fifth review) and `ReceiptProof.sol`. The main focus.**
   `ArchiveSale` (immutable, deployed) moves a ticket only by `transferTicket` (the holder offers it) and `acceptTicket`
   (the receiver takes it, from its own transaction), so no contract can hold a ticket in escrow. The market escrows
   the buyer's ETH instead:
   - **List and buy.** `list` (the holder, an unminted ticket, up to 30 days; not while a deal of theirs for that ticket
     is open), `unlist`, `buy` (the exact price, from a wallet; the seller must still hold it, unminted, with no offer to
     anyone but this buyer). A deal is keyed by (ticket, seller): one open deal per seller per ticket, so a deal that
     can't close blocks only its own seller from listing that ticket again.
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


Please confirm each of the fifth review's seven findings is closed (listed under "Fifth review" below; the reviewers'
proofs are in `test/audit5/`, adapted to show each attack refused), and check that the fixes opened nothing new,
above all the payment window (`PAY_BLOCKS`) and deals keyed by (ticket, seller).

Please try hardest to break properties 12 and 13 below: take a buyer's ETH without delivering, get a ticket and a
refund, get paid while keeping the ticket, get paid for a delivery after the payment window, or make `ReceiptProof`
accept a value or a log that isn't in the block.

**Already decided and accepted for the market** (please don't re-report, but do say if one is worse than described):
- **Freezes with no gain.** A buyer who accepts the ticket and hides it behind an unprovable receipt, or a seller who
  sends it elsewhere behind one, leaves the ETH in the market for good. The party who unlocks it (the seller can't
  `cancel` once the ticket has left; the buyer could hand the ticket back) could demand a side payment. A seller's
  hold on the deal ends with the payment window: a delivery after it earns nothing, by `release` or by proof.
- **A delivery after the payment window locks the ETH for good** (the buyer keeps the ticket; neither side gets the
  ETH). The page never sends that late: a seller can send only until 600 blocks before the refund opens, a day after
  the purchase, and the window runs three days.
- **Proofs have a window of ~27 hours** after the transfer (8191 blocks). The mint page builds and submits them.
- **Process rules the mint page enforces, not the contract:** the seller offers the ticket only to the buyer's own
  address (a transfer to any other wallet, even one the buyer names, lets the buyer take the ETH back); not before the
  purchase (an offer made first is the buyer's to take); and not within 600 blocks of the refund opening (an offer
  landing after a refund is the buyer's to accept). The page rechecks the deal and the time right before sending, and
  shows the seller the deadline to collect.
- **`release` is path-blind:** inside the payment window it pays the seller whenever the buyer holds the ticket, however
  it got there.
- **Small things:** a listing comes back to life if its ticket returns to the old seller; a frozen deal stops only its
  own seller listing that ticket here again; a seller can make a buyer's `refund` call revert by offering just before
  it and withdrawing just after (the buyer can accept instead); for `releaseWithProof`, a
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
    the buyer stands; no deal's ETH can pay another deal or anyone but its buyer and seller; nobody gets both the ticket and the
    ETH; one seller's dead deal never stops another holder listing or selling the ticket; a receiver that refuses ETH or
    re-enters can't block or double a payout.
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
- **The ticket market** (see "This round"): spiteful freezes with no gain, a ~27-hour proof window, and seller rules
  the mint page enforces (offer only to the buyer, only after the purchase, not near the refund opening).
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

## Tests

```
cd contracts
forge test                                                   # all local tests
forge test --match-path 'test/{ReceiptProof,ArchiveTicketMarket}.t.sol'      # this round: 37 pass
forge test --match-path 'test/audit5/*'                                       # the fifth review's proofs: 5 pass
RENDERER_PARITY_ALL=true forge test --match-path test/ArchiveRenderer.t.sol   # renderer = JS art for all 512 seeds
MAINNET_RPC_URL=<archive RPC> forge test --match-path 'test/fork/*'          # 17 pass on a mainnet fork (block 26,529,800)
```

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
