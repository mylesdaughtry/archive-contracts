// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {WitnessSale} from "../src/WitnessSale.sol";
import {WitnessReserve} from "../src/WitnessReserve.sol";
import {MockWit} from "./WitnessSale.t.sol";

/// THE CONSERVATION AND PAIRING INVARIANTS, fuzzed.
///
/// IMD round 5 finding 8: the previous fuzz could not reach the hard cap (eight buyers at most 0.25 ETH
/// each raise 2 ETH against a 3.3 ETH cap), always called withdraw() at clockEnds()+1 before any sweep,
/// and checked coverage with a helper that COPIED the contract's own lapse condition, so it asserted
/// whatever the contract did. The round 5 medium passed all of it.
///
/// This version fuzzes what that one held fixed:
///   - sixteen buyers, with a bitmask that forces capped buys, so the cap, cappedAt and the partial-fill
///     refund are all reached;
///   - a stranger's sweep landing BEFORE the artist's withdraw() at each of five checkpoints, across the
///     claim grace and the lock's unlock, with the withdraw itself placed at any one of them or never;
///   - the artist extending the lock, which moves its live unlockAt past the immutable RESERVE_UNLOCK_AT.
/// And it asserts END STATES taken from the spec, not from the contract: buyers get exactly what they
/// paid for, nothing is stranded, and the artist receives the full pairing whenever they withdraw before
/// the lock actually opens.
///
/// It lives in its own file because WitnessSale.t.sol had grown large enough that adding to it tripped a
/// solc "Tag too large for reserved space" internal error under via_ir.
contract WitnessSaleInvariantTest is Test {
    uint256 constant WIT_PER_ETH = 2_500_000 ether;
    uint256 constant POOL_RATE = 2_000_000 ether;
    uint256 constant SOFT = 1 ether;
    uint256 constant HARD = 3.3 ether;
    uint256 constant CLOCK = 24 hours;
    uint256 constant FAIL_AFTER = 24 hours;
    uint256 constant WALLET_CAP = 0.25 ether;
    uint256 constant GRACE = 72 hours;
    uint256 constant RESERVE_LOCK = 180 days;
    uint256 constant RESERVE_LINE = 2_790_000 ether;

    address artist = address(0xA27);
    address stranger = address(0x5757);
    MockWit wit;

    function setUp() public {
        wit = new MockWit(artist, 80_000_000 ether);
    }

    /// Deploy and fund exactly as the deploy script does: one transfer of buyers + pool budget + line.
    function _deploy() internal returns (WitnessSale s, uint256 need) {
        s = new WitnessSale(
            address(wit), artist, WIT_PER_ETH, SOFT, HARD, CLOCK, FAIL_AFTER, WALLET_CAP,
            RESERVE_LOCK, GRACE, POOL_RATE
        );
        need = s.witRequired() + s.maxPoolPairing() + RESERVE_LINE; // read BEFORE the prank
        vm.prank(artist);
        wit.transfer(address(s), need);
    }

    function testFuzz_every_ordering_pays_the_artist_the_pairing_or_leaves_it_in_an_open_lock(
        uint96[16] memory amounts,
        uint16 fillBits,
        uint8 sweepBits,
        uint8 withdrawSlot,
        bool extendLock
    ) public {
        (WitnessSale s, uint256 need) = _deploy();
        WitnessReserve r = WitnessReserve(s.RESERVE());

        address[16] memory who;
        uint256 live;
        for (uint256 i; i < 16; i++) {
            // Read BEFORE the prank: a contract read between vm.prank and the call consumes the prank.
            if (s.raised() >= HARD) break;
            uint256 amt = ((fillBits >> i) & 1) == 1 ? WALLET_CAP : bound(uint256(amounts[i]), 1, WALLET_CAP);
            address b = address(uint160(0xF00D + i));
            who[i] = b;
            vm.deal(b, amt);
            vm.prank(b);
            s.buy{value: amt}();
            live++;
            _buyersCovered(s, who, live);
        }
        if (s.raised() < SOFT) return; // never reached the milestone: refunds, not claims
        if (!s.succeeded()) vm.warp(s.clockEnds());
        assertTrue(s.succeeded());

        uint256 sold = (s.raised() * WIT_PER_ETH) / 1 ether;
        uint256 pairing = s.poolPairing();
        uint256 closed = s.closedAt();

        if (extendLock) {
            uint256 later = r.unlockAt() + 60 days; // read BEFORE the prank
            vm.prank(artist);
            r.extend(later);
        }
        uint256 liveUnlock = r.unlockAt();

        // Five checkpoints: the close, claims opening on their own, the ORIGINAL unlock, the LIVE unlock
        // (the same instant unless the lock was extended), and a month past it. At each one a stranger's
        // sweep lands FIRST, then the artist may withdraw: the ordering the round 5 medium needed.
        uint256[5] memory at = [closed, closed + GRACE, s.RESERVE_UNLOCK_AT(), liveUnlock, liveUnlock + 30 days];
        uint256 slot = withdrawSlot % 6; // 0-4: withdraw at that checkpoint; 5: only after all of them
        uint256 wTime = type(uint256).max;
        uint256 artistBefore = wit.balanceOf(artist);

        for (uint256 k; k < 5; k++) {
            if (block.timestamp < at[k]) vm.warp(at[k]);
            if (((sweepBits >> k) & 1) == 1) {
                vm.prank(stranger);
                try s.sweepUnsold() {} catch {}
            }
            _buyersCovered(s, who, live);
            if (slot == k) {
                wTime = block.timestamp;
                vm.prank(artist);
                s.withdraw();
            }
            if (k == 1) {
                for (uint256 i; i < live; i++) {
                    vm.prank(who[i]);
                    s.claim();
                }
            }
        }
        if (slot == 5) {
            wTime = block.timestamp;
            vm.prank(artist);
            s.withdraw();
        }
        vm.prank(stranger);
        try s.sweepUnsold() {} catch {}

        // Spec-derived end state. None of these numbers is read back from the condition under test.
        assertEq(wit.balanceOf(address(s)), 0, "nothing may be stranded in the sale");
        uint256 toBuyers;
        for (uint256 i; i < live; i++) toBuyers += wit.balanceOf(who[i]);
        assertEq(toBuyers, sold, "every buyer received exactly what they paid for");

        uint256 artistGot = wit.balanceOf(artist) - artistBefore;
        if (wTime < liveUnlock) {
            assertEq(artistGot, pairing, "withdraw() before the lock opens pays the full pairing, whoever swept first");
            assertEq(r.locked(), need - sold - pairing, "and the lock holds exactly everything else");
        } else {
            assertEq(artistGot + r.locked(), need - sold, "every unsold WIT is with the artist or in the lock");
            assertTrue(r.unlocked(), "and that lock is open, so a pairing inside it is the artist's to release");
        }
    }

    /// An artist who never withdraws must not strand the pairing, and it must end up somewhere the artist
    /// can reach. The earlier version of this test only checked the sale emptied, not where the pairing
    /// went or what a late withdraw() paid (IMD round 5 finding 8).
    function test_a_silent_artist_cannot_strand_the_pairing() public {
        (WitnessSale s,) = _deploy();
        WitnessReserve r = WitnessReserve(s.RESERVE());
        for (uint256 i; i < 4; i++) {
            address b = address(uint160(0xD00D + i));
            vm.deal(b, 0.25 ether);
            vm.prank(b);
            s.buy{value: 0.25 ether}();
        }
        vm.warp(s.clockEnds());
        uint256 pairing = s.poolPairing();

        // The artist never calls withdraw(). Backers claim by the grace path instead.
        vm.warp(s.closedAt() + GRACE);
        for (uint256 i; i < 4; i++) {
            vm.prank(address(uint160(0xD00D + i)));
            s.claim();
        }
        vm.prank(stranger);
        s.sweepUnsold();
        assertEq(wit.balanceOf(address(s)), pairing, "held for the artist while the lock is still closed");

        // Once the lock opens the reservation lapses and a sweep moves the pairing into it.
        uint256 lockedBefore = r.locked();
        vm.warp(r.unlockAt());
        vm.prank(stranger);
        s.sweepUnsold();
        assertEq(wit.balanceOf(address(s)), 0, "the sale is empty");
        assertEq(r.locked() - lockedBefore, pairing, "the pairing went into the lock, and only the pairing");
        assertTrue(r.unlocked(), "a lock that is already open");

        // A withdraw() this late still pays the ETH, and the pairing is releasable from the open lock.
        uint256 wBefore = wit.balanceOf(artist);
        vm.prank(artist);
        s.withdraw();
        assertEq(artist.balance, 1 ether, "the ETH is not stranded either");
        assertEq(wit.balanceOf(artist), wBefore, "no WIT left in the sale to pay");
        vm.prank(artist);
        r.release(pairing);
        assertEq(wit.balanceOf(artist) - wBefore, pairing, "and the artist reaches the pairing by release()");
    }

    /// The reservation must hold while the artist's window is open, or a sweep could take the pairing out
    /// from under them and leave the pool unseedable.
    function test_the_pairing_is_held_for_the_artist_within_the_window() public {
        (WitnessSale s,) = _deploy();
        for (uint256 i; i < 4; i++) {
            address b = address(uint160(0xE00E + i));
            vm.deal(b, 0.25 ether);
            vm.prank(b);
            s.buy{value: 0.25 ether}();
        }
        vm.warp(s.clockEnds());

        uint256 pairing = s.poolPairing();
        vm.prank(stranger);
        s.sweepUnsold(); // a stranger sweeps immediately, inside the artist's window
        assertGe(wit.balanceOf(address(s)), pairing, "the pairing must survive an early sweep");

        uint256 before = wit.balanceOf(artist);
        vm.prank(artist);
        s.withdraw();
        assertEq(wit.balanceOf(artist) - before, pairing, "and still reach the artist in full");
    }

    /// If the artist EXTENDS the lock, the reservation must follow the lock's live date. Against the
    /// immutable RESERVE_UNLOCK_AT it lapsed while the lock was still closed, so a sweep put the pairing
    /// back behind a timelock and a withdraw() in that gap paid 0 WIT. Only the artist can extend, but
    /// the equivalence sweepUnsold rests on (an open lock pays the artist) should hold unconditionally.
    function test_an_extended_lock_keeps_the_pairing_held_until_it_actually_opens() public {
        (WitnessSale s,) = _deploy();
        WitnessReserve r = WitnessReserve(s.RESERVE());
        for (uint256 i; i < 4; i++) {
            address b = address(uint160(0xC00C + i));
            vm.deal(b, 0.25 ether);
            vm.prank(b);
            s.buy{value: 0.25 ether}();
        }
        vm.warp(s.clockEnds());
        uint256 pairing = s.poolPairing();

        uint256 later = r.unlockAt() + 60 days; // read BEFORE the prank
        vm.prank(artist);
        r.extend(later);

        vm.warp(s.RESERVE_UNLOCK_AT()); // the original date: past the immutable, before the live unlock
        assertFalse(r.unlocked(), "the lock is still closed here");
        vm.prank(stranger);
        s.sweepUnsold();

        uint256 before = wit.balanceOf(artist);
        vm.prank(artist);
        s.withdraw();
        assertEq(wit.balanceOf(artist) - before, pairing, "the pairing was held, not swept into a closed lock");
    }

    /// Buyer protection only, and deliberately NOT a copy of the contract's pairing condition: whatever the
    /// pairing logic does, the sale must always hold at least what every unclaimed buyer is owed.
    function _buyersCovered(WitnessSale s, address[16] memory who, uint256 n) internal view {
        uint256 owed;
        for (uint256 i; i < n; i++) owed += s.witOwed(who[i]);
        assertGe(wit.balanceOf(address(s)), owed, "sale cannot cover what it owes buyers");
    }
}
