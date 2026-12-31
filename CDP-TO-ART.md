# Art instead of a loan

[Tacit](https://github.com/z0r0z/tacit)'s private pool on Ethereum has a lending feature: lock collateral, receive a
stablecoin, repay it, get the collateral back. That is a CDP (a collateralized debt position).

Archive uses the same feature to issue art. You lock collateral, and what you receive is an artwork. "Repaying the loan"
means giving the artwork back, which releases the collateral. Tacit needed no change for this, and no permission. It has
been live on Ethereum mainnet since December 2, 2026 as a series of 512 pieces.

This page explains how it works and how to do it with your own work. The code is MIT licensed.

## The idea

Tacit's pool doesn't decide who may borrow. It asks a **controller**: any contract that answers four calls. The pool gives
each controller its own private asset, and the controller can only accept a request or refuse it by reverting.

```
asset id = keccak256("tacit-cdp-debt-v1" ‖ controller address)
```

For a loan, that asset is the debt. If the controller only ever allows one unit of it to exist, the asset is a 1-of-1.

| The pool calls | In a loan | Here ([`ShieldedEdition.sol`](contracts/src/ShieldedEdition.sol)) |
|---|---|---|
| `onCdpMint` | Is there enough collateral for this much stablecoin? | Is there a unit left, and is the backing enough? |
| `onCdpClose` | The debt is repaid with interest | The artwork is burned, no interest, the backing is released |
| `onCdpLiquidate` | The collateral fell in price, so seize it | Always refused. No price is ever read |
| `onCdpTopup` | Add collateral to stay safe | Always refused. The backing is fixed at mint |

The core of it is this small:

```solidity
function onCdpMint(CdpLeg[] calldata legs, uint256 units, bytes32 positionLeaf, uint256) external onlyPool {
    if (totalMinted + units > MAX_SUPPLY) revert SoldOut();
    if (legs.length != 1 || legs[0].asset != COLLATERAL_ASSET) revert BadCollateral();
    if (legs[0].value < COLLATERAL_PER_UNIT * units) revert BadCollateral();
    totalMinted += units;
}
```

That is a sketch. Use the real contract, which also handles the cases under "If you write your own controller".

## What happens to one piece

1. **Deploy.** One contract per artwork. The image and its details are stored in the contract (`svg()`, `tokenURI()`).
2. **Deposit.** The collector sends ETH to the pool with `wrap`. The pool holds it. The artwork's contract never does.
3. **Mint.** One proof (`OP_WRAP_CDP_MINT`) turns that deposit into a position and creates one private note: the artwork.
4. **Hold, send, sell.** The artwork is an ordinary note in the pool. These use Tacit's own transfer, trade and gift
   operations, and the artwork's contract isn't called.
5. **Redeem.** One proof (`OP_CDP_CLOSE`) burns the artwork and returns the backing as a private note.

**Public:** the contract, the art, each deposit and its amount, each mint and redeem, and the wallet that sends each
transaction. **Private:** who holds the artwork after it is transferred, and what it sold for in a private trade.

## Try it

```bash
git clone https://github.com/mylesdaughtry/archive-contracts
cd archive-contracts/contracts
forge test --match-contract ArtInsteadOfALoan -vv
```

[`ArtInsteadOfALoan.t.sol`](contracts/test/ArtInsteadOfALoan.t.sol) runs steps 1, 2, 3 and 5 for one piece backed by
0.01 ETH, on Tacit's real pool source. The mint and redeem data are the exact output of Tacit's mainnet proof program,
which was run but not proven, so the test's proof check accepts anything. [`ArchiveLifecycle.t.sol`](contracts/test/ArchiveLifecycle.t.sol)
does the same for a piece of the series and includes step 4: a private transfer, a private sale and a gift.

## Deploy your own piece

Put your SVG in `contracts/art/`, then, from `contracts/`:

```bash
# a dry run: sends nothing
NAME="Untitled" SVG=art/example.svg forge script script/DeployEdition.s.sol --fork-url <RPC> --sender <your address>

# the real thing
NAME="Untitled" SVG=art/example.svg forge script script/DeployEdition.s.sol --rpc-url <RPC> --account <keystore> --broadcast
```

| Setting | Default | |
|---|---|---|
| `NAME`, `SVG` | none | The title and the path to the image. Bytes cost gas, so keep the SVG small |
| `DESCRIPTION` | empty | |
| `SUPPLY` | `1` | How many units can ever exist. A redeemed unit can't be minted again |
| `BACKING` | `1000000` | What each unit locks. ETH has 8 decimals in the pool, so this is 0.01 ETH |
| `BACKING_ASSET` | ETH | Any asset id in the pool |
| `REDEEM_WINDOW` | `0` | Seconds a holder can redeem for. `0` is always. With any other value the backing is locked for good once it passes |
| `MINTER` | anyone | If set, only a mint sent by this wallet is accepted |

**Nothing can be changed after you deploy.** There is no owner. The example image costs about 1.3 to 1.8 million gas.
Anyone can mint an open piece as soon as it exists, and the artist is paid nothing: the ETH is the holder's backing. To
sell pieces, put a sale in front of the mint, as [`ArchiveSale.sol`](contracts/src/ArchiveSale.sol) does.

## Minting from a page

The script deploys the contract. Minting also needs a proof, which a page has to build and request.

- [`gen-art-fixtures.mjs`](contracts/tools/gen-art-fixtures.mjs) builds the mint and the redeem with Tacit's own modules.
  It is the shortest description of the data your page needs. Its keys are fixed for testing: yours must be random and
  stay on the collector's device.
- Use `wrapcdpmint`, not `cdpmint`. When we built Archive, Tacit's relay refused to prove a plain `cdpmint` unless the
  collateral was cBTC, because of a check written for its own stablecoin. It does prove `wrapcdpmint`. The relay is a
  shared service with daily limits.
- Set the relay fee to 0 and have the collector send the transaction. A fee would be taken out of the one unit, and the
  pool can't pay fees in an artwork anyway.

## If you write your own controller

- **Only the pool may call the hooks.** Check `msg.sender` in all four.
- **Refuse position ids 1 and 2.** They are signals for other uses of the same call (farm receipts and surplus draws).
- **Count what was ever minted,** not what is outstanding, or a redeemed 1-of-1 can be minted again.
- **Be careful what you refuse in `onCdpClose`.** If it can revert forever, the backing is stuck forever.
- **The pool doesn't tell you who receives a mint.** You can only look at `tx.origin`, the wallet that sent it. That rules
  out minting on someone's behalf.

`ShieldedEdition` handles these, and leaves three places to add your own rules: `_afterMint`, `_beforeRedeem` and
`_afterRedeem`. [`ArchiveEdition.sol`](contracts/src/ArchiveEdition.sol) uses them to back each piece with liquidity
instead of ETH and to draw more of the art as that liquidity earns fees.

## Limits to know first

- **It is not an ERC-721.** The artwork can't leave the pool, so marketplaces and most wallets won't show it.
- **Redeeming takes two secrets:** the artwork's note and the position key made at mint. A seller has to pass on the
  position key, or the buyer owns the art but can't get the backing out.
- **Lost keys can't be recovered,** by the artist or by anyone else.
- **It depends on Tacit:** its pool, its proof program, and its relay unless you make your own proofs.
- **The example is not audited.** What was reviewed for the live series is in [AUDIT.md](AUDIT.md).
