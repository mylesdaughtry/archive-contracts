// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ConfidentialPool} from "tacit/ConfidentialPool.sol";
import {LiquidityHarness} from "./ArchiveLiquidity.t.sol";
import {ArchiveEdition} from "../src/ArchiveEdition.sol";
import {ArchiveSale} from "../src/ArchiveSale.sol";

/// The paid, random mint: buy a ticket, the next block's hash draws a number, and only the ticket holder's own
/// transaction can mint that piece. Real ConfidentialPool and public AMM, as in ArchiveLiquidity.t.sol.
contract ArchiveSaleTest is LiquidityHarness {
    uint32 constant SIZE = 16;
    uint256 constant PRICE = 0.1 ether;

    ArchiveSale sale;
    address buyer = makeAddr("buyer");
    address other = makeAddr("other");

    function setUp() public override {
        super.setUp();
        sale = new ArchiveSale(address(factory), address(this), SIZE);
        uint32[] memory seeds = new uint32[](SIZE);
        for (uint32 i; i < SIZE; ++i) seeds[i] = i + 1;
        factory.createSeries(_config(1, poolId, 0, address(sale)), seeds, NAME, DESCRIPTION);
        vm.deal(buyer, 100 ether);
        vm.deal(other, 100 ether);
    }

    function _open() internal {
        sale.setPrice(PRICE);
        sale.setOpen(true);
    }

    function _piece(uint32 seed) internal view returns (ArchiveEdition) {
        return ArchiveEdition(factory.archiveOf(address(this), seed));
    }

    /// Buy one ticket as `who`, move past the deciding block, draw it; returns the drawn seed.
    function _buyAndDraw(address who) internal returns (uint32 seed) {
        vm.prank(who);
        uint256 t = sale.buy{value: PRICE}(1);
        vm.roll(vm.getBlockNumber() + 2);
        sale.draw(type(uint256).max);
        (,, seed,) = sale.ticket(t);
    }

    /// Mint `piece` against a fresh LP note, submitted by `who` (msg.sender and tx.origin).
    function _mintAs(ArchiveEdition piece, address who, bytes32 position) internal {
        bytes32 root = _lpNote(keccak256(abi.encode("lp", position)));
        ConfidentialPool.PublicValues memory pv = _mintPv(piece, position, root);
        pv.nullifiers = _one(keccak256(abi.encode("lp-null", position)));
        pv.leaves = _one(keccak256(abi.encode("note", position)));
        vm.prank(who, who);
        _settle(pv);
    }

    // ───────────── waves ─────────────

    function test_waves_cap_sales_until_the_artist_raises_them() public {
        _open();
        sale.setWaveCap(2);
        assertEq(sale.waveRemaining(), 2);
        vm.prank(buyer);
        sale.buy{value: PRICE * 2}(2);
        assertEq(sale.waveRemaining(), 0);
        vm.prank(other);
        vm.expectRevert(ArchiveSale.WaveSoldOut.selector);
        sale.buy{value: PRICE}(1);
        sale.setWaveCap(4); // the next wave
        vm.prank(other);
        sale.buy{value: PRICE * 2}(2);
        vm.prank(other);
        vm.expectRevert(ArchiveSale.WaveSoldOut.selector);
        sale.buy{value: PRICE}(1);
        sale.setWaveCap(0); // no cap: up to the series' size
        assertEq(sale.waveRemaining(), SIZE - 4);
        vm.prank(other);
        sale.buy{value: PRICE}(1);
    }

    function test_a_wave_cap_cant_go_below_sales_or_above_the_series_and_only_the_artist_sets_it() public {
        _open();
        vm.prank(buyer);
        sale.buy{value: PRICE * 3}(3);
        vm.expectRevert(ArchiveSale.BadWaveCap.selector);
        sale.setWaveCap(2);
        vm.expectRevert(ArchiveSale.BadWaveCap.selector);
        sale.setWaveCap(SIZE + 1);
        sale.setWaveCap(3); // exactly what's sold: closes the wave
        vm.prank(other);
        vm.expectRevert(ArchiveSale.NotArtist.selector);
        sale.setWaveCap(10);
    }

    // ───────────── selling ─────────────

    function test_starts_closed_at_price_zero() public {
        assertEq(sale.price(), 0);
        assertFalse(sale.open());
        assertEq(sale.payout(), address(this));
        vm.prank(buyer);
        vm.expectRevert(ArchiveSale.SaleClosed.selector);
        sale.buy{value: 0}(1);
    }

    function test_only_the_artist_runs_the_sale() public {
        vm.startPrank(other);
        vm.expectRevert(ArchiveSale.NotArtist.selector);
        sale.setPrice(1);
        vm.expectRevert(ArchiveSale.NotArtist.selector);
        sale.setOpen(true);
        vm.expectRevert(ArchiveSale.NotArtist.selector);
        sale.setPayout(other);
        vm.stopPrank();
    }

    function test_exact_payment_only() public {
        _open();
        vm.startPrank(buyer);
        vm.expectRevert(ArchiveSale.WrongPayment.selector);
        sale.buy{value: PRICE - 1}(1);
        vm.expectRevert(ArchiveSale.WrongPayment.selector);
        sale.buy{value: PRICE * 3}(2);
        vm.expectRevert(ArchiveSale.WrongPayment.selector);
        sale.buy{value: 0}(0);
        sale.buy{value: PRICE * 2}(2);
        vm.stopPrank();
        assertEq(sale.ticketCount(), 2);
        assertEq(sale.owed(), PRICE * 2);
    }

    function test_the_artist_is_paid() public {
        _open();
        vm.prank(buyer);
        sale.buy{value: PRICE * 3}(3);
        address payable studio = payable(makeAddr("studio"));
        sale.setPayout(studio);
        sale.withdraw();
        assertEq(studio.balance, PRICE * 3);
        assertEq(sale.owed(), 0);
        assertEq(address(sale).balance, 0);
    }

    function test_sells_out_at_the_series_size() public {
        _open();
        vm.prank(buyer);
        sale.buy{value: PRICE * SIZE}(SIZE);
        assertEq(sale.remaining(), 0);
        vm.prank(other);
        vm.expectRevert(ArchiveSale.SoldOut.selector);
        sale.buy{value: PRICE}(1);
    }

    // ───────────── drawing ─────────────

    function test_the_draw_waits_for_the_next_block() public {
        _open();
        vm.prank(buyer);
        sale.buy{value: PRICE}(1);
        assertEq(sale.draw(10), 0, "the deciding block doesn't exist yet");
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(sale.draw(10), 0, "it is being built now");
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(sale.draw(10), 1);
        (address holder,, uint32 seed,) = sale.ticket(0);
        assertEq(holder, buyer);
        assertTrue(seed >= 1 && seed <= SIZE);
        assertEq(sale.ticketOfSeed(seed), 1);
    }

    function test_every_number_is_drawn_exactly_once() public {
        _open();
        for (uint256 i; i < SIZE; ++i) {
            vm.prank(i % 2 == 0 ? buyer : other);
            sale.buy{value: PRICE}(1);
            vm.roll(vm.getBlockNumber() + 1 + (i % 3));
        }
        vm.roll(vm.getBlockNumber() + 2);
        sale.draw(type(uint256).max);
        bool[] memory seen = new bool[](SIZE + 1);
        for (uint256 t; t < SIZE; ++t) {
            (,, uint32 seed,) = sale.ticket(t);
            assertTrue(seed >= 1 && seed <= SIZE, "in range");
            assertFalse(seen[seed], "no number twice");
            seen[seed] = true;
        }
        assertEq(sale.drawn(), SIZE);
    }

    function test_buying_draws_older_tickets() public {
        _open();
        vm.prank(buyer);
        sale.buy{value: PRICE}(1);
        vm.roll(vm.getBlockNumber() + 2);
        vm.prank(other);
        sale.buy{value: PRICE}(1);
        (,, uint32 first,) = sale.ticket(0);
        (,, uint32 second,) = sale.ticket(1);
        assertTrue(first != 0, "the earlier ticket was drawn by the later purchase");
        assertEq(second, 0, "the new one waits for its own next block");
    }

    /// A ticket nobody draws for 256+ blocks can't use a hash its holder can already see (they could pick the block that
    /// gives the number they want): it is re-anchored to the next block, then drawn from that block's hash.
    function test_a_late_draw_reanchors_to_a_fresh_block() public {
        _open();
        vm.prank(buyer);
        sale.buy{value: PRICE}(1);
        vm.roll(vm.getBlockNumber() + 400); // the deciding block's hash is out of reach
        uint256 now_ = vm.getBlockNumber();
        assertEq(sale.draw(1), 0, "nothing drawn from a hash the caller can see");
        (, uint64 boughtAt, uint32 seed,) = sale.ticket(0);
        assertEq(seed, 0);
        assertEq(boughtAt, now_, "re-anchored to this block");
        assertEq(sale.draw(1), 0, "and it waits for the next block, like a new purchase");
        vm.roll(now_ + 2);
        assertEq(sale.draw(1), 1);
        (,, seed,) = sale.ticket(0);
        assertTrue(seed >= 1 && seed <= SIZE);
        assertEq(sale.drawn(), 1);
    }

    // ───────────── minting ─────────────

    function test_the_holder_mints_their_drawn_piece() public {
        _open();
        uint32 seed = _buyAndDraw(buyer);
        ArchiveEdition piece = _piece(seed);
        _mintAs(piece, buyer, keccak256("pos"));
        assertEq(piece.totalMinted(), 1);
        assertEq(piece.files(), 1);
        (,,, bool minted) = sale.ticket(0);
        assertTrue(minted);
    }

    function test_nobody_else_can_mint_a_drawn_piece() public {
        _open();
        uint32 seed = _buyAndDraw(buyer);
        ArchiveEdition piece = _piece(seed);
        bytes32 root = _lpNote(keccak256("lp"));
        ConfidentialPool.PublicValues memory pv = _mintPv(piece, keccak256("pos"), root);
        vm.prank(other, other);
        vm.expectRevert(ArchiveEdition.NotYourPiece.selector);
        _settle(pv);
        vm.prank(address(this), address(this)); // not even the artist
        vm.expectRevert(ArchiveEdition.NotYourPiece.selector);
        _settle(pv);
    }

    function test_an_undrawn_piece_cannot_be_minted() public {
        _open();
        vm.prank(buyer);
        sale.buy{value: PRICE}(1); // not drawn yet: no piece is anyone's
        for (uint32 s = 1; s <= SIZE; ++s) {
            assertEq(sale.ticketOfSeed(s), 0);
        }
        ArchiveEdition piece = _piece(1);
        bytes32 root = _lpNote(keccak256("lp"));
        ConfidentialPool.PublicValues memory pv = _mintPv(piece, keccak256("pos"), root);
        vm.prank(buyer, buyer);
        vm.expectRevert(ArchiveEdition.NotYourPiece.selector);
        _settle(pv);
    }

    function test_a_ticket_can_be_handed_on() public {
        _open();
        uint32 seed = _buyAndDraw(buyer);
        vm.prank(other);
        vm.expectRevert(ArchiveSale.NotHolder.selector);
        sale.transferTicket(0, other);
        vm.prank(buyer);
        sale.transferTicket(0, other);
        ArchiveEdition piece = _piece(seed);
        bytes32 root = _lpNote(keccak256("lp"));
        ConfidentialPool.PublicValues memory pv = _mintPv(piece, keccak256("pos"), root);
        vm.prank(buyer, buyer);
        vm.expectRevert(ArchiveEdition.NotYourPiece.selector);
        _settle(pv);
        vm.prank(other, other);
        _settle(pv);
        assertEq(piece.totalMinted(), 1);
        vm.prank(other);
        vm.expectRevert(ArchiveSale.AlreadyMinted.selector);
        sale.transferTicket(0, buyer);
    }

    function test_a_lookalike_piece_cannot_use_a_ticket() public {
        _open();
        uint32 seed = _buyAndDraw(buyer);
        // Someone else deploys a piece with the same number pointing at this sale. The sale only honours the
        // series artist's own piece for that number.
        vm.prank(other);
        ArchiveEdition fake = factory.create(_config(1, poolId, seed, address(sale)), NAME, DESCRIPTION, "", "fake");
        bytes32 root = _lpNote(keccak256("lp"));
        ConfidentialPool.PublicValues memory pv = _mintPv(fake, keccak256("pos"), root);
        vm.prank(buyer, buyer);
        vm.expectRevert(ArchiveEdition.NotYourPiece.selector);
        _settle(pv);
    }

    function test_pieces_point_at_the_sale() public view {
        for (uint32 s = 1; s <= SIZE; ++s) {
            assertEq(_piece(s).SALE(), address(sale));
            assertEq(sale.pieceOf(s), address(_piece(s)));
        }
    }
}
