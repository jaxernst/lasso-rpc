// Scoring for the live comparison: pure functions over recorded data, frozen into each run.
// An action is one app screen, scheduled once per round for every candidate. Whether an action is
// verifiable depends on the references alone, so an unverifiable action drops out for every
// candidate. Each candidate's scheduled action is exactly one of useful, late, wrong, error, never
// sent or unverifiable; the first four make up the verified total.

export const SCORING = Object.freeze({
  version: 3,
  primary: "useful share: verified actions answered correctly within the workload deadline, counted from the scheduled send time",
  test: "paired by action and clustered by round: per round, Lasso's useful actions the other candidate missed minus the reverse; exact two-sided sign test over the rounds with a nonzero difference; Holm step-down across Lasso's comparisons within each workload, on unrounded p-values with a strict comparison against alpha",
  floor: "a directional verdict is possible only if rivals x 2^(1 - completed rounds) < alpha, the first Holm threshold at the smallest possible sign-test p-value",
  tie: "a tie with a rival needs identical useful outcomes on every paired action, with no discordant action; discordant actions that cancel out are inconclusive",
  alpha: 0.05,
  maxExcludedShare: 0.1,
  clientGiveUpMs: 10_000,
});

// Whether any comparison could reach significance: the smallest two-sided sign-test p over
// `rounds` informative rounds is 2^(1 - rounds), and the first Holm step multiplies it by `rivals`.
export const directionalPossible = (rounds, rivals, alpha = SCORING.alpha) => rivals * 2 ** (1 - rounds) < alpha;

export const VERIFIED = ["useful", "late", "wrong", "error"];

export const slotId = (a) => `${a.round}|${a.workload}|${a.action}`;
export const slotVerifiable = (keys, references) => keys.length > 0 && keys.every((k) => references[k]?.agreed === true);

export function requestOutcome(answer, reference) {
  if (answer.error) return "error";
  return answer.sha === reference.sha ? "correct" : "wrong";
}

export function actionOutcome(requestOutcomes, latencyMs, deadlineMs) {
  if (requestOutcomes.includes("wrong")) return "wrong";
  if (requestOutcomes.includes("error")) return "error";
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
const roundMs = (x) => (x === null ? null : Math.round(x));

// Totals for one candidate on one workload. Latency percentiles cover correct answers only
// (useful and late), are descriptive, and are rounded to whole milliseconds for display only.
export function tally(actions) {
  const count = (o) => actions.filter((a) => a.outcome === o).length;
  const verified = actions.filter((a) => VERIFIED.includes(a.outcome));
  const correct = verified.filter((a) => a.outcome === "useful" || a.outcome === "late").map((a) => a.latencyExactMs ?? a.latencyMs);
  const rounds = [...new Set(verified.map((a) => a.round))].sort((a, b) => a - b);
  const perRound = rounds.map((r) => {
    const inRound = verified.filter((a) => a.round === r);
    return round3(inRound.filter((a) => a.outcome === "useful").length / inRound.length);
  });
  return {
    scheduled: actions.length, total: verified.length,
    useful: count("useful"), late: count("late"), wrong: count("wrong"), errors: count("error"),
    neverSent: count("neverSent"), unverifiable: count("unverifiable"),
    attempts: actions.reduce((s, a) => s + (a.attempts ?? 0), 0),
    p50Ms: roundMs(percentile(correct, 50)), p95Ms: roundMs(percentile(correct, 95)),
    usefulByRound: perRound, usefulRoundSd: perRound.length ? round3(sd(perRound)) : null,
  };
}

// Exact two-sided binomial sign test with p = 1/2.
export function signTest(wins, losses) {
  const n = wins + losses;
  if (!n) return 1;
  const k = Math.min(wins, losses);
  let tail = 0, c = 1;
  for (let i = 0; i <= k; i++) { tail += c; c = (c * (n - i)) / (i + 1); }
  return Math.min(1, (2 * tail) / 2 ** n);
}

// Holm step-down adjusted p-values, in input order.
export function holm(ps) {
  const order = ps.map((p, i) => [p, i]).sort((a, b) => a[0] - b[0]);
  const out = new Array(ps.length);
  let running = 0;
  order.forEach(([p, i], rank) => { running = Math.max(running, Math.min(1, (ps.length - rank) * p)); out[i] = running; });
  return out;
}

// Pairs Lasso's actions with another candidate's on the same scheduled action, where both have a
// verified outcome. Discordant actions are counted per round; a round where Lasso has more useful
// actions counts for Lasso, the reverse against, and a zero net round is not informative.
export function pairedComparison(mine, theirs) {
  const other = new Map(theirs.filter((a) => VERIFIED.includes(a.outcome)).map((a) => [slotId(a), a]));
  const byRound = new Map();
  let pairs = 0, lassoOnly = 0, otherOnly = 0;
  for (const a of mine.filter((x) => VERIFIED.includes(x.outcome))) {
    const b = other.get(slotId(a));
    if (!b) continue;
    pairs++;
    const d = (a.outcome === "useful") - (b.outcome === "useful");
    if (d > 0) lassoOnly++;
    if (d < 0) otherOnly++;
    byRound.set(a.round, (byRound.get(a.round) ?? 0) + d);
  }
  const roundsAhead = [...byRound.values()].filter((d) => d > 0).length;
  const roundsBehind = [...byRound.values()].filter((d) => d < 0).length;
  return {
    pairs, lassoOnly, otherOnly, discordantActions: lassoOnly + otherOnly, roundsAhead, roundsBehind,
    informativeRounds: roundsAhead + roundsBehind, netByRound: Object.fromEntries([...byRound].sort((a, b) => a[0] - b[0])), p: signTest(roundsAhead, roundsBehind),
  };
}

const pct = (r) => (r.total ? `${r.useful}/${r.total} (${(100 * r.useful / r.total).toFixed(1)}%)` : "0/0");

// Latency and call counts, reported with a verdict but never deciding it, with the host load
// they were measured under.
function secondary(lasso, results, hostNote) {
  const answered = results.filter((r) => r.p95Ms !== null);
  const fastest = [...answered].sort((a, b) => a.p95Ms - b.p95Ms)[0];
  const leanest = [...results].sort((a, b) => a.calls - b.calls)[0];
  const parts = [];
  if (lasso.p95Ms !== null && fastest) parts.push(`p95 lasso ${lasso.p95Ms} ms, lowest ${fastest.candidate} ${fastest.p95Ms} ms`);
  if (typeof lasso.calls === "number" && leanest) parts.push(`calls lasso ${lasso.calls}, fewest ${leanest.candidate} ${leanest.calls}`);
  if (hostNote) parts.push(hostNote);
  return parts.length ? ` Descriptive only: ${parts.join("; ")}.` : "";
}

// Lasso's verdict on one workload. `actionsByCandidate` holds each candidate's scored actions;
// `gaps` are reasons the evidence is too weak to judge, for the run or this workload. Comparisons are computed and
// returned even when the verdict is inconclusive, so their counts are never lost.
export function verdict(results, actionsByCandidate, gaps, scoring = SCORING, hostNote = "") {
  const lasso = results.find((r) => r.candidate === "lasso");
  const others = results.filter((r) => r.candidate !== "lasso");
  const shares = results.map((r) => `${r.candidate} ${pct(r)}`).join(", ");
  const why = [...(lasso ? [] : ["lasso did not run"]), ...(others.length ? [] : ["no other candidate ran"]), ...gaps];
  for (const r of results) {
    const excluded = (r.neverSent + r.unverifiable) / (r.scheduled || 1);
    if (!r.scheduled) why.push(`${r.candidate} had no scheduled actions`);
    else if (excluded > scoring.maxExcludedShare) why.push(`${r.candidate} has ${(100 * excluded).toFixed(0)}% of scheduled actions never sent or unverifiable`);
  }
  if (results.length && results.every((r) => r.useful === 0)) why.push("no candidate had a useful action");
  const raw = lasso ? others.map((o) => ({ o, c: pairedComparison(actionsByCandidate.lasso ?? [], actionsByCandidate[o.candidate] ?? []) })) : [];
  const adjusted = holm(raw.map((x) => x.c.p));
  const significant = raw.map((_, i) => adjusted[i] < scoring.alpha);
  const comparisons = Object.fromEntries(raw.map((x, i) => [x.o.candidate, { ...x.c, p: round3(x.c.p), pHolm: round3(adjusted[i]), significant: significant[i] }]));
  const inconclusive = (reason) => ({ verdict: "inconclusive", reason: `${reason}. Useful: ${shares}`, winners: [], comparisons });
  if (why.length) return inconclusive(why.join("; "));
  const behind = raw.filter((x, i) => significant[i] && x.c.roundsBehind > x.c.roundsAhead).map((x) => x.o.candidate);
  const ahead = raw.filter((x, i) => significant[i] && x.c.roundsAhead > x.c.roundsBehind).map((x) => x.o.candidate);
  const identical = raw.filter((x, i) => !significant[i] && x.c.pairs > 0 && x.c.discordantActions === 0).map((x) => x.o.candidate);
  const extra = secondary(lasso, results, hostNote);
  const test = "paired useful actions, sign test over rounds, Holm step-down";
  if (behind.length) return { verdict: "loss", reason: `Lasso is behind ${behind.join(", ")} (${test}). Useful: ${shares}.${extra}`, winners: behind, comparisons };
  if (ahead.length === others.length) return { verdict: "win", reason: `Lasso is ahead of every other candidate (${test}). Useful: ${shares}.${extra}`, winners: ["lasso"], comparisons };
  if (ahead.length + identical.length === others.length) {
    return { verdict: "tie", reason: `Lasso has identical useful outcomes to ${identical.join(", ")} on every paired verified action${ahead.length ? ` and is ahead of ${ahead.join(", ")}` : ""}. Useful: ${shares}.${extra}`, winners: ["lasso", ...identical], comparisons };
  }
  const noisy = others.map((o) => o.candidate).filter((c) => !ahead.includes(c) && !identical.includes(c));
  return inconclusive(`differences with ${noisy.join(", ")} are not significant and their useful outcomes are not identical`);
}

// Splits a candidate's proxy-observed dispatches into setup, teardown, probe and, per workload,
// request, retry and hedge. Setup is anything sent before measurement began and teardown anything
// after it ended. Within measurement, a dispatch whose request key the candidate sent belongs to
// that request's workload: the first dispatches up to the number of client sends are requests,
// one that starts while another for the same key is in flight is a hedge, and any other is a
// retry. Everything else is a probe, shared out across workloads in proportion to their own
// dispatches.
export function callBreakdown(dispatches, { sends, measureStartMs, measureEndMs = Infinity, workloads }) {
  const sendCount = new Map(), workloadOf = new Map();
  for (const s of sends) {
    sendCount.set(s.key, (sendCount.get(s.key) ?? 0) + 1);
    workloadOf.set(s.key, s.workload);
  }
  const per = Object.fromEntries(workloads.map((w) => [w, { request: 0, retry: 0, hedge: 0, probe: 0 }]));
  let setup = 0, teardown = 0, probe = 0;
  const seen = new Map(), inflight = new Map();
  const ordered = [...dispatches].sort((a, b) => a.t - b.t);
  for (const d of ordered) {
    if (d.t < measureStartMs) { setup++; continue; }
    if (d.t > measureEndMs) { teardown++; continue; }
    const key = d.items.map((i) => i.key).find((k) => k && workloadOf.has(k));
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
  return { setup, teardown, probe, perWorkload: per, total: ordered.length };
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
export const CANDIDATE_ID = /^(lasso|erpc|viem|direct-[a-z0-9]+)$/;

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
    need(w?.verdict !== "inconclusive" || w?.winners?.length === 0, `${at}.winners must be empty when the verdict is inconclusive`);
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
// runs of different Lasso versions are shown side by side, never as a paired comparison, only when
// their conditions, controls and config strings are identical.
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
