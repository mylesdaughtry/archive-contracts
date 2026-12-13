// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {WitnessSale} from "src/WitnessSale.sol";
import {WitnessReserve} from "src/WitnessReserve.sol";

contract MockWitRelock {
    /// The WIT token's MINTER is the pool; this mock stands in for both, never retired unless told.
    address public successor;
    function MINTER() external view returns (address) { return address(this); }
    function retire(address s) external { successor = s; }
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        require(balanceOf[msg.sender] >= a, "bal");
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }
}

/// IMD round 6 finding 1, the auditor's proof kept as a regression test. sweepUnsold() stops holding
/// poolPairing() back once RESERVE's live unlockAt() has passed, on the ground that a sweep into an OPEN
/// lock is the same as paying the artist. That held only at the instant of the sweep while extend() could
/// re-close an open lock:
///
///   unlock -> sweep -> extend -> withdraw   paid 0 WIT, and release() reverted StillLocked
///   unlock -> extend -> sweep -> withdraw   paid the pairing in full
///
/// Fixed by refusing extend() once the lock has opened. The test asks only for the outcome the headers
/// promise: in either order the artist ends up holding the pairing.
contract WitnessSaleRelockTest is Test {
    address artist = address(0xA27);
    address stranger = address(0x5757);
    MockWitRelock wit;
    WitnessSale s;
    WitnessReserve r;
    uint256 pairing;
    uint256 artistBefore;

    function setUp() public {
        wit = new MockWitRelock();
        s = new WitnessSale(
            address(wit), artist, 2_500_000 ether, 1 ether, 3.3 ether, 24 hours, 24 hours,
            0.25 ether, 180 days, 72 hours, 2_000_000 ether
        );
        wit.mint(address(s), 17_850_000 ether); // exactly what DeployWitnessSale sends
        r = WitnessReserve(s.RESERVE());
        for (uint256 i; i < 4; i++) {
            address b = address(uint160(0xB0B0 + i));
            vm.deal(b, 0.25 ether);
            vm.prank(b);
            s.buy{value: 0.25 ether}();
        }
        vm.warp(s.clockEnds()); // a 1 ETH close
        pairing = s.poolPairing();
        assertEq(pairing, 2_000_000 ether);
        artistBefore = wit.balanceOf(artist);
        vm.warp(r.unlockAt()); // the lock opens; the artist has not withdrawn yet
    }

    function _withdrawAndRelease() internal {
        vm.prank(artist);
        s.withdraw();
        uint256 got = wit.balanceOf(artist) - artistBefore;
        if (got < pairing) {
            vm.prank(artist);
            try r.release(pairing - got) {} catch {}
        }
    }

    function test_sweep_then_extend_still_leaves_the_artist_the_pairing() public {
        uint256 later = vm.getBlockTimestamp() + 365 days;
        vm.prank(stranger);
        s.sweepUnsold(); // permissionless, lands first
        vm.prank(artist);
        vm.expectRevert(WitnessReserve.AlreadyUnlocked.selector);
        r.extend(later); // an open lock cannot be closed over the pairing
        _withdrawAndRelease();
        assertEq(wit.balanceOf(artist) - artistBefore, pairing, "the pairing reaches the artist");
        assertTrue(r.unlocked());
    }

    function test_control_extend_then_sweep_pays_the_pairing() public {
        uint256 later = vm.getBlockTimestamp() + 365 days;
        vm.prank(artist);
        try r.extend(later) {} catch {}
        vm.prank(stranger);
        try s.sweepUnsold() {} catch {}
        _withdrawAndRelease();
        assertEq(wit.balanceOf(artist) - artistBefore, pairing);
    }
}
