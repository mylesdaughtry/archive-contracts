// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {Witness} from "../src/Witness.sol";
import {WitnessSale} from "../src/WitnessSale.sol";
import {WitnessReserve} from "../src/WitnessReserve.sol";

/// An attacker contract that tries to re-enter the sale every time it is paid ETH (a partial-fill refund
/// or a refund), cycling through every entry point. The sale's guard should refuse all of them.
contract Reenterer {
    WitnessSale public immutable S;
    uint256 public reentryAttempts;
    uint256 public reentrySuccesses;

    constructor(WitnessSale s) { S = s; }

    function doBuy(uint256 amt) external { S.buy{value: amt}(); }
    function doClaim() external { S.claim(); }
    function doRefund() external { S.refund(); }

    receive() external payable {
        reentryAttempts++;
        if (address(this).balance > 0) {
            try S.buy{value: 1}() { reentrySuccesses++; } catch {}
        }
        try S.refund() { reentrySuccesses++; } catch {}
        try S.claim() { reentrySuccesses++; } catch {}
        try S.withdraw() { reentrySuccesses++; } catch {}
        try S.recover() { reentrySuccesses++; } catch {}
        try S.sweepUnsold() { reentrySuccesses++; } catch {}
    }
}

/// Drives random sequences of every action anyone can take: honest backers, re-entering attacker
/// contracts, a stranger calling every privileged function, a HOSTILE artist using every power it has,
/// forced ETH, donated WIT and arbitrary time jumps. Ghost books record what each backer actually paid
/// and actually received, independently of the contract's own accounting.
contract HeistHandler is Test {
    WitnessSale public s;
    WitnessReserve public r;
    Witness public wit;
    address public artist;
    address public stranger = address(0x57A2);
    address public donor = address(0xD0D0);

    address[] public backers;
    mapping(address => uint256) public paid;      // ETH that actually left the backer (net of partial fills)
    mapping(address => bool) public refunded;
    mapping(address => bool) public claimedIt;

    // Anything here going true or nonzero is a broken protection.
    bool public strangerGotPrivileged;
    bool public badPayout;
    uint256 public reentrySuccesses;

    uint256 public calls;
    // How far each random run got, so the search's reach is measured rather than assumed.
    uint256 public nBuys; uint256 public nClaims; uint256 public nRefunds; uint256 public nWithdraws;
    uint256 public nSweeps; uint256 public nRecovers; uint256 public nReleases; uint256 public nExtends;
    uint256 public nPartialFills;

    constructor(WitnessSale s_, Witness wit_, address artist_) {
        s = s_;
        wit = wit_;
        artist = artist_;
        r = WitnessReserve(s.RESERVE());
        for (uint256 i; i < 10; i++) backers.push(address(uint160(0xB000 + i)));
        backers.push(address(new Reenterer(s_)));
        backers.push(address(new Reenterer(s_)));
    }

    function backerCount() external view returns (uint256) { return backers.length; }

    function _isContract(address a) internal view returns (bool) { return a.code.length > 0; }

    // ───────── backers and attackers ─────────

    function buy(uint256 who, uint256 amt) external {
        calls++;
        address b = backers[who % backers.length];
        amt = bound(amt, 1, 0.6 ether); // sometimes over the 0.25 wallet cap, to force partial fills
        vm.deal(b, b.balance + amt);
        uint256 before = b.balance;
        if (_isContract(b)) {
            try Reenterer(payable(b)).doBuy(amt) {} catch {}
        } else {
            vm.prank(b);
            try s.buy{value: amt}() {} catch {}
        }
        uint256 spent = before - b.balance;
        if (spent != 0) nBuys++;
        if (spent != 0 && spent < amt) nPartialFills++;
        paid[b] += spent;
    }

    function claim(uint256 who) external {
        calls++;
        address b = backers[who % backers.length];
        uint256 before = wit.balanceOf(b);
        bool ok;
        if (_isContract(b)) {
            try Reenterer(payable(b)).doClaim() { ok = true; } catch {}
        } else {
            vm.prank(b);
            try s.claim() { ok = true; } catch {}
        }
        if (ok) {
            if (refunded[b] || claimedIt[b]) badPayout = true; // a second payout
            if (wit.balanceOf(b) - before != (paid[b] * 2_500_000 ether) / 1 ether) badPayout = true;
            claimedIt[b] = true;
            nClaims++;
        }
    }

    /// Several backers buy in one step, so runs reach the milestone and the cap often enough to test
    /// the success paths, not only refunds. The first big run reached a successful close in 44 of 1,500.
    function rally(uint256 who, uint8 count, uint256 amt) external {
        uint256 k = bound(count, 1, 8);
        for (uint256 i; i < k; i++) this.buy(who + i, amt + i);
    }

    function claimTwice(uint256 who) external {
        this.claim(who);
        this.claim(who);
    }

    function refund(uint256 who) external {
        calls++;
        address b = backers[who % backers.length];
        uint256 before = b.balance;
        bool ok;
        if (_isContract(b)) {
            try Reenterer(payable(b)).doRefund() { ok = true; } catch {}
        } else {
            vm.prank(b);
            try s.refund() { ok = true; } catch {}
        }
        if (ok) {
            if (refunded[b] || claimedIt[b]) badPayout = true;
            if (b.balance - before != paid[b]) badPayout = true;
            refunded[b] = true;
            nRefunds++;
        }
    }

    function sweep() external {
        calls++;
        vm.prank(stranger);
        try s.sweepUnsold() { nSweeps++; } catch {}
    }

    // ───────── a stranger tries every privileged call ─────────

    function strangerTriesEverything(uint256 amt) external {
        calls++;
        amt = bound(amt, 1, 30_000_000 ether);
        uint256 later = r.unlockAt() + 1 days;
        vm.startPrank(stranger);
        try s.withdraw() { strangerGotPrivileged = true; } catch {}
        try s.recover() { strangerGotPrivileged = true; } catch {}
        try s.openClaims() { strangerGotPrivileged = true; } catch {}
        try r.release(amt) { strangerGotPrivileged = true; } catch {}
        try r.extend(later) { strangerGotPrivileged = true; } catch {}
        try r.retire(amt) { strangerGotPrivileged = true; } catch {}
        vm.stopPrank();
    }

    // ───────── a hostile artist uses every power it has ─────────

    function artistWithdraw() external { calls++; vm.prank(artist); try s.withdraw() { nWithdraws++; } catch {} }
    function artistRecover() external { calls++; vm.prank(artist); try s.recover() { nRecovers++; } catch {} }
    function artistOpenClaims() external { calls++; vm.prank(artist); try s.openClaims() {} catch {} }

    function artistExtend(uint256 add) external {
        calls++;
        uint256 t = (r.unlockAt() > block.timestamp ? r.unlockAt() : block.timestamp) + bound(add, 1, 3000 days);
        vm.prank(artist);
        try r.extend(t) { nExtends++; } catch {}
    }

    function artistRelease(uint256 amt) external {
        calls++;
        amt = bound(amt, 1, 30_000_000 ether);
        vm.prank(artist);
        try r.release(amt) { nReleases++; } catch {}
    }

    function artistRetire(uint256 amt) external {
        calls++;
        amt = bound(amt, 1, 30_000_000 ether);
        vm.prank(artist);
        try r.retire(amt) {} catch {}
    }

    /// The artist fills its own sale from fresh wallets (trust assumption 1). Backers must still be paid.
    function artistSelfBuy(uint256 seed, uint256 amt) external {
        calls++;
        address w = address(uint160(0xA700 + (seed % 20)));
        amt = bound(amt, 1, 0.25 ether);
        vm.deal(w, amt);
        vm.prank(w);
        try s.buy{value: amt}() {} catch {}
    }

    // ───────── outside pressure ─────────

    function forceEth(uint256 amt) external {
        calls++;
        amt = bound(amt, 1, 5 ether);
        vm.deal(address(s), address(s).balance + amt); // what a SELFDESTRUCT send looks like
    }

    function donateWit(uint256 amt, bool toReserve) external {
        calls++;
        amt = bound(amt, 1, wit.balanceOf(donor));
        if (amt == 0) return;
        vm.prank(donor);
        wit.transfer(toReserve ? address(r) : address(s), amt);
    }

    function warp(uint256 secs) external {
        calls++;
        vm.warp(block.timestamp + bound(secs, 1, 6 hours)); // big moves go through jump()
    }

    /// Jump straight to a boundary that matters, plus a few seconds either side, so the search spends
    /// its steps AT the edges (clock end, claims opening, fail deadline, lock opening) rather than
    /// wandering past them. Without this, random warps rarely reached the claim window or the 180-day
    /// unlock, and two planted theft bugs went unseen.
    function jump(uint8 which, uint8 jitter) external {
        calls++;
        uint256 t;
        uint256 w = which % 4;
        if (w == 0) t = s.clockEnds();
        else if (w == 1) t = s.closedAt() == 0 ? 0 : s.closedAt() + s.CLAIM_GRACE();
        else if (w == 2) t = s.FAIL_DEADLINE();
        else t = r.unlockAt();
        if (t == 0) return;
        t = t + (jitter % 5) - 2; // two seconds before, at, or two after
        if (t > block.timestamp) vm.warp(t);
    }
}

/// MONTE CARLO HEIST. Thousands of random action sequences against the sale as audited, using the real
/// Witness token. After EVERY action it asserts that no backer can have been robbed, then rewinds the
/// chain, fast-forwards to the end of the sale and makes every backer exit, to prove each one still can.
/// Default size keeps the normal suite fast. The full Monte Carlo run used for the report was
///   HEIST_LOG=deployments/heist-log.csv FOUNDRY_INVARIANT_RUNS=1500 FOUNDRY_INVARIANT_DEPTH=150 forge test --match-path test/WitnessSaleHeist.t.sol
/// twice (seeds 0x5eed2026 and 0x7e57a11), 450,000 attacker actions, all passing. Planting six theft bugs
/// in a copy of WitnessSale, one at a time, made it fail on every one.
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 100
contract WitnessSaleHeistTest is Test {
    uint256 constant RATE = 2_500_000 ether;
    address artist = address(0xA27);
    Witness wit;
    WitnessSale s;
    WitnessReserve r;
    HeistHandler h;

    function setUp() public {
        // The real token: 21,000,000 preminted, the pool its only minter (a dead address here, so nobody
        // can burn). Split as on mainnet: 17,850,000 seed to the artist, 3,150,000 elsewhere (the donor
        // stands in for the curve's airdrop and is used to push stray WIT in).
        wit = new Witness(address(0xDEAD0001), address(this));
        vm.etch(address(0xDEAD0001), address(new LiveGeneration()).code); // the sale reads successor() here
        s = new WitnessSale(
            address(wit), artist, RATE, 1 ether, 3.3 ether, 24 hours, 24 hours, 0.25 ether, 180 days,
            72 hours, 2_000_000 ether
        );
        r = WitnessReserve(s.RESERVE());
        wit.transfer(artist, 17_850_000 ether);
        h = new HeistHandler(s, wit, artist);
        wit.transfer(h.donor(), 3_150_000 ether);
        vm.prank(artist);
        wit.transfer(address(s), 17_850_000 ether); // exactly what the deploy script sends

        targetContract(address(h));
    }

    // ───────── checked after every single action ─────────

    /// Nobody but the artist can use an artist power, and no re-entry ever got through.
    function invariant_no_privilege_leak() public view {
        assertFalse(h.strangerGotPrivileged(), "a stranger used an artist-only function");
        uint256 n = h.backerCount();
        for (uint256 i = 10; i < n; i++) {
            assertEq(Reenterer(payable(h.backers(i))).reentrySuccesses(), 0, "a re-entry got through");
        }
    }

    /// Every payout so far was exact, once, and never both WIT and a refund.
    function invariant_every_payout_was_exact() public view {
        assertFalse(h.badPayout(), "a backer was paid the wrong amount, or twice");
    }

    /// The contract's books match what backers really paid, partial fills included.
    function invariant_books_match_real_payments() public view {
        uint256 n = h.backerCount();
        for (uint256 i; i < n; i++) {
            address b = h.backers(i);
            if (h.refunded(b)) assertEq(s.contributed(b), 0);
            else assertEq(s.contributed(b), h.paid(b), "contributed() differs from the ETH that left the wallet");
        }
    }

    /// The sale can always cover every backer, in WIT on a success and in ETH on a failure.
    function invariant_sale_stays_solvent_for_backers() public view {
        uint256 n = h.backerCount();
        if (s.failed()) {
            uint256 owedEth;
            for (uint256 i; i < n; i++) if (!h.refunded(h.backers(i))) owedEth += h.paid(h.backers(i));
            assertGe(address(s).balance, owedEth, "a failed sale cannot refund every backer");
        } else {
            uint256 owedWit;
            for (uint256 i; i < n; i++) {
                address b = h.backers(i);
                if (!h.claimedIt(b)) owedWit += (h.paid(b) * RATE) / 1 ether;
            }
            assertGe(wit.balanceOf(address(s)), owedWit, "the sale holds less WIT than backers are owed");
        }
    }

    /// The stranger never ends up holding anything, and no WIT is created or destroyed.
    function invariant_nothing_leaks() public view {
        assertEq(wit.balanceOf(h.stranger()), 0, "the stranger got WIT");
        assertEq(wit.totalSupply(), 21_000_000 ether, "WIT supply changed");
    }

    /// THE KEY ONE. From whatever state the attacker sequence reached, play the sale to its end and make
    /// every backer leave. Each must get exactly what they paid for: their WIT after a success, their ETH
    /// after a failure. It is played TWICE from the same snapshot, with the hostile moves forced in the
    /// worst order before any backer exits:
    ///   early: at the close, a stranger sweeps, the artist withdraws, the stranger sweeps again;
    ///   late:  at the lock's opening (180 days), the same, then the artist releases everything.
    /// Then the chain is rewound so the attack sequence carries on from where it was.
    function invariant_every_backer_can_still_get_out() public {
        uint256 snap = vm.snapshotState();
        _endgame(false);
        vm.revertToState(snap);
        snap = vm.snapshotState();
        _endgame(true);
        vm.revertToState(snap);
    }

    function _endgame(bool late) internal {
        if (s.isOpen()) {
            uint256 t = s.clockEnds() != 0 ? s.clockEnds() : s.FAIL_DEADLINE();
            if (block.timestamp < t) vm.warp(t);
        }
        if (!s.succeeded() && !s.failed()) vm.warp(s.clockEnds());
        assertTrue(s.succeeded() || s.failed(), "the sale can neither close nor fail");

        uint256 n = h.backerCount();
        if (s.succeeded()) {
            if (late && block.timestamp < r.unlockAt()) vm.warp(r.unlockAt());
            vm.prank(address(0x57A2));
            try s.sweepUnsold() {} catch {}
            vm.prank(artist);
            try s.withdraw() {} catch {}
            vm.prank(address(0x57A2));
            try s.sweepUnsold() {} catch {}
            if (late) {
                uint256 all = wit.balanceOf(address(r));
                vm.prank(artist);
                try r.release(all) {} catch {}
            }
            uint256 open = s.closedAt() + s.CLAIM_GRACE();
            if (block.timestamp < open) vm.warp(open);
            for (uint256 i; i < n; i++) {
                address b = h.backers(i);
                if (h.paid(b) == 0 || h.claimedIt(b)) continue;
                uint256 before = wit.balanceOf(b);
                vm.prank(b);
                s.claim(); // must not revert
                assertEq(wit.balanceOf(b) - before, (h.paid(b) * RATE) / 1 ether, "a backer was short-changed");
            }
        } else {
            vm.prank(artist);
            try s.withdraw() {} catch {}
            vm.prank(artist);
            try s.recover() {} catch {}
            for (uint256 i; i < n; i++) {
                address b = h.backers(i);
                if (h.paid(b) == 0 || h.refunded(b)) continue;
                uint256 before = b.balance;
                vm.prank(b);
                s.refund(); // must not revert
                assertEq(b.balance - before, h.paid(b), "a backer was not refunded in full");
            }
        }
    }

    /// One line per random run, appended to a log, so the report can say what the search reached.
    function afterInvariant() external {
        string memory p = vm.envOr("HEIST_LOG", string(""));
        if (bytes(p).length == 0) return;
        uint256 state = s.succeeded() ? 1 : s.failed() ? 2 : 0;
        vm.writeLine(p, string.concat(
            vm.toString(state), ",", vm.toString(h.nBuys()), ",", vm.toString(h.nPartialFills()), ",",
            vm.toString(h.nClaims()), ",", vm.toString(h.nRefunds()), ",", vm.toString(h.nWithdraws()), ",",
            vm.toString(h.nSweeps()), ",", vm.toString(h.nRecovers()), ",", vm.toString(h.nReleases()), ",",
            vm.toString(h.nExtends()), ",", vm.toString(s.raised())
        ));
    }
}

/// A pool generation that has not been retired: the only thing the sale asks of WIT's MINTER.
contract LiveGeneration {
    function successor() external pure returns (address) { return address(0); }
}
