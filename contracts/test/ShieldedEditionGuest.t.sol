// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Vm} from "forge-std/Test.sol";
import {ConfidentialPool, CdpLeg} from "tacit/ConfidentialPool.sol";
import {PoolHarness} from "./ShieldedEditionPool.t.sol";

/// End-to-end with Tacit's real settle program: fixtures/edition_mint_pv.hex is the public output of executing the
/// pinned mainnet guest ELF (elf/cxfer-guest, sha256 f7bc327d…, vkey 0x006cd47f…) on an OP_CDP_MINT witness built by
/// Tacit's own dapp code (confidential-cdp.js) for THIS edition's address: 1 unit, 0.01 ETH collateral, fee 0.
/// The pool below verifies no proof (mock verifier); every other on-chain rule runs on the guest's exact output.
contract ShieldedEditionGuestTest is PoolHarness {
    function _guestPv() internal view returns (bytes memory) {
        return vm.parseBytes(vm.readFile("fixtures/edition_mint_pv.hex"));
    }

    function _seedGuestCollateral() internal {
        string memory op = vm.readFile("fixtures/edition_mint_op.json");
        bytes32 collLeaf = vm.parseJsonBytes32(op, ".collLeaf");
        bytes32 spendRoot = vm.parseJsonBytes32(op, ".spendRoot");
        // The 0.01 ETH note the mint spends, placed as the pool's first leaf (stands in for the wrap).
        assertEq(_seed(collLeaf), spendRoot, "pool tree root == the root the guest proved membership against");
    }

    function test_guest_built_for_this_edition() public view {
        // The fixture was generated for the deterministic addresses of this test setup.
        ConfidentialPool.PublicValues memory pv = abi.decode(_guestPv(), (ConfidentialPool.PublicValues));
        assertEq(pv.chainBinding, keccak256(abi.encodePacked(block.chainid, address(pool))));
        assertEq(pv.cdpMints.length, 1);
        assertEq(pv.cdpMints[0].controller, address(art));
        assertEq(pv.cdpMints[0].debtAsset, art.assetId(), "guest derives the same asset id");
        assertEq(pv.cdpMints[0].debtValue, 1, "one unit");
        assertEq(pv.cdpMints[0].legs.length, 1);
        assertEq(pv.cdpMints[0].legs[0].asset, CETH);
        assertEq(pv.cdpMints[0].legs[0].value, PRICE);
        assertEq(pv.fees.length, 0, "no relay fee: self-settled");
        assertEq(pv.withdrawals.length, 0);
        assertEq(pv.nullifiers.length, 1, "the ETH note is spent");
        assertEq(pv.leaves.length, 1, "one new note: the NFT");
        assertTrue(pv.cdpMints[0].positionLeaf != bytes32(0), "a real, redeemable position");
    }

    function test_guest_output_settles_and_mints_the_one_of_one() public {
        _seedGuestCollateral();
        ConfidentialPool.PublicValues memory pv = abi.decode(_guestPv(), (ConfidentialPool.PublicValues));
        bytes[] memory memos = new bytes[](pv.leaves.length + pv.lockLeaves.length);
        pool.settle(_guestPv(), "", memos);

        assertEq(art.totalMinted(), 1);
        assertGt(art.mintedAt(art.positionNullifier(pv.cdpMints[0].positionLeaf)), 0);
        // What the NFT note looks like on-chain: an opaque hash. The guest built it as keccak(asset‖Cx‖Cy‖owner).
        assertTrue(pv.leaves[0] != art.assetId());
    }

    function test_guest_output_cannot_mint_twice() public {
        _seedGuestCollateral();
        ConfidentialPool.PublicValues memory pv = abi.decode(_guestPv(), (ConfidentialPool.PublicValues));
        bytes[] memory memos = new bytes[](pv.leaves.length);
        pool.settle(_guestPv(), "", memos);
        // Replaying the same proof output is stopped by the pool: its ETH note is already spent.
        vm.expectRevert(ConfidentialPool.NullifierAlreadySpent.selector);
        pool.settle(_guestPv(), "", memos);
    }
}
