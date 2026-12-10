// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {WitnessCurve} from "../src/WitnessCurve.sol";
import {Witness} from "../src/Witness.sol";

/// @notice A stand-in for ConfidentialPool covering the two calls WitnessCurve makes: registerMinted
///         (checks MINTER == this pool, decimals == 18, like the real pool) and wrap (BURNS the caller's
///         canonical token and records a deposit — mirroring the real pool's pool-minted wrap, including
///         the amount-alignment and u64 checks the real _amountToValue enforces). This lets the unit
///         tests assert WitnessCurve's policy without a guest proof; the real registration + market
///         creation is proven in the fork test.
contract MockPool {
    mapping(bytes32 => address) public tokenOf; // assetId => canonical ERC20

    struct WrapCall {
        bytes32 assetId;
        uint256 amount;
        bytes32 commit;
        address from;
    }

    WrapCall[] public wraps;

    error PoolNotMinter();
    error BadDecimals();
    error NotRegistered();
    error AmountNotAligned();
    error ValueTooLarge();

    function registerMinted(address token, string calldata, string calldata, uint8 tacitDecimals)
        external
        returns (bytes32 assetId)
    {
        if (Witness(token).MINTER() != address(this)) revert PoolNotMinter();
        if (Witness(token).decimals() != 18) revert BadDecimals();
        if (tacitDecimals > 18) revert BadDecimals();
        assetId = keccak256(abi.encodePacked("mock-asset", token, address(this)));
        tokenOf[assetId] = token;
    }

    function wrap(bytes32 assetId, uint256 amount, bytes32 commit) external payable {
        address tok = tokenOf[assetId];
        if (tok == address(0)) revert NotRegistered();
        if (amount == 0 || amount % 1e10 != 0) revert AmountNotAligned(); // mirrors _amountToValue
        if (amount / 1e10 > type(uint64).max) revert ValueTooLarge(); // mirrors _ckU64 on the value
        Witness(tok).burn(msg.sender, amount); // the real pool burns the wrapper's tokens on wrap
        wraps.push(WrapCall(assetId, amount, commit, msg.sender));
    }

    function wrapsLength() external view returns (uint256) {
        return wraps.length;
    }

    function lastWrap() external view returns (bytes32 assetId, uint256 amount, bytes32 commit, address from) {
        WrapCall storage w = wraps[wraps.length - 1];
        return (w.assetId, w.amount, w.commit, w.from);
    }
}

/// @notice Unit tests for WitnessCurve (the distributor) and Witness (the capped ERC20). The merkle
///         math, drip accounting, one-time seed, and supply bookkeeping are checked here against a mock
///         pool; the live registration + WIT/cETH market are checked in the fork test. All WIT amounts
///         are 8-decimal value units (21,000,000 WIT = 21_000_000e8 = 2.1e15, which fits u64); the
///         public token is 18-decimal, so underlying = value * 1e10.
contract WitnessCurveTest is Test {
    MockPool pool;
    WitnessCurve wit;
    Witness token;

    address artist = address(0xA27157);
    address alice = address(0xA11CE);
    address bob = address(0xB0B);

    uint256 constant HARD_CAP = 21_000_000e8;
    uint256 constant UNIT = 1e10; // value -> underlying scale

    uint256 aliceAlloc = 1_000e8;
    uint256 bobAlloc = 2_000e8;
    uint256 constant AIRDROP_TOTAL = 3_000e8; // aliceAlloc + bobAlloc
    uint256 constant SEED = HARD_CAP - AIRDROP_TOTAL; // exact-sum rule
    bytes32 aliceLeaf;
    bytes32 bobLeaf;
    bytes32 root;

    function _leaf(address w, uint256 a) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(w, a))));
    }

    function _pair(bytes32 x, bytes32 y) internal pure returns (bytes32) {
        return x < y ? keccak256(abi.encodePacked(x, y)) : keccak256(abi.encodePacked(y, x));
    }

    function _proof(bytes32 sibling) internal pure returns (bytes32[] memory p) {
        p = new bytes32[](1);
        p[0] = sibling;
    }

    function _fresh() internal returns (WitnessCurve) {
        return new WitnessCurve(address(pool), artist, root, SEED, AIRDROP_TOTAL);
    }

    function setUp() public {
        aliceLeaf = _leaf(alice, aliceAlloc);
        bobLeaf = _leaf(bob, bobAlloc);
        root = _pair(aliceLeaf, bobLeaf);
        pool = new MockPool();
        wit = _fresh();
        token = wit.TOKEN();
        vm.startPrank(artist);
        wit.authorizeSeed(); // seed first (advanceAirdrop requires it)
        wit.advanceAirdrop(10_000); // fully unlock the drip for the full-claim tests below
        vm.stopPrank();
    }

    // ───────────── supply / construction ─────────────

    function test_hard_cap_fits_u64() public pure {
        assertLe(HARD_CAP, uint256(type(uint64).max));
    }

    function test_premints_full_cap_to_distributor() public {
        WitnessCurve c = _fresh();
        Witness t = c.TOKEN();
        assertEq(t.totalSupply(), HARD_CAP * UNIT, "21M premint in 18-dec");
        assertEq(t.balanceOf(address(c)), HARD_CAP * UNIT, "the distributor holds all of it");
    }

    function test_token_minter_is_pool() public {
        WitnessCurve c = _fresh();
        assertEq(c.TOKEN().MINTER(), address(pool));
    }

    function test_asset_registered_on_deploy() public view {
        assertTrue(wit.ASSET_ID() != bytes32(0), "asset id set");
        assertEq(pool.tokenOf(wit.ASSET_ID()), address(token), "WIT registered as a pool asset");
    }

    function test_max_supply_and_undistributed() public {
        WitnessCurve c = _fresh();
        assertEq(c.maxSupply(), HARD_CAP);
        assertEq(c.undistributed(), HARD_CAP, "all held before any release");
        vm.prank(artist);
        c.authorizeSeed();
        assertEq(c.undistributed(), AIRDROP_TOTAL, "seed released, only the airdrop remains");
    }

    function test_constructor_rejects_seed_above_u64() public {
        vm.expectRevert(WitnessCurve.AboveU64.selector);
        new WitnessCurve(address(pool), artist, root, uint256(type(uint64).max) + 1, 0);
    }

    function test_constructor_rejects_supply_not_exact_under() public {
        vm.expectRevert(WitnessCurve.SupplyNotExact.selector);
        new WitnessCurve(address(pool), artist, root, SEED, AIRDROP_TOTAL - 1); // sums below cap
    }

    function test_constructor_rejects_supply_not_exact_over() public {
        vm.expectRevert(WitnessCurve.SupplyNotExact.selector);
        new WitnessCurve(address(pool), artist, root, SEED, AIRDROP_TOTAL + 1); // sums above cap
    }

    function test_constructor_accepts_exact_cap_split() public {
        WitnessCurve c = new WitnessCurve(address(pool), artist, root, SEED, AIRDROP_TOTAL);
        assertEq(c.SEED_AMOUNT() + c.AIRDROP_TOTAL(), HARD_CAP);
    }

    // ───────────── Witness ERC20 directly ─────────────

    function test_token_mint_only_minter() public {
        vm.prank(alice);
        vm.expectRevert(Witness.NotMinter.selector);
        token.mint(alice, 1e18);
    }

    function test_token_burn_only_minter() public {
        vm.prank(alice);
        vm.expectRevert(Witness.NotMinter.selector);
        token.burn(address(wit), 1e18);
    }

    function test_token_mint_capped() public {
        // supply already == CAP (premint). Any pool mint without a prior burn overflows the cap.
        vm.prank(address(pool));
        vm.expectRevert(Witness.CapExceeded.selector);
        token.mint(alice, 1);
    }

    function test_token_pool_mints_only_what_was_burned() public {
        // simulate a wrap (burn) that frees exactly `freed` headroom, then the pool may mint it back once.
        uint256 freed = 500e18;
        vm.startPrank(address(pool));
        token.burn(address(wit), freed);
        token.mint(alice, freed); // exactly the freed amount
        vm.expectRevert(Witness.CapExceeded.selector);
        token.mint(alice, 1); // not a wei more
        vm.stopPrank();
        assertEq(token.totalSupply(), HARD_CAP * UNIT);
    }

    // ───────────── seed ─────────────

    function test_seed_release_to_artist() public {
        WitnessCurve c = _fresh();
        Witness t = c.TOKEN();
        vm.prank(artist);
        c.authorizeSeed();
        assertTrue(c.seeded());
        assertEq(t.balanceOf(artist), SEED * UNIT, "seed handed to the artist as the public token");
        assertEq(t.balanceOf(address(c)), AIRDROP_TOTAL * UNIT, "only the airdrop remains in the distributor");
    }

    function test_seed_only_artist() public {
        WitnessCurve c = _fresh();
        vm.prank(alice);
        vm.expectRevert(WitnessCurve.OnlyArtist.selector);
        c.authorizeSeed();
    }

    function test_seed_only_once() public {
        WitnessCurve c = _fresh();
        vm.startPrank(artist);
        c.authorizeSeed();
        vm.expectRevert(WitnessCurve.AlreadySeeded.selector);
        c.authorizeSeed();
        vm.stopPrank();
    }

    // ───────────── airdrop drip ─────────────

    function test_advance_requires_seeded() public {
        WitnessCurve c = _fresh();
        vm.prank(artist);
        vm.expectRevert(WitnessCurve.NotSeeded.selector);
        c.advanceAirdrop(2_000);
    }

    function test_advance_only_artist_and_monotonic() public {
        WitnessCurve c = _fresh();
        vm.prank(artist);
        c.authorizeSeed();
        vm.prank(alice);
        vm.expectRevert(WitnessCurve.OnlyArtist.selector);
        c.advanceAirdrop(2_000);
        vm.startPrank(artist);
        c.advanceAirdrop(2_000);
        assertEq(c.unlockedBps(), 2_000);
        vm.expectRevert(WitnessCurve.BadBps.selector);
        c.advanceAirdrop(2_000); // not strictly greater
        vm.expectRevert(WitnessCurve.BadBps.selector);
        c.advanceAirdrop(10_001); // over 100%
        vm.stopPrank();
    }

    function test_claim_reverts_before_any_unlock() public {
        WitnessCurve c = _fresh();
        vm.prank(artist);
        c.authorizeSeed(); // seeded but unlockedBps == 0
        vm.prank(alice);
        vm.expectRevert(WitnessCurve.NothingToClaim.selector);
        c.claimAirdrop(_proof(bobLeaf), aliceAlloc, 1, keccak256("n"));
    }

    function test_drip_tranches_accumulate() public {
        WitnessCurve c = _fresh();
        vm.startPrank(artist);
        c.authorizeSeed();
        c.advanceAirdrop(2_000); // 20%
        vm.stopPrank();
        uint256 t1 = (aliceAlloc * 2_000) / 10_000;
        vm.prank(alice);
        c.claimAirdrop(_proof(bobLeaf), aliceAlloc, t1, keccak256("t1"));
        assertEq(c.claimed(alice), t1);
        // nothing new until the next tranche
        vm.prank(alice);
        vm.expectRevert(WitnessCurve.NothingToClaim.selector);
        c.claimAirdrop(_proof(bobLeaf), aliceAlloc, 1, keccak256("t1b"));
        // advance to 50% → the additional 30%
        vm.prank(artist);
        c.advanceAirdrop(5_000);
        uint256 t2 = (aliceAlloc * 3_000) / 10_000;
        vm.prank(alice);
        c.claimAirdrop(_proof(bobLeaf), aliceAlloc, t2, keccak256("t2"));
        assertEq(c.claimed(alice), (aliceAlloc * 5_000) / 10_000);
    }

    // ───────────── airdrop claim (wraps into a confidential note) ─────────────

    function test_claim_wraps_to_commit() public {
        bytes32 commit = keccak256("alice-note");
        uint256 before = token.balanceOf(address(wit));
        vm.prank(alice);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, aliceAlloc, commit); // 100% unlocked
        assertEq(wit.claimed(alice), aliceAlloc);
        assertEq(wit.airdropAuthorized(), aliceAlloc);
        // the contract wrapped exactly amount*UNIT to the claimant's commit, burning its own tokens
        (bytes32 a, uint256 amt, bytes32 cm, address from) = pool.lastWrap();
        assertEq(a, wit.ASSET_ID());
        assertEq(amt, aliceAlloc * UNIT);
        assertEq(cm, commit);
        assertEq(from, address(wit));
        assertEq(token.balanceOf(address(wit)), before - aliceAlloc * UNIT, "WIT burned out of the distributor");
    }

    function test_claim_bad_proof_wrong_amount() public {
        vm.prank(alice);
        vm.expectRevert(WitnessCurve.BadProof.selector);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc + 1, aliceAlloc, keccak256("n")); // allocation not in the tree
    }

    function test_claim_bad_proof_wrong_sender() public {
        vm.prank(address(0xDEAD));
        vm.expectRevert(WitnessCurve.BadProof.selector);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, aliceAlloc, keccak256("n"));
    }

    function test_claim_amount_cannot_exceed_claimable() public {
        vm.prank(alice);
        vm.expectRevert(WitnessCurve.AmountMismatch.selector);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, aliceAlloc + 1, keccak256("n")); // amount > unlocked
    }

    function test_claim_cannot_exceed_unlocked_over_two_calls() public {
        vm.startPrank(alice);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, aliceAlloc, keccak256("n1")); // takes all 100%
        vm.expectRevert(WitnessCurve.NothingToClaim.selector);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, 1, keccak256("n2"));
        vm.stopPrank();
    }

    /// The caller binds the note to a specific amount, so a drip advance landing first cannot strand the
    /// claim: the authorized amount is exactly what the caller passed, not the live unlock.
    function test_claim_binds_to_caller_amount_not_live_unlock() public {
        WitnessCurve c = _fresh();
        vm.startPrank(artist);
        c.authorizeSeed();
        c.advanceAirdrop(2_000); // 20%
        vm.stopPrank();
        uint256 built = (aliceAlloc * 2_000) / 10_000; // what alice's note commits to
        vm.prank(artist);
        c.advanceAirdrop(5_000); // next tranche lands before alice's claim executes
        vm.prank(alice);
        c.claimAirdrop(_proof(bobLeaf), aliceAlloc, built, keccak256("t1"));
        assertEq(c.claimed(alice), built, "authorized exactly her note's amount, not the new 50%");
    }

    /// AirdropExhausted fires when claims would exceed AIRDROP_TOTAL even though the tree sums higher —
    /// the aggregate cap is independent of the tree (covers the previously-untested line).
    function test_claim_exhausts_airdrop_total() public {
        uint256 cappedTotal = 2_500e8; // deliberately below the tree sum (3_000e8)
        WitnessCurve c = new WitnessCurve(address(pool), artist, root, HARD_CAP - cappedTotal, cappedTotal);
        vm.startPrank(artist);
        c.authorizeSeed();
        c.advanceAirdrop(10_000);
        vm.stopPrank();
        vm.prank(alice);
        c.claimAirdrop(_proof(bobLeaf), aliceAlloc, aliceAlloc, keccak256("a")); // 1000, ok (auth 1000)
        vm.prank(bob);
        vm.expectRevert(WitnessCurve.AirdropExhausted.selector);
        c.claimAirdrop(_proof(aliceLeaf), bobAlloc, bobAlloc, keccak256("b")); // 1000+2000 > 2500
    }

    function test_claim_zero_args_revert() public {
        vm.startPrank(alice);
        vm.expectRevert(WitnessCurve.ZeroAmount.selector);
        wit.claimAirdrop(_proof(bobLeaf), 0, aliceAlloc, keccak256("n"));
        vm.expectRevert(WitnessCurve.ZeroAmount.selector);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, 0, keccak256("n"));
        vm.expectRevert(WitnessCurve.ZeroAmount.selector);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, aliceAlloc, bytes32(0));
        vm.stopPrank();
    }

    // ───────────── real airdrop root ─────────────

    /// The REAL backing-weighted root (deployments/witness-airdrop-15pct.json, 8-decimal units) accepts a
    /// real claim + proof and wraps the exact allocation — proving the off-chain tree builder matches the
    /// contract's leaf convention and that the allocation fits u64.
    function test_real_airdrop_root_accepts_real_claim() public {
        bytes32 realRoot = 0x09b6e35d86db8308d096a7a02397822752165916c2df6abc634739cee0705f64;
        address claimant = 0x6609F2e30b6999E88d3767fD5385Ad83757c2E11;
        uint256 alloc = 979253705957; // 8-decimal units, fits u64
        uint256 airdropTotal = 3_150_000e8;
        bytes32[] memory proof = new bytes32[](6);
        proof[0] = 0xd8c598f065eb6d9d9a25ce9bb127f32f12568b447cb5e45f41685309431f9ac0;
        proof[1] = 0xdd030084f480d86ddcfe786520b8e54e9e5671962dd6b295c1b857ec952bc31f;
        proof[2] = 0xa272274a0bf9c31c21f1dacd73e92b80e9e1654fd44cf83c515b2f945b258a7d;
        proof[3] = 0x758dd74d4e1775c4e19d096d3f601b45b006df9b8479d79c962083af42b7a90d;
        proof[4] = 0xbfdd7c4fa559fae09be13f0ff3a452dbd10f5010b5522bd0a3edbafbedf5954f;
        proof[5] = 0xe4576f8e4ed524e7ca1b005fa8d687488a2745fb6a22cdb29ff6a5e08a649c52;

        WitnessCurve w = new WitnessCurve(address(pool), artist, realRoot, HARD_CAP - airdropTotal, airdropTotal);
        vm.startPrank(artist);
        w.authorizeSeed();
        w.advanceAirdrop(10_000);
        vm.stopPrank();
        bytes32 commit = keccak256("real-airdrop-note");
        vm.prank(claimant);
        w.claimAirdrop(proof, alloc, alloc, commit);
        assertEq(w.claimed(claimant), alloc, "real root + proof accepted");
        (, uint256 amt,,) = pool.lastWrap();
        assertEq(amt, alloc * UNIT, "wrapped the exact allocation");
        assertLe(alloc, uint256(type(uint64).max));
    }
}
