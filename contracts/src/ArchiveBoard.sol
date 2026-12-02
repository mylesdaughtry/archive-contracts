// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

interface IArchiveSaleSize {
    function SIZE() external view returns (uint32);
}

/// @title ArchiveBoard
/// @notice A public notice board for one Archive series, where holders list pieces and buyers bid on numbers. Archive
///         owners are private (a piece is a note in Tacit's pool), so a buyer can't find who holds a piece to ask; this
///         is the public place where offers meet.
/// @dev    It holds nothing and checks almost nothing: it records who posted what about which number, as a log. No
///         ETH, no tokens, no storage, no owner. It can't move, block or delay anything, and trades never pass through
///         it (they settle in Tacit's pool). Every post is untrusted: the mint page verifies each one against the chain
///         before showing it (a seller's note is in the pool and unspent, a redeem key opens the piece's position, a
///         bid's funding note exists, deadlines) and ignores the rest. A `WITHDRAW` hides only posts by its own sender.
contract ArchiveBoard {
    error NotInSeries();
    error UnknownKind();
    error TooLong();

    /// @notice A piece's redeem (position) key, published so bids can be filled without handing it over.
    uint8 public constant KEY = 1;
    /// @notice A holder's offer to sell at a price until a deadline (the mint page's offer, as in a private link).
    uint8 public constant ASK = 2;
    /// @notice A buyer's countersigned answer to an ask, for its seller to settle.
    uint8 public constant REPLY = 3;
    /// @notice A buyer's funded, presigned standing bid, which a holder can fill with the buyer offline.
    uint8 public constant BID = 4;
    /// @notice Takes down earlier posts by the same sender (the data names them).
    uint8 public constant WITHDRAW = 5;
    /// @notice The largest payload a post may carry (an ask is ~1.4 KB, a bid ~1 KB).
    uint256 public constant MAX_DATA = 4096;

    /// @notice The series: its SIZE bounds the numbers posts can be about.
    address public immutable SALE;

    event Posted(uint32 indexed number, uint8 indexed kind, address indexed by, bytes data);

    constructor(address sale) {
        SALE = sale;
    }

    /// @notice Post `data` of `kind` about piece N° `number`.
    function post(uint32 number, uint8 kind, bytes calldata data) external {
        if (number == 0 || number > IArchiveSaleSize(SALE).SIZE()) revert NotInSeries();
        if (kind == 0 || kind > WITHDRAW) revert UnknownKind();
        if (data.length > MAX_DATA) revert TooLong();
        emit Posted(number, kind, msg.sender, data);
    }
}
