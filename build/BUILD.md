# Build record

module sha256: `d659cd3f6d357d57508e4c8716d171732026fda154e7ac9cad2530f856f627e6`

`docker/build.sh` reads the hash from the line above and refuses a build that differs.

## Inputs

| Input | Pin |
|---|---|
| Compiler | moc 1.4.1, the one dfx 0.32.0 ships |
| Packages | mops `core` 2.4.0, `sha2` 0.1.9, file hashes in `mops.lock` |
| Entry | `src/Splitter.mo`, given as a relative path |
| Command | `moc -o build/splitter.wasm $(mops sources) src/Splitter.mo` |
| Flags | none: no metadata flags, no optimiser |

## Measured

| Build | Result |
|---|---|
| this tree with the moc dfx 0.32.0 ships (sha256 `2c7f1c24…`, `moc 1.4.1`) | `d659cd3f…` |
| a copy of the tree in a scratch directory, the same compiler | `d659cd3f…` |
| the module installed in the real-SNS run, read back from the IC (check `B0`; after the upgrade by proposal, `UG2`) | `d659cd3f…` |

The module does not depend on the checkout directory: the entry source and the package
paths (`.mops/core@2.4.0/src`, `.mops/sha2@0.1.9/src`) are relative. Giving the entry
source as an absolute path changes the `motoko:stable-types` custom section and with it the
hash.

`docker/Dockerfile` pins the same compiler (dfx 0.32.0's moc, checked to be 1.4.1), mops
and the Debian base. The measurements above are native builds with the compiler binary the
image links.

## Upgrades

| Module | sha256 | What it is |
|---|---|---|
| `build/previous/splitter-daccbe9b.wasm` | `daccbe9bfcaa4a8d9c2d86feeb1dddd692ab3af1884d7893b3c7681273f6b997` | the first installed module; this module upgrades it (`docs/DESIGN.md` §15) |
| the next release, `verification/next_module.sh <out.wasm>` | `2dd5950edd9c0cdd253a94aa3de48f1b7e0e0bca0d22c60ccb2e8dae07114d46` | this tree without the one-time migration; it upgrades this module |

## Other modules the tests use

| Module | sha256 | Built from |
|---|---|---|
| `build/test/MockCmc.wasm` | `5cfe8e0766a0105a4a65342b9a58f854ef118c1174b655d86c8dc4e9b6680ca1` | `test/MockCmc.mo` |
| `build/test/MockIcrc.wasm` | `f9641f56eb535ea78f6304ac56959ac7ea2c129503a8ced7eff46d2aa16df55d` | `test/MockIcrc.mo` (also serves as the ICP index in the mock suite) |
| `build/test/MockPool.wasm` | `6baf948f6611c41b099c8e39480139d3f03fc07a09967c750593c3f4535a265a` | `test/MockPool.mo` |
| `build/test/MockSns.wasm` | `22a101b5b556b9fe9c47c76670ae95ba3e021698eb205ae6b7929a7e1c484d62` | `test/MockSns.mo` |
| `build/test/MockZk.wasm` | `0088bca73cca1f910d3ec464e350c81735e1462e1f439d55b9ab9202f63adcc3` | `test/MockZk.mo` |
| `build/test/Proxy.wasm` | `7c8ef24a4ed6a00b28e04cb30d47887a7965a4bed9f47264bc4dbdcb68a5cd43` | `test/Proxy.mo` |
| 3pwrb live, rebuilt | `f8c99f927f8441835ce96be532a469cb3123a243cf5e3460f2ab0ca3b9d67560` | see `docs/LEDGER-PATCH.md` §2 |
| 3pwrb patched (recipient collects, administrator binds to SNS governance) | `df8453a91cda7dc894024219ecfcabdbc1dc6660b37138d551eca4a24e52be6e` | see `docs/LEDGER-PATCH.md` |
| the pools' hardening release, ICP pool (paid proof checks; `docs/VERIFY.md` §3c, `POOL_KIND=hardening`) | `059ad44527a6748b917d97e36e5b8489664ad4ec0bd64e3fc2d567c636d47694` | zk_ledger `1a5fa61` |
| the NNS ICP index (qhbym's module; `docs/VERIFY.md` §3c) | `c5108432520195d660d2998379392dd246279afe897bb30111505e3e0590875e` | ic `69b755062f5ef0a7d6efc9a127172b46121420c8`, `ic-icp-index-canister.wasm.gz` |
| g5hy5 live, rebuilt | `961ac2e1eaa3df23c9e952f6c3530e672718f5ecec1b75efcae7d014e76d52b8` | `14120f6` |
| g5hy5 patched (the same two changes) | `4c26e0669b33f03679fc9fa11e8aa06e760b4b8beccf54edf601022d8a08014b` | see `docs/LEDGER-PATCH.md` |
