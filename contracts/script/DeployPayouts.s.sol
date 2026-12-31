// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Script, console2} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {ArchivePayouts} from "../src/ArchivePayouts.sol";

/// @notice Deploys ArchivePayouts. ARTIST=0x… opens the rounds, or else deployments/archive-<chain>.json's `artist`.
///         Writes deployments/payouts-<chain>.json (.dryrun.json without --broadcast: nothing is at that address). Opening a round is a separate step (mint/dev/payout-list.mjs).
///
///   cd contracts
///   forge script script/DeployPayouts.s.sol --rpc-url $RPC --account <keystore> --broadcast
contract DeployPayouts is Script {
    function run() external returns (ArchivePayouts p) {
        address artist = vm.envOr("ARTIST", address(0));
        string memory archive = string.concat("deployments/archive-", vm.toString(block.chainid), ".json");
        if (artist == address(0) || block.chainid == 1) {
            address recorded = vm.parseJsonAddress(vm.readFile(archive), ".artist");
            require(artist == address(0) || artist == recorded, "ARTIST is not the series' artist");
            artist = recorded;
        }
        bool live = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) || vm.isContext(VmSafe.ForgeContext.ScriptResume);
        vm.startBroadcast();
        p = new ArchivePayouts(artist);
        vm.stopBroadcast();
        require(p.ARTIST() == artist, "wired wrong");
        vm.writeJson(
            string.concat(
                '{"chainId":', vm.toString(block.chainid), ',"payouts":"', vm.toString(address(p)), '","artist":"',
                vm.toString(artist), '","block":', vm.toString(block.number), "}"
            ),
            string.concat("deployments/payouts-", vm.toString(block.chainid), live ? ".json" : ".dryrun.json")
        );
        console2.log(live ? "ArchivePayouts" : "DRY RUN, nothing deployed. Would be", address(p));
        console2.log("rounds opened by", artist);
    }
}
