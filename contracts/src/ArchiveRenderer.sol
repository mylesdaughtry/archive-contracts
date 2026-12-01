// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";

/// @notice Draws one Archive's token image. Deployed once and shared by every piece in the series.
interface IArchiveRenderer {
    /// @param seed      The piece's number (N° 001–512), which seeds its archivist.
    /// @param files     Files it holds now (0 = unminted or redeemed: an empty archive).
    /// @param earnedBps Fee growth of its backing since mint, in basis points (printed in the footer).
    /// @return svg      A complete standalone SVG document.
    function tokenSvg(uint32 seed, uint256 files, uint256 earnedBps) external view returns (string memory svg);
}

/// @title ArchiveRenderer
/// @notice On-chain port of art/render-archive.mjs: the seeded archivist (a 4→8→2 tanh network whose output weights
///         drift as it matures), its files (R×R, R = 3..9), the 12×12 volume covers (a majority vote of each volume's
///         20 files), the collection (a vote across bound volumes, 12×12 → 28×28), and the 1080×1080 token layout.
///
///         Parity with the JS: the PRNG (mulberry32) and the palette shuffle are exact 32-bit ports; the network runs
///         in 1e18 fixed point. Two exact identities keep it cheap: tanh(base + z·w) = (T + S)/(1 + T·S), so each
///         pixel's T = tanh(base) and each file's S = tanh(z·w) are computed once and every (pixel, file) evaluation
///         is a few multiplies; and the output tanh is skipped by comparing pre-activations against atanh of the
///         JS thresholds. The pixels match the JS float renderer for every seed 1–512 (see test/ArchiveRenderer.t.sol).
///
///         The SVG differs from the JS bytes but not in look: each pixel image is a nested <svg> in integer pixel
///         units, a background rect plus one path of horizontal runs per colour, with crisp edges.
contract ArchiveRenderer is IArchiveRenderer {
    uint256 internal constant M32 = 0xffffffff;
    int256 internal constant WAD = 1e18;
    int256 internal constant TWO_PI = 6283185307179586477;
    int256 internal constant PI = 3141592653589793238;
    int256 internal constant HALF_PI = 1570796326794896619;
    /// @dev Room for the largest possible SVG (every pixel its own run) plus slack for 32-byte word writes.
    uint256 internal constant CAP = 65536;

    /// @dev The six accent colours (JS `all`), 6 hex digits each.
    bytes internal constant ACCENTS = "E4452F2A4FD6F2B92E1D8F63E07BA67A56C9";
    bytes internal constant MONO = "font-family=\"'JetBrains Mono', 'DejaVu Sans Mono', monospace\"";

    /// @dev Everything the image needs: the palette (3 accent indices, byte k = palette slot k) and the pixels.
    struct Art {
        uint256 files; // F, 0..100
        uint256 bound; // volumes bound, 0..5
        uint256 pal;
        bytes covers; // bound × 144 (12×12 each)
        bytes collection; // (8 + 4·bound)², empty if bound = 0
        bytes open; // the open volume's files, concatenated
        bytes openR; // each open file's R
    }

    function tokenSvg(uint32 seed, uint256 files, uint256 earnedBps) external pure returns (string memory) {
        return _svg(_art(seed, files > 100 ? 100 : files), seed, earnedBps);
    }

    // ───────────────────────────── the archivist ─────────────────────────────

    /// @dev One step of the JS mulberry32 stream: returns the new state and the 32-bit output.
    function _rnd(uint256 a) internal pure returns (uint256, uint256) {
        unchecked {
            a = (a + 0x6D2B79F5) & M32;
            uint256 t = a;
            t = ((t ^ (t >> 15)) * (t | 1)) & M32;
            t ^= (t + (((t ^ (t >> 7)) * (t | 61)) & M32)) & M32;
            return (a, (t ^ (t >> 14)) & M32);
        }
    }

    /// @dev The seed's weights (WAD) and palette, in the JS draw order:
    ///      w[k·8 + j] = W1[k][j] (k < 4), w[32 + j] = b1[j], w[40 + 2j + i] = W2[j][i], w[56 + 2j + i] = D[j][i].
    ///      `pal` byte k (k < 3) is the accent index of palette slot k.
    function _net(uint32 seed) internal pure returns (int256[] memory w, uint256 pal) {
        w = new int256[](72);
        uint256 a = (uint256(seed) * 9973 + 17) & M32;
        uint256 r;
        for (uint256 n; n < 72; ++n) {
            (a, r) = _rnd(a);
            w[n] = (int256(r) * 2 - 4294967296) * 18e17 / 4294967296; // (rnd·2 − 1)·1.8
        }
        uint256 order = 0x050403020100; // all[i] at byte i
        for (uint256 i = 5; i > 0; --i) {
            (a, r) = _rnd(a);
            uint256 j = (r * (i + 1)) >> 32; // floor(rnd·(i+1)), exact
            uint256 bi = (order >> (8 * i)) & 0xff;
            uint256 bj = (order >> (8 * j)) & 0xff;
            order = (order & ~(uint256(0xff) << (8 * i)) & ~(uint256(0xff) << (8 * j))) | (bj << (8 * i)) | (bi << (8 * j));
        }
        pal = order & 0xffffff;
    }

    /// @dev tanh in WAD, from solady's expWad.
    function _tanh(int256 x) internal pure returns (int256 t) {
        bool neg = x < 0;
        if (neg) x = -x;
        if (x >= 40e18) {
            t = WAD;
        } else {
            int256 e = FixedPointMathLib.expWad(2 * x);
            t = (e - WAD) * WAD / (e + WAD);
        }
        if (neg) t = -t;
    }

    /// @dev sin in WAD for x ≥ 0: reduce to [−π/2, π/2], then Taylor to below 1 wei.
    function _sin(int256 x) internal pure returns (int256 s) {
        x %= TWO_PI;
        if (x > PI) x -= TWO_PI;
        if (x > HALF_PI) x = PI - x;
        else if (x < -HALF_PI) x = -PI - x;
        int256 x2 = x * x / WAD;
        int256 term = x;
        s = x;
        for (int256 n = 2; term != 0; n += 2) {
            term = -term * x2 / WAD / (n * (n + 1));
            s += term;
        }
    }

    /// @dev Per-file constants for files 0..n−1 (24 words each): S_j = tanh(z(i)·W1[3][j]) at [0, 8),
    ///      W2[j][0] + m(i)·D[j][0] at [8, 16), W2[j][1] + m(i)·D[j][1] at [16, 24). `rs[i]` = the file's R.
    ///      m(i) = 1 − e^(−i/10) is the archivist's maturity, z(i) = sin(0.9·i + 0.05·seed).
    function _files(int256[] memory w, uint32 seed, uint256 n) internal pure returns (int256[] memory fd, bytes memory rs) {
        fd = new int256[](n * 24);
        rs = new bytes(n);
        unchecked {
            for (uint256 i; i < n; ++i) {
                int256 m = WAD - FixedPointMathLib.expWad(-int256(i) * 1e17);
                int256 z = _sin(int256(i) * 9e17 + int256(uint256(seed)) * 5e16);
                uint256 o = i * 24;
                for (uint256 j; j < 8; ++j) {
                    _set(fd, o + j, _tanh(z * _at(w, 24 + j) / WAD));
                    _set(fd, o + 8 + j, _at(w, 40 + 2 * j) + m * _at(w, 56 + 2 * j) / WAD);
                    _set(fd, o + 16 + j, _at(w, 41 + 2 * j) + m * _at(w, 57 + 2 * j) / WAD);
                }
                uint256 R = 3 + uint256(m * 7 / WAD);
                /// @solidity memory-safe-assembly
                assembly {
                    mstore8(add(add(rs, 0x20), i), R)
                }
            }
        }
    }

    /// @dev Per-pixel constants for an R×R grid (8 words per pixel p = y·R + x):
    ///      T_j = tanh(b1[j] + 1.5u·W1[0][j] + 1.5v·W1[1][j] + √(u²+v²)·W1[2][j]), u = (x+½)/R·2 − 1, v likewise.
    function _grid(int256[] memory w, uint256 R) internal pure returns (int256[] memory T) {
        T = new int256[](R * R * 8);
        unchecked {
            int256 r2 = int256(2 * R);
            uint256 o;
            for (uint256 y; y < R; ++y) {
                int256 b = int256(2 * y + 1) - int256(R);
                for (uint256 x; x < R; ++x) {
                    int256 a = int256(2 * x + 1) - int256(R);
                    int256 rad = int256(FixedPointMathLib.sqrt(uint256(a * a + b * b) * 1e36)) / int256(R);
                    for (uint256 j; j < 8; ++j) {
                        _set(T, o++, _tanh(_at(w, 32 + j) + (3 * a * _at(w, j) + 3 * b * _at(w, 8 + j)) / r2 + rad * _at(w, 16 + j) / WAD));
                    }
                }
            }
        }
    }

    function _at(int256[] memory a, uint256 i) internal pure returns (int256 v) {
        /// @solidity memory-safe-assembly
        assembly {
            v := mload(add(add(a, 0x20), shl(5, i)))
        }
    }

    function _set(int256[] memory a, uint256 i, int256 v) internal pure {
        /// @solidity memory-safe-assembly
        assembly {
            mstore(add(add(a, 0x20), shl(5, i)), v)
        }
    }

    /// @dev Colours pixels [0, npx) of grid T into out[off..]: each pixel is the vote of files [first, first + nf)
    ///      (nf = 1 gives that file's own colour). Colour per (pixel, file): with pre = Σ_j h_j·C_j and
    ///      h_j = (T_j + S_j)/(1 + T_j·S_j): ink if tanh(pre0) > 0.55, else accent 2 + ⌊(tanh(pre1)+1)/2·2.999⌋ if
    ///      tanh(pre0) > −0.15, else paper. Compared as pre against atanh(threshold), at 1e36 scale.
    function _paint(int256[] memory T, uint256 npx, int256[] memory fd, uint256 first, uint256 nf, bytes memory out, uint256 off)
        internal
        pure
    {
        /// @solidity memory-safe-assembly
        assembly {
            let fE := add(add(add(fd, 0x20), mul(first, 768)), mul(nf, 768))
            for { let p := 0 } lt(p, npx) { p := add(p, 1) } {
                let tp := add(add(T, 0x20), shl(8, p)) // T_j of pixel p, then S_j / C0_j / C1_j of each file (h_j in t)
                // The tally lives in scratch memory: a store in the loop keeps the optimizer from hoisting the 8 T_j
                // onto the stack, which overflows it once this is inlined into a caller with live locals.
                mstore(0x00, 0)
                for { let fp := add(add(fd, 0x20), mul(first, 768)) } lt(fp, fE) { fp := add(fp, 768) } {
                    mstore(0x00, add(mload(0x00), shl(shl(3, ev(tp, fp)), 1)))
                }
                mstore8(add(add(add(out, 0x20), off), p), vote(mload(0x00)))
            }
            // Colour of one (pixel, file): h_j = (T_j + S_j)/(1 + T_j·S_j) = tanh(base_j + z·W1[3][j]), unrolled over j.
            function ev(tp, fp) -> c {
            let t := mload(tp)
            let s := mload(fp)
            t := sdiv(mul(add(t, s), 1000000000000000000), add(1000000000000000000, sdiv(mul(t, s), 1000000000000000000)))
            let pre0 := mul(t, mload(add(fp, 256)))
            let pre1 := mul(t, mload(add(fp, 512)))
            t := mload(add(tp, 32))
            s := mload(add(fp, 32))
            t := sdiv(mul(add(t, s), 1000000000000000000), add(1000000000000000000, sdiv(mul(t, s), 1000000000000000000)))
            pre0 := add(pre0, mul(t, mload(add(fp, 288))))
            pre1 := add(pre1, mul(t, mload(add(fp, 544))))
            t := mload(add(tp, 64))
            s := mload(add(fp, 64))
            t := sdiv(mul(add(t, s), 1000000000000000000), add(1000000000000000000, sdiv(mul(t, s), 1000000000000000000)))
            pre0 := add(pre0, mul(t, mload(add(fp, 320))))
            pre1 := add(pre1, mul(t, mload(add(fp, 576))))
            t := mload(add(tp, 96))
            s := mload(add(fp, 96))
            t := sdiv(mul(add(t, s), 1000000000000000000), add(1000000000000000000, sdiv(mul(t, s), 1000000000000000000)))
            pre0 := add(pre0, mul(t, mload(add(fp, 352))))
            pre1 := add(pre1, mul(t, mload(add(fp, 608))))
            t := mload(add(tp, 128))
            s := mload(add(fp, 128))
            t := sdiv(mul(add(t, s), 1000000000000000000), add(1000000000000000000, sdiv(mul(t, s), 1000000000000000000)))
            pre0 := add(pre0, mul(t, mload(add(fp, 384))))
            pre1 := add(pre1, mul(t, mload(add(fp, 640))))
            t := mload(add(tp, 160))
            s := mload(add(fp, 160))
            t := sdiv(mul(add(t, s), 1000000000000000000), add(1000000000000000000, sdiv(mul(t, s), 1000000000000000000)))
            pre0 := add(pre0, mul(t, mload(add(fp, 416))))
            pre1 := add(pre1, mul(t, mload(add(fp, 672))))
            t := mload(add(tp, 192))
            s := mload(add(fp, 192))
            t := sdiv(mul(add(t, s), 1000000000000000000), add(1000000000000000000, sdiv(mul(t, s), 1000000000000000000)))
            pre0 := add(pre0, mul(t, mload(add(fp, 448))))
            pre1 := add(pre1, mul(t, mload(add(fp, 704))))
            t := mload(add(tp, 224))
            s := mload(add(fp, 224))
            t := sdiv(mul(add(t, s), 1000000000000000000), add(1000000000000000000, sdiv(mul(t, s), 1000000000000000000)))
            pre0 := add(pre0, mul(t, mload(add(fp, 480))))
            pre1 := add(pre1, mul(t, mload(add(fp, 736))))
            c := 0
            switch sgt(pre0, 618381313574463495238040846504585764) // atanh(0.55)
            case 1 { c := 1 }
            default {
                if sgt(pre0, sub(0, 151140435936466799599718955433207224)) { // atanh(−0.15)
                    c :=
                        add(
                            2,
                            add(
                                iszero(slt(pre1, sub(0, 346323527759131533296284748817857294))), // atanh(2/2.999 − 1)
                                iszero(slt(pre1, 347073840446764366336503346242747712)) // atanh(4/2.999 − 1)
                            )
                        )
                }
            }
            }
            // Majority vote, paper weighted 0.6 (×5: paper 3n, colours 5n); a tie with paper goes to the colour.
            function vote(cnt) -> b {
                let vb := mul(3, and(cnt, 0xff))
                for { let k := 1 } lt(k, 5) { k := add(k, 1) } {
                    let vk := mul(5, and(shr(shl(3, k), cnt), 0xff))
                    if or(gt(vk, vb), and(eq(vk, vb), iszero(b))) {
                        b := k
                        vb := vk
                    }
                }
            }
        }
    }

    /// @dev The collection: each pixel votes over the bound covers (its own cell, plus half a vote for a neighbour),
    ///      with the same weighting as `_paint`, in half units (cell 2, neighbour 1).
    function _collection(bytes memory covers, uint256 bound) internal pure returns (bytes memory px) {
        uint256 R = 8 + 4 * bound;
        px = new bytes(R * R);
        /// @solidity memory-safe-assembly
        assembly {
            let cv := add(covers, 0x20)
            let dst := add(px, 0x20)
            let r2 := shl(1, R)
            for { let y := 0 } lt(y, R) { y := add(y, 1) } {
                let cy := div(add(mul(24, y), 12), r2) // ⌊(y+½)/R·12⌋
                if gt(cy, 11) { cy := 11 }
                for { let x := 0 } lt(x, R) { x := add(x, 1) } {
                    let cx := div(add(mul(24, x), 12), r2)
                    if gt(cx, 11) { cx := 11 }
                    let cnt := 0
                    for { let v := 0 } lt(v, bound) { v := add(v, 1) } {
                        let o := add(cv, mul(v, 144))
                        cnt := add(cnt, shl(shl(3, byte(0, mload(add(o, add(mul(cy, 12), cx))))), 2))
                        let nx := add(cx, and(add(add(x, y), v), 1))
                        if gt(nx, 11) { nx := 11 }
                        let ny := add(cy, and(add(x, v), 1))
                        if gt(ny, 11) { ny := 11 }
                        cnt := add(cnt, shl(shl(3, byte(0, mload(add(o, add(mul(ny, 12), nx))))), 1))
                    }
                    let b := 0
                    let vb := mul(3, and(cnt, 0xff))
                    for { let k := 1 } lt(k, 5) { k := add(k, 1) } {
                        let vk := mul(5, and(shr(shl(3, k), cnt), 0xff))
                        if or(gt(vk, vb), and(eq(vk, vb), iszero(b))) {
                            b := k
                            vb := vk
                        }
                    }
                    mstore8(add(dst, add(mul(y, R), x)), b)
                }
            }
        }
    }

    /// @dev The archive of a piece holding F files: covers of the bound volumes, the collection, the open volume.
    function _art(uint32 seed, uint256 F) internal pure returns (Art memory A) {
        A.files = F;
        uint256 bound = F / 20 > 5 ? 5 : F / 20;
        A.bound = bound;
        if (F == 0) return A;
        (int256[] memory w, uint256 pal) = _net(seed);
        A.pal = pal;
        (int256[] memory fd, bytes memory rs) = _files(w, seed, F);
        if (bound != 0) {
            int256[] memory T12 = _grid(w, 12);
            A.covers = new bytes(bound * 144);
            for (uint256 v; v < bound; ++v) _paint(T12, 144, fd, v * 20, 20, A.covers, v * 144);
            A.collection = _collection(A.covers, bound);
        }
        if (F < 100) {
            uint256 n = F - bound * 20;
            A.openR = new bytes(n);
            uint256 total;
            for (uint256 k; k < n; ++k) {
                uint256 R = uint8(rs[bound * 20 + k]);
                A.openR[k] = bytes1(uint8(R));
                total += R * R;
            }
            A.open = new bytes(total);
            int256[] memory T;
            uint256 lastR;
            uint256 off;
            for (uint256 k; k < n; ++k) {
                uint256 R = uint8(A.openR[k]);
                if (R != lastR) (T, lastR) = (_grid(w, R), R); // R never decreases along the files
                _paint(T, R * R, fd, bound * 20 + k, 1, A.open, off);
                off += R * R;
            }
        }
    }

    // ───────────────────────────── the SVG ─────────────────────────────

    /// @dev Append a literal (any length).
    function _s(uint256 p, bytes memory lit) internal pure returns (uint256 q) {
        /// @solidity memory-safe-assembly
        assembly {
            let n := mload(lit)
            mcopy(p, add(lit, 0x20), n)
            q := add(p, n)
        }
    }

    /// @dev Append the first n (≤ 32) bytes of a word.
    function _w(uint256 p, bytes32 word, uint256 n) internal pure returns (uint256) {
        /// @solidity memory-safe-assembly
        assembly {
            mstore(p, word)
        }
        return p + n;
    }

    /// @dev Append v in decimal.
    function _u(uint256 p, uint256 v) internal pure returns (uint256 end) {
        end = p + 1;
        for (uint256 t = v; t >= 10; t /= 10) ++end;
        /// @solidity memory-safe-assembly
        assembly {
            for { let q := end } gt(q, p) {} {
                q := sub(q, 1)
                mstore8(q, add(48, mod(v, 10)))
                v := div(v, 10)
            }
        }
    }

    function _roman(uint256 p, uint256 v) internal pure returns (uint256) {
        if (v == 0) return _w(p, "I", 1);
        if (v == 1) return _w(p, "II", 2);
        if (v == 2) return _w(p, "III", 3);
        if (v == 3) return _w(p, "IV", 2);
        return _w(p, "V", 1);
    }

    /// @dev Colour index (1 ink, 2..4 palette) as 6 hex digits.
    function _hex(uint256 p, uint256 c, uint256 pal) internal pure returns (uint256) {
        if (c == 1) return _w(p, "111111", 6);
        uint256 k = (pal >> (8 * (c - 2))) & 0xff;
        bytes memory a = ACCENTS;
        bytes32 word;
        /// @solidity memory-safe-assembly
        assembly {
            word := mload(add(add(a, 0x20), mul(k, 6)))
        }
        return _w(p, word, 6);
    }

    /// @dev An R×R pixel image at (X, Y), size S, outlined: a nested integer-unit <svg>, one path of runs per colour.
    function _img(uint256 p, bytes memory px, uint256 off, uint256 R, uint256 X, uint256 Y, uint256 S, bytes32 sw, uint256 swLen, uint256 pal)
        internal
        pure
        returns (uint256)
    {
        p = _w(p, '<svg x="', 8);
        p = _u(p, X);
        p = _w(p, '" y="', 5);
        p = _u(p, Y);
        p = _w(p, '" width="', 9);
        p = _u(p, S);
        p = _w(p, '" height="', 10);
        p = _u(p, S);
        p = _w(p, '" viewBox="0 0 ', 15);
        p = _u(p, R);
        p = _w(p, " ", 1);
        p = _u(p, R);
        p = _s(p, '" shape-rendering="crispEdges"><rect width="');
        p = _u(p, R);
        p = _w(p, '" height="', 10);
        p = _u(p, R);
        p = _w(p, '" fill="#F7F5EF"/>', 18);
        for (uint256 c = 1; c < 5; ++c) {
            bool open;
            for (uint256 y; y < R; ++y) {
                uint256 row = off + y * R;
                for (uint256 x; x < R;) {
                    if (uint8(px[row + x]) != c) {
                        ++x;
                        continue;
                    }
                    uint256 x0 = x;
                    while (x < R && uint8(px[row + x]) == c) ++x;
                    if (!open) {
                        p = _w(p, '<path fill="#', 13);
                        p = _hex(p, c, pal);
                        p = _w(p, '" d="', 5);
                        open = true;
                    }
                    p = _w(p, "M", 1);
                    p = _u(p, x0);
                    p = _w(p, " ", 1);
                    p = _u(p, y);
                    p = _w(p, "h", 1);
                    p = _u(p, x - x0);
                    p = _w(p, "v1h-", 4);
                    p = _u(p, x - x0);
                    p = _w(p, "z", 1);
                }
            }
            if (open) p = _w(p, '"/>', 3);
        }
        p = _w(p, '</svg><rect x="', 15);
        p = _u(p, X);
        p = _w(p, '" y="', 5);
        p = _u(p, Y);
        p = _w(p, '" width="', 9);
        p = _u(p, S);
        p = _w(p, '" height="', 10);
        p = _u(p, S);
        p = _s(p, '" fill="none" stroke="#111111" stroke-width="');
        p = _w(p, sw, swLen);
        return _w(p, '"/>', 3);
    }

    /// @dev An empty slot: a dashed square (stroke 2, or 1.5 for the file row).
    function _dash(uint256 p, uint256 X, uint256 Y, uint256 S, bool thin) internal pure returns (uint256) {
        p = _w(p, '<rect x="', 9);
        if (thin) {
            p = _u(p, X);
            p = _w(p, '.75" y="', 8);
            p = _u(p, Y);
            p = _w(p, '.75" width="', 12);
            p = _u(p, S - 2);
            p = _w(p, '.5" height="', 12);
            p = _u(p, S - 2);
            p = _w(p, '.5', 2);
        } else {
            p = _u(p, X + 1);
            p = _w(p, '" y="', 5);
            p = _u(p, Y + 1);
            p = _w(p, '" width="', 9);
            p = _u(p, S - 2);
            p = _w(p, '" height="', 10);
            p = _u(p, S - 2);
        }
        p = _s(p, '" fill="none" stroke="#B9B6AC" stroke-width="');
        p = thin ? _w(p, "1.5", 3) : _w(p, "2", 1);
        return _w(p, '" stroke-dasharray="6 5"/>', 26);
    }

    /// @dev `<text x=".." y=".." MONO font-size="..` up to the size value.
    function _text(uint256 p, uint256 X, uint256 Y) internal pure returns (uint256) {
        p = _w(p, '<text x="', 9);
        p = _u(p, X);
        p = _w(p, '" y="', 5);
        p = _u(p, Y);
        p = _w(p, '" ', 2);
        p = _s(p, MONO);
        return _w(p, ' font-size="', 12);
    }

    function _svg(Art memory A, uint32 seed, uint256 bps) internal pure returns (string memory out) {
        bytes memory buf = new bytes(CAP);
        uint256 p;
        uint256 start;
        /// @solidity memory-safe-assembly
        assembly {
            start := add(buf, 0x20)
        }
        p = _s(start, '<svg xmlns="http://www.w3.org/2000/svg" width="1080" height="1080" viewBox="0 0 1080 1080">');
        p = _s(p, '<rect width="1080" height="1080" fill="#FAFAF7"/>');
        p = _text(p, 56, 76);
        p = _s(p, '14" letter-spacing="4" fill="#111111">ARCHIVE</text>');
        p = _text(p, 1024, 76);
        p = _s(p, unicode'14" letter-spacing="4" fill="#111111" text-anchor="end">N° ');
        if (seed < 100) p = _w(p, seed < 10 ? bytes32("00") : bytes32("0"), seed < 10 ? 2 : 1);
        p = _u(p, seed);
        p = _w(p, "</text>", 7);

        uint256 bound = A.bound;
        uint256 F = A.files;
        p = bound != 0 ? _img(p, A.collection, 0, 8 + 4 * bound, 56, 112, 600, "3", 1, A.pal) : _dash(p, 56, 112, 600, false);
        for (uint256 v; v < 5; ++v) {
            uint256 x = 696 + (v % 2) * 180;
            uint256 y = 112 + (v / 2) * 196;
            p = v < bound ? _img(p, A.covers, v * 144, 12, x, y, 148, "2", 1, A.pal) : _dash(p, x, y, 148, false);
            p = _text(p, x, y + 166);
            p = v < bound ? _s(p, '11" fill="#111111">VOL. ') : _s(p, '11" fill="#8A877E">VOL. ');
            p = _roman(p, v);
            if (v < bound) p = _s(p, unicode" · 20 FILES");
            else if (v == bound && F < 100 && F != 0) p = _s(p, unicode" · OPEN");
            p = _w(p, "</text>", 7);
        }
        uint256 nOpen = A.openR.length;
        uint256 off;
        for (uint256 k; k < 20; ++k) {
            uint256 x = 56 + k * 48;
            if (k < nOpen) {
                uint256 R = uint8(A.openR[k]);
                p = _img(p, A.open, off, R, x, 752, 40, "1.5", 3, A.pal);
                off += R * R;
            } else {
                p = _dash(p, x, 752, 40, true);
            }
        }
        p = _s(p, '<line x1="56" y1="958" x2="1024" y2="958" stroke="#111111" stroke-width="2"/>');
        p = _text(p, 56, 988);
        p = _s(p, '13" letter-spacing="1" fill="#111111">+');
        p = _u(p, bps / 100);
        p = _w(p, ".", 1);
        if (bps % 100 < 10) p = _w(p, "0", 1);
        p = _u(p, bps % 100);
        p = _w(p, "% EARNED</text>", 15);
        p = _text(p, 330, 988);
        p = _s(p, '13" letter-spacing="1" fill="#111111">');
        p = _u(p, F);
        if (F == 1) p = _s(p, unicode" FILE · ");
        else p = _s(p, unicode" FILES · ");
        p = _u(p, bound);
        p = _w(p, " OF 5 VOLUMES</text>", 20);
        p = _text(p, 690, 988);
        p = _s(p, '13" letter-spacing="1" fill="#111111">');
        if (F == 0) {
            p = _w(p, "EMPTY", 5);
        } else if (F < 100) {
            p = _w(p, "VOL. ", 5);
            p = _roman(p, bound);
            p = _s(p, unicode" OPEN · ");
            p = _u(p, nOpen);
            p = _w(p, "/20", 3);
        } else {
            p = _w(p, "SEALED", 6);
        }
        p = _w(p, "</text>", 7);
        p = _text(p, 1024, 988);
        p = _s(p, '13" letter-spacing="1" fill="#111111" text-anchor="end">OWNER SEALED</text></svg>');
        /// @solidity memory-safe-assembly
        assembly {
            mstore(buf, sub(p, start))
        }
        out = string(buf);
    }
}
