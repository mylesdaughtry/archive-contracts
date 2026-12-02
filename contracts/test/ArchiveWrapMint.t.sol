// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {console2} from "forge-std/Test.sol";
import {ConfidentialPool} from "tacit/ConfidentialPool.sol";
import {LiquidityHarness} from "./ArchiveLiquidity.t.sol";
import {ArchiveEdition} from "../src/ArchiveEdition.sol";
import {ArchiveSale} from "../src/ArchiveSale.sol";
import {ArchiveToken} from "../src/ArchiveToken.sol";

/// The mint page's path, end to end, with Tacit's real proof program: buy a ticket, draw the piece, provide liquidity
/// and shield the shares (a pending deposit), then settle ONE `OP_WRAP_CDP_MINT` that locks that deposit behind the
/// piece and mints it. fixtures/wrap_mint_pv.hex is the pinned mainnet guest's exact output for this test's piece,
/// built by tools/gen-archive-wrap-mint-fixture.mjs. Tacit's relay proves `wrapcdpmint` for any controller (its
/// cBTC-only precheck covers plain `cdpmint`), so this is the op a collector's browser asks it to prove.
contract ArchiveWrapMintTest is LiquidityHarness {
    ArchiveSale sale;
    ArchiveEdition piece;
    address buyer = makeAddr("buyer");
    address other = makeAddr("other");

    function setUp() public override {
        super.setUp();
        sale = new ArchiveSale(address(factory), address(this), 1); // one piece, so the draw can only pick N° 001
        uint32[] memory seeds = new uint32[](1);
        seeds[0] = 1;
        factory.createSeries(_config(1, poolId, 0, address(sale)), seeds, NAME, DESCRIPTION);
        piece = ArchiveEdition(factory.archiveOf(address(this), 1));
    }

    /// The inputs the fixture generator needs for this test's piece.
    function test_fixture_inputs() public view {
        console2.log("CONTROLLER", address(piece));
        console2.log("COLL_ASSET");
        console2.logBytes32(piece.lpShareId(poolId));
        console2.log("CHAIN_BINDING");
        console2.logBytes32(keccak256(abi.encodePacked(block.chainid, address(pool))));
        console2.log("COLL_VALUE", SHARES_PER_ARCHIVE);
    }

    function test_one_proof_mint_by_the_ticket_holder() public {
        string memory op = vm.readFile("fixtures/wrap_mint_op.json");
        bytes memory out = vm.parseBytes(vm.readFile("fixtures/wrap_mint_pv.hex"));
        ConfidentialPool.PublicValues memory pv = abi.decode(out, (ConfidentialPool.PublicValues));
        assertEq(pv.cdpMints.length, 1);
        assertEq(pv.cdpMints[0].controller, address(piece), "built for this piece");
        assertEq(pv.cdpMints[0].debtAsset, piece.assetId());
        assertEq(pv.cdpMints[0].debtValue, 1);
        assertEq(pv.cdpMints[0].legs[0].asset, piece.lpShareId(poolId), "the collateral is LP shares");
        assertEq(pv.cdpMints[0].legs[0].value, SHARES_PER_ARCHIVE);
        assertEq(pv.depositsConsumed.length, 1, "it consumes the shieldShares deposit");
        assertEq(pv.nullifiers.length, 0, "no note is spent: the deposit is the collateral");
        assertEq(pv.fees.length, 0);

        // 1. Buy and draw. The series has a token: the mint below also mints the collector's share of it.
        ArchiveToken token = new ArchiveToken("Archive", "ARCHV", address(sale), address(this), address(this), address(0), 10_000 ether, SHARES_PER_ARCHIVE * 26, 2_500);
        sale.setToken(address(token));
        sale.setPrice(0.1 ether);
        sale.setOpen(true);
        vm.deal(buyer, 1 ether);
        vm.prank(buyer, buyer);
        sale.buy{value: 0.1 ether}(1);
        vm.roll(vm.getBlockNumber() + 2);
        sale.draw(1);
        assertEq(sale.ticketOfSeed(1), 1);

        // 2. Provide liquidity and shield the shares with the proof's commit.
        _fund(buyer, 1_000_000, 200_000);
        vm.startPrank(buyer, buyer);
        amm.createPairAndAddLiquidityPublic(TAC, ETH, FEE, 1_000_000, 200_000, 0, 0, buyer);
        bytes32 depositId = pool.shieldShares(poolId, SHARES_PER_ARCHIVE, vm.parseJsonBytes32(op, ".depositCommit"));
        vm.stopPrank();
        assertEq(depositId, pv.depositsConsumed[0], "the deposit is the one the proof consumes");

        // 3. Settle the proof. Someone else's transaction can't use it; the ticket holder's can.
        bytes[] memory memos = new bytes[](pv.leaves.length + pv.lockLeaves.length);
        vm.prank(other, other);
        vm.expectRevert(ArchiveEdition.NotYourPiece.selector);
        pool.settle(out, "", memos);

        uint256 idx = piece.feeIndex();
        vm.prank(buyer, buyer);
        pool.settle(out, "", memos);

        bytes32 nu = piece.positionNullifier(pv.cdpMints[0].positionLeaf);
        (uint256 mintIndex, uint256 shares,) = piece.positions(nu);
        assertEq(piece.totalMinted(), 1);
        assertEq(mintIndex, idx);
        assertEq(shares, SHARES_PER_ARCHIVE);
        assertEq(piece.files(), 1);
        (,,, bool minted) = sale.ticket(0);
        assertTrue(minted);
        assertEq(token.balanceOf(buyer), 10_000 ether, "the same settle minted the collector's tokens");
        assertEq(token.balanceOf(address(this)), 2_500 ether, "and the artist's liquidity reserve");

        // The same proof can't mint again: its deposit is consumed.
        vm.prank(buyer, buyer);
        vm.expectRevert();
        pool.settle(out, "", memos);

        _trade(40, 2_000_000);
        assertGt(piece.files(), 1, "and real trades grow it");
    }
}
