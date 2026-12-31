# deployments

`script/DeployArchive.s.sol` writes here:

- `archive-<chainid>.json` after a real broadcast (`--broadcast`)
- `archive-<chainid>.dryrun.json` after a dry run

Each lists the renderer, the factory, the artist, the configuration, and every piece's seed, address, private asset
id and ABI-encoded constructor arguments (for Etherscan verification). Forge's own receipts go to `../broadcast/`.

`script/DeployTicketMarket.s.sol` writes `ticket-market-<chainid>.json` (the market, its sale and the block).

These records are git-ignored. The mainnet addresses are in the top-level [`AUDIT.md`](../../AUDIT.md) and
[`README.md`](../../README.md).
