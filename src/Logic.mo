/// The pure decision core of the fee splitter: no awaits, no state, no I/O. Every rule that
/// decides an amount, a weight, an eligibility or a refusal is here, so it can be checked
/// exhaustively without a replica.
import Array "mo:core/Array";
import Blob "mo:core/Blob";
import Nat "mo:core/Nat";
import Nat8 "mo:core/Nat8";
import Nat64 "mo:core/Nat64";
import Int32 "mo:core/Int32";
import Principal "mo:core/Principal";
import Text "mo:core/Text";
import Iter "mo:core/Iter";
import Map "mo:core/Map";
import T "Types";

module {

  public let BPS : Nat = 10_000;
  /// One whole MENES (8 decimals).
  public let MENES_UNIT : Nat = 100_000_000;
  /// SNS neuron permission types (rs/sns/governance/proto/.../governance.proto).
  public let PERMISSION_DISBURSE : Int32 = 5;
  public let PERMISSION_DISBURSE_MATURITY : Int32 = 8;
  /// SNS ballot votes: 0 unspecified, 1 yes, 2 no.
  public let VOTE_YES : Int32 = 1;
  public let VOTE_NO : Int32 = 2;
  /// The CMC's top-up memo, 'TPUP', as the 8-byte little-endian icrc1 memo it accepts
  /// (rs/nns/cmc/src/main.rs, get_u64_memo).
  public let MEMO_TOP_UP : Nat64 = 0x50555054;
  /// SNS governance mode: 1 normal, 2 before the decentralization swap has finished.
  public let MODE_NORMAL : Int32 = 1;

  // ── Shares ─────────────────────────────────────────────────────────────────────────

  public func sharesRefusal(s : T.Shares) : ?Text {
    if (s.stakersBps + s.buybackBps + s.daoBps + s.votersBps != BPS) {
      return ?"shares must add up to 10,000 basis points";
    };
    null;
  };

  /// Split `amount` into the four shares. The three fixed routes round down and the stakers
  /// take the rest, so the four add up to `amount` exactly.
  public func split(amount : Nat, s : T.Shares) : { stakers : Nat; buyback : Nat; dao : Nat; voters : Nat } {
    let buyback = amount * s.buybackBps / BPS;
    let dao = amount * s.daoBps / BPS;
    let voters = amount * s.votersBps / BPS;
    { stakers = amount - buyback - dao - voters; buyback; dao; voters };
  };

  /// Distribute `pool` across `weights` pro rata, rounding each part down. Returns the parts
  /// (zero parts omitted) and what was left undistributed. With no weight, nothing moves.
  public func distribute(pool : Nat, weights : [(Text, Nat)]) : { parts : [(Text, Nat)]; left : Nat } {
    var total = 0;
    for ((_, w) in weights.values()) { total += w };
    if (total == 0 or pool == 0) return { parts = []; left = pool };
    var given = 0;
    let parts = Array.filterMap<(Text, Nat), (Text, Nat)>(weights, func((id, w)) {
      let a = pool * w / total;
      given += a;
      if (a == 0) null else ?(id, a);
    });
    { parts; left = pool - given };
  };

  // ── Voting power (rs/sns/governance/src/neuron.rs, Neuron::voting_power) ──────────

  public type NeuronFacts = {
    cachedStake : Nat;
    neuronFees : Nat;
    stakedMaturity : Nat;
    dissolveDelaySeconds : Nat; // already resolved against now
    ageSeconds : Nat; // already resolved against now
    multiplierPercent : Nat;
  };

  public type VpParams = {
    maxDissolveDelaySeconds : Nat;
    maxNeuronAgeForAgeBonus : Nat;
    maxDissolveDelayBonusPercentage : Nat;
    maxAgeBonusPercentage : Nat;
  };

  /// The same integer arithmetic, in the same order, as governance.
  public func votingPower(n : NeuronFacts, p : VpParams) : Nat {
    let stake : Nat = if (n.cachedStake >= n.neuronFees) n.cachedStake - n.neuronFees + n.stakedMaturity else n.stakedMaturity;
    let d = Nat.min(n.dissolveDelaySeconds, p.maxDissolveDelaySeconds);
    let dStake = stake + (if (p.maxDissolveDelaySeconds > 0) {
      (stake * d * p.maxDissolveDelayBonusPercentage) / (100 * p.maxDissolveDelaySeconds)
    } else 0);
    let a = Nat.min(n.ageSeconds, p.maxNeuronAgeForAgeBonus);
    let adStake = dStake + (if (p.maxNeuronAgeForAgeBonus > 0) {
      (dStake * a * p.maxAgeBonusPercentage) / (100 * p.maxNeuronAgeForAgeBonus)
    } else 0);
    adStake * n.multiplierPercent / 100;
  };

  /// Dissolve delay as governance resolves it: the recorded delay for a non-dissolving neuron,
  /// the time left for a dissolving one, zero otherwise.
  public func dissolveDelay(state : ?{ #DissolveDelaySeconds : Nat64; #WhenDissolvedTimestampSeconds : Nat64 }, nowSeconds : Nat64) : Nat {
    switch (state) {
      case (?#DissolveDelaySeconds(d)) Nat64.toNat(d);
      case (?#WhenDissolvedTimestampSeconds(ts)) if (ts > nowSeconds) Nat64.toNat(ts - nowSeconds) else 0;
      case null 0;
    };
  };

  public func ageSeconds(agingSince : Nat64, nowSeconds : Nat64) : Nat {
    if (nowSeconds > agingSince) Nat64.toNat(nowSeconds - agingSince) else 0;
  };

  /// Eligible for the stakers' share: a dissolve delay of at least the voting minimum.
  public func eligible(dissolveDelaySeconds : Nat, minimumToVote : Nat) : Bool {
    dissolveDelaySeconds >= minimumToVote;
  };

  // ── Voters ─────────────────────────────────────────────────────────────────────────

  /// The voting power a ballot used: its recorded voting power if it voted yes or no.
  public func ballotWeight(vote : Int32, votingPower : Nat) : Nat {
    if (vote == VOTE_YES or vote == VOTE_NO) votingPower else 0;
  };

  /// Sum the voting power used per neuron over a set of proposals' votes. The result is in
  /// neuron-id order, so the same votes always give the same list.
  public func voterWeights(proposals : [[(Text, Nat)]]) : [(Text, Nat)] {
    let acc = Map.empty<Text, Nat>();
    for (votes in proposals.values()) {
      for ((id, w) in votes.values()) {
        if (w > 0) {
          let had = switch (Map.get(acc, Text.compare, id)) { case (?v) v; case null 0 };
          Map.add(acc, Text.compare, id, had + w);
        };
      };
    };
    Iter.toArray(Map.entries(acc));
  };

  /// The deadline of a proposal: wait-for-quiet's current deadline, else creation plus the
  /// initial voting period.
  public func proposalDeadline(created : Nat64, initialPeriod : Nat64, wfq : ?Nat64) : Nat64 {
    switch (wfq) { case (?d) d; case null created + initialPeriod };
  };

  /// Keep only yes and no ballots, with the voting power each used.
  public func usedVotes(ballots : [(Text, { vote : Int32; voting_power : Nat64 })]) : [(Text, Nat)] {
    Array.filterMap<(Text, { vote : Int32; voting_power : Nat64 }), (Text, Nat)>(ballots, func((id, b)) {
      let w = ballotWeight(b.vote, Nat64.toNat(b.voting_power));
      if (w > 0) ?(id, w) else null;
    });
  };

  // ── The holder canister's neurons ─────────────────────────────────────────────────

  /// True while `holder` has any permission on the neuron: the holder canister has not
  /// handed it over yet (it removes itself last), so the neuron earns no share.
  public func heldBy(permissions : [{ principal : ?Principal; permission_type : [Int32] }], holder : Principal) : Bool {
    for (p in permissions.values()) {
      switch (p.principal) {
        case (?who) { if (Principal.equal(who, holder) and p.permission_type.size() > 0) return true };
        case null {};
      };
    };
    false;
  };

  /// The weights without the listed neuron ids.
  public func withoutIds(weights : [(Text, Nat)], ids : [Text]) : [(Text, Nat)] {
    if (ids.size() == 0) return weights;
    let drop = Map.empty<Text, ()>();
    for (id in ids.values()) Map.add(drop, Text.compare, id, ());
    Array.filter<(Text, Nat)>(weights, func((id, _)) { not Map.containsKey(drop, Text.compare, id) });
  };

  // ── Claims ─────────────────────────────────────────────────────────────────────────

  /// May `caller` claim for a neuron with these permissions? Only a principal holding
  /// Disburse or DisburseMaturity: the permissions that already let it take value out of the
  /// neuron. A voting-only hotkey cannot claim.
  public func mayClaim(caller : Principal, permissions : [{ principal : ?Principal; permission_type : [Int32] }]) : Bool {
    if (Principal.isAnonymous(caller)) return false;
    for (p in permissions.values()) {
      switch (p.principal) {
        case (?who) {
          if (Principal.equal(who, caller)) {
            for (t in p.permission_type.values()) {
              if (t == PERMISSION_DISBURSE or t == PERMISSION_DISBURSE_MATURITY) return true;
            };
          };
        };
        case null {};
      };
    };
    false;
  };

  /// A claim pays the balance less one fee, so the ledger debit equals what was owed. A
  /// balance at or below one fee is not paid.
  public func claimAmount(balance : Nat, fee : Nat) : ?Nat {
    if (balance > fee) ?(balance - fee) else null;
  };

  // ── Measuring ──────────────────────────────────────────────────────────────────────

  /// What a period may share of a token: the balance less everything already committed.
  public func shareable(balance : Nat, committed : Nat) : Nat {
    if (balance > committed) balance - committed else 0;
  };

  // ── Cycles ─────────────────────────────────────────────────────────────────────────

  /// ICP e8s that buy at least `cycles` at the CMC's rate. The CMC credits
  /// e8s × xdr_permyriad_per_icp cycles (tokens_to_cycles), so round up.
  public func icpForCycles(cycles : Nat, xdrPermyriadPerIcp : Nat) : Nat {
    if (xdrPermyriadPerIcp == 0) return 0;
    (cycles + xdrPermyriadPerIcp - 1) / xdrPermyriadPerIcp;
  };

  /// Which canisters to top up, and with how much ICP: every canister under the floor, the
  /// emptiest first, each to the target, within the cap. An amount at or below the ICP fee is
  /// not sent.
  public func topUpPlan(
    canisters : [(Principal, Nat)],
    floor : Nat,
    target : Nat,
    xdrPermyriadPerIcp : Nat,
    cap : Nat,
    icpFee : Nat,
  ) : [(Principal, Nat)] {
    let low = Array.filter<(Principal, Nat)>(canisters, func((_, c)) { c < floor });
    let sorted = Array.sort<(Principal, Nat)>(low, func(a, b) {
      switch (Nat.compare(a.1, b.1)) { case (#equal) Principal.compare(a.0, b.0); case (o) o };
    });
    var left = cap;
    Array.filterMap<(Principal, Nat), (Principal, Nat)>(sorted, func((id, c)) {
      // Each top-up also pays one ICP fee out of the cap.
      let need = icpForCycles(target - c, xdrPermyriadPerIcp);
      if (left <= icpFee) return null;
      let e8s = Nat.min(need, left - icpFee);
      if (e8s <= icpFee) return null;
      left -= e8s + icpFee;
      ?(id, e8s);
    });
  };

  /// The CMC subaccount a top-up for `canister` is sent to: [length] ++ principal bytes,
  /// zero-padded to 32 (ic_base_types::Subaccount from PrincipalId).
  public func cmcSubaccount(canister : Principal) : Blob {
    let b = Blob.toArray(Principal.toBlob(canister));
    Blob.fromArray(Array.tabulate<Nat8>(32, func(i) {
      if (i == 0) Nat8.fromNat(b.size()) else if (i <= b.size()) b[i - 1] else 0;
    }));
  };

  public func memo8(n : Nat64) : Blob {
    Blob.fromArray(Array.tabulate<Nat8>(8, func(i) { Nat8.fromNat(Nat64.toNat((n >> Nat64.fromNat(8 * i)) & 0xff)) }));
  };

  // ── Buy-back ───────────────────────────────────────────────────────────────────────

  /// The least MENES a buy of `icp` e8s may return under the price limit: never more than
  /// `maxIcpE8sPerMenes` for one whole MENES. Rounds up, so the limit is never exceeded.
  public func minMenesOut(icp : Nat, maxIcpE8sPerMenes : Nat) : Nat {
    if (maxIcpE8sPerMenes == 0) return icp * MENES_UNIT + 1; // unbuyable
    (icp * MENES_UNIT + maxIcpE8sPerMenes - 1) / maxIcpE8sPerMenes;
  };

  /// The ledger fees one buy can pay: the approve, the pool's transfer_from, and the revoke
  /// of whatever allowance is left afterwards.
  public let BUY_FEES : Nat = 3;

  /// The size of the next buy: a draw in [min, max], cut to what the reserve can pay with
  /// its three ledger fees. No buy below `min`.
  public func buySize(drawn : Nat, reserve : Nat, fee : Nat, buyMin : Nat) : ?Nat {
    if (reserve < BUY_FEES * fee + buyMin) return null;
    ?Nat.min(drawn, reserve - BUY_FEES * fee);
  };

  /// What one read of the allowance after a buy proves.
  public type BuyRead = {
    /// The outcome is known: `taken` e8s left through the pool's transfer_from (its fee
    /// included), and whether the approve itself was charged.
    #Final : { taken : Nat; approveCharged : Bool };
    /// An allowance of `left` is still live: revoke it (approve 0, expected_allowance = left).
    /// A revoke that lands makes the outcome final: taken = approved - left.
    #Revoke : Nat;
    /// Zero, read too close to the approval's expiry to tell a spent allowance from an expired
    /// one. The booking stays held until the DAO resolves it from the ledger's blocks.
    #Held : Text;
  };

  /// Read an allowance after a buy. `readAt` is the splitter's time when the read replied.
  /// The pool is the only spender, and the ledger reports an expired approval as zero, so a
  /// zero read well before expiry (by more than `marginNs`, which covers the clock difference
  /// between subnets) means the pool took all of it. Before the pool was called, a zero means
  /// the approve never landed: the pool takes only inside buyMenes.
  public func readBuy(allowance : Nat, approved : Nat, swapCalled : Bool, readAt : Nat64, expiresAt : Nat64, marginNs : Nat64) : BuyRead {
    if (allowance > 0) return #Revoke(allowance);
    if (Nat64.toNat(readAt) + Nat64.toNat(marginNs) >= Nat64.toNat(expiresAt)) {
      return #Held("the allowance read zero too close to its expiry to tell spent from expired");
    };
    if (swapCalled) #Final({ taken = approved; approveCharged = true }) else #Final({ taken = 0; approveCharged = false });
  };

  /// After a revoke of `left` landed: what the pool took.
  public func takenAfterRevoke(approved : Nat, left : Nat) : Nat {
    approved - Nat.min(left, approved);
  };

  /// The ICP one buy spent, fees included.
  public func buySpent(approveFee : Nat, approveCharged : Bool, taken : Nat, revokeFee : Nat) : Nat {
    (if approveCharged approveFee else 0) + taken + revokeFee;
  };

  /// A value in [lo, hi] from random bytes.
  public func draw(lo : Nat, hi : Nat, entropy : Blob) : Nat {
    if (hi <= lo) return lo;
    var r = 0;
    for (b in entropy.values()) { r := r * 256 + Nat8.toNat(b) };
    lo + r % (hi - lo + 1);
  };

  // ── Configuration ──────────────────────────────────────────────────────────────────

  public func configRefusal(c : T.Config, icpFee : Nat) : ?Text {
    switch (sharesRefusal(c.shares)) { case (?why) return ?why; case null {} };
    if (c.periodSeconds < 3_600) return ?"the period must be at least an hour";
    if (c.cycleTarget < c.cycleFloor) return ?"the cycle target must be at least the floor";
    if (c.buyMinE8s <= 2 * icpFee) return ?"a buy must be worth more than its two ledger fees";
    if (c.buyMaxE8s < c.buyMinE8s) return ?"the largest buy must be at least the smallest";
    if (c.buyDelayMinSeconds < 60) return ?"buys must be at least a minute apart";
    if (c.buyDelayMaxSeconds < c.buyDelayMinSeconds) return ?"the longest buy delay must be at least the shortest";
    if (c.maxIcpE8sPerMenes == 0) return ?"the price limit must be positive";
    // Governance clears ballots at its daily reward event; a slower reading would miss votes.
    if (c.ballotReadSeconds < 60 or c.ballotReadSeconds > 21_600) return ?"ballots must be read every 1 minute to 6 hours";
    null;
  };

  // ── Binding ────────────────────────────────────────────────────────────────────────

  public type SnsCanisters = {
    root : ?Principal;
    governance : ?Principal;
    ledger : ?Principal;
    dapps : [Principal];
  };

  /// Accept `answer`, given by `controller`, as this splitter's SNS only if it names that
  /// controller as root, lists this splitter among its dapps, and names a governance and a
  /// ledger canister.
  /// The canister's controller when it has exactly one, else null.
  public func soleController(controllers : [Principal]) : ?Principal {
    if (controllers.size() == 1) ?controllers[0] else null;
  };

  public func bindingFrom(controller : Principal, answer : SnsCanisters, self : Principal, now : Int) : ?T.Binding {
    switch (answer.root, answer.governance, answer.ledger) {
      case (?root, ?governance, ?ledger) {
        if (not Principal.equal(root, controller)) return null;
        if (Array.find<Principal>(answer.dapps, func(d) { Principal.equal(d, self) }) == null) return null;
        ?{ root; governance; ledger; boundAt = now };
      };
      case _ null;
    };
  };

  /// Does NNS SNS-W list exactly this SNS (same root, governance and ledger) as deployed?
  /// A controller that answers list_sns_canisters is not enough on its own: anyone holding
  /// control of the splitter before it is handed to NNS Root could add a canister that answers
  /// it. SNS-W lists only the SNSes the NNS itself created.
  public func deployedByNns(b : T.Binding, instances : [{ root_canister_id : ?Principal; governance_canister_id : ?Principal; ledger_canister_id : ?Principal }]) : Bool {
    for (i in instances.values()) {
      switch (i.root_canister_id, i.governance_canister_id, i.ledger_canister_id) {
        case (?r, ?g, ?l) {
          if (Principal.equal(r, b.root) and Principal.equal(g, b.governance) and Principal.equal(l, b.ledger)) return true;
        };
        case _ {};
      };
    };
    false;
  };

  // ── Periods ────────────────────────────────────────────────────────────────────────

  /// The step after `s`, given the number of ledgers on the list. Collect walks the ledgers
  /// in order; every other step is visited once.
  public func nextStep(s : T.Step, ledgers : Nat) : T.Step {
    switch (s) {
      case (#Collect(i)) if (i + 1 < ledgers) #Collect(i + 1) else #Cycles;
      case (#Cycles) #Measure;
      case (#Measure) #Snapshot;
      case (#Snapshot) #Record;
      case (#Record) #Treasury;
      case (#Treasury) #Done;
      case (#Done) #Done;
    };
  };

  /// When the period after one scheduled at `scheduled` starts: one period later, or now if
  /// the splitter has fallen behind (no burst of catch-up periods).
  public func nextPeriodAt(scheduled : Int, periodSeconds : Nat, now : Int) : Int {
    let next = scheduled + periodSeconds * 1_000_000_000;
    if (next > now) next else now;
  };

  public func firstStep(ledgers : Nat) : T.Step {
    if (ledgers > 0) #Collect(0) else #Cycles;
  };

  /// Neuron ids are blobs; they are keyed as lowercase hex, the same text governance uses as
  /// the key of a proposal's ballots.
  public func hex(b : Blob) : Text {
    let digits = Iter.toArray("0123456789abcdef".chars());
    var t = "";
    for (x in b.values()) {
      let n = Nat8.toNat(x);
      t #= Text.fromChar(digits[n / 16]) # Text.fromChar(digits[n % 16]);
    };
    t;
  };
};
