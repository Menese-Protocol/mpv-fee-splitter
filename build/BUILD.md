# Build record

module sha256: `daccbe9bfcaa4a8d9c2d86feeb1dddd692ab3af1884d7893b3c7681273f6b997`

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
| this tree with a `moc 1.4.1` binary (sha256 `9d0a1b06…`) | `daccbe9b…` |
| this tree with the moc dfx 0.32.0 ships (sha256 `2c7f1c24…`) | `daccbe9b…` |
| a copy of the tree in a scratch directory, with each moc | `daccbe9b…` |
| the module installed in the real-SNS run, read back from the IC (check `B0`) | `daccbe9b…` |

The module does not depend on the checkout directory: the entry source and the package
paths (`.mops/core@2.4.0/src`, `.mops/sha2@0.1.9/src`) are relative. Giving the entry
source as an absolute path changes the `motoko:stable-types` custom section and with it the
hash.

`docker/Dockerfile` pins the same compiler (dfx 0.32.0's moc, checked to be 1.4.1), mops
and the Debian base. The measurements above are native builds with the compiler binary the
image links.

## Other modules the tests use

| Module | sha256 | Built from |
|---|---|---|
| `build/test/MockCmc.wasm` | `5cfe8e0766a0105a4a65342b9a58f854ef118c1174b655d86c8dc4e9b6680ca1` | `test/MockCmc.mo` |
| `build/test/MockIcrc.wasm` | `5b0bb256a21bb515c9646ceabf7ae330acedbed954dee97e265a9b8b490c53ff` | `test/MockIcrc.mo` |
| `build/test/MockPool.wasm` | `6baf948f6611c41b099c8e39480139d3f03fc07a09967c750593c3f4535a265a` | `test/MockPool.mo` |
| `build/test/MockSns.wasm` | `12cd2f5653bb1d469d0949c21a613bafdb4b92831249ae28fc5d170059a5ff77` | `test/MockSns.mo` |
| `build/test/MockZk.wasm` | `71a2faf57f1ff12aea895c47435d341d7bc7ed711c758bc402505c21db4649ba` | `test/MockZk.mo` |
| `build/test/Proxy.wasm` | `7c8ef24a4ed6a00b28e04cb30d47887a7965a4bed9f47264bc4dbdcb68a5cd43` | `test/Proxy.mo` |
| 3pwrb live, rebuilt | `f8c99f927f8441835ce96be532a469cb3123a243cf5e3460f2ab0ca3b9d67560` | see `docs/LEDGER-PATCH.md` §2 |
| 3pwrb patched (recipient collects, administrator binds to SNS governance) | `df8453a91cda7dc894024219ecfcabdbc1dc6660b37138d551eca4a24e52be6e` | see `docs/LEDGER-PATCH.md` |
| g5hy5 live, rebuilt | `961ac2e1eaa3df23c9e952f6c3530e672718f5ecec1b75efcae7d014e76d52b8` | `14120f6` |
| g5hy5 patched (the same two changes) | `4c26e0669b33f03679fc9fa11e8aa06e760b4b8beccf54edf601022d8a08014b` | see `docs/LEDGER-PATCH.md` |
