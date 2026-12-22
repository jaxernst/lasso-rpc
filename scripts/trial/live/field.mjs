// Workloads for the observed-provider series, built from a plan's chain section, and the parts of
// a field run that sit beside the existing runner: per-round preparation, the scenario record, and
// outcome detail (archive refusals, never-sent actions, reference tiers, historical depth).
import { encode } from "./apps.mjs";
import { TIERS } from "./reference.mjs";
import { isArchiveRefusal } from "./eligibility.mjs";

const hex = (n) => "0x" + BigInt(n).toString(16);
const slot = (s) => "0x" + BigInt(s).toString(16).padStart(64, "0");

export const FIELD_SOURCES = {
  "recent-logs": "https://github.com/wevm/viem/blob/main/src/actions/public/watchContractEvent.ts",
  "historical-state": "https://github.com/DefiLlama/defillama-sdk/blob/master/src/eth/index.ts",
  "historical-item": "https://github.com/blockscout/blockscout/blob/master/apps/ethereum_jsonrpc/lib/ethereum_jsonrpc/receipts.ex",
};

// Requests take the round context: `block` is the round's pin as hex, `pin` the same as a number,
// and `items` the transaction chosen for each historical depth this round.
export function fieldWorkloads(plan, chain) {
  const spec = plan.chains[chain];
  const out = [];
  if (spec.recentLogs) {
    const { rangeBlocks, filters } = spec.recentLogs;
    out.push({
      id: "recent-logs",
      label: `Recent Transfer logs: eth_getLogs over the last ${rangeBlocks} blocks up to the pinned block, one token per action, as an activity feed polls`,
      source: FIELD_SOURCES["recent-logs"],
      deadlineMs: plan.deadlinesMs["recent-logs"],
      actions: filters.map((f) => [[{ method: "eth_getLogs", params: (block, ctx) => [{ address: f.address, topics: f.topics, fromBlock: hex(ctx.pin - rangeBlocks + 1), toBlock: block }] }]]),
      tags: filters.map((f) => f.label),
    });
  }
  // One workload per depth, so a depth no upstream serves shows as its own capability gap instead
  // of hiding the depths that are served.
  if (spec.historical) {
    const { depths, native, token, tokenSupplySlot } = spec.historical;
    for (const [name, d] of Object.entries(depths)) {
      const at = (ctx) => hex(ctx.pin - d);
      out.push({
        id: `historical-state-${name}`,
        label: `Historical state ${d} blocks below the pinned block: a native balance, a token totalSupply call and its storage slot, as a TVL adapter reads a past block`,
        source: FIELD_SOURCES["historical-state"],
        deadlineMs: plan.deadlinesMs["historical-state"],
        actions: [[[
          { method: "eth_getBalance", params: (_, ctx) => [native, at(ctx)] },
          { method: "eth_call", params: (_, ctx) => [{ to: token, data: encode("totalSupply()") }, at(ctx)] },
          { method: "eth_getStorageAt", params: (_, ctx) => [token, slot(tokenSupplySlot), at(ctx)] },
        ]]],
      });
    }
    for (const [name, d] of Object.entries(depths)) {
      out.push({
        id: `historical-item-${name}`,
        label: `Historical item ${d} blocks below the pinned block: the block by number, then the receipt of its middle transaction, as an explorer opens a block and a transaction`,
        source: FIELD_SOURCES["historical-item"],
        deadlineMs: plan.deadlinesMs["historical-item"],
        actions: [[
          [{ method: "eth_getBlockByNumber", params: (_, ctx) => [hex(ctx.pin - d), false] }],
          [{ method: "eth_getTransactionReceipt", params: (_, ctx) => [ctx.items[name]], when: (ctx) => Boolean(ctx.items?.[name]) }],
        ]],
      });
    }
  }
  return out;
}

// The transaction each historical depth reads this round: the middle one of the block at that
// depth, read once through the reference before any candidate is scheduled.
export async function prepareRound(plan, chain, pin, read) {
  const depths = plan.chains[chain].historical?.depths ?? {};
  const items = {};
  const reads = [];
  for (const [name, d] of Object.entries(depths)) {
    try {
      const b = await read("eth_getBlockByNumber", [hex(pin - d), false]);
      const txs = b?.transactions ?? [];
      items[name] = txs.length ? (typeof txs[0] === "string" ? txs : txs.map((t) => t.hash))[Math.floor(txs.length / 2)] : null;
      reads.push({ depth: name, block: pin - d, transactions: txs.length });
    } catch (e) {
      items[name] = null;
      reads.push({ depth: name, block: pin - d, error: String(e.message).slice(0, 160) });
    }
  }
  return { items, reads };
}

// The scenario a field summary belongs to: what stays fixed across runs, so windows can be paired.
// Volatile values (ports, paths, times, eligibility outcomes) stay out.
export function scenario(plan, chain, { upstreams, witnesses, workloads, candidates, caps, deadlinesMs, ceilings }) {
  const spec = plan.chains[chain];
  return {
    id: `${plan.id}-${chain}`,
    label: `${plan.label}: ${chain}`,
    description: `Live, read-only observation of public keyless upstreams on ${chain}, with no injected faults. Every candidate sends the same pinned requests on an open-loop schedule; answers are checked against an independent reference.`,
    conditions: {
      chain, plan: plan.id, protocol: plan.protocol, workloads, deadlinesMs,
      upstreams, witnesses, rateCeilings: ceilings,
      recentLogs: spec.recentLogs ?? null,
      historical: spec.historical ?? null,
      sampling: { rounds: caps.rounds, schedule: "open loop; workloads rotate per round; candidate order rotates per action", pinBehind: caps.pinBehind },
      budget: { gapMs: caps.gapMs, maxClientActionsPerSecond: caps.maxClientActionsPerSecond, maxDispatches: caps.maxDispatches, stopAfterRateLimits: caps.stopAfterRateLimits },
      reference: "independent checks: header hash, receipts root, Merkle proof, split-range and bloom consistency, then agreement of at least two answering upstreams or witnesses; see live/reference.mjs",
    },
    controls: candidates.filter((c) => c !== "lasso"),
  };
}

// A candidate's first scheduled actions in a window, across workloads, form its first burst: the
// cold-start sends the protocol reports apart from the rest.
export const FIRST_BURST = 3;
export function markFirstBurst(records) {
  const byCandidate = {};
  for (const r of records) (byCandidate[r.candidate] ??= []).push(r);
  for (const mine of Object.values(byCandidate)) {
    [...mine].sort((a, b) => a.scheduledMs - b.scheduledMs).forEach((r, i) => { r.firstBurst = i < FIRST_BURST; });
  }
}

const VERIFIED = ["useful", "late", "wrong", "error"];
const errorsOf = (a) => (a.requests ?? []).map((q) => q.error).filter(Boolean);

// Extra result fields for a field run, from a row's scored actions and the run's references:
// archive refusals among the candidate's own errors, the weakest reference tier behind each verified
// action, how each verified action's block relates to the round's finality anchor, actions whose
// log references found split-check conflicts, the first-burst split, and per-tag counts.
export function fieldDetail(references) {
  const weakest = (keys) => keys.map((k) => TIERS.indexOf(references[k]?.tier)).reduce((a, b) => Math.max(a, b), -1);
  return (actions, workload) => {
    const tally = (xs) => ({
      scheduled: xs.length,
      verified: xs.filter((a) => VERIFIED.includes(a.outcome)).length,
      useful: xs.filter((a) => a.outcome === "useful").length,
      neverSent: xs.filter((a) => a.outcome === "neverSent").length,
      unverifiable: xs.filter((a) => a.outcome === "unverifiable").length,
      archiveRefusals: xs.filter((a) => errorsOf(a).some(isArchiveRefusal)).length,
    });
    const verifiedByTier = {}, finality = {};
    let conflicts = 0;
    for (const a of actions) {
      const keys = a.keys ?? (a.requests ?? []).map((q) => q.key);
      if (keys.some((k) => references[k]?.conflicts?.length)) conflicts++;
      if (!VERIFIED.includes(a.outcome)) continue;
      const tier = TIERS[weakest(keys)];
      if (tier) verifiedByTier[tier] = (verifiedByTier[tier] ?? 0) + 1;
      const f = keys.map((k) => references[k]?.finality ?? "unknown").reduce((x, y) => (x === "unknown" || y === "unknown" ? "unknown" : x === "above-reported-finalized" || y === "above-reported-finalized" ? "above-reported-finalized" : x));
      finality[f] = (finality[f] ?? 0) + 1;
    }
    const out = {
      archiveRefusals: tally(actions).archiveRefusals, verifiedByTier, finality, referenceConflicts: conflicts,
      firstBurst: tally(actions.filter((a) => a.firstBurst)), afterFirstBurst: tally(actions.filter((a) => !a.firstBurst)),
    };
    if (workload.tags?.length) out.byTag = Object.fromEntries(workload.tags.map((t, i) => [t, tally(actions.filter((a) => a.action === i))]));
    return out;
  };
}

// Problems with a plan's frozen series: no top-level rounds (each chain sets its own), windows
// numbered from 1 with exact UTC slots in order and never overlapping, and each window's chains a
// subset of the plan's in a fixed order. A window may be planned short: `plannedShort` gives the
// reason and any chain rounds lower than the chain's own.
export function validateSchedule(plan) {
  const errors = [];
  const need = (ok, msg) => { if (!ok) errors.push(msg); };
  need(plan.rounds === undefined, "plan.rounds is not used; each chain sets its own rounds");
  for (const [c, spec] of Object.entries(plan.chains ?? {})) need(Number.isInteger(spec.rounds) && spec.rounds > 0, `plan.chains.${c}.rounds must be a positive integer`);
  const windows = plan.schedule?.windows;
  if (windows === undefined) return errors;
  need(Array.isArray(windows) && windows.length > 0, "plan.schedule.windows must be a non-empty list");
  let prevEnd = -Infinity;
  for (const [i, w] of (windows ?? []).entries()) {
    const at = `plan.schedule.windows[${i}]`;
    need(w.id === i + 1, `${at}.id must be ${i + 1}`);
    const start = Date.parse(w.startUtc), end = Date.parse(w.endUtc);
    need(/Z$/.test(w.startUtc ?? "") && /Z$/.test(w.endUtc ?? "") && start < end, `${at} needs UTC startUtc before endUtc`);
    need(start >= prevEnd, `${at} overlaps the window before it`);
    prevEnd = end;
    need(Array.isArray(w.chains) && w.chains.length > 0 && new Set(w.chains).size === w.chains.length && w.chains.every((c) => plan.chains[c]), `${at}.chains must list distinct plan chains`);
    if (w.plannedShort) {
      need(typeof w.plannedShort.reason === "string" && w.plannedShort.reason.length > 0, `${at}.plannedShort.reason is required`);
      for (const [c, n] of Object.entries(w.plannedShort.rounds ?? {})) need(plan.chains[c] && Number.isInteger(n) && n >= 0 && n < plan.chains[c].rounds, `${at}.plannedShort.rounds.${c} must be under the chain's rounds`);
    }
  }
  return errors;
}

// The rounds a window plans for a chain: none when the window leaves the chain out.
export const plannedRounds = (plan, window, chain) => (!window.chains.includes(chain) ? 0 : window.plannedShort?.rounds?.[chain] ?? plan.chains[chain].rounds);
