/// The pure decision core of the fee splitter: no awaits, no state, no I/O. Every rule that
/// decides an amount, a weight, an eligibility or a refusal is here, so it can be checked
/// exhaustively without a replica.
import Array "mo:core/Array";
import Blob "mo:core/Blob";
import Nat "mo:core/Nat";
import Nat8 "mo:core/Nat8";
import Nat64 "mo:core/Nat64";
import Int "mo:core/Int";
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
    if (s.stakersBps + s.buybackBps + s.daoBps + s.votersBps + s.shieldedBps != BPS) {
      return ?"shares must add up to 10,000 basis points";
    };
    null;
  };

  /// Split `amount` into the five shares. The four fixed routes round down and the stakers
  /// take the rest, so the five add up to `amount` exactly.
  public func split(amount : Nat, s : T.Shares) : { stakers : Nat; buyback : Nat; dao : Nat; voters : Nat; shielded : Nat } {
    let buyback = amount * s.buybackBps / BPS;
    let dao = amount * s.daoBps / BPS;
    let voters = amount * s.votersBps / BPS;
    let shielded = amount * s.shieldedBps / BPS;
    { stakers = amount - buyback - dao - voters - shielded; buyback; dao; voters; shielded };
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

  // ── The deposit campaign ─────────────────────────────────────────────────────────

  /// A 32-byte subaccount: the domain text, zero-padded, with `index` in the last 8 bytes
  /// (big-endian). Distinct domains and indexes never collide, and none is the default account.
  public func taggedSubaccount(domain : Text, index : Nat) : Blob {
    let d = Blob.toArray(Text.encodeUtf8(domain));
    Blob.fromArray(Array.tabulate<Nat8>(32, func(i) {
      if (i < 24) { if (i < d.size()) d[i] else 0 } else Nat8.fromNat((index / (256 ** (31 - i))) % 256);
    }));
  };
  public func campaignBudgetSubaccount() : Blob { taggedSubaccount("mpv-campaign-budget", 0) };
  public func campaignSeatSubaccount(seat : Nat) : Blob { taggedSubaccount("mpv-campaign-seat", seat) };

  /// The `client_nonce` of a seat's shield call: one per seat, note (0 deposit, 1 bonus) and
  /// try, so two different intents never share one.
  public func shieldNonce(seat : Nat, note : Nat, attempt : Nat) : Blob {
    taggedSubaccount("mpv-campaign-nonce-" # Nat.toText(note), seat * 1_000_000 + attempt);
  };

  /// What one seat needs, per ledger fee `fee`:
  /// - the joiner's pull brings the deposit and two fees into the seat's subaccount (the approve
  ///   of the pool and the deposit note's transfer_from); the ledger charges the joiner the
  ///   pull's own fee on top;
  /// - once the seat qualifies, the budget sends the bonus and two fees (the approve of the
  ///   pool and the bonus note's transfer_from), and pays the fee of that transfer: bonus +
  ///   3 fees from the budget per paid seat.
  /// Each shield then empties the seat's subaccount exactly.
  public func seatPull(deposit : Nat, fee : Nat) : Nat { deposit + 2 * fee };
  public func seatFunding(bonus : Nat, fee : Nat) : Nat { bonus + 2 * fee };
  public func seatBudget(bonus : Nat, fee : Nat) : Nat { bonus + 3 * fee };
  /// The allowance of the pool for one note's transfer_from: its value and the ledger fee.
  public func noteApprove(value : Nat, fee : Nat) : Nat { value + fee };
  /// The budget a campaign must hold before it opens: every seat's part, and the fee of the
  /// final return to the treasury.
  public func campaignBudgetNeed(p : T.CampaignParams, fee : Nat) : Nat { p.seats * seatBudget(p.bonus, fee) + fee };

  /// The value the pool must keep while seats qualify: its value when the campaign opened, and
  /// `floorBps` / 10,000 of the qualifying deposits (rounded down).
  public func campaignFloor(openValue : Nat, qualifyingDeposits : Nat, floorBps : Nat) : Nat {
    openValue + qualifyingDeposits * floorBps / 10_000;
  };

  /// The ICP account identifier of {owner, subaccount} as lowercase hex: the text the ICP
  /// index names accounts by.
  public func accountHex(owner : Principal, subaccount : ?Blob) : Text { hex(Principal.toLedgerAccount(owner, subaccount)) };

  /// One transaction's effect on `account`: on its balance (`raw`), and on the value the
  /// floor is held to (`counted`). A transfer from the account to `treasury` is a fee sweep,
  /// the pool moving its own revenue, never a holder's money: it counts 0. Every other
  /// movement counts as it is.
  public func txEffect(op : T.IndexOperation, account : Text, treasury : Text) : { raw : Int; counted : Int } {
    let n = func(x : T.E8s) : Int { Nat64.toNat(x.e8s) };
    let raw : Int = switch (op) {
      case (#Transfer(t)) (if (t.to == account) n(t.amount) else 0) - (if (t.from == account) n(t.amount) + n(t.fee) else 0);
      case (#Mint(m)) if (m.to == account) n(m.amount) else 0;
      case (#Burn(b)) if (b.from == account) 0 - n(b.amount) else 0;
      case (#Approve(a)) if (a.from == account) 0 - n(a.fee) else 0;
    };
    let sweep = switch (op) { case (#Transfer(t)) t.from == account and t.to == treasury and account != treasury; case _ false };
    { raw; counted = if sweep 0 else raw };
  };

  /// A shield into `account` that can take a seat: a transfer into it pulled by the pool
  /// itself (`spender`, the pool's own account), from another account, of at least
  /// `minDeposit`. A plain transfer in is not a shield: no note was made for it.
  public func reservable(op : T.IndexOperation, account : Text, spender : Text, minDeposit : Nat) : ?{ from : Text; amount : Nat } {
    switch (op) {
      case (#Transfer(t)) {
        if (t.to != account or t.from == account) return null;
        if (t.spender != ?spender) return null;
        let amount = Nat64.toNat(t.amount.e8s);
        if (amount < minDeposit) null else ?{ from = t.from; amount };
      };
      case _ null;
    };
  };

  /// The campaign's opening, folded over the pool account's whole history from the index, a
  /// page at a time, newest first (`openingPage`), then closed (`openingResult`).
  public type OpeningFold = {
    cursor : ?Nat64; // the oldest block gone through
    prevAt : ?Int;
    balance : ?Nat; // the index's balance, from the first page
    total : Int; // every transaction's effect on the account
    before : Int; // the effects of those before countsFrom
    anchor : ?Nat64; // the newest block before countsFrom
    count : Nat;
    shields : [(Nat64, Nat, Text)]; // from countsFrom on, of at least the minimum, newest first
  };
  public let openingStart : OpeningFold = { cursor = null; prevAt = null; balance = null; total = 0; before = 0; anchor = null; count = 0; shields = [] };
  public type IndexPage = { balance : Nat64; transactions : [{ id : Nat64; transaction : { operation : T.IndexOperation; timestamp : ?{ timestamp_nanos : Nat64 } } }]; oldest_tx_id : ?Nat64 };

  /// One page of the history into the fold. It must continue the pages before it: block ids
  /// strictly falling, times never rising, every transaction timed. `#done` when the page
  /// reaches the account's first transaction (or is empty).
  public func openingPage(p : T.CampaignParams, account : Text, treasury : Text, spender : Text, f0 : OpeningFold, page : IndexPage) : { #more : OpeningFold; #done : OpeningFold; #err : Text } {
    var f = f0;
    if (f.balance == null) f := { f with balance = ?Nat64.toNat(page.balance) };
    for (tx in page.transactions.values()) {
      switch (f.cursor) { case (?b) if (tx.id >= b) return #err("the index returned block " # Nat64.toText(tx.id) # " after block " # Nat64.toText(b) # ", out of order"); case null {} };
      let at : Int = switch (tx.transaction.timestamp) { case (?t) Nat64.toNat(t.timestamp_nanos); case null return #err("the index gives block " # Nat64.toText(tx.id) # " no time") };
      switch (f.prevAt) { case (?q) if (at > q) return #err("block " # Nat64.toText(tx.id) # " is later than the block after it"); case null {} };
      let e = txEffect(tx.transaction.operation, account, treasury);
      f := { f with cursor = ?tx.id; prevAt = ?at; total = f.total + e.raw; count = f.count + 1 };
      if (at < p.countsFrom) {
        f := { f with before = f.before + e.raw; anchor = if (f.anchor == null) ?tx.id else f.anchor };
      } else {
        switch (reservable(tx.transaction.operation, account, spender, p.minDeposit)) {
          case (?r) f := { f with shields = Array.concat(f.shields, [(tx.id, r.amount, r.from)]) };
          case null {};
        };
      };
    };
    let oldest = switch (f.cursor, page.oldest_tx_id) { case (?b, ?o) b == o; case (null, null) true; case _ false };
    if (page.transactions.size() == 0 or oldest) #done(f) else #more(f);
  };

  /// The opening from the whole history: it must add up, from 0, to the index's balance. The
  /// base is the balance at countsFrom; the seats the shields would take now, in block order,
  /// one per paying account, at most `seats`.
  public func openingResult(p : T.CampaignParams, f : OpeningFold) : { #ok : { value : Nat; lastBlock : ?Nat64; balance : Nat; transactions : Nat; shields : [(Nat64, Nat)] }; #err : Text } {
    let bal = switch (f.balance) { case (?b) b; case null 0 };
    if (f.total != bal) return #err("the pool account's history adds up to " # Int.toText(f.total) # " e8s, but the index's balance is " # Nat.toText(bal) # " e8s");
    if (f.before < 0) return #err("the pool account's balance at the moment the campaign counts from comes out below zero");
    var taken : [(Nat64, Nat)] = [];
    var payers : [Text] = [];
    for ((b, amount, from) in Array.reverse(f.shields).values()) {
      if (taken.size() < p.seats and Array.find<Text>(payers, func(x) { x == from }) == null) {
        taken := Array.concat(taken, [(b, amount)]);
        payers := Array.concat(payers, [from]);
      };
    };
    #ok({ value = Int.abs(f.before); lastBlock = f.anchor; balance = bal; transactions = f.count; shields = taken });
  };

  /// The seats counting at moment `t`.
  public func counting(windows : [T.SeatWindow], t : Int) : [T.SeatWindow] {
    Array.filter<T.SeatWindow>(windows, func(w) { w.from <= t and t < w.until });
  };

  /// Goes through one stretch of the pool account's history: the transactions `txs` (in block
  /// order, each later than `after` and no later than `through`) and every moment in
  /// (after, through] at which a seat starts to count. After each, the value is held to the
  /// floor of the seats counting at that moment. A moment below it is counted, and each seat
  /// counting then without a breach yet gets that moment as its breach.
  public func floorPass(a : {
    openValue : Nat;
    floorBps : Nat;
    after : Int;
    through : Int;
    value : Nat;
    windows : [T.SeatWindow];
    breached : [Nat];
    txs : [T.HistoryTx];
    closest : ?T.FloorReading;
  }) : { #ok : { value : Nat; below : Nat; breaches : [(Nat, T.FloorReading)]; closest : ?T.FloorReading }; #err : Text } {
    let starts = Array.sort<T.SeatWindow>(
      Array.filter<T.SeatWindow>(a.windows, func(w) { a.after < w.from and w.from <= a.through }),
      func(x, y) { Int.compare(x.from, y.from) },
    );
    var v : Int = a.value;
    var below = 0;
    var breaches : [(Nat, T.FloorReading)] = [];
    var closest = a.closest;
    var lastBlock : ?Nat64 = null;
    let gone = func(k : Nat) : Bool {
      Array.find<Nat>(a.breached, func(b) { b == k }) != null or Array.find<(Nat, T.FloorReading)>(breaches, func((b, _)) { b == k }) != null;
    };
    let judge = func(t : Int, block : ?Nat64) {
      let held = counting(a.windows, t);
      if (held.size() == 0) return;
      var dep = 0;
      for (w in held.values()) dep += w.deposit;
      let floor = campaignFloor(a.openValue, dep, a.floorBps);
      let r : T.FloorReading = { at = t; value = Int.abs(v); floor; seats = held.size(); block };
      switch (closest) {
        case (?c) if ((r.value : Int) - r.floor < (c.value : Int) - c.floor) closest := ?r;
        case null closest := ?r;
      };
      if (r.value < floor) {
        below += 1;
        for (w in held.values()) if (not gone(w.index)) breaches := Array.concat(breaches, [(w.index, r)]);
      };
    };
    var i = 0;
    var j = 0;
    while (i < a.txs.size() or j < starts.size()) {
      if (i < a.txs.size() and (j >= starts.size() or a.txs[i].at <= starts[j].from)) {
        let x = a.txs[i];
        if (x.at <= a.after or x.at > a.through) return #err("transaction " # Nat64.toText(x.block) # " at " # Int.toText(x.at) # " is outside the stretch (" # Int.toText(a.after) # ", " # Int.toText(a.through) # "]");
        switch (lastBlock) { case (?b) if (x.block <= b) return #err("transactions out of block order at " # Nat64.toText(x.block)); case null {} };
        lastBlock := ?x.block;
        v += x.counted;
        if (v < 0) return #err("the value would fall below zero at block " # Nat64.toText(x.block));
        judge(x.at, ?x.block);
        i += 1;
      } else {
        judge(starts[j].from, null);
        j += 1;
      };
    };
    #ok({ value = Int.abs(v); below; breaches; closest });
  };

  public func campaignParamsRefusal(p : T.CampaignParams, icpFee : Nat) : ?Text {
    if (p.seats == 0 or p.seats > 100) return ?"a campaign has 1 to 100 seats";
    if (p.minDeposit <= 10 * icpFee) return ?"the minimum deposit must be worth more than ten ledger fees";
    if (p.minDeposit >= 2 ** 63) return ?"the minimum deposit must fit a note value";
    if (p.bonus <= 3 * icpFee or p.bonus >= 2 ** 63) return ?"the bonus must be worth more than three ledger fees and fit a note value";
    if (p.qualifySeconds < 3_600) return ?"the qualifying period must be at least an hour";
    switch (p.poolSubaccount) { case (?b) if (b.size() != 32) return ?"the pool's subaccount must be 32 bytes"; case null {} };
    if (Principal.equal(p.index, p.pool)) return ?"the index cannot be the pool";
    if (p.windowSeconds < 3_600) return ?"the window must be at least an hour";
    if (p.floorBps > 10_000) return ?"the floor is a share of the deposits: 0 to 10,000 basis points";
    if (p.refusedNoteCharge > p.minDeposit / 100) return ?"the refused-note charge must be at most 1% of the minimum deposit";
    if (p.countsFrom <= 0) return ?"the campaign must count from a moment (ns)";
    null;
  };

  /// Whether `countsFrom` fits an opening at `now`: not after it, and no more than one
  /// qualifying time before it.
  public func countsFromRefusal(p : T.CampaignParams, now : Int) : ?Text {
    if (p.countsFrom > now) return ?"the campaign cannot count from a moment after its opening";
    if (now - p.countsFrom > p.qualifySeconds * 1_000_000_000) return ?"the campaign cannot count from more than one qualifying time before its opening";
    null;
  };

  public type JoinFacts = {
    caller : Principal;
    self : Principal;
    now : Int;
    openedAt : Int;
    closesAt : Int;
    seatsTaken : Nat;
    hasSeat : Bool;
    deposit : Nat;
    fromSubaccount : ?Blob;
    notes : [T.Note];
    /// The pool's note shape (ephemeral key and ciphertext lengths), when it has one.
    shape : ?{ ephemeral_key_len : Nat; note_ciphertext_len : Nat };
    /// The history has been gone through to the opening, so every shield made from
    /// `countsFrom` until then has taken its seat first.
    historyReady : Bool;
  };

  public func joinRefusal(p : T.CampaignParams, j : JoinFacts) : ?Text {
    if (Principal.isAnonymous(j.caller)) return ?"the anonymous principal cannot take a seat";
    if (Principal.equal(j.caller, j.self)) return ?"the splitter cannot take a seat";
    if (Array.find<Principal>(p.excluded, func(x) { Principal.equal(x, j.caller) }) != null) return ?"this principal may not take a seat";
    if (j.now < j.openedAt) return ?"the campaign is not open yet";
    if (j.now >= j.closesAt) return ?"the campaign window has closed";
    if (not j.historyReady) return ?"the campaign is still going through the pool's history from the moment it counts from; try again shortly";
    if (j.hasSeat) return ?"this principal already holds a seat";
    if (j.seatsTaken >= p.seats) return ?"every seat is taken";
    if (j.deposit < p.minDeposit) return ?"the deposit is below the minimum";
    if (j.deposit >= 2 ** 63) return ?"the deposit must fit a note value";
    switch (j.fromSubaccount) { case (?s) if (s.size() != 32) return ?"a subaccount must be 32 bytes"; case null {} };
    for (n in j.notes.values()) switch (noteRefusal(n, j.shape)) { case (?w) return ?w; case null {} };
    if (j.notes.size() == 2 and Blob.equal(j.notes[0].commitment, j.notes[1].commitment)) return ?"the two notes must have different commitments";
    null;
  };

  /// Whether a note built for the pool's `shield` has the pool's shape.
  public func noteRefusal(n : T.Note, shape : ?{ ephemeral_key_len : Nat; note_ciphertext_len : Nat }) : ?Text {
    if (n.commitment.size() != 32) return ?"a note commitment must be 32 bytes";
    if (n.ephemeral_key.size() == 0 or n.note_ciphertext.size() == 0) return ?"a note must carry its ephemeral key and ciphertext";
    if (n.proof_hex.size() == 0) return ?"a note must carry its deposit proof";
    switch (shape) {
      case (?sh) {
        if (n.ephemeral_key.size() != sh.ephemeral_key_len) return ?"a note's ephemeral key does not have the pool's length";
        if (n.note_ciphertext.size() != sh.note_ciphertext_len) return ?"a note's ciphertext does not have the pool's length";
      };
      case null {};
    };
    null;
  };

  public type ClaimFacts = {
    caller : Principal;
    self : Principal;
    now : Int;
    /// The seat taken by the shield named, if there is one.
    seat : ?{ unclaimed : Bool; qualifiesAt : Int; paidFrom : Text };
    /// The caller's account the claim names, as hex.
    callerAccount : Text;
    fromSubaccount : ?Blob;
    hasSeat : Bool;
    note : T.Note;
    shape : ?{ ephemeral_key_len : Nat; note_ciphertext_len : Nat };
  };

  /// Whether the caller may claim the seat a shield made before the opening took: only the
  /// account that paid the shield, before the seat's qualifying time ends, one seat per
  /// principal, with a bonus note of the pool's shape.
  public func claimRefusal(p : T.CampaignParams, c : ClaimFacts) : ?Text {
    if (Principal.isAnonymous(c.caller)) return ?"the anonymous principal cannot claim a seat";
    if (Principal.equal(c.caller, c.self)) return ?"the splitter cannot claim a seat";
    if (Array.find<Principal>(p.excluded, func(x) { Principal.equal(x, c.caller) }) != null) return ?"this principal may not take a seat";
    let seat = switch (c.seat) { case (?s) s; case null return ?"no seat was taken by a shield at that ledger block" };
    if (not seat.unclaimed) return ?"that seat has been claimed already";
    if (c.now >= seat.qualifiesAt) return ?"that seat's qualifying time is over";
    switch (c.fromSubaccount) { case (?s) if (s.size() != 32) return ?"a subaccount must be 32 bytes"; case null {} };
    if (c.callerAccount != seat.paidFrom) return ?"that shield was not paid from the caller's account";
    if (c.hasSeat) return ?"this principal already holds a seat";
    noteRefusal(c.note, c.shape);
  };

  /// What one answer of the pool's `shield` (or `resume_shield`) means for a seat.
  public type ShieldOutcome = {
    #Done; // the note is in the tree
    #Pending; // an intent of this splitter's is in flight: drive it with resume_shield
    #Busy; // the pool's single slot holds an intent (this splitter's or another caller's)
    #NoEffect; // the pool says the token leg moved nothing: the same note may be tried again
    #Refused; // the pool will never take this note (its proof or its shape)
    #Retry; // a passing condition (the pool is busy, guarded, or a call failed): try again
  };

  /// Classify by the pool's own outcome text (zk_ledger `shield`, `drivePendingShield`,
  /// `finalizeShield`). A refused proof is reported as `mutation(verdict, verdict)`, so its
  /// outcome equals its verifier outcome and is neither ACCEPT nor one of the markers the pool
  /// uses when the verifier did not decide.
  public func classifyShield(outcome : Text, verifier : Text) : ShieldOutcome {
    if (outcome == "ACCEPT" or outcome == "ACCEPT:already-finalized") return #Done;
    if (Text.startsWith(outcome, #text "PENDING:")) return #Pending;
    if (outcome == "REJECT:pending-token-mutation") return #Busy;
    if (Text.startsWith(outcome, #text "REJECT:token:") and (Text.endsWith(outcome, #text ":no-effect") or Text.endsWith(outcome, #text ":absent"))) return #NoEffect;
    let notDecided = verifier == "ACCEPT" or verifier == "NOT_CALLED" or verifier == "CALL_FAILED" or verifier == "REJECT:unconfigured";
    if (outcome == verifier and not notDecided) return #Refused;
    if (verifier == "NOT_CALLED") {
      for (r in ["REJECT:commitment-length", "REJECT:client-nonce-length", "REJECT:from-subaccount-length",
                 "REJECT:opaque-record-empty", "REJECT:ephemeral-key-shape", "REJECT:note-ciphertext-shape",
                 "REJECT:commitment-noncanonical", "REJECT:public-input-encoding"].values()) {
        if (outcome == r) return #Refused;
      };
    };
    #Retry;
  };

  /// What the campaign budget must still hold: the part of every seat that may still be paid
  /// (taken and not yet funded or settled, or not taken while seats can still be taken), and
  /// the final return's fee.
  public func budgetCommitted(p : T.CampaignParams, fee : Nat, toBeFunded : Nat, seatsTaken : Nat, windowOpen : Bool) : Nat {
    let free = if (windowOpen and p.seats > seatsTaken) p.seats - seatsTaken else 0;
    (toBeFunded + free) * seatBudget(p.bonus, fee) + fee;
  };

  /// A seat that may still be paid from the budget.
  public func stageToBeFunded(s : T.SeatStage) : Bool {
    switch (s) { case (#Pulling or #Approving or #ShieldDeposit or #Qualifying or #Unclaimed or #Funding) true; case _ false };
  };

  /// A seat that counts against the campaign's seats: every seat except one refunded before
  /// its deposit reached the pool (that seat is free again).
  public func seatCounts(s : T.SeatStage, depositShielded : Bool) : Bool {
    switch (s) { case (#Refunded(_)) depositShielded; case _ true };
  };
};
