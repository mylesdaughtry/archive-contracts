// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

// The seventh review (IMD, December 3, of e8b0261): nothing above info. Its first info finding: `cancel` clearing the
// `buying` marker wasn't pinned by any test (every re-buy test closed the first deal another way). This pins it: after
// a cancel the marker is clear and the same buyer can buy that ticket again.

import {Test} from "forge-std/Test.sol";
import {ArchiveSale} from "src/ArchiveSale.sol";
import {ArchiveTicketMarket} from "src/ArchiveTicketMarket.sol";
import {PieceStub, FactoryStub} from "../audit5/SellerPaidHoldingTicket.t.sol";

contract SeventhReviewTest is Test {
    uint256 constant PRICE = 0.1 ether;
    uint256 constant ASK = 1 ether;

    ArchiveSale sale;
    ArchiveTicketMarket market;
    address seller = makeAddr("seller");
    address buyer = makeAddr("buyer");

    function setUp() public {
        vm.roll(1000);
        FactoryStub factory = new FactoryStub();
        sale = new ArchiveSale(address(factory), address(this), 4);
        factory.set(address(new PieceStub(address(sale))));
        sale.setPrice(PRICE);
        sale.setOpen(true);
        market = new ArchiveTicketMarket(address(sale));
        vm.deal(seller, 10 ether);
        vm.deal(buyer, 10 ether);
    }

    function test_a_cancel_clears_the_buyers_marker_so_they_can_buy_again() public {
        vm.prank(seller, seller);
        uint256 t = sale.buy{value: PRICE}(1);
        vm.prank(seller);
        market.list(t, ASK, block.timestamp + 1 days);
        vm.prank(buyer, buyer);
        market.buy{value: ASK}(t);
        assertTrue(market.buying(t, buyer), "set by the buy");

        uint256 before = buyer.balance;
        vm.prank(seller);
        market.cancel(t);
        assertFalse(market.buying(t, buyer), "cleared by cancel");
        assertEq(buyer.balance, before + ASK, "the buyer has the ETH back");

        vm.roll(block.number + 1);
        vm.prank(seller);
        market.list(t, ASK, block.timestamp + 1 days);
        vm.prank(buyer, buyer);
        market.buy{value: ASK}(t); // must not revert DealOpen
        assertTrue(market.buying(t, buyer), "set again by the second buy");
        (address b,,) = market.deals(t, seller);
        assertEq(b, buyer, "the second deal is open");
    }
}
