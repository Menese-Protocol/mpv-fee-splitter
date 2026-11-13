# Design

The canister that takes in the fees of the shielded ledgers governed by the Menese Privacy
SNS (MPV) and pays them out in the shares the DAO sets.

## 1. What it does

Each period it:

1. **collects** the protocol fees from every shielded ledger on its list (ICP from the ICP
   ledger, ckBTC from the ckBTC ledger, and any ledger the DAO adds later);
2. **tops up cycles** for every canister of the DAO, paying in ICP through the cycles minting
   canister, before anything else is shared;
3. **splits** what is left of each token:

| Share | Goes to |
|---:|---|
| 65% | staked MPV, by voting power |
| 20% | buying back MENES, which is then burnt |
| 10% | DAO development, the SNS treasury |
| 5% | governance rewards, to neurons that voted in the period, by voting power used |

The shares, the period, the cycle targets and the ledger list are changed only by SNS
proposals. There is no admin key, no controller but SNS Root, and no method that sends value
anywhere except along the routes above.

## 2. Binding to the DAO after genesis

The splitter is created and installed **before** the SNS exists, so its id can be listed
among the SNS's dapp canisters and its module hash checked by voters. The SNS governance,
root and ledger ids do not exist yet at installation, so they cannot be arguments.

The splitter learns them from the platform, not from a caller:

The controllers change in three steps, all made by NNS canisters:

| When | Controllers of the splitter |
|---|---|
| installed, handed over for the SNS proposal | NNS Root |
| SNS created, swap open (`register_dapp_canisters`) | SNS Root and NNS Root |
| swap committed (finalization, `take_sole_control_of_dapp_controllers`) | SNS Root only |
| swap aborted | the fallback controllers in the SNS proposal |

The splitter binds only in the third row:

1. It asks the management canister for its own `canister_info`, which lists its
   controllers. If there is not exactly one controller, it waits.
2. It asks that one controller for `list_sns_canisters`. A canister that is not an SNS root
   has no such method and refuses.
3. The answer must name that controller as `root`, list the splitter itself among `dapps`,
   and name a `governance` and a `ledger`.
4. NNS SNS-W (`list_deployed_snses`) must list an SNS with that root, governance and ledger.
   This is what rules out a canister that merely answers like an SNS root.
5. The binding is written once and never again: no method changes it, and an upgrade keeps
   it.

Until it is bound, every DAO-only method refuses, no period runs, and nothing is paid. The
binding is retried by the timer and by `bind()`, which anyone may call; nobody can choose
what it binds to, because the controller list and the SNS-W list are platform state. If the
swap aborts, the splitter is back with its fallback controllers, unbound and holding
nothing it owes, and can be offered to a new SNS as it is.

## 3. Fee intake

Each shielded ledger keeps its protocol fees in its own account (`protocol_fee_status`:
`revenue` in the pool account, `treasury` in a domain-separated subaccount) and pays them out
only to the `recipient` set by `set_protocol_fee`. The recipient is set to the splitter
before the SNS is submitted; the splitter's id exists by then.

Each period, for each ledger, the splitter moves the revenue to the ledger's treasury
(`protocol_fee_sweep`) and the treasury to itself (`protocol_treasury_withdraw`). Both run on
the ledger's crash-safe intent rail: the intent id is derived from the caller, the amount
and a `created_at_time` the splitter fixes before the first attempt, so a retry is answered
from the ledger's own record and never pays twice. These calls are best-effort, with a
300-second timeout: a lost reply costs nothing on that rail, and a ledger that never answers
cannot keep the splitter from being stopped for an upgrade.

A ledger is added to the list only for the token it says it holds
(`atomicity_status().token_ledger`); the validator and the method both ask it. The ledger-side change this needs is
recorded in `docs/LEDGER-PATCH.md`: the recipient may call those two methods, which today
only the ledger's administrator may.

## 4. A period

A period is a state machine, one step per message, its state written before every call:

```
Collect → Cycles → Measure → Snapshot → Record → Treasury → Done
```

- **Collect**: sweep and withdraw each ledger's fees, as above.
- **Cycles**: read every DAO canister's cycles from SNS Root (`get_sns_canisters_summary`)
  and top up each one under its floor to its target, ICP to the CMC with the `TPUP` memo, then
  `notify_top_up`. The transfer's block index is recorded before the notify, so a lost reply
  is notified again rather than paid again. The ICP spent on cycles is capped per period. A
  top-up the CMC has not answered finally (it keeps saying `Processing`) is carried into the
  next period and notified again there, every period until the CMC answers; a canister with
  such a top-up gets no second one.
- **Measure**: for each token, what may be shared is the balance less everything already
  owed (claimable shares, reserves, payouts in flight). Fees donated to the splitter are
  shared like any other.
- **Snapshot**: page through `list_neurons` and keep every neuron whose dissolve delay is at
  least the voting minimum, with its voting power, computed with the SNS's own formula and
  the DAO's own bonus parameters (§6). Neurons the holder canister still controls are passed
  over (§6).
- **Record**: split each token into the four shares, and the two neuron shares across the
  neurons. Each neuron's amount is added to what it may claim. Rounding always goes down; the
  remainder stays unshared and is part of the next period. The first message fixes every
  amount and queues the credits; later messages write them, 5,000 per message, so no message
  comes near the instruction limit however many neurons the SNS has (measured: 6% of the
  per-message limit at 40,000 neurons). Queued credits count as owed from the moment they
  are fixed.
- **Treasury**: the 10% in ICP goes to the SNS treasury account. A token the SNS treasury
  cannot hold (any token but ICP and MPV) is kept in a DAO reserve that only a DAO proposal
  can move.
- **Done**: the period is closed. Each period runs at most once.

A failure at any step leaves the period at that step; the next tick resumes it. No step
moves value without first recording what it is about to move.

## 5. Shares and rounding

Shares are basis points that must add up to 10,000. A pool of `A` is split as
`floor(A × s / 10,000)` for the three fixed routes and the rest to stakers, so the four
shares add up to `A` exactly. Within the staker and voter shares, neuron `n` with weight
`w_n` out of `W` receives `floor(S × w_n / W)`; the sum is at most `S`, and the difference is
carried. A share with no eligible weight (`W = 0`) is carried whole.

## 6. Who earns the 65%

Every neuron with a dissolve delay of at least the voting minimum, weighted by voting power:

```
stake  = cached_neuron_stake − neuron_fees + staked_maturity
d      = min(dissolve delay now, max dissolve delay)
d_vp   = stake + stake × d × max_delay_bonus% / (100 × max dissolve delay)
a      = min(age, max age for bonus)
ad_vp  = d_vp + d_vp × a × max_age_bonus% / (100 × max age for bonus)
vp     = ad_vp × voting_power_percentage_multiplier / 100
```

This is `rs/sns/governance/src/neuron.rs`, `Neuron::voting_power`, transcribed with the same
integer divisions in the same order; the PocketIC run checks it against the voting power
governance itself writes into every ballot.

**Neurons the holder canister controls earn nothing.** The holder canister (given at
installation) holds the MENES holders' 15% as genesis neurons until it hands each part to its
holder. A neuron on which the holder canister holds any permission at the snapshot is left
out of this share and of the 5%; the rest is shared among the others. A basket part earns
from the moment it is handed over, because the hand-over removes the holder canister's
permissions.

## 7. Who earns the 5%

Neurons that voted on proposals whose voting ended in the period, weighted by the voting
power they used: the `voting_power` of each yes or no ballot, summed over the period. Ballots
of neurons the holder canister controls at the snapshot are left out (§6).

SNS governance clears a proposal's ballots at the first reward event after the proposal
settles. The splitter therefore keeps its own record: it lists new proposals as they appear,
and reads each one's ballots with `get_proposal` until its voting has ended, once more just
after its deadline, and keeps the last reading. A proposal read after its deadline is final;
one whose ballots were cleared before such a reading keeps its last reading from before the
deadline, and the period's statistics count it as such. A proposal governance does not
answer for (an error, or a rejected call) is closed a day after its deadline with whatever
was last read, so it is never read forever.

## 8. Claims

Payouts are claimed, not pushed. A principal holding the `Disburse` or `DisburseMaturity`
permission on a neuron, as governance reports it at the time of the claim, may claim that
neuron's balance in a token, to an account of its choosing. A claim pays the balance less one
ledger fee, so the ledger debit equals what was owed, and a balance at or below one fee is
not paid (no dust transfers); it keeps growing until it is worth claiming. The destination
may not be the anonymous principal or the splitter itself, and a subaccount must be 32 bytes.

A claim is written before its transfer, with its `created_at_time`. If the transfer is
rejected or fails, the claim stays pending and its next attempt repeats it exactly, to the
same account, so a transfer that landed with its reply lost is answered `Duplicate` by the
ledger rather than paid twice.

## 9. Buy-back and burn

The ICP buy-back share accumulates in a reserve. A timer buys at irregular times (the delay
and the size are drawn from the management canister's randomness, within bounds the DAO
sets) on the MENES/ICP pool, and burns every MENES it holds by sending it to the MENES
ledger's minting account, read at runtime (`icrc1_minting_account`). A buy the price limit
refuses is not retried at a worse price; the reserve waits.

The pool pulls the ICP itself (`icrc2_transfer_from`), so what a buy spent is learnt from
the ICP ledger, never from the pool's reply. One buy is a state machine, written before
every call:

```
Approve → Swap → Check → (Revoke → done) | done | Held
```

- **Booking.** A buy of `size` books `size + 3 fees` out of the buy-back reserve into
  "in flight": the approve, the pool's `transfer_from`, and the revoke.
- **Approve** the pool for exactly `size + fee`, expiring in 24 hours, with a fixed
  `created_at_time`, so a retry is answered `Duplicate`. A `BadFee` returns the booking and
  books the buy again with the new fee. Any other refusal returns the whole booking.
- **Swap.** `buyMenes(size, minOut)` is called once per buy, with `minOut` from the DAO's
  price limit. The stage is moved to Check *before* the call, so a lost reply is never
  followed by a second call. The call is best-effort with a 300-second timeout, so a pool
  that never answers cannot hold the splitter's tick.
- **Check** reads the pool's remaining allowance:
  - some left: **Revoke** it with `approve(0, expected_allowance = left)`. Its success fixes
    the amount taken at `size + fee − left`; `AllowanceChanged` (the pool took more in the
    meantime) goes back to Check.
  - none left, read well before the approval expires (more than 10 minutes): the pool took
    all of it if the swap was called; if the swap was never called, the approve never landed
    and nothing was charged.
  - none left, read near or after expiry: a zero then cannot tell "taken" from "expired",
    so the buy is **Held**.
- **Done.** What the buy spent (fees included) leaves the books, and the rest of its booking
  goes back to the buy-back reserve. If a fee rose after booking, the difference is paid from
  the buy-back reserve, then the DAO reserve. This step never traps, because the ledger has
  already moved.
- **Held.** A held buy waits for `dao_resolve_buy({spent})`. The proposal states what the
  ICP ledger's blocks show the buy spent. The validator refuses more than was booked, and
  the method refuses while the pool still has a live allowance. While a buy is held no new
  buy starts; MENES already bought is still burnt.

The buy-back share of a token with no route to MENES (ckBTC today) accumulates in its own
reserve, which only a DAO proposal can move.

## 10. What only the DAO can do

Each is an SNS generic nervous system function: the DAO registers the method and its
validator once by proposal, and from then on governance calls the method when a proposal
executes. The caller must be the bound governance canister.

| Method | Validator | Changes |
|---|---|---|
| `dao_update_config` | `validate_update_config` | shares, period, cycle floor, target and cap, buy-back bounds, price limit |
| `dao_add_ledger` | `validate_add_ledger` | adds a shielded ledger to the list |
| `dao_remove_ledger` | `validate_remove_ledger` | removes one; its fees already collected stay shared |
| `dao_withdraw_reserve` | `validate_withdraw_reserve` | moves a DAO or buy-back reserve of a token with no route |
| `dao_resolve_transfer` | `validate_resolve_transfer` | closes a transfer whose outcome the ledger can no longer confirm: landed at a stated block, or did not land |
| `dao_resolve_buy` | `validate_resolve_buy` | closes a held buy with the ICP it spent, as the ICP ledger's blocks show |

Every validator refuses until the splitter is bound, and every method checks again what its
validator checked, because the state may have moved between the vote and the execution.

The splitter's only controller is SNS Root, so its module changes only by an SNS upgrade
proposal. The arguments given at installation (the ICP ledger, the CMC, NNS SNS-W, the MENES
ledger and pool, the first configuration and ledger list) are read once; an upgrade ignores
them.

## 11. Who may send ingress messages

`inspect` refuses, before they run: a `claim` from the anonymous principal, and `tick`,
`bind` and `reconcile` from anyone. Those three are open to canisters, and the timer runs
`tick` itself. The `dao_` methods and their validators answer only to bound governance, as
§10 says.

## 12. The books

Every outgoing transfer (claim, treasury share, top-up, reserve withdrawal) is written
before it is sent, with its `created_at_time` and memo, and repeated exactly until the
ledger answers. `Ok` or `Duplicate` settles it. `TemporarilyUnavailable`,
`CreatedInFuture` or a reject repeats it. `TooOld` means the ledger can no longer say
whether an earlier try landed, so the transfer is held as ambiguous until a DAO proposal
resolves it. Any other error means nothing moved, and the value goes back where it came from.

For each token, `reconcile()` reads the ledger balance and returns both sides:

```
committed = owed + credits queued + reserves + in flight
uncertain = the part of "in flight" whose outcome is not known yet:
            transfers already tried but not settled, ambiguous transfers, and the buy in progress
holds     = balance + uncertain ≥ committed
```

`uncertain` is there because a transfer whose reply was lost may already have left the
balance while the books still count it as in flight. Once every outcome is known,
`uncertain` is 0 and the check is the plain `balance ≥ committed`. The difference is the
unshared remainder, which the next period shares. A donation raises the remainder. The
splitter itself never lowers the balance below what it owes; the only way out is a transfer
it has written down first.
