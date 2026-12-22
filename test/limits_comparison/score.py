#!/usr/bin/env python3
"""Scores the old-block routing comparison from the harness's raw JSON lines.

Usage: score.py DIR       print counts, the pass-bar verdicts and the evidence sections
       score.py --self-test check the scorer against hand-computed answers
"""

import json
import math
import os
import sys
import tempfile
from collections import defaultdict

ARMS = ["a", "b", "b_prime", "c"]
SIDE_ARMS = ["b_prime", "c"]
LABEL = {"a": "A", "b": "B", "b_prime": "B'", "c": "C"}
RESOURCES = ["logs", "state"]
RESOURCE_OF = {"eth_getLogs": "logs", "eth_call": "state"}
CALL_RATIO = 0.85
POLLING_TOLERANCE = 0.05
DEEPEST_SCORED_AGE = 3_000_000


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
        "polls": 0,
        "by_resource": {
            r: {"requests": 0, "correct": 0, "wrong": 0, "client_error": 0, "calls_client": 0}
            for r in RESOURCES
        },
    }


def run_key(run):
    return (
        run["seed"],
        run["topology"],
        run["mode"],
        run.get("replica", 0),
        run.get("strategy", "priority"),
        run["arm"],
    )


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
        key = run_key(run)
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
        if c["method"] == "eth_blockNumber":
            m["polls"] += 1
        else:
            m["calls_system"] += 1
            m["calls_all"] += 1

    return {
        "events": events,
        "requests": requests,
        "calls": calls,
        "runs": runs,
        "chosen": chosen,
        "metrics": metrics,
        "crashes": crashes,
    }


def margin(requests):
    return max(5, math.ceil(0.01 * requests))


def polling_spread(x, y):
    low, high = sorted((x["polls"], y["polls"]))
    if high == 0:
        return 0.0
    return (high - low) / low if low else float("inf")


def compare(x, y, requests):
    """Whether arm x clears the pass bar against arm y: True, False, or None when the pair is
    invalid because head polling differs by more than 5%. Also returns each failed clause."""
    spread = polling_spread(x, y)
    if spread > POLLING_TOLERANCE:
        return (None, [{"clause": "head polling within 5%", "slippage": round(spread, 4)}])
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


def cell_name(topology, mode, replica=0):
    name = "%s %s" % ({"t_many": "T-many", "t_few": "T-few"}.get(topology, topology), mode)
    return name + (" replica %d" % replica if replica else "")


def report(data_dir, out=sys.stdout):
    agg = aggregate(data_dir)
    runs, chosen, metrics = agg["runs"], agg["chosen"], agg["metrics"]

    def write(s=""):
        print(s, file=out)

    leak_path = os.path.join(data_dir, "leak_check.json")
    leak = None
    if os.path.exists(leak_path):
        with open(leak_path) as handle:
            leak = json.load(handle)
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

    pairs = sorted({k[:4] for k in chosen if k[4] == "priority"})
    verdicts = []
    totals = {arm: new_metrics() for arm in ARMS}
    pooled = defaultdict(lambda: {"saved_all": 0, "saved_client": 0, "requests": 0})
    write()
    write("== Per (seed, cell), /rpc/priority ==")
    write("All calls exclude head polling, which is shown on its own.")
    for seed, topology, mode, replica in pairs:
        arm_metrics = {}
        for arm in ARMS:
            run_id = chosen.get((seed, topology, mode, replica, "priority", arm))
            if run_id:
                arm_metrics[arm] = metrics[run_id]
        expected = max(
            (runs[chosen[(seed, topology, mode, replica, "priority", a)]]["request_count"]
             for a in arm_metrics),
            default=0,
        )
        write()
        write("seed %s, %s (%d requests per arm)"
              % (seed, cell_name(topology, mode, replica), expected))
        write("  arm   served  correct  wrong  client_err  calls_all  calls_client  "
              "calls_system  head_polls")
        for arm in ARMS:
            m = arm_metrics.get(arm)
            if m is None:
                write("  %-4s  missing" % LABEL[arm])
                continue
            write(
                "  %-4s  %6d  %7d  %5d  %10d  %9d  %12d  %12d  %10d"
                % (LABEL[arm], m["requests"], m["correct"], m["wrong"], m["client_error"],
                   m["calls_all"], m["calls_client"], m["calls_system"], m["polls"])
            )
            add_totals(totals[arm], m)
        complete = all(a in arm_metrics and arm_metrics[a]["requests"] == expected for a in ARMS)
        if not complete:
            write("  INCOMPLETE: some arm did not serve the whole list; no verdict for this pair.")
            verdicts.append(((seed, topology, mode, replica), "incomplete"))
            continue
        polls = [arm_metrics[a]["polls"] for a in ARMS]
        write("  head polling spread across all arms: %s"
              % ("%.2f%%" % (100 * (max(polls) - min(polls)) / min(polls)) if min(polls) else
                 "n/a (no polls)"))
        for x, y, scored in (("c", "b_prime", True), ("a", "c", False)):
            passed, failed = compare(arm_metrics[x], arm_metrics[y], expected)
            title = "%s vs %s%s" % (LABEL[x], LABEL[y], "" if scored else " (reported, no bar)")
            status = {True: "PASS", False: "FAIL", None: "INVALID"}[passed]
            write("  %s: %s" % (title, status))
            for f in failed:
                write("    failed: %s, slippage %s" % (f["clause"], json.dumps(f["slippage"])))
            if scored:
                verdicts.append(((seed, topology, mode, replica),
                                 {True: "pass", False: "fail", None: "invalid"}[passed]))
        b, bp, c = arm_metrics["b"], arm_metrics["b_prime"], arm_metrics["c"]
        write(
            "  B vs B' (empty-list blind spot): correct %+d, wrong %+d, client errors %+d, "
            "client calls %+d"
            % (b["correct"] - bp["correct"], b["wrong"] - bp["wrong"],
               b["client_error"] - bp["client_error"], b["calls_client"] - bp["calls_client"])
        )
        p = pooled[topology]
        p["saved_all"] += bp["calls_all"] - c["calls_all"]
        p["saved_client"] += bp["calls_client"] - c["calls_client"]
        p["requests"] += expected

    write()
    write("== Totals per resource, /rpc/priority ==")
    write("  arm   resource  served  correct  wrong  client_err  calls_client")
    for arm in ARMS:
        for resource in RESOURCES:
            r = totals[arm]["by_resource"][resource]
            write("  %-4s  %-8s  %6d  %7d  %5d  %10d  %12d"
                  % (LABEL[arm], resource, r["requests"], r["correct"], r["wrong"],
                     r["client_error"], r["calls_client"]))
        t = totals[arm]
        write("  %-4s  all       %6d  %7d  %5d  %10d  %12d  (all calls %d, head polls %d)"
              % (LABEL[arm], t["requests"], t["correct"], t["wrong"], t["client_error"],
                 t["calls_client"], t["calls_all"], t["polls"]))

    write()
    write("== Verdict: C against B' ==")
    outcomes = [v for _, v in verdicts]
    if not verified:
        write("none: the isolation check did not pass")
    elif not outcomes:
        write("none: no complete pair")
    else:
        write("%d pairs: %d pass, %d fail, %d invalid, %d incomplete"
              % (len(outcomes), outcomes.count("pass"), outcomes.count("fail"),
                 outcomes.count("invalid"), outcomes.count("incomplete")))
        if all(v == "pass" for v in outcomes):
            write("C earns \"feed the record into routing\"")
        elif "fail" in outcomes:
            write("C does not earn it; the fix is B'")
        else:
            write("no verdict: some pair is invalid or incomplete")

    counter_case(agg, write)
    side_report(agg, write)
    probe_cost(agg, pooled, write)
    evidence(agg, write)
    cpu_report(data_dir, agg["events"], write)
    return verdicts


def add_totals(total, m):
    for k in ("requests", "correct", "wrong", "client_error", "calls_all", "calls_client",
              "calls_system", "polls"):
        total[k] += m[k]
    for r in RESOURCES:
        for k in total["by_resource"][r]:
            total["by_resource"][r][k] += m["by_resource"][r][k]


def side_report(agg, write):
    side = {arm: new_metrics() for arm in SIDE_ARMS}
    found = False
    for key, run_id in agg["chosen"].items():
        if key[4] == "balanced_fast" and key[5] in side:
            add_totals(side[key[5]], agg["metrics"][run_id])
            found = True
    write()
    write("== balanced_fast side run (unscored, pooled across seeds and cells) ==")
    if not found:
        write("not run")
        return
    for arm in SIDE_ARMS:
        m = side[arm]
        write("  %-4s  served %d, correct %d, wrong %d, client errors %d, all calls %d, "
              "client calls %d, head polls %d"
              % (LABEL[arm], m["requests"], m["correct"], m["wrong"], m["client_error"],
                 m["calls_all"], m["calls_client"], m["polls"]))
    c, bp = side["c"], side["b_prime"]
    if c["wrong"] > bp["wrong"] or c["correct"] < bp["correct"]:
        write("  C has more wrong or fewer correct answers than B' here: a priority pass alone "
              "would not change production limits.")
    else:
        write("  C has no more wrong and no fewer correct answers than B' here.")


def counter_case(agg, write):
    """The priority orders fixed before the run, and the seeds where the 2,500,000 route met a
    3,000,000 read in C under /rpc/priority."""
    write()
    write("== Counter-case: the 2,500,000 route under /rpc/priority ==")
    orders = next((e["topologies"] for e in agg["events"] if e.get("type") == "orders"), None)
    if orders is None:
        write("no priority orders recorded")
        return
    write("Orders fixed by seed before any run, by order alone; the counter-case is the 2,500,000 "
          "route ahead of every route that truly serves 3,000,000.")
    for topology, entry in sorted(orders.items()):
        hits = sum(1 for s in entry["seeds"] if s["counter_case"])
        write("  %s: %d shuffles skipped; counter-case in %d of %d scored seeds"
              % (cell_name(topology, "").strip(), entry["skipped"], hits, len(entry["seeds"])))
        for s in entry["seeds"]:
            write("    seed %d: %s%s" % (s["seed"], " > ".join(s["order"]),
                                        "  [counter-case]" if s["counter_case"] else ""))
    short = defaultdict(int)
    for c in agg["calls"]:
        if (c["attribution"] == "client" and c["kind"] == "deep_2500k"
                and c["age"] >= DEEPEST_SCORED_AGE):
            short[c["run_id"]] += 1
    taken = defaultdict(set)
    seen = defaultdict(set)
    for run_id, run in agg["runs"].items():
        if (run["arm"] != "c" or run.get("strategy", "priority") != "priority"
                or run.get("replica", 0) != 0 or run_id not in agg["chosen"].values()):
            continue
        cell = (run["topology"], run["mode"])
        seen[cell].add(run["seed"])
        if short[run_id]:
            taken[cell].add(run["seed"])
    for cell in sorted(seen):
        write("  %s: the counter-case took effect in %d of %d seeds (C's 2,500,000 route took a "
              "client call at age 3,000,000 in seeds %s)"
              % (cell_name(*cell), len(taken[cell]), len(seen[cell]), sorted(taken[cell]) or "none"))


def probe_cost(agg, pooled, write):
    write()
    write("== C's probe cost (reported only, one probe sweep per day) ==")
    write("Probe limit: 5 probes per age leave R about a 0.24% chance per age of being declared "
          "shallow, assuming independent refusals. A real rotating provider may send quick repeated "
          "probes to the same backend, so production probes must be spaced out in time. The cost "
          "below stays at 50 calls per route per day.")
    probes = [e for e in agg["events"] if e.get("type") == "probe" and "calls" in e]
    per_topology = {}
    for e in probes:
        run = agg["runs"].get(e["run_id"])
        if not run or run.get("strategy", "priority") != "priority":
            continue
        per_topology.setdefault(run["topology"], {})[e["provider"].rsplit("-", 1)[0]] = e["calls"]
    if not per_topology:
        write("no C runs")
        return
    for topology, routes in sorted(per_topology.items()):
        total = sum(routes.values())
        write("  %s: %s probe calls per route per day, %d per day for the topology"
              % (cell_name(topology, "").strip(), sorted(set(routes.values())), total))
        p = pooled.get(topology)
        if not p or not p["requests"]:
            write("    no complete pair to measure saved calls")
            continue
        for basis in ("all", "client"):
            saved = p["saved_" + basis] / p["requests"]
            if saved <= 0:
                write("    %s calls: C saves no calls (%+.4f per read against B')" % (basis, saved))
            else:
                write("    %s calls: C saves %.4f per read against B'; %.0f client reads per day "
                      "cover the probes" % (basis, saved, total / saved))


def first_replica_runs(runs, arm, strategy="priority"):
    return sorted(
        r for r, run in runs.items()
        if run["arm"] == arm and run.get("strategy", "priority") == strategy
        and run.get("replica", 0) == 0
    )


def evidence(agg, write):
    runs, requests, calls, events = agg["runs"], agg["requests"], agg["calls"], agg["events"]
    declared = {}
    for run in runs.values():
        for p in run["providers"]:
            declared[p["id"]] = p
    requests_by_run = defaultdict(list)
    for r in requests:
        requests_by_run[r["run_id"]].append(r)
    calls_by_run = defaultdict(list)
    for c in calls:
        if c["attribution"] == "client":
            calls_by_run[c["run_id"]].append(c)

    write()
    write("== Evidence (first replica) ==")

    write("Priority order is fixed by the seed and identical across arms:")
    orders = defaultdict(dict)
    for run in runs.values():
        if run.get("replica", 0) == 0 and not run.get("rerun"):
            order = [p["kind"] for p in sorted(run["providers"], key=lambda p: p["priority"])]
            orders[(run["seed"], run["topology"])][(run.get("strategy", "priority"), run["arm"])] = order
    for (seed, topology), by_arm in sorted(orders.items()):
        distinct = {tuple(o) for o in by_arm.values()}
        write("  seed %s %s: %s across %d runs; order %s"
              % (seed, topology, "identical" if len(distinct) == 1 else "DIFFERS",
                 len(by_arm), " > ".join(next(iter(distinct)))))

    write("A excludes declared routes before dispatch:")
    for run_id in first_replica_runs(runs, "a"):
        excluded = sum(
            1 for c in calls_by_run[run_id]
            if declared[c["provider"]]["declared"][RESOURCE_OF[c["method"]]] is not None
            and c["age"] > declared[c["provider"]]["declared"][RESOURCE_OF[c["method"]]]
        )
        rows = requests_by_run[run_id]
        refused = [r for r in rows if r["outcome"] == "error" and not r["calls"]]
        write("  %s: %d client calls reached a route whose declaration excludes the age "
              "(expect 0); %d of %d reads refused with no upstream call"
              % (run_id, excluded, len(refused), len(rows)))

    write("Learned depth hints:")
    hints = [e for e in events if e.get("type") == "hint"
             and (e.get("hint") or {}).get("kind") == "historical_depth"]
    for arm in ARMS:
        learned = {}
        for e in hints:
            run = runs.get(e["run_id"], {})
            if e["arm"] != arm or run.get("replica", 0) or run.get("strategy", "priority") != "priority":
                continue
            h = e["hint"]
            learned.setdefault((e["run_id"], e["provider_kind"], h.get("dimension")),
                               (h.get("coordinate"), h.get("value")))
        write("  %s: %d distinct (run, provider, resource) depth hints" % (LABEL[arm], len(learned)))
        if arm == "b_prime":
            for (run_id, kind, dimension), (coordinate, value) in sorted(learned.items()):
                write("    %s %s %s: %s %s" % (run_id, kind, dimension, coordinate, value))

    write("C declares a limit only where probes observed an edge:")
    probes = defaultdict(list)
    for e in events:
        if e.get("type") == "probe":
            probes[e["run_id"]].append(e)
    for run_id in first_replica_runs(runs, "c"):
        write("  %s:" % run_id)
        for e in probes[run_id]:
            if "served" not in e:
                continue
            served = "; ".join(
                "%s %s" % (res, " ".join("%s:%s/%s" % (age, n, e["repeats"])
                                         for age, n in sorted(e["served"][res].items(),
                                                              key=lambda kv: int(kv[0]))))
                for res in RESOURCES
            )
            limits = ", ".join("%s %s" % (res, "undeclared" if e["limits"][res] is None
                                          else "age %s" % e["limits"][res]) for res in RESOURCES)
            write("    %-10s %s  [served %s]" % (e["kind"], limits, served))
        rows = requests_by_run[run_id]
        covered = refused = 0
        for r in rows:
            limits = [p["declared"][r["resource"]] for p in runs[run_id]["providers"]]
            if any(limit is None or r["age"] <= limit for limit in limits):
                covered += 1
                if r["outcome"] == "error" and not r["calls"]:
                    refused += 1
        write("    %d reads had a route declared deep enough; %d of them refused before dispatch "
              "(expect 0)" % (covered, refused))
        short = [c for c in calls_by_run[run_id] if c["kind"] == "deep_2500k"
                 and c["age"] >= DEEPEST_SCORED_AGE]
        if any(p["kind"] == "deep_2500k" for p in runs[run_id]["providers"]):
            indexes = {c["index"] for c in short}
            outcomes = defaultdict(int)
            for r in rows:
                if r["index"] in indexes:
                    outcomes[r["verdict"]] += 1
            answers = defaultdict(int)
            for c in short:
                answers[c["outcome"]] += 1
            write("    the 2,500,000 route took %d client calls at age 3,000,000 (%s); those reads "
                  "ended %s" % (len(short), dict(sorted(answers.items())),
                                dict(sorted(outcomes.items()))))


def cpu_report(data_dir, events, write):
    samples = load(os.path.join(data_dir, "cpu.jsonl"))
    write()
    write("== Runner CPU ==")
    if not samples:
        write("no samples")
        return
    start = next((e["t0_ms"] for e in events if e.get("type") == "start"), None)
    finish = next((e["at_ms"] for e in events if e.get("type") == "finish"), None)
    runs = next((e["runs"] for e in events if e.get("type") == "start"), None)
    window = [s for s in samples
              if (start is None or s["at_ms"] >= start) and (finish is None or s["at_ms"] <= finish)]
    if not window:
        window = samples
    busy = sorted(s["busy_pct"] for s in window)
    p95 = busy[min(len(busy) - 1, int(0.95 * len(busy)))]
    write("%d cores; during the workload of %s concurrent runs (%d samples): mean %.1f%%, "
          "p95 %.1f%%, max %.1f%% busy; peak memory used %.0f MiB of %.0f MiB"
          % (window[0]["cores"], runs, len(window), sum(busy) / len(busy), p95, busy[-1],
             max(s["mem_used_mib"] for s in window), window[0]["mem_total_mib"]))


def self_test():
    failures = []

    def check(name, actual, expected):
        if actual != expected:
            failures.append("%s: got %r, expected %r" % (name, actual, expected))

    def arm(correct, wrong=0, errors=0, calls_all=100, calls_client=50, polls=200):
        return {"correct": correct, "wrong": wrong, "client_error": errors,
                "calls_all": calls_all, "calls_client": calls_client, "polls": polls}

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
    check("polling 5% apart is still valid", compare(arm(105, polls=210), base, 500)[0], True)
    check("polling over 5% apart makes the pair invalid",
          compare(arm(105, polls=211), base, 500)[0], None)

    with tempfile.TemporaryDirectory() as d:
        def put(name, rows):
            with open(os.path.join(d, name), "w") as f:
                for row in rows:
                    f.write(json.dumps(row) + "\n")
                f.write('{"truncated": ')

        provider = {"id": "d1-740000001", "kind": "deep", "priority": 1,
                    "declared": {"logs": None, "state": None}}
        run = {"type": "run", "arm": "c", "topology": "t_few", "mode": "burst", "seed": 1,
               "request_count": 4, "providers": [provider]}
        put("events.jsonl", [
            dict(run, run_id="x", rerun=False),
            dict(run, run_id="x-rerun", rerun=True),
            dict(run, run_id="x-bf", rerun=False, strategy="balanced_fast"),
            {"type": "run_start", "run_id": "x-rerun", "t0_ms": 1000},
            {"type": "run_end", "run_id": "x-rerun", "end_ms": 2000},
        ])
        request = {"run_id": "x-rerun", "latency_ms": 5, "age": 950, "index": 0}
        put("requests.jsonl", [
            dict(request, resource="logs", verdict="correct", started_ms=1000, outcome="result",
                 calls=[1]),
            dict(request, resource="logs", verdict="wrong", started_ms=1100, outcome="result",
                 calls=[1]),
            dict(request, resource="state", verdict="client_error", started_ms=1200,
                 outcome="error", calls=[]),
            dict(request, resource="state", verdict="correct", started_ms=1300, outcome="result",
                 calls=[1]),
            dict(request, run_id="x", resource="state", verdict="correct", started_ms=1,
                 outcome="result", calls=[]),
        ])
        call = {"run_id": "x-rerun", "provider": "d1-740000001", "kind": "deep", "age": 950,
                "outcome": "served"}
        put("calls.jsonl", [
            dict(call, attribution="client", method="eth_getLogs", at_ms=1001),
            dict(call, attribution="client", method="eth_call", at_ms=1301),
            dict(call, attribution="client", method="eth_call", at_ms=2500),
            dict(call, attribution="system", method="eth_blockNumber", at_ms=1500),
            dict(call, attribution="system", method="eth_blockNumber", at_ms=500),
            dict(call, attribution="system", method="eth_chainId", at_ms=1600),
            dict(call, attribution="system", method="eth_chainId", at_ms=2600),
            dict(call, attribution="probe", method="eth_call", at_ms=1400),
        ])
        agg = aggregate(d)
        check("the rerun replaces the crashed run",
              agg["chosen"][(1, "t_few", "burst", 0, "priority", "c")], "x-rerun")
        check("a balanced_fast run is kept apart",
              agg["chosen"][(1, "t_few", "burst", 0, "balanced_fast", "c")], "x-bf")
        m = agg["metrics"]["x-rerun"]
        check("verdict counts", (m["requests"], m["correct"], m["wrong"], m["client_error"]),
              (4, 2, 1, 1))
        check("per-resource counts",
              (m["by_resource"]["logs"]["correct"], m["by_resource"]["state"]["client_error"]),
              (1, 1))
        check("client calls count even after the run ends; probes never count",
              m["calls_client"], 3)
        check("polling is counted apart and only inside the workload window",
              (m["polls"], m["calls_system"], m["calls_all"]), (1, 1, 4))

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
