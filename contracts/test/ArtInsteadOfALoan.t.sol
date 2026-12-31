// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test, console2} from "forge-std/Test.sol";
import {ConfidentialPool} from "tacit/ConfidentialPool.sol";
import {CanonicalAssetFactory} from "tacit/CanonicalAssetFactory.sol";
import {MockSP1Verifier, MockRelay, MockEngine} from "./ShieldedEditionPool.t.sol";
import {ShieldedEdition} from "../src/ShieldedEdition.sol";
import {DeployEdition} from "../script/DeployEdition.s.sol";

/// The worked example in CDP-TO-ART.md: deploy one artwork, open a "loan" against 0.01 ETH that pays out the artwork
/// instead of a stablecoin, then repay it with the artwork and get the ETH back.
///
/// Real here: Tacit's ConfidentialPool source, native ETH, and both settles' public values, which are the exact output of
/// Tacit's pinned mainnet proof program (built by tools/gen-art-fixtures.mjs, run by tools/guest-exec). The one stand-in is
/// the SP1 verifier, which accepts any proof: the program was executed, not proven.
contract ArtInsteadOfALoanTest is Test {
    bytes32 constant ETH = 0x3cba71e1114af183cdeacc6b8457a474d17529fd28704480ca799d0d03126f34; // native ETH's id in the pool
    bytes32 constant ANCHOR = bytes32(uint256(0xB17C0));
    uint256 constant BACKING = 1_000_000; // 0.01 ETH, in the pool's 8-decimal units

    ConfidentialPool pool;
    ShieldedEdition art;
    address artist = makeAddr("artist");
    address collector = makeAddr("collector");

    function setUp() public {
        vm.chainId(1);
        pool = new ConfidentialPool(
            address(new MockSP1Verifier()),
            bytes32(uint256(0xABCD)),
            bytes32(uint256(0xBEEF)),
            address(new CanonicalAssetFactory()),
            address(new MockRelay(ANCHOR)),
            ANCHOR,
            6,
            bytes32(0),
            ETH, // native ETH is registered under its mainnet id
            address(new MockEngine()),
            address(0),
            address(0),
            address(0)
        );
        vm.prank(artist);
        art = new ShieldedEdition(
            address(pool), artist, 1, ETH, BACKING, 0, address(0), "Untitled", "One artwork, held privately.", vm.readFile("art/example.svg")
        );
        vm.deal(collector, 1 ether);
    }

    /// The inputs tools/gen-art-fixtures.mjs needs.
    function test_fixture_inputs() public view {
        console2.log("CONTROLLER", address(art));
        console2.log("CHAIN_BINDING");
        console2.logBytes32(keccak256(abi.encodePacked(block.chainid, address(pool))));
    }

    function test_mint_the_art_then_redeem_the_eth() public {
        // 1. Deposit: the only step that moves ETH. The commit hides who the deposit is for.
        string memory op = vm.readFile("fixtures/art_1_mint_op.json");
        vm.prank(collector);
        pool.wrap{value: 0.01 ether}(ETH, 0.01 ether, vm.parseJsonBytes32(op, ".depositCommit"));

        // 2. Mint: one settle opens the position. The deposit is the collateral and the "debt" is one unit of the artwork.
        (bytes memory out, ConfidentialPool.PublicValues memory pv) = _pv("art_1_mint");
        assertEq(pv.cdpMints[0].controller, address(art), "the controller is the artwork's contract");
        assertEq(pv.cdpMints[0].debtAsset, art.assetId(), "the debt asset is the artwork");
        assertEq(pv.cdpMints[0].debtValue, 1, "and one unit of it is issued");
        assertEq(pv.cdpMints[0].legs[0].asset, ETH);
        assertEq(pv.cdpMints[0].legs[0].value, BACKING);
        vm.prank(collector);
        _settle(out, pv);
        assertEq(art.outstanding(), 1);
        assertEq(address(pool).balance, 0.01 ether, "the pool holds the ETH, the artwork's contract never does");
        assertEq(address(art).balance, 0);

        // The same proof can't mint again.
        vm.expectRevert();
        _settle(out, pv);

        // 3. Redeem: "repay" with the artwork. No interest, and nobody could have liquidated it. (Any wallet may send this.)
        (out, pv) = _pv("art_2_redeem");
        op = vm.readFile("fixtures/art_2_redeem_op.json");
        assertEq(pv.cdpCloses[0].controller, address(art));
        assertEq(pv.cdpCloses[0].repaid, 1, "the artwork is burned");
        assertEq(pv.cdpCloses[0].legs[0].value, BACKING, "all of the ETH is released");
        assertEq(pv.leaves, vm.parseJsonBytes32Array(op, ".expected.released"), "as a private note for the holder");
        _settle(out, pv);
        assertEq(art.outstanding(), 0);
        assertEq(art.totalRedeemed(), 1);
    }

    function test_the_deploy_script() public {
        // Settings are passed in, not set in the environment, which every test running at the same time shares.
        ShieldedEdition e = new DeployEdition().deploy(
            DeployEdition.Settings(address(pool), 1, ETH, BACKING, 0, address(0), "From the script", "", "art/example.svg")
        );
        assertEq(e.MAX_SUPPLY(), 1);
        assertEq(e.COLLATERAL_ASSET(), ETH);
        assertEq(e.COLLATERAL_PER_UNIT(), BACKING);
        assertEq(e.REDEEM_WINDOW(), 0);
        assertEq(e.MINTER(), address(0));
        assertEq(e.name(), "From the script");
        assertEq(e.svg(), vm.readFile("art/example.svg"));
    }

    function _pv(string memory step) internal view returns (bytes memory out, ConfidentialPool.PublicValues memory pv) {
        out = vm.parseBytes(vm.readFile(string.concat("fixtures/", step, "_pv.hex")));
        pv = abi.decode(out, (ConfidentialPool.PublicValues));
    }

    function _settle(bytes memory out, ConfidentialPool.PublicValues memory pv) internal {
        pool.settle(out, "", new bytes[](pv.leaves.length + pv.lockLeaves.length));
    }
}
