// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {WitnessSale} from "../src/WitnessSale.sol";
import {WitnessReserve} from "../src/WitnessReserve.sol";
import {DeployWitnessSale} from "../script/DeployWitnessSale.s.sol";

contract MockWit {
    /// The WIT token's MINTER is the pool; this mock stands in for both, never retired unless told.
    address public successor;
    function MINTER() external view returns (address) { return address(this); }
    function retire(address s) external { successor = s; }
    mapping(address => uint256) public balanceOf;
    function mint(address to, uint256 a) external { balanceOf[to] += a; }
    function transfer(address to, uint256 a) external returns (bool) {
        require(balanceOf[msg.sender] >= a, "bal");
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }
}

/// Code etched at the pinned ARTIST so the script's `msg.sender == ARTIST` preflight passes. A prank
/// cannot be combined with vm.startBroadcast, so the call has to genuinely originate there.
contract ArtistCaller {
    function go(DeployWitnessSale d) external { d.run(); }
    receive() external payable {}
}

/// THE DEPLOY SCRIPT ITSELF.
///
/// Nothing in the suite ran run() before this, so the funding logic was unprotected: deleting the lines
/// that fund the reserve could not fail a single test, which is exactly how IMD round 3's medium survived
/// and how round 4's medium was introduced. These tests run the real script on a local chain id, which is
/// also the path that had no preflight at all.
contract DeployWitnessSaleTest is Test {
    address constant WIT = 0xFBA0c16c438153bAf330fB080903e8b34F7f84F9;
    address constant ARTIST = 0xa20beb377b1c0326c62D0AF7F5a1a79F1DF54AbC;
    uint256 constant SEED = 17_850_000 ether;
    uint256 constant REQUIRED = 8_250_000 ether;
    uint256 constant RESERVE_LINE = 3_000_000 ether;
    uint256 constant POOL_BUDGET = 6_600_000 ether;
    uint256 constant TO_SALE = REQUIRED + POOL_BUDGET + RESERVE_LINE; // 17,850,000, the whole seed

    MockWit wit;

    function setUp() public {
        vm.etch(WIT, address(new MockWit()).code);
        wit = MockWit(WIT);
        vm.etch(ARTIST, address(new ArtistCaller()).code);
    }

    /// The script broadcasts AS ARTIST, so the wallet its preflight reads is the wallet its transfer
    /// debits. This harness used to mint to two addresses because a bare startBroadcast() spent from the
    /// test's default sender, which made any check of the wallet's post-run balance meaningless.
    function _run(uint256 held) internal returns (WitnessSale sale, WitnessReserve reserve) {
        wit.mint(ARTIST, held);
        DeployWitnessSale d = new DeployWitnessSale();
        uint256 n0 = vm.getNonce(ARTIST);
        ArtistCaller(payable(ARTIST)).go(d);
        sale = WitnessSale(payable(vm.computeCreateAddress(ARTIST, n0)));
        reserve = WitnessReserve(sale.RESERVE());
    }

    /// Off mainnet there used to be no preflight, so a balance between the two funding thresholds produced
    /// a funded, buyable sale with an empty lock and a run that reported success. IMD round 4.
    function test_refuses_a_balance_that_cannot_cover_the_reserve_line() public {
        wit.mint(ARTIST, 9_000_000 ether);
        DeployWitnessSale d = new DeployWitnessSale();
        vm.expectRevert(); // the preflight, on every chain, not just chain 1
        ArtistCaller(payable(ARTIST)).go(d);
    }

    /// IMD round 5 finding 2. A wallet holding more than sale + pool + line used to deploy cleanly and
    /// keep the excess unlocked. Since the 1% earmark was withdrawn, the ceiling is the seed itself.
    function test_refuses_a_wallet_that_would_keep_any_wit_unlocked() public {
        wit.mint(ARTIST, 21_000_000 ether);
        DeployWitnessSale d = new DeployWitnessSale();
        vm.expectRevert(bytes("artist holds more WIT than sale + pool + reserve; the excess would stay unlocked"));
        ArtistCaller(payable(ARTIST)).go(d);
    }

    /// No earmark: the whole seed goes into the sale, so even one wei short is refused.
    function test_refuses_a_wallet_one_wei_short_of_the_seed() public {
        wit.mint(ARTIST, SEED - 1);
        DeployWitnessSale d = new DeployWitnessSale();
        vm.expectRevert(bytes("artist holds less WIT than sale + pool + reserve need: run authorizeSeed first"));
        ArtistCaller(payable(ARTIST)).go(d);
    }

    /// The exact seed deploys and leaves the wallet empty.
    function test_the_exact_seed_deploys_and_leaves_nothing_unlocked() public {
        (WitnessSale sale,) = _run(SEED);
        assertTrue(sale.funded());
        assertEq(wit.balanceOf(ARTIST), 0, "nothing left unlocked in the wallet");
    }

    /// The sale holds the reserve line; the lock starts EMPTY and is filled by the sweep.
    function test_funds_the_sale_with_the_reserve_line_included() public {
        (WitnessSale sale, WitnessReserve reserve) = _run(SEED);
        assertEq(wit.balanceOf(address(sale)), TO_SALE, "sale holds what it owes, the pool budget and the line");
        // The WALLET's real balance, not SEED - TO_SALE: that was a constant and could not fail.
        assertEq(wit.balanceOf(ARTIST), 0, "the deploy leaves no WIT in the wallet");
        assertTrue(sale.funded(), "and is buyable");
        assertEq(reserve.locked(), 0, "the lock is filled by sweepUnsold, not at deploy");
        assertEq(address(reserve.WIT()), WIT);
        assertEq(reserve.BENEFICIARY(), ARTIST);
    }

    /// THE ROUND 4 MEDIUM. Funding the lock at deploy stranded the reserve line for 180 days whenever the
    /// raise failed, because recover() only returns what the SALE holds. Everything must come back.
    function test_a_failed_raise_returns_every_token_to_the_artist() public {
        (WitnessSale sale, WitnessReserve reserve) = _run(SEED);
        uint256 before = wit.balanceOf(ARTIST); // zero, after funding

        address b = address(0xB0B);
        vm.deal(b, 0.25 ether);
        vm.prank(b);
        sale.buy{value: 0.25 ether}();

        vm.warp(sale.FAIL_DEADLINE() + 1);
        assertTrue(sale.failed());

        vm.prank(b);
        sale.refund();
        vm.prank(ARTIST);
        sale.recover();

        assertEq(reserve.locked(), 0, "nothing may be stranded in a lock bound to a dead sale");
        assertEq(wit.balanceOf(address(sale)), 0, "the sale is empty");
        assertEq(
            wit.balanceOf(ARTIST) - before,
            TO_SALE,
            "the whole launch budget is back, so the raise can simply be re-run"
        );
    }

    /// A full raise now locks the reserve line. Before this change the sweep had no surplus at a full
    /// raise, so the lock stayed empty for ever. IMD f5f3b90a finding 1.
    function test_a_full_raise_locks_exactly_the_reserve_line() public {
        (WitnessSale sale, WitnessReserve reserve) = _run(SEED);
        for (uint256 i; i < 14; i++) {
            address b = address(uint160(0xB0B0 + i));
            vm.deal(b, 0.25 ether);
            vm.prank(b);
            sale.buy{value: 0.25 ether}();
        }
        assertEq(sale.raised(), 3.3 ether);

        uint256 artistBefore = wit.balanceOf(ARTIST);
        vm.prank(ARTIST);
        sale.withdraw();
        vm.prank(ARTIST);
        sale.openClaims();
        for (uint256 i; i < 14; i++) {
            vm.prank(address(uint160(0xB0B0 + i)));
            sale.claim();
        }
        sale.sweepUnsold(); // permissionless

        assertEq(reserve.locked(), RESERVE_LINE, "the line is locked at a FULL raise too");
        assertEq(wit.balanceOf(ARTIST) - artistBefore, POOL_BUDGET, "withdraw hands over exactly the pairing");
        assertEq(wit.balanceOf(address(sale)), 0, "nothing stranded");
    }

    /// A weak raise locks the line, everything unsold, and the pool budget the raise did not call for.
    /// The header publishes 13,350,000 for this case.
    function test_a_one_eth_close_locks_the_published_figure() public {
        (WitnessSale sale, WitnessReserve reserve) = _run(SEED);
        for (uint256 i; i < 4; i++) {
            address b = address(uint160(0xC0C0 + i));
            vm.deal(b, 0.25 ether);
            vm.prank(b);
            sale.buy{value: 0.25 ether}();
        }
        vm.warp(sale.clockEnds() + 1);
        assertTrue(sale.succeeded());

        vm.prank(ARTIST);
        sale.withdraw();
        vm.prank(ARTIST);
        sale.openClaims();
        for (uint256 i; i < 4; i++) {
            vm.prank(address(uint160(0xC0C0 + i)));
            sale.claim();
        }
        sale.sweepUnsold();

        // 3,000,000 line + 5,750,000 unsold + 4,600,000 of pool budget the raise never called for
        assertEq(reserve.locked(), 13_350_000 ether, "the figure the auditors said should be locked");
        assertEq(wit.balanceOf(address(sale)), 0, "nothing stranded");
    }
}
