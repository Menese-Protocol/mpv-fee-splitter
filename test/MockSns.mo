/// A test SNS in one canister: it answers as SNS root (list_sns_canisters,
/// get_sns_canisters_summary), as SNS governance (neurons, proposals and ballots, mode,
/// parameters) and as NNS SNS-W (list_deployed_snses). As governance it calls the splitter's
/// DAO methods, the way an adopted generic-function proposal does. The real SNS is used in
/// the PocketIC run; this one exists so the replica tests can inject failures.
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Nat64 "mo:core/Nat64";
import Int32 "mo:core/Int32";
import Principal "mo:core/Principal";
import Text "mo:core/Text";
import Error "mo:core/Error";
import Array "mo:core/Array";
import Iter "mo:core/Iter";
import Blob "mo:core/Blob";
import Nat8 "mo:core/Nat8";
import T "../src/Types";
import IC "mo:core/InternetComputer";

persistent actor class MockSns(init : { ledger : Principal }) = this {

  type NeuronId = { id : Blob };
  type Permission = { principal : ?Principal; permission_type : [Int32] };
  public type Neuron = {
    id : ?NeuronId;
    staked_maturity_e8s_equivalent : ?Nat64;
    permissions : [Permission];
    cached_neuron_stake_e8s : Nat64;
    aging_since_timestamp_seconds : Nat64;
    dissolve_state : ?{ #DissolveDelaySeconds : Nat64; #WhenDissolvedTimestampSeconds : Nat64 };
    voting_power_percentage_multiplier : Nat64;
    neuron_fees_e8s : Nat64;
  };
  type Ballot = { vote : Int32; cast_timestamp_seconds : Nat64; voting_power : Nat64 };
  public type Proposal = {
    id : ?{ id : Nat64 };
    ballots : [(Text, Ballot)];
    proposal_creation_timestamp_seconds : Nat64;
    initial_voting_period_seconds : Nat64;
    wait_for_quiet_state : ?{ current_deadline_timestamp_seconds : Nat64 };
    decided_timestamp_seconds : Nat64;
  };
  type Splitter = actor {
    dao_update_config : shared T.Config -> async ();
    dao_add_ledger : shared T.FeeLedger -> async ();
    dao_remove_ledger : shared Principal -> async ();
    dao_withdraw_reserve : shared { token : Principal; reserve : T.ReserveKind; to : T.Account; amount : Nat } -> async ();
    dao_resolve_transfer : shared { key : Text; landedAtBlock : ?Nat } -> async ();
    dao_resolve_buy : shared { spent : Nat } -> async ();
  };

  let neurons = Map.empty<Text, Neuron>();
  let proposals = Map.empty<Nat64, Proposal>();
  let cycles = Map.empty<Principal, Nat>();
  var dapps : [Principal] = [];
  var mode : Int32 = 2;
  var listedBySnsW : Bool = true;
  var answersAsRoot : Bool = true;
  let faults = Map.empty<Text, Nat>(); // method -> rejects left

  func self() : Principal { Principal.fromActor(this) };
  func hex(b : Blob) : Text {
    let d = Iter.toArray("0123456789abcdef".chars());
    var t = "";
    for (x in b.values()) { let n = Nat8.toNat(x); t #= Text.fromChar(d[n / 16]) # Text.fromChar(d[n % 16]) };
    t;
  };
  func fault(m : Text) : async* () {
    switch (Map.get(faults, Text.compare, m)) {
      case (?n) if (n > 0) { Map.add(faults, Text.compare, m, n - 1); throw Error.reject("TEST: injected reject in " # m) };
      case null {};
    };
  };

  // ── Test controls ─────────────────────────────────────────────────────────────────
  public shared func inject(m : Text, n : Nat) : async () { Map.add(faults, Text.compare, m, n) };
  public query func faultsLeft(m : Text) : async Nat { switch (Map.get(faults, Text.compare, m)) { case (?n) n; case null 0 } };
  public shared func setDapps(ds : [Principal]) : async () { dapps := ds };
  public shared func setMode(m : Int32) : async () { mode := m };
  public shared func setListedBySnsW(b : Bool) : async () { listedBySnsW := b };
  public shared func setAnswersAsRoot(b : Bool) : async () { answersAsRoot := b };
  public shared func setCycles(c : Principal, n : Nat) : async () { Map.add(cycles, Principal.compare, c, n) };
  public shared func putNeuron(n : Neuron) : async () {
    switch (n.id) { case (?i) Map.add(neurons, Text.compare, hex(i.id), n); case null {} };
  };
  public shared func removeNeuron(id : Blob) : async () { Map.remove(neurons, Text.compare, hex(id)) };

  /// Neuron i of the scale measurement: id 0xA5, i (4 bytes, big-endian), then zeros.
  func scaleId(i : Nat) : Blob {
    Blob.fromArray(Array.tabulate<Nat8>(32, func(j) {
      if (j == 0) 0xA5 else if (j <= 4) Nat8.fromNat((i / (256 ** (4 - j))) % 256) else 0;
    }));
  };
  /// Neurons from..from+count-1 of the scale measurement, one Disburse holder each.
  public shared func generateNeurons(from : Nat, count : Nat, stake : Nat64, delay : Nat64, owner : Principal) : async () {
    for (i in Nat.range(from, from + count)) {
      let id = scaleId(i);
      Map.add(neurons, Text.compare, hex(id), {
        id = ?{ id }; staked_maturity_e8s_equivalent = ?(0 : Nat64); permissions = [{ principal = ?owner; permission_type = [5 : Int32] }];
        cached_neuron_stake_e8s = stake; aging_since_timestamp_seconds = 0 : Nat64; dissolve_state = ?#DissolveDelaySeconds(delay);
        voting_power_percentage_multiplier = 100 : Nat64; neuron_fees_e8s = 0 : Nat64;
      });
    };
  };
  /// A proposal on which scale neurons from..from+count-1 voted yes with voting power vp.
  public shared func generateProposal(id : Nat64, created : Nat64, votingSeconds : Nat64, from : Nat, count : Nat, vp : Nat64) : async () {
    Map.add(proposals, Nat64.compare, id, {
      id = ?{ id }; proposal_creation_timestamp_seconds = created; initial_voting_period_seconds = votingSeconds;
      wait_for_quiet_state = null; decided_timestamp_seconds = 0 : Nat64;
      ballots = Array.tabulate<(Text, Ballot)>(count, func(i) { (hex(scaleId(from + i)), { vote = 1 : Int32; cast_timestamp_seconds = 0 : Nat64; voting_power = vp }) });
    });
  };
  public shared func putProposal(p : Proposal) : async () {
    switch (p.id) { case (?i) Map.add(proposals, Nat64.compare, i.id, p); case null {} };
  };
  /// What governance does at the reward event after a proposal settles.
  public shared func clearBallots(id : Nat64) : async () {
    switch (Map.get(proposals, Nat64.compare, id)) {
      case (?p) Map.add(proposals, Nat64.compare, id, { p with ballots = [] });
      case null {};
    };
  };

  // ── As governance, executing adopted proposals ────────────────────────────────────
  /// Any governance call, as raw candid: the splitter sees governance as the caller.
  public shared func execRaw(s : Principal, method : Text, arg : Blob) : async Blob { await IC.call(s, method, arg) };
  public shared func execUpdateConfig(s : Principal, c : T.Config) : async () { await (actor (Principal.toText(s)) : Splitter).dao_update_config(c) };
  public shared func execAddLedger(s : Principal, l : T.FeeLedger) : async () { await (actor (Principal.toText(s)) : Splitter).dao_add_ledger(l) };
  public shared func execRemoveLedger(s : Principal, z : Principal) : async () { await (actor (Principal.toText(s)) : Splitter).dao_remove_ledger(z) };
  public shared func execWithdrawReserve(s : Principal, w : { token : Principal; reserve : T.ReserveKind; to : T.Account; amount : Nat }) : async () {
    await (actor (Principal.toText(s)) : Splitter).dao_withdraw_reserve(w);
  };
  public shared func execResolve(s : Principal, r : { key : Text; landedAtBlock : ?Nat }) : async () {
    await (actor (Principal.toText(s)) : Splitter).dao_resolve_transfer(r);
  };

  public shared func execResolveBuy(s : Principal, r : { spent : Nat }) : async () {
    await (actor (Principal.toText(s)) : Splitter).dao_resolve_buy(r);
  };

  // ── As SNS root ───────────────────────────────────────────────────────────────────
  public shared func list_sns_canisters(_ : {}) : async {
    root : ?Principal; swap : ?Principal; ledger : ?Principal; index : ?Principal;
    governance : ?Principal; dapps : [Principal]; archives : [Principal];
  } {
    if (not answersAsRoot) throw Error.reject("TEST: not an SNS root");
    { root = ?self(); swap = null; ledger = ?init.ledger; index = null; governance = ?self(); dapps; archives = [] };
  };
  public shared func get_sns_canisters_summary(_ : { update_canister_list : ?Bool }) : async {
    root : ?{ status : ?{ cycles : Nat }; canister_id : ?Principal };
    swap : ?{ status : ?{ cycles : Nat }; canister_id : ?Principal };
    ledger : ?{ status : ?{ cycles : Nat }; canister_id : ?Principal };
    index : ?{ status : ?{ cycles : Nat }; canister_id : ?Principal };
    governance : ?{ status : ?{ cycles : Nat }; canister_id : ?Principal };
    dapps : [{ status : ?{ cycles : Nat }; canister_id : ?Principal }];
    archives : [{ status : ?{ cycles : Nat }; canister_id : ?Principal }];
  } {
    await* fault("get_sns_canisters_summary");
    let s = func(c : Principal) : { status : ?{ cycles : Nat }; canister_id : ?Principal } {
      { status = switch (Map.get(cycles, Principal.compare, c)) { case (?n) ?{ cycles = n }; case null null }; canister_id = ?c };
    };
    {
      root = ?s(self()); swap = null; ledger = ?s(init.ledger); index = null; governance = null;
      dapps = Array.map<Principal, { status : ?{ cycles : Nat }; canister_id : ?Principal }>(dapps, s); archives = [];
    };
  };

  // ── As NNS SNS-W ──────────────────────────────────────────────────────────────────
  public query func list_deployed_snses(_ : {}) : async { instances : [{ root_canister_id : ?Principal; governance_canister_id : ?Principal; ledger_canister_id : ?Principal }] } {
    if (not listedBySnsW) return { instances = [] };
    { instances = [{ root_canister_id = ?self(); governance_canister_id = ?self(); ledger_canister_id = ?init.ledger }] };
  };

  // ── As SNS governance ─────────────────────────────────────────────────────────────
  public query func get_mode(_ : {}) : async { mode : ?Int32 } { { mode = ?mode } };
  public query func get_nervous_system_parameters(_ : Null) : async {
    neuron_minimum_dissolve_delay_to_vote_seconds : ?Nat64; max_dissolve_delay_seconds : ?Nat64;
    max_neuron_age_for_age_bonus : ?Nat64; max_dissolve_delay_bonus_percentage : ?Nat64; max_age_bonus_percentage : ?Nat64;
  } {
    {
      neuron_minimum_dissolve_delay_to_vote_seconds = ?2_629_800; max_dissolve_delay_seconds = ?252_460_800;
      max_neuron_age_for_age_bonus = ?126_230_400; max_dissolve_delay_bonus_percentage = ?100; max_age_bonus_percentage = ?25;
    };
  };
  public shared func list_neurons(a : { of_principal : ?Principal; limit : Nat32; start_page_at : ?NeuronId }) : async { neurons : [Neuron] } {
    await* fault("list_neurons");
    let all = Iter.toArray(Map.entries(neurons));
    let after = switch (a.start_page_at) { case (?s) ?hex(s.id); case null null };
    let rest = Array.filter<(Text, Neuron)>(all, func((k, _)) { switch (after) { case (?x) k > x; case null true } });
    let n = Nat.min(rest.size(), Nat32toNat(a.limit));
    { neurons = Array.tabulate<Neuron>(n, func(i) { rest[i].1 }) };
  };
  func Nat32toNat(x : Nat32) : Nat { Nat64.toNat(Nat64.fromNat32(x)) };
  public query func get_neuron(a : { neuron_id : ?NeuronId }) : async { result : ?{ #Error : { error_message : Text; error_type : Int32 }; #Neuron : Neuron } } {
    switch (a.neuron_id) {
      case (?i) switch (Map.get(neurons, Text.compare, hex(i.id))) {
        case (?n) ({ result = ?#Neuron(n) });
        case null ({ result = ?#Error({ error_message = "No neuron for given NeuronId."; error_type = 3 }) });
      };
      case null ({ result = null });
    };
  };
  public query func list_proposals(a : { include_reward_status : [Int32]; before_proposal : ?{ id : Nat64 }; limit : Nat32; exclude_type : [Nat64]; include_status : [Int32] }) : async { proposals : [Proposal] } {
    // Newest first, like governance; ballots are left out, as governance shows a caller only its own.
    let all = Array.reverse(Iter.toArray(Map.values(proposals)));
    let older = Array.filter<Proposal>(all, func(p) {
      switch (a.before_proposal, p.id) { case (?b, ?i) i.id < b.id; case (null, _) true; case _ false };
    });
    let n = Nat.min(older.size(), Nat32toNat(a.limit));
    { proposals = Array.tabulate<Proposal>(n, func(i) { { older[i] with ballots = [] } }) };
  };
  public shared func get_proposal(a : { proposal_id : ?{ id : Nat64 } }) : async { result : ?{ #Error : { error_message : Text; error_type : Int32 }; #Proposal : Proposal } } {
    await* fault("get_proposal");
    switch (a.proposal_id) {
      case (?i) switch (Map.get(proposals, Nat64.compare, i.id)) {
        case (?p) ({ result = ?#Proposal(p) });
        case null ({ result = ?#Error({ error_message = "no such proposal"; error_type = 3 }) });
      };
      case null ({ result = null });
    };
  };
};
