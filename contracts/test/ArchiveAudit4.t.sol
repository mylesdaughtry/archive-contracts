// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test, console2} from "forge-std/Test.sol";
import {ArchiveSale} from "../src/ArchiveSale.sol";
import {ArchiveFactory} from "../src/ArchiveFactory.sol";
import {ArchiveEdition} from "../src/ArchiveEdition.sol";
import {ArchiveToken} from "../src/ArchiveToken.sol";
import {MockV2Router} from "./ArchiveTokenTax.t.sol";

/// The fourth review's findings, fixed (its two proofs are in test/audit4/): the sale opens only when every piece asks
/// this sale and shares N° 001's settings; a failed swap-back doesn't use up the block's batch; and while too few tokens
/// can earn queued ETH, it can't be shared out later in the same block.
contract ArchiveSaleOpenSettingsTest is Test {
    uint32 constant SIZE = 4;
    ArchiveFactory factory;
    ArchiveSale sale;

    function _cfg(uint32 seed, address s, uint256 shares, uint64 hold) internal pure returns (ArchiveEdition.Config memory) {
        return ArchiveEdition.Config({
            maxSupply: 1, sharesPerUnit: shares, redeemWindow: 0, minter: address(0), lpPoolId: bytes32(uint256(7)),
            bpsPerFile: 100, maxFiles: 100, seed: seed, sale: s, minHold: hold
        });
    }

    function setUp() public {
        factory = new ArchiveFactory(address(0xBEEF), address(0xCAFE));
        sale = new ArchiveSale(address(factory), address(this), SIZE);
        uint32[] memory seeds = new uint32[](3);
        for (uint32 i; i < 3; ++i) seeds[i] = i + 1;
        factory.createSeries(_cfg(0, address(sale), 9_250_000, 1 days), seeds, "Archive", "d");
        sale.setPrice(0.001 ether);
    }

    function _four(uint256 shares, uint64 hold, address s) internal {
        factory.create(_cfg(4, s, shares, hold), "Archive", "d", "", bytes32(uint256(4)));
    }

    function test_a_piece_with_another_minimum_keeps_the_sale_closed() public {
        _four(1, 1 days, address(sale));
        vm.expectRevert(ArchiveSale.NotReady.selector);
        sale.setOpen(true);
    }

    function test_a_piece_with_another_hold_keeps_the_sale_closed() public {
        _four(9_250_000, 0, address(sale));
        vm.expectRevert(ArchiveSale.NotReady.selector);
        sale.setOpen(true);
    }

    function test_a_piece_of_another_sale_keeps_the_sale_closed() public {
        ArchiveSale other = new ArchiveSale(address(factory), address(this), SIZE);
        _four(9_250_000, 1 days, address(other));
        vm.expectRevert(ArchiveSale.NotReady.selector);
        sale.setOpen(true);
    }

    function test_a_matching_series_opens() public {
        _four(9_250_000, 1 days, address(sale));
        sale.setOpen(true);
        assertTrue(sale.open() && sale.complete());
    }
}

/// The first opening checks all 512 pieces once: it must fit well under EIP-7825's 2^24 gas a transaction.
contract ArchiveSaleOpenGasTest is Test {
    ArchiveFactory factory;
    ArchiveSale sale;

    function setUp() public {
        factory = new ArchiveFactory(address(0xBEEF), address(0xCAFE));
        sale = new ArchiveSale(address(factory), address(this), 512);
        ArchiveEdition.Config memory c = ArchiveEdition.Config({
            maxSupply: 1, sharesPerUnit: 9_250_000, redeemWindow: 0, minter: address(0), lpPoolId: bytes32(uint256(7)),
            bpsPerFile: 100, maxFiles: 100, seed: 0, sale: address(sale), minHold: 1 days
        });
        uint32[] memory seeds = new uint32[](64);
        for (uint32 b; b < 8; ++b) {
            for (uint32 i; i < 64; ++i) seeds[i] = b * 64 + i + 1;
            factory.createSeries(c, seeds, "Archive", "d");
        }
        sale.setPrice(0.001 ether);
    }

    function test_the_first_opening_fits_a_transaction() public {
        uint256 g = gasleft();
        sale.setOpen(true); // every piece cold, as on mainnet
        uint256 used = g - gasleft();
        console2.log("setOpen(true), 512 pieces, gas:", used);
        assertLt(used, 8_388_608, "the first opening stays under half of 2^24 (~6.95M measured)");
        sale.setOpen(false);
        g = gasleft();
        sale.setOpen(true);
        assertLt(g - gasleft(), 50_000, "reopening skips the check");
    }
}

contract ArchiveTokenAudit4Test is Test {
    uint256 constant MIN = 9_250_000;
    uint256 constant PER_MIN = 10_000 ether;

    MockV2Router router;
    ArchiveToken token;
    address pair;
    address artist = makeAddr("artist");
    address team = makeAddr("team");
    address alice = makeAddr("alice");
    address carol = makeAddr("carol");

    function setUp() public {
        router = new MockV2Router();
        vm.deal(address(router), 1_000 ether);
        token = new ArchiveToken("Archive", "ARCHV", address(this), artist, team, address(router), PER_MIN, MIN * 1000, 2_500);
        pair = token.PAIR();
        token.reward(alice, MIN, MIN);
        token.reward(artist, MIN * 2, MIN);
    }

    function _nextBlock() internal {
        vm.roll(vm.getBlockNumber() + 1);
    }

    function test_a_failed_swap_back_leaves_the_block_batch_to_the_next_sell() public {
        vm.prank(artist);
        token.transfer(pair, 20_000 ether);
        vm.prank(artist);
        token.launch();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(pair);
        token.transfer(carol, 5_000 ether); // a buy: tax kept to sell for ETH
        _nextBlock();
        // A sell made while the pool is locked (inside the pair's own flash swap): the router's swap reverts.
        bytes4 swap = MockV2Router.swapExactTokensForETHSupportingFeeOnTransferTokens.selector;
        vm.mockCallRevert(address(router), abi.encodeWithSelector(swap), bytes("UniswapV2: LOCKED"));
        vm.prank(alice);
        token.transfer(pair, 100 ether);
        assertEq(address(token).balance, 0, "the locked swap sold nothing");
        vm.clearMockedCalls();
        // The next ordinary sell in the same block still runs the block's batch.
        vm.prank(carol);
        token.transfer(pair, 100 ether);
        uint256 eth = address(token).balance;
        assertGt(eth, 0, "the block's batch wasn't used up by the failed attempt");
        // ...and only one batch runs in that block.
        vm.prank(alice);
        token.transfer(pair, 100 ether);
        assertEq(address(token).balance, eth, "one batch a block");
    }

    function test_queued_eth_waits_a_full_block_after_supply_recovers() public {
        ArchiveToken t = new ArchiveToken("A", "A", address(this), artist, team, address(router), PER_MIN, MIN * 1000, 2_500);
        t.reward(alice, MIN, MIN); // alice 10,000; artist 2,500
        address tPair = t.PAIR();
        vm.prank(artist);
        t.transfer(tPair, 2_500 ether);
        vm.prank(artist);
        t.launch();
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.prank(alice);
        t.transfer(tPair, 10_000 ether); // nothing earns now
        t.distribute{value: 1 ether}();
        _nextBlock();
        vm.prank(tPair);
        t.transfer(carol, 100 ether); // a buy in a thin block: the wait restarts here
        vm.prank(carol);
        t.transfer(carol, 0);
        assertEq(t.claimable(carol), 0, "nothing in the block the balance arrived");
        _nextBlock();
        // Held through the end of that block: from the next block it earns the queue.
        assertApproxEqAbs(t.claimable(carol), 1 ether, 1e6, "shared out once held across a block");
        vm.prank(carol);
        assertApproxEqAbs(t.claim(), 1 ether, 1e6);
    }
}
