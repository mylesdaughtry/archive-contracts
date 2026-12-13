// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test, console2} from "forge-std/Test.sol";
import {WitnessArt} from "../src/WitnessArt.sol";
import {LibString} from "solady/utils/LibString.sol";

/// Stands in for the pool's three readings; the test moves them day by day.
contract MockArtPool {
    bytes32 public constant TETH = keccak256("tETH");
    bytes32 public immutable WIT_ID;
    uint256 public rEth;
    uint256 public rWit;
    uint256 public nextLeafIndex;
    bytes32 public currentRoot;

    constructor(bytes32 witId) { WIT_ID = witId; }

    function set(uint256 e, uint256 w, uint256 leaves, bytes32 root) external {
        rEth = e; rWit = w; nextLeafIndex = leaves; currentRoot = root;
    }

    function pools(bytes32) external view returns (bool, bytes32, bytes32, uint256, uint256, uint256, uint256) {
        return (true, TETH, WIT_ID, rEth, rWit, 200, 0);
    }
}

contract MockArtSupply {
    uint256 public totalSupply = 21_000_000 ether;
    function set(uint256 s) external { totalSupply = s; }
}

contract WitnessArtTest is Test {
    bytes32 constant WIT_ID = 0xc55f302823220160c6a5fa345e6e211bc1add2edf30e8a090c63d813d2b9ff39;
    bytes32 constant PAIR = 0x5980d8247a7f0cb7019b8e2227e3275ebc6c75260c6a32e9632ccd1a7b2b394f;
    address artist = address(0xA27);
    MockArtPool pool;
    MockArtSupply wit;
    WitnessArt art;

    function setUp() public {
        vm.warp(1_800_000_000);
        pool = new MockArtPool(WIT_ID);
        wit = new MockArtSupply();
        pool.set(0, 0, 1_100_000, bytes32(0)); // the pool already holds notes when the art is deployed
        art = new WitnessArt(address(pool), address(wit), PAIR, WIT_ID, artist);
    }

    function test_cannot_start_before_the_market_is_seeded() public {
        vm.expectRevert(WitnessArt.NotSeeded.selector);
        art.witness();
    }

    /// Day 1 is measured against the note count at deploy: a busy launch day lights more than a quiet one.
    function test_day_one_counts_notes_since_deploy() public {
        WitnessArt quiet = new WitnessArt(address(pool), address(wit), PAIR, WIT_ID, artist);
        pool.set(3.3e8, 6.6e14, 1_100_000, keccak256("r")); // no new notes since deploy
        quiet.witness();
        pool.set(0, 0, 1_100_000, bytes32(0));
        WitnessArt busy = new WitnessArt(address(pool), address(wit), PAIR, WIT_ID, artist);
        pool.set(3.3e8, 6.6e14, 1_100_000 + 400, keccak256("r")); // 400 notes on launch day
        busy.witness();
        assertGt(_lit(busy.painted(0)), _lit(quiet.painted(0)) * 3);
    }

    function _lit(uint256 a) internal pure returns (uint256 n) {
        for (uint256 k; k < 128; k++) if ((a >> (2 * k)) & 3 != 0) n++;
    }

    function test_once_a_day_and_frozen_after_180_days() public {
        pool.set(3.3e8, 6.6e14, 1000, keccak256("r"));
        art.witness();
        vm.expectRevert(WitnessArt.AlreadyWitnessed.selector);
        art.witness();
        uint256 t = vm.getBlockTimestamp();
        vm.warp(t + 179 days);
        art.witness();
        vm.warp(t + 180 days);
        vm.expectRevert(WitnessArt.Frozen.selector);
        art.witness();
        assertTrue(art.frozen());
        assertEq(art.ownerOf(1), artist);
    }

    /// 180 simulated days after launch: the pool seeded with the full raise, claims wrapping into
    /// notes, a drifting price, busy and quiet days, and a few days nobody witnessed. Writes the SVG.
    function test_render_180_days() public {
        uint256 rEth = 3.3e8;          // 3.3 ETH, in the pool's 8-decimal units
        uint256 rWit = 6_600_000e8;    // 6,600,000 WIT
        uint256 leaves = 1_100_000;
        uint256 supply = 21_000_000 ether;
        uint256 t = vm.getBlockTimestamp(); // block.timestamp is cached under via_ir across warps
        for (uint256 d; d < 180; d++) {
            uint256 h = uint256(keccak256(abi.encode("day", d)));
            // activity: a launch burst that decays, with random busy days
            uint256 base = d < 7 ? 420 - d * 45 : 40 + (d % 17 == 0 ? 380 : 0);
            uint256 notes = base + h % 160;
            leaves += notes;
            // trades move the price both ways, with an upward drift early
            uint256 move = (h >> 8) % 9;
            if ((h >> 16) % 100 < (d < 30 ? 60 : 48)) { rEth = rEth * (100 + move) / 100; rWit = rWit * 100 / (100 + move); }
            else { rEth = rEth * 100 / (100 + move); rWit = rWit * (100 + move) / 100; }
            // claims and buyers wrapping WIT into private notes
            uint256 wrapped = d < 5 ? 1_600_000 ether : (h >> 24) % 120_000 ether;
            if (supply > 6_000_000 ether + wrapped) supply -= wrapped;
            pool.set(rEth, rWit, leaves, keccak256(abi.encode("root", d, h)));
            wit.set(supply);
            if (d % 23 != 11 && d != 61) {
                uint256 g0 = gasleft();
                art.witness(); // a few days nobody witnesses
                if (d == 0 || d == 40) console2.log("witness() gas, day", d, g0 - gasleft());
            }
            // how the piece looks while it fills: after the first day and after the thirtieth
            if (d == 0) vm.writeFile("deployments/witness-art-day1.svg", art.svg());
            if (d == 29) vm.writeFile("deployments/witness-art-day30.svg", art.svg());
            t += 1 days;
            vm.warp(t);
        }
        assertTrue(art.frozen());
        uint256 g = gasleft();
        string memory s = art.svg();
        uint256 used = g - gasleft();
        console2.log("svg bytes", bytes(s).length);
        console2.log("svg gas  ", used);
        console2.log("witnessed", art.witnessedDays());

        vm.writeFile("deployments/witness-art.svg", s);
        g = gasleft();
        string memory uri = art.tokenURI(1);
        console2.log("tokenURI gas", g - gasleft(), "bytes", bytes(uri).length);
    }

    // ───────────── IMD 289986b ─────────────

    /// Finding 1: a dust add (the smallest founding add, 1,001 units a side) cannot start the window.
    function test_dust_market_cannot_start_the_window() public {
        pool.set(1001, 1001, 1_100_000, keccak256("r"));
        vm.expectRevert(WitnessArt.NotSeeded.selector);
        art.witness();
        pool.set(0.1e8 - 1, 6_600_000e8, 1_100_000, keccak256("r")); // plenty of WIT, too little ETH
        vm.expectRevert(WitnessArt.NotSeeded.selector);
        art.witness();
        pool.set(1e8, 2_000_000e8, 1_100_000, keccak256("r")); // the smallest real launch: a 1 ETH close
        art.witness();
        assertGt(art.startDay(), 0);
    }

    /// Finding 2: the constructor refuses a pair without WIT on either side.
    function test_constructor_rejects_a_pair_without_wit() public {
        MockArtPool other = new MockArtPool(keccak256("not WIT"));
        vm.expectRevert(WitnessArt.BadPair.selector);
        new WitnessArt(address(other), address(wit), PAIR, WIT_ID, artist);
    }

    /// Finding 3: a day with no new notes paints no ink.
    function test_quiet_day_has_no_ink() public {
        pool.set(3.3e8, 6_600_000e8, 1_100_000, keccak256("quiet")); // no notes since deploy
        art.witness();
        uint256 a = art.painted(0);
        assertGt(_lit(a), 0, "a quiet day still lights a little");
        for (uint256 k; k < 128; k++) assertTrue((a >> (2 * k)) & 3 != 3, "no ink on a quiet day");
    }

    /// Finding 6: today's plate is still open, so it is not drawn as missed until the day is over.
    function test_today_is_not_drawn_as_missed() public {
        pool.set(3.3e8, 6_600_000e8, 1_100_400, keccak256("r"));
        art.witness();
        uint256 t = vm.getBlockTimestamp();
        vm.warp(t + 1 days); // day 2 is today and nobody has witnessed it yet
        assertFalse(LibString.contains(art.svg(), "stroke-dasharray"), "today drawn as missed");
        vm.warp(t + 2 days); // day 2 is over, unwitnessed
        assertTrue(LibString.contains(art.svg(), "stroke-dasharray"), "a missed day is dashed");
    }
}
