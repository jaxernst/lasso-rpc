// Injected faults for the live runner: a spec, the deterministic schedule it expands to, and the
// injector the recording proxy consults for every candidate dispatch.
//
// A run is one scenario: one fault condition with one upstream in the faulted position, played
// through phases (a healthy control, the fault, a recovery). The schedule is keyed by round, the
// action's place in the round (`seq`, identical for every candidate) and upstream, never by
// candidate or by observed performance, and is frozen with sha256 before the first request.
//
// A dispatch meets a scheduled fault only when every request in it carries a key that belongs to
// the same single action, so every candidate's dispatches for an action, retries and hedges
// included, meet the same fault whenever they arrive. One exception: a read several actions of one
// round share is held when every one of those actions is stalled on that upstream by the same
// fault, keyed by round and upstream alone. Anything else is unattributed, forwarded untouched and
// counted apart with its reason: probes and health checks (so health checks to a faulted upstream
// still succeed), a key several actions or rounds share, and any batch that mixes such a request
// with an attributable one.
//
// Faults only hold, delay or refuse locally. A held dispatch is forwarded once on release, or never
// if the candidate gave up or the stall has no answer. A lagged head read is answered with a real
// earlier reply from the same upstream to the same read; with none to replay the fault goes
// unexercised and the dispatch is forwarded. Block-pinned reads are never lagged.
import crypto from "node:crypto";

export const FAULT_KINDS = Object.freeze({
  delay: ["ms", "jitterMs"],
  stall: ["answerAfterMs"],
  429: ["retryAfterS"],
  lag: ["blocks"],
});
const COMMON = ["kind", "actions", "p", "upstream"];
const SPEC_FIELDS = ["schema", "id", "label", "description", "seed", "headPoll", "headStaleBlocks", "stallCapMs", "phases"];
const PHASE_FIELDS = ["name", "rounds", "firstBurstActions", "faults"];
const HISTORY_PER_KEY = 256;

// Multicall3.getBlockNumber() at latest: the head as the contract sees it. Each head-poll action
// appends its index and the round's pinned block to the calldata, which the contract ignores, so
// the read is a head read with a request key no other action shares.
const MULTICALL3 = "0xca11bde05977b3631167028862be2a173976ca11";
const GET_BLOCK_NUMBER = "0x42cbb15c";
const pad = (hex) => String(hex).replace(/^0x/, "").toLowerCase().padStart(64, "0");
const isBlockNumberCall = (method, params) => method === "eth_call" && String(params?.[0]?.to).toLowerCase() === MULTICALL3 && String(params?.[0]?.data ?? params?.[0]?.input).toLowerCase().startsWith(GET_BLOCK_NUMBER);

// A dashboard polling the head: Multicall3.getBlockNumber() at latest. Only runs whose spec sets
// `headPoll` include it; its answers are judged by the head staleness rule, not by agreement.
export const HEAD_POLL = Object.freeze({
  id: "head-poll",
  label: "Head poll: Multicall3.getBlockNumber() at latest, as a dashboard polls the chain head",
  source: "https://github.com/mds1/multicall/blob/main/src/Multicall3.sol",
  deadlineMs: 1000,
  actions: Array.from({ length: 4 }, (_, a) => [[{ method: "eth_call", params: (block) => [{ to: MULTICALL3, data: GET_BLOCK_NUMBER + pad(a.toString(16)) + pad(block) }, "latest"] }]]),
});

// The head a client-visible answer reports, for head reads; undefined otherwise.
export function answerHead(method, params, result) {
  if (method === "eth_blockNumber" && typeof result === "string") return Number(result);
  if (method === "eth_getBlockByNumber" && typeof result?.number === "string") return Number(result.number);
  if (isBlockNumberCall(method, params) && typeof result === "string" && /^0x[0-9a-f]+$/i.test(result)) return Number(BigInt(result));
  return undefined;
}

export const sha256 = (data) => crypto.createHash("sha256").update(data).digest("hex");
const unit = (...parts) => parseInt(sha256(parts.join("|")).slice(0, 8), 16) / 2 ** 32;
const isObj = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
const isInt = (v, min = 0) => Number.isInteger(v) && v >= min;

// Checks a spec and fills defaults. Throws with every problem found.
export function parseSpec(raw, { upstreams, faulted }) {
  const errors = [];
  const need = (ok, msg) => { if (!ok) errors.push(msg); };
  const unknown = (obj, allowed, at) => { for (const k of Object.keys(obj ?? {})) need(allowed.includes(k), `${at}: unknown field ${k}`); };
  need(isObj(raw), "spec must be an object");
  if (!isObj(raw)) throw new Error(errors.join("; "));
  unknown(raw, SPEC_FIELDS, "spec");
  need(raw.schema === 1, "spec.schema must be 1");
  need(typeof raw.id === "string" && /^[a-z0-9][a-z0-9-]*$/.test(raw.id), "spec.id must be lowercase letters, digits and dashes");
  for (const f of ["label", "description", "seed"]) need(typeof raw[f] === "string" && raw[f].length > 0, `spec.${f} must be a non-empty string`);
  need(upstreams.includes(faulted), `--faulted must be one of the upstreams (${upstreams.join(", ")})`);
  const spec = {
    schema: 1, id: raw.id, label: raw.label, description: raw.description, seed: raw.seed,
    headPoll: raw.headPoll ?? false, headStaleBlocks: raw.headStaleBlocks ?? 2, stallCapMs: raw.stallCapMs ?? 15_000, phases: [],
  };
  need(typeof spec.headPoll === "boolean", "spec.headPoll must be true or false");
  need(isInt(spec.headStaleBlocks), "spec.headStaleBlocks must be an integer >= 0");
  need(isInt(spec.stallCapMs, 1), "spec.stallCapMs must be a positive integer");
  need(Array.isArray(raw.phases) && raw.phases.length > 0, "spec.phases must be a non-empty array");
  const names = new Set();
  for (const [pi, p] of (Array.isArray(raw.phases) ? raw.phases : []).entries()) {
    const at = `phases[${pi}]`;
    unknown(p, PHASE_FIELDS, at);
    need(typeof p?.name === "string" && /^[a-z][a-z0-9-]*$/.test(p.name) && !names.has(p.name), `${at}.name must be a unique lowercase name`);
    names.add(p?.name);
    need(isInt(p?.rounds, 1), `${at}.rounds must be a positive integer`);
    need(p?.firstBurstActions === undefined || isInt(p.firstBurstActions), `${at}.firstBurstActions must be an integer >= 0`);
    const faults = [];
    for (const [fi, f] of (p?.faults ?? []).entries()) {
      const fat = `${at}.faults[${fi}]`;
      const params = FAULT_KINDS[f?.kind];
      need(params, `${fat}.kind must be one of ${Object.keys(FAULT_KINDS).join(", ")}`);
      if (!params) continue;
      unknown(f, [...COMMON, ...params], fat);
      const actions = f.actions ?? [0, Infinity];
      need(Array.isArray(f.actions ?? []) && isInt(actions[0]) && (actions[1] === Infinity || isInt(actions[1], actions[0] + 1)), `${fat}.actions must be [from, to) with from < to`);
      const p01 = f.p ?? 1;
      need(typeof p01 === "number" && p01 > 0 && p01 <= 1, `${fat}.p must be in (0, 1]`);
      const upstream = f.upstream ?? "$faulted";
      need(upstream === "$faulted" || upstreams.includes(upstream), `${fat}.upstream must be "$faulted" or a configured upstream`);
      const n = { kind: f.kind, actions: [actions[0], actions[1] === Infinity ? null : actions[1]], p: p01, upstream: upstream === "$faulted" ? faulted : upstream };
      if (f.kind === "delay") { n.ms = f.ms; n.jitterMs = f.jitterMs ?? 0; need(isInt(f.ms, 1) && isInt(n.jitterMs), `${fat}: delay needs ms >= 1 and jitterMs >= 0`); }
      if (f.kind === "stall") { n.answerAfterMs = f.answerAfterMs ?? null; need(n.answerAfterMs === null || isInt(n.answerAfterMs, 1), `${fat}.answerAfterMs must be null or a positive integer`); }
      if (f.kind === "429") { n.retryAfterS = f.retryAfterS; need(isInt(f.retryAfterS, 1), `${fat}.retryAfterS must be a positive integer`); }
      if (f.kind === "lag") { n.blocks = f.blocks; need(isInt(f.blocks, 1), `${fat}.blocks must be a positive integer`); }
      faults.push(n);
    }
    spec.phases.push({ name: p?.name, rounds: p?.rounds, firstBurstActions: p?.firstBurstActions ?? 0, faults });
  }
  need(spec.phases.some((p) => p.faults.length), "at least one phase must schedule a fault");
  need(!spec.phases.some((p) => p.faults.some((f) => f.kind === "lag")) || spec.headPoll, "a lag fault needs headPoll: true, so head answers reach the client");
  if (errors.length) throw new Error(errors.join("; "));
  return spec;
}

// The actions of one round, in the order every candidate plays them: workloads rotate by round,
// actions run in order within each workload. `seq` is the action's place in that order.
export function roundPlan(apps, round, perWorkload = Infinity) {
  const order = apps.map((_, i) => apps[(i + round) % apps.length]);
  const plan = [];
  for (const app of order) for (let a = 0; a < Math.min(perWorkload, app.actions.length); a++) plan.push({ app, a, seq: plan.length });
  return plan;
}

// Every scheduled fault cell: (round, seq, upstream) with the faults that apply there. Round 0 is
// the unscored warm-up and never faulted; scored rounds number from 1 across the phases in order.
export function expandSchedule(spec, apps, upstreams) {
  const phases = [], cells = [];
  let round = 1;
  for (const phase of spec.phases) {
    const rounds = Array.from({ length: phase.rounds }, (_, i) => round + i);
    phases.push({ name: phase.name, rounds, firstBurstActions: phase.firstBurstActions, faults: phase.faults.length });
    for (const r of rounds) {
      for (const { app, a, seq } of roundPlan(apps, r)) {
        for (const up of upstreams) {
          const faults = [];
          phase.faults.forEach((f, i) => {
            const id = `${phase.name}.${i}`;
            if (f.upstream !== up || seq < f.actions[0] || (f.actions[1] !== null && seq >= f.actions[1])) return;
            if (f.p < 1 && unit(spec.seed, r, seq, up, id) >= f.p) return;
            const { actions: _a, p: _p, upstream: _u, ...params } = f;
            faults.push({ id, ...params });
          });
          if (faults.length) cells.push({ round: r, seq, workload: app.id, action: a, upstream: up, faults });
        }
      }
    }
    round += phase.rounds;
  }
  return { rounds: round - 1, actionsPerRound: roundPlan(apps, 1).length, phases, cells };
}

// Method sentences for a spec with stall faults: what still reaches the stalled upstream and
// whether a held read can still answer before the client gives up.
export function stallMethod(spec, giveUpMs) {
  const stalls = spec.phases.flatMap((p) => p.faults).filter((f) => f.kind === "stall");
  if (!stalls.length) return [];
  const holds = [...new Set(stalls.map((f) => f.answerAfterMs ?? spec.stallCapMs))];
  const s = (ms) => `${ms / 1000} s`;
  return [
    "Health checks and probes still reach the stalled upstream during the stall.",
    holds.every((ms) => ms >= giveUpMs)
      ? `A stalled read is held until the client's ${s(giveUpMs)} give-up, so it can't return in time.`
      : `A stalled read is held ${holds.map(s).join(" or ")}${stalls.some((f) => f.answerAfterMs === null) ? "" : " and then forwarded"}.`,
  ];
}

const HEAD_TAGS = new Set(["latest", "pending"]);
const BLOCK_ARG = { eth_call: 1, eth_getBalance: 1, eth_getCode: 1, eth_getTransactionCount: 1, eth_getStorageAt: 2 };

// A read whose answer depends on the upstream's current head. Only these may be lagged.
export function isHeadRead(method, params) {
  if (method === "eth_blockNumber") return true;
  if (method === "eth_getBlockByNumber") return HEAD_TAGS.has(params?.[0]);
  const at = BLOCK_ARG[method];
  return at !== undefined && (params?.[at] === undefined || HEAD_TAGS.has(params[at]));
}
// The read a replay must match: the same request, except that every head-poll action is the same
// getBlockNumber() read whatever its appended index.
const headKey = (method, params) => (isBlockNumberCall(method, params) ? `eth_call|${MULTICALL3}|${GET_BLOCK_NUMBER}|${params?.[1] ?? "latest"}` : `${method}|${JSON.stringify(params ?? [])}`);

// Is the candidate's head answer stale? Judged against the highest head any upstream really
// returned through the proxy by the time the answer came back. `realHeads` are { t, head }.
export function headOutcome(answer, realHeads, staleBlocks) {
  if (answer.error || answer.head === undefined) return null;
  let ref = -Infinity;
  for (const h of realHeads) if (h.t <= answer.doneAt && h.head > ref) ref = h.head;
  if (ref === -Infinity) return "unverifiable";
  return answer.head >= ref - staleBlocks ? "correct" : "wrong";
}

export class FaultInjector {
  constructor({ spec, schedule, exempt = ["eligibility", "reference"] }) {
    this.spec = spec;
    this.exempt = new Set(exempt);
    this.cells = new Map(schedule.cells.map((c) => [`${c.round}|${c.seq}|${c.upstream}`, c.faults]));
    this.keys = new Map();
    this.roundAt = [];
    this.planned = [];
    this.ordinals = new Map();
    this.heads = {};
    this.history = new Map();
  }

  // Request keys of the round's actions. A key that several actions send (the same reserves read
  // for every lending user) belongs to no action but remembers the round and actions that share
  // it; one an earlier round already sent belongs to nothing.
  beginRound(round, actions, t) {
    this.roundAt.push({ round, t });
    const owners = new Map();
    for (const { seq, keys } of actions) for (const k of new Set(keys)) if (k) owners.set(k, [...(owners.get(k) ?? []), seq]);
    for (const [k, seqs] of owners) this.keys.set(k, this.keys.has(k) ? { shared: true } : seqs.length === 1 ? { round, seq: seqs[0] } : { shared: true, round, seqs });
    for (const { seq, keys } of actions) this.planned.push({ round, seq, reads: [...new Set(keys)].map((key) => ({ key, attributable: Boolean(key) && !this.keys.get(key).shared })) });
  }

  // The one action a dispatch serves, or why there is none. A dispatch of reads that the same
  // actions of one round share also carries that round and those actions.
  locate(tag, items) {
    if (this.exempt.has(tag)) return null;
    const found = new Map(), reasons = new Set(), groups = new Map();
    for (const { key } of items) {
      const owned = key ? this.keys.get(key) : null;
      if (!key) reasons.add("no-workload-key");
      else if (!owned) reasons.add("unknown-key");
      else if (owned.shared) {
        reasons.add("shared-key");
        groups.set(owned.round === undefined ? "earlier-round" : `${owned.round}|${owned.seqs.join(",")}`, owned);
      } else found.set(`${owned.round}|${owned.seq}`, owned);
    }
    if (found.size === 1 && !reasons.size) return { ...found.values().next().value, via: "key" };
    if (found.size > 1) return { unattributed: "several-actions" };
    if (found.size === 1) return { unattributed: "mixed-batch" };
    if (reasons.size > 1) return { unattributed: "mixed-batch" };
    const [group] = groups.values();
    return { unattributed: [...reasons][0], ...(groups.size === 1 && group.round !== undefined ? { shared: { round: group.round, seqs: group.seqs } } : {}) };
  }

  // What to do with one candidate dispatch. Returns null (forward untouched) or a decision with
  // `log`, `holdMs` and either `then: "forward" | "drop"` or a local `respond`.
  decide({ tag, slug, parsed, items, t }) {
    const at = this.locate(tag, items);
    if (!at) return null;
    if (at.unattributed) return (at.shared && this.sharedStall(at.shared, slug)) || { unattributed: at.unattributed };
    const faults = this.cells.get(`${at.round}|${at.seq}|${slug}`);
    if (!faults) return { at };
    // Delay jitter is drawn per read and upstream, from the candidate's count of dispatches for that
    // read on that upstream, so a retry of one read never shifts the hold another read meets.
    const reads = items.map((i) => i.key).join(",");
    const okey = `${tag}|${slug}|${reads}`;
    const ordinal = this.ordinals.get(okey) ?? 0;
    this.ordinals.set(okey, ordinal + 1);
    let skipped = null;
    for (const f of faults) {
      const log = { id: f.id, kind: f.kind };
      if (f.kind === "lag") {
        const single = parsed && !Array.isArray(parsed) && isHeadRead(parsed.method, parsed.params);
        const replay = single ? this.replay(slug, parsed, f.blocks, t) : null;
        if (!replay) { skipped ??= { ...log, applied: false, skip: single ? "unexercised-no-history" : "pinned" }; continue; }
        const body = JSON.stringify({ ...replay.json, id: parsed.id ?? null });
        return { at, log: { ...log, applied: true, replayHead: replay.head, currentHead: this.heads[slug], bestHead: Math.max(...Object.values(this.heads)), replayAgeMs: replay.ageMs }, holdMs: 0, respond: { status: 200, headers: {}, body } };
      }
      if (f.kind === "delay") {
        const holdMs = f.ms + Math.floor(unit(this.spec.seed, at.round, at.seq, slug, f.id, reads, ordinal) * (f.jitterMs + 1));
        return { at, log: { ...log, applied: true, holdMs }, holdMs, then: "forward" };
      }
      if (f.kind === "stall") return { at, ...this.stall(f) };
      const body = JSON.stringify({ jsonrpc: "2.0", id: Array.isArray(parsed) ? null : parsed?.id ?? null, error: { code: 429, message: "Too Many Requests" } });
      return { at, log: { ...log, applied: true }, holdMs: 0, respond: { status: 429, headers: { "retry-after": String(f.retryAfterS) }, body } };
    }
    return { at, log: skipped };
  }

  stall(f) {
    const answers = f.answerAfterMs !== null;
    const holdMs = answers ? f.answerAfterMs : this.spec.stallCapMs;
    return { log: { id: f.id, kind: f.kind, applied: true, holdMs }, holdMs, then: answers ? "forward" : "drop" };
  }

  // A read the actions `seqs` of `round` share is held only when every one of them is stalled on
  // this upstream by the same fault, so the decision never depends on which candidate sent it. Each
  // action's fault is the one its own pinned reads meet: the first in its cell that is not a lag.
  sharedStall({ round, seqs }, slug) {
    const stalls = seqs.map((seq) => (this.cells.get(`${round}|${seq}|${slug}`) ?? []).find((f) => f.kind !== "lag"));
    if (stalls.some((f) => f?.kind !== "stall" || f.id !== stalls[0].id)) return null;
    return { at: { round, seqs, via: "shared" }, ...this.stall(stalls[0]) };
  }

  // Records a real reply from an upstream: its head, and head-read answers for later replay.
  observe({ slug, parsed, json, t }) {
    if (!parsed || Array.isArray(parsed) || !json || Array.isArray(json) || !("result" in json) || !isHeadRead(parsed.method, parsed.params)) return undefined;
    const head = answerHead(parsed.method, parsed.params, json.result);
    if (head !== undefined) this.heads[slug] = Math.max(this.heads[slug] ?? -Infinity, head);
    const atHead = head ?? this.heads[slug];
    if (atHead === undefined) return head;
    const key = `${slug}|${headKey(parsed.method, parsed.params)}`;
    const list = this.history.get(key) ?? [];
    list.push({ head: atHead, t, json });
    if (list.length > HISTORY_PER_KEY) list.shift();
    this.history.set(key, list);
    return head;
  }

  // The newest real reply this upstream gave to the same request at least `blocks` below its
  // current head, or null when there is none yet.
  replay(slug, parsed, blocks, now) {
    const current = this.heads[slug];
    if (current === undefined) return null;
    const list = this.history.get(`${slug}|${headKey(parsed.method, parsed.params)}`) ?? [];
    for (let i = list.length - 1; i >= 0; i--) {
      if (list[i].head <= current - blocks) return { json: list[i].json, head: list[i].head, ageMs: now === undefined ? null : Math.round(now - list[i].t) };
    }
    return null;
  }
}
