// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ICdpController, CdpLeg} from "tacit/ConfidentialPool.sol";
import {Base64} from "solady/utils/Base64.sol";
import {LibString} from "solady/utils/LibString.sol";

/// @title ShieldedEdition
/// @notice A privately-owned NFT (1-of-1 or a fixed edition) that lives inside Tacit's ConfidentialPool.
///
///         Tacit lets any deployed contract act as a "CDP controller". The pool gives each controller its own
///         private asset, id = keccak256("tacit-cdp-debt-v1" ‖ controller), and calls the controller on every
///         mint, close, liquidation and top-up of a position in that asset. The controller can only accept
///         (return) or deny (revert). This contract uses that hook as an NFT mint:
///
///           - Mint   = open a position: lock collateral notes, receive `units` of this edition as private notes.
///           - Hold   = an ordinary shielded note. Owner, transfers and trade prices stay hidden in the pool.
///           - Redeem = close the position: burn the edition units, get the locked collateral back.
///
///         What stays public (by Tacit's design): this contract, the art, every mint's unit count and
///         collateral, every redeem's collateral. What stays private: who holds a unit and every move after mint.
///
///         Units are never cut below 1 in-system unit, so a 1-of-1 cannot be split. Units cannot leave the pool:
///         only ERC20s registered with the pool can be withdrawn, and a controller asset is not one.
contract ShieldedEdition is ICdpController {
    using LibString for uint256;

    // ───────────── errors ─────────────
    error OnlyPool();
    error SoldOut();
    error BadCollateral();
    error ZeroUnits();
    error SentinelNotAllowed();
    error NotRedeemable();
    error BadRepay();
    error UnknownPosition();
    error MinterOnly();
    error NotLiquidatable();
    error NoTopups();

    // ───────────── events ─────────────
    event Minted(bytes32 indexed positionLeaf, uint256 units, uint256 collateral, uint256 totalMinted);
    event Redeemed(bytes32 indexed positionNullifier, uint256 units, uint256 collateral);

    // ───────────── config (fixed at deploy) ─────────────
    /// @notice Tacit's ConfidentialPool, the only caller of the controller hooks.
    address public immutable POOL;
    /// @notice The artist / deployer. Used only for display, and for the optional minter gate below.
    address public immutable ARTIST;
    /// @notice Total units that can ever exist. 1 = a 1-of-1. Redeemed units are not re-mintable.
    uint64 public immutable MAX_SUPPLY;
    /// @notice The pool asset id mints must lock as collateral (e.g. cETH, TAC). bytes32(0) = no collateral (free mint).
    bytes32 public immutable COLLATERAL_ASSET;
    /// @notice Minimum collateral per unit, in the pool's in-system units (8 decimals for ETH/TAC).
    uint256 public immutable COLLATERAL_PER_UNIT;
    /// @notice Seconds after mint during which a position may be redeemed. 0 = redeemable forever.
    uint64 public immutable REDEEM_WINDOW;
    /// @notice If set, only a settle submitted by this EOA (tx.origin) may mint. See the note on `onCdpMint`.
    address public immutable MINTER;

    string public name;
    string public description;
    /// @dev Raw SVG markup. Stored on-chain; served base64-encoded by `tokenURI`.
    string internal _svg;

    // ───────────── state ─────────────
    uint256 public totalMinted;
    uint256 public totalRedeemed;
    /// @notice mint timestamp keyed by the position nullifier the pool will publish when the position closes.
    mapping(bytes32 => uint64) public mintedAt;

    constructor(
        address pool,
        address artist,
        uint64 maxSupply,
        bytes32 collateralAsset,
        uint256 collateralPerUnit,
        uint64 redeemWindow,
        address minter,
        string memory name_,
        string memory description_,
        string memory svg_
    ) {
        if (maxSupply == 0) revert ZeroUnits();
        // A collateral asset needs a positive price, and a zero asset means "no collateral" (price ignored).
        if (collateralAsset != bytes32(0) && collateralPerUnit == 0) revert BadCollateral();
        POOL = pool;
        ARTIST = artist;
        MAX_SUPPLY = maxSupply;
        COLLATERAL_ASSET = collateralAsset;
        COLLATERAL_PER_UNIT = collateralPerUnit;
        REDEEM_WINDOW = redeemWindow;
        MINTER = minter;
        name = name_;
        description = description_;
        _svg = svg_;
    }

    modifier onlyPool() {
        if (msg.sender != POOL) revert OnlyPool();
        _;
    }

    // ───────────── views ─────────────

    /// @notice This edition's private asset id inside the pool (derived by the pool, not chosen here).
    function assetId() public view returns (bytes32) {
        return keccak256(abi.encodePacked("tacit-cdp-debt-v1", address(this)));
    }

    /// @notice The nullifier the pool publishes when the position with `positionLeaf` is closed.
    function positionNullifier(bytes32 positionLeaf) public pure returns (bytes32) {
        return keccak256(abi.encodePacked("tacit-cdp-position-v1", positionLeaf, "spent"));
    }

    function outstanding() external view returns (uint256) {
        return totalMinted - totalRedeemed;
    }

    function svg() external view returns (string memory) {
        return _svg;
    }

    /// @notice ERC-721-style metadata JSON for the whole edition (every unit shows the same art).
    function tokenURI() public view virtual returns (string memory) {
        string memory json = string.concat(
            '{"name":"',
            LibString.escapeJSON(name),
            '","description":"',
            LibString.escapeJSON(description),
            '","image":"data:image/svg+xml;base64,',
            Base64.encode(bytes(_svg)),
            '","attributes":[{"trait_type":"Supply","value":',
            uint256(MAX_SUPPLY).toString(),
            '},{"trait_type":"Ownership","value":"Shielded (Tacit)"}]}'
        );
        return string.concat("data:application/json;base64,", Base64.encode(bytes(json)));
    }

    // ───────────── pool hooks ─────────────

    /// @notice Called by the pool when a settle opens a position (or pays out) in this edition's asset.
    /// @dev    The pool passes the collateral basket and unit count but NOT the recipient, so this contract cannot
    ///         choose who receives the mint. `MINTER` (optional) is a tx.origin check: it holds only when that EOA
    ///         submits the settle itself (self-relay), and blocks relayed mints entirely. Leave it zero for an
    ///         open mint.
    function onCdpMint(CdpLeg[] calldata legs, uint256 debtValue, bytes32 positionLeaf, uint256)
        external
        virtual
        onlyPool
    {
        // Sentinels 1 (farm receipt) and 2 (surplus draw) are other controller modes; refuse them.
        if (positionLeaf == bytes32(uint256(1)) || positionLeaf == bytes32(uint256(2))) revert SentinelNotAllowed();
        if (debtValue == 0) revert ZeroUnits();
        if (MINTER != address(0) && tx.origin != MINTER) revert MinterOnly();

        uint256 minted = totalMinted + debtValue;
        if (minted > MAX_SUPPLY) revert SoldOut();

        uint256 collateral;
        if (COLLATERAL_ASSET == bytes32(0)) {
            // Free edition: allowed as a payout (no basket, positionLeaf 0) or a position with any basket.
        } else {
            // Exactly one leg, in the configured asset, worth at least the price for every unit minted.
            if (legs.length != 1 || legs[0].asset != COLLATERAL_ASSET) revert BadCollateral();
            collateral = legs[0].value;
            if (collateral < COLLATERAL_PER_UNIT * debtValue) revert BadCollateral();
        }

        totalMinted = minted;
        // A real position (leaf > 2) can be redeemed later; record when, keyed by its future nullifier.
        if (uint256(positionLeaf) > 2) mintedAt[positionNullifier(positionLeaf)] = uint64(block.timestamp);
        emit Minted(positionLeaf, debtValue, collateral, minted);
        _afterMint(positionLeaf, debtValue, collateral);
    }

    /// @dev Extension point: runs after every accepted mint. `collateral` is the locked leg's value (0 if none).
    function _afterMint(bytes32 positionLeaf, uint256 units, uint256 collateral) internal virtual {}

    /// @dev Extension point: runs before a redeem is accepted (`mintedAtTime` = when that position was minted); revert to refuse it.
    function _beforeRedeem(bytes32 nullifier, uint64 mintedAtTime) internal virtual {}

    /// @dev Extension point: runs after every accepted redeem.
    function _afterRedeem(bytes32 nullifier, uint256 units) internal virtual {}

    /// @notice Called by the pool when a position is closed: the holder burned the units and gets the collateral back.
    /// @dev    The pool's guest already proved the units burned equal the position's unit count and that the
    ///         position owner signed. Tacit intends a voluntary close to need no controller veto; reverting here
    ///         does block it, so a REDEEM_WINDOW > 0 makes the collateral permanent backing once the window ends.
    function onCdpClose(uint256 principal, uint256 repaid, uint256, CdpLeg[] calldata legs, bytes32 nullifier)
        external
        virtual
        onlyPool
    {
        if (principal == 0) revert ZeroUnits(); // zero-debt closes are farm unbonds, never ours
        if (repaid != principal) revert BadRepay();
        uint64 t = mintedAt[nullifier];
        if (t == 0) revert UnknownPosition();
        if (REDEEM_WINDOW != 0 && block.timestamp > uint256(t) + REDEEM_WINDOW) revert NotRedeemable();
        _beforeRedeem(nullifier, t);
        delete mintedAt[nullifier];
        totalRedeemed += principal;
        emit Redeemed(nullifier, principal, legs.length == 0 ? 0 : legs[0].value);
        _afterRedeem(nullifier, principal);
    }

    /// @notice Editions are never liquidated: the collateral is the holder's backing, not a loan.
    function onCdpLiquidate(CdpLeg[] calldata, uint256, uint256, uint256, bytes32) external view onlyPool {
        revert NotLiquidatable();
    }

    /// @notice No top-ups: a position's collateral is fixed at mint.
    function onCdpTopup(CdpLeg[] calldata, CdpLeg[] calldata, uint256, uint256, bytes32, bytes32)
        external
        view
        onlyPool
    {
        revert NoTopups();
    }
}
