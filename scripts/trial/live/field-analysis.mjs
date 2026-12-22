// The one analysis of a field series, frozen with the plan and run once after its last scheduled
// window. A single window is descriptive: its rounds are too few for a directional verdict, and it
// keeps the per-window scorer's rules. Across the series, for each chain and workload with the
// configuration held fixed, each matched window gives one sign per rival: the paired difference in
// useful actions, Lasso minus the rival, over actions both have verified. An exact two-sided sign
// test over windows with a nonzero sign, Holm step-down over the rivals at alpha, decides the
// direction; actions and rounds are never treated as independent windows.
//
// Missing evidence. A window is affected for a Lasso-rival pair when the rate limiter delayed a
// late, wrong or error action of that rival in the workload; when it delayed one of Lasso's, or a
// provider's 429 or the dispatch cap stopped the window, or a 429 held its requests, the window is
// affected for every pair. A cap stop names no candidate; each one's forwarded calls are shown.
// The main test leaves affected windows out for that pair, and they do not count toward the floor
// (the smallest n with rivals x 2^(1 - n) under alpha). A win must also hold in a worst-case test
// that counts every affected window against Lasso; otherwise it is inconclusive. A loss stands on
// the main test alone. A tie needs identical useful outcomes on every paired verified action,
// affected windows included; a zero net difference alone is inconclusive. A window that never ran,
// or that a host failure, a hold file or its slot closing cut short, is left out without the
// worst-case step and listed as missing or partial.
//
// Every planned action is counted, affected windows are listed with their raw counts beside both
// tests, and every window where a rival came out ahead is listed. As a sensitivity check the main
// test runs on windows clustered by UTC day, and a comparison whose day-clustered direction differs
// from the window-level one is flagged unstable.
//
// Usage: node scripts/trial/live/field-analysis.mjs --plan PLAN.json --series DIR [--out FILE]
// DIR holds one directory per window run with `live.sh --plan PLAN --window N --out DIR/window-N`.
import fs from "node:fs";
import path from "node:path";
import crypto from "node:crypto";
import { fileURLToPath, pathToFileURL } from "node:url";
import { SCORING, VERIFIED, pairedComparison, signTest, holm, directionalPossible } from "./score.mjs";
import { loadRun, scoreRun } from "./evidence.mjs";
import { APPS } from "./apps.mjs";
import { fieldWorkloads, validateSchedule, scheduleRunnable, plannedRounds } from "./field.mjs";

export const ANALYSIS_VERSION = 2;
const sign = (x) => (x > 0 ? 1 : x < 0 ? -1 : 0);
const round3 = (x) => Math.round(x * 1000) / 1000;
const INTEGRITY = /answered \d+ requests its proxy never forwarded|call counts disagree/;
const RATE_STOP = /asked to slow down|asked for a .* pause/;
const CAP_STOP = /dispatch budget of \d+ spent/;

export const planCandidates = (plan, chain) => ["lasso", "erpc", "viem", ...plan.chains[chain].upstreams.use.map((u) => `direct-${u}`)];
const planWorkloads = (plan, chain) => [...(chain === "ethereum" ? APPS : []), ...fieldWorkloads(plan, chain)].filter((w) => plan.chains[chain].workloads.includes(w.id));

// The smallest number of counted windows with which Holm over `rivals` comparisons can reject.
export const windowFloor = (rivals, alpha = SCORING.alpha) => {
  let n = 1;
  while (!directionalPossible(n, rivals, alpha)) n++;
  return n;
};

// Why a run is affected for every pair, or null: it stopped on rate-limit answers or on the dispatch
// cap, or the proxy held requests after a 429.
export function affectsEveryPair({ stopReason, heldRequests = {} }) {
  if (stopReason && RATE_STOP.test(stopReason)) return `stopped by a provider's rate limit: ${stopReason}`;
  if (stopReason && CAP_STOP.test(stopReason)) return `stopped by the dispatch cap: ${stopReason}`;
  const held = Object.entries(heldRequests ?? {}).filter(([, n]) => n > 0);
  return held.length ? `requests held after a 429 from ${held.map(([u, n]) => `${u} (${n})`).join(", ")}` : null;
}

// One window's run of one chain, scored again with the current code. Returns the scored actions and
// what the analysis needs to place the run in the series: per workload the candidates whose late,
// wrong or error actions the rate limiter delayed, whether a 429 or the dispatch cap affected the
// run, and each candidate's forwarded calls.
export function loadWindowRun(dir) {
  const run = loadRun(dir);
  const scored = scoreRun(run);
  return {
    actions: scored.actions,
    gaps: scored.gaps,
    limiterDelayed: limiterDelayedNotUseful(scored.workloads),
    affectsAll: affectsEveryPair(run.provenance),
    forwardedCalls: Object.fromEntries(Object.entries(scored.breakdown).map(([c, b]) => [c, b.total])),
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

// Signs over units (windows or UTC days) for one rival. `units` maps a unit id to its windows and
// `perWindow` holds the window's paired comparison. Affected windows are left out; with `worst`, a
// unit holding one counts against Lasso instead. Units with no paired action are not counted.
function unitSigns(units, perWindow, affected, worst = false) {
  let ahead = 0, behind = 0, zero = 0, unmatched = 0, net = 0;
  for (const windows of units.values()) {
    const kept = windows.filter((w) => !affected.has(w));
    if (worst && kept.length < windows.length) { behind++; continue; }
    const cs = kept.map((w) => perWindow.get(w));
    if (!cs.reduce((n, c) => n + c.pairs, 0)) { unmatched++; continue; }
    const d = cs.reduce((n, c) => n + c.lassoOnly - c.otherOnly, 0);
    net += d;
    if (d > 0) ahead++; else if (d < 0) behind++; else zero++;
  }
  return { units: ahead + behind + zero, ahead, behind, zero, unmatched, net, netDisagrees: sign(net) !== sign(ahead - behind), p: signTest(ahead, behind) };
}

// Holm over one test's p-values, unrounded, marking each comparison's direction.
function direct(tests, alpha) {
  const adjusted = holm(tests.map((t) => t.p));
  tests.forEach((t, i) => {
    const significant = adjusted[i] < alpha;
    t.direction = significant && t.ahead > t.behind ? "lasso-ahead" : significant && t.behind > t.ahead ? "rival-ahead" : "none";
    t.pHolm = round3(adjusted[i]);
    t.p = round3(t.p);
  });
}

// The verdict over one chain and workload. Each rival has a main test, optionally a worst-case test,
// and whether it matched Lasso on every paired verified action.
function decide(rivals, alpha, floor) {
  const none = (reason) => ({ verdict: "inconclusive", winners: [], reason });
  if (!rivals.length) return none("no rivals");
  direct(rivals.map((r) => r.main), alpha);
  if (rivals[0].worstCase) direct(rivals.map((r) => r.worstCase), alpha);
  const behind = rivals.filter((r) => r.main.direction === "rival-ahead").map((r) => r.rival);
  if (behind.length) return { verdict: "loss", winners: behind, reason: `significantly behind ${behind.join(", ")} in the main test` };
  const short = rivals.filter((r) => r.main.units < floor).map((r) => `${r.rival} ${r.main.units}`);
  if (short.length) return none(`fewer than ${floor} counted windows (${short.join(", ")})`);
  const ahead = (r) => r.main.direction === "lasso-ahead" && (!r.worstCase || r.worstCase.direction === "lasso-ahead");
  const fragile = rivals.filter((r) => r.main.direction === "lasso-ahead" && !ahead(r)).map((r) => r.rival);
  if (rivals.every(ahead)) return { verdict: "win", winners: ["lasso"], reason: "significantly ahead of every rival in the main and worst-case tests" };
  if (rivals.every((r) => ahead(r) || r.identical)) {
    const level = rivals.filter((r) => !ahead(r)).map((r) => r.rival);
    return { verdict: "tie", winners: ["lasso", ...level], reason: `identical useful outcomes to ${level.join(", ")} on every paired verified action; ahead of the rest in both tests` };
  }
  if (fragile.length) return none(`ahead of ${fragile.join(", ")} only while affected windows are left out; counted against Lasso, the lead does not hold`);
  return none("no significant direction against every rival");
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
    const floor = windowFloor(rivals.length, alpha);
    const workloads = planWorkloads(plan, chain);
    // The configuration the chain's first recorded window ran with; later windows must match it.
    let reference = null;
    const included = [];
    for (const [i, w] of windows.entries()) {
      if (!w.chains.includes(chain)) continue;
      const planned = plannedRounds(plan, w, chain);
      const full = plan.chains[chain].rounds;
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
        const short = row.completedRounds < planned || Boolean(run.stopReason);
        row.status = short ? "partial" : "complete";
        if (run.affectsAll) row.affectsAll = run.affectsAll;
        if (run.fingerprint !== reference) row.excluded = "configuration differs from the chain's first recorded window";
        else if (integrity.length) row.excluded = integrity.join("; ");
        if (row.excluded) gaps.excluded.push({ window: w.id, chain, reason: row.excluded });
        // A run cut short for any reason but a 429 or the dispatch cap is left out, without the worst case.
        const counted = !row.excluded && (!short || Boolean(run.affectsAll));
        if (short) gaps.partial.push({ window: w.id, chain, completedRounds: row.completedRounds, plannedRounds: planned, stopReason: run.stopReason ?? null, counted, ...(run.affectsAll ? { affects: "every pair", forwardedCalls: run.forwardedCalls ?? null } : {}) });
        if (counted) included.push(w.id);
        if (run.startedLateS > 0) row.startedLateS = run.startedLateS;
      }
      windowRows[i].chains.push(row);
    }

    chains[chain] = { candidates, rivals, floor, workloads: [] };
    for (const wl of workloads) {
      const counts = Object.fromEntries(candidates.map((c) => [c, { planned: 0, scheduled: 0, verified: 0, useful: 0, late: 0, wrong: 0, errors: 0, neverSent: 0, unverifiable: 0, notRecorded: 0 }]));
      const perRival = Object.fromEntries(rivals.map((r) => [r, new Map()]));
      const affectedFor = Object.fromEntries(rivals.map((r) => [r, new Set()]));
      const affected = [];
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
        const delayed = run.limiterDelayed?.[wl.id] ?? {};
        const reasons = [
          ...(run.affectsAll ? [run.affectsAll] : []),
          ...Object.entries(delayed).map(([c, n]) => `the rate limiter delayed ${n.actions} ${c} action${n.actions === 1 ? "" : "s"} that were not useful (longest wait ${n.longestWaitMs} ms)`),
        ];
        const pairs = run.affectsAll || delayed.lasso ? rivals : rivals.filter((r) => delayed[r]);
        const row = { window: w.id, day: dayOf(w) };
        for (const r of rivals) {
          const c = pairedComparison(byCand.lasso, byCand[r]);
          perRival[r].set(w.id, c);
          if (pairs.includes(r)) affectedFor[r].add(w.id);
          row[r] = { pairs: c.pairs, lassoOnly: c.lassoOnly, otherOnly: c.otherOnly, sign: c.pairs ? sign(c.lassoOnly - c.otherOnly) : null, affected: pairs.includes(r) };
        }
        windowSigns.push(row);
        if (pairs.length) affected.push({ window: w.id, pairs: pairs.length === rivals.length ? "all" : pairs, reasons, limiterDelayed: delayed, ...(run.affectsAll ? { forwardedCalls: run.forwardedCalls ?? null } : {}), counts: Object.fromEntries(rivals.map((r) => [r, { pairs: row[r].pairs, lassoOnly: row[r].lassoOnly, otherOnly: row[r].otherOnly }])) });
      }
      const byWindow = new Map(included.map((id) => [id, [id]]));
      const byDay = new Map();
      for (const w of windows) if (included.includes(w.id)) byDay.set(dayOf(w), [...(byDay.get(dayOf(w)) ?? []), w.id]);
      const total = (r) => {
        const cs = [...perRival[r].values()];
        const lassoOnly = cs.reduce((n, c) => n + c.lassoOnly, 0), otherOnly = cs.reduce((n, c) => n + c.otherOnly, 0), pairs = cs.reduce((n, c) => n + c.pairs, 0);
        return { pairs, lassoOnly, otherOnly, net: lassoOnly - otherOnly, identical: pairs > 0 && lassoOnly === 0 && otherOnly === 0 };
      };
      const comparisons = rivals.map((r) => ({
        rival: r, ...total(r), affectedWindows: [...affectedFor[r]],
        main: unitSigns(byWindow, perRival[r], affectedFor[r]),
        worstCase: unitSigns(byWindow, perRival[r], affectedFor[r], true),
      }));
      const days = rivals.map((r) => ({ rival: r, identical: total(r).identical, main: unitSigns(byDay, perRival[r], affectedFor[r]) }));
      const v = decide(comparisons, alpha, floor);
      const dv = decide(days, alpha, floor);
      const unstable = comparisons.map((c, i) => ({ rival: c.rival, windows: c.main.direction, days: days[i].main.direction })).filter((u) => u.windows !== u.days);
      const losses = windowSigns.flatMap((row) => rivals.filter((r) => row[r].sign === -1).map((r) => ({ window: row.window, rival: r, lassoOnly: row[r].lassoOnly, otherOnly: row[r].otherOnly, affected: row[r].affected })));
      chains[chain].workloads.push({
        id: wl.id, verdict: v.verdict, winners: v.winners, reason: v.reason,
        dayClustered: { verdict: dv.verdict, winners: dv.winners, reason: dv.reason, comparisons: days },
        unstable, windowsMatched: included.length, comparisons, affected, counts, losses, windows: windowSigns,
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
    for (const w of c.workloads) console.log(`${chain} ${w.id}: ${w.verdict}${w.winners.length ? ` (${w.winners.join(", ")})` : ""}, ${w.reason}; ${w.windowsMatched} windows, ${w.affected.length} affected; by UTC day ${w.dayClustered.verdict}${w.unstable.length ? `; unstable against ${w.unstable.map((u) => u.rival).join(", ")}` : ""}; ${w.losses.length} window losses`);
  }
  console.log(`missing ${out.gaps.missing.length}, partial ${out.gaps.partial.length}, planned short ${out.gaps.plannedShort.length}, excluded ${out.gaps.excluded.length}`);
  if (!arg("--out")) console.log(text);
  return 0;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) cli(process.argv.slice(2)).then((code) => process.exit(code), (e) => { console.error(e.stack); process.exit(1); });
