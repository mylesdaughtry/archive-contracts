// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

// The fifth review (IMD, December 3, of b270a1f), low (two reviewers): a 1-wei deal its two parties left open barred
// the ticket from the market for every later holder. Deals are now keyed by (ticket, seller). As submitted, with the
// new signatures.

import {Test} from "forge-std/Test.sol";
import {ArchiveSale} from "src/ArchiveSale.sol";
import {ArchiveTicketMarket} from "src/ArchiveTicketMarket.sol";
import {PieceStub, FactoryStub} from "./SellerPaidHoldingTicket.t.sol";

contract DeadDealBlocksHolderTest is Test {
    ArchiveSale sale;
    ArchiveTicketMarket market;
    address oldHolder = makeAddr("old holder");
    address oldHoldersOtherWallet = makeAddr("old holder's other wallet");
    address newHolder = makeAddr("new holder");
    address newBuyer = makeAddr("new buyer");

    function setUp() public {
        vm.roll(1000);
        FactoryStub factory = new FactoryStub();
        sale = new ArchiveSale(address(factory), address(this), 4);
        factory.set(address(new PieceStub(address(sale))));
        sale.setPrice(1);
        sale.setOpen(true);
        market = new ArchiveTicketMarket(address(sale));
        vm.deal(oldHolder, 1 ether);
        vm.deal(oldHoldersOtherWallet, 1 ether);
        vm.deal(newBuyer, 2 ether);
    }

    function test_a_one_wei_deal_left_open_doesnt_bar_the_next_holder_from_listing() public {
        vm.prank(oldHolder, oldHolder);
        uint256 t = sale.buy{value: 1}(1);
        vm.roll(2000);

        vm.prank(oldHolder);
        market.list(t, 1, vm.getBlockTimestamp() + 1 days);
        vm.prank(oldHoldersOtherWallet, oldHoldersOtherWallet);
        market.buy{value: 1}(t);
        vm.prank(oldHolder, oldHolder);
        sale.transferTicket(t, newHolder);
        vm.prank(newHolder, newHolder);
        sale.acceptTicket(t);

        vm.roll(vm.getBlockNumber() + 8193);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        (address holder,,, bool minted) = sale.ticket(t);
        assertEq(holder, newHolder);
        assertFalse(minted);

        vm.prank(newHolder);
        market.list(t, 1 ether, vm.getBlockTimestamp() + 1 days);
        // And sell it: the new deal is the new holder's, beside the dead one.
        vm.prank(newBuyer, newBuyer);
        market.buy{value: 1 ether}(t);
        vm.prank(newHolder, newHolder);
        sale.transferTicket(t, newBuyer);
        vm.prank(newBuyer, newBuyer);
        sale.acceptTicket(t);
        uint256 before = newHolder.balance;
        market.release(t, newHolder);
        assertEq(newHolder.balance, before + 1 ether, "the new holder is paid");
        (address deadBuyer,,) = market.deals(t, oldHolder);
        assertEq(deadBuyer, oldHoldersOtherWallet, "the dead deal is still its own parties' business");
        // The old seller can't list it again while its dead deal stands (it can't: it isn't the holder anyway).
    }
}
