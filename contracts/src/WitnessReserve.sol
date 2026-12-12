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
///         Whatever neither consumes is the remainder, and WitnessSale.sweepUnsold moves it in here:
///
///             locked = 2,790,000 + 4,500,000 x (3.3 - raised)
///
///         That is 2,790,000 at a full 3.3 ETH close and 13,140,000 at the 1 ETH milestone: LARGER when
///         the raise is weaker. The figure holds under three conditions, stated because earlier versions
///         of this header promised more than the code does (IMD round 5 finding 5):
///           - The 2,790,000 is in the sale because the DEPLOY SCRIPT sent it. The sale's funded() does not
///             require it, so a sale funded by hand without it would put only the second term in here.
///           - The artist calls withdraw() before this lock opens. If they do not, the sale stops holding
///             the pairing back at that point and a sweep moves poolPairing() in here too. The lock is
///             open by then, pays only the artist, and cannot be closed again (extend() refuses once it
///             has opened), so the pairing still reaches them, by release(). IMD round 6 finding 1.
///           - The artist does not fill the remaining room from their own wallets. Each ETH they add takes
///             4,500,000 out of this figure: see WitnessSale trust assumption 1.
///
///         TWO AMOUNTS ARE NOT IN HERE when those conditions hold, and earlier versions counted them:
///           - The 210,000 earmarked for Tacit's founder. It is held outside the lock on purpose, because
///             a locked gift could only ever reach the artist. It is unlocked until it is sent.
///           - The pairing itself: poolPairing(), which withdraw() hands to the artist to seed the pool
///             with. That is 2,000,000 at a 1 ETH close. It leaves the sale to do its job, and the
///             4,600,000 the raise did not call for is swept in here instead.
///         This header previously published 3,000,000 and 13,350,000, which counted the earmark as locked
///         and assumed a hand step had run. Neither is a balance this lock ever reaches (IMD round 4).
///
///         The remainder is otherwise a visible, eight-figure balance in one wallet, and holders cannot
///         tell an undeployed remainder apart from a team allocation waiting to be sold. What this contract
///         removes is that question, for the amounts named above as going in.
///
/// @dev    WHAT THE BENEFICIARY CAN AND CANNOT DO. Everything here moves in the holder-favouring direction
///         only. There is no owner, no admin, no pause, no rescue, and no way to shorten the lock:
///
///           release(amount)  only at or after unlockAt, only to BENEFICIARY, and only WIT.
///           extend(newTime)  pushes unlockAt LATER, and only while the lock is still closed. It can never
///                            move earlier, so the published date is a worst case for holders, never a
///                            best case. Once the lock has opened it stays open.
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
    error AlreadyUnlocked();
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

    /// @notice Push the unlock date further out, while the lock is still closed. One-way: a date can never
    ///         be brought closer, so the published deadline is the earliest the reserve can ever move. Once
    ///         the lock has opened it cannot be closed again.
    function extend(uint256 newUnlockAt) external onlyBeneficiary {
        // An OPEN lock stays open. WitnessSale stops holding the pool pairing back once this lock opens, on
        // the ground that WIT swept into an open lock is the artist's to release. Re-closing the lock after
        // such a sweep put the pairing back behind a timelock that withdraw() could no longer pay from, and
        // a permissionless sweep decides that ordering, not the artist. Refusing here makes the sale's
        // equivalence hold for good, not just at the instant of the sweep. It also covers what the old
        // "must be in the future" check was for: after unlock no date can be accepted, so nothing can emit
        // Extended while release() still works in the same block. IMD round 6 finding 1.
        if (unlocked()) revert AlreadyUnlocked();
        // Before unlock, unlockAt > block.timestamp, so "later than unlockAt" is also "in the future".
        if (newUnlockAt <= unlockAt) revert NotLater();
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
