// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Script, console2} from "forge-std/Script.sol";
import {TestToken} from "./rehearsal/TestToken.sol";

interface IPoolForTest {
    function registerMinted(address canonicalErc20, string calldata name_, string calldata symbol_, uint8 tacitDecimals)
        external
        returns (bytes32 assetId);
    function createPair(bytes32 assetA, bytes32 assetB, uint32 feeBps, uint8 rcptPrefix, bytes32 rcptX, uint32 protocolFeeBps)
        external
        returns (bytes32 poolId);
    function pools(bytes32 poolId)
        external
        view
        returns (bool init, bytes32 assetA, bytes32 assetB, uint256 reserveA, uint256 reserveB, uint32 feeBps, uint256 totalShares);
}

/// @notice Rehearsal: three transactions from the artist wallet that give the Test token a tETH pool with a 2% fee
///         and a 50% protocol fee to the artist's Tacit key, so a dust seed, buy and sell prove the live relay and
///         settle path.
///           1. deploy TestToken (pool = minter, 21,000,000 TEST preminted to the artist)
///           2. pool.registerMinted(TEST, "Test", "TEST", 8)  -> the TEST asset id
///           3. pool.createPair(tETH, TEST, 200, 2, SKIM_X, 5000) -> the TEST/tETH pool id
///
///         Dry run (no broadcast; reads mainnet):
///           ARTIST=0xa20b...4AbC forge script script/DeployTestLaunch.s.sol --rpc-url <RPC> --sender 0xa20b...4AbC
///         Real run: add --broadcast and sign with your own wallet (--account <keystore> or --ledger).
contract DeployTestLaunch is Script {
    address constant POOL = 0x000000000Ed1eabD231Be41d93b719056F7febFC;
    bytes32 constant TETH = 0x3cba71e1114af183cdeacc6b8457a474d17529fd28704480ca799d0d03126f34;
    // Protocol-fee recipient: the artist's Tacit account key, compressed.
    uint8 constant SKIM_PREFIX = 2;
    bytes32 constant SKIM_X = 0xbc4644b1e0076fc5900416f3790e660bcaf3832144bc409f02531bfe8a063189;
    uint32 constant FEE_BPS = 200;
    uint32 constant PROTOCOL_FEE_BPS = 5000;

    function run() external returns (TestToken token, bytes32 assetId, bytes32 poolId) {
        address artist = vm.envAddress("ARTIST");
        require(artist != address(0), "ARTIST zero");

        vm.startBroadcast();
        (, address broadcaster,) = vm.readCallers();
        require(broadcaster == artist, "broadcaster != ARTIST");
        token = new TestToken(POOL, artist);
        assetId = IPoolForTest(POOL).registerMinted(address(token), "Test", "TEST", 8);
        poolId = IPoolForTest(POOL).createPair(TETH, assetId, FEE_BPS, SKIM_PREFIX, SKIM_X, PROTOCOL_FEE_BPS);
        vm.stopBroadcast();

        (bool init,,,,, uint32 fee,) = IPoolForTest(POOL).pools(poolId);
        require(init && fee == FEE_BPS, "pair not created as expected");
        require(token.MINTER() == POOL && token.balanceOf(artist) == 21_000_000e18, "token not as expected");

        console2.log("TestToken:", address(token));
        console2.log("TEST asset id:");
        console2.logBytes32(assetId);
        console2.log("TEST/tETH pool id:");
        console2.logBytes32(poolId);
    }
}
