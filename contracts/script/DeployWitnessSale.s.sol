// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Script, console2} from "forge-std/Script.sol";
import {WitnessSale} from "../src/WitnessSale.sol";
import {WitnessReserve} from "../src/WitnessReserve.sol";

interface IWitMin {
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address who) external view returns (uint256);
}

/// @notice Deploy the WITNESS backer sale and fund it in the same run.
///
///         WHY THE PARAMETERS ARE PINNED HERE. Every one of these is immutable in the contract, so a typo at
///         deploy is permanent: there is no setter, no owner, and no migration. The constructor rejects only
///         incoherent config (zero price, hard < soft); it cannot know the INTENDED numbers. So this script
///         hardcodes them as constants, re-derives the consequences, and refuses to broadcast if anything
///         disagrees. Nothing is read from the environment except the signer.
///
///         THE CONFIGURATION (fixed-price backer raise):
///           price            1 ETH = 2,500,000 WIT for backers. The pool is seeded at 2,000,000 WIT per
///                            raised ETH, so the curve opens 1.25x above what backers paid: funding the
///                            launch before it existed is worth 25% at open. That premium is funded out of
///                            the artist's reserve, NOT out of the pool, so the public float and the open
///                            FDV (~$15,330) are untouched by it.
///           soft cap         1 ETH   -> the launch milestone; crossing it STARTS the 24h clock
///           hard cap         3.3 ETH -> closes the sale instantly (overshoot partially filled + refunded)
///           clock            24 hours after the milestone
///           fail deadline    24 hours from deploy; milestone never reached -> everyone refunds in full
///           per-wallet cap   0.25 ETH -> max 625,000 WIT (2.98% of supply) per backer
///
///         WHAT THE NUMBERS IMPLY (asserted below so a changed constant cannot ship quietly):
///           - 4 capped wallets reach the milestone; a 14th closes the cap (3.3 / 0.25 = 13.2).
///           - A full raise sells 8,250,000 WIT and pairs 6,600,000 into the pool, leaving
///             17,850,000 - 14,850,000 = 3,000,000, which splits into the 2,790,000 RESERVE LINE that
///             reaches the timelock and the 210,000 EARMARK that deliberately does not. Earlier versions
///             of this line called the whole 3,000,000 "the reserve". Raising the backer rate therefore
///             SHRINKS the reserve rather than the public float. If sale + pool ever exceeded the
///             17,850,000 seed budget the launch would be unfundable -- checked below.
///           - A capped 0.25 ETH backer receives 625,000 WIT, 2.98% of the 21,000,000 supply.
///
///         FUNDING. A sale that does not hold every outcome's WIT reverts every buy (Underfunded), so this
///         script sends ONE transfer of 17,640,000 into the sale immediately after deploy: witRequired()
///         8,250,000 + maxPoolPairing() 6,600,000 + the 2,790,000 reserve line. The lock starts empty and
///         is filled by sweepUnsold. The artist must already hold the seed (authorizeSeed). On EVERY chain
///         the run refuses a wallet holding less than 17,640,000, or more than 17,850,000, because any
///         excess over the earmark would stay unlocked; after funding it reads the wallet again and
///         refuses unless at most the 210,000 earmark is left.
///
///         Signing: pass the wallet with --ledger / --account <name>. The script never reads a raw key;
///         vm.startBroadcast() uses the forge signer, and that wallet MUST equal ARTIST.
///
///         AFTER a successful close (artist, off this script -- needs a confidential-AMM client):
///           1. withdraw() -> the raised ETH AND poolPairing() WIT, together. Call it before the reserve
///              opens (180 days from deploy): until then the sale holds the pairing for you whatever
///              anyone sweeps, and after it a sweep may move the pairing into the (by then open) lock,
///              which you would have to release() first. An open lock cannot be closed again: extend()
///              refuses once it has opened (IMD round 6 finding 1). It pays the contract's whole ETH balance, which
///              can exceed `raised` if anyone forced ETH in. Do NOT pair "that ETH": pair the amounts below.
///           2. Pair sale.poolPairing() WIT against sale.pairingEth() ETH and add it as pool liquidity.
///              Read BOTH from the contract; do not recompute them. They are rounded down to the pool's
///              1e10 unit scale, and a raise that is not a whole multiple of it makes the hand-computed
///              figures (raised x 2,000,000, and the withdrawn balance) amounts the pool REJECTS with
///              AmountNotAligned. poolPairing() is deliberately below the sale rate: that gap is what puts
///              the open price 1.25x above what backers paid. Seed at or above raised x 2,500,000 and the
///              curve opens at or below backer entry; anything between that and poolPairing() only shrinks
///              the premium. This is the one hand-entered value in the launch, so check it twice.
///           3. Call sale.openClaims() ONLY once the pool is seeded. It requires withdraw() first, so the
///              contract can rule out the provably-unseeded case, but it cannot verify seeding: the flag is
///              your assertion. If you never call it, claims open on their own CLAIM_GRACE after the close.
///           4. Backers call claim() for their WIT. sweepUnsold() sends everything above what buyers are
///              owed to the RESERVE timelock, not to you; anyone may call it. At a full raise that is the
///              2,790,000 reserve line; at a 1 ETH close it is 13,140,000, because the pool budget the
///              raise never called for is in the sale rather than your wallet.
///              Nothing is left for you to move by hand: the sale held the pool budget, withdraw() gave
///              you only what the raise called for, and the sweep locked the rest.
contract DeployWitnessSale is Script {
    // ───────────────── pinned deployment constants ─────────────────

    /// @dev The live WIT token (Witness.sol), deployed 2026-12-10.
    address constant WIT = 0xFBA0c16c438153bAf330fB080903e8b34F7f84F9;
    /// @dev Receives the raised ETH on success, recovers the WIT on failure. MUST be the broadcaster.
    ///      A dedicated launch wallet, a plain key with no EIP-7702 delegation (checked onchain 2026-12-12:
    ///      no code, nonce 0). It replaces 0xa20beb377b1c0326c62D0AF7F5a1a79F1DF54AbC, the wallet that
    ///      deployed WIT, which is a delegated smart account, so every artist-only check in the sale and
    ///      the reserve would also have been satisfied by its delegate code (IMD round 6 finding 8). That
    ///      wallet sends the seed here before the deploy, and stays WitnessCurve's immutable ARTIST.
    ///      run() refuses if this address has been delegated since.
    address constant ARTIST = 0x4aBc724f25d2ce4420708969a338D4db116A28DD;

    uint256 constant WIT_PER_ETH = 2_500_000 ether; // 1 ETH = 2,500,000 WIT for backers
    /// @dev The rate the POOL is seeded at, per raised ETH. Passed to the sale, which validates it, stores
    ///      it as an immutable and computes poolPairing() and targetOpenPriceBps() from it.
    uint256 constant POOL_RATE_PER_ETH = 2_000_000 ether;
    uint256 constant SOFT_CAP = 1 ether;            // launch milestone
    uint256 constant HARD_CAP = 3.3 ether;          // sale closes here
    uint256 constant CLOCK = 24 hours;              // window after the milestone
    uint256 constant FAIL_AFTER = 24 hours;         // milestone missed by here -> refunds
    uint256 constant PER_WALLET_CAP = 0.25 ether;   // max per backer
    /// @dev How long the unsold remainder stays locked. Matches the 6-month LP lock already planned.
    uint256 constant RESERVE_LOCK = 180 days;
    /// @dev How long after close claims open on their own if the artist has not opened them. The artist
    ///      needs this window to withdraw, wrap and seed the pool: a backer claiming before the pool exists
    ///      could first-fund a WIT/cETH pool at any ratio and set the opening price themselves.
    uint256 constant CLAIM_GRACE = 72 hours;

    /// @dev The seed the artist holds for the launch (85% of the 21,000,000 cap). Sale + pool both draw on it.
    uint256 constant SEED_BUDGET = 17_850_000 ether;
    /// @dev Set aside for Tacit's founder and deliberately NOT locked, because a locked gift could only ever
    ///      reach the artist. Stays in the artist's wallet until a confirmed address exists.
    uint256 constant EARMARK = 210_000 ether;
    /// @dev The reserve line: what is left of the seed once the sale, the maximum pool pairing and the
    ///      earmark are accounted for. It is transferred into the SALE with everything else, and reaches
    ///      the timelock only through sweepUnsold, so a failed raise returns it through recover() instead
    ///      of stranding it. Funded() does not require it; this script is the only thing that sends it.
    uint256 constant RESERVE_LINE = 2_790_000 ether;

    function run() external {
        // ── preflight: refuse to broadcast anything that disagrees with the intended launch ──
        require(WIT != address(0) && ARTIST != address(0), "WIT/ARTIST unset");
        require(HARD_CAP >= SOFT_CAP, "hard cap below the milestone");
        require(PER_WALLET_CAP != 0 && PER_WALLET_CAP <= SOFT_CAP, "wallet cap must not exceed the milestone");

        // Pin every parameter to its LITERAL value. Ratio and product checks alone are satisfied by whole
        // families of wrong configurations (halve the price and halve every cap and they all still pass),
        // and integer division makes `SOFT_CAP / PER_WALLET_CAP == 4` true for anything up to 1.25 ETH.
        // IMD 4096947 finding 2.
        require(RESERVE_LOCK == 180 days, "reserve lock is not 180 days");
        require(CLAIM_GRACE == 72 hours, "claim grace is not 72 hours");
        require(WIT_PER_ETH == 2_500_000 ether, "price is not 2,500,000 WIT per ETH");
        require(POOL_RATE_PER_ETH == 2_000_000 ether, "pool rate is not 2,000,000 WIT per ETH");
        require(SOFT_CAP == 1 ether, "milestone is not 1 ETH");
        require(HARD_CAP == 3.3 ether, "hard cap is not 3.3 ETH");
        require(CLOCK == 24 hours, "clock is not 24 hours");
        require(FAIL_AFTER == 24 hours, "fail deadline is not 24 hours");
        require(PER_WALLET_CAP == 0.25 ether, "wallet cap is not 0.25 ETH");
        require(SOFT_CAP == 4 * PER_WALLET_CAP, "milestone is no longer exactly 4 capped wallets");

        // A fully subscribed sale owes this much WIT; the pool is paired separately at POOL_RATE_PER_ETH.
        uint256 required = (HARD_CAP * WIT_PER_ETH) / 1 ether;
        uint256 poolPairing = (HARD_CAP * POOL_RATE_PER_ETH) / 1 ether;
        require(required == 8_250_000 ether, "witRequired drifted from 8,250,000");
        require(poolPairing == 6_600_000 ether, "pool pairing drifted from 6,600,000");
        require(required + poolPairing <= SEED_BUDGET, "price too high: sale + pool exceed the seed budget");
        // 210,000 of this reserve (1% of supply) is earmarked for the author of Tacit and is unsent: see
        // the WitnessSale header. The spendable remainder is 2,790,000.
        require(SEED_BUDGET - required - poolPairing == 3_000_000 ether, "reserve drifted from 3,000,000 (2,790,000 line + 210,000 earmark)");
        require(RESERVE_LINE + EARMARK == 3_000_000 ether, "reserve line + earmark drifted from 3,000,000");
        require(RESERVE_LINE == 2_790_000 ether, "reserve line is not 2,790,000");
        require(EARMARK == 210_000 ether, "earmark is not 210,000");

        // The backer premium: the curve must open ABOVE what backers paid, never below, or they are
        // underwater the moment it opens.
        require(WIT_PER_ETH > POOL_RATE_PER_ETH, "backers would open underwater");
        require((WIT_PER_ETH * 100) / POOL_RATE_PER_ETH == 125, "backer premium drifted from 1.25x");

        // Distribution pins: 4 capped wallets to the milestone, a 14th to close the cap.
        require(SOFT_CAP / PER_WALLET_CAP == 4, "milestone no longer needs 4 capped wallets");
        require(HARD_CAP / PER_WALLET_CAP == 13, "cap no longer closes on the 14th capped wallet");
        require((PER_WALLET_CAP * WIT_PER_ETH) / 1 ether == 625_000 ether, "capped backer no longer gets 625,000");

        address broadcaster = msg.sender;
        require(broadcaster == ARTIST, "broadcasting wallet is not ARTIST");
        // The artist role must be ONE key. An EIP-7702 delegation shows up as 23 bytes of code starting
        // 0xef0100, and would let the delegate's code satisfy every msg.sender == ARTIST check in the sale
        // and the reserve. IMD round 6 finding 8.
        bytes memory artistCode = ARTIST.code;
        require(
            !(artistCode.length == 23 && artistCode[0] == 0xef && artistCode[1] == 0x01 && artistCode[2] == 0x00),
            "ARTIST is an EIP-7702 delegated account; clear the delegation before deploying"
        );

        // The artist must hold enough for the sale, the pool AND the reserve line. Checking only the sale's
        // share would let a deploy succeed that leaves nothing to pair into the pool, so the curve could
        // never open at the price the sale promised. IMD 4096947 finding 3.
        uint256 held = IWitMin(WIT).balanceOf(broadcaster);
        uint256 toSale = required + poolPairing + RESERVE_LINE; // 17,640,000
        // Checked on EVERY chain, not just mainnet. The chain gate meant a testnet rehearsal could deploy a
        // funded, buyable sale with nothing behind it and still report success, reproducing the exact state
        // round 3 called a medium while appearing to pass. IMD round 4.
        require(held >= toSale, "artist holds less WIT than sale + pool + reserve need: run authorizeSeed first");
        // And an UPPER bound. Whatever the transfer does not take stays in the wallet unlocked, and the
        // header promises that is at most the earmark. A wallet holding more would deploy cleanly and keep
        // the excess. Holding LESS than toSale + EARMARK is allowed: the earmark may already have been
        // sent. The script cannot tell that from the artist moving it to a second wallet, so the headers
        // say "unsent or already sent" rather than promising it is in this wallet (IMD round 6 finding 7).
        // The ceiling has no headroom by design: before launch the only WIT outside this wallet is the
        // airdrop the curve holds, so nobody else has a wei to send here. IMD round 5 finding 2.
        require(held <= toSale + EARMARK, "artist holds more WIT than sale + pool + reserve + earmark; the excess would stay unlocked");

        // Broadcast AS the artist, explicitly. A bare startBroadcast() spends from forge's default sender,
        // which is the artist on a real run (--sender / --account) but is not under a test harness, so the
        // balance this script checks and the balance the transfer debits could be different wallets and the
        // post-funding check below would be reading one the transfer never touched.
        vm.startBroadcast(ARTIST);

        // The sale DEPLOYS its own timelock, so the binding is provable from the sale's creation and no
        // deploy can bind the wrong thing. This script no longer constructs one. IMD f5f3b90a finding 2.
        WitnessSale sale = new WitnessSale(
            WIT, ARTIST, WIT_PER_ETH, SOFT_CAP, HARD_CAP, CLOCK, FAIL_AFTER, PER_WALLET_CAP,
            RESERVE_LOCK, CLAIM_GRACE, POOL_RATE_PER_ETH
        );
        WitnessReserve reserve = WitnessReserve(sale.RESERVE());
        // Read the lock's own state rather than comparing the argument with itself, which proved nothing.
        require(address(reserve) != address(0), "sale did not create a reserve");
        require(address(reserve.WIT()) == WIT, "reserve is locked over the wrong token");
        require(reserve.BENEFICIARY() == ARTIST, "reserve pays someone other than the artist");
        require(reserve.unlockAt() == block.timestamp + RESERVE_LOCK, "reserve lock is not 180 days out");
        require(sale.POOL_RATE_PER_ETH() == POOL_RATE_PER_ETH, "pool rate not published on the sale");
        require(sale.targetOpenPriceBps() == 12500, "the published open price is not 1.25x entry");

        // ONE transfer, of required + poolPairing + RESERVE_LINE, into the SALE. Not two, and not into the lock.
        //
        // Round 3 asked why the lock was never funded; the answer then was to transfer the reserve line
        // straight into it at deploy. That created a worse problem (IMD round 4 medium): the line entered
        // the lock before anyone knew whether the raise would succeed, and recover() only ever returns what
        // the SALE holds. A failed raise therefore stranded 2,790,000 for 180 days in a lock bound to a
        // dead sale, leaving the artist 15,060,000 and failing this script's own preflight on a relaunch.
        //
        // Funding the sale instead lets the existing machinery do it. sweepUnsold already moves everything
        // above what buyers are owed to RESERVE, so the line is locked at ANY successful close, including a
        // full raise where the old code swept nothing. recover() returns it after a failure. And because it
        // is one transfer rather than two independent ones, the off-chain-1 gap closes too: there is no
        // balance that funds the sale while leaving the lock empty, on any chain.
        // required + the whole pool budget + the reserve line = 17,640,000. The sale custodies the pool
        // budget so only the part the raise calls for ever reaches a wallet: withdraw() hands over
        // poolPairing(), unlocked until it is seeded, and the sweep locks the rest. IMD round 4, wording
        // corrected in round 6 finding 3.
        require(IWitMin(WIT).transfer(address(sale), toSale), "WIT transfer to the sale failed");
        // Assert the end state rather than trusting the transfer: funded() is what buy() actually gates on.
        require(sale.funded(), "sale did not end up funded; buy() would revert for everyone");
        require(
            IWitMin(WIT).balanceOf(address(sale)) >= toSale,
            "sale does not hold the pool budget and reserve line; the sweep would have nothing to lock"
        );
        // Read the WALLET, not constants. This used to be SEED_BUDGET - toSale == EARMARK, which is
        // 17,850,000 - 17,640,000 == 210,000 from compile-time values and true whatever the wallet held.
        // IMD round 5 finding 2.
        require(
            IWitMin(WIT).balanceOf(ARTIST) <= EARMARK,
            "the wallet kept more than the earmark; that WIT is unlocked"
        );

        vm.stopBroadcast();

        console2.log("WitnessSale      ", address(sale));
        console2.log("WitnessReserve   ", address(reserve));
        console2.log("  reserve unlocks ", reserve.unlockAt());
        console2.log("WIT required     ", required);
        console2.log("funded with      ", IWitMin(WIT).balanceOf(address(sale)));
        console2.log("fail deadline    ", sale.FAIL_DEADLINE());
        console2.log("1 ETH buys       ", WIT_PER_ETH);
        console2.log("0.25 ETH buys    ", (PER_WALLET_CAP * WIT_PER_ETH) / 1 ether);
        console2.log("left in wallet   ", IWitMin(WIT).balanceOf(ARTIST));
        console2.log("SEED THE POOL AT ", POOL_RATE_PER_ETH);
        console2.log("  ...WIT per raised ETH. At a full cap that is:", poolPairing);
        // The UNFUNDED warning that used to sit here compared the balance with `required` alone, below what
        // funded() needs, and could never print: the funded() require above has already stopped the run.
    }
}
