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
///             17,850,000 - 14,850,000 = 3,000,000 as the reserve. Raising the backer rate therefore
///             SHRINKS the reserve rather than the public float. If sale + pool ever exceeded the
///             17,850,000 seed budget the launch would be unfundable -- checked below.
///           - A capped 0.25 ETH backer receives 625,000 WIT, 2.98% of the 21,000,000 supply.
///
///         FUNDING. A sale holding no WIT reverts every buy (Underfunded), so this script transfers
///         witRequired() from the broadcaster immediately after deploy. That means the artist must already
///         hold the seed (authorizeSeed) before running this. On chain 1 an underfunded deploy is refused
///         outright rather than leaving a live-but-broken contract on mainnet.
///
///         Signing: pass the wallet with --ledger / --account <name>. The script never reads a raw key;
///         vm.startBroadcast() uses the forge signer, and that wallet MUST equal ARTIST.
///
///         AFTER a successful close (artist, off this script -- needs a confidential-AMM client):
///           1. withdraw() -> the raised ETH.
///           1b. Call sale.openClaims() ONLY after the pool is seeded. Until then backers cannot claim,
///              which stops one of them first-funding a WIT/cETH pool at a ratio of their choosing before
///              you do. If you never call it, claims open on their own CLAIM_GRACE after the close.
///           2. Pair that ETH with raised * 2,000,000 WIT and add it as pool liquidity. NOT the sold amount:
///              seeding at the lower POOL_RATE_PER_ETH is exactly what puts the open price 1.25x above what
///              backers paid. Seed too MUCH WIT and the curve opens below their entry, leaving every backer
///              underwater; seed too little and the public buys a thinner float at a higher price. This
///              number is the one hand-entered value in the whole launch, so check it twice.
///           3. Backers call claim() for their WIT. sweepUnsold() returns only the surplus above what is owed.
contract DeployWitnessSale is Script {
    // ───────────────── pinned deployment constants ─────────────────

    /// @dev The live WIT token (Witness.sol), deployed 2026-12-10.
    address constant WIT = 0xFBA0c16c438153bAf330fB080903e8b34F7f84F9;
    /// @dev Receives the raised ETH on success, recovers the WIT on failure. MUST be the broadcaster.
    address constant ARTIST = 0xa20beb377b1c0326c62D0AF7F5a1a79F1DF54AbC;

    uint256 constant WIT_PER_ETH = 2_500_000 ether; // 1 ETH = 2,500,000 WIT for backers
    /// @dev The rate the POOL is seeded at, per raised ETH. Not used by the sale contract: it is the
    ///      operational number for the hand-seeding step, pinned here so the 1.25x premium is checked.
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
        require(SEED_BUDGET - required - poolPairing == 3_000_000 ether, "reserve drifted from 3,000,000");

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

        // On mainnet the artist must hold enough for BOTH halves. Checking only the sale's share would let
        // a deploy succeed that leaves nothing to pair into the pool, so the curve could never open at the
        // price the sale promised and every backer would be stranded. IMD 4096947 finding 3.
        uint256 held = IWitMin(WIT).balanceOf(broadcaster);
        if (block.chainid == 1) {
            require(
                held >= required + poolPairing,
                "artist holds less WIT than sale + pool need: run authorizeSeed first"
            );
        }

        vm.startBroadcast();

        // The timelock FIRST, because the sale binds to it immutably. Without this the sale's "the artist's
        // only WIT is timelocked" claim is just text: a sub-cap close would return the unsold WIT to an
        // ordinary wallet, unlocked, and the larger the shortfall the larger that balance.
        WitnessReserve reserve = new WitnessReserve(WIT, ARTIST, RESERVE_LOCK);

        WitnessSale sale = new WitnessSale(
            WIT, ARTIST, WIT_PER_ETH, SOFT_CAP, HARD_CAP, CLOCK, FAIL_AFTER, PER_WALLET_CAP,
            address(reserve), CLAIM_GRACE, POOL_RATE_PER_ETH
        );
        require(sale.RESERVE() == address(reserve), "sale is not bound to the reserve");
        require(sale.POOL_RATE_PER_ETH() == POOL_RATE_PER_ETH, "pool rate not published on the sale");
        require(sale.openPremiumBps() == 12500, "the published premium is not 1.25x");

        // Fund it in the same run so the sale is never live-but-unbuyable.
        if (held >= required) {
            require(IWitMin(WIT).transfer(address(sale), required), "WIT transfer to the sale failed");
            // Assert the end state rather than trusting the transfer: funded() is what buy() actually gates on.
            require(sale.funded(), "sale did not end up funded; buy() would revert for everyone");
        }

        vm.stopBroadcast();

        console2.log("WitnessSale      ", address(sale));
        console2.log("WitnessReserve   ", address(reserve));
        console2.log("  reserve unlocks ", reserve.unlockAt());
        console2.log("WIT required     ", required);
        console2.log("funded with      ", IWitMin(WIT).balanceOf(address(sale)));
        console2.log("fail deadline    ", sale.FAIL_DEADLINE());
        console2.log("1 ETH buys       ", WIT_PER_ETH);
        console2.log("0.25 ETH buys    ", (PER_WALLET_CAP * WIT_PER_ETH) / 1 ether);
        console2.log("SEED THE POOL AT ", POOL_RATE_PER_ETH);
        console2.log("  ...WIT per raised ETH. At a full cap that is:", poolPairing);
        if (IWitMin(WIT).balanceOf(address(sale)) < required) {
            console2.log("WARNING: sale is UNFUNDED -- every buy() reverts until it holds the WIT above.");
        }
    }
}
