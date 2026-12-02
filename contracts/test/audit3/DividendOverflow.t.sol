// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

// The third review's proof for medium #1, as the auditors wrote it: it failed on 8a7cf7d and passes with the fix.

import {Test} from "forge-std/Test.sol";
import {ArchiveToken} from "src/ArchiveToken.sol";

contract ScratchPair {}

contract ScratchFactory {
    address public lastPair;

    function createPair(address, address) external returns (address pair) {
        pair = address(new ScratchPair());
        lastPair = pair;
    }
}

contract ScratchRouter {
    ScratchFactory public immutable FACTORY = new ScratchFactory();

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
        revert("unused");
    }
}

/// One holder who briefly owns all of ARCHV's eligible supply pushes it down to 1 wei (by sending the rest to the token
/// contract, which doesn't count), distributes ETH and claims it straight back. `_magPerShare` is now ~2^188, and every
/// later mint's reward overflows in `_afterTokenTransfer` (`mag * amount`), so no further piece can be minted.
contract DividendOverflowTest is Test {
    uint256 constant MIN = 9_250_000;
    uint256 constant PER_MIN = 10_000 ether;

    ArchiveToken token;
    address pair;
    address artist = makeAddr("artist");
    address team = makeAddr("team");
    address attacker = makeAddr("attacker");
    address bob = makeAddr("bob");

    function setUp() public {
        ScratchRouter router = new ScratchRouter();
        // This test contract plays the sale.
        token = new ArchiveToken("Archive", "ARCHV", address(this), artist, team, address(router), PER_MIN, MIN * 1000, 2_500);
        pair = token.PAIR();
    }

    function test_tiny_eligible_supply_lets_one_holder_brick_every_later_mint() public {
        // First collector's mint: attacker 10,000 ARCHV, artist 2,500.
        token.reward(attacker, MIN, MIN);
        // The artist pairs its reserve in the pool (before launch only the owner can).
        vm.prank(artist);
        token.transfer(pair, 2_500 ether);

        // Attacker keeps 1 wei: a plain wallet transfer to the token contract, untaxed and allowed before launch.
        vm.startPrank(attacker);
        // (Each step is tolerated to revert, so a fix that refuses it still lets the test reach the real check.)
        try token.transfer(address(token), 10_000 ether - 1) {} catch {}

        vm.deal(attacker, 1 ether);
        token.distribute{value: 1 ether}(); // on this code eligible supply is 1 wei here
        try token.claim() {} catch {} // on this code all 1 ETH comes straight back: the attack costs no ETH
        vm.stopPrank();

        // The next collector's mint calls reward(); it must still mint 10,000 + 2,500.
        token.reward(bob, MIN, MIN);
        assertEq(token.balanceOf(bob), PER_MIN, "the next mint's reward");
    }
}
