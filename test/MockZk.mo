/// A test stand-in for a shielded ledger's protocol fee rail, with the semantics of the live
/// zk_ledger (src/Main.mo, protocol_fee_sweep / protocol_treasury_withdraw / resume_prepaid)
/// under docs/LEDGER-PATCH.md: the administrator OR the configured recipient's owner may sweep
/// and withdraw; one pending intent at a time; a completed intent is answered from its record;
/// amount + fee is reserved before the token transfer. It holds real tokens on a MockIcrc
/// ledger: revenue in its default account, the treasury in a subaccount.
///
/// It also stands in for the pool's `shield` / `resume_shield` / `get_note_shape`, with the
/// live pool's outcome texts (zk_ledger src/Main.mo): the value is pulled from
/// {caller, from_subaccount} by icrc2_transfer_from (spender: this canister's default
/// account, the ledger fee on top); one pending shield at a time; an intent already finalized
/// is answered ACCEPT:already-finalized; faults are injected per commitment. And for
/// `yield_account`, the account a pool folds into its holders' backing.
///
/// The proof check is priced as in the pools' hardening release (ProofGate.mo): with a price
/// set, a shield that does not attach that many cycles is answered REJECT:work (the free path
/// without work), and one that does has all its cycles accepted, kept even when the proof is
/// refused. With no price set, `forged_proof_guard_status` answers as the release before the
/// hardening does (a cool-down `config`, no `settings`), and nothing is charged. `status` answers the pool's value, which `withdraw`
/// lowers by sending real tokens out, as an unshield does.
import Map "mo:core/Map";
import Nat64 "mo:core/Nat64";
import Principal "mo:core/Principal";
import Text "mo:core/Text";
import Error "mo:core/Error";
import Array "mo:core/Array";
import Blob "mo:core/Blob";
import Cycles "mo:core/Cycles";
import Runtime "mo:core/Runtime";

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

  public type ShieldFault = {
    #pendingOnce; // pull the value, keep the intent pending, answer PENDING
    #busyOnce; // REJECT:pending-token-mutation, nothing done
    #noEffectOnce; // REJECT:token:...:no-effect, nothing done
    #refuse; // the verifier refuses the proof: outcome == verifier_outcome
    #trapOnce; // the call is rejected before anything is done
    #lostAfterPull; // the value is pulled and the intent finalized, then the call is rejected
  };
  public type DepositArgs = {
    client_nonce : Blob; commitment : Blob; created_at_time : Nat64; ephemeral_key : Blob;
    from_subaccount : ?Blob; note_ciphertext : Blob; proof_hex : Text; value : Nat64; work : ?Blob;
  };
  public type MutationResult = { outcome : Text; verifier_outcome : Text; pool_value : Nat };
  public type Shielded = { owner : Account; commitment : Blob; value : Nat };
  type TransferFrom = actor {
    icrc2_transfer_from : shared {
      spender_subaccount : ?Blob; from : Account; to : Account; amount : Nat; fee : ?Nat; memo : ?Blob; created_at_time : ?Nat64;
    } -> async { #Ok : Nat; #Err : { #InsufficientAllowance : { allowance : Nat }; #InsufficientFunds : { balance : Nat }; #BadFee : { expected_fee : Nat }; #TooOld; #Duplicate : { duplicate_of : Nat }; #TemporarilyUnavailable; #GenericError : { error_code : Nat; message : Text }; #CreatedInFuture : { ledger_time : Nat64 }; #BadBurn : { min_burn_amount : Nat } } };
  };
  let YIELD : Blob = "\02\02\02\02\02\02\02\02\02\02\02\02\02\02\02\02\02\02\02\02\02\02\02\02\02\02\02\02\02\02\02\02";
  var poolValue : Nat = 0;
  var shape : ?{ ephemeral_key_len : Nat; note_ciphertext_len : Nat } = null;
  var yieldOverride : ?Account = null;
  let shieldFaults = Map.empty<Blob, [ShieldFault]>();
  let finalized = Map.empty<Text, ()>();
  var shieldedNotes : [Shielded] = [];
  var pendingShield : ?{ caller : Principal; id : Text; args : DepositArgs } = null;
  var shieldCalls : Nat = 0;
  var resumeCalls : Nat = 0;
  var price : ?Nat64 = null;
  var cyclesTaken : Nat = 0;
  var paidChecks : Nat = 0;
  var unpaidRefused : Nat = 0;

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
  public shared func setShape(sh : ?{ ephemeral_key_len : Nat; note_ciphertext_len : Nat }) : async () { shape := sh };
  public shared func setYieldAccount(a : ?Account) : async () { yieldOverride := a };
  public shared func injectShield(commitment : Blob, fs : [ShieldFault]) : async () { Map.add(shieldFaults, Blob.compare, commitment, fs) };
  public query func shieldState() : async { poolValue : Nat; notes : [Shielded]; pending : Bool; shieldCalls : Nat; resumeCalls : Nat; cyclesTaken : Nat; paidChecks : Nat; unpaidRefused : Nat } {
    { poolValue; notes = shieldedNotes; pending = pendingShield != null; shieldCalls; resumeCalls; cyclesTaken; paidChecks; unpaidRefused };
  };
  public shared func setPrice(p : ?Nat64) : async () { price := p };
  /// A holder takes `amount` out: the pool's value falls by it and the tokens leave the pool's
  /// account for `to`, as an unshield sends them.
  public shared func withdraw(amount : Nat, to : Account) : async () {
    if (amount > poolValue) Runtime.trap("TEST: withdraw above the pool's value");
    let r = await token().icrc1_transfer({ from_subaccount = null; to; amount; fee = ?fee; memo = null; created_at_time = null });
    switch (r) { case (#Ok(_)) poolValue -= amount + fee; case (#Err(e)) Runtime.trap("TEST: withdraw " # debug_show (e)) };
  };
  /// A holder adds `amount` (minted to this canister's account by the test first).
  public shared func addValue(amount : Nat) : async () { poolValue += amount };

  // ── The shield rail ───────────────────────────────────────────────────────────────
  public query func get_note_shape() : async ?{ ephemeral_key_len : Nat; note_ciphertext_len : Nat } { shape };
  public query func status() : async { pool_value : Nat; note_count : Nat } { { pool_value = poolValue; note_count = shieldedNotes.size() } };
  public query func forged_proof_guard_status() : async {
    config : ?{ threshold : Nat; window_seconds : Nat; cooldown_seconds : Nat };
    settings : ?{ verify_price : Nat64; work_d_base : Nat64; fail_budget : Nat64 };
    difficulty : Nat;
  } {
    switch (price) {
      case (?p) ({ config = null; settings = ?{ verify_price = p; work_d_base = 8; fail_budget = 4 }; difficulty = 8 });
      case null ({ config = ?{ threshold = 0; window_seconds = 600; cooldown_seconds = 1_800 }; settings = null; difficulty = 0 });
    };
  };
  public query func yield_account() : async Account {
    switch (yieldOverride) { case (?a) a; case null ({ owner = self(); subaccount = ?YIELD }) };
  };

  func takeShieldFault(c : Blob) : ?ShieldFault {
    switch (Map.get(shieldFaults, Blob.compare, c)) {
      case (?fs) {
        if (fs.size() == 0) return null;
        // #refuse stays: a proof the verifier refuses is refused every time.
        switch (fs[0]) { case (#refuse) {}; case _ Map.add(shieldFaults, Blob.compare, c, Array.sliceToArray(fs, 1, fs.size())) };
        ?fs[0];
      };
      case null null;
    };
  };
  func result(o : Text, v : Text) : MutationResult { { outcome = o; verifier_outcome = v; pool_value = poolValue } };
  func shieldId(c : Principal, a : DepositArgs) : Text {
    Principal.toText(c) # "/" # debug_show (a.from_subaccount) # "/" # Nat64.toText(a.created_at_time) # "/" # debug_show (a.client_nonce)
    # "/" # Nat64.toText(a.value) # "/" # debug_show (a.commitment) # "/" # debug_show (a.ephemeral_key) # "/" # debug_show (a.note_ciphertext);
  };
  func finalize(c : Principal, id : Text, a : DepositArgs) {
    Map.add(finalized, Text.compare, id, ());
    poolValue += Nat64.toNat(a.value);
    shieldedNotes := Array.concat(shieldedNotes, [{ owner = { owner = c; subaccount = a.from_subaccount }; commitment = a.commitment; value = Nat64.toNat(a.value) }]);
  };
  func pull(c : Principal, a : DepositArgs) : async ?Text {
    let r = await (actor (Principal.toText(init.token)) : TransferFrom).icrc2_transfer_from({
      spender_subaccount = null; from = { owner = c; subaccount = a.from_subaccount }; to = { owner = self(); subaccount = null };
      amount = Nat64.toNat(a.value); fee = ?fee; memo = null; created_at_time = ?a.created_at_time;
    });
    switch (r) { case (#Ok(_) or #Err(#Duplicate(_))) null; case (#Err(e)) ?debug_show (e) };
  };

  public shared ({ caller }) func shield(a : DepositArgs) : async MutationResult {
    shieldCalls += 1;
    let id = shieldId(caller, a);
    if (Map.containsKey(finalized, Text.compare, id)) return result("ACCEPT:already-finalized", "ACCEPT");
    if (pendingShield != null) return result("REJECT:pending-token-mutation", "NOT_CALLED");
    if (a.commitment.size() != 32) return result("REJECT:commitment-length", "NOT_CALLED");
    switch (shape) {
      case (?sh) {
        if (a.ephemeral_key.size() != sh.ephemeral_key_len) return result("REJECT:ephemeral-key-shape", "NOT_CALLED");
        if (a.note_ciphertext.size() != sh.note_ciphertext_len) return result("REJECT:note-ciphertext-shape", "NOT_CALLED");
      };
      case null {};
    };
    // The proof check's price, as the hardening release takes it: before the check.
    switch (price) {
      case (?p) {
        if (Cycles.available() < Nat64.toNat(p)) { unpaidRefused += 1; return result("REJECT:work", "NOT_CALLED") };
        cyclesTaken += Cycles.accept<system>(Cycles.available());
        paidChecks += 1;
      };
      case null {};
    };
    switch (takeShieldFault(a.commitment)) {
      case (?#trapOnce) throw Error.reject("TEST: shield rejected");
      case (?#busyOnce) return result("REJECT:pending-token-mutation", "NOT_CALLED");
      case (?#noEffectOnce) return result("REJECT:token:InsufficientAllowance:no-effect", "ACCEPT");
      case (?#refuse) return result("REJECT:groth16-verify-false", "REJECT:groth16-verify-false");
      case (?#pendingOnce) {
        pendingShield := ?{ caller; id; args = a };
        switch (await pull(caller, a)) {
          case (?e) { pendingShield := null; return result("REJECT:token:" # e # ":no-effect", "ACCEPT") };
          case null {};
        };
        return result("PENDING:token-call:TEST", "ACCEPT");
      };
      case (?#lostAfterPull) {
        switch (await pull(caller, a)) {
          case (?e) return result("REJECT:token:" # e # ":no-effect", "ACCEPT");
          case null {};
        };
        finalize(caller, id, a);
        throw Error.reject("TEST: reply lost after the shield finalized");
      };
      case null {};
    };
    pendingShield := ?{ caller; id; args = a };
    let e = await pull(caller, a);
    pendingShield := null;
    switch (e) {
      case (?err) result("REJECT:token:" # err # ":no-effect", "ACCEPT");
      case null { finalize(caller, id, a); result("ACCEPT", "ACCEPT") };
    };
  };

  public shared ({ caller }) func resume_shield() : async MutationResult {
    resumeCalls += 1;
    let p = switch (pendingShield) { case (?p) p; case null return result("REJECT:no-pending-shield", "NOT_CALLED") };
    if (not Principal.equal(caller, p.caller)) return result("REJECT:not-pending-owner", "NOT_CALLED");
    pendingShield := null;
    finalize(p.caller, p.id, p.args);
    result("ACCEPT", "ACCEPT");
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
