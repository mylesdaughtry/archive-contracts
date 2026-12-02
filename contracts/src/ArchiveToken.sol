// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ERC20} from "solady/tokens/ERC20.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

interface IUniswapV2RouterLike {
    function factory() external view returns (address);
    function WETH() external view returns (address);
    function swapExactTokensForETHSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external;
}

interface IUniswapV2FactoryLike {
    function getPair(address tokenA, address tokenB) external view returns (address pair);
    function createPair(address tokenA, address tokenB) external returns (address pair);
}

interface IUniswapV2PairLike {
    function mint(address to) external returns (uint256 liquidity);
    function totalSupply() external view returns (uint256);
}

interface IWETHLike {
    function deposit() external payable;
    function transfer(address to, uint256 value) external returns (bool);
}

/// @title ArchiveToken (ARCHV)
/// @notice The series' public ERC-20. Every backed Archive mints it for its collector, in the same transaction as the
///         piece, and it trades on one Uniswap V2 pool (ARCHV/WETH, created with the token) once the artist launches.
///
///         - **Who gets it.** The wallet that submitted the mint (the ticket holder). Later owners of the piece get
///           nothing: the token is a mint reward, not a claim on the piece.
///         - **How much.** `PER_MINIMUM` for a piece backed at its minimum, more in proportion to extra backing,
///           counting up to `MAX_SHARES` LP shares (so "back 100 ETH, take the tokens, redeem" earns no more).
///         - **The reserve.** For every token a collector gets, `RESERVE_BPS / 10,000` more is minted to `RESERVE` (the
///           artist), to pair with ETH when the pool opens.
///
///         **Trading tax.** Only trades with `PAIR` are taxed: a transfer out of it is a buy, into it a sell. Wallet
///         transfers are never taxed. The rate depends only on the time since `launch()`:
///           - sells: 90% in the first minute, 10 points less each minute after, 10% from minute 8 until 24 hours;
///           - buys: 20% in the first minute, 10% from minute 1 until 24 hours;
///           - both: 4% from 24 hours on, for good.
///         Every tax splits the same way, as 1.5 / 2.25 / 0.25 of 4: 37.5% to ARCHV holders as ETH, 56.25% burned at
///         once, 6.25% to the team as ETH. The ETH shares are sold for ETH in small batches on later sells.
///
///         **ETH to holders.** Each ARCHV holder earns ETH in proportion to their balance and takes it with `claim()`.
///         ETH for holders (from the tax, or anyone's `distribute`) is queued and shared out over the balances held at
///         the first token movement or claim in a later block, before that movement: a balance held only within one
///         block (a flash loan, a sandwich) never earns. The pool and this contract don't earn; burned tokens are gone.
///
///         **Before launch** nothing can trade: only the owner (or an address it exempts) can move tokens into or out
///         of the pool, to add the first liquidity (`seedLiquidity`, in one call). The owner launches once; it can exempt addresses from the tax
///         (never the pool), and can renounce after launch. There is no other mint path and no way to change the
///         rates, the split or the pool.
contract ArchiveToken is ERC20 {
    error OnlySale();
    error BadConfig();
    error NotOwner();
    error AlreadyLaunched();
    error NotLaunched();
    error NotRouter();
    error NothingToClaim();
    error EthTransferFailed();
    error ZeroAddress();
    error NotSeeded();

    event Rewarded(address indexed minter, uint256 shares, uint256 amount, uint256 reserve);
    event Launched(uint256 at);
    event Taxed(address indexed from, address indexed to, uint256 amount, uint256 tax, uint256 burned);
    event SwappedForEth(uint256 tokens, uint256 eth, uint256 toHolders, uint256 toTeam);
    event Queued(address indexed by, uint256 eth);
    event Distributed(uint256 eth, uint256 eligibleSupply);
    event Claimed(address indexed holder, uint256 eth);
    event TeamPaid(address indexed team, uint256 eth);
    event TaxExemptSet(address indexed account, bool exempt);
    event OwnershipRenounced(address indexed previousOwner);

    // ───────────── the schedule (basis points) ─────────────

    uint256 public constant SELL_START_BPS = 9_000;
    uint256 public constant BUY_START_BPS = 2_000;
    /// @notice How far the launch rates fall each minute, and where they stop until LAUNCH_WINDOW ends.
    uint256 public constant STEP_BPS = 1_000;
    uint256 public constant WINDOW_BPS = 1_000;
    uint256 public constant LAUNCH_WINDOW = 1 days;
    /// @notice The rate for buys and sells from the end of LAUNCH_WINDOW on.
    uint256 public constant FINAL_BPS = 400;

    // ───────────── the split of every tax (basis points of the tax) ─────────────

    uint256 public constant HOLDERS_SHARE = 3_750; // 1.5 of 4
    uint256 public constant BURN_SHARE = 5_625; // 2.25 of 4
    uint256 public constant TEAM_SHARE = 625; // 0.25 of 4

    uint256 internal constant MAGNITUDE = 2 ** 128;
    /// @notice ETH for holders waits while fewer than this many tokens can earn it: a tiny eligible supply would make
    ///         the per-token share huge (and, pushed far enough, overflow the accounting).
    uint256 public constant MIN_ELIGIBLE = 1e18;

    /// @notice The series' sale: the only caller of `reward`, once per minted piece.
    address public immutable SALE;
    /// @notice Where the liquidity reserve goes (the artist).
    address public immutable RESERVE;
    /// @notice Where the team's ETH goes.
    address public immutable TEAM;
    /// @notice Uniswap V2 router, its WETH, and the ARCHV/WETH pair created with this token (all 0 = no trading).
    address public immutable ROUTER;
    address public immutable WETH;
    address public immutable PAIR;
    /// @notice Tokens (18 decimals) for a piece backed at exactly its minimum.
    uint256 public immutable PER_MINIMUM;
    /// @notice Backing above this many LP shares earns no more tokens.
    uint256 public immutable MAX_SHARES;
    /// @notice Extra minted to RESERVE per reward, in basis points of the collector's amount (2,500 = 25%).
    uint256 public immutable RESERVE_BPS;

    /// @notice Launches trading and sets tax exemptions; starts as RESERVE (the artist). 0 once renounced.
    address public owner;
    /// @notice When trading opened (0 = not yet).
    uint256 public launchedAt;
    mapping(address => bool) public taxExempt;

    /// @notice ETH owed to the team, paid out by `payTeam()`.
    uint256 public teamOwed;
    /// @notice ETH for holders not shared out yet, and the block it last grew in: it's shared over the balances held at
    ///         the first token movement or claim in a later block (and once at least MIN_ELIGIBLE tokens can earn it).
    uint256 public pendingEth;
    uint256 public pendingBlock;
    /// @notice All ETH ever handed to holders, and what each holder has taken.
    uint256 public totalDistributed;
    mapping(address => uint256) public claimed;

    uint256 internal _magPerShare;
    mapping(address => int256) internal _corrections;
    bool internal _swapping;
    uint256 internal _lastSwapBlock;

    string internal _name;
    string internal _symbol;

    constructor(
        string memory name_,
        string memory symbol_,
        address sale,
        address reserve,
        address team,
        address router,
        uint256 perMinimum,
        uint256 maxShares,
        uint256 reserveBps
    ) {
        if (
            sale == address(0) || reserve == address(0) || team == address(0) || perMinimum == 0 || maxShares == 0
                || reserveBps > 10_000
        ) revert BadConfig();
        _name = name_;
        _symbol = symbol_;
        SALE = sale;
        RESERVE = reserve;
        TEAM = team;
        PER_MINIMUM = perMinimum;
        MAX_SHARES = maxShares;
        RESERVE_BPS = reserveBps;
        owner = reserve;
        address weth;
        address pair;
        if (router != address(0)) {
            weth = IUniswapV2RouterLike(router).WETH();
            IUniswapV2FactoryLike f = IUniswapV2FactoryLike(IUniswapV2RouterLike(router).factory());
            // The pair's address is predictable, so anyone can create it first: adopt it rather than revert. A pair made
            // early holds no ARCHV (nothing moves into it before launch but the owner's seed) and gives its maker nothing.
            try f.getPair(address(this), weth) returns (address existing) {
                pair = existing;
            } catch {}
            if (pair == address(0)) pair = f.createPair(address(this), weth);
        }
        ROUTER = router;
        WETH = weth;
        PAIR = pair;
    }

    function name() public view override returns (string memory) {
        return _name;
    }

    function symbol() public view override returns (string memory) {
        return _symbol;
    }

    // ───────────── minting (the sale) ─────────────

    /// @notice What a piece backed with `shares` LP shares mints, when its minimum is `minShares`: the collector's
    ///         amount and the reserve's.
    function quote(uint256 shares, uint256 minShares) public view returns (uint256 amount, uint256 reserve) {
        uint256 counted = shares < MAX_SHARES ? shares : MAX_SHARES;
        amount = PER_MINIMUM * counted / minShares;
        reserve = amount * RESERVE_BPS / 10_000;
    }

    /// @notice Called by the sale when a piece is minted with `shares` of backing (its minimum is `minShares`).
    function reward(address minter, uint256 shares, uint256 minShares) external {
        if (msg.sender != SALE) revert OnlySale();
        _shareOut();
        (uint256 amount, uint256 extra) = quote(shares, minShares);
        _mint(minter, amount);
        if (extra != 0) _mint(RESERVE, extra);
        emit Rewarded(minter, shares, amount, extra);
    }

    // ───────────── trading ─────────────

    /// @notice The tax on a trade right now, in basis points: `sell` = into the pool, else out of it.
    function taxBps(bool sell) public view returns (uint256) {
        uint256 at = launchedAt;
        if (at == 0) return 0;
        uint256 elapsed = block.timestamp - at;
        if (elapsed >= LAUNCH_WINDOW) return FINAL_BPS;
        uint256 start = sell ? SELL_START_BPS : BUY_START_BPS;
        uint256 drop = (elapsed / 60) * STEP_BPS;
        return drop + WINDOW_BPS >= start ? WINDOW_BPS : start - drop;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        _spendAllowance(from, msg.sender, amount);
        _move(from, to, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) internal {
        if (to == address(0)) revert ZeroAddress(); // a balance at address(0) would earn ETH nobody can claim
        _shareOut(); // before any balance moves: queued ETH goes to who held before this block
        address pair = PAIR;
        bool buy = from == pair;
        bool sell = to == pair;
        if (pair != address(0) && (buy || sell) && !_swapping && from != address(this)) {
            bool exempt = taxExempt[from] || taxExempt[to];
            if (launchedAt == 0) {
                // Nothing trades before launch: only the owner (or an exempt address) seeds or pulls liquidity.
                if (!exempt && from != owner && to != owner) revert NotLaunched();
            } else if (!exempt) {
                if (sell) _swapBack(amount);
                uint256 tax = amount * taxBps(sell) / 10_000;
                if (tax != 0) {
                    uint256 burned = tax * BURN_SHARE / 10_000;
                    _burn(from, burned);
                    _transfer(from, address(this), tax - burned);
                    amount -= tax;
                    emit Taxed(from, to, amount + tax, tax, burned);
                }
            }
        }
        _transfer(from, to, amount);
    }

    /// @dev Sells the holders' and team's tokens for ETH, in batches of at most 0.2% of supply once 0.01% has built up,
    ///      so no single sell moves the price much: at most one batch a block, and only on a sell of at least 0.01% of
    ///      supply (so a 0-token "sell" can't force batches). A failed swap never blocks the trade that triggered it, and
    ///      doesn't use up the block's batch (a sell made inside the pair's own swap, where the pool is locked, can't
    ///      keep the next sell in that block from running it). `_swapping` keeps the swap from re-entering.
    function _swapBack(uint256 sellAmount) internal {
        uint256 threshold = totalSupply() / 10_000;
        uint256 pending = balanceOf(address(this));
        if (threshold == 0 || sellAmount < threshold || pending < threshold || _lastSwapBlock == block.number) return;
        uint256 amount = pending < threshold * 20 ? pending : threshold * 20;
        _swapping = true;
        _approve(address(this), ROUTER, amount);
        address[] memory path = new address[](2);
        path[0] = address(this);
        path[1] = WETH;
        uint256 before = address(this).balance;
        try IUniswapV2RouterLike(ROUTER)
            .swapExactTokensForETHSupportingFeeOnTransferTokens(amount, 0, path, address(this), block.timestamp) {
            _lastSwapBlock = block.number;
            uint256 eth = address(this).balance - before;
            uint256 team = eth * TEAM_SHARE / (HOLDERS_SHARE + TEAM_SHARE);
            teamOwed += team;
            _queue(eth - team);
            emit SwappedForEth(amount, eth, eth - team, team);
        } catch {
            _approve(address(this), ROUTER, 0);
        }
        _swapping = false;
    }

    /// @notice Only the router, during this contract's own swap, pays ETH in this way (ETH sent here any other way would
    ///      be booked nowhere); anyone can add ETH for holders with `distribute`.
    receive() external payable {
        if (msg.sender != ROUTER || !_swapping) revert NotRouter();
    }

    // ───────────── ETH to holders ─────────────

    /// @notice Hand `msg.value` to ARCHV holders, in proportion to their balances (shared out from the next block on).
    function distribute() external payable {
        _shareOut();
        _queue(msg.value);
    }

    /// @notice ARCHV that earns ETH: everything except the pool's and this contract's.
    function eligibleSupply() public view returns (uint256) {
        return totalSupply() - balanceOf(PAIR) - balanceOf(address(this));
    }

    /// @notice ETH `holder` can take now (counting queued ETH that would be shared out by a claim now).
    function claimable(address holder) public view returns (uint256) {
        if (_excluded(holder)) return 0;
        uint256 mag = _magPerShare;
        if (_due()) mag += pendingEth * MAGNITUDE / eligibleSupply();
        int256 earned = SafeCastLib.toInt256(mag * balanceOf(holder)) + _corrections[holder];
        return SafeCastLib.toUint256(earned) / MAGNITUDE - claimed[holder];
    }

    function claim() external returns (uint256 eth) {
        _shareOut();
        eth = claimable(msg.sender);
        if (eth == 0) revert NothingToClaim();
        claimed[msg.sender] += eth;
        emit Claimed(msg.sender, eth);
        (bool ok,) = msg.sender.call{value: eth}("");
        if (!ok) revert EthTransferFailed();
    }

    /// @notice Send the team its ETH. Anyone may call it; it always goes to TEAM.
    function payTeam() external {
        uint256 eth = teamOwed;
        teamOwed = 0;
        emit TeamPaid(TEAM, eth);
        (bool ok,) = TEAM.call{value: eth}("");
        if (!ok) revert EthTransferFailed();
    }

    function _queue(uint256 eth) internal {
        if (eth == 0) return;
        pendingEth += eth;
        pendingBlock = block.number;
        emit Queued(msg.sender, eth);
    }

    /// @dev Queued ETH can be shared out: it was queued in an earlier block, and enough tokens can earn it.
    function _due() internal view returns (bool) {
        return pendingEth != 0 && block.number > pendingBlock && eligibleSupply() >= MIN_ELIGIBLE;
    }

    /// @dev Shares queued ETH out over today's balances. Called before any balance moves (and before a claim), so it
    ///      goes to whoever held through the end of an earlier block. While too few tokens can earn it, the wait restarts
    ///      at this block, so ETH can't be shared out later in the same block over balances that arrived in it.
    function _shareOut() internal {
        if (pendingEth != 0 && block.number > pendingBlock && eligibleSupply() < MIN_ELIGIBLE) {
            pendingBlock = block.number;
            return;
        }
        if (!_due()) return;
        uint256 eth = pendingEth;
        uint256 supply = eligibleSupply();
        pendingEth = 0;
        _magPerShare += eth * MAGNITUDE / supply;
        totalDistributed += eth;
        emit Distributed(eth, supply);
    }

    function _excluded(address a) internal view returns (bool) {
        return a == PAIR || a == address(this);
    }

    /// @dev Keeps each holder's earnings fixed across balance changes: tokens arriving don't bring past ETH with them,
    ///      and tokens leaving don't take earned ETH away.
    function _afterTokenTransfer(address from, address to, uint256 amount) internal override {
        uint256 mag = _magPerShare;
        if (mag == 0) return;
        int256 c = SafeCastLib.toInt256(mag * amount);
        if (from != address(0) && !_excluded(from)) _corrections[from] += c;
        if (to != address(0) && !_excluded(to)) _corrections[to] -= c;
    }

    // ───────────── the owner (the artist) ─────────────

    /// @notice Add the first liquidity before launch, in one call: `tokens` ARCHV from the owner and `msg.value` ETH (as
    ///         WETH) go into the pool, and the pool mints its LP tokens to the owner. Atomic, so nobody can take the LP
    ///         in between, and it works even if someone left WETH in the pool and synced (which blocks the router's
    ///         addLiquidityETH on an empty pool).
    function seedLiquidity(uint256 tokens) external payable returns (uint256 liquidity) {
        if (msg.sender != owner) revert NotOwner();
        if (launchedAt != 0) revert AlreadyLaunched();
        if (PAIR == address(0) || tokens == 0 || msg.value == 0) revert BadConfig();
        _move(msg.sender, PAIR, tokens);
        IWETHLike(WETH).deposit{value: msg.value}();
        if (!IWETHLike(WETH).transfer(PAIR, msg.value)) revert EthTransferFailed();
        liquidity = IUniswapV2PairLike(PAIR).mint(msg.sender);
    }

    /// @notice Open trading. Once, and only after the first liquidity is in (seedLiquidity, which works only before
    ///         launch); the tax schedule counts from now.
    function launch() external {
        if (msg.sender != owner) revert NotOwner();
        if (launchedAt != 0) revert AlreadyLaunched();
        if (PAIR == address(0)) revert BadConfig();
        if (!_seeded()) revert NotSeeded();
        launchedAt = block.timestamp;
        emit Launched(block.timestamp);
    }

    /// @notice Exempt an address from the tax (e.g. a community liquidity pot adding to the pool). Never the pool.
    function setTaxExempt(address account, bool exempt) external {
        if (msg.sender != owner) revert NotOwner();
        if (account == PAIR || account == address(0)) revert BadConfig();
        taxExempt[account] = exempt;
        emit TaxExemptSet(account, exempt);
    }

    /// @dev The pool holds ARCHV and has minted LP tokens. (A stand-in pair without totalSupply, as in unit tests, is
    ///      judged by the ARCHV alone; Uniswap V2 pairs always have it.)
    function _seeded() internal view returns (bool) {
        if (balanceOf(PAIR) == 0) return false;
        try IUniswapV2PairLike(PAIR).totalSupply() returns (uint256 lp) {
            return lp != 0;
        } catch {
            return true;
        }
    }

    /// @notice Give up the owner's powers for good. Only after launch, so trading can't be left unopened.
    function renounceOwnership() external {
        if (msg.sender != owner) revert NotOwner();
        if (launchedAt == 0) revert NotLaunched();
        owner = address(0);
        emit OwnershipRenounced(msg.sender);
    }
}
