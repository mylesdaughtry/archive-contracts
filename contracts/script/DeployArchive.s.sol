// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Script, console2} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {ArchiveEdition} from "../src/ArchiveEdition.sol";
import {ArchiveFactory} from "../src/ArchiveFactory.sol";
import {ArchiveRenderer} from "../src/ArchiveRenderer.sol";
import {ArchiveSale} from "../src/ArchiveSale.sol";
import {ArchiveToken} from "../src/ArchiveToken.sol";
import {ArchiveBoard} from "../src/ArchiveBoard.sol";
import {LibString} from "solady/utils/LibString.sol";

interface IPoolReader {
    function pools(bytes32 poolId)
        external
        view
        returns (bool init, bytes32 assetA, bytes32 assetB, uint256 reserveA, uint256 reserveB, uint32 feeBps, uint256 totalShares);
}

/// @title DeployArchive
/// @notice Deploys the Archive series: one shared ArchiveRenderer, one ArchiveFactory, the ArchiveSale (the paid, random
///         mint), then pieces N° FIRST_SEED–LAST_SEED (default 001–512) with `createSeries`, CHUNK pieces per
///         transaction. Every piece is gated by the sale. The sale starts closed: set PRICE (wei) here or later with
///         setPrice, then open it with `cast send <sale> "setOpen(bool)" true` from the artist's wallet.
///         With USE_TOKEN (default on), it also deploys the series' ArchiveToken and links it to the sale before any
///         piece can be minted: every mint then mints the collector's tokens (TOKEN_* settings below). The token makes
///         its Uniswap V2 ARCHV/WETH pool when it's deployed (TOKEN_ROUTER, mainnet's V2 router by default); trading
///         opens only when the artist calls `launch()` on it, after adding the first liquidity.
///         With USE_BOARD (default on), it also deploys the series' ArchiveBoard, the public notice board where holders
///         list pieces and buyers bid (it holds nothing and can't affect the sale or the pieces).
///
///         - The renderer and factory go to CREATE2 addresses (salt SALT), so every piece's address and private asset id
///           are known before anything is sent.
///         - It resumes: pieces that already exist for the broadcasting artist are skipped, and an already-deployed
///           renderer/factory is reused. Rerun the same command after a failed or partial run.
///         - EIP-7825 (Fusaka) caps a transaction at 2^24 gas, and forge sends each transaction with its gas estimate
///           padded by GAS_ESTIMATE_MULTIPLIER (forge's --gas-estimate-multiplier, default 130%). The node's estimate is
///           itself ~12.5% above the gas a chunk uses (measured: 14.74M used → 21.56M sent), so the gas limit sent is
///           ~1.46× the gas used. A piece uses ~2.1M gas, so at the default a chunk is at most 5 pieces (6 with
///           --gas-estimate-multiplier 100). The script measures every chunk in simulation and stops if it would not fit.
///         - SHARES_PER_PIECE and BPS_PER_FILE are fixed forever once a piece is deployed, so they have no defaults.
///
///         Dry run (simulates against live state, sends nothing):
///           SHARES_PER_PIECE=… BPS_PER_FILE=… forge script script/DeployArchive.s.sol --fork-url <RPC> --sender <artist>
///         Deploy (Sepolia first: POOL and LP_POOL_ID are required off mainnet):
///           SHARES_PER_PIECE=… BPS_PER_FILE=… forge script script/DeployArchive.s.sol --rpc-url <RPC> --account <keystore> --broadcast
///
///         Writes deployments/archive-<chainid>.json (or .dryrun.json without --broadcast): every piece's seed, address,
///         asset id and constructor arguments (for verification).
contract DeployArchive is Script {
    // Live mainnet (Tacit @ 71237ff, contracts/deployments/1.json).
    address internal constant MAINNET_POOL = 0x000000000Ed1eabD231Be41d93b719056F7febFC;
    bytes32 internal constant MAINNET_TAC_CETH_30 = 0x248497bf6f943cd2b39a04bf5841056c58dfd7ef196188cb4f0ac1fd11dc7c00;
    /// @dev Uniswap V2's Router02 on mainnet (its factory makes the token's ARCHV/WETH pair).
    address internal constant MAINNET_V2_ROUTER = 0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D;

    /// EIP-7825: no transaction may carry more than 2^24 gas.
    uint256 internal constant TX_GAS_CAP = 16_777_216;
    /// The series: N° 001–512. SERIES_SIZE overrides it for a small test series (e.g. 2 on mainnet, with its own SALT).
    uint32 internal constant DEFAULT_SERIES_SIZE = 512;

    struct Settings {
        address pool;
        bytes32 lpPoolId;
        uint256 sharesPerPiece;
        uint256 bpsPerFile;
        uint64 redeemWindow;
        uint64 minHold;
        address minter;
        string name;
        string description;
        uint32 firstSeed;
        uint32 lastSeed;
        uint256 chunk;
        uint256 chunkGasLimit;
        bytes32 salt;
        bool useSale;
        bool setPrice;
        uint256 price;
        bool setWave;
        uint256 waveCap;
        bool useToken;
        bool useBoard;
        string tokenName;
        string tokenSymbol;
        uint256 tokenPerMinimum;
        uint256 tokenMaxShares;
        uint256 tokenReserveBps;
        address tokenTeam;
        address tokenRouter;
        uint32 seriesSize;
    }

    struct Result {
        address artist;
        ArchiveRenderer renderer;
        ArchiveFactory factory;
        ArchiveSale sale;
        ArchiveToken token;
        ArchiveBoard board;
        uint256 created;
        uint256 skipped;
        uint256 transactions;
        uint256 gas;
        uint256 maxChunkGas;
    }

    function run() external returns (ArchiveFactory) {
        Settings memory s = _settings();
        _preflight(s);

        Result memory r;
        vm.startBroadcast();
        (, r.artist,) = vm.readCallers();
        // The broadcasting wallet becomes the series' artist for good (sale admin, every piece's ARTIST, the token's owner
        // and reserve). On mainnet, name it in ARTIST so a run from the wrong keystore stops before anything is sent.
        address expected = vm.envOr("ARTIST", address(0));
        if (block.chainid == 1) require(expected != address(0), "set ARTIST=<the artist wallet>: the broadcasting wallet becomes the series' artist for good");
        if (expected != address(0)) require(r.artist == expected, "the broadcasting wallet is not ARTIST: use the artist's keystore (or fix ARTIST)");
        r.renderer = _renderer(s, r);
        r.factory = _factory(s, r);
        if (s.useSale) r.sale = _sale(s, r);
        if (s.useToken) r.token = _token(s, r);
        if (s.useBoard) r.board = _board(s, r);
        _pieces(s, r);
        vm.stopBroadcast();

        _report(s, r);
        _write(s, r);
        return r.factory;
    }

    // ───────────── settings and checks ─────────────

    function _settings() internal view returns (Settings memory s) {
        bool mainnet = block.chainid == 1;
        s.pool = vm.envOr("POOL", mainnet ? MAINNET_POOL : address(0));
        s.lpPoolId = vm.envOr("LP_POOL_ID", mainnet ? MAINNET_TAC_CETH_30 : bytes32(0));
        s.sharesPerPiece = vm.envOr("SHARES_PER_PIECE", uint256(0));
        s.bpsPerFile = vm.envOr("BPS_PER_FILE", uint256(0));
        s.redeemWindow = uint64(vm.envOr("REDEEM_WINDOW", uint256(0)));
        s.minHold = uint64(vm.envOr("MIN_HOLD", uint256(1 days)));
        s.minter = vm.envOr("MINTER", address(0));
        s.name = vm.envOr("NAME", string("Archive"));
        s.description = vm.envOr("DESCRIPTION", string("Files, then volumes, then a collection."));
        s.firstSeed = uint32(vm.envOr("FIRST_SEED", uint256(1)));
        s.seriesSize = uint32(vm.envOr("SERIES_SIZE", uint256(DEFAULT_SERIES_SIZE)));
        s.lastSeed = uint32(vm.envOr("LAST_SEED", uint256(s.seriesSize)));
        s.chunk = vm.envOr("CHUNK", uint256(4));
        // The limit forge sends is ~used × 1.125 (the node's estimate) × multiplier; allow 1.15 for margin.
        s.chunkGasLimit = TX_GAS_CAP * 10_000 / (vm.envOr("GAS_ESTIMATE_MULTIPLIER", uint256(130)) * 115);
        s.salt = vm.envOr("SALT", bytes32(0));
        s.useSale = vm.envOr("USE_SALE", true);
        s.setPrice = vm.envExists("PRICE");
        s.price = vm.envOr("PRICE", uint256(0));
        s.setWave = vm.envExists("WAVE_CAP");
        s.waveCap = vm.envOr("WAVE_CAP", uint256(0));
        s.useToken = s.useSale && vm.envOr("USE_TOKEN", true);
        s.useBoard = s.useSale && vm.envOr("USE_BOARD", true);
        s.tokenName = vm.envOr("TOKEN_NAME", string("Archive"));
        s.tokenSymbol = vm.envOr("TOKEN_SYMBOL", string("ARCHV"));
        s.tokenPerMinimum = vm.envOr("TOKEN_PER_MINIMUM", uint256(10_000 ether));
        s.tokenMaxShares = vm.envOr("TOKEN_MAX_SHARES", s.sharesPerPiece * 1000); // 1,000 × the minimum (≈ 5 ETH)
        s.tokenReserveBps = vm.envOr("TOKEN_RESERVE_BPS", uint256(2_500));
        s.tokenTeam = vm.envOr("TOKEN_TEAM", address(0)); // 0 = the artist
        s.tokenRouter = vm.envOr("TOKEN_ROUTER", mainnet ? MAINNET_V2_ROUTER : address(0)); // 0 = no pool, no tax
    }

    function _preflight(Settings memory s) internal view {
        require(s.pool != address(0) && s.lpPoolId != bytes32(0), "set POOL and LP_POOL_ID (defaults exist only on mainnet)");
        require(s.pool.code.length != 0, "POOL has no code on this chain");
        (bool init,,,,,, uint256 totalShares) = IPoolReader(s.pool).pools(s.lpPoolId);
        require(init && totalShares != 0, "LP_POOL_ID is not a live pool on POOL");
        require(s.sharesPerPiece != 0, "set SHARES_PER_PIECE: the minimum LP shares behind each piece (fixed forever)");
        require(s.bpsPerFile != 0, "set BPS_PER_FILE: fee growth, in basis points, per new file (fixed forever)");
        require(s.firstSeed >= 1 && s.firstSeed <= s.lastSeed && s.lastSeed <= s.seriesSize, "seeds must be within 1..SERIES_SIZE");
        require(s.seriesSize >= 1 && s.seriesSize <= 512, "SERIES_SIZE must be 1..512");
        require(s.chunk >= 1, "CHUNK must be at least 1");
        require(
            s.redeemWindow == 0 || s.redeemWindow > s.minHold,
            "REDEEM_WINDOW must be 0 (no limit) or longer than MIN_HOLD: otherwise no piece could ever be redeemed"
        );
        require(!(s.useSale && s.minter != address(0)), "MINTER and the sale both gate minting: use one (USE_SALE=false)");
        if (s.useToken) {
            require(s.tokenMaxShares >= s.sharesPerPiece, "TOKEN_MAX_SHARES is below SHARES_PER_PIECE");
            require(s.tokenReserveBps <= 10_000 && s.tokenPerMinimum != 0, "check TOKEN_RESERVE_BPS / TOKEN_PER_MINIMUM");
            require(s.tokenRouter == address(0) || s.tokenRouter.code.length != 0, "TOKEN_ROUTER has no code on this chain");
        }
    }

    // ───────────── deployment ─────────────

    function _renderer(Settings memory s, Result memory r) internal returns (ArchiveRenderer) {
        address existing = vm.envOr("RENDERER", address(0));
        if (existing != address(0)) {
            require(existing.code.length != 0, "RENDERER has no code");
            return ArchiveRenderer(existing);
        }
        address at = vm.computeCreate2Address(s.salt, keccak256(type(ArchiveRenderer).creationCode));
        if (at.code.length == 0) {
            uint256 g = gasleft();
            ArchiveRenderer made = new ArchiveRenderer{salt: s.salt}();
            require(address(made) == at, "renderer address mismatch");
            r.gas += g - gasleft();
            r.transactions++;
        }
        return ArchiveRenderer(at);
    }

    function _factory(Settings memory s, Result memory r) internal returns (ArchiveFactory f) {
        address existing = vm.envOr("FACTORY", address(0));
        if (existing != address(0)) {
            f = ArchiveFactory(existing);
        } else {
            bytes memory init = abi.encodePacked(type(ArchiveFactory).creationCode, abi.encode(s.pool, address(r.renderer)));
            address at = vm.computeCreate2Address(s.salt, keccak256(init));
            if (at.code.length == 0) {
                uint256 g = gasleft();
                ArchiveFactory made = new ArchiveFactory{salt: s.salt}(s.pool, address(r.renderer));
                require(address(made) == at, "factory address mismatch");
                r.gas += g - gasleft();
                r.transactions++;
            }
            f = ArchiveFactory(at);
        }
        require(f.POOL() == s.pool, "factory points at another pool");
        require(f.RENDERER() == address(r.renderer), "factory uses another renderer");
    }

    /// The sale every piece points at. On a rerun it is read back from a piece that already exists, so a resumed run
    /// can never point new pieces at a second sale.
    function _sale(Settings memory s, Result memory r) internal returns (ArchiveSale sale) {
        address existing = vm.envOr("SALE", address(0));
        for (uint32 seed = 1; existing == address(0) && seed <= s.seriesSize; ++seed) {
            address piece = r.factory.archiveOf(r.artist, seed);
            if (piece != address(0)) existing = ArchiveEdition(piece).SALE();
        }
        if (existing != address(0)) {
            sale = ArchiveSale(existing);
        } else {
            bytes memory init = abi.encodePacked(
                type(ArchiveSale).creationCode, abi.encode(address(r.factory), r.artist, s.seriesSize)
            );
            address at = vm.computeCreate2Address(s.salt, keccak256(init));
            if (at.code.length == 0) {
                uint256 g = gasleft();
                ArchiveSale made = new ArchiveSale{salt: s.salt}(address(r.factory), r.artist, s.seriesSize);
                require(address(made) == at, "sale address mismatch");
                r.gas += g - gasleft();
                r.transactions++;
            }
            sale = ArchiveSale(at);
        }
        require(address(sale.FACTORY()) == address(r.factory) && sale.ARTIST() == r.artist, "SALE belongs to another series");
        require(sale.SIZE() == s.seriesSize, "the existing sale is for another SERIES_SIZE: a test series needs its own SALT");
        // PRICE and the first wave apply only before the sale starts (closed, nothing sold), so rerunning the script
        // mid-sale never undoes a price or wave the artist changed by hand (later waves: `setWaveCap`).
        bool unstarted = !sale.open() && sale.ticketCount() == 0;
        if (unstarted && s.setPrice && sale.price() != s.price) {
            sale.setPrice(s.price);
            r.transactions++;
        }
        if (unstarted && s.setWave && sale.waveCap() != s.waveCap) {
            sale.setWaveCap(s.waveCap);
            r.transactions++;
        }
    }

    /// The series token, linked to the sale before any piece exists to be minted. On a rerun the sale's linked token is
    /// reused, so a resumed run never makes a second one.
    function _token(Settings memory s, Result memory r) internal returns (ArchiveToken t) {
        address linked = r.sale.token();
        if (linked != address(0)) return ArchiveToken(payable(linked));
        address team = s.tokenTeam == address(0) ? r.artist : s.tokenTeam;
        bytes memory init = abi.encodePacked(
            type(ArchiveToken).creationCode,
            abi.encode(
                s.tokenName, s.tokenSymbol, address(r.sale), r.artist, team, s.tokenRouter, s.tokenPerMinimum,
                s.tokenMaxShares, s.tokenReserveBps
            )
        );
        address at = vm.computeCreate2Address(s.salt, keccak256(init));
        if (at.code.length == 0) {
            uint256 g = gasleft();
            ArchiveToken made = new ArchiveToken{salt: s.salt}(
                s.tokenName, s.tokenSymbol, address(r.sale), r.artist, team, s.tokenRouter, s.tokenPerMinimum,
                s.tokenMaxShares, s.tokenReserveBps
            );
            require(address(made) == at, "token address mismatch");
            r.gas += g - gasleft();
            r.transactions++;
        }
        t = ArchiveToken(payable(at));
        require(r.sale.mintedCount() == 0, "the sale already has mints: a token can only be linked before the first");
        uint256 g2 = gasleft();
        r.sale.setToken(at);
        r.gas += g2 - gasleft();
        r.transactions++;
    }

    /// The series' notice board (where holders list pieces and buyers bid), at a CREATE2 address; reused on a rerun. It
    /// holds nothing and can't affect the sale or the pieces, so it can also be added later (USE_BOARD).
    function _board(Settings memory s, Result memory r) internal returns (ArchiveBoard b) {
        bytes memory init = abi.encodePacked(type(ArchiveBoard).creationCode, abi.encode(address(r.sale)));
        address at = vm.computeCreate2Address(s.salt, keccak256(init));
        if (at.code.length == 0) {
            uint256 g = gasleft();
            ArchiveBoard made = new ArchiveBoard{salt: s.salt}(address(r.sale));
            require(address(made) == at, "board address mismatch");
            r.gas += g - gasleft();
            r.transactions++;
        }
        b = ArchiveBoard(at);
        require(b.SALE() == address(r.sale), "the board at this address is for another sale");
    }

    /// On a resumed run, pieces that already exist must have been made with these same settings: otherwise the series
    /// would mix minimums (and token amounts), and the deployments file would record the wrong constructor arguments.
    /// Every existing piece is checked, so one made another way (by hand, a test piece) stops the run too.
    function _sameSettings(Settings memory s, Result memory r) internal view {
        for (uint32 seed = 1; seed <= s.seriesSize; ++seed) {
            address a = r.factory.archiveOf(r.artist, seed);
            if (a == address(0)) continue;
            ArchiveEdition e = ArchiveEdition(a);
            require(e.COLLATERAL_PER_UNIT() == s.sharesPerPiece, "existing pieces use another SHARES_PER_PIECE: keep the first run's settings");
            require(e.BPS_PER_FILE() == s.bpsPerFile, "existing pieces use another BPS_PER_FILE: keep the first run's settings");
            require(e.REDEEM_WINDOW() == s.redeemWindow, "existing pieces use another REDEEM_WINDOW: keep the first run's settings");
            require(e.MIN_HOLD() == s.minHold, "existing pieces use another MIN_HOLD: keep the first run's settings");
            require(e.MINTER() == s.minter && e.SALE() == address(r.sale), "existing pieces use another MINTER or sale");
            require(e.LP_POOL_ID() == s.lpPoolId && e.POOL() == s.pool, "existing pieces use another pool");
            require(keccak256(bytes(e.name())) == keccak256(bytes(s.name)), "existing pieces use another NAME");
            require(keccak256(bytes(e.description())) == keccak256(bytes(s.description)), "existing pieces use another DESCRIPTION");
            require(e.MAX_SUPPLY() == 1, "an existing piece isn't a 1-of-1");
        }
    }

    function _pieces(Settings memory s, Result memory r) internal {
        _sameSettings(s, r);
        ArchiveEdition.Config memory c = _config(s, 0, address(r.sale));
        uint32[] memory todo = new uint32[](s.lastSeed - s.firstSeed + 1);
        uint256 n;
        for (uint32 seed = s.firstSeed; seed <= s.lastSeed; ++seed) {
            if (r.factory.archiveOf(r.artist, seed) == address(0)) todo[n++] = seed;
            else r.skipped++;
        }
        for (uint256 i; i < n; i += s.chunk) {
            uint256 k = n - i < s.chunk ? n - i : s.chunk;
            uint32[] memory seeds = new uint32[](k);
            for (uint256 j; j < k; ++j) seeds[j] = todo[i + j];
            uint256 g = gasleft();
            r.factory.createSeries(c, seeds, s.name, s.description);
            uint256 used = g - gasleft();
            require(used <= s.chunkGasLimit, "a chunk's padded gas limit would exceed EIP-7825's 2^24: lower CHUNK");
            if (used > r.maxChunkGas) r.maxChunkGas = used;
            r.gas += used;
            r.transactions++;
            r.created += k;
        }
    }

    function _config(Settings memory s, uint32 seed, address sale) internal pure returns (ArchiveEdition.Config memory) {
        return ArchiveEdition.Config({
            maxSupply: 1,
            sharesPerUnit: s.sharesPerPiece,
            redeemWindow: s.redeemWindow,
            minter: s.minter,
            lpPoolId: s.lpPoolId,
            bpsPerFile: s.bpsPerFile,
            maxFiles: 100,
            seed: seed,
            sale: sale,
            minHold: s.minHold
        });
    }

    // ───────────── output ─────────────

    function _report(Settings memory s, Result memory r) internal view {
        console2.log("chain id:", block.chainid);
        console2.log("artist (broadcaster):", r.artist);
        console2.log("renderer:", address(r.renderer));
        console2.log("factory:", address(r.factory));
        if (address(r.sale) != address(0)) {
            console2.log("sale:", address(r.sale));
            console2.log("  price (wei):", r.sale.price());
            console2.log("  wave cap (tickets that may be sold so far; 0 = none):", r.sale.waveCap());
            console2.log(r.sale.open() ? "  sale is open" : "  sale is closed (artist: setOpen(true))");
        }
        if (address(r.token) != address(0)) {
            console2.log("token:", address(r.token));
            console2.log(string.concat("  ", r.token.name(), " (", r.token.symbol(), "): per piece at the minimum, and backing counted up to (shares):"));
            console2.log("  ", r.token.PER_MINIMUM(), r.token.MAX_SHARES());
            console2.log("  liquidity reserve to the artist (bps of each reward):", r.token.RESERVE_BPS());
            console2.log("  Uniswap V2 pool (ARCHV/WETH), team:", r.token.PAIR(), r.token.TEAM());
            console2.log(r.token.launchedAt() == 0 ? "  trading not launched (artist: add liquidity, then launch())" : "  trading launched");
        }
        if (address(r.board) != address(0)) console2.log("board (listings and bids):", address(r.board));
        console2.log("pieces created / already there:", r.created, r.skipped);
        console2.log("transactions:", r.transactions);
        console2.log("gas (execution):", r.gas);
        console2.log("largest chunk (gas used), most allowed before padding:", r.maxChunkGas, s.chunkGasLimit);
        console2.log("cost at this block's base fee (gwei):", r.gas * block.basefee / 1 gwei);
        (uint256 a, uint256 b) = _sharesValue(s, s.sharesPerPiece);
        console2.log("SHARES_PER_PIECE:", s.sharesPerPiece);
        console2.log("  worth now (pool reserve A units, B units; 8 decimals):", a, b);
        console2.log("BPS_PER_FILE:", s.bpsPerFile);
        console2.log("REDEEM_WINDOW (s, 0 = forever) / MINTER (0 = open):", s.redeemWindow, s.minter);
        console2.log("MIN_HOLD (s a piece stays backed before it can be redeemed):", s.minHold);
    }

    function _sharesValue(Settings memory s, uint256 shares) internal view returns (uint256, uint256) {
        (,,, uint256 rA, uint256 rB,, uint256 total) = IPoolReader(s.pool).pools(s.lpPoolId);
        return (rA * shares / total, rB * shares / total);
    }

    function _write(Settings memory s, Result memory r) internal {
        bool live = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) || vm.isContext(VmSafe.ForgeContext.ScriptResume);
        string memory path = string.concat(
            "deployments/archive-", vm.toString(block.chainid), live ? ".json" : ".dryrun.json"
        );
        string memory out = string.concat(
            '{\n  "chainId": ', vm.toString(block.chainid),
            ',\n  "dryRun": ', live ? "false" : "true",
            ',\n  "note": "CREATE2 addresses, fixed before sending. broadcast/ holds the receipts for what landed; rerun to resume.",',
            '\n  "pool": "', vm.toString(s.pool),
            '",\n  "lpPoolId": "', vm.toString(s.lpPoolId),
            '",\n  "artist": "', vm.toString(r.artist),
            '",\n  "renderer": "', vm.toString(address(r.renderer)),
            '",\n  "factory": "', vm.toString(address(r.factory)),
            '",\n  "sale": "', vm.toString(address(r.sale)),
            '",\n  "token": "', vm.toString(address(r.token)),
            '",\n  "tokenPair": "', vm.toString(address(r.token) == address(0) ? address(0) : r.token.PAIR())
        );
        out = string.concat(
            out,
            '",\n  "board": "', vm.toString(address(r.board)),
            '",\n  "config": {"maxSupply": 1, "sharesPerUnit": ', vm.toString(s.sharesPerPiece),
            ', "redeemWindow": ', vm.toString(uint256(s.redeemWindow)),
            ', "minter": "', vm.toString(s.minter),
            '", "bpsPerFile": ', vm.toString(s.bpsPerFile),
            ', "maxFiles": 100, "minHold": ', vm.toString(uint256(s.minHold)), '},\n  "name": ', LibString.escapeJSON(s.name, true), ',\n  "description": ', LibString.escapeJSON(s.description, true), ',\n  "pieces": [\n'
        );
        vm.writeFile(path, out);
        // One line per piece, appended, so memory doesn't grow with the series.
        uint32 last;
        for (uint32 seed = s.firstSeed; seed <= s.lastSeed; ++seed) {
            if (r.factory.archiveOf(r.artist, seed) != address(0)) last = seed;
        }
        for (uint32 seed = s.firstSeed; seed <= s.lastSeed; ++seed) {
            address a = r.factory.archiveOf(r.artist, seed);
            if (a == address(0)) continue;
            bytes memory args =
                abi.encode(s.pool, r.artist, address(r.renderer), _config(s, seed, address(r.sale)), s.name, s.description, string(""));
            vm.writeLine(
                path,
                string.concat(
                    '    {"seed": ', vm.toString(uint256(seed)),
                    ', "address": "', vm.toString(a),
                    '", "assetId": "', vm.toString(ArchiveEdition(a).assetId()),
                    '", "constructorArgs": "', vm.toString(args), seed == last ? '"}' : '"},'
                )
            );
        }
        vm.writeLine(path, "  ]\n}");
        console2.log("wrote", path);
    }
}
