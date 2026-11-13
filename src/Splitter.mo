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
import T "Types";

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
  let inFlight = Map.empty<Principal, Nat>();
  /// Outgoing transfers written before their call, by key.
  let outs = Map.empty<Text, T.Out>();
  var outSeq : Nat = 0;
  /// What left by each route, for the record.
  let paidTreasury = Map.empty<Principal, Nat>();
  let paidReserves = Map.empty<Principal, Nat>();
  let paidClaims = Map.empty<Principal, Nat>();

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

  // ── Transient: calls in progress ──────────────────────────────────────────────────
  /// Calls that move the splitter's value, in progress now; and a counter bumped whenever
  /// one starts or ends. A balance read is trusted only if neither changed around it.
  transient var outstanding : Nat = 0;
  transient var epoch : Nat = 0;
  transient let busy = Map.empty<Text, ()>();
  transient var ticking : Bool = false;
  transient var lastManualTick : Int = 0;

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
    get0(owed, t) + get0(queuedCredits, t) + get0(daoReserve, t) + get0(buybackReserve, t) + get0(inFlight, t);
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
          // Our intent is pending: the same call is repeated, the ledger's record answers it.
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
        totals := Array.concat(totals, [{
          token = t; shareable = amount; stakers = s.stakers; buyback = s.buyback; dao = s.dao;
          voters = s.voters; stakersRecorded; votersRecorded;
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
  func stepTreasury(b : T.Binding) : async* Bool {
    let fee = switch (feeOf(icpLedger)) { case (?f) f; case null return false };
    let key = "treasury/" # Nat.toText(periodIndex);
    let r = get0(daoReserve, icpLedger);
    if (r > fee and not Map.containsKey(outs, Text.compare, key)) {
      sub(daoReserve, icpLedger, r);
      book(key, #Treasury, icpLedger, { owner = b.governance; subaccount = null }, r - fee, fee);
      ignore await* driveOut(key);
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
    #getConfig : Any; #getBinding : Any; #status : Any; #neuronAccounts : Any; #transfers : Any; #periods : Any;
    #snapshot : Any; #ballotRecord : Any; #buyStats : Any; #books : Any;
  } }) : Bool {
    switch (msg) {
      case (#claim _) not Principal.isAnonymous(caller);
      case (#tick _ or #bind _ or #reconcile _) false;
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
  public query func books() : async [{
    token : Principal; fee : ?Nat; owed : Nat; daoReserve : Nat; buybackReserve : Nat; inFlight : Nat;
    paidClaims : Nat; paidTreasury : Nat; paidReserves : Nat;
  }] {
    Array.map<Principal, { token : Principal; fee : ?Nat; owed : Nat; daoReserve : Nat; buybackReserve : Nat; inFlight : Nat; paidClaims : Nat; paidTreasury : Nat; paidReserves : Nat }>(tokens(), func(t) {
      {
        token = t; fee = feeOf(t); owed = get0(owed, t) + get0(queuedCredits, t); daoReserve = get0(daoReserve, t);
        buybackReserve = get0(buybackReserve, t); inFlight = get0(inFlight, t);
        paidClaims = get0(paidClaims, t); paidTreasury = get0(paidTreasury, t); paidReserves = get0(paidReserves, t);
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
        reserves = get0(daoReserve, t) + get0(buybackReserve, t); inFlight = get0(inFlight, t);
        consistent = m != null; uncertain = u; holds = bal + u >= c; unshared = if (bal >= c) bal - c else 0;
      }]);
    };
    out;
  };

  transient let _ticker = Timer.recurringTimer<system>(#seconds TICK_SECONDS, func() : async () {
    ignore await* tickOnce();
  });
};
