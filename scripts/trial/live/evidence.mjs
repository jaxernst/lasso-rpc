// Turns a run's recorded evidence into per-workload results, so a finished run directory can be
// scored again offline with the same code the live run uses.
import fs from "node:fs";
import path from "node:path";
import { requestKey } from "./apps.mjs";
import { SCORING, slotId, slotVerifiable, requestOutcome, actionOutcome, tally, verdict, callBreakdown } from "./score.mjs";

// Candidates whose answers must all come through their own proxy port. A cache may answer an
// eRPC request without a dispatch, so eRPC's count is reported, not enforced.
const MUST_DISPATCH = (c) => c !== "erpc";

// A proxy log line that reached the upstream: not refused, held, blocked or dropped before sending.
export const forwarded = (d) => !d.refused && !d.held && !d.blocked && !d.hostHeld && !d.notForwarded;

const readLines = (f) => (fs.existsSync(f) ? fs.readFileSync(f, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)) : []);

// The request keys of one scheduled action at a block, from the frozen workload definitions.
export function actionKeys(workload, action, block) {
  return workload.actions[action].flat().map((r) => requestKey(r.method, JSON.parse(JSON.stringify(r.params).replaceAll('"{block}"', JSON.stringify(block)))));
}

// Scores every scheduled action. `records` has one entry per round, workload, action and
// candidate; a record with `sent: false` was never sent, and a record's `keys`, when present, are
// the request keys its round materialized. `references` maps request keys to { agreed, sha }.
// `detail(actions)`, when given, adds fields to each result row from that row's scored actions.
export function scoreRun({ workloads, candidates, records, references, dispatches, measureStartMs, measureEndMs, plannedRounds, counters, gaps, detail = null }) {
  const verifiable = new Map();
  for (const r of records) {
    const id = slotId(r);
    if (verifiable.has(id) || (r.sent === false && !r.keys)) continue;
    verifiable.set(id, slotVerifiable(r.keys ?? actionKeys(workloads.find((w) => w.id === r.workload), r.action, r.block), references));
  }
  const scored = records.map((r) => {
    const w = workloads.find((x) => x.id === r.workload);
    const attempts = r.requests?.length ?? 0;
    if (r.sent === false) return { ...r, outcome: "neverSent", attempts };
    if (!verifiable.get(slotId(r))) return { ...r, outcome: "unverifiable", attempts };
    const outcomes = r.requests.map((a) => requestOutcome(a, references[a.key]));
    return { ...r, outcome: actionOutcome(outcomes, r.latencyMs, w.deadlineMs), attempts };
  });
  // Planned rounds that never started still count as scheduled, never-sent actions.
  const roundsRun = new Set(records.map((r) => r.round));
  for (let round = 1; round <= plannedRounds; round++) {
    if (roundsRun.has(round)) continue;
    for (const w of workloads) for (let action = 0; action < w.actions.length; action++) for (const c of candidates) scored.push({ round, workload: w.id, action, candidate: c, outcome: "neverSent", attempts: 0 });
  }

  const breakdown = {}, crossCheck = {}, bypass = {};
  for (const c of candidates) {
    const mine = dispatches.filter((d) => d.tag === c);
    const sends = scored.filter((a) => a.candidate === c && a.requests).flatMap((a) => a.requests.map((q) => ({ key: q.key, workload: a.workload })));
    breakdown[c] = callBreakdown(mine, { sends, measureStartMs, measureEndMs, workloads: workloads.map((w) => w.id) });
    const b = breakdown[c];
    const categorized = b.setup + b.teardown + Object.values(b.perWorkload).reduce((s, w) => s + w.request + w.retry + w.hedge + w.probe, 0);
    const counter = counters?.[c] ?? null;
    crossCheck[c] = { proxyCounter: counter, logLines: mine.length, categorized, ok: (counter === null || counter === mine.length) && mine.length === categorized };
    const dispatched = new Set(mine.flatMap((d) => d.items.map((i) => i.key)).filter(Boolean));
    const answered = new Set(scored.filter((a) => a.candidate === c && a.requests).flatMap((a) => a.requests.filter((q) => q.sha && q.key).map((q) => q.key)));
    const missing = [...answered].filter((k) => !dispatched.has(k)).length;
    bypass[c] = { answeredKeys: answered.size, answeredWithoutDispatch: missing, enforced: MUST_DISPATCH(c), ok: !MUST_DISPATCH(c) || missing === 0 };
  }
  const runGaps = [...gaps];
  for (const c of candidates) {
    if (!crossCheck[c].ok) runGaps.push(`${c} call counts disagree (counter ${crossCheck[c].proxyCounter}, log ${crossCheck[c].logLines}, categorized ${crossCheck[c].categorized})`);
    if (!bypass[c].ok) runGaps.push(`${c} answered ${bypass[c].answeredWithoutDispatch} requests its proxy never forwarded`);
  }
  const completedRounds = [...roundsRun].filter((r) => r >= 1).length;
  if (completedRounds < SCORING.minRounds) runGaps.push(`${completedRounds} scored rounds, under ${SCORING.minRounds}`);

  const results = workloads.map((w) => {
    const actionsByCandidate = Object.fromEntries(candidates.map((c) => [c, scored.filter((a) => a.workload === w.id && a.candidate === c)]));
    const rows = candidates.map((c) => {
      const t = tally(actionsByCandidate[c]);
      const b = breakdown[c].perWorkload[w.id];
      return {
        candidate: c, total: t.total, useful: t.useful, late: t.late, wrong: t.wrong, errors: t.errors, p50Ms: t.p50Ms, p95Ms: t.p95Ms,
        calls: b.request + b.retry + b.hedge + b.probe,
        scheduled: t.scheduled, verified: t.total, neverSent: t.neverSent, unverifiable: t.unverifiable, attempts: t.attempts,
        usefulByRound: t.usefulByRound, usefulRoundSd: t.usefulRoundSd, callsBreakdown: b,
        ...(detail ? detail(actionsByCandidate[c], w) : {}),
      };
    });
    const v = verdict(rows, actionsByCandidate, runGaps);
    return { id: w.id, label: w.label, source: w.source, deadlineMs: w.deadlineMs, verdict: v.verdict, reason: v.reason, winners: v.winners, fixUrl: null, comparisons: v.comparisons, results: rows };
  });

  const tagged = (tag) => dispatches.filter((d) => d.tag === tag).length;
  const methodsObserved = [...new Set(dispatches.flatMap((d) => d.items.map((i) => i.method)))].sort();
  return { workloads: results, actions: scored, breakdown, crossCheck, bypass, referenceCalls: tagged("reference"), eligibilityCalls: tagged("eligibility"), methodsObserved, completedRounds, gaps: runGaps };
}

// Loads a run directory for scoring. Runs recorded before measureStartMs and measureEndMs were kept
// in provenance take measurement as starting at the first head read after warm-up (the second
// group of reference eth_blockNumber reads) and lasting measureWindowMs.
export function loadRun(runDir) {
  const provenance = JSON.parse(fs.readFileSync(path.join(runDir, "provenance.json"), "utf8"));
  const summary = JSON.parse(fs.readFileSync(path.join(runDir, "summary.json"), "utf8"));
  const workloads = JSON.parse(fs.readFileSync(path.join(runDir, "frozen/workloads.json"), "utf8"));
  const dispatches = readLines(path.join(runDir, "calls.ndjson")).filter(forwarded);
  const references = Object.fromEntries(readLines(path.join(runDir, "references.ndjson")).map((r) => [r.key, r]));
  const records = readLines(path.join(runDir, "requests.ndjson")).filter((r) => r.round >= 1);
  let { measureStartMs, measureEndMs } = provenance;
  let boundary = "provenance";
  if (measureStartMs === undefined) {
    const heads = dispatches.filter((d) => d.tag === "reference" && d.items.some((i) => i.method === "eth_blockNumber")).map((d) => d.t).sort((a, b) => a - b);
    const groups = [];
    for (const t of heads) if (!groups.length || t - groups.at(-1).at(-1) > 1000) groups.push([t]); else groups.at(-1).push(t);
    measureStartMs = groups[1][0];
    measureEndMs = measureStartMs + provenance.measureWindowMs;
    boundary = `inferred: first reference eth_blockNumber after warm-up at t=${measureStartMs} ms, window ${provenance.measureWindowMs} ms`;
  }
  const candidates = summary.candidates.map((c) => c.id);
  const counters = Object.fromEntries(Object.entries(provenance.crossCheck ?? {}).map(([c, x]) => [c, x.proxyCounter]));
  return { provenance, summary, workloads, dispatches, references, records, measureStartMs, measureEndMs, boundary, candidates, counters, plannedRounds: summary.rounds?.planned ?? 0 };
}
