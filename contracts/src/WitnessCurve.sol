// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {MerkleProofLib} from "solady/utils/MerkleProofLib.sol";
import {Witness} from "./Witness.sol";

/// @dev The slice of ConfidentialPool this distributor calls.
interface IConfidentialPool {
    /// Register a pool-minted canonical asset (requires token.MINTER() == this pool). Returns the
    /// pool asset id WIT trades under. This is the call that makes WIT a REGISTERED asset — the
    /// thing the confidential WIT/cETH AMM needs on both sides of the pair.
    function registerMinted(address canonicalErc20, string calldata name_, string calldata symbol_, uint8 tacitDecimals)
        external
        returns (bytes32 assetId);

    /// Escrow `amount` (underlying, 18-dec) of a pool-minted asset by BURNING it from the caller,
    /// and register a deposit bound to `commit` that the recipient settles into a confidential note.
    function wrap(bytes32 assetId, uint256 amount, bytes32 commit) external payable;
}

interface IWitnessToken {
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

/// @title  WitnessCurve — WITNESS (WIT) launch + airdrop distributor
/// @notice A confidential, Tacit-native meme in the Archive family. This immutable contract owns
///         the ENTIRE 21,000,000 WIT supply at deploy (a one-time premint of the capped `Witness`
///         ERC20 it deploys) and is the only thing that ever releases it, for exactly two purposes:
///         the launch SEED and a backing-weighted, dripped AIRDROP. WIT trades as a pool-minted
///         canonical asset (cUSD's own class) on the confidential WIT/cETH AMM — the pool supplies
///         the rails and custodies the ETH; this contract never custodies ETH.
///
///         UNITS. WIT is 8-decimal in-pool (the Bitcoin model): 21,000,000 WIT = 21_000_000e8 =
///         2.1e15 value units, which fits a u64 (a confidential value is carried as a u64 in the
///         pool's proofs). The public `Witness` ERC20 is 18-decimal (Tacit's ETH_DECIMALS), so
///         underlying = value * UNIT_SCALE (1e10). The constructor rejects a supply split that
///         does not fit u64 or does not sum to exactly the hard cap.
///
///         SUPPLY & FAIRNESS — what the CONTRACT enforces (ironclad):
///         - 21,000,000 hard cap, preminted once to this contract; `Witness` itself caps all
///           further (pool-only) mints. No owner, no admin, no pause, no rescue, no team mint.
///         - The ONLY two ways supply leaves this contract are authorizeSeed (one-time, exactly
///           SEED_AMOUNT, to the artist) and claimAirdrop (proven against AIRDROP_ROOT, capped at
///           AIRDROP_TOTAL in aggregate). Nothing else can move WIT out of here.
///         - SEED_AMOUNT + AIRDROP_TOTAL == HARD_CAP, checked at deploy. Every WIT is accounted
///           for: seed + airdrop, nothing stranded, nothing hidden.
///
///         What the contract does NOT enforce — the ARTIST'S COMMITMENTS, verifiable on-chain once
///         done, not guarantees in code (see WITNESS-SPEC.md §11):
///         - That the SEED is deployed as published. NOTE: this contract predates the backer sale, and the
///           seed is NO LONGER paired 100% into the pool. The sale sells part of it, the pool is paired at
///           2,000,000 WIT per raised ETH, and the remainder is timelocked. See DeployWitnessSale.s.sol,
///           which is authoritative; pairing 100% would open the pool below backer entry.
///           authorizeSeed hands the seed to the artist as the public token; pairing + locking are
///           pool-native steps the artist performs afterward.
///         - The drip schedule (which FDV unlocks which tranche). advanceAirdrop is artist-only with
///           no on-chain schedule; if the artist never advances it, the airdrop stays locked.
///
///         TRUST ASSUMPTION / LIFECYCLE — the pool's lineage steward (a Tacit role, not us) can
///         retire this pool generation (createNextGen sets successor()). POOL, ASSET_ID and the WIT
///         token's MINTER are all immutable and bound to the generation at deploy, so after a
///         retirement:
///         - WIT/cETH trading and LP ADDS revert PoolRetired (the market is exit-only); removals,
///           withdrawals and deposit consumption stay open, so nothing already in the pool is lost.
///         - WIT cannot be re-registered via registerMinted on the successor generation: MINTER
///           still returns the retired pool, so the successor would only accept WIT as an ordinary
///           escrowed ERC20, not the pool-minted canonical asset the design is built on.
///         - claimAirdrop keeps working (a pool-minted asset may still be wrapped in a retired
///           generation), so no in-flight claim is stranded — but a claimant then settles + unwraps
///           to public WIT rather than holding a tradeable private note.
///         The constructor REFUSES to deploy into an already-retired pool (successor() != 0). A
///         retirement AFTER deploy is a property of Tacit, documented rather than guarded here, since
///         reverting claims on retirement would itself be able to brick them. Migrating to a new
///         generation means a fresh deploy (a new token + asset id), a launch-time decision.
contract WitnessCurve {
    // ───────────────────────── immutables / config ─────────────────────────

    /// @notice The Tacit ConfidentialPool.
    address public immutable POOL;

    /// @notice Launch + airdrop authorizer and seed recipient (artist/treasury).
    address public immutable ARTIST;

    /// @notice Backing-weighted airdrop merkle root.
    ///         Leaf = keccak(bytes.concat(keccak(abi.encode(index, wallet, allocation)))); allocation in 8-dec
    ///         value units. The per-leaf `index` makes every entry a distinct hash, so one wallet may hold
    ///         several leaves (even with identical allocations) and each drips independently.
    bytes32 public immutable AIRDROP_ROOT;

    /// @notice The capped WIT ERC20 this contract deploys and premints to itself.
    Witness public immutable TOKEN;

    /// @notice WIT's registered pool asset id (from registerMinted). The id the WIT/cETH pair uses.
    bytes32 public immutable ASSET_ID;

    uint8 internal constant TACIT_DECIMALS = 8; // in-pool granularity (u64-safe)
    uint256 internal constant UNIT_SCALE = 1e10; // 10^(18-8): underlying = value * UNIT_SCALE
    uint256 public constant HARD_CAP = 21_000_000e8; // 2.1e15 value units; < type(uint64).max
    uint256 internal constant U64_MAX = type(uint64).max;

    /// @notice WIT released once to seed the AMM (8-dec value units; ≤ u64).
    uint256 public immutable SEED_AMOUNT;

    /// @notice Sum of all airdrop allocations committed by AIRDROP_ROOT (8-dec value units; ≤ u64).
    uint256 public immutable AIRDROP_TOTAL;

    // ───────────────────────── state ─────────────────────────

    bool public seeded; // the one-time seed release has happened
    uint256 public unlockedBps; // airdrop drip: bps of each allocation currently claimable (0..10000), monotonic up
    uint256 public airdropAuthorized; // running sum of claimed amounts; ≤ AIRDROP_TOTAL
    mapping(bytes32 => uint256) public claimed; // airdrop: cumulative WIT claimed against each merkle LEAF
        // (keyed by leaf; the leaf carries a per-entry index, so even two identical (wallet, allocation)
        //  rows hash to distinct leaves and each drips in full — no collision strands an allocation)

    // ───────────────────────── errors / events ─────────────────────────

    error ZeroAddress();
    error ZeroAmount();
    error AboveU64();
    error SupplyNotExact();
    error BadRoot();
    error PoolRetired();
    error OnlyArtist();
    error AlreadySeeded();
    error NotSeeded();
    error NothingToClaim();
    error AmountMismatch();
    error AirdropExhausted();
    error AllocationTooLarge();
    error BadBps();
    error BadProof();
    error TransferFailed();

    event SeedReleased(address indexed artist, uint256 amount);
    event AirdropAdvanced(uint256 unlockedBps);
    event Claimed(address indexed wallet, uint256 amount, bytes32 commit);

    // ───────────────────────── construction ─────────────────────────

    /// @param pool         the ConfidentialPool.
    /// @param artist       seed recipient + drip authorizer.
    /// @param airdropRoot  backing-weighted merkle root (8-dec allocations).
    /// @param seedAmount   seed, 8-dec value units.
    /// @param airdropTotal airdrop total, 8-dec value units. seedAmount + airdropTotal MUST == HARD_CAP.
    constructor(address pool, address artist, bytes32 airdropRoot, uint256 seedAmount, uint256 airdropTotal) {
        if (pool == address(0) || artist == address(0)) revert ZeroAddress();
        if (seedAmount == 0) revert ZeroAmount();
        if (seedAmount > U64_MAX || airdropTotal > U64_MAX) revert AboveU64();
        if (seedAmount + airdropTotal != HARD_CAP) revert SupplyNotExact(); // all 21M accounted for, nothing stranded
        // A non-zero airdrop MUST have a non-zero root (and vice-versa): no proof can verify against a zero
        // root, so a zero-root airdrop would lock that whole share in this immutable contract forever.
        if ((airdropRoot == bytes32(0)) != (airdropTotal == 0)) revert BadRoot();
        // Refuse to deploy into a RETIRED pool generation. registerMinted + createPair would still succeed,
        // but the founding LP add and all trading revert PoolRetired — a dead launch. Fail-open if the pool
        // exposes no successor().
        (bool ok, bytes memory ret) = pool.staticcall(abi.encodeWithSignature("successor()"));
        if (ok && ret.length >= 32 && abi.decode(ret, (address)) != address(0)) revert PoolRetired();
        POOL = pool;
        ARTIST = artist;
        AIRDROP_ROOT = airdropRoot;
        SEED_AMOUNT = seedAmount;
        AIRDROP_TOTAL = airdropTotal;

        // Deploy the capped WIT ERC20: premints the full 21,000,000 to THIS contract, MINTER = pool.
        Witness token = new Witness(pool, address(this));
        TOKEN = token;
        // Register WIT as a pool-minted canonical asset. THIS is what makes the WIT/cETH pair possible:
        // the pair needs both sides registered, and this registers WIT (cETH is already pool-native).
        ASSET_ID = IConfidentialPool(pool).registerMinted(address(token), "WITNESS", "WIT", TACIT_DECIMALS);
    }

    modifier onlyArtist() {
        if (msg.sender != ARTIST) revert OnlyArtist();
        _;
    }

    // ───────────────────────── views ─────────────────────────

    /// @notice Maximum WIT that can ever exist, in 8-dec value units.
    function maxSupply() external pure returns (uint256) {
        return HARD_CAP;
    }

    /// @notice WIT still RELEASABLE from here, in 8-dec value units: the unreleased seed plus the unclaimed
    ///         airdrop. Derived from this contract's own counters, not the token balance — so WIT that is
    ///         transferred or unwrapped INTO the distributor (which no path can release) is never counted.
    function undistributed() external view returns (uint256) {
        return (seeded ? 0 : SEED_AMOUNT) + (AIRDROP_TOTAL - airdropAuthorized);
    }

    // ───────────────────────── seed ─────────────────────────

    /// @notice One-time: release the launch seed to the artist as the public WIT token. Must happen
    ///         before the airdrop can advance, so the seed is reserved before any claim.
    ///
    ///         DO NOT pair the seed 100% into the pool. This line used to say exactly that, and following
    ///         it would open the curve BELOW what backers paid: 9,600,000 against 3.3 ETH is ~0.86x backer
    ///         entry at a full raise, and ~0.26x at a 1 ETH close. The seed funds three things, not one.
    ///         Pair WitnessSale.poolPairing() (raised * 2,000,000) against WitnessSale.pairingEth(), fund
    ///         the sale with witRequired(), and leave the reserve line in the WitnessReserve timelock.
    ///         script/DeployWitnessSale.s.sol is authoritative for every figure. IMD f5f3b90a finding 11.
    function authorizeSeed() external onlyArtist {
        if (seeded) revert AlreadySeeded();
        seeded = true;
        if (!IWitnessToken(address(TOKEN)).transfer(ARTIST, SEED_AMOUNT * UNIT_SCALE)) revert TransferFailed();
        emit SeedReleased(ARTIST, SEED_AMOUNT);
    }

    // ───────────────────────── airdrop drip ─────────────────────────

    /// @notice Advance the airdrop drip. Raises the claimable fraction of every allocation
    ///         monotonically (bps, up to 100%) as published FDV milestones are hit. Requires the
    ///         seed released first.
    function advanceAirdrop(uint256 newBps) external onlyArtist {
        if (!seeded) revert NotSeeded();
        if (newBps <= unlockedBps || newBps > 10_000) revert BadBps();
        unlockedBps = newBps;
        emit AirdropAdvanced(newBps);
    }

    /// @notice Claim a backing-weighted airdrop tranche DIRECTLY into a confidential note. Prove
    ///         membership of (index, msg.sender, allocation) in AIRDROP_ROOT, then the contract wraps
    ///         exactly `amount` WIT into a note bound to `commit`. The claimant never holds the
    ///         public token — the claim lands as a private note they settle.
    /// @param  index      the leaf's position in the airdrop tree. Part of the leaf preimage, so every
    ///         entry is a distinct leaf — a wallet may hold multiple leaves, even with equal allocations.
    /// @param  allocation the FULL leaf allocation (what the proof is over), 8-dec value units.
    /// @param  amount     exactly what the claimant's note commits to: > 0 and ≤ the currently
    ///         claimable remainder. The caller passes it (rather than the contract deriving it) so a
    ///         drip advance landing first cannot strand the note — it is always bound to the value it
    ///         was built for. Claim the rest later with a fresh note.
    /// @param  commit     the note commitment keccak(Cx‖Cy‖owner), built by the claimant from a note
    ///         they control. The wrap creates a deposit the claimant then settles into that note.
    function claimAirdrop(bytes32[] calldata proof, uint256 index, uint256 allocation, uint256 amount, bytes32 commit)
        external
    {
        if (allocation == 0 || amount == 0 || commit == bytes32(0)) revert ZeroAmount();
        // Cheap upper bound: no single allocation can exceed the whole airdrop, so a grossly over-scaled
        // leaf (e.g. an 18-dec allocation, 1e10x too large) reverts here instead of draining the airdrop at
        // a 1-bps tranche. This bounds ONE leaf only -- it does NOT prove the tree is correctly scaled: a
        // k-times tree can still leave every leaf <= AIRDROP_TOTAL claimable at k times its share. That the
        // committed leaves are 8-dec and sum to exactly AIRDROP_TOTAL is guaranteed off-chain, by pinning
        // EXPECTED_ROOT in the deploy script and the root/sum verification test (test_committed_root_*).
        if (allocation > AIRDROP_TOTAL) revert AllocationTooLarge();
        bytes32 leaf = keccak256(bytes.concat(keccak256(abi.encode(index, msg.sender, allocation))));
        if (!MerkleProofLib.verifyCalldata(proof, AIRDROP_ROOT, leaf)) revert BadProof();
        uint256 unlocked = (allocation * unlockedBps) / 10_000;
        uint256 taken = claimed[leaf]; // per-leaf (index-distinct): each tree entry drips independently
        if (unlocked <= taken) revert NothingToClaim(); // underflow-safe; also covers unlockedBps == 0
        if (amount > unlocked - taken) revert AmountMismatch(); // may claim ≤ the unlocked remainder
        if (airdropAuthorized + amount > AIRDROP_TOTAL) revert AirdropExhausted();
        claimed[leaf] = taken + amount;
        airdropAuthorized += amount;
        // Burn `amount` of WIT held here into a confidential note bound to the claimant's commit.
        IConfidentialPool(POOL).wrap(ASSET_ID, amount * UNIT_SCALE, commit);
        emit Claimed(msg.sender, amount, commit);
    }
}
