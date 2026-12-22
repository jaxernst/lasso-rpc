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
SCORED_PAIRS = 20
SIDE_ARMS = ["b_prime", "c"]
LABEL = {"a": "A", "b": "B", "b_prime": "B'", "c": "C"}
RESOURCES = ["logs", "state"]
RESOURCE_OF = {"eth_getLogs": "logs", "eth_call": "state"}
CALL_RATIO = 0.85
POLLING_TOLERANCE = 0.05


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


def strategy_of(run):
    """The run's variant: priority, balanced_fast, or priority_stale for the stale-W10k runs."""
    strategy = run.get("strategy", "priority")
    return strategy + "_stale" if run.get("stale") else strategy


def run_key(run):
    return (
        run["seed"],
        run["topology"],
        run["mode"],
        run.get("replica", 0),
        strategy_of(run),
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
    side = side_totals(agg)
    if not verified:
        write("C does not earn it; the fix is B′ (isolation check failed)")
    else:
        scored = any(run["mode"] in ("burst", "steady") for run in runs.values())
        for line in verdict(outcomes, SCORED_PAIRS if scored else len(outcomes), side):
            write(line)

    side_report(side, write)
    stale_report(agg, write)
    coin_check(agg, write)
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


def verdict(outcomes, required, side):
    """The verdict lines. C earns it only when all required pairs pass; anything else, including
    an invalid or incomplete pair, means the fix is B′. A pass is then subject to the pooled
    balanced_fast check decided in advance."""
    lines = ["%d of %d pairs: %d pass, %d fail, %d invalid, %d incomplete, %d missing"
             % (len(outcomes), required, outcomes.count("pass"), outcomes.count("fail"),
                outcomes.count("invalid"), outcomes.count("incomplete"),
                max(0, required - len(outcomes)))]
    if required == 0 or len(outcomes) != required or any(v != "pass" for v in outcomes):
        lines.append("C does not earn it; the fix is B′ (%d failed, %d invalid, %d incomplete)"
                     % (outcomes.count("fail"), outcomes.count("invalid"),
                        outcomes.count("incomplete") + max(0, required - len(outcomes))))
    elif side is None:
        lines.append("C clears the bar under /rpc/priority, but the balanced_fast side runs did "
                     "not happen, so the pre-decided check that a priority pass is enough was not "
                     "made")
    elif side_worse(side):
        lines.append("C clears the bar under /rpc/priority, but pooled balanced_fast has C with "
                     "more wrong or fewer correct answers than B′: a priority pass alone is not "
                     "enough to change production limits")
    else:
        lines.append("C earns \"feed the record into routing\" (pooled balanced_fast has C with no "
                     "more wrong and no fewer correct answers than B′)")
    return lines


def side_totals(agg):
    side = {arm: new_metrics() for arm in SIDE_ARMS}
    found = False
    for key, run_id in agg["chosen"].items():
        if key[4] == "balanced_fast" and key[5] in side:
            add_totals(side[key[5]], agg["metrics"][run_id])
            found = True
    return side if found else None


def side_worse(side):
    c, bp = side["c"], side["b_prime"]
    return c["wrong"] > bp["wrong"] or c["correct"] < bp["correct"]


def side_report(side, write):
    write()
    write("== balanced_fast side run (unscored, pooled across seeds and cells) ==")
    if side is None:
        write("not run")
        return
    for arm in SIDE_ARMS:
        m = side[arm]
        write("  %-4s  served %d, correct %d, wrong %d, client errors %d, all calls %d, "
              "client calls %d, head polls %d"
              % (LABEL[arm], m["requests"], m["correct"], m["wrong"], m["client_error"],
                 m["calls_all"], m["calls_client"], m["polls"]))
    if side_worse(side):
        write("  C has more wrong or fewer correct answers than B' here: a priority pass alone "
              "would not change production limits.")
    else:
        write("  C has no more wrong and no fewer correct answers than B' here.")


def coin_check(agg, write):
    """R's coin for a client read depends only on (seed, request index, attempt on R), so every
    run that reaches R on the same attempt of the same request must meet the same coin."""
    coins = defaultdict(dict)
    for c in agg["calls"]:
        if c["attribution"] != "client" or c["kind"] != "r" or c.get("coin") is None:
            continue
        run = agg["runs"].get(c["run_id"])
        if run is not None:
            coins[(run["seed"], c["index"], c["attempt"])][c["run_id"]] = c["coin"]
    shared = [by_run for by_run in coins.values() if len(by_run) > 1]
    differing = [by_run for by_run in shared if len(set(by_run.values())) > 1]
    arms = defaultdict(set)
    for by_run in shared:
        for run_id in by_run:
            arms[len(by_run)].add(agg["runs"][run_id]["arm"])
    write()
    write("== R's coin per (seed, request, attempt) ==")
    if not coins:
        write("no client reads reached R")
        return
    write("%d (seed, request, attempt) keys met R; %d met R in more than one run, across arms %s; "
          "%d of those saw different coins (expect 0)"
          % (len(coins), len(shared),
             sorted({LABEL[a] for s in arms.values() for a in s}), len(differing)))
    for by_run in differing[:5]:
        write("  DIFFERS: %s" % json.dumps(by_run, sort_keys=True))


def stale_report(agg, write):
    write()
    write("== Stale-measurement side run (unscored; T-few, /rpc/priority, W10k shrinks to 128 "
          "after the first quarter) ==")
    cells = defaultdict(lambda: {arm: new_metrics() for arm in SIDE_ARMS})
    stale_runs = {}
    for key, run_id in agg["chosen"].items():
        if key[4] == "priority_stale" and key[5] in SIDE_ARMS:
            stale_runs[run_id] = agg["runs"][run_id]
            add_totals(cells[key[2]][key[5]], agg["metrics"][run_id])
    if not stale_runs:
        write("not run")
        return
    w10k = defaultdict(int)
    for c in agg["calls"]:
        run = stale_runs.get(c["run_id"])
        if run and c["attribution"] == "client" and c["kind"] == "w10k":
            phase = "after" if c.get("stale") else "before"
            refused = c["outcome"].startswith("refused")
            w10k[(run["mode"], run["arm"], phase, "calls")] += 1
            w10k[(run["mode"], run["arm"], phase, "refused")] += refused
    declared = sorted({v for run in stale_runs.values() if run["arm"] == "c"
                       for p in run["providers"] if p["kind"] == "w10k"
                       for v in p["declared"].values() if v is not None})
    if declared:
        write("Age 950 %s between 128 and C's declared W10k limit (%s)"
              % ("falls" if all(128 < 950 <= d for d in declared) else "does NOT fall",
                 ", ".join(str(d) for d in declared)))
    else:
        write("C declared no W10k limit in these runs")
    orders = next((e.get("orders", []) for e in agg["events"] if e.get("type") == "orders"), [])
    write("W10k's position is forced first in these runs, the same in both arms, with the rest of "
          "each seed's shuffle kept: the numbers show the cost when the preferred route is the one "
          "that shrank, not how often that happens.")
    forced = defaultdict(set)
    for run in stale_runs.values():
        order = tuple(p["name"] for p in sorted(run["providers"], key=lambda p: p["priority"]))
        forced[(run["seed"], run["mode"])].add(order)
    for (seed, mode), seen in sorted(forced.items()):
        write("  seed %s %s: %s%s" % (seed, mode, " > ".join(next(iter(seen))),
                                     "" if len(seen) == 1 else "  DIFFERS between arms"))
    total = {arm: new_metrics() for arm in SIDE_ARMS}
    for mode, by_arm in sorted(cells.items()):
        seeds = sorted({r["seed"] for r in stale_runs.values() if r["mode"] == mode})
        write("  %s, seeds %s" % (mode, seeds))
        write("  arm   served  correct  wrong  client_err  calls_all  calls_client  head_polls  "
              "W10k calls (refused) before / after the switch")
        for arm in SIDE_ARMS:
            m = by_arm[arm]
            add_totals(total[arm], m)
            n = lambda phase, what: w10k[(mode, arm, phase, what)]
            write("  %-4s  %6d  %7d  %5d  %10d  %9d  %12d  %10d  %d (%d) / %d (%d)"
                  % (LABEL[arm], m["requests"], m["correct"], m["wrong"], m["client_error"],
                     m["calls_all"], m["calls_client"], m["polls"],
                     n("before", "calls"), n("before", "refused"),
                     n("after", "calls"), n("after", "refused")))
    refused = {arm: sum(w10k[(mode, arm, "after", "refused")] for mode in cells)
               for arm in SIDE_ARMS}
    for arm in SIDE_ARMS:
        write("W10k refused %d of %s's reads after it shrank" % (refused[arm], LABEL[arm]))
    if refused["c"] == 0:
        write("The stale case is UNTESTED: C met no refusal from the shrunken W10k.")
    write("Decided in advance: if C has more wrong answers or more client errors than B' here, "
          "measured limits must not go into production as fixed settings; if C only spends more "
          "calls, that result sets how often limits are re-measured.")
    c, bp = total["c"], total["b_prime"]
    if refused["c"] == 0:
        write("Result: untested")
    elif c["wrong"] > bp["wrong"] or c["client_error"] > bp["client_error"]:
        write("Result: C has more wrong answers or client errors than B' (wrong %d vs %d, client "
              "errors %d vs %d): measured limits must not go into production as fixed settings"
              % (c["wrong"], bp["wrong"], c["client_error"], bp["client_error"]))
    elif c["calls_all"] > bp["calls_all"] or c["calls_client"] > bp["calls_client"]:
        write("Result: C only spends more calls (all %d vs %d, client %d vs %d): this sets how "
              "often limits are re-measured"
              % (c["calls_all"], bp["calls_all"], c["calls_client"], bp["calls_client"]))
    else:
        write("Result: C has no more wrong answers, client errors or calls than B' here")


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
        if not run or strategy_of(run) != "priority":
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
        if run["arm"] == arm and strategy_of(run) == strategy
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

    types = [e.get("type") for e in events]
    write("Priority orders written before t0:")
    if "orders" not in types:
        write("  none recorded")
    else:
        before = "start" in types and types.index("orders") < types.index("start")
        write("  recorded %s the start event" % ("before" if before else "NOT before"))
        for o in events[types.index("orders")].get("orders", []):
            write("  seed %s %s: %s" % (o["seed"], o["topology"], " > ".join(o["order"])))
    write("Priority order is fixed by the seed and identical across arms (stale runs aside):")
    orders = defaultdict(dict)
    for run in runs.values():
        if run.get("replica", 0) == 0 and not run.get("rerun") and not run.get("stale"):
            order = [p.get("name", p["kind"])
                     for p in sorted(run["providers"], key=lambda p: p["priority"])]
            orders[(run["seed"], run["topology"])][(strategy_of(run), run["arm"])] = order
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
            if e["arm"] != arm or run.get("replica", 0) or strategy_of(run) != "priority":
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

    worse = {"c": arm(90), "b_prime": arm(100)}
    better = {"c": arm(100), "b_prime": arm(100)}
    passes = ["pass"] * 20
    check("all 20 passing with balanced_fast no worse earns it",
          verdict(passes, 20, better)[1].startswith("C earns"), True)
    check("all 20 passing but balanced_fast worse is not enough",
          "a priority pass alone is not enough" in verdict(passes, 20, worse)[1], True)
    check("all 20 passing without side runs says so",
          "side runs did not happen" in verdict(passes, 20, None)[1], True)
    check("an invalid pair means the fix is B′",
          verdict(["pass"] * 19 + ["invalid"], 20, better)[1],
          "C does not earn it; the fix is B′ (0 failed, 1 invalid, 0 incomplete)")
    check("a missing pair counts as incomplete",
          verdict(["pass"] * 19, 20, better)[1],
          "C does not earn it; the fix is B′ (0 failed, 0 invalid, 1 incomplete)")
    check("a failed and an incomplete pair are both counted",
          verdict(["pass"] * 18 + ["fail", "incomplete"], 20, better)[1],
          "C does not earn it; the fix is B′ (1 failed, 0 invalid, 1 incomplete)")
    check("no verdict wording never appears",
          any("no verdict" in line for o in (["invalid"] * 20, [], ["incomplete"])
              for line in verdict(o, 20, better)), False)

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
