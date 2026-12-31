// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

// The sixth review (IMD, December 3, of b253521), on the real ArchiveSale and market, one-receipt blocks as in
// test/audit5:
//  - medium 2 (both directions): a buyer can't open a second deal on a ticket while one is open, and a seller can't buy
//    back a ticket it has an open sale of; once a deal is closed, its parties can trade that ticket again;
//  - medium 1, low 3 and low 4 are limits of the design, kept on record here (each test shows the outcome the contract
//    header and AUDIT.md now describe, and the seller's defence where there is one).

import {Vm} from "forge-std/Vm.sol";
import {ArchiveSale} from "src/ArchiveSale.sol";
import {ArchiveTicketMarket} from "src/ArchiveTicketMarket.sol";
import {PieceStub, FactoryStub, OneReceiptBlock} from "../audit5/SellerPaidHoldingTicket.t.sol";

contract SixthReviewTest is OneReceiptBlock {
    uint256 constant PRICE = 0.1 ether;
    uint256 constant ASK = 1 ether;
    uint256 constant ASK2 = 0.3 ether;

    ArchiveSale sale;
    ArchiveTicketMarket market;
    address seller = makeAddr("seller");
    address other = makeAddr("seller's other wallet");
    address buyer = makeAddr("buyer");
    address buyer2 = makeAddr("buyer's other wallet");
    address someone = makeAddr("another buyer");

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
        vm.deal(someone, 10 ether);
    }

    /// The seller's ticket, listed at ASK and bought by the buyer in block `at`.
    function _deal(uint256 at) internal returns (uint256 t) {
        vm.prank(seller, seller);
        t = sale.buy{value: PRICE}(1);
        vm.roll(at);
        vm.prank(seller);
        market.list(t, ASK, block.timestamp + 1 days);
        vm.prank(buyer, buyer);
        market.buy{value: ASK}(t);
    }

    /// `from` offers the ticket to `to`, who accepts it; returns the accept's logs.
    function _move(uint256 t, address from, address to) internal returns (Vm.Log[] memory logs) {
        vm.prank(from, from);
        sale.transferTicket(t, to);
        vm.recordLogs();
        vm.prank(to, to);
        sale.acceptTicket(t);
        logs = vm.getRecordedLogs();
    }

    function _holder(uint256 t) internal view returns (address h) {
        (h,,,) = sale.ticket(t);
    }

    // ───────────── medium 2: one open deal per buyer per ticket ─────────────

    function test_a_buyer_cant_open_a_second_deal_on_a_ticket() public {
        uint256 t = _deal(1000);
        vm.roll(1001); // the seller diverts the ticket to its other wallet, which lists it
        _move(t, seller, other);
        vm.prank(other);
        market.list(t, ASK2, block.timestamp + 1 days);
        vm.prank(buyer, buyer);
        vm.expectRevert(ArchiveTicketMarket.DealOpen.selector);
        market.buy{value: ASK2}(t);
        // Anyone else can still buy it there: a dead deal blocks only its own parties.
        vm.prank(someone, someone);
        market.buy{value: ASK2}(t);
    }

    function test_a_seller_cant_buy_back_a_ticket_it_has_an_open_sale_of() public {
        uint256 t = _deal(1000);
        vm.roll(1001); // delivered; the buyer moves it on, and that wallet lists it
        _move(t, seller, buyer);
        _move(t, buyer, buyer2);
        vm.prank(buyer2);
        market.list(t, ASK2, block.timestamp + 1 days);
        vm.prank(seller, seller);
        vm.expectRevert(ArchiveTicketMarket.DealOpen.selector);
        market.buy{value: ASK2}(t);
    }

    function test_once_the_first_deal_is_closed_the_buyer_can_buy_that_ticket_again() public {
        uint256 t = _deal(1000);
        vm.roll(1001);
        Vm.Log[] memory logs = _move(t, seller, other);
        vm.roll(1002);
        (bytes memory header, bytes[] memory nodes) = _block(1001, logs);
        uint256 b0 = buyer.balance;
        market.refundWithProof(t, seller, 1001, header, hex"80", nodes);
        assertEq(buyer.balance, b0 + ASK, "the first deal refunded");
        vm.prank(other);
        market.list(t, ASK2, block.timestamp + 1 days);
        vm.prank(buyer, buyer);
        market.buy{value: ASK2}(t);
        vm.roll(1003);
        _move(t, other, buyer);
        uint256 o0 = other.balance;
        market.release(t, other);
        assertEq(other.balance, o0 + ASK2, "the second seller paid");
        assertEq(address(market).balance, 0, "nothing left in the market");
        vm.expectRevert(ArchiveTicketMarket.NoDeal.selector);
        market.release(t, seller); // the first deal is long closed
    }

    // ───────────── medium 1 (a limit): the buyer's accept sets the delivery block ─────────────

    /// On record: an offer made in time but accepted after the payment window pays no one, and every exit is closed.
    function test_limit_an_accept_after_the_payment_window_pays_no_one() public {
        uint256 t = _deal(2000);
        vm.roll(2010);
        vm.prank(seller, seller);
        sale.transferTicket(t, buyer); // in time, as the rules ask
        uint256 late = 2000 + market.PAY_BLOCKS() + 1;
        vm.roll(late);
        vm.recordLogs();
        vm.prank(buyer, buyer);
        sale.acceptTicket(t);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        vm.roll(late + 1);
        (bytes memory header, bytes[] memory nodes) = _block(late, logs);
        vm.expectRevert(ArchiveTicketMarket.TooLate.selector);
        market.release(t, seller);
        vm.expectRevert(ArchiveTicketMarket.BlockAfterWindow.selector);
        market.releaseWithProof(t, seller, late, header, hex"80", nodes);
        vm.expectRevert(ArchiveTicketMarket.NotWithSeller.selector);
        market.refund(t, seller);
        vm.prank(seller);
        vm.expectRevert(ArchiveTicketMarket.NotWithSeller.selector);
        market.cancel(t);
        assertEq(_holder(t), buyer);
        assertEq(address(market).balance, ASK, "the price is locked for good");
    }

    /// The seller's defence, which the page follows: an offer still unaccepted at the end of the window is taken back
    /// and the deal called off, in that block at the latest. The buyer is refunded and can no longer accept.
    function test_the_seller_takes_back_an_unaccepted_offer_and_cancels_by_the_end_of_the_window() public {
        uint256 t = _deal(2000);
        vm.roll(2010);
        vm.prank(seller, seller);
        sale.transferTicket(t, buyer);
        vm.roll(2000 + market.PAY_BLOCKS());
        vm.prank(seller, seller);
        sale.transferTicket(t, address(0));
        uint256 b0 = buyer.balance;
        vm.prank(seller);
        market.cancel(t);
        assertEq(buyer.balance, b0 + ASK, "the buyer refunded");
        vm.prank(buyer, buyer);
        vm.expectRevert(ArchiveSale.NotHolder.selector);
        sale.acceptTicket(t);
    }

    function test_an_accept_in_the_last_block_of_the_window_pays() public {
        uint256 t = _deal(2000);
        vm.roll(2010);
        vm.prank(seller, seller);
        sale.transferTicket(t, buyer);
        vm.roll(2000 + market.PAY_BLOCKS());
        vm.prank(buyer, buyer);
        sale.acceptTicket(t);
        uint256 s0 = seller.balance;
        market.release(t, seller);
        assertEq(seller.balance, s0 + ASK);
    }

    // ───────────── low 3 (a limit): a diversion in the purchase's own block ─────────────

    /// On record: the market can't order two events in one block, so a transfer elsewhere landed behind the buy in its
    /// own block can't be proved for a refund, and the ETH stays locked (the seller's side could still deliver and be
    /// paid inside the window).
    function test_limit_a_transfer_elsewhere_in_the_purchase_block_cant_refund() public {
        uint256 t = _deal(2000);
        Vm.Log[] memory logs = _move(t, seller, other); // same block as the buy, behind it
        vm.roll(2001);
        (bytes memory header, bytes[] memory nodes) = _block(2000, logs);
        vm.expectRevert(ArchiveTicketMarket.BlockBeforeDeal.selector);
        market.refundWithProof(t, seller, 2000, header, hex"80", nodes);
        vm.roll(2000 + market.DELIVERY_BLOCKS() + 1);
        vm.expectRevert(ArchiveTicketMarket.NotWithSeller.selector);
        market.refund(t, seller);
        vm.prank(seller);
        vm.expectRevert(ArchiveTicketMarket.NotWithSeller.selector);
        market.cancel(t);
        assertEq(address(market).balance, ASK);
    }

    function test_the_same_transfer_a_block_later_refunds() public {
        uint256 t = _deal(2000);
        vm.roll(2001);
        Vm.Log[] memory logs = _move(t, seller, other);
        vm.roll(2002);
        (bytes memory header, bytes[] memory nodes) = _block(2001, logs);
        uint256 b0 = buyer.balance;
        market.refundWithProof(t, seller, 2001, header, hex"80", nodes);
        assertEq(buyer.balance, b0 + ASK);
    }

    // ───────────── low 4 (a limit): after a stray transfer, a later delivery ─────────────

    /// On record: once the seller has sent the ticket anywhere but to the buyer, the buyer is owed the refund (for the
    /// proof's 8191 blocks). If the ticket then reaches the buyer anyway, the buyer can accept it, move it on and still
    /// take the refund. So after a stray transfer nobody offers the ticket to the buyer until the deal is closed: the
    /// seller's side calls refundWithProof first (anyone can), which the page does.
    function test_limit_after_a_stray_transfer_a_delivered_buyer_can_still_refund() public {
        uint256 t = _deal(2000);
        vm.roll(2010);
        Vm.Log[] memory logs = _move(t, seller, other); // the seller's mistake
        vm.roll(2011);
        (bytes memory header, bytes[] memory nodes) = _block(2010, logs);
        vm.prank(other, other);
        sale.transferTicket(t, buyer); // the repair the rules forbid while the deal is open
        vm.expectRevert(ArchiveTicketMarket.OfferedToBuyer.selector);
        market.refundWithProof(t, seller, 2010, header, hex"80", nodes);
        vm.prank(buyer, buyer);
        sale.acceptTicket(t);
        _move(t, buyer, buyer2);
        uint256 b0 = buyer.balance;
        market.refundWithProof(t, seller, 2010, header, hex"80", nodes);
        assertEq(buyer.balance, b0 + ASK, "refunded");
        assertEq(_holder(t), buyer2, "and the ticket kept");
    }

    /// The safe order: the deal is closed first, then the ticket can go to the buyer (who now owes nothing for it).
    function test_after_a_stray_transfer_the_deal_is_closed_before_anything_else() public {
        uint256 t = _deal(2000);
        vm.roll(2010);
        Vm.Log[] memory logs = _move(t, seller, other);
        vm.roll(2011);
        (bytes memory header, bytes[] memory nodes) = _block(2010, logs);
        market.refundWithProof(t, seller, 2010, header, hex"80", nodes); // called by the seller's side
        vm.expectRevert(ArchiveTicketMarket.NoDeal.selector);
        market.refundWithProof(t, seller, 2010, header, hex"80", nodes);
        assertEq(address(market).balance, 0);
    }

    /// On record: a hand-over to itself (ArchiveSale lets a holder offer a ticket to its own address) is a transfer to
    /// a wallet other than the buyer's, so it lets the buyer take the ETH back, like `cancel`.
    function test_limit_a_handover_to_itself_counts_as_elsewhere() public {
        uint256 t = _deal(2000);
        vm.roll(2010);
        Vm.Log[] memory logs = _move(t, seller, seller);
        vm.roll(2011);
        (bytes memory header, bytes[] memory nodes) = _block(2010, logs);
        uint256 b0 = buyer.balance;
        market.refundWithProof(t, seller, 2010, header, hex"80", nodes);
        assertEq(buyer.balance, b0 + ASK);
        assertEq(_holder(t), seller);
    }
}
