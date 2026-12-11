// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

interface IERC20Min {
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address who) external view returns (uint256);
}

interface IENSRegistry {
    function resolver(bytes32 node) external view returns (address);
}

interface IENSResolver {
    function addr(bytes32 node) external view returns (address);
}

/// @title  WitnessDonation — 1% of WIT, committed onchain to Tacit's founder.
///
/// @dev    STATUS: NOT DEPLOYED, AND NOT IN SCOPE FOR AUDIT YET. Written and tested, held back on purpose.
///         The 1% is currently EARMARKED inside the artist's reserve and documented in the WitnessSale
///         header instead. It stays that way until the recipient confirms where they want it, because the
///         recipient here is a name resolved through ENS and nobody has verified that `z0r0z.eth` is
///         controlled by Tacit's founder. What IS verified: github.com/z0r0z/tacit publishes the live
///         ConfidentialPool address WITNESS is registered on, and that GitHub account and the X account
///         `z0r0zzz` reference each other. The person is certain; the name is not. Deploying on that gap
///         would send 1% of supply to whoever holds an ENS name, permanently and with no way back.
///
/// @notice THE COMMITMENT. 210,000 WIT, exactly 1% of the 21,000,000 supply, belongs to whoever controls
///         the ENS name `z0r0z.eth` — the Tacit founder, whose confidential pool WITNESS is built on.
///         That sentence is not a promise in a blog post. It is this contract, and anyone can verify it by
///         reading DONEE_NAME and DONEE_NODE below and resolving the name themselves.
///
/// @dev    WHY A NAME AND NOT AN ADDRESS. Hardcoding an address would require knowing it before deploying,
///         and an address inferred from a social profile is a guess that cannot be undone once immutable.
///         Committing to the NAME instead means:
///
///           - The gift can be deployed and verified today, with nothing required from the recipient.
///           - The artist cannot redirect it. There is no setter, no owner, and no address stored that
///             anyone could point elsewhere. A settable recipient would be no commitment at all, since it
///             could simply be set to another of the artist's own wallets.
///           - It follows him. If he moves wallets, he repoints his own ENS record and claim() follows,
///             with no action from the artist and no new deploy.
///           - There is no path back to the artist. Not after a timeout, not ever. Unclaimed WIT stays
///             here permanently, which is a fine outcome; recoverable would make this a loan, not a gift.
///
///         THE ONE RISK, STATED PLAINLY. The recipient is whoever controls the name at claim time. If
///         `z0r0z.eth` were ever allowed to expire and someone else registered it, that person could claim.
///         This is inherent to naming a name rather than an address, and it is the deliberate trade for
///         not having to guess an address. The exposure is 1% of supply.
///
///         LESSONS CARRIED FROM THE IMD AUDIT OF WitnessSale (4096947):
///           - No once-only flag: claim() always sends the whole balance, so a later top-up is still
///             reachable. A flag would have stranded it (finding 6).
///           - Reverts on a zero balance instead of succeeding silently.
///           - available() and donee() read live state, so neither can go stale (finding 7).
contract WitnessDonation {
    /// @notice The canonical ENS registry. Immutable infrastructure, identical on mainnet since 2019.
    address public constant ENS_REGISTRY = 0x00000000000C2E074eC69A0dFb2997BA6C7d2e1e;

    /// @notice The committed recipient, in words, so the contract is readable without tooling.
    string public constant DONEE_NAME = "z0r0z.eth";

    /// @notice namehash("z0r0z.eth"). Verify with `cast namehash z0r0z.eth`.
    bytes32 public constant DONEE_NODE = 0xa5b4d411903b3ea236b2defe1f96e5a68505e58362e3d8d323fde0b6f8be8ad5;

    /// @notice The donated token.
    IERC20Min public immutable WIT;

    event Claimed(address indexed donee, uint256 amount);

    error BadConfig();
    error NotDonee();
    error Unresolved();
    error NothingToClaim();
    error TransferFailed();

    constructor(address wit) {
        if (wit == address(0)) revert BadConfig();
        WIT = IERC20Min(wit);
    }

    // ───────────────────────── views ─────────────────────────

    /// @notice Resolves `z0r0z.eth` to its current address. Returns address(0) if the name has no resolver
    ///         or no address record set, in which case nothing can be claimed until it does.
    function donee() public view returns (address) {
        address resolver = IENSRegistry(ENS_REGISTRY).resolver(DONEE_NODE);
        if (resolver == address(0)) return address(0);
        // A resolver that does not implement addr() must not brick the view; treat it as unresolved.
        try IENSResolver(resolver).addr(DONEE_NODE) returns (address a) {
            return a;
        } catch {
            return address(0);
        }
    }

    /// @notice WIT sitting here, unclaimed. Read live, so it is never stale.
    function available() external view returns (uint256) {
        return WIT.balanceOf(address(this));
    }

    // ───────────────────────── claim ─────────────────────────

    /// @notice Whoever currently controls `z0r0z.eth`: take it. Callable any number of times, so a later
    ///         top-up is still reachable, and callable from a smart account like any other address.
    function claim() external {
        address d = donee();
        if (d == address(0)) revert Unresolved();
        if (msg.sender != d) revert NotDonee();

        uint256 amount = WIT.balanceOf(address(this));
        if (amount == 0) revert NothingToClaim();
        if (!WIT.transfer(d, amount)) revert TransferFailed();
        emit Claimed(d, amount);
    }

    /// @dev No receive/fallback, no owner, no reclaim, no expiry. The only exit is claim(), to the name.
}
