// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {WitnessCurve} from "../src/WitnessCurve.sol";
import {CdpLeg} from "tacit/ConfidentialPool.sol";

/// @notice Unit tests for WitnessCurve's policy logic. The test contract plays the POOL and calls
///         the hooks directly (no real proofs); this exercises gating, cap, seed, airdrop, and the
///         refusals. End-to-end settle against the live pool is a separate fork test.
contract WitnessCurveTest is Test {
    WitnessCurve wit;

    address artist = address(0xA27157);
    address alice = address(0xA11CE);
    address bob = address(0xB0B);

    uint256 constant SEED = 10_500_000e18;
    uint256 constant HARD_CAP = 21_000_000e18;
    bytes32 constant SENTINEL2 = bytes32(uint256(2));

    uint256 aliceAlloc = 1_000e18;
    uint256 bobAlloc = 2_000e18;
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

    function setUp() public {
        aliceLeaf = _leaf(alice, aliceAlloc);
        bobLeaf = _leaf(bob, bobAlloc);
        root = _pair(aliceLeaf, bobLeaf);
        wit = new WitnessCurve(address(this), artist, root, SEED); // test contract == POOL
        vm.prank(artist);
        wit.advanceAirdrop(10_000); // fully unlock the drip for the full-claim tests below
    }

    // as POOL: a sentinel-2 dest-bound mint
    function _mint(uint256 amount, bytes32 dest) internal {
        wit.onCdpMint(new CdpLeg[](0), amount, SENTINEL2, uint256(dest));
    }

    // ───────────── seed ─────────────

    function test_seed_authorize_and_mint() public {
        bytes32 dest = keccak256("seed-note");
        vm.prank(artist);
        wit.authorizeSeed(dest);
        assertEq(wit.pendingMint(dest), SEED);
        assertTrue(wit.seeded());

        _mint(SEED, dest);
        assertEq(wit.minted(), SEED);
        assertEq(wit.pendingMint(dest), 0); // consumed one-shot
        assertEq(wit.remainingCap(), HARD_CAP - SEED);
    }

    function test_seed_only_artist() public {
        vm.prank(alice);
        vm.expectRevert(WitnessCurve.OnlyArtist.selector);
        wit.authorizeSeed(keccak256("x"));
    }

    function test_seed_only_once() public {
        vm.startPrank(artist);
        wit.authorizeSeed(keccak256("a"));
        vm.expectRevert(WitnessCurve.AlreadySeeded.selector);
        wit.authorizeSeed(keccak256("b"));
        vm.stopPrank();
    }

    // ───────────── airdrop ─────────────

    function test_claim_and_mint() public {
        bytes32 dest = keccak256("alice-note");
        vm.prank(alice);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, dest);
        assertEq(wit.pendingMint(dest), aliceAlloc);
        assertEq(wit.claimed(alice), aliceAlloc);

        _mint(aliceAlloc, dest);
        assertEq(wit.minted(), aliceAlloc);
    }

    function test_claim_bad_proof_wrong_amount() public {
        vm.prank(alice);
        vm.expectRevert(WitnessCurve.BadProof.selector);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc + 1, keccak256("n")); // amount not in the tree
    }

    function test_claim_bad_proof_wrong_sender() public {
        vm.prank(address(0xDEAD));
        vm.expectRevert(WitnessCurve.BadProof.selector);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, keccak256("n")); // not an eligible wallet
    }

    function test_claim_cannot_exceed_unlocked() public {
        // setUp fully unlocked; one claim takes the whole allocation, a second finds nothing left
        vm.startPrank(alice);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, keccak256("n1"));
        vm.expectRevert(WitnessCurve.NothingToClaim.selector);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, keccak256("n2"));
        vm.stopPrank();
    }

    // ───────────── airdrop drip (anti-dump) ─────────────

    /// Claims revert while nothing is unlocked yet (unlockedBps == 0).
    function test_claim_reverts_before_any_unlock() public {
        WitnessCurve c = new WitnessCurve(address(this), artist, root, SEED); // unlockedBps == 0
        vm.prank(alice);
        vm.expectRevert(WitnessCurve.NothingToClaim.selector);
        c.claimAirdrop(_proof(bobLeaf), aliceAlloc, keccak256("n"));
    }

    /// Only the artist can advance the drip, and it can only go up, never past 100%.
    function test_advance_only_artist_and_monotonic() public {
        WitnessCurve c = new WitnessCurve(address(this), artist, root, SEED);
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

    /// The drip: each tranche is claimable as the artist advances, and claims accumulate.
    function test_drip_tranches_accumulate() public {
        WitnessCurve c = new WitnessCurve(address(this), artist, root, SEED);
        // 20% unlocked → alice can take 20% of her allocation
        vm.prank(artist);
        c.advanceAirdrop(2_000);
        vm.prank(alice);
        c.claimAirdrop(_proof(bobLeaf), aliceAlloc, keccak256("t1"));
        assertEq(c.pendingMint(keccak256("t1")), (aliceAlloc * 2_000) / 10_000);
        assertEq(c.claimed(alice), (aliceAlloc * 2_000) / 10_000);
        // nothing new until the next tranche
        vm.prank(alice);
        vm.expectRevert(WitnessCurve.NothingToClaim.selector);
        c.claimAirdrop(_proof(bobLeaf), aliceAlloc, keccak256("t1b"));
        // advance to 50% → alice can take the additional 30%
        vm.prank(artist);
        c.advanceAirdrop(5_000);
        vm.prank(alice);
        c.claimAirdrop(_proof(bobLeaf), aliceAlloc, keccak256("t2"));
        assertEq(c.pendingMint(keccak256("t2")), (aliceAlloc * 3_000) / 10_000);
        assertEq(c.claimed(alice), (aliceAlloc * 5_000) / 10_000);
    }

    /// The seed is NOT part of the drip: it can be authorized while the airdrop is at 0%.
    function test_seed_works_before_any_unlock() public {
        WitnessCurve c = new WitnessCurve(address(this), artist, root, SEED); // unlockedBps == 0
        bytes32 dest = keccak256("seed-before-unlock");
        vm.prank(artist);
        c.authorizeSeed(dest);
        assertEq(c.pendingMint(dest), SEED);
        assertEq(c.unlockedBps(), 0);
    }

    // ───────────── mint gating ─────────────

    function test_mint_rejects_wrong_sentinel() public {
        bytes32 dest = keccak256("alice-note");
        vm.prank(alice);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, dest);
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
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, dest);
        vm.expectRevert(WitnessCurve.Unauthorized.selector);
        _mint(aliceAlloc + 1, dest); // wrong amount for this dest
    }

    function test_mint_one_shot() public {
        bytes32 dest = keccak256("alice-note");
        vm.prank(alice);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, dest);
        _mint(aliceAlloc, dest);
        vm.expectRevert(WitnessCurve.Unauthorized.selector);
        _mint(aliceAlloc, dest); // already consumed
    }

    function test_mint_only_pool() public {
        bytes32 dest = keccak256("alice-note");
        vm.prank(alice);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, dest);
        vm.prank(address(0xBEEF)); // not the pool
        vm.expectRevert(WitnessCurve.OnlyPool.selector);
        wit.onCdpMint(new CdpLeg[](0), aliceAlloc, SENTINEL2, uint256(dest));
    }

    // ───────────── cap ─────────────

    function test_cap_enforced() public {
        // fresh instance whose seed already fills the whole cap
        WitnessCurve full = new WitnessCurve(address(this), artist, root, HARD_CAP);
        bytes32 seedDest = keccak256("full-seed");
        vm.prank(artist);
        full.authorizeSeed(seedDest);
        full.onCdpMint(new CdpLeg[](0), HARD_CAP, SENTINEL2, uint256(seedDest)); // mints the cap
        assertEq(full.minted(), HARD_CAP);

        // any further authorized mint must exceed the cap and revert
        vm.prank(artist);
        full.advanceAirdrop(10_000);
        bytes32 dest = keccak256("over");
        vm.prank(alice);
        full.claimAirdrop(_proof(bobLeaf), aliceAlloc, dest);
        vm.expectRevert(WitnessCurve.HardCapExceeded.selector);
        full.onCdpMint(new CdpLeg[](0), aliceAlloc, SENTINEL2, uint256(dest));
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

    /// The REAL backing-weighted airdrop root (deployments/witness-airdrop-15pct.json, computed off
    /// the 126-wallet snapshot) is accepted by the contract for a real claim + proof. Proves the
    /// off-chain tree builder matches the contract's leaf + sorted-pair convention.
    function test_real_airdrop_root_accepts_real_claim() public {
        bytes32 realRoot = 0x686ffeefdb5b6fba2ba0b8cbda6f3ba9e0e06be7f51d9a7ebc45a8232bd64312;
        address claimant = 0x6609F2e30b6999E88d3767fD5385Ad83757c2E11;
        uint256 alloc = 9792537059577753609541;
        bytes32[] memory proof = new bytes32[](6);
        proof[0] = 0x183b44bc24ee2303583ef55fa6c1c350f0ee324f2c4501c959489f0e9a85511e;
        proof[1] = 0xc8f0829f032e2754a1b40323f1e151d33d7126f692f4d2da07b9986937f5a228;
        proof[2] = 0x7f16c5bbb9a75c11e2b512dcc9aa6709386bfdc16c86281aade829691001df10;
        proof[3] = 0xa268bc07c51e50955e6ee31bd4e65f6f2bf65f21db0eb3177c00fe8de7dc6e29;
        proof[4] = 0x76cb283301dde8ca0af07635b31f30cfbdcacc20e6c139ee32a4b5549ce02bb6;
        proof[5] = 0xd252d61744fddb5c436c0fe79455c00cf5389413cc8a1eb7bdbf67f71a0e9173;

        WitnessCurve w = new WitnessCurve(address(this), artist, realRoot, SEED);
        vm.prank(artist);
        w.advanceAirdrop(10_000);
        bytes32 dest = keccak256("real-airdrop-note");
        vm.prank(claimant);
        w.claimAirdrop(proof, alloc, dest);
        assertEq(w.pendingMint(dest), alloc, "real airdrop root + proof accepted by the contract");
    }

    // ───────────── SlotOccupied guard (audit HIGH fix) ─────────────

    /// A claim cannot overwrite the seed's pending authorization (the permanent-brick attack).
    function test_seed_slot_cannot_be_overwritten_by_claim() public {
        bytes32 destS = keccak256("seed-note");
        vm.prank(artist);
        wit.authorizeSeed(destS);
        vm.prank(alice);
        vm.expectRevert(WitnessCurve.SlotOccupied.selector);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, destS);
        assertEq(wit.pendingMint(destS), SEED, "seed authorization intact");
    }

    /// One claimant cannot overwrite another claimant's pending slot.
    function test_claim_cannot_overwrite_another_claim() public {
        bytes32 dest = keccak256("shared-note");
        vm.prank(alice);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, dest);
        vm.prank(bob);
        vm.expectRevert(WitnessCurve.SlotOccupied.selector);
        wit.claimAirdrop(_proof(aliceLeaf), bobAlloc, dest);
        assertEq(wit.pendingMint(dest), aliceAlloc, "first claim intact");
    }

    /// A front-run of authorizeSeed does NOT latch `seeded`, so the artist can retry with a fresh note.
    function test_seed_retryable_after_frontrun() public {
        bytes32 destS = keccak256("seed-note");
        vm.prank(alice); // attacker parks a claim on the intended seed dest
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, destS);

        vm.prank(artist);
        vm.expectRevert(WitnessCurve.SlotOccupied.selector);
        wit.authorizeSeed(destS);
        assertFalse(wit.seeded(), "seeded not latched on a griefed attempt");

        bytes32 destS2 = keccak256("seed-note-2");
        vm.prank(artist);
        wit.authorizeSeed(destS2);
        assertTrue(wit.seeded());
        assertEq(wit.pendingMint(destS2), SEED, "seed authorized on retry");
    }
}
