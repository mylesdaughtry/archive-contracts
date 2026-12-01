// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ShieldedEdition} from "./ShieldedEdition.sol";
import {IArchiveRenderer} from "./ArchiveRenderer.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {Base64} from "solady/utils/Base64.sol";
import {LibString} from "solady/utils/LibString.sol";

/// @notice The sale that decides who may mint a piece, and hears about each mint (see ArchiveSale).
interface IArchiveSaleGate {
    function mayMint(address minter) external view returns (bool);
    function onPieceMinted(address minter, uint256 shares) external;
}

/// @notice The slice of ConfidentialPool this contract reads: a pool's public reserves and share total.
interface IPoolReserves {
    function pools(bytes32 poolId)
        external
        view
        returns (
            bool init,
            bytes32 assetA,
            bytes32 assetB,
            uint256 reserveA,
            uint256 reserveB,
            uint32 feeBps,
            uint256 totalShares
        );
}

/// @title ArchiveEdition
/// @notice A ShieldedEdition backed by liquidity. Each Archive is minted against LP-share notes of one Tacit AMM
///         pool (e.g. TAC/cETH). Swap fees stay in that pool's reserves, so the locked shares keep earning while
///         the piece exists, and whoever redeems gets back shares worth more than at mint.
///
///         The art grows from what the backing EARNED, not from price. For a constant-product pool,
///         `feeIndex = sqrt(reserveA · reserveB) / totalShares` rises only when value is left in the reserves
///         (swap fees, off-ratio donations). A price move that rebalances the reserves leaves it unchanged, and an
///         in-ratio add or remove scales both sides together, so it leaves it unchanged too.
///
///         At mint this contract records the index for the position. Any time later, anyone can read
///         `growthBps(position)` and `filesEarned(position)`: one file per `BPS_PER_FILE` of fee growth, plus the
///         seed file, up to `MAX_FILES`. The renderer draws that many files. Ownership stays hidden throughout.
///
///         The series is 512 of these, each a 1-of-1 (MAX_SUPPLY = 1) with its own SEED: the number that seeds its
///         archivist, so N° 058 always looks like N° 058. `tokenURI()` draws it live from (SEED, files(),
///         earnedBps()) through the shared RENDERER.
contract ArchiveEdition is ShieldedEdition {
    using LibString for uint256;

    error NotLpShares();
    error PoolNotLive();
    error NoSeed();
    error NotOneOfOne();
    error NotYourPiece();
    error HeldUntil(uint256 unlocksAt);
    error WindowEndsBeforeHold();

    uint256 internal constant ONE = 1e18;

    /// @notice The AMM pool whose LP shares back every Archive in this edition.
    bytes32 public immutable LP_POOL_ID;
    /// @notice Fee growth, in basis points of the backing, that earns one new file.
    uint256 public immutable BPS_PER_FILE;
    /// @notice The most files one Archive can hold (5 volumes × 20 files in the current art).
    uint256 public immutable MAX_FILES;
    /// @notice The piece's number and the seed of its archivist (N° 001–512 in the series). Never 0.
    uint32 public immutable SEED;
    /// @notice Draws the art from (seed, files, earnedBps). address(0) = serve the fixed deploy-time SVG instead.
    address public immutable RENDERER;
    /// @notice If set, the sale (ArchiveSale) that decides who may mint: only the holder of this piece's drawn ticket,
    ///         submitting the mint from their own wallet. address(0) = no sale gate.
    address public immutable SALE;
    /// @notice Seconds a piece's backing must stay in after mint before the piece can be redeemed (the series: 24 hours).
    ///         Backing big, taking the tokens and redeeming at once is not possible; nor is any redeem before then.
    uint64 public immutable MIN_HOLD;

    struct Position {
        uint256 mintIndex; // feeIndex at mint (1e18-scaled)
        uint256 shares; // LP shares locked
        uint64 mintedAt;
    }

    /// @notice keyed by the position nullifier (what the pool publishes when the position is redeemed).
    mapping(bytes32 => Position) public positions;
    bytes32[] internal _positionIds;

    event Backed(bytes32 indexed nullifier, uint256 shares, uint256 mintIndex);

    struct Config {
        uint64 maxSupply;
        uint256 sharesPerUnit;
        uint64 redeemWindow;
        address minter;
        bytes32 lpPoolId;
        uint256 bpsPerFile;
        uint256 maxFiles;
        uint32 seed;
        address sale;
        uint64 minHold; // seconds the backing must stay in after mint before the piece can be redeemed (0 = none)
    }

    constructor(
        address pool,
        address artist,
        address renderer,
        Config memory c,
        string memory name_,
        string memory description_,
        string memory svg_
    )
        ShieldedEdition(
            pool,
            artist,
            c.maxSupply,
            lpShareId(c.lpPoolId),
            c.sharesPerUnit,
            c.redeemWindow,
            c.minter,
            name_,
            description_,
            svg_
        )
    {
        if (c.bpsPerFile == 0 || c.maxFiles == 0) revert ZeroUnits();
        if (c.seed == 0) revert NoSeed();
        // A redeem window that closes before the hold ends would lock the backing forever: no moment passes both.
        if (c.redeemWindow != 0 && c.redeemWindow <= c.minHold) revert WindowEndsBeforeHold();
        LP_POOL_ID = c.lpPoolId;
        BPS_PER_FILE = c.bpsPerFile;
        MAX_FILES = c.maxFiles;
        SEED = c.seed;
        RENDERER = renderer;
        SALE = c.sale;
        MIN_HOLD = c.minHold;
    }

    /// @notice The pool's LP-share asset id, keccak256(poolId ‖ "lp") — the same derivation the pool and guest use.
    function lpShareId(bytes32 poolId) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(poolId, bytes2("lp")));
    }

    // ───────────── reading the pool ─────────────

    /// @notice sqrt(reserveA · reserveB) per share, 1e18-scaled. Rises with fees; flat under price moves.
    function feeIndex() public view returns (uint256) {
        (bool init,,, uint256 rA, uint256 rB,, uint256 s) = IPoolReserves(POOL).pools(LP_POOL_ID);
        if (!init || s == 0) revert PoolNotLive();
        return FixedPointMathLib.sqrt(rA * rB) * ONE / s;
    }

    /// @notice What `shares` LP shares are worth in each reserve asset right now (pool in-system units).
    function sharesValue(uint256 shares) public view returns (uint256 amountA, uint256 amountB) {
        (bool init,,, uint256 rA, uint256 rB,, uint256 s) = IPoolReserves(POOL).pools(LP_POOL_ID);
        if (!init || s == 0) revert PoolNotLive();
        amountA = rA * shares / s;
        amountB = rB * shares / s;
    }

    // ───────────── per-Archive views ─────────────

    function positionCount() external view returns (uint256) {
        return _positionIds.length;
    }

    function positionAt(uint256 i) external view returns (bytes32) {
        return _positionIds[i];
    }

    /// @notice Fee growth of a position's backing since mint, in basis points. 0 for an unknown or redeemed position.
    function growthBps(bytes32 nullifier) public view returns (uint256) {
        Position memory p = positions[nullifier];
        if (p.mintIndex == 0) return 0;
        uint256 now_ = feeIndex();
        if (now_ <= p.mintIndex) return 0;
        return (now_ - p.mintIndex) * 10_000 / p.mintIndex;
    }

    /// @notice Files the Archive holds: the seed file plus one per BPS_PER_FILE of fee growth, capped.
    ///         0 once redeemed (the archive is emptied).
    function filesEarned(bytes32 nullifier) public view returns (uint256) {
        if (positions[nullifier].mintIndex == 0) return 0;
        uint256 f = 1 + growthBps(nullifier) / BPS_PER_FILE;
        return f > MAX_FILES ? MAX_FILES : f;
    }

    /// @notice The backing now, and the part of it that is fees earned since mint (each in pool units).
    function backing(bytes32 nullifier)
        external
        view
        returns (uint256 amountA, uint256 amountB, uint256 earnedA, uint256 earnedB)
    {
        Position memory p = positions[nullifier];
        if (p.mintIndex == 0) return (0, 0, 0, 0);
        (amountA, amountB) = sharesValue(p.shares);
        uint256 now_ = feeIndex();
        if (now_ > p.mintIndex) {
            // Value scales with the index at a fixed price, so the earned slice is (1 − mintIndex/now) of it.
            earnedA = amountA * (now_ - p.mintIndex) / now_;
            earnedB = amountB * (now_ - p.mintIndex) / now_;
        }
    }

    // ───────────── 1-of-1 views (the series) ─────────────

    /// @notice The piece's position id (what the pool publishes when it is redeemed). 0 until it is minted.
    function position() public view returns (bytes32) {
        if (MAX_SUPPLY != 1) revert NotOneOfOne();
        return _positionIds.length == 0 ? bytes32(0) : _positionIds[0];
    }

    /// @notice Files the piece holds now: 0 before mint and after redeem, else 1 + one per BPS_PER_FILE earned.
    function files() public view returns (uint256) {
        return filesEarned(position());
    }

    /// @notice Fee growth of the piece's backing since mint, in basis points (0 before mint and after redeem).
    function earnedBps() public view returns (uint256) {
        return growthBps(position());
    }

    /// @notice Live metadata: the art drawn from (SEED, files(), earnedBps()), plus its state as attributes.
    ///         Editions (MAX_SUPPLY > 1) keep the parent's fixed metadata, since their units share one asset id.
    function tokenURI() public view override returns (string memory) {
        if (MAX_SUPPLY != 1) return super.tokenURI();
        uint256 f = files();
        uint256 g = earnedBps();
        string memory image = RENDERER == address(0) ? _svg : IArchiveRenderer(RENDERER).tokenSvg(SEED, f, g);
        string memory status = totalMinted == 0 ? "Unminted" : totalRedeemed != 0 ? "Redeemed" : "Held";
        uint256 vols = f / 20 > 5 ? 5 : f / 20;
        string memory json = string.concat(
            '{"name":"',
            LibString.escapeJSON(name),
            unicode" N° ",
            _n3(SEED),
            '","description":"',
            LibString.escapeJSON(description),
            '","image":"data:image/svg+xml;base64,',
            Base64.encode(bytes(image)),
            '","attributes":[{"trait_type":"Number","value":',
            uint256(SEED).toString(),
            '},{"trait_type":"Files","value":',
            f.toString(),
            '},{"trait_type":"Volumes bound","value":',
            vols.toString(),
            '},{"trait_type":"Earned (bps)","value":',
            g.toString(),
            '},{"trait_type":"Status","value":"',
            status,
            '"},{"trait_type":"Ownership","value":"Shielded (Tacit)"}]}'
        );
        return string.concat("data:application/json;base64,", Base64.encode(bytes(json)));
    }

    /// @dev Zero-padded to three digits, as the art prints it (N° 058).
    function _n3(uint32 n) internal pure returns (string memory) {
        string memory s = uint256(n).toString();
        if (n < 10) return string.concat("00", s);
        if (n < 100) return string.concat("0", s);
        return s;
    }

    // ───────────── hooks ─────────────

    function _afterMint(bytes32 positionLeaf, uint256, uint256 collateral) internal override {
        // The parent already checked: one leg, asset == this pool's LP-share id, enough shares per unit.
        if (uint256(positionLeaf) <= 2) revert NotLpShares(); // a backed Archive is always a real position
        // The pool doesn't say who receives the mint; the sale binds it to the ticket holder's own transaction.
        if (SALE != address(0)) {
            if (!IArchiveSaleGate(SALE).mayMint(tx.origin)) revert NotYourPiece();
            // The sale records the mint and, if the series has a token, mints the collector's reward.
            IArchiveSaleGate(SALE).onPieceMinted(tx.origin, collateral);
        }
        bytes32 nullifier = positionNullifier(positionLeaf);
        uint256 idx = feeIndex();
        positions[nullifier] = Position({mintIndex: idx, shares: collateral, mintedAt: uint64(block.timestamp)});
        _positionIds.push(nullifier);
        emit Backed(nullifier, collateral, idx);
    }

    function _beforeRedeem(bytes32, uint64 mintedAtTime) internal view override {
        uint256 unlocks = uint256(mintedAtTime) + MIN_HOLD;
        if (block.timestamp < unlocks) revert HeldUntil(unlocks);
    }

    /// @notice When the piece's backing can be taken out (0 before mint and after redeem).
    function unlocksAt() external view returns (uint256) {
        if (MAX_SUPPLY != 1) revert NotOneOfOne();
        if (_positionIds.length == 0) return 0;
        uint64 t = positions[_positionIds[0]].mintedAt;
        return t == 0 ? 0 : uint256(t) + MIN_HOLD;
    }

    function _afterRedeem(bytes32 nullifier, uint256) internal override {
        delete positions[nullifier];
    }
}
