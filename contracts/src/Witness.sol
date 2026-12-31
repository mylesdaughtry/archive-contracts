// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ERC20} from "solady/tokens/ERC20.sol";

/// @title  Witness — WITNESS (WIT), the canonical token
/// @notice The public, capped ERC20 face of WIT. It exists so WIT can be a REGISTERED Tacit
///         asset (ConfidentialPool.registerMinted keys the registry on an ERC20 address), which
///         is what lets WIT trade on the confidential WIT/cETH AMM, be withdrawn, and pay fees.
///         WIT is the SAME asset class as cUSD (Tacit's native confidential stablecoin): a
///         pool-minted canonical asset. It just happens to be a fair-launched meme, not a
///         stablecoin.
///
///         SUPPLY — fully accounted for at deploy, no exceptions:
///         - 21,000,000 WIT hard cap. 18 decimals (Tacit's ETH_DECIMALS, required by
///           registerMinted). In the pool it trades at 8-decimal granularity (unitScale 1e10),
///           so every in-pool value fits a u64 — the Bitcoin-model unit choice.
///         - The ENTIRE 21,000,000 is preminted ONCE, in this constructor, to the deployer (the
///           WitnessCurve distributor). That is the only non-pool mint that can ever happen.
///         - After that, the sole mint/burn authority is the pool (MINTER): it burns on wrap
///           (public token -> confidential note) and mints on unwrap (note -> public token),
///           1:1 against notes. mint() is capped on CURRENT supply, and the premint already
///           equals the cap, so the pool can only ever mint back value that was previously
///           burned out. It is impossible to create a 21,000,001st WIT.
///         - There is no owner, no admin, no team mint, no hidden supply, no pause, no rescue.
///
/// @dev    Solady ERC20 brings EIP-2612 permit and the canonical Permit2 infinite allowance.
///         That is safe here: the pool never custodies its own canonical token (a pool-minted
///         asset has no escrow — mint goes to the recipient, burn pulls from the wrapper).
contract Witness is ERC20 {
    /// @notice 21,000,000 WIT at 18 decimals (= 21_000_000e8 value units * 1e10 unitScale).
    uint256 public constant CAP = 21_000_000e18;

    /// @notice The ConfidentialPool — sole mint/burn authority after the one-time premint.
    ///         registerMinted requires MINTER() == the pool. Immutable, so it binds WIT to one pool
    ///         generation: if that generation is retired, WIT cannot be re-registered on the successor
    ///         (see WitnessCurve's lifecycle note). Chosen over lineage-following to keep the mint
    ///         authority fixed and auditable.
    address public immutable MINTER;

    error NotMinter();
    error CapExceeded();
    error InvalidRecipient();

    /// @param minter    the ConfidentialPool (becomes the only mint/burn authority).
    /// @param premintTo recipient of the full 21,000,000 premint (the WitnessCurve distributor).
    constructor(address minter, address premintTo) {
        if (minter == address(0) || premintTo == address(0)) revert InvalidRecipient();
        MINTER = minter;
        _mint(premintTo, CAP); // the entire supply, once — the only non-pool mint that can ever occur
    }

    function name() public pure override returns (string memory) {
        return "WITNESS";
    }

    function symbol() public pure override returns (string memory) {
        return "WIT";
    }

    function decimals() public pure override returns (uint8) {
        return 18;
    }

    /// @dev name is a compile-time constant, so is its EIP-712 hash — return it directly.
    function _constantNameHash() internal pure override returns (bytes32) {
        return keccak256("WITNESS");
    }

    /// @notice Pool-only mint, used on unwrap (a confidential note exits to the public token).
    ///         Capped on CURRENT supply: since the premint already equals CAP, headroom exists
    ///         ONLY for value the pool previously burned on wrap. The pool can never create WIT
    ///         beyond what left it, so total WIT is permanently bounded by CAP.
    function mint(address to, uint256 amount) external {
        if (msg.sender != MINTER) revert NotMinter();
        if (to == address(0) || to == address(this)) revert InvalidRecipient();
        if (totalSupply() + amount > CAP) revert CapExceeded();
        _mint(to, amount);
    }

    /// @notice Pool-only burn, used on wrap (the wrapper's public tokens become a confidential
    ///         note). The pool may burn any holder's balance — it only ever does so for the
    ///         wrapper that called wrap, with that caller's consent.
    function burn(address from, uint256 amount) external {
        if (msg.sender != MINTER) revert NotMinter();
        _burn(from, amount);
    }
}
