/// A test MENES/ICP pool with the live pool's buyMenes shape (menes_icp_pool/main.mo): it
/// refuses a quote under minMenesOut before pulling, pulls ICP with icrc2_transfer_from from
/// the caller's default account, then sends MENES. Injected: paused, and a REJECT after the
/// ICP is pulled (the case the splitter must settle from the allowance alone).
import Principal "mo:core/Principal";
import Error "mo:core/Error";
import Nat "mo:core/Nat";

persistent actor class MockPool(init : { icp : Principal; menes : Principal }) = this {
  type Account = { owner : Principal; subaccount : ?Blob };
  type Icrc = actor {
    icrc2_transfer_from : shared { spender_subaccount : ?Blob; from : Account; to : Account; amount : Nat; fee : ?Nat; memo : ?Blob; created_at_time : ?Nat64 } -> async { #Ok : Nat; #Err : { #InsufficientAllowance : { allowance : Nat }; #InsufficientFunds : { balance : Nat }; #BadFee : { expected_fee : Nat }; #TemporarilyUnavailable; #TooOld; #Duplicate : { duplicate_of : Nat }; #GenericError : { error_code : Nat; message : Text }; #CreatedInFuture : { ledger_time : Nat64 }; #BadBurn : { min_burn_amount : Nat } } };
    icrc1_transfer : shared { from_subaccount : ?Blob; to : Account; amount : Nat; fee : ?Nat; memo : ?Blob; created_at_time : ?Nat64 } -> async { #Ok : Nat; #Err : { #InsufficientFunds : { balance : Nat }; #BadFee : { expected_fee : Nat }; #TemporarilyUnavailable; #TooOld; #Duplicate : { duplicate_of : Nat }; #GenericError : { error_code : Nat; message : Text }; #CreatedInFuture : { ledger_time : Nat64 }; #BadBurn : { min_burn_amount : Nat } } };
  };
  public type Fault = { #paused; #rejectAfterPull };

  /// MENES (e8s) per ICP e8, in millionths: 1_000_000 = one MENES e8 per ICP e8.
  var rateMicro : Nat = 100_000_000; // 100 MENES per ICP
  var fault : ?Fault = null;
  var swaps : Nat = 0;

  public shared func inject(f : ?Fault) : async () { fault := f };
  public shared func setRateMicro(r : Nat) : async () { rateMicro := r };
  public query func swapCount() : async Nat { swaps };

  public shared ({ caller }) func buyMenes(icpAmount : Nat, minMenesOut : Nat) : async { #ok : { amountIn : Nat; amountOut : Nat; fee : Nat; direction : { #BuyMenes; #SellMenes }; priceAfterMicroUsd : Nat }; #err : Text } {
    if (fault == ?#paused) return #err("Pool is paused");
    let out = icpAmount * rateMicro / 1_000_000;
    if (out < minMenesOut) return #err("Slippage: output " # Nat.toText(out) # " < min " # Nat.toText(minMenesOut));
    let icp : Icrc = actor (Principal.toText(init.icp));
    switch (await icp.icrc2_transfer_from({ spender_subaccount = null; from = { owner = caller; subaccount = null }; to = { owner = Principal.fromActor(this); subaccount = null }; amount = icpAmount; fee = null; memo = null; created_at_time = null })) {
      case (#Err(e)) return #err("ICP transferFrom failed: " # debug_show (e));
      case (#Ok(_)) {};
    };
    if (fault == ?#rejectAfterPull) { fault := null; throw Error.reject("TEST: rejected after the ICP was pulled") };
    let menes : Icrc = actor (Principal.toText(init.menes));
    switch (await menes.icrc1_transfer({ from_subaccount = null; to = { owner = caller; subaccount = null }; amount = out; fee = null; memo = null; created_at_time = null })) {
      case (#Err(e)) return #err("MENES send failed: " # debug_show (e));
      case (#Ok(_)) {};
    };
    swaps += 1;
    #ok({ amountIn = icpAmount; amountOut = out; fee = 0; direction = #BuyMenes; priceAfterMicroUsd = 0 });
  };
};
