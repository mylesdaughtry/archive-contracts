// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Script, console2} from "forge-std/Script.sol";
import {WitnessCurve} from "../src/WitnessCurve.sol";
import {Witness} from "../src/Witness.sol";

/// @notice Deploy the WITNESS (WIT) distributor. It deploys the capped WIT token, premints 21,000,000 to
///         itself, and registers WIT as a pool-minted canonical asset (registerMinted). The constructor
///         enforces the launch invariants: SEED + AIRDROP == 21,000,000, a non-zero root iff a non-zero
///         airdrop, and that the pool generation is NOT retired. THIS SCRIPT pins the rest (re-audit C):
///         the mainnet pool, the committed airdrop root, and that the broadcaster is the artist.
///
///         Env:
///           POOL          the live ConfidentialPool (pinned to MAINNET_POOL on chain 1)
///           ARTIST        seed recipient + drip authorizer (MUST equal the broadcasting wallet)
///           AIRDROP_ROOT  backing-weighted merkle root; MUST equal EXPECTED_ROOT (deployments/witness-airdrop-15pct.json)
///           SKIM_PREFIX   (optional) compressed-pubkey prefix of the fee-skim recipient: 2 or 3
///           SKIM_X        (optional) the recipient key's 32-byte x (0 < x < p). NEVER (0x00, 0x0).
///           PRIVATE_KEY   deployer key (or use --ledger / --account)
///
///         Launch split (8-dec value units): SEED 17,850,000 (85%), AIRDROP 3,150,000 (15%); sum == CAP.
///
///         AFTER deploy (artist, off this script -- they need a confidential-AMM client):
///           1. authorizeSeed()  -> receive 17,850,000 WIT (public token).
///           2. wrap it into a note, then createPair(ASSET_ID, cETH, 200, SKIM_PREFIX, SKIM_X, 5000) and add
///              100% as liquidity (2% swap fee: 1% stays LP, 1% skimmed; of the skim 0.75% Archive / 0.25%
///              rev, split off-chain from the one skim key). The recipient MUST be a valid compressed pubkey
///              the artist controls -- a zero / off-curve key leaves the pool unfundable (re-audit A).
///           3. time-lock the LP (6 months, relockable). To make the lock VERIFIABLE, lock the LP-share note
///              to a published nothing-up-my-sleeve key with a 6-month deadline and publish the opening, so
///              anyone can recompute the leaf (re-audit info item).
///           4. advanceAirdrop(bps) at each published FDV milestone.
///
///         NOTE (accepted trust assumption): the 2% / 50%-skim tier binds only the artist's pool slot.
///         Anyone may open no-skim WIT/cETH pools, and the public AMM routes to those; the skim is collected
///         only on confidential swaps through the artist's slot. Record this in the launch notes.
contract DeployWitness is Script {
    // Launch supply split -- must sum to WitnessCurve.HARD_CAP (21,000,000e8). The constructor re-checks.
    uint256 constant SEED = 17_850_000e8; // 85%
    uint256 constant AIRDROP = 3_150_000e8; // 15%

    // The committed launch airdrop root (indexed-leaf tree, deployments/witness-airdrop-15pct.json). The
    // off-chain builder guarantees: sum(allocations) == AIRDROP, every leaf distinct, 8-dec units. Pinning
    // the root here ties the deploy to exactly that tree -- a stale / wrong-units root cannot ship (re-audit C).
    bytes32 constant EXPECTED_ROOT = 0x955abdaadfada1b60d5fcaef5c9b39d54cbef50f6d1f719401eddc62ce1851ca;

    // The live mainnet ConfidentialPool. On chain 1 the deploy must target exactly this.
    address constant MAINNET_POOL = 0x000000000Ed1eabD231Be41d93b719056F7febFC;

    // secp256k1 field prime, for a basic skim-recipient sanity check (prefix in {2,3}, 0 < x < p).
    uint256 constant SECP256K1_P = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F;

    function run() external returns (WitnessCurve wit, Witness token, bytes32 assetId) {
        address pool = vm.envAddress("POOL");
        address artist = vm.envAddress("ARTIST");
        bytes32 root = vm.envBytes32("AIRDROP_ROOT");

        // ── re-audit C: pin what the constructor cannot ──
        if (block.chainid == 1) require(pool == MAINNET_POOL, "POOL != mainnet pool");
        require(artist != address(0), "ARTIST zero");
        require(root == EXPECTED_ROOT, "AIRDROP_ROOT != committed launch root");
        require(SEED + AIRDROP == 21_000_000e8, "split != cap"); // static sanity, constructor re-checks

        // ── re-audit A: validate the fee-skim recipient if supplied, and echo the exact launch call ──
        _checkSkimRecipient();

        vm.startBroadcast();
        // The broadcasting wallet MUST be the artist: ARTIST is immutable and the sole seed recipient + drip
        // authorizer, so a mistyped or uncallable artist would strand all 21M WIT (re-audit C).
        (, address broadcaster,) = vm.readCallers();
        require(broadcaster == artist, "broadcaster != ARTIST");
        wit = new WitnessCurve(pool, artist, root, SEED, AIRDROP);
        vm.stopBroadcast();

        token = wit.TOKEN();
        assetId = wit.ASSET_ID();

        // Post-conditions worth asserting at deploy time.
        require(token.MINTER() == pool, "token minter != pool");
        require(token.totalSupply() == 21_000_000e18, "premint != 21M");
        require(token.balanceOf(address(wit)) == 21_000_000e18, "distributor not holding full premint");
        require(wit.SEED_AMOUNT() + wit.AIRDROP_TOTAL() == wit.HARD_CAP(), "supply not exact");

        console2.log("WitnessCurve:", address(wit));
        console2.log("Witness token:", address(token));
        console2.log("WIT asset id:");
        console2.logBytes32(assetId);
    }

    /// @dev If a skim recipient is configured, require it to be a syntactically valid compressed pubkey
    ///      (prefix 2 or 3, 0 < x < p) so the (0x00, 0x0) placeholder can never ship. The guest does the full
    ///      on-curve check; this catches the obvious dead key and echoes the exact createPair call to run.
    function _checkSkimRecipient() internal view {
        uint256 prefix = vm.envOr("SKIM_PREFIX", uint256(0));
        bytes32 x = vm.envOr("SKIM_X", bytes32(0));
        if (prefix == 0 && x == bytes32(0)) {
            console2.log("SKIM recipient not set: pass SKIM_PREFIX (2|3) + SKIM_X before creating the pair.");
            console2.log("The launch pair MUST NOT use (0x00, 0x0) -- that slot is unfundable (re-audit A).");
            return;
        }
        require(prefix == 2 || prefix == 3, "SKIM_PREFIX must be 2 or 3");
        uint256 xi = uint256(x);
        require(xi != 0 && xi < SECP256K1_P, "SKIM_X not in (0, p)");
        console2.log("Launch pair: createPair(ASSET_ID, cETH, 200, SKIM_PREFIX, SKIM_X, 5000). Recipient x:");
        console2.logBytes32(x);
    }
}
