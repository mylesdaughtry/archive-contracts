// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test, console2} from "forge-std/Test.sol";
import {ConfidentialPool, CdpLeg} from "tacit/ConfidentialPool.sol";
import {TacitPublicAmm} from "tacit/TacitPublicAmm.sol";
import {PoolStateReader} from "tacit-test/PoolStateReader.sol";
import {ERC20} from "solady/tokens/ERC20.sol";
import {ArchiveEdition} from "../src/ArchiveEdition.sol";
import {ArchiveFactory} from "../src/ArchiveFactory.sol";
import {ArchiveRenderer} from "../src/ArchiveRenderer.sol";
import {ShieldedEdition} from "../src/ShieldedEdition.sol";
import {Base64} from "solady/utils/Base64.sol";
import {LibString} from "solady/utils/LibString.sol";

contract Token is ERC20 {
    string internal _sym;

    constructor(string memory s) {
        _sym = s;
    }

    function name() public view override returns (string memory) {
        return _sym;
    }

    function symbol() public view override returns (string memory) {
        return _sym;
    }

    function decimals() public pure override returns (uint8) {
        return 8;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract AcceptAnyProof {
    function verifyProof(bytes32, bytes calldata, bytes calldata) external pure {}
}

/// Liquidity-backed Archive on Tacit's real ConfidentialPool AND its real public AMM periphery (TacitPublicAmm).
/// Liquidity, swaps and fees run through the real AMM code with real tokens: no mocking there. Only the settles that
/// would carry a zero-knowledge proof (shielding the LP note, the mint, the redeem) use the accept-any verifier.
abstract contract LiquidityHarness is Test {
    ConfidentialPool pool;
    TacitPublicAmm amm;
    ArchiveFactory factory;
    ArchiveRenderer renderer;
    Token tac;
    Token eth;
    bytes32 TAC;
    bytes32 ETH;
    bytes32 poolId;
    uint32 constant FEE = 30; // 0.30%, the live TAC/cETH pool's fee

    address minter = makeAddr("minter");
    address trader = makeAddr("trader");
    address otherLp = makeAddr("other-lp");

    uint256 constant SHARES_PER_ARCHIVE = 100_000;
    bytes32 constant POSITION = keccak256("archive-position-1");

    function setUp() public virtual {
        vm.chainId(1);
        amm = new TacitPublicAmm(address(this));
        pool = new ConfidentialPool(
            address(new AcceptAnyProof()),
            bytes32(uint256(0xABCD)),
            bytes32(0),
            address(0),
            address(0),
            bytes32(0),
            6,
            bytes32(0),
            bytes32(0),
            address(0),
            address(0),
            address(0),
            address(amm)
        );
        amm.initialize(address(pool));
        tac = new Token("TAC");
        eth = new Token("cETH");
        TAC = pool.registerWrapped(address(tac), 1, bytes32(0), "Tacit Token", "TAC", 8);
        ETH = pool.registerWrapped(address(eth), 1, bytes32(0), "Ether", "cETH", 8);
        (bytes32 lo, bytes32 hi) = TAC < ETH ? (TAC, ETH) : (ETH, TAC);
        poolId = keccak256(abi.encode(lo, hi, FEE));

        // Seed the pool: 50M TAC-units against 10M ETH-units.
        _fund(address(this), 50_000_000, 10_000_000);
        amm.createPairAndAddLiquidityPublic(TAC, ETH, FEE, 50_000_000, 10_000_000, 0, 0, address(this));

        renderer = new ArchiveRenderer();
        factory = new ArchiveFactory(address(pool), address(renderer));
        _fund(trader, 500_000_000, 100_000_000);
    }

    function _fund(address who, uint256 a, uint256 b) internal {
        tac.mint(who, a);
        eth.mint(who, b);
        vm.startPrank(who);
        tac.approve(address(amm), type(uint256).max);
        eth.approve(address(amm), type(uint256).max);
        vm.stopPrank();
    }

    function _archive(uint64 supply, bytes32 pid, bytes32 salt) internal returns (ArchiveEdition) {
        return _archive(supply, pid, salt, 58);
    }

    function _archive(uint64 supply, bytes32 pid, bytes32 salt, uint32 seed) internal returns (ArchiveEdition) {
        return factory.create(_config(supply, pid, seed), NAME, DESCRIPTION, "<svg xmlns='http://www.w3.org/2000/svg'/>", salt);
    }

    string constant NAME = "Archive";
    string constant DESCRIPTION = "Files, then volumes, then a collection.";

    function _config(uint64 supply, bytes32 pid, uint32 seed) internal pure returns (ArchiveEdition.Config memory) {
        return _config(supply, pid, seed, address(0));
    }

    function _config(uint64 supply, bytes32 pid, uint32 seed, address sale)
        internal
        pure
        returns (ArchiveEdition.Config memory)
    {
        return ArchiveEdition.Config({
            maxSupply: supply,
            sharesPerUnit: SHARES_PER_ARCHIVE,
            redeemWindow: 0,
            minter: address(0),
            lpPoolId: pid,
            bpsPerFile: 25,
            maxFiles: 100,
            seed: seed,
            sale: sale,
            minHold: 0
        });
    }

    /// Burn the Archive note and release its LP shares as a fresh note (the holder's self-submitted redeem).
    function _redeem(ArchiveEdition a, bytes32 nu) internal {
        _settle(_redeemPv(a, nu));
    }

    function _redeemPv(ArchiveEdition a, bytes32 nu) internal view returns (ConfidentialPool.PublicValues memory pv) {
        pv = _pv();
        pv.spendRoot = pool.currentRoot();
        pv.cdpPositionRoot = PoolStateReader.cdpRoot(pool);
        pv.nullifiers = _one(keccak256("archive-note-nullifier"));
        pv.leaves = _one(keccak256("released-lp-note"));
        pv.cdpCloses = new ConfidentialPool.CdpClose[](1);
        pv.cdpCloses[0] = ConfidentialPool.CdpClose({
            controller: address(a),
            debtValue: 1,
            repaid: 1,
            rateSnapshot: 0,
            positionNullifier: nu,
            legs: _legs(a.lpShareId(poolId), SHARES_PER_ARCHIVE)
        });
    }

    function _pv() internal view returns (ConfidentialPool.PublicValues memory pv) {
        pv.version = 1;
        pv.chainBinding = keccak256(abi.encodePacked(block.chainid, address(pool)));
    }

    function _settle(ConfidentialPool.PublicValues memory pv) internal {
        bytes[] memory memos = new bytes[](pv.leaves.length + pv.lockLeaves.length);
        bytes32 mr;
        for (uint256 i; i < memos.length; ++i) mr = keccak256(abi.encodePacked(mr, keccak256(memos[i])));
        pv.memoRoot = mr;
        pool.settle(abi.encode(pv), "", memos);
    }

    function _one(bytes32 x) internal pure returns (bytes32[] memory a) {
        a = new bytes32[](1);
        a[0] = x;
    }

    function _legs(bytes32 asset, uint256 v) internal pure returns (CdpLeg[] memory l) {
        l = new CdpLeg[](1);
        l[0] = CdpLeg({asset: asset, value: v});
    }

    /// The minter provides liquidity publicly, then shields the shares into a private LP-share note
    /// (ConfidentialPool.shieldShares + the OP_WRAP settle that turns the pending deposit into a note).
    function _lpNote(bytes32 noteLeaf) internal returns (bytes32 root) {
        _fund(minter, 1_000_000, 200_000);
        vm.prank(minter);
        uint256 got = amm.createPairAndAddLiquidityPublic(TAC, ETH, FEE, 1_000_000, 200_000, 0, 0, minter);
        assertGe(got, SHARES_PER_ARCHIVE, "enough shares for one Archive");
        vm.prank(minter);
        bytes32 depositId = pool.shieldShares(poolId, SHARES_PER_ARCHIVE, keccak256(abi.encode("lp-note-commit", noteLeaf)));
        ConfidentialPool.PublicValues memory pv = _pv();
        pv.depositsConsumed = _one(depositId);
        pv.leaves = _one(noteLeaf);
        _settle(pv);
        return pool.currentRoot();
    }

    function _mintPv(ArchiveEdition a, bytes32 position, bytes32 root)
        internal
        view
        returns (ConfidentialPool.PublicValues memory pv)
    {
        pv = _pv();
        pv.spendRoot = root;
        pv.nullifiers = _one(keccak256(abi.encode("lp-note-nullifier", position)));
        pv.leaves = _one(keccak256(abi.encode("archive-note", position)));
        pv.cdpMints = new ConfidentialPool.CdpMint[](1);
        pv.cdpMints[0] = ConfidentialPool.CdpMint({
            controller: address(a),
            debtAsset: a.assetId(),
            debtValue: 1,
            positionLeaf: position,
            rateSnapshot: 0,
            legs: _legs(a.lpShareId(poolId), SHARES_PER_ARCHIVE),
            owner: keccak256("fresh-position-owner")
        });
    }

    function _mintArchive(ArchiveEdition a) internal returns (bytes32 nullifier) {
        bytes32 root = _lpNote(keccak256("lp-note-leaf"));
        _settle(_mintPv(a, POSITION, root));
        return a.positionNullifier(POSITION);
    }

    /// Round trips through the real public AMM: TAC→ETH then ETH→TAC, `size` TAC-units in each time.
    function _trade(uint256 rounds, uint256 size) internal {
        vm.startPrank(trader);
        for (uint256 i; i < rounds; ++i) {
            uint256 out = amm.swapPublic(TAC, ETH, FEE, size, 0, 0, trader);
            amm.swapPublic(ETH, TAC, FEE, out, 0, 0, trader);
        }
        vm.stopPrank();
    }

    function _price() internal view returns (uint256) {
        (,,, uint256 rA, uint256 rB,,) = pool.pools(poolId);
        return TAC < ETH ? rB * 1e18 / rA : rA * 1e18 / rB; // ETH per TAC, 1e18-scaled
    }
}

contract ArchiveLiquidityTest is LiquidityHarness {
    function test_lp_share_id_matches_pool() public {
        ArchiveEdition a = _archive(1, poolId, "a");
        // An OP_WRAP of shielded shares and a mint against them only line up if the ids agree. The pool keys the
        // pending deposit by its own _lpShareId; a mint naming a different collateral id is refused by the edition.
        assertEq(a.COLLATERAL_ASSET(), a.lpShareId(poolId));
        assertEq(a.LP_POOL_ID(), poolId);
    }

    function test_mint_against_lp_shares_records_the_fee_index() public {
        ArchiveEdition a = _archive(1, poolId, "a");
        bytes32 root = _lpNote(keccak256("lp-note-leaf"));
        uint256 idx = a.feeIndex(); // after the minter's own add, the state the mint settles against
        _settle(_mintPv(a, POSITION, root));
        bytes32 nu = a.positionNullifier(POSITION);
        (uint256 mintIndex, uint256 shares,) = a.positions(nu);
        assertEq(mintIndex, idx, "index snapshotted at mint");
        assertEq(shares, SHARES_PER_ARCHIVE);
        assertEq(a.growthBps(nu), 0);
        assertEq(a.filesEarned(nu), 1, "a new Archive holds its seed file");
        assertEq(a.positionCount(), 1);
    }

    function test_plain_eth_collateral_is_refused() public {
        ArchiveEdition a = _archive(1, poolId, "a");
        bytes32 root = _lpNote(keccak256("lp-note-leaf"));
        ConfidentialPool.PublicValues memory pv = _mintPv(a, POSITION, root);
        pv.cdpMints[0].legs = _legs(ETH, SHARES_PER_ARCHIVE);
        vm.expectRevert(ShieldedEdition.BadCollateral.selector);
        _settle(pv);
    }

    function test_too_few_shares_is_refused() public {
        ArchiveEdition a = _archive(1, poolId, "a");
        bytes32 root = _lpNote(keccak256("lp-note-leaf"));
        ConfidentialPool.PublicValues memory pv = _mintPv(a, POSITION, root);
        pv.cdpMints[0].legs = _legs(a.lpShareId(poolId), SHARES_PER_ARCHIVE - 1);
        vm.expectRevert(ShieldedEdition.BadCollateral.selector);
        _settle(pv);
    }

    /// The minimum is a floor, not a fixed size: a collector can back a piece with as much as they like. The piece keeps
    /// what was locked, values all of it, and earns in proportion, while the art (the percentage earned) is the same.
    function test_backing_more_than_the_minimum_earns_in_proportion_at_the_same_pace() public {
        ArchiveEdition small = _archive(1, poolId, "small", 58);
        ArchiveEdition big = _archive(1, poolId, "big", 59);
        uint256 more = SHARES_PER_ARCHIVE * 27; // ≈ 1 ETH against a 0.0375 ETH minimum
        _settle(_mintPv(small, POSITION, _lpNote(keccak256("lp-note-small"))));
        ConfidentialPool.PublicValues memory pv = _mintPv(big, keccak256("big-position"), _lpNote(keccak256("lp-note-big")));
        pv.cdpMints[0].legs = _legs(big.lpShareId(poolId), more);
        _settle(pv);
        bytes32 nuS = small.positionNullifier(POSITION);
        bytes32 nuB = big.positionNullifier(keccak256("big-position"));
        (, uint256 sharesB,) = big.positions(nuB);
        assertEq(sharesB, more, "the piece records everything locked, not just the minimum");

        _trade(40, 2_000_000);
        assertGt(small.growthBps(nuS), 0);
        assertEq(big.growthBps(nuB), small.growthBps(nuS), "same percentage earned");
        assertEq(big.filesEarned(nuB), small.filesEarned(nuS), "so the same art");
        (uint256 aS, uint256 bS, uint256 eaS, uint256 ebS) = small.backing(nuS);
        (uint256 aB, uint256 bB, uint256 eaB, uint256 ebB) = big.backing(nuB);
        assertApproxEqAbs(aB, aS * 27, 27, "27x the backing (A)");
        assertApproxEqAbs(bB, bS * 27, 27, "27x the backing (B)");
        assertApproxEqAbs(eaB, eaS * 27, 27, "and 27x the fees earned (A)");
        assertApproxEqAbs(ebB, ebS * 27, 27, "and 27x the fees earned (B)");
    }

    /// A piece must stay backed for MIN_HOLD after mint: a redeem before then is refused (and says when it unlocks), after
    /// it goes through. The series uses 24 hours.
    function test_a_piece_cant_be_redeemed_before_its_minimum_hold() public {
        ArchiveEdition.Config memory c = _config(1, poolId, 58);
        c.minHold = 7 days;
        ArchiveEdition a = factory.create(c, NAME, DESCRIPTION, "<svg xmlns='http://www.w3.org/2000/svg'/>", "held");
        bytes32 nu = _mintArchive(a);
        assertEq(a.MIN_HOLD(), 7 days);
        uint256 unlocks = a.unlocksAt();
        assertEq(unlocks, block.timestamp + 7 days);
        vm.warp(unlocks - 1);
        ConfidentialPool.PublicValues memory pv = _redeemPv(a, nu); // built first: expectRevert applies to the next call
        vm.expectRevert(abi.encodeWithSelector(ArchiveEdition.HeldUntil.selector, unlocks));
        _settle(pv);
        assertEq(a.totalRedeemed(), 0);
        vm.warp(unlocks);
        _redeem(a, nu);
        assertEq(a.totalRedeemed(), 1, "redeemable from the moment the hold ends");
        assertEq(a.unlocksAt(), 0);
    }

    /// Audit, December 1: a redeem window that ends before the hold would lock the backing for good (before the hold the
    /// close reverts HeldUntil, after the window NotRedeemable). Such a piece can't be deployed; a longer window works.
    function test_a_redeem_window_that_ends_before_the_hold_is_refused() public {
        ArchiveEdition.Config memory c = _config(1, poolId, 59);
        c.minHold = 1 days;
        c.redeemWindow = 1 hours;
        vm.expectRevert(ArchiveEdition.WindowEndsBeforeHold.selector);
        factory.create(c, NAME, DESCRIPTION, "", "short");
        c.redeemWindow = 1 days; // closes the second the hold ends: no time to redeem either
        vm.expectRevert(ArchiveEdition.WindowEndsBeforeHold.selector);
        factory.create(c, NAME, DESCRIPTION, "", "equal");
        c.redeemWindow = 2 days;
        ArchiveEdition a = factory.create(c, NAME, DESCRIPTION, "<svg xmlns='http://www.w3.org/2000/svg'/>", "ok");
        bytes32 nu = _mintArchive(a);
        vm.warp(a.unlocksAt());
        _redeem(a, nu);
        assertEq(a.totalRedeemed(), 1, "redeemable between the hold's end and the window's");
    }

    function test_trading_fees_grow_the_backing_and_the_art() public {
        ArchiveEdition a = _archive(1, poolId, "a");
        bytes32 nu = _mintArchive(a);
        (uint256 a0, uint256 b0,,) = a.backing(nu);

        _trade(40, 2_000_000); // 80 swaps, each ~4% of the TAC reserve
        uint256 g = a.growthBps(nu);
        (uint256 a1, uint256 b1, uint256 ea, uint256 eb) = a.backing(nu);
        console2.log("fee growth (bps) after 80 swaps:", g);
        console2.log("files earned:", a.filesEarned(nu));
        console2.log("backing TAC-units  before / after:", a0, a1);
        console2.log("backing ETH-units  before / after:", b0, b1);
        console2.log("earned TAC-units / ETH-units:", ea, eb);

        assertGt(g, 0, "fees grew the index");
        assertEq(a.filesEarned(nu), 1 + g / 25);
        assertGt(a.filesEarned(nu), 1, "the archivist filed new work");
        assertGe(a1, a0, "TAC side of the backing did not shrink");
        assertGe(b1, b0, "ETH side of the backing did not shrink");
        assertTrue(a1 > a0 || b1 > b0, "and grew");
        assertGt(ea + eb, 0);
    }

    function test_price_moves_alone_do_not_grow_the_art() public {
        // A zero-fee pool isolates price: a large one-way swap moves the price but earns nothing.
        (bytes32 lo, bytes32 hi) = TAC < ETH ? (TAC, ETH) : (ETH, TAC);
        bytes32 zeroFeePool = keccak256(abi.encode(lo, hi, uint32(0)));
        _fund(address(this), 50_000_000, 10_000_000);
        amm.createPairAndAddLiquidityPublic(TAC, ETH, 0, 50_000_000, 10_000_000, 0, 0, address(this));
        ArchiveEdition a = _archive(1, zeroFeePool, "zero-fee");
        uint256 idx0 = a.feeIndex();
        (,,, uint256 rA0, uint256 rB0,,) = pool.pools(zeroFeePool);

        vm.prank(trader);
        amm.swapPublic(TAC, ETH, 0, 25_000_000, 0, 0, trader); // +50% TAC into the pool
        (,,, uint256 rA1, uint256 rB1,,) = pool.pools(zeroFeePool);
        uint256 idx1 = a.feeIndex();

        uint256 priceBefore = rB0 * 1e18 / rA0;
        uint256 priceAfter = rB1 * 1e18 / rA1;
        console2.log("price moved by (bps):", priceBefore > priceAfter ? (priceBefore - priceAfter) * 10_000 / priceBefore : (priceAfter - priceBefore) * 10_000 / priceBefore);
        console2.log("fee index moved by (parts per 1e18):", idx1 > idx0 ? idx1 - idx0 : idx0 - idx1);
        // Rounding in the pool's favour can nudge k up by a hair; it must stay far below one file (25 bps).
        assertLe((idx1 > idx0 ? idx1 - idx0 : 0) * 10_000 / idx0, 0, "under 1 bps: a price move files nothing");
    }

    function test_new_liquidity_does_not_dilute_the_index() public {
        ArchiveEdition a = _archive(1, poolId, "a");
        bytes32 nu = _mintArchive(a);
        uint256 before = a.feeIndex();
        _fund(otherLp, 40_000_000, 8_000_000);
        vm.prank(otherLp);
        amm.createPairAndAddLiquidityPublic(TAC, ETH, FEE, 40_000_000, 8_000_000, 0, 0, otherLp);
        uint256 afterAdd = a.feeIndex();
        assertGe(afterAdd, before, "an in-ratio add never lowers it (rounding favours existing LPs)");
        assertEq(a.growthBps(nu), (afterAdd - before) * 10_000 / before);
        assertEq(a.filesEarned(nu), 1, "and doesn't file anything");
    }

    function test_redeem_returns_the_shares_now_worth_more_and_empties_the_archive() public {
        ArchiveEdition a = _archive(1, poolId, "a");
        bytes32 nu = _mintArchive(a);
        (uint256 a0, uint256 b0) = a.sharesValue(SHARES_PER_ARCHIVE);
        _trade(40, 2_000_000);
        (uint256 a1, uint256 b1) = a.sharesValue(SHARES_PER_ARCHIVE);

        // Burn the Archive note, release the SAME number of LP shares as a fresh note.
        _redeem(a, nu);

        assertEq(a.totalRedeemed(), 1);
        assertEq(a.filesEarned(nu), 0, "the archive is emptied");
        assertEq(a.growthBps(nu), 0);
        assertTrue(a1 > a0 || b1 > b0, "the released shares are worth more than at mint");
        assertGe(a1, a0);
        assertGe(b1, b0);
        console2.log("100k shares worth at mint (TAC, ETH):", a0, b0);
        console2.log("100k shares worth at redeem (TAC, ETH):", a1, b1);
    }

    function test_relayed_redeem_cannot_take_its_fee_in_lp_shares() public {
        // LP-share assets are never registered (so a note of them can't be unwrapped); a relay fee in them can't be
        // paid. A redeem must be submitted by the holder (fee 0), the same as the 1-of-1's own moves.
        ArchiveEdition a = _archive(1, poolId, "a");
        bytes32 nu = _mintArchive(a);
        ConfidentialPool.PublicValues memory pv = _pv();
        pv.spendRoot = pool.currentRoot();
        pv.cdpPositionRoot = PoolStateReader.cdpRoot(pool);
        pv.nullifiers = _one(keccak256("archive-note-nullifier"));
        pv.leaves = _one(keccak256("released-lp-note"));
        pv.fees = new ConfidentialPool.FeePayment[](1);
        pv.fees[0] = ConfidentialPool.FeePayment({assetId: a.lpShareId(poolId), value: 10});
        pv.cdpCloses = new ConfidentialPool.CdpClose[](1);
        pv.cdpCloses[0] = ConfidentialPool.CdpClose({
            controller: address(a),
            debtValue: 1,
            repaid: 1,
            rateSnapshot: 0,
            positionNullifier: nu,
            legs: _legs(a.lpShareId(poolId), SHARES_PER_ARCHIVE)
        });
        vm.expectRevert(ConfidentialPool.NotRegistered.selector);
        _settle(pv);
    }

    function test_edition_older_archives_have_earned_more() public {
        ArchiveEdition a = _archive(10, poolId, "ten");
        bytes32[] memory nus = new bytes32[](3);
        for (uint256 i; i < 3; ++i) {
            bytes32 pos = keccak256(abi.encode("pos", i));
            bytes32 root = _lpNote(keccak256(abi.encode("lp-note", i)));
            _settle(_mintPv(a, pos, root));
            nus[i] = a.positionNullifier(pos);
            _trade(10, 2_000_000); // trading between mints: earlier Archives have earned longer
        }
        assertGt(a.growthBps(nus[0]), a.growthBps(nus[1]), "the oldest Archive has earned the most");
        assertGt(a.growthBps(nus[1]), a.growthBps(nus[2]));
        assertEq(a.positionCount(), 3);
        for (uint256 i; i < 3; ++i) console2.log("Archive", i, "files:", a.filesEarned(nus[i]));
    }

    function test_own_pool_with_a_creator_fee_skim() public {
        // Anyone can found a pool whose swaps pay a protocol-fee skim to a chosen pubkey: the artist's royalty route.
        bytes32 artistKey = keccak256("artist-x-only-pubkey");
        bytes32 own = pool.createPair(TAC, ETH, 100, 2, artistKey, 2_000); // 1% pool fee, 20% of it to the artist
        assertTrue(own != poolId, "a distinct pool from the no-skim one");
        (bool init,,,,, uint32 fee, uint256 shares) = pool.pools(own);
        assertTrue(init);
        assertEq(fee, 100);
        assertEq(shares, 0, "empty until someone adds liquidity");
        // An Archive can be pointed at it; it goes live once the pool has liquidity.
        ArchiveEdition a = _archive(1, own, "own-pool");
        vm.expectRevert(ArchiveEdition.PoolNotLive.selector);
        a.feeIndex();
    }
}
