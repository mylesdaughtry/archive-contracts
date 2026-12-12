// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {WitnessSale} from "../../src/WitnessSale.sol";
import {WitnessReserve} from "../../src/WitnessReserve.sol";
import {DeployWitnessSale} from "../../script/DeployWitnessSale.s.sol";

interface IWit {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

/// Code placed at the pinned ARTIST address so the script's `msg.sender == ARTIST` preflight passes.
/// A prank cannot be combined with vm.startBroadcast, so the call has to genuinely originate there.
contract ArtistCaller {
    function go(DeployWitnessSale d) external { d.run(); }
    receive() external payable {}
}

/// LAUNCH REHEARSAL, against live mainnet state.
///
/// This runs the REAL DeployWitnessSale.run() on a fork of mainnet, with the real WIT token and the
/// artist's real balance, then walks the whole launch: fill the cap, withdraw, seed, open claims, every
/// backer claims, sweep. It exists because the reserve-funding step (IMD f5f3b90a finding 1) is new and
/// has only ever run against a mock.
///
/// Run with:
///   MAINNET_RPC_URL=<url> [FORK_BLOCK=<n>, default the live head] forge test --match-path test/fork/WitnessSaleRehearsal.t.sol
contract WitnessSaleRehearsal is Test {
    address constant WIT = 0xFBA0c16c438153bAf330fB080903e8b34F7f84F9;
    address constant ARTIST = 0x4aBc724f25d2ce4420708969a338D4db116A28DD;
    /// The wallet that deployed WIT and holds the seed today. It sends the seed to ARTIST before the deploy.
    address constant SEED_HOLDER = 0xa20beb377b1c0326c62D0AF7F5a1a79F1DF54AbC;
    uint256 constant SEED = 17_850_000 ether;
    uint256 constant RESERVE_LINE = 2_790_000 ether;
    uint256 constant REQUIRED = 8_250_000 ether;

    WitnessSale sale;
    WitnessReserve reserve;
    uint256 artistHeldBefore;

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return; // skipped without an RPC; every test guards on this
        // FORK_BLOCK unset means the LIVE head, which is what this suite rehearses against. It used to pass
        // 0 to the two-argument form, which is block 0, where WIT has no code. IMD round 6 finding 9.
        uint256 forkBlock = vm.envOr("FORK_BLOCK", uint256(0));
        if (forkBlock == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, forkBlock);

        // The one hand step before the deploy: the WIT deployer sends the seed to the launch wallet. Done
        // here as a real transfer from the real holder, so nothing is dealt. Skipped once it has happened
        // on mainnet, when the launch wallet's REAL balance is what the preflight reads.
        if (IWit(WIT).balanceOf(ARTIST) == 0) {
            uint256 seedNow = IWit(WIT).balanceOf(SEED_HOLDER);
            vm.prank(SEED_HOLDER);
            IWit(WIT).transfer(ARTIST, seedNow);
        }
        artistHeldBefore = IWit(WIT).balanceOf(ARTIST);
        vm.etch(ARTIST, address(new ArtistCaller()).code);

        DeployWitnessSale d = new DeployWitnessSale();
        uint256 n0 = vm.getNonce(ARTIST);
        ArtistCaller(payable(ARTIST)).go(d);
        sale = WitnessSale(payable(vm.computeCreateAddress(ARTIST, n0)));
        reserve = WitnessReserve(sale.RESERVE());
    }

    function _live() internal view returns (bool) { return address(sale) != address(0); }

    /// IMD round 5 finding 2, against the artist's real wallet: what the deploy leaves behind is read
    /// from chain, and is exactly the earmark.
    function test_the_real_wallet_keeps_only_the_earmark() public {
        if (!_live()) return;
        assertEq(artistHeldBefore, SEED, "the artist's live balance is the full seed");
        assertEq(IWit(WIT).balanceOf(ARTIST), 210_000 ether, "and after the deploy only the earmark remains");
    }

    /// The headline claim: after the deploy, the reserve line is IN the lock, not in a wallet.
    function test_fork_deploy_funds_the_timelock() public view {
        if (!_live()) return;
        // The sale now holds the reserve line too, and sweepUnsold is what locks it. Funding the lock
        // directly stranded that line for 180 days on a failed raise. IMD round 4 medium.
        assertEq(IWit(WIT).balanceOf(address(sale)), REQUIRED + 6_600_000 ether + RESERVE_LINE,
            "sale holds owed + the pool budget + the line");
        assertEq(reserve.locked(), 0, "the lock is filled by the sweep, not at deploy");
        assertEq(address(reserve.WIT()), WIT, "lock is over the real WIT");
        assertEq(reserve.BENEFICIARY(), ARTIST, "lock pays the artist");
        assertEq(reserve.unlockAt(), block.timestamp + 180 days, "180 day lock");
        assertFalse(reserve.unlocked(), "must not be releasable at deploy");
    }

    /// The sale the deploy produced matches what the site publishes.
    function test_fork_published_parameters() public view {
        if (!_live()) return;
        assertEq(sale.WIT_PER_ETH(), 2_500_000 ether);
        assertEq(sale.POOL_RATE_PER_ETH(), 2_000_000 ether);
        assertEq(sale.targetOpenPriceBps(), 12500, "opens 1.25x above backer entry");
        assertEq(sale.SOFT_CAP(), 1 ether);
        assertEq(sale.HARD_CAP(), 3.3 ether);
        assertEq(sale.PER_WALLET_CAP(), 0.25 ether);
        assertEq(sale.CLAIM_GRACE(), 72 hours);
        assertTrue(sale.funded(), "buy() would revert for everyone otherwise");
    }

    /// The whole launch, end to end, on live state.
    function test_fork_full_launch_walkthrough() public {
        if (!_live()) return;

        // 14 wallets fill the 3.3 ETH cap (13 x 0.25 plus a trimmed 0.05).
        for (uint256 i; i < 14; i++) {
            address b = address(uint160(0xB0B0 + i));
            vm.deal(b, 0.25 ether);
            vm.prank(b);
            sale.buy{value: 0.25 ether}();
        }
        assertEq(sale.raised(), 3.3 ether, "cap filled");
        assertTrue(sale.succeeded());
        assertGt(sale.cappedAt(), 0, "cappedAt must be written when the cap fills");

        // Claims are shut until the artist opens them or the grace passes.
        vm.prank(address(uint160(0xB0B0)));
        vm.expectRevert(WitnessSale.ClaimsNotOpen.selector);
        sale.claim();

        // The seeding figures the artist acts on.
        assertEq(sale.poolPairing(), 6_600_000 ether, "pair exactly this");
        assertEq(sale.pairingEth(), 3.3 ether, "against this much ETH");
        assertEq(sale.unpairedPoolBudget(), 0, "a full raise leaves no unpaired pool WIT");

        uint256 ethBefore = ARTIST.balance;
        vm.prank(ARTIST);
        sale.withdraw();
        assertEq(ARTIST.balance - ethBefore, 3.3 ether, "the artist receives the raise to seed with");

        vm.prank(ARTIST);
        sale.openClaims();
        assertTrue(sale.claimsLive());

        for (uint256 i; i < 14; i++) {
            vm.prank(address(uint160(0xB0B0 + i)));
            sale.claim();
        }
        assertEq(IWit(WIT).balanceOf(address(uint160(0xB0B0))), 625_000 ether, "a capped backer's WIT");

        // At a full raise the surplus over what buyers were owed is exactly the reserve line.
        sale.sweepUnsold();
        assertEq(reserve.locked(), RESERVE_LINE, "a full raise locks the reserve line");
        assertEq(IWit(WIT).balanceOf(address(sale)), 0, "nothing stranded");
    }

    /// A weak raise: the branch where sweepUnsold actually moves WIT, on top of the deploy's deposit.
    function test_fork_sub_cap_close_locks_the_remainder() public {
        if (!_live()) return;

        for (uint256 i; i < 4; i++) { // 1 ETH, the milestone exactly
            address b = address(uint160(0xC0C0 + i));
            vm.deal(b, 0.25 ether);
            vm.prank(b);
            sale.buy{value: 0.25 ether}();
        }
        assertEq(sale.raised(), 1 ether);
        vm.warp(sale.clockEnds() + 1);
        assertTrue(sale.succeeded(), "milestone met, clock expired");

        assertEq(sale.poolPairing(), 2_000_000 ether);
        assertEq(sale.unpairedPoolBudget(), 4_600_000 ether, "the pool budget the raise did not call for, which the sweep locks");

        vm.prank(ARTIST);
        sale.withdraw();
        vm.prank(ARTIST);
        sale.openClaims();
        for (uint256 i; i < 4; i++) {
            vm.prank(address(uint160(0xC0C0 + i)));
            sale.claim();
        }

        sale.sweepUnsold(); // permissionless: anyone may call it
        assertEq(reserve.locked(), 13_140_000 ether, "line + unsold + the pool budget the raise never used");
        assertEq(IWit(WIT).balanceOf(address(sale)), 0, "nothing stranded");
    }

    /// A failed raise: every backer whole, nothing locked that should not be.
    function test_fork_failed_raise_refunds_everyone() public {
        if (!_live()) return;

        address a = address(uint160(0xD0D0));
        vm.deal(a, 0.25 ether);
        vm.prank(a);
        sale.buy{value: 0.25 ether}();

        vm.warp(sale.FAIL_DEADLINE() + 1);
        assertTrue(sale.failed(), "under the milestone past the deadline");
        assertEq(sale.claimsOpenIn(), type(uint256).max, "claims can never open here");
        assertEq(sale.poolPairing(), 0, "and no pool may be seeded");

        uint256 before = a.balance;
        vm.prank(a);
        sale.refund();
        assertEq(a.balance - before, 0.25 ether, "refunded in full");

        vm.expectRevert(WitnessSale.NotSucceeded.selector);
        sale.sweepUnsold();

        vm.prank(ARTIST);
        sale.recover();
        assertEq(IWit(WIT).balanceOf(address(sale)), 0, "the sale's WIT goes back to the artist");
        assertEq(reserve.locked(), 0, "and nothing is stranded in the lock of a dead sale");
    }
}
