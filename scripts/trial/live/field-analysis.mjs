// The one analysis of a field series, frozen with the plan and run once after its last scheduled
// window. A single window is descriptive: its rounds are too few for a directional verdict. Across
// the series, for each chain and workload with the configuration held fixed, each matched window
// gives one sign per rival: the paired difference in useful actions, Lasso minus the rival, over
// actions both have verified. An exact two-sided sign test over windows with a nonzero sign, Holm
// step-down over the rivals at alpha, decides the direction; actions and rounds are never treated
// as independent windows. A tie needs identical useful outcomes on every paired action; a zero net
// difference alone is inconclusive. A workload is inconclusive when, in any matched window, the
// rate limiter delayed a late, wrong or error action of any candidate, as the per-window scorer
// rules. Missing, partial and planned-short windows stay visible, every planned action is counted,
// and every window where a rival came out ahead is listed. As a
// sensitivity check the same test runs on windows clustered by UTC day, and a comparison whose
// day-clustered direction differs from the window-level one is flagged unstable.
//
// Usage: node scripts/trial/live/field-analysis.mjs --plan PLAN.json --series DIR [--out FILE]
// DIR holds one directory per window run with `live.sh --plan PLAN --window N --out DIR/window-N`.
import fs from "node:fs";
import path from "node:path";
import crypto from "node:crypto";
import { fileURLToPath, pathToFileURL } from "node:url";
import { SCORING, VERIFIED, pairedComparison, signTest, holm } from "./score.mjs";
import { loadRun, scoreRun } from "./evidence.mjs";
import { APPS } from "./apps.mjs";
import { fieldWorkloads, validateSchedule, scheduleRunnable, plannedRounds } from "./field.mjs";

export const ANALYSIS_VERSION = 1;
const sign = (x) => (x > 0 ? 1 : x < 0 ? -1 : 0);
const round3 = (x) => Math.round(x * 1000) / 1000;
const INTEGRITY = /answered \d+ requests its proxy never forwarded|call counts disagree/;

export const planCandidates = (plan, chain) => ["lasso", "erpc", "viem", ...plan.chains[chain].upstreams.use.map((u) => `direct-${u}`)];
const planWorkloads = (plan, chain) => [...(chain === "ethereum" ? APPS : []), ...fieldWorkloads(plan, chain)].filter((w) => plan.chains[chain].workloads.includes(w.id));

// One window's run of one chain, scored again with the current code. Returns the scored actions and
// what the analysis needs to place the run in the series, including per workload the candidates
// whose late, wrong or error actions the rate limiter delayed.
export function loadWindowRun(dir) {
  const run = loadRun(dir);
  const scored = scoreRun(run);
  return {
    actions: scored.actions,
    gaps: scored.gaps,
    limiterDelayed: limiterDelayedNotUseful(scored.workloads),
    stopReason: run.provenance.stopReason ?? null,
    completedRounds: scored.completedRounds,
    fingerprint: fingerprint(run.summary),
    startedLateS: run.summary.window?.startedLateS ?? null,
  };
}

// Per workload id, the candidates with limiter-delayed actions that were not useful.
export const limiterDelayedNotUseful = (workloads) => Object.fromEntries(workloads.map((w) => [w.id, Object.fromEntries(w.results
  .filter((r) => r.limiterDelayedNotUseful > 0)
  .map((r) => [r.candidate, { actions: r.limiterDelayedNotUseful, longestWaitMs: r.limiterMaxWaitNotUsefulMs }]))]));

// What must stay fixed across a chain's windows: the scenario and each candidate's version and
// frozen configuration.
export const fingerprint = (summary) => JSON.stringify({ scenario: summary.scenario ?? null, candidates: (summary.candidates ?? []).map((c) => [c.id, c.version, c.config]) });

// The verdict over units (windows or days) for one chain and workload, as the per-window scorer
// decides it over rounds: loss when any rival is significantly ahead of Lasso, win when Lasso is
// significantly ahead of all, tie when each rival is significantly behind or matched Lasso's
// useful outcome on every paired action, otherwise inconclusive.
function decide(rivals, alpha) {
  const ps = rivals.map((r) => r.p);
  const adjusted = holm(ps);
  rivals.forEach((r, i) => {
    r.pHolm = round3(adjusted[i]);
    const significant = adjusted[i] < alpha;
    r.direction = significant && r.ahead > r.behind ? "lasso-ahead" : significant && r.behind > r.ahead ? "rival-ahead" : "none";
  });
  const behind = rivals.filter((r) => r.direction === "rival-ahead").map((r) => r.rival);
  const level = rivals.filter((r) => r.direction !== "lasso-ahead" && r.identical).map((r) => r.rival);
  if (!rivals.length) return { verdict: "inconclusive", winners: [] };
  if (behind.length) return { verdict: "loss", winners: behind };
  if (rivals.every((r) => r.direction === "lasso-ahead")) return { verdict: "win", winners: ["lasso"] };
  if (rivals.every((r) => r.direction === "lasso-ahead" || r.identical)) return { verdict: "tie", winners: ["lasso", ...level] };
  return { verdict: "inconclusive", winners: [] };
}

// Signs per unit from per-window paired comparisons. `units` maps a unit id to the windows in it.
function signsOver(units, perWindow) {
  let ahead = 0, behind = 0, zero = 0, unmatched = 0;
  for (const windows of units.values()) {
    const cs = windows.map((w) => perWindow.get(w)).filter(Boolean);
    const pairs = cs.reduce((n, c) => n + c.pairs, 0);
    if (!pairs) { unmatched++; continue; }
    const s = sign(cs.reduce((n, c) => n + c.lassoOnly - c.otherOnly, 0));
    if (s > 0) ahead++; else if (s < 0) behind++; else zero++;
  }
  return { ahead, behind, zero, unmatched, p: signTest(ahead, behind) };
}

// The series analysis. `runs.get(`${windowId}|${chain}`)` is a loaded window run, or undefined
// when none was recorded; `notes` gives a reason for a missing one.
export function analyzeSeries({ plan, runs, notes = new Map(), alpha = SCORING.alpha }) {
  const windows = plan.schedule.windows;
  const dayOf = (w) => w.startUtc.slice(0, 10);
  const windowRows = windows.map((w) => ({ id: w.id, startUtc: w.startUtc, endUtc: w.endUtc, day: dayOf(w), chains: [] }));
  const chains = {};
  const gaps = { missing: [], partial: [], plannedShort: [], excluded: [] };

  for (const chain of Object.keys(plan.chains)) {
    const candidates = planCandidates(plan, chain);
    const rivals = candidates.filter((c) => c !== "lasso");
    const workloads = planWorkloads(plan, chain);
    // The configuration the chain's first recorded window ran with; later windows must match it.
    let reference = null;
    const included = [];
    for (const [i, w] of windows.entries()) {
      const planned = plannedRounds(plan, w, chain);
      const full = w.chains.includes(chain) ? plan.chains[chain].rounds : 0;
      if (!w.chains.includes(chain)) continue;
      const run = runs.get(`${w.id}|${chain}`);
      const row = { chain, plannedRounds: planned, completedRounds: run?.completedRounds ?? 0 };
      if (planned < full) { row.plannedShort = w.plannedShort.reason; gaps.plannedShort.push({ window: w.id, chain, plannedRounds: planned, of: full, reason: w.plannedShort.reason }); }
      if (!run) {
        row.status = "missing";
        row.reason = notes.get(`${w.id}|${chain}`) ?? "no run recorded";
        gaps.missing.push({ window: w.id, chain, reason: row.reason });
      } else {
        reference ??= run.fingerprint;
        const integrity = run.gaps.filter((g) => INTEGRITY.test(g));
        if (run.fingerprint !== reference) row.excluded = "configuration differs from the chain's first recorded window";
        else if (integrity.length) row.excluded = integrity.join("; ");
        row.status = row.completedRounds < planned || run.stopReason ? "partial" : "complete";
        if (row.status === "partial") gaps.partial.push({ window: w.id, chain, completedRounds: row.completedRounds, plannedRounds: planned, stopReason: run.stopReason });
        if (row.excluded) gaps.excluded.push({ window: w.id, chain, reason: row.excluded });
        else included.push(w.id);
        if (run.startedLateS > 0) row.startedLateS = run.startedLateS;
      }
      windowRows[i].chains.push(row);
    }

    chains[chain] = { candidates, rivals, workloads: [] };
    for (const wl of workloads) {
      const counts = Object.fromEntries(candidates.map((c) => [c, { planned: 0, scheduled: 0, verified: 0, useful: 0, late: 0, wrong: 0, errors: 0, neverSent: 0, unverifiable: 0, notRecorded: 0 }]));
      const perRival = Object.fromEntries(rivals.map((r) => [r, new Map()]));
      const windowSigns = [];
      for (const w of windows) {
        if (!w.chains.includes(chain)) continue;
        const planned = plannedRounds(plan, w, chain) * wl.actions.length;
        const run = runs.get(`${w.id}|${chain}`);
        const byCand = Object.fromEntries(candidates.map((c) => [c, (run?.actions ?? []).filter((a) => a.workload === wl.id && a.candidate === c)]));
        for (const c of candidates) {
          const k = counts[c], mine = byCand[c];
          k.planned += planned;
          k.scheduled += mine.length;
          k.notRecorded += Math.max(0, planned - mine.length);
          for (const a of mine) {
            if (VERIFIED.includes(a.outcome)) k.verified++;
            if (a.outcome === "error") k.errors++; else if (a.outcome in k) k[a.outcome]++;
          }
        }
        if (!included.includes(w.id)) continue;
        const row = { window: w.id, day: dayOf(w) };
        for (const r of rivals) {
          const c = pairedComparison(byCand.lasso, byCand[r]);
          perRival[r].set(w.id, c);
          row[r] = { pairs: c.pairs, lassoOnly: c.lassoOnly, otherOnly: c.otherOnly, sign: c.pairs ? sign(c.lassoOnly - c.otherOnly) : null };
        }
        windowSigns.push(row);
      }
      const byWindow = new Map(included.map((id) => [id, [id]]));
      const byDay = new Map();
      for (const w of windows) if (included.includes(w.id)) byDay.set(dayOf(w), [...(byDay.get(dayOf(w)) ?? []), w.id]);
      const comparisons = rivals.map((r) => {
        const cs = [...perRival[r].values()];
        const lassoOnly = cs.reduce((n, c) => n + c.lassoOnly, 0), otherOnly = cs.reduce((n, c) => n + c.otherOnly, 0), pairs = cs.reduce((n, c) => n + c.pairs, 0);
        return { rival: r, pairs, lassoOnly, otherOnly, identical: pairs > 0 && lassoOnly === 0 && otherOnly === 0, ...signsOver(byWindow, perRival[r]) };
      });
      const days = rivals.map((r, i) => ({ rival: r, identical: comparisons[i].identical, ...signsOver(byDay, perRival[r]) }));
      const limited = included
        .map((id) => ({ window: id, candidates: runs.get(`${id}|${chain}`).limiterDelayed?.[wl.id] ?? {} }))
        .filter((x) => Object.keys(x.candidates).length);
      const limiterReason = limited.length ? `the rate limiter delayed actions that were not useful in windows ${limited.map((x) => x.window).join(", ")}` : null;
      // The comparisons are still decided, so their directions stay visible beside the gap.
      const gated = (d) => (limiterReason ? { verdict: "inconclusive", winners: [] } : d);
      const v = gated(decide(comparisons, alpha));
      const dv = gated(decide(days, alpha));
      for (const c of comparisons) c.p = round3(c.p);
      for (const d of days) d.p = round3(d.p);
      const unstable = comparisons.map((c, i) => ({ rival: c.rival, windows: c.direction, days: days[i].direction })).filter((u) => u.windows !== u.days);
      const losses = windowSigns.flatMap((row) => rivals.filter((r) => row[r].sign === -1).map((r) => ({ window: row.window, rival: r, lassoOnly: row[r].lassoOnly, otherOnly: row[r].otherOnly })));
      chains[chain].workloads.push({
        id: wl.id, verdict: v.verdict, winners: v.winners, reason: limiterReason, dayClustered: { verdict: dv.verdict, winners: dv.winners, comparisons: days },
        unstable, windowsMatched: included.length, comparisons, counts, losses, limiterDelayed: limited, windows: windowSigns,
      });
    }
  }
  return { windows: windowRows, chains, gaps };
}

// Finds each scheduled window's runs under `seriesDir`.
export function loadSeries(plan, seriesDir) {
  const runs = new Map(), notes = new Map();
  for (const w of plan.schedule.windows) {
    const dir = path.join(seriesDir, `window-${w.id}`);
    const indexFile = path.join(dir, "index.json");
    const index = fs.existsSync(indexFile) ? JSON.parse(fs.readFileSync(indexFile, "utf8")) : null;
    for (const chain of w.chains) {
      const key = `${w.id}|${chain}`;
      const entry = index?.chains.find((c) => c.chain === chain);
      if (!index) { notes.set(key, "no run recorded for the window"); continue; }
      if (!entry?.summary) { notes.set(key, entry ? `${entry.status}${entry.reason ? `: ${entry.reason}` : ""}` : "chain absent from the window's index"); continue; }
      runs.set(key, loadWindowRun(path.join(dir, entry.summary.replace(/summary\.json$/, ""))));
    }
  }
  return { runs, notes };
}

async function cli(argv) {
  const arg = (name) => { const i = argv.indexOf(name); return i >= 0 ? argv[i + 1] : undefined; };
  const planFile = arg("--plan"), seriesDir = arg("--series");
  if (!planFile || !seriesDir) { console.error("usage: node scripts/trial/live/field-analysis.mjs --plan PLAN.json --series DIR [--out FILE]"); return 2; }
  const planText = fs.readFileSync(planFile, "utf8");
  const plan = JSON.parse(planText);
  const bad = validateSchedule(plan);
  if (bad.length || !scheduleRunnable(plan)) { console.error(`plan ${plan.id}: ${[...bad, ...(scheduleRunnable(plan) ? [] : ["no frozen schedule"])].join("; ")}`); return 2; }
  const { runs, notes } = loadSeries(plan, seriesDir);
  const self = fs.readFileSync(fileURLToPath(import.meta.url));
  const out = {
    schema: 1, analysisVersion: ANALYSIS_VERSION, scoringVersion: SCORING.version, alpha: SCORING.alpha,
    plan: { id: plan.id, sha256: crypto.createHash("sha256").update(planText).digest("hex") },
    code: { "live/field-analysis.mjs": crypto.createHash("sha256").update(self).digest("hex") },
    ...analyzeSeries({ plan, runs, notes }),
  };
  const text = JSON.stringify(out, null, 2) + "\n";
  if (arg("--out")) fs.writeFileSync(arg("--out"), text);
  for (const [chain, c] of Object.entries(out.chains)) {
    for (const w of c.workloads) console.log(`${chain} ${w.id}: ${w.verdict}${w.winners.length ? ` (${w.winners.join(", ")})` : ""}, ${w.windowsMatched} windows; by UTC day ${w.dayClustered.verdict}${w.unstable.length ? `; unstable against ${w.unstable.map((u) => u.rival).join(", ")}` : ""}; ${w.losses.length} window losses`);
  }
  console.log(`missing ${out.gaps.missing.length}, partial ${out.gaps.partial.length}, planned short ${out.gaps.plannedShort.length}, excluded ${out.gaps.excluded.length}`);
  if (!arg("--out")) console.log(text);
  return 0;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) cli(process.argv.slice(2)).then((code) => process.exit(code), (e) => { console.error(e.stack); process.exit(1); });
