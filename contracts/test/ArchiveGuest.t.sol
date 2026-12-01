// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ConfidentialPool} from "tacit/ConfidentialPool.sol";
import {LiquidityHarness} from "./ArchiveLiquidity.t.sol";
import {ArchiveEdition} from "../src/ArchiveEdition.sol";

/// The liquidity-backed mint through Tacit's real settle program: fixtures/archive_lp_mint_pv.hex is the output of
/// executing the pinned mainnet guest ELF on an OP_CDP_MINT whose collateral is a 100,000-share LP note of this test's
/// TAC/cETH pool, built by Tacit's dapp code for this Archive's address. The pool below verifies no proof; everything
/// else, including the real public-AMM trades afterwards, is the real code.
contract ArchiveGuestTest is LiquidityHarness {
    function _guest() internal view returns (bytes memory) {
        return vm.parseBytes(vm.readFile("fixtures/archive_lp_mint_pv.hex"));
    }

    function test_guest_lp_backed_mint_then_fees_grow_it() public {
        ArchiveEdition a = _archive(1, poolId, "guest");
        string memory op = vm.readFile("fixtures/archive_lp_mint_op.json");
        // The minter's shielded LP note becomes the pool's first leaf, the one the guest proved membership of.
        bytes32 root = _lpNote(vm.parseJsonBytes32(op, ".collLeaf"));
        assertEq(root, vm.parseJsonBytes32(op, ".spendRoot"), "pool tree root == root the guest proved against");

        ConfidentialPool.PublicValues memory pv = abi.decode(_guest(), (ConfidentialPool.PublicValues));
        assertEq(pv.cdpMints[0].controller, address(a));
        assertEq(pv.cdpMints[0].debtAsset, a.assetId());
        assertEq(pv.cdpMints[0].legs[0].asset, a.lpShareId(poolId), "guest locked LP shares");
        assertEq(pv.cdpMints[0].legs[0].value, SHARES_PER_ARCHIVE);

        uint256 idx = a.feeIndex();
        pool.settle(_guest(), "", new bytes[](pv.leaves.length));
        bytes32 nu = a.positionNullifier(pv.cdpMints[0].positionLeaf);
        (uint256 mintIndex, uint256 shares,) = a.positions(nu);
        assertEq(mintIndex, idx);
        assertEq(shares, SHARES_PER_ARCHIVE);
        assertEq(a.filesEarned(nu), 1);

        _trade(40, 2_000_000);
        assertGt(a.filesEarned(nu), 1, "fees from real AMM trades filed new work");
    }
}
