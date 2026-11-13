/// A test stand-in for a shielded ledger's protocol fee rail, with the semantics of the live
/// zk_ledger (src/Main.mo, protocol_fee_sweep / protocol_treasury_withdraw / resume_prepaid)
/// under docs/LEDGER-PATCH.md: the administrator OR the configured recipient's owner may sweep
/// and withdraw; one pending intent at a time; a completed intent is answered from its record;
/// amount + fee is reserved before the token transfer. It holds real tokens on a MockIcrc
/// ledger: revenue in its default account, the treasury in a subaccount.
import Map "mo:core/Map";
import Nat64 "mo:core/Nat64";
import Principal "mo:core/Principal";
import Text "mo:core/Text";
import Error "mo:core/Error";
import Array "mo:core/Array";

persistent actor class MockZk(init : { token : Principal; admin : Principal }) = this {

  type Account = { owner : Principal; subaccount : ?Blob };
  type TokenLedger = actor {
    icrc1_fee : shared query () -> async Nat;
    icrc1_transfer : shared {
      from_subaccount : ?Blob; to : Account; amount : Nat; fee : ?Nat; memo : ?Blob; created_at_time : ?Nat64;
    } -> async { #Ok : Nat; #Err : { #Duplicate : { duplicate_of : Nat }; #InsufficientFunds : { balance : Nat }; #BadFee : { expected_fee : Nat }; #TooOld; #TemporarilyUnavailable; #GenericError : { error_code : Nat; message : Text }; #CreatedInFuture : { ledger_time : Nat64 }; #BadBurn : { min_burn_amount : Nat } } };
  };

  public type Fault = {
    #reject; // a REJECT before anything is done
    #pendingOnce; // reserve, record the intent as pending, answer PENDING without paying
    #notAdmin; // answer REJECT:not-administrator (the unpatched ledger)
  };

  let TREASURY : Blob = "\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01";
  var revenue : Nat = 0;
  var treasury : Nat = 0;
  var recipient : ?Account = null;
  var fee : Nat = 10_000;
  var pending : ?{ id : Text; caller : Principal; source : { #sweep; #treasury }; to : Account; amount : Nat; createdAt : Nat64 } = null;
  let completed = Map.empty<Text, ()>();
  var faults : [Fault] = [];
  var sweeps : Nat = 0;
  var withdrawals : Nat = 0;

  func token() : TokenLedger { actor (Principal.toText(init.token)) };
  func self() : Principal { Principal.fromActor(this) };
  func authorized(c : Principal) : Bool {
    if (Principal.equal(c, init.admin)) return true;
    switch (recipient) { case (?r) Principal.equal(r.owner, c); case null false };
  };
  func takeFault() : ?Fault {
    if (faults.size() == 0) return null;
    let f = faults[0];
    faults := Array.sliceToArray(faults, 1, faults.size());
    ?f;
  };

  // ── Test controls ─────────────────────────────────────────────────────────────────
  public shared func inject(fs : [Fault]) : async () { faults := fs };
  public shared func setRecipient(r : ?Account) : async () { recipient := r };
  /// Fees earned: the test mints them into this canister's default account first.
  public shared func addRevenue(n : Nat) : async () { revenue += n };
  public shared func refreshFee() : async () { fee := await token().icrc1_fee() };
  public query func counters() : async { sweeps : Nat; withdrawals : Nat; pending : Bool } {
    { sweeps; withdrawals; pending = pending != null };
  };

  /// The token this ledger holds, as the live ledger's atomicity_status reports it (the
  /// splitter reads only this field).
  public query func atomicity_status() : async { token_ledger : ?Principal } { { token_ledger = ?init.token } };

  // ── The fee rail ──────────────────────────────────────────────────────────────────
  public query func protocol_fee_status() : async {
    send_fee : Nat; unshield_bps : Nat; recipient : ?Account; revenue : Nat; transparent_ledger_fee : Nat;
    pool_custody_at_rest : Nat; treasury : Nat; treasury_account : Account;
  } {
    {
      send_fee = 10_000; unshield_bps = 10; recipient; revenue; transparent_ledger_fee = fee;
      pool_custody_at_rest = revenue; treasury; treasury_account = { owner = self(); subaccount = ?TREASURY };
    };
  };

  func intentId(c : Principal, source : Text, amount : Nat64, createdAt : Nat64) : Text {
    Principal.toText(c) # "/" # source # "/" # Nat64.toText(amount) # "/" # Nat64.toText(createdAt);
  };

  func drive() : async { #ok : Nat; #err : Text } {
    let p = switch (pending) { case (?p) p; case null return #err("REJECT:no-pending-prepaid") };
    let r = await token().icrc1_transfer({
      from_subaccount = switch (p.source) { case (#sweep) null; case (#treasury) ?TREASURY };
      to = p.to; amount = p.amount; fee = ?fee; memo = null; created_at_time = ?p.createdAt;
    });
    switch (r) {
      case (#Ok(_) or #Err(#Duplicate(_))) {
        switch (p.source) { case (#sweep) { treasury += p.amount; sweeps += 1 }; case (#treasury) withdrawals += 1 };
        Map.add(completed, Text.compare, p.id, ());
        pending := null;
        #ok(treasury);
      };
      case (#Err(e)) #err("PENDING:prepaid-token:" # debug_show (e));
    };
  };

  func payout(caller : Principal, source : { #sweep; #treasury }, amount : Nat64, createdAt : Nat64) : async { #ok : Nat; #err : Text } {
    switch (takeFault()) {
      case (?#reject) throw Error.reject("TEST: injected reject");
      case (?#notAdmin) return #err("REJECT:not-administrator");
      case (?#pendingOnce) {
        let r = await reserveAndRecord(caller, source, amount, createdAt);
        switch (r) { case (#err(e)) return #err(e); case (#ok(_)) {} };
        return #err("PENDING:prepaid-token-call:TEST");
      };
      case null {};
    };
    if (not authorized(caller)) return #err("REJECT:not-administrator");
    if (pending != null) return #err("REJECT:pending-prepaid-mutation");
    if (amount == 0) return #err("REJECT:protocol-zero-value");
    let id = intentId(caller, switch (source) { case (#sweep) "sweep"; case (#treasury) "treasury" }, amount, createdAt);
    if (Map.containsKey(completed, Text.compare, id)) return #ok(treasury);
    switch (await reserveAndRecord(caller, source, amount, createdAt)) { case (#err(e)) return #err(e); case (#ok(_)) {} };
    await drive();
  };

  func reserveAndRecord(caller : Principal, source : { #sweep; #treasury }, amount : Nat64, createdAt : Nat64) : async { #ok : (); #err : Text } {
    if (not authorized(caller)) return #err("REJECT:not-administrator");
    if (pending != null) return #err("REJECT:pending-prepaid-mutation");
    let reserved = Nat64.toNat(amount) + fee;
    let to = switch (source) {
      case (#sweep) ({ owner = self(); subaccount = ?TREASURY });
      case (#treasury) switch (recipient) { case (?r) r; case null return #err("REJECT:protocol-fee-recipient-unset") };
    };
    switch (source) {
      case (#sweep) { if (revenue < reserved) return #err("REJECT:protocol-fee-insufficient"); revenue -= reserved };
      case (#treasury) { if (treasury < reserved) return #err("REJECT:protocol-treasury-insufficient"); treasury -= reserved };
    };
    let id = intentId(caller, switch (source) { case (#sweep) "sweep"; case (#treasury) "treasury" }, amount, createdAt);
    pending := ?{ id; caller; source; to; amount = Nat64.toNat(amount); createdAt };
    #ok(());
  };

  public shared ({ caller }) func protocol_fee_sweep(amount : Nat64, createdAt : Nat64) : async { #ok : Nat; #err : Text } {
    await payout(caller, #sweep, amount, createdAt);
  };

  public shared ({ caller }) func protocol_treasury_withdraw(amount : Nat64, createdAt : Nat64) : async { #ok : Nat; #err : Text } {
    await payout(caller, #treasury, amount, createdAt);
  };

  public shared ({ caller }) func resume_prepaid() : async { #ok : Nat; #err : Text } {
    let p = switch (pending) { case (?p) p; case null return #err("REJECT:no-pending-prepaid") };
    if (not Principal.equal(caller, p.caller) and not Principal.equal(caller, init.admin)) return #err("REJECT:not-pending-owner");
    await drive();
  };
};
