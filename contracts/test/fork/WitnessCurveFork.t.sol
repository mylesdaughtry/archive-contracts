// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test, console2} from "forge-std/Test.sol";
import {ConfidentialPool} from "tacit/ConfidentialPool.sol";
import {WitnessCurve} from "../../src/WitnessCurve.sol";
import {Witness} from "../../src/Witness.sol";

/// WitnessCurve against a fork of the LIVE mainnet ConfidentialPool. No stand-ins: registerMinted and
/// wrap and createPair all hit the real pool. This proves the one thing the unit tests can't and the
/// thing the external audit's HIGH said was impossible — that WIT, registered via registerMinted, is a
/// real registered pool asset, so the confidential WIT/cETH-style AMM market CAN be created (the audit's
/// own proof expected createPair to revert NotRegistered; here it succeeds).
///
///   MAINNET_RPC_URL=<rpc> forge test --match-path 'test/fork/WitnessCurveFork*' -vv   [FORK_BLOCK=<n>]
///
/// Without MAINNET_RPC_URL every test here is skipped.
contract WitnessCurveForkTest is Test {
    ConfidentialPool constant POOL = ConfidentialPool(payable(0x000000000Ed1eabD231Be41d93b719056F7febFC));
    // Tacit's native confidential ETH (cETH / tETH), the real other side of the WIT market.
    bytes32 constant CETH = 0x3cba71e1114af183cdeacc6b8457a474d17529fd28704480ca799d0d03126f34;
    uint256 constant DEFAULT_FORK_BLOCK = 26_529_800;
    uint256 constant UNIT = 1e10;
    // A VALID compressed secp256k1 skim recipient (the generator point G: prefix 0x02 + G.x), standing in
    // for the real Archive/rev key supplied at deploy. NOT the zero key (0x00, 0x0), which is off-curve and
    // leaves the pool unfundable — the whole point of re-audit finding A.
    uint8 constant RCPT_PREFIX = 2;
    bytes32 constant RCPT_X = 0x79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798;

    bool forked;
    WitnessCurve wit;
    Witness token;

    address artist = makeAddr("artist");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    uint256 constant AIRDROP_TOTAL = 3_000e8; // aliceAlloc + bob's 2_000e8
    uint256 constant SEED = 21_000_000e8 - AIRDROP_TOTAL; // exact-sum rule
    uint256 aliceAlloc = 1_000e8;
    bytes32 aliceLeaf;
    bytes32 bobLeaf;
    bytes32 root;

    modifier onlyFork() {
        if (!forked) vm.skip(true);
        _;
    }

    function _leaf(uint256 i, address w, uint256 a) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(i, w, a))));
    }

    function _pairH(bytes32 x, bytes32 y) internal pure returns (bytes32) {
        return x < y ? keccak256(abi.encodePacked(x, y)) : keccak256(abi.encodePacked(y, x));
    }

    function _proof(bytes32 sib) internal pure returns (bytes32[] memory p) {
        p = new bytes32[](1);
        p[0] = sib;
    }

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc, vm.envOr("FORK_BLOCK", DEFAULT_FORK_BLOCK));
        forked = true;

        aliceLeaf = _leaf(0, alice, aliceAlloc);
        bobLeaf = _leaf(1, bob, 2_000e8);
        root = _pairH(aliceLeaf, bobLeaf);
        wit = new WitnessCurve(address(POOL), artist, root, SEED, AIRDROP_TOTAL);
        token = wit.TOKEN();
    }

    // ───────────── registration ─────────────

    /// WIT is a real registered pool asset after deploy: registerMinted landed on the live pool.
    function test_fork_WIT_is_registered() public onlyFork {
        (bool registered, address underlying,, , bool poolMinted,) = POOL.assets(wit.ASSET_ID());
        assertTrue(registered, "WIT registered on the live pool");
        assertEq(underlying, address(token), "backed by the WIT canonical token");
        assertTrue(poolMinted, "pool-minted (cUSD's asset class)");
    }

    /// THE refutation of the audit HIGH. The audit's proof expected createPair(WIT, cETH) to revert
    /// NotRegistered because WIT's (old, derived) id could never be registered. With registerMinted, WIT
    /// IS registered, so the confidential AMM slot is created. Counter-asset is a second pool-minted token
    /// so the test is deterministic regardless of which native assets this fork hosts.
    function test_fork_WIT_market_can_be_created() public onlyFork {
        // a second pool-minted asset to pair against (stands in for cETH / any registered asset)
        Witness counter = new Witness(address(POOL), address(this));
        bytes32 counterId = POOL.registerMinted(address(counter), "COUNTER", "CTR", 8);

        // createPair over (WIT, counter) — the exact call the audit said reverts NotRegistered for WIT.
        bytes32 poolId = POOL.createPair(wit.ASSET_ID(), counterId, 200, RCPT_PREFIX, RCPT_X, 5000);
        assertTrue(poolId != bytes32(0), "WIT/counter confidential AMM slot created");
        console2.log("WIT market poolId created on the live pool");
    }

    /// The real WIT/cETH market — the exact pair the launch uses — at the launch fee tier (2% / 50% skim).
    /// cETH is already registered on the live pool; WIT is registered by our constructor. Both sides
    /// registered => the slot is created, the direct answer to the re-audit's "cETH never appears" note.
    function test_fork_WIT_cETH_pair_created() public onlyFork {
        (bool cethRegistered,,,,,) = POOL.assets(CETH);
        assertTrue(cethRegistered, "cETH registered on the live pool");
        // Launch pair at the 2% / 50%-skim tier with a REAL recipient key (re-audit finding A). The
        // production key is supplied at deploy; here we assert the pair keys to a valid recipient.
        bytes32 poolId = POOL.createPair(wit.ASSET_ID(), CETH, 200, RCPT_PREFIX, RCPT_X, 5000);
        assertTrue(poolId != bytes32(0), "WIT/cETH confidential AMM slot created at the launch fee tier");
        // The dead zero-recipient slot the earlier config used is a DIFFERENT pool id: the recipient binds
        // the pool identity, so the real-key slot is the one the launch must create (not (0x00, 0x0)).
        bytes32 deadId = POOL.createPair(wit.ASSET_ID(), CETH, 200, 0, bytes32(0), 5000);
        assertTrue(deadId != poolId, "real-recipient slot is distinct from the dead zero-recipient slot");
    }

    // ───────────── seed ─────────────

    /// The launch seed is released to the artist as the public WIT token on the live pool.
    function test_fork_seed_release() public onlyFork {
        vm.prank(artist);
        wit.authorizeSeed();
        assertEq(token.balanceOf(artist), SEED * UNIT, "seed handed to the artist");
        assertEq(token.balanceOf(address(wit)), AIRDROP_TOTAL * UNIT, "only the airdrop remains");
    }

    // ───────────── airdrop claim (real wrap) ─────────────

    /// A weighted-airdrop claim wraps WIT into a confidential note on the LIVE pool: it burns the
    /// distributor's WIT and registers a deposit (no NotRegistered, no revert).
    function test_fork_airdrop_claim_wraps_on_live_pool() public onlyFork {
        vm.startPrank(artist);
        wit.authorizeSeed();
        wit.advanceAirdrop(10_000);
        vm.stopPrank();

        uint256 before = token.balanceOf(address(wit));
        bytes32 commit = keccak256("alice-wit-note");
        vm.prank(alice);
        wit.claimAirdrop(_proof(bobLeaf), 0, aliceAlloc, aliceAlloc, commit);

        assertEq(wit.claimed(aliceLeaf), aliceAlloc, "claim recorded");
        assertEq(token.balanceOf(address(wit)), before - aliceAlloc * UNIT, "WIT wrapped (burned) into a note");
    }

    /// The claim lands a REAL, settle-able deposit on the live pool: not just a burn, but a pending deposit
    /// bound to (WIT asset id, value, commit) exactly as the pool's own `wrap` derives it — the on-chain half
    /// of "the claim settles into a spendable note". The claimant then settles THIS deposit into a note with
    /// a guest proof; that settle is Tacit's generic deposit->note primitive (asset-agnostic), not WIT code,
    /// so the WIT-specific path is fully covered here. depositStatus: 0 none, 1 pending, 2 consumed.
    function test_fork_claim_registers_a_pending_deposit_on_live_pool() public onlyFork {
        vm.startPrank(artist);
        wit.authorizeSeed();
        wit.advanceAirdrop(10_000);
        vm.stopPrank();

        bytes32 commit = keccak256("alice-settle-note");
        vm.prank(alice);
        wit.claimAirdrop(_proof(bobLeaf), 0, aliceAlloc, aliceAlloc, commit);

        // The pool binds the deposit to the in-system VALUE (amount / unitScale). WIT's unitScale is 1e10, and
        // claimAirdrop wraps aliceAlloc * 1e10, so value == aliceAlloc. depositId = _hash3(assetId, value, commit).
        bytes32 depositId = keccak256(abi.encode(wit.ASSET_ID(), aliceAlloc, commit));
        assertEq(POOL.depositStatus(depositId), 1, "claim registered a PENDING, settle-able deposit on the live pool");

        // And the deposit id is bound to the exact value: a wrong-value id is not pending (nothing stray registered).
        bytes32 wrongValueId = keccak256(abi.encode(wit.ASSET_ID(), aliceAlloc + 1, commit));
        assertEq(POOL.depositStatus(wrongValueId), 0, "only the exact (asset, value, commit) deposit exists");
    }

    /// An unauthorized claim (not in the tree) is refused before any wrap.
    function test_fork_unauthorized_claim_reverts() public onlyFork {
        vm.startPrank(artist);
        wit.authorizeSeed();
        wit.advanceAirdrop(10_000);
        vm.stopPrank();
        vm.prank(address(0xDEAD));
        vm.expectRevert(WitnessCurve.BadProof.selector);
        wit.claimAirdrop(_proof(bobLeaf), 0, aliceAlloc, aliceAlloc, keccak256("ghost"));
    }
}
