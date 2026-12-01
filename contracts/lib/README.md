# Vendored dependencies

Copied in (not submodules) so a plain `git clone` builds with nothing else to fetch. All three are MIT-licensed; each
folder keeps its license file. The paths match the remappings in `../foundry.toml`.

| Folder | Upstream | Commit | What's here |
|---|---|---|---|
| `forge-std/` | github.com/foundry-rs/forge-std | `15b2df92a05d` | `src/` (tests only) |
| `solady/` | github.com/Vectorized/solady | `ca783f241435` (v0.1.27) | `src/` |
| `tacit/` | github.com/z0r0z/tacit, `contracts/` | `71237ffffe5b` | Only what the build and tests read: `src/ConfidentialPool.sol`, `TacitPublicAmm.sol`, `ReflectionLib.sol`, `CanonicalAssetFactory.sol`, `CanonicalBridgedERC20.sol`; `test/PoolStateReader.sol`; `deployments/1.json` (mainnet addresses); `sp1/confidential/elf/cxfer-guest` (the pinned proof program, sha256 `f7bc327d…`, used by `tools/guest-exec`) |

Every file is byte-for-byte the upstream file at that commit. To check one:

```bash
curl -s https://raw.githubusercontent.com/z0r0z/tacit/71237ffffe5baede984e525524b23638e3bd4daf/contracts/src/ConfidentialPool.sol | shasum -a 256
shasum -a 256 tacit/src/ConfidentialPool.sol
```

Regenerating the fixtures (`tools/`) needs a full Tacit checkout at that commit and its node packages; see
`../README.md`.
