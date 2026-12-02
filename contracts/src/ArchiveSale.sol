// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

interface IArchiveFactoryView {
    function archiveOf(address artist, uint32 seed) external view returns (address);
}

interface IArchivePiece {
    function SEED() external view returns (uint32);
    function COLLATERAL_PER_UNIT() external view returns (uint256);
    function SALE() external view returns (address);
    function MINTER() external view returns (address);
    function MAX_SUPPLY() external view returns (uint64);
    function REDEEM_WINDOW() external view returns (uint64);
    function MIN_HOLD() external view returns (uint64);
    function LP_POOL_ID() external view returns (bytes32);
}

interface IArchiveTokenReward {
    function reward(address minter, uint256 shares, uint256 minShares) external;
}

/// @title ArchiveSale
/// @notice The paid, random mint for one artist's Archive series (N° 001–SIZE).
///
///         1. **Buy.** A collector pays `price` per ticket from their own wallet (not a contract: the mint is checked
///            against `tx.origin`, which a contract wallet never is). The ETH is the artist's (`withdraw`).
///         2. **Draw.** Once the block after the purchase exists, its hash picks a random number that hasn't been
///            drawn yet. The buyer can't know or choose it when buying (the builder of that block could steer it: see
///            AUDIT.md, known limits). Tickets are drawn
///            strictly in purchase order; anyone can call `draw`, every `buy` draws older pending tickets first, and
///            so does the artist's `setWaveCap`.
///         3. **Mint.** The ticket holder mints that piece through Tacit. A Tacit mint names its piece before it is
///            sent, which is why the number is drawn first. Each piece asks this contract (`mayMint`) and accepts
///            only a mint submitted by its ticket holder's own wallet (`tx.origin`).
///         Waves (optional): `waveCap` is how many tickets may be sold so far. The artist raises it wave by wave (e.g.
///         128, then 256, …) so sales never outrun the proofs Tacit's relay can make in a day; 0 = no cap.
///         4. **Token (optional).** If the artist linked an ArchiveToken before the first mint, every mint also mints
///            the collector's tokens, scaled by the piece's backing (see ArchiveToken).
///
///         The draw is a shuffle without a list: `_slot[i]` is 0 until touched, meaning "number i + 1", so the series
///         costs nothing to set up. A ticket's number is fixed the moment its deciding block exists, however late the
///         draw call comes: the hash is read from the EVM for 256 blocks, then from the EIP-2935 block-hash history
///         contract for 8191 blocks (~27 hours). Declining a number by not drawing gets nothing new. Only a ticket nobody
///         draws for over 8191 blocks loses its hash; it then gets a fixed fallback number (from the sale and the
///         ticket's place, no block hash), never a fresh random one, so waiting can't buy a re-roll. The mint page draws
///         right after each purchase, each new wave draws what's pending, and anyone can call `draw`.
contract ArchiveSale {
    error NotArtist();
    error SaleClosed();
    error WrongPayment();
    error SoldOut();
    error NotHolder();
    error UnknownTicket();
    error AlreadyMinted();
    error ZeroAddress();
    error NotPiece();
    error TokenLocked();
    error WaveSoldOut();
    error BadWaveCap();
    error BadToken();
    error NotAWallet();
    error HistoryUnavailable();
    error NotReady();

    event Bought(uint256 indexed ticket, address indexed holder, uint256 price);
    event Drawn(uint256 indexed ticket, uint32 indexed seed, address indexed holder);
    event TicketTransferred(uint256 indexed ticket, address indexed from, address indexed to);
    event TicketOffered(uint256 indexed ticket, address indexed from, address indexed to);
    event PriceSet(uint256 price);
    event OpenSet(bool open);
    event PayoutSet(address payout);
    event Withdrawn(address to, uint256 amount);
    event TokenLinked(address token);
    event WaveCapSet(uint256 cap);
    /// @notice A ticket drawn after its deciding hash had expired everywhere: it got the fixed fallback number.
    event DrawnLate(uint256 indexed ticket);
    event PieceMinted(uint32 indexed seed, address indexed minter, uint256 shares);

    struct Ticket {
        address holder;
        uint64 boughtAt; // block number of the purchase; the next block's hash draws it
        uint32 seed; // 0 until drawn
    }

    /// @notice The factory that made the series, and the artist whose pieces these are.
    IArchiveFactoryView public immutable FACTORY;
    address public immutable ARTIST;
    /// @notice Pieces in the series: N° 001 to N° SIZE.
    uint32 public immutable SIZE;

    /// @notice EIP-2935's block-hash history contract (live on mainnet since Pectra): serves the last 8191 block hashes.
    address public constant BLOCK_HISTORY = 0x0000F90827F1C53a10cb7A02335B175320002935;
    uint256 internal constant HISTORY_WINDOW = 8191;

    uint256 public price;
    bool public open;
    address public payout;
    /// @notice ETH paid in and not yet withdrawn.
    uint256 public owed;

    Ticket[] internal _tickets;
    /// @notice Tickets drawn so far (they are drawn in order, so this is also the next ticket to draw).
    uint256 public drawn;
    /// @notice ticket index + 1 holding each drawn seed (0 = not drawn yet).
    mapping(uint32 seed => uint256) public ticketOfSeed;
    mapping(uint256 => uint32) internal _slot;
    /// @notice Tickets that may be sold so far, for selling in waves (0 = no cap beyond SIZE).
    uint256 public waveCap;
    /// @notice The series' ArchiveToken (0 = none). Linked once, before the first mint.
    address public token;
    /// @notice Pieces minted so far, and which.
    uint256 public mintedCount;
    mapping(uint32 seed => bool) public mintedSeed;
    /// @notice Every piece N° 001–SIZE exists (checked once, the first time the sale opens).
    bool public complete;
    /// @notice A ticket's holder's pending offer of it (transferTicket), taken with acceptTicket (0 = none).
    mapping(uint256 ticket => address) public offeredTo;

    modifier onlyArtist() {
        if (msg.sender != ARTIST) revert NotArtist();
        _;
    }

    /// @dev Starts closed at price 0: the artist sets the price and opens it. Keeping the price out of the constructor
    ///      keeps this contract's CREATE2 address independent of it.
    constructor(address factory, address artist, uint32 size) {
        if (factory == address(0) || artist == address(0)) revert ZeroAddress();
        FACTORY = IArchiveFactoryView(factory);
        ARTIST = artist;
        SIZE = size;
        payout = artist;
    }

    // ───────────── collectors ─────────────

    /// @notice Buy `n` tickets at `price` each. Each will be drawn a random number from the block after this one.
    ///         Only a wallet's own transaction may buy: a contract wallet's ticket could never be minted (see `mayMint`).
    function buy(uint256 n) external payable returns (uint256 first) {
        if (msg.sender != tx.origin) revert NotAWallet();
        if (!open) revert SaleClosed();
        if (n == 0 || msg.value != price * n) revert WrongPayment();
        if (_tickets.length + n > SIZE) revert SoldOut();
        if (waveCap != 0 && _tickets.length + n > waveCap) revert WaveSoldOut();
        _drawReady(8);
        first = _tickets.length;
        for (uint256 i; i < n; ++i) {
            _tickets.push(Ticket({holder: msg.sender, boughtAt: uint64(block.number), seed: 0}));
            emit Bought(first + i, msg.sender, price);
        }
        owed += msg.value;
    }

    /// @notice Draw up to `max` pending tickets whose deciding block exists. Anyone may call it.
    function draw(uint256 max) external returns (uint256 count) {
        return _drawReady(max);
    }

    /// @notice Offer a ticket (drawn or not) to another wallet; it becomes theirs when they `acceptTicket` (address(0)
    ///         withdraws the offer). Two steps, because only a wallet that can send its own transactions can ever mint,
    ///         and an address with no code yet (an undeployed smart account) can't be told apart from one until it acts.
    function transferTicket(uint256 ticket, address to) external {
        if (ticket >= _tickets.length) revert UnknownTicket();
        if (to != address(0) && !_isWallet(to)) revert NotAWallet();
        Ticket storage t = _tickets[ticket];
        if (t.holder != msg.sender) revert NotHolder();
        if (t.seed != 0 && _minted(t.seed)) revert AlreadyMinted();
        offeredTo[ticket] = to;
        emit TicketOffered(ticket, msg.sender, to);
    }

    /// @notice Take a ticket offered to you, from your own wallet in your own transaction (msg.sender == tx.origin, so
    ///         you can mint it too: a plain wallet or an EIP-7702 account, never a contract).
    function acceptTicket(uint256 ticket) external {
        if (ticket >= _tickets.length) revert UnknownTicket();
        if (msg.sender != offeredTo[ticket]) revert NotHolder();
        if (msg.sender != tx.origin) revert NotAWallet();
        Ticket storage t = _tickets[ticket];
        if (t.seed != 0 && _minted(t.seed)) revert AlreadyMinted();
        address from = t.holder;
        t.holder = msg.sender;
        delete offeredTo[ticket];
        emit TicketTransferred(ticket, from, msg.sender);
    }

    // ───────────── the pieces ─────────────

    /// @notice Asked by a piece during its mint: may `minter` (the mint's tx.origin) mint the calling piece?
    ///         Only the genuine piece for a drawn seed gets a yes, and only for that ticket's holder.
    function mayMint(address minter) external view returns (bool) {
        uint32 seed = IArchivePiece(msg.sender).SEED();
        if (seed == 0 || seed > SIZE || FACTORY.archiveOf(ARTIST, seed) != msg.sender) return false;
        uint256 t = ticketOfSeed[seed];
        return t != 0 && _tickets[t - 1].holder == minter;
    }

    /// @notice Told by a piece right after `mayMint` said yes: records the mint and mints the collector's tokens.
    function onPieceMinted(address minter, uint256 shares) external {
        // Read the caller's seed without trusting it to be a piece: a wallet or any other contract gets NotPiece.
        (bool ok, bytes memory r) = msg.sender.staticcall(abi.encodeCall(IArchivePiece.SEED, ()));
        if (!ok || r.length != 32) revert NotPiece();
        uint256 raw = abi.decode(r, (uint256));
        uint32 seed = uint32(raw);
        if (raw != seed || seed == 0 || seed > SIZE || FACTORY.archiveOf(ARTIST, seed) != msg.sender) revert NotPiece();
        if (mintedSeed[seed]) revert AlreadyMinted(); // a 1-of-1 mints once; never reward twice
        mintedSeed[seed] = true;
        ++mintedCount;
        emit PieceMinted(seed, minter, shares);
        address t = token;
        if (t != address(0)) IArchiveTokenReward(t).reward(minter, shares, IArchivePiece(msg.sender).COLLATERAL_PER_UNIT());
    }

    // ───────────── the artist ─────────────

    /// @notice Link the series' token. Once, and only before the first mint, so every collector is treated the same.
    function setToken(address t) external onlyArtist {
        if (token != address(0) || mintedCount != 0) revert TokenLocked();
        if (t == address(0)) revert ZeroAddress();
        // A wrong link could never be undone and would make every mint revert, so only a token whose SALE is this sale
        // (an ArchiveToken built for it) is accepted: not a typo, an address with no code, or another series' token.
        (bool ok, bytes memory r) = t.staticcall(abi.encodeWithSignature("SALE()"));
        if (t.code.length == 0 || !ok || r.length != 32 || abi.decode(r, (address)) != address(this)) revert BadToken();
        token = t;
        emit TokenLinked(t);
    }

    /// @notice The ticket price in wei. Never 0 while the sale is open (bots would take every ticket for free).
    function setPrice(uint256 p) external onlyArtist {
        if (p == 0 && open) revert NotReady();
        price = p;
        emit PriceSet(p);
    }

    /// @notice Start or raise a wave: tickets may be sold up to `cap` in all (0 lifts the cap). Never below what's sold.
    ///         Also draws pending tickets, so the last tickets of a sold-out wave are settled by the next one.
    function setWaveCap(uint256 cap) external onlyArtist {
        if (cap != 0 && (cap < _tickets.length || cap > SIZE)) revert BadWaveCap();
        waveCap = cap;
        emit WaveCapSet(cap);
        _drawReady(64);
    }

    /// @notice Open or close the sale. It opens only with a price set and every piece deployed, wired to this sale and
    ///         made with the same settings as N° 001: a ticket must never draw a number that has no piece yet, that
    ///         doesn't ask this sale, or that differs from the rest (and a missing seed can't be deployed later with other
    ///         settings once a ticket could draw it). Checked once; pieces can't be replaced afterwards.
    function setOpen(bool o) external onlyArtist {
        if (o) {
            if (price == 0) revert NotReady();
            if (!complete) {
                bytes32 first;
                for (uint32 seed = 1; seed <= SIZE; ++seed) {
                    address piece = FACTORY.archiveOf(ARTIST, seed);
                    if (piece == address(0) || IArchivePiece(piece).SALE() != address(this)) revert NotReady();
                    bytes32 settings = _settingsOf(IArchivePiece(piece));
                    if (seed == 1) first = settings;
                    else if (settings != first) revert NotReady();
                }
                complete = true;
            }
        }
        open = o;
        emit OpenSet(o);
    }

    /// @dev What a ticket holder pays for and gets: the minimum backing (and so the token amount), the backing's pool,
    ///      the hold, the redeem window, who may mint, and one unit.
    function _settingsOf(IArchivePiece p) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                p.COLLATERAL_PER_UNIT(), p.LP_POOL_ID(), p.MIN_HOLD(), p.REDEEM_WINDOW(), p.MINTER(), p.MAX_SUPPLY()
            )
        );
    }

    function setPayout(address p) external onlyArtist {
        if (p == address(0)) revert ZeroAddress();
        payout = p;
        emit PayoutSet(p);
    }

    /// @notice Send everything owed to `payout`.
    function withdraw() external {
        uint256 amount = owed;
        owed = 0;
        (bool ok,) = payout.call{value: amount}("");
        require(ok, "payout refused ETH");
        emit Withdrawn(payout, amount);
    }

    // ───────────── views ─────────────

    function ticketCount() external view returns (uint256) {
        return _tickets.length;
    }

    function ticket(uint256 i) external view returns (address holder, uint64 boughtAt, uint32 seed, bool minted) {
        if (i >= _tickets.length) revert UnknownTicket();
        Ticket memory t = _tickets[i];
        return (t.holder, t.boughtAt, t.seed, t.seed != 0 && _minted(t.seed));
    }

    /// @notice Tickets still for sale in the current wave (the whole series if there's no wave cap).
    function waveRemaining() external view returns (uint256) {
        uint256 cap = waveCap == 0 ? SIZE : waveCap;
        return cap - _tickets.length;
    }

    /// @notice Numbers not yet sold (tickets bought but not drawn already count as sold).
    function remaining() external view returns (uint256) {
        return SIZE - _tickets.length;
    }

    /// @notice The piece contract for a seed.
    function pieceOf(uint32 seed) public view returns (address) {
        return FACTORY.archiveOf(ARTIST, seed);
    }

    // ───────────── internals ─────────────

    function _drawReady(uint256 max) internal returns (uint256 count) {
        uint256 i = drawn;
        uint256 end = _tickets.length;
        while (i < end && count < max) {
            Ticket storage t = _tickets[i];
            uint256 deciding = uint256(t.boughtAt) + 1;
            if (block.number <= deciding) break; // its deciding block doesn't exist yet
            uint256 left = SIZE - i; // numbers not yet drawn
            uint256 pick;
            bytes32 h = blockhash(deciding);
            if (h == bytes32(0)) {
                uint256 age = block.number - deciding;
                if (age <= HISTORY_WINDOW) {
                    if (BLOCK_HISTORY.code.length == 0) break; // no history on this chain: wait for the fallback
                    h = _historicHash(deciding);
                } else {
                    // Undrawn for over 8191 blocks: the hash is gone everywhere. A fixed fallback, never a fresh
                    // random number, so a holder who declined the hash's number gains no new roll by waiting.
                    pick = uint256(keccak256(abi.encode(address(this), i, "late"))) % left;
                    emit DrawnLate(i);
                }
            }
            if (h != bytes32(0)) pick = uint256(keccak256(abi.encode(h, address(this), i))) % left;
            uint32 seed = uint32(_take(pick, left));
            t.seed = seed;
            ticketOfSeed[seed] = i + 1;
            emit Drawn(i, seed, t.holder);
            ++i;
            ++count;
        }
        drawn = i;
    }

    /// @dev Fisher–Yates over 1..SIZE with lazy slots: take position `pick` of the `left` numbers still in the hat.
    function _take(uint256 pick, uint256 left) internal returns (uint256 seed) {
        uint256 last = left - 1;
        seed = _at(pick);
        if (pick != last) _slot[pick] = _at(last);
        delete _slot[last];
    }

    function _at(uint256 i) internal view returns (uint32) {
        uint32 v = _slot[i];
        return v == 0 ? uint32(i + 1) : v;
    }

    /// @dev A block hash from EIP-2935's history contract. Any failed read reverts rather than falling through to the
    ///      fallback number: otherwise a caller could starve this call of gas to pick that number instead.
    function _historicHash(uint256 n) internal view returns (bytes32 h) {
        (bool ok, bytes memory r) = BLOCK_HISTORY.staticcall(abi.encode(n));
        if (!ok || r.length != 32) revert HistoryUnavailable();
        h = abi.decode(r, (bytes32));
        if (h == bytes32(0)) revert HistoryUnavailable();
    }

    /// @dev A plain wallet: no code, or an EIP-7702 delegation (0xef0100 ‖ address), which still sends its own
    ///      transactions and so can mint.
    function _isWallet(address a) internal view returns (bool) {
        uint256 size = a.code.length;
        if (size == 0) return true;
        if (size != 23) return false;
        return bytes3(a.code) == 0xef0100;
    }

    function _minted(uint32 seed) internal view returns (bool) {
        address piece = FACTORY.archiveOf(ARTIST, seed);
        if (piece == address(0)) return false;
        (bool ok, bytes memory ret) = piece.staticcall(abi.encodeWithSignature("totalMinted()"));
        return ok && ret.length == 32 && abi.decode(ret, (uint256)) != 0;
    }
}
