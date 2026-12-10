// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Script, console2} from "forge-std/Script.sol";
import {WitnessSale} from "../src/WitnessSale.sol";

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
///           price            1 ETH = 2,000,000 WIT  ($0.00073/WIT at ETH $1,460, ~$15,330 open FDV)
///           soft cap         1 ETH   -> the launch milestone; crossing it STARTS the 24h clock
///           hard cap         3.3 ETH -> closes the sale instantly (overshoot partially filled + refunded)
///           clock            24 hours after the milestone
///           fail deadline    24 hours from deploy; milestone never reached -> everyone refunds in full
///           per-wallet cap   0.25 ETH -> max 500,000 WIT (2.38% of supply) per backer
///
///         WHAT THE NUMBERS IMPLY (asserted below so a changed constant cannot ship quietly):
///           - 4 capped wallets reach the milestone; a 14th closes the cap (3.3 / 0.25 = 13.2).
///           - A full raise sells 6,600,000 WIT and needs the SAME amount paired into the pool, so
///             17,850,000 - 13,200,000 = 4,650,000 WIT remains as the reserve. If 2 * witRequired ever
///             exceeded the 17,850,000 seed budget the launch would be unfundable -- checked below.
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
///           2. Pair that ETH with an EQUAL WIT amount to the sold total and add it as pool liquidity. The
///              equal split is what makes the open price match the sale price, so backers are not underwater
///              at open, and what makes an immediate full dump return only half the raise.
///           3. Backers call claim() for their WIT. sweepUnsold() returns only the surplus above what is owed.
contract DeployWitnessSale is Script {
    // ───────────────── pinned deployment constants ─────────────────

    /// @dev The live WIT token (Witness.sol), deployed 2026-12-10.
    address constant WIT = 0xFBA0c16c438153bAf330fB080903e8b34F7f84F9;
    /// @dev Receives the raised ETH on success, recovers the WIT on failure. MUST be the broadcaster.
    address constant ARTIST = 0xa20beb377b1c0326c62D0AF7F5a1a79F1DF54AbC;

    uint256 constant WIT_PER_ETH = 2_000_000 ether; // 1 ETH = 2,000,000 WIT
    uint256 constant SOFT_CAP = 1 ether;            // launch milestone
    uint256 constant HARD_CAP = 3.3 ether;          // sale closes here
    uint256 constant CLOCK = 24 hours;              // window after the milestone
    uint256 constant FAIL_AFTER = 24 hours;         // milestone missed by here -> refunds
    uint256 constant PER_WALLET_CAP = 0.25 ether;   // max per backer

    /// @dev The seed the artist holds for the launch (85% of the 21,000,000 cap). Sale + pool both draw on it.
    uint256 constant SEED_BUDGET = 17_850_000 ether;

    function run() external {
        // ── preflight: refuse to broadcast anything that disagrees with the intended launch ──
        require(WIT != address(0) && ARTIST != address(0), "WIT/ARTIST unset");
        require(HARD_CAP >= SOFT_CAP, "hard cap below the milestone");
        require(PER_WALLET_CAP != 0 && PER_WALLET_CAP <= SOFT_CAP, "wallet cap must not exceed the milestone");

        // A fully subscribed sale owes this much WIT, and the pool needs the same again.
        uint256 required = (HARD_CAP * WIT_PER_ETH) / 1 ether;
        require(required == 6_600_000 ether, "witRequired drifted from 6,600,000");
        require(2 * required <= SEED_BUDGET, "price too high: sale + pool exceed the seed budget");
        require(SEED_BUDGET - 2 * required == 4_650_000 ether, "reserve drifted from 4,650,000");

        // Distribution pins: 4 capped wallets to the milestone, a 14th to close the cap.
        require(SOFT_CAP / PER_WALLET_CAP == 4, "milestone no longer needs 4 capped wallets");
        require(HARD_CAP / PER_WALLET_CAP == 13, "cap no longer closes on the 14th capped wallet");
        require((PER_WALLET_CAP * WIT_PER_ETH) / 1 ether == 500_000 ether, "capped backer no longer gets 500,000");

        address broadcaster = msg.sender;
        require(broadcaster == ARTIST, "broadcasting wallet is not ARTIST");

        // On mainnet the artist must already hold the seed; a live sale with no WIT reverts every buy.
        uint256 held = IWitMin(WIT).balanceOf(broadcaster);
        if (block.chainid == 1) {
            require(held >= required, "artist holds less WIT than the sale needs: run authorizeSeed first");
        }

        vm.startBroadcast();

        WitnessSale sale = new WitnessSale(
            WIT, ARTIST, WIT_PER_ETH, SOFT_CAP, HARD_CAP, CLOCK, FAIL_AFTER, PER_WALLET_CAP
        );

        // Fund it in the same run so the sale is never live-but-unbuyable.
        if (held >= required) {
            require(IWitMin(WIT).transfer(address(sale), required), "WIT transfer to the sale failed");
        }

        vm.stopBroadcast();

        console2.log("WitnessSale      ", address(sale));
        console2.log("WIT required     ", required);
        console2.log("funded with      ", IWitMin(WIT).balanceOf(address(sale)));
        console2.log("fail deadline    ", sale.FAIL_DEADLINE());
        console2.log("1 ETH buys       ", WIT_PER_ETH);
        console2.log("0.25 ETH buys    ", (PER_WALLET_CAP * WIT_PER_ETH) / 1 ether);
        if (IWitMin(WIT).balanceOf(address(sale)) < required) {
            console2.log("WARNING: sale is UNFUNDED -- every buy() reverts until it holds the WIT above.");
        }
    }
}
