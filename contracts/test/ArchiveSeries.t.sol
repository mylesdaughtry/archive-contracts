// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {console2} from "forge-std/Test.sol";
import {LiquidityHarness} from "./ArchiveLiquidity.t.sol";
import {ArchiveEdition} from "../src/ArchiveEdition.sol";
import {ArchiveFactory} from "../src/ArchiveFactory.sol";
import {Base64} from "solady/utils/Base64.sol";
import {LibString} from "solady/utils/LibString.sol";

/// The series: 512 Archives, each a 1-of-1 with its own seed, all sharing one renderer. Same real pool and AMM as
/// ArchiveLiquidity.t.sol.
contract ArchiveSeriesTest is LiquidityHarness {
    function _json(ArchiveEdition a) internal view returns (string memory) {
        string memory uri = a.tokenURI();
        assertEq(LibString.slice(uri, 0, 29), "data:application/json;base64,");
        return string(Base64.decode(LibString.slice(uri, 29)));
    }

    function _has(string memory s, string memory needle) internal pure returns (bool) {
        return LibString.indexOf(s, needle) != LibString.NOT_FOUND;
    }

    function test_seed_is_stored_and_announced() public {
        vm.expectEmit(false, false, false, true, address(factory));
        emit ArchiveFactory.ArchiveCreated(address(0), bytes32(0), bytes32(0), address(this), 58);
        ArchiveEdition a = _archive(1, poolId, "a", 58);
        assertEq(a.SEED(), 58);
        assertEq(a.RENDERER(), address(renderer));
        assertEq(factory.archiveOf(address(this), 58), address(a), "find a piece by its number");
    }

    function test_zero_seed_is_refused() public {
        vm.expectRevert(ArchiveEdition.NoSeed.selector);
        _archive(1, poolId, "a", 0);
    }

    function test_a_series_cannot_repeat_a_seed() public {
        _archive(1, poolId, "a", 58);
        vm.expectRevert(ArchiveFactory.SeedTaken.selector);
        _archive(1, poolId, "another salt", 58);
        // Another artist has their own numbering.
        vm.prank(makeAddr("other-artist"));
        factory.create(_config(1, poolId, 58), NAME, DESCRIPTION, "", "a");
    }

    function test_create_series_one_piece_per_seed_at_a_known_address() public {
        uint32[] memory seeds = new uint32[](32);
        for (uint256 i; i < 32; ++i) seeds[i] = uint32(i + 1);
        uint256 g = gasleft();
        ArchiveEdition[] memory made = factory.createSeries(_config(1, poolId, 0), seeds, NAME, DESCRIPTION);
        console2.log("gas per piece in a 32-piece createSeries:", (g - gasleft()) / 32);
        assertEq(made.length, 32);
        assertEq(factory.archiveCount(), 32);
        string memory empty = "";
        for (uint256 i; i < 32; ++i) {
            assertEq(made[i].SEED(), seeds[i]);
            assertEq(made[i].MAX_SUPPLY(), 1);
            assertEq(factory.archiveOf(address(this), seeds[i]), address(made[i]));
            // The address (so the private asset id) is known from the seed before anything is deployed.
            bytes memory init = abi.encodePacked(
                type(ArchiveEdition).creationCode,
                abi.encode(address(pool), address(this), address(renderer), _config(1, poolId, seeds[i]), NAME, DESCRIPTION, empty)
            );
            address predicted = vm.computeCreate2Address(
                keccak256(abi.encode(address(this), bytes32(uint256(seeds[i])))), keccak256(init), address(factory)
            );
            assertEq(address(made[i]), predicted);
        }
        vm.expectRevert(ArchiveFactory.SeedTaken.selector);
        factory.createSeries(_config(1, poolId, 0), seeds, NAME, DESCRIPTION);
    }

    function test_one_of_one_views_follow_the_piece() public {
        ArchiveEdition a = _archive(1, poolId, "a", 58);
        assertEq(a.position(), bytes32(0), "nothing minted yet");
        assertEq(a.files(), 0);
        assertEq(a.earnedBps(), 0);

        bytes32 nu = _mintArchive(a);
        assertEq(a.position(), nu);
        assertEq(a.files(), 1, "a new piece holds its seed file");

        _trade(40, 2_000_000);
        assertEq(a.files(), a.filesEarned(nu));
        assertEq(a.earnedBps(), a.growthBps(nu));
        assertGt(a.files(), 1);

        _redeem(a, nu);
        assertEq(a.position(), nu, "the position id stays known");
        assertEq(a.files(), 0, "a redeemed piece is an empty archive");
        assertEq(a.earnedBps(), 0);
    }

    function test_tokenURI_is_live() public {
        ArchiveEdition a = _archive(1, poolId, "a", 58);
        string memory j = _json(a);
        assertTrue(_has(j, unicode'"name":"Archive N° 058"'), "named by its number");
        assertTrue(_has(j, '"trait_type":"Status","value":"Unminted"'));
        assertTrue(_has(j, '"trait_type":"Files","value":0}'));
        assertTrue(_has(j, '"image":"data:image/svg+xml;base64,'));

        bytes32 nu = _mintArchive(a);
        j = _json(a);
        assertTrue(_has(j, '"trait_type":"Status","value":"Held"'));
        assertTrue(_has(j, '"trait_type":"Files","value":1}'));

        _trade(40, 2_000_000);
        j = _json(a);
        assertTrue(_has(j, string.concat('"trait_type":"Files","value":', LibString.toString(a.files()), "}")));
        assertTrue(_has(j, string.concat('"trait_type":"Earned (bps)","value":', LibString.toString(a.earnedBps()), "}")));

        _redeem(a, nu);
        j = _json(a);
        assertTrue(_has(j, '"trait_type":"Status","value":"Redeemed"'));
        assertTrue(_has(j, '"trait_type":"Files","value":0}'));
    }

    function test_small_numbers_are_zero_padded() public {
        assertTrue(_has(_json(_archive(1, poolId, "a", 7)), unicode'"name":"Archive N° 007"'));
        assertTrue(_has(_json(_archive(1, poolId, "b", 256)), unicode'"name":"Archive N° 256"'));
        assertTrue(_has(_json(_archive(1, poolId, "c", 512)), unicode'"name":"Archive N° 512"'));
    }

    function test_editions_keep_the_fixed_metadata() public {
        ArchiveEdition ed = _archive(10, poolId, "ed", 7);
        vm.expectRevert(ArchiveEdition.NotOneOfOne.selector);
        ed.position();
        string memory j = _json(ed);
        assertTrue(_has(j, '"trait_type":"Supply","value":10'));
    }
}
