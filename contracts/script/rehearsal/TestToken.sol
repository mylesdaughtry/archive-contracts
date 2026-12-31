// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ERC20} from "solady/tokens/ERC20.sol";

/// @notice Rehearsal token. 18 decimals, a fixed premint, and the pool as its only minter and burner, so it can
///         register with the confidential pool as a pool-minted asset. No value, no sale.
contract TestToken is ERC20 {
    uint256 public constant CAP = 21_000_000e18;

    address public immutable MINTER;

    error NotMinter();
    error CapExceeded();
    error InvalidRecipient();

    constructor(address minter, address premintTo) {
        if (minter == address(0) || premintTo == address(0)) revert InvalidRecipient();
        MINTER = minter;
        _mint(premintTo, CAP);
    }

    function name() public pure override returns (string memory) {
        return "Test";
    }

    function symbol() public pure override returns (string memory) {
        return "TEST";
    }

    function decimals() public pure override returns (uint8) {
        return 18;
    }

    function _constantNameHash() internal pure override returns (bytes32) {
        return keccak256("Test");
    }

    function mint(address to, uint256 amount) external {
        if (msg.sender != MINTER) revert NotMinter();
        if (to == address(0) || to == address(this)) revert InvalidRecipient();
        if (totalSupply() + amount > CAP) revert CapExceeded();
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external {
        if (msg.sender != MINTER) revert NotMinter();
        _burn(from, amount);
    }
}
