// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {WitnessSale} from "../src/WitnessSale.sol";
import {MockWit} from "./WitnessSale.t.sol";

/// THE CONSERVATION INVARIANT, fuzzed.
///
/// The suite proved this with fixed scenarios and round amounts only, so a regression in the accounting
/// would not have failed anything (IMD round 4 finding 13). This runs the sale as the deploy script now
/// funds it — what buyers are owed, PLUS the whole pool budget, PLUS the reserve line — with random
/// unaligned buys and claims and sweeps interleaved. At every step the sale must still cover every buyer
/// who has not claimed and the pairing the artist has not taken; at the end it must hold exactly 0.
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
    MockWit wit;

    function setUp() public {
        wit = new MockWit(artist, 80_000_000 ether);
    }

    function testFuzz_the_sale_always_covers_everything_it_owes(uint96[8] memory amounts, uint8 order)
        public
    {
        WitnessSale s = new WitnessSale(
            address(wit), artist, WIT_PER_ETH, SOFT, HARD, CLOCK, FAIL_AFTER, WALLET_CAP,
            RESERVE_LOCK, GRACE, POOL_RATE
        );
        uint256 need = s.witRequired() + s.maxPoolPairing() + RESERVE_LINE;
        vm.prank(artist);
        wit.transfer(address(s), need);

        address[8] memory who;
        uint256 live;
        for (uint256 i; i < 8; i++) {
            uint256 amt = bound(uint256(amounts[i]), 1, WALLET_CAP);
            // Read BEFORE the prank: a contract read between vm.prank and the call consumes the prank,
            // so buy() would come from this contract and its refund would revert TransferFailed.
            if (s.raised() >= HARD) break;
            address b = address(uint160(0xF00D + i));
            who[i] = b;
            vm.deal(b, amt);
            vm.prank(b);
            s.buy{value: amt}();
            live++;
            _covers(s, who, live);
        }
        if (s.raised() < SOFT) return; // never reached the milestone: refunds, not claims

        vm.warp(s.clockEnds() + 1);
        assertTrue(s.succeeded());
        vm.prank(artist);
        s.withdraw(); // hands the artist the pairing WIT with the ETH
        vm.prank(artist);
        s.openClaims();

        for (uint256 i; i < live; i++) {
            if (((order >> (i & 7)) & 1) == 1) {
                try s.sweepUnsold() {} catch {}
                _covers(s, who, live);
            }
            vm.prank(who[i]);
            s.claim();
            _covers(s, who, live);
        }

        try s.sweepUnsold() {} catch {}
        assertEq(wit.balanceOf(address(s)), 0, "nothing may be stranded once everyone has claimed");
    }

    /// An artist who never withdraws must not strand the pairing. withdraw() is artist-only, once-only
    /// and has no deadline, so reserving the pairing for it indefinitely left WIT that neither the artist
    /// nor the lock could ever reach. The reservation lapses after CLAIM_GRACE from the close.
    function test_a_silent_artist_cannot_strand_the_pairing() public {
        WitnessSale s = new WitnessSale(
            address(wit), artist, WIT_PER_ETH, SOFT, HARD, CLOCK, FAIL_AFTER, WALLET_CAP,
            RESERVE_LOCK, GRACE, POOL_RATE
        );
        uint256 need = s.witRequired() + s.maxPoolPairing() + RESERVE_LINE; // read BEFORE the prank
        vm.prank(artist);
        wit.transfer(address(s), need);

        for (uint256 i; i < 4; i++) {
            address b = address(uint160(0xD00D + i));
            vm.deal(b, 0.25 ether);
            vm.prank(b);
            s.buy{value: 0.25 ether}();
        }
        vm.warp(s.clockEnds() + 1);
        assertTrue(s.succeeded());

        // The artist never calls withdraw(). Backers claim by the grace path instead.
        vm.warp(s.closedAt() + GRACE);
        for (uint256 i; i < 4; i++) { vm.prank(address(uint160(0xD00D + i))); s.claim(); }
        s.sweepUnsold();
        // Within the window the pairing is still held FOR the artist, so a sweep cannot take it.
        assertEq(wit.balanceOf(address(s)), s.poolPairing(), "held while the reserve is still locked");
        // Past the reserve's own unlock the reservation lapses, so it cannot strand for ever.
        vm.warp(s.RESERVE_UNLOCK_AT());
        s.sweepUnsold();

        assertEq(wit.balanceOf(address(s)), 0, "the pairing must not be stranded by an absent artist");
        assertFalse(s.withdrawn(), "and withdraw() genuinely never ran");
    }

    /// The reservation must still hold while the artist's window is open, or a sweep could take the
    /// pairing out from under them and leave the pool unseedable.
    function test_the_pairing_is_held_for_the_artist_within_the_window() public {
        WitnessSale s = new WitnessSale(
            address(wit), artist, WIT_PER_ETH, SOFT, HARD, CLOCK, FAIL_AFTER, WALLET_CAP,
            RESERVE_LOCK, GRACE, POOL_RATE
        );
        uint256 need = s.witRequired() + s.maxPoolPairing() + RESERVE_LINE;
        vm.prank(artist);
        wit.transfer(address(s), need);

        for (uint256 i; i < 4; i++) {
            address b = address(uint160(0xE00E + i));
            vm.deal(b, 0.25 ether);
            vm.prank(b);
            s.buy{value: 0.25 ether}();
        }
        vm.warp(s.clockEnds() + 1);

        uint256 pairing = s.poolPairing();
        s.sweepUnsold(); // a stranger sweeps immediately, inside the artist's window
        assertGe(wit.balanceOf(address(s)), pairing, "the pairing must survive an early sweep");

        uint256 before = wit.balanceOf(artist);
        vm.prank(artist);
        s.withdraw();
        assertEq(wit.balanceOf(artist) - before, pairing, "and still reach the artist in full");
    }

    /// The sale's WIT must cover every unclaimed buyer, plus the pairing if it has not been withdrawn.
    function _covers(WitnessSale s, address[8] memory who, uint256 n) internal view {
        uint256 owed;
        for (uint256 i; i < n; i++) owed += s.witOwed(who[i]);
        // Mirror the contract exactly: the pairing is reserved only while the artist's window is open.
        // After CLAIM_GRACE from the close the reservation lapses, or an absent artist would strand it.
        if (!s.withdrawn() && block.timestamp < s.RESERVE_UNLOCK_AT()) owed += s.poolPairing();
        assertGe(wit.balanceOf(address(s)), owed, "sale cannot cover what it owes");
    }
}
