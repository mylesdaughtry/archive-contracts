// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

// The third review's proof for medium #2, as the auditors wrote it: it failed on 8a7cf7d and passes with the fix.

import {Test} from "forge-std/Test.sol";
import {ArchiveToken} from "src/ArchiveToken.sol";

/// Uniswap V2's factory rule that matters here, as in UniswapV2Factory.createPair: one pair per token pair, and the
/// token needs no code yet.
contract V2LikeFactory {
    mapping(address => mapping(address => address)) public getPair;

    function createPair(address a, address b) external returns (address pair) {
        require(a != b, "UniswapV2: IDENTICAL_ADDRESSES");
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        require(getPair[t0][t1] == address(0), "UniswapV2: PAIR_EXISTS");
        pair = address(uint160(uint256(keccak256(abi.encode(t0, t1)))));
        getPair[t0][t1] = pair;
        getPair[t1][t0] = pair;
    }
}

contract V2LikeRouter {
    V2LikeFactory public immutable F = new V2LikeFactory();

    function factory() external view returns (address) {
        return address(F);
    }

    function WETH() external pure returns (address) {
        return address(0xE7E7);
    }
}

/// DeployArchive.s.sol deploys the token with CREATE2 (salt SALT, public constructor arguments), so its address is
/// known before it exists. Anyone can create the ARCHV/WETH pair for that address first; the token's constructor then
/// reverts in createPair (PAIR_EXISTS) and the token can never be deployed with those settings.
contract PairPrecreateTest is Test {
    function test_precreated_pair_blocks_token_deploy() public {
        V2LikeRouter router = new V2LikeRouter();
        address sale = makeAddr("sale");
        address artist = makeAddr("artist");
        bytes32 salt = bytes32(0);
        bytes memory init = abi.encodePacked(
            type(ArchiveToken).creationCode,
            abi.encode("Archive", "ARCHV", sale, artist, artist, address(router), 10_000 ether, 9_250_000_000, 2_500)
        );
        address predicted = vm.computeCreate2Address(salt, keccak256(init), address(this));

        // Anyone, before the deploy lands (from the repo's settings or the pending deploy transaction):
        vm.prank(makeAddr("griefer"));
        router.F().createPair(predicted, router.WETH());

        // Expected: the token deploys and adopts the (empty) existing pair. Actual: the constructor reverts.
        ArchiveToken t = new ArchiveToken{salt: salt}(
            "Archive", "ARCHV", sale, artist, artist, address(router), 10_000 ether, 9_250_000_000, 2_500
        );
        assertEq(address(t), predicted);
        assertEq(t.PAIR(), router.F().getPair(predicted, router.WETH()));
    }
}
