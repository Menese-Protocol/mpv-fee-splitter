# Design

The canister that takes in the fees of the shielded ledgers governed by the Menese Privacy
SNS (MPV) and pays them out in the shares the DAO sets.

## 1. What it does

Each period it:

1. **collects** the protocol fees from every shielded ledger on its list (ICP from the ICP
   ledger, ckBTC from the ckBTC ledger, and any ledger the DAO adds later);
2. **tops up cycles** for every canister of the DAO, paying in ICP through the cycles minting
   canister, before anything else is shared;
3. **splits** what is left of each token into five shares:

| Share | Goes to | At installation |
|---|---|---:|
| stakers | staked MPV, by voting power | 65% |
| buy-back | buying back MENES, which is then burnt | 20% |
| DAO | DAO development, the SNS treasury | 10% |
| voters | governance rewards, to neurons that voted in the period, by voting power used | 5% |
| private holders | the holders of private balances in the shielded ledgers (§13) | 0% |

The shares, the period, the cycle targets and the ledger list are changed only by SNS
proposals. There is no admin key, no controller but SNS Root, and no method that sends value
anywhere except along the routes above and the deposit campaign's (§14), whose budget the
DAO sends to its own account.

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
- **Record**: split each token into the five shares, and the two neuron shares across the
  neurons. Each neuron's amount is added to what it may claim. Rounding always goes down; the
  remainder stays unshared and is part of the next period. The first message fixes every
  amount and queues the credits; later messages write them, 5,000 per message, so no message
  comes near the instruction limit however many neurons the SNS has (measured: 6% of the
  per-message limit at 40,000 neurons). Queued credits count as owed from the moment they
  are fixed.
- **Treasury**: the DAO share in ICP goes to the SNS treasury account. A token the SNS
  treasury cannot hold (any token but ICP and MPV) is kept in a DAO reserve that only a DAO
  proposal can move. The private holders' share of each token goes to that token's yield
  account, if the DAO has set one (§13).
- **Done**: the period is closed. Each period runs at most once.

A failure at any step leaves the period at that step; the next tick resumes it. No step
moves value without first recording what it is about to move.

## 5. Shares and rounding

Shares are basis points that must add up to 10,000. A pool of `A` is split as
`floor(A × s / 10,000)` for the four fixed routes (buy-back, DAO, voters, private holders)
and the rest to stakers, so the five shares add up to `A` exactly. Within the staker and voter shares, neuron `n` with weight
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
| `dao_set_yield_account` | `validate_set_yield_account` | where the private holders' share of a token is paid, or that it stays in its reserve (§13) |
| `dao_open_campaign` | `validate_open_campaign` | opens the deposit campaign, once (§14) |
| `dao_close_campaign` | `validate_close_campaign` | closes the campaign's window early; seats already taken carry on (§14) |

Every validator refuses until the splitter is bound, and every method checks again what its
validator checked, because the state may have moved between the vote and the execution.

The splitter's only controller is SNS Root, so its module changes only by an SNS upgrade
proposal. The arguments given at installation (the ICP ledger, the CMC, NNS SNS-W, the MENES
ledger and pool, the first configuration and ledger list) are read once; an upgrade ignores
them.

## 11. Who may send ingress messages

`inspect` refuses, before they run: a `claim` or a `campaign_join` from the anonymous
principal, and `tick`, `bind`, `reconcile` and `campaign_books` from anyone. Those four are
open to canisters, and the timer runs `tick` itself. The `dao_` methods and their validators answer only to bound governance, as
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
committed = owed + credits queued + reserves (DAO, buy-back, private holders) + in flight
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

The deposit campaign keeps its money out of these books: its budget and its seats are
subaccounts of their own (§14), and `campaign_books()` checks them separately.

## 13. The private holders' share

The private holders' share is paid to the shielded ledger that holds the token, which adds it
to the value behind its notes. Each private balance then grows with the fees, by its share of
the pool; the share-based notes and how a holder spends the larger balance are the shielded
ledger's design. The splitter only decides where the share goes.

- **Record** puts the share into the token's private holders' reserve. It counts as committed
  from that moment, like the other reserves.
- **Treasury** pays the whole reserve, less one fee, to the token's yield account, if the DAO
  has set one. It is written first as a transfer like any other (`yield/<period>/<token>`,
  §12), so a lost reply is repeated exactly and never paid twice. A reserve at or below one
  fee waits for the next period.
- **Without a yield account** the share stays in the reserve. It is not shared again and
  nothing pays it out; it is paid in full once the DAO sets an account.

`dao_set_yield_account({token; to})` sets the account. The validator and the method both
accept only:

- `to = null`, which stops the payments; the share then stays in the reserve;
- governance's main account, the SNS treasury, for ICP only;
- or the account that the shielded ledger on the list for that token names as its own
  `yield_account()`. This is read from that ledger when the proposal is validated and again
  when it executes.

No other destination is possible, so a proposal cannot send the share to an account that
only looks like a pool.

## 14. The deposit campaign

A one-time campaign brings ICP into the shielded ICP ledger and keeps it there. A fixed
number of seats is offered, one per principal. A seat's deposit is shielded into the pool at
the join, as a note the joiner's own app built. The seat then qualifies for a fixed time. If
the pool stayed at or above the campaign floor at every moment of that time, the splitter
shields a fixed bonus into the pool for the joiner, as a second note of the joiner's.
Only the joiner can spend either note, and the joiner may spend the deposit at any time: the
floor is what spending it early costs.

**The floor.** `floor = openValue + floorBps / 10,000 × (the deposits of the seats counting
at that moment)`. The pool is measured on the ICP ledger: its account (`{pool, poolSubaccount}`,
for 3pwrb the default account) holds the holders' value and the pool's unswept fees.
`openValue` is that account's balance at `countsFrom`, the moment the campaign counts from
(a parameter: not after the opening, at most one qualifying time before it).

**The opening's history.** At the opening the splitter reads the account's whole history from
the index, newest first, down to its first transaction (at most 100 pages of 1,000). It must
be complete and in order (block ids strictly falling, times never rising, every transaction
timed) and add up, from 0, to the index's own balance; otherwise the opening is refused and
nothing moves. `openValue` is what the transactions before `countsFrom` add up to, and the
history is anchored at the last of them, so every transaction from `countsFrom` on is gone
through and judged. A transaction that moves nothing for the account (an approve naming it as
spender) can be missing without changing any of this; one that moves its balance cannot. The
fold is `Logic.openingPage` / `Logic.openingResult`, the same code the logic tests and the
mainnet check run.

**Shields before the opening.** A transfer into the account pulled by the pool itself
(`spender` = the pool's default account: a shield, which made a note) of at least the minimum
deposit, with `countsFrom ≤ time < opening`, takes a seat when the history goes through it:
in block order, one per paying account, while seats are left. Such a seat is `#Unclaimed`; it
counts in the floor from its own block's time (no 300-second delay: its time is the ledger's)
and is decided at that time plus the qualifying time, like a join at that moment. Joins are
refused until the history has passed the opening, so these seats are taken first. The ledger
names only the paying account, so the payer claims the seat with
`campaign_claim_deposit({ block; from_subaccount; bonus_note })`: the caller's account
identifier with that subaccount must be the one that paid; one seat per principal; before the
seat's end; the bonus note checked against the pool's note shape as at a join. Claiming moves
no money. An unclaimed seat at its end is forfeited and its budget returned. The shields of
joins after the opening come from the seats' own subaccounts after the opening and take no
seat of their own.

**The history.** The NNS ICP index (`qhbym`, a parameter checked at the opening to serve the
splitter's ICP ledger) serves every transaction of the account with its time. The splitter
goes through them in block order and holds the value after each one to the floor of that
moment. The value is the account's balance with every fee sweep added back: a transfer from
the account to the pool's treasury account (read from the pool's `protocol_fee_status` at the
opening) is the pool moving its own revenue, not a holder's money, and counts 0. Every other
movement counts as it is. Nothing is sampled: a withdrawal put back a second later is a
moment below the floor like any other.

A seat counts from 300 seconds after the splitter saw its deposit land (its ledger block is
then certainly earlier, whatever the two subnets' clocks say) until its qualifying time ends.
It is judged at every transaction while it counts and at the moment it starts to count (when
the floor rises by its deposit). A moment below the floor marks every seat counting then that
is not marked yet, with that moment: its time, the value, the floor, the seats, and the ledger
block of the transaction (none for a start). A seat that is paid or forfeited has stopped
counting, so the floor follows only the deposits still in their qualifying time.

**Catching up.** The splitter goes through the history at least once a day while the campaign
can take or judge a seat, and every minute while a seat's time is up and the history has not
reached its end. A catch-up starts from the index's progress: the time of the newest ledger
block the index holds (`query_blocks` on the ledger), less 1 ns, bounds it, since every block
up to that time is in the index and every later block is later. The account's transactions
are read newest first, 1,000 a call, five calls a tick, back to the last one gone through.
They must then add up, from the last balance, to the index's own balance for the account; a
gap, a skewed balance, an out-of-order block or a missing time stops the catch-up with the
reason in `history.error`, and nothing is judged on it. Those up to the bound are gone through;
later ones wait for the next catch-up. A seat whose time is up is judged only once the
history has reached its end: it waits, neither paid nor forfeited, while the index is behind.

The floor measures the pool as a whole: money that other holders take out counts the same as
a joiner's own. With `floorBps` at 9,000, the pool can lose up to a tenth of the qualifying
deposits before any seat is marked.

**Money.** The budget never touches the splitter's main account, so the fee books in §12
never see it.

- The budget is the subaccount `campaign_funding_account()`, funded by an SNS treasury
  transfer proposal.
- Each seat has a subaccount of its own (`taggedSubaccount("mpv-campaign-seat", i)`).
- For a ledger fee `f` and a bonus `b`, a paid seat costs the budget `b + 3f`: it sends
  `b + 2f` (the bonus, the pool approve's fee, the pool's transfer_from fee) and pays the
  transfer's fee. Opening needs `seats × (b + 3f) + f`, the last fee being the return's. For
  10 seats of a 50 ICP bonus at the ICP fee of 10,000 e8s that is 500.0031 ICP.

**Opening.** `dao_open_campaign(params)` takes the shielded ICP ledger, the number of seats,
the minimum deposit, the bonus, the qualifying time, the window, the floor share, the
refused-note charge and any principals excluded. It opens only:

- once;
- for a shielded ledger on the list that holds ICP, and that answers its `status`;
- with parameters inside their bounds: 1 to 100 seats; a minimum deposit worth more than ten
  fees and a bonus worth more than three, both fitting a note value; a qualifying time and a
  window of at least an hour each; a floor share of 0 to 10,000 basis points; a refused-note
  charge of at most 1% of the minimum deposit;
- when the budget's balance on the ICP ledger is at least what the campaign needs.

**Joining.**

1. The joiner approves the splitter for `deposit + 3f`.
2. The joiner calls `campaign_join` with the two notes.
3. Before a seat is written, the call is refused if:
   - the caller is the anonymous principal, the splitter itself, or excluded;
   - it is outside the window;
   - the history has not yet been gone through to the opening (the shields before it take
     their seats first);
   - every seat is taken, or the caller already holds one;
   - the deposit is below the minimum;
   - either note is malformed or does not fit the pool's note shape, read from the pool;
   - the two notes share a commitment.
4. The call then drives the seat as far as the deposit shield and answers with where it
   stands: qualifying (with the time the bonus is due), refused, or still in progress and
   carried on by the timer.

**A seat.** Each seat is a state machine. Its state is written before every call, and every
ledger transaction carries a `created_at_time` fixed before its first attempt.

```
Pulling → Approving → ShieldDeposit → Qualifying → Funding → ApprovingBonus → ShieldBonus → Done
                          ↘ Charging → Refunding → Refunded        ↘ Forfeited
```

- **Pulling.** The seat's subaccount pulls `deposit + 2f` from the joiner
  (`icrc2_transfer_from`).
  - When the ledger can no longer tell whether an earlier attempt landed, the seat's balance
    decides.
  - A refusal that means nothing moved (no allowance, no funds) frees the seat, and the
    principal may join again.
- **Approving, ApprovingBonus.** The seat approves the pool for the note's value and one fee,
  valid for seven days. An expired or too-old approval is replaced with a fresh one. After 20
  failed attempts the seat goes to Refunding.
- **ShieldDeposit, ShieldBonus.** The splitter calls the pool's `shield` with the joiner's
  note. The pool pulls the value and one fee, emptying the seat's subaccount exactly.
  - A pool that charges for its proof checks (the pools' hardening release) states its price
    in `forged_proof_guard_status().settings.verify_price`. The splitter attaches exactly that
    many cycles to each shield, up to a cap of 100 B cycles; above the cap the shield is not
    sent, and the seat waits with the reason. A pool that states no price (the release before
    it) is called with no cycles.
  - The pool's answer is classified: accepted (the note is in the tree); an intent in flight
    (driven with `resume_shield`); the pool's single slot busy, a passing condition, or the
    free path's work or budget refused (tried again); the pool's token transfer had no effect
    (tried again as a fresh call, up to eight times); the pool's verifier refused the proof or
    the note's shape (refused).
- **Qualifying.** Starts when the deposit note is accepted; lasts `qualifySeconds`. Nothing
  moves.
- **Funding.** The budget sends `b + 2f` to the seat. If the budget cannot pay, or the
  transfer fails 20 times, the seat is forfeited.
- **Charging.** A deposit note the pool refused after checking its proof costs the pool a
  verification, paid in cycles. The refused-note charge goes from the seat to the budget,
  then the seat refunds. One charge is sent per refused note; if it cannot be sent after 20
  attempts the refund goes ahead without it.
- **Refunding.** What the seat holds, less one fee, goes back to the joiner in plain ICP. A
  seat whose deposit never reached the pool frees its place and its principal; a refused bonus
  note leaves the deposit note the joiner's and refunds the bonus as ICP.
- **Forfeited.** The seat was marked by a moment below the floor, or its bonus could not be
  paid from the budget.

**Closing.** The window closes at its end, or early by `dao_close_campaign`. Once it is
closed, no seat is still to be funded and none is being charged, the budget's balance, less
one fee, goes back to the SNS treasury (memo `campaign-return`). That balance is the parts of
the unused and forfeited seats, the refused-note charges, and anything sent to the budget
beyond its need.

**Books.** `campaign_books()` reads the ledger: the budget must hold the part of every seat
that may still be paid (taken and not yet funded or settled, or not taken while seats can
still be taken), and the return's fee. `campaign_status()` shows the campaign (its opening
value and its history: how far it has gone, the transactions gone through, the moments below
the floor, the moment closest to it, and why a catch-up stopped if one did) and each seat:
its owner, its subaccount, its deposit, its stage, the time it qualifies, the moment that
marked it if any (with its ledger block), and the pool's last answer. It does not show the
notes.

**What the campaign shows.** A seat is public: its owner, its deposit and its subaccount, and
the pool's public log of the shields from that subaccount. A campaign shield therefore links
the joiner to the notes' commitments and values. A shield from the joiner's own account would
show the same link. Spending the notes later is as private as for any other note.

## 15. Upgrades

This module upgrades the first installed module (`daccbe9b…`). It carries a migration
(`src/Migration.mo`) that:

- adds the private holders' share at 0;
- adds a 0 private holders' share to every recorded period;
- maps the purpose of every written transfer, case for case.

A migration over containers whose types change runs once. Installing this module over
itself is refused by the IC as a memory-incompatible upgrade. Nothing changes, because the
IC rolls the upgrade back. The next release is therefore built without this migration.
`verification/next_module.sh` builds that release from this tree, and the checks confirm
both rules:

- it upgrades from this module;
- it cannot be installed directly over the first module.
