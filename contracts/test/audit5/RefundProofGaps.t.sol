// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

// The fifth review (IMD, December 3, of b270a1f), the refund-by-proof findings, as submitted, with the new signatures:
//  - low: refundWithProof ignored an offer to the buyer that was standing (refund, then accept the ticket);
//  - low (two reviewers): a seller's transfer from earlier in the purchase block, before the buy, counted as "sent
//    elsewhere since the purchase" (a round trip through another wallet, or a hand-over to itself).

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {ArchiveSale} from "src/ArchiveSale.sol";
import {ArchiveTicketMarket} from "src/ArchiveTicketMarket.sol";
import {PieceStub, FactoryStub, OneReceiptBlock} from "./SellerPaidHoldingTicket.t.sol";

/// The two reads the market makes of ArchiveSale, with ArchiveSale's two-step handover and its TicketTransferred log.
contract StubSale {
    event TicketTransferred(uint256 indexed ticket, address indexed from, address indexed to);

    mapping(uint256 => address) public holderOf;
    mapping(uint256 => address) public offeredTo;

    function give(uint256 t, address to) external {
        holderOf[t] = to;
    }

    function ticket(uint256 t) external view returns (address, uint64, uint32, bool) {
        return (holderOf[t], 0, 1, false);
    }

    function transferTicket(uint256 t, address to) external {
        require(holderOf[t] == msg.sender);
        offeredTo[t] = to;
    }

    function acceptTicket(uint256 t) external {
        require(offeredTo[t] == msg.sender && msg.sender == tx.origin);
        address from = holderOf[t];
        holderOf[t] = msg.sender;
        delete offeredTo[t];
        emit TicketTransferred(t, from, msg.sender);
    }
}

contract RefundProofGapsTest is OneReceiptBlock {
    uint256 constant PRICE = 0.1 ether;
    uint256 constant ASK = 1 ether;

    ArchiveSale sale;
    ArchiveTicketMarket market;
    address seller = makeAddr("seller");
    address buyer = makeAddr("buyer");
    address buyer2 = makeAddr("buyer's other wallet");
    address other = makeAddr("seller's other wallet");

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

    /// Reviewer 3: no refund by proof while the ticket is on offer to the buyer.
    function test_no_refund_by_proof_while_the_ticket_is_on_offer_to_the_buyer() public {
        vm.prank(seller, seller);
        uint256 t = sale.buy{value: PRICE}(1);
        vm.prank(seller);
        market.list(t, ASK, block.timestamp + 1 days);
        vm.prank(buyer, buyer);
        market.buy{value: ASK}(t);

        vm.roll(1010); // the seller's mistake: the ticket goes to the seller's other wallet
        vm.prank(seller, seller);
        sale.transferTicket(t, other);
        vm.recordLogs();
        vm.prank(other, other);
        sale.acceptTicket(t);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        vm.roll(1011); // the repair: that wallet offers the ticket to the buyer
        vm.prank(other, other);
        sale.transferTicket(t, buyer);
        assertEq(sale.offeredTo(t), buyer, "the ticket is on offer to the buyer");

        vm.roll(1012);
        (bytes memory header, bytes[] memory nodes) = _block(1010, logs);
        uint256 before = buyer.balance;
        vm.startPrank(buyer, buyer);
        try market.refundWithProof(t, seller, 1010, header, hex"80", nodes) {} catch {}
        try sale.acceptTicket(t) {} catch {}
        vm.stopPrank();
        (address holder,,,) = sale.ticket(t);
        assertFalse(holder == buyer && buyer.balance == before + ASK, "the buyer has the ticket and the ETH back");
        if (holder == buyer) {
            market.release(t, seller); // delivered after all: the seller is paid
            assertEq(address(market).balance, 0);
        }
    }

    /// Reviewer 4: the seller hands the ticket to itself earlier in the purchase block, before the buy.
    function test_a_handover_before_the_purchase_cant_refund_a_ticket_the_seller_delivers() public {
        vm.prank(seller, seller);
        uint256 t = sale.buy{value: PRICE}(1);
        vm.roll(2000);
        uint256 b = vm.getBlockNumber();
        vm.prank(seller, seller);
        sale.transferTicket(t, seller);
        vm.recordLogs();
        vm.prank(seller, seller);
        sale.acceptTicket(t);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        vm.prank(seller);
        market.list(t, ASK, vm.getBlockTimestamp() + 1 days);
        uint256 before = buyer.balance;
        vm.prank(buyer, buyer);
        market.buy{value: ASK}(t);

        vm.roll(b + 10); // by the page's rules: the seller offers the ticket only to the buyer
        vm.prank(seller, seller);
        sale.transferTicket(t, buyer);

        (bytes memory header, bytes[] memory nodes) = _block(b, logs);
        vm.prank(buyer);
        try market.refundWithProof(t, seller, b, header, hex"80", nodes) {} catch {}
        vm.prank(buyer, buyer);
        try sale.acceptTicket(t) {} catch {}

        (address holder,,,) = sale.ticket(t);
        assertFalse(holder == buyer && buyer.balance == before, "the buyer holds the ticket and has the ETH back");
        if (holder == buyer) {
            uint256 sellerBefore = seller.balance;
            market.release(t, seller);
            assertEq(seller.balance, sellerBefore + ASK, "the seller is paid for the delivered ticket");
        }
    }
}

/// Reviewer 1, on a stub of the sale: a round trip through the seller's other wallet earlier in the purchase block.
contract SameBlockRefundTest is OneReceiptBlock {
    StubSale sale;
    ArchiveTicketMarket market;
    address seller = makeAddr("seller");
    address sellerAlt = makeAddr("seller's other wallet");
    address buyer = makeAddr("buyer");
    address buyer2 = makeAddr("buyer's other wallet");
    uint256 constant T = 7;
    uint256 constant ASK = 1 ether;

    function setUp() public {
        vm.roll(1000);
        sale = new StubSale();
        market = new ArchiveTicketMarket(address(sale));
        sale.give(T, seller);
        vm.deal(buyer, 10 ether);
        vm.prank(seller);
        market.list(T, ASK, block.timestamp + 1 days);
    }

    function test_a_seller_round_trip_earlier_in_the_purchase_block_refunds_a_buyer_who_got_the_ticket() public {
        uint256 n = vm.getBlockNumber();
        vm.prank(seller);
        sale.transferTicket(T, sellerAlt);
        vm.recordLogs();
        vm.prank(sellerAlt, sellerAlt);
        sale.acceptTicket(T); // TicketTransferred(T, seller, sellerAlt), in block n
        Vm.Log[] memory logs = vm.getRecordedLogs();
        vm.prank(sellerAlt);
        sale.transferTicket(T, seller);
        vm.prank(seller, seller);
        sale.acceptTicket(T);
        vm.prank(buyer, buyer);
        market.buy{value: ASK}(T);
        (, uint64 openedAt,) = market.deals(T, seller);
        assertEq(openedAt, n);

        vm.roll(n + 5); // the seller delivers; the buyer accepts and moves it on
        vm.prank(seller);
        sale.transferTicket(T, buyer);
        vm.prank(buyer, buyer);
        sale.acceptTicket(T);
        vm.prank(buyer);
        sale.transferTicket(T, buyer2);
        vm.prank(buyer2, buyer2);
        sale.acceptTicket(T);

        (bytes memory header, bytes[] memory nodes) = _block(n, logs);
        uint256 before = buyer.balance;
        try market.refundWithProof(T, seller, n, header, hex"80", nodes) {} catch {}
        (address holder,,,) = sale.ticket(T);
        assertEq(holder, buyer2, "the buyer's side holds the ticket");
        assertEq(buyer.balance, before, "buyer refunded although the ticket reached them after the purchase");
    }
}
