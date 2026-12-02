// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {ArchiveToken} from "../src/ArchiveToken.sol";

/// Stand-ins for Uniswap V2: the factory makes an empty "pair" (an address that holds tokens), and the router's
/// fee-on-transfer sell sends the tokens to that pair and pays ETH at a fixed rate. Real Uniswap V2 is exercised on a
/// mainnet fork (test/fork/ArchiveMainnetFork.t.sol).
contract MockPair {}

contract MockV2Factory {
    address public lastPair;

    function createPair(address, address) external returns (address pair) {
        pair = address(new MockPair());
        lastPair = pair;
    }
}

contract MockV2Router {
    MockV2Factory public immutable FACTORY = new MockV2Factory();
    uint256 public weiPerToken = 0.001 ether; // ETH paid per whole token sold
    bool public broken;

    function factory() external view returns (address) {
        return address(FACTORY);
    }

    function WETH() external pure returns (address) {
        return address(0xE7E7);
    }

    function breakIt() external {
        broken = true;
    }

    function swapExactTokensForETHSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256,
        address[] calldata path,
        address to,
        uint256
    ) external {
        require(!broken, "router down");
        ArchiveToken(payable(path[0])).transferFrom(msg.sender, FACTORY.lastPair(), amountIn);
        (bool ok,) = to.call{value: amountIn * weiPerToken / 1 ether}("");
        require(ok, "eth");
    }

    receive() external payable {}
}

/// The trading tax: the launch schedule, the 1.5 / 2.25 / 0.25 split, ETH to holders, and the owner's few powers.
contract ArchiveTokenTaxTest is Test {
    uint256 constant MIN = 9_250_000; // a piece's minimum backing (LP shares)
    uint256 constant PER_MIN = 10_000 ether;

    MockV2Router router;
    ArchiveToken token;
    address pair;
    address artist = makeAddr("artist");
    address team = makeAddr("team");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");

    function setUp() public {
        router = new MockV2Router();
        vm.deal(address(router), 1_000 ether);
        // This test contract plays the sale, so it can mint rewards directly.
        token = new ArchiveToken("Archive", "ARCHV", address(this), artist, team, address(router), PER_MIN, MIN * 1000, 2_500);
        pair = token.PAIR();
        token.reward(alice, MIN, MIN); // alice 10,000; artist 2,500
        token.reward(bob, MIN, MIN); // bob 10,000; artist 2,500
        token.reward(artist, MIN * 2, MIN); // artist 20,000 + 5,000: 30,000 in all, for the first liquidity
    }

    function _seedAndLaunch() internal {
        vm.prank(artist);
        token.transfer(pair, 20_000 ether); // the first liquidity (before launch only the owner can)
        vm.prank(artist);
        token.launch();
    }

    function _buy(address who, uint256 amount) internal {
        vm.prank(pair);
        token.transfer(who, amount);
    }

    function _sell(address who, uint256 amount) internal {
        vm.prank(who);
        token.transfer(pair, amount);
    }

    // ───────────── the schedule ─────────────

    function test_the_schedule_sells_90_down_10_a_minute_buys_20_then_10_then_both_4_after_a_day() public {
        assertEq(token.taxBps(true), 0, "nothing before launch");
        _seedAndLaunch();
        uint256 t0 = vm.getBlockTimestamp(); // not block.timestamp: via-IR may re-read it after each warp
        uint256[11] memory at = [uint256(0), 59, 60, 119, 120, 7 minutes, 8 minutes - 1, 8 minutes, 1 days - 1, 1 days, 400 days];
        uint256[11] memory sells = [uint256(9_000), 9_000, 8_000, 8_000, 7_000, 2_000, 2_000, 1_000, 1_000, 400, 400];
        uint256[11] memory buys = [uint256(2_000), 2_000, 1_000, 1_000, 1_000, 1_000, 1_000, 1_000, 1_000, 400, 400];
        for (uint256 k; k < at.length; ++k) {
            vm.warp(t0 + at[k]);
            assertEq(token.taxBps(true), sells[k], "sell");
            assertEq(token.taxBps(false), buys[k], "buy");
        }
    }

    // ───────────── before launch ─────────────

    function test_nothing_trades_before_launch_but_the_owner_can_seed_the_pool() public {
        vm.prank(alice);
        vm.expectRevert(ArchiveToken.NotLaunched.selector);
        token.transfer(pair, 1 ether);
        vm.prank(artist);
        token.transfer(pair, 1_000 ether); // the first liquidity
        vm.prank(pair);
        vm.expectRevert(ArchiveToken.NotLaunched.selector);
        token.transfer(alice, 1 ether);
        vm.prank(alice);
        token.transfer(bob, 1_000 ether); // wallets move freely, untaxed
        assertEq(token.balanceOf(bob), 11_000 ether);
    }

    // ───────────── taxes and the split ─────────────

    function test_a_buy_in_the_first_minute_pays_20pct_split_burned_and_kept_for_eth() public {
        _seedAndLaunch();
        uint256 supply = token.totalSupply();
        _buy(carol, 1_000 ether);
        assertEq(token.balanceOf(carol), 800 ether, "20% tax");
        uint256 tax = 200 ether;
        assertEq(token.totalSupply(), supply - tax * 5_625 / 10_000, "2.25 of 4 burned at once");
        assertEq(token.balanceOf(address(token)), tax * 4_375 / 10_000, "1.5 + 0.25 of 4 kept to sell for ETH");
    }

    function test_a_sell_three_minutes_in_pays_60pct() public {
        _seedAndLaunch();
        vm.warp(block.timestamp + 3 minutes);
        uint256 before = token.balanceOf(pair);
        _sell(alice, 1_000 ether);
        assertEq(token.balanceOf(pair) - before, 400 ether, "60% tax");
        assertEq(token.balanceOf(alice), 9_000 ether);
    }

    function test_after_a_day_both_ways_pay_4pct() public {
        _seedAndLaunch();
        vm.warp(block.timestamp + 1 days);
        _buy(carol, 1_000 ether);
        assertEq(token.balanceOf(carol), 960 ether);
        uint256 kept = token.balanceOf(address(token)); // the buy's kept tax, sold to the pool just before this sell
        uint256 before = token.balanceOf(pair);
        _sell(carol, 500 ether);
        assertEq(token.balanceOf(pair) - before, 480 ether + kept, "4% tax (plus the kept tax swapped first)");
        assertEq(token.balanceOf(carol), 460 ether);
    }

    function test_wallet_transfers_are_never_taxed_after_launch() public {
        _seedAndLaunch();
        vm.prank(alice);
        token.transfer(carol, 1_000 ether);
        assertEq(token.balanceOf(carol), 1_000 ether);
        vm.prank(alice);
        token.approve(bob, 500 ether);
        vm.prank(bob);
        token.transferFrom(alice, carol, 500 ether);
        assertEq(token.balanceOf(carol), 1_500 ether);
    }

    function _nextBlock() internal {
        vm.roll(vm.getBlockNumber() + 1); // not block.number: via-IR may re-read it
    }

    /// The kept share is sold for ETH on a later sell: 6/7 to holders (1.5 of 1.75), 1/7 to the team (0.25 of 1.75).
    /// The holders' share is queued and shared out from the next block.
    function test_kept_tax_is_sold_for_eth_on_a_later_sell_holders_and_team_split_6_to_1() public {
        _seedAndLaunch();
        vm.warp(block.timestamp + 1 days);
        _buy(carol, 1_000 ether); // 40 tax: 22.5 burned, 17.5 kept
        uint256 kept = token.balanceOf(address(token));
        assertEq(kept, 17.5 ether);
        _sell(alice, 100 ether); // triggers the swap (kept >= 0.01% of supply)
        uint256 eth = kept * 0.001 ether / 1 ether;
        assertEq(token.teamOwed(), eth * 625 / 4_375);
        assertEq(token.pendingEth(), eth - eth * 625 / 4_375, "queued for holders");
        assertEq(token.totalDistributed(), 0, "not shared out in the same block");
        assertEq(address(token).balance, eth);
        _nextBlock();
        vm.prank(bob);
        token.claim(); // the first claim (or token movement) in a later block shares it out
        assertEq(token.totalDistributed(), eth - eth * 625 / 4_375);
        assertEq(token.pendingEth(), 0);
        token.payTeam();
        assertEq(team.balance, eth * 625 / 4_375);
        assertEq(token.teamOwed(), 0);
    }

    function test_a_failed_swap_never_blocks_the_sell() public {
        _seedAndLaunch();
        vm.warp(block.timestamp + 1 days);
        _buy(carol, 1_000 ether);
        router.breakIt();
        _sell(alice, 100 ether);
        assertEq(token.balanceOf(alice), 9_900 ether, "the sell went through");
        assertGt(token.balanceOf(address(token)), 0, "the kept tax waits for the next sell");
        assertEq(token.allowance(address(token), address(router)), 0);
    }

    // ───────────── ETH to holders ─────────────

    function test_holders_earn_eth_pro_rata_from_when_they_hold_and_keep_it_when_they_move() public {
        _seedAndLaunch(); // pool holds 20,000; alice 10,000, bob 10,000, artist 10,000
        assertEq(token.eligibleSupply(), 30_000 ether, "the pool's tokens don't earn");
        vm.deal(address(this), 100 ether);
        token.distribute{value: 30 ether}(); // 0.001 ETH per token
        assertEq(token.claimable(alice), 0, "shared out from the next block");
        _nextBlock();
        assertApproxEqAbs(token.claimable(alice), 10 ether, 1);
        assertApproxEqAbs(token.claimable(artist), 10 ether, 1);
        assertEq(token.claimable(pair), 0);
        assertEq(token.claimable(address(token)), 0);

        vm.prank(alice);
        token.transfer(carol, 5_000 ether); // carol doesn't get alice's past ETH; alice keeps it
        assertApproxEqAbs(token.claimable(alice), 10 ether, 1);
        assertEq(token.claimable(carol), 0);

        token.distribute{value: 30 ether}();
        _nextBlock();
        assertApproxEqAbs(token.claimable(alice), 15 ether, 2);
        assertApproxEqAbs(token.claimable(carol), 5 ether, 2);
        assertApproxEqAbs(token.claimable(bob), 20 ether, 2);

        uint256 owed = token.claimable(bob);
        vm.prank(bob);
        token.claim();
        assertEq(bob.balance, owed);
        vm.prank(bob);
        vm.expectRevert(ArchiveToken.NothingToClaim.selector);
        token.claim();
    }

    function test_eth_sent_directly_is_refused_but_anyone_can_distribute() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(token).call{value: 1 ether}("");
        assertFalse(ok, "only the router's swap pays ETH in directly");
        vm.prank(alice);
        token.distribute{value: 1 ether}();
        assertEq(token.pendingEth(), 1 ether);
        _nextBlock();
        assertApproxEqAbs(token.claimable(alice) + token.claimable(bob) + token.claimable(artist), 1 ether, 3);
    }

    // ───────────── the owner ─────────────

    function test_only_the_owner_launches_once_exempts_and_renounces_after_launch() public {
        vm.prank(alice);
        vm.expectRevert(ArchiveToken.NotOwner.selector);
        token.launch();
        vm.prank(artist);
        vm.expectRevert(ArchiveToken.NotLaunched.selector);
        token.renounceOwnership(); // not before launch: trading could never open
        vm.prank(artist);
        vm.expectRevert(ArchiveToken.BadConfig.selector);
        token.setTaxExempt(pair, true); // never the pool
        vm.prank(artist);
        token.setTaxExempt(carol, true); // e.g. a community liquidity pot
        _seedAndLaunch();
        vm.prank(artist);
        vm.expectRevert(ArchiveToken.AlreadyLaunched.selector);
        token.launch();

        _buy(carol, 1_000 ether);
        assertEq(token.balanceOf(carol), 1_000 ether, "exempt: untaxed");

        vm.prank(artist);
        token.renounceOwnership();
        assertEq(token.owner(), address(0));
        vm.prank(artist);
        vm.expectRevert(ArchiveToken.NotOwner.selector);
        token.setTaxExempt(alice, true);
    }

    /// Internal review (1132df4), N5: launch waits for the first liquidity, so it can't switch off seedLiquidity on an
    /// empty pool.
    function test_launch_waits_for_the_first_liquidity() public {
        vm.prank(artist);
        vm.expectRevert(ArchiveToken.NotSeeded.selector);
        token.launch();
        _seedAndLaunch();
        assertGt(token.launchedAt(), 0);
    }

    function test_without_a_router_there_is_no_pool_and_no_tax() public {
        ArchiveToken plain = new ArchiveToken("A", "A", address(this), artist, team, address(0), PER_MIN, MIN, 2_500);
        assertEq(plain.PAIR(), address(0));
        vm.prank(artist);
        vm.expectRevert(ArchiveToken.BadConfig.selector);
        plain.launch();
    }
}
