// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Script, console2} from "forge-std/Script.sol";
import {ShieldedEdition} from "../src/ShieldedEdition.sol";

/// @notice Deploys ONE artwork: a ShieldedEdition whose image is an SVG file and whose mints lock ETH in Tacit's pool.
///         One contract, one transaction. See ../../CDP-TO-ART.md for what happens after this.
///
///   NAME="Untitled" SVG=art/example.svg forge script script/DeployEdition.s.sol --fork-url <RPC> --sender <you>        # dry run
///   (the same settings)                 forge script script/DeployEdition.s.sol --rpc-url <RPC> --account <keystore> --broadcast
///
/// Everything here is fixed for good once deployed: there is no owner and no setter.
contract DeployEdition is Script {
    /// Tacit's ConfidentialPool on mainnet, and native ETH's asset id inside it.
    address internal constant MAINNET_POOL = 0x000000000Ed1eabD231Be41d93b719056F7febFC;
    bytes32 internal constant ETH_ASSET = 0x3cba71e1114af183cdeacc6b8457a474d17529fd28704480ca799d0d03126f34;

    function run() external returns (ShieldedEdition e) {
        address pool = vm.envOr("POOL", block.chainid == 1 ? MAINNET_POOL : address(0));
        require(pool.code.length != 0, "set POOL to Tacit's ConfidentialPool on this chain");
        uint256 supply = vm.envOr("SUPPLY", uint256(1)); // 1 = a 1-of-1
        require(supply != 0 && supply <= type(uint64).max, "SUPPLY");
        // What each unit locks, in the pool's 8-decimal units: 1_000_000 = 0.01 ETH.
        uint256 backing = vm.envOr("BACKING", uint256(1_000_000));
        // Seconds a holder may redeem for after minting. 0 = always. Anything else locks the backing for good afterwards.
        uint256 window = vm.envOr("REDEEM_WINDOW", uint256(0));
        require(window <= type(uint64).max, "REDEEM_WINDOW");

        vm.startBroadcast();
        (, address artist,) = vm.readCallers();
        e = new ShieldedEdition(
            pool,
            artist,
            uint64(supply),
            vm.envOr("BACKING_ASSET", ETH_ASSET),
            backing,
            uint64(window),
            vm.envOr("MINTER", address(0)), // if set, only a mint sent by this wallet is accepted
            vm.envString("NAME"),
            vm.envOr("DESCRIPTION", string("")),
            vm.readFile(vm.envString("SVG"))
        );
        vm.stopBroadcast();

        console2.log("edition ", address(e));
        console2.log("artist  ", artist);
        console2.log("asset id");
        console2.logBytes32(e.assetId());
    }
}
