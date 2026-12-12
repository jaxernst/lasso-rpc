// Workload scoring: for each case, arm and repeat, the share of scheduled logical reads answered
// fresh and correct within the application deadline, with every upstream call counted against one
// allowance. The spec in workloads/ pins the request side and the scoring rules. README.md, section
// Workloads, explains them.
// Usage: node workload.mjs run <spec name>   runs the spec's cases and arms with run.sh, then scores
//        node workload.mjs <results dir>     scores workload runs already in that directory
import fs from "node:fs";
import path from "node:path";
import crypto from "node:crypto";
import zlib from "node:zlib";
import { spawnSync, execFileSync } from "node:child_process";
import { fileURLToPath, pathToFileURL } from "node:url";
import { headAt, mulberry32 } from "./mock.mjs";

const KIT = path.dirname(fileURLToPath(import.meta.url));
const OUTCOMES = ["fresh", "late", "stale", "wrong", "refused", "timeout", "missed"];
// The runner may start a read up to this long after its scheduled arrival; beyond it the run
// could not keep its own schedule, and the comparison is inconclusive.
const MAX_DISPATCH_LAG_MS = 100;
// Node timers can fire a millisecond before their scheduled time.
const MIN_DISPATCH_LAG_MS = -1;
const EXAMPLES_PER_OUTCOME = 3;

const sha256 = (data) => crypto.createHash("sha256").update(data).digest("hex");

// The arrival trace: a Poisson process at `rate` reads per second (the spec's rate unless given),
// plus client bursts of `length_s` every `every_s` from `first_at_s`, whose extra rate scales with
// `rate`. Each arrival draws its method from `mix`. Times are whole milliseconds from the run start.
export function arrivals(spec, rate = spec.arrivals.rate_per_s) {
  const rand = mulberry32(spec.seed);
  const { bursts } = spec.arrivals;
  const extra = ((bursts?.extra_rate_per_s ?? 0) * rate) / spec.arrivals.rate_per_s;
  const inBurst = (ms) => Boolean(bursts) && ms >= bursts.first_at_s * 1000 &&
    (ms - bursts.first_at_s * 1000) % (bursts.every_s * 1000) < bursts.length_s * 1000;
  const total = spec.mix.reduce((a, [, w]) => a + w, 0);
  const pick = () => {
    let x = rand() * total;
    for (const [method, w] of spec.mix) if ((x -= w) < 0) return method;
    return spec.mix[spec.mix.length - 1][0];
  };
  const out = [];
  // Thinning: draw at the peak rate, keep each draw with probability rate(t) / peak.
  for (let t = 0; ;) {
    t += (-Math.log(1 - rand()) * 1000) / (rate + extra);
    if (t >= spec.duration_s * 1000) return out;
    const burst = inBurst(t);
    if (rand() * (rate + extra) < rate + (burst ? extra : 0)) out.push({ at: Math.round(t), method: pick(), burst });
  }
}
export const traceSha = (trace) => sha256(JSON.stringify(trace));

// A spec in workloads/, by name, and its arrival traces. The runner and the scorer read specs only
// from there, so a run and its score cannot use different files. `trace(rate)` returns the trace at a
// load-sweep level, or the primary trace, and refuses one that no longer hashes to its pinned value.
export function loadSpec(name) {
  if (!/^[\w-]+$/.test(name)) throw new Error(`${name}: give the name of a spec in ${path.join(KIT, "workloads")}`);
  const file = path.join(KIT, "workloads", `${name}.json`);
  const bytes = fs.readFileSync(file);
  const spec = JSON.parse(bytes);
  const pinned = (rate) => (rate === spec.arrivals.rate_per_s ? spec.trace_sha256 : spec.load_sweep?.levels.find((l) => l.rate_per_s === rate)?.trace_sha256);
  const traces = new Map();
  const trace = (rate) => {
    const r = rate ?? spec.arrivals.rate_per_s;
    if (!traces.has(r)) {
      const t = arrivals(spec, r);
      if (!pinned(r)) throw new Error(`${file} pins no arrival trace at ${r} reads per second`);
      if (traceSha(t) !== pinned(r)) throw new Error(`${file}: the trace at ${r} reads per second hashes to ${traceSha(t)}, not the pinned ${pinned(r)}`);
      traces.set(r, t);
    }
    return traces.get(r);
  };
  trace();
  return { file, spec, sha256: sha256(bytes), trace };
}
// Every scenario a spec runs: its cases, then the load-sweep levels that are not cases already.
const specScenarios = (spec) => [...new Set([...spec.cases.map((c) => c.scenario), ...(spec.load_sweep?.levels ?? []).map((l) => l.scenario)])];

function readJsonl(f) {
  let text = null;
  if (fs.existsSync(f)) text = fs.readFileSync(f, "utf8");
  else if (fs.existsSync(f + ".gz")) text = zlib.gunzipSync(fs.readFileSync(f + ".gz")).toString("utf8");
  return text === null ? null : text.split("\n").filter(Boolean).map((l) => JSON.parse(l));
}
const readJson = (f) => { try { return JSON.parse(fs.readFileSync(f, "utf8")); } catch { return null; } };
const pct = (xs, p) => { if (!xs.length) return null; const s = [...xs].sort((a, b) => a - b); return s[Math.min(s.length - 1, Math.ceil((p / 100) * s.length) - 1)]; };
const mean = (xs) => (xs.length ? xs.reduce((a, b) => a + b, 0) / xs.length : null);
const finite = (x) => (Number.isFinite(x) ? x : null);
const countBy = (xs, key) => xs.reduce((a, x) => { const k = key(x); a[k] = (a[k] ?? 0) + 1; return a; }, {});

// The block an answer encodes: the mocks answer balance and nonce reads with the block number as a
// quantity, and eth_call with it as a 32-byte word. Anything else is not a value the chain holds.
function blockOf(method, result) {
  if (typeof result !== "string") return null;
  const re = method === "eth_call" ? /^0x[0-9a-f]{64}$/ : /^0x(0|[1-9a-f][0-9a-f]*)$/;
  return re.test(result) ? Number(BigInt(result)) : null;
}

// The upstream log must match the mock's receipt instance by instance, and every read answered
// with a result must appear in the log. Returns the reasons it does not.
function accountingGaps(calls, receipt, token, answered, callsByTag) {
  if (!receipt) return ["no upstream receipt"];
  if (receipt.token !== token) return ["the upstream receipt is from another mock process"];
  const gaps = [];
  const logged = countBy(calls, (c) => c.inst);
  const loggedTagged = countBy(calls.filter((c) => c.tag), (c) => c.inst);
  for (const inst of new Set([...Object.keys(receipt.instances), ...Object.keys(logged)])) {
    const counted = receipt.instances[inst] ?? { calls: 0, tagged: 0 };
    if ((logged[inst] ?? 0) !== counted.calls || (loggedTagged[inst] ?? 0) !== counted.tagged)
      gaps.push(`the upstream log holds ${logged[inst] ?? 0} calls (${loggedTagged[inst] ?? 0} tagged) to ${inst}, where its receipt counts ${counted.calls} (${counted.tagged})`);
  }
  const unlogged = answered.filter((r) => !callsByTag.get(r.tag)?.length).length;
  if (unlogged) gaps.push(`${unlogged} reads answered with a result have no upstream call in the log`);
  return gaps;
}

// The tag the runner gives the read at `seq`, which every upstream call it causes carries.
function tagOf(method, seq) {
  const s = BigInt(seq).toString(16).padStart(10, "0");
  return method === "eth_call" ? "0x70a08231" + s.padStart(64, "0") : (method === "eth_getBalance" ? "0xb1" : "0xa1") + s.padStart(38, "0");
}

// Reads one candidate's run: its trace, records by scheduled sequence and upstream calls, and the
// reasons, if any, that its comparison is inconclusive whatever the scoring parameters. The trace
// comes from where the run sits in the results (scenario, arm, repeat), and each record must match
// its frozen arrival there, so editing a record's times or swapping runs cannot change a score.
function loadRun(dir, ws, { scenario, arm, runId }) {
  const meta = JSON.parse(fs.readFileSync(path.join(dir, "meta.json"), "utf8"));
  const inconclusive = [];
  const rate = ws.spec.load_sweep?.levels.find((l) => l.scenario === scenario && l.rate_per_s !== ws.spec.arrivals.rate_per_s)?.rate_per_s ?? null;
  let trace = [];
  try { trace = ws.trace(rate ?? undefined); } catch (e) { inconclusive.push(e.message); }
  const token = readJson(path.join(dir, "mock-config.json"))?.token;
  if (meta.scenario !== scenario || meta.candidate !== arm || meta.run_id !== runId || (meta.workload?.arrival_rate_per_s ?? null) !== rate || !String(token).startsWith(`${runId}/${arm}/`))
    inconclusive.push(`the run's metadata or mock token is not for ${runId} ${arm} at ${rate ?? ws.spec.arrivals.rate_per_s} reads per second`);
  if (!Number.isFinite(meta.run_start) || !Number.isFinite(meta.run_end)) inconclusive.push("the run has no finite start and end times");
  const records = readJsonl(path.join(dir, "client.jsonl")) ?? [];
  const lines = readJsonl(path.join(dir, "upstream.jsonl"));
  const bySeq = new Map();
  let unbound = 0;
  for (const r of records.filter((r) => r.t_sched !== undefined)) {
    const a = Number.isInteger(r.seq) ? trace[r.seq] : undefined;
    const bound = a && !bySeq.has(r.seq) && r.t_sched === meta.run_start + a.at && r.method === a.method && r.burst === a.burst && r.tag === tagOf(a.method, r.seq)
      && Number.isFinite(r.t_send) && Number.isFinite(r.t_recv) && r.t_send - r.t_sched >= MIN_DISPATCH_LAG_MS && r.t_recv >= r.t_send;
    if (bound) bySeq.set(r.seq, r);
    else unbound++;
  }
  if (unbound) inconclusive.push(`${unbound} client records do not match their scheduled arrival, or carry missing or out-of-order times`);
  if (meta.error) inconclusive.push(`run error: ${String(meta.error).split("\n")[0]}`);
  if (meta.real || !meta.blocks) inconclusive.push("no independent reference chain");
  if (meta.workload?.spec_sha256 !== ws.sha256) inconclusive.push("the run used a different workload spec");
  if (meta.workload?.trace_sha256 !== traceSha(trace)) inconclusive.push("the run used a different arrival trace");
  const missing = trace.length - trace.filter((_, seq) => bySeq.has(seq)).length;
  if (missing) inconclusive.push(`${missing} scheduled reads have no record`);
  const lagged = [...bySeq.values()].filter((r) => r.t_send - r.t_sched > MAX_DISPATCH_LAG_MS).length;
  if (lagged) inconclusive.push(`the runner started ${lagged} reads more than ${MAX_DISPATCH_LAG_MS} ms late`);

  const outcomes = new Map((lines ?? []).filter((l) => l.kind === "outcome").map((l) => [`${l.inst}:${l.call}`, l.outcome]));
  const calls = (lines ?? []).filter((l) => l.kind === "call")
    .map((l) => ({ t: l.t, inst: l.inst, call: l.call, m: l.m, tag: l.tag, outcome: outcomes.get(`${l.inst}:${l.call}`) ?? "unanswered" }));
  const callsByTag = new Map();
  for (const c of calls) if (c.tag) callsByTag.set(c.tag, [...(callsByTag.get(c.tag) ?? []), c]);
  if (!lines) inconclusive.push("no upstream log");
  else inconclusive.push(...accountingGaps(calls, readJson(path.join(dir, "upstream-receipt.json")), token,
    [...bySeq.values()].filter((r) => r.rpc_ok), callsByTag));

  const clientTags = new Set([...bySeq.values()].map((r) => r.tag));
  const scheduled = trace.length;
  const allowance = ws.spec.budget.allowance_per_scheduled_read * scheduled;
  const clientCalls = calls.filter((c) => clientTags.has(c.tag)).length;
  const budget = {
    calls: calls.length, allowance, calls_per_read: scheduled ? calls.length / scheduled : null, within: calls.length <= allowance,
    client_calls: clientCalls, background_calls: calls.length - clientCalls, failed_calls: calls.filter((c) => c.outcome !== "ok").length,
    background_by_method: countBy(calls.filter((c) => !clientTags.has(c.tag)), (c) => c.m),
    before_workload: calls.filter((c) => c.t < meta.run_start).length, after_workload: calls.filter((c) => c.t > meta.run_end).length,
  };
  return { meta, trace, bySeq, callsByTag, budget, inconclusive };
}

function classify(r, run, { deadline_ms, tolerance_blocks }) {
  const blocks = run.meta.blocks;
  if (r.status === 0 || !r.rpc_ok) {
    if (!run.callsByTag.get(r.tag)?.length) return "missed";
    return r.status === 0 && r.error === "TimeoutError" ? "timeout" : "refused";
  }
  const n = blockOf(r.method, r.result);
  if (n === null || r.data_problem || n > headAt(blocks, r.t_recv)) return "wrong";
  if (n < headAt(blocks, r.t_sched) - tolerance_blocks) return "stale";
  return r.t_recv - r.t_sched > deadline_ms ? "late" : "fresh";
}

// One row per scheduled read, with what it was scored on.
function readRow(run, a, seq, outcome) {
  const r = run.bySeq.get(seq);
  if (!r) return { seq, method: a.method, burst: a.burst, scheduled_ms: a.at, outcome, record: null };
  return { seq, method: r.method, burst: a.burst, scheduled_ms: a.at, outcome, elapsed_ms: r.t_recv - r.t_sched, dispatch_lag_ms: r.t_send - r.t_sched,
    answer_block: r.rpc_ok ? blockOf(r.method, r.result) : null, reference_head_at_arrival: headAt(run.meta.blocks, r.t_sched),
    reference_head_at_answer: headAt(run.meta.blocks, r.t_recv), upstream_calls: run.callsByTag.get(r.tag)?.length ?? 0,
    served_by: r.winner ?? null, status: r.status, error: r.rpc_ok ? r.data_problem ?? null : r.error ?? null };
}

function evaluate(run, params, phases, withDetail = false) {
  const scheduled = run.trace.length;
  const byPhase = (phases ?? []).map((p) => ({ ...p, scheduled: 0, outcomes: Object.fromEntries(OUTCOMES.map((o) => [o, 0])) }));
  const counts = Object.fromEntries(OUTCOMES.map((o) => [o, 0]));
  const usable = [], answered = [], rows = [];
  const arrival = { burst: { scheduled: 0, credited: 0 }, base: { scheduled: 0, credited: 0 } };
  const series = [];
  run.trace.forEach((a, seq) => {
    const r = run.bySeq.get(seq);
    const outcome = r ? classify(r, run, params) : "missed";
    const elapsed = r ? r.t_recv - r.t_sched : Infinity;
    counts[outcome]++;
    usable.push(outcome === "fresh" || outcome === "late" ? elapsed : Infinity);
    if (r && r.status !== 0) answered.push(elapsed);
    const side = arrival[a.burst ? "burst" : "base"];
    side.scheduled++;
    const bucket = (series[Math.floor(a.at / 10_000)] ??= { from_s: Math.floor(a.at / 10_000) * 10, scheduled: 0, credited: 0 });
    bucket.scheduled++;
    if (outcome === "fresh") { side.credited++; bucket.credited++; }
    const phase = byPhase.find((p) => a.at >= p.from_s * 1000 && a.at < p.to_s * 1000);
    if (phase) { phase.scheduled++; phase.outcomes[outcome]++; }
    if (withDetail) rows.push(readRow(run, a, seq, outcome));
  });
  const metrics = {
    scheduled, credited: counts.fresh, score: scheduled ? counts.fresh / scheduled : null, outcomes: counts,
    p50_usable_ms: finite(pct(usable, 50)), p99_usable_ms: finite(pct(usable, 99)), usable_share: scheduled ? usable.filter(Number.isFinite).length / scheduled : null,
    p50_answer_ms: pct(answered, 50), p99_answer_ms: pct(answered, 99), by_arrival: arrival, series_10s: series.filter(Boolean),
    ...(phases ? { by_phase: byPhase } : {}),
  };
  if (!withDetail) return metrics;
  const examples = {};
  for (const row of rows) if (row.outcome !== "fresh" && (examples[row.outcome] ??= []).length < EXAMPLES_PER_OUTCOME) examples[row.outcome].push(row);
  return { ...metrics, examples, rows };
}

// Paired repeats of arm against baseline in one case. A win needs the margin in every repeat and
// the arm inside the allowance in every repeat.
function verdict(pairs, ws) {
  const { min_pp } = ws.spec.win;
  if (pairs.length < ws.spec.repeats || pairs.some(({ a, b }) => !a || !b || a.inconclusive.length || b.inconclusive.length)) return "inconclusive";
  const diffs = pairs.map(({ a, b }) => (a.score - b.score) * 100);
  if (diffs.every((d) => d >= min_pp)) return pairs.every(({ a }) => a.budget.within) ? "win" : "win over budget";
  if (diffs.every((d) => d <= -min_pp)) return pairs.every(({ b }) => b.budget.within) ? "loss" : "loss to an arm over budget";
  if (diffs.every((d) => Math.abs(d) < min_pp)) return "tie";
  return "mixed";
}

function scoreWorkload(resDir, ws, runDirs) {
  const primary = { deadline_ms: ws.spec.deadline_ms, tolerance_blocks: ws.spec.freshness.tolerance_blocks };
  const loaded = [];
  for (const runDir of runDirs) {
    const { scenario, candidates } = JSON.parse(fs.readFileSync(path.join(resDir, runDir, "run.json"), "utf8"));
    const repeat = Number(runDir.match(/-r(\d+)$/)?.[1] ?? 1);
    for (const arm of candidates) {
      const dir = path.join(resDir, runDir, arm);
      if (!fs.existsSync(path.join(dir, "meta.json"))) continue;
      loaded.push({ scenario, arm, repeat, run: runDir, dir, data: loadRun(dir, ws, { scenario, arm, runId: runDir }) });
    }
  }
  const plan = readJson(path.join(resDir, "plan.json"));
  const absent = (plan?.scenarios ?? specScenarios(ws.spec)).filter((s) => specScenarios(ws.spec).includes(s)).flatMap((scenario) =>
    (plan?.candidates ?? ws.spec.arms).flatMap((arm) => Array.from({ length: plan?.repeats ?? ws.spec.repeats }, (_, i) => i + 1)
      .filter((repeat) => !loaded.some((l) => l.scenario === scenario && l.arm === arm && l.repeat === repeat))
      .map((repeat) => ({ scenario, arm, repeat }))));
  // An inconclusive run is unmeasured: it keeps its reasons and raw call counts but gets no score.
  const at = (params) => loaded.map((l) => ({ scenario: l.scenario, arm: l.arm, repeat: l.repeat, run: l.run, dir: l.dir,
    inconclusive: l.data.inconclusive, budget: l.data.budget,
    ...(l.data.inconclusive.length ? { scheduled: l.data.trace.length, score: null }
      : evaluate(l.data, params, ws.spec.cases.find((c) => c.scenario === l.scenario)?.phases, params === primary)) }));
  const measured = (x) => Boolean(x) && x.score !== null;
  const results = at(primary);
  const find = (rows, scenario, arm, repeat) => rows.find((x) => x.scenario === scenario && x.arm === arm && x.repeat === repeat);
  const repeats = Array.from({ length: ws.spec.repeats }, (_, i) => i + 1);
  const loadedRun = (scenario, arm, repeat) => loaded.find((l) => l.scenario === scenario && l.arm === arm && l.repeat === repeat);
  const scenarios = specScenarios(ws.spec).filter((s) => results.some((x) => x.scenario === s));

  // Every read a Lasso arm failed to credit where the baseline credited it, with both raw rows.
  const losses = [];
  const compare = (rows, scenario, arm, base, collect = false) => {
    const pairs = repeats.map((r) => ({ a: find(rows, scenario, arm, r), b: find(rows, scenario, base, r) }));
    const reads = pairs.map(({ a, b }, i) => {
      if (!a?.rows || !b?.rows) return null;
      const lost = a.rows.filter((x, k) => x.outcome !== "fresh" && b.rows[k].outcome === "fresh");
      if (collect) for (const x of lost) {
        const [ra, rb] = [loadedRun(scenario, arm, repeats[i]).data, loadedRun(scenario, base, repeats[i]).data];
        const raw = (run) => { const rec = run.bySeq.get(x.seq); return { client: rec ?? null, upstream: rec ? run.callsByTag.get(rec.tag) ?? [] : [] }; };
        losses.push({ scenario, repeat: repeats[i], arm, baseline: base, seq: x.seq, arm_read: x, baseline_read: b.rows[x.seq], arm_raw: raw(ra), baseline_raw: raw(rb) });
      }
      return { lost: lost.length, won: a.rows.filter((x, k) => x.outcome === "fresh" && b.rows[k].outcome !== "fresh").length };
    });
    return { verdict: verdict(pairs, ws), diff_pp: pairs.map(({ a, b }) => (measured(a) && measured(b) ? (a.score - b.score) * 100 : null)), reads: reads };
  };
  const comparisons = scenarios.flatMap((scenario) => ws.spec.win.arms.flatMap((arm) => ws.spec.win.baselines.map((baseline) =>
    ({ scenario, arm, baseline, ...compare(results, scenario, arm, baseline, true) }))));

  // Each sensitivity point rescores the same records with one scoring parameter moved.
  const baseline = ws.spec.win.baselines[0];
  const grid = [
    ...ws.spec.sensitivity.deadline_ms.map((d) => ({ ...primary, deadline_ms: d })),
    ...ws.spec.sensitivity.tolerance_blocks.map((t) => ({ ...primary, tolerance_blocks: t })),
  ].filter((p, i, all) => all.findIndex((q) => q.deadline_ms === p.deadline_ms && q.tolerance_blocks === p.tolerance_blocks) === i);
  const meanScore = (rows, scenario, arm) => {
    const xs = repeats.map((r) => find(rows, scenario, arm, r));
    return xs.every(measured) ? mean(xs.map((x) => x.score)) : null;
  };
  const sensitivity = grid.map((params) => {
    const rows = params.deadline_ms === primary.deadline_ms && params.tolerance_blocks === primary.tolerance_blocks ? results : at(params);
    return { ...params, scores: Object.fromEntries(scenarios.map((s) => [s, Object.fromEntries(ws.spec.arms.map((a) => [a, meanScore(rows, s, a)]))])),
      verdicts: Object.fromEntries(scenarios.map((s) => [s, Object.fromEntries(ws.spec.win.arms.map((a) => [a, compare(rows, s, a, baseline).verdict]))])) };
  });

  // The load sweep: one case at several arrival rates, and the verdict against the primary baseline at each.
  const loadSweep = ws.spec.load_sweep && ws.spec.load_sweep.levels.filter((l) => scenarios.includes(l.scenario)).map((l) => ({
    rate_per_s: l.rate_per_s, scenario: l.scenario,
    arms: Object.fromEntries(ws.spec.arms.map((a) => {
      const rows = repeats.map((r) => find(results, l.scenario, a, r));
      if (!rows.every(measured)) return [a, { score: null, calls_per_read: null, background_calls: null, within_budget: null }];
      return [a, { score: mean(rows.map((x) => x.score)), calls_per_read: mean(rows.map((x) => x.budget.calls_per_read)), background_calls: mean(rows.map((x) => x.budget.background_calls)),
        within_budget: rows.every((x) => x.budget.within) }];
    })),
    verdicts: Object.fromEntries(ws.spec.win.arms.map((a) => [a, compare(results, l.scenario, a, baseline).verdict])),
  }));

  // What each arm pays in upstream calls for its latency, against the primary baseline.
  const latencyCost = scenarios.flatMap((scenario) => ws.spec.arms.filter((a) => a !== baseline).map((arm) => {
    const pairs = repeats.map((r) => [find(results, scenario, arm, r), find(results, scenario, baseline, r)]);
    if (!pairs.every(([a, b]) => measured(a) && measured(b))) return { scenario, arm, baseline, unmeasured: true };
    const d = (f) => mean(pairs.map(([a, b]) => f(a) - f(b)));
    const both = (f) => pairs.every(([a, b]) => f(a) !== null && f(b) !== null);
    return { scenario, arm, baseline, extra_calls_per_1000_reads: d((x) => x.budget.calls_per_read * 1000),
      p50_usable_ms_change: both((x) => x.p50_usable_ms) ? d((x) => x.p50_usable_ms) : null,
      p99_usable_ms_change: both((x) => x.p99_usable_ms) ? d((x) => x.p99_usable_ms) : null,
      p99_answer_ms_change: d((x) => x.p99_answer_ms), score_pp_change: d((x) => x.score * 100) };
  }));

  const completeClaim = "Every planned run exists, every scheduled read has a record, the upstream log matches the mock's receipt, every answered read reached an upstream, the reference chain is present, and the runner kept its schedule.";
  const checks = results.flatMap((x) => {
    const common = { scenario: x.scenario, candidate: x.arm, repeat: x.repeat, applicable: true };
    const complete = !x.inconclusive.length;
    const out = [
      { id: "workload.complete_trace", claim: completeClaim,
        ...common, status: complete ? "passed" : "incomplete", observed: { scheduled: x.scheduled, reasons: x.inconclusive }, bar: { max_dispatch_lag_ms: MAX_DISPATCH_LAG_MS }, detail: null },
      { id: "workload.within_budget", claim: "All upstream calls, including failed attempts, retries, hedges and background checks, stay within the common allowance.",
        ...common, status: complete ? (x.budget.within ? "passed" : "failed") : "incomplete", observed: x.budget.calls, bar: { max: x.budget.allowance }, detail: x.budget },
    ];
    if (ws.spec.win.arms.includes(x.arm)) {
      const b = find(results, x.scenario, baseline, x.repeat);
      const diff = measured(x) && measured(b) ? (x.score - b.score) * 100 : null;
      const status = !complete || !b || b.inconclusive.length ? "incomplete" : diff >= ws.spec.win.min_pp && x.budget.within ? "passed" : "failed";
      out.push({ id: "workload.fresh_within_deadline", claim: `Delivers at least ${ws.spec.win.min_pp} percentage points more fresh, correct reads within ${ws.spec.deadline_ms} ms than ${baseline}, inside the allowance.`,
        ...common, status, observed: { score: x.score, baseline_score: b?.score ?? null, diff_pp: diff }, bar: { against: baseline, min_pp: ws.spec.win.min_pp }, detail: null });
    }
    return out;
  }).concat(absent.map(({ scenario, arm, repeat }) => ({ id: "workload.complete_trace", claim: completeClaim, scenario, candidate: arm, repeat, applicable: true,
    status: "incomplete", observed: { scheduled: null, reasons: ["no run recorded"] }, bar: { max_dispatch_lag_ms: MAX_DISPATCH_LAG_MS }, detail: null })));
  const missingScenarios = specScenarios(ws.spec).filter((s) => !scenarios.includes(s));
  return { spec: ws.spec, spec_file: path.relative(KIT, ws.file), spec_sha256: ws.sha256, primary, scenarios, missing_scenarios: missingScenarios,
    absent, results, comparisons, sensitivity, load_sweep: loadSweep ?? null, latency_cost: latencyCost, checks, losses };
}

// ---------- tables ----------
// Shown for anything that needs an inconclusive run's score.
const UNMEASURED = "unmeasured";
const pctStr = (x) => (x === null || x === undefined ? "n/a" : `${(x * 100).toFixed(1)}%`);
const ms = (x) => (x === null || x === undefined ? "unbounded" : `${Math.round(x)}`);
const signed = (x, digits = 1) => (x === null || x === undefined ? "n/a" : `${x >= 0 ? "+" : ""}${x.toFixed(digits)}`);
const conditionOf = (spec, scenario) => spec.cases.find((c) => c.scenario === scenario)?.condition
  ?? `${spec.cases.find((c) => c.scenario === spec.load_sweep?.case)?.condition}, ${spec.load_sweep?.levels.find((l) => l.scenario === scenario)?.rate_per_s} reads per second`;

function markdown(w, kit) {
  const { spec } = w;
  const baseline = spec.win.baselines[0];
  const lines = [`# Workload ${spec.name}`, "", spec.label, "",
    `Spec \`${w.spec_file}\` (sha256 ${w.spec_sha256.slice(0, 16)}), arrival trace sha256 ${spec.trace_sha256.slice(0, 16)}.`,
    `Kit commit ${kit?.commit ?? "unknown"}${kit?.modified?.length ? " with local changes" : ""}, Lasso ${kit?.lasso_version ?? "unknown"}.`,
    `Deadline ${spec.deadline_ms} ms from scheduled arrival, freshness tolerance ${spec.freshness.tolerance_blocks} block(s) below the reference head at arrival, allowance ${spec.budget.allowance_per_scheduled_read} upstream calls per scheduled read.`, ""];
  if (spec.order_note) lines.push(spec.order_note, "");
  if (w.missing_scenarios.length) lines.push(`Scenarios with no runs here: ${w.missing_scenarios.join(", ")}.`, "");
  const repeats = Array.from({ length: spec.repeats }, (_, i) => i + 1);
  lines.push("## Fresh, correct reads within the deadline", "",
    "Score per repeat and the worst repeat. Reads that earned no credit are counted by reason, summed over repeats. Client calls carry a scheduled read's tag; background calls are everything else the arm sent upstream (health checks, head polls, probes). Both count against the allowance. p99 usable is the time from scheduled arrival to a fresh, correct answer over every scheduled read, unbounded when more than 1% never got one; p99 answer is over every read that got any answer.", "");
  for (const scenario of w.scenarios) {
    lines.push(`### ${scenario}: ${conditionOf(spec, scenario)}`, "",
      `| arm | ${repeats.map((r) => `r${r}`).join(" | ")} | worst | stale | wrong | late | refused | timeout | never dispatched | client calls/read | background calls | p99 usable ms | p99 answer ms |`,
      `|---|${repeats.map(() => "---:").join("|")}|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|`);
    for (const arm of spec.arms) {
      const rows = repeats.map((r) => w.results.find((x) => x.scenario === scenario && x.arm === arm && x.repeat === r));
      const all = rows.every((x) => x && x.score !== null);
      const sum = (o) => (all ? rows.reduce((a, x) => a + x.outcomes[o], 0) : UNMEASURED);
      const cell = (x) => (!x ? "missing" : x.score === null ? UNMEASURED : `${pctStr(x.score)}${x.budget.within ? "" : " (over budget)"}`);
      const worst = all ? pctStr(Math.min(...rows.map((x) => x.score))) : UNMEASURED;
      const list = (f) => rows.map((x) => (x && x.score !== null ? f(x) : UNMEASURED)).join(", ");
      lines.push(`| ${arm} | ${rows.map(cell).join(" | ")} | ${worst} | ${["stale", "wrong", "late", "refused", "timeout", "missed"].map(sum).join(" | ")} | ${list((x) => (x.budget.client_calls / x.scheduled).toFixed(2))} | ${list((x) => x.budget.background_calls)} | ${list((x) => ms(x.p99_usable_ms))} | ${list((x) => ms(x.p99_answer_ms))} |`);
    }
    lines.push("");
    const phases = spec.cases.find((c) => c.scenario === scenario)?.phases;
    if (phases) {
      lines.push("Credited reads by phase, summed over repeats, with the reasons the rest earned nothing.", "",
        `| arm | ${phases.map((p) => `${p.name} (${p.from_s}-${p.to_s} s)`).join(" | ")} |`, `|---|${phases.map(() => "---").join("|")}|`);
      for (const arm of spec.arms) {
        const present = repeats.map((r) => w.results.find((x) => x.scenario === scenario && x.arm === arm && x.repeat === r));
        const cell = (i) => {
          if (!present.every((x) => x?.by_phase)) return UNMEASURED;
          const sum = (o) => present.reduce((a, x) => a + x.by_phase[i].outcomes[o], 0);
          const total = present.reduce((a, x) => a + x.by_phase[i].scheduled, 0);
          const misses = OUTCOMES.filter((o) => o !== "fresh" && sum(o)).map((o) => `${sum(o)} ${o === "missed" ? "never dispatched" : o}`);
          return `${sum("fresh")}/${total}${misses.length ? ` (${misses.join(", ")})` : ""}`;
        };
        lines.push(`| ${arm} | ${phases.map((_, i) => cell(i)).join(" | ")} |`);
      }
      lines.push("");
    }
  }
  lines.push("## Comparisons", "", `A win needs at least ${spec.win.min_pp} percentage points in every paired repeat, with the arm inside the allowance in each. Reads lost are reads the baseline credited and the arm did not; \`losses.jsonl\` holds each one with both raw rows.`, "",
    "| case | arm | baseline | verdict | difference per repeat (pp) | reads lost per repeat | reads won per repeat |", "|---|---|---|---|---|---|---|");
  for (const x of w.comparisons) lines.push(`| ${x.scenario} | ${x.arm} | ${x.baseline} | ${x.verdict} | ${x.diff_pp.map((d) => (d === null ? UNMEASURED : signed(d))).join(", ")} | ${x.reads.map((r) => r?.lost ?? UNMEASURED).join(", ")} | ${x.reads.map((r) => r?.won ?? UNMEASURED).join(", ")} |`);
  if (w.load_sweep?.length) {
    const flips = spec.win.arms.map((a) => {
      const changes = w.load_sweep.slice(1).filter((l, i) => l.verdicts[a] !== w.load_sweep[i].verdicts[a]);
      return `- ${a}: ${changes.length ? changes.map((l) => `changes to ${l.verdicts[a]} at ${l.rate_per_s} reads per second`).join("; ") : `${w.load_sweep[0].verdicts[a]} at every tested rate`}`;
    });
    lines.push("", `## Load sweep: ${spec.load_sweep.parameter}`, "", `Case ${spec.load_sweep.case} at each rate, mean over repeats. Verdicts against ${baseline}.`, "",
      `| reads per second | ${spec.arms.join(" | ")} | ${spec.win.arms.map((a) => `${a} verdict`).join(" | ")} |`, `|---:|${spec.arms.map(() => "---:").join("|")}|${spec.win.arms.map(() => "---").join("|")}|`);
    for (const l of w.load_sweep) {
      const cell = (a) => { const x = l.arms[a]; return x.score === null ? UNMEASURED : `${pctStr(x.score)}, ${x.calls_per_read.toFixed(2)} calls/read${x.within_budget ? "" : " (over budget)"}`; };
      lines.push(`| ${l.rate_per_s} | ${spec.arms.map(cell).join(" | ")} | ${spec.win.arms.map((a) => l.verdicts[a]).join(" | ")} |`);
    }
    lines.push("", ...flips);
  }
  lines.push("", "## Upstream calls against latency", "", `Mean over repeats, against ${baseline}.`, "",
    "| case | arm | extra calls per 1,000 reads | p50 usable change ms | p99 usable change ms | p99 answer change ms | score change pp |", "|---|---|---:|---:|---:|---:|---:|");
  for (const x of w.latency_cost) lines.push(x.unmeasured ? `| ${x.scenario} | ${x.arm} |${` ${UNMEASURED} |`.repeat(5)}` : `| ${x.scenario} | ${x.arm} | ${signed(x.extra_calls_per_1000_reads, 0)} | ${signed(x.p50_usable_ms_change, 0)} | ${signed(x.p99_usable_ms_change, 0)} | ${signed(x.p99_answer_ms_change, 0)} | ${signed(x.score_pp_change)} |`);
  lines.push("", "## Sensitivity", "", `Mean score over repeats with one scoring parameter moved. Verdicts are against ${baseline}; a starred verdict differs from the primary one.`, "");
  const primaryVerdict = (s, a) => w.sensitivity.find((p) => p.deadline_ms === w.primary.deadline_ms && p.tolerance_blocks === w.primary.tolerance_blocks).verdicts[s][a];
  for (const scenario of w.scenarios) {
    lines.push(`### ${scenario}`, "", `| deadline ms | tolerance blocks | ${spec.arms.join(" | ")} | ${spec.win.arms.map((a) => `${a} verdict`).join(" | ")} |`,
      `|---:|---:|${spec.arms.map(() => "---:").join("|")}|${spec.win.arms.map(() => "---").join("|")}|`);
    for (const p of w.sensitivity) {
      const verdicts = spec.win.arms.map((a) => `${p.verdicts[scenario][a]}${p.verdicts[scenario][a] === primaryVerdict(scenario, a) ? "" : " *"}`);
      lines.push(`| ${p.deadline_ms} | ${p.tolerance_blocks} | ${spec.arms.map((a) => (p.scores[scenario][a] === null ? UNMEASURED : pctStr(p.scores[scenario][a]))).join(" | ")} | ${verdicts.join(" | ")} |`);
    }
    lines.push("");
  }
  const inconclusive = w.results.filter((x) => x.inconclusive.length);
  if (inconclusive.length || w.absent.length) {
    lines.push("## Inconclusive runs", "");
    for (const x of inconclusive) lines.push(`- ${x.run} ${x.arm}: ${x.inconclusive.join("; ")}`);
    for (const x of w.absent) lines.push(`- ${x.scenario}-r${x.repeat} ${x.arm}: no run recorded`);
    lines.push("");
  }
  return lines.join("\n");
}

// ---------- entry points ----------
function releaseVersion(rel) {
  try { return fs.readFileSync(path.join(rel, "releases", "start_erl.data"), "utf8").trim().split(/\s+/)[1] ?? null; } catch { return null; }
}
const incomplete = (workloads) => workloads.some((w) => w.absent.length || w.results.some((x) => x.inconclusive.length));
const writeJsonl = (file, rows) => fs.writeFileSync(file, rows.map((r) => JSON.stringify(r)).join("\n") + (rows.length ? "\n" : ""));

// Scores every workload found in a results directory. Writes workload.json and workload.md there,
// losses.jsonl beside them, and reads.jsonl (one scored row per scheduled read) into each run's arm directory.
export function score(resDir) {
  const runDirs = fs.readdirSync(resDir).filter((d) => fs.existsSync(path.join(resDir, d, "run.json")));
  const byWorkload = new Map();
  for (const d of runDirs) {
    const { candidates } = JSON.parse(fs.readFileSync(path.join(resDir, d, "run.json"), "utf8"));
    const metaFile = candidates.map((c) => path.join(resDir, d, c, "meta.json")).find((f) => fs.existsSync(f));
    const name = metaFile && JSON.parse(fs.readFileSync(metaFile, "utf8")).workload?.name;
    if (name) byWorkload.set(name, [...(byWorkload.get(name) ?? []), d]);
  }
  if (!byWorkload.size) throw new Error(`no workload runs in ${resDir}`);
  const kit = readJson(path.join(resDir, "kit.json"));
  const workloads = [...byWorkload].map(([name, dirs]) => scoreWorkload(resDir, loadSpec(name), dirs.sort()));
  for (const w of workloads) for (const x of w.results) if (x.rows) writeJsonl(path.join(x.dir, "reads.jsonl"), x.rows);
  writeJsonl(path.join(resDir, "losses.jsonl"), workloads.flatMap((w) => w.losses));
  const summary = workloads.map(({ checks: _, losses: __, results, ...w }) =>
    ({ ...w, results: results.map(({ rows: _r, dir: _d, ...x }) => x) }));
  fs.writeFileSync(path.join(resDir, "workload.json"), JSON.stringify({ workload: { kit, workloads: summary }, checks: workloads.flatMap((w) => w.checks) }, null, 2));
  fs.writeFileSync(path.join(resDir, "workload.md"), workloads.map((w) => markdown(w, kit)).join("\n\n"));
  return workloads;
}

function run(specArg) {
  const ws = loadSpec(specArg);
  const out = path.resolve(process.env.OUT || path.join(KIT, "results", `${ws.spec.name}-${new Date().toISOString().replace(/[-:]|\.\d+/g, "")}`));
  const git = (...args) => { try { return execFileSync("git", ["-C", KIT, ...args], { encoding: "utf8" }).trim(); } catch { return null; } };
  const kit = { commit: git("rev-parse", "HEAD"), modified: git("status", "--porcelain", "--", ".")?.split("\n").filter(Boolean) ?? null, node: process.version };
  const env = { ...process.env, OUT: out, CANDIDATES: ws.spec.arms.join(","), REPEATS: String(ws.spec.repeats), DURATION: String(ws.spec.duration_s) };
  const status = spawnSync(path.join(KIT, "run.sh"), [specScenarios(ws.spec).join(",")], { stdio: "inherit", env }).status;
  if (!fs.existsSync(out)) return status;
  const rel = process.env.LASSO_REL || path.join(out, "release", "lasso");
  fs.writeFileSync(path.join(out, "kit.json"), JSON.stringify({ ...kit, lasso_rel: rel, lasso_version: releaseVersion(rel) }, null, 2));
  const workloads = score(out);
  console.log(`workload tables: ${path.join(out, "workload.md")}\nmachine-readable: ${path.join(out, "workload.json")}`);
  return status === 0 && !incomplete(workloads) ? 0 : 1;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [first, second] = process.argv.slice(2);
  if (first === "run") process.exit(run(second ?? "latest-reads"));
  const resDir = path.resolve(first ?? path.join(KIT, "results", "runs"));
  const workloads = score(resDir);
  console.log(`workload tables: ${path.join(resDir, "workload.md")}`);
  process.exit(incomplete(workloads) ? 1 : 0);
}
