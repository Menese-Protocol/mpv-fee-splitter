/// The upgrade from the first installed module (daccbe9b…, four shares) to this one (five
/// shares: the private holders' share added). Only the stable fields whose type changed are
/// named here; every other field keeps its value as it is.
///
/// - `config`, `pConfig`: the shares gain `shieldedBps = 0`, so the split is exactly what it was
///   until a DAO proposal changes it.
/// - `history`, `recordTotals`: every recorded period's totals gain `shielded = 0`, which is
///   what those periods paid to private holders.
/// - `outs`: a transfer's purpose gains the `#Yield` case. Every written transfer keeps its
///   purpose, amount, memo and created_at_time exactly, so a retry repeats it as before.
import List "mo:core/List";
import Map "mo:core/Map";
import Text "mo:core/Text";
import Array "mo:core/Array";
import T "Types";

module {

  public type OldShares = { stakersBps : Nat; buybackBps : Nat; daoBps : Nat; votersBps : Nat };

  public type OldConfig = {
    shares : OldShares;
    periodSeconds : Nat;
    cycleFloor : Nat;
    cycleTarget : Nat;
    maxCyclesIcpPerPeriod : Nat;
    buyMinE8s : Nat;
    buyMaxE8s : Nat;
    buyDelayMinSeconds : Nat;
    buyDelayMaxSeconds : Nat;
    maxIcpE8sPerMenes : Nat;
    ballotReadSeconds : Nat;
  };

  public type OldPeriodTotals = {
    token : Principal;
    shareable : Nat;
    stakers : Nat;
    buyback : Nat;
    dao : Nat;
    voters : Nat;
    stakersRecorded : Nat;
    votersRecorded : Nat;
  };

  public type OldPeriodRecord = {
    index : Nat;
    startedAt : Int;
    endedAt : Int;
    neurons : Nat;
    heldByHolder : Nat;
    recordInstructions : Nat;
    voters : Nat;
    proposals : Nat;
    proposalsReadBeforeDeadlineOnly : Nat;
    collected : [(Principal, Text)];
    topUps : [T.TopUp];
    totals : [OldPeriodTotals];
  };

  public type OldPurpose = {
    #Claim : { neuron : Text };
    #Treasury;
    #Reserve : { kind : T.ReserveKind };
    #TopUp : { canister : Principal };
  };

  public type OldOut = {
    purpose : OldPurpose;
    token : Principal;
    to : T.Account;
    amount : Nat;
    fee : Nat;
    booked : Nat;
    memo : Blob;
    createdAt : Nat64;
    attempts : Nat;
    lastError : ?Text;
    ambiguous : Bool;
  };

  public func purpose(p : OldPurpose) : T.Purpose {
    switch (p) {
      case (#Claim(c)) #Claim(c);
      case (#Treasury) #Treasury;
      case (#Reserve(r)) #Reserve(r);
      case (#TopUp(t)) #TopUp(t);
    };
  };

  public func out(o : OldOut) : T.Out { { o with purpose = purpose(o.purpose) } };

  public func config(c : OldConfig) : T.Config {
    { c with shares = { c.shares with shieldedBps = 0 } };
  };

  public func totals(t : OldPeriodTotals) : T.PeriodTotals { { t with shielded = 0 } };

  public func record(r : OldPeriodRecord) : T.PeriodRecord {
    { r with totals = Array.map<OldPeriodTotals, T.PeriodTotals>(r.totals, totals) };
  };

  public func run(old : {
    var config : OldConfig;
    var pConfig : OldConfig;
    history : List.List<OldPeriodRecord>;
    var recordTotals : [OldPeriodTotals];
    outs : Map.Map<Text, OldOut>;
  }) : {
    var config : T.Config;
    var pConfig : T.Config;
    history : List.List<T.PeriodRecord>;
    var recordTotals : [T.PeriodTotals];
    outs : Map.Map<Text, T.Out>;
  } {
    {
      var config = config(old.config);
      var pConfig = config(old.pConfig);
      history = List.map<OldPeriodRecord, T.PeriodRecord>(old.history, record);
      var recordTotals = Array.map<OldPeriodTotals, T.PeriodTotals>(old.recordTotals, totals);
      outs = Map.map<Text, OldOut, T.Out>(old.outs, func(_k, o) { out(o) });
    };
  };
};
