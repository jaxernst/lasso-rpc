#!/usr/bin/env python3
"""Scores the old-block routing comparison from the harness's raw JSON lines.

Usage: score.py DIR       print counts, the pass-bar verdicts and the practice evidence
       score.py --self-test check the scorer against hand-computed answers
"""

import json
import math
import os
import sys
import tempfile
from collections import defaultdict

ARMS = ["a", "b", "b_prime", "c"]
LABEL = {"a": "A", "b": "B", "b_prime": "B'", "c": "C"}
RESOURCES = ["logs", "state"]
CALL_RATIO = 0.85


def load(path):
    rows = []
    if not os.path.exists(path):
        return rows
    with open(path) as handle:
        for line in handle:
            line = line.strip()
            if not line:
                continue
            try:
                rows.append(json.loads(line))
            except json.JSONDecodeError:
                pass  # a run killed mid-write leaves a partial last line
    return rows


def new_metrics():
    return {
        "requests": 0,
        "correct": 0,
        "wrong": 0,
        "client_error": 0,
        "calls_all": 0,
        "calls_client": 0,
        "calls_system": 0,
        "calls_head": 0,
        "by_resource": {
            r: {"requests": 0, "correct": 0, "wrong": 0, "client_error": 0, "calls_client": 0}
            for r in RESOURCES
        },
    }


RESOURCE_OF = {"eth_getLogs": "logs", "eth_call": "state"}


def aggregate(data_dir):
    events = load(os.path.join(data_dir, "events.jsonl"))
    requests = load(os.path.join(data_dir, "requests.jsonl"))
    calls = load(os.path.join(data_dir, "calls.jsonl"))

    runs = {e["run_id"]: e for e in events if e.get("type") == "run"}
    starts = {e["run_id"]: e["t0_ms"] for e in events if e.get("type") == "run_start"}
    ends = {e["run_id"]: e["end_ms"] for e in events if e.get("type") == "run_end"}
    crashes = [e for e in events if e.get("type") == "run_crash"]

    # A crashed run is rerun once with the same seed; the rerun is the scored one.
    chosen = {}
    for run_id, run in runs.items():
        key = (run["seed"], run["topology"], run["mode"], run["arm"])
        if run.get("rerun") or key not in chosen:
            chosen[key] = run_id

    metrics = defaultdict(new_metrics)
    last_seen = defaultdict(int)
    for r in requests:
        m = metrics[r["run_id"]]
        verdict = r["verdict"]
        m["requests"] += 1
        m[verdict] += 1
        res = m["by_resource"][r["resource"]]
        res["requests"] += 1
        res[verdict] += 1
        last_seen[r["run_id"]] = max(last_seen[r["run_id"]], r["started_ms"] + r["latency_ms"])

    for c in calls:
        attribution = c["attribution"]
        if attribution == "probe":
            continue
        m = metrics[c["run_id"]]
        if attribution == "client":
            m["calls_client"] += 1
            m["calls_all"] += 1
            resource = RESOURCE_OF.get(c["method"])
            if resource:
                m["by_resource"][resource]["calls_client"] += 1
            continue
        # System calls count only while the run's workload ran, so setup time spent waiting for
        # other runs never charges an arm.
        start = starts.get(c["run_id"])
        end = ends.get(c["run_id"], last_seen.get(c["run_id"]))
        if start is None or c["at_ms"] < start or (end is not None and c["at_ms"] > end):
            continue
        m["calls_system"] += 1
        m["calls_all"] += 1
        if c["method"] == "eth_blockNumber":
            m["calls_head"] += 1

    return {
        "events": events,
        "requests": requests,
        "calls": calls,
        "runs": runs,
        "chosen": chosen,
        "metrics": metrics,
        "crashes": crashes,
        "ends": ends,
    }


def margin(requests):
    return max(5, math.ceil(0.01 * requests))


def compare(x, y, requests):
    """Whether arm x clears the pass bar against arm y, and each failed clause with its slippage."""
    failed = []
    if x["wrong"] > y["wrong"]:
        failed.append({"clause": "no more wrong answers", "slippage": x["wrong"] - y["wrong"]})
    if x["client_error"] > y["client_error"]:
        failed.append(
            {
                "clause": "no more client errors",
                "slippage": x["client_error"] - y["client_error"],
            }
        )
    need = margin(requests)
    for basis in ("all", "client"):
        cx, cy = x["calls_" + basis], y["calls_" + basis]
        gain = x["correct"] >= y["correct"] + need and cx <= cy
        saving = x["correct"] >= y["correct"] and cx <= CALL_RATIO * cy
        if not (gain or saving):
            failed.append(
                {
                    "clause": "correct-or-calls on %s calls" % basis,
                    "slippage": {
                        "more_correct_route": {
                            "correct_short": max(0, y["correct"] + need - x["correct"]),
                            "calls_over": max(0, cx - cy),
                        },
                        "fewer_calls_route": {
                            "correct_short": max(0, y["correct"] - x["correct"]),
                            "calls_over": round(max(0.0, cx - CALL_RATIO * cy), 2),
                            "call_ratio": round(cx / cy, 4) if cy else None,
                        },
                    },
                }
            )
    return (not failed, failed)


def cell_name(topology, mode):
    return "%s %s" % ({"t_many": "T-many", "t_few": "T-few"}.get(topology, topology), mode)


def report(data_dir, out=sys.stdout):
    agg = aggregate(data_dir)
    runs, chosen, metrics = agg["runs"], agg["chosen"], agg["metrics"]
    write = lambda s="": print(s, file=out)

    leak_path = os.path.join(data_dir, "leak_check.json")
    leak = json.load(open(leak_path)) if os.path.exists(leak_path) else None
    verified = bool(leak and leak.get("ok"))

    write("== Isolation ==")
    if leak is None:
        write("LEAK CHECK DID NOT RUN: the counts below are unverified and no verdict is given.")
    elif not verified:
        write("LEAK CHECK FAILED: %d violations. No verdict is given." % leak["violation_count"])
        for v in leak["violations"][:20]:
            write("  %s" % json.dumps(v))
    else:
        write(
            "ok: %d runs, %d providers, %d distinct instances, %d distinct learning subjects, "
            "%d telemetry identities, 0 violations"
            % (
                leak["runs"],
                leak["providers"],
                leak["distinct_instances"],
                leak["distinct_subjects"],
                leak["telemetry_identities"],
            )
        )
        for check in leak["checks"]:
            write("  checked: " + check)

    selftests = [e for e in agg["events"] if e.get("type") == "selftest"]
    failed_selftests = [e for e in selftests if not e["ok"]]
    write()
    write("== Harness self-test ==")
    write("%d checks, %d failed" % (len(selftests), len(failed_selftests)))
    for e in failed_selftests:
        write("  FAILED %s: got %s, expected %s" % (e["name"], e["actual"], e["expected"]))

    if agg["crashes"]:
        write()
        write("== Crashes ==")
        for e in agg["crashes"]:
            write("  %s: %s" % (e["run_id"], e["reason"].splitlines()[0] if e["reason"] else ""))

    pairs = sorted({(k[0], k[1], k[2]) for k in chosen})
    verdicts = []
    totals = {arm: new_metrics() for arm in ARMS}
    write()
    write("== Per (seed, cell) ==")
    for seed, topology, mode in pairs:
        arm_metrics = {}
        for arm in ARMS:
            run_id = chosen.get((seed, topology, mode, arm))
            if run_id:
                arm_metrics[arm] = metrics[run_id]
        expected = max((runs[chosen[(seed, topology, mode, a)]]["request_count"]
                        for a in arm_metrics), default=0)
        write()
        write("seed %s, %s (%d requests per arm)" % (seed, cell_name(topology, mode), expected))
        write("  arm   served  correct  wrong  client_err  calls_all  calls_client  "
              "(system  head_polls)")
        for arm in ARMS:
            m = arm_metrics.get(arm)
            if m is None:
                write("  %-4s  missing" % LABEL[arm])
                continue
            write(
                "  %-4s  %6d  %7d  %5d  %10d  %9d  %12d  (%6d  %10d)"
                % (
                    LABEL[arm],
                    m["requests"],
                    m["correct"],
                    m["wrong"],
                    m["client_error"],
                    m["calls_all"],
                    m["calls_client"],
                    m["calls_system"],
                    m["calls_head"],
                )
            )
            add_totals(totals[arm], m)
        complete = all(
            a in arm_metrics and arm_metrics[a]["requests"] == expected for a in ARMS
        )
        if not complete:
            write("  INCOMPLETE: some arm did not serve the whole list; no verdict for this pair.")
            verdicts.append(((seed, topology, mode), None))
            continue
        for x, y, scored in (("c", "b_prime", True), ("a", "c", False)):
            passed, failed = compare(arm_metrics[x], arm_metrics[y], expected)
            title = "%s vs %s%s" % (LABEL[x], LABEL[y], "" if scored else " (reported, no bar)")
            write("  %s: %s" % (title, "PASS" if passed else "FAIL"))
            for f in failed:
                write("    failed: %s, slippage %s" % (f["clause"], json.dumps(f["slippage"])))
            if scored:
                verdicts.append(((seed, topology, mode), passed))
        b, bp = arm_metrics["b"], arm_metrics["b_prime"]
        write(
            "  B vs B' (empty-list blind spot): correct %+d, wrong %+d, client errors %+d, "
            "client calls %+d"
            % (
                b["correct"] - bp["correct"],
                b["wrong"] - bp["wrong"],
                b["client_error"] - bp["client_error"],
                b["calls_client"] - bp["calls_client"],
            )
        )

    write()
    write("== Totals per resource ==")
    write("  arm   resource  served  correct  wrong  client_err  calls_client")
    for arm in ARMS:
        for resource in RESOURCES:
            r = totals[arm]["by_resource"][resource]
            write(
                "  %-4s  %-8s  %6d  %7d  %5d  %10d  %12d"
                % (LABEL[arm], resource, r["requests"], r["correct"], r["wrong"],
                   r["client_error"], r["calls_client"])
            )
        t = totals[arm]
        write(
            "  %-4s  all       %6d  %7d  %5d  %10d  %12d  (all calls %d)"
            % (LABEL[arm], t["requests"], t["correct"], t["wrong"], t["client_error"],
               t["calls_client"], t["calls_all"])
        )

    write()
    write("== Verdict: C against B' ==")
    if not verified:
        write("none: the isolation check did not pass")
    elif any(v is None for _, v in verdicts):
        write("none: some pair is incomplete")
    else:
        passes = sum(1 for _, v in verdicts if v)
        write("%d of %d pairs pass" % (passes, len(verdicts)))
        if verdicts and passes == len(verdicts):
            write("C earns \"feed the record into routing\"")
        else:
            write("C does not earn it; the fix is B'")

    practice_evidence(agg, write)
    return verdicts


def add_totals(total, m):
    for k in ("requests", "correct", "wrong", "client_error", "calls_all", "calls_client",
              "calls_system", "calls_head"):
        total[k] += m[k]
    for r in RESOURCES:
        for k in total["by_resource"][r]:
            total["by_resource"][r][k] += m["by_resource"][r][k]


def practice_evidence(agg, write):
    runs, requests, calls, events = agg["runs"], agg["requests"], agg["calls"], agg["events"]
    declared = {}
    for run in runs.values():
        for p in run["providers"]:
            declared[p["id"]] = p
    write()
    write("== Evidence that the arms differ ==")

    write("A excludes declared routes before dispatch:")
    for run_id in sorted(r for r in runs if runs[r]["arm"] == "a"):
        excluded_calls = 0
        for c in calls:
            if c["run_id"] != run_id or c["attribution"] != "client":
                continue
            limit = declared[c["provider"]]["declared"][RESOURCE_OF[c["method"]]]
            if limit is not None and c["age"] > limit:
                excluded_calls += 1
        rows = [r for r in requests if r["run_id"] == run_id]
        refused = [r for r in rows if r["outcome"] == "error" and not r["calls"]]
        codes = sorted({json.dumps((r.get("error") or {}).get("code")) for r in refused})
        undeclared = [p["kind"] for p in runs[run_id]["providers"] if p["declared"]["logs"] is None]
        write(
            "  %s: %d client calls reached a route whose declaration excludes the age (expect 0); "
            "%d of %d reads refused with no upstream call (codes %s); undeclared routes: %s"
            % (run_id, excluded_calls, len(refused), len(rows), ", ".join(codes) or "-",
               ", ".join(undeclared) or "none")
        )

    write("B' learns depth hints:")
    hints = [e for e in events if e.get("type") == "hint"
             and (e.get("hint") or {}).get("kind") == "historical_depth"]
    for arm in ARMS:
        learned = {}
        for e in hints:
            if e["arm"] != arm:
                continue
            h = e["hint"]
            key = (e["run_id"], e["provider_kind"], h.get("dimension"))
            learned.setdefault(key, (h.get("coordinate"), h.get("value"), e["at_ms"]))
        write("  %s: %d distinct (run, provider, resource) depth hints" % (LABEL[arm], len(learned)))
        if arm == "b_prime":
            for (run_id, kind, dimension), (coordinate, value, _) in sorted(learned.items()):
                write("    %s %s %s: %s %s" % (run_id, kind, dimension, coordinate, value))

    write("C does not refuse a read its declared depth can serve:")
    for run_id in sorted(r for r in runs if runs[r]["arm"] == "c"):
        providers = runs[run_id]["providers"]
        covered = refused = 0
        for r in requests:
            if r["run_id"] != run_id:
                continue
            limits = [p["declared"][r["resource"]] for p in providers]
            if any(limit is None or r["age"] <= limit for limit in limits):
                covered += 1
                if r["outcome"] == "error" and not r["calls"]:
                    refused += 1
        served_within = defaultdict(int)
        for c in calls:
            if c["run_id"] != run_id or c["attribution"] != "client":
                continue
            limit = declared[c["provider"]]["declared"][RESOURCE_OF[c["method"]]]
            if c["outcome"] == "served" and (limit is None or c["age"] <= limit):
                served_within[c["kind"]] += 1
        depths = ", ".join(
            "%s logs %s state %s" % (p["kind"], p["declared"]["logs"], p["declared"]["state"])
            for p in providers
        )
        write("  %s: declared %s" % (run_id, depths))
        write(
            "    %d reads had a route declared deep enough; %d of them refused before dispatch "
            "(expect 0); served within declared depth by kind: %s"
            % (covered, refused, dict(sorted(served_within.items())))
        )


def self_test():
    failures = []

    def check(name, actual, expected):
        if actual != expected:
            failures.append("%s: got %r, expected %r" % (name, actual, expected))

    def arm(correct, wrong=0, errors=0, calls_all=100, calls_client=50):
        return {"correct": correct, "wrong": wrong, "client_error": errors,
                "calls_all": calls_all, "calls_client": calls_client}

    base = arm(100)
    check("5 more correct at equal calls passes", compare(arm(105), base, 500)[0], True)
    passed, failed = compare(arm(104), base, 500)
    check("4 more correct at equal calls fails", passed, False)
    check("its slippage is 1 correct short",
          failed[0]["slippage"]["more_correct_route"]["correct_short"], 1)
    check("equal correct at 85% of both call counts passes",
          compare(arm(100, calls_all=85, calls_client=42), base, 500)[0], True)
    passed, failed = compare(arm(100, calls_all=86, calls_client=42), base, 500)
    check("86% of all calls fails", passed, False)
    check("only the all-calls clause fails", [f["clause"] for f in failed],
          ["correct-or-calls on all calls"])
    check("its slippage is 1 call over",
          failed[0]["slippage"]["fewer_calls_route"]["calls_over"], 1.0)
    passed, failed = compare(arm(110, wrong=1), base, 500)
    check("one more wrong answer fails", [f["clause"] for f in failed], ["no more wrong answers"])
    passed, failed = compare(arm(110, errors=2), base, 500)
    check("more client errors fail", failed[0]["slippage"], 2)
    passed, failed = compare(arm(110, calls_all=100, calls_client=51), base, 500)
    check("client calls failing alone fail the pair", (passed, [f["clause"] for f in failed]),
          (False, ["correct-or-calls on client calls"]))
    check("the margin is 5 for 500 and 180 requests", (margin(500), margin(180)), (5, 5))

    with tempfile.TemporaryDirectory() as d:
        def put(name, rows):
            with open(os.path.join(d, name), "w") as f:
                for row in rows:
                    f.write(json.dumps(row) + "\n")
                f.write('{"truncated": ')

        provider = {"id": "d1-740000001", "kind": "deep", "declared": {"logs": None, "state": None}}
        put("events.jsonl", [
            {"type": "run", "run_id": "x", "arm": "c", "topology": "t_few", "mode": "burst",
             "seed": 1, "request_count": 4, "rerun": False, "providers": [provider]},
            {"type": "run", "run_id": "x-rerun", "arm": "c", "topology": "t_few",
             "mode": "burst", "seed": 1, "request_count": 4, "rerun": True,
             "providers": [provider]},
            {"type": "run_start", "run_id": "x-rerun", "t0_ms": 1000},
            {"type": "run_end", "run_id": "x-rerun", "end_ms": 2000},
        ])
        put("requests.jsonl", [
            {"run_id": "x-rerun", "resource": "logs", "verdict": "correct", "started_ms": 1000,
             "latency_ms": 5, "outcome": "result", "calls": [1], "age": 950},
            {"run_id": "x-rerun", "resource": "logs", "verdict": "wrong", "started_ms": 1100,
             "latency_ms": 5, "outcome": "result", "calls": [1], "age": 950},
            {"run_id": "x-rerun", "resource": "state", "verdict": "client_error",
             "started_ms": 1200, "latency_ms": 5, "outcome": "error", "calls": [], "age": 950},
            {"run_id": "x-rerun", "resource": "state", "verdict": "correct", "started_ms": 1300,
             "latency_ms": 5, "outcome": "result", "calls": [1], "age": 950},
            {"run_id": "x", "resource": "state", "verdict": "correct", "started_ms": 1,
             "latency_ms": 5, "outcome": "result", "calls": [], "age": 950},
        ])
        call = {"run_id": "x-rerun", "provider": "d1-740000001", "kind": "deep", "age": 950,
                "outcome": "served"}
        put("calls.jsonl", [
            dict(call, attribution="client", method="eth_getLogs", at_ms=1001),
            dict(call, attribution="client", method="eth_call", at_ms=1301),
            dict(call, attribution="client", method="eth_call", at_ms=2500),
            dict(call, attribution="system", method="eth_blockNumber", at_ms=1500),
            dict(call, attribution="system", method="eth_blockNumber", at_ms=500),
            dict(call, attribution="system", method="eth_chainId", at_ms=2600),
            dict(call, attribution="probe", method="eth_call", at_ms=1400),
        ])
        agg = aggregate(d)
        check("the rerun replaces the crashed run", agg["chosen"][(1, "t_few", "burst", "c")],
              "x-rerun")
        m = agg["metrics"]["x-rerun"]
        check("verdict counts", (m["requests"], m["correct"], m["wrong"], m["client_error"]),
              (4, 2, 1, 1))
        check("per-resource counts",
              (m["by_resource"]["logs"]["correct"], m["by_resource"]["state"]["client_error"]),
              (1, 1))
        check("client calls count even after the run ends; probes never count",
              m["calls_client"], 3)
        check("system calls count only inside the workload window",
              (m["calls_system"], m["calls_head"], m["calls_all"]), (1, 1, 4))

    if failures:
        print("scorer self-test FAILED:")
        for f in failures:
            print("  " + f)
        return 1
    print("scorer self-test: all checks passed")
    return 0


def main(argv):
    if argv[1:] == ["--self-test"]:
        return self_test()
    if len(argv) != 2:
        print(__doc__)
        return 2
    report(argv[1])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
