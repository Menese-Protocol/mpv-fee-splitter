#!/usr/bin/env python3
"""Planted faults for the fee splitter.

Each fault changes exactly one place in the source, by an exact, unique replacement on a
temporary copy (the tree is never modified). The copy is rebuilt, then two detectors run:
the logic battery (test/run_tests.mo) and the PocketIC mock suite. A fault passes when one of
the detectors listed for it turns RED. A fault that no listed detector catches is reported as
MASKED and makes the run fail, unless it is listed as expected-masked, with the reason.

Usage: planted_faults.py <mock-suite test binary> [fault id ...]
Needs: moc and mops on PATH, POCKET_IC_BIN, build/test/*.wasm (the mock modules), and
MPV_BASE_WASM (the first installed module, daccbe9b…, for the upgrade checks). A control run
of the clean tree goes first and must be green on both detectors.
"""
import json, os, shutil, signal, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# id, what it breaks, file, old, new, detectors that must turn RED ("logic" or mock check ids),
# and, for a fault the tests cannot see, why.
FAULTS = [
    ("F1", "the shares no longer add up (voters paid twice)", "src/Logic.mo",
     "{ stakers = amount - buyback - dao - voters - shielded; buyback; dao; voters; shielded };",
     "{ stakers = amount - buyback - dao - shielded; buyback; dao; voters; shielded };",
     ["logic", "P9"], None),
    ("F2", "a neuron one second short of the voting minimum is paid as a staker", "src/Logic.mo",
     "dissolveDelaySeconds >= minimumToVote;", "dissolveDelaySeconds + 1 >= minimumToVote;",
     ["logic", "P10", "P15"], None),
    ("F3", "neurons that did not vote share the voters' part", "src/Logic.mo",
     "if (w > 0) ?(id, w) else null;", "?(id, Nat64.toNat(b.voting_power));",
     ["logic", "P11", "P27"], None),
    ("F4", "a Vote-only hotkey may claim", "src/Logic.mo",
     "if (t == PERMISSION_DISBURSE or t == PERMISSION_DISBURSE_MATURITY) return true;",
     "if (t == PERMISSION_DISBURSE or t == PERMISSION_DISBURSE_MATURITY or t == 4) return true;",
     ["logic", "C1"], None),
    ("F5", "binds while NNS Root is still a co-controller (during the swap)", "src/Logic.mo",
     "if (controllers.size() == 1) ?controllers[0] else null;",
     "if (controllers.size() >= 1) ?controllers[controllers.size() - 1] else null;",
     ["logic", "B4"], None),
    ("F6", "binds to a root NNS SNS-W does not list", "src/Splitter.mo",
     "if (L.deployedByNns(b, deployed.instances)) {", "if (true) {",
     ["B5"], None),
    ("F7", "DAO methods callable by anyone once bound", "src/Splitter.mo",
     'case (?b) if (not Principal.equal(caller, b.governance)) Runtime.trap("only SNS governance may call this");',
     "case (?_) {};",
     ["D1", "C9e", "H4"], None),
    ("F8", "a buy books two fees, not three", "src/Logic.mo",
     "public let BUY_FEES : Nat = 3;", "public let BUY_FEES : Nat = 2;",
     ["logic"], None),
    ("F9", "a zero allowance read after expiry is taken as spent", "src/Logic.mo",
     "if (Nat64.toNat(readAt) + Nat64.toNat(marginNs) >= Nat64.toNat(expiresAt)) {", "if (false) {",
     ["logic"], None),
    ("F10", "a live allowance is not revoked: the refund is booked while the pool can still pull", "src/Splitter.mo",
     "case (#Revoke(left)) buy := ?{ cur with stage = #Revoke({ left; at = nowNs() }); attempts = 0 };",
     "case (#Revoke(left)) { finishBuy(cur, L.takenAfterRevoke(cur.size + cur.approveFee, left), true, 0) };",
     ["Y7b", "Y7c"], None),
    ("F11a", "the books ignore transfers whose outcome is not yet known", "src/Splitter.mo",
     "if (Principal.equal(o.token, t) and (o.attempts > 0 or o.ambiguous)) u += o.booked;",
     "if (false) u += o.booked;",
     ["C7u", "K2a"], None),
    ("F11b", "the books ignore the buy in progress", "src/Splitter.mo",
     "switch (buy) { case (?b) if (Principal.equal(t, icpLedger)) u += b.booked; case null {} };",
     "",
     ["K7"], None),
    ("F12", "a finished buy returns its whole booking, fees included", "src/Splitter.mo",
     "      add(buybackReserve, icpLedger, b.booked - spent);\n", "      add(buybackReserve, icpLedger, b.booked);\n",
     ["Y4", "Y7", "Y9"], None),
    ("F13", "a held buy is closed while the pool's allowance is live", "src/Splitter.mo",
     'if (a.allowance > 0) Runtime.trap("the pool\'s allowance is still live: the buy is not held");', "",
     ["H5"], None),
    ("F14", "top-ups carry the wrong memo (the CMC refunds them)", "src/Logic.mo",
     "public let MEMO_TOP_UP : Nat64 = 0x50555054;", "public let MEMO_TOP_UP : Nat64 = 0x50555055;",
     ["logic"], None),
    ("F16", "a ledger is added whatever token it holds", "src/Splitter.mo",
     "      case (?t) if (Principal.equal(t, l.token)) null else ?(",
     "      case (?t) if (true) null else ?(",
     ["D10", "D11"], None),
    ("F17", "a get_proposal reject is not treated as unreadable", "src/Splitter.mo",
     "let answer = try { (await gov.get_proposal({ proposal_id = ?{ id } })).result } catch (_) { null };",
     "let answer = (await gov.get_proposal({ proposal_id = ?{ id } })).result;",
     ["R2", "R3"], None),
    ("F18", "a claim may pay the splitter itself", "src/Splitter.mo",
     'if (Principal.equal(args.to.owner, self())) return #err("cannot pay the splitter itself");', "",
     ["C6b"], None),
    ("F19", "neurons the holder canister controls are counted as stakers", "src/Splitter.mo",
     "            if (L.heldBy(n.permissions, holderCanister)) {",
     "            if (false) {",
     ["X1", "X2", "X4", "X5"], None),
    ("F20", "votes cast by neurons the holder canister controls share the voters' part", "src/Splitter.mo",
     "let voterWeights = L.withoutIds(L.voterWeights(Array.map<(Nat64, T.BallotRecord), [(Text, Nat)]>(ready, func((_, r)) { r.votes })), held);",
     "let voterWeights = L.voterWeights(Array.map<(Nat64, T.BallotRecord), [(Text, Nat)]>(ready, func((_, r)) { r.votes }));",
     ["X3", "X4", "X5"], None),
    ("F21", "an anonymous ingress claim is accepted by inspect", "src/Splitter.mo",
     "      case (#claim _ or #campaign_join _ or #campaign_claim_deposit _) not Principal.isAnonymous(caller);",
     "      case (#claim _ or #campaign_join _ or #campaign_claim_deposit _) true;",
     ["I1", "CE6"], None),
    ("F22", "tick, bind and reconcile accepted as ingress", "src/Splitter.mo",
     "      case (#tick _ or #bind _ or #reconcile _ or #campaign_books _) false;",
     "      case (#tick _ or #bind _ or #reconcile _ or #campaign_books _) true;",
     ["I3"], None),
    ("F23", "a top-up not answered finally is dropped at the next period", "src/Splitter.mo",
     "      if (t.final) null else ?{ t with result = null; notifyAttempts = 0 };",
     "      null;",
     ["N3", "N5"], None),
    ("F24", "the share-out writes every credit in one message", "src/Splitter.mo",
     "    let stop = Nat.min(recordQueue.size(), recordNext + CREDITS_PER_TICK);",
     "    let stop = recordQueue.size();",
     ["S2", "S4"], None),
    ("F25", "credits queued for writing are not counted in the books", "src/Splitter.mo",
     "    get0(owed, t) + get0(queuedCredits, t) + get0(daoReserve, t) + get0(buybackReserve, t) + get0(shieldedReserve, t) + get0(inFlight, t);",
     "    get0(owed, t) + get0(daoReserve, t) + get0(buybackReserve, t) + get0(shieldedReserve, t) + get0(inFlight, t);",
     ["S4"], None),
    # ── the private holders' share ──────────────────────────────────────────────────
    ("F26", "the private holders' share is not split out (the stakers take it)", "src/Logic.mo",
     "let shielded = amount * s.shieldedBps / BPS;", "let shielded = 0;",
     ["logic", "PH11"], None),
    ("F27", "a yield payment leaves the private holders' reserve untouched", "src/Splitter.mo",
     "            sub(shieldedReserve, t, y);\n            book(ykey, #Yield, t, to, y - tf, tf);",
     "            book(ykey, #Yield, t, to, y - tf, tf);",
     ["PH13", "K-PH1"], None),
    ("F28", "a yield destination is accepted without the pool naming it", "src/Splitter.mo",
     'if (not same) return ?"the shielded ledger names another account as its yield account";',
     "ignore same;",
     ["PH5", "PH8"], None),
    ("F29", "a token other than ICP may be paid to the SNS treasury", "src/Splitter.mo",
     'if (not Principal.equal(y.token, icpLedger)) return ?"only ICP may be paid to the SNS treasury";',
     "",
     ["PH3"], None),
    ("F42", "the private holders' reserve is left out of the books", "src/Splitter.mo",
     "get0(buybackReserve, t) + get0(shieldedReserve, t) + get0(inFlight, t);",
     "get0(buybackReserve, t) + get0(inFlight, t);",
     ["K-PH1", "K-PH2"], None),
    # ── the deposit campaign ────────────────────────────────────────────────────────
    # ── the deposit campaign ───────────────────────────────────────────────────────
    ("F30", "the campaign opens without its budget", "src/Splitter.mo",
     "    if (bal < need) return #err(", "    if (false) return #err(",
     ["CA1"], None),
    # The qualifying time is held in two places (the tick drives no qualifying seat before its
    # time, and the seat's own step checks again), so the fault removes both.
    # The seat has two waits: the clock, and the history reaching the seat's end. The history
    # never runs ahead of the clock (it stops 1 ns before the index's newest block), so the
    # clock's wait alone cannot be seen; F31 removes both, F52 the history's alone.
    ("F31", "the qualifying period is not waited out", "src/Splitter.mo",
     ["      case (#Qualifying) {\n        if (Time.now() < x.qualifiesAt) return;\n        // Judged only once the pool account's history has been gone through to the seat's end.\n        if (c.history.through < x.qualifiesAt) return;",
      "case (#Qualifying or #Unclaimed) Time.now() >= x.qualifiesAt;"],
     ["      case (#Qualifying) {", "case (#Qualifying or #Unclaimed) true;"],
     ["CA17"], None),
    ("F32", "a refund sends the whole balance, leaving nothing for its fee", "src/Splitter.mo",
     "if (rf.amount + fee == bal) rf else ({ tx = freshTx(); amount = bal - fee });\n          case null ({ tx = freshTx(); amount = bal - fee });",
     "if (rf.amount == bal) rf else ({ tx = freshTx(); amount = bal });\n          case null ({ tx = freshTx(); amount = bal });",
     ["CA8", "CA10", "CA19"], None),
    ("F33", "a note the verifier refused is retried forever, never refunded", "src/Logic.mo",
     "if (outcome == verifier and not notDecided) return #Refused;", "if (false) return #Refused;",
     ["logic", "CA8"], None),
    ("F34", "a pending shield is never resumed", "src/Splitter.mo",
     "      if (waiting) {\n        let r = await pool.resume_shield();", "      if (false) {\n        let r = await pool.resume_shield();",
     ["CA8", "CA23"], None),
    ("F35", "the budget goes back while the window is still open", "src/Splitter.mo",
     "if (windowOpen(c) or toBeFunded() > 0 or charging()) return;", "if (toBeFunded() > 0 or charging()) return;",
     ["CA24a"], None),
    ("F36", "one principal may take two seats", "src/Logic.mo",
     'if (j.hasSeat) return ?"this principal already holds a seat";', "",
     ["logic", "CA16"], None),
    ("F37", "seats can be taken after the window closes", "src/Logic.mo",
     'if (j.now >= j.closesAt) return ?"the campaign window has closed";', "",
     ["logic", "CA27", "CW7"], None),
    ("F38", "a funding transfer whose reply was lost is sent again as a new transfer", "src/Splitter.mo",
     "          case null again(false);\n        };\n      };\n      case (#ApprovingBonus)",
     "          case null again(true);\n        };\n      };\n      case (#ApprovingBonus)",
     # A second funding stays in the seat's subaccount (CA20), and a later seat then finds the
     # budget short (CA18).
     ["CA18", "CA20"], None),
    ("F39", "a pull too old to ask is taken as not landed without reading the seat's balance", "src/Splitter.mo",
     "if ((await* seatBalance(i)) >= amount) landed() else setSeat(", "if (false) landed() else setSeat(",
     ["CW3"], None),
    # ── the campaign floor ─────────────────────────────────────────────────────────
    ("F43", "the floor is gone through but never compared", "src/Logic.mo",
     "      if (r.value < floor) {", "      if (false) {",
     ["logic", "CF2", "CF4", "CF7", "CH8"], None),
    ("F44", "a seat that went below the floor is paid anyway", "src/Splitter.mo",
     "        switch (x.breach) {", "        switch (null : ?T.FloorReading) {",
     ["CF4", "CF7"], None),
    ("F45", "a seat keeps counting in the floor after its end", "src/Logic.mo",
     "func(w) { w.from <= t and t < w.until }", "func(w) { w.from <= t }",
     ["logic", "CF5", "CF6"], None),
    ("F46", "the floor leaves out the pool's value at the opening", "src/Logic.mo",
     "    openValue + qualifyingDeposits * floorBps / 10_000;", "    qualifyingDeposits * floorBps / 10_000;",
     ["logic", "CF1"], None),
    ("F47", "a refused deposit note is refunded without the charge", "src/Splitter.mo",
     "if (deposit and c.params.refusedNoteCharge > 0) setSeat({ y with stage = #Charging(why) })",
     "if (false) setSeat({ y with stage = #Charging(why) })",
     ["CA10", "CA11", "CA26"], None),
    ("F48", "a refund before the deposit reached the pool leaves the principal bound to its seat", "src/Splitter.mo",
     "        case (?k) if (k == y.index) Map.remove(seatOf, Principal.compare, y.owner.owner);",
     "        case (?k) ignore k;",
     ["CA14"], None),
    ("F49", "a shield to a pool that charges is sent without the cycles", "src/Splitter.mo",
     "let r = await (with cycles = price) pool.shield({", "let r = await (with cycles = 0) pool.shield({",
     ["CA8", "CA13"], None),
    ("F50", "a pool may charge any price for a proof check", "src/Splitter.mo",
     "        if (price > MAX_PROOF_PRICE) throw Error.reject(", "        if (false) throw Error.reject(",
     ["CW1"], None),
    # ── the floor's history (the pool account's transactions from the ICP index) ────
    ("F51", "a fee sweep counts as a holder's withdrawal", "src/Logic.mo",
     "    { raw; counted = if sweep 0 else raw };", "    { raw; counted = raw };",
     ["logic", "CH7"], None),
    ("F52", "a seat is judged before the history reaches its end", "src/Splitter.mo",
     "        // Judged only once the pool account's history has been gone through to the seat's end.\n        if (c.history.through < x.qualifiesAt) return;", "",
     ["CH3"], None),
    ("F53", "the transactions are not checked against the index's balance", "src/Splitter.mo",
     "    if (sum != balance) {", "    if (false) {",
     ["CH4", "CH5"], None),
    ("F54", "a seat is not judged at the moment it starts to count", "src/Logic.mo",
     "        judge(starts[j].from, null);", "        ignore starts[j];",
     ["logic"], None),
    ("F55", "the opening takes any account as the pool's", "src/Splitter.mo",
     "    if (held < custody.pool_custody_at_rest or held == 0) {", "    if (false) {",
     ["CH1"], None),
    ("F56", "the opening takes an index of any ledger", "src/Splitter.mo",
     "    if (not Principal.equal(served, icpLedger)) return #err(", "    if (false) return #err(",
     ["CH1"], None),
    ("F57", "the floor's base is the account's balance now, not at the moment the campaign counts from", "src/Splitter.mo",
     "      case (#ok(o)) #ok({ value = o.value; lastBlock = o.lastBlock;", "      case (#ok(o)) #ok({ value = o.balance; lastBlock = o.lastBlock;",
     ["CE3"], None),
    # ── shields made before the opening (revision 2) ──────────────────────────────
    ("F58", "a transfer in that the pool did not pull (no note made) takes a seat", "src/Logic.mo",
     "        if (t.spender != ?spender) return null;\n", "",
     ["logic", "CE1", "CE4"], None),
    ("F59", "a shield one e8s short of the minimum takes a seat", "src/Logic.mo",
     "        if (amount < minDeposit) null else ?{ from = t.from; amount };", "        if (amount + 1 < minDeposit) null else ?{ from = t.from; amount };",
     ["logic", "CE1", "CE4"], None),
    ("F60", "anyone may claim a seat taken by an earlier shield", "src/Logic.mo",
     "    if (c.callerAccount != seat.paidFrom) return ?\"that shield was not paid from the caller's account\";\n", "",
     ["logic", "CE6"], None),
    ("F61", "one payer's shields take several seats (in the validator's preview)", "src/Logic.mo",
     "      if (taken.size() < p.seats and Array.find<Text>(payers, func(x) { x == from }) == null) {", "      if (taken.size() < p.seats) {",
     ["logic", "CE1"], None),
    ("F62", "the deposits of joins after the opening take seats of their own", "src/Splitter.mo",
     " and x.at < c0.openedAt) reserveSeat(c0.params, x);", ") reserveSeat(c0.params, x);",
     ["CE11"], None),
    ("F63", "joins are taken before the history reaches the opening", "src/Logic.mo",
     "    if (not j.historyReady) return ?\"the campaign is still going through the pool's history from the moment it counts from; try again shortly\";\n", "",
     ["logic", "CE2"], None),
    # Two guards keep an unclaimed seat waiting: the seat loop steps it only once its qualifying
    # time is over, and its stage waits again for the history. Removing the second alone changes
    # nothing anyone can see (the seat can no longer be claimed then, and forfeits either way), so
    # the fault removes both.
    ("F64", "an unclaimed seat is forfeited without waiting for its qualifying time", "src/Splitter.mo",
     ["case (#Qualifying or #Unclaimed) Time.now() >= x.qualifiesAt; case _ true };",
      "      case (#Unclaimed) {\n        if (Time.now() < x.qualifiesAt) return;\n        if (c.history.through < x.qualifiesAt) return;"],
     ["case (#Qualifying) Time.now() >= x.qualifiesAt; case (#Unclaimed) true; case _ true };",
      "      case (#Unclaimed) {"],
     ["CE12"], None),
    ("F65", "a transaction at exactly the moment counted from is put before it", "src/Logic.mo",
     "      if (at < p.countsFrom) {", "      if (at <= p.countsFrom) {",
     ["logic"], None),
    ("F66", "the opening's history is not checked against the index's balance", "src/Logic.mo",
     "    if (f.total != bal) return #err(", "    if (false) return #err(",
     ["logic"], None),
    ("F67", "the opening's history is not checked for block order", "src/Logic.mo",
     "      switch (f.cursor) { case (?b) if (tx.id >= b) return #err(", "      switch (f.cursor) { case (?b) if (false) return #err(",
     ["logic"], None),
    ("F68", "a seat taken by an earlier shield counts only after the join delay", "src/Splitter.mo",
     "    let delay = if (x.earlier != null) 0 else COUNT_DELAY_SECONDS * NS;", "    let delay = COUNT_DELAY_SECONDS * NS;",
     ["CE5"], None),
    ("F69", "a seat may be claimed after its qualifying time", "src/Logic.mo",
     "    if (c.now >= seat.qualifiesAt) return ?\"that seat's qualifying time is over\";\n", "",
     ["logic"], None),
    # ── the upgrade from the first module ──────────────────────────────────────────
    ("F40", "the migration gives the private holders a share the DAO never voted", "src/Migration.mo",
     "{ c with shares = { c.shares with shieldedBps = 0 } };", "{ c with shares = { c.shares with shieldedBps = 1 } };",
     ["UF6"], None),
    ("F41", "the migration loses the purpose of a transfer in flight", "src/Migration.mo",
     "      case (#Treasury) #Treasury;", "      case (#Treasury) #Reserve({ kind = #Dao });",
     ["UF7", "UF8"], None),
    ("F15", "balances read while a transfer is in flight are trusted", "src/Splitter.mo",
     "    if (outstanding > 0) return null;\n    let e0 = epoch;",
     "    let e0 = epoch;",
     [], "the guard's second half (epoch unchanged and nothing outstanding after the read) still "
         "refuses every racing read; the mock ledgers answer a balance read before any transfer can "
         "interleave, so neither half can be made to matter from a test. docs/VERIFY.md section 4."),
]


def run(cmd, cwd=None, env=None, timeout=1800):
    return subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True, timeout=timeout)


class Done:
    def __init__(self, returncode, stdout):
        self.returncode, self.stdout, self.stderr = returncode, stdout, ""


def run_suite(cmd, cwd, env, timeout=1800):
    """Run the mock suite in its own process group, its output to a file, and wait for the
    suite itself. A suite that fails part-way can leave its PocketIC server running, and the
    server holds any inherited pipe open; the whole group is stopped once the suite exits."""
    log = os.path.join(cwd, "suite.log")
    with open(log, "w") as out:
        p = subprocess.Popen(cmd, cwd=cwd, env=env, stdout=out, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, start_new_session=True)
        try:
            rc = p.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            rc = -9
        finally:
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
    with open(log, errors="replace") as f:
        return Done(rc, f.read())


def main():
    suite = sys.argv[1]
    only = set(sys.argv[2:])
    sources = run(["mops", "sources"], cwd=ROOT).stdout.split()
    rows, bad = [], 0
    # The upgrade checks need the first installed module (MPV_BASE_WASM, daccbe9b…) and the
    # module that follows this one (built here from the clean tree). Without them the suite
    # stops part-way, which would read as every fault caught.
    if not os.path.exists(os.environ.get("MPV_BASE_WASM", "")):
        sys.exit("MPV_BASE_WASM must name the first installed module (daccbe9b…)")
    work = tempfile.mkdtemp(prefix="mpv-faults-")
    next_wasm = os.path.join(work, "next.wasm")
    nb = run([os.path.join(ROOT, "verification/next_module.sh"), next_wasm], cwd=ROOT)
    if not os.path.exists(next_wasm):
        sys.exit("could not build the next module: " + nb.stderr[-400:])
    # Control: the clean tree must be green on both detectors, or no RED below means anything.
    FAULTS.insert(0, ("F0", "control: the clean tree", "src/Splitter.mo", "persistent actor class Splitter", "persistent actor class Splitter", [], None))
    for fid, what, path, old, new, detectors, masked_why in FAULTS:
        # The control runs whatever faults are named: without it a RED below means nothing.
        if only and fid not in only and fid != "F0":
            continue
        tmp = tempfile.mkdtemp(prefix=f"mpv-fault-{fid}-")
        try:
            for d in ("src", "test"):
                shutil.copytree(os.path.join(ROOT, d), os.path.join(tmp, d))
            shutil.copytree(os.path.join(ROOT, "verification"), os.path.join(tmp, "verification"))
            target = os.path.join(tmp, path)
            text = open(target).read()
            # A fault is one edit, or several edits in the same file planted together.
            for o, n in (zip(old, new) if isinstance(old, list) else [(old, new)]):
                assert text.count(o) == 1, f"{fid}: anchor not found exactly once in {path}"
                text = text.replace(o, n)
            open(target, "w").write(text)
            wasm = os.path.join(tmp, "splitter.wasm")
            b = run(["moc", "-o", wasm, *sources, os.path.join(tmp, "src/Splitter.mo")], cwd=ROOT)
            if not os.path.exists(wasm):
                rows.append((fid, what, "BUILD FAILED", b.stderr[-300:])); bad += 1
                print(f"{fid:4} BUILD FAILED: {b.stderr[-200:]}", flush=True)
                continue
            red = []
            lg = run(["moc", "-r", *sources, os.path.join(tmp, "test/run_tests.mo")], cwd=ROOT)
            if "ALL SPLITTER LOGIC CHECKS PASSED" not in lg.stdout:
                red.append("logic")
            report = os.path.join(tmp, "report.json")
            env = dict(os.environ, MPV_SPLITTER_WASM=wasm, MPV_NEXT_WASM=next_wasm, MPV_MOCKS_DIR=os.path.join(ROOT, "build/test"), MPV_REPORT_JSON=report)
            # The 40,000-neuron section runs only for the faults aimed at it.
            if not any(d.startswith("S") for d in detectors):
                env["MPV_SKIP_SCALE"] = "1"
            ms = run_suite([suite, "--nocapture", "--test-threads=1"], cwd=tmp, env=env)
            if os.path.exists(report):
                for r in json.load(open(report)):
                    if not r["passed"]:
                        red.append(r["check"].split()[0])
            # Stopped part-way: the suite never printed its summary (a call that should have
            # succeeded trapped). Failing checks alone end with the summary and a non-zero exit.
            if ms.returncode != 0 and "\nchecks: " not in ms.stdout:
                red.append("mock-suite-panic")
            hit = [d for d in detectors if d in red] or (["mock-suite-panic"] if "mock-suite-panic" in red and detectors else [])
            if fid == "F0":
                verdict = "GREEN (control)" if not red else "CONTROL RED"
                rows.append((fid, what, verdict, ", ".join(red[:12])))
                print(f"{fid:4} {verdict:90}  all red: {', '.join(red[:12])}", flush=True)
                if red:
                    sys.exit("the clean tree is not green: " + ", ".join(red[:20]))
                continue
            if masked_why is not None and not red:
                verdict = "MASKED (expected): " + masked_why
            elif hit:
                verdict = "RED: " + ", ".join(hit)
            else:
                verdict = "MASKED"; bad += 1
            rows.append((fid, what, verdict, ", ".join(red[:12])))
            print(f"{fid:4} {verdict[:90]:90}  all red: {', '.join(red[:12])}", flush=True)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
    out = os.environ.get("PLANTED_REPORT_JSON")
    if out:
        json.dump([{"fault": f, "breaks": w, "verdict": v, "red": r} for f, w, v, r in rows], open(out, "w"), indent=1)
    print(f"\nplanted faults: {len(rows)}   not caught: {bad}")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
