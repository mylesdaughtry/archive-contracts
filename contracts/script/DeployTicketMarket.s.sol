// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Script, console2} from "forge-std/Script.sol";
import {ArchiveTicketMarket} from "../src/ArchiveTicketMarket.sol";

/// @notice Deploys ArchiveTicketMarket for the deployed Archive sale: deployments/archive-1.json's `sale`, or SALE=0x….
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
        address sale = vm.envOr("SALE", vm.parseJsonAddress(vm.readFile("deployments/archive-1.json"), ".sale"));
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
