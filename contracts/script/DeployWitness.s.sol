// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Script, console2} from "forge-std/Script.sol";
import {WitnessCurve} from "../src/WitnessCurve.sol";
import {Witness} from "../src/Witness.sol";

/// @notice Deploy the WITNESS (WIT) distributor. It deploys the capped WIT token, premints 21,000,000 to
///         itself, and registers WIT as a pool-minted canonical asset (registerMinted). The constructor
///         enforces the launch invariants: SEED + AIRDROP == 21,000,000, a non-zero root iff a non-zero
///         airdrop, and that the pool generation is NOT retired.
///
///         Env:
///           POOL          the live ConfidentialPool
///           ARTIST        seed recipient + drip authorizer
///           AIRDROP_ROOT  the backing-weighted merkle root (deployments/witness-airdrop-15pct.json)
///           PRIVATE_KEY   deployer key (or use --ledger / --account)
///
///         Launch split (8-dec value units): SEED 17,850,000 (85%), AIRDROP 3,150,000 (15%); sum == CAP.
///
///         AFTER deploy (artist, off this script — they need a confidential-AMM client):
///           1. authorizeSeed()  -> receive 17,850,000 WIT (public token).
///           2. wrap it into a note, then createPair(ASSET_ID, cETH, 200, 0, 0x0, 5000) and add 100% as
///              liquidity (2% swap fee: 1% stays LP, 1% skimmed; of the skim 0.75% Archive / 0.25% rev).
///           3. time-lock the LP (6 months, relockable).
///           4. advanceAirdrop(bps) at each published FDV milestone.
contract DeployWitness is Script {
    // Launch supply split — must sum to WitnessCurve.HARD_CAP (21,000,000e8). The constructor re-checks.
    uint256 constant SEED = 17_850_000e8; // 85%
    uint256 constant AIRDROP = 3_150_000e8; // 15%

    function run() external returns (WitnessCurve wit, Witness token, bytes32 assetId) {
        address pool = vm.envAddress("POOL");
        address artist = vm.envAddress("ARTIST");
        bytes32 root = vm.envBytes32("AIRDROP_ROOT");

        vm.startBroadcast();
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
}
