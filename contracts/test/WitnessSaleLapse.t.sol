// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {WitnessSale} from "src/WitnessSale.sol";

contract MockWitP {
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

/// IMD round 5 medium, kept as the auditor wrote it. The pairing reservation used to end at
/// closedAt() + CLAIM_GRACE, the second claims open on their own, so a stranger's sweep landing before a
/// late withdraw() sent the pool's WIT side to the 180-day lock and withdraw() paid 0 WIT.
contract LapsedPairingTest is Test {
    address artist = address(0xA27);
    address stranger = address(0x5757);
    MockWitP wit;
    WitnessSale s;

    function setUp() public {
        wit = new MockWitP();
        s = new WitnessSale(address(wit), artist, 2_500_000 ether, 1 ether, 3.3 ether, 24 hours, 24 hours,
            0.25 ether, 180 days, 72 hours, 2_000_000 ether);
        wit.mint(address(s), 17_850_000 ether);
    }

    function _buy(uint256 n) internal {
        for (uint256 i; i < n; i++) {
            address b = address(uint160(0xB0B0 + i));
            vm.deal(b, 0.25 ether);
            vm.prank(b);
            s.buy{value: 0.25 ether}();
        }
    }

    function _sweepThenWithdraw() internal returns (uint256 got) {
        vm.warp(s.closedAt() + s.CLAIM_GRACE());
        assertTrue(s.claimsLive());
        vm.prank(stranger);
        s.sweepUnsold();
        uint256 before = wit.balanceOf(artist);
        vm.prank(artist);
        s.withdraw();
        got = wit.balanceOf(artist) - before;
    }

    function test_one_eth_close_artist_still_gets_the_pairing_after_a_strangers_sweep() public {
        _buy(4);
        vm.warp(s.clockEnds());
        uint256 pairing = s.poolPairing();
        assertEq(pairing, 2_000_000 ether);
        assertEq(_sweepThenWithdraw(), pairing, "the pool's WIT side went to the 180-day lock instead");
        assertEq(artist.balance, 1 ether);
    }

    function test_full_raise_artist_still_gets_the_pairing_after_a_strangers_sweep() public {
        _buy(14);
        assertEq(s.raised(), 3.3 ether);
        uint256 pairing = s.poolPairing();
        assertEq(pairing, 6_600_000 ether);
        assertEq(_sweepThenWithdraw(), pairing, "the pool's WIT side went to the 180-day lock instead");
        assertEq(artist.balance, 3.3 ether);
    }
}
