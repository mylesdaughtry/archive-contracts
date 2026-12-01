// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ShieldedEdition} from "./ShieldedEdition.sol";

/// @title ShieldedEditionFactory
/// @notice Deploys one ShieldedEdition per artwork. Each deployment is its own private asset in Tacit's pool,
///         so a 1,000-piece collection of 1-of-1s is 1,000 deployments (one call each, or batched).
contract ShieldedEditionFactory {
    address public immutable POOL;

    event EditionCreated(
        address indexed edition, bytes32 indexed assetId, address indexed artist, uint64 maxSupply, string name
    );

    struct Params {
        uint64 maxSupply;
        bytes32 collateralAsset;
        uint256 collateralPerUnit;
        uint64 redeemWindow;
        address minter;
        string name;
        string description;
        string svg;
    }

    address[] public editions;

    constructor(address pool) {
        POOL = pool;
    }

    /// @notice Deploy an edition at a CREATE2 address, so its asset id is known before anyone mints.
    function create(Params calldata p, bytes32 salt) external returns (ShieldedEdition e) {
        e = new ShieldedEdition{salt: keccak256(abi.encode(msg.sender, salt))}(
            POOL,
            msg.sender,
            p.maxSupply,
            p.collateralAsset,
            p.collateralPerUnit,
            p.redeemWindow,
            p.minter,
            p.name,
            p.description,
            p.svg
        );
        editions.push(address(e));
        emit EditionCreated(address(e), e.assetId(), msg.sender, p.maxSupply, p.name);
    }

    function editionCount() external view returns (uint256) {
        return editions.length;
    }
}
