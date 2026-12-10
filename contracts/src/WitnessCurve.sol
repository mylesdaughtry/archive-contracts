// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ICdpController, CdpLeg} from "tacit/ConfidentialPool.sol";
import {MerkleProofLib} from "solady/utils/MerkleProofLib.sol";

/// @title  WitnessCurve — WITNESS (WIT)
/// @notice A confidential, Tacit-native token in the Archive family. Our own immutable
///         controller; the pool supplies the rails. WIT is this controller's own derived pool
///         asset (`keccak("tacit-cdp-debt-v1" ‖ this)`), so this contract is its ONLY minter.
///
///         Design (contracts/WITNESS-SPEC.md, rev 2 — AMM-native):
///         - 21,000,000 hard cap, enforced here.
///         - The MARKET is a confidential WIT/cETH AMM pool (constant-product = the bonding
///           curve). The pool custodies the ETH; this contract never does. Trading, price, and
///           the floor all live in the pool, NOT here.
///         - This contract does exactly one job: mint WIT under a hard cap, to destinations it
///           authorizes, for two purposes — the launch SEED (minted to the artist, who seeds the
///           AMM) and the backing-WEIGHTED AIRDROP (claimed by the 126 still-backing wallets, released
///           as a DRIP — rising tranches the artist unlocks as published FDV milestones are hit — so
///           the 15% is never claimed and dumped into a thin pool in one cliff).
///         - No sells/positions/liquidations here: WIT is sold on the AMM, not redeemed here.
///
///         Supply & fairness — every unit accounted for, all public:
///         - No owner, no admin, no pause, no rescue. There is NO mint() anyone can call. WIT is
///           minted ONLY by the pool via onCdpMint, and only against a pre-authorization this
///           contract set. The ARTIST address cannot mint arbitrary WIT.
///         - The ONLY two authorizers of supply are authorizeSeed (one-time, exactly SEED_AMOUNT,
///           the AMM launch liquidity) and claimAirdrop (exactly the amounts committed in
///           AIRDROP_ROOT, to the backing wallets). Nothing else can create WIT.
///         - No team allocation: the SEED (= HARD_CAP − airdrop, ~85%) is paired 100% into the
///           public WIT/cETH pool as launch liquidity, with the LP time-locked (6 months, relockable)
///           so it cannot be pulled; the artist keeps none of it (verifiable on-chain once seeded).
///         - No hidden supply: `minted` is public and monotonic, every mint emits Minted, and total
///           supply = SEED_AMOUNT + Σ(claimed allocations), which is exactly HARD_CAP (21,000,000)
///           when every backing wallet claims — ~85% in the public LP, ~15% to the backers, 0 to a team.
///
/// @dev    Mints use the sentinel-2 path: the pool skips the position insert and the guest carries
///         the destination note commitment in `rateSnapshot` (mirrors CollateralEngine). We bind
///         every mint to a pre-authorization keyed by that destination, so a mint can go only
///         where an authorized action (seed or claim) said it may — a claim can't be front-run or
///         stolen. The ONE open piece left for the fork pass is the AMM seed + fee-skim config,
///         which are pool-native launch steps performed with the minted WIT (not code here).
contract WitnessCurve is ICdpController {
    // ───────────────────────── immutables / config ─────────────────────────

    /// @notice The Tacit ConfidentialPool. The only address allowed to call the hooks.
    address public immutable POOL;

    /// @notice Launch + airdrop authorizer and seed recipient (artist/treasury).
    address public immutable ARTIST;

    /// @notice Backing-weighted airdrop merkle root. Leaf = keccak(bytes.concat(keccak(abi.encode(wallet, allocation)))).
    bytes32 public immutable AIRDROP_ROOT;

    uint256 public constant HARD_CAP = 21_000_000e18; // total WIT that can ever exist
    uint256 public immutable SEED_AMOUNT; // WIT minted to the artist to seed the AMM (≤ HARD_CAP)

    bytes32 internal constant SENTINEL_SURPLUS = bytes32(uint256(2)); // dest-bound mint path

    // ───────────────────────── state ─────────────────────────

    uint256 public minted; // total WIT minted; every path keeps this ≤ HARD_CAP
    bool public seeded; // the one-time seed authorization has been issued
    uint256 public unlockedBps; // airdrop drip: bps of each allocation currently claimable (0..10000), monotonic up
    mapping(address => uint256) public claimed; // airdrop: cumulative WIT already claimed per wallet
    mapping(bytes32 => uint256) public pendingMint; // destCommitment => exact WIT amount authorized to mint there

    // ───────────────────────── errors / events ─────────────────────────

    error OnlyPool();
    error OnlyArtist();
    error ZeroAmount();
    error HardCapExceeded();
    error AlreadySeeded();
    error NothingToClaim();
    error BadBps();
    error BadProof();
    error SlotOccupied();
    error WrongSentinel();
    error Unauthorized();
    error NoSells();
    error NoTopups();
    error NotLiquidatable();

    event SeedAuthorized(uint256 amount, bytes32 destCommitment);
    event ClaimAuthorized(address indexed wallet, uint256 allocation, bytes32 destCommitment);
    event Minted(bytes32 indexed destCommitment, uint256 amount, uint256 totalMinted);
    event AirdropAdvanced(uint256 unlockedBps);

    // ───────────────────────── construction ─────────────────────────

    constructor(address pool, address artist, bytes32 airdropRoot, uint256 seedAmount) {
        if (pool == address(0) || artist == address(0)) revert ZeroAmount();
        if (seedAmount == 0 || seedAmount > HARD_CAP) revert ZeroAmount();
        POOL = pool;
        ARTIST = artist;
        AIRDROP_ROOT = airdropRoot;
        SEED_AMOUNT = seedAmount;
    }

    modifier onlyPool() {
        if (msg.sender != POOL) revert OnlyPool();
        _;
    }

    // ───────────────────────── identity ─────────────────────────

    /// @notice This controller's own pool asset id — the WIT token. We are its only minter.
    function assetId() public view returns (bytes32) {
        return keccak256(abi.encodePacked("tacit-cdp-debt-v1", address(this)));
    }

    // ───────────────────────── authorizations (off the pool) ─────────────────────────

    /// @notice One-time: authorize the launch seed to be minted to `destCommitment` (the artist's
    ///         note), which the artist then pairs with cETH to seed the WIT/cETH AMM pool.
    /// @dev    Artist-only, once. The actual pair creation + fee-skim config are pool-native steps
    ///         performed afterward with the minted WIT (open mechanic for the fork pass).
    function authorizeSeed(bytes32 destCommitment) external {
        if (msg.sender != ARTIST) revert OnlyArtist();
        if (seeded) revert AlreadySeeded();
        if (destCommitment == bytes32(0)) revert ZeroAmount();
        // Guard BEFORE the one-shot `seeded` latch: if someone front-ran this dest (e.g. read it
        // from a pending tx and parked a claim there), revert without latching so the artist can
        // retry with a fresh note, rather than the seed being permanently bricked.
        if (pendingMint[destCommitment] != 0) revert SlotOccupied();
        seeded = true;
        pendingMint[destCommitment] = SEED_AMOUNT;
        emit SeedAuthorized(SEED_AMOUNT, destCommitment);
    }

    /// @notice Advance the airdrop drip. Raises the fraction of every allocation that is claimable
    ///         (basis points, monotonically up to 100%). The artist advances it as published FDV
    ///         milestones are hit, so the 15% releases in rising tranches as the token grows — never a
    ///         single cliff dumped into a thin pool. One-way: it can only go up. Allocations stay fixed
    ///         and proven by AIRDROP_ROOT; this only controls HOW MUCH of each is claimable so far.
    function advanceAirdrop(uint256 newBps) external {
        if (msg.sender != ARTIST) revert OnlyArtist();
        if (newBps <= unlockedBps || newBps > 10_000) revert BadBps();
        unlockedBps = newBps;
        emit AirdropAdvanced(newBps);
    }

    /// @notice Claim a backing-weighted airdrop. Prove membership of (msg.sender, allocation) in
    ///         AIRDROP_ROOT; this authorizes a mint of exactly `allocation` to `destCommitment`
    ///         (the claimant's fresh note). One claim per eligible wallet; binding the destination
    ///         here means nobody else can consume the authorization.
    /// @dev    Drip: a wallet can claim the currently-unlocked fraction of its full allocation, minus
    ///         what it has already taken. It claims each new tranche as the artist advances unlockedBps.
    function claimAirdrop(bytes32[] calldata proof, uint256 allocation, bytes32 destCommitment) external {
        if (allocation == 0 || destCommitment == bytes32(0)) revert ZeroAmount();
        bytes32 leaf = keccak256(bytes.concat(keccak256(abi.encode(msg.sender, allocation))));
        if (!MerkleProofLib.verifyCalldata(proof, AIRDROP_ROOT, leaf)) revert BadProof();
        // Currently claimable = unlocked fraction of the FULL allocation, less what this wallet already
        // took. unlockedBps only rises (advanceAirdrop), so `unlocked - claimed` never underflows.
        uint256 unlocked = (allocation * unlockedBps) / 10_000;
        uint256 claimable = unlocked - claimed[msg.sender];
        if (claimable == 0) revert NothingToClaim();
        // An occupied dest cannot be overwritten — stops a claim from clobbering the seed or another
        // pending claim. Each tranche uses a fresh dest note, so a collision just means retry.
        if (pendingMint[destCommitment] != 0) revert SlotOccupied();
        claimed[msg.sender] += claimable;
        pendingMint[destCommitment] = claimable;
        emit ClaimAuthorized(msg.sender, claimable, destCommitment);
    }

    // ───────────────────────── CDP hooks ─────────────────────────

    /// @inheritdoc ICdpController
    /// @dev Accept ONLY a sentinel-2 dest-bound mint that matches a pending authorization. The
    ///      guest carries the destination note commitment in `rateSnapshot`; we require an exact
    ///      pending amount for it, enforce the cap, and consume it one-shot. Everything else
    ///      (sentinels 0/1, real position leaves, unauthorized amounts) is refused, so the only
    ///      WIT that can ever exist is seed + claims, all ≤ HARD_CAP.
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
        delete pendingMint[dest];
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

    // ───────────────────────── views ─────────────────────────

    /// @notice WIT left unminted under the hard cap.
    function remainingCap() external view returns (uint256) {
        return HARD_CAP - minted;
    }
}
