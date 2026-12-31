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

    struct Settings {
        address pool;
        uint256 supply; // 1 = a 1-of-1
        bytes32 backingAsset;
        uint256 backing; // what each unit locks, in the pool's 8-decimal units: 1_000_000 = 0.01 ETH
        uint256 redeemWindow; // seconds a holder may redeem for. 0 = always. Anything else locks the backing for good afterwards
        address minter; // if set, only a mint sent by this wallet is accepted
        string name;
        string description;
        string svg; // the path to the image
    }

    function run() external returns (ShieldedEdition) {
        return deploy(
            Settings({
                pool: vm.envOr("POOL", block.chainid == 1 ? MAINNET_POOL : address(0)),
                supply: vm.envOr("SUPPLY", uint256(1)),
                backingAsset: vm.envOr("BACKING_ASSET", ETH_ASSET),
                backing: vm.envOr("BACKING", uint256(1_000_000)),
                redeemWindow: vm.envOr("REDEEM_WINDOW", uint256(0)),
                minter: vm.envOr("MINTER", address(0)),
                name: vm.envString("NAME"),
                description: vm.envOr("DESCRIPTION", string("")),
                svg: vm.envString("SVG")
            })
        );
    }

    function deploy(Settings memory s) public returns (ShieldedEdition e) {
        require(s.pool.code.length != 0, "set POOL to Tacit's ConfidentialPool on this chain");
        require(s.supply != 0 && s.supply <= type(uint64).max, "SUPPLY");
        require(s.redeemWindow <= type(uint64).max, "REDEEM_WINDOW");
        string memory image = vm.readFile(s.svg);

        vm.startBroadcast();
        (, address artist,) = vm.readCallers();
        e = new ShieldedEdition(
            s.pool, artist, uint64(s.supply), s.backingAsset, s.backing, uint64(s.redeemWindow), s.minter, s.name, s.description, image
        );
        vm.stopBroadcast();

        console2.log("edition ", address(e));
        console2.log("artist  ", artist);
        console2.log("asset id");
        console2.logBytes32(e.assetId());
    }
}
