// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {ArchiveBoard} from "../src/ArchiveBoard.sol";

contract SaleSize {
    uint32 public immutable SIZE;

    constructor(uint32 size) {
        SIZE = size;
    }
}

/// The board only records posts: in range, of a known kind, not oversized, never holding value.
contract ArchiveBoardTest is Test {
    event Posted(uint32 indexed number, uint8 indexed kind, address indexed by, bytes data);

    ArchiveBoard board;
    address alice = makeAddr("alice");

    function setUp() public {
        board = new ArchiveBoard(address(new SaleSize(512)));
    }

    function test_post_emits_who_what_and_which() public {
        bytes memory data = hex"7b2276223a317d"; // {"v":1}
        uint8 ask = board.ASK();
        vm.expectEmit(true, true, true, true, address(board));
        emit Posted(320, ask, alice, data);
        vm.prank(alice);
        board.post(320, ask, data);
    }

    function test_every_kind_posts() public {
        for (uint8 k = 1; k <= 5; ++k) board.post(1, k, "x");
    }

    function test_numbers_outside_the_series_are_refused() public {
        vm.expectRevert(ArchiveBoard.NotInSeries.selector);
        board.post(0, 2, "x");
        vm.expectRevert(ArchiveBoard.NotInSeries.selector);
        board.post(513, 2, "x");
        board.post(512, 2, "x");
    }

    function test_unknown_kinds_are_refused() public {
        vm.expectRevert(ArchiveBoard.UnknownKind.selector);
        board.post(1, 0, "x");
        vm.expectRevert(ArchiveBoard.UnknownKind.selector);
        board.post(1, 6, "x");
    }

    function test_oversized_posts_are_refused() public {
        board.post(1, 4, new bytes(4096));
        vm.expectRevert(ArchiveBoard.TooLong.selector);
        board.post(1, 4, new bytes(4097));
    }

    function test_it_takes_no_value_and_keeps_no_state() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(board).call{value: 1}(abi.encodeCall(ArchiveBoard.post, (1, 2, "x")));
        assertFalse(ok, "post is not payable");
        vm.prank(alice);
        (ok,) = address(board).call{value: 1}("");
        assertFalse(ok, "no receive or fallback");
        // No storage: a post changes nothing but the log.
        vm.record();
        board.post(1, 2, "x");
        (, bytes32[] memory writes) = vm.accesses(address(board));
        assertEq(writes.length, 0, "no storage writes");
        assertEq(address(board).balance, 0);
    }

    function testFuzz_post(uint32 number, uint8 kind, uint16 len) public {
        bool ok_ = number >= 1 && number <= 512 && kind >= 1 && kind <= 5 && len <= 4096;
        if (!ok_) vm.expectRevert();
        board.post(number, kind, new bytes(len));
    }
}
