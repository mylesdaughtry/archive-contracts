# Archive contracts

Archive is a series of 512 generative 1-of-1 NFTs, each held privately inside [Tacit](https://github.com/z0r0z/tacit)'s
pool on Ethereum. Each piece is its own small contract that Tacit's `ConfidentialPool` treats as a CDP controller:
minting a piece opens a position backed by TAC/cETH liquidity, and the piece is held as a private note. A paid sale
(tickets, a block-hash draw, waves) decides who may mint which piece.

**Status: live on Ethereum mainnet.** The series was deployed December 2, 2026 (sale
`0x38fb67B3cae065D1a7C284C9ccE6Bf08d2138e4a`) and the ticket market December 3
(`0xFe14F246C0277DfB0192b6Af824b30C2Cabdcd51`). Start with **[AUDIT.md](AUDIT.md)**: scope, how it works, roles, the properties
to check, known limits and how to run the tests. [`contracts/README.md`](contracts/README.md) covers the design in depth.

**Want to do this with your own art?** [CDP-TO-ART.md](CDP-TO-ART.md) explains how a loan position becomes an artwork, with a
worked example and a script that deploys one piece.

## Layout

| Path | What |
|---|---|
| `contracts/src/` | The contracts: `ShieldedEdition`, `ArchiveEdition`, `ArchiveSale`, `ArchiveToken`, `ArchiveFactory`, `ArchiveRenderer`, `ArchiveTicketMarket`, `ArchivePayouts`; and WITNESS's: `Witness`, `WitnessCurve`, `WitnessReserve`, `WitnessSale`, `WitnessArt` |
| `mint/` | WITNESS's off-chain trading code, published for review |
| `contracts/script/` | `DeployEdition.s.sol` (one artwork), `DeployArchive.s.sol` (the series deploy), its settings (`archive.env`), Etherscan verification |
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

## License

The contracts, their tests and tools, and the guide are [MIT](LICENSE). The code in `mint/` is published for review and is not
covered by that license. The copied-in dependencies in `contracts/lib/` keep their own license files.
