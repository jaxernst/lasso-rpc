// Reports for an injected run, as pure functions over the recorded actions, the proxy's dispatch
// log and the frozen schedule: outcomes by phase with onset and recurring-burst splits, call cost
// at both layers by phase, and what each candidate did about each scheduled fault, read by read.
// `lines` are every calls.ndjson line; a candidate's calls are the lines the proxy forwarded or a
// fault absorbed.
import { tally, callBreakdown, actionOutcome } from "./score.mjs";
import { forwarded } from "./proxy.mjs";
import { scoreRun, workloadResult } from "./evidence.mjs";
import { HEAD_POLL, headOutcome, roundPlan } from "./faults.mjs";

export const isCall = (d) => forwarded(d) || Boolean(d.absorbed);

// The heads upstreams really returned through the proxy, from the dispatch log.
export const realHeadsOf = (lines) => lines.filter((d) => d.headAt !== undefined).map((d) => ({ t: d.headAt, head: d.head, up: d.up }));

// Scores an injected run from its recorded evidence alone, so the live run and a rescore of its
// directory give the same result. Planned rounds that never started become never-sent actions with
// their place in the round. Each read gets its own outcome: head-poll reads by the staleness rule,
// the rest by the references. A call a fault absorbed counts as the candidate's call. Verdicts
// cover the first faulted phase, measured from its first round's start to the next round's;
// `phases` and `exposure` describe every phase.
export function scoreInjected({ workloads, candidates, records, references, lines, measureStartMs, measureEndMs, counters, facts, schedule, roundStarts, planned, headStaleBlocks }) {
  const recs = records.map((r) => ({ ...r, ...(r.requests ? { requests: r.requests.map((q) => ({ ...q })) } : {}) }));
  const ran = new Set(recs.map((r) => r.round));
  for (let round = 1; round <= schedule.rounds; round++) {
    if (ran.has(round)) continue;
    for (const { app, a, seq } of roundPlan(workloads, round)) for (const c of candidates) recs.push({ round, block: null, workload: app.id, action: a, seq, candidate: c, sent: false });
  }
  const realHeads = realHeadsOf(lines);
  for (const r of recs) for (const q of r.requests ?? []) {
    if (r.workload === HEAD_POLL.id) q.outcome = q.error ? "error" : q.head === undefined ? "wrong" : headOutcome(q, realHeads, headStaleBlocks);
    else q.outcome = q.error ? "error" : references[q.key]?.agreed ? (q.sha === references[q.key].sha ? "correct" : "wrong") : "unverifiable";
  }
  const calls = lines.map((d) => (d.absorbed ? { ...d, absorbed: undefined } : d));
  const headPoll = workloads.find((w) => w.id === HEAD_POLL.id);
  const score = (subset, startMs, endMs, gaps = []) => scoreHeadPoll(
    scoreRun({ workloads, candidates, records: subset, references, lines: calls, measureStartMs: startMs, measureEndMs: endMs, plannedRounds: 0, counters, facts, gaps }),
    { workload: headPoll, candidates },
  );
  const primary = schedule.phases.find((p) => p.faults > 0);
  const escapes = untiedDispatches({ schedule, phase: primary, candidates, lines, roundAt: roundStarts });
  const inPrimary = new Set(primary.rounds);
  const roundStart = (r) => roundStarts.find((x) => x.round === r)?.t;
  const all = score(recs, measureStartMs, measureEndMs);
  const fault = score(recs.filter((r) => inPrimary.has(r.round)), roundStart(primary.rounds[0]) ?? measureEndMs, roundStart(primary.rounds.at(-1) + 1) ?? measureEndMs, escapes.gaps);
  const deadlines = Object.fromEntries(workloads.map((w) => [w.id, w.deadlineMs]));
  return {
    ...fault, primary, untiedToFault: escapes.byCandidate, breakdown: all.breakdown, actions: all.actions, crossCheck: all.crossCheck, bypass: all.bypass,
    phases: phaseReport({ schedule, candidates, workloads: workloads.map((w) => w.id), actions: all.actions, lines, roundAt: roundStarts }),
    exposure: exposureReport({ schedule, candidates, actions: all.actions, lines, planned, deadlines }),
  };
}

// Workload dispatches that reached a faulted upstream during a phase's rounds without the fault
// being able to tie them to one action: a key no action registered (a router that rewrote the
// request), keys of several actions, or a batch mixing an action's read with anything else. The
// fault may never have met them, so any such dispatch makes the phase's verdicts inconclusive, with
// the reason per candidate. Shared reads and requests with no workload key (probes) are expected
// and pass through by design.
const ESCAPES = ["unknown-key", "several-actions", "mixed-batch"];
export function untiedDispatches({ schedule, phase, candidates, lines, roundAt }) {
  const rounds = new Set(phase.rounds);
  const faulted = new Set(schedule.cells.filter((c) => rounds.has(c.round)).map((c) => c.upstream));
  const byCandidate = {}, gaps = [];
  for (const c of candidates) {
    const reasons = {};
    for (const d of lines) {
      if (d.tag !== c || !ESCAPES.includes(d.unattributed) || !faulted.has(d.up) || !rounds.has(roundOf(d, roundAt))) continue;
      reasons[d.unattributed] = (reasons[d.unattributed] ?? 0) + 1;
    }
    const n = Object.values(reasons).reduce((x, y) => x + y, 0);
    if (!n) continue;
    byCandidate[c] = reasons;
    gaps.push(`${c} sent ${n} workload dispatches to the faulted upstream in the ${phase.name} phase that no scheduled fault could be tied to (${Object.entries(reasons).map(([k, v]) => `${k} ${v}`).join(", ")}), so the fault may not have met them`);
  }
  return { byCandidate, gaps };
}

// Rescores the head-poll workload of a scoreRun result. Its reads have no reference agreement; each
// read's own outcome comes from the head staleness rule, and an action is unverifiable when any of
// its reads is. The verdict then follows the same tally, rows and verdict as every other workload.
export function scoreHeadPoll(scored, { workload, candidates }) {
  if (!workload) return scored;
  for (const a of scored.actions) {
    if (a.workload !== workload.id || a.outcome === "neverSent") continue;
    const outcomes = a.requests.map((q) => q.outcome);
    if (!outcomes.length || outcomes.some((x) => x === "unverifiable" || x === undefined)) { a.outcome = "unverifiable"; continue; }
    a.latencyExactMs = a.doneAt - a.schedAt;
    a.outcome = actionOutcome(outcomes, a.latencyExactMs, workload.deadlineMs);
  }
  const result = workloadResult(workload, { candidates, actions: scored.actions, breakdown: scored.breakdown, gaps: scored.gaps, hostNote: scored.hostNote });
  return { ...scored, workloads: scored.workloads.map((w) => (w.id === workload.id ? result : w)) };
}

// Tail latency is descriptive only below this much evidence per candidate and condition.
export const TAIL_EVIDENCE = Object.freeze({ verifiedActions: 200, windows: 7 });

const OUTCOMES = ["useful", "late", "wrong", "error", "unverifiable", "neverSent"];
const zero = () => Object.fromEntries(OUTCOMES.map((o) => [o, 0]));

// One candidate's outcomes over a set of scored actions, against the number the schedule planned.
export function outcomeRow(candidate, actions, scheduled) {
  const t = tally(actions);
  const windows = new Set(actions.filter((a) => a.outcome !== "neverSent").map((a) => a.round)).size;
  return {
    candidate, scheduled, neverSent: t.neverSent + scheduled - t.scheduled, verified: t.total,
    total: t.total, useful: t.useful, late: t.late, wrong: t.wrong, errors: t.errors, unverifiable: t.unverifiable,
    p50Ms: t.p50Ms, p95Ms: t.p95Ms, p95Descriptive: t.total < TAIL_EVIDENCE.verifiedActions || windows < TAIL_EVIDENCE.windows,
    windows, usefulByRound: t.usefulByRound,
  };
}

// The first actions of a phase's first round are its onset: in a fault phase, the first fault
// onset on a warm system (candidates have run since warm-up). The first actions of its later rounds
// are recurring bursts. Nothing here is a cold start.
export function splitsOf(phase, actionsPerRound) {
  const k = Math.min(phase.firstBurstActions, actionsPerRound);
  const all = { name: "all", label: `every action of the ${phase.name} phase`, has: () => true, scheduled: phase.rounds.length * actionsPerRound };
  if (!k) return [all];
  const first = phase.rounds[0];
  const onset = phase.faults ? "first fault onset (warm system)" : `first ${phase.name} round, first ${k} actions (warm system)`;
  return [
    all,
    { name: "onset", label: `${onset}: round ${first}, actions 0-${k - 1}`, has: (r, s) => r === first && s < k, scheduled: k },
    { name: "recurring-bursts", label: `recurring bursts: actions 0-${k - 1} of the later ${phase.name} rounds`, has: (r, s) => r !== first && s < k, scheduled: (phase.rounds.length - 1) * k },
    { name: "after-bursts", label: `actions ${k} and later of every ${phase.name} round`, has: (_, s) => s >= k, scheduled: phase.rounds.length * (actionsPerRound - k) },
  ];
}

const NOT_FORWARDED = ["blocked", "abandoned", "closed", "halted", "held", "refused"];

// Two-layer call cost for one candidate's proxy lines: what it sent to the proxy, what reached the
// real upstreams, why the rest did not, how many no scheduled fault could be tied to, and how many
// the rate limiter delayed. A fault's hold is never limiter delay.
export function callCost(lines) {
  const local = {}, unattributed = {};
  const byUpstream = {};
  for (const d of lines) {
    const u = (byUpstream[d.up] ??= { attempts: 0, forwarded: 0, limiterDelayed: 0 });
    u.attempts++;
    if (d.paced) u.limiterDelayed++;
    if (d.unattributed) unattributed[d.unattributed] = (unattributed[d.unattributed] ?? 0) + 1;
    if (forwarded(d)) { u.forwarded++; continue; }
    const why = d.absorbed ? (d.cancelled ? `fault-${d.fault.kind}-client-gave-up` : `fault-${d.fault.kind}`) : NOT_FORWARDED.find((k) => d[k]) ?? "other";
    local[why] = (local[why] ?? 0) + 1;
  }
  return { attempts: lines.length, forwarded: lines.filter(forwarded).length, local, unattributed, byUpstream };
}

const sendsOf = (actions) => actions.flatMap((a) => (a.requests ?? []).map((r) => ({ key: r.key, workload: a.workload })));

// The scored round a dispatch belongs to: its action's round, or for an unattributed dispatch the
// round running when it arrived.
const roundOf = (d, roundAt) => {
  if (d.at) return d.at.round;
  let round = null;
  for (const r of roundAt) if (r.t <= d.t) round = r.round;
  return round;
};

export function phaseReport({ schedule, candidates, workloads, actions, lines, roundAt }) {
  return schedule.phases.map((phase) => {
    const rounds = new Set(phase.rounds);
    const inPhase = actions.filter((a) => rounds.has(a.round));
    const splits = splitsOf(phase, schedule.actionsPerRound).map((split) => ({
      name: split.name, label: split.label,
      results: candidates.map((c) => outcomeRow(c, inPhase.filter((a) => a.candidate === c && split.has(a.round, a.seq)), split.scheduled)),
    }));
    const calls = Object.fromEntries(candidates.map((c) => {
      const mineLines = lines.filter((d) => d.tag === c && rounds.has(roundOf(d, roundAt)));
      const mine = inPhase.filter((a) => a.candidate === c);
      const b = callBreakdown(mineLines.filter(isCall), { sends: sendsOf(mine), measureStartMs: -Infinity, workloads });
      const kinds = { request: 0, retry: 0, hedge: 0 };
      for (const w of workloads) for (const k of Object.keys(kinds)) kinds[k] += b.perWorkload[w][k];
      return [c, { ...callCost(mineLines), ...kinds, probe: b.probe }];
    }));
    return { name: phase.name, rounds: phase.rounds, windows: phase.rounds.length, firstBurstActions: phase.firstBurstActions, faulted: phase.faults > 0, splits, calls };
  });
}

const quantiles = (xs) => {
  if (!xs.length) return null;
  const v = [...xs].sort((a, b) => a - b);
  const at = (p) => v[Math.min(v.length - 1, Math.ceil(p * v.length) - 1)];
  return { n: v.length, min: v[0], p50: at(0.5), p90: at(0.9), max: v.at(-1) };
};

// How stale the lag fault's replays really were: blocks behind the faulted upstream's own head and
// behind the best head any upstream had shown, and the replayed reply's age.
export function lagStats(lines, faultId) {
  const replays = lines.filter((d) => d.fault?.id === faultId && d.fault.kind === "lag" && d.fault.applied);
  const stats = (lines) => ({
    replays: lines.length,
    blocksBehindOwnHead: quantiles(lines.map((d) => d.fault.currentHead - d.fault.replayHead)),
    blocksBehindBestHead: quantiles(lines.map((d) => d.fault.bestHead - d.fault.replayHead)),
    replayAgeMs: quantiles(lines.map((d) => d.fault.replayAgeMs).filter((x) => typeof x === "number")),
  });
  const group = (by) => Object.fromEntries([...new Set(replays.map(by))].map((k) => [k, stats(replays.filter((d) => by(d) === k))]));
  const unexercised = lines.filter((d) => d.fault?.id === faultId && d.fault.skip === "unexercised-no-history");
  return { all: stats(replays), byUpstream: group((d) => d.up), byCandidate: group((d) => d.tag), unexercisedDispatches: unexercised.length };
}

// What each candidate did about one scheduled fault, judged read by read on the runner's unrounded
// clock, which the proxy shares. Only reads that one action owns are judged; a read never sent, or
// sent only inside a mixed batch, is unexercised. A read several actions share that the proxy held
// with them is listed apart in sharedReadsHeld and never sets when a candidate first met the fault.
//   exposed: a dispatch for the read met the fault on the faulted upstream before the read
//     completed. Correct within the deadline is a recovery, correct but late a late recovery, an
//     error a failure, a wrong answer a silent error.
//   avoided: before the read completed the proxy forwarded it, attributed to its action, to a
//     healthy upstream, and no dispatch of its key, attributed or not, batched or not, went to the
//     faulted one; and this candidate had already met this fault earlier in the phase.
//   unexercised: anything else, including a dispatch after the read completed and a lag with no
//     earlier head to replay. Its outcomes, wrong answers included, are listed but support no claim.
function judge({ cells, id, candidate, actionAt, linesAt, sentByKey, readsAt, deadlines, firstHit, phaseOf }) {
  const buckets = { exposed: zero(), avoided: zero(), unexercised: zero() };
  for (const cell of cells) {
    const action = actionAt.get(`${candidate}|${cell.round}|${cell.seq}`);
    const met = firstHit.get(phaseOf.get(cell.round));
    for (const read of readsAt.get(`${cell.round}|${cell.seq}`) ?? []) {
      const rec = action?.requests?.find((r) => r.key === read.key);
      if (!rec) { buckets.unexercised.neverSent++; continue; }
      const outcome = rec.outcome === "correct" ? (rec.doneAt - action.scheduledMs <= deadlines[cell.workload] ? "useful" : "late") : rec.outcome;
      const toFaulted = (sentByKey.get(`${candidate}|${read.key}`) ?? []).filter((d) => d.t <= rec.doneAt && d.up === cell.upstream);
      const exposed = toFaulted.some((d) => d.fault?.id === id && d.fault.applied);
      const rerouted = !toFaulted.length && (linesAt.get(`${candidate}|${cell.round}|${cell.seq}`) ?? [])
        .some((d) => d.t <= rec.doneAt && d.up !== cell.upstream && forwarded(d) && d.items.some((i) => i.key === read.key));
      const bucket = exposed ? "exposed" : rerouted && met !== undefined && met < action.scheduledMs ? "avoided" : "unexercised";
      buckets[bucket][outcome]++;
    }
  }
  const reads = (b) => Object.values(b).reduce((x, y) => x + y, 0);
  return {
    candidate, status: reads(buckets.exposed) ? "exercised" : "unexercised",
    exposedReads: reads(buckets.exposed), avoidedReads: reads(buckets.avoided), unexercisedReads: reads(buckets.unexercised),
    recovered: buckets.exposed.useful, recoveredLate: buckets.exposed.late, failed: buckets.exposed.error, silentError: buckets.exposed.wrong,
    avoided: buckets.avoided.useful, avoidedLate: buckets.avoided.late, avoidedButWrong: buckets.avoided.wrong, avoidedButFailed: buckets.avoided.error,
    buckets,
  };
}

const metFault = (d, id) => d.fault?.id === id && d.fault.applied;
const isShared = (d) => d.at?.via === "shared";

export function exposureReport({ schedule, candidates, actions, lines, planned, deadlines }) {
  const actionAt = new Map(actions.map((a) => [`${a.candidate}|${a.round}|${a.seq}`, a]));
  const readsAt = new Map(planned.map((p) => [`${p.round}|${p.seq}`, p.reads.filter((r) => r.attributable)]));
  const linesAt = new Map(), sentByKey = new Map();
  const add = (map, k, d) => { if (!map.has(k)) map.set(k, []); map.get(k).push(d); };
  for (const d of lines) {
    if (d.at) add(linesAt, `${d.tag}|${d.at.round}|${d.at.seq}`, d);
    for (const key of new Set((d.items ?? []).map((i) => i.key).filter(Boolean))) add(sentByKey, `${d.tag}|${key}`, d);
  }
  const byFault = new Map();
  for (const cell of schedule.cells) {
    for (const f of cell.faults) {
      if (f.kind === "lag" && cell.workload !== "head-poll") continue;
      if (!byFault.has(f.id)) byFault.set(f.id, { id: f.id, kind: f.kind, params: f, cells: [] });
      byFault.get(f.id).cells.push(cell);
    }
  }
  const phaseOf = new Map(schedule.phases.flatMap((p) => p.rounds.map((r) => [r, p.name])));
  const phaseByName = new Map(schedule.phases.map((p) => [p.name, p]));
  return [...byFault.values()].map(({ id, kind, params, cells }) => {
    const phase = phaseByName.get(id.split(".")[0]);
    const firstHits = new Map(candidates.map((c) => {
      const first = new Map();
      for (const d of lines) {
        if (d.tag !== c || !metFault(d, id) || isShared(d)) continue;
        const p = phaseOf.get(d.at.round);
        if (!first.has(p) || d.t < first.get(p)) first.set(p, d.t);
      }
      return [c, first];
    }));
    const segments = splitsOf(phase, schedule.actionsPerRound).map((split) => {
      const mine = cells.filter((c) => split.has(c.round, c.seq));
      return {
        name: split.name, label: split.label, scheduledCells: mine.length, windows: new Set(mine.map((c) => c.round)).size,
        results: candidates.map((c) => judge({ cells: mine, id, candidate: c, actionAt, linesAt, sentByKey, readsAt, deadlines, firstHit: firstHits.get(c), phaseOf })),
      };
    }).filter((s) => s.scheduledCells);
    return {
      id, kind, params, scheduledCells: cells.length, windows: new Set(cells.map((c) => c.round)).size,
      upstreams: [...new Set(cells.map((c) => c.upstream))],
      dispatchesIntoFault: Object.fromEntries(candidates.map((c) => [c, lines.filter((d) => d.tag === c && metFault(d, id) && !isShared(d)).length])),
      sharedReadsHeld: {
        label: "reads several actions of a round share, held because every one of those actions was stalled; each counts in those actions' results, never in the per-read counts",
        byCandidate: Object.fromEntries(candidates.map((c) => {
          const held = lines.filter((d) => d.tag === c && metFault(d, id) && isShared(d));
          return [c, { dispatches: held.length, reads: new Set(held.flatMap((d) => d.items.map((i) => `${d.at.round}|${i.key}`))).size }];
        })),
      },
      ...(kind === "lag" ? { lag: lagStats(lines, id) } : {}),
      segments,
    };
  });
}
