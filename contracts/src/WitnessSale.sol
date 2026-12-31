// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {WitnessReserve} from "./WitnessReserve.sol";

interface IERC20Min {
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address who) external view returns (uint256);
}

/// @dev Witness.MINTER is immutable and is the ConfidentialPool WIT is registered in.
interface IWitnessMinterRef {
    function MINTER() external view returns (address);
}

/// @dev A ConfidentialPool generation is retired once it names a successor.
interface IPoolGeneration {
    function successor() external view returns (address);
}

/// @title  WitnessSale — the backer sale that bootstraps WIT's launch liquidity.
///
/// @notice WHY THIS EXISTS. WIT trades on a confidential constant-product pool, and on a constant-product
///         curve the price move per buy is ~(1 + buy/depth)^2. Depth is real cETH, and with a dust seed the
///         first buyer takes most of the supply (a $29 pool hands ~82% of supply to a $1,000 buy). No contract
///         or curve trick fixes that — only depth does. This sale raises that depth from backers at ONE FIXED
///         PRICE (no slippage, and nothing to gain by being earlier in the queue), and the ETH it raises
///         is paid to the artist to become the pool's cETH side. Seeding is a hand step this contract
///         cannot enforce: see WHAT THIS CONTRACT CANNOT DO below. Backers pay 2,500,000 WIT per ETH and
///         the pool is MEANT to be seeded at 2,000,000 per raised ETH, so if it is seeded as published
///         the curve OPENS 1.25x ABOVE what backers paid. That premium is the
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
///             refund in full. Without this, a raise that stalls would strand everyone's ETH forever. The
///             refund is NOT unconditional: once ANY address takes `raised` to SOFT_CAP, even in the last
///             block before FAIL_DEADLINE, the sale can no longer fail and no one can refund. See trust
///             assumption 1.
///
///         Everything below is part of this notice on purpose, so that wallets and explorers that show only
///         user documentation still show the conditions, the trust assumptions and the self-fill cost. An
///         earlier version tagged it as developer documentation, which kept all of it out of the emitted userdoc (IMD round 6
///         finding 2).
///
///         POWERS. There is no owner, no pause, no price change and no mint. Every parameter of THIS contract
///         is immutable and set at deploy: the artist cannot extend the clock, raise the cap, or change the
///         price. The one artist-set value the sale reads is RESERVE.unlockAt(), which the artist can push
///         later through WitnessReserve.extend(), only while that lock is still closed. The artist's actions
///         on this contract are exactly three, and this is the complete list:
///
///           withdraw()    after a success, once. Takes the raised ETH AND poolPairing() WIT: both sides
///                         of the pool, to be seeded by hand.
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
///           | 3,000,000 | 14.3% | reserve: locked until RESERVE.unlockAt(), releasable only to the artist|
///           |         0 |  0.0% | artist / team allocation claimable at launch                          |
///
///         NO EARMARK. An earlier version set 210,000 WIT (1%) aside for Tacit's founder, outside the lock.
///         The artist withdrew that gift on 2026-12-13; the 210,000 is part of the 3,000,000 reserve line
///         and is timelocked with it. Nothing of the seed stays unlocked in the artist's wallet.
///
///         NOTHING IS CLAIMABLE BY THE ARTIST AT LAUNCH, and the reserve is not a zero. Said plainly,
///         because the previous wording ("no artist allocation, not vested, not locked, not deferred")
///         denied exactly what the reserve is (IMD f5f3b90a finding 4):
///
///           - The reserve IS a deferred artist balance. WitnessReserve's BENEFICIARY is the artist, and
///             after 180 days release() sends any amount to that wallet with no constraint on its use.
///             "For future paired liquidity" is an intention this code does not enforce. The lock is real
///             and one-way; what it buys is 180 days, not a different owner. It is largest when the raise
///             is weakest.
///           - What the lock holds after the sweep is 3,000,000 + 4,500,000 x (3.3 - raised): 3,000,000 at
///             a full close and 13,350,000 at a 1 ETH close. That figure rests on three conditions, stated
///             here rather than assumed (IMD round 5 finding 5):
///               a. The 3,000,000 is in the sale because the DEPLOY SCRIPT sends it. funded() requires only
///                  witRequired() + maxPoolPairing(), so a sale funded by hand without the line is buyable,
///                  and its lock would hold the 4,500,000 x (3.3 - raised) term alone.
///               b. The artist calls withdraw() before RESERVE opens. If they do not, the sale stops holding
///                  the pairing back at that point and a sweep moves poolPairing() into the lock as well.
///                  The lock is open by then, pays only the artist, and cannot be closed again, so the
///                  pairing still reaches them, by release(). IMD round 6 finding 1.
///               c. The artist does not fill the remaining room from their own wallets. Each ETH they add
///                  takes 4,500,000 out of this figure: see trust assumption 1.
///           - How it gets there: the deploy funds the SALE with witRequired() + maxPoolPairing() +
///             3,000,000 = 17,850,000 in one transfer, and sweepUnsold moves everything above what buyers
///             are still owed and the pairing into RESERVE. The surplus above buyers alone is NOT the line:
///             at a full raise it is 9,600,000, of which 6,600,000 is the pairing. An earlier version
///             transferred the line straight into the lock at deploy, which stranded it for 180 days
///             whenever the raise FAILED, because recover() only returns what the sale holds (IMD round 4
///             medium).
///           - The SALE holds the pool budget, not the artist. withdraw() hands over poolPairing(), the
///             amount the raise actually called for, and the sweep locks the rest. On a 1 ETH close that is
///             2,000,000 out and 4,600,000 locked, subject to condition c. Until round 4 the whole 6,600,000
///             sat unlocked in the artist's wallet with only a view and an instruction covering the
///             remainder (IMD round 4 finding 4).
///           - The unlocked WIT the artist's wallet holds at launch is zero, which the deploy script checks
///             against the wallet's real balance after funding (it cannot see where WIT already moved out of
///             the wallet went), plus the pairing between withdraw() and the moment it is seeded into the pool.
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
///                  indistinguishable from a genuine raise. It is an allocation in all but name, and it is
///                  why the "no artist allocation" line above carries a condition. Two corrections to what
///                  this paragraph used to claim (IMD f5f3b90a finding 3): sweepUnsold CANNOT run on a
///                  failure, it reverts NotSucceeded, and the WIT returns through recover(), to the
///                  artist's wallet and UNLOCKED. And the comparison that matters is not a failure but a
///                  sub-cap success: there the unsold WIT goes to RESERVE and is locked until unlockAt(), so
///                  filling the remaining room from fresh wallets converts timelocked WIT into unlocked
///                  backer WIT, at the cost of ETH that comes straight back through withdraw(). It is not
///                  "no extra WIT"; it is the same WIT, moved out of the lock.
///                - And it moves MORE than the backer WIT. Every ETH added raises poolPairing() by
///                  2,000,000, and withdraw() pays the pairing to ARTIST, so each self-bought ETH takes
///                  4,500,000 out of the lock: 2,500,000 claimable by those wallets and 2,000,000 of pool
///                  budget into ARTIST. That 2,000,000 is meant for seeding, but it is an unlocked balance
///                  until it is seeded, and nothing on chain makes the artist seed all of it. Filling a
///                  1 ETH raise to the cap this way keeps 10,350,000 (49.3% of supply) out of a lock that
///                  would otherwise hold 13,350,000, at gas cost. IMD round 5 finding 6.
///              Blocking this on chain needs an allow-list, which this sale deliberately does not have.
///           2. PER_WALLET_CAP IS PER ADDRESS, NOT PER PERSON. `buy` accepts contract callers and the cap is
///              keyed on msg.sender, so one actor can fill the entire hard cap from throwaway addresses in a
///              single transaction. The cap stops a lazy whale, not a determined sybil. It is a spreading
///              mechanism, not a fairness guarantee.
///
///         DELIVERY. WIT is claimed after a successful close, not handed out on each buy. That way a failed
///         raise needs no claw-back: the WIT never left the contract, buyers take their ETH back, and the
///         artist recovers the unsold WIT in one call.
///
///         Claiming is not AUTOMATIC at the close. claim() reverts ClaimsNotOpen until claimsLive(), which is
///         either the artist calling openClaims() or CLAIM_GRACE (72 hours as deployed) elapsing since the
///         close, whichever comes first. The wait exists so a backer cannot claim and then found the
///         WIT/cETH pool at a ratio of their choosing before the artist seeds it. claimsOpenIn() reports
///         the remaining wait. IMD f5f3b90a finding 8.
contract WitnessSale {
    // ───────────────────────── immutable config ─────────────────────────

    /// @notice The WIT token being sold (18-decimal ERC20).
    IERC20Min public immutable WIT;
    /// @notice Receives the raised ETH and poolPairing() WIT after a successful close, the two sides the
    ///         pool is seeded with; recovers the WIT after a failure.
    address public immutable ARTIST;
    /// @notice The pool's unit scale. Amounts handed to the ConfidentialPool must be whole multiples of it.
    /// @dev _amountToValue reverts AmountNotAligned otherwise. buy() now rounds every contribution down to
    ///      this (IMD 289986b finding 9), so `raised` stays aligned; the seeding views still round down as a
    ///      second guard. IMD f5f3b90a finding 5.
    uint256 public constant POOL_UNIT = 1e10;

    /// @notice The pool WIT is registered in, read from Witness.MINTER at deploy. buy() refuses new money once
    ///         this generation is retired, so no buy can cross the milestone into a pool that can no longer
    ///         be seeded as published. IMD 289986b finding 10.
    address public immutable POOL;

    /// @notice The longest a backer can be made to wait for claims. See the constructor.
    uint256 public constant MAX_CLAIM_GRACE = 14 days;

    /// @notice The longest INITIAL lock the constructor accepts. The beneficiary can push the lock further
    ///         with WitnessReserve.extend() while it is still closed, up to MAX_EXTENSION ahead per call and
    ///         without an overall limit. IMD round 6 finding 4.
    uint256 public constant MAX_RESERVE_LOCK = 3650 days;

    /// @notice When RESERVE was set to open at deploy. The artist can push the lock's own date LATER with
    ///         WitnessReserve.extend(), never earlier, so this is the earliest it can open, not necessarily
    ///         when it does. sweepUnsold reads RESERVE's live unlockAt(), not this.
    uint256 public immutable RESERVE_UNLOCK_AT;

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
    /// @notice WIT to pair into the pool per RAISED ETH. Not informational: funded() requires the sale to
    ///         hold the whole budget at this rate (maxPoolPairing), withdraw() pays poolPairing() to the
    ///         artist out of it, and sweepUnsold holds that pairing back until the artist has it or RESERVE
    ///         opens. Seeding is still a hand step, so the figure lives here, where a backer, an explorer and
    ///         a verifier can all read it. Pair exactly poolPairing() against pairingEth() and the curve
    ///         opens where promised.
    uint256 public immutable POOL_RATE_PER_ETH;
    /// @notice The timelock THIS contract created in its constructor, and the only place sweepUnsold can
    ///         send WIT. It ends up with the reserve line, whatever the raise did not sell, and the part of
    ///         the pool budget the raise did not call for (unpairedPoolBudget).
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
    /// @notice The artist has called openClaims(), asserting the pool is seeded. The contract requires
    ///         withdraw() first, so it can rule out the provably-unseeded case, but it CANNOT verify
    ///         seeding: treat this as the artist's claim, not proof. One-way, bounded by CLAIM_GRACE.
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
    event PairingReleased(address indexed artist, uint256 wit);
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
    error NotWithdrawn();
    error NothingToClaim();
    error TransferFailed();
    error PoolRetired();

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
    /// @param reserveLock   seconds the reserve timelock this constructor DEPLOYS stays locked.
    /// @param claimGrace    seconds after the close before claims open on their own. Bounded: see below.
    /// @param poolRatePerEth WIT paired into the pool per raised ETH. Must be below witPerEth.
    constructor(
        address wit,
        address artist,
        uint256 witPerEth,
        uint256 softCap,
        uint256 hardCap,
        uint256 clock,
        uint256 failAfter,
        uint256 perWalletCap,
        uint256 reserveLock,
        uint256 claimGrace,
        uint256 poolRatePerEth
    ) {
        // Every one of these would otherwise produce a sale that cannot close correctly.
        if (wit == address(0) || artist == address(0)) revert BadConfig();
        // CLAIM_GRACE is the longest anyone can be made to wait, and the header promises the artist can
        // only bring claims FORWARD. An unbounded grace turns that inside out: at a huge value claimsLive()
        // overflows and every claim panics until the artist opens them, so the artist alone decides who is
        // paid. IMD f5f3b90a finding 10.
        if (claimGrace == 0 || claimGrace > MAX_CLAIM_GRACE) revert BadConfig();
        // The lock has to outlast the sale it belongs to, or sweepUnsold pays a lock that is already open
        // and "only to the immutable RESERVE timelock" delivers no lock at all. The upper bound mirrors
        // WitnessReserve.MAX_EXTENSION, which exists so a mistyped timestamp (180 days in milliseconds is
        // ~493 years) cannot strand the balance past any human horizon. IMD round 4.
        if (reserveLock <= failAfter + clock + claimGrace) revert BadConfig();
        if (reserveLock > MAX_RESERVE_LOCK) revert BadConfig();
        // Per-claim flooring is only exact when the rate is a whole multiple of 1e18. Otherwise the sum of
        // the per-buyer floors can fall below the single floor sweepUnsold reserves, and the difference is
        // stranded for ever because a succeeded sale has no rescue path. IMD f5f3b90a finding 13.
        if (witPerEth % 1 ether != 0) revert BadConfig();
        // The pool must be paired BELOW the sale rate, or the curve opens at or under backer entry and the
        // premium this whole design exists for is gone.
        if (poolRatePerEth == 0 || poolRatePerEth >= witPerEth) revert BadConfig();
        if (witPerEth == 0 || softCap == 0) revert BadConfig();
        if (hardCap < softCap) revert BadConfig();
        if (clock == 0 || failAfter == 0) revert BadConfig();
        // buy() rounds every contribution down to POOL_UNIT, so the caps must be whole units too or the last
        // buy could never fill them exactly.
        if (hardCap % POOL_UNIT != 0 || softCap % POOL_UNIT != 0 || perWalletCap % POOL_UNIT != 0) {
            revert BadConfig();
        }
        address pool = IWitnessMinterRef(wit).MINTER();
        if (pool == address(0)) revert BadConfig();
        POOL = pool;
        WIT = IERC20Min(wit);
        ARTIST = artist;
        WIT_PER_ETH = witPerEth;
        SOFT_CAP = softCap;
        HARD_CAP = hardCap;
        CLOCK = clock;
        FAIL_DEADLINE = block.timestamp + failAfter;
        PER_WALLET_CAP = perWalletCap;
        // Deploy the lock HERE rather than accepting an address. The old constructor took any non-zero
        // address, so an EOA, the artist, or a reserve built over a different token all deployed, and the
        // permissionless sweep would then pay the surplus out unlocked or strand it for good. Creating it
        // makes the binding provable from this contract's own creation. IMD f5f3b90a finding 2.
        RESERVE = address(new WitnessReserve(wit, artist, reserveLock));
        RESERVE_UNLOCK_AT = block.timestamp + reserveLock;
        CLAIM_GRACE = claimGrace;
        POOL_RATE_PER_ETH = poolRatePerEth;
    }

    // ───────────────────────── views ─────────────────────────

    /// @notice The most WIT this sale can ever owe BUYERS (hard cap sold at the fixed price). Holding this
    ///         is necessary for buys but not sufficient: funded() also requires the whole pool budget.
    function witRequired() public view returns (uint256) {
        return (HARD_CAP * WIT_PER_ETH) / 1 ether;
    }

    /// @notice The PRE-CLOSE buy gate: true while the contract holds everything a fully subscribed sale owes
    ///         buyers (witRequired) plus the whole pool budget (maxPoolPairing). buy() refuses until it is.
    ///         It is expected to read FALSE after a healthy close, once withdraw(), a sweep or claims have
    ///         moved WIT out, while every remaining claim is still covered. Do not read it as a solvency
    ///         check after the close (IMD round 6 finding 5). The 3,000,000 reserve line is NOT part of this;
    ///         it is here because the deploy script sends it, and a sale funded by hand without it is still
    ///         buyable.
    function funded() public view returns (bool) {
        return WIT.balanceOf(address(this)) >= witRequired() + maxPoolPairing();
    }

    /// @notice The most WIT the pool can ever need: a fully subscribed raise paired at POOL_RATE_PER_ETH.
    ///         The sale holds this alongside what it owes buyers, so only the part the raise called for
    ///         ever leaves for a wallet: withdraw() pays poolPairing() to the artist, an unlocked balance
    ///         until it is seeded, and sweepUnsold sends the rest to RESERVE. IMD round 4 finding 4, wording
    ///         corrected in round 6 finding 3.
    function maxPoolPairing() public view returns (uint256) {
        return (HARD_CAP * POOL_RATE_PER_ETH) / 1 ether;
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

    /// @notice How much WIT to pair against the raised ETH when seeding the pool, rounded DOWN to the
    ///         pool's 1e10 unit scale. Read this rather than recomputing it: a clock close lands on an
    ///         arbitrary `raised`, and getting it wrong is the one mistake no contract here can catch.
    ///         Seeding MORE only shrinks the 1.25x premium, until raised x WIT_PER_ETH, which is where the
    ///         curve opens AT backer entry; above that they are underwater. Seeding LESS overshoots the
    ///         intended price. An earlier version said any overseed put backers underwater, which is false
    ///         for everything between this figure and raised x WIT_PER_ETH (IMD round 4).
    ///
    ///         0 unless the sale has succeeded. It used to answer on a failed-and-refunded sale, where
    ///         `raised` is never lowered by refund(), so it named a pairing for a pool that must never be
    ///         seeded. Pair this against pairingEth(), NOT against the contract's ETH balance: a forced
    ///         SELFDESTRUCT transfer can raise that balance above `raised`, and withdraw() pays all of it.
    ///         IMD f5f3b90a finding 5.
    function poolPairing() public view returns (uint256) {
        if (!succeeded()) return 0;
        // Price the ALIGNED eth half, not `raised`. Dividing the unaligned raise and flooring separately
        // left the two halves slightly off POOL_RATE_PER_ETH (2,000,000.00000002 WIT per ETH on a raise
        // of 1 ETH + 12,345 wei), which seeds marginally more WIT than intended. IMD round 4.
        uint256 raw = (pairingEth() * POOL_RATE_PER_ETH) / 1 ether;
        return raw - (raw % POOL_UNIT); // the pool reverts AmountNotAligned on any non-multiple
    }

    /// @notice The ETH half of the seeding pair, aligned to the same 1e10 scale. Pairing poolPairing()
    ///         against this opens the curve at the published price; pairing it against whatever withdraw()
    ///         happened to pay does not, if anyone forced ETH in.
    function pairingEth() public view returns (uint256) {
        if (!succeeded()) return 0;
        return raised - (raised % POOL_UNIT);
    }

    /// @notice The part of the pool budget this raise did not call for: maxPoolPairing() - poolPairing().
    ///         withdraw() does not pay it to the artist. The sale holds it and sweepUnsold locks it in
    ///         RESERVE, so this is a figure, not a live balance, and it does not drop to 0 after the sweep.
    ///         0 unless the sale has succeeded. It used to describe an unlocked artist balance and a hand
    ///         step that no longer exist, and priced the unaligned `raised` where poolPairing() prices the
    ///         aligned half, so the two disagreed on an unaligned raise. IMD round 5 finding 3.
    function unpairedPoolBudget() external view returns (uint256) {
        if (!succeeded()) return 0;
        return maxPoolPairing() - poolPairing();
    }

    /// @notice The INTENDED opening price as a ratio of backer entry, in basis points: 12500 means the
    ///         curve is meant to open at 1.25x what backers paid. Not a premium in the usual sense, where
    ///         1.25x would be 2500; the old name said premium and returned this ratio, which reads as
    ///         2.25x to anyone who does not see the parenthetical.
    ///
    ///         This reads two immutables and NO pool state, so it cannot confirm the pool was actually
    ///         seeded that way; seeding is a hand step. It states the intent the deploy pinned. It also
    ///         ignores the swap fee a seller pays on the way out. IMD f5f3b90a finding 7.
    function targetOpenPriceBps() external view returns (uint256) {
        return (WIT_PER_ETH * 10000) / POOL_RATE_PER_ETH; // the constructor rejects a zero pool rate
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

    /// @notice Seconds until claims open on their own; 0 once they are live, and type(uint256).max when
    ///         they never will. While the sale is still OPEN the figure is an estimate, not a bound: it
    ///         assumes the hard cap does not fill and, before the milestone, that the milestone is crossed
    ///         in this block. A cap fill brings claims sooner; a later milestone pushes them later. IMD round
    ///         6 finding 6. It used to return CLAIM_GRACE whenever !succeeded(), so a failed sale told
    ///         refundable backers their WIT was 72 hours away for ever, and an open sale under-reported the
    ///         wait by the time left on the clock. IMD f5f3b90a finding 6.
    function claimsOpenIn() external view returns (uint256) {
        if (claimsLive()) return 0;
        if (failed()) return type(uint256).max; // raised < SOFT_CAP past the deadline is permanent
        if (!succeeded()) {
            // Still open. Both branches answer the same question, "if the cap does not fill": before the
            // milestone that is CLOCK + CLAIM_GRACE, after it the clock's remainder plus the grace.
            // Returning a bare CLAIM_GRACE before the milestone made the reported wait JUMP UP by a full
            // CLOCK the moment the raise became viable, which is backwards. IMD round 4.
            uint256 soonest = clockEnds != 0 ? clockEnds + CLAIM_GRACE : block.timestamp + CLOCK + CLAIM_GRACE;
            return soonest > block.timestamp ? soonest - block.timestamp : CLAIM_GRACE;
        }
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
        if (IPoolGeneration(POOL).successor() != address(0)) revert PoolRetired();

        uint256 room = HARD_CAP - raised;
        uint256 take = msg.value > room ? room : msg.value;

        if (PER_WALLET_CAP != 0) {
            uint256 walletRoom = PER_WALLET_CAP > contributed[msg.sender] ? PER_WALLET_CAP - contributed[msg.sender] : 0;
            if (walletRoom == 0) revert WalletCapExceeded();
            if (take > walletRoom) take = walletRoom;
        }
        // Whole pool units only (1e10 wei), so every claim (take x a whole-ether rate) is a whole number of
        // pool units and wraps without a remainder, and `raised` stays aligned. The rest is handed back
        // below. IMD 289986b finding 9.
        take -= take % POOL_UNIT;
        if (take == 0) revert ZeroValue();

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

    /// @notice Artist: bring claims forward rather than making everyone wait out CLAIM_GRACE. This is the
    ///         ONLY thing this call can do. It cannot delay claims, cannot move WIT, and cannot be undone,
    ///         so the worst an absent or hostile artist achieves is making everyone wait out the grace
    ///         period that was published before a single ETH was raised.
    ///
    ///         This contract CANNOT verify the pool was seeded; that is a hand step on a confidential AMM.
    ///         It can rule out the provably false case, so it requires withdraw() first: before that the
    ///         raised ETH is still sitting here and cannot be in any pool. Treat the ClaimsOpened event as
    ///         the artist's assertion that seeding is done, not as proof of it. IMD f5f3b90a finding 9.
    function openClaims() external {
        if (msg.sender != ARTIST) revert NotArtist();
        if (!succeeded()) revert NotSucceeded();
        if (!withdrawn) revert NotWithdrawn(); // the ETH has not left, so no pool can hold it
        if (claimsOpened) revert AlreadyDone();
        claimsOpened = true;
        emit ClaimsOpened(block.timestamp);
    }

    /// @notice Take your WIT at the fixed price, once claims are live: either the artist has opened them,
    ///         or CLAIM_GRACE has passed since the close. Reverts ClaimsNotOpen until then, which is up to
    ///         72 hours after a successful close. Call claimsOpenIn() for the wait. Before the gate existed
    ///         this notice sat above openClaims() and the compiler emitted it as that function's userdoc,
    ///         so wallets showed the artist-only call as the one that takes your WIT. IMD f5f3b90a finding 8.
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

    /// @notice If the sale failed (soft cap never reached in time), take your ETH back in full. Once ANY
    ///         address takes `raised` to SOFT_CAP the sale can no longer fail, and this reverts NotFailed for
    ///         everyone: see trust assumption 1 in the header.
    function refund() external noReentry {
        if (!failed()) revert NotFailed();
        uint256 amount = contributed[msg.sender];
        if (amount == 0) revert NothingToClaim();
        contributed[msg.sender] = 0;
        _send(msg.sender, amount);
        emit Refunded(msg.sender, amount);
    }

    /// @notice Artist: take both sides of the pool at once, after a success and only once: the contract's
    ///         whole ETH balance, and poolPairing() WIT, to be seeded as the WIT/cETH pool. The pairing is
    ///         paid in full any time before RESERVE opens. After that, a sweep may already have moved it into
    ///         the lock, which is open by then, cannot be closed again and pays only the artist, and this
    ///         pays what is left. The
    ///         whole call reverts if ARTIST cannot receive ETH. Seeding needs a client-side zk proof, so it
    ///         is the one step this contract cannot police.
    function withdraw() external noReentry {
        if (msg.sender != ARTIST) revert NotArtist();
        if (!succeeded()) revert NotSucceeded();
        if (withdrawn) revert AlreadyDone();
        withdrawn = true;
        // Hand over the WIT the pool actually needs, with the ETH it pairs against. The artist still wraps
        // and seeds by hand (a confidential LP add needs a client-side proof). Whatever the raise did not
        // call for stays here for sweepUnsold to lock; the artist only custodies more of the budget by
        // raising `raised` themselves, which is trust assumption 1.
        // Cap the pairing at what is actually here above what buyers are still owed. If the reservation
        // above has lapsed and a sweep has already taken it, withdraw() pays what remains rather than
        // reverting, and a claim can never be starved to pay it.
        uint256 stillOwed = (raised * WIT_PER_ETH) / 1 ether - witClaimed;
        uint256 heldWit = WIT.balanceOf(address(this));
        uint256 spare = heldWit > stillOwed ? heldWit - stillOwed : 0;
        uint256 pairing = poolPairing();
        if (pairing > spare) pairing = spare;
        if (pairing != 0 && !WIT.transfer(ARTIST, pairing)) revert TransferFailed();
        uint256 amount = address(this).balance;
        _send(ARTIST, amount);
        emit Withdrawn(ARTIST, amount);
        emit PairingReleased(ARTIST, pairing);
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

    /// @notice Move every WIT this sale does not owe INTO THE TIMELOCK, at any successful close, full raise
    ///         included. It always keeps what unclaimed buyers are still owed, so claims can never be
    ///         starved, and it keeps poolPairing() back for the artist until withdraw() runs or RESERVE
    ///         opens, so a sweep cannot leave the pool unseedable: after that the pairing goes into a lock
    ///         that is open and stays open, which only the artist can release from. It pays RESERVE, never the artist's
    ///         wallet: sending the surplus to an ordinary wallet is what once made the header's "timelocked"
    ///         claim false. Permissionless on purpose, since it can only ever move WIT to one immutable lock.
    function sweepUnsold() external noReentry {
        if (!succeeded()) revert NotSucceeded();
        // Only what is STILL owed, i.e. the claims not yet taken. Using the lifetime `raised` here would
        // double-count every claim already paid out and strand that much WIT permanently.
        uint256 owed = (raised * WIT_PER_ETH) / 1 ether - witClaimed;
        // Until withdraw() runs, the pairing WIT is owed to the artist for seeding: sweeping it first
        // would make the pool unseedable. The reservation cannot be permanent either, or an artist who
        // never calls withdraw() leaves it unreachable by anyone for ever.
        //
        // The boundary is RESERVE's own unlock, not CLAIM_GRACE. Lapsing at the grace was a race: it
        // ended the same second claimsLive() turned true, so a stranger's sweep landing first took the
        // pairing and a late withdraw() paid 0 WIT into a pool that then could not be seeded. Since
        // RESERVE pays the artist anyway, lapsing early never decided WHO got the pairing, only whether
        // the artist got it in time to seed. IMD round 5 medium.
        //
        // Read the lock's LIVE date, not RESERVE_UNLOCK_AT. WitnessReserve.extend() lets the beneficiary
        // push unlockAt later, and the reason lapsing here is safe at all is that a sweep into an OPEN lock
        // is the same as paying the artist. Against the immutable, an extended lock would still be closed
        // when the reservation lapsed, and a sweep would put the pairing back behind a timelock while a
        // withdraw() in that gap paid 0 WIT.
        //
        // That equivalence also needs the lock to STAY open, and until round 6 it did not: extend() was
        // accepted after unlock, so sweep-then-extend re-closed the lock over the pairing and withdraw()
        // paid 0 WIT, the reverse order paying in full. WitnessReserve.extend() now refuses once the lock
        // has opened, so an open lock is open for good and the order of sweep, extend, withdraw, release
        // and claim no longer matters. IMD round 6 finding 1.
        if (!withdrawn && block.timestamp < WitnessReserve(RESERVE).unlockAt()) owed += poolPairing();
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
