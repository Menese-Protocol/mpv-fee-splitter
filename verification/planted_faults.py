#!/usr/bin/env python3
"""Planted faults for the fee splitter.

Each fault changes exactly one place in the source, by an exact, unique replacement on a
temporary copy (the tree is never modified). The copy is rebuilt, then two detectors run:
the logic battery (test/run_tests.mo) and the PocketIC mock suite. A fault passes when one of
the detectors listed for it turns RED. A fault that no listed detector catches is reported as
MASKED and makes the run fail, unless it is listed as expected-masked, with the reason.

Usage: planted_faults.py <mock-suite test binary> [fault id ...]
Needs: moc and mops on PATH, POCKET_IC_BIN, build/test/*.wasm (the mock modules).
"""
import json, os, shutil, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# id, what it breaks, file, old, new, detectors that must turn RED ("logic" or mock check ids),
# and, for a fault the tests cannot see, why.
FAULTS = [
    ("F1", "the four shares no longer add up (voters paid twice)", "src/Logic.mo",
     "{ stakers = amount - buyback - dao - voters; buyback; dao; voters };",
     "{ stakers = amount - buyback - dao; buyback; dao; voters };",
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
     "      case (#claim _) not Principal.isAnonymous(caller);",
     "      case (#claim _) true;",
     ["I1"], None),
    ("F22", "tick, bind and reconcile accepted as ingress", "src/Splitter.mo",
     "      case (#tick _ or #bind _ or #reconcile _) false;",
     "      case (#tick _ or #bind _ or #reconcile _) true;",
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
     "    get0(owed, t) + get0(queuedCredits, t) + get0(daoReserve, t) + get0(buybackReserve, t) + get0(inFlight, t);",
     "    get0(owed, t) + get0(daoReserve, t) + get0(buybackReserve, t) + get0(inFlight, t);",
     ["S4"], None),
    ("F15", "balances read while a transfer is in flight are trusted", "src/Splitter.mo",
     "    if (outstanding > 0) return null;\n    let e0 = epoch;",
     "    let e0 = epoch;",
     [], "the guard's second half (epoch unchanged and nothing outstanding after the read) still "
         "refuses every racing read; the mock ledgers answer a balance read before any transfer can "
         "interleave, so neither half can be made to matter from a test. docs/VERIFY.md section 4."),
]


def run(cmd, cwd=None, env=None, timeout=1800):
    return subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True, timeout=timeout)


def main():
    suite = sys.argv[1]
    only = set(sys.argv[2:])
    sources = run(["mops", "sources"], cwd=ROOT).stdout.split()
    rows, bad = [], 0
    for fid, what, path, old, new, detectors, masked_why in FAULTS:
        if only and fid not in only:
            continue
        tmp = tempfile.mkdtemp(prefix=f"mpv-fault-{fid}-")
        try:
            for d in ("src", "test"):
                shutil.copytree(os.path.join(ROOT, d), os.path.join(tmp, d))
            target = os.path.join(tmp, path)
            text = open(target).read()
            assert text.count(old) == 1, f"{fid}: anchor not found exactly once in {path}"
            open(target, "w").write(text.replace(old, new))
            wasm = os.path.join(tmp, "splitter.wasm")
            b = run(["moc", "-o", wasm, *sources, os.path.join(tmp, "src/Splitter.mo")], cwd=ROOT)
            if not os.path.exists(wasm):
                rows.append((fid, what, "BUILD FAILED", b.stderr[-300:])); bad += 1; continue
            red = []
            lg = run(["moc", "-r", *sources, os.path.join(tmp, "test/run_tests.mo")], cwd=ROOT)
            if "ALL SPLITTER LOGIC CHECKS PASSED" not in lg.stdout:
                red.append("logic")
            report = os.path.join(tmp, "report.json")
            env = dict(os.environ, MPV_SPLITTER_WASM=wasm, MPV_MOCKS_DIR=os.path.join(ROOT, "build/test"), MPV_REPORT_JSON=report)
            # The 40,000-neuron section runs only for the faults aimed at it.
            if not any(d.startswith("S") for d in detectors):
                env["MPV_SKIP_SCALE"] = "1"
            ms = run([suite, "--nocapture", "--test-threads=1"], cwd=tmp, env=env)
            if os.path.exists(report):
                for r in json.load(open(report)):
                    if not r["passed"]:
                        red.append(r["check"].split()[0])
            # Stopped part-way: the suite never printed its summary (a call that should have
            # succeeded trapped). Failing checks alone end with the summary and a non-zero exit.
            if ms.returncode != 0 and "\nchecks: " not in ms.stderr:
                red.append("mock-suite-panic")
            hit = [d for d in detectors if d in red] or (["mock-suite-panic"] if "mock-suite-panic" in red and detectors else [])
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
