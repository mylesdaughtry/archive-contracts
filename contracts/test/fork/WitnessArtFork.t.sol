// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test, console2} from "forge-std/Test.sol";
import {WitnessArt, IWitnessArtPool} from "../../src/WitnessArt.sol";

/// WitnessArt against the live ConfidentialPool and WIT. Skips without MAINNET_RPC_URL.
/// The WIT/tETH market is not seeded on mainnet yet, so the seeded case mocks only pools(); every other
/// reading (note count, root, WIT supply) is the real chain.
contract WitnessArtForkTest is Test {
    address constant POOL = 0x000000000Ed1eabD231Be41d93b719056F7febFC;
    address constant WIT = 0xFBA0c16c438153bAf330fB080903e8b34F7f84F9;
    address constant ARTIST = 0xa20beb377b1c0326c62D0AF7F5a1a79F1DF54AbC;
    bytes32 constant WIT_ID = 0xc55f302823220160c6a5fa345e6e211bc1add2edf30e8a090c63d813d2b9ff39;
    bytes32 constant PAIR = 0x5980d8247a7f0cb7019b8e2227e3275ebc6c75260c6a32e9632ccd1a7b2b394f;
    bool live;
    WitnessArt art;

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        live = true;
        art = new WitnessArt(POOL, WIT, PAIR, WIT_ID, ARTIST);
    }

    function test_fork_reads_the_live_pool() public {
        if (!live) return;
        uint256 leaves = IWitnessArtPool(POOL).nextLeafIndex();
        assertEq((art.BASELINE() >> 128) & ((1 << 40) - 1), leaves, "baseline is the live note count");
        assertEq(art.ownerOf(1), ARTIST);
        // the market exists but holds no liquidity yet, so the piece cannot start
        vm.expectRevert(WitnessArt.NotSeeded.selector);
        art.witness();
        uint256 g = gasleft();
        string memory s = art.svg();
        console2.log("empty svg gas", g - gasleft(), "bytes", bytes(s).length);
    }

    function test_fork_seeded_market_paints_from_live_readings() public {
        if (!live) return;
        (bool init, bytes32 a, bytes32 b,,, uint256 fee, uint256 shares) = IWitnessArtPool(POOL).pools(PAIR);
        assertTrue(init);
        assertEq(b, WIT_ID, "WIT is side B of the live pair");
        // seeded as the sale plans: 3.3 ETH against 6,600,000 WIT, both in the pool's 8-decimal units
        vm.mockCall(
            POOL, abi.encodeCall(IWitnessArtPool.pools, (PAIR)), abi.encode(init, a, b, uint256(3.3e8), uint256(6_600_000e8), fee, shares)
        );
        uint256 g = gasleft();
        art.witness();
        console2.log("witness gas", g - gasleft());
        uint256 snap = art.plate(0);
        assertEq(snap & ((1 << 40) - 1), (21_000_000 ether - IERC20Like(WIT).totalSupply()) / 1 ether, "private WIT");
        assertEq((snap >> 40) & ((1 << 40) - 1), 6_600_000, "WIT reserve, whole WIT");
        assertEq((snap >> 80) & ((1 << 48) - 1), 3_300_000, "tETH reserve, 1e-6 ETH");
        assertEq(uint64(snap >> 168), uint64(uint256(IWitnessArtPool(POOL).currentRoot()) >> 192), "root tag");
        assertTrue(art.painted(0) != 0);
        // a day later, with real notes added, the plate still paints
        vm.warp(vm.getBlockTimestamp() + 1 days);
        art.witness();
        assertEq(art.witnessedDays(), 2);
        g = gasleft();
        art.tokenURI(1);
        console2.log("tokenURI gas", g - gasleft());
    }
}

interface IERC20Like {
    function totalSupply() external view returns (uint256);
}
