// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {console2} from "forge-std/Test.sol";
import {ConfidentialPool} from "tacit/ConfidentialPool.sol";
import {LiquidityHarness} from "./ArchiveLiquidity.t.sol";
import {ArchiveEdition} from "../src/ArchiveEdition.sol";
import {ArchiveSale} from "../src/ArchiveSale.sol";

/// A piece's whole life after the mint, each step settled from the pinned mainnet proof program's exact output for
/// this test's piece (fixtures/lifecycle_*_pv.hex, built by tools/gen-archive-lifecycle-fixtures.mjs and the
/// execute-only runners in tools/guest-exec):
///
///   mint (A)  →  wrap ETH (C)  →  private transfer A→B  →  private sale B→C for ETH  →  gift C→D  →  redeem (D)
///
/// Every step spends the note the step before created, against the pool's own tree roots, so this is the chain of
/// custody a real piece goes through: the same keys, notes and positions, in order.
contract ArchiveLifecycleTest is LiquidityHarness {
    ArchiveSale sale;
    ArchiveEdition piece;
    address buyer = makeAddr("buyer");
    address carol = makeAddr("carol"); // the buyer in the private sale; wraps her ETH first
    uint256 constant CAROL_ETH = 2_000_000; // in-system units of the harness's cETH (unit scale 1)

    function setUp() public override {
        super.setUp();
        // Same deployment order as ArchiveWrapMintTest, so the piece (and its mint fixture) are the same.
        sale = new ArchiveSale(address(factory), address(this), 1);
        uint32[] memory seeds = new uint32[](1);
        seeds[0] = 1;
        factory.createSeries(_config(1, poolId, 0, address(sale)), seeds, NAME, DESCRIPTION);
        piece = ArchiveEdition(factory.archiveOf(address(this), 1));
    }

    /// The inputs the fixture generator needs.
    function test_lifecycle_inputs() public view {
        console2.log("CONTROLLER", address(piece));
        console2.log("COLL_ASSET");
        console2.logBytes32(piece.lpShareId(poolId));
        console2.log("ETH_ASSET");
        console2.logBytes32(ETH);
        console2.log("CHAIN_BINDING");
        console2.logBytes32(keccak256(abi.encodePacked(block.chainid, address(pool))));
        console2.log("COLL_VALUE", SHARES_PER_ARCHIVE);
        console2.log("ETH_VALUE", CAROL_ETH);
    }

    function _pv(string memory step) internal view returns (bytes memory out, ConfidentialPool.PublicValues memory pv) {
        out = vm.parseBytes(vm.readFile(string.concat("fixtures/lifecycle_", step, "_pv.hex")));
        pv = abi.decode(out, (ConfidentialPool.PublicValues));
    }

    function _op(string memory step) internal view returns (string memory) {
        return vm.readFile(string.concat("fixtures/lifecycle_", step, "_op.json"));
    }

    /// Settles a step from `who`'s own wallet (self-submitted, as every Archive op is), with the empty memos the
    /// runners committed to.
    function _settle(address who, bytes memory out, ConfidentialPool.PublicValues memory pv) internal {
        bytes[] memory memos = new bytes[](pv.leaves.length + pv.lockLeaves.length);
        vm.prank(who, who);
        pool.settle(out, "", memos);
    }

    /// The mint, exactly as ArchiveWrapMintTest runs it: buy, draw, add liquidity, shield, settle the one proof.
    function _mint() internal {
        string memory op = vm.readFile("fixtures/wrap_mint_op.json");
        bytes memory out = vm.parseBytes(vm.readFile("fixtures/wrap_mint_pv.hex"));
        ConfidentialPool.PublicValues memory pv = abi.decode(out, (ConfidentialPool.PublicValues));
        sale.setPrice(0.1 ether);
        sale.setOpen(true);
        vm.deal(buyer, 1 ether);
        vm.prank(buyer, buyer);
        sale.buy{value: 0.1 ether}(1);
        vm.roll(vm.getBlockNumber() + 2);
        sale.draw(1);
        _fund(buyer, 1_000_000, 200_000);
        vm.startPrank(buyer, buyer);
        amm.createPairAndAddLiquidityPublic(TAC, ETH, FEE, 1_000_000, 200_000, 0, 0, buyer);
        pool.shieldShares(poolId, SHARES_PER_ARCHIVE, vm.parseJsonBytes32(op, ".depositCommit"));
        vm.stopPrank();
        assertEq(pv.leaves.length, 1, "the mint adds one note: the piece");
        _settle(buyer, out, pv);
        assertEq(piece.totalMinted(), 1);
    }

    function test_a_piece_is_minted_transferred_sold_gifted_and_redeemed() public {
        _mint();
        bytes32 nu = piece.position();
        assertTrue(nu != bytes32(0), "the minted piece has a position");
        (, uint256 shares,) = piece.positions(nu);
        assertEq(shares, SHARES_PER_ARCHIVE);

        // 1. Carol turns public cETH into a private note (she pays for the piece with it in step 3).
        {
            (bytes memory out, ConfidentialPool.PublicValues memory pv) = _pv("1_wrap");
            string memory op = _op("1_wrap");
            eth.mint(carol, CAROL_ETH);
            vm.startPrank(carol, carol);
            eth.approve(address(pool), CAROL_ETH);
            pool.wrap(ETH, CAROL_ETH, vm.parseJsonBytes32(op, ".depositCommit"));
            vm.stopPrank();
            assertEq(pv.depositsConsumed[0], vm.parseJsonBytes32(op, ".expected.depositId"));
            assertEq(pv.leaves, vm.parseJsonBytes32Array(op, ".expected.leaves"));
            _settle(carol, out, pv);
        }

        // 2. A private transfer: the minter's note is spent, a new one for Bob appears. Nothing names either of them,
        //    and the piece contract isn't called at all: its backing and art don't move.
        {
            (bytes memory out, ConfidentialPool.PublicValues memory pv) = _pv("2_transfer");
            string memory op = _op("2_transfer");
            assertEq(pv.nullifiers, vm.parseJsonBytes32Array(op, ".expected.nullifiers"), "spends the minted note");
            assertEq(pv.leaves, vm.parseJsonBytes32Array(op, ".expected.leaves"), "creates Bob's note");
            assertEq(pv.withdrawals.length, 0, "nothing leaves the pool");
            assertEq(pv.cdpCloses.length + pv.cdpMints.length, 0, "the position is untouched");
            _settle(makeAddr("anyone"), out, pv);
            // Replaying it fails: the minted note is spent.
            vm.expectRevert();
            _settle(makeAddr("anyone"), out, pv);
            assertEq(piece.position(), nu, "same position");
            assertEq(piece.files(), 1);
        }

        // 3. A private sale: Bob's piece for Carol's cETH, one atomic swap. Both notes are spent and each gets the
        //    other's asset; neither the price nor the parties are visible.
        {
            (bytes memory out, ConfidentialPool.PublicValues memory pv) = _pv("3_sale");
            string memory op = _op("3_sale");
            assertEq(pv.nullifiers, vm.parseJsonBytes32Array(op, ".expected.nullifiers"), "spends Bob's piece and Carol's ETH");
            assertEq(pv.leaves, vm.parseJsonBytes32Array(op, ".expected.leaves"), "piece to Carol, ETH to Bob");
            assertEq(pv.withdrawals.length, 0);
            _settle(makeAddr("anyone"), out, pv);
        }

        // 4–5. A gift: Carol locks the piece to a one-time key only Dave can derive; Dave claims it.
        {
            (bytes memory out, ConfidentialPool.PublicValues memory pv) = _pv("4_gift_lock");
            string memory op = _op("4_gift_lock");
            assertEq(pv.nullifiers.length, 1);
            assertEq(pv.nullifiers[0], vm.parseJsonBytes32(op, ".expected.nullifier"), "spends Carol's piece");
            assertEq(pv.lockLeaves.length, 1);
            assertEq(pv.lockLeaves[0], vm.parseJsonBytes32(op, ".expected.lockLeaf"));
            _settle(makeAddr("anyone"), out, pv);

            (out, pv) = _pv("5_gift_claim");
            op = _op("5_gift_claim");
            assertEq(pv.lockNullifiers.length, 1);
            assertEq(pv.lockNullifiers[0], vm.parseJsonBytes32(op, ".expected.lockNullifier"), "spends the lock");
            assertEq(pv.leaves, vm.parseJsonBytes32Array(op, ".expected.leaves"), "Dave's piece note");
            _settle(makeAddr("anyone"), out, pv);
            vm.expectRevert();
            _settle(makeAddr("anyone"), out, pv); // a gift is claimed once
        }

        // 6. Dave redeems: he burns the piece and, with the position key passed on with it, takes the backing back as
        //    an LP-share note. The piece contract records the redeem and the archive empties.
        {
            (bytes memory out, ConfidentialPool.PublicValues memory pv) = _pv("6_redeem");
            string memory op = _op("6_redeem");
            assertEq(pv.cdpCloses.length, 1);
            assertEq(pv.cdpCloses[0].controller, address(piece));
            assertEq(pv.cdpCloses[0].debtValue, 1, "burns the one piece");
            assertEq(pv.cdpCloses[0].positionNullifier, nu, "closes this piece's position");
            assertEq(pv.cdpCloses[0].legs.length, 1);
            assertEq(pv.cdpCloses[0].legs[0].asset, piece.lpShareId(poolId));
            assertEq(pv.cdpCloses[0].legs[0].value, SHARES_PER_ARCHIVE, "every LP share comes back");
            assertEq(pv.leaves, vm.parseJsonBytes32Array(op, ".expected.released"), "as a note for Dave");
            assertEq(pv.withdrawals.length, 0);

            _trade(40, 2_000_000); // fees accrue first, so the shares are worth more than at mint
            assertGt(piece.files(), 1);
            _settle(makeAddr("anyone"), out, pv);
            assertEq(piece.totalRedeemed(), 1);
            assertEq(piece.outstanding(), 0);
            (, uint256 left,) = piece.positions(nu);
            assertEq(left, 0, "the position is gone");
            assertEq(piece.files(), 0, "an empty archive");
            vm.expectRevert();
            _settle(makeAddr("anyone"), out, pv); // and it can't be redeemed twice
        }
    }
}
