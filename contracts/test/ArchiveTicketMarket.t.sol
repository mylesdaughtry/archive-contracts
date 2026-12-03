// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Vm} from "forge-std/Vm.sol";
import {ConfidentialPool} from "tacit/ConfidentialPool.sol";
import {LibRLP} from "solady/utils/LibRLP.sol";
import {BlockHashLib} from "solady/utils/BlockHashLib.sol";
import {LiquidityHarness} from "./ArchiveLiquidity.t.sol";
import {ArchiveEdition} from "../src/ArchiveEdition.sol";
import {ArchiveSale} from "../src/ArchiveSale.sol";
import {ArchiveTicketMarket} from "../src/ArchiveTicketMarket.sol";

/// A wallet whose account code (an EIP-7702 delegation, say) refuses ETH.
contract RefusesEth {
    receive() external payable {
        revert("no");
    }
}

/// A wallet whose account code tries to get paid twice, or to undo the deal, while it's being paid.
contract Greedy {
    ArchiveTicketMarket m;
    uint256 t;

    function arm(ArchiveTicketMarket m_, uint256 t_) external {
        m = m_;
        t = t_;
    }

    receive() external payable {
        try m.release(t, address(this)) {} catch {}
        try m.cancel(t) {} catch {}
        try m.refund(t, address(this)) {} catch {}
    }
}

/// Selling tickets through ArchiveTicketMarket, against the real ArchiveSale. Receipt proofs here are built from the
/// logs the sale really emits (vm.recordLogs) into a one-receipt trie under a header whose hash the test gives the
/// EVM; test/ReceiptProof.t.sol covers the trie walk on real mainnet blocks.
contract ArchiveTicketMarketTest is LiquidityHarness {
    using LibRLP for LibRLP.List;

    uint32 constant SIZE = 16;
    uint256 constant PRICE = 0.1 ether; // the sale's ticket price
    uint256 constant ASK = 0.05 ether; // the resale price

    ArchiveSale sale;
    ArchiveTicketMarket market;
    address seller = makeAddr("seller");
    address buyer = makeAddr("buyer");
    address buyer2 = makeAddr("buyer's other wallet");
    address stranger = makeAddr("stranger");

    struct Proof {
        uint256 blockNumber;
        bytes header;
        bytes key;
        bytes[] nodes;
    }

    function setUp() public override {
        super.setUp();
        sale = new ArchiveSale(address(factory), address(this), SIZE);
        uint32[] memory seeds = new uint32[](SIZE);
        for (uint32 i; i < SIZE; ++i) seeds[i] = i + 1;
        factory.createSeries(_config(1, poolId, 0, address(sale)), seeds, NAME, DESCRIPTION);
        sale.setPrice(PRICE);
        sale.setOpen(true);
        market = new ArchiveTicketMarket(address(sale));
        vm.deal(seller, 10 ether);
        vm.deal(buyer, 10 ether);
        vm.deal(stranger, 10 ether);
    }

    // ───────────── helpers ─────────────

    /// The seller buys a ticket and draws it; returns its index.
    function _ticket() internal returns (uint256 t) {
        vm.prank(seller, seller);
        t = sale.buy{value: PRICE}(1);
        vm.roll(vm.getBlockNumber() + 2);
        sale.draw(type(uint256).max);
    }

    function _listed() internal returns (uint256 t) {
        t = _ticket();
        vm.prank(seller);
        market.list(t, ASK, vm.getBlockTimestamp() + 1 days);
    }

    function _bought() internal returns (uint256 t) {
        t = _listed();
        vm.prank(buyer, buyer);
        market.buy{value: ASK}(t);
    }

    function _offer(uint256 t, address to) internal {
        vm.prank(seller, seller);
        sale.transferTicket(t, to);
    }

    /// The seller offers, the buyer accepts; returns the logs of the accept.
    function _deliver(uint256 t) internal returns (Vm.Log[] memory logs) {
        _offer(t, buyer);
        vm.recordLogs();
        vm.prank(buyer, buyer);
        sale.acceptTicket(t);
        logs = vm.getRecordedLogs();
    }

    /// The buyer moves the ticket on to their other wallet, as a spiteful buyer would in the same block.
    function _moveOn(uint256 t) internal {
        vm.prank(buyer, buyer);
        sale.transferTicket(t, buyer2);
        vm.prank(buyer2, buyer2);
        sale.acceptTicket(t);
    }

    function _mint(uint256 t, address who) internal {
        (,, uint32 seed,) = sale.ticket(t);
        ArchiveEdition piece = ArchiveEdition(factory.archiveOf(address(this), seed));
        bytes32 root = _lpNote(keccak256(abi.encode("lp", t)));
        ConfidentialPool.PublicValues memory pv = _mintPv(piece, keccak256(abi.encode("pos", t)), root);
        pv.nullifiers = _one(keccak256(abi.encode("lp-null", t)));
        pv.leaves = _one(keccak256(abi.encode("note", t)));
        vm.prank(who, who);
        _settle(pv);
    }

    /// A receipt (EIP-1559 type) holding `logs`, as a receipts trie stores it.
    function _receipt(Vm.Log[] memory logs, bool ok) internal pure returns (bytes memory) {
        LibRLP.List memory ls = LibRLP.p();
        for (uint256 i; i < logs.length; ++i) {
            LibRLP.List memory tp = LibRLP.p();
            for (uint256 k; k < logs[i].topics.length; ++k) tp = tp.p(abi.encodePacked(logs[i].topics[k]));
            ls = ls.p(LibRLP.p(logs[i].emitter).p(tp).p(logs[i].data));
        }
        LibRLP.List memory r = LibRLP.p(ok ? uint256(1) : 0).p(uint256(21_000)).p(new bytes(256)).p(ls);
        return bytes.concat(hex"02", LibRLP.encode(r));
    }

    /// A proof that block `n` holds a receipt with `logs`: a one-receipt trie (key rlp(0)), a header carrying its root,
    /// and that header's hash given to the EVM as block n's (BLOCKHASH; `n` must be among the last 256 blocks).
    function _proof(uint256 n, Vm.Log[] memory logs, bool ok) internal returns (Proof memory p) {
        bytes memory leaf = LibRLP.encode(LibRLP.p(bytes(hex"2080")).p(_receipt(logs, ok)));
        bytes32 root = keccak256(leaf);
        LibRLP.List memory h = LibRLP.p(abi.encodePacked(bytes32(uint256(1)))).p(abi.encodePacked(bytes32(uint256(2))));
        h = h.p(address(0xC0FFEE)).p(abi.encodePacked(bytes32(uint256(3)))).p(abi.encodePacked(bytes32(uint256(4))));
        h = h.p(abi.encodePacked(root)).p(new bytes(256)).p(uint256(0)).p(n).p(uint256(36_000_000)).p(uint256(21_000));
        h = h.p(uint256(1_800_000_000)).p(bytes("")).p(abi.encodePacked(bytes32(0))).p(new bytes(8)).p(uint256(1 gwei));
        p.header = LibRLP.encode(h);
        p.blockNumber = n;
        p.key = hex"80";
        p.nodes = new bytes[](1);
        p.nodes[0] = leaf;
        vm.setBlockhash(n, keccak256(p.header));
        assertEq(this.rootOf(p.header), root, "header layout");
    }

    /// EIP-2935's history contract, as deployed on mainnet at 0x0000F90827F1C53a10cb7A02335B175320002935 (its runtime
    /// code, read from the chain): it answers a block number within the last 8191 blocks with slot `number % 8191`.
    bytes constant EIP2935_CODE =
        hex"3373fffffffffffffffffffffffffffffffffffffffe14604657602036036042575f35600143038111604257611fff81430311604257611fff9006545f5260205ff35b5f5ffd5b5f35611fff60014303065500";

    /// Block `n`'s hash in EIP-2935's history, whatever the toolchain: Foundry's Prague EVM has the contract and
    /// `vm.setBlockhash` fills it on recent versions, not on older ones (1.7.1 has no code there). So the test puts
    /// mainnet's runtime code there itself and writes the slot.
    function _history(uint256 n, bytes32 h) internal {
        address a = BlockHashLib.HISTORY_STORAGE_ADDRESS;
        if (a.code.length == 0) vm.etch(a, EIP2935_CODE);
        assertEq(keccak256(a.code), keccak256(EIP2935_CODE), "EIP-2935's history contract, as on mainnet");
        vm.store(a, bytes32(n % 8191), h);
    }

    /// A proof for block `n`, made while the chain is already past it (BLOCKHASH answers for it).
    function _proofLater(uint256 n, Vm.Log[] memory logs) internal returns (Proof memory) {
        return _proof(n, logs, true);
    }

    function rootOf(bytes calldata header) external pure returns (bytes32) {
        return BlockHashLib.toShortHeader(header).receiptsRoot;
    }

    function _releaseWith(uint256 t, Proof memory p) internal {
        vm.prank(stranger);
        market.releaseWithProof(t, seller, p.blockNumber, p.header, p.key, p.nodes);
    }

    /// A TicketTransferred log as the sale would write it.
    function _transferLog(address emitter, uint256 t, address from, address to) internal pure returns (Vm.Log[] memory l) {
        l = new Vm.Log[](1);
        l[0].emitter = emitter;
        l[0].topics = new bytes32[](4);
        l[0].topics[0] = keccak256("TicketTransferred(uint256,address,address)");
        l[0].topics[1] = bytes32(t);
        l[0].topics[2] = bytes32(uint256(uint160(from)));
        l[0].topics[3] = bytes32(uint256(uint160(to)));
    }

    // ───────────── the honest path ─────────────

    function test_a_sale_from_listing_to_payment() public {
        uint256 t = _listed();
        (address s, uint64 until, uint128 price) = market.asks(t);
        assertEq(s, seller);
        assertEq(price, ASK);
        assertEq(until, vm.getBlockTimestamp() + 1 days);
        vm.prank(buyer, buyer);
        market.buy{value: ASK}(t);
        assertEq(address(market).balance, ASK, "the ETH waits here");
        (s,,) = market.asks(t);
        assertEq(s, address(0), "the listing closes");
        (address b, uint64 openedAt, uint128 p2) = market.deals(t, seller);
        assertEq(b, buyer);
        assertEq(p2, ASK);
        assertEq(openedAt, vm.getBlockNumber());
        vm.expectRevert(ArchiveTicketMarket.NotDelivered.selector);
        market.release(t, seller);
        _offer(t, buyer);
        vm.expectRevert(ArchiveTicketMarket.NotDelivered.selector);
        market.release(t, seller); // offered isn't delivered
        vm.prank(buyer, buyer);
        sale.acceptTicket(t);
        uint256 before = seller.balance;
        vm.prank(stranger);
        market.release(t, seller); // anyone
        assertEq(seller.balance, before + ASK);
        assertEq(address(market).balance, 0);
        (b,,) = market.deals(t, seller);
        assertEq(b, address(0));
        (address holder,,,) = sale.ticket(t);
        assertEq(holder, buyer);
        // The buyer mints it as usual.
        _mint(t, buyer);
        (,,, bool minted) = sale.ticket(t);
        assertTrue(minted);
    }

    function test_the_buyer_can_mint_then_the_seller_is_paid() public {
        uint256 t = _bought();
        _deliver(t);
        _mint(t, buyer); // a minted ticket stays its minter's
        uint256 before = seller.balance;
        market.release(t, seller);
        assertEq(seller.balance, before + ASK);
    }

    // ───────────── listing ─────────────

    function test_only_the_holder_lists_an_unminted_ticket_at_a_sane_price_and_time() public {
        uint256 t = _ticket();
        uint256 now_ = vm.getBlockTimestamp();
        vm.prank(stranger);
        vm.expectRevert(ArchiveTicketMarket.NotHolder.selector);
        market.list(t, ASK, now_ + 1 days);
        vm.startPrank(seller);
        vm.expectRevert(ArchiveTicketMarket.BadPrice.selector);
        market.list(t, 0, now_ + 1 days);
        vm.expectRevert(ArchiveTicketMarket.BadPrice.selector);
        market.list(t, uint256(type(uint128).max) + 1, now_ + 1 days);
        vm.expectRevert(ArchiveTicketMarket.BadTime.selector);
        market.list(t, ASK, now_);
        vm.expectRevert(ArchiveTicketMarket.BadTime.selector);
        market.list(t, ASK, now_ + 31 days);
        market.list(t, ASK, now_ + 1 days);
        market.list(t, 2 * ASK, now_ + 2 days); // listing again replaces it
        vm.stopPrank();
        (, uint64 until, uint128 price) = market.asks(t);
        assertEq(price, 2 * ASK);
        assertEq(until, now_ + 2 days);
        vm.prank(stranger);
        vm.expectRevert(ArchiveTicketMarket.NotListed.selector);
        market.unlist(t);
        vm.prank(seller);
        market.unlist(t);
        vm.prank(buyer, buyer);
        vm.expectRevert(ArchiveTicketMarket.NotListed.selector);
        market.buy{value: 2 * ASK}(t);
        _mint(t, seller);
        vm.prank(seller);
        vm.expectRevert(ArchiveTicketMarket.AlreadyMinted.selector);
        market.list(t, ASK, now_ + 1 days);
    }

    function test_no_new_listing_while_a_purchase_is_open() public {
        uint256 t = _bought();
        vm.prank(seller);
        vm.expectRevert(ArchiveTicketMarket.DealOpen.selector);
        market.list(t, ASK, vm.getBlockTimestamp() + 1 days);
        vm.prank(stranger, stranger);
        vm.expectRevert(ArchiveTicketMarket.NotListed.selector); // the purchase closed the listing
        market.buy{value: ASK}(t);
    }

    // ───────────── buying ─────────────

    function test_a_purchase_pays_the_exact_price_from_a_wallet_before_the_listing_closes() public {
        uint256 t = _listed();
        vm.startPrank(buyer, buyer);
        vm.expectRevert(ArchiveTicketMarket.WrongPayment.selector);
        market.buy{value: ASK - 1}(t);
        vm.expectRevert(ArchiveTicketMarket.WrongPayment.selector);
        market.buy{value: ASK + 1}(t);
        vm.stopPrank();
        vm.prank(seller, seller);
        vm.expectRevert(ArchiveTicketMarket.OwnTicket.selector);
        market.buy{value: ASK}(t);
        vm.prank(buyer, stranger); // called from inside someone else's transaction: a contract
        vm.expectRevert(ArchiveTicketMarket.NotAWallet.selector);
        market.buy{value: ASK}(t);
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        vm.prank(buyer, buyer);
        vm.expectRevert(ArchiveTicketMarket.ListingClosed.selector);
        market.buy{value: ASK}(t);
    }

    function test_a_stale_listing_cant_be_bought() public {
        uint256 t = _listed();
        // The seller gave the ticket away after listing it.
        _offer(t, stranger);
        vm.prank(buyer, buyer);
        vm.expectRevert(ArchiveTicketMarket.OfferedElsewhere.selector);
        market.buy{value: ASK}(t);
        vm.prank(stranger, stranger);
        sale.acceptTicket(t);
        vm.prank(buyer, buyer);
        vm.expectRevert(ArchiveTicketMarket.NotHolder.selector);
        market.buy{value: ASK}(t);
        // The seller minted it after listing.
        uint256 t2 = _listed();
        _mint(t2, seller);
        vm.prank(buyer, buyer);
        vm.expectRevert(ArchiveTicketMarket.AlreadyMinted.selector);
        market.buy{value: ASK}(t2);
    }

    // ───────────── a buyer who hides the delivery ─────────────

    function test_a_buyer_who_moves_the_ticket_on_at_once_still_pays_the_seller() public {
        uint256 t = _bought();
        vm.roll(vm.getBlockNumber() + 1);
        uint256 deliveredIn = vm.getBlockNumber();
        Vm.Log[] memory logs = _deliver(t);
        _moveOn(t); // same block
        vm.roll(vm.getBlockNumber() + 1);
        vm.expectRevert(ArchiveTicketMarket.NotDelivered.selector);
        market.release(t, seller);
        Proof memory p = _proof(deliveredIn, logs, true);
        uint256 before = seller.balance;
        _releaseWith(t, p);
        assertEq(seller.balance, before + ASK);
        assertEq(address(market).balance, 0);
        vm.expectRevert(ArchiveTicketMarket.NoDeal.selector);
        _releaseWith(t, p); // once
    }

    function test_a_delivery_proved_from_eip2935_history_a_day_later() public {
        uint256 t = _bought();
        vm.roll(vm.getBlockNumber() + 1);
        uint256 deliveredIn = vm.getBlockNumber();
        Vm.Log[] memory logs = _deliver(t);
        _moveOn(t);
        vm.roll(deliveredIn + 1);
        Proof memory p = _proof(deliveredIn, logs, true);
        _history(deliveredIn, keccak256(p.header));
        vm.roll(deliveredIn + 7000); // a day on: past BLOCKHASH's 256 blocks, inside the history
        assertEq(blockhash(deliveredIn), bytes32(0), "BLOCKHASH has forgotten it");
        uint256 before = seller.balance;
        _releaseWith(t, p);
        assertEq(seller.balance, before + ASK);
        vm.roll(deliveredIn + 8193); // past the history's 8191 blocks: the chain no longer knows that block's hash
        assertEq(BlockHashLib.blockHash(deliveredIn), bytes32(0), "out of the window");
    }

    function test_without_the_history_contract_an_old_proof_fails_closed() public {
        uint256 t = _bought();
        vm.roll(vm.getBlockNumber() + 1);
        uint256 deliveredIn = vm.getBlockNumber();
        Vm.Log[] memory logs = _deliver(t);
        _moveOn(t);
        vm.roll(deliveredIn + 1);
        Proof memory p = _proof(deliveredIn, logs, true);
        vm.etch(BlockHashLib.HISTORY_STORAGE_ADDRESS, ""); // a chain or toolchain without EIP-2935
        vm.roll(deliveredIn + 7000);
        vm.expectRevert(BlockHashLib.BlockHashMismatch.selector);
        _releaseWith(t, p);
    }

    function test_a_pre_offered_ticket_taken_in_the_purchase_block_is_provable() public {
        uint256 t = _listed();
        _offer(t, buyer); // offered before the purchase
        uint256 b = vm.getBlockNumber();
        vm.prank(buyer, buyer);
        market.buy{value: ASK}(t);
        vm.recordLogs();
        vm.prank(buyer, buyer);
        sale.acceptTicket(t);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        _moveOn(t);
        vm.roll(b + 1);
        Proof memory p = _proof(b, logs, true);
        uint256 before = seller.balance;
        _releaseWith(t, p);
        assertEq(seller.balance, before + ASK);
    }

    function test_a_proof_must_show_this_sale_moving_this_ticket_from_this_seller_to_this_buyer() public {
        uint256 t = _bought();
        uint256 n = vm.getBlockNumber();
        vm.roll(n + 2);
        _deliver(t);
        _moveOn(t); // away from the seller, so a proof is what decides
        Proof memory p;
        p = _proof(n + 1, _transferLog(address(sale), t, seller, stranger), true);
        vm.expectRevert(ArchiveTicketMarket.NoTransfer.selector);
        _releaseWith(t, p);
        p = _proof(n + 1, _transferLog(address(sale), t, stranger, buyer), true);
        vm.expectRevert(ArchiveTicketMarket.NoTransfer.selector);
        _releaseWith(t, p);
        p = _proof(n + 1, _transferLog(address(sale), t + 1, seller, buyer), true);
        vm.expectRevert(ArchiveTicketMarket.NoTransfer.selector);
        _releaseWith(t, p);
        p = _proof(n + 1, _transferLog(address(0xBAD), t, seller, buyer), true); // a lookalike contract's log
        vm.expectRevert(ArchiveTicketMarket.NoTransfer.selector);
        _releaseWith(t, p);
        p = _proof(n + 1, _transferLog(address(sale), t, seller, buyer), false); // in a failed transaction
        vm.expectRevert(ArchiveTicketMarket.NoTransfer.selector);
        _releaseWith(t, p);
        p = _proof(n - 1, _transferLog(address(sale), t, seller, buyer), true); // from before the purchase
        vm.expectRevert(ArchiveTicketMarket.BlockBeforeDeal.selector);
        _releaseWith(t, p);
        p = _proof(n + 1, _transferLog(address(sale), t, seller, buyer), true);
        vm.setBlockhash(n + 1, bytes32(uint256(1))); // a header that isn't the block's
        vm.expectRevert(BlockHashLib.BlockHashMismatch.selector);
        _releaseWith(t, p);
        // The real one pays.
        p = _proof(n + 1, _transferLog(address(sale), t, seller, buyer), true);
        _releaseWith(t, p);
    }

    // ───────────── refunds ─────────────

    function test_a_ticket_never_sent_is_refunded_after_a_day() public {
        uint256 t = _bought();
        uint256 opened = vm.getBlockNumber();
        vm.expectRevert(ArchiveTicketMarket.TooSoon.selector);
        market.refund(t, seller);
        vm.roll(opened + market.DELIVERY_BLOCKS());
        vm.expectRevert(ArchiveTicketMarket.TooSoon.selector);
        market.refund(t, seller);
        vm.roll(opened + market.DELIVERY_BLOCKS() + 1);
        uint256 before = buyer.balance;
        vm.prank(stranger);
        market.refund(t, seller); // anyone; the ETH goes to the buyer
        assertEq(buyer.balance, before + ASK);
        assertEq(address(market).balance, 0);
        (address holder,,,) = sale.ticket(t);
        assertEq(holder, seller, "the seller keeps the ticket");
        vm.expectRevert(ArchiveTicketMarket.NoDeal.selector);
        market.refund(t, seller);
    }

    function test_no_refund_for_a_ticket_on_offer_to_or_held_by_the_buyer() public {
        uint256 t = _bought();
        vm.roll(vm.getBlockNumber() + market.DELIVERY_BLOCKS() + 1);
        _offer(t, buyer);
        vm.expectRevert(ArchiveTicketMarket.OfferedToBuyer.selector);
        market.refund(t, seller); // accept it instead
        vm.prank(buyer, buyer);
        sale.acceptTicket(t);
        vm.expectRevert(ArchiveTicketMarket.NotWithSeller.selector);
        market.refund(t, seller);
        uint256 before = seller.balance;
        market.release(t, seller);
        assertEq(seller.balance, before + ASK);
    }

    function test_a_buyer_who_hides_the_ticket_can_never_take_a_refund() public {
        uint256 t = _bought();
        vm.roll(vm.getBlockNumber() + 1);
        uint256 deliveredIn = vm.getBlockNumber();
        Vm.Log[] memory logs = _deliver(t);
        _moveOn(t); // say behind a receipt too big to prove: the seller can't show the delivery
        vm.roll(vm.getBlockNumber() + market.DELIVERY_BLOCKS() + 1);
        vm.expectRevert(ArchiveTicketMarket.NotWithSeller.selector);
        market.refund(t, seller);
        Proof memory p = _proof(vm.getBlockNumber() - 1, logs, true); // the delivery's own log, shown as "elsewhere"
        vm.prank(buyer);
        vm.expectRevert(ArchiveTicketMarket.NoTransfer.selector);
        market.refundWithProof(t, seller, p.blockNumber, p.header, p.key, p.nodes);
        // The buyer's own onward move isn't "the seller sent it elsewhere" either.
        p = _proof(vm.getBlockNumber() - 1, _transferLog(address(sale), t, buyer, buyer2), true);
        vm.expectRevert(ArchiveTicketMarket.NoTransfer.selector);
        market.refundWithProof(t, seller, p.blockNumber, p.header, p.key, p.nodes);
        assertEq(address(market).balance, ASK, "the ETH stays");
        deliveredIn; // (the delivery itself is provable while its block is in the history: see the release tests)
    }

    function test_a_seller_who_sends_it_elsewhere_refunds_the_buyer_by_proof() public {
        uint256 t = _bought();
        vm.roll(vm.getBlockNumber() + 1);
        uint256 movedIn = vm.getBlockNumber();
        _offer(t, stranger);
        vm.recordLogs();
        vm.prank(stranger, stranger);
        sale.acceptTicket(t);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        vm.roll(movedIn + 1);
        Proof memory p = _proof(movedIn, logs, true);
        vm.expectRevert(ArchiveTicketMarket.NoTransfer.selector);
        _releaseWith(t, p); // the seller can't use it: it went to someone else
        vm.expectRevert(ArchiveTicketMarket.TooSoon.selector);
        market.refund(t, seller); // the plain refund waits a day, and then wants the ticket with the seller
        vm.roll(movedIn + market.DELIVERY_BLOCKS() + 2);
        vm.expectRevert(ArchiveTicketMarket.NotWithSeller.selector);
        market.refund(t, seller);
        vm.roll(movedIn + 1);
        uint256 before = buyer.balance;
        vm.prank(stranger);
        market.refundWithProof(t, seller, p.blockNumber, p.header, p.key, p.nodes); // anyone, at once
        assertEq(buyer.balance, before + ASK);
        assertEq(address(market).balance, 0);
    }

    function test_no_refund_by_proof_while_the_buyer_holds_it_or_from_before_the_purchase() public {
        uint256 t = _listed();
        uint256 b = vm.getBlockNumber();
        Proof memory early = _proofLater(b - 1, _transferLog(address(sale), t, seller, stranger));
        vm.prank(buyer, buyer);
        market.buy{value: ASK}(t);
        vm.roll(b + 2);
        Proof memory p = _proof(b + 1, _transferLog(address(sale), t, seller, stranger), true);
        vm.expectRevert(ArchiveTicketMarket.BlockBeforeDeal.selector);
        market.refundWithProof(t, seller, early.blockNumber, early.header, early.key, early.nodes);
        _deliver(t);
        vm.expectRevert(ArchiveTicketMarket.HeldByBuyer.selector);
        market.refundWithProof(t, seller, p.blockNumber, p.header, p.key, p.nodes);
        market.release(t, seller);
    }

    function test_a_seller_who_mints_the_ticket_leaves_the_buyer_a_refund() public {
        uint256 t = _bought();
        _offer(t, buyer); // even with an offer to the buyer standing, which minting leaves stuck
        _mint(t, seller);
        assertEq(sale.offeredTo(t), buyer);
        vm.roll(vm.getBlockNumber() + market.DELIVERY_BLOCKS() + 1);
        uint256 before = buyer.balance;
        market.refund(t, seller);
        assertEq(buyer.balance, before + ASK);
    }

    function test_the_seller_calls_it_off_only_holding_the_ticket_with_no_offer_to_the_buyer() public {
        uint256 t = _bought();
        _offer(t, buyer);
        vm.prank(seller);
        vm.expectRevert(ArchiveTicketMarket.OfferedToBuyer.selector);
        market.cancel(t); // else the buyer could accept the standing offer after the refund
        _offer(t, address(0)); // take the offer back first
        uint256 before = buyer.balance;
        vm.prank(seller);
        market.cancel(t);
        assertEq(buyer.balance, before + ASK);
        // Holding it elsewhere: no cancel (the buyer has refundWithProof instead).
        uint256 t2 = _bought();
        _offer(t2, stranger);
        vm.prank(stranger, stranger);
        sale.acceptTicket(t2);
        vm.prank(seller);
        vm.expectRevert(ArchiveTicketMarket.NotWithSeller.selector);
        market.cancel(t2);
        // Minted with an offer stuck to the buyer: cancel works (the offer can never be accepted).
        uint256 t3 = _bought();
        _offer(t3, buyer);
        _mint(t3, seller);
        vm.prank(seller);
        market.cancel(t3);
    }

    function test_the_seller_can_call_it_off_and_refund_at_once() public {
        uint256 t = _bought();
        vm.prank(stranger);
        vm.expectRevert(ArchiveTicketMarket.NoDeal.selector);
        market.cancel(t);
        vm.prank(buyer);
        vm.expectRevert(ArchiveTicketMarket.NoDeal.selector);
        market.cancel(t);
        uint256 before = buyer.balance;
        vm.prank(seller);
        market.cancel(t);
        assertEq(buyer.balance, before + ASK);
        assertEq(address(market).balance, 0);
        vm.prank(seller);
        market.list(t, ASK, vm.getBlockTimestamp() + 1 days); // free to list again
    }

    // ───────────── the payment window (fifth review) ─────────────

    function test_a_seller_who_parks_the_ticket_cant_sell_it_late_at_the_old_price() public {
        uint256 t = _bought();
        uint256 opened = vm.getBlockNumber();
        // The seller parks it in another wallet (say behind a receipt the buyer can't prove): no refund, no cancel.
        _offer(t, stranger);
        vm.prank(stranger, stranger);
        sale.acceptTicket(t);
        vm.roll(opened + market.DELIVERY_BLOCKS() + 1);
        vm.expectRevert(ArchiveTicketMarket.NotWithSeller.selector);
        market.refund(t, seller);
        vm.prank(seller);
        vm.expectRevert(ArchiveTicketMarket.NotWithSeller.selector);
        market.cancel(t);
        // Past the payment window the parked ticket reaches the buyer after all, and can't earn the price.
        vm.roll(opened + market.PAY_BLOCKS() + 1);
        vm.prank(stranger, stranger);
        sale.transferTicket(t, buyer);
        vm.prank(buyer, buyer);
        sale.acceptTicket(t);
        vm.expectRevert(ArchiveTicketMarket.TooLate.selector);
        market.release(t, seller);
        assertEq(address(market).balance, ASK, "frozen: nobody gains");
    }

    function test_a_delivery_inside_the_window_is_paid_after_it_by_proof() public {
        uint256 t = _bought();
        uint256 opened = vm.getBlockNumber();
        vm.roll(opened + market.PAY_BLOCKS() - 5);
        uint256 deliveredIn = vm.getBlockNumber();
        Vm.Log[] memory logs = _deliver(t);
        vm.roll(opened + market.PAY_BLOCKS()); // the last block release() works
        market.release(t, seller);
        // (A second deal shows the proof path after the window.)
        uint256 t2 = _bought();
        uint256 opened2 = vm.getBlockNumber();
        vm.roll(opened2 + market.PAY_BLOCKS() - 5);
        deliveredIn = vm.getBlockNumber();
        logs = _deliver(t2);
        _moveOn(t2);
        vm.roll(opened2 + market.PAY_BLOCKS() + 50); // the window has closed; the delivery was inside it
        vm.expectRevert(ArchiveTicketMarket.TooLate.selector);
        market.release(t2, seller);
        Proof memory p = _proof(deliveredIn, logs, true);
        uint256 before = seller.balance;
        vm.prank(stranger);
        market.releaseWithProof(t2, seller, p.blockNumber, p.header, p.key, p.nodes);
        assertEq(seller.balance, before + ASK);
    }

    function test_a_delivery_after_the_window_earns_nothing_by_proof_either() public {
        uint256 t = _bought();
        uint256 opened = vm.getBlockNumber();
        vm.roll(opened + market.PAY_BLOCKS() + 1);
        uint256 deliveredIn = vm.getBlockNumber();
        Vm.Log[] memory logs = _deliver(t);
        _moveOn(t);
        vm.roll(deliveredIn + 1);
        Proof memory p = _proof(deliveredIn, logs, true);
        vm.expectRevert(ArchiveTicketMarket.BlockAfterWindow.selector);
        _releaseWith(t, p);
    }

    function test_a_seller_with_a_dead_deal_cant_list_that_ticket_again_but_others_can() public {
        uint256 t = _bought();
        _offer(t, stranger);
        vm.prank(stranger, stranger);
        sale.acceptTicket(t);
        // The seller's deal is stuck (the ticket left it); the new holder lists and sells as usual.
        vm.prank(stranger);
        market.list(t, ASK, vm.getBlockTimestamp() + 1 days);
        vm.deal(buyer2, 1 ether);
        vm.prank(buyer2, buyer2);
        market.buy{value: ASK}(t);
        (address b2,,) = market.deals(t, stranger);
        assertEq(b2, buyer2);
        (address b1,,) = market.deals(t, seller);
        assertEq(b1, buyer, "the first deal is untouched");
    }

    // ───────────── payouts ─────────────

    function test_a_wallet_that_refuses_eth_is_paid_anyway() public {
        uint256 t = _bought();
        _deliver(t);
        vm.etch(seller, address(new RefusesEth()).code); // e.g. a 7702 delegation that reverts on receive
        uint256 before = seller.balance;
        market.release(t, seller);
        assertEq(seller.balance, before + ASK);
    }

    function test_a_reentrant_receiver_is_paid_once() public {
        uint256 t = _bought();
        _deliver(t);
        vm.etch(seller, address(new Greedy()).code);
        Greedy(payable(seller)).arm(market, t);
        vm.deal(address(market), address(market).balance + 1 ether); // others' money waiting here
        uint256 before = seller.balance;
        market.release(t, seller);
        assertEq(seller.balance, before + ASK, "paid once");
        assertEq(address(market).balance, 1 ether, "nothing else taken");
        (address b,,) = market.deals(t, seller);
        assertEq(b, address(0));
    }

    function test_a_refund_to_a_wallet_that_refuses_eth_arrives_anyway() public {
        uint256 t = _bought();
        vm.etch(buyer, address(new RefusesEth()).code);
        uint256 before = buyer.balance;
        vm.prank(seller);
        market.cancel(t);
        assertEq(buyer.balance, before + ASK);
    }
}
