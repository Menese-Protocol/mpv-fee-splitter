# MPV fee splitter

The canister that takes in the fees earned by the shielded ledgers of the Menese Privacy
DAO (MPV) and shares them out, each period, the way the DAO decides.

| Share | Goes to | At installation |
|---|---|---:|
| stakers | MPV stakers, by voting power | 65% |
| buy-back | buying MENES on the MENES/ICP pool and burning it | 20% |
| DAO | the DAO treasury | 10% |
| voters | neurons that voted in the period, by the voting power they used | 5% |
| private holders | the shielded ledgers, behind their private balances | 0% |

Before anything is shared, the splitter tops up the cycles of every DAO canister through
the cycles minting canister.

Neurons the holder canister still holds for MENES holders earn nothing; a holder's neurons
earn from the moment they are handed over.

The DAO can also open a one-time deposit campaign. A fixed number of seats, one per
principal, deposit ICP for a lock. At the end of the lock, the deposit and a bonus from a
budget the DAO sent are shielded into the ICP shielded ledger as the depositor's own notes.

Stakers and voters claim what they have earned: anyone holding the Disburse or
DisburseMaturity permission on a neuron can claim its balance in ICP or ckBTC, to an
account of their choosing.

## Governed by the DAO

- The shares, the period, the cycle targets, the buy-back limits and the list of ledgers
  change only by an MPV proposal, through the SNS's generic functions.
- There is no admin key. The only controller is the DAO's SNS root, so the code changes only
  by an SNS upgrade proposal.
- The splitter is installed before the DAO exists and is listed in the SNS proposal, so
  voters can check its module hash. Once the DAO's swap completes and SNS root is its only
  controller, it binds itself to that DAO, permanently, from what the IC itself reports.

## Documents

| File | What it holds |
|---|---|
| `docs/DESIGN.md` | how a period, claims, the buy-back, the private holders' share, the deposit campaign, the books and upgrades work |
| `docs/LEDGER-PATCH.md` | the change to the shielded ledgers that lets the splitter collect their fees |
| `docs/AUDIT.md` | the properties the splitter holds, and the checks and planted faults that prove each |
| `docs/VERIFY.md` | every test layer, its results and how to run it |
| `build/BUILD.md` | the module hash and how to rebuild it byte for byte |

## Build

```
mops install
moc -o build/splitter.wasm $(mops sources) src/Splitter.mo
sha256sum build/splitter.wasm
```

with moc 1.4.1 and the packages pinned in `mops.lock`. `docker/build.sh` does the same and
compares the result with `build/BUILD.md`.

## License

Apache-2.0 (`LICENSE`).
