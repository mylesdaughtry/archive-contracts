// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ConfidentialPool} from "tacit/ConfidentialPool.sol";
import {LiquidityHarness} from "./ArchiveLiquidity.t.sol";
import {ArchiveEdition} from "../src/ArchiveEdition.sol";
import {ArchiveSale} from "../src/ArchiveSale.sol";

/// Stands in for EIP-2935's block-hash history contract (mainnet's lives at ArchiveSale.BLOCK_HISTORY): takes a 32-byte
/// block number and returns that block's hash, for the 8191 blocks before this one only, as the real one does.
/// Stateless: block n's hash is `hashOf(n)`, and the tests give the EVM the same hash for n.
contract BlockHistoryStub {
    function hashOf(uint256 n) public pure returns (bytes32) {
        return keccak256(abi.encode("block", n));
    }

    fallback(bytes calldata data) external returns (bytes memory) {
        uint256 n = abi.decode(data, (uint256));
        require(n < block.number && block.number - n <= 8191, "out of range");
        return abi.encode(hashOf(n));
    }
}

/// A contract (a smart wallet, say) trying to buy a ticket.
contract ContractBuyer {
    function buy(ArchiveSale sale, uint256 price) external {
        sale.buy{value: price}(1);
    }
}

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
        vm.prank(who, who);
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
        vm.prank(buyer, buyer);
        sale.buy{value: PRICE * 2}(2);
        assertEq(sale.waveRemaining(), 0);
        vm.prank(other, other);
        vm.expectRevert(ArchiveSale.WaveSoldOut.selector);
        sale.buy{value: PRICE}(1);
        sale.setWaveCap(4); // the next wave
        vm.prank(other, other);
        sale.buy{value: PRICE * 2}(2);
        vm.prank(other, other);
        vm.expectRevert(ArchiveSale.WaveSoldOut.selector);
        sale.buy{value: PRICE}(1);
        sale.setWaveCap(0); // no cap: up to the series' size
        assertEq(sale.waveRemaining(), SIZE - 4);
        vm.prank(other, other);
        sale.buy{value: PRICE}(1);
    }

    function test_a_wave_cap_cant_go_below_sales_or_above_the_series_and_only_the_artist_sets_it() public {
        _open();
        vm.prank(buyer, buyer);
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
        vm.prank(buyer, buyer);
        vm.expectRevert(ArchiveSale.SaleClosed.selector);
        sale.buy{value: 0}(1);
    }

    /// Internal review (1132df4), N2: the sale opens only with a price and every piece deployed, so no ticket can be sold
    /// for free or draw a number with no piece; and the price can't drop to 0 while it's open.
    function test_the_sale_opens_only_when_ready() public {
        address artist2 = makeAddr("second artist");
        ArchiveSale s2 = new ArchiveSale(address(factory), artist2, 3);
        uint32[] memory two = new uint32[](2);
        (two[0], two[1]) = (1, 2);
        vm.prank(artist2);
        factory.createSeries(_config(1, poolId, 0, address(s2)), two, NAME, DESCRIPTION); // N° 003 not deployed yet
        vm.startPrank(artist2);
        vm.expectRevert(ArchiveSale.NotReady.selector);
        s2.setOpen(true); // no price
        s2.setPrice(PRICE);
        vm.expectRevert(ArchiveSale.NotReady.selector);
        s2.setOpen(true); // N° 003 missing
        uint32[] memory three = new uint32[](1);
        three[0] = 3;
        factory.createSeries(_config(1, poolId, 0, address(s2)), three, NAME, DESCRIPTION);
        s2.setOpen(true);
        assertTrue(s2.open() && s2.complete());
        vm.expectRevert(ArchiveSale.NotReady.selector);
        s2.setPrice(0); // not while open
        s2.setOpen(false);
        s2.setPrice(0); // closed: fine
        vm.expectRevert(ArchiveSale.NotReady.selector);
        s2.setOpen(true);
        vm.stopPrank();
    }

    function test_only_the_artist_runs_the_sale() public {
        vm.startPrank(other, other);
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
        vm.startPrank(buyer, buyer);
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
        vm.prank(buyer, buyer);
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
        vm.prank(buyer, buyer);
        sale.buy{value: PRICE * SIZE}(SIZE);
        assertEq(sale.remaining(), 0);
        vm.prank(other, other);
        vm.expectRevert(ArchiveSale.SoldOut.selector);
        sale.buy{value: PRICE}(1);
    }

    // ───────────── drawing ─────────────

    function test_the_draw_waits_for_the_next_block() public {
        _open();
        vm.prank(buyer, buyer);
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
            vm.prank((i % 2 == 0 ? buyer : other), (i % 2 == 0 ? buyer : other));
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
        vm.prank(buyer, buyer);
        sale.buy{value: PRICE}(1);
        vm.roll(vm.getBlockNumber() + 2);
        vm.prank(other, other);
        sale.buy{value: PRICE}(1);
        (,, uint32 first,) = sale.ticket(0);
        (,, uint32 second,) = sale.ticket(1);
        assertTrue(first != 0, "the earlier ticket was drawn by the later purchase");
        assertEq(second, 0, "the new one waits for its own next block");
    }

    // ───────────── late draws (audit, December 1) ─────────────
    // Once a ticket's deciding block exists its number is public, so it must be final: a holder who dislikes it and
    // doesn't draw must not get a new number by waiting.

    /// Buys ticket 0 at block 1000 (decided by block 1001), and returns the number it gets if drawn right away, without
    /// drawing it. The EVM and the history contract know the same hash for block 1001, as on mainnet.
    function _buyDecided() internal returns (uint32 offered) {
        _open();
        vm.roll(1000);
        vm.prank(buyer, buyer);
        sale.buy{value: PRICE}(1);
        vm.roll(1002);
        vm.setBlockhash(1001, _history().hashOf(1001));
        uint256 snap = vm.snapshotState();
        sale.draw(1);
        (,, offered,) = sale.ticket(0);
        vm.revertToState(snap);
        assertTrue(offered != 0);
    }

    function _history() internal returns (BlockHistoryStub) {
        // Foundry's EVM already has the real EIP-2935 contract there, but nothing fills it in tests: swap in the stub.
        address at = sale.BLOCK_HISTORY();
        vm.etch(at, address(new BlockHistoryStub()).code);
        return BlockHistoryStub(payable(at));
    }

    /// The auditors' scenario: the holder takes the last ticket of a wave, so no other purchase draws it, sees its
    /// number, waits past the EVM's 256 blocks and draws. They get the same number: it comes from the history contract.
    function test_a_late_draw_keeps_the_number_its_block_decided() public {
        _open();
        sale.setWaveCap(1); // a one-ticket wave: once it's sold, buys revert before they could draw
        uint32 offered = _buyDecided();
        vm.prank(other, other);
        vm.expectRevert(ArchiveSale.WaveSoldOut.selector);
        sale.buy{value: PRICE}(1);

        vm.roll(1001 + 300);
        assertEq(blockhash(1001), bytes32(0), "the EVM no longer serves it");
        uint256 snap = vm.snapshotState();
        vm.prank(buyer, buyer);
        assertEq(sale.draw(1), 1);
        (,, uint32 got,) = sale.ticket(0);
        assertEq(got, offered, "300 blocks late: same number");

        vm.revertToState(snap);
        vm.roll(1001 + 8191); // the history contract's last block for it, ~27 hours later
        sale.draw(1);
        (,, got,) = sale.ticket(0);
        assertEq(got, offered, "8191 blocks late: same number");
    }

    /// Past 8191 blocks the hash is gone everywhere. The ticket then gets a fixed fallback number, the same whenever and
    /// by whomever it is drawn: waiting gives the holder one known alternative, never a fresh roll.
    function test_after_the_history_window_a_ticket_gets_a_fixed_fallback_not_a_new_roll() public {
        _buyDecided();
        uint32 fallbackSeed = uint32(uint256(keccak256(abi.encode(address(sale), uint256(0), "late"))) % SIZE) + 1;
        uint32[2] memory got;
        uint256[2] memory at = [uint256(1001 + 8192), 1001 + 50_000];
        for (uint256 k; k < 2; ++k) {
            uint256 snap = vm.snapshotState();
            vm.roll(at[k]);
            vm.setBlockhash(at[k] - 1, keccak256(abi.encode("whatever", k))); // recent hashes play no part
            vm.expectEmit(true, false, false, false, address(sale));
            emit ArchiveSale.DrawnLate(0);
            sale.draw(1);
            (,, got[k],) = sale.ticket(0);
            vm.revertToState(snap);
        }
        assertEq(got[0], fallbackSeed);
        assertEq(got[1], fallbackSeed, "the same number however late");
    }

    /// On a chain without the history contract, a ticket past 256 blocks waits (nothing drawn, nothing changed) until
    /// the fallback applies, rather than being drawn from any later hash.
    function test_without_the_history_contract_a_late_ticket_waits_for_the_fallback() public {
        _buyDecided();
        vm.etch(sale.BLOCK_HISTORY(), "");
        vm.roll(1001 + 300);
        assertEq(sale.draw(1), 0);
        (, uint64 boughtAt, uint32 seed,) = sale.ticket(0);
        assertEq(seed, 0);
        assertEq(boughtAt, 1000, "the ticket keeps its deciding block");
        vm.roll(1001 + 8192);
        assertEq(sale.draw(1), 1);
        (,, seed,) = sale.ticket(0);
        assertEq(seed, uint32(uint256(keccak256(abi.encode(address(sale), uint256(0), "late"))) % SIZE) + 1);
    }

    /// A history read that fails (e.g. starved of gas by the caller) reverts the draw: it never falls through to the
    /// fallback number.
    function test_a_failed_history_read_reverts_instead_of_falling_back() public {
        _buyDecided();
        vm.etch(sale.BLOCK_HISTORY(), hex"5f5ffd"); // PUSH0 PUSH0 REVERT
        vm.roll(1001 + 300);
        vm.expectRevert(ArchiveSale.HistoryUnavailable.selector);
        sale.draw(1);
    }

    /// The artist's next wave draws what the last one left pending.
    function test_a_new_wave_draws_pending_tickets() public {
        uint32 offered = _buyDecided();
        sale.setWaveCap(1);
        (,, uint32 seed,) = sale.ticket(0);
        assertEq(seed, offered, "drawn by the wave call itself");
        assertEq(sale.drawn(), 1);
    }

    // ───────────── wallets only (audit, December 1) ─────────────

    /// A piece is minted only from its ticket holder's own transaction (tx.origin), which a contract never is: so a
    /// contract can't buy, and a ticket can't be handed to one. An EIP-7702 account is a wallet and can.
    function test_tickets_belong_to_wallets_only() public {
        _open();
        ContractBuyer cb = new ContractBuyer();
        vm.deal(address(cb), 1 ether);
        vm.prank(buyer, buyer);
        vm.expectRevert(ArchiveSale.NotAWallet.selector);
        cb.buy(sale, PRICE);

        _buyAndDraw(buyer);
        vm.prank(buyer, buyer);
        vm.expectRevert(ArchiveSale.NotAWallet.selector);
        sale.transferTicket(0, address(cb));

        address delegated = makeAddr("7702 account");
        vm.etch(delegated, abi.encodePacked(hex"ef0100", address(0xC0DE)));
        vm.prank(buyer, buyer);
        sale.transferTicket(0, delegated);
        vm.prank(delegated, delegated);
        sale.acceptTicket(0);
        (address holder,,,) = sale.ticket(0);
        assertEq(holder, delegated);
    }

    /// Audit (third review): an address with no code yet (an undeployed smart account) passes the wallet check, so a
    /// ticket offered to it only moves when it accepts from its own transaction, which a contract never sends. Until
    /// then the ticket stays the holder's, who can withdraw the offer.
    function test_a_ticket_only_moves_when_its_receiver_accepts_from_its_own_wallet() public {
        _open();
        _buyAndDraw(buyer);
        address counterfactual = makeAddr("undeployed safe");
        vm.prank(buyer, buyer);
        sale.transferTicket(0, counterfactual); // no code yet: allowed as an offer
        (address holder,,,) = sale.ticket(0);
        assertEq(holder, buyer, "still the holder's");
        assertEq(sale.offeredTo(0), counterfactual);
        // The account gets deployed; as a contract it can only call from inside someone's transaction.
        vm.etch(counterfactual, hex"00");
        vm.prank(counterfactual, buyer);
        vm.expectRevert(ArchiveSale.NotAWallet.selector);
        sale.acceptTicket(0);
        vm.prank(other, other);
        vm.expectRevert(ArchiveSale.NotHolder.selector);
        sale.acceptTicket(0); // not offered to them
        vm.prank(buyer, buyer);
        sale.transferTicket(0, address(0)); // the holder withdraws the offer
        assertEq(sale.offeredTo(0), address(0));
        (holder,,,) = sale.ticket(0);
        assertEq(holder, buyer);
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
        vm.prank(buyer, buyer);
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
        vm.prank(other, other);
        vm.expectRevert(ArchiveSale.NotHolder.selector);
        sale.transferTicket(0, other);
        vm.prank(buyer, buyer);
        sale.transferTicket(0, other);
        vm.prank(other, other);
        sale.acceptTicket(0);
        ArchiveEdition piece = _piece(seed);
        bytes32 root = _lpNote(keccak256("lp"));
        ConfidentialPool.PublicValues memory pv = _mintPv(piece, keccak256("pos"), root);
        vm.prank(buyer, buyer);
        vm.expectRevert(ArchiveEdition.NotYourPiece.selector);
        _settle(pv);
        vm.prank(other, other);
        _settle(pv);
        assertEq(piece.totalMinted(), 1);
        vm.prank(other, other);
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
