// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ConfidentialPool} from "tacit/ConfidentialPool.sol";
import {LiquidityHarness} from "./ArchiveLiquidity.t.sol";
import {ArchiveEdition} from "../src/ArchiveEdition.sol";
import {ArchiveSale} from "../src/ArchiveSale.sol";
import {ArchiveToken} from "../src/ArchiveToken.sol";

/// The series token's minting: every backed piece mints its collector ARCHV in the same settle, scaled by the backing up
/// to a cap, plus a liquidity reserve for the artist. Real ConfidentialPool, as in ArchiveSale.t.sol. (No router here,
/// so no pool and no tax: the trading tax is tested in ArchiveTokenTax.t.sol and on a mainnet fork.)
contract ArchiveTokenTest is LiquidityHarness {
    uint32 constant SIZE = 8;
    uint256 constant PER_MIN = 10_000 ether; // tokens for a piece at its minimum backing
    uint256 constant CAP = SHARES_PER_ARCHIVE * 26; // backing counted up to 26× the minimum
    uint256 constant RESERVE_BPS = 2_500;

    ArchiveSale sale;
    ArchiveToken token;
    address buyer = makeAddr("buyer");
    address whale = makeAddr("whale");

    function setUp() public override {
        super.setUp();
        sale = new ArchiveSale(address(factory), address(this), SIZE);
        uint32[] memory seeds = new uint32[](SIZE);
        for (uint32 i; i < SIZE; ++i) seeds[i] = i + 1;
        factory.createSeries(_config(1, poolId, 0, address(sale)), seeds, NAME, DESCRIPTION);
        token = new ArchiveToken("Archive", "ARCHV", address(sale), address(this), address(this), address(0), PER_MIN, CAP, RESERVE_BPS);
        sale.setToken(address(token));
        sale.setPrice(0.01 ether);
        sale.setOpen(true);
        vm.deal(buyer, 10 ether);
        vm.deal(whale, 10 ether);
    }

    function _buyAndDraw(address who) internal returns (ArchiveEdition piece) {
        vm.prank(who, who);
        uint256 t = sale.buy{value: 0.01 ether}(1);
        vm.roll(vm.getBlockNumber() + 2);
        sale.draw(type(uint256).max);
        (,, uint32 seed,) = sale.ticket(t);
        piece = ArchiveEdition(factory.archiveOf(address(this), seed));
    }

    /// Mint `piece` with `shares` of backing, submitted by `who`.
    function _mintAs(ArchiveEdition piece, address who, uint256 shares) internal {
        bytes32 position = keccak256(abi.encode("position", address(piece)));
        bytes32 root = _lpNote(keccak256(abi.encode("lp", position)));
        ConfidentialPool.PublicValues memory pv = _mintPv(piece, position, root);
        pv.nullifiers = _one(keccak256(abi.encode("lp-null", position)));
        pv.leaves = _one(keccak256(abi.encode("note", position)));
        pv.cdpMints[0].legs = _legs(piece.lpShareId(poolId), shares);
        vm.prank(who, who);
        _settle(pv);
    }

    function test_a_minimum_mint_pays_the_base_amount_and_the_reserve() public {
        ArchiveEdition piece = _buyAndDraw(buyer);
        _mintAs(piece, buyer, SHARES_PER_ARCHIVE);
        assertEq(token.balanceOf(buyer), PER_MIN, "the collector's tokens");
        assertEq(token.balanceOf(address(this)), PER_MIN / 4, "25% more to the artist's reserve");
        assertEq(token.totalSupply(), PER_MIN * 5 / 4);
        assertEq(sale.mintedCount(), 1);
        assertTrue(sale.mintedSeed(piece.SEED()));
    }

    function test_more_backing_earns_more_tokens_up_to_the_cap() public {
        ArchiveEdition a = _buyAndDraw(buyer);
        _mintAs(a, buyer, SHARES_PER_ARCHIVE * 10);
        assertEq(token.balanceOf(buyer), PER_MIN * 10, "10x the backing, 10x the tokens");

        ArchiveEdition b = _buyAndDraw(whale);
        _mintAs(b, whale, SHARES_PER_ARCHIVE * 1000); // a 1,000x backing...
        assertEq(token.balanceOf(whale), PER_MIN * 26, "...counts only up to the cap");
        (uint256 q,) = token.quote(SHARES_PER_ARCHIVE * 1000, SHARES_PER_ARCHIVE);
        assertEq(q, PER_MIN * 26);
    }

    function test_redeeming_doesnt_mint_again_and_a_piece_rewards_once() public {
        ArchiveEdition piece = _buyAndDraw(buyer);
        _mintAs(piece, buyer, SHARES_PER_ARCHIVE);
        uint256 supply = token.totalSupply();
        // Nobody but a genuine piece can report a mint, and a piece reports once.
        vm.expectRevert(ArchiveSale.NotPiece.selector);
        sale.onPieceMinted(buyer, SHARES_PER_ARCHIVE);
        vm.prank(address(piece));
        vm.expectRevert(ArchiveSale.AlreadyMinted.selector);
        sale.onPieceMinted(buyer, SHARES_PER_ARCHIVE);
        assertEq(token.totalSupply(), supply);
    }

    function test_only_the_sale_mints_tokens() public {
        vm.expectRevert(ArchiveToken.OnlySale.selector);
        token.reward(buyer, SHARES_PER_ARCHIVE, SHARES_PER_ARCHIVE);
        vm.prank(buyer);
        vm.expectRevert(ArchiveToken.OnlySale.selector);
        token.reward(buyer, SHARES_PER_ARCHIVE, SHARES_PER_ARCHIVE);
    }

    function test_the_token_is_linked_once_by_the_artist_before_any_mint() public {
        ArchiveSale fresh = new ArchiveSale(address(factory), address(this), SIZE);
        ArchiveToken own = new ArchiveToken("Archive", "ARCHV", address(fresh), address(this), address(this), address(0), PER_MIN, CAP, RESERVE_BPS);
        vm.prank(buyer);
        vm.expectRevert(ArchiveSale.NotArtist.selector);
        fresh.setToken(address(own));
        fresh.setToken(address(own));
        vm.expectRevert(ArchiveSale.TokenLocked.selector);
        fresh.setToken(address(0xBEEF)); // never swapped

        // And never after the first mint: on the series sale, mint once, then a second link is refused anyway.
        ArchiveEdition piece = _buyAndDraw(buyer);
        _mintAs(piece, buyer, SHARES_PER_ARCHIVE);
        vm.expectRevert(ArchiveSale.TokenLocked.selector);
        sale.setToken(address(0xBEEF));
    }

    /// A wrong link could never be undone and every mint would revert, so only a token built for this sale is accepted.
    function test_only_a_token_built_for_this_sale_can_be_linked() public {
        ArchiveSale fresh = new ArchiveSale(address(factory), address(this), SIZE);
        vm.expectRevert(ArchiveSale.BadToken.selector);
        fresh.setToken(address(0xBEEF)); // a typo: no code there
        vm.expectRevert(ArchiveSale.BadToken.selector);
        fresh.setToken(address(token)); // a real ArchiveToken, but built for the other sale
        vm.expectRevert(ArchiveSale.BadToken.selector);
        fresh.setToken(address(factory)); // a contract with no SALE()
        assertEq(fresh.token(), address(0), "still unlinked, so the right token can still be linked");
        ArchiveToken own = new ArchiveToken("Archive", "ARCHV", address(fresh), address(this), address(this), address(0), PER_MIN, CAP, RESERVE_BPS);
        fresh.setToken(address(own));
        assertEq(fresh.token(), address(own));
    }

    function test_a_series_without_a_token_mints_as_before() public {
        ArchiveSale plain = new ArchiveSale(address(factory), address(this), SIZE);
        uint32[] memory seeds = new uint32[](1);
        seeds[0] = 1;
        vm.prank(whale);
        factory.createSeries(_config(1, poolId, 0, address(plain)), seeds, NAME, DESCRIPTION); // whale's own series
        assertEq(plain.token(), address(0));
    }

    function test_its_a_standard_erc20_and_wallet_transfers_are_untaxed() public {
        ArchiveEdition piece = _buyAndDraw(buyer);
        _mintAs(piece, buyer, SHARES_PER_ARCHIVE);
        assertEq(token.name(), "Archive");
        assertEq(token.symbol(), "ARCHV");
        assertEq(token.decimals(), 18);
        vm.prank(buyer);
        token.transfer(whale, 1 ether);
        assertEq(token.balanceOf(whale), 1 ether);
        assertEq(token.balanceOf(buyer), PER_MIN - 1 ether);
    }

    function test_bad_configs_are_refused() public {
        vm.expectRevert(ArchiveToken.BadConfig.selector);
        new ArchiveToken("A", "A", address(0), address(this), address(this), address(0), PER_MIN, CAP, RESERVE_BPS);
        vm.expectRevert(ArchiveToken.BadConfig.selector);
        new ArchiveToken("A", "A", address(sale), address(this), address(this), address(0), PER_MIN, CAP, 10_001);
        vm.expectRevert(ArchiveToken.BadConfig.selector);
        new ArchiveToken("A", "A", address(sale), address(this), address(this), address(0), 0, CAP, RESERVE_BPS);
        vm.expectRevert(ArchiveToken.BadConfig.selector);
        new ArchiveToken("A", "A", address(sale), address(this), address(0), address(0), PER_MIN, CAP, RESERVE_BPS); // no team
    }
}
