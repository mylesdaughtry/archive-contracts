// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

// The fifth review (IMD, December 3, of b270a1f), medium: releaseWithProof paid a seller who held the ticket again (the
// buyer had handed it back). As submitted, with the new signatures (deals and calls keyed by ticket and seller).

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {ArchiveSale} from "src/ArchiveSale.sol";
import {ArchiveTicketMarket} from "src/ArchiveTicketMarket.sol";

/// A stand-in piece: just the views ArchiveSale reads (same settings for every seed, never minted).
contract PieceStub {
    address public immutable SALE;
    uint256 public constant COLLATERAL_PER_UNIT = 1;
    bytes32 public constant LP_POOL_ID = bytes32(uint256(1));
    uint64 public constant MIN_HOLD = 1;
    uint64 public constant REDEEM_WINDOW = 1;
    address public constant MINTER = address(0);
    uint64 public constant MAX_SUPPLY = 1;
    uint32 public constant SEED = 1;
    uint256 public constant totalMinted = 0;

    constructor(address sale) {
        SALE = sale;
    }
}

contract FactoryStub {
    address public piece;

    function set(address p) external {
        piece = p;
    }

    function archiveOf(address, uint32) external view returns (address) {
        return piece;
    }
}

/// Minimal RLP and a one-receipt block, shared by the fifth review's tests.
abstract contract OneReceiptBlock is Test {
    function _prefix(uint256 n, uint8 base) internal pure returns (bytes memory) {
        if (n < 56) return abi.encodePacked(uint8(base + n));
        if (n < 256) return abi.encodePacked(uint8(base + 56), uint8(n));
        return abi.encodePacked(uint8(base + 57), uint16(n));
    }

    function _s(bytes memory b) internal pure returns (bytes memory) {
        if (b.length == 1 && uint8(b[0]) < 0x80) return b;
        return bytes.concat(_prefix(b.length, 0x80), b);
    }

    function _l(bytes memory payload) internal pure returns (bytes memory) {
        return bytes.concat(_prefix(payload.length, 0xc0), payload);
    }

    /// A type-2 receipt holding the recorded logs, as the receipts trie stores it.
    function _receipt(Vm.Log[] memory logs) internal pure returns (bytes memory) {
        bytes memory ls;
        for (uint256 i; i < logs.length; ++i) {
            bytes memory tp;
            for (uint256 k; k < logs[i].topics.length; ++k) tp = bytes.concat(tp, _s(abi.encodePacked(logs[i].topics[k])));
            ls = bytes.concat(ls, _l(bytes.concat(_s(abi.encodePacked(logs[i].emitter)), _l(tp), _s(logs[i].data))));
        }
        return bytes.concat(hex"02", _l(bytes.concat(hex"01", _s(hex"5208"), _s(new bytes(256)), _l(ls))));
    }

    /// Block `n` as a one-receipt block holding `logs`: its header, and the proof (one leaf, key rlp(0)).
    function _block(uint256 n, Vm.Log[] memory logs) internal returns (bytes memory header, bytes[] memory nodes) {
        bytes memory leaf = _l(bytes.concat(_s(hex"2080"), _s(_receipt(logs))));
        bytes memory h32 = _s(abi.encodePacked(bytes32(uint256(7))));
        header = _l(
            bytes.concat(
                h32, h32, _s(abi.encodePacked(address(0xC0FFEE))), h32, h32,
                _s(abi.encodePacked(keccak256(leaf))), _s(new bytes(256)), hex"80", _s(hex"03f2")
            )
        );
        vm.setBlockhash(n, keccak256(header));
        nodes = new bytes[](1);
        nodes[0] = leaf;
    }
}

/// The seller is paid by `releaseWithProof` while holding the ticket again: the buyer handed it back, and the proof of
/// the earlier delivery still paid out. Now refused (WithSeller): with the ticket back, the refund paths decide.
contract SellerPaidHoldingTicketTest is OneReceiptBlock {
    uint256 constant PRICE = 0.1 ether;
    uint256 constant ASK = 1 ether;

    ArchiveSale sale;
    ArchiveTicketMarket market;
    address seller = makeAddr("seller");
    address buyer = makeAddr("buyer");

    function setUp() public {
        vm.roll(1000);
        FactoryStub factory = new FactoryStub();
        sale = new ArchiveSale(address(factory), address(this), 4);
        factory.set(address(new PieceStub(address(sale))));
        sale.setPrice(PRICE);
        sale.setOpen(true);
        market = new ArchiveTicketMarket(address(sale));
        vm.deal(seller, 10 ether);
        vm.deal(buyer, 10 ether);
    }

    function test_seller_is_not_paid_by_proof_while_holding_the_ticket() public {
        vm.prank(seller, seller);
        uint256 t = sale.buy{value: PRICE}(1);
        vm.prank(seller);
        market.list(t, ASK, block.timestamp + 1 days);
        vm.prank(buyer, buyer);
        market.buy{value: ASK}(t);

        vm.roll(1010);
        vm.prank(seller, seller);
        sale.transferTicket(t, buyer);
        vm.recordLogs();
        vm.prank(buyer, buyer);
        sale.acceptTicket(t);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        vm.roll(1015);
        vm.prank(buyer, buyer);
        sale.transferTicket(t, seller);
        vm.prank(seller, seller);
        sale.acceptTicket(t);
        (address holder,,,) = sale.ticket(t);
        assertEq(holder, seller, "the seller holds the ticket again");

        (bytes memory header, bytes[] memory nodes) = _block(1010, logs);
        uint256 before = seller.balance;
        try market.releaseWithProof(t, seller, 1010, header, hex"80", nodes) {} catch {}
        (holder,,,) = sale.ticket(t);
        assertFalse(
            holder == seller && seller.balance == before + ASK, "the seller was paid the buyer's ETH while holding the ticket"
        );
    }
}
