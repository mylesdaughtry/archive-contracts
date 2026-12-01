// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ArchiveEdition} from "./ArchiveEdition.sol";

/// @title ArchiveFactory
/// @notice Deploys one liquidity-backed Archive per artwork at a CREATE2 address (asset id known before minting).
///         Every Archive it makes shares one RENDERER. An artist's seeds are unique, so a series can't hold two
///         N° 058s, and `archiveOf(artist, seed)` finds a piece by its number.
contract ArchiveFactory {
    error SeedTaken();

    address public immutable POOL;
    address public immutable RENDERER;
    address[] public archives;
    /// @notice The Archive an artist made with a given seed (address(0) if none).
    mapping(address artist => mapping(uint32 seed => address archive)) public archiveOf;

    event ArchiveCreated(
        address indexed archive, bytes32 indexed assetId, bytes32 indexed lpPoolId, address artist, uint32 seed
    );

    constructor(address pool, address renderer) {
        POOL = pool;
        RENDERER = renderer;
    }

    /// @notice Deploy one Archive. Its address depends on (msg.sender, salt) and its full config.
    function create(
        ArchiveEdition.Config calldata c,
        string calldata name_,
        string calldata description_,
        string calldata svg_,
        bytes32 salt
    ) external returns (ArchiveEdition) {
        return _create(c, name_, description_, svg_, salt);
    }

    /// @notice Deploy several pieces of a series in one transaction: one Archive per seed, all with the same config,
    ///         name and description, each salted by its seed. Each call is bounded by the block gas limit, so a
    ///         512-piece series goes out in chunks (see test/fork for the measured cost per piece).
    function createSeries(
        ArchiveEdition.Config calldata c,
        uint32[] calldata seeds,
        string calldata name_,
        string calldata description_
    ) external returns (ArchiveEdition[] memory made) {
        made = new ArchiveEdition[](seeds.length);
        ArchiveEdition.Config memory ci = c;
        for (uint256 i; i < seeds.length; ++i) {
            ci.seed = seeds[i];
            made[i] = _create(ci, name_, description_, "", bytes32(uint256(seeds[i])));
        }
    }

    function archiveCount() external view returns (uint256) {
        return archives.length;
    }

    function _create(
        ArchiveEdition.Config memory c,
        string memory name_,
        string memory description_,
        string memory svg_,
        bytes32 salt
    ) internal returns (ArchiveEdition a) {
        if (archiveOf[msg.sender][c.seed] != address(0)) revert SeedTaken();
        a = new ArchiveEdition{salt: keccak256(abi.encode(msg.sender, salt))}(
            POOL, msg.sender, RENDERER, c, name_, description_, svg_
        );
        archives.push(address(a));
        archiveOf[msg.sender][c.seed] = address(a);
        emit ArchiveCreated(address(a), a.assetId(), c.lpPoolId, msg.sender, c.seed);
    }
}
