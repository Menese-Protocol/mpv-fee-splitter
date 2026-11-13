# Properties and the checks that prove them

Each property below holds for the splitter as built (`src/`) at the commit that carries this
file. For each one the table names the checks that show it (ids from `docs/VERIFY.md`) and
the planted faults that turn those checks red when the property is removed
(`verification/planted_faults.py`, `docs/VERIFY.md` §4).

## Properties

| # | Property | Checks | Planted faults |
|---|---|---|---|
| 1 | `inspect` refuses, before they run, a `claim` sent as ingress by the anonymous principal, and `tick`, `bind` and `reconcile` sent as ingress by anyone. A refused ingress message costs the splitter only the inspection. Canisters may call all four and pay for their own calls. | I1–I5 | F21, F22 |
| 2 | A `get_proposal` that is rejected counts as an unreadable answer. The proposal closes, unread and with no votes, a day after its deadline, and is not read again. | R1–R3 | F17 |
| 3 | A shielded ledger is added only if it holds the token named in the proposal (`atomicity_status().token_ledger`). The method checks again after that await. The ledgers given at installation are fixed by the SNS proposal itself (`sns_init.yaml` and the module's init arguments). | D10–D12 | F16 |
| 4 | Every shielded-ledger call is best-effort with `ZK_CALL_TIMEOUT_SECONDS` (300), so an outstanding call cannot hold up a stop for upgrade. A timeout arrives as a reject; `stepCollect` repeats the same plan, and the ledger answers it from its intent record, so a lost reply never pays twice. | P21 | |
| 5 | A claim cannot name the splitter as its destination. | C6b | F18 |
| 6 | The share-out is chunked. The first message fixes every amount and queues the credits; each later message writes 5,000. At 40,000 neurons and 10,000 voters the largest message took 2,421,172,536 instructions (6.05% of the per-message limit; the bound is 25%). Queued credits count as owed from the moment they are fixed, so a measurement taken meanwhile cannot share them twice. | S1–S4 | F24, F25 |
| 7 | A top-up the CMC has not answered finally is carried into the next period and notified again, every period, until the CMC answers; the same canister gets no second top-up meanwhile. | N0–N5 | F23 |
| 8 | Once SNS root is a shielded ledger's sole controller and NNS SNS-W lists that SNS, the ledger binds its administrator to SNS governance, once; the key that configured it loses the role. Governance resumes an intent past the ledger's 32-attempt limit by proposal (`dao_resume_prepaid`). | `docs/LEDGER-PATCH.md` §5 | |
| 9 | `dao_resolve_transfer` and `dao_resolve_buy` are bounded by their validators: an ambiguous transfer is closed once, and a buy's spending is at most its booking. A resolution moves value only between the books and the unshared remainder; it cannot pay anyone. | validators | |
| 10 | Neurons the holder canister holds any permission on are left out of the 65% and the 5% (`docs/DESIGN.md` §6). | X0–X7, XK1 | F19, F20 |

## Checklist

| Item | How it holds |
|---|---|
| **A. Bounds and resources** | |
| Walks sized by the caller | `periods(from, count)`, `snapshot()` and `transfers()` are queries; an oversized reply fails the query and changes nothing |
| Single-message batches | The share-out is chunked (property 6) |
| Persistent growth | One account per (token, neuron) ever credited, and a neuron costs the minimum stake; one ballot record per proposal (votes dropped once shared), and proposals cost the reject fee; one history row per period |
| Instruction budget | Every per-tick walk is an item cap: `BALLOT_READS_PER_TICK` (10) proposal reads, `OUTS_PER_TICK` (40) transfers, one period step; `tick` returns `"busy"` at once while a tick runs |
| Ballot reads | The 65% to stakers comes from `list_neurons`, which pages; the 5% to voters comes from each proposal's ballots (`get_proposal`); an unshared voter share goes into the next period's pool |
| **B. Latches, commit points, recovery** | |
| Latches | `ticking` and `outstanding` are reset in `finally`, which also runs when a callback traps |
| A proposal that cannot be read | Closed a day after its deadline (property 2) |
| What commits before an await | Every transfer, approve, revoke and intent plan is written before its call with its `created_at_time`, and repeated exactly (C7, C8, Y7b, P21, H1) |
| Partial settlement | `claim` returns `#ok` "on its way" for a written transfer whatever the call did |
| Retry counters | Collect stops at 8 per period, notify at 20, burn at 20, approve at 20 then reads the allowance; ambiguous transfers wait for the DAO |
| Single flight on the timer | `ticking` |
| Maintenance under failure | Every step runs inside `try`; `finishBuy` never traps |
| **C. Checks that check** | |
| Every guard can fail its checks | Each guard has a planted fault that must turn its checks red (`docs/VERIFY.md` §4) |
| Runner | The mock suite asserts no failures; the report is written after every check, so a run that stops early still names its failures |
| Fault injection is live | Read back from the mocks before and after use (H0, P25a, P25b) |
| Anchored verifiers | The books are recomputed from the ledgers' own balances (K1–K10, S{k}e); the voting-power oracle is anchored to governance's own ballots (O1); the module hash is checked against the build (B0) |
| Detectors match the protocol | Y3 checks burnt ≥ reported bought, because a timed-out buy can succeed with its reply lost; Y4 checks the MENES supply exactly |
| **D. Authority, privacy, scoping** | |
| Configuration | No admin, nothing set by a caller; the binding comes from `canister_info` and SNS-W |
| What is shown | Everything the splitter shows (neurons, weights, ballots) is public on SNS governance already |
| **E. Quantities and asymmetry** | |
| Which quantity a guard reads | Shareable = balance − committed; the books check adds `uncertain`, and only for outcomes not yet known (K7) |
| Paired operations | Book and settle/unwind move the same `booked` amount; a claim books its balance exactly (C2d) |
| Decimals | No arithmetic mixes tokens except ICP → cycles at the CMC's own rate (Y1 on the real CMC) |
| `menesBought` | Counts buys whose reply arrived; the MENES ledger's supply is the record (Y4) |
| **F. Supply chain** | |
| Reproducible build | `build/BUILD.md`: byte-identical across directories and both moc binaries |
| NNS and SNS modules in the real-SNS run | The mainnet modules, by sha256 (`docs/VERIFY.md` §3); the shielded-ledger modules are rebuilt from source to the live hashes (`docs/LEDGER-PATCH.md`) |
