// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ERC721} from "solady/tokens/ERC721.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {LibString} from "solady/utils/LibString.sol";
import {Base64} from "solady/utils/Base64.sol";

interface IWitnessArtPool {
    function pools(bytes32) external view returns (bool, bytes32, bytes32, uint256, uint256, uint256, uint256);
    function nextLeafIndex() external view returns (uint256);
    function currentRoot() external view returns (bytes32);
}

interface IWitnessArtSupply {
    function totalSupply() external view returns (uint256);
}

/// @title  WitnessArt — one piece, drawn onchain from the days the pool was witnessed.
///
/// @notice DRAFT, NOT AUDITED, NOT DEPLOYED. A 1-of-1 ERC-721 whose image is an SVG built entirely by this
///         contract. It holds no funds and has no power over WIT, the sale, the reserve or the pool.
///
///         HOW IT FILLS. Anyone may call witness() once per UTC day. The call reads four things from the
///         chain at that moment. Nobody types the data in, but the readings are only what the pool shows in
///         that instant: the day's first caller can trade or wrap in the same transaction and witness the
///         state they made, paying for those real trades. The piece records the pool as it was witnessed,
///         not a daily average:
///           - WIT inside the pool as private notes (21,000,000 minus the public supply),
///           - the WIT/tETH market's two reserves, i.e. the price,
///           - how many private notes the pool has ever written (nextLeafIndex),
///           - the pool's current root, a hash that changes with every batch.
///         Who traded what never appears: the piece sees only what the pool shows everyone. The same call
///         paints that day's plate with the network below and stores it in one slot (128 cells x 2 bits).
///
///         THE WINDOW. Plate 1 is the first day witness() is called after the WIT/tETH market holds
///         liquidity. The piece runs for exactly DAYS = 180 days and freezes on its own: after day 180
///         witness() reverts and the image can never change again. A day nobody witnesses stays an empty,
///         dashed plate for ever. Nobody, the artist included, can start, extend, pause or reopen it.
///
///         THE IMAGE. 180 isometric plates stacked top to bottom, one per day. Each plate is a 16 x 8
///         grid painted by a small fixed tanh network, seeded from WIT's asset id: each cell's position and
///         that day's four readings go in, ink / accent / dim / nothing comes out, with grain from the
///         day's root. The busier the day, the more of the plate lights and the further its light falls.
///         At the base, the RECORD: every cell's commonest colour across the witnessed days.
///
///         The network uses ArchiveRenderer's identity, tanh(a + b) = (T + S) / (1 + T S): each cell's T
///         and each day's S are computed once and every cell-day is a few multiplies.
contract WitnessArt is ERC721 {
    uint256 public constant DAYS = 180;
    uint256 internal constant SUPPLY_CAP = 21_000_000 ether;
    int256 internal constant WAD = 1e18;
    uint256 internal constant COLS = 16;
    uint256 internal constant ROWS = 8;
    uint256 internal constant CELLS = 128;
    uint256 internal constant HID = 8;

    IWitnessArtPool public immutable POOL;
    IWitnessArtSupply public immutable WIT;
    bytes32 public immutable PAIR;
    bytes32 public immutable SEED;
    bool internal immutable WIT_IS_B;
    /// @notice The pool's note count at deploy, as a reading with no price. Day 1's activity is measured
    ///     against it, so launch day shows the notes written since deploy instead of a blank start.
    uint256 public immutable BASELINE;

    /// @notice UTC day number of plate 1, 0 until the first witness after the market is seeded.
    uint256 public startDay;
    /// @notice The last plate witnessed, plus one (0 = none yet). The network compares against it.
    uint256 public lastPlus1;
    /// @notice Packed readings per plate (0..179), 0 if that day was never witnessed.
    mapping(uint256 => uint256) public plate;
    /// @notice The painted plate: 2 bits per cell, cell k at bits 2k..2k+1. 0 nothing, 1 dim, 2 accent, 3 ink.
    mapping(uint256 => uint256) public painted;
    /// @notice Who witnessed each plate.
    mapping(uint256 => address) public witnessOf;
    /// @dev The per-cell half of the network, fixed at deploy: T[k][j] = tanh(b_j + u W_uj + v W_vj + r W_rj)
    ///      at 1e4 scale as int16, 16 per slot (cell k, unit j at index 8k + j).
    uint256[64] internal cellTable;

    event Witnessed(uint256 indexed plateIndex, address indexed by, uint256 snapshot, uint256 painting);

    error NotSeeded();
    error Frozen();
    error AlreadyWitnessed();
    error BadPair();

    /// @notice The least market that counts as "seeded" for plate 1, in the pool's 8-decimal units. Plate 1
    ///     starts a window that can never be moved, so a dust add (1,001 units a side) must not start it.
    ///     The smallest real launch, a 1 ETH close, seeds 2,000,000 WIT against 1 ETH.
    uint256 public constant MIN_WIT_RESERVE = 100_000e8; // 100,000 WIT
    uint256 public constant MIN_ETH_RESERVE = 0.1e8; // 0.1 ETH

    constructor(address pool, address wit, bytes32 pair, bytes32 witAssetId, address artist) {
        POOL = IWitnessArtPool(pool);
        WIT = IWitnessArtSupply(wit);
        PAIR = pair;
        // The pair must exist and hold WIT on one side, or every reading below would be some other market's
        // (or zeros, read as "never seeded" for ever). IMD 289986b.
        (bool init, bytes32 a, bytes32 b,,,,) = IWitnessArtPool(pool).pools(pair);
        if (!init || (a != witAssetId && b != witAssetId)) revert BadPair();
        WIT_IS_B = b == witAssetId;
        BASELINE = (1 << 255) | (_cap(IWitnessArtPool(pool).nextLeafIndex(), 40) << 128);
        bytes32 seed = keccak256(abi.encode("WITNESS", witAssetId));
        SEED = seed;
        for (uint256 k; k < CELLS; k++) {
            int256 u = int256((2 * (k / ROWS) + 1) * 1e18 / COLS) - WAD;
            int256 v = int256((2 * (k % ROWS) + 1) * 1e18 / ROWS) - WAD;
            int256 rad = int256(FixedPointMathLib.sqrt(uint256(u * u + v * v)));
            for (uint256 j; j < HID; j++) {
                int256 t = _tanh(
                    _weight(seed, 7 * HID + j)
                        + (u * _weight(seed, j) + v * _weight(seed, HID + j) + rad * _weight(seed, 2 * HID + j)) / WAD
                ) / 1e14;
                uint256 i = k * HID + j;
                cellTable[i / 16] |= (uint256(t) & 0xffff) << (16 * (i % 16));
            }
        }
        _mint(artist, 1);
    }

    function name() public pure override returns (string memory) { return "WITNESS"; }
    function symbol() public pure override returns (string memory) { return "WITNESSED"; }

    // ───────────────────────── witnessing ─────────────────────────

    /// @notice Record and paint today. Permissionless, once per UTC day, only inside the 180-day window.
    function witness() external {
        uint256 today = block.timestamp / 1 days;
        (,,, uint256 rA, uint256 rB,,) = POOL.pools(PAIR);
        (uint256 rWit, uint256 rEth) = WIT_IS_B ? (rB, rA) : (rA, rB);
        if (startDay == 0) {
            if (rWit < MIN_WIT_RESERVE || rEth < MIN_ETH_RESERVE) revert NotSeeded();
            startDay = today;
        }
        if (today >= startDay + DAYS) revert Frozen();
        uint256 d = today - startDay;
        if (plate[d] != 0) revert AlreadyWitnessed();

        uint256 priv = (SUPPLY_CAP - WIT.totalSupply()) / 1 ether;
        uint256 snap = (1 << 255) | ((uint256(POOL.currentRoot()) >> 192) << 168)
            | (_cap(POOL.nextLeafIndex(), 40) << 128) | (_cap(rEth / 100, 48) << 80) | (_cap(rWit / 1e8, 40) << 40)
            | _cap(priv, 40);
        uint256 prev = lastPlus1 == 0 ? BASELINE : plate[lastPlus1 - 1];
        uint256 art = _paintDay(snap, prev);
        plate[d] = snap;
        painted[d] = art;
        witnessOf[d] = msg.sender;
        lastPlus1 = d + 1;
        emit Witnessed(d, msg.sender, snap, art);
    }

    /// @notice True once the 180 days are over. From then on the image is final.
    function frozen() public view returns (bool) {
        return startDay != 0 && block.timestamp / 1 days >= startDay + DAYS;
    }

    function witnessedDays() public view returns (uint256 n) {
        for (uint256 d; d < DAYS; d++) if (plate[d] != 0) n++;
    }

    function _cap(uint256 v, uint256 bits) internal pure returns (uint256) {
        uint256 m = (1 << bits) - 1;
        return v > m ? m : v;
    }

    // ───────────────────────── the network ─────────────────────────

    /// @dev tanh in WAD by the Pade form x(27 + x^2) / (27 + 9x^2), held just inside (-1, 1). Within 2% of tanh
    ///      everywhere; the art only needs it to be smooth, odd and saturating, and the same on every call.
    function _tanh(int256 x) internal pure returns (int256) {
        // Saturates just inside +-1, so (T + S) / (1 + T S) never divides by zero when T = -S.
        int256 lim = 0.999999e18;
        if (x >= 3e18) return lim;
        if (x <= -3e18) return -lim;
        int256 x2 = x * x / WAD;
        int256 t = x * (27e18 + x2) / (27e18 + 9 * x2);
        return t > lim ? lim : t < -lim ? -lim : t;
    }

    function _clamp(int256 x) internal pure returns (int256) {
        return x > WAD ? WAD : x < -WAD ? -WAD : x;
    }

    /// @dev Activity of a day against the previous witnessed one: -1 (no new notes) to +1 (256 or more).
    function _activity(uint256 snap, uint256 prev) internal pure returns (int256 z2, uint256 dl) {
        uint256 leaves = (snap >> 128) & ((1 << 40) - 1);
        uint256 before = (prev >> 128) & ((1 << 40) - 1);
        dl = prev != 0 && leaves > before ? leaves - before : 0;
        z2 = _clamp(int256(dl * 2e18 / 256) - WAD);
    }

    /// @dev Paint one plate from its readings and the previous witnessed day's.
    /// @dev A weight of the network in WAD, in [-2, 2), from the seed.
    function _weight(bytes32 seed, uint256 i) internal pure returns (int256) {
        return int256(uint256(keccak256(abi.encode(seed, i))) % 4e18) - 2e18;
    }

    function _paintDay(uint256 snap, uint256 prev) internal view returns (uint256 art) {
        bytes32 seed = SEED;
        uint256 priv = snap & ((1 << 40) - 1);
        uint256 rWit = (snap >> 40) & ((1 << 40) - 1);
        uint256 rEth = (snap >> 80) & ((1 << 48) - 1);
        uint64 tag = uint64(snap >> 168);
        uint256 price = rWit == 0 ? 0 : rEth * 1e18 / rWit;
        uint256 pRw = (prev >> 40) & ((1 << 40) - 1);
        uint256 prevPrice = pRw == 0 ? 0 : ((prev >> 80) & ((1 << 48) - 1)) * 1e18 / pRw;

        int256 z0 = int256(priv * 2e18 / 21_000_000) - WAD;
        int256 z1 = prevPrice != 0 ? _clamp((int256(price) - int256(prevPrice)) * 4e18 / int256(prevPrice)) : int256(0);
        (int256 z2,) = _activity(snap, prev);
        int256 z3 = int256(uint256(tag & 0xffff) * 2e18 / 65535) - WAD;

        // The per-day half (S, 1e4 scale) and the two output weight rows (1e4 scale), 8 each.
        int256[] memory S = new int256[](HID);
        int256[] memory O0 = new int256[](HID);
        int256[] memory O1 = new int256[](HID);
        for (uint256 j; j < HID; j++) {
            S[j] = _tanh(
                (z0 * _weight(seed, 3 * HID + j) + z1 * _weight(seed, 4 * HID + j) + z2 * _weight(seed, 5 * HID + j)
                    + z3 * _weight(seed, 6 * HID + j)) / WAD
            ) / 1e14;
            O0[j] = _weight(seed, 8 * HID + j) / 1e14;
            O1[j] = _weight(seed, 9 * HID + j) / 1e14;
        }
        uint256[64] memory tab = cellTable;

        // p0, p1 per cell at 1e8 scale: sum_j h_j O_j with h_j = (T + S) / (1 + T S), all at 1e4.
        int256[] memory P0 = new int256[](CELLS);
        int256[] memory P1 = new int256[](CELLS);
        int256 lo = type(int256).max;
        int256 hi = type(int256).min;
        assembly ("memory-safe") {
            let sp := add(S, 0x20)
            let o0 := add(O0, 0x20)
            let o1 := add(O1, 0x20)
            for { let k := 0 } lt(k, 128) { k := add(k, 1) } {
                let p0 := 0
                let p1 := 0
                for { let j := 0 } lt(j, 8) { j := add(j, 1) } {
                    let i := add(mul(k, 8), j)
                    let t := signextend(1, and(shr(mul(16, mod(i, 16)), mload(add(tab, mul(div(i, 16), 0x20)))), 0xffff))
                    let sj := mload(add(sp, mul(j, 0x20)))
                    let h := sdiv(mul(add(t, sj), 10000), add(10000, sdiv(mul(t, sj), 10000)))
                    p0 := add(p0, mul(h, mload(add(o0, mul(j, 0x20)))))
                    p1 := add(p1, mul(h, mload(add(o1, mul(j, 0x20)))))
                }
                // grain from the day's root, in [-1.6, 1.6] at 1e8
                let g := and(shr(96, mul(xor(tag, mul(add(k, 1), 0x9E3779B97F4A7C15)), 0xff51afd7ed558ccd)), 0xffff)
                p0 := sub(add(p0, mul(g, 4883)), 160000000)
                mstore(add(add(P0, 0x20), mul(k, 0x20)), p0)
                mstore(add(add(P1, 0x20), mul(k, 0x20)), p1)
                if slt(p0, lo) { lo := p0 }
                if sgt(p0, hi) { hi := p0 }
            }
        }

        // Rank by a 32-bin histogram: the busier the day, the larger the TARGET lit share (2% to 10%). The cut
        // falls on a whole bin, so cells that share the boundary bin all light: a plate can light more than
        // its target (up to ~20% when values bunch). That spread is part of the approved look.
        uint256 lit = (2e16 + uint256((z2 + WAD) * 4e16 / WAD)) * CELLS / 1e18;
        uint256 inkN = lit / 3;
        uint256[32] memory hist;
        int256 span = hi - lo + 1;
        for (uint256 k; k < CELLS; k++) hist[uint256((P0[k] - lo) * 32 / span)]++;
        uint256 acc;
        uint256 cutLit = 32;
        uint256 cutInk = 32;
        for (uint256 bin = 32; bin > 0; bin--) {
            acc += hist[bin - 1];
            if (cutInk == 32 && inkN != 0 && acc >= inkN) cutInk = bin - 1; // a quiet day has no ink
            if (acc >= lit) {
                cutLit = bin - 1;
                break;
            }
        }
        for (uint256 k; k < CELLS; k++) {
            uint256 bin = uint256((P0[k] - lo) * 32 / span);
            uint256 c = bin < cutLit ? 0 : bin >= cutInk ? 3 : P1[k] > 0 ? 2 : 1;
            art |= c << (2 * k);
        }
    }

    // ───────────────────────── metadata ─────────────────────────

    function tokenURI(uint256 id) public view override returns (string memory) {
        if (!_exists(id)) revert TokenDoesNotExist();
        return string.concat(
            'data:application/json;utf8,{"name":"WITNESS","description":"One piece, drawn onchain from 180 days of the confidential pool, witnessed by anyone. ',
            LibString.toString(witnessedDays()),
            frozen() ? ' of 180 days witnessed. Frozen."' : ' of 180 days witnessed so far."',
            ',"image":"data:image/svg+xml;base64,',
            Base64.encode(bytes(svg())),
            '"}'
        );
    }

    // ───────────────────────── the writer ─────────────────────────
    // A pointer into one preallocated buffer. No per-number allocation: the image is ~10k numbers.

    /// @dev Writes the first n bytes of a word. Callers pass literals of at most 32 bytes with their exact
    ///      length; the lengths were generated from the literals, and the render test parses the output as XML.
    function _w(uint256 p, bytes32 word, uint256 n) internal pure returns (uint256) {
        assembly ("memory-safe") {
            mstore(p, word)
        }
        return p + n;
    }

    function _b(uint256 p, bytes memory s) internal pure returns (uint256) {
        assembly ("memory-safe") {
            mcopy(p, add(s, 0x20), mload(s))
        }
        return p + s.length;
    }

    /// @dev Writes v in decimal. Every number in the image is below 10,000 (coordinates, lengths, day
    ///      counts); larger values fall back to a loop.
    function _u(uint256 p, uint256 v) internal pure returns (uint256 e) {
        assembly ("memory-safe") {
            switch lt(v, 10000)
            case 1 {
                let n := add(add(1, gt(v, 9)), add(gt(v, 99), gt(v, 999)))
                // four digits, left-aligned in the top four bytes of a word
                let w := or(
                    or(shl(248, add(48, div(v, 1000))), shl(240, add(48, mod(div(v, 100), 10)))),
                    or(shl(232, add(48, mod(div(v, 10), 10))), shl(224, add(48, mod(v, 10))))
                )
                mstore(p, shl(mul(8, sub(4, n)), w))
                e := add(p, n)
            }
            default {
                let n := 1
                for { let t := v } gt(t, 9) { t := div(t, 10) } { n := add(n, 1) }
                e := add(p, n)
                for { let q := e } gt(q, p) {} {
                    q := sub(q, 1)
                    mstore8(q, add(48, mod(v, 10)))
                    v := div(v, 10)
                }
            }
        }
    }

    // ───────────────────────── the drawing ─────────────────────────

    uint256 internal constant OX = 668;
    uint256 internal constant TOP = 220;
    uint256 internal constant GAP = 17;
    uint256 internal constant BASE_Y = 3460; // TOP + DAYS * GAP + room for the last plate
    uint256 internal constant BUF = 400_000;

    /// @notice The image, as a standalone SVG document.
    function svg() public view returns (string memory out) {
        out = new string(BUF);
        uint256 p;
        uint256 start;
        assembly ("memory-safe") {
            start := add(out, 0x20)
        }
        p = _b(start, '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1400 3840" width="1400" height="3840"><rect width="1400" height="3840" fill="#0B0B0A"/><g font-family="\'JetBrains Mono\',monospace">');

        uint256[180] memory art;
        uint256[180] memory info; // bit 255 seen | dl (low 40 bits) | tag << 64 | busy (z2 >= 0.2) << 128
        uint256 prev = BASELINE;
        uint256 seen;
        for (uint256 d; d < DAYS; d++) {
            uint256 snap = plate[d];
            if (snap == 0) continue;
            art[d] = painted[d];
            (int256 z2, uint256 dl) = _activity(snap, prev);
            info[d] = (1 << 255) | (z2 >= 0.2e18 ? (uint256(uint256(z2) * 10 / 1e18) << 128) : 0)
                | (uint256(uint64(snap >> 168)) << 64) | (dl > 700 ? 700 : dl);
            prev = snap;
            seen++;
        }
        uint256 elapsed;
        if (startDay != 0) {
            uint256 e = block.timestamp / 1 days - startDay + 1;
            elapsed = e > DAYS ? DAYS : e;
        }
        // Days that are over. Until the freeze, today (elapsed - 1) is still open and can be witnessed.
        uint256 over = frozen() ? elapsed : elapsed == 0 ? 0 : elapsed - 1;

        p = _streaks(p, art, info, 3, '" fill="#FAFAF7" fill-opacity=".14"/>');
        p = _streaks(p, art, info, 2, '" fill="#D8461E" fill-opacity=".22"/>');

        for (uint256 d; d < DAYS; d++) {
            uint256 oy = TOP + d * GAP;
            // Outlines only where they say something: every tenth day, the last day, and missed days (dashed).
            bool missed = d < over && info[d] == 0;
            if (missed || d % 10 == 0 || d == DAYS - 1) {
                p = _w(p, "<path d=\"M", 10);
                p = _u(p, OX);
                p = _w(p, " ", 1);
                p = _u(p, oy);
                p = _w(p, "l384 112-320 88-384-112z\" fill=", 31);
                p = _w(p, "\"none\" stroke=\"#FAFAF7\" stroke-o", 32);
                if (missed) { p = _w(p, "pacity=\".28\" stroke-dasharray=\"", 31); p = _w(p, "3 5\"/>", 6); }
                else if (info[d] == 0) p = _w(p, "pacity=\".05\"/>", 14); // today, still open, or the future
                else p = _w(p, "pacity=\".14\"/>", 14);
            }
            if (info[d] == 0) continue;
            // dim cells are left out of the stack (they still count in the record); ink and accent only
            p = _plateCells(p, art[d], oy, 2, '" fill="#D8461E"/>');
            p = _plateCells(p, art[d], oy, 3, '" fill="#FAFAF7"/>');
            p = _blocks(p, art[d], info[d], d, oy);
            if (d % 10 == 0) {
                p = _w(p, "<text x=\"", 9);
                p = _u(p, OX - 400);
                p = _w(p, "\" y=\"", 5);
                p = _u(p, oy + 94);
                p = _w(p, "\" font-size=\"10\" fill=\"#FAFAF7\" ", 32);
                p = _w(p, "fill-opacity=\".45\">D", 20);
                p = _u(p, d + 1);
                p = _w(p, "\xc2\xa0\xc2\xa0", 4);
                p = _b(p, bytes(LibString.toHexStringNoPrefix(uint256(uint64(info[d] >> 64) >> 48), 2)));
                p = _w(p, "</text>", 7);
            }
        }

        p = _record(p, art, seen);

        p = _w(p, "<text x=\"70\" y=\"3780\" font-size=", 32); p = _w(p, "\"12", 3);
        p = _w(p, "\" fill=\"#FAFAF7\" fill-opacity=\".", 32); p = _w(p, "55\"", 3);
        p = _w(p, ">WITNESS \xc2\xb7 ", 12);
        p = _u(p, seen);
        p = _w(p, " OF 180 DAYS WITNESSED \xc2\xb7 ", 26);
        p = frozen() ? _w(p, "FROZEN", 6) : _w(p, "OPEN", 4);
        p = _w(p, "</text></g></svg>", 17);
        // Word writes may spill up to 31 bytes past p; the buffer is several times the largest image.
        require(p - start + 32 <= BUF);
        assembly ("memory-safe") {
            mstore(out, sub(p, start))
        }
    }

    /// @dev One colour of a plate as runs: consecutive cells in a row become one parallelogram.
    /// @dev One colour of a plate as separate pixels: each cell drawn at half size, centred in its slot,
    ///      so neighbouring cells keep a gap and the stack stays open.
    function _plateCells(uint256 p, uint256 art, uint256 oy, uint256 want, bytes memory tail)
        internal
        pure
        returns (uint256)
    {
        uint256 start = p;
        p = _w(p, "<path d=\"", 9);
        uint256 body = p;
        assembly ("memory-safe") {
            function num(q, v) -> e {
                let n := add(add(1, gt(v, 9)), add(gt(v, 99), gt(v, 999)))
                let w := or(
                    or(shl(248, add(48, mod(div(v, 1000), 10))), shl(240, add(48, mod(div(v, 100), 10)))),
                    or(shl(232, add(48, mod(div(v, 10), 10))), shl(224, add(48, mod(v, 10))))
                )
                mstore(q, shl(mul(8, sub(4, n)), w))
                e := add(q, n)
            }
            for { let k := 0 } lt(k, 128) { k := add(k, 1) } {
                if eq(and(shr(mul(2, k), art), 3), want) {
                    let c := div(k, 8)
                    let r := mod(k, 8)
                    mstore8(p, 77) // M
                    p := num(add(p, 1), sub(add(664, mul(c, 24)), mul(r, 40))) // OX - 4 + 24c - 40r
                    mstore8(p, 32)
                    p := num(add(p, 1), add(add(add(oy, 5), mul(c, 7)), mul(r, 11)))
                    mstore(p, "l12 4-20 6-12-4z")
                    p := add(p, 16)
                }
            }
        }
        if (p == body) return start;
        return _b(p, tail);
    }

    /// @dev Geometry packed as cx | cy << 16 | rx << 32 | ry << 48 (cell step along a row, step between rows).
    function _runs(
        uint256 p,
        uint256 art,
        uint256 ox,
        uint256 oy,
        uint256 geo,
        uint256 want,
        bytes memory tail
    ) internal pure returns (uint256) {
        uint256 start = p;
        // '<path d="' first; rewound below if the colour has no cells on this plate
        p = _w(p, '<path d="', 9);
        uint256 body = p;
        // Numbers here are coordinates and lengths, all below 10,000 (the canvas is 1400 x 3840).
        assembly ("memory-safe") {
            function num(q, v) -> e {
                let n := add(add(1, gt(v, 9)), add(gt(v, 99), gt(v, 999)))
                let w := or(
                    or(shl(248, add(48, mod(div(v, 1000), 10))), shl(240, add(48, mod(div(v, 100), 10)))),
                    or(shl(232, add(48, mod(div(v, 10), 10))), shl(224, add(48, mod(v, 10))))
                )
                mstore(q, shl(mul(8, sub(4, n)), w))
                e := add(q, n)
            }
            function ch(q, c) -> e {
                mstore8(q, c)
                e := add(q, 1)
            }
            let cx := and(geo, 0xffff)
            let cy := and(shr(16, geo), 0xffff)
            let rx := and(shr(32, geo), 0xffff)
            let ry := shr(48, geo)
            for { let r := 0 } lt(r, 8) { r := add(r, 1) } {
                let c := 0
                for {} lt(c, 16) {} {
                    switch eq(and(shr(mul(2, add(mul(c, 8), r)), art), 3), want)
                    case 0 { c := add(c, 1) }
                    default {
                        let n := 1
                        for {} and(lt(add(c, n), 16), eq(and(shr(mul(2, add(mul(add(c, n), 8), r)), art), 3), want)) {} {
                            n := add(n, 1)
                        }
                        p := ch(p, 77) // M
                        p := num(p, sub(add(ox, mul(c, cx)), mul(r, rx)))
                        p := ch(p, 32)
                        p := num(p, add(add(oy, mul(c, cy)), mul(r, ry)))
                        p := ch(p, 108) // l
                        p := num(p, mul(n, cx))
                        p := ch(p, 32)
                        p := num(p, mul(n, cy))
                        p := ch(p, 45) // -
                        p := num(p, rx)
                        p := ch(p, 32)
                        p := num(p, ry)
                        p := ch(p, 45)
                        p := num(p, mul(n, cx))
                        p := ch(p, 45)
                        p := num(p, mul(n, cy))
                        p := ch(p, 122) // z
                        c := add(c, n)
                    }
                }
            }
        }
        if (p == body) return start;
        return _b(p, tail);
    }

    /// Light falling from a third of the bright cells, longer on busier days, stopping above the record.
    function _streaks(uint256 p, uint256[180] memory art, uint256[180] memory info, uint256 want, bytes memory tail)
        internal
        pure
        returns (uint256)
    {
        p = _w(p, "<path d=\"", 9);
        assembly ("memory-safe") {
            function num(q, v) -> e {
                let n := add(add(1, gt(v, 9)), add(gt(v, 99), gt(v, 999)))
                let w := or(
                    or(shl(248, add(48, mod(div(v, 1000), 10))), shl(240, add(48, mod(div(v, 100), 10)))),
                    or(shl(232, add(48, mod(div(v, 10), 10))), shl(224, add(48, mod(v, 10))))
                )
                mstore(q, shl(mul(8, sub(4, n)), w))
                e := add(q, n)
            }
            function ch(q, c) -> e {
                mstore8(q, c)
                e := add(q, 1)
            }
            for { let d := 0 } lt(d, 180) { d := add(d, 1) } {
                let inf := mload(add(info, mul(d, 0x20)))
                if inf {
                    let a := mload(add(art, mul(d, 0x20)))
                    let oy := add(220, mul(d, 17)) // TOP + d * GAP
                    let len := add(40, and(inf, 0xffffffffff))
                    let tag := and(shr(64, inf), 0xffffffffffffffff)
                    for { let k := 0 } lt(k, 128) { k := add(k, 1) } {
                        if eq(and(shr(mul(2, k), a), 3), want) {
                            // a third of the cells, picked by the day's root
                            if iszero(mod(shr(70, mul(xor(tag, mul(k, 0x9E3779B97F4A7C15)), 0xff51afd7ed558ccd)), 3)) {
                                let c := div(k, 8)
                                let r := mod(k, 8)
                                let y := add(add(add(oy, mul(c, 7)), mul(r, 11)), 9)
                                if lt(add(y, 40), 3460) { // stop above BASE_Y
                                    let l := len
                                    if gt(add(y, len), 3420) { l := sub(3420, y) }
                                    p := ch(p, 77)
                                    p := num(p, sub(sub(add(668, mul(c, 24)), mul(r, 40)), 8)) // OX + 24c - 40r - 8
                                    p := ch(p, 32)
                                    p := num(p, y)
                                    mstore(p, "h1v")
                                    p := add(p, 3)
                                    p := num(p, l)
                                    mstore(p, "h-1z")
                                    p := add(p, 4)
                                }
                            }
                        }
                    }
                }
            }
        }
        return _b(p, tail);
    }

    /// Busy days throw square pixels off the plate, placed by the day's root.
    function _blocks(uint256 p, uint256 art, uint256 info, uint256 d, uint256 oy) internal pure returns (uint256) {
        uint256 n = (info >> 128) & 0xff;
        if (n == 0) return p;
        bool open;
        for (uint256 i; i < n * 3; i++) {
            uint256 h = uint256(keccak256(abi.encodePacked(info, d, i)));
            uint256 k = h % CELLS;
            if ((art >> (2 * k)) & 3 < 2) continue;
            if (!open) {
                p = _w(p, "<path d=\"", 9);
                open = true;
            }
            uint256 c = k / ROWS;
            uint256 r = k % ROWS;
            uint256 x = (OX + c * 24 - r * 40 + (h >> 16) % 48) / 4 * 4 - 24;
            uint256 y = (oy + c * 7 + r * 11 + (h >> 32) % 32) / 4 * 4;
            uint256 s = 4 + ((h >> 48) % 2) * 4;
            p = _w(p, "M", 1);
            p = _u(p, x);
            p = _w(p, " ", 1);
            p = _u(p, y);
            p = _w(p, "h", 1);
            p = _u(p, s);
            p = _w(p, "v", 1);
            p = _u(p, s);
            p = _w(p, "h-", 2);
            p = _u(p, s);
            p = _w(p, "z", 1);
        }
        if (open) p = _w(p, "\" fill=\"#FAFAF7\"/>", 18);
        return p;
    }

    /// The base: every cell's commonest lit colour, if it was lit on at least an eighth of the witnessed days.
    function _record(uint256 p, uint256[180] memory art, uint256 seen) internal pure returns (uint256) {
        p = _w(p, "<path d=\"M660 3460l480 144-400 1", 32); p = _w(p, "12", 2);
        p = _w(p, "-480-144z\" fill=\"none\" stroke=\"#", 32); p = _w(p, "FAFAF", 5);
        p = _w(p, "7\" stroke-opacity=\".35\"/>", 25);
        if (seen == 0) return p;
        uint256 rec;
        unchecked {
            for (uint256 k; k < CELLS; k++) {
                // four 8-bit counters (at most 180 each), one per colour
                uint256 n;
                // a witnessed plate always lights at least 2% of its cells, so art[d] != 0 marks it
                for (uint256 d; d < DAYS; d++) {
                    uint256 a = art[d];
                    if (a != 0) n += 1 << (8 * ((a >> (2 * k)) & 3));
                }
                uint256 n1 = (n >> 8) & 0xff;
                uint256 n2 = (n >> 16) & 0xff;
                uint256 n3 = n >> 24;
                if ((n1 + n2 + n3) * 8 < seen) continue; // lit on at least an eighth of the witnessed days
                uint256 best = n3 > n2 && n3 > n1 ? 3 : n2 > n1 ? 2 : 1;
                rec |= best << (2 * k);
            }
        }
        p = _runs(p, rec, 660, BASE_Y, 30 | (9 << 16) | (50 << 32) | (14 << 48), 1, '" fill="#8A8782" fill-opacity=".6"/>');
        p = _runs(p, rec, 660, BASE_Y, 30 | (9 << 16) | (50 << 32) | (14 << 48), 2, '" fill="#D8461E"/>');
        p = _runs(p, rec, 660, BASE_Y, 30 | (9 << 16) | (50 << 32) | (14 << 48), 3, '" fill="#FAFAF7"/>');
        return p;
    }
}
