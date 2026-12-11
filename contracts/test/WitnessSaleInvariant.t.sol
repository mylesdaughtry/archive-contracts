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

    /// The sale's WIT must cover every unclaimed buyer, plus the pairing if it has not been withdrawn.
    function _covers(WitnessSale s, address[8] memory who, uint256 n) internal view {
        uint256 owed;
        for (uint256 i; i < n; i++) owed += s.witOwed(who[i]);
        if (!s.withdrawn()) owed += s.poolPairing();
        assertGe(wit.balanceOf(address(s)), owed, "sale cannot cover what it owes");
    }
}
