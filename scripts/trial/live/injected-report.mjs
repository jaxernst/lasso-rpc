// Reports for an injected run, as pure functions over the recorded actions, the proxy's dispatch
// log and the frozen schedule: outcomes by phase with first-burst splits, call cost at both layers
// by phase, and what each candidate did about each scheduled fault.
import { tally, callBreakdown } from "./score.mjs";

// Tail latency is descriptive only below this much evidence per candidate and condition.
export const TAIL_EVIDENCE = Object.freeze({ verifiedActions: 200, windows: 7 });

const OUTCOMES = ["useful", "late", "wrong", "error", "unverifiable", "neverSent"];
const zero = () => Object.fromEntries(OUTCOMES.map((o) => [o, 0]));

// One candidate's outcomes over a set of actions, against the number the schedule planned.
export function outcomeRow(candidate, actions, scheduled) {
  const t = tally(actions);
  const windows = new Set(actions.map((a) => a.round)).size;
  return {
    candidate, scheduled, neverSent: scheduled - actions.length, verified: t.total,
    total: t.total, useful: t.useful, late: t.late, wrong: t.wrong, errors: t.errors, unverifiable: t.unverifiable,
    p50Ms: t.p50Ms, p95Ms: t.p95Ms, p95Descriptive: t.total < TAIL_EVIDENCE.verifiedActions || windows < TAIL_EVIDENCE.windows,
    windows, usefulByRound: t.usefulByRound,
  };
}

const splitsOf = (phase, actionsPerRound) => {
  const k = Math.min(phase.firstBurstActions, actionsPerRound);
  const all = { name: "all", has: () => true, seqs: actionsPerRound };
  if (!k || k >= actionsPerRound) return [all];
  return [all, { name: "first-burst", has: (s) => s < k, seqs: k }, { name: "after-first-burst", has: (s) => s >= k, seqs: actionsPerRound - k }];
};

// Two-layer call cost for one candidate's dispatches: what it sent to the proxy, what reached the
// real upstreams, why the rest did not, and how many no scheduled fault could be tied to.
export function callCost(lines) {
  const local = {}, unattributed = {};
  const byUpstream = {};
  for (const d of lines) {
    const u = (byUpstream[d.up] ??= { attempts: 0, forwarded: 0 });
    u.attempts++;
    if (d.unattributed) unattributed[d.unattributed] = (unattributed[d.unattributed] ?? 0) + 1;
    if (d.fwd) { u.forwarded++; continue; }
    const why = d.fault?.applied ? `fault-${d.fault.kind}` : d.local ?? (d.cancelled ? "cancelled-in-hold" : "other");
    local[why] = (local[why] ?? 0) + 1;
  }
  return { attempts: lines.length, forwarded: lines.filter((d) => d.fwd).length, local, unattributed, byUpstream };
}

const sendsOf = (actions) => actions.flatMap((a) => a.requests.map((r) => ({ key: r.key, workload: a.workload })));

// The scored round a dispatch belongs to: its action's round, or for an unattributed dispatch the
// round running when it arrived.
const roundOf = (d, roundAt) => {
  if (d.at) return d.at.round;
  let round = null;
  for (const r of roundAt) if (r.t <= d.t) round = r.round;
  return round;
};

export function phaseReport({ schedule, candidates, workloads, actions, dispatches, roundAt }) {
  return schedule.phases.map((phase) => {
    const rounds = new Set(phase.rounds);
    const inPhase = actions.filter((a) => rounds.has(a.round));
    const splits = splitsOf(phase, schedule.actionsPerRound).map((split) => ({
      name: split.name,
      results: candidates.map((c) => outcomeRow(c, inPhase.filter((a) => a.candidate === c && split.has(a.seq)), phase.rounds.length * split.seqs)),
    }));
    const calls = Object.fromEntries(candidates.map((c) => {
      const lines = dispatches.filter((d) => d.tag === c && rounds.has(roundOf(d, roundAt)));
      const mine = inPhase.filter((a) => a.candidate === c);
      const b = callBreakdown(lines, { sends: sendsOf(mine), measureStartMs: -Infinity, workloads });
      const kinds = { request: 0, retry: 0, hedge: 0 };
      for (const w of workloads) for (const k of Object.keys(kinds)) kinds[k] += b.perWorkload[w][k];
      return [c, { ...callCost(lines), ...kinds, probe: b.probe }];
    }));
    return { name: phase.name, rounds: phase.rounds, windows: phase.rounds.length, firstBurstActions: phase.firstBurstActions, faulted: phase.faults > 0, splits, calls };
  });
}

// For each scheduled fault and candidate, every scheduled cell lands in exactly one bucket, and
// only observed exposure supports a claim:
//   exposed: the proxy saw a dispatch for that action meet the fault on the faulted upstream;
//     a correct answer is a recovery, an error a failure, a wrong answer a silent error.
//   avoided: no dispatch for that action reached the faulted upstream, after this candidate had
//     already met this fault earlier in the phase; scored the same way.
//   unexercised: neither, including a dispatch the fault could not apply to (a lag with no earlier
//     head to replay). Its outcomes are listed but support no claim.
export function exposureReport({ schedule, candidates, actions, dispatches }) {
  const actionAt = new Map(actions.map((a) => [`${a.candidate}|${a.round}|${a.seq}`, a]));
  const linesAt = new Map();
  for (const d of dispatches) {
    if (!d.at) continue;
    const k = `${d.tag}|${d.at.round}|${d.at.seq}`;
    if (!linesAt.has(k)) linesAt.set(k, []);
    linesAt.get(k).push(d);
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
  return [...byFault.values()].map(({ id, kind, params, cells }) => ({
    id, kind, params, scheduledCells: cells.length, windows: new Set(cells.map((c) => c.round)).size,
    upstreams: [...new Set(cells.map((c) => c.upstream))],
    results: candidates.map((c) => {
      const hits = dispatches.filter((d) => d.tag === c && d.fault?.id === id && d.fault.applied);
      const firstHit = new Map();
      for (const d of hits) { const p = phaseOf.get(d.at.round); if (!firstHit.has(p) || d.t < firstHit.get(p)) firstHit.set(p, d.t); }
      const buckets = { exposed: zero(), avoided: zero(), unexercised: zero() };
      for (const cell of cells) {
        const lines = (linesAt.get(`${c}|${cell.round}|${cell.seq}`) ?? []).filter((d) => d.up === cell.upstream);
        const action = actionAt.get(`${c}|${cell.round}|${cell.seq}`);
        const met = firstHit.get(phaseOf.get(cell.round));
        const bucket = lines.some((d) => d.fault?.id === id && d.fault.applied) ? "exposed"
          : !lines.length && action && met !== undefined && met < action.scheduledMs ? "avoided" : "unexercised";
        buckets[bucket][action?.outcome ?? "neverSent"]++;
      }
      const cellsIn = (b) => Object.values(b).reduce((x, y) => x + y, 0);
      const exposedCells = cellsIn(buckets.exposed);
      return {
        candidate: c, status: exposedCells ? "exercised" : "unexercised",
        exposedCells, avoidedCells: cellsIn(buckets.avoided), unexercisedCells: cellsIn(buckets.unexercised),
        recovered: buckets.exposed.useful + buckets.exposed.late, recoveredOnTime: buckets.exposed.useful,
        avoided: buckets.avoided.useful + buckets.avoided.late,
        failed: buckets.exposed.error + buckets.avoided.error,
        silentError: buckets.exposed.wrong + buckets.avoided.wrong,
        dispatchesIntoFault: hits.length,
        buckets,
      };
    }),
  }));
}
