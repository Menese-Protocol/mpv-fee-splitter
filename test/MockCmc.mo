/// A test cycles minting canister: a fixed rate, notify_top_up that credits once per block
/// (a repeat answers the same), and injected answers (Processing, Refunded, rejects).
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Nat64 "mo:core/Nat64";
import Principal "mo:core/Principal";
import Error "mo:core/Error";
import Array "mo:core/Array";

persistent actor class MockCmc() {
  type NotifyError = {
    #Refunded : { reason : Text; block_index : ?Nat64 };
    #Processing;
    #TransactionTooOld : Nat64;
    #InvalidTransaction : Text;
    #Other : { error_code : Nat64; error_message : Text };
  };
  public type Fault = { #reject; #processing; #refunded };

  var permyriad : Nat64 = 50_000; // 5 XDR per ICP
  let notified = Map.empty<Nat64, { canister : Principal; cycles : Nat }>();
  var faults : [Fault] = [];

  public shared func inject(fs : [Fault]) : async () { faults := fs };
  public shared func setRate(r : Nat64) : async () { permyriad := r };
  public query func faultsLeft() : async Nat { faults.size() };
  public query func notifications() : async [(Nat64, { canister : Principal; cycles : Nat })] {
    var out : [(Nat64, { canister : Principal; cycles : Nat })] = [];
    for (e in Map.entries(notified)) { out := Array.concat(out, [e]) };
    out;
  };

  public query func get_icp_xdr_conversion_rate() : async { data : { timestamp_seconds : Nat64; xdr_permyriad_per_icp : Nat64 } } {
    { data = { timestamp_seconds = 0; xdr_permyriad_per_icp = permyriad } };
  };

  /// The e8s of a top-up are not looked up on the ledger here: the replica test checks the
  /// ICP transfer itself on the mock ICP ledger.
  public shared func notify_top_up(a : { block_index : Nat64; canister_id : Principal }) : async { #Ok : Nat; #Err : NotifyError } {
    if (faults.size() > 0) {
      let f = faults[0];
      faults := Array.sliceToArray(faults, 1, faults.size());
      switch (f) {
        case (#reject) throw Error.reject("TEST: injected reject");
        case (#processing) return #Err(#Processing);
        case (#refunded) return #Err(#Refunded({ reason = "TEST: refunded"; block_index = null }));
      };
    };
    switch (Map.get(notified, Nat64.compare, a.block_index)) {
      case (?n) #Ok(n.cycles);
      case null {
        let c = 1_000_000_000_000 + Nat64.toNat(a.block_index);
        Map.add(notified, Nat64.compare, a.block_index, { canister = a.canister_id; cycles = c });
        #Ok(c);
      };
    };
  };
};
