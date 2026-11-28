/// run_tests.mo, interpreter battery for the fee splitter's pure logic.
///
/// Runs with no replica:
///   moc -r $(mops sources) test/run_tests.mo
/// Any failed check traps, so the exit code is a hard gate.
///
/// PART 1  shares: every split of 10,626 five-share sets x 41 amounts adds up exactly
/// PART 2  pro-rata distribution: rounding, conservation, monotonicity, empty weights
/// PART 3  voting power: vectors from the SNS formula, properties, dissolve delay and age
/// PART 4  eligibility and voters: ballot weights, aggregation, determinism, deadlines
/// PART 5  claims: permissions, the fee floor
/// PART 6  cycles: ICP for cycles, the top-up plan, the CMC subaccount and memo
/// PART 7  buy-back: the price limit, sizing, the allowance rule, draws
/// PART 8  configuration refusals
/// PART 9  binding: the root answer, the SNS-W match
/// PART 10 periods: the step walk, scheduling, neuron-id hex
/// PART 11 the deposit campaign: subaccounts, nonces, the money of a seat, refusals, the
///         pool's outcome texts, the budget
/// PART 12 the floor from the pool account's history: account identifiers, each
///         transaction's effect, the pass over a stretch of history

import Debug "mo:core/Debug";
import Runtime "mo:core/Runtime";
import Nat "mo:core/Nat";
import Nat8 "mo:core/Nat8";
import Nat64 "mo:core/Nat64";
import Int32 "mo:core/Int32";
import Blob "mo:core/Blob";
import Array "mo:core/Array";
import Text "mo:core/Text";
import Principal "mo:core/Principal";

import L "../src/Logic";
import T "../src/Types";

var checks : Nat = 0;
var failures : Nat = 0;
func check(name : Text, cond : Bool) {
  checks += 1;
  if (not cond) { failures += 1; Debug.print("  FAIL: " # name) };
};

/// A small deterministic generator, so every run checks the same cases.
var seed : Nat = 0x5eed;
func rand(n : Nat) : Nat {
  seed := (seed * 6364136223846793005 + 1442695040888963407) % 18446744073709551616;
  (seed / 65536) % n;
};

let P1 = Principal.fromText("rkp4c-7iaaa-aaaaa-aaaca-cai"); // the CMC
let P2 = Principal.fromText("ryjl3-tyaaa-aaaaa-aaaba-cai"); // the ICP ledger
let P3 = Principal.fromText("qaa6y-5yaaa-aaaaa-aaafa-cai"); // SNS-W
let P4 = Principal.fromText("r7inp-6aaaa-aaaaa-aaabq-cai"); // NNS root
let USER = Principal.fromText("2vxsx-fae"); // anonymous
let ALICE = Principal.fromText("xkbqi-2qaaa-aaaah-qbpqq-cai");
let BOB = Principal.fromText("bd3sg-teaaa-aaaaa-qaaba-cai");

// ── PART 1 shares ─────────────────────────────────────────────────────────────────────
Debug.print("PART 1 shares");
let SPEC : T.Shares = { stakersBps = 6_500; buybackBps = 2_000; daoBps = 1_000; votersBps = 500; shieldedBps = 0 };
check("65/20/10/5/0 is accepted", L.sharesRefusal(SPEC) == null);
let MPV : T.Shares = { SPEC with daoBps = 0; shieldedBps = 1_000 };
check("65/20/0/5/10 (the DAO's 10% to private holders) is accepted", L.sharesRefusal(MPV) == null);
check("a private holders' share that breaks the total is refused", L.sharesRefusal({ SPEC with shieldedBps = 1 }) != null);
do {
  let m = L.split(1_000_000, MPV);
  check("1,000,000 under 65/20/0/5/10 splits 650,000 / 200,000 / 0 / 50,000 / 100,000",
    m.stakers == 650_000 and m.buyback == 200_000 and m.dao == 0 and m.voters == 50_000 and m.shielded == 100_000);
  let r = L.split(99, MPV);
  // 99*2000/10000 = 19, 99*500/10000 = 4, 99*1000/10000 = 9; stakers take 67.
  check("99 under 65/20/0/5/10: private holders 9 (floored), stakers the rest", r.stakers == 67 and r.buyback == 19 and r.voters == 4 and r.shielded == 9 and r.dao == 0);
};
check("shares adding to 9,999 are refused", L.sharesRefusal({ SPEC with votersBps = 499 }) != null);
check("shares adding to 10,001 are refused", L.sharesRefusal({ SPEC with votersBps = 501 }) != null);
do {
  let s = L.split(1_000_000, SPEC);
  check("1,000,000 splits 650,000 / 200,000 / 100,000 / 50,000",
    s.stakers == 650_000 and s.buyback == 200_000 and s.dao == 100_000 and s.voters == 50_000);
  let r = L.split(99, SPEC);
  // 99*2000/10000 = 19, 99*1000/10000 = 9, 99*500/10000 = 4; stakers take 67.
  check("99 splits 67 / 19 / 9 / 4: the fixed routes round down, the stakers take the rest",
    r.stakers == 67 and r.buyback == 19 and r.dao == 9 and r.voters == 4 and r.shielded == 0);
  check("0 splits to nothing", L.split(0, SPEC) == { stakers = 0; buyback = 0; dao = 0; voters = 0; shielded = 0 });
};
do {
  var sets = 0;
  var ok = true;
  let amounts = Array.concat<Nat>(Array.tabulate<Nat>(30, func(i) { i }), [99, 100, 101, 9_999, 10_000, 10_001, 123_456_789, 1_000_000_000_007, 18_446_744_073_709_551_615, 1, 7]);
  var a = 0;
  while (a <= 20) {
    var b = 0;
    while (a + b <= 20) {
      var c = 0;
      while (a + b + c <= 20) {
        var d = 0;
        while (a + b + c + d <= 20) {
          let s : T.Shares = { stakersBps = (20 - a - b - c - d) * 500; buybackBps = a * 500; daoBps = b * 500; votersBps = c * 500; shieldedBps = d * 500 };
          sets += 1;
          if (L.sharesRefusal(s) != null) ok := false;
          for (amt in amounts.values()) {
            let r = L.split(amt, s);
            if (r.stakers + r.buyback + r.dao + r.voters + r.shielded != amt) ok := false;
            if (r.buyback != amt * s.buybackBps / 10_000) ok := false;
            if (r.dao != amt * s.daoBps / 10_000) ok := false;
            if (r.voters != amt * s.votersBps / 10_000) ok := false;
            if (r.shielded != amt * s.shieldedBps / 10_000) ok := false;
            let floorStakers = amt * s.stakersBps / 10_000;
            if (r.stakers < floorStakers or r.stakers > floorStakers + 4) ok := false;
          };
          d += 1;
        };
        c += 1;
      };
      b += 1;
    };
    a += 1;
  };
  check("10,626 five-share sets in 5% steps", sets == 10_626);
  check("every split adds up exactly, fixed routes floored, stakers within 4 of their floor", ok);
};

// ── PART 2 distribution ───────────────────────────────────────────────────────────────
Debug.print("PART 2 distribution");
do {
  let d = L.distribute(100, [("a", 1), ("b", 1), ("c", 1)]);
  check("100 over three equal weights: 33 each, 1 carried", d.parts == [("a", 33), ("b", 33), ("c", 33)] and d.left == 1);
  let z = L.distribute(100, []);
  check("no weights: the whole pool is carried", z.parts == [] and z.left == 100);
  let zw = L.distribute(100, [("a", 0), ("b", 0)]);
  check("only zero weights: the whole pool is carried", zw.parts == [] and zw.left == 100);
  let p0 = L.distribute(0, [("a", 5)]);
  check("an empty pool pays nothing", p0.parts == [] and p0.left == 0);
  let tiny = L.distribute(2, [("a", 1), ("b", 1), ("c", 1)]);
  check("a pool smaller than the count rounds every part to zero; zero parts are omitted", tiny.parts == [] and tiny.left == 2);
  let one = L.distribute(10, [("a", 3), ("b", 0), ("c", 7)]);
  check("a zero weight gets nothing and is omitted", one.parts == [("a", 3), ("c", 7)] and one.left == 0);
};
do {
  var ok = true;
  var trials = 0;
  while (trials < 400) {
    trials += 1;
    let n = 1 + rand(40);
    let ws = Array.tabulate<(Text, Nat)>(n, func(i) { ("n" # Nat.toText(i), rand(5) * rand(1_000_000_000)) });
    var total = 0;
    for ((_, w) in ws.values()) total += w;
    let pool = rand(10) * rand(100_000_000_000);
    let d = L.distribute(pool, ws);
    var given = 0;
    for ((id, a) in d.parts.values()) {
      given += a;
      let w = switch (Array.find<(Text, Nat)>(ws, func((k, _)) { k == id })) { case (?(_, v)) v; case null 0 };
      if (a != pool * w / total) ok := false;
      if (a == 0) ok := false;
    };
    if (given + d.left != pool) ok := false;
    if (total > 0 and pool > 0 and d.left >= n) ok := false;
    // Monotone: a larger weight never gets less.
    for ((i1, w1) in ws.values()) {
      for ((i2, w2) in ws.values()) {
        let a1 = switch (Array.find<(Text, Nat)>(d.parts, func((k, _)) { k == i1 })) { case (?(_, v)) v; case null 0 };
        let a2 = switch (Array.find<(Text, Nat)>(d.parts, func((k, _)) { k == i2 })) { case (?(_, v)) v; case null 0 };
        if (w1 >= w2 and a1 < a2) ok := false;
      };
    };
  };
  check("400 random distributions: each part is floor(pool x w / W), nothing lost, carry < count, monotone", ok);
};

// ── PART 3 voting power ───────────────────────────────────────────────────────────────
Debug.print("PART 3 voting power");
let VP : L.VpParams = {
  maxDissolveDelaySeconds = 252_460_800; // 8 years
  maxNeuronAgeForAgeBonus = 126_230_400; // 4 years
  maxDissolveDelayBonusPercentage = 100;
  maxAgeBonusPercentage = 25;
};
func facts(stake : Nat, d : Nat, a : Nat) : L.NeuronFacts {
  { cachedStake = stake; neuronFees = 0; stakedMaturity = 0; dissolveDelaySeconds = d; ageSeconds = a; multiplierPercent = 100 };
};
check("full delay and full age: 100 -> 250 (x2 delay, x1.25 age)", L.votingPower(facts(10_000_000_000, 252_460_800, 126_230_400), VP) == 25_000_000_000);
check("half delay, no age: x1.5", L.votingPower(facts(10_000_000_000, 126_230_400, 0), VP) == 15_000_000_000);
check("no delay, no age: the stake", L.votingPower(facts(10_000_000_000, 0, 0), VP) == 10_000_000_000);
check("delay and age past their caps are capped", L.votingPower(facts(10_000_000_000, 999_999_999, 999_999_999), VP) == 25_000_000_000);
check("fees come off the stake and staked maturity is added",
  L.votingPower({ facts(100, 0, 0) with neuronFees = 30; stakedMaturity = 5 }, VP) == 75);
check("fees above the cached stake leave only the staked maturity",
  L.votingPower({ facts(10, 0, 0) with neuronFees = 30; stakedMaturity = 5 }, VP) == 5);
check("a 50% multiplier halves it", L.votingPower({ facts(10_000_000_000, 252_460_800, 126_230_400) with multiplierPercent = 50 }, VP) == 12_500_000_000);
check("a 0% multiplier gives nothing", L.votingPower({ facts(10_000_000_000, 252_460_800, 0) with multiplierPercent = 0 }, VP) == 0);
do {
  // The SNS's integer divisions, in its order: 7 + 7*1*100/300 = 9; 9 + 9*1*25/300 = 9.
  let small : L.VpParams = { maxDissolveDelaySeconds = 3; maxNeuronAgeForAgeBonus = 3; maxDissolveDelayBonusPercentage = 100; maxAgeBonusPercentage = 25 };
  check("rounding follows the SNS: each bonus floors on its own", L.votingPower(facts(7, 1, 1), small) == 9);
  check("with a 0 max dissolve delay, no delay bonus and no division by zero",
    L.votingPower(facts(7, 5, 0), { small with maxDissolveDelaySeconds = 0 }) == 7);
  check("with a 0 max age, no age bonus and no division by zero",
    L.votingPower(facts(7, 0, 5), { small with maxNeuronAgeForAgeBonus = 0 }) == 7);
};
do {
  var ok = true;
  var i = 0;
  while (i < 300) {
    i += 1;
    let s = rand(1_000_000_000_000);
    let d1 = rand(300_000_000);
    let d2 = d1 + rand(10_000_000);
    let a1 = rand(150_000_000);
    let a2 = a1 + rand(10_000_000);
    if (L.votingPower(facts(s, d1, a1), VP) > L.votingPower(facts(s, d2, a1), VP)) ok := false;
    if (L.votingPower(facts(s, d1, a1), VP) > L.votingPower(facts(s, d1, a2), VP)) ok := false;
    if (L.votingPower(facts(s, d1, a1), VP) < s) ok := false;
    if (L.votingPower(facts(s, d1, a1), VP) > s * 5 / 2) ok := false;
  };
  check("300 random neurons: monotone in delay and age, between 1x and 2.5x the stake", ok);
};
check("dissolve delay: a non-dissolving neuron reports its delay", L.dissolveDelay(?#DissolveDelaySeconds(500), 1_000) == 500);
check("dissolve delay: a dissolving neuron reports the time left", L.dissolveDelay(?#WhenDissolvedTimestampSeconds(1_600), 1_000) == 600);
check("dissolve delay: a dissolved neuron reports 0", L.dissolveDelay(?#WhenDissolvedTimestampSeconds(900), 1_000) == 0);
check("dissolve delay: exactly at its dissolve time, 0", L.dissolveDelay(?#WhenDissolvedTimestampSeconds(1_000), 1_000) == 0);
check("dissolve delay: no state, 0", L.dissolveDelay(null, 1_000) == 0);
check("age: now minus aging-since", L.ageSeconds(400, 1_000) == 600);
check("age: an aging-since in the future (dissolving neurons use u64::MAX) is 0", L.ageSeconds(18_446_744_073_709_551_615, 1_000) == 0);

// ── PART 4 eligibility and voters ─────────────────────────────────────────────────────
Debug.print("PART 4 eligibility and voters");
let MIN = 2_629_800; // one month
check("eligible exactly at the voting minimum", L.eligible(MIN, MIN));
check("not eligible one second under it", not L.eligible(MIN - 1, MIN));
check("eligible above it", L.eligible(MIN + 1, MIN));
check("a yes ballot counts its voting power", L.ballotWeight(1, 77) == 77);
check("a no ballot counts its voting power", L.ballotWeight(2, 77) == 77);
check("an unvoted ballot counts nothing", L.ballotWeight(0, 77) == 0);
check("an unknown vote value counts nothing", L.ballotWeight(3, 77) == 0);
check("a negative vote value counts nothing", L.ballotWeight(-1, 77) == 0);
do {
  let used = L.usedVotes([("aa", { vote = 1 : Int32; voting_power = 10 : Nat64 }), ("bb", { vote = 0 : Int32; voting_power = 20 : Nat64 }), ("cc", { vote = 2 : Int32; voting_power = 30 : Nat64 })]);
  check("usedVotes keeps yes and no ballots only", used == [("aa", 10), ("cc", 30)]);
  let w = L.voterWeights([[("bb", 5), ("aa", 1)], [("aa", 2), ("cc", 0)], []]);
  check("voter weights add up per neuron, drop zeros, in neuron-id order", w == [("aa", 3), ("bb", 5)]);
  let w2 = L.voterWeights([[], [("aa", 2), ("cc", 0)], [("bb", 5), ("aa", 1)]]);
  check("the order of proposals does not change the result", w == w2);
  check("no proposals, no voters", L.voterWeights([]) == []);
};
check("deadline: wait-for-quiet's when present", L.proposalDeadline(100, 50, ?400) == 400);
check("deadline: creation plus the initial period otherwise", L.proposalDeadline(100, 50, null) == 150);

// ── PART 5 claims ─────────────────────────────────────────────────────────────────────
Debug.print("PART 5 claims");
func perm(p : ?Principal, ts : [Int32]) : { principal : ?Principal; permission_type : [Int32] } { { principal = p; permission_type = ts } };
check("Disburse (5) may claim", L.mayClaim(ALICE, [perm(?ALICE, [5])]));
check("DisburseMaturity (8) may claim", L.mayClaim(ALICE, [perm(?ALICE, [8])]));
check("Vote (4) alone may not", not L.mayClaim(ALICE, [perm(?ALICE, [4])]));
check("SubmitProposal and Vote together may not", not L.mayClaim(ALICE, [perm(?ALICE, [3, 4])]));
check("another principal's Disburse does not count", not L.mayClaim(BOB, [perm(?ALICE, [5])]));
check("the anonymous principal may never claim", not L.mayClaim(USER, [perm(?USER, [5, 8])]));
check("a permission with no principal counts for nobody", not L.mayClaim(ALICE, [perm(null, [5])]));
check("found among several entries", L.mayClaim(BOB, [perm(?ALICE, [4]), perm(?BOB, [1, 8])]));
check("a balance of one fee is not paid", L.claimAmount(10_000, 10_000) == null);
check("one more than a fee pays 1", L.claimAmount(10_001, 10_000) == ?1);
check("zero is not paid", L.claimAmount(0, 10_000) == null);
check("a claim pays the balance less one fee", L.claimAmount(1_000_000, 10_000) == ?990_000);
check("shareable: balance less committed", L.shareable(1_000, 400) == 600);
check("shareable: never below zero", L.shareable(400, 1_000) == 0);

Debug.print("PART 5b the holder canister's neurons");
let HOLDER = Principal.fromText("ecx5m-jaaaa-aaaak-qzfyq-cai");
check("a genesis neuron (only the holder canister) is held", L.heldBy([perm(?HOLDER, [1, 2, 3, 4, 5, 6, 7, 8, 9, 10])], HOLDER));
check("granted but the holder canister not yet removed: still held", L.heldBy([perm(?ALICE, [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]), perm(?HOLDER, [1, 2, 3, 4, 5, 6, 7, 8, 9, 10])], HOLDER));
check("the holder canister with a single permission left: still held", L.heldBy([perm(?ALICE, [5]), perm(?HOLDER, [4])], HOLDER));
check("handed over (the holder canister removed): not held", not L.heldBy([perm(?ALICE, [1, 2, 3, 4, 5, 6, 7, 8, 9, 10])], HOLDER));
check("an entry for the holder canister with no permissions left is not holding", not L.heldBy([perm(?ALICE, [5]), perm(?HOLDER, [])], HOLDER));
check("an entry with no principal is nobody's", not L.heldBy([perm(null, [5])], HOLDER));
check("no permissions at all: not held", not L.heldBy([], HOLDER));
check("withoutIds drops exactly the listed ids, order kept", L.withoutIds([("a", 1), ("b", 2), ("c", 3)], ["b"]) == [("a", 1), ("c", 3)]);
check("withoutIds with nothing listed is the identity", L.withoutIds([("a", 1)], []) == [("a", 1)]);
check("withoutIds ignores ids that are not there", L.withoutIds([("a", 1)], ["z"]) == [("a", 1)]);

// ── PART 6 cycles ─────────────────────────────────────────────────────────────────────
Debug.print("PART 6 cycles");
check("1e12 cycles at 5 XDR/ICP (50,000 permyriad) cost 20,000,000 e8s", L.icpForCycles(1_000_000_000_000, 50_000) == 20_000_000);
check("one cycle more costs one e8 more (rounded up)", L.icpForCycles(1_000_000_000_001, 50_000) == 20_000_001);
check("a zero rate buys nothing", L.icpForCycles(5, 0) == 0);
do {
  var ok = true;
  var i = 0;
  while (i < 500) {
    i += 1;
    let c = rand(100_000_000_000_000);
    let r = 1 + rand(200_000);
    let e = L.icpForCycles(c, r);
    if (e * r < c) ok := false;
    if (e > 0 and (e - 1) * r >= c) ok := false;
  };
  check("500 random rates: the ICP sent buys at least the cycles, one e8 less would not", ok);
};
do {
  let FEE = 10_000;
  let RATE = 50_000;
  let FLOOR = 2_000_000_000_000;
  let TARGET = 5_000_000_000_000;
  let plan = L.topUpPlan([(P1, 1_000_000_000_000), (P2, 3_000_000_000_000), (P3, 500_000_000_000)], FLOOR, TARGET, RATE, 1_000_000_000, FEE);
  check("only canisters under the floor, emptiest first", plan == [(P3, L.icpForCycles(TARGET - 500_000_000_000, RATE)), (P1, L.icpForCycles(TARGET - 1_000_000_000_000, RATE))]);
  let capped = L.topUpPlan([(P1, 0), (P3, 0)], FLOOR, TARGET, RATE, 60_000_000, FEE);
  // Each needs 100,000,000; the cap 60,000,000 pays the first 59,990,000 + fee and nothing is left.
  check("the cap is shared out emptiest first, each transfer paying its fee from it", capped == [(P1, 59_990_000)]);
  check("a cap at or below one fee sends nothing", L.topUpPlan([(P1, 0)], FLOOR, TARGET, RATE, FEE, FEE) == []);
  check("a remainder at or below one fee is not sent", L.topUpPlan([(P1, 0)], FLOOR, TARGET, RATE, 2 * FEE, FEE) == []);
  check("nobody under the floor, nothing sent", L.topUpPlan([(P1, FLOOR)], FLOOR, TARGET, RATE, 1_000_000_000, FEE) == []);
  var ok = true;
  var i = 0;
  while (i < 300) {
    i += 1;
    let n = rand(8);
    let cs = Array.tabulate<(Principal, Nat)>(n, func(k) { (([P1, P2, P3, P4, ALICE, BOB, USER])[k % 7], rand(6_000_000_000_000)) });
    let cap = rand(500_000_000);
    let p = L.topUpPlan(cs, FLOOR, TARGET, RATE, cap, FEE);
    var spent = 0;
    for ((id, e) in p.values()) {
      spent += e + FEE;
      if (e <= FEE) ok := false;
      let c = switch (Array.find<(Principal, Nat)>(cs, func((x, _)) { Principal.equal(x, id) })) { case (?(_, v)) v; case null 0 };
      if (c >= FLOOR) ok := false;
      if (e > L.icpForCycles(TARGET - c, RATE)) ok := false;
    };
    if (spent > cap) ok := false;
  };
  check("300 random plans: within the cap with fees, only under the floor, never past the target, nothing at or below a fee", ok);
};
do {
  // The CMC subaccount: [length] ++ principal bytes, zero padded (ic_base_types).
  let sub = Blob.toArray(L.cmcSubaccount(P1));
  check("CMC subaccount is 32 bytes", sub.size() == 32);
  let b = Blob.toArray(Principal.toBlob(P1));
  var ok = sub[0] == Nat8.fromNat(b.size());
  var i = 0;
  while (i < 31) { if (i < b.size()) { if (sub[i + 1] != b[i]) ok := false } else { if (sub[i + 1] != 0) ok := false }; i += 1 };
  check("CMC subaccount is the length, then the principal bytes, then zeros", ok);
  check("CMC subaccount vector for rkp4c-7iaaa-aaaaa-aaaca-cai",
    Array.sliceToArray(sub, 0, 12) == ([10, 0, 0, 0, 0, 0, 0, 0, 4, 1, 1, 0] : [Nat8]));
  check("the top-up memo is TPUP little-endian in 8 bytes",
    Blob.toArray(L.memo8(L.MEMO_TOP_UP)) == ([0x54, 0x50, 0x55, 0x50, 0, 0, 0, 0] : [Nat8]));
  check("memo8(1)", Blob.toArray(L.memo8(1)) == ([1, 0, 0, 0, 0, 0, 0, 0] : [Nat8]));
};

// ── PART 7 buy-back ───────────────────────────────────────────────────────────────────
Debug.print("PART 7 buy-back");
check("1 ICP at a limit of 0.01 ICP per MENES needs at least 100 MENES", L.minMenesOut(100_000_000, 1_000_000) == 10_000_000_000);
check("the minimum rounds up", L.minMenesOut(1, 3) == 33_333_334);
check("a zero limit can never be met", L.minMenesOut(5, 0) > 5 * 100_000_000);
do {
  var ok = true;
  var i = 0;
  while (i < 500) {
    i += 1;
    let icp = 1 + rand(10_000_000_000);
    let lim = 1 + rand(100_000_000);
    let m = L.minMenesOut(icp, lim);
    // Paying icp for m MENES never costs more than lim per whole MENES; m-1 would.
    if (m * lim < icp * 100_000_000) ok := false;
    if (m > 0 and (m - 1) * lim >= icp * 100_000_000) ok := false;
  };
  check("500 random buys: the minimum output never lets the price pass the limit, and is the least that does", ok);
};
check("no buy when the reserve cannot pay the minimum and three fees", L.buySize(500, 10_029_999, 10_000, 10_000_000) == null);
check("a buy at exactly the minimum and three fees", L.buySize(10_000_000, 10_030_000, 10_000, 10_000_000) == ?10_000_000);
check("a draw larger than the reserve is cut to what it can pay", L.buySize(50_000_000, 30_030_000, 10_000, 10_000_000) == ?30_000_000);
check("a draw smaller than the reserve is kept", L.buySize(12_000_000, 30_030_000, 10_000, 10_000_000) == ?12_000_000);
do {
  let M : Nat64 = 600_000_000_000;
  let E : Nat64 = 100_000_000_000_000;
  func final(r : L.BuyRead, taken : Nat, charged : Bool) : Bool {
    switch (r) { case (#Final(f)) f.taken == taken and f.approveCharged == charged; case _ false };
  };
  func revoke(r : L.BuyRead, left : Nat) : Bool { switch (r) { case (#Revoke(n)) n == left; case _ false } };
  func held(r : L.BuyRead) : Bool { switch (r) { case (#Held(_)) true; case _ false } };
  check("an allowance still at what was approved: revoke it all", revoke(L.readBuy(100, 100, true, 0, E, M), 100));
  check("part of the allowance left: revoke what is left", revoke(L.readBuy(40, 100, true, 0, E, M), 40));
  check("a live allowance before the pool was called: revoke it", revoke(L.readBuy(100, 100, false, 0, E, M), 100));
  check("a live allowance close to expiry: still revoked (live means not expired)", revoke(L.readBuy(1, 100, true, E - 1, E, M), 1));
  check("zero well before expiry, pool called: it took all of it", final(L.readBuy(0, 100, true, E - M - 1, E, M), 100, true));
  check("zero well before expiry, pool never called: the approve never landed", final(L.readBuy(0, 100, false, 0, E, M), 0, false));
  check("zero at exactly expiry minus the margin: held", held(L.readBuy(0, 100, true, E - M, E, M)));
  check("zero after expiry: held, spent and expired look the same", held(L.readBuy(0, 100, true, E + 5, E, M)));
  check("zero after expiry, pool never called: held as well", held(L.readBuy(0, 100, false, E + 5, E, M)));
  check("taken after a revoke of everything: none", L.takenAfterRevoke(100, 100) == 0);
  check("taken after a revoke of 40 of 100: 60", L.takenAfterRevoke(100, 40) == 60);
  check("a revoke of more than was approved takes nothing (no underflow)", L.takenAfterRevoke(100, 150) == 0);
  check("spent: approve + taken + revoke", L.buySpent(10, true, 60, 10) == 80);
  check("spent: an approve that never landed costs nothing", L.buySpent(10, false, 0, 0) == 0);
  // Exhaustive over a small grid: every final outcome spends at most the three-fee booking.
  var ok = true;
  for (size in [1, 7, 100].values()) for (fee in [0, 1, 10].values()) {
    let approved = size + fee;
    let booked = size + L.BUY_FEES * fee;
    var left = 0;
    while (left <= approved) {
      for (called in [true, false].values()) {
        switch (L.readBuy(left, approved, called, 0, E, M)) {
          case (#Final(f)) { if (L.buySpent(fee, f.approveCharged, f.taken, 0) > booked) ok := false };
          case (#Revoke(l)) { if (L.buySpent(fee, true, L.takenAfterRevoke(approved, l), fee) > booked) ok := false };
          case (#Held(_)) ok := false;
        };
      };
      left += 1;
    };
  };
  check("every outcome read well before expiry spends at most the booking, and none is held", ok);
};
check("sole controller: one controller", L.soleController([Principal.fromText("aaaaa-aa")]) == ?Principal.fromText("aaaaa-aa"));
check("sole controller: none while NNS Root is a co-controller", L.soleController([Principal.fromText("aaaaa-aa"), Principal.fromText("r7inp-6aaaa-aaaaa-aaabq-cai")]) == null);
check("sole controller: none without controllers", L.soleController([]) == null);
do {
  var ok = true;
  var i = 0;
  while (i < 500) {
    i += 1;
    let lo = rand(1_000);
    let hi = lo + rand(1_000);
    let e = Blob.fromArray(Array.tabulate<Nat8>(8, func(_) { Nat8.fromNat(rand(256)) }));
    let d = L.draw(lo, hi, e);
    if (d < lo or d > hi) ok := false;
  };
  check("500 draws stay in their bounds", ok);
  check("a draw with hi <= lo is lo", L.draw(7, 7, "\FF\FF") == 7 and L.draw(9, 3, "\01") == 9);
};

// ── PART 8 configuration ──────────────────────────────────────────────────────────────
Debug.print("PART 8 configuration");
let GOOD : T.Config = {
  shares = SPEC; periodSeconds = 604_800; cycleFloor = 2_000_000_000_000; cycleTarget = 5_000_000_000_000;
  maxCyclesIcpPerPeriod = 1_000_000_000; buyMinE8s = 10_000_000; buyMaxE8s = 50_000_000;
  buyDelayMinSeconds = 3_600; buyDelayMaxSeconds = 43_200; maxIcpE8sPerMenes = 1_000_000; ballotReadSeconds = 3_600;
};
check("the reference config is accepted", L.configRefusal(GOOD, 10_000) == null);
check("refused: shares not adding up", L.configRefusal({ GOOD with shares = { SPEC with daoBps = 0 } }, 10_000) != null);
check("refused: a period under an hour", L.configRefusal({ GOOD with periodSeconds = 3_599 }, 10_000) != null);
check("accepted: a period of exactly an hour", L.configRefusal({ GOOD with periodSeconds = 3_600 }, 10_000) == null);
check("refused: target under floor", L.configRefusal({ GOOD with cycleTarget = 1 }, 10_000) != null);
check("refused: a buy not worth its two fees", L.configRefusal({ GOOD with buyMinE8s = 20_000 }, 10_000) != null);
check("accepted: a buy worth one e8 more than its two fees", L.configRefusal({ GOOD with buyMinE8s = 20_001 }, 10_000) == null);
check("refused: max buy under min buy", L.configRefusal({ GOOD with buyMaxE8s = 9_999_999 }, 10_000) != null);
check("refused: buys under a minute apart", L.configRefusal({ GOOD with buyDelayMinSeconds = 59 }, 10_000) != null);
check("refused: max delay under min delay", L.configRefusal({ GOOD with buyDelayMaxSeconds = 3_599 }, 10_000) != null);
check("refused: a zero price limit", L.configRefusal({ GOOD with maxIcpE8sPerMenes = 0 }, 10_000) != null);
check("refused: ballots read less often than every 6 hours", L.configRefusal({ GOOD with ballotReadSeconds = 21_601 }, 10_000) != null);
check("refused: ballots read more often than every minute", L.configRefusal({ GOOD with ballotReadSeconds = 59 }, 10_000) != null);

// ── PART 9 binding ────────────────────────────────────────────────────────────────────
Debug.print("PART 9 binding");
let ROOT = ALICE;
let GOV = BOB;
let LEDGER = P3;
let SELF = P1;
let answer : L.SnsCanisters = { root = ?ROOT; governance = ?GOV; ledger = ?LEDGER; dapps = [P2, SELF] };
check("binds to a root that names itself and lists the splitter", L.bindingFrom(ROOT, answer, SELF, 5) == ?{ root = ROOT; governance = GOV; ledger = LEDGER; boundAt = 5 });
check("refused: the answer names another root", L.bindingFrom(P4, answer, SELF, 5) == null);
check("refused: the splitter is not among the dapps", L.bindingFrom(ROOT, { answer with dapps = [P2] }, SELF, 5) == null);
check("refused: no governance", L.bindingFrom(ROOT, { answer with governance = null }, SELF, 5) == null);
check("refused: no ledger", L.bindingFrom(ROOT, { answer with ledger = null }, SELF, 5) == null);
check("refused: no root", L.bindingFrom(ROOT, { answer with root = null }, SELF, 5) == null);
let bound : T.Binding = { root = ROOT; governance = GOV; ledger = LEDGER; boundAt = 5 };
func inst(r : Principal, g : Principal, l : Principal) : { root_canister_id : ?Principal; governance_canister_id : ?Principal; ledger_canister_id : ?Principal } {
  { root_canister_id = ?r; governance_canister_id = ?g; ledger_canister_id = ?l };
};
check("SNS-W lists it", L.deployedByNns(bound, [inst(P4, P4, P4), inst(ROOT, GOV, LEDGER)]));
check("SNS-W lists the root with another governance: refused", not L.deployedByNns(bound, [inst(ROOT, P4, LEDGER)]));
check("SNS-W lists the root with another ledger: refused", not L.deployedByNns(bound, [inst(ROOT, GOV, P4)]));
check("SNS-W lists nothing: refused", not L.deployedByNns(bound, []));
check("an SNS-W entry with missing ids never matches", not L.deployedByNns(bound, [{ root_canister_id = ?ROOT; governance_canister_id = null; ledger_canister_id = ?LEDGER }]));

// ── PART 10 periods ───────────────────────────────────────────────────────────────────
Debug.print("PART 10 periods");
do {
  var ok = true;
  var n = 0;
  while (n <= 5) {
    var s = L.firstStep(n);
    var walk = 0;
    var collects = 0;
    var others = 0;
    while (s != #Done and walk < 100) {
      switch (s) { case (#Collect(_)) collects += 1; case _ others += 1 };
      s := L.nextStep(s, n);
      walk += 1;
    };
    if (collects != n or others != 5) ok := false;
    n += 1;
  };
  check("with 0..5 ledgers, a period collects each ledger once and visits each other step once", ok);
  check("Done stays Done", L.nextStep(#Done, 3) == #Done);
  check("with no ledgers the period starts at Cycles", L.firstStep(0) == #Cycles);
};
let H = 3_600_000_000_000;
check("next period one period after the scheduled start", L.nextPeriodAt(10 * H, 3_600, 10 * H + 5) == 11 * H);
check("fallen behind: the next period starts now, with no catch-up burst", L.nextPeriodAt(10 * H, 3_600, 15 * H) == 15 * H);
check("hex of a neuron id", L.hex("\00\01\0a\ff") == "00010aff");
check("hex of an empty id", L.hex("") == "");

// ── PART 11 the deposit campaign ──────────────────────────────────────────────────────
Debug.print("PART 11 the deposit campaign");
let FEE = 10_000;
let ICP = 100_000_000;
let POOL = Principal.fromText("3pwrb-oiaaa-aaaao-bbqba-cai");
let SPLITTER = Principal.fromText("2t23t-taaaa-aaaae-ahfoa-cai");
let CAMP : T.CampaignParams = {
  pool = POOL; seats = 10; minDeposit = 1_000 * ICP; bonus = 50 * ICP;
  qualifySeconds = 30 * 86_400; windowSeconds = 90 * 86_400; floorBps = 9_000; refusedNoteCharge = 10_000_000; excluded = [BOB];
  index = Principal.fromText("qhbym-qaaaa-aaaaa-aaafq-cai"); poolSubaccount = null; countsFrom = 1_795_737_600_000_000_000;
};
// Subaccounts
do {
  let b = L.campaignBudgetSubaccount();
  check("the budget subaccount is 32 bytes", b.size() == 32);
  var ok = true;
  var distinct = true;
  var i = 0;
  let seen = Array.tabulate<Blob>(1_001, func(k) { L.campaignSeatSubaccount(k) });
  while (i <= 1_000) {
    let s = seen[i];
    if (s.size() != 32) ok := false;
    if (Blob.equal(s, b)) distinct := false;
    if (i > 0 and Blob.equal(s, seen[i - 1])) distinct := false;
    if (Array.all<Nat8>(Blob.toArray(s), func(x) { x == 0 })) distinct := false;
    i += 1;
  };
  check("seat subaccounts 0..1,000 are 32 bytes", ok);
  check("no seat subaccount equals the budget's, its neighbour's, or the default account", distinct);
  check("seat 258 carries its index big-endian in the last bytes", Blob.toArray(L.campaignSeatSubaccount(258))[30] == 1 and Blob.toArray(L.campaignSeatSubaccount(258))[31] == 2);
  check("seat 0 and seat 1 differ", not Blob.equal(L.campaignSeatSubaccount(0), L.campaignSeatSubaccount(1)));
  // Nonces: every (seat, note, try) different, 32 bytes.
  var nonceOk = true;
  for (seat in [0, 1, 9, 99].values()) {
    for (try_ in [0, 1, 7].values()) {
      let a = L.shieldNonce(seat, 0, try_);
      let c = L.shieldNonce(seat, 1, try_);
      if (a.size() != 32 or c.size() != 32 or Blob.equal(a, c)) nonceOk := false;
      if (Blob.equal(L.shieldNonce(seat, 0, try_), L.shieldNonce(seat, 0, try_ + 1))) nonceOk := false;
      if (Blob.equal(L.shieldNonce(seat, 0, try_), L.shieldNonce(seat + 1, 0, try_))) nonceOk := false;
    };
  };
  check("shield nonces differ by seat, note and try, and are 32 bytes", nonceOk);
};
// The money of one seat, followed through every ledger step, must end at exactly zero.
do {
  var ok = true;
  for (dep in [1_000 * ICP, 1_000 * ICP + 1, 12_345 * ICP + 6_789, 1_000_000 * ICP].values()) {
    for (fee in [0, 1, 10_000, 1_000_000].values()) {
      let bonus = 50 * ICP;
      var seat = 0;
      // The deposit, at the join.
      seat += L.seatPull(dep, fee); // the pull lands: the joiner pays the pull's fee on top
      if (seat != dep + 2 * fee) ok := false;
      seat -= fee; // the approve's fee
      if (seat != L.noteApprove(dep, fee)) ok := false; // the allowance covers all that is left
      seat -= dep + fee; // the deposit note's transfer_from
      if (seat != 0) ok := false; // empty while the seat qualifies
      // The bonus, once the seat qualifies.
      seat += L.seatFunding(bonus, fee); // the budget pays seatFunding plus one fee
      seat -= fee; // the approve's fee
      if (seat != L.noteApprove(bonus, fee)) ok := false;
      seat -= bonus + fee; // the bonus note's transfer_from
      if (seat != 0) ok := false;
      if (L.seatBudget(bonus, fee) != L.seatFunding(bonus, fee) + fee) ok := false;
      // A refused deposit note: after the approve the seat holds the deposit and one fee; the
      // charge and its fee go to the budget, the refund and its fee take the rest.
      for (charge in [0, 1, 10_000_000, dep / 100].values()) {
        let start = L.seatPull(dep, fee) - fee; // after the approve's fee
        let afterCharge = if (charge > 0) start - charge - fee else start;
        let refund = afterCharge - fee;
        if (start != dep + fee or refund + fee + (if (charge > 0) charge + fee else 0) != start) ok := false;
      };
    };
  };
  check("a seat's subaccount holds exactly what each approve and shield takes, is empty while it qualifies, and ends at zero; a refused deposit is refunded less the charge and the fees", ok);
  // The budget: open with the minimum; fund k of the seats; the final return leaves zero.
  var bok = true;
  for (k in [0, 1, 5, 10].values()) {
    let need = L.campaignBudgetNeed(CAMP, FEE);
    if (need != 10 * (50 * ICP + 3 * FEE) + FEE) bok := false;
    let left = need - k * L.seatBudget(CAMP.bonus, FEE);
    let returned = left - FEE;
    if (returned != (10 - k) * L.seatBudget(CAMP.bonus, FEE)) bok := false;
    if (L.budgetCommitted(CAMP, FEE, 0, k, false) != FEE) bok := false; // window closed, all funded: only the return's fee
    if (L.budgetCommitted(CAMP, FEE, 0, k, true) != (10 - k) * L.seatBudget(CAMP.bonus, FEE) + FEE) bok := false;
    if (L.budgetCommitted(CAMP, FEE, 0, k, true) > left) bok := false;
  };
  check("the budget covers every seat exactly; the final return gives back what no seat used", bok);
  check("10 seats x 50 ICP needs 500.0031 ICP at a 0.0001 ICP fee", L.campaignBudgetNeed(CAMP, FEE) == 50_000_310_000);
  check("a taken seat not yet funded is still committed after the window closes", L.budgetCommitted(CAMP, FEE, 2, 10, false) == 2 * L.seatBudget(CAMP.bonus, FEE) + FEE);
};
// Parameters
check("the reference campaign (10 x 1,000 ICP, 50 ICP, 30 d qualifying, 90 d window, 90% floor, 0.1 ICP charge) is accepted", L.campaignParamsRefusal(CAMP, FEE) == null);
check("refused: no seats", L.campaignParamsRefusal({ CAMP with seats = 0 }, FEE) != null);
check("refused: 101 seats", L.campaignParamsRefusal({ CAMP with seats = 101 }, FEE) != null);
check("refused: a bonus of three fees", L.campaignParamsRefusal({ CAMP with bonus = 3 * FEE }, FEE) != null);
check("accepted: a bonus of three fees and one e8s", L.campaignParamsRefusal({ CAMP with bonus = 3 * FEE + 1 }, FEE) == null);
check("refused: a minimum deposit of ten fees", L.campaignParamsRefusal({ CAMP with minDeposit = 10 * FEE }, FEE) != null);
check("refused: a qualifying period under an hour", L.campaignParamsRefusal({ CAMP with qualifySeconds = 3_599 }, FEE) != null);
check("refused: a floor of 10,001 bp", L.campaignParamsRefusal({ CAMP with floorBps = 10_001 }, FEE) != null);
check("accepted: a floor of 10,000 bp, and of 0", L.campaignParamsRefusal({ CAMP with floorBps = 10_000 }, FEE) == null and L.campaignParamsRefusal({ CAMP with floorBps = 0 }, FEE) == null);
check("refused: a refused-note charge over 1% of the minimum deposit", L.campaignParamsRefusal({ CAMP with refusedNoteCharge = 10 * ICP + 1 }, FEE) != null);
check("accepted: a charge of exactly 1%, and none", L.campaignParamsRefusal({ CAMP with refusedNoteCharge = 10 * ICP }, FEE) == null and L.campaignParamsRefusal({ CAMP with refusedNoteCharge = 0 }, FEE) == null);
// The floor
check("the floor: the opening value plus 90% of ten 1,000 ICP deposits", L.campaignFloor(875 * ICP, 10_000 * ICP, 9_000) == 875 * ICP + 9_000 * ICP);
check("the floor rounds the deposits' share down", L.campaignFloor(0, 9, 9_000) == 8 and L.campaignFloor(5, 1, 9_999) == 5);
check("the floor at 0 bp is the opening value; at 10,000 bp, every deposit", L.campaignFloor(7, 1_000, 0) == 7 and L.campaignFloor(7, 1_000, 10_000) == 1_007);
check("no qualifying deposit: the floor is the opening value", L.campaignFloor(875 * ICP, 0, 9_000) == 875 * ICP);
// Which seats may still be paid, and which count against the seats
do {
  let stages : [(T.SeatStage, Bool, Bool, Bool)] = [ // stage, to be funded, counts (deposit in the pool), counts (not)
    (#Pulling, true, true, true), (#Approving, true, true, true), (#ShieldDeposit, true, true, true), (#Qualifying, true, true, true), (#Unclaimed, true, true, true),
    (#Funding, true, true, true), (#ApprovingBonus, false, true, true), (#ShieldBonus, false, true, true),
    (#Charging("x"), false, true, true), (#Refunding("x"), false, true, true), (#Done, false, true, true),
    (#Forfeited("x"), false, true, true), (#Refunded("x"), false, true, false),
  ];
  var sok = true;
  for ((st, funded, countsIn, countsOut) in stages.values()) {
    if (L.stageToBeFunded(st) != funded or L.seatCounts(st, true) != countsIn or L.seatCounts(st, false) != countsOut) sok := false;
  };
  check("only seats before their bonus is funded may still be paid; a seat refunded before its deposit reached the pool is free again", sok);
};
check("refused: a window under an hour", L.campaignParamsRefusal({ CAMP with windowSeconds = 3_599 }, FEE) != null);
check("refused: a bonus too large for a note", L.campaignParamsRefusal({ CAMP with bonus = 2 ** 63 }, FEE) != null);
// Joining
do {
  let note : T.Note = { commitment = Blob.fromArray(Array.tabulate<Nat8>(32, func(i) { Nat8.fromNat(i) })); ephemeral_key = "\01\02"; note_ciphertext = "\03\04\05"; proof_hex = "ab" };
  let note2 : T.Note = { note with commitment = Blob.fromArray(Array.tabulate<Nat8>(32, func(i) { Nat8.fromNat(i + 1) })) };
  let J : L.JoinFacts = {
    caller = ALICE; self = SPLITTER; now = 100; openedAt = 50; closesAt = 200; seatsTaken = 3; hasSeat = false;
    deposit = 1_000 * ICP; fromSubaccount = null; notes = [note, note2]; shape = ?{ ephemeral_key_len = 2; note_ciphertext_len = 3 };
    historyReady = true;
  };
  check("a good join is accepted", L.joinRefusal(CAMP, J) == null);
  check("refused: a join before the history has reached the opening (the earlier shields take their seats first)", L.joinRefusal(CAMP, { J with historyReady = false }) != null);
  check("a deposit above the minimum is accepted", L.joinRefusal(CAMP, { J with deposit = 5_000 * ICP }) == null);
  check("refused: the anonymous principal", L.joinRefusal(CAMP, { J with caller = USER }) != null);
  check("refused: the splitter itself", L.joinRefusal(CAMP, { J with caller = SPLITTER }) != null);
  check("refused: an excluded principal", L.joinRefusal(CAMP, { J with caller = BOB }) != null);
  check("refused: before the opening", L.joinRefusal(CAMP, { J with now = 49 }) != null);
  check("refused: at the close", L.joinRefusal(CAMP, { J with now = 200 }) != null);
  check("accepted: one nanosecond before the close", L.joinRefusal(CAMP, { J with now = 199 }) == null);
  check("refused: a second seat", L.joinRefusal(CAMP, { J with hasSeat = true }) != null);
  check("refused: every seat taken", L.joinRefusal(CAMP, { J with seatsTaken = 10 }) != null);
  check("accepted: the last seat", L.joinRefusal(CAMP, { J with seatsTaken = 9 }) == null);
  check("refused: one e8s below the minimum", L.joinRefusal(CAMP, { J with deposit = 1_000 * ICP - 1 }) != null);
  check("refused: a deposit too large for a note", L.joinRefusal(CAMP, { J with deposit = 2 ** 63 }) != null);
  check("refused: a 31-byte subaccount", L.joinRefusal(CAMP, { J with fromSubaccount = ?Blob.fromArray(Array.tabulate<Nat8>(31, func(_) { 1 })) }) != null);
  check("refused: a 31-byte commitment", L.joinRefusal(CAMP, { J with notes = [{ note with commitment = "\01" }, note2] }) != null);
  check("refused: an empty ciphertext", L.joinRefusal(CAMP, { J with notes = [note, { note2 with note_ciphertext = "" }] }) != null);
  check("refused: no proof", L.joinRefusal(CAMP, { J with notes = [{ note with proof_hex = "" }, note2] }) != null);
  check("refused: an ephemeral key of another length than the pool's", L.joinRefusal(CAMP, { J with notes = [{ note with ephemeral_key = "\01" }, note2] }) != null);
  check("refused: a ciphertext of another length than the pool's", L.joinRefusal(CAMP, { J with notes = [note, { note2 with note_ciphertext = "\01" }] }) != null);
  check("accepted: any lengths when the pool has no shape", L.joinRefusal(CAMP, { J with shape = null; notes = [{ note with ephemeral_key = "\01" }, note2] }) == null);
  check("refused: the same commitment for both notes", L.joinRefusal(CAMP, { J with notes = [note, note] }) != null);
};
// The pool's outcome texts
do {
  let C = L.classifyShield;
  check("ACCEPT is done", C("ACCEPT", "ACCEPT") == #Done);
  check("already finalized is done", C("ACCEPT:already-finalized", "ACCEPT") == #Done);
  check("a pending token call is pending", C("PENDING:token-call:timeout", "ACCEPT") == #Pending);
  check("a pending reconcile scan is pending", C("PENDING:reconcile-scan:x", "ACCEPT") == #Pending);
  check("the pool's slot in use is busy", C("REJECT:pending-token-mutation", "NOT_CALLED") == #Busy);
  check("a token leg with no effect", C("REJECT:token:InsufficientAllowance:no-effect", "ACCEPT") == #NoEffect);
  check("a token leg absent", C("REJECT:token:TooOld:absent", "ACCEPT") == #NoEffect);
  check("a refused proof (outcome = verifier outcome) is refused", C("REJECT:groth16-verify-false", "REJECT:groth16-verify-false") == #Refused);
  check("an unconfigured verifier is not a refusal of the note", C("REJECT:unconfigured", "REJECT:unconfigured") == #Retry);
  check("a state change after a good proof is retried", C("REJECT:state-changed", "ACCEPT") == #Retry);
  check("a tree oracle failure is retried", C("REJECT:tree-oracle-call:boom", "ACCEPT") == #Retry);
  check("the forged-proof cooldown is retried", C("REJECT:forged-proof-cooldown", "NOT_CALLED") == #Retry);
  check("a guarded ledger is retried", C("GUARDED:stable-state-audit-failed:x", "NOT_CALLED") == #Retry);
  check("a quarantined ledger is retried", C("REJECT:state-quarantined", "NOT_CALLED") == #Retry);
  check("a wrong ephemeral key length is refused", C("REJECT:ephemeral-key-shape", "NOT_CALLED") == #Refused);
  check("a wrong ciphertext length is refused", C("REJECT:note-ciphertext-shape", "NOT_CALLED") == #Refused);
  check("a non-canonical commitment is refused", C("REJECT:commitment-noncanonical", "NOT_CALLED") == #Refused);
  check("a wrong commitment length is refused", C("REJECT:commitment-length", "NOT_CALLED") == #Refused);
  check("a shape text with a decided verifier is not mistaken for a refusal of the shape list", C("REJECT:ephemeral-key-shape", "ACCEPT") == #Retry);
  check("an unknown text is retried, never refunded", C("REJECT:something-new", "ACCEPT") == #Retry);
  check("the hardening release's free path without work is retried (the splitter pays; seen only when the price read failed)", C("REJECT:work", "NOT_CALLED") == #Retry);
  check("the hardening release's spent free-path budget is retried", C("REJECT:proof-budget-spent", "NOT_CALLED") == #Retry);
};

// ── PART 12: the floor from the pool account's history ─────────────────────────────────
Debug.print("PART 12 the floor from the pool account's history");
check("refused: a pool subaccount of 31 bytes", L.campaignParamsRefusal({ CAMP with poolSubaccount = ?Blob.fromArray(Array.tabulate<Nat8>(31, func(_) { 1 })) }, FEE) != null);
check("accepted: a pool subaccount of 32 bytes", L.campaignParamsRefusal({ CAMP with poolSubaccount = ?Blob.fromArray(Array.tabulate<Nat8>(32, func(_) { 1 })) }, FEE) == null);
check("refused: the index is the pool", L.campaignParamsRefusal({ CAMP with index = POOL }, FEE) != null);
// The live pool's account identifier, as the ICP index names it in the pool's own transactions.
check("the account identifier of {3pwrb, no subaccount} is the one the ICP index shows for the live pool", L.accountHex(Principal.fromText("3pwrb-oiaaa-aaaao-bbqba-cai"), null) == "919ce2cda9db2887fa6c92153539b6002d061864dc6c950bdfe997c07e9694c4");
check("an all-zero subaccount is the default account", L.accountHex(Principal.fromText("3pwrb-oiaaa-aaaao-bbqba-cai"), ?Blob.fromArray(Array.tabulate<Nat8>(32, func(_) { 0 }))) == "919ce2cda9db2887fa6c92153539b6002d061864dc6c950bdfe997c07e9694c4");
check("another subaccount is another account", L.accountHex(Principal.fromText("3pwrb-oiaaa-aaaao-bbqba-cai"), ?Blob.fromArray(Array.tabulate<Nat8>(32, func(_) { 1 }))) != "919ce2cda9db2887fa6c92153539b6002d061864dc6c950bdfe997c07e9694c4");
do {
  let A = "aa"; let TR = "tt"; let X = "xx";
  let e = func(n : Nat) : T.E8s { { e8s = Nat64.fromNat(n) } };
  let tr = func(from : Text, to : Text, amount : Nat) : T.IndexOperation { #Transfer({ from; to; amount = e(amount); fee = e(10_000); spender = null }) };
  let E = func(op : T.IndexOperation) : (Int, Int) { let r = L.txEffect(op, A, TR); (r.raw, r.counted) };
  check("a transfer in counts its amount", E(tr(X, A, 500)) == (500, 500));
  check("a transfer out counts its amount and fee", E(tr(A, X, 500)) == (-10_500, -10_500));
  check("a transfer_from out of the account counts as a transfer out", E(#Transfer({ from = A; to = X; amount = e(500); fee = e(10_000); spender = ?X })) == (-10_500, -10_500));
  check("a sweep to the pool's treasury leaves the balance but counts 0", E(tr(A, TR, 500)) == (-10_500, 0));
  check("a transfer from the treasury into the account counts", E(tr(TR, A, 500)) == (500, 500));
  check("a transfer to oneself costs its fee", E(tr(A, A, 500)) == (-10_000, -10_000));
  check("a mint to the account counts", E(#Mint({ to = A; amount = e(7) })) == (7, 7));
  check("a burn from the account counts", E(#Burn({ from = A; amount = e(7); spender = null })) == (-7, -7));
  check("an approve by the account costs its fee", E(#Approve({ from = A; spender = X; fee = e(10_000); allowance = e(1); expires_at = null; expected_allowance = null })) == (-10_000, -10_000));
  check("a transaction of other accounts counts nothing", E(tr(X, TR, 500)) == (0, 0) and E(#Mint({ to = X; amount = e(7) })) == (0, 0));
  check("when the treasury is the account itself no transfer is a sweep", L.txEffect(tr(A, A, 500), A, A).counted == -10_000);
};
do {
  // One seat counting over [100, 200) with a deposit of 100; the floor is 1,000 + 90 = 1,090.
  let w1 : T.SeatWindow = { index = 1; from = 100; until = 200; deposit = 100 };
  let tx = func(block : Nat, at : Int, counted : Int) : T.HistoryTx { { block = Nat64.fromNat(block); at; raw = counted; counted } };
  let P = func(windows : [T.SeatWindow], txs : [T.HistoryTx], value : Nat, after : Int, through : Int, breached : [Nat]) : { #ok : { value : Nat; below : Nat; breaches : [(Nat, T.FloorReading)]; closest : ?T.FloorReading }; #err : Text } {
    L.floorPass({ openValue = 1_000; floorBps = 9_000; after; through; value; windows; breached; txs; closest = null });
  };
  let ok = func(r : { #ok : { value : Nat; below : Nat; breaches : [(Nat, T.FloorReading)]; closest : ?T.FloorReading }; #err : Text }) : { value : Nat; below : Nat; breaches : [(Nat, T.FloorReading)]; closest : ?T.FloorReading } {
    switch (r) { case (#ok(x)) x; case (#err(e)) Runtime.trap("floorPass: " # e) };
  };
  let r1 = ok(P([w1], [tx(5, 150, -10)], 1_100, 0, 1_000, []));
  check("a fall to exactly the floor is not below it", r1.below == 0 and r1.breaches.size() == 0 and r1.value == 1_090);
  let r2 = ok(P([w1], [tx(5, 150, -11)], 1_100, 0, 1_000, []));
  check("one e8s below the floor is a breach, at that transaction's block and time", r2.below == 1 and r2.breaches.size() == 1 and r2.breaches[0].0 == 1 and r2.breaches[0].1.block == ?5 and r2.breaches[0].1.at == 150 and r2.breaches[0].1.value == 1_089 and r2.breaches[0].1.floor == 1_090);
  let r3 = ok(P([w1], [tx(5, 120, -50), tx(6, 121, 50)], 1_100, 0, 1_000, []));
  check("a dip put back a nanosecond later is still a breach: every transaction is judged, nothing is sampled", r3.breaches.size() == 1 and r3.breaches[0].1.block == ?5 and r3.value == 1_100);
  let r4 = ok(P([w1], [tx(5, 90, -50)], 1_100, 0, 1_000, []));
  check("a fall before the seat counts is judged when it starts to count (no block)", r4.breaches.size() == 1 and r4.breaches[0].1.at == 100 and r4.breaches[0].1.block == null and r4.breaches[0].1.value == 1_050);
  let r5 = ok(P([w1], [tx(5, 200, -50)], 1_100, 0, 1_000, []));
  check("a fall at the seat's end, or after, is not its breach", r5.breaches.size() == 0 and r5.below == 0);
  let r6 = ok(P([w1], [tx(5, 199, -50)], 1_100, 0, 1_000, []));
  check("a fall a nanosecond before the end is its breach", r6.breaches.size() == 1);
  let r7 = ok(P([w1], [tx(5, 100, -11)], 1_100, 0, 1_000, []));
  check("a fall at the very moment the seat starts to count is judged with it counting", r7.breaches.size() == 1 and r7.breaches[0].1.block == ?5);
  let sweep : T.HistoryTx = { block = 5; at = 150; raw = -500; counted = 0 };
  let r8 = ok(P([w1], [sweep], 1_100, 0, 1_000, []));
  check("a fee sweep does not lower the value the floor is held to", r8.breaches.size() == 0 and r8.value == 1_100);
  // Two seats: the second starts after a dip and a recovery.
  let w2 : T.SeatWindow = { index = 2; from = 150; until = 250; deposit = 100 };
  let r9 = ok(P([w1, w2], [tx(5, 120, -50), tx(6, 130, 50), tx(7, 140, 100)], 1_100, 0, 1_000, []));
  check("a dip before a seat starts counting is not that seat's: seat 1 is breached, seat 2 is not", r9.breaches.size() == 1 and r9.breaches[0].0 == 1);
  let r10 = ok(P([w1, w2], [tx(7, 140, 100), tx(8, 160, -21)], 1_100, 0, 1_000, []));
  check("with two seats counting the floor is 1,000 + 180: 1,179 breaches both, at one moment", r10.breaches.size() == 2 and r10.breaches[0].1.floor == 1_180 and r10.breaches[0].1.seats == 2 and r10.below == 1);
  let r11 = ok(P([w1, w2], [tx(7, 140, 100), tx(8, 160, -20)], 1_100, 0, 1_000, []));
  check("and 1,180 breaches neither", r11.breaches.size() == 0);
  let r12 = ok(P([w1], [tx(5, 150, -11), tx(6, 160, -1)], 1_100, 0, 1_000, [1]));
  check("a seat already breached keeps its first breach; the moments below are still counted", r12.breaches.size() == 0 and r12.below == 2);
  let r13 = ok(P([w1], [tx(5, 150, -11), tx(6, 160, -1)], 1_100, 0, 1_000, []));
  check("a seat's breach is its first moment below", r13.breaches.size() == 1 and r13.breaches[0].1.block == ?5);
  let r14 = ok(P([w1], [tx(5, 150, -5), tx(6, 160, 30), tx(7, 170, -8)], 1_100, 0, 1_000, []));
  check("the closest moment to the floor is kept", switch (r14.closest) { case (?c) c.block == ?5 and c.value == 1_095; case null false });
  let r15 = ok(P([], [tx(5, 150, -900)], 1_100, 0, 1_000, []));
  check("no seat counting: nothing is judged, the value moves", r15.below == 0 and r15.value == 200 and r15.closest == null);
  let r16 = ok(P([w1], [], 1_050, 100, 1_000, []));
  check("a seat whose start was already gone through is not judged again at its start", r16.below == 0);
  let r17 = ok(P([w1], [], 1_050, 0, 99, []));
  check("a seat starting after the stretch is not judged in it", r17.below == 0);
  check("refused: a transaction no later than the stretch's start", switch (P([w1], [tx(5, 50, -1)], 1_100, 50, 1_000, [])) { case (#err(_)) true; case _ false });
  check("refused: a transaction later than the stretch", switch (P([w1], [tx(5, 1_001, -1)], 1_100, 0, 1_000, [])) { case (#err(_)) true; case _ false });
  check("refused: transactions out of block order", switch (P([w1], [tx(6, 150, -1), tx(5, 160, -1)], 1_100, 0, 1_000, [])) { case (#err(_)) true; case _ false });
  check("refused: a value falling below zero", switch (P([w1], [tx(5, 150, -1_101)], 1_100, 0, 1_000, [])) { case (#err(_)) true; case _ false });
  check("the floor rounds the deposits' share down in the pass too", switch (L.floorPass({ openValue = 0; floorBps = 9_000; after = 0; through = 10; value = 8; windows = [{ index = 1; from = 1; until = 5; deposit = 9 }]; breached = []; txs = []; closest = null })) { case (#ok(x)) x.below == 0; case _ false });
};

// ── PART 13: shields made before the opening ──────────────────────────────────────────
Debug.print("PART 13 shields made before the opening");
do {
  let A = "aa"; let SP = "ss"; let X = "xx";
  let e8 = func(n : Nat) : T.E8s { { e8s = Nat64.fromNat(n) } };
  let shield = func(from : Text, to : Text, amount : Nat, spender : ?Text) : T.IndexOperation {
    #Transfer({ to; fee = e8(10_000); from; amount = e8(amount); spender });
  };
  let MIN = CAMP.minDeposit;
  check("a shield into the pool account pulled by the pool, of the minimum, takes a seat", L.reservable(shield(X, A, MIN, ?SP), A, SP, MIN) == ?{ from = X; amount = MIN });
  check("a shield of more than the minimum takes a seat at its own amount", L.reservable(shield(X, A, MIN + 7, ?SP), A, SP, MIN) == ?{ from = X; amount = MIN + 7 });
  check("not one e8s below the minimum", L.reservable(shield(X, A, MIN - 1, ?SP), A, SP, MIN) == null);
  check("not a plain transfer in (no spender: no note was made)", L.reservable(shield(X, A, MIN, null), A, SP, MIN) == null);
  check("not a transfer pulled by another spender", L.reservable(shield(X, A, MIN, ?X), A, SP, MIN) == null);
  check("not a transfer out of the pool account", L.reservable(shield(A, X, MIN, ?SP), A, SP, MIN) == null);
  check("not a transfer from the pool account to itself", L.reservable(shield(A, A, MIN, ?SP), A, SP, MIN) == null);
  check("not a mint, a burn or an approve", L.reservable(#Mint({ to = A; amount = e8(MIN) }), A, SP, MIN) == null
    and L.reservable(#Burn({ from = X; amount = e8(MIN); spender = ?SP }), A, SP, MIN) == null
    and L.reservable(#Approve({ fee = e8(1); from = X; allowance = e8(MIN); expires_at = null; spender = A; expected_allowance = null }), A, SP, MIN) == null);
  // countsFrom
  check("refused: a campaign that counts from no moment", L.campaignParamsRefusal({ CAMP with countsFrom = 0 }, FEE) != null);
  let NS = 1_000_000_000;
  let open = CAMP.countsFrom + 5 * 86_400 * NS;
  check("accepted: counting from five days before the opening", L.countsFromRefusal(CAMP, open) == null);
  check("accepted: counting from the opening itself", L.countsFromRefusal(CAMP, CAMP.countsFrom) == null);
  check("refused: counting from after the opening", L.countsFromRefusal(CAMP, CAMP.countsFrom - 1) != null);
  check("accepted: exactly one qualifying time before the opening; refused one ns more", L.countsFromRefusal(CAMP, CAMP.countsFrom + CAMP.qualifySeconds * NS) == null
    and L.countsFromRefusal(CAMP, CAMP.countsFrom + CAMP.qualifySeconds * NS + 1) != null);
  // Claims
  let note : T.Note = { commitment = Blob.fromArray(Array.tabulate<Nat8>(32, func(i) { Nat8.fromNat(i) })); ephemeral_key = "\01\02"; note_ciphertext = "\03\04\05"; proof_hex = "ab" };
  let C : L.ClaimFacts = {
    caller = ALICE; self = SPLITTER; now = 100; seat = ?{ unclaimed = true; qualifiesAt = 200; paidFrom = X };
    callerAccount = X; fromSubaccount = null; hasSeat = false; note; shape = ?{ ephemeral_key_len = 2; note_ciphertext_len = 3 };
  };
  check("the payer claims its seat", L.claimRefusal(CAMP, C) == null);
  check("refused: a caller whose account did not pay the shield", L.claimRefusal(CAMP, { C with callerAccount = A }) != null);
  check("refused: no seat for that block", L.claimRefusal(CAMP, { C with seat = null }) != null);
  check("refused: a seat claimed already", L.claimRefusal(CAMP, { C with seat = ?{ unclaimed = false; qualifiesAt = 200; paidFrom = X } }) != null);
  check("refused: at the seat's end; accepted one ns before", L.claimRefusal(CAMP, { C with now = 200 }) != null and L.claimRefusal(CAMP, { C with now = 199 }) == null);
  check("refused: a principal that holds a seat already", L.claimRefusal(CAMP, { C with hasSeat = true }) != null);
  check("refused: the anonymous principal, the splitter, an excluded principal", L.claimRefusal(CAMP, { C with caller = USER }) != null
    and L.claimRefusal(CAMP, { C with caller = SPLITTER }) != null and L.claimRefusal(CAMP, { C with caller = BOB }) != null);
  check("refused: a 31-byte subaccount", L.claimRefusal(CAMP, { C with fromSubaccount = ?Blob.fromArray(Array.tabulate<Nat8>(31, func(_) { 1 })) }) != null);
  check("refused: a bonus note of another shape than the pool's, or with no proof", L.claimRefusal(CAMP, { C with note = { note with ephemeral_key = "\01" } }) != null
    and L.claimRefusal(CAMP, { C with note = { note with proof_hex = "" } }) != null);
  check("accepted: any note lengths when the pool has no shape", L.claimRefusal(CAMP, { C with shape = null; note = { note with ephemeral_key = "\01" } }) == null);
  check("the payer is bound by account: the caller's account with the subaccount named is what is compared", L.accountHex(ALICE, null) != L.accountHex(ALICE, ?Blob.fromArray(Array.tabulate<Nat8>(32, func(_) { 1 }))));
  // A seat taken by an earlier shield is judged exactly like a join at that moment.
  let D = 1_000;
  let early = { index = 1; from = 150; until = 1_150; deposit = D };
  let tx = func(block : Nat, at : Int, counted : Int) : T.HistoryTx { { block = Nat64.fromNat(block); at; raw = counted; counted } };
  let r = L.floorPass({ openValue = 500; floorBps = 9_000; after = 99; through = 1_000; value = 500; windows = [early]; breached = []; txs = [tx(5, 150, D), tx(6, 400, -101)]; closest = null });
  check("its own deposit, at its start, keeps the floor (500 + 900 <= 1,500); a withdrawal of 101 after it breaks it at that block", switch (r) {
    case (#ok(x)) x.breaches.size() == 1 and x.breaches[0].1.block == ?6 and x.breaches[0].1.floor == 1_400 and x.breaches[0].1.value == 1_399;
    case _ false;
  });
  let r2 = L.floorPass({ openValue = 500; floorBps = 9_000; after = 99; through = 1_000; value = 500; windows = [early]; breached = []; txs = [tx(5, 150, D), tx(6, 400, -100)]; closest = null });
  check("and a withdrawal of exactly the margin (100) keeps it", switch (r2) { case (#ok(x)) x.breaches.size() == 0; case _ false });
  // A fall after countsFrom and before the deposit is not judged then (no seat counts), but
  // the value it leaves is what the seat is held to from its start: the base is the balance
  // at countsFrom.
  let r3 = L.floorPass({ openValue = 500; floorBps = 9_000; after = 99; through = 1_000; value = 500; windows = [early]; breached = []; txs = [tx(4, 120, -150), tx(5, 150, D)]; closest = null });
  check("a fall of 150 before the deposit leaves 1,350 under the floor of 1,400 once the seat counts: breached at the deposit's own block", switch (r3) {
    case (#ok(x)) x.breaches.size() == 1 and x.breaches[0].1.block == ?5 and x.breaches[0].1.value == 1_350 and x.below >= 1;
    case _ false;
  });
  let r4 = L.floorPass({ openValue = 500; floorBps = 9_000; after = 99; through = 1_000; value = 500; windows = [early]; breached = []; txs = [tx(4, 120, -50), tx(5, 150, D)]; closest = null });
  check("a fall of 50 before it leaves 1,450: no breach, and the moment before the seat counted is not judged", switch (r4) { case (#ok(x)) x.breaches.size() == 0 and x.below == 0; case _ false });
};

// ── PART 14: the opening, from the pool account's whole history ───────────────────────
Debug.print("PART 14 the opening from the whole history");
do {
  let A = "aa"; let SP = "ss"; let TR = "tt";
  let e8 = func(n : Nat) : T.E8s { { e8s = Nat64.fromNat(n) } };
  let CF = 1_000;
  let P = { CAMP with countsFrom = CF; seats = 2; minDeposit = 100 };
  let tx = func(id : Nat, at : ?Nat, op : T.IndexOperation) : { id : Nat64; transaction : { operation : T.IndexOperation; timestamp : ?{ timestamp_nanos : Nat64 } } } {
    { id = Nat64.fromNat(id); transaction = { operation = op; timestamp = switch (at) { case (?t) ?{ timestamp_nanos = Nat64.fromNat(t) }; case null null } } };
  };
  let inn = func(from : Text, n : Nat, sp : ?Text) : T.IndexOperation { #Transfer({ to = A; fee = e8(1); from; amount = e8(n); spender = sp }) };
  let out = func(n : Nat) : T.IndexOperation { #Transfer({ to = "zz"; fee = e8(1); from = A; amount = e8(n); spender = null }) };
  // Newest first: a shield of x (block 9), one of y (8), a second of x (7), one of z (6); the
  // cut at 1,000; before it 500 in (2) and 99 + 1 out (3).
  let H = [
    tx(9, ?1_400, inn("x", 100, ?SP)), tx(8, ?1_300, inn("y", 150, ?SP)), tx(7, ?1_200, inn("x", 100, ?SP)),
    tx(6, ?1_100, inn("z", 100, ?SP)), tx(5, ?1_000, inn("w", 99, ?SP)), tx(3, ?900, out(99)), tx(2, ?800, #Mint({ to = A; amount = e8(500) })),
  ];
  let BAL = 100 + 150 + 100 + 100 + 99 - 100 + 500;
  let page = func(txs : [{ id : Nat64; transaction : { operation : T.IndexOperation; timestamp : ?{ timestamp_nanos : Nat64 } } }], bal : Nat, oldest : ?Nat) : L.IndexPage {
    { balance = Nat64.fromNat(bal); transactions = txs; oldest_tx_id = switch (oldest) { case (?o) ?Nat64.fromNat(o); case null null } };
  };
  let whole = func(params : T.CampaignParams, pages : [L.IndexPage]) : { #ok : { value : Nat; lastBlock : ?Nat64; balance : Nat; transactions : Nat; shields : [(Nat64, Nat)] }; #err : Text } {
    var f = L.openingStart;
    for (pg in pages.values()) {
      switch (L.openingPage(params, A, TR, SP, f, pg)) {
        case (#err(e)) return #err(e);
        case (#more(g)) f := g;
        case (#done(g)) return L.openingResult(params, g);
      };
    };
    #err("not done");
  };
  let r = whole(P, [page(H, BAL, ?2)]);
  check("the base is the balance at countsFrom (500 - 100), anchored at its newest block before it (3)", switch (r) { case (#ok(o)) o.value == 400 and o.lastBlock == ?3 and o.balance == BAL and o.transactions == 7; case _ false });
  check("the seats, in block order, one per payer, at most `seats`: z (6), then x's first (7); not y's (8, the seats are full), not x's second, not w's 99 at the cut itself", switch (r) { case (#ok(o)) o.shields == [(6 : Nat64, 100), (7 : Nat64, 100)]; case _ false });
  check("the same over pages of two, the cursor carried", whole(P, [page(Array.sliceToArray(H, 0, 2), BAL, ?2), page(Array.sliceToArray(H, 2, 4), BAL, ?2), page(Array.sliceToArray(H, 4, 6), BAL, ?2), page(Array.sliceToArray(H, 6, 7), BAL, ?2)]) == r);
  check("with ten seats, y's shield takes one too", switch (whole({ P with seats = 10 }, [page(H, BAL, ?2)])) { case (#ok(o)) o.shields == [(6 : Nat64, 100), (7 : Nat64, 100), (8 : Nat64, 150)]; case _ false });
  check("a transaction at exactly countsFrom counts from it (block 5 is after the cut, its 99 is not before)", switch (whole({ P with countsFrom = 1_001 }, [page(H, BAL, ?2)])) { case (#ok(o)) o.value == 499 and o.lastBlock == ?5; case _ false });
  check("no transaction before countsFrom: the base is 0, no anchor", switch (whole({ P with countsFrom = 1 }, [page(H, BAL, ?2)])) { case (#ok(o)) o.value == 0 and o.lastBlock == null; case _ false });
  check("an account with no history: base 0, balance 0, no seat", whole(P, [page([], 0, null)]) == #ok({ value = 0; lastBlock = null; balance = 0; transactions = 0; shields = [] }));
  let isErr = func(x : { #ok : Any; #err : Text }) : Bool { switch (x) { case (#err(_)) true; case _ false } };
  check("refused: a history that does not add up to the index's balance", isErr(whole(P, [page(H, BAL + 1, ?2)])));
  let refusedFor = func(x : { #ok : Any; #err : Text }, why : Text) : Bool { switch (x) { case (#err(e)) Text.contains(e, #text why); case _ false } };
  check("refused for its order: a block id repeated across pages", refusedFor(whole(P, [page(Array.sliceToArray(H, 0, 2), BAL, ?2), page(Array.sliceToArray(H, 1, 7), BAL, ?2)]), "out of order"));
  // Only the order check can refuse this one: two blocks swapped, their times equal, the sum
  // equal to the index's balance, the last one the oldest the index names.
  check("refused for its order alone: two blocks swapped, the times and the sum right", refusedFor(whole(P, [page([tx(9, ?1_400, inn("x", 100, ?SP)), tx(7, ?900, #Mint({ to = A; amount = e8(50) })), tx(8, ?900, #Mint({ to = A; amount = e8(50) }))], 200, ?8)]), "out of order"));
  check("the same three blocks in order are accepted", switch (whole(P, [page([tx(9, ?1_400, inn("x", 100, ?SP)), tx(8, ?900, #Mint({ to = A; amount = e8(50) })), tx(7, ?900, #Mint({ to = A; amount = e8(50) }))], 200, ?7)])) { case (#ok(o)) o.value == 100 and o.balance == 200; case _ false });
  check("refused: a time later than the block after it", isErr(whole(P, [page([tx(9, ?1_400, inn("x", 100, ?SP)), tx(8, ?1_500, inn("y", 150, ?SP))], 250, ?8)])));
  check("refused: a transaction with no time", isErr(whole(P, [page([tx(9, null, inn("x", 100, ?SP))], 100, ?9)])));
  check("not done: pages that stop before the oldest transaction", whole(P, [page(Array.sliceToArray(H, 0, 3), BAL, ?2)]) == #err("not done"));
  check("refused: a balance at countsFrom below zero", isErr(whole(P, [page([tx(4, ?1_100, #Mint({ to = A; amount = e8(10) })), tx(3, ?900, out(9))], 0, ?3)])));
};

// ── result ────────────────────────────────────────────────────────────────────────────
Debug.print("");
Debug.print("checks: " # Nat.toText(checks) # "   failures: " # Nat.toText(failures));
if (failures > 0) { Runtime.trap("SPLITTER LOGIC BATTERY FAILED: " # Nat.toText(failures) # " check(s)") };
Debug.print("ALL SPLITTER LOGIC CHECKS PASSED");
