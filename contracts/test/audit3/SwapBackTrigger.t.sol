// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

// The third review's proof for medium #3, as the auditors wrote it: it failed on 8a7cf7d and passes with the fix.

import {Test} from "forge-std/Test.sol";
import {ArchiveToken} from "src/ArchiveToken.sol";

contract MockPair {}

contract MockV2Factory {
    address public lastPair;

    function createPair(address, address) external returns (address pair) {
        pair = address(new MockPair());
        lastPair = pair;
    }
}

contract MockV2Router {
    MockV2Factory public immutable FACTORY = new MockV2Factory();
    uint256 public swaps;

    function factory() external view returns (address) {
        return address(FACTORY);
    }

    function WETH() external pure returns (address) {
        return address(0xE7E7);
    }

    function swapExactTokensForETHSupportingFeeOnTransferTokens(uint256 amountIn, uint256, address[] calldata path, address to, uint256)
        external
    {
        ++swaps;
        ArchiveToken(payable(path[0])).transferFrom(msg.sender, FACTORY.lastPair(), amountIn);
        (bool ok,) = to.call{value: amountIn * 0.001 ether / 1 ether}("");
        require(ok, "eth");
    }

    receive() external payable {}
}

/// A wallet holding no ARCHV forces the token to sell many swap-back batches in one transaction, by sending 0 ARCHV to
/// the pair repeatedly: each 0-amount "sell" runs `_swapBack` and pays no tax. The batch limit (0.2% of supply per
/// swap-back, "so no single sell moves the price much") then bounds nothing: the whole pending balance can be dumped
/// at amountOutMin = 0 inside one attacker transaction, between the attacker's own trades.
contract SwapBackTriggerTest is Test {
    uint256 constant MIN = 9_250_000;
    MockV2Router router;
    ArchiveToken token;
    address pair;
    address artist = makeAddr("artist");
    address alice = makeAddr("alice");
    address attacker = makeAddr("attacker");

    function setUp() public {
        router = new MockV2Router();
        vm.deal(address(router), 1_000 ether);
        token = new ArchiveToken("Archive", "ARCHV", address(this), artist, artist, address(router), 10_000 ether, MIN * 1000, 2_500);
        pair = token.PAIR();
        token.reward(alice, MIN * 3, MIN); // alice 30,000; artist 7,500
        vm.prank(artist);
        token.transfer(pair, 7_500 ether); // first liquidity (owner, pre-launch)
        vm.prank(artist);
        token.launch();
        vm.prank(alice);
        token.transfer(pair, 20_000 ether); // a minute-0 sell: 90% tax, 43.75% of it kept for the swap-back
    }

    function test_zero_amount_sells_dump_many_batches_in_one_tx() public {
        uint256 batch = token.totalSupply() / 10_000 * 20;
        uint256 pendingBefore = token.balanceOf(address(token));
        assertGt(pendingBefore, 10 * batch, "plenty pending");
        assertEq(token.balanceOf(attacker), 0);
        uint256 swapsBefore = router.swaps();

        vm.startPrank(attacker); // one transaction in practice (a helper contract); no tokens, no tax
        for (uint256 i; i < 10; ++i) {
            token.transfer(pair, 0);
        }
        vm.stopPrank();

        // Expected: at most one batch per trade (per block), and a 0-ARCHV transfer is not a trade.
        // Actual: ten batches sold back to back by an address that holds and pays nothing.
        assertLe(router.swaps() - swapsBefore, 1, "one transaction forced several swap-back batches");
        assertGe(token.balanceOf(address(token)) + batch, pendingBefore, "more than one batch sold");
    }
}
