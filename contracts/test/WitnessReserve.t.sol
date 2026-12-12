// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {WitnessReserve} from "../src/WitnessReserve.sol";

contract MockWit {
    mapping(address => uint256) public balanceOf;

    constructor(address to, uint256 amount) {
        balanceOf[to] = amount;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external virtual returns (bool) {
        require(balanceOf[msg.sender] >= amount, "bal");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @dev A token whose transfer reports failure instead of reverting, to prove the return value is checked.
contract FalseWit is MockWit {
    constructor() MockWit(address(0), 0) {}

    function transfer(address, uint256) external pure override returns (bool) {
        return false;
    }
}

contract WitnessReserveTest is Test {
    MockWit wit;
    WitnessReserve res;

    address artist = address(0xA27157);
    address stranger = address(0x5721A6E);

    uint256 constant LOCK = 180 days; // matches the 6-month LP lock
    uint256 constant AMOUNT = 3_000_000 ether; // the reserve at a full 3.3 ETH raise:
    // 17,850,000 - 3.3*(2,500,000 sale + 2,000,000 pool). The old 4,650,000 assumed the pool was
    // paired at the SALE rate, which is the overseed that would erase the 1.25x premium.

    function setUp() public {
        vm.warp(1_800_000_000);
        wit = new MockWit(artist, 20_000_000 ether);
        res = new WitnessReserve(address(wit), artist, LOCK);
        vm.prank(artist);
        wit.transfer(address(res), AMOUNT);
    }

    // ───────────────────────── config ─────────────────────────

    function test_constructor_rejects_bad_config() public {
        vm.expectRevert(WitnessReserve.BadConfig.selector);
        new WitnessReserve(address(0), artist, LOCK);
        vm.expectRevert(WitnessReserve.BadConfig.selector);
        new WitnessReserve(address(wit), address(0), LOCK);
        vm.expectRevert(WitnessReserve.BadConfig.selector);
        new WitnessReserve(address(wit), artist, 0);
    }

    function test_pins_its_configuration() public view {
        assertEq(address(res.WIT()), address(wit));
        assertEq(res.BENEFICIARY(), artist, "beneficiary is immutable, set once at deploy");
        assertEq(res.unlockAt(), block.timestamp + LOCK);
        assertEq(res.locked(), AMOUNT);
        assertEq(res.GRAVE(), 0x000000000000000000000000000000000000dEaD);
    }

    function test_views_track_the_countdown() public {
        assertFalse(res.unlocked());
        assertEq(res.timeRemaining(), LOCK);

        vm.warp(block.timestamp + LOCK - 1);
        assertFalse(res.unlocked());
        assertEq(res.timeRemaining(), 1);

        vm.warp(block.timestamp + 1);
        assertTrue(res.unlocked());
        assertEq(res.timeRemaining(), 0, "timeRemaining floors at zero rather than underflowing");
    }

    // ───────────────────────── the lock holds ─────────────────────────

    function test_no_release_before_the_deadline() public {
        // read first: vm.prank applies to the next external call, so res.unlockAt() evaluated inside the
        // expectRevert argument would consume it and the release would run as the test contract.
        uint256 deadline = res.unlockAt();

        vm.prank(artist);
        vm.expectRevert(abi.encodeWithSelector(WitnessReserve.StillLocked.selector, deadline));
        res.release(1 ether);

        // and still locked one second short of the deadline
        vm.warp(deadline - 1);
        vm.prank(artist);
        vm.expectRevert(abi.encodeWithSelector(WitnessReserve.StillLocked.selector, deadline));
        res.release(1 ether);

        assertEq(res.locked(), AMOUNT, "nothing left the contract");
    }

    function test_release_is_beneficiary_only() public {
        vm.warp(res.unlockAt());
        vm.prank(stranger);
        vm.expectRevert(WitnessReserve.NotBeneficiary.selector);
        res.release(1 ether);
        assertEq(res.locked(), AMOUNT);
    }

    function test_release_pays_the_beneficiary_after_the_deadline() public {
        vm.warp(res.unlockAt());
        uint256 before = wit.balanceOf(artist);

        vm.prank(artist);
        res.release(1_000_000 ether);

        assertEq(wit.balanceOf(artist), before + 1_000_000 ether);
        assertEq(res.locked(), AMOUNT - 1_000_000 ether, "the rest stays put");

        // the remainder can come out later, in pieces
        vm.prank(artist);
        res.release(AMOUNT - 1_000_000 ether);
        assertEq(res.locked(), 0);
        assertEq(wit.balanceOf(artist), before + AMOUNT);
    }

    function test_release_rejects_zero() public {
        vm.warp(res.unlockAt());
        vm.prank(artist);
        vm.expectRevert(WitnessReserve.ZeroValue.selector);
        res.release(0);
    }

    function test_a_false_returning_transfer_reverts_the_release() public {
        FalseWit bad = new FalseWit();
        WitnessReserve r = new WitnessReserve(address(bad), artist, LOCK);
        bad.mint(address(r), AMOUNT);

        vm.warp(r.unlockAt());
        vm.prank(artist);
        vm.expectRevert(WitnessReserve.TransferFailed.selector);
        r.release(1 ether);
    }

    // ───────────────────────── extend is one-way ─────────────────────────

    function test_extend_pushes_the_deadline_later_only() public {
        uint256 original = res.unlockAt();

        vm.prank(artist);
        res.extend(original + 90 days);
        assertEq(res.unlockAt(), original + 90 days);

        // earlier is refused
        vm.prank(artist);
        vm.expectRevert(WitnessReserve.NotLater.selector);
        res.extend(original);

        // so is the same timestamp
        vm.prank(artist);
        vm.expectRevert(WitnessReserve.NotLater.selector);
        res.extend(original + 90 days);

        // and so is anything before the original, which would otherwise shorten the lock
        vm.prank(artist);
        vm.expectRevert(WitnessReserve.NotLater.selector);
        res.extend(block.timestamp);
    }

    /// IMD round 2: after unlock, a date between the old deadline and now satisfied "later" while locking
    /// nothing, emitting Extended and still allowing release in the same block.
    function test_extend_refuses_a_date_already_in_the_past() public {
        uint256 original = res.unlockAt();
        vm.warp(original + 100 days);

        vm.prank(artist);
        vm.expectRevert(WitnessReserve.AlreadyUnlocked.selector); // round 6: an open lock refuses any date
        res.extend(original + 1 days); // later than unlockAt, but already behind us

        assertTrue(res.unlocked(), "still unlocked, and honestly so");
    }

    /// A mistyped millisecond timestamp would otherwise lock the balance for tens of thousands of years,
    /// with retire() as the only way out.
    function test_extend_refuses_an_absurd_horizon() public {
        vm.prank(artist);
        vm.expectRevert(WitnessReserve.TooFar.selector);
        res.extend(1_800_000_000_000); // the deploy timestamp in milliseconds

        uint256 ceiling = block.timestamp + res.MAX_EXTENSION(); // read first: it would eat the prank
        vm.prank(artist);
        res.extend(ceiling); // the ceiling itself is fine
    }

    function test_extend_is_beneficiary_only() public {
        uint256 later = res.unlockAt() + 1 days;
        vm.prank(stranger);
        vm.expectRevert(WitnessReserve.NotBeneficiary.selector);
        res.extend(later);
    }

    /// IMD round 6 finding 1. This used to assert the opposite: that an open lock could be closed again.
    /// WitnessSale sweeps the pool pairing into an open lock on the ground that it is then the artist's to
    /// release, and re-closing it after such a sweep left withdraw() paying 0 WIT. An open lock stays open.
    function test_extend_refuses_once_the_lock_has_opened() public {
        vm.warp(res.unlockAt());
        assertTrue(res.unlocked());

        uint256 later = block.timestamp + 365 days;
        vm.prank(artist);
        vm.expectRevert(WitnessReserve.AlreadyUnlocked.selector);
        res.extend(later);

        assertTrue(res.unlocked(), "an open lock stays open");
        vm.prank(artist);
        res.release(1 ether); // and still pays the beneficiary
    }

    function test_extend_still_works_one_second_before_the_lock_opens() public {
        vm.warp(res.unlockAt() - 1);
        uint256 later = block.timestamp + 365 days;
        vm.prank(artist);
        res.extend(later);
        assertEq(res.unlockAt(), later);
    }

    // ───────────────────────── retire ─────────────────────────

    function test_retire_works_while_still_locked() public {
        assertFalse(res.unlocked());

        vm.prank(artist);
        res.retire(650_000 ether);

        assertEq(wit.balanceOf(res.GRAVE()), 650_000 ether, "retired WIT is parked at the dead address");
        assertEq(res.locked(), AMOUNT - 650_000 ether);
        assertEq(wit.balanceOf(artist), 20_000_000 ether - AMOUNT, "the beneficiary received nothing");
    }

    function test_retire_is_beneficiary_only_and_rejects_zero() public {
        vm.prank(stranger);
        vm.expectRevert(WitnessReserve.NotBeneficiary.selector);
        res.retire(1 ether);

        vm.prank(artist);
        vm.expectRevert(WitnessReserve.ZeroValue.selector);
        res.retire(0);
    }

    function test_retire_cannot_be_used_to_reach_the_beneficiary() public {
        // The only destination retire can ever write to is GRAVE, so it is not an early-release path.
        vm.prank(artist);
        res.retire(AMOUNT);
        assertEq(res.locked(), 0);
        assertEq(wit.balanceOf(artist), 20_000_000 ether - AMOUNT, "beneficiary balance is untouched");
        assertEq(wit.balanceOf(res.GRAVE()), AMOUNT);
    }

    // ───────────────────────── top-ups ─────────────────────────

    function test_anyone_may_top_it_up_and_the_top_up_is_locked_too() public {
        vm.prank(artist);
        wit.transfer(address(res), 1_000_000 ether);
        assertEq(res.locked(), AMOUNT + 1_000_000 ether);

        uint256 deadline = res.unlockAt();
        vm.prank(artist);
        vm.expectRevert(abi.encodeWithSelector(WitnessReserve.StillLocked.selector, deadline));
        res.release(1 ether);
    }
}
