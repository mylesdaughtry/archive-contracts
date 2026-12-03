# Archive contracts

Archive is a series of 512 generative 1-of-1 NFTs, each held privately inside [Tacit](https://github.com/z0r0z/tacit)'s
pool on Ethereum. Each piece is its own small contract that Tacit's `ConfidentialPool` treats as a CDP controller:
minting a piece opens a position backed by TAC/cETH liquidity, and the piece is held as a private note. A paid sale
(tickets, a block-hash draw, waves) decides who may mint which piece.

**Status: live on Ethereum mainnet.** The series was deployed December 2, 2026 (sale
`0x38fb67B3cae065D1a7C284C9ccE6Bf08d2138e4a`) and the ticket market December 3
(`0xFe14F246C0277DfB0192b6Af824b30C2Cabdcd51`, from the `ticket-market` branch). Start with **[AUDIT.md](AUDIT.md)**: scope, how it works, roles, the properties
to check, known limits and how to run the tests. [`contracts/README.md`](contracts/README.md) covers the design in depth.

## Layout

| Path | What |
|---|---|
| `contracts/src/` | The contracts: `ShieldedEdition`, `ArchiveEdition`, `ArchiveSale`, `ArchiveToken`, `ArchiveFactory`, `ArchiveRenderer` |
| `contracts/script/` | `DeployArchive.s.sol` (the series deploy), its settings (`archive.env`), Etherscan verification |
| `contracts/test/` | Local tests against Tacit's real pool, plus mainnet-fork tests in `test/fork/` |
| `contracts/fixtures/` | Exact outputs of Tacit's pinned proof program used by the tests |
| `contracts/build/` | ABIs, bytecode and Etherscan standard-JSON inputs |
| `contracts/tools/` | Fixture generators and execute-only runners for Tacit's proof program |
| `contracts/lib/` | Dependencies, copied in: the Tacit files the build reads (@ `71237ff`), Solady, forge-std ([`lib/README.md`](contracts/lib/README.md)) |

## Build and test

```bash
git clone https://github.com/mylesdaughtry/archive-contracts
cd archive-contracts/contracts
forge test   # the first run downloads solc 0.8.36
```

Fork tests: `MAINNET_RPC_URL=<archive RPC> forge test --match-path 'test/fork/*'`.
