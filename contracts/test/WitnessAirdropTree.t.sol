// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {MerkleProofLib} from "solady/utils/MerkleProofLib.sol";

/// The off-chain half of WitnessCurve's supply invariant (cited at WitnessCurve.sol, claimAirdrop): the committed
/// airdrop tree must rebuild to the deployed AIRDROP_ROOT from its leaves alone, and those leaves must be
/// 8-decimal, non-zero, index-unique and sum to exactly AIRDROP_TOTAL. The curve is deployed and immutable, so
/// this cannot change anything onchain; it proves the root it already holds commits to the right tree.
///
/// The tree file (deployments/witness-airdrop-15pct.json, the same file the site serves as witness-airdrop.json) is
/// committed (marked -text in contracts/.gitattributes, so no checkout rewrites its line endings), and its sha256 is
/// pinned below, so a clean clone checks exactly this tree. A missing tree FAILS; set
/// AIRDROP_TREE_OPTIONAL=true only to run the rest of the suite without it. test_fork_deployed_curve_holds_this_root
/// reads the deployed curve (MAINNET_RPC_URL; it fails without one unless AIRDROP_FORK_OPTIONAL=true) so the constants
/// here are the chain's, not just typed in, and runs every published proof through the deployed claimAirdrop.
contract WitnessAirdropTreeTest is Test {
    bytes32 constant ROOT = 0x955abdaadfada1b60d5fcaef5c9b39d54cbef50f6d1f719401eddc62ce1851ca; // mainnet AIRDROP_ROOT
    uint256 constant AIRDROP_TOTAL = 3_150_000e8;
    string constant TREE = "deployments/witness-airdrop-15pct.json";
    bytes32 constant TREE_SHA256 = 0x2cfe54acf0397e8ed74813da37c696f5d3afcabcbe6854a21b0a66968b9a632e;
    address constant CURVE = 0x1591280011DE4E03Fd4780e0FBb13cF30F9224bc; // WitnessCurve on mainnet

    struct Leaf {
        uint256 index;
        address wallet;
        uint256 allocation;
    }

    function _load() internal returns (Leaf[] memory leaves, string memory json) {
        if (!vm.exists(TREE)) {
            if (vm.envOr("AIRDROP_TREE_OPTIONAL", false)) vm.skip(true);
            revert("the airdrop tree file is missing (set AIRDROP_TREE_OPTIONAL=true to skip on purpose)");
        }
        json = vm.readFile(TREE);
        assertEq(sha256(bytes(json)), TREE_SHA256, "the tree file is not the pinned one");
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
            assertTrue(leaves[i].wallet != address(0), "a leaf for the zero address");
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

    /// The constants above are the deployed curve's own (its immutable AIRDROP_ROOT and AIRDROP_TOTAL, on Ethereum
    /// mainnet), and the deployed claimAirdrop accepts every published proof from its own wallet: no leaf stops at
    /// BadProof, so the leaf encoding is the chain's, not only this test's _leafHash. A wrong allocation or another
    /// sender does stop at BadProof. Without MAINNET_RPC_URL this FAILS (a skip would be green while the constants
    /// above are only typed in); set AIRDROP_FORK_OPTIONAL=true to skip it on purpose.
    function test_fork_deployed_curve_holds_this_root() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            if (vm.envOr("AIRDROP_FORK_OPTIONAL", false)) vm.skip(true);
            revert("set MAINNET_RPC_URL to check the deployed curve (or AIRDROP_FORK_OPTIONAL=true to skip on purpose)");
        }
        vm.createSelectFork(rpc);
        assertEq(block.chainid, 1, "MAINNET_RPC_URL is not Ethereum mainnet");
        assertGt(CURVE.code.length, 0, "no curve at the address");
        assertEq(IAirdropCurve(CURVE).AIRDROP_ROOT(), ROOT, "the deployed AIRDROP_ROOT differs");
        assertEq(IAirdropCurve(CURVE).AIRDROP_TOTAL(), AIRDROP_TOTAL, "the deployed AIRDROP_TOTAL differs");

        (Leaf[] memory leaves, string memory json) = _load();
        bytes4 badProof = bytes4(keccak256("BadProof()"));
        for (uint256 i; i < leaves.length; i++) {
            bytes32[] memory proof =
                vm.parseJsonBytes32Array(json, string.concat(".claims[", vm.toString(i), "].proof"));
            // from its own wallet: past the proof check (it then stops at NothingToClaim while nothing is unlocked)
            assertTrue(_claimSelector(leaves[i].wallet, proof, leaves[i]) != badProof, "a published proof fails on the deployed curve");
            if (i < 3) {
                Leaf memory wrong = leaves[i];
                wrong.allocation += 1;
                assertEq(_claimSelector(leaves[i].wallet, proof, wrong), badProof, "a wrong allocation passed the deployed proof check");
                assertEq(_claimSelector(address(0xdEaD), proof, leaves[i]), badProof, "another sender passed the deployed proof check");
            }
        }
    }

    /// The revert selector of claimAirdrop(proof, leaf) sent by `from` on the fork (0 if it did not revert).
    function _claimSelector(address from, bytes32[] memory proof, Leaf memory l) internal returns (bytes4 sel) {
        vm.prank(from);
        (bool ok, bytes memory ret) = CURVE.call(
            abi.encodeCall(IAirdropCurve.claimAirdrop, (proof, l.index, l.allocation, 1, bytes32(uint256(1))))
        );
        if (ok || ret.length < 4) return bytes4(0);
        assembly { sel := mload(add(ret, 32)) }
    }
}

interface IAirdropCurve {
    function AIRDROP_ROOT() external view returns (bytes32);
    function AIRDROP_TOTAL() external view returns (uint256);
    function claimAirdrop(bytes32[] calldata proof, uint256 index, uint256 allocation, uint256 amount, bytes32 commit) external;
}
