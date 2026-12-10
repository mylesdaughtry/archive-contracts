// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

interface IERC20Min {
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address who) external view returns (uint256);
}

/// @title  WitnessSale — the backer sale that bootstraps WIT's launch liquidity.
///
/// @notice WHY THIS EXISTS. WIT trades on a confidential constant-product pool, and on a constant-product
///         curve the price move per buy is ~(1 + buy/depth)^2. Depth is real cETH, and with a dust seed the
///         first buyer takes most of the supply (a $29 pool hands ~82% of supply to a $1,000 buy). No contract
///         or curve trick fixes that — only depth does. This sale raises that depth from backers at ONE FIXED
///         PRICE (no slippage, no snipe race), and the ETH it raises becomes the pool's cETH side. Buyers here
///         pay the same price the pool later opens at, so nobody is underwater at open.
///
///         SHAPE OF THE RAISE (the artist's published mechanic):
///           - SOFT_CAP (the "launch milestone"): once raised >= SOFT_CAP the launch is viable, and crossing it
///             STARTS a fixed CLOCK (24h). Before the soft cap there is no clock — the sale simply waits.
///           - HARD_CAP: the sale closes the instant it is reached (a buy that would overshoot is partially
///             filled and the excess refunded in the same call — no gas race, no overshoot).
///           - The sale therefore ends at the HARD_CAP or at CLOCK expiry, whichever comes first.
///           - FAIL_DEADLINE: if the soft cap is NEVER reached by then, the sale has failed and every buyer can
///             refund in full. Without this, a raise that stalls would strand everyone's ETH forever.
///
/// @dev    POWERS. There is no owner, no pause, no price change, no mint, no ability to take buyers' ETH except
///         after a successful close, and no ability to touch the WIT except to recover it after a failure. Every
///         parameter is immutable and set at deploy. The artist cannot extend the clock, raise the cap, or change
///         the price — the only artist actions are `withdraw` (after success) and `recover` (after failure).
///
///         WHAT THIS CONTRACT CANNOT DO — READ THIS. It cannot seed the pool for you. A confidential LP add
///         requires a zk proof, which is generated client-side; no contract can produce one. So after a
///         successful close the artist withdraws the ETH and seeds the pool by hand through the Tacit client.
///         That step is a trust assumption this contract cannot remove, and buyers should price it in. What the
///         contract DOES guarantee: a fixed price, a hard cap, a bounded window, and a full refund if the raise
///         never reaches the soft cap.
///
///         DELIVERY. WIT is claimed after a successful close, not handed out on each buy. That way a failed
///         raise needs no claw-back: the WIT never left the contract, buyers take their ETH back, and the
///         artist recovers the unsold WIT in one call.
contract WitnessSale {
    // ───────────────────────── immutable config ─────────────────────────

    /// @notice The WIT token being sold (18-decimal ERC20).
    IERC20Min public immutable WIT;
    /// @notice Receives the raised ETH after a successful close; recovers unsold WIT after a failure.
    address public immutable ARTIST;
    /// @notice Fixed price: WIT (18-dec) handed out per 1 ETH contributed. Never changes.
    uint256 public immutable WIT_PER_ETH;
    /// @notice The launch milestone. Reaching it makes the sale viable and starts the clock.
    uint256 public immutable SOFT_CAP;
    /// @notice The sale closes the moment this is reached. Overshooting buys are partially filled.
    uint256 public immutable HARD_CAP;
    /// @notice How long the sale stays open after the soft cap is first crossed.
    uint256 public immutable CLOCK;
    /// @notice If the soft cap is not reached by this timestamp the sale has failed and refunds open.
    uint256 public immutable FAIL_DEADLINE;
    /// @notice Max a single address may contribute, so one wallet cannot take the whole raise. 0 = no cap.
    uint256 public immutable PER_WALLET_CAP;

    // ───────────────────────── state ─────────────────────────

    /// @notice Total ETH contributed (never exceeds HARD_CAP).
    uint256 public raised;
    /// @notice When the clock expires. Zero until the soft cap is first crossed.
    uint256 public clockEnds;
    /// @notice The artist has taken the raise (only possible once, only after success).
    bool public withdrawn;
    /// @notice The artist has recovered the WIT (only possible once, only after failure).
    bool public recovered;

    mapping(address => uint256) public contributed;
    mapping(address => bool) public claimed;

    uint256 private _lock; // minimal reentrancy guard for the ETH-sending paths

    // ───────────────────────── events ─────────────────────────

    event Bought(address indexed buyer, uint256 weiIn, uint256 witOut, uint256 raisedAfter);
    event MilestoneReached(uint256 raised, uint256 clockEnds);
    event Claimed(address indexed buyer, uint256 wit);
    event Refunded(address indexed buyer, uint256 weiOut);
    event Withdrawn(address indexed artist, uint256 weiOut);
    event Recovered(address indexed artist, uint256 wit);

    // ───────────────────────── errors ─────────────────────────

    error BadConfig();
    error NotArtist();
    error Reentrancy();
    error SaleNotOpen();
    error Underfunded();
    error ZeroValue();
    error WalletCapExceeded();
    error NotSucceeded();
    error NotFailed();
    error AlreadyDone();
    error NothingToClaim();
    error TransferFailed();

    modifier noReentry() {
        if (_lock == 1) revert Reentrancy();
        _lock = 1;
        _;
        _lock = 0;
    }

    /// @param wit           the WIT ERC20.
    /// @param artist        withdraw/recover recipient.
    /// @param witPerEth     fixed price, WIT (18-dec) per 1 ETH.
    /// @param softCap       launch milestone (wei) — crossing it starts the clock.
    /// @param hardCap       close (wei).
    /// @param clock         seconds the sale runs after the soft cap is crossed.
    /// @param failAfter     seconds from deploy after which an un-met soft cap means refunds.
    /// @param perWalletCap  per-address contribution limit in wei (0 disables).
    constructor(
        address wit,
        address artist,
        uint256 witPerEth,
        uint256 softCap,
        uint256 hardCap,
        uint256 clock,
        uint256 failAfter,
        uint256 perWalletCap
    ) {
        // Every one of these would otherwise produce a sale that cannot close correctly.
        if (wit == address(0) || artist == address(0)) revert BadConfig();
        if (witPerEth == 0 || softCap == 0) revert BadConfig();
        if (hardCap < softCap) revert BadConfig();
        if (clock == 0 || failAfter == 0) revert BadConfig();
        WIT = IERC20Min(wit);
        ARTIST = artist;
        WIT_PER_ETH = witPerEth;
        SOFT_CAP = softCap;
        HARD_CAP = hardCap;
        CLOCK = clock;
        FAIL_DEADLINE = block.timestamp + failAfter;
        PER_WALLET_CAP = perWalletCap;
    }

    // ───────────────────────── views ─────────────────────────

    /// @notice The most WIT this sale can ever owe (hard cap sold at the fixed price). The contract must hold
    ///         at least this much before any buy is accepted, so every buyer is guaranteed a claim.
    function witRequired() public view returns (uint256) {
        return (HARD_CAP * WIT_PER_ETH) / 1 ether;
    }

    /// @notice True once the contract holds enough WIT to cover a fully subscribed sale.
    function funded() public view returns (bool) {
        return WIT.balanceOf(address(this)) >= witRequired();
    }

    /// @notice The soft cap was never reached in time: everyone refunds, the artist recovers the WIT.
    function failed() public view returns (bool) {
        return raised < SOFT_CAP && block.timestamp >= FAIL_DEADLINE;
    }

    /// @notice The raise is over and viable: the hard cap filled, or the clock ran out past the soft cap.
    function succeeded() public view returns (bool) {
        if (raised < SOFT_CAP) return false;
        return raised >= HARD_CAP || (clockEnds != 0 && block.timestamp >= clockEnds);
    }

    /// @notice Still taking money.
    function isOpen() public view returns (bool) {
        return !succeeded() && !failed();
    }

    /// @notice Seconds left on the clock, or 0 before the milestone / after expiry.
    function timeLeft() external view returns (uint256) {
        if (clockEnds == 0 || block.timestamp >= clockEnds) return 0;
        return clockEnds - block.timestamp;
    }

    /// @notice WIT owed to `who` if the sale succeeds.
    function witOwed(address who) public view returns (uint256) {
        return (contributed[who] * WIT_PER_ETH) / 1 ether;
    }

    // ───────────────────────── buy ─────────────────────────

    /// @notice Contribute ETH at the fixed price. A buy that would pass the hard cap is filled up to the cap and
    ///         the remainder returned in the same call, so the cap is never overshot and nobody needs to race.
    ///         Crossing the soft cap here starts the clock exactly once.
    function buy() external payable noReentry {
        if (!isOpen()) revert SaleNotOpen();
        if (!funded()) revert Underfunded();
        if (msg.value == 0) revert ZeroValue();

        uint256 room = HARD_CAP - raised;
        uint256 take = msg.value > room ? room : msg.value;

        if (PER_WALLET_CAP != 0) {
            uint256 walletRoom = PER_WALLET_CAP > contributed[msg.sender] ? PER_WALLET_CAP - contributed[msg.sender] : 0;
            if (walletRoom == 0) revert WalletCapExceeded();
            if (take > walletRoom) take = walletRoom;
        }

        raised += take;
        contributed[msg.sender] += take;

        // The milestone starts the clock once and only once; later buys never extend it.
        if (clockEnds == 0 && raised >= SOFT_CAP) {
            clockEnds = block.timestamp + CLOCK;
            emit MilestoneReached(raised, clockEnds);
        }

        emit Bought(msg.sender, take, (take * WIT_PER_ETH) / 1 ether, raised);

        uint256 back = msg.value - take; // effects are done; safe to hand the excess back
        if (back != 0) _send(msg.sender, back);
    }

    receive() external payable {
        revert SaleNotOpen(); // force buyers through buy(), which enforces caps and the clock
    }

    // ───────────────────────── settle ─────────────────────────

    /// @notice After a successful close, take your WIT at the fixed price.
    function claim() external noReentry {
        if (!succeeded()) revert NotSucceeded();
        if (claimed[msg.sender]) revert AlreadyDone();
        uint256 amount = witOwed(msg.sender);
        if (amount == 0) revert NothingToClaim();
        claimed[msg.sender] = true;
        if (!WIT.transfer(msg.sender, amount)) revert TransferFailed();
        emit Claimed(msg.sender, amount);
    }

    /// @notice If the sale failed (soft cap never reached in time), take your ETH back in full.
    function refund() external noReentry {
        if (!failed()) revert NotFailed();
        uint256 amount = contributed[msg.sender];
        if (amount == 0) revert NothingToClaim();
        contributed[msg.sender] = 0;
        _send(msg.sender, amount);
        emit Refunded(msg.sender, amount);
    }

    /// @notice Artist: take the raise, to be paired into the WIT/cETH pool as its cETH side. Only after success,
    ///         only once. This is the step the contract cannot police — seeding needs a client-side zk proof.
    function withdraw() external noReentry {
        if (msg.sender != ARTIST) revert NotArtist();
        if (!succeeded()) revert NotSucceeded();
        if (withdrawn) revert AlreadyDone();
        withdrawn = true;
        uint256 amount = address(this).balance;
        _send(ARTIST, amount);
        emit Withdrawn(ARTIST, amount);
    }

    /// @notice Artist: reclaim the WIT after a failed raise. Buyers' refunds are unaffected — their ETH is held
    ///         separately in `contributed` and this only moves the token.
    function recover() external {
        if (msg.sender != ARTIST) revert NotArtist();
        if (!failed()) revert NotFailed();
        if (recovered) revert AlreadyDone();
        recovered = true;
        uint256 amount = WIT.balanceOf(address(this));
        if (!WIT.transfer(ARTIST, amount)) revert TransferFailed();
        emit Recovered(ARTIST, amount);
    }

    /// @notice Artist: sweep WIT left over because the sale closed below the hard cap. Only after success, and
    ///         only the surplus above what every buyer is still owed, so claims can never be starved.
    function sweepUnsold() external {
        if (msg.sender != ARTIST) revert NotArtist();
        if (!succeeded()) revert NotSucceeded();
        uint256 owed = (raised * WIT_PER_ETH) / 1 ether;
        uint256 held = WIT.balanceOf(address(this));
        if (held <= owed) revert NothingToClaim();
        uint256 surplus = held - owed; // claims for the full `raised` stay fully covered
        if (!WIT.transfer(ARTIST, surplus)) revert TransferFailed();
        emit Recovered(ARTIST, surplus);
    }

    function _send(address to, uint256 amount) private {
        (bool ok,) = payable(to).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }
}
