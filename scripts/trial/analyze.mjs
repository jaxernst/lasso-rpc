// Reads <results>/<run>/<candidate>/ and writes results.json plus tables.md into <results>.
// Runs named <scenario>-r<N> are repeats of one scenario; the Repeats section reports their spread.
// Rates and means keep full precision in results.json; only the tables round.
// Every bar and result check becomes a verdict check. With a qualification spec (QUALIFY, or the one
// run.sh recorded in plan.json) the verdict is passed, failed or incomplete; without one it is exploratory.
// Exits 2 when a bar fails in an exploratory run or when a qualification fails, and 3 when it is incomplete.
// Usage: [QUALIFY=<name or path>] node analyze.mjs [results dir]
import fs from "node:fs";
import path from "node:path";
import zlib from "node:zlib";
import { fileURLToPath } from "node:url";
import { check, qualify, STATUS } from "./verdict.mjs";

const KIT = path.dirname(fileURLToPath(import.meta.url));
const RES = path.resolve(process.argv[2] || process.env.RESULTS_DIR || path.join(KIT, "results", "runs"));
const SEND = "eth_sendRawTransaction";
const STATE_READS = new Set(["eth_call", "eth_getBalance", "eth_getTransactionCount"]);
const UNTAGGED_CLIENT = ["eth_chainId", "eth_blockNumber", "eth_gasPrice"];
const ORDER = ["direct", "race2", "endpoint", "lasso", "lasso-fastest", "lasso-bf", "lasso-lb", "lasso-learned", "lasso-unlearned"];
// Repeats agree when every metric's spread (max minus min) is within these bounds. README.md explains them.
const TOLERANCE = { success_pp: 1, stale_pp: 1, latency_ms: 5, latency_frac: 0.2, calls_per_request: 0.1 };

// null when the log is absent, which is not the same as a log with no lines.
function readJsonl(f) {
  let text = null;
  if (fs.existsSync(f)) text = fs.readFileSync(f, "utf8");
  else if (fs.existsSync(f + ".gz")) text = zlib.gunzipSync(fs.readFileSync(f + ".gz")).toString("utf8");
  return text === null ? null : text.split("\n").filter(Boolean).map((l) => JSON.parse(l));
}
const pct = (xs, p) => { if (!xs.length) return null; const s = [...xs].sort((a, b) => a - b); return s[Math.min(s.length - 1, Math.ceil((p / 100) * s.length) - 1)]; };
const r1 = (x) => (x === null || x === undefined || Number.isNaN(x) ? null : Math.round(x * 10) / 10);
const mean = (xs) => (xs.length ? xs.reduce((a, b) => a + b, 0) / xs.length : null);
// One record per upstream call, from its arrival line, with the outcome line joined on. A call
// whose outcome never got written (the mock stopped first) is "unanswered".
function upstreamCalls(lines) {
  const outcomes = new Map(lines.filter((l) => l.kind === "outcome").map((l) => [`${l.inst}:${l.call}`, l]));
  return lines.filter((l) => l.kind === "call").map((l) => {
    const response = outcomes.get(`${l.inst}:${l.call}`);
    return { ...l, outcome: response?.outcome ?? "unanswered", responded_at: response?.t };
  });
}
// A client failure is either an error from the endpoint or a result that failed validation.
const errorKey = (r) => (r.rpc_ok ? `invalid result: ${r.data_problem}`
  : typeof r.error === "object" && r.error ? `${r.error.code} ${String(r.error.message).slice(0, 70)}` : `${r.status} ${r.error}`);
const readJson = (f) => (fs.existsSync(f) ? JSON.parse(fs.readFileSync(f, "utf8")) : null);
const count = (xs, key) => xs.reduce((a, x) => { const k = key(x); a[k] = (a[k] || 0) + 1; return a; }, {});
// Results the runner checks against the mock chain: logs, receipts, chain id, send hashes and
// reads at a fixed block. Real endpoints have no mock chain, so only the first three apply there.
const ALWAYS_CHECKED = new Set(["eth_chainId", "eth_getTransactionReceipt", "eth_sendRawTransaction"]);
const fixtureKind = (r, real) => !("batch" in r) &&
  (ALWAYS_CHECKED.has(r.method) || (!real && (r.method === "eth_getLogs" || r.at_block != null)));
const fixtureChecked = (r, real) => r.rpc_ok && fixtureKind(r, real);
// Answered: any HTTP response. RPC success: a JSON-RPC result. Fixture: of the results the runner
// could check, how many were wrong. A wrong result still counts as an RPC success here.
function outcomes(client, real) {
  const checked = client.filter((r) => fixtureChecked(r, real) || r.data_problem);
  const wrong = checked.filter((r) => r.data_problem);
  const answered = client.filter((r) => r.status !== 0).length, results = client.filter((r) => r.rpc_ok).length;
  return {
    requests: client.length,
    availability: { answered, rate: client.length ? answered / client.length : null },
    rpc_success: { results, rate: client.length ? results / client.length : null },
    fixture: { sent: client.filter((r) => fixtureKind(r, real)).length, checked: checked.length, wrong: wrong.length, wrong_rate: checked.length ? wrong.length / checked.length : null,
      by_problem: count(wrong, (r) => r.data_problem.replace(/_\d+_of_\d+/, "_mismatch")) },
  };
}

function latencyStats(recs) {
  const l = recs.map((r) => r.latency_ms);
  return { n: l.length, p50: pct(l, 50), p95: pct(l, 95), p99: pct(l, 99), max: l.length ? Math.max(...l) : null };
}
function windowStats(recs) {
  const ok = recs.filter((r) => r.ok);
  return { requests: recs.length, success_rate: recs.length ? ok.length / recs.length : null, latency_success: latencyStats(ok), latency_all: latencyStats(recs) };
}
const inWindow = (recs, from, to) => recs.filter((r) => r.since_ready_ms >= from && r.since_ready_ms < to);
function series(recs, stepMs, endMs) {
  const out = [];
  for (let t = 0; t < endMs; t += stepMs) { const w = inWindow(recs, t, t + stepMs); out.push({ from_s: t / 1000, n: w.length, ok: w.filter((r) => r.ok).length }); }
  return out;
}

// byTag is null when the upstream log is absent; the upstream fields are then unknown.
function sendStats(sends, byTag, switchMs) {
  const reach = byTag && sends.map((r) => new Set((byTag.get(r.tag) || []).map((u) => u.inst)).size);
  const total = byTag && sends.map((r) => (byTag.get(r.tag) || []).length);
  const out = {
    txs: sends.length, client_success: sends.filter((r) => r.ok).length,
    upstreams_reached_histogram: reach && count(reach, (x) => x), max_upstreams_reached: reach && (reach.length ? Math.max(...reach) : 0),
    mean_upstreams_reached: reach && mean(reach), total_upstream_sends: total && total.reduce((a, b) => a + b, 0),
    max_sends_one_tx: total && (total.length ? Math.max(...total) : 0),
    first_upstream: byTag && count(sends, (r) => ((byTag.get(r.tag) || []).sort((a, b) => a.t - b.t)[0] || {}).inst || "none"),
    latency_all: latencyStats(sends), errors: count(sends.filter((r) => !r.ok), errorKey),
    per_30s: series(sends, 30_000, Math.max(...sends.map((r) => r.since_ready_ms)) + 1),
  };
  if (switchMs !== undefined) {
    const before = sends.filter((r) => r.since_ready_ms < switchMs), after = sends.filter((r) => r.since_ready_ms >= switchMs);
    out.before_switch = { txs: before.length, ok: before.filter((r) => r.ok).length };
    out.after_switch = { txs: after.length, ok: after.filter((r) => r.ok).length };
    out.after_switch_30s = series(after.map((r) => ({ ...r, since_ready_ms: r.since_ready_ms - switchMs })), 30_000, 120_000);
  }
  return out;
}

// The first line of a run's error, without the executable or file a Node error names. The full
// diagnostic stays in the run's meta.json.
const errorSummary = (error) => String(error).split("\n")[0]
  .replace(/\bspawn .+? (E[A-Z0-9]+)\b/, "spawn <executable> $1").replace(/'[^']*'/g, "'<file>'").slice(0, 200);

function analyzeCandidate(dir) {
  const meta = JSON.parse(fs.readFileSync(path.join(dir, "meta.json"), "utf8"));
  const all = (readJsonl(path.join(dir, "client.jsonl")) ?? []).sort((a, b) => a.seq - b.seq);
  const upLines = meta.real ? null : readJsonl(path.join(dir, "upstream.jsonl"));
  const logged = upLines !== null;
  const up = upstreamCalls(upLines ?? []);
  const kind = meta.idle_s ? "idle" : meta.backfill ? "backfill" : "workload";
  // The runner records how many requests it sent; a client log with fewer lines lost records,
  // and its surviving lines are not the whole run. The full error stays in meta.json.
  const clientLog = kind === "idle" ? "not used" : meta.requests === undefined ? "no request count in meta.json"
    : all.length === meta.requests ? "complete" : `client log has ${all.length} of ${meta.requests} requests`;
  const out = { candidate: meta.candidate, kind, evidence: { client_log: clientLog, upstream_log: meta.real ? "real endpoints" : logged ? "present" : "absent" },
    meta: { start_to_healthy_ms: meta.start_to_healthy_ms ?? null, resources_during_run: meta.resources_during_run ?? null,
      load_avg_start: meta.load_avg_start ?? null, load_avg_end: meta.load_avg_end ?? null, switch_since_ready_ms: meta.switch_since_ready_ms ?? null,
      error: meta.error ? errorSummary(meta.error) : null } };

  if (kind === "idle") {
    if (meta.error || !meta.idle_start || !logged) return out;
    const res = JSON.parse(fs.readFileSync(path.join(dir, "resources.json"), "utf8"));
    const idle = up.filter((u) => u.t >= meta.idle_start && u.t <= meta.idle_end);
    const mins = (meta.idle_end - meta.idle_start) / 60000;
    const cpu = res.samples.map((s) => s.cpu_pct).filter((x) => x !== null);
    const rss = res.samples.map((s) => s.rss_mb);
    out.idle = {
      minutes: r1(mins), chains: meta.chains?.length ?? 1, start_to_first_success_ms: res.start_to_first_success_ms, start_to_all_chains_ms: res.start_to_all_chains_ms ?? null,
      total_upstream_calls: idle.length, calls_per_minute: r1(idle.length / mins), calls_per_upstream_per_minute: idle.length / mins / new Set(idle.map((u) => u.inst)).size,
      by_upstream: count(idle, (u) => u.inst), by_method: count(idle, (u) => u.m),
      rss_mb: { first: rss[0], last: rss[rss.length - 1], max: Math.max(...rss), median: pct(rss, 50) },
      cpu_pct: { mean: r1(cpu.reduce((a, b) => a + b, 0) / cpu.length), p50: pct(cpu, 50), max: Math.max(...cpu) },
      processes: res.samples[res.samples.length - 1]?.procs,
    };
    return out;
  }
  if (!all.length) return out;

  const byTag = new Map();
  for (const u of up) if (u.tag) { if (!byTag.has(u.tag)) byTag.set(u.tag, []); byTag.get(u.tag).push(u); }
  // Routing metrics read the upstream trace of tagged requests, so it must account for them: a
  // tagged request that got a JSON-RPC result reached an upstream, and every call made for a tagged
  // request has a known outcome. Otherwise those metrics are unknown. Observed counts need only the log.
  const untraced = all.filter((r) => r.tag && r.rpc_ok && !byTag.has(r.tag)).length;
  const unsettled = all.filter((r) => r.tag).flatMap((r) => byTag.get(r.tag) ?? []).filter((u) => u.outcome === "unanswered").length;
  out.evidence.upstream_trace = !logged ? out.evidence.upstream_log
    : untraced ? `${untraced} tagged requests with a result have no upstream call in the log`
    : unsettled ? `${unsettled} upstream calls for tagged requests have no outcome in the log` : "complete";
  const traced = out.evidence.upstream_trace === "complete";
  const sends = all.filter((r) => r.method === SEND);
  const onlySends = sends.length === all.length;
  const client = onlySends ? all : all.filter((r) => r.method !== SEND);
  const switchMs = meta.switch_since_ready_ms ?? undefined;
  if (sends.length) out.broadcast = sendStats(sends, traced ? byTag : null, switchMs);

  const firstSend = Math.min(...client.map((r) => r.t_send));
  const firstOk = client.filter((r) => r.ok).sort((a, b) => a.t_recv - b.t_recv)[0];
  out.overall = windowStats(client);
  out.first_30s = windowStats(inWindow(client, 0, 30_000));
  out.after_30s = windowStats(client.filter((r) => r.since_ready_ms >= 30_000));
  out.first_success_ms = firstOk ? firstOk.t_recv - firstSend : null;
  out.series_10s = series(client, 10_000, 180_000);
  if (switchMs !== undefined) {
    out.switch = {
      at_ms: switchMs, before: windowStats(client.filter((r) => r.since_ready_ms < switchMs)), after: windowStats(client.filter((r) => r.since_ready_ms >= switchMs)),
      plus30_10s: windowStats(inWindow(client, switchMs + 30_000, switchMs + 40_000)), plus90_10s: windowStats(inWindow(client, switchMs + 90_000, switchMs + 100_000)),
      last_60s: windowStats(client.filter((r) => r.since_ready_ms >= switchMs + 60_000)),
    };
  }
  out.outcomes = outcomes(all, meta.real);
  out.errors = count(client.filter((x) => !x.ok), errorKey);
  out.failures_by_method = count(client.filter((x) => !x.ok), (r) => r.method);

  // Upstream fan-out for tagged client requests (exact: tag appears only in client traffic).
  // Without a complete trace (real endpoints, or a log that is missing or incomplete) these are unavailable.
  const tagged = client.filter((r) => r.tag);
  const fan = tagged.map((r) => (byTag.get(r.tag) || []).length);
  const servedBy = {};
  for (const r of tagged) for (const u of byTag.get(r.tag) || []) { const k = `${u.inst}:${u.outcome}`; servedBy[k] = (servedBy[k] || 0) + 1; }
  out.tagged = !traced ? { requests: tagged.length, upstream_calls: null, calls_per_request: null, fanout_histogram: null, by_upstream_outcome: null }
    : { requests: tagged.length, upstream_calls: fan.reduce((a, b) => a + b, 0), calls_per_request: mean(fan), fanout_histogram: count(fan, (x) => x), by_upstream_outcome: servedBy };
  // Tagged reads after the first 30 s that were sent to an upstream which held them unanswered.
  // A candidate that also asks another upstream at once may still answer such a read quickly.
  const settled = tagged.filter((r) => r.since_ready_ms >= 30_000);
  const sent = settled.filter((r) => (byTag.get(r.tag) || []).some((u) => u.outcome === "hang"));
  out.tagged.sent_to_hang_after_30s = !traced ? null
    : { requests: settled.length, sent: sent.length, rate: settled.length ? sent.length / settled.length : null };
  if (meta.batch_size && !meta.real) {
    const evidenced = client.filter((r) => r.route_evidence).length;
    out.batch_route_evidence = { entries: client.length, evidenced, rate: evidenced / client.length };
  }
  if (traced) {
    const settledCalls = settled.flatMap((r) => byTag.get(r.tag) || []);
    const refused = settledCalls.filter((u) => u.outcome === "error" || u.outcome === "429").length;
    out.tagged.refused_sends_after_30s = {
      requests: settled.length, sends: refused, per_request: settled.length ? refused / settled.length : null,
    };
    out.tagged.up1_send_share_after_30s = settledCalls.length
      ? settledCalls.filter((u) => u.inst === "up1").length / settledCalls.length : null;
    const declared = tagged.filter((r) => {
      if (meta.scenario === "L1d") return STATE_READS.has(r.method) && r.at_block != null && r.head_at_send - r.at_block > 128;
      if (meta.scenario === "D1") return r.method === "eth_getLogs";
      return ["D2", "D2a"].includes(meta.scenario) && r.method === "eth_getTransactionReceipt";
    });
    if (declared.length) {
      const targets = { L1d: ["up1", "up2"], D2a: ["up1", "up2", "up3"] }[meta.scenario] ?? ["up1"];
      const wasted = declared.flatMap((r) => byTag.get(r.tag) || []).filter((u) => targets.includes(u.inst)).length;
      out.tagged.declared_refusal_sends = { requests: declared.length, sends: wasted };
    }
    const stateReads = settled.filter((r) => STATE_READS.has(r.method));
    const fromUp1 = stateReads.filter((r) => {
      if (!r.ok) return false;
      // The mock logs its response before sending it. A measurement hedge starts after
      // Lasso has the client result, so its response cannot be the first successful one.
      const firstResponse = (byTag.get(r.tag) || [])
        .filter((u) => u.outcome === "ok" && u.responded_at <= r.t_recv)
        .sort((a, b) => a.responded_at - b.responded_at)[0];
      return firstResponse?.inst === "up1";
    }).length;
    out.tagged.state_reads_from_up1_after_30s = {
      requests: stateReads.length, from_up1: fromUp1, rate: stateReads.length ? fromUp1 / stateReads.length : null,
    };
  }
  if (switchMs !== undefined && traced) {
    const t = (rs) => mean(rs.map((r) => (byTag.get(r.tag) || []).length));
    out.tagged.calls_per_request_before_switch = t(tagged.filter((r) => r.since_ready_ms < switchMs));
    out.tagged.calls_per_request_after_switch = t(tagged.filter((r) => r.since_ready_ms >= switchMs));
    // Upstream calls for tagged reads sent in the run's last 120 s, and how many went to the
    // upstreams the switch changed.
    const switched = Object.keys(meta.switch ?? {});
    const late = tagged.filter((r) => r.since_ready_ms >= (meta.duration_s - 120) * 1000).flatMap((r) => byTag.get(r.tag) || []);
    const toSwitched = late.filter((u) => switched.includes(u.inst)).length;
    out.tagged.switched_share_last_120s = { calls: late.length, to_switched: toSwitched, rate: late.length ? toSwitched / late.length : null };
  }

  const runStart = firstSend, runEnd = Math.max(...client.map((r) => r.t_recv));
  const inRun = up.filter((u) => !u.tag && u.t >= runStart && u.t <= runEnd);
  out.untagged = !logged ? null : { upstream_by_method: count(inRun, (u) => u.m), client_by_method: count(client.filter((x) => !x.tag), (r) => r.method),
    background_only_methods: Object.fromEntries(Object.entries(count(inRun, (u) => u.m)).filter(([m]) => !UNTAGGED_CLIENT.includes(m))) };
  // Every call the mocks logged, from startup to shutdown, including health checks and monitoring,
  // counted over every client record, sends included. Untagged calls mix monitoring with the
  // untagged client methods a candidate forwards.
  const allStart = Math.min(...all.map((r) => r.t_send)), allEnd = Math.max(...all.map((r) => r.t_recv));
  const duringAll = up.filter((u) => u.t >= allStart && u.t <= allEnd);
  out.upstream_calls = !logged ? null : {
    observed: up.length, during_run: duringAll.length, trace: out.evidence.upstream_trace,
    client_triggered: traced ? all.filter((r) => r.tag).reduce((n, r) => n + (byTag.get(r.tag)?.length ?? 0), 0) : null,
    untagged_during_run: duringAll.filter((u) => !u.tag).length, untagged_client_requests: all.filter((x) => !x.tag).length,
    by_upstream: count(up, (u) => u.inst), by_method: count(up, (u) => u.m),
  };

  // Freshness. Real endpoints have no mock clock, so it is unavailable there.
  const withBlock = client.filter((r) => r.ok && r.served_block !== null && r.served_block !== undefined);
  const stale = withBlock.filter((r) => r.lag_blocks > 1);
  const byRecv = [...withBlock].sort((a, b) => a.t_recv - b.t_recv);
  let max = -Infinity, back = 0, backGt1 = 0;
  for (const r of byRecv) { if (r.served_block < max) { back++; if (max - r.served_block > 1) backGt1++; } max = Math.max(max, r.served_block); }
  const lags = withBlock.map((r) => r.lag_blocks);
  out.freshness = meta.real ? { reads_with_block: null, stale_reads: null, stale_rate: null, stale_by_method: null, max_lag_blocks: null, backwards_any: null, backwards_gt1: null }
    : { reads_with_block: withBlock.length, stale_reads: stale.length, stale_rate: withBlock.length ? stale.length / withBlock.length : null, stale_by_method: count(stale, (r) => r.method),
      max_lag_blocks: lags.length ? Math.max(...lags) : null, backwards_any: back, backwards_gt1: backGt1 };
  if (switchMs !== undefined && !meta.real) {
    const rate = (recs) => { const n = recs.length; return { n, stale: recs.filter((r) => r.lag_blocks > 1).length }; };
    out.freshness.before_switch = rate(withBlock.filter((r) => r.since_ready_ms < switchMs));
    out.freshness.after_switch_10s = Array.from({ length: 12 }, (_, i) => rate(inWindow(withBlock, switchMs + i * 10_000, switchMs + (i + 1) * 10_000)));
  }

  if (meta.backfill) {
    const passes = Object.values(client.reduce((a, r) => { (a[r.pass] ||= []).push(r); return a; }, {}));
    const wall = passes.map((p) => Math.max(...p.map((r) => r.t_recv)) - Math.min(...p.map((r) => r.t_send)));
    out.backfill = { ...meta.backfill, windows: client.length, windows_ok: client.filter((r) => r.ok).length, passes: passes.length,
      complete_passes: passes.filter((p) => p.every((r) => r.ok)).length, pass_wall_ms: { p50: pct(wall, 50), max: wall.length ? Math.max(...wall) : null } };
  }
  if (client.some((r) => r.winner)) out.race_winners = count(client.filter((x) => x.winner), (r) => r.winner);
  return out;
}

const results = { generated_at: new Date().toISOString(), scenarios: {} };
const runNames = fs.readdirSync(RES).filter((d) => fs.statSync(path.join(RES, d)).isDirectory())
  .sort((a, b) => a.localeCompare(b, "en", { numeric: true }));
for (const run of runNames) {
  const cands = fs.readdirSync(path.join(RES, run)).filter((d) => fs.existsSync(path.join(RES, run, d, "meta.json")));
  if (!cands.length) continue;
  results.scenarios[run] = Object.fromEntries(cands.sort((a, b) => ORDER.indexOf(a) - ORDER.indexOf(b)).map((c) => [c, analyzeCandidate(path.join(RES, run, c))]));
}

// ---------- Markdown ----------
const f = (x, d = "") => (x === null || x === undefined ? "n/a" : `${x}${d}`);
const f3 = (x) => (x === null || x === undefined ? "n/a" : String(Math.round(x * 1000) / 1000));
const pc = (x) => (x === null || x === undefined ? "n/a" : `${(x * 100).toFixed(1)}%`);
const hist = (h) => (h ? Object.entries(h).map(([k, v]) => `${k}: ${v}`).join(", ") : "n/a");
const READ_HEAD = "| candidate | success | success 0-30 s | success after 30 s | first success ms | p50 | p95 | p99 | max | upstream calls per tagged request | sent to a hung upstream after 30 s | stale reads | backwards (>1 block) |\n|---|---|---|---|---|---|---|---|---|---|---|---|---|\n";
// Why a candidate's run cannot count as evidence, or null when it can. Bars, result checks,
// repeats and tables all use this one judgment.
const problemOf = (a) => {
  if (a.meta.error) return `run failed: ${a.meta.error}`;
  if (a.kind === "idle") return a.idle ? null : a.evidence.upstream_log === "absent" ? "upstream log absent" : "no idle measurement";
  if (a.evidence.client_log !== "complete") return a.evidence.client_log;
  return a.overall ? null : "no client records";
};
const failed = (a) => problemOf(a) !== null;
const failedRow = (c, a) => `| ${c} | ${problemOf(a)} |\n`;
const readRow = (c, a) => {
  if (failed(a)) return failedRow(c, a);
  const l = a.overall.latency_success, fr = a.freshness;
  return `| ${c} | ${pc(a.overall.success_rate)} | ${pc(a.first_30s.success_rate)} | ${pc(a.after_30s.success_rate)} | ${f(a.first_success_ms)} | ${f(l.p50)} | ${f(l.p95)} | ${f(l.p99)} | ${f(l.max)} | ${f3(a.tagged.calls_per_request)} | ${sentCell(a.tagged.sent_to_hang_after_30s)} | ${fr.stale_reads === null ? "n/a" : `${fr.stale_reads} (${pc(fr.stale_rate)})`} | ${fr.backwards_any === null ? "n/a" : `${fr.backwards_any} (${fr.backwards_gt1})`} |\n`;
};
const sentCell = (w) => (w ? `${w.sent}/${w.requests} (${pc(w.rate)})` : "n/a");
const switchedCell = (w) => (w ? `${w.to_switched}/${w.calls} (${pc(w.rate)})` : "n/a");
const BACKFILL_HEAD = "| candidate | windows ok | complete passes | upstream calls per window | window p50 / p95 ms | pass wall time p50 / max s | upstream calls by upstream and outcome | client errors |\n|---|---|---|---|---|---|---|---|\n";
const secs = (ms) => (ms === null || ms === undefined ? "n/a" : (ms / 1000).toFixed(1));
const backfillRow = (c, a) => {
  if (failed(a) || !a.backfill) return failedRow(c, a);
  const b = a.backfill, l = a.overall.latency_success;
  const outcomes = Object.entries(a.tagged.by_upstream_outcome ?? {}).sort().map(([k, v]) => `${k} ${v}`).join(", ");
  const errs = Object.entries(a.errors).map(([k, v]) => `${k}: ${v}`).join("; ") || "none";
  return `| ${c} | ${b.windows_ok}/${b.windows} (${pc(b.windows_ok / b.windows)}) | ${b.complete_passes}/${b.passes} | ${f3(a.tagged.calls_per_request)} | ${f(l.p50)} / ${f(l.p95)} | ${secs(b.pass_wall_ms.p50)} / ${secs(b.pass_wall_ms.max)} | ${outcomes} | ${errs} |\n`;
};
const SEND_HEAD = "| candidate | client success | upstreams reached per tx (histogram) | max reached | total upstream sends | first upstream per tx | p50 / max latency ms |\n|---|---|---|---|---|---|---|\n";
const OUTCOME_HEAD = "| candidate | answered | JSON-RPC results | checked results wrong | upstream calls: client-triggered / untagged in run / all observed |\n|---|---|---|---|---|\n";
const outcomeRow = (c, a) => {
  if (failed(a)) return "";
  const o = a.outcomes, u = a.upstream_calls;
  const wrong = o.fixture.checked ? `${o.fixture.wrong}/${o.fixture.checked}${o.fixture.wrong ? ` (${hist(o.fixture.by_problem)})` : ""}` : "none checked";
  return `| ${c} | ${o.availability.answered}/${o.requests} | ${o.rpc_success.results}/${o.requests} | ${wrong} | ${u ? `${f(u.client_triggered)} / ${u.untagged_during_run} / ${u.observed}` : "n/a"} |\n`;
};
const outcomeTable = (entries) => `\nAnswers, result checks and upstream calls:\n\n${OUTCOME_HEAD}${entries.map(([c, a]) => outcomeRow(c, a)).join("")}`;
const controlOf = (run) => readJson(path.join(RES, run, "run.json"))?.identity?.scenario?.control ?? null;
const sendRow = (c, b) => `| ${c} | ${b.client_success}/${b.txs} | ${hist(b.upstreams_reached_histogram)} | ${f(b.max_upstreams_reached)} | ${f(b.total_upstream_sends)} | ${hist(b.first_upstream)} | ${f(b.latency_all.p50)} / ${f(b.latency_all.max)} |\n`;

let md = "";
for (const [run, cands] of Object.entries(results.scenarios)) {
  md += `\n### ${run}${controlOf(run) ? ` (intentional bad control: ${controlOf(run)})` : ""}\n\n`;
  const entries = Object.entries(cands);
  const kind = entries[0]?.[1].kind;
  if (kind === "idle") {
    md += "| candidate | chains | start to first success | start to all chains | idle upstream calls/min | per upstream per min | methods (10 min) | RSS MB median (max) | CPU % mean (max) |\n|---|---|---|---|---|---|---|---|---|\n";
    for (const [c, a] of entries) {
      const i = a.idle;
      md += failed(a) ? failedRow(c, a)
        : `| ${c} | ${i.chains} | ${i.start_to_first_success_ms} ms | ${f(i.start_to_all_chains_ms, " ms")} | ${i.calls_per_minute} | ${f3(i.calls_per_upstream_per_minute)} | ${Object.entries(i.by_method).map(([k, v]) => `${k} ${v}`).join(", ")} | ${i.rss_mb.median} (${i.rss_mb.max}) | ${i.cpu_pct.mean} (${i.cpu_pct.max}) |\n`;
    }
    continue;
  }
  if (kind === "backfill") {
    md += BACKFILL_HEAD;
    for (const [c, a] of entries) md += backfillRow(c, a);
    md += outcomeTable(entries);
    continue;
  }
  const good = entries.filter(([, a]) => !failed(a)).map(([, a]) => a);
  const onlySends = good.length > 0 && good.every((a) => a.broadcast && a.broadcast.txs === a.overall.requests);
  if (!onlySends) { md += READ_HEAD; for (const [c, a] of entries) md += readRow(c, a); }
  if (Object.values(cands).some((a) => a.freshness?.after_switch_10s?.some((w) => w.stale))) {
    md += "\nStale reads of reads with a block, before the switch and per 10 s after it:\n\n| candidate | before | " + Array.from({ length: 12 }, (_, i) => `+${i * 10} s`).join(" | ") + " |\n|---|---|" + "---|".repeat(12) + "\n";
    for (const [c, a] of Object.entries(cands)) if (a.freshness?.after_switch_10s) md += `| ${c} | ${a.freshness.before_switch.stale}/${a.freshness.before_switch.n} | ${a.freshness.after_switch_10s.map((w) => `${w.stale}/${w.n}`).join(" | ")} |\n`;
  }
  if (Object.values(cands).some((a) => a.broadcast)) {
    if (!onlySends) md += "\nSends:\n\n";
    md += SEND_HEAD;
    for (const [c, a] of entries) md += failed(a) ? (onlySends ? failedRow(c, a) : "") : a.broadcast ? sendRow(c, a.broadcast) : "";
    const withWindows = Object.entries(cands).filter(([, a]) => a.broadcast && !onlySends);
    if (withWindows.length) {
      const sw = withWindows.some(([, a]) => a.broadcast.after_switch_30s);
      md += sw ? "\nSends delivered before the switch, after it, and per 30 s after it:\n\n| candidate | before switch | after switch | +0-30 s | +30-60 s | +60-90 s | +90-120 s |\n|---|---|---|---|---|---|---|\n"
        : "\nSends delivered per 30 s window:\n\n| candidate | 0-30 s | 30-60 s | 60-90 s | 90-120 s | 120-150 s | 150-180 s |\n|---|---|---|---|---|---|---|\n";
      for (const [c, a] of withWindows) {
        const b = a.broadcast;
        md += sw ? `| ${c} | ${b.before_switch.ok}/${b.before_switch.txs} | ${b.after_switch.ok}/${b.after_switch.txs} | ${b.after_switch_30s.map((w) => `${w.ok}/${w.n}`).join(" | ")} |\n`
          : `| ${c} | ${b.per_30s.slice(0, 6).map((w) => `${w.ok}/${w.n}`).join(" | ")} |\n`;
      }
    }
  }
  if (Object.values(cands).some((a) => a.switch)) {
    md += "\nReads around the fault switch (10 s windows start 30 s and 90 s after the switch):\n\n| candidate | before switch | after switch | 30-40 s after | 90-100 s after | last 60 s | calls per tagged request before / after | calls to switched upstreams in the last 120 s |\n|---|---|---|---|---|---|---|---|\n";
    for (const [c, a] of Object.entries(cands)) {
      const s = a.switch; if (!s) continue;
      md += `| ${c} | ${pc(s.before.success_rate)} | ${pc(s.after.success_rate)} | ${pc(s.plus30_10s.success_rate)} | ${pc(s.plus90_10s.success_rate)} | ${pc(s.last_60s.success_rate)} | ${f3(a.tagged.calls_per_request_before_switch)} / ${f3(a.tagged.calls_per_request_after_switch)} | ${switchedCell(a.tagged.switched_share_last_120s)} |\n`;
    }
  }
  md += outcomeTable(entries);
}

// Repeats: runs group by scenario, from a <scenario>-r<N> name or the run's run.json. run.sh
// writes plan.json with the scenarios, candidates and repeat count, and the runner writes
// run.json with the candidates it was asked for, so a missing or failed run marks its group
// incomplete instead of dropping out of the comparison.
const plan = readJson(path.join(RES, "plan.json"));
const groups = {};
for (const run of runNames) {
  const s = run.match(/^(.+)-r(\d+)$/)?.[1] ?? readJson(path.join(RES, run, "run.json"))?.scenario;
  if (s) (groups[s] ||= new Set()).add(run);
}
for (const s of plan?.scenarios ?? []) for (let i = 1; i <= plan.repeats; i++) (groups[s] ||= new Set()).add(`${s}-r${i}`);
results.repeats = {};
const range = (xs) => { const v = xs.filter((x) => x !== null && x !== undefined); return v.length ? { min: Math.min(...v), max: Math.max(...v) } : null; };
const show = (r, fmt) => (r ? (r.min === r.max ? fmt(r.min) : `${fmt(r.min)} to ${fmt(r.max)}`) : "n/a");
const candidatesFor = (s, runs) => {
  const planned = plan?.scenarios?.includes(s) ? plan.candidates : [];
  const asked = new Set([...planned, ...runs.flatMap((r) => [...(readJson(path.join(RES, r, "run.json"))?.candidates ?? []), ...Object.keys(results.scenarios[r] ?? {})])]);
  return [...asked].sort((a, b) => ORDER.indexOf(a) - ORDER.indexOf(b));
};
const repeatGroups = Object.entries(groups).map(([s, runs]) => [s, [...runs].sort((a, b) => a.localeCompare(b, "en", { numeric: true }))])
  .filter(([, runs]) => !runs.some((r) => Object.values(results.scenarios[r] ?? {}).some((a) => a.kind === "idle")));
if (repeatGroups.length) {
  md += "\n## Repeats\n\nEach cell is the lowest and highest value across repeats. A row agrees when success and stale reads stay within " +
    `${TOLERANCE.success_pp} percentage point, p50 and p95 within the larger of ${TOLERANCE.latency_ms} ms and ${TOLERANCE.latency_frac * 100}% of the lowest value, ` +
    `and upstream calls per request within ${TOLERANCE.calls_per_request}. A row is incomplete when any repeat is missing or failed.\n`;
  for (const [s, runs] of repeatGroups) {
    const cands = candidatesFor(s, runs);
    md += `\n### ${s} (${runs.length} ${runs.length === 1 ? "run" : "runs"})\n\n| candidate | success | p50 ms | p95 ms | stale reads | upstream calls per request | agree |\n|---|---|---|---|---|---|---|\n`;
    results.repeats[s] = {};
    for (const c of cands) {
      const status = runs.map((r) => {
        const a = results.scenarios[r]?.[c];
        return { run: r, a, problem: !a ? "missing" : problemOf(a) };
      });
      const rs = status.filter((x) => !x.problem).map((x) => x.a);
      const spread = {
        runs: runs.length, valid_runs: rs.length, success: range(rs.map((a) => a.overall.success_rate)), p50: range(rs.map((a) => a.overall.latency_success.p50)),
        p95: range(rs.map((a) => a.overall.latency_success.p95)), stale: range(rs.map((a) => a.freshness.stale_rate)), calls_per_request: range(rs.map((a) => a.tagged.calls_per_request)),
      };
      const width = (r) => (r ? r.max - r.min - 1e-9 : 0);
      const latOk = (r) => !r || width(r) <= Math.max(TOLERANCE.latency_ms, TOLERANCE.latency_frac * r.min);
      const misses = [
        width(spread.success) * 100 > TOLERANCE.success_pp && "success", !latOk(spread.p50) && "p50", !latOk(spread.p95) && "p95",
        width(spread.stale) * 100 > TOLERANCE.stale_pp && "stale", width(spread.calls_per_request) > TOLERANCE.calls_per_request && "calls",
      ].filter(Boolean);
      const problems = status.filter((x) => x.problem).map((x) => `${x.run.replace(`${s}-`, "")} ${x.problem}`);
      spread.incomplete = problems;
      spread.agree = problems.length || runs.length < 2 ? null : misses.length === 0;
      results.repeats[s][c] = spread;
      const agree = problems.length ? `incomplete: ${problems.join(", ")}` : runs.length < 2 ? "one run" : misses.length ? `no: ${misses.join(", ")}` : "yes";
      md += `| ${c} | ${show(spread.success, pc)} | ${show(spread.p50, f)} | ${show(spread.p95, f)} | ${show(spread.stale, pc)} | ${show(spread.calls_per_request, f3)} | ${agree} |\n`;
    }
  }
}
// Expected outcomes: expected.json holds bars per scenario and candidate, each a metric with a min
// or max. Each repeat is its own check: met, missed, or incomplete when the run is missing or failed
// or the metric was not measured. A bar fails when any repeat misses it.
const METRICS = {
  stale_rate: { label: "stale reads", value: (a) => a.freshness?.stale_rate },
  sent_to_hang_after_30s: { label: "sent to a hung upstream after 30 s", value: (a) => a.tagged?.sent_to_hang_after_30s?.rate },
  success_after_30s: { label: "success after 30 s", value: (a) => a.after_30s?.success_rate },
  success_after_switch_60s: { label: "success starting 60 s after the switch", value: (a) => a.switch?.last_60s?.success_rate },
  state_reads_from_up1_after_30s: { label: "state reads served by up1 after 30 s", value: (a) => a.tagged?.state_reads_from_up1_after_30s?.rate },
  switched_share_last_120s: { label: "calls to switched upstreams in the last 120 s", value: (a) => a.tagged?.switched_share_last_120s?.rate },
  refused_sends_after_30s: { label: "refused sends per tagged request after 30 s", value: (a) => a.tagged?.refused_sends_after_30s?.per_request, format: f3 },
  up1_send_share_after_30s: { label: "share of tagged sends to up1 after 30 s", value: (a) => a.tagged?.up1_send_share_after_30s },
  p95_after_30s: { label: "p95 successful latency after 30 s (ms)", value: (a) => a.after_30s?.latency_success.p95, format: f3 },
  declared_refusal_sends: { label: "sends to a provider declared to refuse the request", value: (a) => a.tagged?.declared_refusal_sends?.sends, format: f3 },
  batch_route_evidence: { label: "batch entries with per-entry route evidence", value: (a) => a.batch_route_evidence?.rate },
  sends_delivered: { label: "sends delivered", value: (a) => (a.broadcast ? a.broadcast.client_success / a.broadcast.txs : null) },
};
const pp = (x) => (x === null || x === undefined ? "n/a" : `${(x * 100).toFixed(1)} pp`);
const metricFormat = (metric, against) => metric.format ?? (against ? pp : pc);
const EXPECTED = readJson(path.join(KIT, "expected.json")) ?? {};
const repeatOf = (run) => Number(run.match(/-r(\d+)$/)?.[1] ?? 1);
const sortedRuns = (runSet) => [...runSet].sort((a, b) => a.localeCompare(b, "en", { numeric: true }));
const checks = [];
results.expected = [];
for (const [s, runSet] of Object.entries(groups)) {
  if (!EXPECTED[s]) continue;
  const runs = sortedRuns(runSet);
  const cands = candidatesFor(s, runs);
  for (const [c, bars] of Object.entries(EXPECTED[s])) {
    if (!cands.includes(c)) continue;
    for (const [key, bound] of Object.entries(bars)) {
      const metric = bound.metric ?? key;
      const m = METRICS[metric];
      if (!m) throw new Error(`expected.json: unknown metric ${metric} for ${s} ${c}`);
      const format = metricFormat(m, bound.against);
      const meets = (v) => (bound.min === undefined || v >= bound.min) && (bound.max === undefined || v <= bound.max);
      const repeats = runs.map((r) => {
        const candidates = results.scenarios[r];
        const a = candidates?.[c];
        if (!a || failed(a)) return { run: r, value: null, problem: a ? problemOf(a) : "run missing" };
        const measured = m.value(a) ?? null;
        if (measured === null) return { run: r, value: null, problem: (a.evidence.upstream_trace ?? "complete") === "complete" ? "not measured" : `not measured: ${a.evidence.upstream_trace}` };
        if (!bound.against) return { run: r, value: measured, problem: null };
        const reference = candidates?.[bound.against];
        if (!reference || failed(reference)) return { run: r, value: null, problem: `reference ${bound.against} missing or failed` };
        const baseline = m.value(reference) ?? null;
        return baseline === null ? { run: r, value: null, problem: `reference ${bound.against} not measured` }
          : { run: r, value: measured - baseline, problem: null };
      }).map((x) => ({ ...x, status: x.problem ? STATUS.incomplete : meets(x.value) ? STATUS.passed : STATUS.failed }));
      const bar = [m.label, bound.against && `minus ${bound.against}`, bound.min !== undefined && `at least ${format(bound.min)}`, bound.max !== undefined && `at most ${format(bound.max)}`].filter(Boolean).join(" ");
      const status = repeats.some((x) => x.status === STATUS.failed) ? STATUS.failed : repeats.some((x) => x.problem) ? STATUS.incomplete : STATUS.passed;
      results.expected.push({ scenario: s, candidate: c, key, metric, ...bound, bar, repeats, status });
      for (const x of repeats) {
        checks.push(check({ id: `bar.${key}`, claim: bar, scenario: s, candidate: c, repeat: repeatOf(x.run), applicable: !x.problem,
          status: x.status, observed: x.value, bar: { metric, ...bound }, detail: x.problem }));
      }
    }
  }
}
if (results.expected.length) {
  md += "\n## Expected outcomes\n\nBars from `expected.json`. A bar passes when every repeat meets it, fails when any repeat misses it, and is incomplete otherwise.\n\n| scenario | candidate | bar | measured across repeats | result |\n|---|---|---|---|---|\n";
  for (const e of results.expected) {
    const problems = e.repeats.filter((x) => x.problem).map((x) => `${x.run.replace(`${e.scenario}-`, "")} ${x.problem}`);
    const measured = [show(range(e.repeats.map((x) => x.value)), metricFormat(METRICS[e.metric], e.against)), ...problems].join("; ");
    md += `| ${e.scenario} | ${e.candidate} | ${e.bar} | ${measured} | ${e.status} |\n`;
  }
}

// Result checks, one per candidate and repeat. In a control scenario every upstream is wrong on
// purpose, so the check passes when the fixture reports wrong results and says nothing about the candidate.
for (const [s, runs] of repeatGroups) {
  const control = runs.map(controlOf).find(Boolean);
  for (const c of candidatesFor(s, runs)) {
    for (const run of runs) {
      const a = results.scenarios[run]?.[c];
      const fx = a && !failed(a) ? a.outcomes.fixture : null;
      // A complete run that sent no request of a kind the fixture checks, such as a workload of
      // latest reads, has no result check to report. One that sent some and got none back is incomplete.
      if (!control && fx && !fx.sent && !fx.checked) continue;
      const problem = !a ? "run missing" : failed(a) ? problemOf(a)
        : !fx.checked ? "no result the fixture could check" : null;
      const base = { scenario: s, candidate: c, repeat: repeatOf(run), applicable: !problem, detail: problem,
        observed: fx && { checked: fx.checked, wrong: fx.wrong, by_problem: fx.by_problem } };
      const caught = Boolean(fx?.wrong);
      checks.push(check(control
        ? { ...base, id: "control.fixture_caught", claim: `intentional bad control: ${control}`, bar: "at least one wrong result reported",
          status: problem ? STATUS.incomplete : caught ? STATUS.passed : STATUS.failed }
        : { ...base, id: "fixture.correct", claim: "every result the fixture checked matches the mock chain", bar: "no wrong results",
          status: problem ? STATUS.incomplete : caught ? STATUS.failed : STATUS.passed }));
    }
  }
}

// Qualification. QUALIFY names a spec in qualify/ or a path, and overrides the spec run.sh recorded.
function loadSpec(arg) {
  const file = fs.existsSync(arg) ? arg : path.join(KIT, "qualify", `${arg}.json`);
  return { name: path.basename(file, ".json"), ...JSON.parse(fs.readFileSync(file, "utf8")) };
}
const spec = process.env.QUALIFY ? loadSpec(process.env.QUALIFY) : plan?.qualify ?? null;
const verdict = qualify(spec, checks);
const isArm = (c) => Boolean(spec?.required.some((r) => r.scenario === c.scenario && (r.arms ?? []).includes(c.candidate)));
const roleOf = (c) => (c.id.startsWith("control.") ? "control" : isArm(c) ? "arm" : "candidate");
const barsNotRun = Object.entries(groups).flatMap(([s, runSet]) => {
  const ran = candidatesFor(s, sortedRuns(runSet));
  return Object.keys(EXPECTED[s] ?? {}).filter((c) => !ran.includes(c)).map((c) => `${s} ${c}`);
});
results.verdict = { mode: spec ? "qualification" : "exploratory", spec, ...verdict, bars_not_run: barsNotRun };

// Identity: the plan run.sh wrote, and each run's identity from the runner.
results.identity = { plan, runs: Object.fromEntries(runNames.map((r) => [r, readJson(path.join(RES, r, "run.json"))?.identity ?? null])) };

const observedCell = (c) => {
  if (c.observed === null || c.observed === undefined) return "n/a";
  if (c.id.startsWith("bar.")) return metricFormat(METRICS[c.bar.metric], c.bar.against)(c.observed);
  if (typeof c.observed === "object" && "checked" in c.observed) {
    return `${c.observed.wrong}/${c.observed.checked} wrong${c.observed.wrong ? ` (${hist(c.observed.by_problem)})` : ""}`;
  }
  return typeof c.observed === "number" ? f3(c.observed) : JSON.stringify(c.observed);
};
const barCell = (c) => (typeof c.bar === "string" ? c.bar : c.claim);
const required = (c) => Boolean(spec?.required.some((r) => r.scenario === c.scenario && r.candidates.includes(c.candidate) && r.checks.includes(c.id) && c.repeat <= r.repeats));
const tallyOf = (cs) => {
  const decided = cs.filter((c) => c.applicable && c.status !== STATUS.incomplete);
  return `${decided.filter((c) => c.status === STATUS.passed).length} passed, ${decided.filter((c) => c.status === STATUS.failed).length} failed, ${cs.length - decided.length} incomplete`;
};
const others = verdict.checks.filter((c) => !required(c));
const tally = spec
  ? `Required checks: ${tallyOf(verdict.checks.filter(required))}, ${verdict.missing.length} missing. Other checks (arms, and checks the spec does not require): ${tallyOf(others)}; they are reported and do not decide the verdict.`
  : `Checks: ${tallyOf(verdict.checks)}.`;
const SUMMARY = {
  exploratory: "Exploratory: measurements only. No qualification spec was given, so these results do not qualify any claim. Set `QUALIFY` to a spec in `qualify/` to qualify one.",
  passed: "Passed: every required check ran on every required candidate, arm and repeat, and none failed.",
  failed: "Failed: a required check failed. Any missing evidence is listed too.",
  incomplete: "Incomplete: required evidence is missing, so the claim neither passed nor failed.",
};
let head = `## Verdict: ${verdict.status}${spec ? ` (qualification \`${spec.name}\`)` : ""}\n\n${SUMMARY[verdict.status]}\n\n${tally}\n`;
if (spec?.description) head += `\nClaim: ${spec.description}\n`;
if (!spec && barsNotRun.length) head += `\nBars in \`expected.json\` not checked because their candidate did not run: ${barsNotRun.join(", ")}.\n`;
if (verdict.missing.length) {
  head += "\nMissing evidence:\n\n| scenario | candidate | repeat | check | reason |\n|---|---|---|---|---|\n";
  for (const x of verdict.missing) head += `| ${x.scenario ?? "any"} | ${x.candidate ?? "any"}${x.arm ? " (arm)" : ""} | ${x.repeat ?? "any"} | ${x.check ?? (x.arm ? "any applicable check" : "any")} | ${x.reason} |\n`;
}
if (verdict.checks.length) {
  head += "\nChecks. A control row uses an upstream that is wrong on purpose: it passes when the result check catches the fault, and says nothing about the candidate.\n\n" +
    "| scenario | repeat | candidate | role | check | measured | bar | result |\n|---|---|---|---|---|---|---|---|\n";
  for (const c of verdict.checks) head += `| ${c.scenario} | ${c.repeat} | ${c.candidate} | ${roleOf(c)}${spec && !required(c) ? ", not required" : ""} | ${c.id} | ${observedCell(c)} | ${barCell(c)} | ${c.status}${c.detail ? `: ${c.detail}` : ""} |\n`;
}
const ids = Object.values(results.identity.runs).filter(Boolean);
const distinct = (fn) => [...new Set(ids.map(fn).map((v) => JSON.stringify(v ?? null)))].map((v) => JSON.parse(v));
const listed = (fn, fmt = String) => distinct(fn).map((v) => (v === null ? "unknown" : fmt(v))).join(", ");
const kitCell = (k) => (k?.commit ? `${k.commit.slice(0, 12)}${k.modified?.length ? ` with local changes to ${k.modified.join(", ")}` : " (clean)"}` : "unknown");
const lasso = plan?.lasso;
head += "\nRun identity (full detail per run in `results.json`):\n\n" +
  `- kit: ${listed((i) => i.kit, kitCell)}\n` +
  `- Lasso: ${listed((i) => i.lasso_version)}${lasso?.archive ? `, archive ${lasso.archive} sha256 ${lasso.sha256}` : lasso?.source ? `, from ${lasso.source}` : ""}\n` +
  `- scenarios: ${distinct((i) => i.scenario?.name).join(", ") || "none"}; candidates: ${plan?.candidates?.join(", ") ?? "see runs"}; repeats: ${plan?.repeats ?? "see runs"}\n` +
  `- seed ${listed((i) => i.seed)}, ${listed((i) => i.rate_per_s)} requests/s, ${listed((i) => i.duration_s)} s, jitter ${listed((i) => i.jitter)}, ` +
  `client timeout ${listed((i) => i.client_timeout_ms)} ms, blocks ${listed((i) => i.block_pattern)} at ${listed((i) => i.block_time_ms)} ms\n` +
  `- settings: ${listed((i) => i.settings, (v) => (Object.keys(v).length ? JSON.stringify(v) : "defaults"))}\n` +
  `- node ${listed((i) => i.node)} on ${listed((i) => i.platform)}\n`;
md = head + md;

// results.json and tables.md are the shareable outputs, and every string in them, keys included,
// passes through shareable() before it is written. Configured endpoint values, together with any
// path or query that follows them, and URLs whose host is not loopback are replaced, credentials
// are stripped from loopback URLs, and absolute local paths are replaced. The per-run directories keep the configuration, logs and full errors.
const configured = [...(process.env.UPSTREAMS ?? "").split(","), process.env.ENDPOINT_URL, process.env.ENDPOINT_CMD]
  .map((v) => v?.trim()).filter((v) => v && v.length > 3);
const LOOPBACK = new Set(["127.0.0.1", "localhost", "[::1]"]);
function shareableUrl(raw) {
  try {
    const u = new URL(raw);
    if (u.protocol === "file:") return "<path>";
    if (!LOOPBACK.has(u.hostname)) return "<endpoint not recorded>";
    u.username = "";
    u.password = "";
    return u.href;
  } catch {
    return "<endpoint not recorded>";
  }
}
// A dotted host or IP with a port and no scheme, as in "dial tcp rpc.example:8545", with any
// credentials before it and path or query after it. It gets the same loopback rule as a URL.
// Single-label names are left alone so mock keys such as "up2:429" survive.
const HOST_PORT = /(?<![\w.:\/@%~+-])(?:[\w.%~+-]+(?::[^\s"'`<>|@\/]*)?@)?(?:\[[0-9a-f:.]+\]|(?:[a-z0-9-]+\.)+[a-z][a-z0-9-]*|\d{1,3}(?:\.\d{1,3}){3}):\d{1,5}(?![\w.])[^\s"'`<>|]*/gi;
function shareable(text) {
  let out = text;
  for (const v of configured) out = out.replace(new RegExp(v.replace(/[.*+?^${}()|[\]\\]/g, "\\$&") + "[^\\s\"'`<>|]*", "g"), "<not recorded>");
  return out.replace(/\b[a-z][a-z0-9+.-]*:\/\/[^\s"'`<>|]+/gi, shareableUrl)
    .replace(HOST_PORT, (token) => {
      const kept = shareableUrl(`http://${token}`);
      return kept.startsWith("<") ? kept : token.includes("@") ? kept.slice("http://".length) : token;
    })
    .replace(/(^|[\s"'(=:,[])(?:~(?=\/))?(\/[\w.@+-]+)+\/?/g, "$1<path>");
}
const shareableValue = (v) => (typeof v === "string" ? shareable(v)
  : Array.isArray(v) ? v.map(shareableValue)
  : v && typeof v === "object" ? Object.fromEntries(Object.entries(v).map(([k, x]) => [shareable(k), shareableValue(x)]))
  : v);
fs.writeFileSync(path.join(RES, "results.json"), JSON.stringify(shareableValue(results), null, 2));
fs.writeFileSync(path.join(RES, "tables.md"), shareable(md));
console.log(shareable(md));
const missedBars = results.expected.filter((e) => e.status === STATUS.failed);
if (spec) {
  for (const c of verdict.failed) console.error(`qualification failed: ${c.scenario}-r${c.repeat} ${c.candidate}: ${c.id}`);
  for (const x of verdict.missing) console.error(`qualification missing: ${[x.scenario && `${x.scenario}-r${x.repeat}`, x.candidate, x.check].filter(Boolean).join(" ")}: ${shareable(x.reason)}`);
  process.exitCode = { passed: 0, failed: 2, incomplete: 3 }[verdict.status];
} else {
  for (const e of missedBars) console.error(`expected outcome failed: ${e.scenario} ${e.candidate}: ${e.bar}`);
  if (missedBars.length) process.exitCode = 2;
}
