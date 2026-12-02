// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {ArchiveToken} from "src/ArchiveToken.sol";

contract MockPair {
    function totalSupply() external pure returns (uint256) {
        return 1;
    }
}

contract MockV2Factory {
    function getPair(address, address) external pure returns (address) {
        return address(0);
    }

    function createPair(address, address) external returns (address pair) {
        pair = address(new MockPair());
    }
}

contract MockV2Router {
    MockV2Factory public immutable FACTORY = new MockV2Factory();

    function factory() external view returns (address) {
        return address(FACTORY);
    }

    function WETH() external pure returns (address) {
        return address(0xE7E7);
    }

    function swapExactTokensForETHSupportingFeeOnTransferTokens(uint256, uint256, address[] calldata, address, uint256)
        external
        pure
    {
        revert("no swaps in this test");
    }
}

/// While fewer than MIN_ELIGIBLE tokens are held outside the pool, queued holder ETH waits. The share-out then happens at
/// the first movement after the eligible supply crosses 1 ARCHV, which can be later in the same block, even in the same
/// transaction as the buy that crossed it. A balance held only within one block then takes the whole queue.
contract ThinEligibleSameBlockTest is Test {
    uint256 constant MIN = 9_250_000;
    ArchiveToken token;
    address pair;
    address artist = makeAddr("artist");
    address alice = makeAddr("alice");
    address attacker = makeAddr("attacker");

    function setUp() public {
        MockV2Router router = new MockV2Router();
        token = new ArchiveToken("Archive", "ARCHV", address(this), artist, artist, address(router), 10_000 ether, MIN * 1000, 2_500);
        pair = token.PAIR();
        token.reward(alice, MIN, MIN); // alice 10,000; artist 2,500
        vm.prank(artist);
        token.transfer(pair, 2_500 ether); // the artist's reserve seeds the pool
        vm.prank(artist);
        token.launch();
        vm.warp(block.timestamp + 2 days); // 4% tax
        vm.prank(alice);
        token.transfer(pair, 10_000 ether); // alice sells out: nothing earns now
        assertLt(token.eligibleSupply(), token.MIN_ELIGIBLE());
        // ETH for holders is queued (a distribute here; a swap-back queues the same way)
        token.distribute{value: 1 ether}();
        vm.roll(block.number + 1);
    }

    function test_one_block_balance_takes_queued_eth() public {
        // One transaction in practice: buy 100 ARCHV from the pool, touch the token once more, read what's claimable.
        vm.prank(pair);
        token.transfer(attacker, 100 ether); // a buy (taxed 4%); the share-out before it was skipped (eligible < 1e18)
        vm.prank(attacker);
        token.transfer(attacker, 0); // second movement in the same block: shares the queue over the new balance
        // The attacker's balance arrived in this block; it should earn nothing from ETH queued before it.
        assertEq(token.claimable(attacker), 0, "a balance held only within this block earned queued ETH");
    }
}
