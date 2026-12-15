// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {MerkleProofLib} from "solady/utils/MerkleProofLib.sol";

/// @title ArchivePayouts
/// @notice Pays ETH to the wallets backing an Archive series, in rounds. Each round is a fixed, fully funded list of
///         wallets and amounts (a merkle root). A wallet claims its amount once per round, for WINDOW after it opens.
/// @dev    What this contract guarantees: a round holds its whole `total` from the moment it opens; nothing can change an
///         open round or take ETH out of it except claims from its own list; and no wallet is paid twice for one round.
///         What it can't check, and leaves to the artist: who is on a list, and that the list adds up to `total` (if it
///         adds up to more, the last claims are refused). The list is made off chain from public state; `listHash` is the
///         keccak256 of the published list file, so anyone can tell that file from another. ETH a closed round leaves
///         unclaimed goes to `spare`, which leaves only through a later round, whose list the artist also chooses.
///         A list must name a wallet once: a second entry for the same wallet can never be claimed.
contract ArchivePayouts {
    error NotArtist();
    error BadRound();
    error WrongRound();
    error Underfunded();
    error NotOpen();
    error StillOpen();
    error AlreadyClaimed();
    error NotListed();
    error OverTotal();
    error NothingToClaim();
    error PayFailed();

    struct Round {
        bytes32 root; // merkle root over leafOf(wallet, amount)
        uint128 total; // the sum of the list
        uint128 paid; // claimed so far
        uint64 closesAt; // last moment to claim (exclusive)
        bool closed; // its leftover went to `spare`
    }

    struct Claim {
        uint256 round;
        uint256 amount;
        bytes32[] proof;
    }

    /// @notice How long a round can be claimed.
    uint256 public constant WINDOW = 180 days;
    /// @notice The only address that can open rounds.
    address public immutable ARTIST;

    Round[] internal _rounds;
    /// @notice Whether `wallet` has been paid for `round`.
    mapping(uint256 round => mapping(address wallet => bool)) public claimed;
    /// @notice ETH held for the next round: leftovers of closed rounds, and anything sent above a round's total.
    uint256 public spare;

    event RoundOpened(uint256 indexed round, bytes32 root, uint256 total, uint256 closesAt, bytes32 listHash, uint256 sent);
    event Claimed(uint256 indexed round, address indexed wallet, uint256 amount);
    event RoundClosed(uint256 indexed round, uint256 unclaimed);

    constructor(address artist) {
        if (artist == address(0)) revert NotArtist();
        ARTIST = artist;
    }

    /// @notice Open round number `round` (the next one), paying `total` ETH to the list under `root`, funded by the ETH sent
    ///         plus `spare`. Naming the round means a transaction sent twice by mistake opens it once.
    function openRound(uint256 round, bytes32 root, uint128 total, bytes32 listHash) external payable {
        if (msg.sender != ARTIST) revert NotArtist();
        if (round != _rounds.length) revert WrongRound();
        if (root == bytes32(0) || total == 0 || listHash == bytes32(0)) revert BadRound();
        uint256 have = spare + msg.value;
        if (have < total) revert Underfunded();
        spare = have - total;
        uint64 closesAt = uint64(block.timestamp + WINDOW);
        _rounds.push(Round({root: root, total: total, paid: 0, closesAt: closesAt, closed: false}));
        emit RoundOpened(round, root, total, closesAt, listHash, msg.value);
    }

    /// @notice Claim for `wallet` from one or more rounds. Anyone may send this; the ETH always goes to `wallet`.
    function claim(address wallet, Claim[] calldata claims) external {
        uint256 sum;
        for (uint256 i; i < claims.length; ++i) {
            Claim calldata c = claims[i];
            if (c.round >= _rounds.length) revert BadRound();
            Round storage r = _rounds[c.round];
            if (block.timestamp >= r.closesAt) revert NotOpen();
            if (claimed[c.round][wallet]) revert AlreadyClaimed();
            if (!MerkleProofLib.verifyCalldata(c.proof, r.root, leafOf(wallet, c.amount))) revert NotListed();
            uint256 paid = r.paid + c.amount;
            if (paid > r.total) revert OverTotal(); // a list that adds up to more than its round can't touch another's ETH
            claimed[c.round][wallet] = true;
            r.paid = uint128(paid);
            sum += c.amount;
            emit Claimed(c.round, wallet, c.amount);
        }
        if (sum == 0) revert NothingToClaim();
        (bool ok,) = wallet.call{value: sum}("");
        if (!ok) revert PayFailed();
    }

    /// @notice After a round's window, move what nobody claimed to `spare`, for a later round. Anyone may call it.
    function close(uint256 round) external {
        if (round >= _rounds.length) revert BadRound();
        Round storage r = _rounds[round];
        if (block.timestamp < r.closesAt) revert StillOpen();
        if (r.closed) revert NotOpen();
        r.closed = true;
        uint256 left = r.total - r.paid;
        spare += left;
        emit RoundClosed(round, left);
    }

    /// @notice A list entry's leaf (hashed twice, so a leaf can't pass for an inner node).
    function leafOf(address wallet, uint256 amount) public pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(wallet, amount))));
    }

    function roundCount() external view returns (uint256) {
        return _rounds.length;
    }

    function rounds(uint256 round) external view returns (Round memory) {
        return _rounds[round];
    }
}
