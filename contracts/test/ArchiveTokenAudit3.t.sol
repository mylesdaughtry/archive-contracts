// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {ArchiveToken} from "../src/ArchiveToken.sol";
import {MockV2Router} from "./ArchiveTokenTax.t.sol";

/// The third review's other token findings, fixed (its three proofs are in test/audit3/): holders' ETH is shared out
/// from the next block, so a balance held only within one block (a flash loan) earns nothing; the swap-back runs at
/// most once a block; tokens can't be parked at address(0); ETH from the router outside a swap is refused; and ETH waits
/// while too few tokens can earn it.
contract ArchiveTokenAudit3Test is Test {
    uint256 constant MIN = 9_250_000;
    uint256 constant PER_MIN = 10_000 ether;

    MockV2Router router;
    ArchiveToken token;
    address pair;
    address artist = makeAddr("artist");
    address team = makeAddr("team");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    address attacker = makeAddr("attacker");

    function setUp() public {
        router = new MockV2Router();
        vm.deal(address(router), 1_000 ether);
        token = new ArchiveToken("Archive", "ARCHV", address(this), artist, team, address(router), PER_MIN, MIN * 1000, 2_500);
        pair = token.PAIR();
        token.reward(alice, MIN, MIN);
        token.reward(bob, MIN * 10, MIN); // bob 100,000: the lender below
        token.reward(artist, MIN * 2, MIN);
    }

    function _nextBlock() internal {
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _launchAndKeepSomeTax() internal {
        vm.prank(artist);
        token.transfer(pair, 20_000 ether);
        vm.prank(artist);
        token.launch();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(pair);
        token.transfer(carol, 5_000 ether); // a buy: 4% tax, 43.75% of it kept to sell for ETH
        _nextBlock();
    }

    function test_a_balance_held_only_within_a_block_earns_nothing() public {
        _launchAndKeepSomeTax();
        // One transaction: borrow 100,000 (an untaxed wallet transfer, standing in for a flash loan), sell enough to run
        // the swap-back, try to claim, repay.
        vm.prank(bob);
        token.transfer(attacker, 100_000 ether);
        vm.prank(attacker);
        token.transfer(pair, 100 ether);
        assertGt(token.pendingEth(), 0, "the swap-back sold for ETH");
        vm.prank(attacker);
        vm.expectRevert(ArchiveToken.NothingToClaim.selector);
        token.claim();
        uint256 left = token.balanceOf(attacker);
        vm.prank(attacker);
        token.transfer(bob, left);
        // From the next block the ETH goes to those who held: not the borrower, who holds nothing now.
        _nextBlock();
        assertEq(token.claimable(attacker), 0, "a one-block balance earns nothing");
        assertGt(token.claimable(alice), 0);
        assertGt(token.claimable(bob), 0);
    }

    function test_the_swap_back_runs_at_most_once_a_block() public {
        vm.prank(artist);
        token.transfer(pair, 50_000 ether);
        vm.prank(artist);
        token.launch();
        vm.prank(pair);
        token.transfer(carol, 20_000 ether); // a first-minute buy: 20% tax, 1,750 kept: several batches' worth
        _nextBlock();
        vm.prank(alice);
        token.transfer(pair, 100 ether);
        uint256 eth = address(token).balance;
        assertGt(eth, 0, "the first sell of the block ran a batch");
        vm.prank(carol);
        token.transfer(pair, 100 ether);
        assertEq(address(token).balance, eth, "the second sell of the block didn't");
        _nextBlock();
        vm.prank(carol);
        token.transfer(pair, 100 ether);
        assertGt(address(token).balance, eth, "the next block's first sell does");
    }

    function test_a_tiny_sell_never_runs_the_swap_back() public {
        _launchAndKeepSomeTax();
        uint256 below = token.totalSupply() / 10_000 - 1;
        vm.prank(alice);
        token.transfer(pair, below);
        assertEq(address(token).balance, 0, "a sell below 0.01% of supply doesn't sell the kept tax");
        vm.prank(attacker);
        token.transfer(pair, 0);
        assertEq(address(token).balance, 0);
    }

    function test_tokens_cant_be_parked_at_address_zero() public {
        vm.prank(alice);
        vm.expectRevert(ArchiveToken.ZeroAddress.selector);
        token.transfer(address(0), 1 ether);
        vm.prank(alice);
        token.approve(bob, 1 ether);
        vm.prank(bob);
        vm.expectRevert(ArchiveToken.ZeroAddress.selector);
        token.transferFrom(alice, address(0), 1 ether);
    }

    function test_eth_from_the_router_outside_a_swap_is_refused() public {
        vm.prank(address(router));
        (bool ok,) = address(token).call{value: 1 ether}("");
        assertFalse(ok, "it would be booked nowhere");
    }

    function test_eth_waits_while_too_few_tokens_can_earn_it() public {
        ArchiveToken t = new ArchiveToken("A", "A", address(this), artist, team, address(router), PER_MIN, MIN * 1000, 2_500);
        t.reward(alice, MIN, MIN); // alice 10,000, artist 2,500
        address tPair = t.PAIR();
        vm.prank(artist);
        t.transfer(tPair, 2_500 ether); // the artist seeds the pool (it doesn't earn)
        vm.prank(alice);
        t.transfer(address(t), 10_000 ether - 0.5 ether); // eligible supply: 0.5 ARCHV
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        t.distribute{value: 1 ether}();
        _nextBlock();
        assertEq(t.claimable(alice), 0, "too few tokens can earn: it waits");
        t.reward(bob, MIN, MIN); // bob 10,000 and the artist's 2,500 reserve: 12,500.5 eligible now
        _nextBlock();
        assertApproxEqAbs(t.claimable(bob), uint256(1 ether) * 20_000 / 25_001, 1e6, "shared out once enough can earn");
        // ...and the per-token share stays small, so every later mint still works.
        for (uint256 i; i < 5; ++i) t.reward(carol, MIN * 1000, MIN);
        assertEq(t.balanceOf(carol), 5 * 10_000_000 ether);
    }
}
