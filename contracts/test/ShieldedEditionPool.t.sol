// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test, Vm} from "forge-std/Test.sol";
import {ConfidentialPool, CdpLeg} from "tacit/ConfidentialPool.sol";
import {CanonicalAssetFactory} from "tacit/CanonicalAssetFactory.sol";
import {PoolStateReader} from "tacit-test/PoolStateReader.sol";
import {ShieldedEdition} from "../src/ShieldedEdition.sol";
import {ShieldedEditionFactory} from "../src/ShieldedEditionFactory.sol";

/// Same stand-ins Tacit's own settle tests use (test/ConfidentialCdpCbtcSettle.t.sol): the SP1 verifier accepts any
/// proof, so we drive the REAL ConfidentialPool contract with hand-built public values. What this checks: the pool's
/// on-chain rules + our controller. What it can't check: the zero-knowledge program that produces those values.
contract MockSP1Verifier {
    function verifyProof(bytes32, bytes calldata, bytes calldata) external pure {}
}

contract MockRelay {
    bytes32 public tip;
    mapping(bytes32 => bytes32) public blockParent;

    constructor(bytes32 t) {
        tip = t;
    }
}

contract MockEngine {
    address public POOL;

    function escrowSufficient(bytes32, uint256) external pure returns (bool) {
        return true;
    }
}

/// Shared setup: Tacit's real ConfidentialPool, the factory, and a 1-of-1 priced at 0.01 ETH with a 1-day redeem window.
abstract contract PoolHarness is Test {
    ConfidentialPool pool;
    ShieldedEditionFactory factory;
    ShieldedEdition art; // the 1-of-1

    // Live mainnet cETH asset id (docs/BUILD-A-TACIT-DAPP.md §3).
    bytes32 constant CETH = 0x3cba71e1114af183cdeacc6b8457a474d17529fd28704480ca799d0d03126f34;
    uint256 constant PRICE = 1_000_000; // 0.01 ETH in the pool's 8-decimal units
    bytes32 constant ANCHOR = bytes32(uint256(0xB17C0));

    bytes32 constant POSITION = keccak256("position-leaf-1");
    bytes32 constant OWNER_KEY = keccak256("fresh-position-owner");

    string constant SVG =
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><rect width="10" height="10" fill="#111"/><circle cx="5" cy="5" r="3" fill="#E8E4D6"/></svg>';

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
            bytes32(0),
            address(new MockEngine()),
            address(0),
            address(0),
            address(0)
        );
        factory = new ShieldedEditionFactory(address(pool));
        art = factory.create(_params(1, CETH, PRICE, 1 days, address(0)), bytes32("piece-1"));
    }

    // ───────────── helpers ─────────────

    function _params(uint64 supply, bytes32 asset, uint256 price, uint64 window, address minter)
        internal
        pure
        returns (ShieldedEditionFactory.Params memory p)
    {
        p = ShieldedEditionFactory.Params({
            maxSupply: supply,
            collateralAsset: asset,
            collateralPerUnit: price,
            redeemWindow: window,
            minter: minter,
            name: "Untitled (shielded)",
            description: "A 1-of-1 whose owner is hidden.",
            svg: SVG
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

    /// Put a note in the tree (stands in for an earlier wrap), returning the root it is now provable against.
    function _seed(bytes32 noteLeaf) internal returns (bytes32) {
        ConfidentialPool.PublicValues memory pv = _pv();
        pv.leaves = _one(noteLeaf);
        _settle(pv);
        return pool.currentRoot();
    }

    /// The settle a mint produces: spend a 0.01 ETH note, lock it in a position, create the NFT note.
    function _mintPv(ShieldedEdition e, bytes32 position, uint256 units, bytes32 asset, uint256 collateral)
        internal
        returns (ConfidentialPool.PublicValues memory pv)
    {
        bytes32 ethNote = keccak256(abi.encode("eth-note", position));
        bytes32 root = _seed(ethNote);
        pv = _pv();
        pv.spendRoot = root;
        pv.nullifiers = _one(keccak256(abi.encode("eth-note-nullifier", position)));
        pv.leaves = _one(keccak256(abi.encode("nft-note", position))); // real leaf = keccak(asset‖C‖owner)
        pv.cdpMints = new ConfidentialPool.CdpMint[](1);
        pv.cdpMints[0] = ConfidentialPool.CdpMint({
            controller: address(e),
            debtAsset: e.assetId(),
            debtValue: units,
            positionLeaf: position,
            rateSnapshot: 0,
            legs: _legs(asset, collateral),
            owner: OWNER_KEY
        });
    }

    function _mint() internal returns (ConfidentialPool.PublicValues memory pv) {
        pv = _mintPv(art, POSITION, 1, CETH, PRICE);
        _settle(pv);
    }

    function _redeemPv() internal view returns (ConfidentialPool.PublicValues memory pv) {
        pv = _pv();
        pv.spendRoot = pool.currentRoot();
        pv.cdpPositionRoot = _cdpRoot();
        pv.nullifiers = _one(keccak256("nft-note-nullifier")); // the 1-of-1 note is burned
        pv.leaves = _one(keccak256("released-eth-note")); // the 0.01 ETH comes back as a fresh note
        pv.cdpCloses = new ConfidentialPool.CdpClose[](1);
        pv.cdpCloses[0] = ConfidentialPool.CdpClose({
            controller: address(art),
            debtValue: 1,
            repaid: 1,
            rateSnapshot: 0,
            positionNullifier: art.positionNullifier(POSITION),
            legs: _legs(CETH, PRICE)
        });
    }

    function _cdpRoot() internal view returns (bytes32) {
        // ConfidentialPool keeps cdpRoot internal; Tacit's own PoolStateReader reads its storage slot.
        return PoolStateReader.cdpRoot(pool);
    }

    /// Byte-scan for a 32-byte value anywhere in a blob (calldata or log data).
    function _has(bytes memory blob, bytes32 needle) internal pure returns (bool) {
        if (blob.length < 32) return false;
        for (uint256 i; i + 32 <= blob.length; ++i) {
            bytes32 w;
            assembly ("memory-safe") {
                w := mload(add(add(blob, 32), i))
            }
            if (w == needle) return true;
        }
        return false;
    }

    function _logsMention(Vm.Log[] memory logs, bytes32 needle) internal pure returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            for (uint256 j; j < logs[i].topics.length; ++j) {
                if (logs[i].topics[j] == needle) return true;
            }
            if (_has(logs[i].data, needle)) return true;
        }
        return false;
    }
}

contract ShieldedEditionPoolTest is PoolHarness {

    function test_assetId_is_the_one_the_pool_derives() public {
        // The pool reverts BadCdpController unless debtAsset == keccak("tacit-cdp-debt-v1" ‖ controller).
        ConfidentialPool.PublicValues memory pv = _mintPv(art, POSITION, 1, CETH, PRICE);
        pv.cdpMints[0].debtAsset = keccak256("some-other-id");
        vm.expectRevert(ConfidentialPool.BadCdpController.selector);
        _settle(pv);
        pv.cdpMints[0].debtAsset = art.assetId();
        _settle(pv);
        assertEq(art.totalMinted(), 1);
    }

    function test_mint_one_of_one() public {
        vm.recordLogs();
        ConfidentialPool.PublicValues memory pv = _mint();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(art.totalMinted(), 1);
        assertEq(art.outstanding(), 1);
        assertGt(art.mintedAt(art.positionNullifier(POSITION)), 0);
        // Minting is public: the edition's asset id and the collateral ride the settle calldata.
        assertTrue(_has(abi.encode(pv), art.assetId()), "mint calldata names the edition");
        assertTrue(_logsMention(logs, POSITION), "position leaf is emitted");
    }

    function test_supply_cap_one_of_one() public {
        _mint();
        ConfidentialPool.PublicValues memory pv = _mintPv(art, keccak256("position-2"), 1, CETH, PRICE);
        vm.expectRevert(ShieldedEdition.SoldOut.selector);
        _settle(pv);
    }

    function test_cannot_mint_two_units_at_once_on_a_one_of_one() public {
        ConfidentialPool.PublicValues memory pv = _mintPv(art, POSITION, 2, CETH, 2 * PRICE);
        vm.expectRevert(ShieldedEdition.SoldOut.selector);
        _settle(pv);
    }

    function test_edition_of_50() public {
        ShieldedEdition ed = factory.create(_params(50, CETH, PRICE, 0, address(0)), bytes32("ed-50"));
        for (uint256 i; i < 50; ++i) {
            _settle(_mintPv(ed, keccak256(abi.encode("ed-pos", i)), 1, CETH, PRICE));
        }
        assertEq(ed.totalMinted(), 50);
        ConfidentialPool.PublicValues memory pv = _mintPv(ed, keccak256("ed-pos-51"), 1, CETH, PRICE);
        vm.expectRevert(ShieldedEdition.SoldOut.selector);
        _settle(pv);
    }

    function test_underpaid_mint_reverts() public {
        ConfidentialPool.PublicValues memory pv = _mintPv(art, POSITION, 1, CETH, PRICE - 1);
        vm.expectRevert(ShieldedEdition.BadCollateral.selector);
        _settle(pv);
    }

    function test_wrong_collateral_asset_reverts() public {
        ConfidentialPool.PublicValues memory pv = _mintPv(art, POSITION, 1, keccak256("not-eth"), PRICE);
        vm.expectRevert(ShieldedEdition.BadCollateral.selector);
        _settle(pv);
    }

    function test_hooks_only_callable_by_pool() public {
        vm.expectRevert(ShieldedEdition.OnlyPool.selector);
        art.onCdpMint(_legs(CETH, PRICE), 1, POSITION, 0);
        vm.expectRevert(ShieldedEdition.OnlyPool.selector);
        art.onCdpClose(1, 1, 0, _legs(CETH, PRICE), bytes32(0));
    }

    /// A private send of the NFT note: the settle carries only a nullifier and a new leaf (both hashes).
    function test_private_transfer_does_not_name_the_asset() public {
        _mint();
        ConfidentialPool.PublicValues memory pv = _pv();
        pv.spendRoot = pool.currentRoot();
        pv.nullifiers = _one(keccak256("nft-note-nullifier"));
        pv.leaves = _one(keccak256("nft-note-for-new-owner"));
        vm.recordLogs();
        _settle(pv);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertFalse(_has(abi.encode(pv), art.assetId()), "transfer calldata does not name the edition");
        assertFalse(_logsMention(logs, art.assetId()), "transfer events do not name the edition");
        assertFalse(_logsMention(logs, bytes32(uint256(uint160(address(art))))), "or its contract");
    }

    /// Tacit's relay is paid out of the asset being moved. The pool can't pay out an edition unit, so a relayed
    /// send of the NFT can't settle: the holder has to submit it themselves (fee 0).
    function test_relay_fee_in_edition_asset_reverts() public {
        _mint();
        ConfidentialPool.PublicValues memory pv = _pv();
        pv.spendRoot = pool.currentRoot();
        pv.nullifiers = _one(keccak256("nft-note-nullifier"));
        pv.leaves = _one(keccak256("nft-note-for-new-owner"));
        pv.fees = new ConfidentialPool.FeePayment[](1);
        pv.fees[0] = ConfidentialPool.FeePayment({assetId: art.assetId(), value: 1});
        vm.expectRevert(ConfidentialPool.NotRegistered.selector);
        _settle(pv);
    }

    /// The edition can never leave the pool as a public token.
    function test_edition_cannot_be_withdrawn() public {
        _mint();
        ConfidentialPool.PublicValues memory pv = _pv();
        pv.spendRoot = pool.currentRoot();
        pv.nullifiers = _one(keccak256("nft-note-nullifier"));
        pv.withdrawals = new ConfidentialPool.Withdrawal[](1);
        pv.withdrawals[0] = ConfidentialPool.Withdrawal({assetId: art.assetId(), recipient: address(0xBEEF), value: 1});
        vm.expectRevert(ConfidentialPool.NotRegistered.selector);
        _settle(pv);
    }

    function test_redeem_within_window() public {
        _mint();
        vm.warp(block.timestamp + 12 hours);
        vm.recordLogs();
        ConfidentialPool.PublicValues memory pv = _redeemPv();
        _settle(pv);
        assertEq(art.totalRedeemed(), 1);
        assertEq(art.outstanding(), 0);
        // Redeeming is public: the collateral leg is in the calldata.
        assertTrue(_has(abi.encode(pv), CETH));
    }

    function test_redeem_after_window_reverts() public {
        _mint();
        vm.warp(block.timestamp + 1 days + 1);
        ConfidentialPool.PublicValues memory pv = _redeemPv();
        vm.expectRevert(ShieldedEdition.NotRedeemable.selector);
        _settle(pv);
    }

    function test_redeem_twice_reverts() public {
        _mint();
        _settle(_redeemPv());
        ConfidentialPool.PublicValues memory pv = _redeemPv();
        pv.nullifiers = _one(keccak256("another-nullifier"));
        vm.expectRevert(ConfidentialPool.CdpPositionAlreadySpent.selector);
        _settle(pv);
    }

    function test_redeemed_one_of_one_is_gone_for_good() public {
        _mint();
        _settle(_redeemPv());
        ConfidentialPool.PublicValues memory pv = _mintPv(art, keccak256("position-2"), 1, CETH, PRICE);
        vm.expectRevert(ShieldedEdition.SoldOut.selector);
        _settle(pv);
    }

    function test_never_liquidatable() public {
        _mint();
        ConfidentialPool.PublicValues memory pv = _pv();
        pv.cdpPositionRoot = _cdpRoot();
        pv.cdpLiquidations = new ConfidentialPool.CdpLiquidate[](1);
        pv.cdpLiquidations[0] = ConfidentialPool.CdpLiquidate({
            controller: address(art),
            debtValue: 1,
            repaid: 1,
            rateSnapshot: 0,
            positionNullifier: art.positionNullifier(POSITION),
            legs: _legs(CETH, PRICE)
        });
        vm.expectRevert(ShieldedEdition.NotLiquidatable.selector);
        _settle(pv);
    }

    function test_minter_gate() public {
        address artistEoa = makeAddr("artist");
        ShieldedEdition gated = factory.create(_params(1, CETH, PRICE, 0, artistEoa), bytes32("gated"));
        ConfidentialPool.PublicValues memory pv = _mintPv(gated, POSITION, 1, CETH, PRICE);
        vm.expectRevert(ShieldedEdition.MinterOnly.selector);
        _settle(pv); // submitted by someone else (e.g. a relay or a front-runner)
        vm.prank(artistEoa, artistEoa);
        bytes[] memory memos = new bytes[](1);
        pv.memoRoot = keccak256(abi.encodePacked(bytes32(0), keccak256(memos[0])));
        pool.settle(abi.encode(pv), "", memos);
        assertEq(gated.totalMinted(), 1);
    }

    function test_free_payout_edition() public {
        ShieldedEdition free = factory.create(_params(10, bytes32(0), 0, 0, address(0)), bytes32("free"));
        ConfidentialPool.PublicValues memory pv = _pv();
        pv.leaves = _one(keccak256("free-note"));
        pv.cdpMints = new ConfidentialPool.CdpMint[](1);
        pv.cdpMints[0] = ConfidentialPool.CdpMint({
            controller: address(free),
            debtAsset: free.assetId(),
            debtValue: 1,
            positionLeaf: bytes32(0), // payout shape: no collateral, no position
            rateSnapshot: 0,
            legs: new CdpLeg[](0),
            owner: bytes32(0)
        });
        _settle(pv);
        assertEq(free.totalMinted(), 1);
    }

    function test_tokenURI_is_onchain_json() public view {
        string memory uri = art.tokenURI();
        assertEq(_prefix(uri, 29), "data:application/json;base64,");
        assertEq(art.svg(), SVG);
    }

    function test_factory_registers_and_predicts_asset() public view {
        assertEq(factory.editionCount(), 1);
        assertEq(factory.editions(0), address(art));
        assertEq(art.ARTIST(), address(this));
        assertEq(art.POOL(), address(pool));
    }

    function _prefix(string memory s, uint256 n) internal pure returns (string memory) {
        bytes memory b = bytes(s);
        bytes memory o = new bytes(n);
        for (uint256 i; i < n; ++i) o[i] = b[i];
        return string(o);
    }
}
