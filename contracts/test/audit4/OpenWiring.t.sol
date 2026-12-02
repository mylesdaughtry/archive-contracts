// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {ArchiveSale} from "src/ArchiveSale.sol";
import {ArchiveFactory} from "src/ArchiveFactory.sol";
import {ArchiveEdition} from "src/ArchiveEdition.sol";

/// setOpen(true) is meant to refuse a series that isn't ready, but it only checks that each seed has *a* piece:
/// a piece the artist made with another sale (here: none) or other settings still opens the sale. That piece's mint
/// never asks this sale, so anyone can mint it without a ticket, and the ticket that later draws its number is dead.
contract OpenWiringTest is Test {
    uint32 constant SIZE = 4;
    ArchiveFactory factory;
    ArchiveSale sale;

    function _cfg(uint32 seed, address s, uint256 shares) internal pure returns (ArchiveEdition.Config memory) {
        return ArchiveEdition.Config({
            maxSupply: 1, sharesPerUnit: shares, redeemWindow: 0, minter: address(0), lpPoolId: bytes32(uint256(7)),
            bpsPerFile: 25, maxFiles: 100, seed: seed, sale: s, minHold: 1 days
        });
    }

    function setUp() public {
        factory = new ArchiveFactory(address(0xBEEF), address(0xCAFE));
        sale = new ArchiveSale(address(factory), address(this), SIZE);
        uint32[] memory seeds = new uint32[](3);
        for (uint32 i; i < 3; ++i) seeds[i] = i + 1;
        factory.createSeries(_cfg(0, address(sale), 9_250_000), seeds, "Archive", "d"); // N° 001-003, wired to the sale
        // N° 004 made by hand with no sale and a 1-share minimum (a typo'd config, or a test piece)
        factory.create(_cfg(4, address(0), 1), "Archive", "d", "", bytes32(uint256(4)));
    }

    function test_open_accepts_a_piece_not_wired_to_this_sale() public {
        ArchiveEdition stray = ArchiveEdition(factory.archiveOf(address(this), 4));
        assertEq(stray.SALE(), address(0), "N 004 never asks the sale");
        assertEq(stray.COLLATERAL_PER_UNIT(), 1, "and has another minimum");
        sale.setPrice(0.001 ether);
        // expected: NotReady (N 004 isn't this sale's piece); actual: the sale opens
        vm.expectRevert(ArchiveSale.NotReady.selector);
        sale.setOpen(true);
    }
}
