// Scoring for the live comparison: pure functions over recorded data, frozen into each run.
// An action is one app screen. Its outcome is exactly one of useful, late, wrong or error, or it is
// unverifiable (upstreams did not agree on the answer) and left out of the totals.

export const SCORING = Object.freeze({
  primary: "useful share: actions answered correctly within the workload deadline, counted from the scheduled send time",
  z: 1.96,
  minEffect: 0.02,
  minRounds: 5,
  minActions: 30,
  maxUnverifiableShare: 0.1,
  clientGiveUpMs: 10_000,
});

export function requestOutcome(answer, reference) {
  if (answer.error) return "error";
  if (!reference?.agreed) return "unverifiable";
  return answer.sha === reference.sha ? "correct" : "wrong";
}

export function actionOutcome(requestOutcomes, latencyMs, deadlineMs) {
  if (requestOutcomes.includes("wrong")) return "wrong";
  if (requestOutcomes.includes("error")) return "error";
  if (requestOutcomes.includes("unverifiable")) return "unverifiable";
  return latencyMs <= deadlineMs ? "useful" : "late";
}

export function percentile(values, p) {
  if (!values.length) return null;
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.ceil((p / 100) * sorted.length) - 1)];
}

const mean = (xs) => xs.reduce((a, b) => a + b, 0) / xs.length;
const sd = (xs) => (xs.length < 2 ? 0 : Math.sqrt(xs.reduce((a, x) => a + (x - mean(xs)) ** 2, 0) / (xs.length - 1)));
const round3 = (x) => Math.round(x * 1000) / 1000;

// Totals for one candidate on one workload from its scored actions.
export function tally(actions) {
  const count = (o) => actions.filter((a) => a.outcome === o).length;
  const scored = actions.filter((a) => a.outcome !== "unverifiable");
  const answered = scored.filter((a) => a.outcome !== "error").map((a) => a.latencyMs);
  const rounds = [...new Set(scored.map((a) => a.round))].sort((a, b) => a - b);
  const perRound = rounds.map((r) => {
    const inRound = scored.filter((a) => a.round === r);
    return round3(inRound.filter((a) => a.outcome === "useful").length / inRound.length);
  });
  return {
    total: scored.length, useful: count("useful"), late: count("late"), wrong: count("wrong"), errors: count("error"),
    unverifiable: count("unverifiable"),
    p50Ms: percentile(answered, 50), p95Ms: percentile(answered, 95),
    usefulByRound: perRound, usefulRoundSd: perRound.length ? round3(sd(perRound)) : null,
  };
}

// Two-proportion comparison of useful shares: 1 when a is ahead, -1 when behind, 0 when the
// difference is within noise or below the minimum effect.
export function compare(a, b, scoring = SCORING) {
  if (!a.total || !b.total) return { sign: 0, z: null, diff: null };
  const pa = a.useful / a.total, pb = b.useful / b.total;
  const pooled = (a.useful + b.useful) / (a.total + b.total);
  const se = Math.sqrt(pooled * (1 - pooled) * (1 / a.total + 1 / b.total));
  const diff = pa - pb;
  const z = se === 0 ? 0 : diff / se;
  const sign = Math.abs(diff) >= scoring.minEffect && Math.abs(z) > scoring.z ? Math.sign(diff) : 0;
  return { sign, z: round3(z), diff: round3(diff) };
}

// Latency and call counts, reported with a verdict but never deciding it.
function secondary(lasso, results) {
  const answered = results.filter((r) => r.p95Ms !== null);
  const fastest = [...answered].sort((a, b) => a.p95Ms - b.p95Ms)[0];
  const leanest = [...results].sort((a, b) => a.calls - b.calls)[0];
  const parts = [];
  if (lasso.p95Ms !== null && fastest) parts.push(`p95 lasso ${lasso.p95Ms} ms, lowest ${fastest.candidate} ${fastest.p95Ms} ms`);
  if (typeof lasso.calls === "number" && leanest) parts.push(`calls lasso ${lasso.calls}, fewest ${leanest.candidate} ${leanest.calls}`);
  return parts.length ? ` For information: ${parts.join("; ")}.` : "";
}

const pct = (r) => (r.total ? `${r.useful}/${r.total} (${(100 * r.useful / r.total).toFixed(1)}%)` : "0/0");

// Lasso's verdict on one workload. `gaps` are reasons the evidence is too weak to judge.
export function verdict(results, gaps, scoring = SCORING) {
  const lasso = results.find((r) => r.candidate === "lasso");
  const others = results.filter((r) => r.candidate !== "lasso");
  const top = [...results].sort((a, b) => b.useful / (b.total || 1) - a.useful / (a.total || 1))[0];
  const winners = top ? results.filter((r) => r.total && compare(r, top, scoring).sign >= 0).map((r) => r.candidate) : [];
  const shares = results.map((r) => `${r.candidate} ${pct(r)}`).join(", ");
  const why = [...(lasso ? [] : ["lasso did not run"]), ...gaps];
  for (const r of results) {
    if (r.total < scoring.minActions) why.push(`${r.candidate} has ${r.total} scored actions, under ${scoring.minActions}`);
    const share = r.unverifiable / ((r.total + r.unverifiable) || 1);
    if (share > scoring.maxUnverifiableShare) why.push(`${r.candidate} has ${(100 * share).toFixed(0)}% unverifiable actions`);
  }
  if (why.length) return { verdict: "inconclusive", reason: `${why.join("; ")}. Useful: ${shares}`, winners };
  const vs = others.map((o) => ({ o, c: compare(lasso, o, scoring) }));
  const behind = vs.filter((x) => x.c.sign < 0).map((x) => `${x.o.candidate} (z=${x.c.z})`);
  const ahead = vs.filter((x) => x.c.sign > 0).map((x) => x.o.candidate);
  const extra = secondary(lasso, results);
  if (behind.length) return { verdict: "loss", reason: `Lasso is behind ${behind.join(", ")} on useful share. Useful: ${shares}.${extra}`, winners };
  if (ahead.length === others.length && others.length) return { verdict: "win", reason: `Lasso is ahead of every other candidate on useful share. Useful: ${shares}.${extra}`, winners };
  const level = others.filter((o) => !ahead.includes(o.candidate)).map((o) => o.candidate);
  return { verdict: "tie", reason: `Lasso is level with ${level.join(", ")} within noise. Useful: ${shares}.${extra}`, winners };
}

// Splits a candidate's proxy-observed dispatches into setup, probe and, per workload, request,
// retry and hedge. A dispatch whose request key the candidate sent during measurement belongs to
// that request's workload: the first dispatches up to the number of client sends are requests, one
// that starts while another for the same key is in flight is a hedge, and any other is a retry.
// Everything else is setup (sent before measurement began) or a probe, and probes are shared
// out across workloads in proportion to their own dispatches.
export function callBreakdown(dispatches, { sends, measureStartMs, workloads }) {
  const sendCount = new Map(), workloadOf = new Map();
  for (const s of sends) {
    sendCount.set(s.key, (sendCount.get(s.key) ?? 0) + 1);
    workloadOf.set(s.key, s.workload);
  }
  const per = Object.fromEntries(workloads.map((w) => [w, { request: 0, retry: 0, hedge: 0, probe: 0 }]));
  let setup = 0, probe = 0;
  const seen = new Map(), inflight = new Map();
  const ordered = [...dispatches].sort((a, b) => a.t - b.t);
  for (const d of ordered) {
    const keys = d.items.map((i) => i.key);
    const key = keys.find((k) => k && workloadOf.has(k));
    if (d.t < measureStartMs) { setup++; continue; }
    if (!key) { probe++; continue; }
    const live = (inflight.get(key) ?? []).filter((end) => end > d.t);
    const n = seen.get(key) ?? 0;
    const kind = live.length ? "hedge" : n < sendCount.get(key) ? "request" : "retry";
    per[workloadOf.get(key)][kind]++;
    seen.set(key, n + 1);
    inflight.set(key, [...live, d.t + (d.ms ?? 0)]);
  }
  const own = workloads.map((w) => per[w].request + per[w].retry + per[w].hedge);
  const shares = apportion(probe, own.some((x) => x) ? own : own.map(() => 1));
  workloads.forEach((w, i) => { per[w].probe = shares[i]; });
  return { setup, probe, perWorkload: per, total: ordered.length };
}

// Largest-remainder split of `n` in proportion to `weights`.
export function apportion(n, weights) {
  const sum = weights.reduce((a, b) => a + b, 0);
  const exact = weights.map((w) => (sum ? (n * w) / sum : 0));
  const out = exact.map(Math.floor);
  const order = exact.map((x, i) => [x - Math.floor(x), i]).sort((a, b) => b[0] - a[0]);
  const left = n - out.reduce((a, b) => a + b, 0);
  for (let k = 0; k < left; k++) out[order[k][1]]++;
  return out;
}

const isInt = (v) => Number.isInteger(v) && v >= 0;
const isNumOrNull = (v) => v === null || (typeof v === "number" && Number.isFinite(v));
const isStr = (v) => typeof v === "string";
const CANDIDATE_ID = /^(lasso|erpc|viem|direct-[a-z0-9]+)$/;

// Errors in a summary against the published shape; an empty list means it is valid.
export function validateSummary(s) {
  const errors = [];
  const need = (ok, msg) => { if (!ok) errors.push(msg); };
  need(s?.schema === 1, "schema must be 1");
  need(["live", "mock", "injected"].includes(s?.kind), "kind must be live, mock or injected");
  for (const f of ["startedAt", "finishedAt"]) need(isStr(s?.[f]) && !Number.isNaN(Date.parse(s[f])) && new Date(s[f]).toISOString() === s[f], `${f} must be an ISO time`);
  for (const f of ["chain", "region", "command", "methodology"]) need(isStr(s?.[f]), `${f} must be a string`);
  need(Array.isArray(s?.candidates), "candidates must be an array");
  const ids = new Set();
  for (const [i, c] of (s?.candidates ?? []).entries()) {
    need(isStr(c?.id) && CANDIDATE_ID.test(c.id), `candidates[${i}].id must be lasso, erpc, viem or direct-<slug>`);
    for (const f of ["label", "version", "config"]) need(isStr(c?.[f]), `candidates[${i}].${f} must be a string`);
    ids.add(c?.id);
  }
  need(Array.isArray(s?.workloads), "workloads must be an array");
  for (const [i, w] of (s?.workloads ?? []).entries()) {
    const at = `workloads[${i}]`;
    for (const f of ["id", "label", "source", "reason"]) need(isStr(w?.[f]), `${at}.${f} must be a string`);
    need(typeof w?.deadlineMs === "number" && Number.isFinite(w.deadlineMs), `${at}.deadlineMs must be a number`);
    need(["win", "tie", "loss", "inconclusive"].includes(w?.verdict), `${at}.verdict must be win, tie, loss or inconclusive`);
    need(Array.isArray(w?.winners) && w.winners.every((x) => ids.has(x)), `${at}.winners must list candidate ids`);
    need(w?.fixUrl === null || isStr(w?.fixUrl), `${at}.fixUrl must be a string or null`);
    need(Array.isArray(w?.results), `${at}.results must be an array`);
    for (const [j, r] of (w?.results ?? []).entries()) {
      const rt = `${at}.results[${j}]`;
      need(ids.has(r?.candidate), `${rt}.candidate must be a listed candidate`);
      for (const f of ["total", "useful", "late", "wrong", "errors", "calls"]) need(isInt(r?.[f]), `${rt}.${f} must be a non-negative integer`);
      need(isNumOrNull(r?.p50Ms) && isNumOrNull(r?.p95Ms), `${rt}.p50Ms and p95Ms must be numbers or null`);
      need(r?.useful + r?.late + r?.wrong + r?.errors === r?.total, `${rt}: useful + late + wrong + errors must equal total`);
      if (r?.scheduled !== undefined) need(isInt(r.scheduled) && r.scheduled === r.total + r.unverifiable + r.neverSent, `${rt}: scheduled must equal total + unverifiable + neverSent`);
    }
  }
  if (s?.kind === "injected") errors.push(...validateScenario(s));
  return errors;
}

const VOLATILE = [[/127\.0\.0\.1|localhost/, "a local address"], [/(^|[\s"'])(\/(Users|home|tmp|var|private)\/|~\/)/, "an absolute path"], [/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}/, "a timestamp"]];
const DETERMINISTIC_CONFIG = /^([a-z0-9][a-z0-9._-]* sha256:[0-9a-f]{64})(, [a-z0-9][a-z0-9._-]* sha256:[0-9a-f]{64})*$/;

// An injected run is one scenario: what was held fixed, and which candidates are the controls, so
// runs of different Lasso versions pair on identical conditions, controls and config strings.
export function validateScenario(s) {
  const errors = [];
  const need = (ok, msg) => { if (!ok) errors.push(msg); };
  const sc = s?.scenario;
  need(sc !== null && typeof sc === "object" && !Array.isArray(sc), "scenario must be an object");
  for (const f of ["id", "label", "description"]) need(isStr(sc?.[f]) && sc[f].length > 0, `scenario.${f} must be a non-empty string`);
  need(sc?.conditions !== null && typeof sc?.conditions === "object" && !Array.isArray(sc?.conditions), "scenario.conditions must be an object");
  const text = JSON.stringify(sc?.conditions ?? {});
  for (const [re, what] of VOLATILE) need(!re.test(text), `scenario.conditions must not hold ${what}`);
  const ids = (s?.candidates ?? []).map((c) => c?.id);
  need(Array.isArray(sc?.controls) && sc.controls.length > 0 && sc.controls.every((c) => c !== "lasso" && ids.includes(c)), "scenario.controls must list the non-Lasso candidates that ran");
  for (const [i, c] of (s?.candidates ?? []).entries()) {
    if (["lasso", "erpc", "viem"].includes(c?.id)) need(DETERMINISTIC_CONFIG.test(c?.config ?? ""), `candidates[${i}].config must be "<file> sha256:<hex>", with no path or port`);
  }
  need(s?.faults !== null && typeof s?.faults === "object" && isStr(s?.faults?.scheduleSha256), "faults must describe the schedule with its sha256");
  return errors;
}
