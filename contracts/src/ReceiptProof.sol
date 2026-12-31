// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

/// @title ReceiptProof
/// @notice Reads one transaction receipt out of a block's receipts trie, from a Merkle-Patricia proof, and looks for a
///         log in it. The caller checks the trie's root against a block header it has verified (BlockHashLib), so the
///         receipt is the chain's own data: whoever submits the proof chooses only which receipt to show.
/// @dev    RLP is read strictly (canonical lengths, no trailing bytes) and the trie walk accepts only 32-byte hash
///         references. A receipts trie never embeds a node under 32 bytes (every leaf carries a 256-byte bloom), so a
///         proof that needs an inline node is refused rather than half-supported.
library ReceiptProof {
    /// @dev Malformed RLP.
    error BadRlp();
    /// @dev The proof doesn't lead from the root to a value under the key.
    error BadProof();
    /// @dev The value isn't a receipt.
    error BadReceipt();

    // ───────────── RLP ─────────────

    /// @dev The item at `at` in `b`: whether it's a list, where its payload starts, its length, and where the item ends.
    function item(bytes memory b, uint256 at)
        internal
        pure
        returns (bool list, uint256 start, uint256 len, uint256 end)
    {
        if (at >= b.length) revert BadRlp();
        uint256 p = uint8(b[at]);
        if (p < 0x80) return (false, at, 1, at + 1); // a single byte is its own payload
        if (p < 0xb8) {
            len = p - 0x80;
            start = at + 1;
            if (len == 1 && (start >= b.length || uint8(b[start]) < 0x80)) revert BadRlp(); // should be a bare byte
        } else if (p < 0xc0) {
            uint256 ll = p - 0xb7;
            len = _length(b, at + 1, ll);
            start = at + 1 + ll;
        } else if (p < 0xf8) {
            list = true;
            len = p - 0xc0;
            start = at + 1;
        } else {
            list = true;
            uint256 ll = p - 0xf7;
            len = _length(b, at + 1, ll);
            start = at + 1 + ll;
        }
        end = start + len;
        if (end > b.length) revert BadRlp();
    }

    /// @dev A long item's length: `ll` big-endian bytes, at most 4, no leading zero, and at least 56 (else it'd be short).
    function _length(bytes memory b, uint256 at, uint256 ll) private pure returns (uint256 len) {
        if (ll > 4 || at + ll > b.length || uint8(b[at]) == 0) revert BadRlp();
        for (uint256 i; i < ll; ++i) {
            len = (len << 8) | uint8(b[at + i]);
        }
        if (len < 56) revert BadRlp();
    }

    /// @dev The positions of the items inside the list at `at`; none may run past the list's end.
    function items(bytes memory b, uint256 at) internal pure returns (uint256[] memory out) {
        (bool list, uint256 start,, uint256 end) = item(b, at);
        if (!list) revert BadRlp();
        uint256 n;
        for (uint256 p = start; p < end; ++n) {
            (,,, uint256 e) = item(b, p);
            p = e;
            if (p > end) revert BadRlp();
        }
        out = new uint256[](n);
        uint256 q = start;
        for (uint256 i; i < n; ++i) {
            out[i] = q;
            (,,, q) = item(b, q);
        }
    }

    /// @dev The string item at `at`, as a bytes32 (it must be exactly 32 bytes).
    function word(bytes memory b, uint256 at) internal pure returns (bytes32 w) {
        (bool list, uint256 start, uint256 len,) = item(b, at);
        if (list || len != 32) revert BadRlp();
        assembly ("memory-safe") {
            w := mload(add(add(b, 0x20), start))
        }
    }

    /// @dev The string item at `at`, copied out.
    function str(bytes memory b, uint256 at) internal pure returns (bytes memory s) {
        (bool list, uint256 start, uint256 len,) = item(b, at);
        if (list) revert BadRlp();
        s = new bytes(len);
        assembly ("memory-safe") {
            mcopy(add(s, 0x20), add(add(b, 0x20), start), len)
        }
    }

    // ───────────── the trie ─────────────

    /// @notice The value stored under `key` in the Merkle-Patricia trie whose root is `root`, given the proof's nodes
    ///         from the root down. Reverts unless every node hashes to the reference its parent holds and the path
    ///         ends at a value under exactly `key`.
    function get(bytes32 root, bytes memory key, bytes[] memory proof) internal pure returns (bytes memory) {
        bytes32 want = root;
        uint256 nib; // nibbles of `key` consumed so far
        uint256 total = key.length * 2;
        for (uint256 i; i < proof.length; ++i) {
            bytes memory node = proof[i];
            if (keccak256(node) != want) revert BadProof();
            (,,, uint256 end) = item(node, 0);
            if (end != node.length) revert BadProof();
            uint256[] memory it = items(node, 0);
            bool last = i + 1 == proof.length;
            if (it.length == 17) {
                // A branch: the next nibble picks the child; with the key used up, the value is its 17th item.
                if (nib == total) {
                    if (!last) revert BadProof();
                    bytes memory v = str(node, it[16]);
                    if (v.length == 0) revert BadProof();
                    return v;
                }
                want = _ref(node, it[_nibble(key, nib++)]);
            } else if (it.length == 2) {
                // A leaf or an extension: a hex-prefixed path that must match the key's next nibbles.
                (bool l, uint256 ps, uint256 pl,) = item(node, it[0]);
                if (l || pl == 0) revert BadProof();
                uint256 first = uint8(node[ps]);
                uint256 flag = first >> 4;
                if (flag > 3) revert BadProof();
                bool odd = flag & 1 == 1;
                if (!odd && first & 0x0f != 0) revert BadProof();
                uint256 plen = (pl - 1) * 2 + (odd ? 1 : 0);
                if (nib + plen > total) revert BadProof();
                if (odd) {
                    if (first & 0x0f != _nibble(key, nib)) revert BadProof();
                    ++nib;
                }
                for (uint256 k = 1; k < pl; ++k) {
                    uint256 byt = uint8(node[ps + k]);
                    if (byt >> 4 != _nibble(key, nib) || byt & 0x0f != _nibble(key, nib + 1)) revert BadProof();
                    nib += 2;
                }
                if (flag >= 2) {
                    // A leaf: the key must end here, and so must the proof.
                    if (nib != total || !last) revert BadProof();
                    bytes memory v = str(node, it[1]);
                    if (v.length == 0) revert BadProof();
                    return v;
                }
                if (plen == 0) revert BadProof(); // an extension always has a path
                want = _ref(node, it[1]);
            } else {
                revert BadProof();
            }
        }
        revert BadProof(); // the proof ran out before reaching a value
    }

    /// @dev A child reference: a 32-byte hash. Empty (no such child) or an inline node is refused.
    function _ref(bytes memory node, uint256 at) private pure returns (bytes32) {
        (bool list,, uint256 len,) = item(node, at);
        if (list || len != 32) revert BadProof();
        return word(node, at);
    }

    function _nibble(bytes memory key, uint256 n) private pure returns (uint256) {
        uint256 b = uint8(key[n / 2]);
        return n % 2 == 0 ? b >> 4 : b & 0x0f;
    }

    // ───────────── receipts ─────────────

    /// @notice Whether `receipt` (a value from a receipts trie: legacy, or a type byte then the RLP) is a successful
    ///         transaction's and holds a log emitted by `emitter` with as many topics as `topics`, matching them all
    ///         (`lastDiffers` false), or matching all but the last, which must differ from `topics`' last (true).
    function hasLog(bytes memory receipt, address emitter, bytes32[] memory topics, bool lastDiffers)
        internal
        pure
        returns (bool)
    {
        if (receipt.length == 0) revert BadReceipt();
        uint256 at;
        uint256 t = uint8(receipt[0]);
        if (t < 0x80) {
            if (t == 0) revert BadReceipt(); // EIP-2718: typed receipts are 0x01..0x7f; legacy ones are bare RLP
            at = 1;
        }
        (bool list,,, uint256 end) = item(receipt, at);
        if (!list || end != receipt.length) revert BadReceipt();
        uint256[] memory r = items(receipt, at); // [status, cumulativeGasUsed, logsBloom, logs]
        if (r.length != 4) revert BadReceipt();
        // Status: 1 (one byte) succeeded; empty failed (a failed transaction has no logs anyway).
        (bool sl, uint256 ss, uint256 slen,) = item(receipt, r[0]);
        if (sl || slen != 1 || uint8(receipt[ss]) != 1) return false;
        uint256[] memory logs = items(receipt, r[3]);
        for (uint256 i; i < logs.length; ++i) {
            uint256[] memory lg = items(receipt, logs[i]); // [address, topics, data]
            if (lg.length != 3) revert BadReceipt();
            (bool al, uint256 as_, uint256 alen,) = item(receipt, lg[0]);
            if (al || alen != 20) revert BadReceipt();
            address a;
            assembly ("memory-safe") {
                a := shr(96, mload(add(add(receipt, 0x20), as_)))
            }
            if (a != emitter) continue;
            uint256[] memory tp = items(receipt, lg[1]);
            if (tp.length != topics.length || tp.length == 0) continue;
            bool same = true;
            uint256 last = tp.length - 1;
            for (uint256 k; k < last && same; ++k) {
                same = word(receipt, tp[k]) == topics[k];
            }
            if (same && (word(receipt, tp[last]) == topics[last]) != lastDiffers) return true;
        }
        return false;
    }
}
