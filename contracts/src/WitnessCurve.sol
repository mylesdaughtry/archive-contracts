// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ICdpController, CdpLeg} from "tacit/ConfidentialPool.sol";
import {MerkleProofLib} from "solady/utils/MerkleProofLib.sol";

/// @title  WitnessCurve — WITNESS (WIT)
/// @notice A confidential, Tacit-native token in the Archive family. Our own immutable controller;
///         the pool supplies the rails. WIT is this controller's own derived pool asset
///         (`keccak("tacit-cdp-debt-v1" ‖ this)`), so this contract is its ONLY minter.
///
///         UNITS. WIT is 8-decimal (the Bitcoin model): 21,000,000 WIT = 21_000_000e8 = 2.1e15 raw
///         units. This matters: a sentinel-2 mint carries the amount as a u64 in the pool's proof
///         (OP_SURPLUS_DRAW reads `amount: u64`), so every value this contract authorizes MUST fit in
///         u64 (< 2^64 ≈ 1.8446e19). 2.1e15 fits with headroom; an 18-decimal supply (2.1e25) would
///         not, and would be permanently unmintable. The constructor and claims reject anything > u64.
///
///         Design (contracts/WITNESS-SPEC.md, rev 2 — AMM-native):
///         - 21,000,000 hard cap, enforced here. minted ≤ HARD_CAP always.
///         - The MARKET is a confidential WIT/cETH AMM pool (constant-product = the bonding curve).
///           The pool custodies the ETH; this contract never does.
///         - This contract mints WIT under the cap, to destinations it authorizes, for two purposes:
///           the launch SEED (minted to the artist, who seeds the AMM) and the backing-WEIGHTED
///           AIRDROP (claimed by the backing wallets, released as a DRIP — rising tranches the artist
///           unlocks as published FDV milestones are hit).
///         - No sells/positions/liquidations here: WIT is sold on the AMM, not redeemed here.
///
///         SUPPLY & FAIRNESS — what the CONTRACT enforces (ironclad):
///         - No owner, no admin, no pause, no rescue. There is NO mint() anyone can call. WIT is minted
///           ONLY by the pool via onCdpMint, only against a pre-authorization this contract set.
///         - The ONLY two authorizers of supply are authorizeSeed (one-time, exactly SEED_AMOUNT) and
///           claimAirdrop (amounts proven against AIRDROP_ROOT, capped at AIRDROP_TOTAL). Nothing else.
///         - minted is public + monotonic + capped; every mint emits Minted. seedAmount + airdropTotal
///           is checked ≤ HARD_CAP at deploy, so supply is fully accounted for.
///
///         What the contract does NOT enforce — these are the ARTIST'S COMMITMENTS, verifiable on-chain
///         once done, not guarantees in code (see WITNESS-SPEC.md §11):
///         - That the SEED is paired 100% into the public WIT/cETH pool and the LP time-locked. The
///           contract mints the seed to a note the artist controls; pairing + locking are pool-native
///           steps the artist performs afterward.
///         - The drip schedule (which FDV unlocks which tranche). advanceAirdrop is artist-only with no
///           on-chain schedule; if the artist never advances it, the airdrop stays locked.
///
/// @dev    Mints use the sentinel-2 path: the pool skips the position insert and the guest carries the
///         destination note LEAF in `rateSnapshot` (keccak(assetId, Cx, Cy, owner)); the guest proves
///         that leaf opens to exactly `debtValue` (a u64). We bind every mint to a pre-authorization
///         keyed by that leaf, so a mint can land only where an authorized action named it.
contract WitnessCurve is ICdpController {
    // ───────────────────────── immutables / config ─────────────────────────

    /// @notice The Tacit ConfidentialPool. The only address allowed to call the hooks.
    address public immutable POOL;

    /// @notice Launch + airdrop authorizer and seed recipient (artist/treasury).
    address public immutable ARTIST;

    /// @notice Backing-weighted airdrop merkle root. Leaf = keccak(bytes.concat(keccak(abi.encode(wallet, allocation)))).
    bytes32 public immutable AIRDROP_ROOT;

    uint256 public constant HARD_CAP = 21_000_000e8; // 2.1e15 raw units (8 decimals); < type(uint64).max

    /// @notice WIT minted once to seed the AMM (≤ type(uint64).max).
    uint256 public immutable SEED_AMOUNT;

    /// @notice Sum of all airdrop allocations committed by AIRDROP_ROOT (≤ type(uint64).max). Claims
    ///         in aggregate can never exceed this; SEED_AMOUNT + AIRDROP_TOTAL ≤ HARD_CAP.
    uint256 public immutable AIRDROP_TOTAL;

    bytes32 internal constant SENTINEL_SURPLUS = bytes32(uint256(2)); // dest-bound mint path
    uint256 internal constant U64_MAX = type(uint64).max; // a sentinel-2 mint amount is a u64 in the pool

    // ───────────────────────── state ─────────────────────────

    uint256 public minted; // total WIT minted; every path keeps this ≤ HARD_CAP
    bool public seeded; // the one-time seed authorization has been issued
    bytes32 public seedDest; // the seed's destination leaf (re-bindable until it is minted)
    uint256 public unlockedBps; // airdrop drip: bps of each allocation currently claimable (0..10000), monotonic up
    uint256 public airdropAuthorized; // running sum of authorized claim amounts; ≤ AIRDROP_TOTAL
    mapping(address => uint256) public claimed; // airdrop: cumulative WIT authorized to this wallet
    mapping(bytes32 => uint256) public pendingMint; // destLeaf => exact WIT amount authorized to mint there
    mapping(bytes32 => bool) public usedDest; // destLeaf ever authorized — permanent, never reusable

    // ───────────────────────── errors / events ─────────────────────────

    error OnlyPool();
    error OnlyArtist();
    error ZeroAmount();
    error AboveU64();
    error HardCapExceeded();
    error AlreadySeeded();
    error NotSeeded();
    error SeedAlreadyMinted();
    error NothingToClaim();
    error AmountMismatch();
    error AirdropExhausted();
    error BadBps();
    error BadProof();
    error SlotOccupied();
    error WrongSentinel();
    error Unauthorized();
    error PoolRetired();
    error NoSells();
    error NoTopups();
    error NotLiquidatable();

    event SeedAuthorized(uint256 amount, bytes32 destLeaf);
    event SeedReauthorized(bytes32 oldLeaf, bytes32 newLeaf);
    event ClaimAuthorized(address indexed wallet, uint256 amount, bytes32 destLeaf);
    event AirdropAdvanced(uint256 unlockedBps);
    event Minted(bytes32 indexed destLeaf, uint256 amount, uint256 totalMinted);

    // ───────────────────────── construction ─────────────────────────

    constructor(address pool, address artist, bytes32 airdropRoot, uint256 seedAmount, uint256 airdropTotal) {
        if (pool == address(0) || artist == address(0)) revert ZeroAmount();
        if (seedAmount == 0) revert ZeroAmount();
        if (seedAmount > U64_MAX || airdropTotal > U64_MAX) revert AboveU64();
        if (seedAmount + airdropTotal > HARD_CAP) revert HardCapExceeded();
        POOL = pool;
        ARTIST = artist;
        AIRDROP_ROOT = airdropRoot;
        SEED_AMOUNT = seedAmount;
        AIRDROP_TOTAL = airdropTotal;
    }

    modifier onlyPool() {
        if (msg.sender != POOL) revert OnlyPool();
        _;
    }

    modifier onlyArtist() {
        if (msg.sender != ARTIST) revert OnlyArtist();
        _;
    }

    /// @dev Revert entitlement-consuming calls once the pool generation is retired (a retired pool bars
    ///      sentinel-2 mints, so the authorization could never be minted). Fail-open if the pool has no
    ///      successor() function, so a pool without the generation primitive is not bricked.
    modifier poolLive() {
        (bool ok, bytes memory ret) = POOL.staticcall(abi.encodeWithSignature("successor()"));
        if (ok && ret.length >= 32 && abi.decode(ret, (address)) != address(0)) revert PoolRetired();
        _;
    }

    // ───────────────────────── identity / views ─────────────────────────

    /// @notice This controller's own pool asset id — the WIT token. We are its only minter.
    function assetId() public view returns (bytes32) {
        return keccak256(abi.encodePacked("tacit-cdp-debt-v1", address(this)));
    }

    /// @notice WIT left unminted under the hard cap.
    function remainingCap() external view returns (uint256) {
        return HARD_CAP - minted;
    }

    // ───────────────────────── seed (off the pool) ─────────────────────────

    /// @notice One-time: authorize the launch seed to be minted to `destLeaf` (the artist's note leaf),
    ///         which the artist then pairs with cETH to seed the WIT/cETH AMM pool.
    /// @param  destLeaf the destination note LEAF keccak(assetId(), Cx, Cy, owner) that opens to exactly
    ///         SEED_AMOUNT. Use reauthorizeSeed to correct it while it is still unminted.
    function authorizeSeed(bytes32 destLeaf) external onlyArtist poolLive {
        if (seeded) revert AlreadySeeded();
        if (destLeaf == bytes32(0)) revert ZeroAmount();
        if (usedDest[destLeaf]) revert SlotOccupied();
        seeded = true;
        seedDest = destLeaf;
        usedDest[destLeaf] = true;
        pendingMint[destLeaf] = SEED_AMOUNT;
        emit SeedAuthorized(SEED_AMOUNT, destLeaf);
    }

    /// @notice Re-bind the still-unminted seed to a fresh note leaf (fixes a mistyped or unprovable seed
    ///         destination). Artist-only. The old leaf is retired for good and can never be reused.
    function reauthorizeSeed(bytes32 newLeaf) external onlyArtist poolLive {
        if (!seeded) revert NotSeeded();
        bytes32 old = seedDest;
        if (pendingMint[old] != SEED_AMOUNT) revert SeedAlreadyMinted();
        if (newLeaf == bytes32(0)) revert ZeroAmount();
        if (usedDest[newLeaf]) revert SlotOccupied();
        pendingMint[old] = 0; // usedDest[old] stays true — no reuse
        seedDest = newLeaf;
        usedDest[newLeaf] = true;
        pendingMint[newLeaf] = SEED_AMOUNT;
        emit SeedReauthorized(old, newLeaf);
    }

    // ───────────────────────── airdrop drip (off the pool) ─────────────────────────

    /// @notice Advance the airdrop drip. Raises the claimable fraction of every allocation monotonically
    ///         (basis points, up to 100%), as published FDV milestones are hit. Requires the seed to be
    ///         authorized first, so the seed destination is reserved before any claim can be made.
    function advanceAirdrop(uint256 newBps) external onlyArtist {
        if (!seeded) revert NotSeeded();
        if (newBps <= unlockedBps || newBps > 10_000) revert BadBps();
        unlockedBps = newBps;
        emit AirdropAdvanced(newBps);
    }

    /// @notice Claim a backing-weighted airdrop tranche. Prove membership of (msg.sender, allocation) in
    ///         AIRDROP_ROOT, then authorize a mint of exactly `amount` to `destLeaf`.
    /// @param  allocation the FULL leaf allocation (what the proof is over).
    /// @param  amount     exactly what the caller's destination note commits to — must be > 0 and ≤ the
    ///         currently-claimable remainder. The caller passes the amount (rather than the contract
    ///         deriving it) so that an advanceAirdrop landing first cannot strand the note: the note is
    ///         always bound to the value it was built for. Claim the rest later with a fresh note.
    /// @param  destLeaf   a fresh destination note leaf (never previously authorized).
    function claimAirdrop(bytes32[] calldata proof, uint256 allocation, uint256 amount, bytes32 destLeaf)
        external
        poolLive
    {
        if (allocation == 0 || amount == 0 || destLeaf == bytes32(0)) revert ZeroAmount();
        bytes32 leaf = keccak256(bytes.concat(keccak256(abi.encode(msg.sender, allocation))));
        if (!MerkleProofLib.verifyCalldata(proof, AIRDROP_ROOT, leaf)) revert BadProof();
        if (usedDest[destLeaf]) revert SlotOccupied();
        uint256 unlocked = (allocation * unlockedBps) / 10_000;
        uint256 taken = claimed[msg.sender];
        if (unlocked <= taken) revert NothingToClaim(); // underflow-safe; also covers unlockedBps == 0
        if (amount > unlocked - taken) revert AmountMismatch(); // may claim ≤ the unlocked remainder
        if (airdropAuthorized + amount > AIRDROP_TOTAL) revert AirdropExhausted();
        claimed[msg.sender] = taken + amount;
        airdropAuthorized += amount;
        usedDest[destLeaf] = true;
        pendingMint[destLeaf] = amount;
        emit ClaimAuthorized(msg.sender, amount, destLeaf);
    }

    // ───────────────────────── CDP hooks ─────────────────────────

    /// @inheritdoc ICdpController
    /// @dev Accept ONLY a sentinel-2 dest-bound mint that matches a pending authorization. The guest
    ///      carries the destination note leaf in `rateSnapshot` and proves it opens to `debtValue` (a
    ///      u64). We require an exact pending amount for it, enforce the cap, and consume it one-shot;
    ///      the destination stays in `usedDest` so it can never be authorized again.
    function onCdpMint(CdpLeg[] calldata, uint256 debtValue, bytes32 positionLeaf, uint256 rateSnapshot)
        external
        onlyPool
    {
        if (positionLeaf != SENTINEL_SURPLUS) revert WrongSentinel();
        if (debtValue == 0) revert ZeroAmount();
        bytes32 dest = bytes32(rateSnapshot);
        if (pendingMint[dest] != debtValue) revert Unauthorized();
        uint256 m = minted + debtValue;
        if (m > HARD_CAP) revert HardCapExceeded();
        delete pendingMint[dest]; // usedDest[dest] stays true — never reusable
        minted = m;
        emit Minted(dest, debtValue, m);
    }

    /// @inheritdoc ICdpController
    /// @dev No redemption here — WIT is sold on the AMM, never closed against this contract.
    function onCdpClose(uint256, uint256, uint256, CdpLeg[] calldata, bytes32) external view onlyPool {
        revert NoSells();
    }

    /// @inheritdoc ICdpController
    function onCdpLiquidate(CdpLeg[] calldata, uint256, uint256, uint256, bytes32) external view onlyPool {
        revert NotLiquidatable();
    }

    /// @inheritdoc ICdpController
    function onCdpTopup(CdpLeg[] calldata, CdpLeg[] calldata, uint256, uint256, bytes32, bytes32)
        external
        view
        onlyPool
    {
        revert NoTopups();
    }
}
