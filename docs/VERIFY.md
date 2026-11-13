# Verification

How the splitter is checked, what each layer checks, and how to run it again. Every result
below is for the module `daccbe9bfcaa4a8d9c2d86feeb1dddd692ab3af1884d7893b3c7681273f6b997`
(`build/BUILD.md`).

| Layer | What runs | Result |
|---|---|---|
| 1. Logic | `test/run_tests.mo`: every pure function in `src/Logic.mo` | 146 checks, 0 failures |
| 2. Mocks with failure injection | the splitter against `test/Mock*.mo` on PocketIC | 145 checks, 0 failures |
| 3. The real SNS | the splitter installed before the SNS, the real NNS and SNS modules, the real ICP ledger and CMC | 72 checks, 0 failures, 7 periods |
| 4. Planted faults | 26 defects planted one at a time in a copy of the source | 25 caught by their named checks; F15 not caught, as expected |
| 5. The shielded ledger patch | the zk ledger's own batteries, upgrade from the live modules | `docs/LEDGER-PATCH.md` §3 |
| 6. Reproducible build | `docker/build.sh` | `build/BUILD.md` |

## 1. Logic

```
moc -r $(mops sources) test/run_tests.mo
```

It checks the split (shares that add to 10,000, rounding down, the stakers taking the
remainder), the neuron and voter weights against a hand-worked transcription of
`Neuron::voting_power`, eligibility at and around the voting minimum, the claim rules
(permissions, the fee, dust), the top-up plan (floors, targets, the cap, the CMC subaccount),
buy sizes and the minimum output, the buy outcome table (`readBuy` over every combination of
allowance, swap called, and distance from expiry), the sole-controller rule, the binding
checks, the memos, and the configuration refusals.

## 2. Mocks with failure injection

`verification/pocketic/mpv_fee_splitter_mocks.rs`. The mocks hold real balances and inject
faults on request: an ICRC ledger (rejects, `TooOld`, `BadFee`, `TemporarilyUnavailable`,
lost replies, typed per-method fault queues), a CMC (`Processing`, rejects), a one-canister
SNS (root, governance and SNS-W; it executes DAO methods as governance does), the fee-rail
mock of the shielded ledger (`test/MockZk.mo`, with the semantics of the patched ledger and
its single pending slot), and a pool that pulls ICP with `icrc2_transfer_from`.

| Group | Checks |
|---|---|
| B: binding | not bound while unbound, while SNS root is a co-controller, to a sole controller that is no SNS root, to a root SNS-W does not list; bound once, permanently; DAO methods and validators refuse before |
| P0–P1: the first period | no period during the swap; collection, top-ups (floor, target, cap, CMC subaccount, notify), the split, eligibility, voters, every neuron's credit against an oracle, the DAO share to the SNS treasury or the DAO reserve, a period runs once |
| C: claims | permissions (a Vote-only hotkey cannot claim), balance less one fee, dust, bad subaccounts, the anonymous principal and the splitter itself refused as destinations, a lost reply paid once, a rejected transfer paid once, a transfer past the ledger's window held as ambiguous and resolved by the DAO |
| Y: buy-back | buys at irregular times, every MENES burnt to the minting account, the price limit refusing buys (not retried worse), a refused buy costing exactly its approve and revoke fees and leaving no allowance, a rejected pool call, every e8 of the reserve accounted for |
| D: the DAO | only governance changes anything, validators and execution refuse the same things, share change, reserve withdrawals, a ledger added only for the token it says it holds |
| P2–P3: a period with failures | a pending intent on the shielded ledger resumed and collected once, a refused ledger skipped and collected the next period, the CMC answering `Processing` and a reject, new shares, ballots cleared before the deadline, three periods each once |
| U: upgrade | memory, binding, books and neuron accounts kept; the upgrade argument changes nothing |
| H: a held buy | a revoke whose outcome the ledger can no longer tell holds the buy, no new buy while held, the resolution capped at the booking, governance only, refused while an allowance is live, then the buy-back carries on |
| R: an unreadable proposal | every `get_proposal` rejected: open before its deadline, closed a day after it with no votes, and not read again |
| X: the holder canister's neurons | neurons the MPV holder canister controls are passed over: not weighted as stakers, their votes not counted for the voters' part, nothing credited to them; a neuron the holder canister has handed over earns from the next period |
| I: ingress | `inspect`: an anonymous claim refused before it runs; `tick`, `bind` and `reconcile` refused as ingress, signed or not, and answered for a canister |
| N: top-ups not final | a CMC top-up answered `Processing` stays booked and is notified again next period, once; no second transfer for the same canister |
| S: scale | a period over 40,000 neurons and 10,000 voters: the share-out is written in chunks, each within a quarter of the per-message instruction limit; the first and last neurons credited exactly; credits queued for writing counted in the books |
| K1–K10 | after every group, the books recomputed here from the ledgers' own balances: `balance + uncertain ≥ owed + reserves + in flight`, and `uncertain ≤ in flight` |

Fault injection is checked to be real: the queued faults are read back from the mocks
before the step that uses them, and read again afterwards to be empty (H0, P25a, P25b).

```
cd <ic checkout>/rs/nervous_system/integration_tests
POCKET_IC_BIN=<pocket-ic-server> MPV_SPLITTER_WASM=<repo>/build/splitter.wasm \
MPV_MOCKS_DIR=<repo>/build/test <mpv_fee_splitter_mocks test binary> --nocapture --test-threads=1
```

## 3. The real SNS

`verification/pocketic/mpv_fee_splitter_sns.rs`, run by `verification/pocketic/run_sns_sim.sh`.
The NNS and SNS modules are the ones live on mainnet (sha256 below). The SNS is
created from the MPV `sns_init.yaml` by a real `CreateServiceNervousSystem` proposal, with
the splitter added to its dapp canisters in memory; the file is not changed. The ICP ledger
and the CMC are the real modules. The ICRC-1 ledger module stands in for ckBTC and for
MENES. The shielded ledgers are the fee-rail mock and the pool is the mock pool. The real
shielded ledger module is tested in its own battery (layer 5).

- **Binding**: the installed module hash is the build's; unbound before the SNS; unbound
  during the swap, with controllers SNS root and NNS Root as SNS-W set them; bound after the
  swap commits, to that SNS's root, governance and ledger; SNS root is then the only
  controller.
- **The holder canister's neurons**: in every period, the nine genesis neurons the MPV holder
  canister controls (read from governance) are exactly the neurons the splitter passed over.
- **Every period** (7): the snapshot is the period's; every eligible neuron's weight equals
  the SNS formula computed here, and no ineligible neuron is weighted; every neuron's credit
  equals `floor(stakers × w / W) + floor(voters × u / U)` for both tokens (51 neurons); the
  books hold on every read and on a read where every outcome is known.
- **The oracle is checked**: the voting power computed here equals the voting power
  governance writes into its own ballots, for every eligible neuron.
- **The DAO**: registers `dao_update_config` with its validator by proposal; governance
  refuses a proposal the validator rejects; a proposal changes the shares and the next
  period splits by them; votes on both proposals are shared in a verified period, every
  voter credited.
- **Cycles and treasury**: the real CMC accepts the top-up; the ICP DAO share reaches the
  SNS treasury.
- **Claims**: a vote-only hotkey cannot claim; neuron controllers claim their balances less
  one fee.
- **Buy-back**: the MENES ledger's supply falls by exactly what was burnt; the splitter
  holds no MENES.

```
SIM_ASSETS=<sim assets> MODULES_DIR=<module directory> \
REGISTRY_WASM=<registry module> IC_CHECKOUT=<ic checkout> \
SNS_INIT_YAML=<menese-sns>/privacy-sns/sns_init.yaml verification/pocketic/run_sns_sim.sh
```

The registry module is the earlier mainnet one: the current mainnet registry refuses PocketIC's test
subnet record at upgrade, so it cannot be used for a simulated NNS.

The modules, as gzipped files, by sha256. Each NNS module's hash equals the module hash its
mainnet canister reports (`dfx canister info <id> --network ic`); each SNS module is the
version NNS SNS-W lists.

| Module | sha256 |
|---|---|
| `governance.wasm.gz` | `7f85124ee08c3f59c0050009268807c7aea2b80ee296c23338b05458888f19df` |
| `ledger.wasm.gz` | `51f4be010f23064137defacd627ffbec024c5133210c68ca3b80ab8f257101d6` |
| `archive.wasm.gz` | `5bf34cb029e437c4ccb990b1595876d4c869566d66b8b58059d0ee742891c219` |
| `index.wasm.gz` | `b443df3315902404b142d60f3cfd2f580181683310f6e6321b52de297deffcda` |
| `root.wasm.gz` | `b98b52203f8f4aa9b18156ffce35d13f1a65b8a9c7b1787a8626923278fdf958` |
| `cycles-minting.wasm.gz` | `c5e9adf7c953f1922fd75d502a38aa4c0f1fefb6ce877845a8e374c07ca2f950` |
| `lifeline.wasm.gz` | `a6724efba9d02f11b1b105723c309abb2023e5daca90b6e67427af9c1937d5a5` |
| `genesis-token.wasm.gz` | `7a628302f262b2453c11abcbb58ee7d5bcb7c424dc3f3635eef32588720a66ff` |
| `node-rewards.wasm.gz` | `dffc97e6ba0e2e3eac615aeea8f24eb6964310b1620edf177986c82e9e713671` |
| `sns-wasm.wasm.gz` | `5988bbcab7786d9cad1d713d1ef256eeb13bb16fbf4135d61fee9af160df2473` |
| `registry.wasm.gz` (the earlier mainnet module, used) | `fbe290283a2c2d01401df42f8481e6f95512324eb5aad9568d71ba982939b823` |
| `sns_governance.wasm.gz` | `c83915f20b5357b33b60c1f93d1be3410c791c79f0767af1d5f783cc9cffb27d` |
| `sns_root.wasm.gz` | `3762dd6f1348830a1d6b19252ca21f518c9f9d3a2b79b1dd99d75c0de6d46ef4` |
| `sns_ledger.wasm.gz` | `354dd6ecfdc72b5409805b31dea22c9db11df6e14095a5a68924eb63535e6d8a` |
| `sns_index.wasm.gz` | `dab6808d0dfc06e5e88336d0c3d3e45e5448c6e36c2a781f3e9e09bd450f528c` |
| `sns_archive.wasm.gz` | `f7f48f402a128cbd18dc7734c7f149f2814c8181766f39897a66d514d47ccf11` |
| `swap.wasm.gz` | `f3c9cd2a503f3136c91f1d44c5b4bac2d5f15a7d347731aaff03e5fa80df8c48` |

## 4. Planted faults

`verification/planted_faults.py` copies the source, plants one defect, builds, and runs the
logic battery and the mock suite. Each fault names the checks that must turn red. A fault
that turns none of them red is reported as not caught.

| Fault | Planted | Must turn red |
|---|---|---|
| F1 | the split takes the wrong share | logic, P9 |
| F2 | eligibility one second off | logic, P10, P15 |
| F3 | unvoted ballots counted as votes | logic, P11, P27 |
| F4 | the Vote permission may claim | logic, C1 |
| F5 | binding accepts any number of controllers | logic, B4 |
| F6 | the SNS-W listing is not checked | B5 |
| F7 | DAO methods do not check the caller | D1, C9e, H4 |
| F8 | a buy books two fees, not three | logic |
| F9 | a zero allowance near expiry read as "taken" | logic |
| F10 | the allowance is never revoked | Y7b, Y7c |
| F11a | the books ignore transfers whose outcome is not yet known | C7u, K2a |
| F11b | the books ignore the buy in progress | K7 |
| F12 | a finished buy refunds its whole booking | Y4, Y7, Y9 |
| F13 | a held buy closed with a live allowance | H5 |
| F14 | the top-up memo | logic |
| F15 | half of the measure guard removed | expected not caught: the mock ledgers answer a balance read before any transfer can interleave, so neither half of the guard can be made to matter from a test; both halves stay |
| F16 | a ledger is added whatever token it holds | D10, D11 |
| F17 | a rejected `get_proposal` is not treated as unreadable | R2, R3 |
| F18 | a claim may pay the splitter itself | C6b |
| F19 | neurons the holder canister controls are counted as stakers | X1, X2, X4, X5 |
| F20 | votes cast by neurons the holder canister controls share the voters' part | X3, X4, X5 |
| F21 | an anonymous ingress claim is accepted by inspect | I1 |
| F22 | `tick`, `bind` and `reconcile` accepted as ingress | I3 |
| F23 | a top-up not answered finally is dropped at the next period | N3, N5 |
| F24 | the share-out writes every credit in one message | S2, S4 |
| F25 | credits queued for writing are not counted in the books | S4 |

The suite writes its report after every check. A fault that stops the suite part-way (a
call that should succeed traps) still shows which named checks failed before the stop; the
fault counts as caught only through its named checks, or, if none ran, through the stop
itself, which the table marks.

Result of the last run on the module above (`verification/planted_faults.py`, all faults):

| Fault | Turned red (named checks; "stopped" = the suite ended early) |
|---|---|
| F1 | logic, P9, P12–P14, P16, K1, K2, K2a, C2b, C7b, C8b |
| F2 | logic, P10, P12–P16, C2b, C4, C7b, C8b, P28 |
| F3 | logic, P11–P14, P16, C2b, C7b, C8b, P27, P28, X3 |
| F4 | logic, C1, C2, C2b |
| F5 | logic, B4, B4b, B5 |
| F6 | B5 |
| F7 | C9e, then stopped |
| F8 | logic |
| F9 | logic |
| F10 | Y7b, Y7c, H1, H2, H5, H6, then stopped |
| F11a | C7u, K2a |
| F11b | K7 |
| F12 | Y4, Y7, Y9, K3–K6, K8, K9, P21, P26, P28 |
| F13 | H5, H6, then stopped |
| F14 | logic |
| F15 | nothing (expected) |
| F16 | D10, D11, D12 |
| F17 | R2, R3 |
| F18 | C6b, C9, C9b, C9d, then stopped |
| F19 | X1–X7 |
| F20 | X3–X6 |
| F21 | I1 |
| F22 | I3 |
| F23 | N3, N4 |
| F24 | S2, S4 |
| F25 | S4 |

Every fault but F15 is caught by at least one of its own named checks; none relies on the
suite stopping.

## 5. The shielded ledger patch

See `docs/LEDGER-PATCH.md` §3.
