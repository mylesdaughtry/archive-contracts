// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test, console2} from "forge-std/Test.sol";
import {ConfidentialPool, CdpLeg, ISP1Verifier} from "tacit/ConfidentialPool.sol";
import {TacitPublicAmm} from "tacit/TacitPublicAmm.sol";
import {PoolStateReader} from "tacit-test/PoolStateReader.sol";
import {ArchiveEdition} from "../../src/ArchiveEdition.sol";
import {ArchiveFactory} from "../../src/ArchiveFactory.sol";
import {ArchiveRenderer} from "../../src/ArchiveRenderer.sol";
import {ArchiveSale} from "../../src/ArchiveSale.sol";
import {ArchiveToken} from "../../src/ArchiveToken.sol";

interface IUniswapV2Router02Fork {
    function WETH() external view returns (address);
    function getAmountsOut(uint256 amountIn, address[] calldata path) external view returns (uint256[] memory);
    function addLiquidityETH(
        address token,
        uint256 amountTokenDesired,
        uint256 amountTokenMin,
        uint256 amountETHMin,
        address to,
        uint256 deadline
    ) external payable returns (uint256, uint256, uint256);
    function swapExactETHForTokensSupportingFeeOnTransferTokens(
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external payable;
    function swapExactTokensForETHSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external;
}
interface IUniswapV2FactoryFork {
    function getPair(address, address) external view returns (address);
    function createPair(address, address) external returns (address);
}

interface IUniswapV2PairFork {
    function sync() external;
    function balanceOf(address) external view returns (uint256);
    function getReserves() external view returns (uint112, uint112, uint32);
}

interface IWETHFork {
    function deposit() external payable;
    function transfer(address, uint256) external returns (bool);
}

import {ShieldedEdition} from "../../src/ShieldedEdition.sol";
import {Base64} from "solady/utils/Base64.sol";
import {LibString} from "solady/utils/LibString.sol";

interface IERC20 {
    function approve(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

/// Archive on a fork of Ethereum mainnet: Tacit's DEPLOYED ConfidentialPool and TacitPublicAmm (their live
/// bytecode and live state), the live TAC/cETH 0.30% pool, real TAC. The only stand-in is the SP1 proof check: the
/// mainnet verifier is mocked to accept, so settles carry hand-built public values (what a real proof would commit).
///
///   MAINNET_RPC_URL=<archive RPC> forge test --match-path 'test/fork/*' -vv      [FORK_BLOCK=<n>]
///
/// Without MAINNET_RPC_URL every test here is skipped.
contract ArchiveMainnetForkTest is Test {
    // Live mainnet (contracts/lib/tacit/deployments/1.json at 71237ff).
    ConfidentialPool constant POOL = ConfidentialPool(payable(0x000000000Ed1eabD231Be41d93b719056F7febFC));
    TacitPublicAmm constant AMM = TacitPublicAmm(payable(0x00000000E36C7EC997CC59DCda9E03673B448119));
    address constant SP1_VERIFIER = 0xb69f2584CBcFf99a58C4e7002E8b89Af54a6f4e2;
    IERC20 constant TAC_TOKEN = IERC20(0xA1313eb9f3A445606D9583bcAc3ebeB56a858279);
    bytes32 constant TAC = 0xf0bbe868af10c6c67652a99709bf32048d1aa7194efe3e9a1ef1bde43f94762b;
    bytes32 constant CETH = 0x3cba71e1114af183cdeacc6b8457a474d17529fd28704480ca799d0d03126f34;
    uint32 constant FEE = 30;
    /// keccak(abi.encode(CETH, TAC, 30)): the live TAC/cETH 0.30% pool.
    bytes32 constant TAC_CETH = 0x248497bf6f943cd2b39a04bf5841056c58dfd7ef196188cb4f0ac1fd11dc7c00;
    uint256 constant DEFAULT_FORK_BLOCK = 26_529_800;
    uint256 constant UNIT = 1e10; // both assets are 8-decimal in-system; 18-decimal underlying

    /// LP shares behind one Archive: ~0.05 ETH + its TAC at the fork block's price (logged in setUp).
    uint256 constant SHARES = 200_000_000;
    bytes32 constant POSITION = keccak256("fork-archive-position");

    bool forked;
    ArchiveRenderer renderer;
    ArchiveFactory factory;
    ArchiveEdition art;
    address minter = makeAddr("minter");
    address trader = makeAddr("trader");

    modifier onlyFork() {
        if (!forked) vm.skip(true);
        _;
    }

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc, vm.envOr("FORK_BLOCK", DEFAULT_FORK_BLOCK));
        forked = true;
        vm.mockCall(SP1_VERIFIER, abi.encodeWithSelector(ISP1Verifier.verifyProof.selector), "");

        renderer = new ArchiveRenderer();
        factory = new ArchiveFactory(address(POOL), address(renderer));
        art = factory.create(_config(58), "Archive", "Files, then volumes, then a collection.", "", "n058");
    }

    // ───────────── helpers ─────────────

    function _config(uint32 seed) internal pure returns (ArchiveEdition.Config memory) {
        return ArchiveEdition.Config({
            maxSupply: 1,
            sharesPerUnit: SHARES,
            redeemWindow: 0,
            minter: address(0),
            lpPoolId: TAC_CETH,
            bpsPerFile: 25,
            maxFiles: 100,
            seed: seed,
            sale: address(0),
            minHold: 0
        });
    }

    function _reserves() internal view returns (uint256 rEth, uint256 rTac, uint256 shares) {
        (,,, rEth, rTac,, shares) = POOL.pools(TAC_CETH); // CETH < TAC, so reserveA is cETH
    }

    /// ETH that buys at least SHARES of TAC/tETH LP at the pool's CURRENT share price, with 10% headroom, aligned
    /// to the pool's 1e10 unit. This used to be a fixed 0.06 ETH, which bought 200M shares when it was written;
    /// fees have raised the share price since, and at block 26,615,216 it bought 189M, failing every test that
    /// mints. A fork test has to size its inputs from the state it forks, not from the day it was written.
    function _ethForShares() internal view returns (uint256) {
        (uint256 rEth,, uint256 shares) = _reserves();
        return ((SHARES * rEth * 11) / (shares * 10) + 1) * UNIT;
    }

    function _pv() internal view returns (ConfidentialPool.PublicValues memory pv) {
        pv.version = 1;
        pv.chainBinding = keccak256(abi.encodePacked(block.chainid, address(POOL)));
    }

    function _settle(ConfidentialPool.PublicValues memory pv) internal {
        bytes[] memory memos = new bytes[](pv.leaves.length + pv.lockLeaves.length);
        bytes32 mr;
        for (uint256 i; i < memos.length; ++i) mr = keccak256(abi.encodePacked(mr, keccak256(memos[i])));
        pv.memoRoot = mr;
        POOL.settle(abi.encode(pv), "", memos);
    }

    function _one(bytes32 x) internal pure returns (bytes32[] memory a) {
        a = new bytes32[](1);
        a[0] = x;
    }

    function _legs(bytes32 asset, uint256 v) internal pure returns (CdpLeg[] memory l) {
        l = new CdpLeg[](1);
        l[0] = CdpLeg({asset: asset, value: v});
    }

    /// The minter adds TAC + ETH to the live pool through the live AMM, then shields SHARES into a private LP note.
    function _lpNote(bytes32 noteLeaf) internal returns (bytes32 depositId) {
        (uint256 rEth, uint256 rTac,) = _reserves();
        uint256 ethAmt = _ethForShares();
        uint256 tacAmt = (ethAmt / UNIT * rTac / rEth + 1_000_000) * UNIT; // a little extra TAC; the excess is refunded
        vm.deal(minter, 1 ether);
        deal(address(TAC_TOKEN), minter, tacAmt);
        vm.startPrank(minter, minter);
        TAC_TOKEN.approve(address(AMM), tacAmt);
        uint256 got = AMM.createPairAndAddLiquidityPublic{value: ethAmt}(CETH, TAC, FEE, ethAmt, tacAmt, 0, 0, minter);
        assertGe(got, SHARES, "enough shares for one Archive");
        bytes32 commit = keccak256(abi.encode("lp-note-commit", noteLeaf));
        depositId = POOL.shieldShares(TAC_CETH, SHARES, commit);
        vm.stopPrank();
        // The live pool keys the pending deposit by ITS OWN lp-share id; ours must be the same id.
        assertEq(depositId, keccak256(abi.encode(art.lpShareId(TAC_CETH), SHARES, commit)), "lp-share id matches live pool");

        ConfidentialPool.PublicValues memory pv = _pv();
        pv.depositsConsumed = _one(depositId);
        pv.leaves = _one(noteLeaf);
        _settle(pv);
    }

    function _mint() internal returns (bytes32 nu) {
        _lpNote(keccak256("fork-lp-note"));
        return _mintAgainstNote();
    }

    /// The mint settle, against the LP note `_lpNote` already put in the tree.
    function _mintAgainstNote() internal returns (bytes32 nu) {
        ConfidentialPool.PublicValues memory pv = _pv();
        pv.spendRoot = POOL.currentRoot();
        pv.nullifiers = _one(keccak256("fork-lp-note-nullifier"));
        pv.leaves = _one(keccak256("fork-archive-note"));
        pv.cdpMints = new ConfidentialPool.CdpMint[](1);
        pv.cdpMints[0] = ConfidentialPool.CdpMint({
            controller: address(art),
            debtAsset: art.assetId(),
            debtValue: 1,
            positionLeaf: POSITION,
            rateSnapshot: 0,
            legs: _legs(art.lpShareId(TAC_CETH), SHARES),
            owner: keccak256("fork-position-owner")
        });
        _settle(pv);
        nu = art.positionNullifier(POSITION);
    }

    /// One round trip through the live public AMM: `eth` in for TAC, then all that TAC back for ETH.
    function _roundTrip(uint256 eth) internal returns (uint256 volumeEthUnits) {
        vm.startPrank(trader, trader);
        uint256 tacOut = AMM.swapPublic{value: eth}(CETH, TAC, FEE, eth, 0, 0, trader);
        TAC_TOKEN.approve(address(AMM), tacOut);
        uint256 ethBack = AMM.swapPublic(TAC, CETH, FEE, tacOut, 0, 0, trader);
        vm.stopPrank();
        return (eth + ethBack) / UNIT;
    }

    function _redeemPv(bytes32 nu) internal view returns (ConfidentialPool.PublicValues memory pv) {
        pv = _pv();
        pv.spendRoot = POOL.currentRoot();
        pv.cdpPositionRoot = PoolStateReader.cdpRoot(POOL);
        pv.nullifiers = _one(keccak256("fork-archive-note-nullifier"));
        pv.leaves = _one(keccak256("fork-released-lp-note"));
        pv.cdpCloses = new ConfidentialPool.CdpClose[](1);
        pv.cdpCloses[0] = ConfidentialPool.CdpClose({
            controller: address(art),
            debtValue: 1,
            repaid: 1,
            rateSnapshot: 0,
            positionNullifier: nu,
            legs: _legs(art.lpShareId(TAC_CETH), SHARES)
        });
    }

    function _json() internal view returns (string memory) {
        return string(Base64.decode(LibString.slice(art.tokenURI(), 29)));
    }

    // ───────────── tests ─────────────

    function test_fork_live_pool_state() public onlyFork {
        (uint256 rEth, uint256 rTac, uint256 s) = _reserves();
        console2.log("fork block:", block.number);
        console2.log("Archive N 058 on the fork:", address(art));
        console2.logBytes32(art.lpShareId(TAC_CETH));
        console2.log("TAC/cETH reserves (ETH-units, TAC-units, shares):", rEth, rTac, s);
        uint256 idx = art.feeIndex();
        assertEq(idx, FixedSqrt.sqrt(rEth * rTac) * 1e18 / s, "feeIndex reads the live reserves");
        (uint256 e, uint256 t) = art.sharesValue(SHARES);
        console2.log("one Archive's backing at the fork block (ETH-units, TAC-units):", e, t);
        assertGt(e, 0);
        assertGt(t, 0);
        assertEq(art.assetId(), keccak256(abi.encodePacked("tacit-cdp-debt-v1", address(art))));
    }

    function test_fork_mint_on_the_live_pool() public onlyFork {
        _lpNote(keccak256("fork-lp-note"));
        uint256 idx = art.feeIndex(); // after the minter's own add: the state the mint settles against
        bytes32 nu = _mintAgainstNote();
        (uint256 mintIndex, uint256 shares,) = art.positions(nu);
        assertEq(mintIndex, idx, "mint snapshots the live fee index");
        assertEq(shares, SHARES);
        assertEq(art.totalMinted(), 1);
        assertEq(art.position(), nu);
        assertEq(art.files(), 1);
        assertTrue(LibString.indexOf(_json(), '"trait_type":"Status","value":"Held"') != LibString.NOT_FOUND);
        assertTrue(LibString.indexOf(_json(), unicode'"name":"Archive N° 058"') != LibString.NOT_FOUND);
    }

    /// fixtures/fork_archive_mint_pv.hex is the output of executing Tacit's pinned mainnet proof program (cxfer-guest,
    /// sha256 f7bc327d…) on a mint built by Tacit's dapp code for THIS fork's N° 058, bound to the LIVE pool
    /// (chainBinding) and locking 200M shares of the LIVE TAC/cETH pool. Its exact bytes settle on the live pool.
    /// Stand-in: the LP note it spends isn't in the live note tree, so the root it was proven against is marked known
    /// (everKnownRoot, slot 69); on mainnet the minter's real shielded note would be in the tree.
    function test_fork_proof_program_mint_settles_on_the_live_pool() public onlyFork {
        bytes memory out = vm.parseBytes(vm.readFile("fixtures/fork_archive_mint_pv.hex"));
        ConfidentialPool.PublicValues memory pv = abi.decode(out, (ConfidentialPool.PublicValues));
        assertEq(pv.chainBinding, keccak256(abi.encodePacked(uint256(1), address(POOL))), "bound to the live pool");
        assertEq(pv.cdpMints[0].controller, address(art), "built for this fork's N 058");
        assertEq(pv.cdpMints[0].debtAsset, art.assetId());
        assertEq(pv.cdpMints[0].legs[0].asset, art.lpShareId(TAC_CETH), "locks live TAC/cETH LP shares");
        assertEq(pv.cdpMints[0].legs[0].value, SHARES);
        assertEq(pv.fees.length, 0, "self-submitted, no relay fee");

        vm.store(address(POOL), keccak256(abi.encode(pv.spendRoot, uint256(69))), bytes32(uint256(1)));
        uint256 idx = art.feeIndex();
        POOL.settle(out, "", new bytes[](pv.leaves.length + pv.lockLeaves.length));

        bytes32 nu = art.positionNullifier(pv.cdpMints[0].positionLeaf);
        (uint256 mintIndex, uint256 shares,) = art.positions(nu);
        assertEq(mintIndex, idx, "live fee index recorded");
        assertEq(shares, SHARES);
        assertEq(art.position(), nu);
        assertEq(art.files(), 1);

        // Trades sized to the pool, not fixed: 50 round trips of 0.5 ETH earned a file when the pool was smaller,
        // but the same volume moves a deeper pool's fee index less. A fifth of the pool's ETH per leg, aligned.
        (uint256 rEthNow,,) = _reserves();
        uint256 leg = (rEthNow / 5) * UNIT;
        vm.deal(trader, 10_000 ether);
        for (uint256 i; i < 50; ++i) _roundTrip(leg);
        assertGt(art.files(), 1, "live trades grow the proof-minted piece");
    }

    function test_fork_live_pool_derives_the_same_asset_id() public onlyFork {
        _lpNote(keccak256("fork-lp-note"));
        ConfidentialPool.PublicValues memory pv = _pv();
        pv.spendRoot = POOL.currentRoot();
        pv.nullifiers = _one(keccak256("fork-lp-note-nullifier"));
        pv.leaves = _one(keccak256("fork-archive-note"));
        pv.cdpMints = new ConfidentialPool.CdpMint[](1);
        pv.cdpMints[0] = ConfidentialPool.CdpMint({
            controller: address(art),
            debtAsset: keccak256("not-this-archive"),
            debtValue: 1,
            positionLeaf: POSITION,
            rateSnapshot: 0,
            legs: _legs(art.lpShareId(TAC_CETH), SHARES),
            owner: keccak256("fork-position-owner")
        });
        vm.expectRevert(ConfidentialPool.BadCdpController.selector);
        _settle(pv);
    }

    function test_fork_one_of_one_cannot_mint_twice() public onlyFork {
        _mint();
        bytes32 depositId = _lpNote(keccak256("fork-lp-note-2"));
        depositId;
        ConfidentialPool.PublicValues memory pv = _pv();
        pv.spendRoot = POOL.currentRoot();
        pv.nullifiers = _one(keccak256("fork-lp-note-2-nullifier"));
        pv.leaves = _one(keccak256("fork-archive-note-2"));
        pv.cdpMints = new ConfidentialPool.CdpMint[](1);
        pv.cdpMints[0] = ConfidentialPool.CdpMint({
            controller: address(art),
            debtAsset: art.assetId(),
            debtValue: 1,
            positionLeaf: keccak256("fork-archive-position-2"),
            rateSnapshot: 0,
            legs: _legs(art.lpShareId(TAC_CETH), SHARES),
            owner: keccak256("fork-position-owner-2")
        });
        vm.expectRevert(ShieldedEdition.SoldOut.selector);
        _settle(pv);
    }

    function test_fork_wrong_collateral_is_refused() public onlyFork {
        _lpNote(keccak256("fork-lp-note"));
        ConfidentialPool.PublicValues memory pv = _pv();
        pv.spendRoot = POOL.currentRoot();
        pv.nullifiers = _one(keccak256("fork-lp-note-nullifier"));
        pv.leaves = _one(keccak256("fork-archive-note"));
        pv.cdpMints = new ConfidentialPool.CdpMint[](1);
        pv.cdpMints[0] = ConfidentialPool.CdpMint({
            controller: address(art),
            debtAsset: art.assetId(),
            debtValue: 1,
            positionLeaf: POSITION,
            rateSnapshot: 0,
            legs: _legs(CETH, SHARES), // plain cETH instead of LP shares
            owner: keccak256("fork-position-owner")
        });
        vm.expectRevert(ShieldedEdition.BadCollateral.selector);
        _settle(pv);
    }

    /// Real swaps on the live pool until the piece files its second file. Logs the volume that took.
    function test_fork_live_trades_file_new_work() public onlyFork {
        bytes32 nu = _mint();
        (uint256 rEth,,) = _reserves();
        vm.deal(trader, 10_000 ether);
        uint256 volume;
        uint256 rounds;
        while (art.files() < 2 && rounds < 400) {
            volume += _roundTrip(0.5 ether);
            ++rounds;
        }
        assertEq(art.files(), 2, "the archivist filed new work from live trading");
        console2.log("round trips of 0.5 ETH:", rounds);
        console2.log("ETH-units of volume to earn one file:", volume);
        console2.log("pool ETH reserve (ETH-units) at mint:", rEth);
        console2.log("growth (bps):", art.earnedBps());
        assertEq(art.filesEarned(nu), 2);
    }

    function test_fork_redeem_returns_more_and_empties_the_archive() public onlyFork {
        bytes32 nu = _mint();
        (uint256 e0, uint256 t0) = art.sharesValue(SHARES);
        vm.deal(trader, 10_000 ether);
        for (uint256 i; i < 60; ++i) _roundTrip(0.5 ether);
        (uint256 e1, uint256 t1) = art.sharesValue(SHARES);
        (,, uint256 ea, uint256 eb) = art.backing(nu);
        console2.log("backing at mint (ETH-units, TAC-units):", e0, t0);
        console2.log("backing after 60 round trips:", e1, t1);
        console2.log("earned slice (ETH-units, TAC-units):", ea, eb);
        _settle(_redeemPv(nu));
        assertEq(art.totalRedeemed(), 1);
        assertEq(art.files(), 0, "emptied");
        assertTrue(LibString.indexOf(_json(), '"trait_type":"Status","value":"Redeemed"') != LibString.NOT_FOUND);
        // Value at a common price: e·p + t, with p = TAC per ETH now. Fees make it larger than the mint-time shares.
        (uint256 rEth, uint256 rTac,) = _reserves();
        assertGt(e1 * rTac / rEth + t1, e0 * rTac / rEth + t0, "the released shares are worth more");
    }

    function test_fork_relay_fee_in_lp_shares_reverts_on_the_live_pool() public onlyFork {
        bytes32 nu = _mint();
        ConfidentialPool.PublicValues memory pv = _redeemPv(nu);
        pv.fees = new ConfidentialPool.FeePayment[](1);
        pv.fees[0] = ConfidentialPool.FeePayment({assetId: art.lpShareId(TAC_CETH), value: 10});
        vm.expectRevert(ConfidentialPool.NotRegistered.selector);
        _settle(pv);
    }

    function test_fork_archive_cannot_be_withdrawn_from_the_live_pool() public onlyFork {
        _mint();
        ConfidentialPool.PublicValues memory pv = _pv();
        pv.spendRoot = POOL.currentRoot();
        pv.nullifiers = _one(keccak256("fork-archive-note-nullifier"));
        pv.withdrawals = new ConfidentialPool.Withdrawal[](1);
        pv.withdrawals[0] = ConfidentialPool.Withdrawal({assetId: art.assetId(), recipient: address(0xBEEF), value: 1});
        vm.expectRevert(ConfidentialPool.NotRegistered.selector);
        _settle(pv);
    }

    function test_fork_never_liquidatable_on_the_live_pool() public onlyFork {
        bytes32 nu = _mint();
        ConfidentialPool.PublicValues memory pv = _pv();
        pv.cdpPositionRoot = PoolStateReader.cdpRoot(POOL);
        pv.cdpLiquidations = new ConfidentialPool.CdpLiquidate[](1);
        pv.cdpLiquidations[0] = ConfidentialPool.CdpLiquidate({
            controller: address(art),
            debtValue: 1,
            repaid: 1,
            rateSnapshot: 0,
            positionNullifier: nu,
            legs: _legs(art.lpShareId(TAC_CETH), SHARES)
        });
        vm.expectRevert(ShieldedEdition.NotLiquidatable.selector);
        _settle(pv);
    }

    /// `who` adds liquidity through the live AMM and shields SHARES as a pending deposit with `commit`, which is what
    /// the mint page's one transaction does before settling the `wrapcdpmint` proof.
    function _shieldFrom(address who, bytes32 commit) internal returns (bytes32 depositId) {
        (uint256 rEth, uint256 rTac,) = _reserves();
        uint256 ethAmt = _ethForShares();
        uint256 tacAmt = (ethAmt / UNIT * rTac / rEth + 1_000_000) * UNIT;
        vm.deal(who, 1 ether);
        deal(address(TAC_TOKEN), who, tacAmt);
        vm.startPrank(who, who);
        TAC_TOKEN.approve(address(AMM), tacAmt);
        AMM.createPairAndAddLiquidityPublic{value: ethAmt}(CETH, TAC, FEE, ethAmt, tacAmt, 0, 0, who);
        depositId = POOL.shieldShares(TAC_CETH, SHARES, commit);
        vm.stopPrank();
    }

    /// The paid, random mint on the live pool: buy a ticket, draw a number, and only the ticket holder's own
    /// transaction mints that piece, in the `wrapcdpmint` shape (the shieldShares deposit is the collateral; no note
    /// is spent). The guest's acceptance of that op is covered by test/ArchiveWrapMint.t.sol.
    function test_fork_paid_random_mint_on_the_live_pool() public onlyFork {
        ArchiveSale sale = new ArchiveSale(address(factory), address(this), 3);
        uint32[] memory seeds = new uint32[](3);
        for (uint32 i; i < 3; ++i) seeds[i] = i + 1;
        ArchiveEdition.Config memory c = _config(0);
        c.sale = address(sale);
        factory.createSeries(c, seeds, "Archive", "Files, then volumes, then a collection.");

        address buyer = makeAddr("buyer");
        address other = makeAddr("other");
        sale.setPrice(0.1 ether);
        sale.setOpen(true);
        vm.deal(buyer, 1 ether);
        vm.prank(buyer, buyer);
        sale.buy{value: 0.1 ether}(1);
        uint256 bought = vm.getBlockNumber();
        vm.roll(bought + 2);
        // A fork has no real hashes for blocks rolled past its head (blockhash returns 0 there); on mainnet the block after
        // a purchase always has one. Give it one, as the chain would, so the draw reads it.
        vm.setBlockhash(bought + 1, keccak256("the block after the purchase"));
        assertEq(sale.draw(1), 1, "drawn from the block after the purchase");
        (,, uint32 seed,) = sale.ticket(0);
        ArchiveEdition piece = ArchiveEdition(factory.archiveOf(address(this), seed));
        console2.log("drawn: N", seed, address(piece));

        bytes32 depositId = _shieldFrom(buyer, keccak256("deposit-commit"));
        ConfidentialPool.PublicValues memory pv = _pv();
        pv.depositsConsumed = _one(depositId);
        pv.leaves = _one(keccak256("piece-note"));
        pv.cdpMints = new ConfidentialPool.CdpMint[](1);
        pv.cdpMints[0] = ConfidentialPool.CdpMint({
            controller: address(piece),
            debtAsset: piece.assetId(),
            debtValue: 1,
            positionLeaf: keccak256("paid-position"),
            rateSnapshot: 0,
            legs: _legs(piece.lpShareId(TAC_CETH), SHARES),
            owner: keccak256("paid-position-owner")
        });
        bytes[] memory memos = new bytes[](1);
        pv.memoRoot = keccak256(abi.encodePacked(bytes32(0), keccak256(memos[0])));
        bytes memory out = abi.encode(pv);

        vm.prank(other, other);
        vm.expectRevert(ArchiveEdition.NotYourPiece.selector);
        POOL.settle(out, "", memos);

        uint256 idx = piece.feeIndex();
        vm.prank(buyer, buyer);
        POOL.settle(out, "", memos);
        (uint256 mintIndex, uint256 shares,) = piece.positions(piece.positionNullifier(keccak256("paid-position")));
        assertEq(piece.totalMinted(), 1);
        assertEq(mintIndex, idx, "live fee index recorded");
        assertEq(shares, SHARES);
        assertEq(piece.files(), 1);
        (,,, bool minted) = sale.ticket(0);
        assertTrue(minted);
        address studio = makeAddr("studio"); // this test contract is the artist and can't take ETH; pay out elsewhere
        sale.setPayout(studio);
        sale.withdraw();
        assertEq(studio.balance, 0.1 ether, "the price went to the artist");
        assertEq(address(sale).balance, 0);
    }

    /// The sale reads a late ticket's deciding hash from EIP-2935's history contract. On mainnet it is live at the address
    /// the sale uses, serves hashes far past the EVM's 256 blocks, and refuses blocks outside its 8191-block window.
    function test_fork_the_block_history_contract_serves_old_hashes() public onlyFork {
        address history = 0x0000F90827F1C53a10cb7A02335B175320002935;
        ArchiveSale sale = new ArchiveSale(address(factory), address(this), 3);
        assertEq(sale.BLOCK_HISTORY(), history);
        assertGt(history.code.length, 0, "deployed on mainnet");
        uint256[3] memory ages = [uint256(300), 4000, 8191];
        for (uint256 k; k < 3; ++k) {
            (bool ok, bytes memory r) = history.staticcall(abi.encode(block.number - ages[k]));
            assertTrue(ok && r.length == 32 && abi.decode(r, (bytes32)) != bytes32(0), "an old block's hash");
        }
        (bool tooOld,) = history.staticcall(abi.encode(block.number - 8192));
        assertFalse(tooOld, "outside the window: refused");
    }

    /// ARCHV's trading tax on the real Uniswap V2 (router, factory, WETH): the pool is made with the token, only the owner
    /// can add liquidity before launch, then the launch schedule applies, the kept tax is sold for ETH, holders claim it.
    function test_fork_token_tax_on_uniswap_v2() public onlyFork {
        IUniswapV2Router02Fork router = IUniswapV2Router02Fork(0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D);
        address artist = makeAddr("token artist");
        address team = makeAddr("token team");
        address buyer = makeAddr("token buyer");
        // This test contract plays the sale, so it can mint rewards directly.
        ArchiveToken token = new ArchiveToken(
            "Archive", "ARCHV", address(this), artist, team, address(router), 10_000 ether, 9_250_000_000, 2_500
        );
        address pair = token.PAIR();
        assertGt(pair.code.length, 0, "a real Uniswap V2 pair, made with the token");
        token.reward(artist, 9_250_000_000, 9_250_000); // 10M, plus the 2.5M reserve: 12.5M to the artist
        address[] memory buyPath = new address[](2);
        (buyPath[0], buyPath[1]) = (router.WETH(), address(token));
        address[] memory sellPath = new address[](2);
        (sellPath[0], sellPath[1]) = (address(token), router.WETH());

        vm.deal(artist, 20 ether);
        vm.startPrank(artist);
        token.approve(address(router), type(uint256).max);
        router.addLiquidityETH{value: 10 ether}(address(token), 10_000_000 ether, 0, 0, artist, block.timestamp);
        vm.stopPrank();

        vm.deal(buyer, 10 ether);
        vm.prank(buyer);
        vm.expectRevert(); // nothing trades before launch
        router.swapExactETHForTokensSupportingFeeOnTransferTokens{value: 1 ether}(0, buyPath, buyer, block.timestamp);

        vm.prank(artist);
        token.launch();
        uint256 quoted = router.getAmountsOut(1 ether, buyPath)[1];
        vm.prank(buyer);
        router.swapExactETHForTokensSupportingFeeOnTransferTokens{value: 1 ether}(0, buyPath, buyer, block.timestamp);
        assertEq(token.balanceOf(buyer), quoted - quoted * 2_000 / 10_000, "20% buy tax in the first minute");

        vm.warp(vm.getBlockTimestamp() + 2 minutes);
        uint256 sell = token.balanceOf(buyer) / 2;
        uint256 kept = token.balanceOf(address(token));
        uint256 threshold = token.totalSupply() / 10_000;
        uint256 swapped = kept < threshold * 20 ? kept : threshold * 20;
        uint256 pairBefore = token.balanceOf(pair);
        uint256 buyerEth = buyer.balance;
        vm.startPrank(buyer);
        token.approve(address(router), sell);
        router.swapExactTokensForETHSupportingFeeOnTransferTokens(sell, 0, sellPath, buyer, block.timestamp);
        vm.stopPrank();
        assertEq(token.balanceOf(pair) - pairBefore, sell - sell * 7_000 / 10_000 + swapped, "70% sell tax two minutes in");
        assertGt(buyer.balance, buyerEth);

        uint256 teamEth = token.teamOwed();
        uint256 holdersEth = token.pendingEth(); // queued: shared out from the next block
        assertGt(holdersEth, 0, "the kept tax was sold for ETH");
        assertApproxEqAbs(teamEth * 4_375, (teamEth + holdersEth) * 625, 4_375, "team 0.25 : holders 1.5");
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(token.claimable(pair), 0);
        uint256 owed = token.claimable(buyer);
        assertGt(owed, 0);
        uint256 before = buyer.balance;
        vm.prank(buyer);
        token.claim();
        assertEq(buyer.balance - before, owed);
        token.payTeam();
        assertEq(team.balance, teamEth);

        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 bal = token.balanceOf(buyer);
        quoted = router.getAmountsOut(0.1 ether, buyPath)[1];
        vm.prank(buyer);
        router.swapExactETHForTokensSupportingFeeOnTransferTokens{value: 0.1 ether}(0, buyPath, buyer, block.timestamp);
        assertEq(token.balanceOf(buyer) - bal, quoted - quoted * 400 / 10_000, "4% from a day on");
    }

    /// Third review: the pool's address is predictable, so anyone could create it first (the constructor now adopts it),
    /// and anyone could leave 1 wei of WETH in it and sync, which makes the router's addLiquidityETH revert on the empty
    /// pool: `seedLiquidity` adds the first liquidity in one call anyway, LP to the owner. Real Uniswap V2 throughout.
    function test_fork_a_griefed_pool_is_adopted_and_seeded() public onlyFork {
        IUniswapV2Router02Fork router = IUniswapV2Router02Fork(0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D);
        IUniswapV2FactoryFork factory = IUniswapV2FactoryFork(0x5C69bEe701ef814a2B6a3EDD4B1652CB9cc5aA6f);
        address weth = router.WETH();
        address artist = makeAddr("griefed artist");
        address griefer = makeAddr("griefer");
        // The pair, created for the token's address before the token exists.
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.prank(griefer);
        address early = factory.createPair(predicted, weth);

        ArchiveToken token = new ArchiveToken(
            "Archive", "ARCHV", address(this), artist, artist, address(router), 10_000 ether, 9_250_000_000, 2_500
        );
        assertEq(address(token), predicted);
        assertEq(token.PAIR(), early, "the existing pair is adopted");
        token.reward(artist, 9_250_000_000, 9_250_000);

        // Once the token exists (sync reads its balance): 1 wei of WETH left in the pool, synced.
        vm.deal(griefer, 1 ether);
        vm.startPrank(griefer);
        IWETHFork(weth).deposit{value: 1}();
        IWETHFork(weth).transfer(early, 1);
        IUniswapV2PairFork(early).sync();
        vm.stopPrank();

        vm.deal(artist, 20 ether);
        vm.startPrank(artist);
        token.approve(address(router), type(uint256).max);
        vm.expectRevert(); // UniswapV2Library: INSUFFICIENT_LIQUIDITY
        router.addLiquidityETH{value: 10 ether}(address(token), 10_000_000 ether, 0, 0, artist, block.timestamp);
        vm.expectRevert(ArchiveToken.NotSeeded.selector); // and launching first would switch seedLiquidity off: refused
        token.launch();
        uint256 lp = token.seedLiquidity{value: 10 ether}(10_000_000 ether);
        vm.stopPrank();
        assertGt(lp, 0);
        assertEq(IUniswapV2PairFork(early).balanceOf(artist), lp, "the LP goes to the owner");
        (uint112 r0, uint112 r1,) = IUniswapV2PairFork(early).getReserves();
        assertGt(uint256(r0) * uint256(r1), 0, "the pool is live");

        vm.prank(artist);
        token.launch();
        address buyer = makeAddr("griefed buyer");
        address[] memory buyPath = new address[](2);
        (buyPath[0], buyPath[1]) = (weth, address(token));
        vm.deal(buyer, 1 ether);
        vm.prank(buyer);
        router.swapExactETHForTokensSupportingFeeOnTransferTokens{value: 0.1 ether}(0, buyPath, buyer, block.timestamp);
        assertGt(token.balanceOf(buyer), 0, "and it trades");
    }

    /// ARCHV on Tacit (allowed, untaxed; decided December 1): anyone can register it as a Tacit asset, open an
    /// ARCHV/cETH pool on the live public AMM and trade it (or trade privately with proofs). ARCHV's tax covers only its
    /// own Uniswap V2 pool, so Tacit trades pay none, and Tacit's fee-on-transfer guard accepts every deposit.
    function test_fork_archv_lists_and_trades_on_tacit_untaxed() public onlyFork {
        address holder = makeAddr("archv holder");
        address trader2 = makeAddr("archv trader");
        ArchiveToken token = new ArchiveToken(
            "Archive", "ARCHV", address(this), holder, holder, 0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D, 10_000 ether,
            9_250_000_000, 2_500
        );
        token.reward(holder, 9_250_000_000, 9_250_000); // 10M, plus the 2.5M reserve (holder is RESERVE here)
        bytes32 archv = POOL.registerWrappedAuto(address(token), bytes32(0)); // permissionless
        uint256 supply = token.totalSupply();

        vm.deal(holder, 10 ether);
        vm.startPrank(holder, holder);
        token.approve(address(AMM), 1_000_000 ether);
        AMM.createPairAndAddLiquidityPublic{value: 1 ether}(CETH, archv, FEE, 1 ether, 1_000_000 ether, 0, 0, holder);
        vm.stopPrank();
        assertEq(token.balanceOf(address(POOL)), 1_000_000 ether, "the full amount reached Tacit: no tax, guard passed");

        vm.deal(trader2, 1 ether);
        vm.startPrank(trader2, trader2);
        uint256 got = AMM.swapPublic{value: 0.1 ether}(CETH, archv, FEE, 0.1 ether, 0, 0, trader2);
        assertGt(got, 0);
        assertEq(token.balanceOf(trader2), got, "bought on Tacit, untaxed");
        uint256 half = got / 2 / 1e10 * 1e10; // Tacit holds ARCHV at 8 decimals
        token.approve(address(AMM), half);
        uint256 ethBack = AMM.swapPublic(archv, CETH, FEE, half, 0, 0, trader2);
        vm.stopPrank();
        assertGt(ethBack, 0, "sold on Tacit");
        assertEq(token.totalSupply(), supply, "nothing burned: Tacit trades pay no ARCHV tax");
        assertEq(token.balanceOf(address(token)), 0);
        assertEq(token.launchedAt(), 0, "and it works before the V2 launch too");
    }

    /// Deploys the whole 512-piece series in chunks at the fork block and prices it at that block's base fee.
    /// Mainnet caps a transaction at 2^24 gas (EIP-7825) and forge sends each with its estimate padded ~1.46× the gas
    /// used (measured), so a chunk must use at most ~11.2M gas: 5 pieces (script/DeployArchive.s.sol does the same).
    /// Needs a test gas limit far above one block's (~1.1B gas): foundry.toml sets gas_limit = 4000000000.
    function test_fork_deploy_the_512_piece_series() public onlyFork {
        address artist = makeAddr("series-artist"); // a fresh artist: setUp's N° 058 belongs to this test contract
        uint256 chunk = vm.envOr("SERIES_CHUNK", uint256(4));
        uint256 total;
        uint256 maxChunk;
        uint256 txs;
        for (uint256 first = 1; first <= 512; first += chunk) {
            uint256 k = 513 - first < chunk ? 513 - first : chunk;
            uint32[] memory seeds = new uint32[](k);
            for (uint256 i; i < k; ++i) seeds[i] = uint32(first + i);
            vm.prank(artist);
            uint256 g = gasleft();
            factory.createSeries(_config(0), seeds, "Archive", "Files, then volumes, then a collection.");
            uint256 used = g - gasleft();
            total += used;
            ++txs;
            if (used > maxChunk) maxChunk = used;
        }
        assertEq(factory.archiveCount(), 513, "512 pieces + setUp's");
        for (uint32 s = 1; s <= 512; ++s) {
            ArchiveEdition a = ArchiveEdition(factory.archiveOf(artist, s));
            assertEq(a.SEED(), s);
            assertEq(a.ARTIST(), artist);
        }
        console2.log("gas, all 512 pieces:", total);
        console2.log("gas per piece:", total / 512);
        console2.log("pieces per chunk, transactions:", chunk, txs);
        console2.log("largest chunk (gas):", maxChunk);
        console2.log("block gas limit at the fork:", block.gaslimit);
        console2.log("base fee at the fork (wei):", block.basefee);
        console2.log("cost at that base fee (gwei):", total * block.basefee / 1 gwei);
        assertLe(maxChunk, uint256(16_777_216) * 10_000 / (130 * 115), "a chunk fits EIP-7825 after forge's padding");
    }
}

library FixedSqrt {
    function sqrt(uint256 x) internal pure returns (uint256 z) {
        if (x == 0) return 0;
        z = x;
        uint256 y = (x + 1) / 2;
        while (y < z) {
            z = y;
            y = (x / y + y) / 2;
        }
    }
}
