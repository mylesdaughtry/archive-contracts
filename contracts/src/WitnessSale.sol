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
///         PRICE (no slippage, and nothing to gain by being earlier in the queue), and the ETH it raises
///         becomes the pool's cETH side. Backers pay 2,500,000 WIT per ETH while the pool is seeded at
///         2,000,000 per raised ETH, so the curve OPENS 1.25x ABOVE what backers paid. That premium is the
///         reward for funding a pool that did not exist yet, and it is funded from the artist's reserve,
///         not from the pool, so the public float is untouched by it.
///
///         WHAT THE PREMIUM IS NOT. It is a mark, not an exit guarantee. Backers collectively hold 1.25x as
///         much WIT as the pool's WIT side, so if they all sell into the pool the price falls below their
///         entry well before the last of them is out. Being up 1.25x at open is true of the quoted price,
///         not of everyone's realisable exit.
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
/// @dev    POWERS. There is no owner, no pause, no price change and no mint. Every parameter is immutable and
///         set at deploy: the artist cannot extend the clock, raise the cap, or change the price. The artist
///         actions are exactly three, and this is the complete list:
///
///           withdraw()    after a success, once. Takes the raised ETH, to be paired into the pool.
///           recover()     after a FAILURE only. Takes the WIT back, when the sale owes it to nobody.
///           openClaims()  after a success. Opens claims early, and can only ever bring them FORWARD.
///
///         sweepUnsold() is NOT an artist power: it is permissionless, and it can only move WIT to the
///         immutable RESERVE timelock. An earlier version of this header listed two actions and omitted the
///         sweep while it paid the artist's own wallet, which made the "no artist allocation" claim below
///         untrue for any raise that closed under the cap.
///
///         WHAT THIS CONTRACT CANNOT DO — READ THIS. It cannot seed the pool for you. A confidential LP add
///         requires a zk proof, which is generated client-side; no contract can produce one. So after a
///         successful close the artist withdraws the ETH and seeds the pool by hand through the Tacit client.
///         That step is a trust assumption this contract cannot remove, and buyers should price it in. What the
///         contract DOES guarantee: a fixed price, a hard cap, a bounded window, and a full refund if the raise
///         never reaches the soft cap.
///
///         WHERE THE 21,000,000 GOES, at a fully subscribed 3.3 ETH raise:
///
///           | 8,250,000 | 39.3% | backers, through this sale at 2,500,000 per ETH                        |
///           | 6,600,000 | 31.4% | paired into the pool at 2,000,000 per raised ETH (the public float)    |
///           | 3,150,000 | 15.0% | backing-weighted airdrop to Archive holders, dripped at FDV milestones |
///           |   210,000 |  1.0% | EARMARKED for Tacit's founder, who built the rail WITNESS runs on     |
///           | 2,790,000 | 13.3% | reserve, to be timelocked, for future paired liquidity                 |
///           |         0 |  0.0% | artist / team allocation                                              |
///
///         THE 1% EARMARK. 210,000 WIT is set aside for Tacit's founder, who built the ConfidentialPool
///         (0x000000000Ed1eabD231Be41d93b719056F7febFC) that WITNESS trades on, published at
///         github.com/z0r0z/tacit. It is a gift for the rail, not a fee, not owed, and not requested. As of this deploy it is UNSENT and
///         held OUTSIDE the reserve, in the artist's wallet, precisely so it can still move: no recipient
///         address has been confirmed by the recipient, and this project does not hardcode an address
///         inferred from a social profile. Keeping it inside the timelock would mean it could only ever
///         reach the artist, and only after the unlock date, which is not a gift to anyone else. The cost
///         of that choice, stated plainly: this 210,000 is NOT timelocked and is an unlocked balance until
///         it is sent. It is a stated intention backed by nothing but this paragraph.
///
///         THERE IS NO ARTIST ALLOCATION. Not vested, not locked, not deferred. Zero. The reserve line is
///         swept into a WitnessReserve timelock by sweepUnsold, which no one can redirect, plus the 210,000
///         earmark and the WIT being paired into the pool, both of which pass through the artist's wallet
///         to do their job.
///
///         The honest exception: see trust assumption 1. If the artist buys through their own wallets they
///         hold backer WIT like any other backer, unlocked, and nothing on chain distinguishes that from a
///         subscribed raise. "No artist allocation" is true of the contract's design and conditional on the
///         artist not buying their own sale.
///
///         TWO MORE TRUST ASSUMPTIONS, stated because the guarantees above are not unconditional (IMD
///         4096947, findings 4 and 5):
///
///           1. THE REFUND IS NOT UNCONDITIONAL. `raised` counts ETH from any address, and `withdraw` pays
///              the whole balance to ARTIST. So the artist can cross SOFT_CAP from their own fresh wallets
///              at gas-only cost: their ETH returns to them through `withdraw`, while crossing the cap
///              permanently disables `failed()` and removes every outside backer's refund. Three things
///              this means that are easy to miss:
///                - The cost is only the SHORTFALL, not the soft cap, and it can be paid in the last block
///                  before FAIL_DEADLINE, when no backer can react because there is no exit while open.
///                - ANYONE can do it, not just the artist. A third party who wants the raise to go through
///                  pays the gap and takes every other backer's refund away with it.
///                - Those wallets also CLAIM. They hold backer WIT, unlocked, and on chain this is
///                  indistinguishable from a genuine raise. It is no extra WIT for the artist, since the
///                  same WIT would return through sweepUnsold on a failure, but it is an allocation in all
///                  but name and it is why the "no artist allocation" line above carries a condition.
///              Blocking this on chain needs an allow-list, which this sale deliberately does not have.
///           2. PER_WALLET_CAP IS PER ADDRESS, NOT PER PERSON. `buy` accepts contract callers and the cap is
///              keyed on msg.sender, so one actor can fill the entire hard cap from throwaway addresses in a
///              single transaction. The cap stops a lazy whale, not a determined sybil. It is a spreading
///              mechanism, not a fairness guarantee.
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
    /// @notice Max a single ADDRESS may contribute. 0 = no cap. This spreads the raise across more wallets;
    ///         it does NOT stop one actor using many addresses (see trust assumption 2 in the header).
    uint256 public immutable PER_WALLET_CAP;
    /// @notice WIT to pair into the pool per RAISED ETH. The sale never spends this: it is informational,
    ///         published here because seeding is a hand-entered step and was the launch's one number that
    ///         lived nowhere checkable. A comment in a script cannot be read by a backer, an explorer or a
    ///         verifier; an immutable can. Pair exactly poolPairing() and the curve opens where promised.
    uint256 public immutable POOL_RATE_PER_ETH;
    /// @notice Where sweepUnsold sends the surplus: a WitnessReserve timelock, NOT the artist's wallet.
    ///         Without this the "the artist's only WIT is timelocked" claim in the header is simply false,
    ///         because a sub-cap close returns the unsold WIT unlocked and spendable at once.
    address public immutable RESERVE;
    /// @notice How long after the sale closes claims open on their own, if the artist has not opened them.
    ///         Claims must NOT open the instant the sale closes: the artist still has to withdraw, wrap and
    ///         seed the pool by hand, and a backer holding public WIT before that can first-fund a WIT/cETH
    ///         pool at any ratio they like and set the opening price themselves. The grace is the backstop
    ///         that stops this becoming a power: the artist can only ever bring claims FORWARD, never delay
    ///         them past this, so nobody's WIT can be held hostage.
    uint256 public immutable CLAIM_GRACE;

    // ───────────────────────── state ─────────────────────────

    /// @notice When the hard cap filled, or 0 if it never did. Needed because a cap close has no other
    ///         timestamp: the clock may still be running, so clockEnds is not when the sale actually ended.
    uint256 public cappedAt;
    /// @notice The artist has seeded the pool and opened claims early. One-way, and bounded by CLAIM_GRACE.
    bool public claimsOpened;

    /// @notice Total ETH contributed (never exceeds HARD_CAP).
    uint256 public raised;
    /// @notice When the clock expires. Zero until the soft cap is first crossed.
    uint256 public clockEnds;
    /// @notice The artist has taken the raise (only possible once, only after success).
    bool public withdrawn;
    /// @notice WIT already paid out by claim(). sweepUnsold() must subtract this from what is still owed:
    ///         claimed WIT has already LEFT the balance, so counting it as owed again would reserve it twice
    ///         and strand it forever (there is no rescue path after a success). IMD 4096947 finding 1.
    uint256 public witClaimed;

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
    event Swept(address indexed reserve, uint256 wit);
    event ClaimsOpened(uint256 at);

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
    error ClaimsNotOpen();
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
        uint256 perWalletCap,
        address reserve,
        uint256 claimGrace,
        uint256 poolRatePerEth
    ) {
        // Every one of these would otherwise produce a sale that cannot close correctly.
        if (wit == address(0) || artist == address(0)) revert BadConfig();
        if (reserve == address(0) || claimGrace == 0) revert BadConfig();
        // The pool must be paired BELOW the sale rate, or the curve opens at or under backer entry and the
        // premium this whole design exists for is gone.
        if (poolRatePerEth == 0 || poolRatePerEth >= witPerEth) revert BadConfig();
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
        RESERVE = reserve;
        CLAIM_GRACE = claimGrace;
        POOL_RATE_PER_ETH = poolRatePerEth;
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
        if (raised >= HARD_CAP) return 0; // the cap already closed the sale; the clock is moot
        if (clockEnds == 0 || block.timestamp >= clockEnds) return 0;
        return clockEnds - block.timestamp;
    }

    /// @notice WIT still owed to `who` if the sale succeeds. Zero once they have claimed, and zero after a
    ///         failed raise, where nothing is owed to anyone and the artist has taken the WIT back. Summing
    ///         it across buyers therefore gives the real outstanding liability in every state.
    function witOwed(address who) public view returns (uint256) {
        if (claimed[who] || failed()) return 0;
        return (contributed[who] * WIT_PER_ETH) / 1 ether;
    }

    /// @notice Exactly how much WIT to pair against the raised ETH when seeding the pool. Read this rather
    ///         than recomputing it: a clock close lands on an arbitrary `raised`, and getting it wrong is
    ///         the one mistake no contract here can catch. Seeding MORE opens the curve below what backers
    ///         paid and puts every one of them underwater; seeding less overshoots the intended price.
    function poolPairing() public view returns (uint256) {
        return (raised * POOL_RATE_PER_ETH) / 1 ether;
    }

    /// @notice The premium the curve opens at, in basis points over backer entry (12500 = 1.25x). Lets
    ///         anyone verify the published claim from chain state instead of taking the docs' word.
    function openPremiumBps() external view returns (uint256) {
        if (POOL_RATE_PER_ETH == 0) return 0;
        return (WIT_PER_ETH * 10000) / POOL_RATE_PER_ETH;
    }

    /// @notice When the sale actually ended: the moment the cap filled, or the clock expiring. 0 while open.
    function closedAt() public view returns (uint256) {
        if (!succeeded()) return 0;
        return cappedAt != 0 ? cappedAt : clockEnds;
    }

    /// @notice Whether claims are live. Not the same as succeeded(): see CLAIM_GRACE for why claiming the
    ///         instant the sale closes would let a backer set the pool's opening price before the artist can.
    function claimsLive() public view returns (bool) {
        if (!succeeded()) return false;
        return claimsOpened || block.timestamp >= closedAt() + CLAIM_GRACE;
    }

    /// @notice Seconds until claims open on their own, 0 once they are live.
    function claimsOpenIn() external view returns (uint256) {
        if (claimsLive()) return 0;
        if (!succeeded()) return CLAIM_GRACE;
        uint256 at = closedAt() + CLAIM_GRACE;
        return at > block.timestamp ? at - block.timestamp : 0;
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

        if (cappedAt == 0 && raised >= HARD_CAP) cappedAt = block.timestamp; // the sale ended here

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
    /// @notice Artist: the pool is seeded, so let backers claim now rather than waiting out CLAIM_GRACE.
    ///         This is the ONLY thing this call can do. It cannot delay claims, cannot move WIT, and cannot
    ///         be undone, so the worst an absent or hostile artist achieves is making everyone wait out the
    ///         grace period that was published before a single ETH was raised.
    function openClaims() external {
        if (msg.sender != ARTIST) revert NotArtist();
        if (!succeeded()) revert NotSucceeded();
        if (claimsOpened) revert AlreadyDone();
        claimsOpened = true;
        emit ClaimsOpened(block.timestamp);
    }

    function claim() external noReentry {
        if (!claimsLive()) revert ClaimsNotOpen();
        if (claimed[msg.sender]) revert AlreadyDone();
        uint256 amount = witOwed(msg.sender);
        if (amount == 0) revert NothingToClaim();
        claimed[msg.sender] = true;
        witClaimed += amount; // so sweepUnsold does not reserve this WIT a second time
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
    function recover() external noReentry {
        if (msg.sender != ARTIST) revert NotArtist();
        if (!failed()) revert NotFailed();
        uint256 amount = WIT.balanceOf(address(this));
        // No once-only flag: recover always sends the whole balance to the immutable ARTIST and a failed
        // sale owes WIT to nobody, so repeating it is harmless. A flag would instead strand any WIT that
        // arrived after the first call, since there is no other exit from a failed sale. IMD finding 6.
        if (amount == 0) revert NothingToClaim();
        if (!WIT.transfer(ARTIST, amount)) revert TransferFailed();
        emit Recovered(ARTIST, amount);
    }

    /// @notice Sweep the WIT left over because the sale closed below the hard cap, INTO THE TIMELOCK. Only
    ///         after success, and only the surplus above what every buyer is still owed, so claims can never
    ///         be starved. It pays RESERVE, never the artist's wallet: the weaker the raise the larger this
    ///         surplus is, and sending it to an ordinary wallet is what made the header's "timelocked" claim
    ///         false. Permissionless on purpose, since it can only ever move WIT to one immutable lock.
    function sweepUnsold() external noReentry {
        if (!succeeded()) revert NotSucceeded();
        // Only what is STILL owed, i.e. the claims not yet taken. Using the lifetime `raised` here would
        // double-count every claim already paid out and strand that much WIT permanently.
        uint256 owed = (raised * WIT_PER_ETH) / 1 ether - witClaimed;
        uint256 held = WIT.balanceOf(address(this));
        if (held <= owed) revert NothingToClaim();
        uint256 surplus = held - owed; // every unclaimed buyer stays fully covered
        if (!WIT.transfer(RESERVE, surplus)) revert TransferFailed();
        emit Swept(RESERVE, surplus);
    }

    function _send(address to, uint256 amount) private {
        (bool ok,) = payable(to).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }
}
