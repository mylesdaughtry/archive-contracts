// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {WitnessCurve} from "../src/WitnessCurve.sol";
import {CdpLeg} from "tacit/ConfidentialPool.sol";

/// A pool stand-in whose generation has been retired (successor() != 0), to test the poolLive guard.
contract RetiredPool {
    function successor() external pure returns (address) {
        return address(0xdead);
    }
}

/// @notice Unit tests for WitnessCurve's policy logic. The test contract plays the POOL and calls the
///         hooks directly (no real proofs). CRITICAL: a real sentinel-2 mint carries the amount as a
///         u64, so `_mint` asserts the amount fits u64 — a test that tried an out-of-range amount (the
///         original high finding) would fail here instead of silently passing. All WIT amounts are in
///         8-decimal units (21,000,000 WIT = 21_000_000e8 = 2.1e15, which fits u64).
contract WitnessCurveTest is Test {
    WitnessCurve wit;

    address artist = address(0xA27157);
    address alice = address(0xA11CE);
    address bob = address(0xB0B);

    uint256 constant HARD_CAP = 21_000_000e8;
    uint256 constant SEED = 1_000_000e8; // fits u64; SEED + AIRDROP_TOTAL ≤ HARD_CAP
    bytes32 constant SENTINEL2 = bytes32(uint256(2));
    bytes32 constant SEEDDEST = keccak256("the-seed");

    uint256 aliceAlloc = 1_000e8;
    uint256 bobAlloc = 2_000e8;
    uint256 constant AIRDROP_TOTAL = 3_000e8; // aliceAlloc + bobAlloc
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
        return new WitnessCurve(address(this), artist, root, SEED, AIRDROP_TOTAL);
    }

    // play the POOL: a sentinel-2 dest-bound mint. Asserts the amount fits u64, like the real pool.
    function _mintOn(WitnessCurve w, uint256 amount, bytes32 dest) internal {
        require(amount <= type(uint64).max, "harness: amount must fit u64 (the real pool carries it as u64)");
        w.onCdpMint(new CdpLeg[](0), amount, SENTINEL2, uint256(dest));
    }

    function _mint(uint256 amount, bytes32 dest) internal {
        _mintOn(wit, amount, dest);
    }

    function setUp() public {
        aliceLeaf = _leaf(alice, aliceAlloc);
        bobLeaf = _leaf(bob, bobAlloc);
        root = _pair(aliceLeaf, bobLeaf);
        wit = _fresh(); // test contract == POOL
        vm.startPrank(artist);
        wit.authorizeSeed(SEEDDEST); // seed first (advanceAirdrop requires it)
        wit.advanceAirdrop(10_000); // fully unlock the drip for the full-claim tests below
        vm.stopPrank();
    }

    // ───────────── units / cap (high + low #4 fixes) ─────────────

    function test_hard_cap_fits_u64() public pure {
        assertLe(HARD_CAP, uint256(type(uint64).max));
    }

    function test_constructor_rejects_seed_above_u64() public {
        vm.expectRevert(WitnessCurve.AboveU64.selector);
        new WitnessCurve(address(this), artist, root, uint256(type(uint64).max) + 1, 0);
    }

    function test_constructor_rejects_seed_plus_airdrop_over_cap() public {
        vm.expectRevert(WitnessCurve.HardCapExceeded.selector);
        new WitnessCurve(address(this), artist, root, HARD_CAP, 1); // seed + 1 > HARD_CAP
    }

    function test_constructor_accepts_exact_cap_split() public {
        WitnessCurve c = new WitnessCurve(address(this), artist, root, HARD_CAP - AIRDROP_TOTAL, AIRDROP_TOTAL);
        assertEq(c.SEED_AMOUNT() + c.AIRDROP_TOTAL(), HARD_CAP);
    }

    // ───────────── seed ─────────────

    function test_seed_authorize_and_mint() public {
        WitnessCurve s = _fresh();
        bytes32 dest = keccak256("seed-note");
        vm.prank(artist);
        s.authorizeSeed(dest);
        assertEq(s.pendingMint(dest), SEED);
        assertTrue(s.seeded());
        assertEq(s.seedDest(), dest);

        _mintOn(s, SEED, dest);
        assertEq(s.minted(), SEED);
        assertEq(s.pendingMint(dest), 0);
        assertEq(s.remainingCap(), HARD_CAP - SEED);
    }

    function test_seed_only_artist() public {
        WitnessCurve s = _fresh();
        vm.prank(alice);
        vm.expectRevert(WitnessCurve.OnlyArtist.selector);
        s.authorizeSeed(keccak256("x"));
    }

    function test_seed_only_once() public {
        WitnessCurve s = _fresh();
        vm.startPrank(artist);
        s.authorizeSeed(keccak256("a"));
        vm.expectRevert(WitnessCurve.AlreadySeeded.selector);
        s.authorizeSeed(keccak256("b"));
        vm.stopPrank();
    }

    /// A mistyped/unprovable seed destination can be re-bound while unminted (low #7).
    function test_reauthorize_seed() public {
        WitnessCurve s = _fresh();
        bytes32 bad = bytes32(uint256(1)); // not an openable note leaf
        bytes32 good = keccak256("good-seed");
        vm.startPrank(artist);
        s.authorizeSeed(bad);
        s.reauthorizeSeed(good);
        vm.stopPrank();
        assertEq(s.pendingMint(bad), 0, "old seed slot cleared");
        assertEq(s.pendingMint(good), SEED, "seed re-bound to the new leaf");
        assertEq(s.seedDest(), good);
        // the retired old leaf can never be reused
        vm.prank(artist);
        vm.expectRevert(WitnessCurve.SlotOccupied.selector);
        s.reauthorizeSeed(bad);
    }

    function test_reauthorize_seed_reverts_once_minted() public {
        WitnessCurve s = _fresh();
        bytes32 d = keccak256("seed");
        vm.prank(artist);
        s.authorizeSeed(d);
        _mintOn(s, SEED, d); // seed now minted
        vm.prank(artist);
        vm.expectRevert(WitnessCurve.SeedAlreadyMinted.selector);
        s.reauthorizeSeed(keccak256("too-late"));
    }

    // ───────────── airdrop claim ─────────────

    function test_claim_and_mint() public {
        bytes32 dest = keccak256("alice-note");
        vm.prank(alice);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, aliceAlloc, dest); // 100% unlocked
        assertEq(wit.pendingMint(dest), aliceAlloc);
        assertEq(wit.claimed(alice), aliceAlloc);
        assertEq(wit.airdropAuthorized(), aliceAlloc);

        _mint(aliceAlloc, dest);
        assertEq(wit.minted(), aliceAlloc);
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

    /// The caller may not authorize more than the currently-claimable remainder (medium #2).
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

    /// The caller binds the note to a specific amount, so an advanceAirdrop landing first cannot strand
    /// the claim: the authorized amount is exactly what the caller passed (medium #2).
    function test_claim_binds_to_caller_amount_not_live_unlock() public {
        WitnessCurve c = _fresh();
        vm.startPrank(artist);
        c.authorizeSeed(keccak256("s"));
        c.advanceAirdrop(2_000); // 20%
        vm.stopPrank();
        uint256 built = (aliceAlloc * 2_000) / 10_000; // what alice's note commits to
        // the next tranche lands before alice's claim executes
        vm.prank(artist);
        c.advanceAirdrop(5_000);
        // alice's already-built claim still authorizes exactly her note's amount, not the new 50%
        vm.prank(alice);
        c.claimAirdrop(_proof(bobLeaf), aliceAlloc, built, keccak256("t1"));
        assertEq(c.pendingMint(keccak256("t1")), built);
        assertEq(c.claimed(alice), built);
    }

    // ───────────── airdrop drip ─────────────

    function test_claim_reverts_before_any_unlock() public {
        WitnessCurve c = _fresh();
        vm.prank(artist);
        c.authorizeSeed(keccak256("s")); // seeded but unlockedBps == 0
        vm.prank(alice);
        vm.expectRevert(WitnessCurve.NothingToClaim.selector);
        c.claimAirdrop(_proof(bobLeaf), aliceAlloc, 1, keccak256("n"));
    }

    function test_advance_requires_seeded() public {
        WitnessCurve c = _fresh();
        vm.prank(artist);
        vm.expectRevert(WitnessCurve.NotSeeded.selector);
        c.advanceAirdrop(2_000);
    }

    function test_advance_only_artist_and_monotonic() public {
        WitnessCurve c = _fresh();
        vm.prank(artist);
        c.authorizeSeed(keccak256("s"));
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

    function test_drip_tranches_accumulate() public {
        WitnessCurve c = _fresh();
        vm.startPrank(artist);
        c.authorizeSeed(keccak256("s"));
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

    // ───────────── dest reuse (low #6) ─────────────

    function test_dest_cannot_be_reused_after_mint() public {
        bytes32 D = keccak256("shared");
        vm.prank(alice);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, aliceAlloc, D);
        _mint(aliceAlloc, D); // minted; pendingMint[D] == 0 but usedDest[D] == true
        assertTrue(wit.usedDest(D));
        vm.prank(bob);
        vm.expectRevert(WitnessCurve.SlotOccupied.selector);
        wit.claimAirdrop(_proof(aliceLeaf), bobAlloc, bobAlloc, D); // cannot reuse the destination
    }

    function test_claim_cannot_overwrite_another_pending_claim() public {
        bytes32 D = keccak256("shared2");
        vm.prank(alice);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, aliceAlloc, D);
        vm.prank(bob);
        vm.expectRevert(WitnessCurve.SlotOccupied.selector);
        wit.claimAirdrop(_proof(aliceLeaf), bobAlloc, bobAlloc, D);
        assertEq(wit.pendingMint(D), aliceAlloc, "first claim intact");
    }

    function test_seed_slot_cannot_be_overwritten_by_claim() public {
        // `wit` was seeded at SEEDDEST in setUp
        vm.prank(alice);
        vm.expectRevert(WitnessCurve.SlotOccupied.selector);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, aliceAlloc, SEEDDEST);
        assertEq(wit.pendingMint(SEEDDEST), SEED, "seed authorization intact");
    }

    // ───────────── mint gating ─────────────

    function test_mint_rejects_wrong_sentinel() public {
        bytes32 dest = keccak256("alice-note");
        vm.prank(alice);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, aliceAlloc, dest);
        vm.expectRevert(WitnessCurve.WrongSentinel.selector);
        wit.onCdpMint(new CdpLeg[](0), aliceAlloc, bytes32(0), uint256(dest)); // sentinel 0
        vm.expectRevert(WitnessCurve.WrongSentinel.selector);
        wit.onCdpMint(new CdpLeg[](0), aliceAlloc, bytes32(uint256(5)), uint256(dest)); // real leaf
    }

    function test_mint_unauthorized_dest() public {
        vm.expectRevert(WitnessCurve.Unauthorized.selector);
        _mint(aliceAlloc, keccak256("never-authorized"));
    }

    function test_mint_amount_mismatch() public {
        bytes32 dest = keccak256("alice-note");
        vm.prank(alice);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, aliceAlloc, dest);
        vm.expectRevert(WitnessCurve.Unauthorized.selector);
        _mint(aliceAlloc + 1, dest); // wrong amount for this dest
    }

    function test_mint_one_shot() public {
        bytes32 dest = keccak256("alice-note");
        vm.prank(alice);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, aliceAlloc, dest);
        _mint(aliceAlloc, dest);
        vm.expectRevert(WitnessCurve.Unauthorized.selector);
        _mint(aliceAlloc, dest); // already consumed
    }

    function test_mint_only_pool() public {
        bytes32 dest = keccak256("alice-note");
        vm.prank(alice);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, aliceAlloc, dest);
        vm.prank(address(0xBEEF));
        vm.expectRevert(WitnessCurve.OnlyPool.selector);
        wit.onCdpMint(new CdpLeg[](0), aliceAlloc, SENTINEL2, uint256(dest));
    }

    // ───────────── pool retirement (medium #3) ─────────────

    function test_claims_blocked_when_pool_retired() public {
        RetiredPool rp = new RetiredPool();
        WitnessCurve c = new WitnessCurve(address(rp), artist, root, SEED, AIRDROP_TOTAL);
        vm.prank(artist);
        vm.expectRevert(WitnessCurve.PoolRetired.selector);
        c.authorizeSeed(keccak256("s"));
    }

    // ───────────── refusals ─────────────

    function test_no_sells() public {
        vm.expectRevert(WitnessCurve.NoSells.selector);
        wit.onCdpClose(1, 1, 0, new CdpLeg[](0), bytes32(0));
    }

    function test_not_liquidatable() public {
        vm.expectRevert(WitnessCurve.NotLiquidatable.selector);
        wit.onCdpLiquidate(new CdpLeg[](0), 1, 1, 0, bytes32(0));
    }

    function test_no_topups() public {
        vm.expectRevert(WitnessCurve.NoTopups.selector);
        wit.onCdpTopup(new CdpLeg[](0), new CdpLeg[](0), 1, 0, bytes32(0), bytes32(0));
    }

    function test_asset_id_is_derived() public view {
        assertEq(wit.assetId(), keccak256(abi.encodePacked("tacit-cdp-debt-v1", address(wit))));
    }

    /// The REAL backing-weighted root (deployments/witness-airdrop-15pct.json, 8-decimal units) accepts
    /// a real claim + proof — proving the off-chain tree builder matches the contract's leaf convention.
    function test_real_airdrop_root_accepts_real_claim() public {
        bytes32 realRoot = 0x09b6e35d86db8308d096a7a02397822752165916c2df6abc634739cee0705f64;
        address claimant = 0x6609F2e30b6999E88d3767fD5385Ad83757c2E11;
        uint256 alloc = 979253705957; // 8-decimal units, fits u64
        bytes32[] memory proof = new bytes32[](6);
        proof[0] = 0xd8c598f065eb6d9d9a25ce9bb127f32f12568b447cb5e45f41685309431f9ac0;
        proof[1] = 0xdd030084f480d86ddcfe786520b8e54e9e5671962dd6b295c1b857ec952bc31f;
        proof[2] = 0xa272274a0bf9c31c21f1dacd73e92b80e9e1654fd44cf83c515b2f945b258a7d;
        proof[3] = 0x758dd74d4e1775c4e19d096d3f601b45b006df9b8479d79c962083af42b7a90d;
        proof[4] = 0xbfdd7c4fa559fae09be13f0ff3a452dbd10f5010b5522bd0a3edbafbedf5954f;
        proof[5] = 0xe4576f8e4ed524e7ca1b005fa8d687488a2745fb6a22cdb29ff6a5e08a649c52;

        WitnessCurve w = new WitnessCurve(address(this), artist, realRoot, SEED, 3_150_000e8);
        vm.startPrank(artist);
        w.authorizeSeed(keccak256("seed"));
        w.advanceAirdrop(10_000);
        vm.stopPrank();
        bytes32 dest = keccak256("real-airdrop-note");
        vm.prank(claimant);
        w.claimAirdrop(proof, alloc, alloc, dest);
        assertEq(w.pendingMint(dest), alloc, "real root + proof accepted; amount fits u64");
        assertLe(alloc, uint256(type(uint64).max));
    }
}
