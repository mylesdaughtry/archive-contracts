// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {WitnessSale} from "../src/WitnessSale.sol";

/// Minimal 18-dec ERC20 stand-in for WIT (the real token's transfer semantics are the plain OZ-style bool).
contract MockWit {
    string public name = "Witness";
    string public symbol = "WIT";
    uint8 public constant decimals = 18;
    mapping(address => uint256) public balanceOf;

    constructor(address to, uint256 amount) { balanceOf[to] = amount; }

    /// test helper: credit a balance directly, so a mock whose transfer misbehaves can still be funded.
    function mint(address to, uint256 amount) external { balanceOf[to] += amount; }

    function transfer(address to, uint256 amount) external virtual returns (bool) {
        require(balanceOf[msg.sender] >= amount, "bal");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// A WIT whose transfer returns false — the sale must revert rather than mark a claim settled.
contract FalseWit is MockWit {
    constructor(address to, uint256 a) MockWit(to, a) {}
    function transfer(address, uint256) external pure override returns (bool) { return false; }
}

/// Re-enters refund() to prove the guard holds and a buyer cannot drain more than they put in.
contract Reenterer {
    WitnessSale public sale;
    bool public hit;
    constructor(WitnessSale s) { sale = s; }
    function go() external payable { sale.buy{value: msg.value}(); }
    function pull() external { sale.refund(); }
    receive() external payable {
        if (!hit) { hit = true; try sale.refund() { } catch { } }
    }
}

contract WitnessSaleTest is Test {
    MockWit wit;
    WitnessSale sale;

    address artist = makeAddr("artist");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");

    // The production configuration, so these tests exercise exactly what gets deployed.
    uint256 constant WIT_PER_ETH = 2_500_000 ether; // 1 ETH = 2,500,000 WIT for backers
    uint256 constant POOL_RATE = 2_000_000 ether;    // the pool is seeded lower, so the curve opens 1.25x up
    uint256 constant SOFT = 1 ether;                 // launch milestone -> starts the clock
    uint256 constant HARD = 3.3 ether;               // backer sale closes
    uint256 constant CLOCK = 24 hours;               // window after the milestone
    uint256 constant FAIL_AFTER = 24 hours;          // milestone missed by here -> refunds
    uint256 constant WALLET_CAP = 0.25 ether;        // max per backer

    function _deploy(uint256 perWalletCap) internal returns (WitnessSale s) {
        s = new WitnessSale(address(wit), artist, WIT_PER_ETH, SOFT, HARD, CLOCK, FAIL_AFTER, perWalletCap);
    }

    function _fund(WitnessSale s) internal {
        // read first: vm.prank applies to the next external call, and `s.witRequired()`
        // evaluated inside the argument list would otherwise consume it.
        uint256 need = s.witRequired();
        vm.prank(artist);
        wit.transfer(address(s), need);
    }

    function setUp() public {
        wit = new MockWit(artist, 20_000_000 ether);
        sale = _deploy(0);
        _fund(sale);
        vm.deal(alice, 100 ether);
        vm.deal(bob, 100 ether);
        vm.deal(carol, 100 ether);
    }

    // ───────────── config ─────────────

    function test_witRequired_covers_a_full_subscription() public view {
        // 3.3 ETH at 2.5M WIT/ETH = 8,250,000 WIT
        assertEq(sale.witRequired(), 8_250_000 ether);
        assertTrue(sale.funded());
    }

    function test_constructor_rejects_bad_config() public {
        vm.expectRevert(WitnessSale.BadConfig.selector);
        new WitnessSale(address(0), artist, WIT_PER_ETH, SOFT, HARD, CLOCK, FAIL_AFTER, 0);
        vm.expectRevert(WitnessSale.BadConfig.selector);
        new WitnessSale(address(wit), address(0), WIT_PER_ETH, SOFT, HARD, CLOCK, FAIL_AFTER, 0);
        vm.expectRevert(WitnessSale.BadConfig.selector);
        new WitnessSale(address(wit), artist, 0, SOFT, HARD, CLOCK, FAIL_AFTER, 0);
        vm.expectRevert(WitnessSale.BadConfig.selector); // hardCap < softCap
        new WitnessSale(address(wit), artist, WIT_PER_ETH, 2 ether, 1 ether, CLOCK, FAIL_AFTER, 0);
        vm.expectRevert(WitnessSale.BadConfig.selector);
        new WitnessSale(address(wit), artist, WIT_PER_ETH, SOFT, HARD, 0, FAIL_AFTER, 0);
    }

    function test_buy_reverts_until_the_wit_is_in_the_contract() public {
        WitnessSale s = _deploy(0);
        assertFalse(s.funded());
        vm.prank(alice);
        vm.expectRevert(WitnessSale.Underfunded.selector);
        s.buy{value: 1 ether}();
    }

    function test_plain_transfer_is_refused() public {
        vm.prank(alice);
        (bool ok,) = address(sale).call{value: 1 ether}("");
        assertFalse(ok, "receive() must force buyers through buy()");
    }

    // ───────────── buying + the milestone clock ─────────────

    function test_buy_accrues_contribution_and_owed_wit() public {
        vm.prank(alice);
        sale.buy{value: 0.5 ether}();
        assertEq(sale.raised(), 0.5 ether);
        assertEq(sale.contributed(alice), 0.5 ether);
        assertEq(sale.witOwed(alice), 1_250_000 ether); // 0.5 * 2.5M
        assertEq(sale.clockEnds(), 0, "below the milestone: no clock yet");
        assertTrue(sale.isOpen());
    }

    function test_milestone_starts_the_clock_once_and_later_buys_never_extend_it() public {
        vm.prank(alice);
        sale.buy{value: 0.9 ether}();
        assertEq(sale.clockEnds(), 0);

        vm.prank(bob);
        sale.buy{value: 0.2 ether}(); // crosses 1 ETH
        uint256 ends = sale.clockEnds();
        assertEq(ends, block.timestamp + CLOCK, "clock starts at the milestone");
        assertTrue(sale.raised() >= SOFT);

        vm.warp(block.timestamp + 6 hours);
        vm.prank(carol);
        sale.buy{value: 0.5 ether}();
        assertEq(sale.clockEnds(), ends, "a later buy must not extend the clock");
    }

    function test_sale_closes_when_the_clock_expires_past_the_milestone() public {
        vm.prank(alice);
        sale.buy{value: 1.2 ether}();
        assertTrue(sale.isOpen());

        vm.warp(sale.clockEnds());
        assertFalse(sale.isOpen());
        assertTrue(sale.succeeded());

        vm.prank(bob);
        vm.expectRevert(WitnessSale.SaleNotOpen.selector);
        sale.buy{value: 0.1 ether}();
    }

    // ───────────── hard cap ─────────────

    function test_hard_cap_partially_fills_and_refunds_the_excess() public {
        vm.prank(alice);
        sale.buy{value: 3 ether}();

        uint256 before = bob.balance;
        vm.prank(bob);
        sale.buy{value: 1 ether}(); // only 0.3 fits

        assertEq(sale.raised(), HARD, "cap is never overshot");
        assertEq(sale.contributed(bob), 0.3 ether);
        assertEq(bob.balance, before - 0.3 ether, "the excess came straight back");
        assertTrue(sale.succeeded(), "hitting the cap closes the sale immediately");
    }

    function test_no_buying_after_the_cap() public {
        vm.prank(alice);
        sale.buy{value: HARD}();
        assertFalse(sale.isOpen());
        vm.prank(bob);
        vm.expectRevert(WitnessSale.SaleNotOpen.selector);
        sale.buy{value: 0.1 ether}();
    }

    // ───────────── per-wallet cap ─────────────

    function test_per_wallet_cap_trims_the_buy_and_then_refuses() public {
        WitnessSale s = _deploy(WALLET_CAP); // the production 0.25 ETH cap
        _fund(s);

        uint256 before = alice.balance;
        vm.prank(alice);
        s.buy{value: 2 ether}();              // trimmed to the cap, the rest handed straight back
        assertEq(s.contributed(alice), WALLET_CAP);
        assertEq(alice.balance, before - WALLET_CAP);

        vm.prank(alice);
        vm.expectRevert(WitnessSale.WalletCapExceeded.selector);
        s.buy{value: 0.1 ether}();

        vm.prank(bob); // a different wallet still has its own room
        s.buy{value: WALLET_CAP}();
        assertEq(s.raised(), 2 * WALLET_CAP);
    }

    /// Pins the exact configuration that ships, plus the derived numbers the launch copy quotes — so a
    /// changed constant fails here rather than surfacing as wrong marketing after deploy.
    function test_production_configuration() public {
        WitnessSale s = _deploy(WALLET_CAP);
        assertEq(s.WIT_PER_ETH(), 2_500_000 ether, "1 ETH = 2,500,000 WIT for backers");
        assertEq(s.SOFT_CAP(), 1 ether, "milestone");
        assertEq(s.HARD_CAP(), 3.3 ether, "sale closes");
        assertEq(s.CLOCK(), 24 hours, "window after the milestone");
        assertEq(s.PER_WALLET_CAP(), 0.25 ether, "per backer");

        // The pool is seeded at the LOWER rate, so the curve opens 1.25x above what backers paid. The
        // premium is funded from the reserve, not from the pool, so the public float is untouched.
        assertGt(s.WIT_PER_ETH(), POOL_RATE, "backers must not open underwater");
        assertEq((s.WIT_PER_ETH() * 100) / POOL_RATE, 125, "backer premium is 1.25x");

        // A full raise sells 8,250,000 and pairs 6,600,000 into the pool, leaving 3,000,000 as the reserve.
        assertEq(s.witRequired(), 8_250_000 ether);
        uint256 poolPairing = (s.HARD_CAP() * POOL_RATE) / 1 ether;
        assertEq(poolPairing, 6_600_000 ether, "public float is unchanged by the premium");
        assertEq(17_850_000 ether - s.witRequired() - poolPairing, 3_000_000 ether, "reserve at a full raise");

        // The reserve is a REMAINDER, not an allocation: a weak raise leaves far more of it behind.
        uint256 weakSale = (1 ether * s.WIT_PER_ETH()) / 1 ether;
        uint256 weakPool = (1 ether * POOL_RATE) / 1 ether;
        assertEq(17_850_000 ether - weakSale - weakPool, 13_350_000 ether, "reserve if the sale only hits 1 ETH");

        // A capped backer gets 625,000 WIT = 2.98% of the 21,000,000 supply.
        assertEq((WALLET_CAP * s.WIT_PER_ETH()) / 1 ether, 625_000 ether);

        // It takes 4 capped wallets to reach the milestone, and a 14th to close the cap (3.3 / 0.25 = 13.2).
        assertEq(s.SOFT_CAP() / WALLET_CAP, 4);
        assertEq(s.HARD_CAP() / WALLET_CAP, 13);
    }

    // ───────────── success: claim / withdraw / sweep ─────────────

    function _succeed() internal {
        vm.prank(alice);
        sale.buy{value: 1 ether}();
        vm.prank(bob);
        sale.buy{value: 0.5 ether}();
        vm.warp(sale.clockEnds());
        assertTrue(sale.succeeded());
    }

    function test_claim_pays_the_fixed_price_once() public {
        _succeed();
        vm.prank(alice);
        sale.claim();
        assertEq(wit.balanceOf(alice), 2_500_000 ether);

        vm.prank(alice);
        vm.expectRevert(WitnessSale.AlreadyDone.selector);
        sale.claim();

        vm.prank(bob);
        sale.claim();
        assertEq(wit.balanceOf(bob), 1_250_000 ether);
    }

    function test_claim_is_blocked_before_the_sale_succeeds() public {
        vm.prank(alice);
        sale.buy{value: 0.4 ether}();
        vm.prank(alice);
        vm.expectRevert(WitnessSale.NotSucceeded.selector);
        sale.claim();
    }

    function test_withdraw_is_artist_only_after_success_and_once() public {
        _succeed();
        vm.prank(alice);
        vm.expectRevert(WitnessSale.NotArtist.selector);
        sale.withdraw();

        uint256 before = artist.balance;
        vm.prank(artist);
        sale.withdraw();
        assertEq(artist.balance, before + 1.5 ether, "the artist receives the raise to seed the pool");

        vm.prank(artist);
        vm.expectRevert(WitnessSale.AlreadyDone.selector);
        sale.withdraw();
    }

    function test_withdraw_blocked_while_the_sale_is_still_open() public {
        vm.prank(alice);
        sale.buy{value: 1 ether}();
        vm.prank(artist);
        vm.expectRevert(WitnessSale.NotSucceeded.selector);
        sale.withdraw();
    }

    function test_sweepUnsold_never_starves_a_pending_claim() public {
        _succeed(); // raised 1.5 ETH -> owes 3,750,000 WIT; contract holds 8,250,000
        uint256 owed = 3_750_000 ether;

        vm.prank(artist);
        sale.sweepUnsold();
        assertEq(wit.balanceOf(address(sale)), owed, "exactly the owed amount stays behind");

        // both buyers can still claim in full after the sweep
        vm.prank(alice);
        sale.claim();
        vm.prank(bob);
        sale.claim();
        assertEq(wit.balanceOf(alice), 2_500_000 ether);
        assertEq(wit.balanceOf(bob), 1_250_000 ether);
        assertEq(wit.balanceOf(address(sale)), 0);
    }

    function test_sweepUnsold_is_artist_only_and_needs_success() public {
        vm.prank(alice);
        sale.buy{value: 1 ether}();
        vm.prank(artist);
        vm.expectRevert(WitnessSale.NotSucceeded.selector);
        sale.sweepUnsold();

        _succeed();
        vm.prank(alice);
        vm.expectRevert(WitnessSale.NotArtist.selector);
        sale.sweepUnsold();
    }

    // ───────────── failure: refund / recover ─────────────

    function test_failed_raise_refunds_everyone_in_full() public {
        vm.prank(alice);
        sale.buy{value: 0.4 ether}();
        vm.prank(bob);
        sale.buy{value: 0.3 ether}();
        assertFalse(sale.failed());

        vm.warp(sale.FAIL_DEADLINE());
        assertTrue(sale.failed());
        assertFalse(sale.isOpen());
        assertFalse(sale.succeeded());

        uint256 a0 = alice.balance;
        vm.prank(alice);
        sale.refund();
        assertEq(alice.balance, a0 + 0.4 ether);
        assertEq(sale.contributed(alice), 0);

        vm.prank(alice);
        vm.expectRevert(WitnessSale.NothingToClaim.selector);
        sale.refund();

        vm.prank(bob);
        sale.refund();
        assertEq(address(sale).balance, 0, "no ETH stranded");
    }

    function test_refund_blocked_while_open_and_after_success() public {
        vm.prank(alice);
        sale.buy{value: 0.4 ether}();
        vm.prank(alice);
        vm.expectRevert(WitnessSale.NotFailed.selector);
        sale.refund();

        vm.prank(bob);
        sale.buy{value: 1 ether}();
        vm.warp(sale.clockEnds());
        vm.prank(alice);
        vm.expectRevert(WitnessSale.NotFailed.selector);
        sale.refund();
    }

    function test_crossing_the_milestone_prevents_failure_even_after_the_deadline() public {
        vm.prank(alice);
        sale.buy{value: SOFT}();
        vm.warp(sale.FAIL_DEADLINE() + 1);
        assertFalse(sale.failed(), "a raise that hit the milestone can never 'fail'");
        assertTrue(sale.succeeded());
    }

    function test_recover_returns_the_wit_after_a_failure() public {
        vm.prank(alice);
        sale.buy{value: 0.2 ether}();
        vm.warp(sale.FAIL_DEADLINE());

        uint256 before = wit.balanceOf(artist);
        vm.prank(artist);
        sale.recover();
        assertEq(wit.balanceOf(artist), before + 8_250_000 ether);
        assertEq(wit.balanceOf(address(sale)), 0);

        vm.prank(alice); // the buyer's refund is untouched by recover()
        sale.refund();
        assertEq(sale.contributed(alice), 0);
    }

    function test_recover_is_artist_only_and_needs_failure() public {
        vm.prank(artist);
        vm.expectRevert(WitnessSale.NotFailed.selector);
        sale.recover();

        vm.warp(sale.FAIL_DEADLINE());
        vm.prank(alice);
        vm.expectRevert(WitnessSale.NotArtist.selector);
        sale.recover();
    }

    // ───────────── safety ─────────────

    function test_refund_reentrancy_cannot_double_withdraw() public {
        Reenterer r = new Reenterer(sale);
        vm.deal(address(r), 1 ether);
        r.go{value: 0.4 ether}();

        vm.warp(sale.FAIL_DEADLINE());
        uint256 before = address(r).balance;
        r.pull(); // its receive() re-enters refund(); the guard (and the zeroed balance) must hold
        assertEq(address(r).balance, before + 0.4 ether, "refunded exactly once");
        assertEq(sale.contributed(address(r)), 0);
    }

    function test_a_false_returning_transfer_reverts_the_claim() public {
        FalseWit bad = new FalseWit(artist, 20_000_000 ether);
        WitnessSale s = new WitnessSale(address(bad), artist, WIT_PER_ETH, SOFT, HARD, CLOCK, FAIL_AFTER, 0);
        bad.mint(address(s), s.witRequired()); // transfer() is broken on purpose, so credit directly

        vm.prank(alice);
        s.buy{value: 1 ether}();
        vm.warp(s.clockEnds());

        vm.prank(alice);
        vm.expectRevert(WitnessSale.TransferFailed.selector);
        s.claim();
        assertFalse(s.claimed(alice), "a failed transfer must not mark the claim settled");
    }

    function test_accounting_closes_out_exactly_at_a_full_subscription() public {
        vm.prank(alice);
        sale.buy{value: 2 ether}();
        vm.prank(bob);
        sale.buy{value: 1.3 ether}();
        assertEq(sale.raised(), HARD);
        assertTrue(sale.succeeded());

        vm.prank(alice);
        sale.claim();
        vm.prank(bob);
        sale.claim();
        // a fully subscribed sale distributes exactly witRequired() and leaves nothing behind
        assertEq(wit.balanceOf(alice) + wit.balanceOf(bob), sale.witRequired());
        assertEq(wit.balanceOf(address(sale)), 0);

        vm.prank(artist);
        vm.expectRevert(WitnessSale.NothingToClaim.selector);
        sale.sweepUnsold();
    }
}
