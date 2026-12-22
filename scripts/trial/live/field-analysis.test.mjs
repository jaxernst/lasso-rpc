import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { analyzeSeries, planCandidates, affectsEveryPair, windowFloor } from "./field-analysis.mjs";
import { validateSchedule, freezeSchedule, scheduleRunnable, UNFROZEN } from "./field.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const LIVE = path.join(HERE, "../live.mjs");
const ANALYSIS = path.join(HERE, "field-analysis.mjs");
const PLAN = JSON.parse(fs.readFileSync(path.join(HERE, "fixtures/field-plan.json"), "utf8"));
const scratch = () => fs.mkdtempSync(path.join(os.tmpdir(), "live-analysis-"));
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d+Z$/, "Z");

// Two windows a day for 14 days, 12 hours apart, each 90 minutes long.
function schedule(firstMs, chains) {
  return Array.from({ length: 28 }, (_, i) => {
    const start = firstMs + Math.floor(i / 2) * 86_400_000 + (i % 2) * 43_200_000;
    return { id: i + 1, startUtc: iso(start), endUtc: iso(start + 90 * 60_000), chains };
  });
}

// A base-only plan with two workloads: recent-logs (two actions) and historical-item-recent (one).
function seriesPlan() {
  const plan = structuredClone(PLAN);
  plan.chains = { base: { ...plan.chains.base, rounds: 4, workloads: ["recent-logs", "historical-item-recent"] } };
  plan.schedule = { windows: schedule(Date.parse("2027-01-04T01:30:00Z"), ["base"]) };
  plan.schedule.windows[6].plannedShort = { reason: "host maintenance planned before the freeze", rounds: { base: 2 } };
  return plan;
}

// Scored actions for one window. `useful(candidate, workload, round, action)` says whether an action
// was useful; every other verified action is late.
function windowRun(plan, w, { rounds, completed = rounds, useful, fingerprint = "fixed", stopReason = null, heldRequests = {}, limiterDelayed = {}, forwardedCalls = {} }) {
  const actions = [];
  const sizes = { "recent-logs": 2, "historical-item-recent": 1 };
  for (let round = 1; round <= rounds; round++) {
    for (const [workload, n] of Object.entries(sizes)) {
      for (let action = 0; action < n; action++) {
        for (const candidate of planCandidates(plan, "base")) {
          const outcome = round > completed ? "neverSent" : useful(candidate, workload, round, action, w.id) ? "useful" : "late";
          actions.push({ round, workload, action, candidate, outcome });
        }
      }
    }
  }
  return { actions, gaps: [], limiterDelayed, affectsAll: affectsEveryPair({ stopReason, heldRequests }), forwardedCalls, stopReason, completedRounds: completed, fingerprint, startedLateS: 0 };
}

test("the series schedule is validated before anything runs", () => {
  const plan = seriesPlan();
  assert.deepEqual(validateSchedule(plan), []);
  const overlap = structuredClone(plan);
  overlap.schedule.windows[3].startUtc = overlap.schedule.windows[2].startUtc;
  assert.ok(validateSchedule(overlap).some((e) => /overlaps/.test(e)));
  assert.ok(validateSchedule({ ...plan, rounds: 8 }).some((e) => /plan.rounds is not used/.test(e)));
  const local = structuredClone(plan);
  local.schedule.windows[0].startUtc = "2027-01-04T01:30:00-07:00";
  assert.ok(validateSchedule(local).some((e) => /UTC/.test(e)));
});

test("the schedule is set at approval from a start, and no window meets the daily run", () => {
  const plan = structuredClone(PLAN);
  assert.equal(plan.schedule.status, UNFROZEN);
  assert.deepEqual(validateSchedule(plan), []);
  assert.equal(scheduleRunnable(plan), false, "an unfrozen schedule has no windows to run");
  const frozen = freezeSchedule(plan, { start: "2027-01-02", approvedAt: "2026-12-31T12:00:00.000Z" });
  const w = frozen.schedule.windows;
  assert.equal(w.length, 28);
  assert.deepEqual(w.slice(0, 8).map((x) => x.startUtc), ["2027-01-02T03:00:00Z", "2027-01-02T15:00:00Z", "2027-01-03T06:00:00Z", "2027-01-03T18:00:00Z", "2027-01-04T09:00:00Z", "2027-01-04T21:00:00Z", "2027-01-05T12:00:00Z", "2027-01-06T00:00:00Z"]);
  assert.equal(new Set(w.slice(0, 6).map((x) => x.chains.join())).size, 6, "the first six windows run every chain order");
  assert.deepEqual(w[6].chains, w[0].chains);
  assert.deepEqual(validateSchedule(frozen), []);
  assert.equal(scheduleRunnable(frozen), true);
  assert.throws(() => freezeSchedule(plan, { start: "2027-01-02", approvedAt: "2027-01-01T12:00:00.000Z" }), /at least 24 h after approval/);
  const moved = structuredClone(frozen);
  moved.schedule.windows[3].startUtc = "2027-01-03T18:05:00Z";
  assert.ok(validateSchedule(moved).some((e) => /windowsSha256/.test(e)));
  const daily = structuredClone(plan);
  daily.schedule.pattern.offsetsHours = [[1.5, 13.5]];
  assert.ok(validateSchedule(daily).some((e) => /overlaps the daily run at 02:20 UTC/.test(e)));
});

test("a 28-window mock series: signs per window, Holm over rivals, gaps kept, losses listed, day clusters checked", () => {
  const plan = seriesPlan();
  const missing = new Set([11, 12, 20]);
  const useful = (c, workload, round, action, w) => {
    if (workload === "recent-logs") {
      // Lasso is ahead of eRPC and direct-publicnode by one action in every window; viem and
      // direct-sentio match Lasso exactly.
      if ((c === "erpc" || c === "direct-publicnode") && round === 1 && action === 0) return false;
      return true;
    }
    // historical-item-recent: direct-sentio beats Lasso in every window. Against eRPC, Lasso wins
    // odd windows by one action and loses even windows by three, so windows split evenly while each
    // UTC day goes to eRPC.
    if (c === "lasso") return !(round === 1) && !(w % 2 === 0 && round <= 3);
    if (c === "erpc") return w % 2 === 1 ? round !== 1 && round !== 2 : true;
    if (c === "direct-sentio") return true;
    return !(round === 1);
  };
  const runs = new Map();
  for (const w of plan.schedule.windows) {
    if (missing.has(w.id)) continue;
    const rounds = w.plannedShort ? 2 : 4;
    runs.set(`${w.id}|base`, windowRun(plan, w, {
      rounds, useful,
      ...(w.id === 5 ? { completed: 2, stopReason: "upstream sentio asked for a 120 s pause" } : {}),
      ...(w.id === 9 ? { fingerprint: "lasso upgraded" } : {}),
    }));
  }
  const notes = new Map([["20|base", "stopped by host hold"]]);
  const out = analyzeSeries({ plan, runs, notes });

  assert.deepEqual(out.gaps.missing.map((g) => [g.window, g.reason]), [[11, "no run recorded"], [12, "no run recorded"], [20, "stopped by host hold"]]);
  assert.deepEqual(out.gaps.partial.map((g) => [g.window, g.completedRounds, g.plannedRounds, g.counted, g.affects]), [[5, 2, 4, true, "every pair"]], "a window a provider's pause stopped is counted, affected for every pair");
  assert.deepEqual(out.gaps.plannedShort.map((g) => [g.window, g.plannedRounds, g.of]), [[7, 2, 4]]);
  assert.deepEqual(out.gaps.excluded.map((g) => g.window), [9]);
  assert.equal(out.windows.length, 28);
  assert.equal(out.windows.find((w) => w.id === 7).chains[0].status, "complete", "a planned-short window that ran its planned rounds is complete");

  const [logs, item] = out.chains.base.workloads;
  assert.equal(logs.windowsMatched, 24);
  assert.equal(logs.verdict, "tie");
  assert.deepEqual(logs.winners, ["lasso", "viem", "direct-sentio"]);
  const erpcLogs = logs.comparisons.find((c) => c.rival === "erpc");
  assert.deepEqual([erpcLogs.main.ahead, erpcLogs.main.behind, erpcLogs.main.direction], [23, 0, "lasso-ahead"]);
  assert.deepEqual([erpcLogs.worstCase.ahead, erpcLogs.worstCase.behind, erpcLogs.worstCase.direction], [23, 1, "lasso-ahead"]);
  assert.deepEqual(logs.affected.map((a) => [a.window, a.pairs]), [[5, "all"]]);
  assert.equal(logs.losses.length, 0);
  assert.deepEqual(logs.unstable, []);

  // Every planned action is counted: 28 windows of 4 rounds, one planned short to 2, 2 actions.
  const lassoLogs = logs.counts.lasso;
  assert.equal(lassoLogs.planned, (27 * 4 + 2) * 2);
  assert.equal(lassoLogs.notRecorded, 3 * 4 * 2, "the missing windows' actions");
  assert.equal(lassoLogs.neverSent, 2 * 2, "the partial window's unsent rounds");
  assert.equal(lassoLogs.scheduled + lassoLogs.notRecorded, lassoLogs.planned);

  assert.equal(item.verdict, "loss");
  assert.ok(item.winners.includes("direct-sentio"));
  const erpcItem = item.comparisons.find((c) => c.rival === "erpc");
  assert.deepEqual([erpcItem.main.ahead, erpcItem.main.behind, erpcItem.main.direction], [11, 12, "none"]);
  const erpcDays = item.dayClustered.comparisons.find((c) => c.rival === "erpc");
  assert.equal(erpcDays.main.direction, "rival-ahead");
  assert.deepEqual(item.unstable, [{ rival: "erpc", windows: "none", days: "rival-ahead" }]);
  assert.equal(item.losses.filter((l) => l.rival === "direct-sentio").length, 24, "every window direct-sentio won is listed");
  assert.equal(item.losses.filter((l) => l.rival === "erpc").length, 12);
});

test("a zero net difference is inconclusive, not a tie", () => {
  const plan = seriesPlan();
  delete plan.schedule.windows[6].plannedShort;
  const runs = new Map();
  for (const w of plan.schedule.windows) {
    // Lasso and viem each miss a different action every window: discordant pairs that cancel.
    runs.set(`${w.id}|base`, windowRun(plan, w, { rounds: 4, useful: (c, wl, round) => !(c === "lasso" && round === 1) && !(c === "viem" && round === 2) }));
  }
  const logs = analyzeSeries({ plan, runs }).chains.base.workloads[0];
  const viem = logs.comparisons.find((c) => c.rival === "viem");
  assert.deepEqual([viem.main.ahead, viem.main.behind, viem.main.zero, viem.identical], [0, 0, 28, false]);
  assert.equal(logs.verdict, "loss", "the others, who never miss, are ahead of Lasso");
  const tied = new Map([...runs].map(([k, r]) => [k, { ...r, actions: r.actions.map((a) => ({ ...a, outcome: a.candidate === "viem" || a.candidate === "lasso" ? "useful" : a.outcome })) }]));
  const viemOnly = analyzeSeries({ plan, runs: tied }).chains.base.workloads[0].comparisons.find((c) => c.rival === "viem");
  assert.equal(viemOnly.identical, true);
});

// A full series in which every rival misses one recent-logs action per window that Lasso answers
// usefully, so Lasso is ahead of all four in every window. `extra(w)` adds options per window.
function aheadSeries(extra = () => ({}), useful = (c, wl, round, action) => c === "lasso" || !(round === 1 && action === 0)) {
  const plan = seriesPlan();
  delete plan.schedule.windows[6].plannedShort;
  const runs = new Map();
  for (const w of plan.schedule.windows) {
    const opts = extra(w);
    if (opts === null) continue;
    runs.set(`${w.id}|base`, windowRun(plan, w, { rounds: 4, useful, ...opts }));
  }
  return { plan, runs };
}
const delayedFor = (candidate) => ({ limiterDelayed: { "recent-logs": { [candidate]: { actions: 1, longestWaitMs: 180 } } } });
const logsOf = (out) => out.chains.base.workloads.find((w) => w.id === "recent-logs");
const rival = (wl, r) => wl.comparisons.find((c) => c.rival === r);

test("the window floor is the smallest n with rivals x 2^(1 - n) under alpha", () => {
  assert.equal(windowFloor(4), 8);
  assert.equal(windowFloor(1), 6);
});

test("a win that survives the worst case stands, with the affected window shown", () => {
  const { plan, runs } = aheadSeries((w) => (w.id === 4 ? delayedFor("erpc") : {}));
  const logs = logsOf(analyzeSeries({ plan, runs }));
  assert.equal(logs.verdict, "win", logs.reason);
  const erpc = rival(logs, "erpc");
  assert.deepEqual([erpc.main.units, erpc.main.ahead, erpc.worstCase.ahead, erpc.worstCase.behind], [27, 27, 27, 1]);
  assert.equal(rival(logs, "viem").main.units, 28, "only the erpc pair is affected");
  assert.deepEqual(logs.affected.map((a) => [a.window, a.pairs, a.counts.erpc.lassoOnly]), [[4, ["erpc"], 1]]);
  assert.match(logs.affected[0].reasons[0], /rate limiter delayed 1 erpc action/);
});

test("a win that does not hold when affected windows count against Lasso is inconclusive", () => {
  const { plan, runs } = aheadSeries((w) => (w.id <= 10 ? delayedFor("erpc") : {}));
  const logs = logsOf(analyzeSeries({ plan, runs }));
  const erpc = rival(logs, "erpc");
  assert.deepEqual([erpc.main.units, erpc.main.direction], [18, "lasso-ahead"]);
  assert.deepEqual([erpc.worstCase.ahead, erpc.worstCase.behind, erpc.worstCase.direction], [18, 10, "none"]);
  assert.equal(logs.verdict, "inconclusive");
  assert.match(logs.reason, /ahead of erpc only while affected windows are left out/);
});

test("a loss stands on the main test even with an affected window", () => {
  // Lasso misses one action a window; direct-sentio never misses. Lasso's own delayed action in
  // window 3 affects every pair.
  const useful = (c, wl, round, action) => !(c === "lasso" && round === 1 && action === 0);
  const { plan, runs } = aheadSeries((w) => (w.id === 3 ? delayedFor("lasso") : {}), useful);
  const logs = logsOf(analyzeSeries({ plan, runs }));
  assert.equal(logs.verdict, "loss");
  assert.ok(logs.winners.includes("direct-sentio"));
  assert.equal(rival(logs, "direct-sentio").main.units, 27);
  assert.deepEqual(logs.affected.map((a) => [a.window, a.pairs]), [[3, "all"]]);
  assert.equal(logs.losses.filter((l) => l.rival === "direct-sentio").length, 28, "the affected window's loss is still listed");
});

test("a window a provider's 429 held is affected for every pair in every workload", () => {
  const { plan, runs } = aheadSeries((w) => (w.id === 6 ? { heldRequests: { publicnode: 3 } } : {}));
  const out = analyzeSeries({ plan, runs });
  for (const wl of out.chains.base.workloads) {
    assert.deepEqual(wl.affected.map((a) => [a.window, a.pairs]), [[6, "all"]], wl.id);
    assert.match(wl.affected[0].reasons[0], /held after a 429 from publicnode \(3\)/);
    for (const c of wl.comparisons) assert.deepEqual([c.main.units, c.worstCase.units, c.worstCase.behind], [27, 28, 1], `${wl.id} ${c.rival}`);
  }
  assert.equal(logsOf(out).verdict, "win");
  assert.equal(out.windows.find((w) => w.id === 6).chains[0].status, "complete");
  assert.deepEqual(out.gaps.partial, []);
});

test("a dispatch-cap stop is affected for every pair and shows each candidate's forwarded calls", () => {
  const calls = { lasso: 410, erpc: 520, viem: 300, "direct-publicnode": 150, "direct-sentio": 120 };
  const { plan, runs } = aheadSeries((w) => (w.id === 8 ? { completed: 3, stopReason: "dispatch budget of 1500 spent", forwardedCalls: calls } : {}));
  const out = analyzeSeries({ plan, runs });
  assert.deepEqual(out.gaps.partial.map((g) => [g.window, g.counted, g.affects, g.forwardedCalls]), [[8, true, "every pair", calls]]);
  for (const wl of out.chains.base.workloads) {
    assert.deepEqual(wl.affected.map((a) => [a.window, a.pairs, a.forwardedCalls]), [[8, "all", calls]], wl.id);
    assert.deepEqual(wl.affected[0].reasons, ["stopped by the dispatch cap: dispatch budget of 1500 spent"], "no candidate is named as the cause");
    for (const c of wl.comparisons) assert.deepEqual([c.main.units, c.worstCase.units, c.worstCase.behind], [27, 28, 1], `${wl.id} ${c.rival}`);
  }
  assert.equal(logsOf(out).verdict, "win", "the win holds with the capped window counted against Lasso");
});

test("a missing window and one a hold file cut short are listed, not worst-cased", () => {
  const { plan, runs } = aheadSeries((w) => (w.id === 10 ? null : w.id === 11 ? { completed: 2, stopReason: "hold file <hold> appeared" } : {}));
  const out = analyzeSeries({ plan, runs, notes: new Map([["10|base", "host asleep"]]) });
  assert.deepEqual(out.gaps.missing.map((g) => [g.window, g.reason]), [[10, "host asleep"]]);
  assert.deepEqual(out.gaps.partial.map((g) => [g.window, g.counted]), [[11, false]]);
  const logs = logsOf(out);
  assert.equal(logs.windowsMatched, 26);
  assert.deepEqual(logs.affected, []);
  const erpc = rival(logs, "erpc");
  assert.deepEqual([erpc.main.units, erpc.worstCase.units, erpc.worstCase.behind], [26, 26, 0]);
  assert.equal(logs.verdict, "win");
  assert.equal(logs.counts.lasso.notRecorded, 4 * 2, "the missing window's planned actions are counted");
});

test("the analysis reads a series directory: a window outside its slot is refused, a run window scored, the rest missing", () => {
  const dir = scratch();
  const now = Date.now();
  const plan = seriesPlan();
  plan.id = "field-series-test";
  plan.chains.base.rounds = 1;
  delete plan.schedule.windows[6].plannedShort;
  plan.schedule.windows = schedule(now - 3 * 3_600_000, ["base"]).map((w, i) => (i === 1 ? { ...w, startUtc: iso(now - 60_000), endUtc: iso(now + 3_600_000) } : w));
  plan.schedule.windows[0].endUtc = iso(now - 2 * 3_600_000);
  for (const c of Object.values(plan.chains)) c.historical.depths = { recent: 5, intermediate: 50, older: 300 };
  const planFile = path.join(dir, "plan.json");
  fs.writeFileSync(planFile, JSON.stringify(plan, null, 2));
  const series = path.join(dir, "series");
  const runWindow = (id) => spawnSync(process.execPath, [LIVE, "--mock", "--plan", planFile, "--window", String(id), "--upstreams", "publicnode,sentio", "--gap-ms", "5", "--out", path.join(series, `window-${id}`)], { encoding: "utf8", timeout: 120_000 });
  const closed = runWindow(1);
  assert.equal(closed.status, 2, closed.stderr);
  assert.match(closed.stderr, /closed at/);
  const early = runWindow(3);
  assert.equal(early.status, 2);
  assert.match(early.stderr, /opens at/);
  const ran = runWindow(2);
  assert.equal(ran.status, 0, ran.stderr);
  const index = JSON.parse(fs.readFileSync(path.join(series, "window-2/index.json"), "utf8"));
  assert.deepEqual([index.window.id, index.chains[0].status], [2, "completed"]);
  const outFile = path.join(dir, "analysis.json");
  const r = spawnSync(process.execPath, [ANALYSIS, "--plan", planFile, "--series", series, "--out", outFile], { encoding: "utf8" });
  assert.equal(r.status, 0, r.stderr);
  const out = JSON.parse(fs.readFileSync(outFile, "utf8"));
  assert.equal(out.gaps.missing.length, 27);
  assert.equal(out.windows.find((w) => w.id === 2).chains[0].status, "complete");
  const logs = out.chains.base.workloads.find((w) => w.id === "recent-logs");
  assert.equal(logs.verdict, "inconclusive", "one window gives no direction");
  assert.ok(logs.counts["direct-publicnode"].scheduled > 0);
  assert.equal(logs.counts.lasso.scheduled, 0, "mock runs have no Lasso, so its planned actions show as not recorded");
});
