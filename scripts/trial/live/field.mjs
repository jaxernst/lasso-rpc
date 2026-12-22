// Workloads for the observed-provider series, built from a plan's chain section, and the parts of
// a field run that sit beside the existing runner: per-round preparation, the scenario record, and
// outcome detail (archive refusals, never-sent actions, reference tiers, historical depth).
import { encode } from "./apps.mjs";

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
export function scenario(plan, chain, { upstreams, witnesses, workloads, candidates, caps, deadlinesMs }) {
  const spec = plan.chains[chain];
  return {
    id: `${plan.id}/${chain}`,
    label: `${plan.label}: ${chain}`,
    description: `Live, read-only observation of public keyless upstreams on ${chain}, with no injected faults. Every candidate sends the same pinned requests on an open-loop schedule; answers are checked against an independent reference.`,
    conditions: {
      chain, plan: plan.id, protocol: plan.protocol, workloads, deadlinesMs,
      upstreams, witnesses,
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
export function markFirstBurst(actions) {
  const byCandidate = {};
  for (const a of actions) (byCandidate[a.candidate] ??= []).push(a);
  for (const mine of Object.values(byCandidate)) {
    mine.sort((a, b) => a.scheduledMs - b.scheduledMs);
    mine.forEach((a, i) => { a.firstBurst = i < FIRST_BURST; });
  }
}

// Per-candidate detail for a workload's actions: never-sent, archive refusals, reference tiers, the
// first-burst split and a breakdown by the action's tag (log filter or historical depth).
export function detail(actions, tags) {
  const tally = (xs) => ({
    scheduled: xs.length,
    useful: xs.filter((a) => a.outcome === "useful").length,
    late: xs.filter((a) => a.outcome === "late").length,
    wrong: xs.filter((a) => a.outcome === "wrong").length,
    errors: xs.filter((a) => a.outcome === "error").length,
    neverSent: xs.filter((a) => a.outcome === "never-sent").length,
    unverifiable: xs.filter((a) => a.outcome === "unverifiable").length,
    archiveRefusals: xs.filter((a) => a.archiveRefusal).length,
  });
  const tiers = {};
  for (const a of actions) if (a.tier) tiers[a.tier] = (tiers[a.tier] ?? 0) + 1;
  const out = { ...tally(actions), verifiedByTier: tiers, firstBurst: tally(actions.filter((a) => a.firstBurst)), afterFirstBurst: tally(actions.filter((a) => !a.firstBurst)) };
  if (tags?.length) out.byTag = Object.fromEntries(tags.map((t, i) => [t, tally(actions.filter((a) => a.action === i))]));
  return out;
}
