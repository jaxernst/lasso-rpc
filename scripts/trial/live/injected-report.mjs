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
// real upstreams, and why the rest did not.
export function callCost(lines) {
  const local = {};
  const byUpstream = {};
  for (const d of lines) {
    const u = (byUpstream[d.up] ??= { attempts: 0, forwarded: 0 });
    u.attempts++;
    if (d.fwd) { u.forwarded++; continue; }
    const why = d.fault?.applied ? `fault-${d.fault.kind}` : d.local ?? (d.cancelled ? "cancelled-in-hold" : "other");
    local[why] = (local[why] ?? 0) + 1;
  }
  return { attempts: lines.length, forwarded: lines.filter((d) => d.fwd).length, local, byUpstream };
}

const sendsOf = (actions) => actions.flatMap((a) => a.requests.map((r) => ({ key: r.key, workload: a.workload })));

export function phaseReport({ schedule, candidates, workloads, actions, dispatches }) {
  return schedule.phases.map((phase) => {
    const rounds = new Set(phase.rounds);
    const inPhase = actions.filter((a) => rounds.has(a.round));
    const splits = splitsOf(phase, schedule.actionsPerRound).map((split) => ({
      name: split.name,
      results: candidates.map((c) => outcomeRow(c, inPhase.filter((a) => a.candidate === c && split.has(a.seq)), phase.rounds.length * split.seqs)),
    }));
    const calls = Object.fromEntries(candidates.map((c) => {
      const lines = dispatches.filter((d) => d.tag === c && d.at && rounds.has(d.at.round));
      const mine = inPhase.filter((a) => a.candidate === c);
      const b = callBreakdown(lines, { sends: sendsOf(mine), measureStartMs: -Infinity, workloads });
      const kinds = { request: 0, retry: 0, hedge: 0 };
      for (const w of workloads) for (const k of Object.keys(kinds)) kinds[k] += b.perWorkload[w][k];
      return [c, { ...callCost(lines), ...kinds, probe: b.probe }];
    }));
    return { name: phase.name, rounds: phase.rounds, windows: phase.rounds.length, firstBurstActions: phase.firstBurstActions, faulted: phase.faults > 0, splits, calls };
  });
}

// For each scheduled fault and candidate, each scheduled cell lands in exactly one bucket:
// avoided (the candidate never sent that action to the faulted upstream), exposed (a dispatch
// for it met the fault), or contacted but not exposed (the fault did not apply, as when a lag
// had no earlier head to replay). Within a bucket, cells are split by the action's outcome.
// `recovered` needs observed exposure.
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
  return [...byFault.values()].map(({ id, kind, params, cells }) => ({
    id, kind, params, scheduledCells: cells.length, windows: new Set(cells.map((c) => c.round)).size,
    upstreams: [...new Set(cells.map((c) => c.upstream))],
    results: candidates.map((c) => {
      const buckets = { avoided: zero(), exposed: zero(), contactedUnexposed: zero() };
      for (const cell of cells) {
        const lines = (linesAt.get(`${c}|${cell.round}|${cell.seq}`) ?? []).filter((d) => d.up === cell.upstream);
        const exposed = lines.some((d) => d.fault?.id === id && d.fault.applied);
        const bucket = exposed ? "exposed" : lines.length ? "contactedUnexposed" : "avoided";
        buckets[bucket][actionAt.get(`${c}|${cell.round}|${cell.seq}`)?.outcome ?? "neverSent"]++;
      }
      const hits = dispatches.filter((d) => d.tag === c && d.fault?.id === id && d.fault.applied);
      const ok = (b) => b.useful + b.late;
      return {
        candidate: c,
        avoided: ok(buckets.avoided),
        recovered: ok(buckets.exposed),
        recoveredOnTime: buckets.exposed.useful,
        failed: buckets.avoided.error + buckets.exposed.error + buckets.contactedUnexposed.error,
        silentError: buckets.avoided.wrong + buckets.exposed.wrong + buckets.contactedUnexposed.wrong,
        exposedCells: Object.values(buckets.exposed).reduce((a, b) => a + b, 0),
        dispatchesIntoFault: hits.length,
        dispatchesIntoFaultByAttribution: { key: hits.filter((d) => d.at?.via === "key").length, position: hits.filter((d) => d.at?.via === "position").length },
        buckets,
      };
    }),
  }));
}
