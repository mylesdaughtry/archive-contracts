// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {WitnessSale} from "../src/WitnessSale.sol";
import {WitnessReserve} from "../src/WitnessReserve.sol";

/// Minimal 18-dec ERC20 stand-in for WIT (the real token's transfer semantics are the plain OZ-style bool).
contract MockWit {
    /// The WIT token's MINTER is the pool; this mock stands in for both, never retired unless told.
    address public successor;
    function MINTER() external view returns (address) { return address(this); }
    function retire(address s) external { successor = s; }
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
    uint256 constant GRACE = 72 hours;               // claims open on their own this long after close
    uint256 constant RESERVE_LOCK = 180 days;        // the lock the sale deploys for itself
    /// The sale creates its own WitnessReserve, so this is read back from it rather than chosen here.
    address reserve;

    function _deploy(uint256 perWalletCap) internal returns (WitnessSale s) {
        s = new WitnessSale(address(wit), artist, WIT_PER_ETH, SOFT, HARD, CLOCK, FAIL_AFTER, perWalletCap, RESERVE_LOCK, GRACE, POOL_RATE);
        reserve = s.RESERVE();
    }

    function _fund(WitnessSale s) internal {
        // read first: vm.prank applies to the next external call, and `s.witRequired()`
        // evaluated inside the argument list would otherwise consume it.
        // The sale now custodies the pool budget too, so funded() needs both halves. withdraw() hands
        // the artist the part the raise called for; the rest is swept to RESERVE. IMD round 4 finding 4.
        uint256 need = s.witRequired() + s.maxPoolPairing();
        vm.prank(artist);
        wit.transfer(address(s), need);
    }

    function setUp() public {
        wit = new MockWit(artist, 80_000_000 ether);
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
        new WitnessSale(address(0), artist, WIT_PER_ETH, SOFT, HARD, CLOCK, FAIL_AFTER, 0, RESERVE_LOCK, GRACE, POOL_RATE);
        vm.expectRevert(WitnessSale.BadConfig.selector);
        new WitnessSale(address(wit), address(0), WIT_PER_ETH, SOFT, HARD, CLOCK, FAIL_AFTER, 0, RESERVE_LOCK, GRACE, POOL_RATE);
        vm.expectRevert(WitnessSale.BadConfig.selector);
        new WitnessSale(address(wit), artist, 0, SOFT, HARD, CLOCK, FAIL_AFTER, 0, RESERVE_LOCK, GRACE, POOL_RATE);
        vm.expectRevert(WitnessSale.BadConfig.selector); // hardCap < softCap
        new WitnessSale(address(wit), artist, WIT_PER_ETH, 2 ether, 1 ether, CLOCK, FAIL_AFTER, 0, RESERVE_LOCK, GRACE, POOL_RATE);
        vm.expectRevert(WitnessSale.BadConfig.selector);
        new WitnessSale(address(wit), artist, WIT_PER_ETH, SOFT, HARD, 0, FAIL_AFTER, 0, RESERVE_LOCK, GRACE, POOL_RATE);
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
        _withdrawThenOpen(sale);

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
        // Reach claims by the GRACE path, not openClaims(): that now requires withdraw() first, and
        // withdrawing here would break the tests that assert on withdraw itself.
        vm.warp(sale.closedAt() + GRACE);
        assertTrue(sale.claimsLive(), "the grace path should have opened claims");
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
        vm.expectRevert(WitnessSale.ClaimsNotOpen.selector);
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
        // The pairing is held for the artist until RESERVE opens, so it stays behind too.
        assertEq(
            wit.balanceOf(address(sale)),
            owed + sale.poolPairing(),
            "what buyers are owed stays behind, and the pairing until the reserve unlocks"
        );

        // both buyers can still claim in full after the sweep
        vm.prank(alice);
        sale.claim();
        vm.prank(bob);
        sale.claim();
        // The artist takes the pairing WIT with the ETH; only then can the sale close out at zero.
        vm.prank(artist);
        sale.withdraw();
        assertEq(wit.balanceOf(alice), 2_500_000 ether);
        assertEq(wit.balanceOf(bob), 1_250_000 ether);
        assertEq(wit.balanceOf(address(sale)), 0);
    }

    function test_sweepUnsold_is_permissionless_but_needs_success() public {
        vm.prank(alice);
        sale.buy{value: 1 ether}();
        vm.prank(artist);
        vm.expectRevert(WitnessSale.NotSucceeded.selector);
        sale.sweepUnsold();

        _succeed();
        // no longer artist-only: anyone may push the surplus into the lock, since that is its only
        // possible destination. What still holds is that it cannot run before a success.
        vm.prank(alice);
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
        assertEq(wit.balanceOf(artist), before + 8_250_000 ether + sale.maxPoolPairing(),
            "a failed raise returns the pool budget too");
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
        WitnessSale s = new WitnessSale(address(bad), artist, WIT_PER_ETH, SOFT, HARD, CLOCK, FAIL_AFTER, 0, RESERVE_LOCK, GRACE, POOL_RATE);
        reserve = s.RESERVE();
        bad.mint(address(s), s.witRequired() + s.maxPoolPairing()); // transfer() is broken on purpose, so credit directly

        vm.prank(alice);
        s.buy{value: 1 ether}();
        vm.warp(s.clockEnds());
        // Not _withdrawThenOpen: withdraw() now transfers the pairing WIT, which this deliberately
        // broken token fails, and the test is about claim(), not withdraw().
        vm.warp(s.closedAt() + GRACE);
        assertTrue(s.claimsLive());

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

        // Take the GRACE path rather than openClaims(): if the artist never opens claims, backers must
        // still get their WIT. The artist can only bring this forward, never push it out.
        assertFalse(sale.claimsLive(), "claims do not open the instant the cap fills");
        vm.warp(sale.closedAt() + GRACE);
        assertTrue(sale.claimsLive(), "claims open on their own, with no artist action at all");

        vm.prank(alice);
        sale.claim();
        vm.prank(bob);
        sale.claim();
        // The artist takes the pairing WIT with the ETH; only then does the sale close out at zero.
        vm.prank(artist);
        sale.withdraw();
        // a fully subscribed sale distributes exactly witRequired() and leaves nothing behind
        assertEq(wit.balanceOf(alice) + wit.balanceOf(bob), sale.witRequired());
        assertEq(wit.balanceOf(address(sale)), 0);

        vm.prank(artist);
        vm.expectRevert(WitnessSale.NothingToClaim.selector);
        sale.sweepUnsold();
    }

    // ───────────── IMD 4096947 regressions ─────────────

    function _cappedBuyers(uint256 n) internal returns (address[] memory who) {
        who = new address[](n);
        for (uint256 i; i < n; ++i) {
            who[i] = address(uint160(0xB4CC000 + i));
            vm.deal(who[i], 1 ether);
            vm.prank(who[i]);
            sale.buy{value: WALLET_CAP}();
        }
    }

    /// openClaims() requires withdraw(): until the ETH leaves, no pool can hold it, so the contract
    /// refuses to let the artist assert that seeding is done. IMD f5f3b90a finding 9.
    function _withdrawThenOpen(WitnessSale s) internal {
        if (!s.withdrawn()) {
            vm.prank(artist);
            s.withdraw();
        }
        vm.prank(artist);
        s.openClaims();
    }

    function _closeAndClaimAll(address[] memory who) internal {
        vm.warp(sale.clockEnds());
        _withdrawThenOpen(sale);
        for (uint256 i; i < who.length; ++i) {
            vm.prank(who[i]);
            sale.claim();
        }
    }

    /// FINDING 1 (medium). sweepUnsold used the lifetime `raised` as "owed", but claim() had already paid
    /// part of that out, so every claimed WIT was reserved twice and stranded with no rescue path.
    function test_sweep_after_every_claim_returns_all_unsold_wit() public {
        address[] memory who = _cappedBuyers(6); // 1.5 ETH -> 3,750,000 sold, 4,500,000 unsold
        _closeAndClaimAll(who);

        uint256 unsold = 4_500_000 ether;
        uint256 unpaired = sale.unpairedPoolBudget(); // withdraw() already handed over the pairing
        assertEq(wit.balanceOf(address(sale)), unsold + unpaired,
            "unsold WIT, plus the pool budget this raise never called for");

        uint256 before = wit.balanceOf(reserve);
        sale.sweepUnsold(); // permissionless: it can only ever pay the lock
        assertEq(wit.balanceOf(reserve) - before, unsold + unpaired, "both land in the timelock");
        assertEq(wit.balanceOf(address(sale)), 0, "nothing may be stranded");
    }

    /// FINDING 1, the worse shape: once sold exceeds unsold the old code reverted and locked the lot.
    function test_sweep_after_every_claim_when_sold_exceeds_unsold() public {
        address[] memory who = _cappedBuyers(7); // 1.75 ETH -> 4,375,000 sold, 3,875,000 unsold
        _closeAndClaimAll(who);

        uint256 before = wit.balanceOf(reserve);
        sale.sweepUnsold(); // permissionless: it can only ever pay the lock
        assertEq(wit.balanceOf(reserve) - before, 3_875_000 ether + sale.unpairedPoolBudget(),
            "unsold WIT and the pool budget the raise did not call for");
        assertEq(wit.balanceOf(address(sale)), 0, "nothing may be stranded");
    }

    /// FINDING 1 control: the other order must still leave every claim fully covered.
    function test_sweep_before_any_claim_still_covers_every_claim() public {
        address[] memory who = _cappedBuyers(6);
        vm.warp(sale.clockEnds());

        vm.prank(artist);
        sale.sweepUnsold();
        assertEq(wit.balanceOf(address(sale)), 3_750_000 ether + sale.poolPairing(),
            "what buyers are owed stays behind, and the pairing until withdraw()");

        _withdrawThenOpen(sale);

        for (uint256 i; i < who.length; ++i) {
            vm.prank(who[i]);
            sale.claim();
            assertEq(wit.balanceOf(who[i]), 625_000 ether);
        }
        assertEq(wit.balanceOf(address(sale)), 0);
    }

    /// FINDING 6. recover() no longer burns itself on a zero balance, so WIT arriving late can still leave.
    function test_recover_still_works_for_wit_that_arrives_late() public {
        WitnessSale s = _deploy(0); // deployed unfunded on purpose
        vm.warp(s.FAIL_DEADLINE());
        assertTrue(s.failed());

        vm.prank(artist);
        vm.expectRevert(WitnessSale.NothingToClaim.selector);
        s.recover(); // nothing there yet: refuse rather than silently consume the one chance

        vm.prank(artist);
        wit.transfer(address(s), 1_000_000 ether);

        uint256 before = wit.balanceOf(artist);
        vm.prank(artist);
        s.recover();
        assertEq(wit.balanceOf(artist) - before, 1_000_000 ether, "late WIT is not locked forever");
    }

    /// FINDING 7. Views must report the real state, not a stale one.
    function test_views_are_accurate_after_close_and_after_claim() public {
        vm.prank(alice);
        sale.buy{value: 1 ether}();
        assertGt(sale.timeLeft(), 0);

        vm.prank(bob);
        sale.buy{value: 2.3 ether}(); // fills the hard cap exactly
        assertEq(sale.raised(), HARD);
        assertFalse(sale.isOpen());
        assertEq(sale.timeLeft(), 0, "the cap closed the sale, so no time is left on the clock");

        assertEq(sale.witOwed(alice), 2_500_000 ether);
        _withdrawThenOpen(sale);
        vm.prank(alice);
        sale.claim();
        assertEq(sale.witOwed(alice), 0, "nothing is owed once it has been claimed");
    }

    /// FINDING 4. Pinned as KNOWN behaviour, not fixed: the artist can cross the soft cap from their own
    /// wallets at gas-only cost, which voids outside backers' refunds. Documented in the contract header.
    function test_known_artist_can_self_fill_past_the_milestone() public {
        vm.prank(alice);
        sale.buy{value: WALLET_CAP}(); // the only outside backer

        for (uint256 i; i < 3; ++i) { // artist-funded wallets make up the rest of the 1 ETH milestone
            address shill = address(uint160(0x5417100 + i));
            vm.deal(shill, 1 ether);
            vm.prank(shill);
            sale.buy{value: WALLET_CAP}();
        }

        assertEq(sale.raised(), 1 ether);
        vm.warp(sale.FAIL_DEADLINE() + 1);
        assertFalse(sale.failed(), "crossing the milestone disables failure permanently");

        vm.prank(alice);
        vm.expectRevert(WitnessSale.NotFailed.selector);
        sale.refund();
    }

    /// FINDING 5. Pinned as KNOWN behaviour: the cap is per address, so one actor fills the whole raise.
    function test_known_one_actor_fills_the_cap_from_many_addresses() public {
        Sybil s = new Sybil(sale);
        vm.deal(address(s), 10 ether);
        s.fill{value: 3.3 ether}(14);
        assertEq(sale.raised(), HARD, "one caller took the entire raise through throwaway addresses");
        assertTrue(sale.succeeded());
    }
    // ───────────── round 2: the reserve lock and the claim gate ─────────────

    /// The header claimed the artist's only WIT was timelocked while sweepUnsold paid their wallet. It
    /// now pays the immutable RESERVE, and nobody can redirect it.
    function test_sweep_pays_the_timelock_not_the_artist() public {
        address[] memory who = _cappedBuyers(4); // 1 ETH raised -> 2,500,000 owed, 5,750,000 surplus
        vm.warp(sale.clockEnds());

        uint256 artistBefore = wit.balanceOf(artist);
        sale.sweepUnsold();

        assertEq(wit.balanceOf(reserve), 10_350_000 ether, "unsold WIT and unpaired pool budget both lock");
        assertEq(wit.balanceOf(artist), artistBefore, "the artist wallet receives nothing");
        who; // silence unused
    }

    /// sweepUnsold is permissionless on purpose: its only destination is the lock.
    function test_anyone_may_sweep_into_the_lock() public {
        _cappedBuyers(4);
        vm.warp(sale.clockEnds());
        vm.prank(carol);
        sale.sweepUnsold();
        // 5,750,000 unsold backer WIT + 4,600,000 of pool budget the 1 ETH raise never called for.
        // The 2,000,000 the artist does need is held back until withdraw().
        assertEq(wit.balanceOf(reserve), 10_350_000 ether, "unsold WIT and unpaired pool budget both lock");
    }

    /// The claim gate: a backer must not be able to claim before the artist can seed the pool, or they
    /// could first-fund a WIT/cETH pool at a ratio of their own choosing and set the opening price.
    function test_claims_are_shut_until_the_artist_opens_them() public {
        address[] memory who = _cappedBuyers(4);
        vm.warp(sale.clockEnds());
        assertTrue(sale.succeeded());
        assertFalse(sale.claimsLive(), "a closed sale does not mean claimable");

        vm.prank(who[0]);
        vm.expectRevert(WitnessSale.ClaimsNotOpen.selector);
        sale.claim();

        _withdrawThenOpen(sale);
        assertTrue(sale.claimsLive());
        vm.prank(who[0]);
        sale.claim();
        assertEq(wit.balanceOf(who[0]), 625_000 ether);
    }

    /// claimsOpened is presented as "the artist has seeded the pool". The contract cannot check that, but
    /// it can refuse the provably false case: before withdraw() the raised ETH is still here, so no pool
    /// can hold it. IMD f5f3b90a finding 9.
    function test_openClaims_refuses_before_the_eth_has_left() public {
        _cappedBuyers(4);
        vm.warp(sale.clockEnds());
        assertTrue(sale.succeeded());
        assertFalse(sale.withdrawn(), "the raise is still sitting in the sale");

        vm.prank(artist);
        vm.expectRevert(WitnessSale.NotWithdrawn.selector);
        sale.openClaims();

        vm.prank(artist);
        sale.withdraw();
        vm.prank(artist);
        sale.openClaims();
        assertTrue(sale.claimsOpened(), "allowed once the ETH is out and a pool could exist");
    }

    /// openClaims is artist-only, one-way, and needs a success. It can never DELAY claims.
    function test_openClaims_is_bounded() public {
        vm.prank(carol);
        vm.expectRevert(WitnessSale.NotArtist.selector);
        sale.openClaims();

        vm.prank(artist);
        vm.expectRevert(WitnessSale.NotSucceeded.selector);
        sale.openClaims();

        _cappedBuyers(4);
        vm.warp(sale.clockEnds());
        _withdrawThenOpen(sale);
        vm.prank(artist);
        vm.expectRevert(WitnessSale.AlreadyDone.selector);
        sale.openClaims();
    }

    /// An absent artist cannot strand anyone: the grace opens claims with no action from them.
    function test_claims_open_on_their_own_after_the_grace() public {
        address[] memory who = _cappedBuyers(4);
        vm.warp(sale.clockEnds());
        assertEq(sale.claimsOpenIn(), GRACE, "the wait is exactly the published grace");

        vm.warp(sale.closedAt() + GRACE - 1);
        assertFalse(sale.claimsLive());
        vm.warp(block.timestamp + 1);
        assertTrue(sale.claimsLive());
        assertEq(sale.claimsOpenIn(), 0);

        vm.prank(who[0]);
        sale.claim();
    }

    /// The seeding number is the launch's one hand-entered value and the only mistake no contract here
    /// can catch. It is now readable from the sale itself, so it can be checked instead of remembered.
    function test_the_seeding_number_is_published_on_chain() public {
        assertEq(sale.POOL_RATE_PER_ETH(), 2_000_000 ether);
        assertEq(sale.targetOpenPriceBps(), 12500, "the intended 1.25x open price is published on chain");
        assertEq(sale.poolPairing(), 0, "nothing raised, nothing to pair");

        // The milestone is reached but the sale is still OPEN, so there is nothing to seed yet and the
        // figure would only change with the next buy. IMD f5f3b90a finding 5.
        _cappedBuyers(4); // 1 ETH
        assertEq(sale.poolPairing(), 0, "an open sale has no seeding number: later buys still move it");

        vm.prank(alice);
        sale.buy{value: 0.25 ether}();
        vm.warp(vm.getBlockTimestamp() + CLOCK + 1); // clock close at 1.25 ETH
        assertTrue(sale.succeeded(), "the clock should have closed a successful sale");
        assertEq(sale.poolPairing(), 2_500_000 ether, "pair exactly this, not the amount sold");
        assertEq(sale.pairingEth(), 1.25 ether, "the ETH half of the pair");
        assertEq((sale.raised() * sale.WIT_PER_ETH()) / 1 ether, 3_125_000 ether, "sold is deliberately more");
    }

    /// A failed-and-refunded sale must not name a pairing: refund() never lowers `raised`, so the old view
    /// kept answering for a pool that must never be seeded. IMD f5f3b90a finding 5.
    function test_seeding_views_are_silent_on_a_failed_sale() public {
        _cappedBuyers(3); // 0.75 ETH, under the milestone
        vm.warp(vm.getBlockTimestamp() + FAIL_AFTER + 1);
        assertTrue(sale.failed(), "should have failed");
        assertEq(sale.poolPairing(), 0, "a failed sale has no pool to seed");
        assertEq(sale.pairingEth(), 0, "and no ETH half either");
        assertEq(sale.unpairedPoolBudget(), 0, "and no unpaired budget to move");
        assertEq(sale.claimsOpenIn(), type(uint256).max, "claims can never open on a failed sale");
    }

    /// An odd-valued buy leaves `raised` off the pool's 1e10 unit scale, where wrap() reverts
    /// AmountNotAligned. The seeding views must round down rather than hand over an unusable number.
    function test_seeding_numbers_are_aligned_to_the_pool_unit() public {
        _cappedBuyers(4); // 1 ETH
        // A 1-wei buy used to leave `raised` unaligned. buy() now refuses anything under one unit and rounds
        // the rest down (IMD 289986b finding 9), so an odd buy can no longer misalign it at all.
        vm.deal(alice, 1e10 + 1);
        vm.prank(alice);
        vm.expectRevert(WitnessSale.ZeroValue.selector);
        sale.buy{value: 1 wei}();
        vm.prank(alice);
        sale.buy{value: 1e10 + 1}();
        vm.warp(vm.getBlockTimestamp() + CLOCK + 1);
        assertEq(sale.raised(), 1 ether + 1e10, "the odd wei was handed back");
        assertEq(sale.poolPairing() % sale.POOL_UNIT(), 0, "pairing must be wrappable");
        assertEq(sale.pairingEth() % sale.POOL_UNIT(), 0, "the ETH half must be wrappable too");
        assertEq(sale.poolPairing(), 2_000_000 ether + 1e10 * 2_000_000, "exactly the pool rate against the aligned ETH half");
        assertEq(
            (sale.poolPairing() * 1 ether) / sale.pairingEth(),
            sale.POOL_RATE_PER_ETH(),
            "the two halves must price at exactly POOL_RATE_PER_ETH"
        );
    }

    /// The pool WIT a sub-cap close leaves the artist holding, which the deploy cannot know in advance.
    function test_unpaired_pool_budget_names_the_hand_step() public {
        _cappedBuyers(4); // 1 ETH of a 3.3 ETH cap
        vm.warp(vm.getBlockTimestamp() + CLOCK + 1);
        assertEq(sale.poolPairing(), 2_000_000 ether, "what actually gets paired");
        assertEq(
            sale.unpairedPoolBudget(),
            ((HARD - 1 ether) * 2_000_000 ether) / 1 ether,
            "the rest of the pool budget is an unlocked artist balance until it is sent to RESERVE"
        );
    }

    /// The sale builds its own lock, so no deploy can bind an EOA or a reserve over another token and
    /// leave the header's timelock claim false. IMD f5f3b90a finding 2.
    function test_the_sale_deploys_its_own_reserve_over_the_right_token() public {
        WitnessSale s = _deploy(WALLET_CAP);
        WitnessReserve r = WitnessReserve(s.RESERVE());
        assertTrue(s.RESERVE().code.length > 0, "the reserve must be a contract, not an EOA");
        assertEq(address(r.WIT()), address(wit), "locked over the sale's own token");
        assertEq(r.BENEFICIARY(), artist, "pays the artist and nobody else");
        assertEq(r.unlockAt(), vm.getBlockTimestamp() + RESERVE_LOCK, "locked for the pinned duration");
        assertEq(r.locked(), 0, "starts empty: the deploy script funds the reserve line");
    }

    /// An unbounded grace lets the artist decide who is ever paid, which is the opposite of the promise
    /// that they can only bring claims forward. IMD f5f3b90a finding 10.
    function test_constructor_refuses_an_unbounded_claim_grace() public {
        uint256 maxGrace = 14 days;
        vm.expectRevert(WitnessSale.BadConfig.selector);
        new WitnessSale(address(wit), artist, WIT_PER_ETH, SOFT, HARD, CLOCK, FAIL_AFTER, 0, RESERVE_LOCK, type(uint256).max, POOL_RATE);
        vm.expectRevert(WitnessSale.BadConfig.selector);
        new WitnessSale(address(wit), artist, WIT_PER_ETH, SOFT, HARD, CLOCK, FAIL_AFTER, 0, RESERVE_LOCK, maxGrace + 1, POOL_RATE);
        // exactly at the bound is fine
        WitnessSale ok = new WitnessSale(address(wit), artist, WIT_PER_ETH, SOFT, HARD, CLOCK, FAIL_AFTER, 0, RESERVE_LOCK, maxGrace, POOL_RATE);
        assertEq(ok.CLAIM_GRACE(), maxGrace);
    }

    /// With a rate that is not a whole multiple of 1e18 the per-claim floors can sum below what the sweep
    /// reserves, stranding dust no path can move. IMD f5f3b90a finding 13.
    function test_constructor_refuses_a_rate_that_would_strand_dust() public {
        vm.expectRevert(WitnessSale.BadConfig.selector);
        new WitnessSale(address(wit), artist, WIT_PER_ETH + 1, SOFT, HARD, CLOCK, FAIL_AFTER, 0, RESERVE_LOCK, GRACE, POOL_RATE);
    }

    /// A pool rate at or above the sale rate would open the curve at or below backer entry.
    function test_constructor_refuses_a_pool_rate_that_erases_the_premium() public {
        vm.expectRevert(WitnessSale.BadConfig.selector);
        new WitnessSale(address(wit), artist, WIT_PER_ETH, SOFT, HARD, CLOCK, FAIL_AFTER, 0, RESERVE_LOCK, GRACE, WIT_PER_ETH);
        vm.expectRevert(WitnessSale.BadConfig.selector);
        new WitnessSale(address(wit), artist, WIT_PER_ETH, SOFT, HARD, CLOCK, FAIL_AFTER, 0, RESERVE_LOCK, GRACE, 0);
    }

    /// witOwed must report nothing owed after a failed raise, where the artist has taken the WIT back.
    function test_witOwed_is_zero_after_a_failure() public {
        vm.prank(alice);
        sale.buy{value: 0.2 ether}();
        assertGt(sale.witOwed(alice), 0);

        vm.warp(sale.FAIL_DEADLINE());
        assertTrue(sale.failed());
        assertEq(sale.witOwed(alice), 0, "a failed raise owes nobody any WIT");
    }

    // ───────────── IMD 289986b ─────────────

    /// Finding 10: once WIT's pool generation is retired, no new money can enter, so no buy can cross the
    /// milestone into a pool that can no longer be seeded as published.
    function test_buy_refused_once_the_pool_is_retired() public {
        assertEq(sale.POOL(), address(wit), "the sale reads the pool from Witness.MINTER");
        vm.prank(alice);
        sale.buy{value: 0.1 ether}();
        wit.retire(address(0xBEEF));
        vm.prank(bob);
        vm.expectRevert(WitnessSale.PoolRetired.selector);
        sale.buy{value: 0.25 ether}();
        assertEq(sale.raised(), 0.1 ether);
    }

    /// Finding 9: a buy is rounded down to whole pool units and the rest handed back, so every claim wraps
    /// with no remainder and `raised` stays aligned.
    function test_odd_wei_buy_is_rounded_to_pool_units() public {
        uint256 odd = 0.1 ether + 12_345;
        uint256 before = alice.balance;
        vm.prank(alice);
        sale.buy{value: odd}();
        assertEq(sale.contributed(alice), 0.1 ether, "rounded down to a whole unit");
        assertEq(alice.balance, before - 0.1 ether, "the odd wei came back");
        assertEq(sale.raised() % sale.POOL_UNIT(), 0);
        assertEq(sale.witOwed(alice) % sale.POOL_UNIT(), 0, "the claim wraps with no remainder");
        vm.prank(bob);
        vm.expectRevert(WitnessSale.ZeroValue.selector);
        sale.buy{value: 1e10 - 1}(); // less than one unit
    }

    function testFuzz_every_buy_stays_aligned(uint256 v) public {
        v = bound(v, 1e10, 0.25 ether);
        vm.prank(alice);
        sale.buy{value: v}();
        assertEq(sale.contributed(alice), v - (v % 1e10));
        assertEq(sale.witOwed(alice) % 1e10, 0);
    }

    function test_constructor_rejects_caps_off_the_pool_unit() public {
        vm.expectRevert(WitnessSale.BadConfig.selector);
        new WitnessSale(address(wit), artist, WIT_PER_ETH, SOFT, HARD + 1, CLOCK, FAIL_AFTER, 0, RESERVE_LOCK, GRACE, POOL_RATE);
        vm.expectRevert(WitnessSale.BadConfig.selector);
        new WitnessSale(address(wit), artist, WIT_PER_ETH, SOFT, HARD, CLOCK, FAIL_AFTER, WALLET_CAP + 1, RESERVE_LOCK, GRACE, POOL_RATE);
    }
}

contract Sybil {
    WitnessSale immutable SALE;

    constructor(WitnessSale s) {
        SALE = s;
    }

    function fill(uint256 n) external payable {
        for (uint256 i; i < n; ++i) new Child{value: 0.25 ether}(SALE);
    }

    receive() external payable {}
}

contract Child {
    constructor(WitnessSale s) payable {
        s.buy{value: msg.value}();
    }

    receive() external payable {}

}
