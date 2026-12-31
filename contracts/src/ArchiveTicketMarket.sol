// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {BlockHashLib} from "solady/utils/BlockHashLib.sol";
import {ReceiptProof} from "./ReceiptProof.sol";

/// @dev The parts of ArchiveSale this market reads.
interface IArchiveTickets {
    function ticket(uint256 i) external view returns (address holder, uint64 boughtAt, uint32 seed, bool minted);
    function offeredTo(uint256 ticket) external view returns (address);
}

/// @title ArchiveTicketMarket
/// @notice Sells unminted Archive tickets for ETH, with neither side able to take the other's share.
/// @dev    ArchiveSale moves a ticket only when its receiver accepts it from their own wallet, so no contract can hold
///         one in escrow. The buyer's ETH waits here instead. A deal is the buyer's ETH for one seller's ticket, keyed by
///         (ticket, seller), so a deal that can no longer close blocks only its own parties: its seller from listing or
///         buying that ticket here, its buyer from buying it again (one delivery can't settle two deals).
///         1. The holder lists a ticket at a price (`list`). A buyer pays exactly that (`buy`): the ETH stays here.
///         2. The seller offers the ticket to the buyer on the sale, and the buyer accepts it there.
///         3. The ETH goes to the seller once the buyer has the ticket, within `PAY_BLOCKS` of the purchase (~3 days):
///            `release` while the buyer holds it, or `releaseWithProof` on a receipt proof of the sale's own
///            TicketTransferred(ticket, seller, buyer) log from a block in that window (for a buyer who accepted it and
///            moved it on), unless the seller holds the ticket again.
///         4. The ETH goes back to the buyer if, a day after the purchase, the seller still holds the ticket with no
///            offer of it to the buyer standing (`refund`); on a receipt proof that the seller sent it to anyone else in
///            a block after the purchase's, with no offer to the buyer standing (`refundWithProof`); or when the seller
///            calls the deal off holding the ticket with no offer to the buyer standing (`cancel`).
///         A refund never rests on the absence of a proof. Whoever accepts a ticket writes that transaction's receipt,
///         and an EIP-7702 account can bloat it past what any transaction can prove (a few thousand logs), so each proof
///         pays only the party the transfer works against: a buyer who hides a delivery that way can't be refunded, and a
///         seller who hides a transfer elsewhere can be paid only for a delivery inside the payment window, not later at
///         the old price. Either leaves the ETH here for good. A proof must come within ~27 hours of its transfer
///         (BLOCKHASH, then EIP-2935's 8191-block history); the mint page builds and submits them.
///         The buyer's accept, not the seller's offer, is the delivery, and ArchiveSale's offers never expire: an offer
///         made in time but accepted after the payment window pays no one (the buyer has the ticket, the ETH stays here).
///         The market can't end an offer, nor tell a late accept of an old offer from a parked ticket's late delivery.
///         Nor can it order two events inside one block: a transfer elsewhere in the purchase's own block, behind the
///         buy, can't be proved for a refund. The ETH then stays here until the ticket reaches the buyer in the window,
///         comes back to the seller's address (`cancel`, or `refund` after `DELIVERY_BLOCKS`), or that address sends it
///         elsewhere in a later block (`refundWithProof`).
///         Rules for sellers, which the mint page follows: offer the ticket only to the buyer's own address, and move it
///         nowhere else while the deal is open (any transfer to another wallet, even one the buyer names or the seller's
///         own, or to its own address, lets the buyer take the ETH back); offer it only after the purchase and well
///         before `DELIVERY_BLOCKS` run out (an offer landing after a refund is the buyer's to accept); if the buyer
///         hasn't accepted by the end of the payment window, take the offer back (`transferTicket(ticket, address(0))`)
///         and `cancel`, in block openedAt + PAY_BLOCKS at the latest; after a transfer anywhere but to the buyer, offer
///         the ticket to the buyer only once the deal is closed (`refundWithProof` first: a buyer who gets it while the
///         deal is open can accept it, move it on and still take the refund). Rules for buyers: accept within the
///         payment window, and don't hand a received ticket back (the seller can then be paid by proof once it has
///         passed it on again).
///         No owner, no fee, no pause, no upgrade. Payouts are forced (a receiver that refuses ETH can't block them).
contract ArchiveTicketMarket {
    /// @notice The sale whose tickets this market trades.
    IArchiveTickets public immutable SALE;

    /// @notice ArchiveSale's log when a ticket changes hands: TicketTransferred(uint256 ticket, address from, address to).
    bytes32 public constant TICKET_TRANSFERRED = keccak256("TicketTransferred(uint256,address,address)");
    /// @notice Blocks the seller has to send the ticket after a purchase before the buyer can take the ETH back (~1 day).
    uint256 public constant DELIVERY_BLOCKS = 7200;
    /// @notice Blocks after a purchase within which a delivery can still earn the seller the price (~3 days).
    uint256 public constant PAY_BLOCKS = 21600;
    /// @notice The longest a listing stays open.
    uint256 public constant MAX_LISTING = 30 days;

    struct Ask {
        address seller;
        uint64 until; // timestamp
        uint128 price; // wei
    }

    struct Deal {
        address buyer;
        uint64 openedAt; // block of the purchase
        uint128 price; // wei, held here
    }

    /// @notice Each ticket's listing (seller 0 = none).
    mapping(uint256 ticket => Ask) public asks;
    /// @notice Each seller's open sale of a ticket (buyer 0 = none).
    mapping(uint256 ticket => mapping(address seller => Deal)) public deals;
    /// @notice Whether a wallet is the buyer in an open deal for a ticket (at most one at a time).
    mapping(uint256 ticket => mapping(address buyer => bool)) public buying;

    error NotHolder();
    error AlreadyMinted();
    error BadPrice();
    error BadTime();
    error NotListed();
    error ListingClosed();
    error WrongPayment();
    error OwnTicket();
    error NotAWallet();
    error OfferedElsewhere();
    error DealOpen();
    error NoDeal();
    error NotDelivered();
    error TooSoon();
    error TooLate();
    error NotWithSeller();
    error WithSeller();
    error HeldByBuyer();
    error OfferedToBuyer();
    error BlockBeforeDeal();
    error BlockAfterWindow();
    error NoTransfer();

    event Listed(uint256 indexed ticket, address indexed seller, uint256 price, uint256 until);
    event Unlisted(uint256 indexed ticket);
    event Bought(uint256 indexed ticket, address indexed buyer, address indexed seller, uint256 price);
    event Paid(uint256 indexed ticket, address indexed buyer, address indexed seller, uint256 price);
    event Refunded(uint256 indexed ticket, address indexed buyer, address indexed seller, uint256 price);
    event Cancelled(uint256 indexed ticket, address indexed buyer, address indexed seller, uint256 price);

    constructor(address sale) {
        SALE = IArchiveTickets(sale);
    }

    // ───────────── listing ─────────────

    /// @notice List an unminted ticket you hold at `price` wei, open until `until` (a timestamp, at most 30 days out).
    ///         Listing again replaces the price and time. Not while a sale of yours of this ticket is open.
    function list(uint256 ticket, uint256 price, uint256 until) external {
        (address holder,,, bool minted) = SALE.ticket(ticket);
        if (holder != msg.sender) revert NotHolder();
        if (minted) revert AlreadyMinted();
        if (price == 0 || price > type(uint128).max) revert BadPrice();
        if (until <= block.timestamp || until > block.timestamp + MAX_LISTING) revert BadTime();
        if (deals[ticket][msg.sender].buyer != address(0)) revert DealOpen();
        asks[ticket] = Ask(msg.sender, uint64(until), uint128(price));
        emit Listed(ticket, msg.sender, price, until);
    }

    /// @notice Take your listing down.
    function unlist(uint256 ticket) external {
        if (asks[ticket].seller != msg.sender) revert NotListed();
        delete asks[ticket];
        emit Unlisted(ticket);
    }

    // ───────────── buying ─────────────

    /// @notice Buy a listed ticket at its price, from your own wallet (only a wallet can accept a ticket and mint it).
    ///         The ETH stays here until the ticket reaches you, or comes back to you if it doesn't. Not while you are the
    ///         buyer or the seller in another open deal for this ticket: `release` pays whenever the buyer holds the
    ///         ticket, so one delivery would settle both.
    function buy(uint256 ticket) external payable {
        Ask memory a = asks[ticket];
        if (a.seller == address(0)) revert NotListed();
        if (block.timestamp > a.until) revert ListingClosed();
        if (msg.value != a.price) revert WrongPayment();
        if (msg.sender == a.seller) revert OwnTicket();
        if (msg.sender != tx.origin) revert NotAWallet();
        if (deals[ticket][a.seller].buyer != address(0)) revert DealOpen();
        if (buying[ticket][msg.sender] || deals[ticket][msg.sender].buyer != address(0)) revert DealOpen();
        (address holder,,, bool minted) = SALE.ticket(ticket);
        if (holder != a.seller) revert NotHolder(); // the listing outlived the seller's ticket
        if (minted) revert AlreadyMinted();
        address offered = SALE.offeredTo(ticket);
        if (offered != address(0) && offered != msg.sender) revert OfferedElsewhere();
        delete asks[ticket];
        deals[ticket][a.seller] = Deal(msg.sender, uint64(block.number), a.price);
        buying[ticket][msg.sender] = true;
        emit Bought(ticket, msg.sender, a.seller, a.price);
    }

    // ───────────── paying the seller ─────────────

    /// @notice Pay the seller: the buyer holds the ticket, within the payment window. Anyone can call it.
    function release(uint256 ticket, address seller) external {
        Deal memory d = _deal(ticket, seller);
        if (block.number > d.openedAt + PAY_BLOCKS) revert TooLate();
        (address holder,,,) = SALE.ticket(ticket);
        if (holder != d.buyer) revert NotDelivered();
        _close(ticket, seller, d, true);
    }

    /// @notice Pay the seller on proof that the sale moved the ticket from them to the buyer in block `blockNumber`, from
    ///         the purchase's block to the end of the payment window: that block's RLP header, a receipt's key in its
    ///         receipts trie (the RLP of its transaction's index) and the trie's nodes from the root down to that receipt.
    ///         Not while the seller holds the ticket again. Anyone can call it.
    function releaseWithProof(
        uint256 ticket,
        address seller,
        uint256 blockNumber,
        bytes calldata header,
        bytes calldata key,
        bytes[] calldata proof
    ) external {
        Deal memory d = _deal(ticket, seller);
        if (blockNumber < d.openedAt) revert BlockBeforeDeal();
        if (blockNumber > d.openedAt + PAY_BLOCKS) revert BlockAfterWindow();
        (address holder,,,) = SALE.ticket(ticket);
        if (holder == seller) revert WithSeller(); // handed back: the refund paths decide
        if (!_proves(ticket, seller, d.buyer, blockNumber, header, key, proof, false)) revert NoTransfer();
        _close(ticket, seller, d, true);
    }

    // ───────────── refunds ─────────────

    /// @notice The ETH back to the buyer: a day after the purchase, the seller still holds the ticket and hasn't got it
    ///         on offer to the buyer (accept it instead), or has minted it. Anyone can call it; the ETH goes to the buyer.
    function refund(uint256 ticket, address seller) external {
        Deal memory d = _deal(ticket, seller);
        if (block.number <= d.openedAt + DELIVERY_BLOCKS) revert TooSoon();
        (address holder,,, bool minted) = SALE.ticket(ticket);
        if (holder != seller) revert NotWithSeller();
        if (!minted && SALE.offeredTo(ticket) == d.buyer) revert OfferedToBuyer();
        _close(ticket, seller, d, false);
    }

    /// @notice The ETH back to the buyer on proof that the sale moved the ticket from the seller to a wallet other than
    ///         the buyer's in block `blockNumber`, after the purchase's block (same proof as `releaseWithProof`), while the
    ///         buyer doesn't hold it and it isn't on offer to the buyer (accept it instead). Anyone can call it; the ETH
    ///         goes to the buyer.
    function refundWithProof(
        uint256 ticket,
        address seller,
        uint256 blockNumber,
        bytes calldata header,
        bytes calldata key,
        bytes[] calldata proof
    ) external {
        Deal memory d = _deal(ticket, seller);
        // Strictly after the purchase's block: one earlier in that block may have come before the purchase.
        if (blockNumber <= d.openedAt) revert BlockBeforeDeal();
        (address holder,,, bool minted) = SALE.ticket(ticket);
        if (holder == d.buyer) revert HeldByBuyer();
        if (!minted && SALE.offeredTo(ticket) == d.buyer) revert OfferedToBuyer();
        if (!_proves(ticket, seller, d.buyer, blockNumber, header, key, proof, true)) revert NoTransfer();
        _close(ticket, seller, d, false);
    }

    /// @notice The seller calls the deal off, still holding the ticket with no offer of it to the buyer standing (take an
    ///         offer back first, so the buyer can't accept it after the refund): the buyer gets the ETH back at once.
    function cancel(uint256 ticket) external {
        Deal memory d = _deal(ticket, msg.sender);
        (address holder,,, bool minted) = SALE.ticket(ticket);
        if (holder != msg.sender) revert NotWithSeller();
        if (!minted && SALE.offeredTo(ticket) == d.buyer) revert OfferedToBuyer();
        delete deals[ticket][msg.sender];
        delete buying[ticket][d.buyer];
        emit Cancelled(ticket, d.buyer, msg.sender, d.price);
        SafeTransferLib.forceSafeTransferETH(d.buyer, d.price);
    }

    // ───────────── internals ─────────────

    function _deal(uint256 ticket, address seller) private view returns (Deal memory d) {
        d = deals[ticket][seller];
        if (d.buyer == address(0)) revert NoDeal();
    }

    /// @dev Whether block `blockNumber` (its header checked against the chain's hash for it) holds a successful receipt
    ///      with the sale's TicketTransferred(ticket, seller, to): `to` the buyer, or (with `elsewhere`) anyone but the
    ///      buyer. The caller bounds the block.
    function _proves(
        uint256 ticket,
        address seller,
        address buyer,
        uint256 blockNumber,
        bytes calldata header,
        bytes calldata key,
        bytes[] calldata proof,
        bool elsewhere
    ) private view returns (bool) {
        BlockHashLib.verifyBlock(header, blockNumber); // reverts unless it's that block's header, within the history
        bytes32 receiptsRoot = BlockHashLib.toShortHeader(header).receiptsRoot;
        bytes[] memory nodes = proof;
        bytes memory receipt = ReceiptProof.get(receiptsRoot, key, nodes);
        bytes32[] memory topics = new bytes32[](4);
        topics[0] = TICKET_TRANSFERRED;
        topics[1] = bytes32(ticket);
        topics[2] = bytes32(uint256(uint160(seller)));
        topics[3] = bytes32(uint256(uint160(buyer)));
        return ReceiptProof.hasLog(receipt, address(SALE), topics, elsewhere);
    }

    /// @dev Ends the deal, paying its ETH to the seller (`toSeller`: Paid) or back to the buyer (Refunded).
    function _close(uint256 ticket, address seller, Deal memory d, bool toSeller) private {
        delete deals[ticket][seller];
        delete buying[ticket][d.buyer];
        if (toSeller) emit Paid(ticket, d.buyer, seller, d.price);
        else emit Refunded(ticket, d.buyer, seller, d.price);
        SafeTransferLib.forceSafeTransferETH(toSeller ? seller : d.buyer, d.price);
    }
}
