// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {BlockHashLib} from "solady/utils/BlockHashLib.sol";
import {ReceiptProof} from "../src/ReceiptProof.sol";

/// The library's functions as external calls, so a test can expect their reverts.
contract ReceiptProofHarness {
    function get(bytes32 root, bytes memory key, bytes[] memory proof) external pure returns (bytes memory) {
        return ReceiptProof.get(root, key, proof);
    }

    function hasLog(bytes memory receipt, address emitter, bytes32[] memory topics) external pure returns (bool) {
        return ReceiptProof.hasLog(receipt, emitter, topics, false);
    }

    function hasLogNot(bytes memory receipt, address emitter, bytes32[] memory topics) external pure returns (bool) {
        return ReceiptProof.hasLog(receipt, emitter, topics, true);
    }

    function receiptsRoot(bytes calldata header) external pure returns (bytes32) {
        return BlockHashLib.toShortHeader(header).receiptsRoot;
    }

    function verifyBlock(bytes calldata header, uint256 n) external view returns (bytes32) {
        return BlockHashLib.verifyBlock(header, n);
    }
}

/// EIP-2935's history contract, for a test: answers the 32-byte block number it's called with from what it was told.
contract HistoryStub {
    mapping(uint256 => bytes32) public hashes;

    function set(uint256 n, bytes32 h) external {
        hashes[n] = h;
    }

    fallback(bytes calldata data) external returns (bytes memory) {
        return abi.encode(hashes[abi.decode(data, (uint256))]);
    }
}

/// ReceiptProof against real mainnet data (fixtures/receipt_proofs.json, from tools/receipt-fixtures.mjs): receipts
/// of every transaction type, at one- and two-byte trie keys, each with its proof, and the blocks' headers.
contract ReceiptProofTest is Test {
    ReceiptProofHarness h;
    string json;
    uint256 n;

    function setUp() public {
        h = new ReceiptProofHarness();
        json = vm.readFile("fixtures/receipt_proofs.json");
        while (vm.keyExistsJson(json, string.concat(".cases[", vm.toString(n), "]"))) ++n;
        assertGt(n, 8, "fixtures");
    }

    function _s(uint256 i, string memory k) internal pure returns (string memory) {
        return string.concat(".cases[", vm.toString(i), "].", k);
    }

    function _case(uint256 i)
        internal
        view
        returns (bytes32 root, bytes memory key, bytes[] memory proof, bytes memory receipt)
    {
        root = vm.parseJsonBytes32(json, _s(i, "root"));
        key = vm.parseJsonBytes(json, _s(i, "key"));
        proof = vm.parseJsonBytesArray(json, _s(i, "proof"));
        receipt = vm.parseJsonBytes(json, _s(i, "receipt"));
    }

    function test_every_real_proof_reads_its_receipt() public view {
        for (uint256 i; i < n; ++i) {
            (bytes32 root, bytes memory key, bytes[] memory proof, bytes memory receipt) = _case(i);
            assertEq(h.get(root, key, proof), receipt, "receipt");
        }
    }

    /// The fixtures walk every shape a receipts-trie proof can take (the fifth review found extension nodes, odd paths
    /// and three-byte keys untested): a regenerated set that loses one fails here.
    function test_the_fixtures_cover_every_trie_shape() public view {
        bool extEven; bool extOdd; bool leafOdd; bool leafEven; bool key3;
        for (uint256 i; i < n; ++i) {
            string[] memory sh = vm.parseJsonStringArray(json, _s(i, "shapes"));
            for (uint256 k; k < sh.length; ++k) {
                bytes32 h = keccak256(bytes(sh[k]));
                if (h == keccak256("extension-even")) extEven = true;
                if (h == keccak256("extension-odd")) extOdd = true;
                if (h == keccak256("leaf-odd")) leafOdd = true;
                if (h == keccak256("leaf-even")) leafEven = true;
            }
            if (vm.parseJsonUint(json, _s(i, "keyBytes")) == 3) key3 = true;
        }
        assertTrue(extEven && extOdd && leafOdd && leafEven && key3, "a trie shape is missing from the fixtures");
    }

    function test_real_logs_are_found_and_lookalikes_are_not() public view {
        uint256 checked;
        for (uint256 i; i < n; ++i) {
            if (!vm.parseJsonBool(json, _s(i, "hasLog"))) continue;
            (,,, bytes memory receipt) = _case(i);
            address emitter = vm.parseJsonAddress(json, _s(i, "emitter"));
            bytes32[] memory topics = vm.parseJsonBytes32Array(json, _s(i, "topics"));
            assertTrue(h.hasLog(receipt, emitter, topics), "the real log");
            assertFalse(h.hasLog(receipt, address(uint160(emitter) ^ 1), topics), "another emitter");
            bytes32[] memory other = new bytes32[](topics.length);
            for (uint256 k; k < topics.length; ++k) other[k] = topics[k];
            other[topics.length - 1] = bytes32(uint256(topics[topics.length - 1]) ^ 1);
            assertFalse(h.hasLog(receipt, emitter, other), "a changed topic");
            bytes32[] memory fewer = new bytes32[](topics.length - 1);
            for (uint256 k; k + 1 < topics.length; ++k) fewer[k] = topics[k];
            assertFalse(h.hasLog(receipt, emitter, fewer), "fewer topics");
            // "All but the last match, and the last differs": a changed last topic passes it. (The real topics may pass it
            // too: a receipt often holds several logs from one emitter, like transfers to different wallets.)
            assertTrue(h.hasLogNot(receipt, emitter, other), "a changed last topic differs");
            if (topics.length > 1) {
                bytes32[] memory early = new bytes32[](topics.length);
                for (uint256 k; k < topics.length; ++k) early[k] = topics[k];
                early[0] = bytes32(uint256(topics[0]) ^ 1);
                early[topics.length - 1] = other[topics.length - 1];
                assertFalse(h.hasLogNot(receipt, emitter, early), "an earlier topic must still match");
            }
            ++checked;
        }
        assertGt(checked, 6);
    }

    function test_real_headers_hash_to_their_blocks_and_carry_the_root() public view {
        for (uint256 i; i < n; ++i) {
            bytes memory header = vm.parseJsonBytes(json, _s(i, "header"));
            assertEq(keccak256(header), vm.parseJsonBytes32(json, _s(i, "blockHash")), "hash");
            assertEq(h.receiptsRoot(header), vm.parseJsonBytes32(json, _s(i, "root")), "receiptsRoot");
        }
    }

    function test_a_header_checks_out_only_for_its_own_block() public {
        bytes memory header = vm.parseJsonBytes(json, _s(0, "header"));
        uint256 num = vm.parseJsonUint(json, _s(0, "blockNumber"));
        bytes32 hash = vm.parseJsonBytes32(json, _s(0, "blockHash"));
        // Recent (BLOCKHASH).
        vm.roll(num + 10);
        vm.setBlockhash(num, hash);
        assertEq(h.verifyBlock(header, num), hash);
        vm.expectRevert(BlockHashLib.BlockHashMismatch.selector);
        h.verifyBlock(header, num - 1);
        // Older: EIP-2935's history.
        vm.roll(num + 1000);
        HistoryStub stub = new HistoryStub();
        vm.etch(BlockHashLib.HISTORY_STORAGE_ADDRESS, address(stub).code);
        HistoryStub(payable(BlockHashLib.HISTORY_STORAGE_ADDRESS)).set(num, hash);
        assertEq(h.verifyBlock(header, num), hash);
        // Beyond anything the chain still knows: zero, so no header matches.
        vm.expectRevert(BlockHashLib.BlockHashMismatch.selector);
        h.verifyBlock(header, num + 1);
        // A changed header.
        header[200] = bytes1(uint8(header[200]) ^ 1);
        vm.expectRevert(BlockHashLib.BlockHashMismatch.selector);
        h.verifyBlock(header, num);
    }

    function test_a_tampered_node_fails() public {
        for (uint256 i; i < n; ++i) {
            (bytes32 root, bytes memory key, bytes[] memory proof,) = _case(i);
            uint256 j = proof.length - 1;
            proof[j][proof[j].length / 2] = bytes1(uint8(proof[j][proof[j].length / 2]) ^ 0x40);
            vm.expectRevert(ReceiptProof.BadProof.selector);
            h.get(root, key, proof);
        }
    }

    function test_a_cut_or_padded_proof_fails() public {
        (bytes32 root, bytes memory key, bytes[] memory proof,) = _case(n - 1);
        bytes[] memory cut = new bytes[](proof.length - 1);
        for (uint256 k; k < cut.length; ++k) cut[k] = proof[k];
        vm.expectRevert(ReceiptProof.BadProof.selector);
        h.get(root, key, cut);
        bytes[] memory padded = new bytes[](proof.length + 1);
        for (uint256 k; k < proof.length; ++k) padded[k] = proof[k];
        padded[proof.length] = proof[proof.length - 1];
        vm.expectRevert(ReceiptProof.BadProof.selector);
        h.get(root, key, padded);
    }

    function test_a_proof_doesnt_serve_another_key() public {
        (bytes32 root, bytes memory key, bytes[] memory proof,) = _case(n - 1);
        bytes memory other = bytes.concat(key);
        other[other.length - 1] = bytes1(uint8(other[other.length - 1]) ^ 1);
        vm.expectRevert(ReceiptProof.BadProof.selector);
        h.get(root, other, proof);
        vm.expectRevert(ReceiptProof.BadProof.selector);
        h.get(root, bytes.concat(key, hex"00"), proof); // a longer key
    }

    function test_a_proof_needs_the_right_root() public {
        (bytes32 root, bytes memory key, bytes[] memory proof,) = _case(0);
        vm.expectRevert(ReceiptProof.BadProof.selector);
        h.get(bytes32(uint256(root) ^ 1), key, proof);
    }

    function test_a_failed_transactions_receipt_shows_no_log() public view {
        // A real receipt with a log, rewritten as failed (status empty): hasLog says no without looking at logs.
        for (uint256 i; i < n; ++i) {
            if (!vm.parseJsonBool(json, _s(i, "hasLog"))) continue;
            (,,, bytes memory receipt) = _case(i);
            uint256 at = uint8(receipt[0]) < 0x80 ? 1 : 0;
            (, uint256 start,,) = ReceiptProof.item(receipt, at);
            assertEq(uint8(receipt[start]), 0x01, "status byte");
            receipt[start] = 0x80; // same length: an empty string
            assertFalse(
                h.hasLog(receipt, vm.parseJsonAddress(json, _s(i, "emitter")), vm.parseJsonBytes32Array(json, _s(i, "topics")))
            );
            return;
        }
    }

    /// Random bytes never pass as a proof of anything: the root must be the first node's hash.
    function testFuzz_random_nodes_fail(bytes memory node, bytes memory key) public {
        bytes[] memory proof = new bytes[](1);
        proof[0] = node;
        vm.assume(key.length > 0 && key.length < 40);
        bytes32 root = keccak256(abi.encode("not", node));
        vm.expectRevert(ReceiptProof.BadProof.selector);
        h.get(root, key, proof);
    }

    /// Random bytes as a receipt: an answer or a clean revert, never a wrong "yes" for a log it doesn't hold.
    function testFuzz_random_receipts_dont_invent_logs(bytes memory receipt) public view {
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = keccak256("a topic nobody wrote");
        try h.hasLog(receipt, address(0xBEEF), topics) returns (bool found) {
            assertFalse(found);
        } catch {}
    }
}
