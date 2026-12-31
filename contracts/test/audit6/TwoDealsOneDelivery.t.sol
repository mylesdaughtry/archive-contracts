// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

// The sixth review (IMD, December 3, of b253521), medium finding 2, the judge's attached proof as submitted (only the
// stubs are shared with test/audit5): with deals keyed by (ticket, seller), one buyer could have two open deals for the
// same ticket, and the path-blind `release` paid BOTH sellers for a single delivery. Now the second buy is refused.

import {Test} from "forge-std/Test.sol";
import {ArchiveSale} from "src/ArchiveSale.sol";
import {ArchiveTicketMarket} from "src/ArchiveTicketMarket.sol";
import {PieceStub, FactoryStub} from "../audit5/SellerPaidHoldingTicket.t.sol";

contract TwoDealsOneDeliveryTest is Test {
    uint256 constant PRICE = 0.1 ether;
    uint256 constant ASK = 1 ether; // the first deal
    uint256 constant ASK2 = 0.3 ether; // the same ticket again, from the wallet it was diverted to

    ArchiveSale sale;
    ArchiveTicketMarket market;
    address seller = makeAddr("seller");
    address seller2 = makeAddr("seller's other wallet");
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

    function test_one_delivery_doesnt_pay_two_sellers_out_of_one_buyer() public {
        // Deal 1: the buyer pays 1 ETH for the seller's ticket.
        vm.prank(seller, seller);
        uint256 t = sale.buy{value: PRICE}(1);
        vm.prank(seller);
        market.list(t, ASK, block.timestamp + 1 days);
        vm.prank(buyer, buyer);
        market.buy{value: ASK}(t);

        // The seller never delivers: it moves the ticket to its other wallet, which lists it again.
        vm.roll(1001);
        vm.prank(seller, seller);
        sale.transferTicket(t, seller2);
        vm.prank(seller2, seller2);
        sale.acceptTicket(t);
        vm.prank(seller2);
        market.list(t, ASK2, block.timestamp + 1 days);

        // Deal 2: the buyer, still without the ticket, buys it from the wallet that holds it now.
        vm.prank(buyer, buyer);
        try market.buy{value: ASK2}(t) {} catch {}

        // That wallet delivers; the buyer accepts.
        vm.roll(1002);
        vm.prank(seller2, seller2);
        sale.transferTicket(t, buyer);
        vm.prank(buyer, buyer);
        sale.acceptTicket(t);

        uint256 before1 = seller.balance;
        uint256 before2 = seller2.balance;
        try market.release(t, seller) {} catch {}
        try market.release(t, seller2) {} catch {}

        assertFalse(
            seller.balance == before1 + ASK && seller2.balance == before2 + ASK2,
            "one delivery paid two sellers: the buyer paid both prices for one ticket"
        );
    }
}
