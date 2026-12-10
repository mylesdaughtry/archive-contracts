// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test, console2} from "forge-std/Test.sol";
import {ConfidentialPool, CdpLeg, ISP1Verifier} from "tacit/ConfidentialPool.sol";
import {WitnessCurve} from "../../src/WitnessCurve.sol";

/// WitnessCurve against a fork of the LIVE mainnet ConfidentialPool. The only stand-in is the SP1
/// proof check (mocked to accept), so settles carry hand-built public values — exactly what a real
/// proof would commit. This proves the one assumption the unit tests can't: that a real sentinel-2
/// settle against the deployed pool reaches onCdpMint with the destination in `rateSnapshot`, and
/// that the pool mints WIT (the controller's own asset) with no collateral.
///
///   MAINNET_RPC_URL=<rpc> forge test --match-path 'test/fork/WitnessCurveFork*' -vv   [FORK_BLOCK=<n>]
///
/// Without MAINNET_RPC_URL every test here is skipped.
contract WitnessCurveForkTest is Test {
    ConfidentialPool constant POOL = ConfidentialPool(payable(0x000000000Ed1eabD231Be41d93b719056F7febFC));
    address constant SP1_VERIFIER = 0xb69f2584CBcFf99a58C4e7002E8b89Af54a6f4e2;
    uint256 constant DEFAULT_FORK_BLOCK = 26_529_800;

    bool forked;
    WitnessCurve wit;

    address artist = makeAddr("artist");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    uint256 constant SEED = 10_500_000e8; // 8-decimal units, fits u64
    bytes32 constant SENTINEL2 = bytes32(uint256(2));

    uint256 aliceAlloc = 1_000e8;
    uint256 constant AIRDROP_TOTAL = 3_000e8; // aliceAlloc + bob's 2_000e8
    bytes32 aliceLeaf;
    bytes32 bobLeaf;
    bytes32 root;

    modifier onlyFork() {
        if (!forked) vm.skip(true);
        _;
    }

    function _leaf(address w, uint256 a) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(w, a))));
    }

    function _pairH(bytes32 x, bytes32 y) internal pure returns (bytes32) {
        return x < y ? keccak256(abi.encodePacked(x, y)) : keccak256(abi.encodePacked(y, x));
    }

    function _proof(bytes32 sib) internal pure returns (bytes32[] memory p) {
        p = new bytes32[](1);
        p[0] = sib;
    }

    function _one(bytes32 x) internal pure returns (bytes32[] memory a) {
        a = new bytes32[](1);
        a[0] = x;
    }

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc, vm.envOr("FORK_BLOCK", DEFAULT_FORK_BLOCK));
        forked = true;
        vm.mockCall(SP1_VERIFIER, abi.encodeWithSelector(ISP1Verifier.verifyProof.selector), "");

        aliceLeaf = _leaf(alice, aliceAlloc);
        bobLeaf = _leaf(bob, 2_000e8);
        root = _pairH(aliceLeaf, bobLeaf);
        wit = new WitnessCurve(address(POOL), artist, root, SEED, AIRDROP_TOTAL);
    }

    function _pv() internal view returns (ConfidentialPool.PublicValues memory pv) {
        pv.version = 1;
        pv.chainBinding = keccak256(abi.encodePacked(block.chainid, address(POOL)));
    }

    function _settle(ConfidentialPool.PublicValues memory pv) internal {
        bytes[] memory memos = new bytes[](pv.leaves.length + pv.lockLeaves.length);
        bytes32 mr;
        for (uint256 i; i < memos.length; ++i) mr = keccak256(abi.encodePacked(mr, keccak256(memos[i])));
        pv.memoRoot = mr;
        POOL.settle(abi.encode(pv), "", memos);
    }

    /// Settle a sentinel-2 WIT mint of `amount` to note commitment `dest`.
    function _mintSettle(uint256 amount, bytes32 dest, bytes32 owner) internal {
        ConfidentialPool.PublicValues memory pv = _pv();
        pv.spendRoot = POOL.currentRoot();
        pv.leaves = _one(dest); // the minted WIT output note
        pv.cdpMints = new ConfidentialPool.CdpMint[](1);
        pv.cdpMints[0] = ConfidentialPool.CdpMint({
            controller: address(wit),
            debtAsset: wit.assetId(),
            debtValue: amount,
            positionLeaf: SENTINEL2,
            rateSnapshot: uint256(dest),
            legs: new CdpLeg[](0),
            owner: owner
        });
        _settle(pv);
    }

    // ───────────── tests ─────────────

    /// The live pool derives the same WIT asset id we do.
    function test_fork_asset_id_matches_live_pool() public onlyFork {
        assertEq(wit.assetId(), keccak256(abi.encodePacked("tacit-cdp-debt-v1", address(wit))));
    }

    /// A weighted-airdrop claim, then a real sentinel-2 settle on the live pool, mints exactly the
    /// authorized amount and consumes the authorization.
    function test_fork_airdrop_claim_mints_on_live_pool() public onlyFork {
        bytes32 dest = keccak256("alice-wit-note");
        vm.startPrank(artist);
        wit.authorizeSeed(keccak256("fork-seed")); // seed first (advanceAirdrop requires it)
        wit.advanceAirdrop(10_000); // fully unlock so the claim authorizes the full allocation
        vm.stopPrank();
        vm.prank(alice);
        wit.claimAirdrop(_proof(bobLeaf), aliceAlloc, aliceAlloc, dest);
        assertEq(wit.pendingMint(dest), aliceAlloc);

        _mintSettle(aliceAlloc, dest, keccak256("alice-owner"));

        assertEq(wit.minted(), aliceAlloc, "WIT minted on the live pool");
        assertEq(wit.pendingMint(dest), 0, "authorization consumed");
    }

    /// The launch seed mints to the artist on the live pool.
    function test_fork_seed_mints_on_live_pool() public onlyFork {
        bytes32 dest = keccak256("seed-note");
        vm.prank(artist);
        wit.authorizeSeed(dest);

        _mintSettle(SEED, dest, keccak256("seed-owner"));

        assertEq(wit.minted(), SEED, "seed minted on the live pool");
        assertEq(wit.remainingCap(), 21_000_000e8 - SEED);
    }

    /// An UNauthorized sentinel-2 mint (no pending authorization) is refused by our controller even
    /// though the pool would allow the controller to mint its own asset. Built fully before
    /// expectRevert so the settle is the immediate next call (currentRoot is a view read first).
    function test_fork_unauthorized_mint_reverts() public onlyFork {
        bytes32 dest = keccak256("ghost-note");
        ConfidentialPool.PublicValues memory pv = _pv();
        pv.spendRoot = POOL.currentRoot();
        pv.leaves = _one(dest);
        pv.cdpMints = new ConfidentialPool.CdpMint[](1);
        pv.cdpMints[0] = ConfidentialPool.CdpMint({
            controller: address(wit),
            debtAsset: wit.assetId(),
            debtValue: aliceAlloc,
            positionLeaf: SENTINEL2,
            rateSnapshot: uint256(dest),
            legs: new CdpLeg[](0),
            owner: keccak256("ghost-owner")
        });
        bytes[] memory memos = new bytes[](pv.leaves.length);
        bytes32 mr;
        for (uint256 i; i < memos.length; ++i) mr = keccak256(abi.encodePacked(mr, keccak256(memos[i])));
        pv.memoRoot = mr;
        bytes memory enc = abi.encode(pv);
        vm.expectRevert(WitnessCurve.Unauthorized.selector);
        POOL.settle(enc, "", memos);
    }
}
