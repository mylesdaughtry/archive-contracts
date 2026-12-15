// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {ArchivePayouts} from "../src/ArchivePayouts.sol";

contract Refuser {
    receive() external payable { revert("no"); }
}

/// Claims again while being paid.
contract Reenter {
    ArchivePayouts p;
    uint256 amount;
    bytes32[] proof;
    uint256 public tries;
    function arm(ArchivePayouts p_, uint256 a, bytes32[] calldata pr) external { p = p_; amount = a; proof = pr; }
    receive() external payable {
        ++tries;
        ArchivePayouts.Claim[] memory c = new ArchivePayouts.Claim[](1);
        c[0] = ArchivePayouts.Claim(0, amount, proof);
        try p.claim(address(this), c) { revert("paid twice"); } catch {}
    }
}

contract ArchivePayoutsTest is Test {
    bytes32 constant LIST = keccak256("list");
    ArchivePayouts p;
    address artist = makeAddr("artist");
    address a = makeAddr("a");
    address b = makeAddr("b");
    address z = makeAddr("stranger");

    function setUp() public {
        p = new ArchivePayouts(artist);
        vm.deal(artist, 100 ether);
        vm.deal(z, 10 ether);
    }

    function _pair(address w1, uint256 x1, address w2, uint256 x2) internal view returns (bytes32 root, bytes32[] memory p1, bytes32[] memory p2) {
        bytes32 l1 = p.leafOf(w1, x1);
        bytes32 l2 = p.leafOf(w2, x2);
        root = l1 < l2 ? keccak256(abi.encodePacked(l1, l2)) : keccak256(abi.encodePacked(l2, l1));
        p1 = new bytes32[](1); p1[0] = l2;
        p2 = new bytes32[](1); p2[0] = l1;
    }

    function _one(uint256 round, uint256 amount, bytes32[] memory proof) internal pure returns (ArchivePayouts.Claim[] memory c) {
        c = new ArchivePayouts.Claim[](1);
        c[0] = ArchivePayouts.Claim(round, amount, proof);
    }

    function _open(uint256 xa, uint256 xb) internal returns (bytes32[] memory pa, bytes32[] memory pb) {
        bytes32 root;
        (root, pa, pb) = _pair(a, xa, b, xb);
        uint256 n = p.roundCount();
        vm.prank(artist);
        p.openRound{value: xa + xb}(n, root, uint128(xa + xb), LIST);
    }

    function test_claimPaysTheListedWalletOnce_whoeverSendsIt() public {
        (bytes32[] memory pa, bytes32[] memory pb) = _open(1 ether, 2 ether);
        vm.prank(z);
        p.claim(a, _one(0, 1 ether, pa));
        assertEq(a.balance, 1 ether);
        assertEq(z.balance, 10 ether);
        vm.expectRevert(ArchivePayouts.AlreadyClaimed.selector);
        p.claim(a, _one(0, 1 ether, pa));
        vm.prank(b);
        p.claim(b, _one(0, 2 ether, pb));
        assertEq(b.balance, 2 ether);
        assertEq(address(p).balance, 0);
    }

    function test_wrongAmountWalletOrRoundIsRefused() public {
        (bytes32[] memory pa,) = _open(1 ether, 2 ether);
        vm.expectRevert(ArchivePayouts.NotListed.selector);
        p.claim(a, _one(0, 1.1 ether, pa));
        vm.expectRevert(ArchivePayouts.NotListed.selector);
        p.claim(z, _one(0, 1 ether, pa));
        vm.expectRevert(ArchivePayouts.BadRound.selector);
        p.claim(a, _one(1, 1 ether, pa));
        vm.expectRevert(ArchivePayouts.NothingToClaim.selector);
        p.claim(a, new ArchivePayouts.Claim[](0));
    }

    function test_severalRoundsInOneClaim_andNoRoundTwice() public {
        (bytes32[] memory pa,) = _open(1 ether, 2 ether);
        (bytes32[] memory pa2,) = _open(3 ether, 4 ether);
        ArchivePayouts.Claim[] memory c = new ArchivePayouts.Claim[](2);
        c[0] = ArchivePayouts.Claim(0, 1 ether, pa);
        c[1] = ArchivePayouts.Claim(0, 1 ether, pa);
        vm.expectRevert(ArchivePayouts.AlreadyClaimed.selector);
        p.claim(a, c);
        c[1] = ArchivePayouts.Claim(1, 3 ether, pa2);
        p.claim(a, c);
        assertEq(a.balance, 4 ether);
    }

    function test_onlyTheArtistOpens_andOnlyFullyFunded() public {
        vm.prank(z);
        vm.expectRevert(ArchivePayouts.NotArtist.selector);
        p.openRound{value: 1 ether}(0, bytes32(uint256(1)), 1 ether, LIST);
        vm.startPrank(artist);
        vm.expectRevert(ArchivePayouts.Underfunded.selector);
        p.openRound{value: 1 ether - 1}(0, bytes32(uint256(1)), 1 ether, LIST);
        vm.expectRevert(ArchivePayouts.BadRound.selector);
        p.openRound{value: 1 ether}(0, bytes32(0), 1 ether, LIST);
        vm.expectRevert(ArchivePayouts.BadRound.selector);
        p.openRound(0, bytes32(uint256(1)), 0, LIST);
        vm.expectRevert(ArchivePayouts.BadRound.selector);
        p.openRound{value: 1 ether}(0, bytes32(uint256(1)), 1 ether, bytes32(0));
        vm.stopPrank();
        vm.expectRevert(ArchivePayouts.NotArtist.selector);
        new ArchivePayouts(address(0));
    }

    function test_aListAddingUpToTooMuchCannotTouchAnotherRound() public {
        _open(5 ether, 5 ether);
        (bytes32 root, bytes32[] memory pa, bytes32[] memory pb) = _pair(a, 1 ether, b, 1 ether);
        vm.prank(artist);
        p.openRound{value: 1 ether}(1, root, 1 ether, LIST); // the list says 2, the round holds 1
        p.claim(a, _one(1, 1 ether, pa));
        vm.expectRevert(ArchivePayouts.OverTotal.selector);
        p.claim(b, _one(1, 1 ether, pb));
        assertEq(address(p).balance, 10 ether);
    }

    function test_unclaimedOnlyFundsALaterRound() public {
        (bytes32[] memory pa, bytes32[] memory pb) = _open(1 ether, 2 ether);
        p.claim(a, _one(0, 1 ether, pa));
        vm.expectRevert(ArchivePayouts.StillOpen.selector);
        p.close(0);
        vm.warp(block.timestamp + p.WINDOW() - 1);
        vm.expectRevert(ArchivePayouts.StillOpen.selector);
        p.close(0);
        vm.warp(block.timestamp + 1);
        vm.expectRevert(ArchivePayouts.NotOpen.selector);
        p.claim(b, _one(0, 2 ether, pb));
        p.close(0);
        assertEq(p.spare(), 2 ether);
        vm.expectRevert(ArchivePayouts.NotOpen.selector);
        p.close(0);
        vm.expectRevert(ArchivePayouts.BadRound.selector);
        p.close(1);
        (bytes32 root,, bytes32[] memory pb2) = _pair(a, 1 ether, b, 2 ether);
        vm.prank(artist);
        p.openRound{value: 1.5 ether}(1, root, 3 ether, LIST);
        assertEq(p.spare(), 0.5 ether);
        p.claim(b, _one(1, 2 ether, pb2));
        assertEq(b.balance, 2 ether);
    }

    function test_reentryPaysOnce_andARefusingWalletLosesNothing() public {
        Reenter r = new Reenter();
        Refuser f = new Refuser();
        (bytes32 root, bytes32[] memory pr, bytes32[] memory pf) = _pair(address(r), 1 ether, address(f), 1 ether);
        vm.prank(artist);
        p.openRound{value: 2 ether}(0, root, 2 ether, LIST);
        r.arm(p, 1 ether, pr);
        p.claim(address(r), _one(0, 1 ether, pr));
        assertEq(r.tries(), 1);
        assertEq(address(r).balance, 1 ether);
        vm.expectRevert(ArchivePayouts.PayFailed.selector);
        p.claim(address(f), _one(0, 1 ether, pf));
        assertFalse(p.claimed(0, address(f)));
    }

    function test_plainEthIsRefused() public {
        vm.prank(z);
        (bool ok,) = address(p).call{value: 1 ether}("");
        assertFalse(ok);
    }

    /// The same open sent twice (a timeout, then a retry) opens one round, and the second one's ETH comes back.
    function test_openingTwiceByMistakeOpensOnce() public {
        (bytes32 root,,) = _pair(a, 1 ether, b, 2 ether);
        vm.startPrank(artist);
        p.openRound{value: 3 ether}(0, root, 3 ether, LIST);
        vm.expectRevert(ArchivePayouts.WrongRound.selector);
        p.openRound{value: 3 ether}(0, root, 3 ether, LIST);
        vm.expectRevert(ArchivePayouts.WrongRound.selector);
        p.openRound{value: 3 ether}(2, root, 3 ether, LIST);
        vm.stopPrank();
        assertEq(p.roundCount(), 1);
        assertEq(address(p).balance, 3 ether);
        assertEq(artist.balance, 97 ether);
    }

    function test_events() public {
        (bytes32 root, bytes32[] memory pa,) = _pair(a, 1 ether, b, 2 ether);
        uint256 closes = block.timestamp + p.WINDOW();
        vm.expectEmit(address(p));
        emit ArchivePayouts.RoundOpened(0, root, 3 ether, closes, LIST, 3.5 ether);
        vm.prank(artist);
        p.openRound{value: 3.5 ether}(0, root, 3 ether, LIST);
        vm.expectEmit(address(p));
        emit ArchivePayouts.Claimed(0, a, 1 ether);
        p.claim(a, _one(0, 1 ether, pa));
        vm.warp(closes);
        vm.expectEmit(address(p));
        emit ArchivePayouts.RoundClosed(0, 2 ether);
        p.close(0);
        assertEq(p.spare(), 2.5 ether);
    }

    /// A five-wallet list built by mint/payouts.js (the code the site and the list tool use), with that code's own proofs.
    function test_listBuiltByTheSiteCodeClaimsInFull() public {
        uint256 total;
        for (uint160 i = 1; i <= 5; ++i) total += uint256(i) * 1e15 + i;
        vm.prank(artist);
        p.openRound{value: total}(0, VECTOR_ROOT, uint128(total), LIST);
        bytes32[][5] memory proofs = _vectorProofs();
        for (uint160 i = 1; i <= 5; ++i) {
            address w = address(uint160(0x1111000000000000000000000000000000000000) + i);
            p.claim(w, _one(0, uint256(i) * 1e15 + i, proofs[i - 1]));
            assertEq(w.balance, uint256(i) * 1e15 + i);
        }
        assertEq(address(p).balance, 0);
    }

    /// A one-wallet list: the root is the leaf and the proof is empty.
    function test_oneWalletList() public {
        bytes32 leaf = p.leafOf(a, 1 ether);
        vm.prank(artist);
        p.openRound{value: 1 ether}(0, leaf, 1 ether, LIST);
        vm.expectRevert(ArchivePayouts.NotListed.selector);
        p.claim(z, _one(0, 1 ether, new bytes32[](0)));
        p.claim(a, _one(0, 1 ether, new bytes32[](0)));
        assertEq(a.balance, 1 ether);
    }

    bytes32 constant VECTOR_ROOT = 0xb356efa69e90e17b045d51abe2e691c23967941951f6aabc4aa80a8a8d26014d;

    function _vectorProofs() internal pure returns (bytes32[][5] memory q) {
        q[0] = new bytes32[](3);
        q[0][0] = 0x3a650ad3dd73423398a4d3e41fa857cb60bbaefe8dec7942a804165d90e5a68b;
        q[0][1] = 0x6444b346279b6216cf16ba7ef89415e9f5dd2d75f23456454b10665a402d0c9c;
        q[0][2] = 0xc462b625e72c1aa081ccad38340cbda362680e18b44c0f211f49892feb38c0d3;
        q[1] = new bytes32[](3);
        q[1][0] = 0x41cb1b2487fcf331f224314753a1192b208ec98e70031be54a8f5f7cc04bc233;
        q[1][1] = 0x6444b346279b6216cf16ba7ef89415e9f5dd2d75f23456454b10665a402d0c9c;
        q[1][2] = 0xc462b625e72c1aa081ccad38340cbda362680e18b44c0f211f49892feb38c0d3;
        q[2] = new bytes32[](3);
        q[2][0] = 0xdcc9bf6f2a65624d5597694c16131caac3e0e22d758698a663da4cf1d360c0b6;
        q[2][1] = 0x7bc8caed6a145c58b8e72d15c6fd454aa2d0527ef9a1c9df762d93a80e81b44b;
        q[2][2] = 0xc462b625e72c1aa081ccad38340cbda362680e18b44c0f211f49892feb38c0d3;
        q[3] = new bytes32[](3);
        q[3][0] = 0xdd0920d8e35a9d62ae632c4936234b0f1c2bde990e9ed1727c596449dda33e80;
        q[3][1] = 0x7bc8caed6a145c58b8e72d15c6fd454aa2d0527ef9a1c9df762d93a80e81b44b;
        q[3][2] = 0xc462b625e72c1aa081ccad38340cbda362680e18b44c0f211f49892feb38c0d3;
        q[4] = new bytes32[](1);
        q[4][0] = 0x4a891a0850b720b08d51f26fc8aaf037242a2fe6628eb2b13038398a0d68b5aa;
    }
    /// The balance always covers every open round in full, plus `spare`, whatever order things happen in.
    function testFuzz_alwaysSolvent(uint96[6] calldata x, uint8 order) public {
        uint256 n;
        for (uint256 i; i < 3; ++i) {
            uint256 xa = uint256(x[i * 2]) % 10 ether + 1;
            uint256 xb = uint256(x[i * 2 + 1]) % 10 ether + 1;
            (bytes32[] memory pa, bytes32[] memory pb) = _open(xa, xb);
            if (order & (1 << (i * 2)) != 0) p.claim(a, _one(n, xa, pa));
            if (order & (2 << (i * 2)) != 0) p.claim(b, _one(n, xb, pb));
            ++n;
            if (order & 128 != 0) { vm.warp(block.timestamp + p.WINDOW()); p.close(n - 1); }
            uint256 owed = p.spare();
            for (uint256 k; k < n; ++k) {
                ArchivePayouts.Round memory r = p.rounds(k);
                if (!r.closed) owed += r.total - r.paid;
            }
            assertEq(address(p).balance, owed);
        }
    }
}
