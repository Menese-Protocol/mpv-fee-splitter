/// run_tests.mo, interpreter battery for the fee splitter's pure logic.
///
/// Runs with no replica:
///   moc -r $(mops sources) test/run_tests.mo
/// Any failed check traps, so the exit code is a hard gate.
///
/// PART 1  shares: every split of 1,771 share sets x 41 amounts adds up exactly
/// PART 2  pro-rata distribution: rounding, conservation, monotonicity, empty weights
/// PART 3  voting power: vectors from the SNS formula, properties, dissolve delay and age
/// PART 4  eligibility and voters: ballot weights, aggregation, determinism, deadlines
/// PART 5  claims: permissions, the fee floor
/// PART 6  cycles: ICP for cycles, the top-up plan, the CMC subaccount and memo
/// PART 7  buy-back: the price limit, sizing, the allowance rule, draws
/// PART 8  configuration refusals
/// PART 9  binding: the root answer, the SNS-W match
/// PART 10 periods: the step walk, scheduling, neuron-id hex

import Debug "mo:core/Debug";
import Runtime "mo:core/Runtime";
import Nat "mo:core/Nat";
import Nat8 "mo:core/Nat8";
import Nat64 "mo:core/Nat64";
import Int32 "mo:core/Int32";
import Blob "mo:core/Blob";
import Array "mo:core/Array";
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
let SPEC : T.Shares = { stakersBps = 6_500; buybackBps = 2_000; daoBps = 1_000; votersBps = 500 };
check("65/20/10/5 is accepted", L.sharesRefusal(SPEC) == null);
check("shares adding to 9,999 are refused", L.sharesRefusal({ SPEC with votersBps = 499 }) != null);
check("shares adding to 10,001 are refused", L.sharesRefusal({ SPEC with votersBps = 501 }) != null);
do {
  let s = L.split(1_000_000, SPEC);
  check("1,000,000 splits 650,000 / 200,000 / 100,000 / 50,000",
    s.stakers == 650_000 and s.buyback == 200_000 and s.dao == 100_000 and s.voters == 50_000);
  let r = L.split(99, SPEC);
  // 99*2000/10000 = 19, 99*1000/10000 = 9, 99*500/10000 = 4; stakers take 67.
  check("99 splits 67 / 19 / 9 / 4: the fixed routes round down, the stakers take the rest",
    r.stakers == 67 and r.buyback == 19 and r.dao == 9 and r.voters == 4);
  check("0 splits to nothing", L.split(0, SPEC) == { stakers = 0; buyback = 0; dao = 0; voters = 0 });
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
        let s : T.Shares = { stakersBps = (20 - a - b - c) * 500; buybackBps = a * 500; daoBps = b * 500; votersBps = c * 500 };
        sets += 1;
        if (L.sharesRefusal(s) != null) ok := false;
        for (amt in amounts.values()) {
          let r = L.split(amt, s);
          if (r.stakers + r.buyback + r.dao + r.voters != amt) ok := false;
          if (r.buyback != amt * s.buybackBps / 10_000) ok := false;
          if (r.dao != amt * s.daoBps / 10_000) ok := false;
          if (r.voters != amt * s.votersBps / 10_000) ok := false;
          let floorStakers = amt * s.stakersBps / 10_000;
          if (r.stakers < floorStakers or r.stakers > floorStakers + 3) ok := false;
        };
        c += 1;
      };
      b += 1;
    };
    a += 1;
  };
  check("1,771 share sets in 5% steps", sets == 1_771);
  check("every split adds up exactly, fixed routes floored, stakers within 3 of their floor", ok);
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

// ── result ────────────────────────────────────────────────────────────────────────────
Debug.print("");
Debug.print("checks: " # Nat.toText(checks) # "   failures: " # Nat.toText(failures));
if (failures > 0) { Runtime.trap("SPLITTER LOGIC BATTERY FAILED: " # Nat.toText(failures) # " check(s)") };
Debug.print("ALL SPLITTER LOGIC CHECKS PASSED");
