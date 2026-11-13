# Shielded ledger patch: the fee recipient collects its own fees, and the DAO administers

The splitter collects protocol fees from the live shielded ledgers with the ledgers' own
fee rail. On the modules live today, only the ledger's administrator may move fees along
that rail. This patch makes two changes, the same on both ledgers:

1. the owner of the configured fee recipient may move the fees along the rail too (§1);
2. once the MPV SNS exists, the ledger's administrator becomes SNS governance, by itself,
   once and for good, and the key that configured the ledger loses the role (§5).

Nothing else changes.

| Ledger | Live module (sha256) | Source of the live module | Patched module (sha256) |
|---|---|---|---|
| ICP shielded ledger `3pwrb` | `f8c99f927f8441835ce96be532a469cb3123a243cf5e3460f2ab0ca3b9d67560` | export `src-05af6db` | `df8453a91cda7dc894024219ecfcabdbc1dc6660b37138d551eca4a24e52be6e` |
| ckBTC shielded ledger `g5hy5` | `961ac2e1eaa3df23c9e952f6c3530e672718f5ecec1b75efcae7d014e76d52b8` | `14120f6` (merge of PR #4) | `4c26e0669b33f03679fc9fa11e8aa06e760b4b8beccf54edf601022d8a08014b` |

The live hashes were read from the IC with `dfx canister info --network ic`. Both are
rebuilt byte for byte from source (below) before the patch is applied. Nothing here has been
installed anywhere but PocketIC.

## 1. The recipient collects

`src/Main.mo`, in both trees:

```motoko
/// Who may move protocol fees along their one route (revenue -> this ledger's treasury
/// subaccount -> the recipient set by set_protocol_fee): the administrator, or the owner of
/// that recipient account, so a fee splitter the DAO controls can collect its own fees. The
/// recipient's owner can neither choose a destination nor touch user money: the destination is
/// the administrator's, and both calls move only protocol revenue and treasury. Never the
/// anonymous principal, whatever the recipient says.
func mayCollectProtocolFees(caller : Principal) : Bool {
  if (isAdministrator(caller)) return true;
  if (Principal.isAnonymous(caller)) return false;
  switch (protocol_fee_recipient) { case (?r) Principal.equal(r.owner, caller); case null false }
};
```

`protocol_fee_sweep` and `protocol_treasury_withdraw` call `mayCollectProtocolFees(caller)`
where they called `isAdministrator(caller)`. Their refusal text stays
`REJECT:not-administrator`, so callers that match on it see no change.

What does not change:

- `set_protocol_fee` (the schedule, the cap checks, the recipient) stays administrator only.
  The recipient's owner cannot redirect anything: a withdrawal always goes to the recipient
  the administrator set.
- Both calls run on the same crash-safe intent rail as before: `amount + token fee` is
  reserved before the token transfer, the intent id is derived from the caller, the amount
  and `created_at_time`, a repeated call is answered from the ledger's record, and the
  treasury is credited only when the token block is seen.
- No user balance, note, nullifier or pool value is reachable from either call.
- This change adds no stable variable: with it alone, the `.most` stable-type signatures of
  the live and the patched module are byte-identical on both trees (12,157 bytes each). The
  binding (§5) adds two, and `moc --stable-compatible` accepts live → patched with both.

The diffs are `ledger-patch/recipient-patch-g5hy5.diff` and
`ledger-patch/recipient-patch-3pwrb.diff`; their changed lines are identical. Commits:
3pwrb `b5fdc06` on top of `f4d53a6` (the export), g5hy5 `b615b3c` on top of `14120f6`. The
binding (§5) is `ledger-patch/binding-patch-3pwrb.diff` and
`ledger-patch/binding-patch-g5hy5.diff`, changed lines identical: 3pwrb `01fcd79`, g5hy5
`3ca5ce0`. The patched modules in the table above are built from those commits.

## 2. Rebuilding the live modules first

A patch tested against a module that is not the live one proves nothing about the upgrade,
so both live modules are reproduced exactly first:

| Ledger | Command (moc 1.4.1, mops core 1.0.0, sha2 0.1.9) | Result |
|---|---|---|
| 3pwrb | `moc $(mops sources) src/Main.mo --public-metadata candid:service --public-metadata candid:args` on `src-05af6db` | `f8c99f92…` = live |
| g5hy5 | `moc $(mops sources) src/Main.mo --public-metadata candid:service` on `14120f6` | `961ac2e1…` = live |

The patched modules are built with the same command and the same metadata flags on the
patched tree (both changes, §1 and §5). Without the metadata flags, 3pwrb's source builds to `518594937f…`: the
flags are part of the reproduction.

## 3. Tests

Both trees carry a protocol-fee battery (`soak/src/bin/protocol_fee_battery.rs`) that runs
on PocketIC with the real ICP ledger module. It first runs every check against planted
defects, each of which must turn a check red, and then runs them all against the patched
module, where all must pass. Two checks are new:

- **P11, the recipient collects.** A stranger, the anonymous principal and a recipient that
  was replaced are all refused. The recipient's owner cannot change the schedule. The
  recipient's owner sweeps and withdraws exactly the amounts asked, the treasury and the
  recipient's balance move by exactly those amounts plus fees, and an anonymous recipient is
  still refused.
- **P12, upgrade from the live module.** Install the live module's bytes (as read from the
  IC and rebuilt above), set a schedule and a recipient, earn fees, sweep part. Check that
  the live module refuses the recipient. Upgrade to the patched module. Every fee field
  (schedule, recipient, revenue, treasury, custody) must be exactly what it was. A transfer
  after the upgrade must still be charged, and the recipient must now collect.

Three more checks cover the binding (§5):

- **P13, bound once to SNS governance.** Shared control (NNS Root still a controller), a
  sole controller that is not an SNS root, a root whose `list_sns_canisters` does not name
  the ledger, and a root NNS SNS-W does not list are all refused. Then the ledger binds, once:
  the old administrator is refused, governance sets the fee schedule through
  `dao_set_protocol_fee`, and a second binding attempt changes nothing.
- **P14, upgrade from the live module, then bind.** Install the live module's bytes, upgrade
  to the patched module: the configuring principal stays administrator until the binding,
  every fee field is unchanged, and after the binding governance is the administrator with
  the state unchanged.
- **P15, a stuck intent resumed by proposal.** A sweep crashed mid-intent and past the attempt
  limit is resumed once by governance through `dao_resume_prepaid`; the old administrator, a
  stranger and the recipient's owner are refused that method.

Planted defects guard the new checks: **J** opens the rail to any caller (must turn P11
red), **K** refuses the recipient (P11 and P12), **L** makes the revenue transient so an
upgrade loses it (P12), **M** binds without the SNS-W listing (P13), **N** lets the ledger
bind twice (P13), **O** keeps the old administrator after the binding (P13, P14, P15).

The ckBTC tree also runs `soak/src/bin/ckbtc_token_leg_battery.rs` with the ckBTC ledger
module live on mainnet (`sns_ledger.wasm.gz`, sha256 `354dd6ec…`), which produces legacy
blocks. **K7** and **K8** repeat P11 and P12 there: fees earned by real ckBTC unshields,
collected by the recipient, block-verified against legacy blocks, before and after an
upgrade from the live g5hy5 bytes. Planted defects J, K and L are applied the same way.

| Run | Result |
|---|---|
| 3pwrb protocol-fee battery, live `f8c99f92…` → patched | 15/15 green, 21/21 planted reds |
| g5hy5 protocol-fee battery, live `961ac2e1…` → patched | 15/15 green, 21/21 planted reds |
| g5hy5 ckBTC token-leg battery with K7, K8, live ckBTC ledger module | 7/7 green, 13/13 planted reds |

The battery builds its own patched module from source without metadata flags (3pwrb
`0a7435e5…`, g5hy5 `34768cf7…`, each equal to a plain `moc` build of the patched tree).
Metadata sections are custom sections and do not change the code or the stable types. `moc
--stable-compatible` accepts live → patched on both trees, checked on the exact patched
sources.

## 4. What the splitter has to live with

The patch makes the splitter a caller of the fee rail, so two properties of the ledger's
rail now apply to it:

- **One pending intent per ledger.** The rail has a single pending slot, which
  `prepaid_fee_deposit`, `prepaid_fee_withdraw`, `prepaid_fee_collect` and the two fee
  calls share. While a splitter intent is pending (its token transfer has not been seen),
  those calls are refused with `REJECT:pending-prepaid-mutation`, as they are today for the
  administrator's own sweeps. The splitter drives its own pending intent first
  (`resume_prepaid`) and stops collecting from that ledger for the period after 8 attempts.
  The fees stay in the ledger and are collected next period.
- **32 attempts per intent.** After 32 attempts at one intent, the ledger refuses further
  retries by anyone but the administrator (`PENDING:prepaid-attempt-limit`), without
  cancelling the intent. If the token ledger were unreachable long enough for the splitter
  to use all 32, only the ledger's administrator could finish that intent. With this patch
  the ledger's administrator is SNS governance once bound (§5), and `dao_resume_prepaid`
  resumes the intent by proposal.

## 5. The administrator binds to SNS governance

The SNS governance canister does not exist before the NNS proposal is submitted, so the
ledgers cannot be handed to it in advance. Instead each ledger binds itself after genesis,
the way the splitter does, with no key and no call from anyone: a timer, every 60 seconds,
until bound.

1. `canister_info` on itself: SNS root must be its **sole** controller. During the swap NNS
   Root shares control and nothing happens; if the swap aborts the ledger goes back to its
   fallback controllers, unbound.
2. That controller's `list_sns_canisters` must name this ledger among the SNS's dapp
   canisters, with the SNS's governance and ledger.
3. NNS SNS-W's `list_deployed_snses` must list the same root, governance and ledger.

Then, once: `administrator := governance`, recorded with the root, governance, ledger and
time. Nothing ever unbinds or rebinds it: a changed answer from root later, a change of
controllers, an upgrade, none of them moves it. Until bound, the principal that configured
the ledger stays administrator, because setup needs it.

There is no public method that binds, so there is nothing for an ingress message to call.
`governance_binding()` reports the administrator, the binding and a note on why it is not
bound yet.

**After binding, every administrator gate answers to governance alone.** Governance acts
through proposals that call the ledger's generic-function targets:

| Method | Validator | Does |
|---|---|---|
| `dao_set_protocol_fee` | `validate_dao_set_protocol_fee` | the fee schedule and the recipient, with the same caps as `set_protocol_fee` |
| `dao_resume_shield` | `validate_dao_resume_shield` | resumes the pending shield intent, past the attempt limit |
| `dao_resume_unshield` | `validate_dao_resume_unshield` | the same for the pending unshield intent |
| `dao_resume_prepaid` | `validate_dao_resume_prepaid` | the same for the pending prepaid intent (the fee rail) |

Each method traps on refusal, so a proposal whose call was refused is recorded as failed.
The existing administrator methods keep their checks and answer to governance as the
administrator too; the queries gated on the administrator answer only to governance.

The new state is two stable variables (the binding and its note): `admin_binding`, an
optional record of root, governance, ledger and the time, and `admin_bind_note`. The live
signatures (12,157 bytes) gain exactly those lines (12,343 bytes), so the module upgrades
both live modules in place: `moc --stable-compatible` accepts live → patched on both trees.
