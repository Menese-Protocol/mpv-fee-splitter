# Verification

How the splitter is checked, what each layer checks, and how to run it again. Every result
below is for the module `d659cd3f6d357d57508e4c8716d171732026fda154e7ac9cad2530f856f627e6`
(`build/BUILD.md`).

| Layer | What runs | Result |
|---|---|---|
| 1. Logic | `test/run_tests.mo`: every pure function in `src/Logic.mo` | 304 checks, 0 failures |
| 1b. The opening on the mainnet history | `Logic.openingPage` / `openingResult` over the pool account's real history from the mainnet ICP index (§1b) | the oracle's base, anchor and seat, at four page sizes; the four falsifications refused |
| 2. Mocks with failure injection | the splitter against `test/Mock*.mo` on PocketIC | 246 checks, 0 failures |
| 3. The real SNS | the splitter installed before the SNS, the real NNS and SNS modules, the real ICP ledger and CMC | 81 checks, 0 failures, 7 periods |
| 3b. The real SNS, upgraded by proposal | the same, starting from the first installed module and upgraded to this one by an SNS proposal | 87 checks, 0 failures, 7 periods |
| 3c. The campaign against the live pool | the live 3pwrb module, the live ICP ledger module and the live ICP index module, real proofs, at the proposed 90-day qualifying time; the same on the pools' hardening release | 19 checks, 0 failures; hardening 20 checks, 0 failures |
| 3d. Shields before the opening, against the live pool | the same modules, `SCENARIO=earlier`: real shields before the opening, scanned at the opening, claimed by the payer, paid | 8 checks, 0 failures; hardening 9 checks, 0 failures |
| 4. Planted faults | defects planted one at a time in a copy of the source | 71 entries: the control F0 green, F15 not caught (as expected), the other 69 caught, 68 through their own named checks and F62 through the suite stopping (§4) |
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

## 1b. The opening on the mainnet history

The pool account `{3pwrb, null}` (`919ce2cd…`) read from the mainnet ICP index (`qhbym`,
`get_account_transactions`, an anonymous query, Nov 27 20:43 UTC): 238 transactions, oldest
block 39,323,147, balance 192,231,030,402 e8s. The splitter's own fold
(`Logic.openingPage` / `openingResult`, the code `campaignCheck` runs) over those pages, with
the proposed parameters (`countsFrom` 2026-11-27 00:00 UTC, minimum 1,000 ICP, 10 seats),
gives, at pages of 1,000, 50, 7 and 1:

- base (the balance at `countsFrom`) 88,865,797,985 e8s, anchored at block 40,719,576;
- one seat: the one shield since `countsFrom` at or above the minimum, at its own block and
  amount;
- the history adding up to the index's balance.

An independent reading in Python (the same pages, its own arithmetic) gives the same three.
The driver must be able to fail, and does: block 40,549,151 (it moves the balance) dropped →
refused, the history no longer adds up; two transactions swapped → refused, out of order;
pages that stop before the first transaction → not done; counting from 1 ns after that
shield → no seat. Dropping block 40,487,669, an approve that names the pool as spender and
moves nothing for it, gives the same result. The driver is generated from the index's answer
and kept with the run, not in the repository (it holds other accounts' identifiers); the
seat's block and amount are left out here for the same reason.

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
| PH: the private holders' share | the five-share split (10% to private holders, the DAO 0) for ICP and ckBTC; the yield account accepted only as the SNS treasury (ICP only) or the account the listed shielded ledger names, re-read at execution; the ICP share paid to it less one fee (from the ledger), ckBTC kept in its reserve; a lost reply paid once; `null` stops the payments; the reserve paid in full once an account is set |
| CA: the deposit campaign | the budget required before opening, to the e8s; the pool account's ledger balance recorded at the opening as the floor's base; every join refusal, before any money moves; 11 joiners with faults on every seat stage (lost replies, `TooOld` and `GenericError` on pull, funding, approve and shield; a pending shield resumed; the pool's slot busy; no-effect retries; a refused deposit note charged and refunded; a refused bonus note refunded in ICP); each deposit in the pool at the join (pool value and ledger), each seat's subaccount 0 while it qualifies, the budget untouched until the seats qualify; every proof check paid at the pool's price; a principal refunded before its deposit landed joins again; at 29 days every transaction of the pool account since the opening gone through, none below the floor; ten bonuses after qualifying; the pool holding exactly the joiners' notes at their values (from the ledger); nothing returned while the window is open; on close, exactly the charge returned; one seat per principal; a 2,500 ICP deposit |
| CF: the floor | the base is the pool account's balance at the opening (ledger); a withdrawal inside the margin marks nothing and is the moment closest to the floor, at its own ledger block; a withdrawal below the floor put back in the same second marks exactly the seats counting, at that withdrawal's block, with its value and floor; a seat joining after the dip is not marked; a marked seat forfeits at its own time while a later one still qualifies, the budget unchanged; paid and forfeited seats leave the floor (a later withdrawal below the three-seat floor leaves the last seat unmarked); the seat that kept the floor is paid; the forfeited seats' budget returned exactly at the window's end |
| CH: the history behind the floor | the opening refuses an index of another ledger and an account that is not the pool's; the base counts the unswept fees the account holds; a 400 ICP fee sweep that takes the account's balance under the floor marks nothing; with the index stopped a seat whose time is up waits, neither paid nor forfeited; an index balance one e8s off, a block missing from its history, and an index error each stop the catch-up with the reason, nothing judged; recovered with pages of two transactions, the seat is judged and paid, the value is the balance plus the sweep and its fee, and the transactions gone through are exactly the index's own count; a withdrawal under the floor put back at once forfeits the seat at that block |
| CW: the window | a pool asking more than the cap for a proof check is not called, then called once the price is under it, paid once; a pool with no price called with no cycles; pulls decided after the ledger's deduplication window by the seat's balance, or sent again fresh; joins refused after the window expires by itself; the unused seat's budget returned to the SNS treasury once, exactly |
| CE: shields before the opening | the validator names exactly the shields since `countsFrom` that take a seat (the first of each payer at or above the minimum); a join before the history reaches the opening refused, nothing moved; the floor's base is the pool account's balance at `countsFrom`; three seats taken at the opening, each unclaimed and counting from its own block (none for an earlier shield, a short one, a plain transfer or a payer's second); a withdrawal between a seat's block and the opening judged against that seat only; claims refused for another payer, a block with no seat, a note of another shape, and the anonymous principal at ingress; a claimed seat owned by its payer and qualifying to its block's time plus the qualifying time; an unclaimed seat waits, not forfeited early; joins take the remaining seats; at the end, breached and never-claimed seats forfeited, the others paid; exactly the forfeited seats' budget returned |
| UF: from the first module | the first installed module (`build/previous/splitter-daccbe9b.wasm`) runs two periods with a treasury transfer in flight; this module installs over it with memory kept; every period, the books, the config and every written transfer kept byte for byte; the in-flight transfer lands once; the next period splits as before |
| U0–U6: the next release | U0: installing this module over itself is refused as a memory-incompatible upgrade, with nothing changed. U1–U6, the last checks of the main sequence (so every check before them exercises the module under test): the next release (`verification/next_module.sh`) upgrades it, keeps the config, binding, books and neuron accounts exactly, and runs the next period |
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
- **The private holders' share** (D3, D4, D6–D10): the DAO registers
  `dao_set_yield_account`; governance refuses an account the pool does not name; the DAO sets
  the account the pool names and changes the shares to 65/20/0/5/10; the next period splits
  so; over every period, the pool's yield account receives on the real ICP ledger exactly each
  period's share less one fee, and the splitter's paid line equals the shares; ckBTC, with no
  yield account, keeps its share in its reserve.
- **The campaign's functions** (D11–D13): the DAO registers `dao_open_campaign` and
  `dao_close_campaign`, each with its validator; governance then lists the four splitter
  functions at ids 1100–1103, each with its method and validator on the splitter, and none
  in 1000–1016.

With `MPV_UPGRADE_FROM_WASM` set, the run installs the first module instead, and after the
first period upgrades it to this one by an `UpgradeSnsControlledCanister` proposal (UG0–UG5),
then runs every later check on the upgraded module:

- **UG0**: a proposal without `wasm_memory_persistence` is marked executed, yet the module and
  the state are unchanged. SNS root acknowledges `change_canister` and installs in the
  background, so the status of a dapp upgrade proposal does not show whether the install
  succeeded; the module hash does.
- **UG1, UG2**: with `wasm_memory_persistence = Keep` the module becomes this one, read from the IC.
- **UG3–UG5**: the binding, every recorded period, the config and the claim and DAO books kept
  exactly; the new lines start empty.

```
SIM_ASSETS=<sim assets> MODULES_DIR=<module directory> \
REGISTRY_WASM=<registry module> IC_CHECKOUT=<ic checkout> \
SNS_INIT_YAML=<menese-sns>/privacy-sns/sns_init.yaml verification/pocketic/run_sns_sim.sh
# 3b: the same, with MPV_UPGRADE_FROM_WASM=build/previous/splitter-daccbe9b.wasm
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

## 3c. The campaign against the live pool

`verification/pool-campaign/` runs a campaign against the live shielded ICP ledger module
(`df8453a9…`, configured as live: note shape, tree frontier, forged-proof guard, protocol fee
with the splitter as recipient) and the live ICP ledger module, at their mainnet ids, with
notes and Groth16 proofs built by the pool's own prover. The setup reads back every setting
it makes. It builds against a snapshot of the pool repository (its `Cargo.toml` names the
revision). With `POOL_KIND=hardening` the same checks run on the pools' hardening release
(`059ad445…`, paid proof checks, its proof gate at its defaults), plus H1.

| Check | What it shows |
|---|---|
| P0 | the pool, ICP ledger and ICP index modules are the expected ones, by sha256 (the index: `c5108432…`, the module qhbym runs, ic rev 69b75506) |
| P1 | an outside holder's two shields are accepted (control); the tree mirrored by the battery matches the pool's root |
| P2 | the campaign opens on a budget funded by a plain transfer; the floor's base is the pool account's ledger balance, served by the index |
| J1 | a note that does not fit the pool's note shape is refused, nothing moved |
| J2 | a joiner charged deposit + 4 fees exactly; the deposit in the pool at the join (pool value and the pool's ICP account), the seat's subaccount empty |
| J3 | a deposit note built for another value, refused by the pool's verifier at the join with the pool's own reason; the joiner charged the refused-note charge + 5 fees and nothing else; the pool unchanged |
| J4 | the same joiner, freed, joins again with a good note |
| F1 | a day in, the daily catch-up has gone through every transaction of the pool account since the opening (from the real index): none below the floor; the history's balance is the ledger's |
| F2 | the outside holder unshields 250 ICP (a two-note proof on the pool's verifier, the pool's fee rule): the pool account falls below the floor, and both counting seats carry that moment, at the ledger block of the payout, read back from the index |
| F3 | a seat joining after the dip is not marked, judged from the moment it started to count |
| S1 | at 30 days the two marked seats are forfeited, their deposit notes staying theirs; the third is paid, its bonus note accepted |
| S2 | `pool_value` rises by exactly the bonus; the pool's ICP account by the same, less only the pool's own fee sweeps to its treasury account in that time, read from the index (at 90 days a period of the splitter ends inside the qualifying time and it collects the pool's fees: 0.75 ICP swept), and no other outflow |
| S3 | one note added |
| S4, S5 | the pool's custody identity holds before and after, its surplus unchanged; its own audit passes |
| S6 | each joiner's scan key finds exactly its notes in the pool's public log; the refused note is nowhere |
| S7 | every account's ICP balance is exactly what the flow says |
| S8 | every seat's subaccount empty, the campaign's books hold |
| R1 | once the window has closed (by a close proposal if it is still open, or by its own end) and every seat is decided, the forfeited seats' budget and the charge go back to governance exactly, and the budget is empty |
| H1 | (hardening) the splitter's five proof checks paid at the pool's price exactly; the refused one counted, the free path's difficulty untouched |

`countsFrom` is set just before the opening (the outside holder's two shields, each below the
minimum, are before it), and the joins wait until the first catch-up has gone through to
the opening.

Last run (splitter `d659cd3f…`, `QUALIFY_DAYS=90`, the proposed qualifying time; the window, 90
days, closes before the seats are decided, so R1 checks the return the window's own end makes,
with no close proposal): live modules 19 of 19, hardening module 20 of 20.

**3d. Shields before the opening** (`SCENARIO=earlier`, a fresh setup; E is a sixth account):

| Check | What it shows |
|---|---|
| EP1 | before the cut C shields 150 ICP; from it E shields 1,000 ICP, C 150 ICP, and T sends 1,000 ICP as a plain transfer: all accepted, in that block order (index) |
| EP2 | two days later the validator names E's block as taking a seat, and neither of C's nor T's |
| EP3 | opened and caught up: the floor's base is the pool account's balance at the cut (ledger, 150 ICP); exactly one seat, unclaimed, taken by E's block at E's amount |
| EP4 | C's claim of E's seat is refused (not the paying account); E claims it with a real bonus note |
| EP5 | at E's block time + 90 days: E done, its bonus note accepted by the live verifier; the pool's value and note count rose by exactly that note |
| EP6 | the scan keys: E finds 1,050 ICP, C 300 ICP; E's ledger balance is its start less the 1,000 ICP shield and two fees |
| EH1 | (hardening) the splitter's one proof check (E's bonus) paid at the pool's price |
| EP7 | closed: the two unused seats' budget back to governance exactly; the budget empty |

Last run (`d659cd3f…`, 90 days): live 8 of 8, hardening 9 of 9.

Control: the same battery (at a 30-day qualifying time) on an earlier build of this source,
`1857c227…`, with the floor comparison removed (F43, `e099368b…`) turns F2, S1,
S2, S3, S6 and R1 red: the seats that went below the floor are paid (three bonuses into the
pool instead of one), and only the charge comes back at the close.

```
cd verification/pool-campaign
POCKET_IC_BIN=<pocket-ic-server 13.0.0> POOL_REPO=<pool snapshot> POOL_WASM=<df8453a9 module> \
ICP_LEDGER_WASM=<ledger.wasm.gz> ICP_INDEX_WASM=<ic-icp-index-canister.wasm.gz, ic rev 69b75506> \
MPV_SPLITTER_WASM=<repo>/build/splitter.wasm MPV_MOCKS_DIR=<repo>/build/test \
[POOL_KIND=hardening] cargo run --release --bin splitter_campaign_battery
```

## 4. Planted faults

`verification/planted_faults.py` copies the source, plants one defect, builds, and runs the
logic battery and the mock suite. Each fault names the checks that must turn red. A fault
that turns none of them red is reported as not caught. A control run of the clean tree goes
first (F0), and the run stops unless it is green on both. The suite runs in its own process
group, which is stopped once the suite exits, so a suite that fails part-way cannot hold the
harness.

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
| F21 | an anonymous ingress claim is accepted by inspect | I1, CE6 |
| F22 | `tick`, `bind` and `reconcile` accepted as ingress | I3 |
| F23 | a top-up not answered finally is dropped at the next period | N3, N5 |
| F24 | the share-out writes every credit in one message | S2, S4 |
| F25 | credits queued for writing are not counted in the books | S4 |
| F26 | the private holders' share is not split out | logic, PH11 |
| F27 | a yield payment leaves the reserve untouched | PH13, K-PH1 |
| F28 | a yield account accepted without the pool naming it | PH5, PH8 |
| F29 | a token other than ICP may be paid to the SNS treasury | PH3 |
| F30 | the campaign opens without its budget | CA1 |
| F31 | the qualifying time is not waited out (the clock's wait and the history's both removed) | CA17 |
| F32 | a refund sends the whole balance, leaving nothing for its fee | CA8, CA10, CA19 |
| F33 | a note the verifier refused is retried forever | logic, CA8 |
| F34 | a pending shield is never resumed | CA8, CA23 |
| F35 | the budget goes back while the window is open | CA24a |
| F36 | one principal may take two seats | logic, CA16 |
| F37 | seats can be taken after the window closes | logic, CA27, CW7 |
| F38 | a funding transfer whose reply was lost is sent again as a new transfer | CA18, CA20 |
| F39 | a pull too old to ask is taken as not landed without reading the seat's balance | CW3 |
| F40 | the migration gives the private holders a share the DAO never voted | UF6 |
| F41 | the migration loses the purpose of a transfer in flight | UF7, UF8 |
| F42 | the private holders' reserve is left out of the books | K-PH1, K-PH2 |
| F43 | the history is gone through but the floor never compared | logic, CF2, CF4, CF7, CH8 |
| F44 | a seat that went below the floor is paid anyway | CF4, CF7 |
| F45 | a seat keeps counting in the floor after its end | logic, CF5, CF6 |
| F46 | the floor leaves out the pool's value at the opening | logic, CF1 |
| F47 | a refused deposit note is refunded without the charge | CA10, CA11, CA26 |
| F48 | a refund before the deposit reached the pool leaves the principal bound to its seat | CA14 |
| F49 | a shield to a pool that charges is sent without the cycles | CA8, CA13 |
| F50 | a pool may charge any price for a proof check | CW1 |
| F51 | a fee sweep counts as a holder's withdrawal | logic, CH7 |
| F52 | a seat is judged before the history reaches its end | CH3 |
| F53 | the transactions are not checked against the index's balance | CH4, CH5 |
| F54 | a seat is not judged at the moment it starts to count | logic |
| F55 | the opening takes any account as the pool's | CH1 |
| F56 | the opening takes an index of any ledger | CH1 |
| F57 | the floor's base is the account's balance now, not at the moment the campaign counts from | CE3 |
| F58 | a transfer in that the pool did not pull (no note made) takes a seat | logic, CE1, CE4 |
| F59 | a shield one e8s short of the minimum takes a seat | logic, CE1, CE4 |
| F60 | anyone may claim a seat taken by an earlier shield | logic, CE6 |
| F61 | one payer's shields take several seats (in the validator's preview) | logic, CE1 |
| F62 | the deposits of joins after the opening take seats of their own | CE11 |
| F63 | joins are taken before the history reaches the opening | logic, CE2 |
| F64 | an unclaimed seat is forfeited without waiting for its qualifying time | CE12 |
| F65 | a transaction at exactly the moment counted from is put before it | logic |
| F66 | the opening's history is not checked against the index's balance | logic |
| F67 | the opening's history is not checked for block order | logic |
| F68 | a seat taken by an earlier shield counts only after the join delay | CE5 |
| F69 | a seat may be claimed after its qualifying time | logic |

The suite writes its report after every check. A fault that stops the suite part-way (a
call that should succeed traps) still shows which named checks failed before the stop; the
fault counts as caught only through its named checks, or, if none ran, through the stop
itself, which the table marks.

Result of the last run, on the module above (`verification/planted_faults.py`, all 71
entries, run 2026-11-28, the clean tree's control F0 green first):

| Fault | Its named checks that turned red |
|---|---|
| F0 | nothing (the clean tree, control) |
| F1 | logic, P9 |
| F2 | logic, P10, P15 |
| F3 | logic, P11, P27 |
| F4 | logic, C1 |
| F5 | logic, B4 |
| F6 | B5 |
| F7 | C9e |
| F8 | logic |
| F9 | logic |
| F10 | Y7b, Y7c |
| F11a | C7u, K2a |
| F11b | K7 |
| F12 | Y4, Y7, Y9 |
| F13 | H5 |
| F14 | logic |
| F15 | nothing (expected, see the table above) |
| F16 | D10, D11 |
| F17 | R2, R3 |
| F18 | C6b |
| F19 | X1, X2, X4, X5 |
| F20 | X3, X4, X5 |
| F21 | I1, CE6 |
| F22 | I3 |
| F23 | N3 |
| F24 | S2, S4 |
| F25 | S4 |
| F26 | logic, PH11 |
| F27 | PH13, K-PH1 |
| F28 | PH5, PH8 |
| F29 | PH3 |
| F30 | CA1 |
| F31 | CA17 |
| F32 | CA8, CA10, CA19 |
| F33 | logic, CA8 |
| F34 | CA8, CA23 |
| F35 | CA24a |
| F36 | logic, CA16 |
| F37 | logic, CA27, CW7 |
| F38 | CA18, CA20 |
| F39 | CW3 |
| F40 | UF6 |
| F41 | UF7 |
| F42 | K-PH2 |
| F43 | logic, CF2, CF4, CF7, CH8 |
| F44 | CF4, CF7 |
| F45 | logic, CF5, CF6 |
| F46 | logic, CF1 |
| F47 | CA10, CA11, CA26 |
| F48 | CA14 |
| F49 | CA8, CA13 |
| F50 | CW1 |
| F51 | logic, CH7 |
| F52 | CH3 |
| F53 | CH4, CH5 |
| F54 | logic |
| F55 | CH1 |
| F56 | CH1 |
| F57 | CE3 |
| F58 | logic, CE1, CE4 |
| F59 | logic, CE1, CE4 |
| F60 | logic, CE6 |
| F61 | logic, CE1 |
| F62 | none of its named checks ran: CF1, CF2 red, then the suite stopped |
| F63 | logic, CE2 |
| F64 | CE12 |
| F65 | logic |
| F66 | logic |
| F67 | logic |
| F68 | CE5 |
| F69 | logic |

70 of the 71 entries are caught and F15 is the expected miss. 68 turn red through at least one
of their own named checks. F62 is caught through the suite stopping: CF1 and CF2 turn red and
the suite then stops before its named check CE11 runs.

The seat waits for two things before it is paid: the clock, and the history reaching the
seat's end. The history never runs ahead of the clock (it stops 1 ns before the index's
newest block), so the clock's wait alone cannot be seen; F31 removes both, and F52 the
history's alone.

## 5. The shielded ledger patch

See `docs/LEDGER-PATCH.md` §3.
