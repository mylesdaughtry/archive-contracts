// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {MerkleProofLib} from "solady/utils/MerkleProofLib.sol";

/// The off-chain half of WitnessCurve's supply invariant (cited at WitnessCurve.sol, claimAirdrop): the committed
/// airdrop tree must rebuild to the deployed AIRDROP_ROOT from its leaves alone, and those leaves must be
/// 8-decimal, non-zero, index-unique and sum to exactly AIRDROP_TOTAL. The curve is deployed and immutable, so
/// this cannot change anything onchain; it proves the root it already holds commits to the right tree.
///
/// The tree file (deployments/witness-airdrop-15pct.json) is kept out of the public repo, so the tests skip
/// when it is absent instead of failing a clean clone.
contract WitnessAirdropTreeTest is Test {
    bytes32 constant ROOT = 0x955abdaadfada1b60d5fcaef5c9b39d54cbef50f6d1f719401eddc62ce1851ca; // mainnet AIRDROP_ROOT
    uint256 constant AIRDROP_TOTAL = 3_150_000e8;
    string constant TREE = "deployments/witness-airdrop-15pct.json";

    struct Leaf {
        uint256 index;
        address wallet;
        uint256 allocation;
    }

    function _load() internal returns (Leaf[] memory leaves, string memory json) {
        if (!vm.exists(TREE)) vm.skip(true);
        json = vm.readFile(TREE);
        uint256 n = vm.parseJsonUint(json, ".walletCount");
        leaves = new Leaf[](n);
        for (uint256 i; i < n; i++) {
            string memory c = string.concat(".claims[", vm.toString(i), "]");
            leaves[i] = Leaf(
                vm.parseJsonUint(json, string.concat(c, ".index")),
                vm.parseJsonAddress(json, string.concat(c, ".address")),
                vm.parseJsonUint(json, string.concat(c, ".allocation"))
            );
        }
        // walletCount must be the whole claims array, not a prefix of it
        vm.expectRevert();
        this.readClaim(json, n);
    }

    function readClaim(string memory json, uint256 i) external pure returns (uint256) {
        return vm.parseJsonUint(json, string.concat(".claims[", vm.toString(i), "].index"));
    }

    function _leafHash(Leaf memory l) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(l.index, l.wallet, l.allocation))));
    }

    function _pair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    /// Rebuilds the root the way the tree was built: leaves in index order, adjacent nodes hashed as sorted
    /// pairs layer by layer, and an odd node at the end of a layer carried up unpaired (126 leaves give 124
    /// proofs of 7 and 2 of 6, as the file has). A root rebuilt from the leaves alone means the tree holds
    /// these leaves and no others.
    function test_committed_root_rebuilds_from_every_leaf() public {
        (Leaf[] memory leaves,) = _load();
        uint256 n = leaves.length;
        bytes32[] memory layer = new bytes32[](n);
        for (uint256 i; i < n; i++) {
            assertEq(leaves[i].index, i, "claims are not in index order");
            layer[i] = _leafHash(leaves[i]);
        }
        while (n > 1) {
            uint256 m = (n + 1) / 2;
            for (uint256 i; i < m; i++) layer[i] = 2 * i + 1 < n ? _pair(layer[2 * i], layer[2 * i + 1]) : layer[2 * i];
            n = m;
        }
        assertEq(layer[0], ROOT, "the leaves do not rebuild the deployed AIRDROP_ROOT");
    }

    function test_committed_root_leaves_sum_to_airdrop_total() public {
        (Leaf[] memory leaves,) = _load();
        uint256 sum;
        for (uint256 i; i < leaves.length; i++) {
            assertGt(leaves[i].allocation, 0, "zero allocation");
            assertLe(leaves[i].allocation, AIRDROP_TOTAL, "allocation above the whole airdrop");
            assertLe(leaves[i].allocation, uint256(type(uint64).max), "allocation does not fit u64");
            for (uint256 j; j < i; j++) assertTrue(leaves[i].index != leaves[j].index, "duplicate index");
            sum += leaves[i].allocation;
        }
        assertEq(sum, AIRDROP_TOTAL, "the leaves do not sum to AIRDROP_TOTAL");
    }

    /// Every published proof verifies, so every wallet can claim its full allocation with the proof it is served.
    function test_committed_root_every_published_proof_verifies() public {
        (Leaf[] memory leaves, string memory json) = _load();
        for (uint256 i; i < leaves.length; i++) {
            bytes32[] memory proof =
                vm.parseJsonBytes32Array(json, string.concat(".claims[", vm.toString(i), "].proof"));
            assertTrue(MerkleProofLib.verify(proof, ROOT, _leafHash(leaves[i])), "a published proof fails");
        }
    }
}
