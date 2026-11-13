/// A test ICRC-1/ICRC-2 ledger with failure injection. Stands in for the ICP, ckBTC and
/// MENES ledgers in the replica tests. It deduplicates on (caller, arguments) inside a
/// window measured on the IC clock, like the real ledgers, so a repeat is answered Duplicate
/// and a repeat after the window is answered TooOld.
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Nat64 "mo:core/Nat64";
import Int "mo:core/Int";
import Principal "mo:core/Principal";
import Text "mo:core/Text";
import Time "mo:core/Time";
import Error "mo:core/Error";
import Blob "mo:core/Blob";
import Array "mo:core/Array";

persistent actor class MockIcrc(init : { fee : Nat; minting : Principal; minBurn : Nat }) = this {

  type Account = { owner : Principal; subaccount : ?Blob };
  type TransferError = {
    #BadFee : { expected_fee : Nat };
    #BadBurn : { min_burn_amount : Nat };
    #InsufficientFunds : { balance : Nat };
    #TooOld;
    #CreatedInFuture : { ledger_time : Nat64 };
    #Duplicate : { duplicate_of : Nat };
    #TemporarilyUnavailable;
    #GenericError : { error_code : Nat; message : Text };
  };
  type ApproveError = {
    #BadFee : { expected_fee : Nat };
    #InsufficientFunds : { balance : Nat };
    #AllowanceChanged : { current_allowance : Nat };
    #Expired : { ledger_time : Nat64 };
    #TooOld;
    #CreatedInFuture : { ledger_time : Nat64 };
    #Duplicate : { duplicate_of : Nat };
    #TemporarilyUnavailable;
    #GenericError : { error_code : Nat; message : Text };
  };
  type TransferFromError = {
    #BadFee : { expected_fee : Nat };
    #BadBurn : { min_burn_amount : Nat };
    #InsufficientFunds : { balance : Nat };
    #InsufficientAllowance : { allowance : Nat };
    #TooOld;
    #CreatedInFuture : { ledger_time : Nat64 };
    #Duplicate : { duplicate_of : Nat };
    #TemporarilyUnavailable;
    #GenericError : { error_code : Nat; message : Text };
  };

  /// What the next calls of a method do instead of their normal work.
  public type Fault = {
    #reject; // refused before doing anything (a REJECT)
    #lostReply; // does the work, commits it, then answers with a REJECT
    #tempUnavailable;
    #genericError;
    #tooOld;
    #pass; // no fault on this call: lets a queue reach a later call
  };

  var fee : Nat = init.fee;
  var windowNs : Nat = 86_400_000_000_000;
  let balances = Map.empty<Text, Nat>();
  let allowances = Map.empty<Text, { allowance : Nat; expires_at : ?Nat64 }>();
  let seen = Map.empty<Text, { block : Nat; at : Nat64 }>();
  let faults = Map.empty<Text, [Fault]>();
  var blocks : Nat = 0;
  var transfers : Nat = 0;
  var tooOldAnswers : Nat = 0;
  var supply : Nat = 0;

  func key(a : Account) : Text {
    Principal.toText(a.owner) # "/" # (switch (a.subaccount) { case (?s) debug_show (s); case null "-" });
  };
  func isMinting(a : Account) : Bool { Principal.equal(a.owner, init.minting) and (a.subaccount == null) };
  func bal(a : Account) : Nat { switch (Map.get(balances, Text.compare, key(a))) { case (?v) v; case null 0 } };
  func setBal(a : Account, v : Nat) { Map.add(balances, Text.compare, key(a), v) };
  func nowNs() : Nat64 { Nat64.fromNat(Int.abs(Time.now())) };

  func takeFault(m : Text) : ?Fault {
    switch (Map.get(faults, Text.compare, m)) {
      case (?fs) {
        if (fs.size() == 0) return null;
        Map.add(faults, Text.compare, m, Array.sliceToArray(fs, 1, fs.size()));
        switch (fs[0]) { case (#pass) null; case (f) ?f };
      };
      case null null;
    };
  };

  public shared func ping() : async () {};

  /// Commit what was done so far, then answer with a REJECT: the caller cannot tell it
  /// happened.
  func loseReply() : async* () {
    await (actor (Principal.toText(Principal.fromActor(this))) : actor { ping : () -> async () }).ping();
    throw Error.reject("TEST: reply lost after the effect was committed");
  };

  // ── Test controls ─────────────────────────────────────────────────────────────────
  public shared func inject(method : Text, fs : [Fault]) : async () { Map.add(faults, Text.compare, method, fs) };
  public query func faultsLeft(method : Text) : async Nat {
    switch (Map.get(faults, Text.compare, method)) { case (?fs) fs.size(); case null 0 };
  };
  public shared func mint(to : Account, amount : Nat) : async Nat {
    setBal(to, bal(to) + amount);
    supply += amount;
    blocks += 1;
    blocks - 1;
  };
  public shared func setFee(f : Nat) : async () { fee := f };
  public shared func setWindowNs(w : Nat) : async () { windowNs := w };
  public query func stats() : async { blocks : Nat; transfers : Nat; tooOld : Nat; supply : Nat } {
    { blocks; transfers; tooOld = tooOldAnswers; supply };
  };

  // ── ICRC-1 ────────────────────────────────────────────────────────────────────────
  public query func icrc1_balance_of(a : Account) : async Nat { bal(a) };
  public query func icrc1_fee() : async Nat { fee };
  public query func icrc1_minting_account() : async ?Account { ?{ owner = init.minting; subaccount = null } };
  public query func icrc1_total_supply() : async Nat { supply };

  func dedup(kind : Text, caller : Principal, args : Text, createdAt : ?Nat64) : ?{ #dup : Nat; #old; #future } {
    switch (createdAt) {
      case null null;
      case (?t) {
        let now = nowNs();
        if (Nat64.toNat(t) + windowNs < Nat64.toNat(now)) return ?#old;
        if (Nat64.toNat(t) > Nat64.toNat(now) + 120_000_000_000) return ?#future;
        switch (Map.get(seen, Text.compare, kind # Principal.toText(caller) # args)) {
          case (?s) ?#dup(s.block);
          case null null;
        };
      };
    };
  };
  func remember(kind : Text, caller : Principal, args : Text, createdAt : ?Nat64, block : Nat) {
    switch (createdAt) {
      case (?t) Map.add(seen, Text.compare, kind # Principal.toText(caller) # args, { block; at = t });
      case null {};
    };
  };

  public shared ({ caller }) func icrc1_transfer(a : {
    from_subaccount : ?Blob; to : Account; amount : Nat; fee : ?Nat; memo : ?Blob; created_at_time : ?Nat64;
  }) : async { #Ok : Nat; #Err : TransferError } {
    var lose = false;
    switch (takeFault("icrc1_transfer")) {
      case (?#reject) throw Error.reject("TEST: injected reject");
      case (?#tempUnavailable) return #Err(#TemporarilyUnavailable);
      case (?#genericError) return #Err(#GenericError({ error_code = 1; message = "TEST: injected" }));
      case (?#tooOld) { tooOldAnswers += 1; return #Err(#TooOld) };
      case (?#lostReply) lose := true;
      case null {};
    };
    let from = { owner = caller; subaccount = a.from_subaccount };
    let argsKey = debug_show (a);
    switch (dedup("t", caller, argsKey, a.created_at_time)) {
      case (?#dup(b)) return #Err(#Duplicate({ duplicate_of = b }));
      case (?#old) { tooOldAnswers += 1; return #Err(#TooOld) };
      case (?#future) return #Err(#CreatedInFuture({ ledger_time = nowNs() }));
      case null {};
    };
    let burn = isMinting(a.to);
    let mintOut = isMinting(from);
    let f = if (burn or mintOut) 0 else fee;
    switch (a.fee) {
      case (?given) if (given != f) return #Err(#BadFee({ expected_fee = f }));
      case null {};
    };
    if (burn and a.amount < init.minBurn) return #Err(#BadBurn({ min_burn_amount = init.minBurn }));
    if (not mintOut) {
      let b = bal(from);
      if (b < a.amount + f) return #Err(#InsufficientFunds({ balance = b }));
      setBal(from, b - a.amount - f);
    } else { supply += a.amount };
    if (burn) { supply -= a.amount } else { setBal(a.to, bal(a.to) + a.amount) };
    supply -= f;
    let block = blocks;
    blocks += 1;
    transfers += 1;
    remember("t", caller, argsKey, a.created_at_time, block);
    if (lose) await* loseReply();
    #Ok(block);
  };

  // ── ICRC-2 ────────────────────────────────────────────────────────────────────────
  func allowanceKey(owner : Account, spender : Account) : Text { key(owner) # ">" # key(spender) };
  func currentAllowance(owner : Account, spender : Account) : Nat {
    switch (Map.get(allowances, Text.compare, allowanceKey(owner, spender))) {
      case (?x) {
        switch (x.expires_at) { case (?e) if (e < nowNs()) 0 else x.allowance; case null x.allowance };
      };
      case null 0;
    };
  };

  public query func icrc2_allowance(a : { account : Account; spender : Account }) : async { allowance : Nat; expires_at : ?Nat64 } {
    switch (Map.get(allowances, Text.compare, allowanceKey(a.account, a.spender))) {
      case (?x) ({ allowance = currentAllowance(a.account, a.spender); expires_at = x.expires_at });
      case null ({ allowance = 0; expires_at = null });
    };
  };

  public shared ({ caller }) func icrc2_approve(a : {
    from_subaccount : ?Blob; spender : Account; amount : Nat; expected_allowance : ?Nat; expires_at : ?Nat64;
    fee : ?Nat; memo : ?Blob; created_at_time : ?Nat64;
  }) : async { #Ok : Nat; #Err : ApproveError } {
    var lose = false;
    switch (takeFault("icrc2_approve")) {
      case (?#reject) throw Error.reject("TEST: injected reject");
      case (?#tempUnavailable) return #Err(#TemporarilyUnavailable);
      case (?#genericError) return #Err(#GenericError({ error_code = 1; message = "TEST: injected" }));
      case (?#tooOld) { tooOldAnswers += 1; return #Err(#TooOld) };
      case (?#lostReply) lose := true;
      case null {};
    };
    let owner = { owner = caller; subaccount = a.from_subaccount };
    let argsKey = debug_show (a);
    switch (dedup("a", caller, argsKey, a.created_at_time)) {
      case (?#dup(b)) return #Err(#Duplicate({ duplicate_of = b }));
      case (?#old) { tooOldAnswers += 1; return #Err(#TooOld) };
      case (?#future) return #Err(#CreatedInFuture({ ledger_time = nowNs() }));
      case null {};
    };
    switch (a.fee) { case (?g) if (g != fee) return #Err(#BadFee({ expected_fee = fee })); case null {} };
    switch (a.expected_allowance) {
      case (?e) { let c = currentAllowance(owner, a.spender); if (c != e) return #Err(#AllowanceChanged({ current_allowance = c })) };
      case null {};
    };
    let b = bal(owner);
    if (b < fee) return #Err(#InsufficientFunds({ balance = b }));
    setBal(owner, b - fee);
    supply -= fee;
    Map.add(allowances, Text.compare, allowanceKey(owner, a.spender), { allowance = a.amount; expires_at = a.expires_at });
    let block = blocks;
    blocks += 1;
    remember("a", caller, argsKey, a.created_at_time, block);
    if (lose) await* loseReply();
    #Ok(block);
  };

  public shared ({ caller }) func icrc2_transfer_from(a : {
    spender_subaccount : ?Blob; from : Account; to : Account; amount : Nat; fee : ?Nat; memo : ?Blob; created_at_time : ?Nat64;
  }) : async { #Ok : Nat; #Err : TransferFromError } {
    switch (takeFault("icrc2_transfer_from")) {
      case (?#reject) throw Error.reject("TEST: injected reject");
      case (?#tempUnavailable) return #Err(#TemporarilyUnavailable);
      case _ {};
    };
    let spender = { owner = caller; subaccount = a.spender_subaccount };
    switch (a.fee) { case (?g) if (g != fee) return #Err(#BadFee({ expected_fee = fee })); case null {} };
    let allow = currentAllowance(a.from, spender);
    if (allow < a.amount + fee) return #Err(#InsufficientAllowance({ allowance = allow }));
    let b = bal(a.from);
    if (b < a.amount + fee) return #Err(#InsufficientFunds({ balance = b }));
    setBal(a.from, b - a.amount - fee);
    setBal(a.to, bal(a.to) + a.amount);
    supply -= fee;
    let k = allowanceKey(a.from, spender);
    switch (Map.get(allowances, Text.compare, k)) {
      case (?x) Map.add(allowances, Text.compare, k, { x with allowance = allow - a.amount - fee });
      case null {};
    };
    let block = blocks;
    blocks += 1;
    transfers += 1;
    #Ok(block);
  };
};
