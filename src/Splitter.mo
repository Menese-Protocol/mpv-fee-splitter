/// The Menese Privacy fee splitter. See docs/DESIGN.md.
///
/// Installed before the SNS exists, bound to it after genesis (bind), and from then on
/// changed only by SNS proposals (the dao_* methods). No admin key.
import Array "mo:core/Array";
import Blob "mo:core/Blob";
import Error "mo:core/Error";
import IC "mo:core/InternetComputer";
import Int "mo:core/Int";
import Iter "mo:core/Iter";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Nat32 "mo:core/Nat32";
import Nat64 "mo:core/Nat64";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";
import Time "mo:core/Time";
import Timer "mo:core/Timer";
import I "Ifaces";
import L "Logic";
import M "Migration";
import T "Types";

(with migration = M.run)
persistent actor class Splitter(init : T.InitArgs) = this {

  // ── Limits (fixed in code, so the module hash fixes them) ─────────────────────────
  let TICK_SECONDS : Nat = 15;
  let MAX_COLLECT_ATTEMPTS : Nat = 8;
  let MAX_NOTIFY_ATTEMPTS : Nat = 20;
  let OUTS_PER_TICK : Nat = 40;
  let BALLOT_READS_PER_TICK : Nat = 10;
  let PAGES_PER_TICK : Nat = 20;
  let NEURON_PAGE : Nat32 = 100;
  /// Neuron credits written per tick by the Record step (see stepRecord).
  let CREDITS_PER_TICK : Nat = 5_000;
  /// The approval's lifetime. The allowance is revoked right after the swap, so the expiry is
  /// only a backstop; a long one keeps a zero read far from it, where zero means "taken".
  let BUY_ALLOWANCE_SECONDS : Nat = 86_400;
  /// A zero allowance read closer to expiry than this is not trusted to mean "taken".
  let BUY_READ_MARGIN_NS : Nat64 = 600_000_000_000;
  /// buyMenes is a best-effort call: a pool that never answers cannot hold the tick.
  let POOL_CALL_TIMEOUT_SECONDS : Nat32 = 300;
  /// Shielded-ledger calls are best-effort too: their intent rail answers a repeated call from
  /// its record, so a lost reply costs nothing, and a ledger that never answers cannot keep the
  /// splitter from being stopped for an upgrade.
  let ZK_CALL_TIMEOUT_SECONDS : Nat32 = 300;
  let UNREADABLE_CLOSE_SECONDS : Nat64 = 86_400;
  let NS : Nat = 1_000_000_000;

  // Checked at installation. On an upgrade the argument is ignored (see `installed`), so a
  // refusal here would only block upgrades for an argument nobody reads.
  var installChecked : Bool = false;
  if (not installChecked) {
    switch (L.configRefusal(init.config, 0)) {
      case (?why) Runtime.trap("invalid config: " # why);
      case null {};
    };
    installChecked := true;
  };

  // ── Fixed at installation ─────────────────────────────────────────────────────────
  let icpLedger : Principal = init.icpLedger;
  let cmcId : Principal = init.cmc;
  let snsWasmId : Principal = init.snsWasm;
  let menesLedger : Principal = init.menesLedger;
  let menesPool : Principal = init.menesPool;
  let holderCanister : Principal = init.holderCanister;

  // ── Changed only by the DAO ───────────────────────────────────────────────────────
  var config : T.Config = init.config;
  var ledgers : [T.FeeLedger] = init.ledgers;

  // ── Written once ──────────────────────────────────────────────────────────────────
  var binding : ?T.Binding = null;
  var bindNote : Text = "not bound yet";

  // ── Books, per token ──────────────────────────────────────────────────────────────
  /// Every token the splitter holds or may hold, with its ledger fee once read.
  let tokenFee = Map.empty<Principal, ?Nat>();
  /// token|neuron-hex -> the neuron's account in that token.
  let accounts = Map.empty<Text, T.NeuronAccount>();
  let owed = Map.empty<Principal, Nat>();
  /// Shared to neurons by the period being recorded, not yet written to their accounts.
  let queuedCredits = Map.empty<Principal, Nat>();
  let daoReserve = Map.empty<Principal, Nat>();
  let buybackReserve = Map.empty<Principal, Nat>();
  /// The private holders' share, per token, until it is paid to that token's yield account.
  let shieldedReserve = Map.empty<Principal, Nat>();
  /// Where each token's private holders' share is paid: the account its shielded ledger folds
  /// into its holders' backing, or (ICP only) the SNS treasury. Set by DAO proposal.
  let yieldAccounts = Map.empty<Principal, T.Account>();
  let inFlight = Map.empty<Principal, Nat>();
  /// Outgoing transfers written before their call, by key.
  let outs = Map.empty<Text, T.Out>();
  var outSeq : Nat = 0;
  /// What left by each route, for the record.
  let paidTreasury = Map.empty<Principal, Nat>();
  let paidReserves = Map.empty<Principal, Nat>();
  let paidClaims = Map.empty<Principal, Nat>();
  let paidYield = Map.empty<Principal, Nat>();

  // ── Periods ───────────────────────────────────────────────────────────────────────
  var periodIndex : Nat = 0; // the period running, or the next one
  var active : Bool = false;
  var step : T.Step = #Done;
  var nextPeriodAt : Int = 0; // 0: not scheduled (waiting for the SNS to leave its swap)
  var scheduledAt : Int = 0;
  var startedAt : Int = 0;
  var pConfig : T.Config = init.config;
  var pLedgers : [T.FeeLedger] = [];
  var collect : T.Collect = { stage = #Sweep; plan = null; attempts = 0 };
  var collectError : Text = "";
  var collected : [(Principal, Text)] = [];
  var topUpsPlanned : Bool = false;
  var topUps : [T.TopUp] = [];
  var measured : [(Principal, Nat)] = [];
  let snapWeights = Map.empty<Text, Nat>();
  let snapHeld = Map.empty<Text, ()>();
  var snapCursor : ?Blob = null;
  var snapParams : ?{ vp : L.VpParams; minDelay : Nat } = null;
  var snapAt : Nat64 = 0;
  let history = List.empty<T.PeriodRecord>();
  var lastSnapshot : ?T.Snapshot = null;

  // ── Ballots ───────────────────────────────────────────────────────────────────────
  let ballots = Map.empty<Nat64, T.BallotRecord>();
  var highestProposal : Nat64 = 0;
  var lastDiscoveryAt : Nat64 = 0;

  // ── Buy-back ──────────────────────────────────────────────────────────────────────
  var buy : ?T.Buy = null;
  var burn : ?T.Burn = null;
  var nextBuyAt : Int = 0;
  var buys : Nat = 0;
  var buysRefused : Nat = 0;
  var icpSpentOnBuys : Nat = 0;
  var menesBought : Nat = 0;
  var menesBurnt : Nat = 0;
  var lastBuyReply : ?Text = null;

  // ── The deposit campaign (see T.CampaignParams) ───────────────────────────────────
  var campaign : ?T.Campaign = null;
  let seats = Map.empty<Nat, T.Seat>();
  /// The seat each principal holds (one per principal). A seat refunded before its deposit
  /// reached the pool is taken out, so its principal may join again.
  let seatOf = Map.empty<Principal, Nat>();
  var nextSeat : Nat = 0;
  /// When the pool account's history is next caught up on (at the latest), and when a
  /// catch-up was last tried.
  var nextSyncAt : Int = 0;
  var lastSyncTry : Int = 0;

  // ── Transient: calls in progress ──────────────────────────────────────────────────
  /// Calls that move the splitter's value, in progress now; and a counter bumped whenever
  /// one starts or ends. A balance read is trusted only if neither changed around it.
  transient var outstanding : Nat = 0;
  transient var epoch : Nat = 0;
  transient let busy = Map.empty<Text, ()>();
  transient var ticking : Bool = false;
  transient var lastManualTick : Int = 0;
  transient let seatBusy = Map.empty<Nat, ()>();
  transient var returnBusy : Bool = false;

  // The actor body runs again on every upgrade; the installation argument counts only once.
  var installed : Bool = false;
  if (not installed) {
    for (l in init.ledgers.values()) { Map.add(tokenFee, Principal.compare, l.token, null) };
    Map.add(tokenFee, Principal.compare, icpLedger, null);
    installed := true;
  };

  // ── Small helpers ─────────────────────────────────────────────────────────────────
  func self() : Principal { Principal.fromActor(this) };
  func selfAccount() : T.Account { { owner = self(); subaccount = null } };
  func nowNs() : Nat64 { Nat64.fromNat(Int.abs(Time.now())) };
  func nowS() : Nat64 { Nat64.fromNat(Int.abs(Time.now()) / NS) };
  func ledger(p : Principal) : I.Ledger { actor (Principal.toText(p)) };
  func mgmt() : I.Management { actor ("aaaaa-aa") };

  func get0(m : Map.Map<Principal, Nat>, k : Principal) : Nat {
    switch (Map.get(m, Principal.compare, k)) { case (?v) v; case null 0 };
  };
  func add(m : Map.Map<Principal, Nat>, k : Principal, d : Nat) {
    Map.add(m, Principal.compare, k, get0(m, k) + d);
  };
  /// Books never go below zero: an underflow is a defect, and trapping undoes the message.
  func sub(m : Map.Map<Principal, Nat>, k : Principal, d : Nat) {
    let v = get0(m, k);
    if (v < d) Runtime.trap("books underflow");
    Map.add(m, Principal.compare, k, v - d);
  };
  func feeOf(t : Principal) : ?Nat {
    switch (Map.get(tokenFee, Principal.compare, t)) { case (?f) f; case null null };
  };
  func setFee(t : Principal, f : Nat) { Map.add(tokenFee, Principal.compare, t, ?f) };
  func tokens() : [Principal] { Iter.toArray(Map.keys(tokenFee)) };
  /// Booked value of `t` whose ledger outcome is not known yet (see T.Reconciliation).
  func uncertain(t : Principal) : Nat {
    var u = 0;
    for (o in Map.values(outs)) {
      if (Principal.equal(o.token, t) and (o.attempts > 0 or o.ambiguous)) u += o.booked;
    };
    switch (buy) { case (?b) if (Principal.equal(t, icpLedger)) u += b.booked; case null {} };
    u;
  };
  func committed(t : Principal) : Nat {
    get0(owed, t) + get0(queuedCredits, t) + get0(daoReserve, t) + get0(buybackReserve, t) + get0(shieldedReserve, t) + get0(inFlight, t);
  };
  func accountKey(token : Principal, neuron : Text) : Text { Principal.toText(token) # "|" # neuron };
  func accountOf(token : Principal, neuron : Text) : T.NeuronAccount {
    switch (Map.get(accounts, Text.compare, accountKey(token, neuron))) {
      case (?a) a;
      case null ({ claimable = 0; earned = 0; claimed = 0; lastPeriod = 0; lastAmount = 0 });
    };
  };
  func setAccount(token : Principal, neuron : Text, a : T.NeuronAccount) {
    Map.add(accounts, Text.compare, accountKey(token, neuron), a);
  };
  func credit(token : Principal, neuron : Text, a : Nat) {
    let acct = accountOf(token, neuron);
    setAccount(token, neuron, {
      claimable = acct.claimable + a;
      earned = acct.earned + a;
      claimed = acct.claimed;
      lastPeriod = periodIndex;
      lastAmount = if (acct.lastPeriod == periodIndex and acct.earned > 0) acct.lastAmount + a else a;
    });
    add(owed, token, a);
  };
  func govOf(b : T.Binding) : I.SnsGovernance { actor (Principal.toText(b.governance)) };
  func validSubaccount(a : T.Account) : Bool {
    switch (a.subaccount) { case (?s) s.size() == 32; case null true };
  };

  // ── Outgoing transfers ────────────────────────────────────────────────────────────

  /// Write an outgoing transfer and hold its debit in flight. No await: callers book and
  /// write in one message, so the books never show the money in two places.
  func book(key : Text, purpose : T.Purpose, token : Principal, to : T.Account, amount : Nat, fee : Nat) {
    outSeq += 1;
    let booked = amount + fee;
    add(inFlight, token, booked);
    Map.add(outs, Text.compare, key, {
      purpose; token; to; amount; fee; booked;
      memo = L.memo8(Nat64.fromNat(outSeq));
      createdAt = nowNs();
      attempts = 0;
      lastError = null;
      ambiguous = false;
    });
  };

  func setTopUp(canister : Principal, f : T.TopUp -> T.TopUp) {
    topUps := Array.map<T.TopUp, T.TopUp>(topUps, func(t) { if (Principal.equal(t.canister, canister)) f(t) else t });
  };

  /// The transfer landed (at `block`, when known): it leaves the books.
  func settle(key : Text, block : ?Nat) {
    let o = switch (Map.get(outs, Text.compare, key)) { case (?o) o; case null return };
    Map.remove(outs, Text.compare, key);
    sub(inFlight, o.token, o.booked);
    switch (o.purpose) {
      case (#Claim({ neuron })) {
        let a = accountOf(o.token, neuron);
        setAccount(o.token, neuron, { a with claimed = a.claimed + o.booked });
        add(paidClaims, o.token, o.booked);
      };
      case (#Treasury) add(paidTreasury, o.token, o.booked);
      case (#Reserve(_)) add(paidReserves, o.token, o.booked);
      case (#Yield) add(paidYield, o.token, o.booked);
      case (#TopUp({ canister })) {
        switch (block) {
          case (?b) setTopUp(canister, func(t) { { t with block = ?b } });
          case null setTopUp(canister, func(t) { { t with result = ?"landed; block given by DAO resolution, not notified"; final = true } });
        };
      };
    };
  };

  /// The transfer did not happen: the value goes back where it came from.
  func unwind(key : Text, why : Text) {
    let o = switch (Map.get(outs, Text.compare, key)) { case (?o) o; case null return };
    Map.remove(outs, Text.compare, key);
    sub(inFlight, o.token, o.booked);
    switch (o.purpose) {
      case (#Claim({ neuron })) {
        let a = accountOf(o.token, neuron);
        setAccount(o.token, neuron, { a with claimable = a.claimable + o.booked });
        add(owed, o.token, o.booked);
      };
      case (#Treasury) add(daoReserve, o.token, o.booked);
      case (#Reserve({ kind })) {
        switch (kind) { case (#Dao) add(daoReserve, o.token, o.booked); case (#Buyback) add(buybackReserve, o.token, o.booked) };
      };
      case (#TopUp({ canister })) setTopUp(canister, func(t) { { t with result = ?("ICP transfer failed: " # why); final = true } });
      case (#Yield) add(shieldedReserve, o.token, o.booked);
    };
  };

  func noteOut(key : Text, why : Text, ambiguous : Bool) {
    switch (Map.get(outs, Text.compare, key)) {
      case (?o) Map.add(outs, Text.compare, key, { o with attempts = o.attempts + 1; lastError = ?why; ambiguous = o.ambiguous or ambiguous });
      case null {};
    };
  };

  type Drive = { #settled : Nat; #retry : Text; #unwound : Text; #ambiguous; #busy; #gone };

  /// Send (or repeat, exactly) one outgoing transfer.
  ///   Ok / Duplicate             landed: settle.
  ///   TooOld                     the dedup window closed with the outcome unknown: held in
  ///                              flight, ambiguous, until a DAO proposal resolves it.
  ///   TemporarilyUnavailable,
  ///   CreatedInFuture            nothing happened, repeat it.
  ///   any other error            nothing happened, and repeating will not help: unwind.
  ///   reject                     kept and repeated exactly on the next tick. Repeating with
  ///                              the same created_at_time is what makes a lost reply safe.
  func driveOut(key : Text) : async* Drive {
    let o = switch (Map.get(outs, Text.compare, key)) { case (?o) o; case null return #gone };
    if (o.ambiguous) return #ambiguous;
    if (Map.containsKey(busy, Text.compare, key)) return #busy;
    Map.add(busy, Text.compare, key, ());
    outstanding += 1;
    epoch += 1;
    try {
      let r = await ledger(o.token).icrc1_transfer({
        from_subaccount = null;
        to = o.to;
        amount = o.amount;
        fee = ?o.fee;
        memo = ?o.memo;
        created_at_time = ?o.createdAt;
      });
      switch (r) {
        case (#Ok(b)) { settle(key, ?b); #settled(b) };
        case (#Err(#Duplicate({ duplicate_of }))) { settle(key, ?duplicate_of); #settled(duplicate_of) };
        case (#Err(#TooOld)) {
          noteOut(key, "the ledger's dedup window closed before the outcome was known", true);
          #ambiguous;
        };
        case (#Err(#TemporarilyUnavailable)) { noteOut(key, "ledger temporarily unavailable", false); #retry("ledger temporarily unavailable") };
        case (#Err(#CreatedInFuture(_))) { noteOut(key, "created in the future", false); #retry("created in the future") };
        case (#Err(#BadFee({ expected_fee }))) {
          setFee(o.token, expected_fee);
          let why = "the ledger fee is now " # Nat.toText(expected_fee);
          unwind(key, why);
          #unwound(why);
        };
        case (#Err(e)) { let why = debug_show (e); unwind(key, why); #unwound(why) };
      };
    } catch (e) {
      let why = "rejected: " # Error.message(e);
      noteOut(key, why, false);
      #retry(why);
    } finally {
      Map.remove(busy, Text.compare, key);
      outstanding -= 1;
      epoch += 1;
    };
  };

  /// A balance that both sides of the books can be compared with: read only while no call
  /// of the splitter's that moves value is in progress, and thrown away if one started or
  /// ended while it was read.
  func measure(t : Principal) : async* ?Nat {
    if (outstanding > 0) return null;
    let e0 = epoch;
    let bal = await ledger(t).icrc1_balance_of(selfAccount());
    if (epoch != e0 or outstanding > 0) return null;
    ?bal;
  };

  // ── Binding after genesis ─────────────────────────────────────────────────────────

  /// Bind to the SNS that controls this canister: a controller that answers
  /// list_sns_canisters naming itself as root and this canister among its dapps, and that
  /// NNS SNS-W lists as an SNS it deployed. Written once; never changed.
  func tryBind() : async* () {
    if (binding != null) return;
    let info = await mgmt().canister_info({ canister_id = self(); num_requested_changes = null });
    // Bound only once SNS root is the SOLE controller: that is the moment the swap committed and
    // the swap canister handed the dapps to the DAO (take_sole_control_of_dapp_controllers).
    // While the swap runs NNS Root is still a co-controller; if the swap aborts, the canister goes
    // back to its fallback controllers unbound, and can be offered to the DAO again as it is.
    let sole = L.soleController(info.controllers);
    var note = switch (sole) {
      case (?_) "the sole controller is not an SNS root listing this canister";
      case null "waiting for SNS root to be the sole controller (controllers: " # Nat.toText(info.controllers.size()) # ")";
    };
    for (c in (switch (sole) { case (?x) [x]; case null [] }).values()) {
      if (binding == null) {
        let root : I.SnsRoot = actor (Principal.toText(c));
        let answer = try { ?(await root.list_sns_canisters({})) } catch (_) { null };
        switch (answer) {
          case (?a) {
            switch (L.bindingFrom(c, { root = a.root; governance = a.governance; ledger = a.ledger; dapps = a.dapps }, self(), Time.now())) {
              case (?b) {
                let snsw : I.SnsWasm = actor (Principal.toText(snsWasmId));
                let deployed = await snsw.list_deployed_snses({});
                if (binding == null) {
                  if (L.deployedByNns(b, deployed.instances)) {
                    binding := ?b;
                    note := "bound";
                  } else {
                    note := Principal.toText(c) # " answers as an SNS root but NNS SNS-W does not list that SNS";
                  };
                };
              };
              case null {};
            };
          };
          case null {};
        };
      };
    };
    bindNote := note;
  };

  // ── A period ──────────────────────────────────────────────────────────────────────

  func startPeriodIfDue(b : T.Binding) : async* () {
    if (active) return;
    if (nextPeriodAt == 0) {
      // The first period is scheduled once the SNS has left its decentralization swap: before
      // that, the only neurons are the initial ones.
      let m = await govOf(b).get_mode({});
      if (m.mode == ?L.MODE_NORMAL and nextPeriodAt == 0 and not active) {
        nextPeriodAt := Time.now() + config.periodSeconds * NS;
        if (nextBuyAt == 0) nextBuyAt := Time.now() + config.buyDelayMinSeconds * NS;
      };
      return;
    };
    if (Time.now() < nextPeriodAt) return;
    active := true;
    scheduledAt := nextPeriodAt;
    startedAt := Time.now();
    pConfig := config;
    pLedgers := ledgers;
    step := L.firstStep(ledgers.size());
    collect := { stage = #Sweep; plan = null; attempts = 0 };
    collectError := "";
    collected := [];
    topUpsPlanned := false;
    // A top-up the CMC has not answered finally is notified again this period.
    topUps := Array.filterMap<T.TopUp, T.TopUp>(topUps, func(t) {
      if (t.final) null else ?{ t with result = null; notifyAttempts = 0 };
    });
    measured := [];
    Map.clear(snapWeights);
    Map.clear(snapHeld);
    snapCursor := null;
    snapParams := null;
    snapAt := 0;
  };

  func noteCollected(l : T.FeeLedger, what : Text) {
    collected := Array.concat(collected, [(l.zkLedger, what)]);
    collect := { stage = #Sweep; plan = null; attempts = 0 };
    collectError := "";
  };

  func definitive(e : Text) : Bool {
    e == "REJECT:not-administrator" or e == "REJECT:protocol-fee-recipient-unset" or
    e == "REJECT:token-unconfigured" or Text.startsWith(e, #text "GUARDED:");
  };

  /// Collect one ledger: sweep its revenue into its treasury, then withdraw the treasury to
  /// this canister. Returns true when this ledger is finished for the period. Nothing here
  /// changes the books: whatever arrives is measured from the balance.
  func stepCollect(i : Nat) : async* Bool {
    let l = pLedgers[i];
    let zk : I.ZkLedger = actor (Principal.toText(l.zkLedger));
    if (collect.attempts >= MAX_COLLECT_ATTEMPTS) {
      noteCollected(l, "stopped after " # Nat.toText(collect.attempts) # " attempts: " # collectError # "; what is left is collected next period");
      return true;
    };
    let plan = switch (collect.plan) {
      case (?p) p;
      case null {
        let st = await (with timeout = ZK_CALL_TIMEOUT_SECONDS) zk.protocol_fee_status();
        let fee = st.transparent_ledger_fee;
        let sweep = collect.stage == #Sweep;
        let avail = if (sweep) st.revenue else st.treasury;
        if (not sweep) {
          let mine = switch (st.recipient) {
            case (?r) Principal.equal(r.owner, self()) and (r.subaccount == null);
            case null false;
          };
          if (not mine) { noteCollected(l, "the ledger's fee recipient is not this canister"); return true };
        };
        if (avail <= fee) {
          if (sweep) { collect := { stage = #Withdraw; plan = null; attempts = 0 }; return false };
          noteCollected(l, "nothing to collect");
          return true;
        };
        let p = { amount = Nat64.fromNat(avail - fee); createdAt = nowNs() };
        collect := { collect with plan = ?p };
        p;
      };
    };
    let sweep = collect.stage == #Sweep;
    let r = if (sweep) await (with timeout = ZK_CALL_TIMEOUT_SECONDS) zk.protocol_fee_sweep(plan.amount, plan.createdAt)
            else await (with timeout = ZK_CALL_TIMEOUT_SECONDS) zk.protocol_treasury_withdraw(plan.amount, plan.createdAt);
    switch (r) {
      case (#ok(_)) {
        if (sweep) { collect := { stage = #Withdraw; plan = null; attempts = 0 }; return false };
        noteCollected(l, "collected " # Nat64.toText(plan.amount));
        true;
      };
      case (#err(e)) {
        if (definitive(e)) { noteCollected(l, (if sweep "sweep" else "withdraw") # " refused: " # e); return true };
        collectError := e;
        if (e == "REJECT:pending-prepaid-mutation") {
          // An intent is in flight on the ledger's single slot. If it is this canister's, drive it.
          ignore (try { await (with timeout = ZK_CALL_TIMEOUT_SECONDS) zk.resume_prepaid() } catch (_) { #err("") });
          collect := { collect with attempts = collect.attempts + 1 };
        } else if (Text.startsWith(e, #text "PENDING:") or e == "REJECT:pending-prepaid-changed") {
          // This splitter's intent is pending: the same call is repeated, the ledger's record answers it.
          collect := { collect with attempts = collect.attempts + 1 };
        } else {
          // The plan no longer fits (someone else moved the fees): read again.
          collect := { stage = collect.stage; plan = null; attempts = collect.attempts + 1 };
        };
        false;
      };
    };
  };

  /// Top up every DAO canister under the floor, before anything is shared.
  func stepCycles(b : T.Binding) : async* Bool {
    if (not topUpsPlanned) {
      let fee = switch (feeOf(icpLedger)) { case (?f) f; case null { setFee(icpLedger, await ledger(icpLedger).icrc1_fee()); return false } };
      let root : I.SnsRoot = actor (Principal.toText(b.root));
      let cmc : I.Cmc = actor (Principal.toText(cmcId));
      let summary = await root.get_sns_canisters_summary({ update_canister_list = null });
      let rate = Nat64.toNat((await cmc.get_icp_xdr_conversion_rate()).data.xdr_permyriad_per_icp);
      let bal = switch (await* measure(icpLedger)) { case (?v) v; case null return false };
      if (topUpsPlanned) return false;
      let avail = L.shareable(bal, committed(icpLedger));
      let all = Array.concat(
        Array.filterMap<?I.CanisterSummary, I.CanisterSummary>([summary.root, summary.governance, summary.ledger, summary.index, summary.swap], func(x) { x }),
        Array.concat(summary.dapps, summary.archives),
      );
      // A canister with a top-up still waiting for the CMC gets no new one: notifying the
      // waiting one credits it.
      let waiting = func(id : Principal) : Bool { Array.find<T.TopUp>(topUps, func(t) { Principal.equal(t.canister, id) }) != null };
      let canisters = Array.filterMap<I.CanisterSummary, (Principal, Nat)>(all, func(s) {
        switch (s.canister_id, s.status) { case (?id, ?st) { if (waiting(id)) null else ?(id, st.cycles) }; case _ null };
      });
      let plan = L.topUpPlan(canisters, pConfig.cycleFloor, pConfig.cycleTarget, rate, Nat.min(pConfig.maxCyclesIcpPerPeriod, avail), fee);
      for ((c, e8s) in plan.values()) {
        let key = "topup/" # Nat.toText(periodIndex) # "/" # Principal.toText(c);
        book(key, #TopUp({ canister = c }), icpLedger, { owner = cmcId; subaccount = ?L.cmcSubaccount(c) }, e8s, fee);
        topUps := Array.concat(topUps, [{ canister = c; e8s; outKey = key; block = null; notifyAttempts = 0; result = null; final = false; period = periodIndex }]);
      };
      // The TPUP memo the CMC requires, replacing the sequence memo book() wrote.
      for (t in topUps.values()) {
        if (t.period == periodIndex) switch (Map.get(outs, Text.compare, t.outKey)) {
          case (?o) Map.add(outs, Text.compare, t.outKey, { o with memo = L.memo8(L.MEMO_TOP_UP) });
          case null {};
        };
      };
      topUpsPlanned := true;
    };
    let cmc : I.Cmc = actor (Principal.toText(cmcId));
    for (t in topUps.values()) {
      if (t.result == null) {
        switch (t.block) {
          case null {
            switch (await* driveOut(t.outKey)) {
              case (#ambiguous) setTopUp(t.canister, func(x) { { x with result = ?"ICP transfer outcome unknown; held in flight for DAO resolution" } });
              case _ {};
            };
          };
          case (?blk) {
            let r = try { ?(await cmc.notify_top_up({ block_index = Nat64.fromNat(blk); canister_id = t.canister })) } catch (_) { null };
            let attempts = t.notifyAttempts + 1;
            let gaveUp = "not notified after " # Nat.toText(attempts) # " attempts this period; notified again next period (anyone may call notify_top_up for block " # Nat.toText(blk) # ")";
            switch (r) {
              case (?#Ok(cycles)) setTopUp(t.canister, func(x) { { x with result = ?("topped up with " # Nat.toText(cycles) # " cycles"); final = true } });
              case (?#Err(#Refunded({ reason }))) setTopUp(t.canister, func(x) { { x with result = ?("refunded by the CMC: " # reason); final = true } });
              case (?#Err(#TransactionTooOld(_))) setTopUp(t.canister, func(x) { { x with result = ?"the CMC says the transfer is too old to notify"; final = true } });
              case (?#Err(#InvalidTransaction(why))) setTopUp(t.canister, func(x) { { x with result = ?("the CMC refused the transfer: " # why); final = true } });
              case _ {
                setTopUp(t.canister, func(x) {
                  { x with notifyAttempts = attempts; result = if (attempts >= MAX_NOTIFY_ATTEMPTS) ?gaveUp else null };
                });
              };
            };
          };
        };
      };
    };
    Array.all<T.TopUp>(topUps, func(t) { t.result != null });
  };

  /// What each token may share: the balance less everything already committed.
  func stepMeasure() : async* Bool {
    for (t in tokens().values()) {
      if (Array.find<(Principal, Nat)>(measured, func((x, _)) { Principal.equal(x, t) }) == null) {
        setFee(t, await ledger(t).icrc1_fee());
        let bal = switch (await* measure(t)) { case (?v) v; case null return false };
        measured := Array.concat(measured, [(t, L.shareable(bal, committed(t)))]);
      };
    };
    true;
  };

  /// Every neuron with a dissolve delay of at least the voting minimum, with its voting power.
  func stepSnapshot(b : T.Binding) : async* Bool {
    let gov = govOf(b);
    let params = switch (snapParams) {
      case (?p) p;
      case null {
        let n = await gov.get_nervous_system_parameters(null);
        let v = func(x : ?Nat64) : Nat { switch (x) { case (?y) Nat64.toNat(y); case null 0 } };
        let p = {
          vp = {
            maxDissolveDelaySeconds = v(n.max_dissolve_delay_seconds);
            maxNeuronAgeForAgeBonus = v(n.max_neuron_age_for_age_bonus);
            maxDissolveDelayBonusPercentage = v(n.max_dissolve_delay_bonus_percentage);
            maxAgeBonusPercentage = v(n.max_age_bonus_percentage);
          };
          minDelay = v(n.neuron_minimum_dissolve_delay_to_vote_seconds);
        };
        snapParams := ?p;
        snapAt := nowS();
        p;
      };
    };
    var pages = 0;
    while (pages < PAGES_PER_TICK) {
      pages += 1;
      let start = switch (snapCursor) { case (?c) ?{ id = c }; case null null };
      let page = await gov.list_neurons({ of_principal = null; limit = NEURON_PAGE; start_page_at = start });
      for (n in page.neurons.values()) {
        switch (n.id) {
          case (?nid) {
            let delay = L.dissolveDelay(n.dissolve_state, snapAt);
            if (L.heldBy(n.permissions, holderCanister)) {
              Map.add(snapHeld, Text.compare, L.hex(nid.id), ());
            } else if (L.eligible(delay, params.minDelay)) {
              let vp = L.votingPower({
                cachedStake = Nat64.toNat(n.cached_neuron_stake_e8s);
                neuronFees = Nat64.toNat(n.neuron_fees_e8s);
                stakedMaturity = switch (n.staked_maturity_e8s_equivalent) { case (?m) Nat64.toNat(m); case null 0 };
                dissolveDelaySeconds = delay;
                ageSeconds = L.ageSeconds(n.aging_since_timestamp_seconds, snapAt);
                multiplierPercent = Nat64.toNat(n.voting_power_percentage_multiplier);
              }, params.vp);
              if (vp > 0) Map.add(snapWeights, Text.compare, L.hex(nid.id), vp);
            };
            snapCursor := ?nid.id;
          };
          case null {};
        };
      };
      if (page.neurons.size() < Nat32.toNat(NEURON_PAGE)) return true;
    };
    false;
  };

  /// Split each token's shareable amount and credit every neuron its part.
  ///
  /// The first tick of the step fixes everything in one message, with no await: each
  /// token's four shares, every neuron's part (in a queue), the reserves, the period's
  /// totals and the ballots marked as shared. The ticks after it write the queued credits,
  /// CREDITS_PER_TICK per message, so no message comes near the instruction limit however
  /// many neurons there are (measured at 40,000). Nothing in a credit depends on the
  /// others, so a neuron that claims between two ticks is paid what is written for it so
  /// far, and the rest is written for it after; the books count a credit as owed when it
  /// is written, and until then the amount is simply not yet shared.
  var recordNeurons : Nat = 0;
  var recordHeld : Nat = 0;
  /// The largest instruction count of a message of the step (measured at the end of the
  /// step's work in that message, so it includes everything the message did before it).
  var recordInstructions : Nat = 0;
  var recordVoters : Nat = 0;
  var recordProposals : Nat = 0;
  var recordBeforeDeadlineOnly : Nat = 0;
  var recordTotals : [T.PeriodTotals] = [];
  /// The credits fixed by the first tick and not yet written: (token, neuron, amount).
  var recordQueue : [(Principal, Text, Nat)] = [];
  var recordNext : Nat = 0;
  var recordFixed : Bool = false;

  func noteRecordInstructions() {
    recordInstructions := Nat.max(recordInstructions, Nat64.toNat(IC.performanceCounter(0)));
  };

  func stepRecord() : Bool {
    if (not recordFixed) {
      recordInstructions := 0;
      let stakerWeights = Iter.toArray(Map.entries(snapWeights));
      let ready = Array.filter<(Nat64, T.BallotRecord)>(Iter.toArray(Map.entries(ballots)), func((_, r)) { r.closed and r.period == null });
      let held = Iter.toArray(Map.keys(snapHeld));
      let voterWeights = L.withoutIds(L.voterWeights(Array.map<(Nat64, T.BallotRecord), [(Text, Nat)]>(ready, func((_, r)) { r.votes })), held);
      var totals : [T.PeriodTotals] = [];
      let queue = List.empty<(Principal, Text, Nat)>();
      for ((t, amount) in measured.values()) {
        let s = L.split(amount, pConfig.shares);
        let st = L.distribute(s.stakers, stakerWeights);
        let vt = L.distribute(s.voters, voterWeights);
        var stakersRecorded = 0;
        for ((id, a) in st.parts.values()) { List.add(queue, (t, id, a)); stakersRecorded += a };
        var votersRecorded = 0;
        for ((id, a) in vt.parts.values()) { List.add(queue, (t, id, a)); votersRecorded += a };
        add(queuedCredits, t, stakersRecorded + votersRecorded);
        add(buybackReserve, t, s.buyback);
        add(daoReserve, t, s.dao);
        add(shieldedReserve, t, s.shielded);
        totals := Array.concat(totals, [{
          token = t; shareable = amount; stakers = s.stakers; buyback = s.buyback; dao = s.dao;
          voters = s.voters; shielded = s.shielded; stakersRecorded; votersRecorded;
        }]);
      };
      var beforeOnly = 0;
      for ((id, r) in ready.values()) {
        if (not r.finalRead) beforeOnly += 1;
        // The votes have been shared; keep the record, drop the list.
        Map.add(ballots, Nat64.compare, id, { r with period = ?periodIndex; votes = [] });
      };
      lastSnapshot := ?{
        period = periodIndex;
        at = snapAt;
        minDelay = switch (snapParams) { case (?p) p.minDelay; case null 0 };
        weights = stakerWeights;
        heldByHolder = held;
      };
      recordNeurons := stakerWeights.size();
      recordHeld := held.size();
      recordVoters := voterWeights.size();
      recordProposals := ready.size();
      recordBeforeDeadlineOnly := beforeOnly;
      recordTotals := totals;
      recordQueue := List.toArray(queue);
      recordNext := 0;
      recordFixed := true;
      noteRecordInstructions();
      return false;
    };
    let stop = Nat.min(recordQueue.size(), recordNext + CREDITS_PER_TICK);
    while (recordNext < stop) {
      let (t, id, a) = recordQueue[recordNext];
      sub(queuedCredits, t, a);
      credit(t, id, a);
      recordNext += 1;
    };
    noteRecordInstructions();
    if (recordNext < recordQueue.size()) return false;
    recordQueue := [];
    recordNext := 0;
    recordFixed := false;
    true;
  };

  /// The DAO share in ICP goes to the SNS treasury (governance's main ICP account). Other
  /// tokens stay in the DAO reserve: the SNS treasury holds only ICP and its own token.
  /// The private holders' share of each token goes to that token's yield account, when the DAO
  /// has set one; until then it stays in the private holders' reserve.
  func stepTreasury(b : T.Binding) : async* Bool {
    let fee = switch (feeOf(icpLedger)) { case (?f) f; case null return false };
    let key = "treasury/" # Nat.toText(periodIndex);
    let r = get0(daoReserve, icpLedger);
    if (r > fee and not Map.containsKey(outs, Text.compare, key)) {
      sub(daoReserve, icpLedger, r);
      book(key, #Treasury, icpLedger, { owner = b.governance; subaccount = null }, r - fee, fee);
      ignore await* driveOut(key);
    };
    for ((t, to) in Iter.toArray(Map.entries(yieldAccounts)).values()) {
      switch (feeOf(t)) {
        case (?tf) {
          let ykey = "yield/" # Nat.toText(periodIndex) # "/" # Principal.toText(t);
          let y = get0(shieldedReserve, t);
          if (y > tf and not Map.containsKey(outs, Text.compare, ykey)) {
            sub(shieldedReserve, t, y);
            book(ykey, #Yield, t, to, y - tf, tf);
            ignore await* driveOut(ykey);
          };
        };
        case null {};
      };
    };
    true;
  };

  func closePeriod() {
    List.add(history, {
      index = periodIndex;
      startedAt;
      endedAt = Time.now();
      neurons = recordNeurons;
      heldByHolder = recordHeld;
      recordInstructions;
      voters = recordVoters;
      proposals = recordProposals;
      proposalsReadBeforeDeadlineOnly = recordBeforeDeadlineOnly;
      collected;
      topUps;
      totals = recordTotals;
    });
    active := false;
    step := #Done;
    periodIndex += 1;
    nextPeriodAt := L.nextPeriodAt(scheduledAt, config.periodSeconds, Time.now());
    Map.clear(snapWeights);
    Map.clear(snapHeld);
    recordTotals := [];
  };

  /// Run the period's current step; move on when it is finished. A failure leaves the
  /// period at its step and the next tick resumes it.
  func advance(b : T.Binding) : async* () {
    let finished = switch (step) {
      case (#Collect(i)) await* stepCollect(i);
      case (#Cycles) await* stepCycles(b);
      case (#Measure) await* stepMeasure();
      case (#Snapshot) await* stepSnapshot(b);
      case (#Record) stepRecord();
      case (#Treasury) await* stepTreasury(b);
      case (#Done) true;
    };
    if (finished) {
      if (step == #Done) { closePeriod() } else {
        step := L.nextStep(step, pLedgers.size());
        if (step == #Done) closePeriod();
      };
    };
  };

  // ── Ballots ───────────────────────────────────────────────────────────────────────

  /// Governance clears a proposal's ballots at the first reward event after it settles, so
  /// the splitter keeps its own record: new proposals are listed as they appear, and each
  /// one's ballots are read until a read at or after its deadline.
  func readBallots(b : T.Binding) : async* () {
    let gov = govOf(b);
    let now = nowS();
    if (now >= lastDiscoveryAt + Nat64.fromNat(config.ballotReadSeconds)) {
      var before : ?I.ProposalId = null;
      var highest = highestProposal;
      var more = true;
      while (more) {
        let page = await gov.list_proposals({
          include_reward_status = []; before_proposal = before; limit = 100;
          exclude_type = []; include_status = [];
        });
        var lowest : ?Nat64 = null;
        for (p in page.proposals.values()) {
          switch (p.id) {
            case (?{ id }) {
              if (id > highestProposal and not Map.containsKey(ballots, Nat64.compare, id)) {
                let deadline = L.proposalDeadline(p.proposal_creation_timestamp_seconds, p.initial_voting_period_seconds,
                  switch (p.wait_for_quiet_state) { case (?w) ?w.current_deadline_timestamp_seconds; case null null });
                // Voting that ended before the splitter was bound is not rewarded.
                if (Nat64.toNat(deadline) * NS >= Int.abs(b.boundAt)) {
                  Map.add(ballots, Nat64.compare, id, { deadline; lastReadAt = 0 : Nat64; closed = false; finalRead = false; votes = []; period = null });
                };
              };
              if (id > highest) highest := id;
              lowest := ?(switch (lowest) { case (?l) if (id < l) id else l; case null id });
            };
            case null {};
          };
        };
        more := false;
        switch (lowest) {
          case (?l) if (page.proposals.size() == 100 and l > highestProposal + 1) { before := ?{ id = l }; more := true };
          case null {};
        };
      };
      highestProposal := highest;
      lastDiscoveryAt := now;
    };
    var reads = 0;
    for ((id, r) in Iter.toArray(Map.entries(ballots)).values()) {
      let due = not r.closed and (
        nowS() >= r.lastReadAt + Nat64.fromNat(config.ballotReadSeconds) or
        (nowS() >= r.deadline and r.lastReadAt < r.deadline)
      );
      if (due and reads < BALLOT_READS_PER_TICK) {
        reads += 1;
        let t0 = nowS();
        // A reject counts as an unreadable answer: a proposal whose reply cannot be had (one
        // with more ballots than fit in a reply, say) is closed a day after its deadline, not
        // read forever.
        let answer = try { (await gov.get_proposal({ proposal_id = ?{ id } })).result } catch (_) { null };
        let cur = switch (Map.get(ballots, Nat64.compare, id)) { case (?c) c; case null r };
        switch (answer) {
          case (?#Proposal(p)) {
            let deadline = L.proposalDeadline(p.proposal_creation_timestamp_seconds, p.initial_voting_period_seconds,
              switch (p.wait_for_quiet_state) { case (?w) ?w.current_deadline_timestamp_seconds; case null null });
            let seen = p.ballots.size() > 0;
            let votes = if (seen) L.usedVotes(Array.map<(Text, I.Ballot), (Text, { vote : Int32; voting_power : Nat64 })>(p.ballots, func((k, v)) { (k, { vote = v.vote; voting_power = v.voting_power }) })) else cur.votes;
            let after = t0 >= deadline;
            Map.add(ballots, Nat64.compare, id, {
              cur with deadline; lastReadAt = t0; votes;
              closed = after;
              finalRead = after and seen;
            });
          };
          case _ {
            if (t0 > cur.deadline + UNREADABLE_CLOSE_SECONDS) {
              Map.add(ballots, Nat64.compare, id, { cur with lastReadAt = t0; closed = true });
            } else {
              Map.add(ballots, Nat64.compare, id, { cur with lastReadAt = t0 });
            };
          };
        };
      };
    };
  };

  // ── Buy-back and burn ─────────────────────────────────────────────────────────────

  func icpActor() : I.Ledger { ledger(icpLedger) };
  func poolAccount() : T.Account { { owner = menesPool; subaccount = null } };

  /// Read the MENES this canister holds and send all of it to the MENES ledger's minting
  /// account, read at runtime. Burning everything held means a burn that landed with its
  /// reply lost is never repeated: the next burn reads a balance without it.
  func startBurn() : async* () {
    if (burn != null) return;
    let menes = ledger(menesLedger);
    let bal = await menes.icrc1_balance_of(selfAccount());
    if (bal == 0 or burn != null) return;
    switch (await menes.icrc1_minting_account()) {
      case (?mint) {
        if (burn == null) burn := ?{ amount = bal; to = mint; createdAt = nowNs(); attempts = 0 };
      };
      case null { lastBuyReply := ?"the MENES ledger has no minting account; nothing burnt" };
    };
  };

  func driveBurn() : async* () {
    let bn = switch (burn) { case (?b) b; case null return };
    let r = try {
      ?(await ledger(menesLedger).icrc1_transfer({
        from_subaccount = null; to = bn.to; amount = bn.amount; fee = null;
        memo = ?Text.encodeUtf8("burn"); created_at_time = ?bn.createdAt;
      }))
    } catch (_) { null };
    switch (r) {
      case (?#Ok(_)) { menesBurnt += bn.amount; burn := null };
      case (?#Err(#Duplicate(_))) { menesBurnt += bn.amount; burn := null };
      // Below the ledger's minimum burn, too old, or the balance changed: start again from the
      // balance at the next buy.
      case (?#Err(e)) {
        switch (e) {
          case (#TemporarilyUnavailable or #CreatedInFuture(_)) burn := ?{ bn with attempts = bn.attempts + 1 };
          case _ { lastBuyReply := ?("burn not made: " # debug_show (e)); burn := null };
        };
      };
      case null {
        if (bn.attempts + 1 >= 20) burn := null else burn := ?{ bn with attempts = bn.attempts + 1 };
      };
    };
  };

  /// One step of the buy-back: start a buy when one is due, approve the pool for exactly
  /// that buy, call buyMenes with the price limit, then read the allowance to learn what the
  /// pool took. buyMenes is never called twice for one buy.
  func driveBuy() : async* () {
    if (burn != null) { await* driveBurn(); return };
    let fee = switch (feeOf(icpLedger)) { case (?f) f; case null return };
    switch (buy) {
      case null {
        if (nextBuyAt == 0 or Time.now() < nextBuyAt) return;
        await* startBurn();
        if (burn != null) { await* driveBurn(); return };
        let rnd = Blob.toArray(await mgmt().raw_rand());
        let lo = Blob.fromArray(Array.sliceToArray(rnd, 0, 8));
        let hi = Blob.fromArray(Array.sliceToArray(rnd, 8, 16));
        let drawn = L.draw(config.buyMinE8s, config.buyMaxE8s, lo);
        nextBuyAt := Time.now() + L.draw(config.buyDelayMinSeconds, config.buyDelayMaxSeconds, hi) * NS;
        if (buy != null) return;
        switch (L.buySize(drawn, get0(buybackReserve, icpLedger), fee, config.buyMinE8s)) {
          case null return;
          case (?size) {
            let booked = size + L.BUY_FEES * fee;
            sub(buybackReserve, icpLedger, booked);
            add(inFlight, icpLedger, booked);
            buy := ?{
              size; booked; approveFee = fee;
              minOut = L.minMenesOut(size, config.maxIcpE8sPerMenes);
              createdAt = nowNs();
              expiresAt = nowNs() + Nat64.fromNat(BUY_ALLOWANCE_SECONDS * NS);
              stage = #Approve; swapCalled = false; attempts = 0; reply = null;
            };
          };
        };
      };
      case _ {};
    };
    let b = switch (buy) { case (?b) b; case null return };
    switch (b.stage) {
      case (#Approve) {
        outstanding += 1;
        epoch += 1;
        try {
          let r = await icpActor().icrc2_approve({
            from_subaccount = null; spender = poolAccount(); amount = b.size + b.approveFee;
            expected_allowance = null; expires_at = ?b.expiresAt; fee = ?b.approveFee;
            memo = null; created_at_time = ?b.createdAt;
          });
          switch (r) {
            case (#Ok(_) or #Err(#Duplicate(_))) buy := ?{ b with stage = #Swap };
            // The booking was made with the old fee: give it back and book the buy again.
            case (#Err(#BadFee({ expected_fee }))) {
              setFee(icpLedger, expected_fee);
              sub(inFlight, icpLedger, b.booked);
              add(buybackReserve, icpLedger, b.booked);
              buy := null;
              nextBuyAt := Time.now();
            };
            case (#Err(#TemporarilyUnavailable or #CreatedInFuture(_))) buy := ?{ b with attempts = b.attempts + 1 };
            // Outcome unknown: the allowance will say.
            case (#Err(#TooOld)) buy := ?{ b with stage = #Check };
            case (#Err(e)) {
              // Refused: nothing was charged. The whole booking goes back to the reserve.
              sub(inFlight, icpLedger, b.booked);
              add(buybackReserve, icpLedger, b.booked);
              buy := null;
              buysRefused += 1;
              lastBuyReply := ?("approve refused: " # debug_show (e));
            };
          };
        } catch (e) {
          buy := ?{ b with attempts = b.attempts + 1; stage = if (b.attempts + 1 >= 20) #Check else #Approve; reply = ?("approve rejected: " # Error.message(e)) };
        } finally {
          outstanding -= 1;
          epoch += 1;
        };
      };
      case (#Swap) {
        // Written before the call: a lost reply goes to the allowance check, never to a
        // second buyMenes.
        buy := ?{ b with stage = #Check; swapCalled = true };
        outstanding += 1;
        epoch += 1;
        try {
          let r = await (with timeout = POOL_CALL_TIMEOUT_SECONDS) (actor (Principal.toText(menesPool)) : I.MenesPool).buyMenes(b.size, b.minOut);
          let reply = switch (r) {
            case (#ok(s)) { menesBought += s.amountOut; "bought " # Nat.toText(s.amountOut) # " MENES for " # Nat.toText(s.amountIn) # " e8s" };
            case (#err(e)) "pool refused: " # e;
          };
          buy := ?{ b with stage = #Check; swapCalled = true; reply = ?reply };
        } catch (e) {
          buy := ?{ b with stage = #Check; swapCalled = true; reply = ?("buyMenes rejected: " # Error.message(e)) };
        } finally {
          outstanding -= 1;
          epoch += 1;
        };
      };
      case (#Check) {
        let a = await icpActor().icrc2_allowance({ account = selfAccount(); spender = poolAccount() });
        let readAt = nowNs();
        let cur = switch (buy) { case (?c) c; case null return };
        switch (L.readBuy(a.allowance, cur.size + cur.approveFee, cur.swapCalled, readAt, cur.expiresAt, BUY_READ_MARGIN_NS)) {
          case (#Final(f)) { finishBuy(cur, f.taken, f.approveCharged, 0); await* startBurn(); await* driveBurn() };
          case (#Revoke(left)) buy := ?{ cur with stage = #Revoke({ left; at = nowNs() }); attempts = 0 };
          case (#Held(why)) buy := ?{ cur with stage = #Held(why) };
        };
      };
      case (#Revoke(rv)) {
        outstanding += 1;
        epoch += 1;
        try {
          // The same transaction on every retry: a lost reply is answered Duplicate.
          let r = await icpActor().icrc2_approve({
            from_subaccount = null; spender = poolAccount(); amount = 0;
            expected_allowance = ?rv.left; expires_at = null; fee = ?fee;
            memo = null; created_at_time = ?rv.at;
          });
          switch (buy) {
            case (?cur) switch (r) {
              case (#Ok(_) or #Err(#Duplicate(_))) {
                finishBuy(cur, L.takenAfterRevoke(cur.size + cur.approveFee, rv.left), true, fee);
              };
              // The pool took more in the meantime: read again.
              case (#Err(#AllowanceChanged(_))) buy := ?{ cur with stage = #Check };
              case (#Err(#BadFee({ expected_fee }))) { setFee(icpLedger, expected_fee); buy := ?{ cur with attempts = cur.attempts + 1 } };
              // Older than the ledger's deduplication window: whether an earlier try landed can
              // no longer be asked. By then the approval itself has expired, so nothing more moves.
              case (#Err(#TooOld)) buy := ?{ cur with stage = #Held("the revoke's outcome is unknown: older than the ledger's deduplication window") };
              case (#Err(e)) buy := ?{ cur with attempts = cur.attempts + 1; reply = ?("revoke refused: " # debug_show (e)) };
            };
            case null {};
          };
        } catch (e) {
          switch (buy) { case (?c) buy := ?{ c with attempts = c.attempts + 1; reply = ?("revoke rejected: " # Error.message(e)) }; case null {} };
        } finally {
          outstanding -= 1;
          epoch += 1;
        };
        if (buy == null) { await* startBurn(); await* driveBurn() };
      };
      case (#Held(_)) {
        // No new buy until the DAO resolves this one; MENES already bought is still burnt.
        await* startBurn();
        if (burn != null) await* driveBurn();
      };
    };
  };

  /// Close a buy whose outcome is known: what it spent leaves the books, the rest of its
  /// booking goes back to the buy-back reserve. A fee that rose after booking is paid from
  /// the reserve.
  func finishBuy(b : T.Buy, taken : Nat, approveCharged : Bool, revokeFee : Nat) {
    let spent = L.buySpent(b.approveFee, approveCharged, taken, revokeFee);
    sub(inFlight, icpLedger, b.booked);
    if (spent <= b.booked) {
      add(buybackReserve, icpLedger, b.booked - spent);
    } else {
      // Never a trap here: the ledger has already moved, and a trap would replay this forever.
      let excess = spent - b.booked;
      let fromBuyback = Nat.min(excess, get0(buybackReserve, icpLedger));
      sub(buybackReserve, icpLedger, fromBuyback);
      sub(daoReserve, icpLedger, Nat.min(excess - fromBuyback, get0(daoReserve, icpLedger)));
    };
    icpSpentOnBuys += spent;
    if (taken > 0) buys += 1 else buysRefused += 1;
    lastBuyReply := b.reply;
    buy := null;
  };

  // ── The deposit campaign ──────────────────────────────────────────────────────────
  //
  // Every value of the campaign lives in subaccounts of its own (the budget, and one per
  // seat), never in the main account, so the fee books and `measure` never see it. Each
  // subaccount moves only by this code's transactions and the pool's transfer_from for this
  // code's shields, so its ledger balance says whether a transaction whose reply was lost, or
  // that has aged out of the ledger's deduplication window, landed.
  //
  // A seat's life: the deposit is pulled into the seat's subaccount, the pool is approved for
  // it, and it is shielded into the pool as the joiner's own note at once. The seat then
  // qualifies for `qualifySeconds`, while every transaction of the pool account is held to the
  // floor. If none took it below the floor, the bonus is moved from the budget into the seat's
  // subaccount, the pool is approved for it, and it is shielded as the joiner's second note.
  //
  // A seat a shield took before the opening (#Unclaimed) starts with its deposit already in
  // the pool, counting from its ledger block. Its payer claims it with a bonus note; from
  // then on it is like any other seat. A seat nobody claims by its end is forfeited.

  let APPROVE_SECONDS : Nat = 7 * 86_400;
  let MAX_SHIELD_NO_EFFECT : Nat = 8;
  let MAX_ATTEMPTS : Nat = 20;
  let SEATS_PER_TICK : Nat = 10;
  /// The pool account's history is caught up on at least once a day while the campaign runs,
  /// so no catch-up has far to go; and, while a seat's qualifying time is up but not yet judged,
  /// again every RETRY_SECONDS until the index has them all.
  let SYNC_SECONDS : Nat = 86_400;
  let RETRY_SECONDS : Nat = 60;
  /// Transactions asked of the index per call (it answers a canister up to 2,000), and calls
  /// per tick; a longer history is gone through over several ticks.
  let HISTORY_PAGE : Nat = 1_000;
  let HISTORY_PAGES_PER_TICK : Nat = 5;
  /// A seat's deposit starts to count in the floor, and its bonus to be at stake, this long
  /// after the splitter saw the deposit land: the ledger block of the deposit is then certainly
  /// earlier, whatever the clocks of the two subnets.
  let COUNT_DELAY_SECONDS : Nat = 300;
  /// Index pages the opening goes through at most (the pool account's whole history).
  let MAX_OPEN_PAGES : Nat = 100;
  /// The most the splitter pays the pool for one proof check, in cycles (the pools' release
  /// charges 30 B). A pool asking more is not called until its price is back under the cap.
  let MAX_PROOF_PRICE : Nat = 100_000_000_000;

  func budgetAccount() : T.Account { { owner = self(); subaccount = ?L.campaignBudgetSubaccount() } };
  func seatAccount(i : Nat) : T.Account { { owner = self(); subaccount = ?L.campaignSeatSubaccount(i) } };
  func poolAt(p : Principal) : I.ShieldedPool { actor (Principal.toText(p)) };
  func poolOf(c : T.Campaign) : I.ShieldedPool { poolAt(c.params.pool) };
  func setSeat(x : T.Seat) { Map.add(seats, Nat.compare, x.index, x) };
  func freeSeat(x : T.Seat) {
    Map.remove(seats, Nat.compare, x.index);
    Map.remove(seatOf, Principal.compare, x.owner.owner);
  };
  func freshCall(i : Nat, note : Nat, attempt : Nat) : T.ShieldCall {
    { createdAt = nowNs(); nonce = L.shieldNonce(i, note, attempt); attempts = 0; last = null };
  };
  func freshTx() : T.Tx { { createdAt = nowNs(); attempts = 0 } };
  func seatBalance(i : Nat) : async* Nat { await icpActor().icrc1_balance_of(seatAccount(i)) };
  func countSeats(pred : T.Seat -> Bool) : Nat {
    var n = 0;
    for (x in Map.values(seats)) { if (pred(x)) n += 1 };
    n;
  };
  func toBeFunded() : Nat { countSeats(func(x) { L.stageToBeFunded(x.stage) }) };
  func seatsCounted() : Nat { countSeats(func(x) { L.seatCounts(x.stage, x.depositShielded) }) };
  func charging() : Bool { countSeats(func(x) { switch (x.stage) { case (#Charging(_)) true; case _ false } }) > 0 };
  /// A seat whose deposit is in the pool and whose bonus is still at stake.
  func atStake(s : T.SeatStage) : Bool { switch (s) { case (#Qualifying or #Unclaimed) true; case _ false } };
  func windowOpen(c : T.Campaign) : Bool { Time.now() < c.closesAt };

  type TxResult = { #landed; #retry : Text; #failed : Text; #tooOld; #badFee : Nat; #insufficient };
  func txResult(r : { #Ok : Nat; #Err : I.TransferError }) : TxResult {
    switch (r) {
      case (#Ok(_) or #Err(#Duplicate(_))) #landed;
      case (#Err(#TooOld)) #tooOld;
      case (#Err(#BadFee({ expected_fee }))) #badFee(expected_fee);
      case (#Err(#InsufficientFunds(_))) #insufficient;
      case (#Err(#TemporarilyUnavailable or #CreatedInFuture(_))) #retry(debug_show (r));
      case (#Err(e)) #failed(debug_show (e));
    };
  };

  /// One step of one seat. Every step either finishes, or leaves the seat as it was for the next
  /// tick; none is ever skipped.
  func driveSeat(i : Nat) : async* () {
    if (Map.containsKey(seatBusy, Nat.compare, i)) return;
    let c = switch (campaign) { case (?c) c; case null return };
    let fee = switch (feeOf(icpLedger)) { case (?f) f; case null return };
    Map.add(seatBusy, Nat.compare, i, ());
    try { await* seatStep(c, i, fee) } finally { Map.remove(seatBusy, Nat.compare, i) };
  };

  func seatStep(c : T.Campaign, i : Nat, fee : Nat) : async* () {
    let x = switch (Map.get(seats, Nat.compare, i)) { case (?x) x; case null return };
    let p = c.params;
    switch (x.stage) {
      case (#Pulling) {
        let amount = L.seatPull(Nat64.toNat(x.deposit), fee);
        let r = try {
          ?(await icpActor().icrc2_transfer_from({
            spender_subaccount = null; from = x.owner; to = seatAccount(i); amount; fee = ?fee;
            memo = ?L.memo8(Nat64.fromNat(i)); created_at_time = ?x.pull.createdAt;
          }))
        } catch (_) { null };
        let landed = func() { setSeat({ x with stage = #Approving; approve = freshTx() }) };
        switch (r) {
          case (?#Ok(_) or ?#Err(#Duplicate(_))) landed();
          // Too old to ask: the seat's subaccount says whether it landed (nothing else fills it).
          case (?#Err(#TooOld)) {
            if ((await* seatBalance(i)) >= amount) landed() else setSeat({ x with pull = { createdAt = nowNs(); attempts = x.pull.attempts + 1 } });
          };
          case (?#Err(#TemporarilyUnavailable or #CreatedInFuture(_))) setSeat({ x with pull = { x.pull with attempts = x.pull.attempts + 1 } });
          case (?#Err(#BadFee({ expected_fee }))) { setFee(icpLedger, expected_fee); freeSeat(x) };
          // Nothing moved (allowance, funds, ...): the seat is free again.
          case (?#Err(_)) freeSeat(x);
          case null setSeat({ x with pull = { x.pull with attempts = x.pull.attempts + 1 } });
        };
      };
      case (#Approving) await* seatApprove(c, x, fee, true);
      case (#ShieldDeposit) await* seatShield(c, x, fee, true);
      case (#Qualifying) {
        if (Time.now() < x.qualifiesAt) return;
        // Judged only once the pool account's history has been gone through to the seat's end.
        if (c.history.through < x.qualifiesAt) return;
        switch (x.breach) {
          case (?b) {
            let at = switch (b.block) { case (?n) "after ICP ledger block " # Nat64.toText(n); case null "when a seat started to count" };
            setSeat({ x with stage = #Forfeited("the pool's value was " # Nat.toText(b.value) # " e8s, below the campaign floor of " # Nat.toText(b.floor) # " e8s, at " # Int.toText(b.at) # " (ns), " # at) });
          };
          case null setSeat({ x with stage = #Funding; funding = freshTx() });
        };
      };
      case (#Unclaimed) {
        if (Time.now() < x.qualifiesAt) return;
        if (c.history.through < x.qualifiesAt) return;
        let blk = switch (x.earlier) { case (?e) Nat64.toText(e.block); case null "?" };
        setSeat({ x with stage = #Forfeited("no one claimed the seat taken by the shield at ICP ledger block " # blk # " before its qualifying time ended") });
      };
      case (#Funding) {
        let amount = L.seatFunding(p.bonus, fee);
        let r = try {
          ?(await icpActor().icrc1_transfer({
            from_subaccount = ?L.campaignBudgetSubaccount(); to = seatAccount(i); amount; fee = ?fee;
            memo = ?L.memo8(Nat64.fromNat(i)); created_at_time = ?x.funding.createdAt;
          }))
        } catch (_) { null };
        let tries = x.funding.attempts + 1;
        let funded = func() { setSeat({ x with stage = #ApprovingBonus; approveBonus = freshTx() }) };
        let again = func(fresh : Bool) {
          if (tries >= MAX_ATTEMPTS) {
            setSeat({ x with stage = #Forfeited("the bonus could not be moved from the budget after " # Nat.toText(tries) # " attempts") });
          } else {
            setSeat({ x with funding = { createdAt = if fresh nowNs() else x.funding.createdAt; attempts = tries } });
          };
        };
        switch (r) {
          case (?res) switch (txResult(res)) {
            case (#landed) funded();
            // Too old to ask: the seat's subaccount, empty since the deposit went into the pool,
            // says whether it landed.
            case (#tooOld) { if ((await* seatBalance(i)) >= amount) funded() else again(true) };
            case (#badFee(f)) { setFee(icpLedger, f); again(true) };
            case (#insufficient) setSeat({ x with stage = #Forfeited("the campaign budget could not pay the bonus") });
            case (#retry(_) or #failed(_)) again(false);
          };
          case null again(false);
        };
      };
      case (#ApprovingBonus) await* seatApprove(c, x, fee, false);
      case (#ShieldBonus) await* seatShield(c, x, fee, false);
      case (#Charging(why)) {
        // The deposit note was refused after the pool checked its proof. The charge goes to the
        // budget, then the rest is refunded.
        let ch = switch (x.charge) { case (?ch) ch; case null ({ tx = freshTx(); amount = p.refusedNoteCharge }) };
        setSeat({ x with charge = ?ch });
        let r = try {
          ?(await icpActor().icrc1_transfer({
            from_subaccount = ?L.campaignSeatSubaccount(i); to = budgetAccount(); amount = ch.amount; fee = ?fee;
            memo = ?L.memo8(Nat64.fromNat(i)); created_at_time = ?ch.tx.createdAt;
          }))
        } catch (_) { null };
        let y = switch (Map.get(seats, Nat.compare, i)) { case (?y) y; case null return };
        let refund = func() { setSeat({ y with stage = #Refunding(why) }) };
        let again = func(fresh : Bool) {
          let t = ch.tx.attempts + 1;
          // The charge is never worth stranding the refund over: after the attempts, the refund
          // goes ahead without it.
          if (t >= MAX_ATTEMPTS) refund() else setSeat({ y with charge = ?{ ch with tx = { createdAt = if fresh nowNs() else ch.tx.createdAt; attempts = t } } });
        };
        switch (r) {
          case (?res) switch (txResult(res)) {
            // Landed; or too old to ask, when the refund goes ahead without charging again (a
            // second charge is never sent for one refused note).
            case (#landed or #tooOld or #insufficient) refund();
            case (#badFee(f)) { setFee(icpLedger, f); again(true) };
            case (#retry(_) or #failed(_)) again(false);
          };
          case null again(false);
        };
      };
      case (#Refunding(why)) {
        let bal = await* seatBalance(i);
        let cur = switch (Map.get(seats, Nat.compare, i)) { case (?y) y; case null return };
        if (bal <= fee) { refunded({ cur with refund = null }, why); return };
        // The amount follows the balance; a new transaction whenever the balance changed.
        let rf = switch (cur.refund) {
          case (?rf) if (rf.amount + fee == bal) rf else ({ tx = freshTx(); amount = bal - fee });
          case null ({ tx = freshTx(); amount = bal - fee });
        };
        setSeat({ cur with refund = ?rf });
        let r = try {
          ?(await icpActor().icrc1_transfer({
            from_subaccount = ?L.campaignSeatSubaccount(i); to = cur.owner; amount = rf.amount; fee = ?fee;
            memo = ?L.memo8(Nat64.fromNat(i)); created_at_time = ?rf.tx.createdAt;
          }))
        } catch (_) { null };
        let y = switch (Map.get(seats, Nat.compare, i)) { case (?y) y; case null return };
        switch (r) {
          case (?res) switch (txResult(res)) {
            case (#landed) refunded(y, why);
            case (#badFee(f)) { setFee(icpLedger, f); setSeat({ y with refund = null }) };
            // Too old, or the balance moved: read it again and send what is there.
            case (#tooOld or #insufficient) setSeat({ y with refund = null });
            case (#retry(_) or #failed(_)) setSeat({ y with refund = ?{ rf with tx = { rf.tx with attempts = rf.tx.attempts + 1 } } });
          };
          case null setSeat({ y with refund = ?{ rf with tx = { rf.tx with attempts = rf.tx.attempts + 1 } } });
        };
      };
      case (#Done or #Forfeited(_) or #Refunded(_)) {};
    };
  };

  /// The refund has landed. A seat whose deposit never reached the pool frees its place and
  /// its principal.
  func refunded(y : T.Seat, why : Text) {
    setSeat({ y with stage = #Refunded(why) });
    if (not y.depositShielded) {
      switch (Map.get(seatOf, Principal.compare, y.owner.owner)) {
        case (?k) if (k == y.index) Map.remove(seatOf, Principal.compare, y.owner.owner);
        case null {};
      };
    };
  };

  /// Approve the pool for one of the seat's notes: its value and the transfer_from's fee.
  func seatApprove(c : T.Campaign, x : T.Seat, fee : Nat, deposit : Bool) : async* () {
    let i = x.index;
    let tx = if deposit x.approve else x.approveBonus;
    let value = if deposit Nat64.toNat(x.deposit) else c.params.bonus;
    let r = try {
      ?(await icpActor().icrc2_approve({
        from_subaccount = ?L.campaignSeatSubaccount(i); spender = { owner = c.params.pool; subaccount = null };
        amount = L.noteApprove(value, fee); expected_allowance = null;
        expires_at = ?(nowNs() + Nat64.fromNat(APPROVE_SECONDS * NS)); fee = ?fee;
        memo = null; created_at_time = ?tx.createdAt;
      }))
    } catch (_) { null };
    let cur = switch (Map.get(seats, Nat.compare, i)) { case (?y) y; case null return };
    let tries = tx.attempts + 1;
    let which = if deposit "deposit" else "bonus";
    let put = func(t : T.Tx) { if deposit setSeat({ cur with approve = t }) else setSeat({ cur with approveBonus = t }) };
    let again = func(fresh : Bool) {
      if (tries >= MAX_ATTEMPTS) {
        setSeat({ cur with stage = #Refunding("the pool could not be approved for the " # which # " note after " # Nat.toText(tries) # " attempts") });
      } else {
        put({ createdAt = if fresh nowNs() else tx.createdAt; attempts = tries });
      };
    };
    switch (r) {
      case (?#Ok(_) or ?#Err(#Duplicate(_))) {
        if deposit setSeat({ cur with stage = #ShieldDeposit; shieldDeposit = freshCall(i, 0, 0) }) else setSeat({ cur with stage = #ShieldBonus; shieldBonus = freshCall(i, 1, 0) });
      };
      // An approve sets the allowance (it does not add to it), so a fresh one is safe.
      case (?#Err(#TooOld or #Expired(_))) again(true);
      case (?#Err(#BadFee({ expected_fee }))) { setFee(icpLedger, expected_fee); again(true) };
      case (?#Err(#InsufficientFunds(_))) setSeat({ cur with stage = #Refunding("the seat's account cannot pay the approve for the " # which # " note") });
      case (?#Err(_)) again(false);
      case null again(false);
    };
  };

  /// Shield one of the seat's notes into the pool from the seat's subaccount. The same
  /// arguments are repeated until the pool answers for them; an intent of this splitter's left pending is
  /// driven with resume_shield first.
  func seatShield(c : T.Campaign, x : T.Seat, fee : Nat, deposit : Bool) : async* () {
    let pool = poolOf(c);
    let call = if deposit x.shieldDeposit else x.shieldBonus;
    let note = if deposit x.depositNote else x.bonusNote;
    let value : Nat64 = if deposit x.deposit else Nat64.fromNat(c.params.bonus);
    let waiting = switch (call.last) {
      case (?l) Text.startsWith(l, #text "PENDING:") or l == "REJECT:pending-token-mutation" or Text.startsWith(l, #text "rejected:");
      case null false;
    };
    var answer : ?{ outcome : Text; verifier : Text } = null;
    try {
      if (waiting) {
        let r = await pool.resume_shield();
        if (r.outcome != "REJECT:no-pending-shield" and r.outcome != "REJECT:not-pending-owner") {
          answer := ?{ outcome = r.outcome; verifier = r.verifier_outcome };
        };
      };
      if (answer == null) {
        // A pool with the hardening release checks a proof only when the check is paid for, or
        // the call carries work. The splitter pays the pool's own price, so its notes never
        // spend the pool's free-path budget. A pool without a price does not charge for checks.
        let price : Nat = try {
          switch ((await pool.forged_proof_guard_status()).settings) { case (?s) Nat64.toNat(s.verify_price); case null 0 };
        } catch (_) { 0 };
        if (price > MAX_PROOF_PRICE) throw Error.reject("the pool's proof price of " # Nat.toText(price) # " cycles is above the splitter's cap of " # Nat.toText(MAX_PROOF_PRICE));
        let r = await (with cycles = price) pool.shield({
          client_nonce = call.nonce; commitment = note.commitment; created_at_time = call.createdAt;
          ephemeral_key = note.ephemeral_key; from_subaccount = ?L.campaignSeatSubaccount(x.index);
          note_ciphertext = note.note_ciphertext; proof_hex = note.proof_hex; value; work = null;
        });
        answer := ?{ outcome = r.outcome; verifier = r.verifier_outcome };
      };
    } catch (e) {
      answer := ?{ outcome = "rejected: " # Error.message(e); verifier = "" };
    };
    let cur = switch (Map.get(seats, Nat.compare, x.index)) { case (?y) y; case null return };
    let a = switch (answer) { case (?a) a; case null return };
    let tries = call.attempts + 1;
    let put = func(k : T.ShieldCall) { if deposit setSeat({ cur with shieldDeposit = k }) else setSeat({ cur with shieldBonus = k }) };
    let which = if deposit "deposit" else "bonus";
    if (Text.startsWith(a.outcome, #text "rejected:")) { put({ call with attempts = tries; last = ?a.outcome }); return };
    switch (L.classifyShield(a.outcome, a.verifier)) {
      case (#Done) {
        if deposit {
          setSeat({ cur with depositShielded = true; shieldDeposit = { call with last = ?a.outcome }; stage = #Qualifying; qualifiesAt = Time.now() + c.params.qualifySeconds * NS });
        } else {
          setSeat({ cur with bonusShielded = true; shieldBonus = { call with last = ?a.outcome }; stage = #Done });
        };
      };
      case (#Pending or #Busy or #Retry) put({ call with attempts = tries; last = ?a.outcome });
      case (#NoEffect) {
        if (tries >= MAX_SHIELD_NO_EFFECT) {
          put({ call with attempts = tries; last = ?a.outcome });
          let y = switch (Map.get(seats, Nat.compare, x.index)) { case (?y) y; case null return };
          setSeat({ y with stage = #Refunding("the pool could not take the " # which # " note: " # a.outcome) });
        } else {
          // The pool moved nothing for these arguments: a fresh intent is safe.
          let k = freshCall(x.index, if deposit 0 else 1, tries);
          put({ k with attempts = tries; last = ?a.outcome });
        };
      };
      case (#Refused) {
        put({ call with attempts = tries; last = ?a.outcome });
        let y = switch (Map.get(seats, Nat.compare, x.index)) { case (?y) y; case null return };
        let why = "the pool refused the " # which # " note: " # a.outcome;
        // Only a refused deposit note is charged: its proof is the joiner's, and the check cost
        // the splitter the pool's price. A refused bonus note is refunded whole.
        if (deposit and c.params.refusedNoteCharge > 0) setSeat({ y with stage = #Charging(why) }) else setSeat({ y with stage = #Refunding(why) });
      };
    };
  };

  // ── The floor, from the pool account's history ────────────────────────────────────

  func indexOf(c : T.Campaign) : I.IcpIndex { actor (Principal.toText(c.params.index)) };
  func campaignPoolAccount(p : T.CampaignParams) : T.Account { { owner = p.pool; subaccount = p.poolSubaccount } };

  /// When the seat's deposit counts in the floor and its bonus is at stake.
  func seatWindow(p : T.CampaignParams, x : T.Seat) : ?T.SeatWindow {
    if (x.qualifiesAt == 0) return null;
    // A seat a shield took before the opening counts from that shield's own ledger time.
    let delay = if (x.earlier != null) 0 else COUNT_DELAY_SECONDS * NS;
    ?{ index = x.index; from = x.qualifiesAt - p.qualifySeconds * NS + delay; until = x.qualifiesAt; deposit = Nat64.toNat(x.deposit) };
  };

  // A catch-up in progress (transient: an upgrade restarts it from history.lastBlock).
  transient var walkOn : Bool = false;
  transient var walkThrough : Int = 0;
  transient var walkBalance : ?Nat = null;
  transient var walkCursor : ?Nat64 = null;
  transient var walkReached : Bool = false;
  transient let walkGot = List.empty<T.HistoryTx>();
  transient let walkShields = List.empty<{ block : Nat64; at : Int; from : Text; amount : Nat }>();

  func setHistory(f : T.History -> T.History) {
    switch (campaign) { case (?c) campaign := ?{ c with history = f(c.history) }; case null {} };
  };
  func historyStop(why : Text) {
    walkOn := false;
    List.clear(walkGot);
    List.clear(walkShields);
    setHistory(func(h) { { h with error = ?why } });
  };

  /// Whether the history needs catching up on now: a catch-up is under way; or the daily one
  /// is due while the campaign can still take or judge a seat; or a seat's qualifying time is up
  /// and the history has not reached its end.
  func historyDue(c : T.Campaign, now : Int) : Bool {
    if (walkOn) return true;
    var judging = false;
    var waiting = false;
    for (x in Map.values(seats)) {
      if (atStake(x.stage)) {
        judging := true;
        if (now >= x.qualifiesAt and c.history.through < x.qualifiesAt) waiting := true;
      };
    };
    // Until the history reaches the opening, the shields made before it have not all taken
    // their seats, and no one can join.
    if (c.history.through < c.openedAt) waiting := true;
    if (waiting and now >= lastSyncTry + RETRY_SECONDS * NS) return true;
    (judging or windowOpen(c)) and now >= nextSyncAt;
  };

  /// Catch up on the pool account's history and judge every moment of it against the floor.
  ///
  /// A catch-up starts from the index's progress: the time of the newest ledger block it holds,
  /// less 1 ns, bounds the stretch (`walkThrough`), since every block up to that time is in the
  /// index and any later block is later. The account's transactions are then read newest first
  /// back to the last one gone through, a few pages per tick. When that is reached they must add
  /// up, from the last balance, to the index's own balance; then those up to the bound are gone
  /// through in block order (L.floorPass), and the rest wait for the next catch-up.
  func syncHistory() : async* () {
    let c = switch (campaign) { case (?c) c; case null return };
    let now = Time.now();
    if (not historyDue(c, now)) return;
    if (not walkOn) {
      lastSyncTry := now;
      let n = Nat64.toNat((await indexOf(c).status()).num_blocks_synced);
      if (n == 0) { historyStop("the index holds no block yet"); return };
      let q = await (actor (Principal.toText(icpLedger)) : I.IcpBlocks).query_blocks({ start = Nat64.fromNat(n - 1); length = 1 });
      if (q.blocks.size() == 0 or Nat64.toNat(q.first_block_index) != n - 1) {
        historyStop("the ICP ledger did not return block " # Nat.toText(n - 1) # ", the index's newest; it is archived, so the index is far behind");
        return;
      };
      walkOn := true;
      walkThrough := Nat64.toNat(q.blocks[0].timestamp.timestamp_nanos) - 1;
      walkBalance := null;
      walkCursor := null;
      walkReached := false;
      List.clear(walkGot);
      List.clear(walkShields);
    };
    let h = c.history;
    var pages = 0;
    while (not walkReached and pages < HISTORY_PAGES_PER_TICK) {
      pages += 1;
      let start = switch (walkCursor) { case (?b) ?Nat64.toNat(b); case null null };
      let page = switch (await indexOf(c).get_account_transactions({ account = campaignPoolAccount(c.params); start; max_results = HISTORY_PAGE })) {
        case (#Ok(x)) x;
        case (#Err(e)) { historyStop("the index answered: " # e.message); return };
      };
      if (walkBalance == null) walkBalance := ?Nat64.toNat(page.balance);
      label each for (tx in page.transactions.values()) {
        switch (walkCursor) {
          case (?b) if (tx.id >= b) { historyStop("the index returned block " # Nat64.toText(tx.id) # " after block " # Nat64.toText(b) # ", out of order"); return };
          case null {};
        };
        switch (h.lastBlock) {
          case (?b) if (tx.id <= b) {
            if (tx.id != b) { historyStop("the index no longer lists block " # Nat64.toText(b) # ", the last one gone through"); return };
            walkReached := true;
            break each;
          };
          case null {};
        };
        let at = switch (tx.transaction.timestamp) {
          case (?t) Nat64.toNat(t.timestamp_nanos);
          case null { historyStop("the index gives block " # Nat64.toText(tx.id) # " no time"); return };
        };
        let e = L.txEffect(tx.transaction.operation, h.account, h.treasury);
        List.add(walkGot, { block = tx.id; at; raw = e.raw; counted = e.counted });
        switch (L.reservable(tx.transaction.operation, h.account, L.accountHex(c.params.pool, null), c.params.minDeposit)) {
          case (?r) List.add(walkShields, { block = tx.id; at; from = r.from; amount = r.amount });
          case null {};
        };
        walkCursor := ?tx.id;
      };
      if (not walkReached) {
        let oldest = switch (walkCursor, page.oldest_tx_id) { case (?b, ?o) b == o; case (null, null) true; case _ false };
        if (page.transactions.size() == 0 or oldest) {
          switch (h.lastBlock) {
            case (?b) { historyStop("the index's history of the pool account does not reach back to block " # Nat64.toText(b)); return };
            case null walkReached := true;
          };
        };
      };
    };
    if (not walkReached) return;
    // Every transaction since the last one gone through is in hand, newest first.
    let all = Array.reverse(List.toArray(walkGot));
    let shields = Array.reverse(List.toArray(walkShields));
    let balance = switch (walkBalance) { case (?b) b; case null 0 };
    walkOn := false;
    List.clear(walkGot);
    List.clear(walkShields);
    var sum : Int = h.raw;
    var prev : Int = 0;
    for (x in all.values()) {
      if (x.at < prev) { historyStop("block " # Nat64.toText(x.block) # " is earlier than the block before it"); return };
      prev := x.at;
      sum += x.raw;
    };
    if (sum != balance) {
      historyStop("the pool account's transactions add up to " # Int.toText(sum) # " e8s, but the index's balance is " # Nat.toText(balance) # " e8s");
      return;
    };
    let through = Int.max(walkThrough, h.through);
    let take = Array.filter<T.HistoryTx>(all, func(x) { x.at <= through });
    let c0 = switch (campaign) { case (?c) c; case null return };
    // The shields made from countsFrom until the opening take their seats, in block order,
    // before this stretch is judged: each counts from its own block, which is later than
    // every moment judged before (the index did not hold it then).
    for (x in shields.values()) {
      if (x.at <= through and x.at >= c0.params.countsFrom and x.at < c0.openedAt) reserveSeat(c0.params, x);
    };
    let c1 = switch (campaign) { case (?c) c; case null return };
    let windows = Array.filterMap<T.Seat, T.SeatWindow>(Iter.toArray(Map.values(seats)), func(x) { seatWindow(c1.params, x) });
    let breached = Array.filterMap<T.Seat, Nat>(Iter.toArray(Map.values(seats)), func(x) { if (x.breach != null) ?x.index else null });
    switch (L.floorPass({ openValue = c1.openValue; floorBps = c1.params.floorBps; after = h.through; through; value = h.value; windows; breached; txs = take; closest = h.closest })) {
      case (#err(e)) historyStop(e);
      case (#ok(r)) {
        for ((k, reading) in r.breaches.values()) {
          switch (Map.get(seats, Nat.compare, k)) { case (?y) if (y.breach == null) setSeat({ y with breach = ?reading }); case null {} };
        };
        var raw : Int = h.raw;
        for (x in take.values()) raw += x.raw;
        let last = if (take.size() > 0) ?take[take.size() - 1].block else h.lastBlock;
        setHistory(func(h0) {
          { h0 with lastBlock = last; raw = Int.abs(raw); value = r.value; through; transactions = h0.transactions + take.size(); below = h0.below + r.below; closest = r.closest; syncedAt = now; error = null };
        });
        nextSyncAt := now + SYNC_SECONDS * NS;
      };
    };
  };

  /// A shield made from countsFrom until the opening takes a seat, while seats are left: one
  /// per paying account, the first in block order.
  func reserveSeat(p : T.CampaignParams, x : { block : Nat64; at : Int; from : Text; amount : Nat }) {
    if (seatsCounted() >= p.seats) return;
    for (y in Map.values(seats)) {
      switch (y.earlier) { case (?e) if (e.block == x.block or e.from == x.from) return; case null {} };
    };
    let i = nextSeat;
    nextSeat += 1;
    let none = { createdAt = 0 : Nat64; attempts = 0 };
    let empty : T.Note = { commitment = ""; ephemeral_key = ""; note_ciphertext = ""; proof_hex = "" };
    setSeat({
      // Until its payer claims it, the seat's owner is its own account: an unclaimed seat
      // moves no money, it is only forfeited.
      index = i; owner = seatAccount(i); deposit = Nat64.fromNat(x.amount);
      depositNote = empty; bonusNote = empty; joinedAt = x.at; qualifiesAt = x.at + p.qualifySeconds * NS;
      pull = none; approve = none; funding = none; approveBonus = none;
      shieldDeposit = freshCall(i, 0, 0); shieldBonus = freshCall(i, 1, 0); charge = null; refund = null;
      depositShielded = true; bonusShielded = false; breach = null; stage = #Unclaimed;
      earlier = ?{ block = x.block; from = x.from };
    });
  };

  public type ClaimArgs = { block : Nat64; from_subaccount : ?Blob; bonus_note : T.Note };

  /// Claim the seat a shield made before the opening took: the caller names the shield's ICP
  /// ledger block and the subaccount it was paid from (the caller's own account must be the
  /// one that paid it), and gives the bonus note, built by the app for the pool's `shield`.
  public shared ({ caller }) func campaign_claim_deposit(a : ClaimArgs) : async { #ok : Text; #err : Text } {
    let c = switch (campaign) { case (?c) c; case null return #err("no campaign is open") };
    let shape = try { await poolOf(c).get_note_shape() } catch (e) { return #err("the pool did not answer: " # Error.message(e)) };
    var found : ?T.Seat = null;
    for (y in Map.values(seats)) { switch (y.earlier) { case (?e) if (e.block == a.block) found := ?y; case null {} } };
    let seat = switch (found) {
      case (?y) ?{ unclaimed = (switch (y.stage) { case (#Unclaimed) true; case _ false }); qualifiesAt = y.qualifiesAt; paidFrom = switch (y.earlier) { case (?e) e.from; case null "" } };
      case null null;
    };
    let facts : L.ClaimFacts = {
      caller; self = self(); now = Time.now(); seat; callerAccount = L.accountHex(caller, a.from_subaccount);
      fromSubaccount = a.from_subaccount; hasSeat = Map.containsKey(seatOf, Principal.compare, caller); note = a.bonus_note; shape;
    };
    switch (L.claimRefusal(c.params, facts)) { case (?why) return #err(why); case null {} };
    let x = switch (found) { case (?y) y; case null return #err("no seat was taken by a shield at that ledger block") };
    setSeat({ x with owner = { owner = caller; subaccount = a.from_subaccount }; bonusNote = a.bonus_note; stage = #Qualifying });
    Map.add(seatOf, Principal.compare, caller, x.index);
    #ok("seat " # Nat.toText(x.index) # " claimed; the deposit has counted since ICP ledger block " # Nat64.toText(a.block) # "; the bonus is paid at " # Int.toText(x.qualifiesAt) # " (ns) if the pool keeps the campaign floor until then");
  };

  /// When the window has closed and every seat is settled (none can still be paid, none is
  /// being charged), what is left of the budget goes back to the SNS treasury. The budget only
  /// moves by this code's transactions, so its balance then is all that is left.
  func driveReturn(b : T.Binding) : async* () {
    if (returnBusy) return;
    let c = switch (campaign) { case (?c) c; case null return };
    if (windowOpen(c) or toBeFunded() > 0 or charging()) return;
    switch (c.returned) { case (?r) if (r.landed) return; case null {} };
    let fee = switch (feeOf(icpLedger)) { case (?f) f; case null return };
    returnBusy := true;
    try {
      let bal = await icpActor().icrc1_balance_of(budgetAccount());
      let c1 = switch (campaign) { case (?c) c; case null return };
      if (bal <= fee) { campaign := ?{ c1 with returned = ?{ tx = freshTx(); amount = 0; landed = true } }; return };
      let ret = switch (c1.returned) {
        case (?r) if (r.amount + fee == bal) r else ({ tx = freshTx(); amount = bal - fee; landed = false });
        case null ({ tx = freshTx(); amount = bal - fee; landed = false });
      };
      campaign := ?{ c1 with returned = ?ret };
      let r = try {
        ?(await icpActor().icrc1_transfer({
          from_subaccount = ?L.campaignBudgetSubaccount(); to = { owner = b.governance; subaccount = null };
          amount = ret.amount; fee = ?fee; memo = ?Text.encodeUtf8("campaign-return"); created_at_time = ?ret.tx.createdAt;
        }))
      } catch (_) { null };
      let c2 = switch (campaign) { case (?c) c; case null return };
      let next = switch (r) {
        case (?res) switch (txResult(res)) {
          case (#landed) ?{ ret with landed = true };
          case (#badFee(f)) { setFee(icpLedger, f); null };
          case (#tooOld or #insufficient) null;
          case (#retry(_) or #failed(_)) ?{ ret with tx = { ret.tx with attempts = ret.tx.attempts + 1 } };
        };
        case null ?{ ret with tx = { ret.tx with attempts = ret.tx.attempts + 1 } };
      };
      campaign := ?{ c2 with returned = next };
    } finally { returnBusy := false };
  };

  func driveCampaign(b : T.Binding) : async* () {
    let c = switch (campaign) { case (?c) c; case null return };
    // A catch-up that fails decides nothing: no seat is judged on a stretch not gone through.
    try { await* syncHistory() } catch (e) { historyStop("a call failed: " # Error.message(e)) };
    var n = 0;
    for ((i, x) in Iter.toArray(Map.entries(seats)).values()) {
      let live = switch (x.stage) { case (#Done or #Forfeited(_) or #Refunded(_)) false; case (#Qualifying or #Unclaimed) Time.now() >= x.qualifiesAt; case _ true };
      if (live and n < SEATS_PER_TICK) { n += 1; await* driveSeat(i) };
    };
    await* driveReturn(b);
  };

  public type JoinArgs = { from_subaccount : ?Blob; deposit : Nat64; deposit_note : T.Note; bonus_note : T.Note };

  /// Take a seat. Before calling, approve the splitter (spender: this canister, no subaccount)
  /// for the deposit plus three ledger fees: the splitter pulls the deposit and two fees into
  /// the seat's own subaccount (they pay the pool's approve and the deposit note's
  /// transfer_from), and the ledger charges the pull's fee. The two notes are built by the
  /// joiner's app for the pool's `shield`: one worth the deposit, one worth the bonus. The
  /// deposit goes into the pool in this call when nothing is in the way, else on the next ticks.
  public shared ({ caller }) func campaign_join(args : JoinArgs) : async { #ok : Text; #err : Text } {
    let c = switch (campaign) { case (?c) c; case null return #err("no campaign is open") };
    if (binding == null) return #err("not bound to an SNS yet");
    if (feeOf(icpLedger) == null) return #err("the ICP fee has not been read yet");
    let shape = try { await poolOf(c).get_note_shape() } catch (e) { return #err("the pool did not answer: " # Error.message(e)) };
    let c1 = switch (campaign) { case (?c) c; case null return #err("no campaign is open") };
    let facts = {
      caller; self = self(); now = Time.now(); openedAt = c1.openedAt; closesAt = c1.closesAt;
      seatsTaken = seatsCounted(); hasSeat = Map.containsKey(seatOf, Principal.compare, caller);
      deposit = Nat64.toNat(args.deposit); fromSubaccount = args.from_subaccount;
      notes = [args.deposit_note, args.bonus_note]; shape; historyReady = c1.history.through >= c1.openedAt;
    };
    switch (L.joinRefusal(c1.params, facts)) { case (?why) return #err(why); case null {} };
    let i = nextSeat;
    nextSeat += 1;
    let none = { createdAt = 0 : Nat64; attempts = 0 };
    setSeat({
      index = i; owner = { owner = caller; subaccount = args.from_subaccount }; deposit = args.deposit;
      depositNote = args.deposit_note; bonusNote = args.bonus_note; joinedAt = Time.now(); qualifiesAt = 0;
      pull = freshTx(); approve = none; funding = none; approveBonus = none;
      shieldDeposit = freshCall(i, 0, 0); shieldBonus = freshCall(i, 1, 0); charge = null; refund = null;
      depositShielded = false; bonusShielded = false; breach = null; stage = #Pulling; earlier = null;
    });
    Map.add(seatOf, Principal.compare, caller, i);
    // Drive the seat until its deposit is in the pool, or it stops moving (the tick goes on).
    var steps = 0;
    label drive while (steps < 4) {
      let before = switch (Map.get(seats, Nat.compare, i)) { case (?x) x.stage; case null break drive };
      switch (before) { case (#Pulling or #Approving or #ShieldDeposit) {}; case _ break drive };
      await* driveSeat(i);
      steps += 1;
      let after = switch (Map.get(seats, Nat.compare, i)) { case (?x) x.stage; case null break drive };
      if (after == before) break drive;
    };
    let n = Nat.toText(i);
    switch (Map.get(seats, Nat.compare, i)) {
      case null #err("the deposit could not be pulled (check the approval: the deposit plus three ledger fees); the seat is free again");
      case (?x) switch (x.stage) {
        case (#Pulling) #ok("seat " # n # " taken; the deposit is being pulled and is retried until it lands");
        case (#Approving or #ShieldDeposit) #ok("seat " # n # " taken; the deposit is being put into the pool and is retried until it lands");
        case (#Qualifying) #ok("seat " # n # " taken; the deposit is in the pool as your note; the bonus is paid at " # Int.toText(x.qualifiesAt) # " (ns) if the pool keeps the campaign floor until then");
        case (#Charging(why)) #err(why # "; the deposit is refunded, less the refused-note charge");
        case (#Refunding(why) or #Refunded(why)) #err(why # "; the deposit is refunded");
        case (#Funding or #ApprovingBonus or #ShieldBonus or #Done or #Forfeited(_) or #Unclaimed) #ok("seat " # n # ": " # debug_show (x.stage));
      };
    };
  };

  /// Where the pool account's history starts for the campaign, or why it cannot open: the
  /// account's balance at countsFrom (the floor's base) and its last transaction before then,
  /// the balance now, and the shields from countsFrom that would take a seat now.
  type Opening = { value : Nat; lastBlock : ?Nat64; account : Text; treasury : Text; balance : Nat; transactions : Nat; shields : [(Nat64, Nat)] };

  /// Goes through the pool account's whole history, newest first, from the index, folding
  /// each page with `L.openingPage` (complete, in order, down to the account's first
  /// transaction) and closing it with `L.openingResult` (it adds up to the index's balance).
  func openingWalk(p : T.CampaignParams, index : I.IcpIndex, acct : T.Account, account : Text, treasury : Text) : async* { #ok : Opening; #err : Text } {
    let spender = L.accountHex(p.pool, null);
    var f = L.openingStart;
    var pages = 0;
    label walk loop {
      if (pages >= MAX_OPEN_PAGES) return #err("the pool account's history is longer than " # Nat.toText(MAX_OPEN_PAGES) # " index pages");
      pages += 1;
      let page = switch (await index.get_account_transactions({ account = acct; start = switch (f.cursor) { case (?b) ?Nat64.toNat(b); case null null }; max_results = HISTORY_PAGE })) {
        case (#Ok(x)) x;
        case (#Err(e)) return #err("the index answered: " # e.message);
      };
      switch (L.openingPage(p, account, treasury, spender, f, page)) {
        case (#err(w)) return #err(w);
        case (#more(g)) f := g;
        case (#done(g)) { f := g; break walk };
      };
    };
    switch (L.openingResult(p, f)) {
      case (#err(w)) #err(w);
      case (#ok(o)) #ok({ value = o.value; lastBlock = o.lastBlock; account; treasury; balance = o.balance; transactions = o.transactions; shields = o.shields });
    };
  };
  func campaignCheck(p : T.CampaignParams) : async* { #ok : Opening; #err : Text } {
    if (campaign != null) return #err("a campaign has already been opened");
    let fee = switch (feeOf(icpLedger)) { case (?f) f; case null return #err("the ICP fee has not been read yet") };
    switch (L.campaignParamsRefusal(p, fee)) { case (?w) return #err(w); case null {} };
    if (Array.find<T.FeeLedger>(ledgers, func(l) { Principal.equal(l.zkLedger, p.pool) and Principal.equal(l.token, icpLedger) }) == null) {
      return #err("the pool must be a shielded ICP ledger on the splitter's list");
    };
    let need = L.campaignBudgetNeed(p, fee);
    let bal = try { await icpActor().icrc1_balance_of(budgetAccount()) } catch (e) { return #err("the ICP ledger did not answer: " # Error.message(e)) };
    if (bal < need) return #err("the campaign budget account holds " # Nat.toText(bal) # " e8s; it must hold " # Nat.toText(need) # " (every seat's bonus and fees, and the final return's fee) before the campaign opens");
    // The index must serve the splitter's own ICP ledger.
    let index : I.IcpIndex = actor (Principal.toText(p.index));
    let served = try { await index.ledger_id() } catch (e) { return #err("the index did not answer: " # Error.message(e)) };
    if (not Principal.equal(served, icpLedger)) return #err("the index serves " # Principal.toText(served) # ", not the splitter's ICP ledger");
    // The account must be the pool's: it holds at least what the pool says it holds at rest
    // (its value and its unswept fees). The pool's treasury, where sweeps go, is another account.
    let custody = try { await (actor (Principal.toText(p.pool)) : I.PoolCustody).protocol_fee_status() } catch (e) {
      return #err("the pool did not answer protocol_fee_status: " # Error.message(e));
    };
    let acct = campaignPoolAccount(p);
    if (Principal.equal(custody.treasury_account.owner, acct.owner) and custody.treasury_account.subaccount == acct.subaccount) {
      return #err("the pool's treasury account is the pool account itself");
    };
    let held = try { await icpActor().icrc1_balance_of(acct) } catch (e) { return #err("the ICP ledger did not answer: " # Error.message(e)) };
    if (held < custody.pool_custody_at_rest or held == 0) {
      return #err("the account holds " # Nat.toText(held) # " e8s, less than the " # Nat.toText(custody.pool_custody_at_rest) # " the pool holds at rest: it is not the pool's account");
    };
    switch (L.countsFromRefusal(p, Time.now())) { case (?w) return #err(w); case null {} };
    // The starting point: the account's balance at countsFrom and its last transaction
    // before then, from its whole history.
    try {
      await* openingWalk(p, index, acct, L.accountHex(acct.owner, acct.subaccount), L.accountHex(custody.treasury_account.owner, custody.treasury_account.subaccount));
    } catch (e) { #err("the index did not answer: " # Error.message(e)) };
  };
  public shared func validate_open_campaign(p : T.CampaignParams) : async Validation {
    switch (await* campaignCheck(p)) {
      case (#err(w)) check(?w, "");
      case (#ok(o)) {
        var seen = "";
        for ((b, amount) in o.shields.values()) seen := seen # (if (seen == "") "" else ", ") # "block " # Nat64.toText(b) # " (" # Nat.toText(amount) # " e8s)";
        check(null, "open a deposit campaign: " # debug_show (p) # "; from the ICP index now: the pool account holds " # Nat.toText(o.balance) # " e8s (" # Nat.toText(o.transactions) # " transactions, adding up); at the moment the campaign counts from it held " # Nat.toText(o.value) # " e8s, the floor's base; shields since then that take a seat: " # (if (seen == "") "none" else seen) # ". All of it is read again when this executes, and shields made before then are included");
      };
    };
  };
  public shared ({ caller }) func dao_open_campaign(p : T.CampaignParams) : async () {
    requireGovernance(caller);
    let o = switch (await* campaignCheck(p)) { case (#err(w)) Runtime.trap(w); case (#ok(o)) o };
    let now = Time.now();
    // The history starts at countsFrom: the first catch-up goes through every transaction
    // since then, gives the shields their seats and judges them, before anyone can join.
    let history : T.History = {
      account = o.account; treasury = o.treasury; lastBlock = o.lastBlock; raw = o.value; value = o.value; through = p.countsFrom - 1;
      transactions = 0; below = 0; closest = null; syncedAt = now; error = null;
    };
    campaign := ?{ params = p; openedAt = now; closesAt = now + p.windowSeconds * NS; openValue = o.value; history; returned = null };
    nextSyncAt := now;
  };

  /// Close the window now: no new seat. Seats already taken carry on as they are.
  func closeCheck() : ?Text {
    switch (campaign) { case (?c) if (windowOpen(c)) null else ?"the window is already closed"; case null ?"no campaign is open" };
  };
  public shared func validate_close_campaign() : async Validation { check(closeCheck(), "close the campaign window now; seats taken carry on") };
  public shared ({ caller }) func dao_close_campaign() : async () {
    requireGovernance(caller);
    switch (closeCheck()) { case (?w) Runtime.trap(w); case null {} };
    switch (campaign) { case (?c) campaign := ?{ c with closesAt = Time.now() }; case null {} };
  };

  /// The account a treasury proposal sends the campaign budget to.
  public query func campaign_funding_account() : async T.Account { budgetAccount() };

  public query func campaign_status() : async { campaign : ?T.Campaign; seatsTaken : Nat; seats : [T.SeatView] } {
    let views = Array.map<(Nat, T.Seat), T.SeatView>(Iter.toArray(Map.entries(seats)), func((_, x)) {
      {
        index = x.index; owner = x.owner; account = seatAccount(x.index); deposit = x.deposit; joinedAt = x.joinedAt; qualifiesAt = x.qualifiesAt;
        stage = x.stage; depositShielded = x.depositShielded; bonusShielded = x.bonusShielded; breach = x.breach;
        lastShieldOutcome = if (x.depositShielded) x.shieldBonus.last else x.shieldDeposit.last; earlier = x.earlier;
      };
    });
    { campaign; seatsTaken = seatsCounted(); seats = views };
  };

  /// The campaign's books against the ledger: the budget must hold every seat's part that may
  /// still be paid, and the final return's fee.
  public shared func campaign_books() : async ?{ budget : Nat; committed : Nat; holds : Bool; seatBalances : [(Nat, Nat)] } {
    if (campaign == null) return null;
    let fee = switch (feeOf(icpLedger)) { case (?f) f; case null return null };
    let bal = await icpActor().icrc1_balance_of(budgetAccount());
    var sb : [(Nat, Nat)] = [];
    for (i in Iter.toArray(Map.keys(seats)).values()) { sb := Array.concat(sb, [(i, await* seatBalance(i))]) };
    let c1 = switch (campaign) { case (?c) c; case null return null };
    let returnedDone = switch (c1.returned) { case (?r) r.landed; case null false };
    let committedNow = if returnedDone 0 else L.budgetCommitted(c1.params, fee, toBeFunded(), seatsCounted(), windowOpen(c1));
    ?{ budget = bal; committed = committedNow; holds = bal >= committedNow; seatBalances = sb };
  };

  // ── The tick ──────────────────────────────────────────────────────────────────────

  func driveOuts() : async* () {
    var n = 0;
    for ((key, o) in Iter.toArray(Map.entries(outs)).values()) {
      let topUp = switch (o.purpose) { case (#TopUp(_)) true; case _ false };
      // Top-ups are driven by the Cycles step, which also notifies the CMC.
      if (not topUp and not o.ambiguous and n < OUTS_PER_TICK) {
        n += 1;
        ignore await* driveOut(key);
      };
    };
  };

  func refreshUnknownFees() : async* () {
    for (t in tokens().values()) {
      if (feeOf(t) == null) setFee(t, await ledger(t).icrc1_fee());
    };
  };

  func tickOnce() : async* Text {
    if (ticking) return "busy";
    ticking := true;
    var notes = "";
    try {
      switch (binding) {
        case null {
          try { await* tryBind() } catch (e) { bindNote := "binding attempt rejected: " # Error.message(e) };
          notes := bindNote;
        };
        case (?b) {
          try { await* refreshUnknownFees() } catch (e) { notes #= "fees: " # Error.message(e) # "; " };
          try { await* readBallots(b) } catch (e) { notes #= "ballots: " # Error.message(e) # "; " };
          try { await* driveOuts() } catch (e) { notes #= "transfers: " # Error.message(e) # "; " };
          try { await* startPeriodIfDue(b) } catch (e) { notes #= "period start: " # Error.message(e) # "; " };
          if (active) {
            try { await* advance(b) } catch (e) {
              if (step != #Record) {
                switch (step) { case (#Collect(_)) { collectError := Error.message(e); collect := { collect with attempts = collect.attempts + 1 } }; case _ {} };
              };
              notes #= "period step: " # Error.message(e) # "; ";
            };
          };
          try { await* driveBuy() } catch (e) { notes #= "buy-back: " # Error.message(e) # "; " };
          try { await* driveCampaign(b) } catch (e) { notes #= "campaign: " # Error.message(e) # "; " };
        };
      };
    } finally {
      ticking := false;
    };
    if (notes == "") "ok" else notes;
  };

  /// Run one tick now (the timer runs one every 15 seconds). Anyone may call it; it does
  /// only what is already due, so calling it cannot change any outcome, only its timing.
  public shared func tick() : async Text {
    if (Time.now() < lastManualTick + 5 * NS) return "too soon";
    lastManualTick := Time.now();
    await* tickOnce();
  };

  /// Try to bind now. Anyone may call it: what it binds to is read from the platform.
  public shared func bind() : async Text {
    if (binding != null) return "already bound";
    await* tryBind();
    bindNote;
  };

  // ── Ingress ───────────────────────────────────────────────────────────────────────

  /// Messages sent from outside the IC. A claim must come from a signed identity. tick,
  /// bind and reconcile call other canisters and spend the splitter's cycles, so they are
  /// taken from canisters only; the timer runs tick and bind on its own. Everything else is
  /// a read, or a DAO method that checks its caller is governance (a canister) itself.
  system func inspect({ caller : Principal; msg : {
    #tick : Any; #bind : Any; #claim : Any; #reconcile : Any;
    #validate_update_config : Any; #dao_update_config : Any; #validate_add_ledger : Any; #dao_add_ledger : Any;
    #validate_remove_ledger : Any; #dao_remove_ledger : Any; #validate_withdraw_reserve : Any; #dao_withdraw_reserve : Any;
    #validate_resolve_transfer : Any; #dao_resolve_transfer : Any; #validate_resolve_buy : Any; #dao_resolve_buy : Any;
    #validate_set_yield_account : Any; #dao_set_yield_account : Any;
    #validate_open_campaign : Any; #dao_open_campaign : Any; #validate_close_campaign : Any; #dao_close_campaign : Any;
    #campaign_join : Any; #campaign_claim_deposit : Any; #campaign_books : Any; #campaign_status : Any; #campaign_funding_account : Any;
    #getConfig : Any; #getBinding : Any; #status : Any; #neuronAccounts : Any; #transfers : Any; #periods : Any;
    #snapshot : Any; #ballotRecord : Any; #buyStats : Any; #books : Any;
  } }) : Bool {
    switch (msg) {
      case (#claim _ or #campaign_join _ or #campaign_claim_deposit _) not Principal.isAnonymous(caller);
      case (#tick _ or #bind _ or #reconcile _ or #campaign_books _) false;
      case _ true;
    };
  };

  // ── Claims ────────────────────────────────────────────────────────────────────────

  /// Claim a neuron's balance in a token to an account of the caller's choosing. The caller
  /// must hold Disburse or DisburseMaturity on the neuron, as governance reports it now. A
  /// claim already on its way is repeated exactly, to the account it was written with.
  public shared ({ caller }) func claim(args : { neuron : Blob; token : Principal; to : T.Account }) : async { #ok : Text; #err : Text } {
    let b = switch (binding) { case (?b) b; case null return #err("not bound to an SNS yet") };
    if (not validSubaccount(args.to)) return #err("a subaccount must be 32 bytes");
    if (Principal.isAnonymous(args.to.owner)) return #err("cannot pay the anonymous principal");
    if (Principal.equal(args.to.owner, self())) return #err("cannot pay the splitter itself");
    let resp = try { await govOf(b).get_neuron({ neuron_id = ?{ id = args.neuron } }) } catch (e) {
      return #err("governance did not answer: " # Error.message(e));
    };
    let perms = switch (resp.result) {
      case (?#Neuron(n)) n.permissions;
      case (?#Error(e)) return #err(e.error_message);
      case null return #err("no such neuron");
    };
    if (not L.mayClaim(caller, perms)) return #err("the caller holds neither Disburse nor DisburseMaturity on this neuron");
    let neuron = L.hex(args.neuron);
    let key = "claim/" # accountKey(args.token, neuron);
    if (not Map.containsKey(outs, Text.compare, key)) {
      let fee = switch (feeOf(args.token)) { case (?f) f; case null return #err("this token is not known to the splitter") };
      let a = accountOf(args.token, neuron);
      let amount = switch (L.claimAmount(a.claimable, fee)) {
        case (?x) x;
        case null return #err("the balance is at or below one ledger fee; it keeps growing until it is worth claiming");
      };
      setAccount(args.token, neuron, { a with claimable = 0 });
      sub(owed, args.token, a.claimable);
      book(key, #Claim({ neuron }), args.token, args.to, amount, fee);
    };
    switch (await* driveOut(key)) {
      case (#settled(blk)) #ok("paid at block " # Nat.toText(blk));
      case (#retry(why)) #ok("written and on its way; it is repeated until it lands (" # why # ")");
      case (#unwound(why)) #err("not paid, balance restored: " # why);
      case (#ambiguous) #err("the ledger cannot confirm this transfer any more; it is held until a DAO proposal resolves it");
      case (#busy) #ok("already on its way");
      case (#gone) #ok("already settled");
    };
  };

  // ── What only the DAO can do (SNS generic nervous system functions) ───────────────

  type Validation = { #Ok : Text; #Err : Text };

  func requireGovernance(caller : Principal) {
    switch (binding) {
      case null Runtime.trap("not bound to an SNS yet");
      case (?b) if (not Principal.equal(caller, b.governance)) Runtime.trap("only SNS governance may call this");
    };
  };
  func icpFeeOr0() : Nat { switch (feeOf(icpLedger)) { case (?f) f; case null 0 } };
  func check(why : ?Text, ok : Text) : Validation {
    if (binding == null) return #Err("not bound to an SNS yet");
    switch (why) { case (?w) #Err(w); case null #Ok(ok) };
  };

  func configCheck(c : T.Config) : ?Text {
    if (feeOf(icpLedger) == null) return ?"the ICP fee has not been read yet";
    L.configRefusal(c, icpFeeOr0());
  };
  public shared func validate_update_config(c : T.Config) : async Validation {
    check(configCheck(c), "new config: " # debug_show (c) # "; applies from the next period");
  };
  public shared ({ caller }) func dao_update_config(c : T.Config) : async () {
    requireGovernance(caller);
    switch (configCheck(c)) { case (?w) Runtime.trap(w); case null {} };
    config := c;
  };

  func addLedgerCheck(l : T.FeeLedger) : ?Text {
    if (Principal.equal(l.zkLedger, self())) return ?"the splitter cannot be its own fee ledger";
    if (Array.find<T.FeeLedger>(ledgers, func(x) { Principal.equal(x.zkLedger, l.zkLedger) }) != null) return ?"this ledger is already on the list";
    null;
  };
  /// The token the shielded ledger itself says it holds must be the one the proposal names:
  /// fees in any other token would arrive unmeasured, and nothing could move them.
  func tokenCheck(l : T.FeeLedger) : async* ?Text {
    let zk : I.ZkLedger = actor (Principal.toText(l.zkLedger));
    let held = try { (await (with timeout = ZK_CALL_TIMEOUT_SECONDS) zk.atomicity_status()).token_ledger } catch (e) {
      return ?("the shielded ledger did not say which token it holds: " # Error.message(e));
    };
    switch (held) {
      case (?t) if (Principal.equal(t, l.token)) null else ?("the shielded ledger holds " # Principal.toText(t) # ", not " # Principal.toText(l.token));
      case null ?"the shielded ledger has no token configured";
    };
  };
  public shared func validate_add_ledger(l : T.FeeLedger) : async Validation {
    switch (addLedgerCheck(l)) { case (?w) return check(?w, ""); case null {} };
    if (binding == null) return check(null, "");
    check(await* tokenCheck(l), "add shielded ledger " # Principal.toText(l.zkLedger) # " holding " # Principal.toText(l.token));
  };
  public shared ({ caller }) func dao_add_ledger(l : T.FeeLedger) : async () {
    requireGovernance(caller);
    switch (await* tokenCheck(l)) { case (?w) Runtime.trap(w); case null {} };
    // Checked after the await: the list may have changed while the ledger answered.
    switch (addLedgerCheck(l)) { case (?w) Runtime.trap(w); case null {} };
    ledgers := Array.concat(ledgers, [l]);
    if (not Map.containsKey(tokenFee, Principal.compare, l.token)) Map.add(tokenFee, Principal.compare, l.token, null);
  };

  func removeLedgerCheck(zk : Principal) : ?Text {
    if (Array.find<T.FeeLedger>(ledgers, func(x) { Principal.equal(x.zkLedger, zk) }) == null) ?"this ledger is not on the list" else null;
  };
  public shared func validate_remove_ledger(zk : Principal) : async Validation {
    check(removeLedgerCheck(zk), "remove shielded ledger " # Principal.toText(zk) # "; what it already paid stays shared and claimable");
  };
  public shared ({ caller }) func dao_remove_ledger(zk : Principal) : async () {
    requireGovernance(caller);
    switch (removeLedgerCheck(zk)) { case (?w) Runtime.trap(w); case null {} };
    ledgers := Array.filter<T.FeeLedger>(ledgers, func(x) { not Principal.equal(x.zkLedger, zk) });
  };

  public type ReserveWithdrawal = { token : Principal; reserve : T.ReserveKind; to : T.Account; amount : Nat };
  func withdrawCheck(w : ReserveWithdrawal) : ?Text {
    if (Principal.equal(w.token, icpLedger)) return ?"ICP reserves have their own routes (the SNS treasury and the buy-back)";
    if (not validSubaccount(w.to)) return ?"a subaccount must be 32 bytes";
    let fee = switch (feeOf(w.token)) { case (?f) f; case null return ?"this token's fee has not been read yet" };
    let have = switch (w.reserve) { case (#Dao) get0(daoReserve, w.token); case (#Buyback) get0(buybackReserve, w.token) };
    if (w.amount == 0 or w.amount + fee > have) return ?("the reserve holds " # Nat.toText(have) # ", which must cover the amount and one fee of " # Nat.toText(fee));
    null;
  };
  public shared func validate_withdraw_reserve(w : ReserveWithdrawal) : async Validation {
    check(withdrawCheck(w), "move " # Nat.toText(w.amount) # " of " # Principal.toText(w.token) # " from the " #
      (switch (w.reserve) { case (#Dao) "DAO"; case (#Buyback) "buy-back" }) # " reserve to " # debug_show (w.to));
  };
  public shared ({ caller }) func dao_withdraw_reserve(w : ReserveWithdrawal) : async () {
    requireGovernance(caller);
    switch (withdrawCheck(w)) { case (?why) Runtime.trap(why); case null {} };
    let fee = switch (feeOf(w.token)) { case (?f) f; case null Runtime.trap("fee unknown") };
    switch (w.reserve) { case (#Dao) sub(daoReserve, w.token, w.amount + fee); case (#Buyback) sub(buybackReserve, w.token, w.amount + fee) };
    book("reserve/" # Nat.toText(outSeq + 1), #Reserve({ kind = w.reserve }), w.token, w.to, w.amount, fee);
  };

  public type Resolution = { key : Text; landedAtBlock : ?Nat };
  func resolveCheck(r : Resolution) : ?Text {
    switch (Map.get(outs, Text.compare, r.key)) {
      case (?o) if (o.ambiguous) null else ?"this transfer is not ambiguous";
      case null ?"no such transfer";
    };
  };
  public shared func validate_resolve_transfer(r : Resolution) : async Validation {
    check(resolveCheck(r), switch (r.landedAtBlock) {
      case (?blk) "transfer " # r.key # " landed at block " # Nat.toText(blk) # ": remove it from the books";
      case null "transfer " # r.key # " did not land: return its value to where it came from";
    });
  };
  public shared ({ caller }) func dao_resolve_transfer(r : Resolution) : async () {
    requireGovernance(caller);
    switch (resolveCheck(r)) { case (?w) Runtime.trap(w); case null {} };
    switch (r.landedAtBlock) {
      case (?blk) settle(r.key, ?blk);
      case null unwind(r.key, "resolved by DAO proposal: did not land");
    };
  };

  /// A held buy: the DAO states the ICP it spent, fees included, as the ICP ledger's blocks
  /// show it (the approve, any transfer_from by the pool, any revoke).
  public type BuyResolution = { spent : Nat };
  func resolveBuyCheck(r : BuyResolution) : ?Text {
    switch (buy) {
      case (?b) switch (b.stage) {
        case (#Held(_)) if (r.spent > b.booked) ?"more than the buy booked" else null;
        case _ ?"the buy in progress is not held";
      };
      case null ?"no buy in progress";
    };
  };
  public shared func validate_resolve_buy(r : BuyResolution) : async Validation {
    check(resolveBuyCheck(r), "the held buy spent " # Nat.toText(r.spent) # " e8s: return the rest of its booking to the buy-back reserve");
  };
  public shared ({ caller }) func dao_resolve_buy(r : BuyResolution) : async () {
    requireGovernance(caller);
    switch (resolveBuyCheck(r)) { case (?w) Runtime.trap(w); case null {} };
    // Only a dead allowance can be closed: a live one could still be spent after the books move.
    let a = await icpActor().icrc2_allowance({ account = selfAccount(); spender = poolAccount() });
    if (a.allowance > 0) Runtime.trap("the pool's allowance is still live: the buy is not held");
    let b = switch (buy) { case (?b) b; case null Runtime.trap("no buy in progress") };
    switch (resolveBuyCheck(r)) { case (?w) Runtime.trap(w); case null {} };
    sub(inFlight, icpLedger, b.booked);
    add(buybackReserve, icpLedger, b.booked - r.spent);
    icpSpentOnBuys += r.spent;
    if (r.spent > 2 * b.approveFee) buys += 1 else buysRefused += 1;
    lastBuyReply := ?("resolved by DAO proposal: spent " # Nat.toText(r.spent) # " e8s");
    buy := null;
  };

  /// Where a token's private holders' share is paid. `to = null` stops the payments: the share
  /// then stays in the private holders' reserve. Two destinations are accepted:
  /// - the account the token's own shielded ledger names as its yield account (it folds what
  ///   arrives there into its holders' backing), read from that ledger when the proposal is
  ///   checked and again when it executes;
  /// - for ICP only, the SNS treasury (governance's main account), which can always move it.
  /// Anything else is refused, so the share can never be sent where nothing can use it.
  public type YieldSetting = { token : Principal; to : ?T.Account };
  func yieldCheck(y : YieldSetting) : async* ?Text {
    if (not Map.containsKey(tokenFee, Principal.compare, y.token)) return ?"this token is not known to the splitter";
    let to = switch (y.to) { case (?a) a; case null return null };
    if (not validSubaccount(to)) return ?"a subaccount must be 32 bytes";
    switch (binding) {
      case (?b) {
        if (Principal.equal(to.owner, b.governance)) {
          if (not Principal.equal(y.token, icpLedger)) return ?"only ICP may be paid to the SNS treasury";
          if (to.subaccount != null) return ?"the SNS treasury is governance's main account (no subaccount)";
          return null;
        };
      };
      case null return ?"not bound to an SNS yet";
    };
    let l = switch (Array.find<T.FeeLedger>(ledgers, func(x) { Principal.equal(x.zkLedger, to.owner) })) {
      case (?l) l;
      case null return ?"the destination is neither the SNS treasury nor a shielded ledger on the list";
    };
    if (not Principal.equal(l.token, y.token)) return ?"that shielded ledger holds another token";
    let named = try { await (with timeout = ZK_CALL_TIMEOUT_SECONDS) (actor (Principal.toText(l.zkLedger)) : I.YieldPool).yield_account() } catch (e) {
      return ?("the shielded ledger does not name a yield account: " # Error.message(e));
    };
    let same = Principal.equal(named.owner, to.owner) and (switch (named.subaccount, to.subaccount) {
      case (?a, ?b) Blob.equal(a, b);
      case (null, null) true;
      case _ false;
    });
    if (not same) return ?"the shielded ledger names another account as its yield account";
    null;
  };
  public shared func validate_set_yield_account(y : YieldSetting) : async Validation {
    let why = await* yieldCheck(y);
    check(why, switch (y.to) {
      case (?a) "pay the private holders' share of " # Principal.toText(y.token) # " to " # debug_show (a) # " from the next period";
      case null "stop paying the private holders' share of " # Principal.toText(y.token) # "; it stays in the reserve";
    });
  };
  public shared ({ caller }) func dao_set_yield_account(y : YieldSetting) : async () {
    requireGovernance(caller);
    switch (await* yieldCheck(y)) { case (?w) Runtime.trap(w); case null {} };
    switch (y.to) {
      case (?a) Map.add(yieldAccounts, Principal.compare, y.token, a);
      case null Map.remove(yieldAccounts, Principal.compare, y.token);
    };
  };

  // ── Reading the splitter ──────────────────────────────────────────────────────────

  public query func getConfig() : async {
    icpLedger : Principal; cmc : Principal; snsWasm : Principal; menesLedger : Principal;
    menesPool : Principal; holderCanister : Principal; ledgers : [T.FeeLedger]; config : T.Config;
  } {
    { icpLedger; cmc = cmcId; snsWasm = snsWasmId; menesLedger; menesPool; holderCanister; ledgers; config };
  };

  public query func getBinding() : async { binding : ?T.Binding; note : Text } { { binding; note = bindNote } };

  public query func status() : async {
    period : Nat; active : Bool; step : T.Step; nextPeriodAt : Int; collect : T.Collect;
    collectError : Text; topUps : [T.TopUp]; pendingTransfers : Nat; ambiguousTransfers : Nat;
    proposalsTracked : Nat; highestProposal : Nat64;
    /// While the Record step writes the period's credits: how many are written of how many.
    recording : ?{ written : Nat; total : Nat };
  } {
    var amb = 0;
    for (o in Map.values(outs)) { if (o.ambiguous) amb += 1 };
    {
      period = periodIndex; active; step; nextPeriodAt; collect; collectError; topUps;
      pendingTransfers = Map.size(outs); ambiguousTransfers = amb;
      proposalsTracked = Map.size(ballots); highestProposal;
      recording = if (recordFixed) ?{ written = recordNext; total = recordQueue.size() } else null;
    };
  };

  /// A neuron's account in every token.
  public query func neuronAccounts(neuron : Blob) : async [(Principal, T.NeuronAccount)] {
    let id = L.hex(neuron);
    Array.filterMap<Principal, (Principal, T.NeuronAccount)>(tokens(), func(t) {
      switch (Map.get(accounts, Text.compare, accountKey(t, id))) { case (?a) ?(t, a); case null null };
    });
  };

  public query func transfers() : async [(Text, T.Out)] { Iter.toArray(Map.entries(outs)) };

  public query func periods(from : Nat, count : Nat) : async [T.PeriodRecord] {
    let all = List.toArray(history);
    if (from >= all.size()) return [];
    Array.sliceToArray(all, from, Nat.min(all.size(), from + count));
  };

  /// The latest period's staker weights.
  public query func snapshot() : async ?T.Snapshot { lastSnapshot };

  public query func ballotRecord(id : Nat64) : async ?T.BallotRecord { Map.get(ballots, Nat64.compare, id) };

  public query func buyStats() : async T.BuyStats {
    let held = switch (buy) { case (?b) switch (b.stage) { case (#Held(why)) ?why; case _ null }; case null null };
    { buys; refused = buysRefused; icpSpent = icpSpentOnBuys; menesBought; menesBurnt; nextBuyAt; lastReply = lastBuyReply; held };
  };

  /// The committed side of the books, per token.
  public type BookLine = {
    token : Principal; fee : ?Nat; owed : Nat; daoReserve : Nat; buybackReserve : Nat; shieldedReserve : Nat;
    inFlight : Nat; paidClaims : Nat; paidTreasury : Nat; paidReserves : Nat; paidYield : Nat; yieldAccount : ?T.Account;
  };
  public query func books() : async [BookLine] {
    Array.map<Principal, BookLine>(tokens(), func(t) {
      {
        token = t; fee = feeOf(t); owed = get0(owed, t) + get0(queuedCredits, t); daoReserve = get0(daoReserve, t);
        buybackReserve = get0(buybackReserve, t); shieldedReserve = get0(shieldedReserve, t); inFlight = get0(inFlight, t);
        paidClaims = get0(paidClaims, t); paidTreasury = get0(paidTreasury, t); paidReserves = get0(paidReserves, t);
        paidYield = get0(paidYield, t); yieldAccount = Map.get(yieldAccounts, Principal.compare, t);
      };
    });
  };

  /// Both sides of the books for every token: the ledger balance and what is committed.
  public shared func reconcile() : async [T.Reconciliation] {
    var out : [T.Reconciliation] = [];
    for (t in tokens().values()) {
      let m = await* measure(t);
      let bal = switch (m) { case (?v) v; case null await ledger(t).icrc1_balance_of(selfAccount()) };
      let c = committed(t);
      let u = uncertain(t);
      out := Array.concat(out, [{
        token = t; balance = bal; owed = get0(owed, t) + get0(queuedCredits, t);
        reserves = get0(daoReserve, t) + get0(buybackReserve, t) + get0(shieldedReserve, t); inFlight = get0(inFlight, t);
        consistent = m != null; uncertain = u; holds = bal + u >= c; unshared = if (bal >= c) bal - c else 0;
      }]);
    };
    out;
  };

  transient let _ticker = Timer.recurringTimer<system>(#seconds TICK_SECONDS, func() : async () {
    ignore await* tickOnce();
  });
};
