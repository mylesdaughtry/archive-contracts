// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ERC20} from "solady/tokens/ERC20.sol";

/// @title ArchiveToken
/// @notice A plain public ERC-20 that every backed Archive mints for its collector, in the same transaction as the
///         piece. It is only a token: nothing backs it and nothing trades it until the artist decides to open a
///         pool for it (on Uniswap or anywhere else), using the liquidity reserve minted alongside.
///
///         - **Who gets it.** The wallet that submitted the mint (the ticket holder: the sale already makes that
///           wallet public, so the token adds no privacy leak). Later owners of the piece get nothing: the token is
///           a mint reward, not a claim on the piece.
///         - **How much.** `PER_MINIMUM` for a piece backed at its minimum, and more in proportion to extra backing,
///           counting up to `MAX_SHARES` LP shares. The cap is what stops "back 100 ETH, take the tokens, redeem
///           next block": tokens can't be taken back after a redeem, so backing past the cap earns no more.
///         - **The reserve.** For every token a collector gets, `RESERVE_BPS / 10,000` more is minted to `RESERVE`
///           (the artist), to pair with ETH if the artist ever opens a pool. If not, it just sits there.
///         - **Supply** grows only through mints, at most once per piece (the sale enforces it), and is fixed once the
///           series has sold out. There is no owner, no other mint path, no tax and no pause.
contract ArchiveToken is ERC20 {
    error OnlySale();
    error BadConfig();

    event Rewarded(address indexed minter, uint256 shares, uint256 amount, uint256 reserve);

    /// @notice The series' sale: the only caller of `reward`, once per minted piece.
    address public immutable SALE;
    /// @notice Where the liquidity reserve goes (the artist).
    address public immutable RESERVE;
    /// @notice Tokens (18 decimals) for a piece backed at exactly its minimum.
    uint256 public immutable PER_MINIMUM;
    /// @notice Backing above this many LP shares earns no more tokens.
    uint256 public immutable MAX_SHARES;
    /// @notice Extra minted to RESERVE per reward, in basis points of the collector's amount (2,500 = 25%).
    uint256 public immutable RESERVE_BPS;

    string internal _name;
    string internal _symbol;

    constructor(
        string memory name_,
        string memory symbol_,
        address sale,
        address reserve,
        uint256 perMinimum,
        uint256 maxShares,
        uint256 reserveBps
    ) {
        if (sale == address(0) || reserve == address(0) || perMinimum == 0 || maxShares == 0 || reserveBps > 10_000) {
            revert BadConfig();
        }
        _name = name_;
        _symbol = symbol_;
        SALE = sale;
        RESERVE = reserve;
        PER_MINIMUM = perMinimum;
        MAX_SHARES = maxShares;
        RESERVE_BPS = reserveBps;
    }

    function name() public view override returns (string memory) {
        return _name;
    }

    function symbol() public view override returns (string memory) {
        return _symbol;
    }

    /// @notice What a piece backed with `shares` LP shares mints, when its minimum is `minShares`: the collector's
    ///         amount and the reserve's.
    function quote(uint256 shares, uint256 minShares) public view returns (uint256 amount, uint256 reserve) {
        uint256 counted = shares < MAX_SHARES ? shares : MAX_SHARES;
        amount = PER_MINIMUM * counted / minShares;
        reserve = amount * RESERVE_BPS / 10_000;
    }

    /// @notice Called by the sale when a piece is minted with `shares` of backing (its minimum is `minShares`).
    function reward(address minter, uint256 shares, uint256 minShares) external {
        if (msg.sender != SALE) revert OnlySale();
        (uint256 amount, uint256 extra) = quote(shares, minShares);
        _mint(minter, amount);
        if (extra != 0) _mint(RESERVE, extra);
        emit Rewarded(minter, shares, amount, extra);
    }
}
