// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Script, console2} from "forge-std/Script.sol";
import {ArchiveTicketMarket} from "../src/ArchiveTicketMarket.sol";

/// @notice Deploys ArchiveTicketMarket for the deployed Archive sale: SALE=0x…, or else deployments/archive-<chain>.json's
///         `sale`.
///         It has no owner and no settings, so this is the whole deploy. Writes deployments/ticket-market-<chain>.json.
///
///   cd contracts
///   forge script script/DeployTicketMarket.s.sol --rpc-url $RPC --account <keystore> --broadcast
///
/// Then: put the address in mint/config.js (`ticketMarket`), and verify it on Etherscan:
///   forge verify-contract <address> src/ArchiveTicketMarket.sol:ArchiveTicketMarket --chain 1 --via-ir \
///     --num-of-optimizations 1 --compiler-version 0.8.36 --constructor-args $(cast abi-encode 'f(address)' <sale>)
contract DeployTicketMarket is Script {
    function run() external returns (ArchiveTicketMarket m) {
        // SALE first: the deployments file (git-ignored) is read only when it isn't set.
        address sale = vm.envOr("SALE", address(0));
        if (sale == address(0)) {
            string memory file = string.concat("deployments/archive-", vm.toString(block.chainid), ".json");
            sale = vm.parseJsonAddress(vm.readFile(file), ".sale");
        }
        require(sale.code.length > 0, "no contract at SALE");
        (bool ok, bytes memory r) = sale.staticcall(abi.encodeWithSignature("ticketCount()"));
        require(ok && r.length == 32, "SALE isn't an ArchiveSale");
        (ok, r) = sale.staticcall(abi.encodeWithSignature("offeredTo(uint256)", uint256(0)));
        require(ok && r.length == 32, "SALE has no ticket transfers");
        vm.startBroadcast();
        m = new ArchiveTicketMarket(sale);
        vm.stopBroadcast();
        require(address(m.SALE()) == sale, "wired wrong");
        string memory out = string.concat(
            '{"chainId":', vm.toString(block.chainid), ',"ticketMarket":"', vm.toString(address(m)), '","sale":"',
            vm.toString(sale), '","block":', vm.toString(block.number), "}"
        );
        vm.writeJson(out, string.concat("deployments/ticket-market-", vm.toString(block.chainid), ".json"));
        console2.log("ArchiveTicketMarket", address(m));
        console2.log("for sale", sale);
    }
}
