// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

interface IERC20Min {
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address who) external view returns (uint256);
}

/// @title  WitnessReserve — a one-way timelock for the WIT the launch did not deploy.
///
/// @notice WHY THIS EXISTS. The backer sale sells WIT at 2,500,000 per ETH while the pool is seeded at the
///         LOWER rate of 2,000,000 per raised ETH, which is what opens the curve 1.25x above backer entry.
///         Whatever neither consumes is the remainder:
///
///             reserve = 17,850,000 - raised * (2,500,000 + 2,000,000)
///
///         That is 3,000,000 at a full 3.3 ETH close and 13,350,000 if the sale only reaches the 1 ETH
///         milestone: LARGER when the raise is weaker. An earlier version of this header assumed the pool
///         was paired at the SALE rate and published 4,650,000 and 13,850,000, neither of which matched the
///         deploy script's own assertion. Seeding "an equal amount" is the overseed the deploy script warns
///         about: it erases the premium and opens the curve at backer entry instead of above it. Either way
///         the remainder is a visible,
///         eight-figure balance in one wallet, and holders cannot tell an undeployed remainder apart from a
///         team allocation waiting to be sold. This contract removes the question: the WIT goes in, and it
///         provably cannot come out before a published date.
///
/// @dev    WHAT THE BENEFICIARY CAN AND CANNOT DO. Everything here moves in the holder-favouring direction
///         only. There is no owner, no admin, no pause, no rescue, and no way to shorten the lock:
///
///           release(amount)  only at or after unlockAt, only to BENEFICIARY, and only WIT.
///           extend(newTime)  pushes unlockAt LATER. It can never move earlier, so the published date is a
///                            worst case for holders, never a best case.
///           retire(amount)   sends WIT to a dead address at any time, even while locked. Giving up tokens
///                            early is strictly good for holders, so it needs no timelock.
///
///         BENEFICIARY is immutable: the lock cannot be reassigned to another wallet mid-flight.
///
///         WHAT THIS DOES NOT DO. `retire` is not a supply burn. Witness.burn is pool-only (the pool burns on
///         wrap), so no contract holding WIT can reduce totalSupply. Retired WIT is permanently unspendable
///         but still counted in the 21,000,000. Do not describe it as burned.
///
///         Also note the pool is WIT's MINTER and Witness.burn lets it burn any holder's balance. It could in
///         principle burn this contract's WIT. That is deflationary rather than a release, so it cannot
///         defeat the lock's purpose, but it is a property of the rail worth recording rather than hiding.
///
///         DEPOSITS. Funding is an ordinary ERC20 transfer in; this contract has no deposit function and
///         needs none. It locks whatever WIT it holds. Anyone may top it up; nobody but BENEFICIARY can ever
///         take anything out, and only after unlockAt.
contract WitnessReserve {
    /// @notice The locked token. Immutable, so no other asset can be routed through this contract.
    IERC20Min public immutable WIT;
    /// @notice The only address that can ever receive a release. Immutable: the lock cannot be reassigned.
    address public immutable BENEFICIARY;
    /// @notice A dead address. Retired WIT lands here: unspendable, though still part of totalSupply.
    address public constant GRAVE = 0x000000000000000000000000000000000000dEaD;
    /// @notice The furthest ahead extend() may push the deadline in one call, so a mistyped timestamp
    ///         cannot lock the balance past any human horizon. Repeated calls can still extend forever.
    uint256 public constant MAX_EXTENSION = 3650 days;

    /// @notice Releases are impossible before this timestamp. Can only ever be pushed later.
    uint256 public unlockAt;

    event Extended(uint256 previousUnlockAt, uint256 newUnlockAt);
    event Released(uint256 amount, uint256 remaining);
    event Retired(uint256 amount, uint256 remaining);

    error BadConfig();
    error NotBeneficiary();
    error StillLocked(uint256 unlocksAt);
    error NotLater();
    error TooFar();
    error ZeroValue();
    error TransferFailed();

    modifier onlyBeneficiary() {
        if (msg.sender != BENEFICIARY) revert NotBeneficiary();
        _;
    }

    /// @param wit         the WIT token.
    /// @param beneficiary the only address a release can ever reach.
    /// @param lockFor     seconds from deployment until the first possible release.
    constructor(address wit, address beneficiary, uint256 lockFor) {
        if (wit == address(0) || beneficiary == address(0) || lockFor == 0) revert BadConfig();
        WIT = IERC20Min(wit);
        BENEFICIARY = beneficiary;
        unlockAt = block.timestamp + lockFor;
    }

    // ───────────────────────── views ─────────────────────────

    /// @notice How much WIT this lock currently holds.
    function locked() external view returns (uint256) {
        return WIT.balanceOf(address(this));
    }

    /// @notice True once releases are permitted.
    function unlocked() public view returns (bool) {
        return block.timestamp >= unlockAt;
    }

    /// @notice Seconds remaining until the lock opens, 0 once it has.
    function timeRemaining() external view returns (uint256) {
        return unlocked() ? 0 : unlockAt - block.timestamp;
    }

    // ───────────────────────── actions ─────────────────────────

    /// @notice Move WIT out to the beneficiary. Impossible before unlockAt, for anyone, by any path.
    function release(uint256 amount) external onlyBeneficiary {
        if (!unlocked()) revert StillLocked(unlockAt);
        if (amount == 0) revert ZeroValue();
        if (!WIT.transfer(BENEFICIARY, amount)) revert TransferFailed();
        emit Released(amount, WIT.balanceOf(address(this)));
    }

    /// @notice Push the unlock date further out. One-way: a date can never be brought closer, so the
    ///         published deadline is the earliest the reserve can ever move.
    function extend(uint256 newUnlockAt) external onlyBeneficiary {
        if (newUnlockAt <= unlockAt) revert NotLater();
        // Also must be in the FUTURE. After unlock, any date between the old deadline and now satisfies
        // "later" while locking nothing: the call would emit Extended and release() would still work in the
        // same block, so anyone watching the event for a relock would be reading a lie.
        if (newUnlockAt <= block.timestamp) revert NotLater();
        // A mistyped millisecond timestamp would otherwise lock the balance for tens of thousands of years
        // with no owner, no pause and no rescue. retire() would be the only exit left.
        if (newUnlockAt > block.timestamp + MAX_EXTENSION) revert TooFar();
        emit Extended(unlockAt, newUnlockAt);
        unlockAt = newUnlockAt;
    }

    /// @notice Send WIT to a dead address, permitted even while locked because giving tokens up early can
    ///         only help holders. This does NOT reduce totalSupply: Witness.burn is pool-only.
    function retire(uint256 amount) external onlyBeneficiary {
        if (amount == 0) revert ZeroValue();
        if (!WIT.transfer(GRAVE, amount)) revert TransferFailed();
        emit Retired(amount, WIT.balanceOf(address(this)));
    }

    /// @dev No receive/fallback: this contract has no use for ETH and should never hold any.
}
