import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { spawn, spawnSync } from "node:child_process";
import { fileURLToPath, pathToFileURL } from "node:url";
import { APPS, materialize, requestKey } from "./apps.mjs";
import { FaultInjector, HEAD_POLL, answerHead, expandSchedule, headOutcome, isHeadRead, parseSpec, roundPlan, sha256, stallMethod } from "./faults.mjs";
import { Recorder, forwarded } from "./proxy.mjs";
import { startMockUpstream } from "./mock-upstream.mjs";
import { SCORING, actionOutcome, validateSummary } from "./score.mjs";
import { exposureReport, isCall, scoreInjected, splitsOf } from "./injected-report.mjs";
import { loadRun } from "./evidence.mjs";
import { dailyGuardStops, describeDailyGuards, untilDailyGuard } from "./daily-guard.mjs";

const LIVE = path.join(path.dirname(fileURLToPath(import.meta.url)), "../live.mjs");
const scratch = () => fs.mkdtempSync(path.join(os.tmpdir(), "live-faults-"));
const run = (args, env = {}) => {
  const clean = { ...process.env };
  for (const v of ["ROUTING_PROOF_OUTPUT", "ROUTING_PROOF_DIR", "LIVE_HOLD_FILE"]) delete clean[v];
  return spawnSync(process.execPath, [LIVE, ...args], { encoding: "utf8", env: { ...clean, ...env }, timeout: 60_000 });
};
const UPS = ["publicnode", "blockpi"];
const SPEC = {
  schema: 1, id: "stall-first-burst", label: "First burst of stalled replies", description: "The faulted upstream holds the first three actions of each round.", seed: "t1",
  phases: [{ name: "control", rounds: 1 }, { name: "fault", rounds: 2, firstBurstActions: 3, faults: [{ kind: "stall", actions: [0, 3] }] }, { name: "recovery", rounds: 1, firstBurstActions: 3 }],
};
const writeSpec = (spec) => { const f = path.join(scratch(), "spec.json"); fs.writeFileSync(f, JSON.stringify(spec)); return f; };

test("a spec is checked whole and filled with defaults", () => {
  const spec = parseSpec(SPEC, { upstreams: UPS, faulted: "blockpi" });
  assert.equal(spec.phases[1].faults[0].upstream, "blockpi");
  assert.deepEqual(spec.phases[1].faults[0].actions, [0, 3]);
  assert.equal(spec.phases[1].faults[0].answerAfterMs, null);
  assert.throws(() => parseSpec({ ...SPEC, phases: [{ name: "control", rounds: 1 }] }, { upstreams: UPS, faulted: "blockpi" }), /at least one phase must schedule a fault/);
  assert.throws(() => parseSpec({ ...SPEC, extra: 1 }, { upstreams: UPS, faulted: "blockpi" }), /unknown field extra/);
  assert.throws(() => parseSpec(SPEC, { upstreams: UPS, faulted: "drpc" }), /--faulted/);
  const lag = { ...SPEC, phases: [{ name: "fault", rounds: 1, faults: [{ kind: "lag", blocks: 5 }] }] };
  assert.throws(() => parseSpec(lag, { upstreams: UPS, faulted: "blockpi" }), /headPoll/);
  assert.throws(() => parseSpec({ ...SPEC, phases: [{ name: "f", rounds: 1, faults: [{ kind: "delay" }] }] }, { upstreams: UPS, faulted: "blockpi" }), /delay needs ms/);
});

test("the schedule is keyed by round, action and upstream, and is the same for the same spec", () => {
  const spec = parseSpec({ ...SPEC, phases: [...SPEC.phases.slice(0, 1), { name: "fault", rounds: 4, faults: [{ kind: "429", retryAfterS: 2, p: 0.5 }] }] }, { upstreams: UPS, faulted: "publicnode" });
  const a = expandSchedule(spec, APPS, UPS), b = expandSchedule(spec, APPS, UPS);
  assert.equal(sha256(JSON.stringify(a)), sha256(JSON.stringify(b)));
  assert.equal(a.rounds, 5);
  assert.deepEqual(a.phases.map((p) => p.rounds), [[1], [2, 3, 4, 5]]);
  assert.ok(a.cells.every((c) => c.upstream === "publicnode" && c.round >= 2));
  assert.ok(a.cells.length > 0 && a.cells.length < 4 * a.actionsPerRound, "p thins the cells");
  const other = expandSchedule({ ...spec, seed: "t2" }, APPS, UPS);
  assert.notEqual(sha256(JSON.stringify(other)), sha256(JSON.stringify(a)));
  // seq follows the rotated workload order the runner plays.
  const plan = roundPlan(APPS, 2);
  assert.equal(plan[0].app.id, APPS[2].id);
  assert.deepEqual(plan.map((p) => p.seq), plan.map((_, i) => i));
});

test("only head reads may be lagged", () => {
  assert.ok(isHeadRead("eth_blockNumber", []));
  assert.ok(isHeadRead("eth_getBlockByNumber", ["latest", false]));
  assert.ok(isHeadRead("eth_call", [{ to: "0x1" }]));
  assert.ok(isHeadRead("eth_getBalance", ["0x1", "latest"]));
  assert.equal(isHeadRead("eth_getBalance", ["0x1", "0x10"]), false);
  assert.equal(isHeadRead("eth_getBlockByNumber", ["finalized", false]), false);
  assert.equal(isHeadRead("eth_getLogs", [{}]), false);
});

const injectorFor = (raw, faulted = "publicnode", apps = APPS) => {
  const spec = parseSpec(raw, { upstreams: UPS, faulted });
  const schedule = expandSchedule(spec, apps, UPS);
  return { spec, schedule, injector: new FaultInjector({ spec, schedule }) };
};

test("a dispatch meets a fault only through a request key one action owns", () => {
  const { injector } = injectorFor(SPEC);
  injector.beginRound(2, [{ seq: 0, keys: ["k0", "shared"] }, { seq: 5, keys: ["k5", "shared"] }], 0);
  const ask = (tag, keys, slug = "publicnode") => injector.decide({ tag, slug, parsed: { id: 1, method: "eth_call" }, items: keys.map((key) => ({ key })), t: 0 });
  for (const tag of ["lasso", "erpc", "viem", "direct-publicnode"]) {
    const d = ask(tag, ["k0"]);
    assert.equal(d.log.kind, "stall");
    assert.equal(d.then, "drop");
    assert.deepEqual(d.at, { round: 2, seq: 0, via: "key" });
  }
  assert.equal(ask("lasso", ["k5"]).log, undefined);
  assert.equal(ask("lasso", ["k0"], "blockpi").log, undefined);
  assert.equal(ask("reference", ["k0"]), null);
  assert.deepEqual(ask("lasso", ["shared"]), { unattributed: "shared-key" });
  assert.deepEqual(ask("lasso", [null]), { unattributed: "no-workload-key" });
  assert.deepEqual(ask("lasso", ["k0", "k5"]), { unattributed: "several-actions" });
  // A batch is touched only when every read in it belongs to the same one action.
  assert.deepEqual(ask("lasso", ["k0", null]), { unattributed: "mixed-batch" });
  assert.deepEqual(ask("lasso", ["k0", "shared"]), { unattributed: "mixed-batch" });
  // A key an earlier round already owned belongs to neither round.
  injector.beginRound(3, [{ seq: 0, keys: ["k0"] }], 1);
  assert.deepEqual(ask("lasso", ["k0"]), { unattributed: "shared-key" });
});

test("the lending workload's shared reserves read is unattributed, every other workload request is keyed to one action", () => {
  const { injector } = injectorFor(SPEC);
  const block = "0x10";
  const plan = roundPlan(APPS, 2);
  injector.beginRound(2, plan.map((p) => ({ seq: p.seq, keys: materialize(p.app.actions[p.a], block).flat().map((r) => requestKey(r.method, r.params)) })), 0);
  const unattributed = new Set();
  for (const p of plan) for (const r of materialize(p.app.actions[p.a], block).flat()) {
    const at = injector.locate("lasso", [{ key: requestKey(r.method, r.params) }]);
    if (at.unattributed) unattributed.add(`${p.app.id}:${r.params[0].data.slice(0, 10)}`);
    else assert.equal(at.seq, p.seq);
  }
  assert.equal(unattributed.size, 1);
  assert.match([...unattributed][0], /^lending-market:/);
});

// Every request of round `round`, keyed as the runner keys them, at a block of its own.
const roundReads = (apps, round) => {
  const block = "0x" + (0x100 + round).toString(16);
  return roundPlan(apps, round).map((p) => ({ seq: p.seq, app: p.app.id, reads: materialize(p.app.actions[p.a], block).flat().map((r) => ({ ...r, key: requestKey(r.method, r.params) })) }));
};
const begin = (injector, apps, round) => {
  const plan = roundReads(apps, round);
  injector.beginRound(round, plan.map((p) => ({ seq: p.seq, keys: p.reads.map((r) => r.key) })), 0);
  return plan;
};
const sharedKeyOf = (plan) => {
  const seen = new Map();
  for (const p of plan) for (const r of new Set(p.reads.map((x) => x.key))) seen.set(r, [...(seen.get(r) ?? []), p.seq]);
  const shared = [...seen].filter(([, seqs]) => seqs.length > 1);
  assert.equal(shared.length, 1);
  return { key: shared[0][0], seqs: shared[0][1] };
};
const TAGS = ["lasso", "erpc", "viem", "direct-publicnode", "direct-blockpi"];

test("a read several actions share is held only when every one of them is stalled by the same fault, the same for every candidate", () => {
  const lending = roundPlan(APPS, 1).filter((p) => p.app.id === "lending-market").map((p) => p.seq);
  const stall = (actions) => ({ kind: "stall", answerAfterMs: 10_000, ...(actions ? { actions } : {}) });
  const specs = {
    all: [stall()],
    mixed: [stall([lending[0], lending[0] + 1])],
    split: [stall([0, lending[1]]), stall([lending[1], 1000])],
    // Owned reads meet the first fault in their cell, here the delay, so the shared read is not held.
    delayFirst: [{ kind: "delay", ms: 5 }, stall()],
  };
  const decide = (faults, tag, slug, keys) => {
    const { injector } = injectorFor({ ...SPEC, phases: [{ name: "stall", rounds: 1, faults }] });
    const plan = begin(injector, APPS, 1);
    return { d: injector.decide({ tag, slug, parsed: { id: 1, method: "eth_call" }, items: keys(plan).map((key) => ({ key })), t: 0 }), plan };
  };
  const shared = (plan) => [sharedKeyOf(plan).key];
  for (const tag of TAGS) {
    const { d, plan } = decide(specs.all, tag, "publicnode", shared);
    assert.deepEqual(sharedKeyOf(plan).seqs, lending);
    assert.deepEqual(d, { at: { round: 1, seqs: lending, via: "shared" }, log: { id: "stall.0", kind: "stall", applied: true, holdMs: 10_000 }, holdMs: 10_000, then: "forward" });
    // The healthy upstream, a mixed stall and two different stall faults leave it untouched.
    assert.deepEqual(decide(specs.all, tag, "blockpi", shared).d, { unattributed: "shared-key" });
    assert.deepEqual(decide(specs.mixed, tag, "publicnode", shared).d, { unattributed: "shared-key" });
    assert.deepEqual(decide(specs.split, tag, "publicnode", shared).d, { unattributed: "shared-key" });
    assert.deepEqual(decide(specs.delayFirst, tag, "publicnode", shared).d, { unattributed: "shared-key" });
    // The stalled action's own read is still stalled under the mixed stall.
    const own = (plan) => [plan.find((p) => p.seq === lending[0]).reads.find((r) => r.key !== sharedKeyOf(plan).key).key];
    assert.equal(decide(specs.mixed, tag, "publicnode", own).d.log.kind, "stall");
    // A batch of the shared read with an owned one, and a probe, stay untouched.
    assert.deepEqual(decide(specs.all, tag, "publicnode", (plan) => [...shared(plan), ...own(plan)]).d, { unattributed: "mixed-batch" });
    assert.deepEqual(decide(specs.all, tag, "publicnode", () => [null]).d, { unattributed: "no-workload-key" });
  }
  assert.equal(decide(specs.all, "reference", "publicnode", shared).d, null);
});

// In-test copies of the eight real-provider windows: four specs, each run with either upstream
// faulted. Labels and descriptions are placeholders; every field that shapes the schedule is as
// planned.
const WINDOW = { schema: 1, label: "window", description: "window", seed: "injected-v1" };
const phases3 = (faults) => [{ name: "control", rounds: 3, firstBurstActions: 3 }, { name: "fault", rounds: 8, firstBurstActions: 3, faults }, { name: "recovery", rounds: 3, firstBurstActions: 3 }];
const WINDOWS = [
  { ...WINDOW, id: "delay-isolated", phases: phases3([{ kind: "delay", ms: 1500, jitterMs: 1000, p: 0.25 }]) },
  { ...WINDOW, id: "stale-head", headPoll: true, headStaleBlocks: 2, phases: phases3([{ kind: "lag", blocks: 4 }]) },
  { ...WINDOW, id: "stall-first-burst", stallCapMs: 15000, phases: phases3([{ kind: "stall", actions: [0, 3] }]) },
  { ...WINDOW, id: "throttle-429", phases: phases3([{ kind: "429", actions: [0, 6], retryAfterS: 5 }]) },
];

// sha256 of each window's expanded schedule (compact JSON), computed with the fault code as it was
// before reads several actions share could be held. Expansion must keep giving these.
const WINDOW_SCHEDULES = {
  "delay-isolated/publicnode": "9af2480b5f799455f5bc3b25636d959cbb981b72f4a3a826862b575bdb041c7b",
  "delay-isolated/blockpi": "f7e8b4530d64cf3763f3fe84dfc4ac2536df63a8a2456346e86e2bf26b839489",
  "stale-head/publicnode": "636d59895b16811489d908b8eae9a652f8b71fb988b0dd93ac0773f843b7b98b",
  "stale-head/blockpi": "57a0331d30679e617b6a98c632579bc6e7ee4c0bc9a180fc3af44426b025a9a4",
  "stall-first-burst/publicnode": "0a7c37eed3f8ca34401f26131b4910cb8937ea7b139ba90af3516f53915e6431",
  "stall-first-burst/blockpi": "2c1eaf5f636ffa24f598d8eccfa6032d6f1bfdd0ed533c5c5eb9d0013ff1f8ab",
  "throttle-429/publicnode": "005e497019742806d99ae1f4e735d3ce8c7b04750096cab3d56d7682daaec0c1",
  "throttle-429/blockpi": "2577afc404bbc161264716222125b07914d47222f75db31e1bcefb0f8f9e126f",
};

test("the eight real-provider windows keep their pinned schedules, and the shared-read hold changes no decision in them", () => {
  class SharedNeverHeld extends FaultInjector { sharedStall() { return null; } }
  let shared = 0;
  for (const raw of WINDOWS) for (const faulted of UPS) {
    const name = `${raw.id}/${faulted}`;
    const spec = parseSpec(raw, { upstreams: UPS, faulted });
    const apps = spec.headPoll ? [...APPS, HEAD_POLL] : APPS;
    const schedule = expandSchedule(spec, apps, UPS);
    assert.equal(sha256(JSON.stringify(schedule)), WINDOW_SCHEDULES[name], name);
    const decisions = (injector) => {
      const out = [];
      for (let round = 1; round <= schedule.rounds; round++) {
        const plan = begin(injector, apps, round);
        const reads = [...new Map(plan.flatMap((p) => p.reads).map((r) => [r.key, r])).values()];
        // Each upstream answers this round's head reads 10 blocks above the last round, so a lag
        // fault has a real earlier head to replay.
        for (const slug of UPS) for (const r of reads.filter((x) => isHeadRead(x.method, x.params) && answerHead(x.method, x.params, "0x1") !== undefined)) {
          injector.observe({ slug, parsed: r, json: { jsonrpc: "2.0", id: 1, result: "0x" + (1000 + 10 * round).toString(16).padStart(64, "0") }, t: round });
        }
        for (const tag of TAGS) for (const slug of UPS) for (const r of reads) {
          out.push(injector.decide({ tag, slug, parsed: { jsonrpc: "2.0", id: 1, method: r.method, params: r.params }, items: [{ key: r.key }], t: round }));
        }
      }
      return out;
    };
    const now = decisions(new FaultInjector({ spec, schedule }));
    const before = decisions(new SharedNeverHeld({ spec, schedule }));
    assert.deepEqual(now, before, name);
    assert.ok(now.every((d) => d?.at?.via !== "shared"), name);
    if (raw.id === "stale-head") {
      const lags = now.filter((d) => d?.log?.kind === "lag");
      assert.ok(lags.some((d) => d.log.applied && d.log.replayHead <= d.log.currentHead - 4), name);
      assert.ok(lags.every((d) => d.log.applied || d.log.skip === "pinned"), name);
    }
    shared += now.filter((d) => d?.unattributed === "shared-key").length;
  }
  assert.ok(shared > 0, "every window still sends the lending workload's shared read");
});

test("the shipped 10 s stall spec stalls every action read on the faulted upstream, shared read included, until the client gives up", () => {
  const raw = JSON.parse(fs.readFileSync(path.join(path.dirname(fileURLToPath(import.meta.url)), "faults/stall-10s.json"), "utf8"));
  const ups = ["mock1", "mock2"];
  const spec = parseSpec(raw, { upstreams: ups, faulted: "mock1" });
  assert.deepEqual(spec.phases.map((p) => [p.name, p.rounds, p.faults.length]), [["control", 3, 0], ["stall", 8, 1], ["recovery", 3, 0]]);
  assert.deepEqual(spec.phases[1].faults, [{ kind: "stall", actions: [0, null], p: 1, upstream: "mock1", answerAfterMs: 10_000 }]);
  const schedule = expandSchedule(spec, APPS, ups);
  assert.equal(schedule.rounds, 14);
  assert.equal(schedule.cells.length, 8 * schedule.actionsPerRound);
  assert.ok(schedule.cells.every((c) => c.upstream === "mock1" && c.round >= 4 && c.round <= 11));
  const injector = new FaultInjector({ spec, schedule });
  for (let round = 1; round <= 5; round++) {
    const { key, seqs } = sharedKeyOf(begin(injector, APPS, round));
    const ask = (tag, slug) => injector.decide({ tag, slug, parsed: { id: 1, method: "eth_call" }, items: [{ key }], t: 0 });
    for (const tag of ["lasso", "erpc", "viem", "direct-mock1", "direct-mock2"]) {
      if (round < 4) assert.deepEqual(ask(tag, "mock1"), { unattributed: "shared-key" });
      else assert.deepEqual([ask(tag, "mock1").at, ask(tag, "mock1").holdMs], [{ round, seqs, via: "shared" }, 10_000]);
      assert.deepEqual(ask(tag, "mock2"), { unattributed: "shared-key" });
    }
  }
  assert.deepEqual(stallMethod(spec, 10_000), [
    "Health checks and probes still reach the stalled upstream during the stall.",
    "A stalled read is held until the client's 10 s give-up, so it can't return in time.",
  ]);
  assert.deepEqual(stallMethod(parseSpec(WINDOWS[0], { upstreams: UPS, faulted: "blockpi" }), 10_000), []);
});

test("delay jitter is seeded by action and dispatch order, and 429 answers carry Retry-After", () => {
  const raw = { ...SPEC, phases: [{ name: "fault", rounds: 1, faults: [{ kind: "delay", ms: 100, jitterMs: 50, actions: [0, 1] }, { kind: "429", retryAfterS: 3, actions: [1, 2] }] }] };
  const holds = () => {
    const { injector } = injectorFor(raw);
    injector.beginRound(1, [{ seq: 0, keys: ["a"] }, { seq: 1, keys: ["b"] }], 0);
    return [1, 2, 3].map(() => injector.decide({ tag: "erpc", slug: "publicnode", parsed: { id: 1 }, items: [{ key: "a" }], t: 0 }).holdMs);
  };
  assert.deepEqual(holds(), holds());
  assert.ok(holds().every((ms) => ms >= 100 && ms <= 150));
  // Retries of one read never shift the hold another read of the same action meets.
  const twoReads = (retriesOfOther) => {
    const { injector } = injectorFor(raw);
    injector.beginRound(1, [{ seq: 0, keys: ["a", "a2"] }], 0);
    const ask = (key) => injector.decide({ tag: "erpc", slug: "publicnode", parsed: { id: 1 }, items: [{ key }], t: 0 }).holdMs;
    for (let i = 0; i < retriesOfOther; i++) ask("a2");
    return [ask("a"), ask("a")];
  };
  assert.deepEqual(twoReads(3), twoReads(0));
  const { injector } = injectorFor(raw);
  injector.beginRound(1, [{ seq: 1, keys: ["b"] }], 0);
  const d = injector.decide({ tag: "viem", slug: "publicnode", parsed: { id: 7 }, items: [{ key: "b" }], t: 0 });
  assert.equal(d.respond.status, 429);
  assert.equal(d.respond.headers["retry-after"], "3");
  assert.equal(JSON.parse(d.respond.body).id, 7);
});

test("a lagged head read replays a real earlier reply from the same upstream, and goes unexercised without one", () => {
  const raw = { ...SPEC, headPoll: true, phases: [{ name: "fault", rounds: 1, faults: [{ kind: "lag", blocks: 3 }] }] };
  const apps = [...APPS, HEAD_POLL];
  const { injector, schedule } = injectorFor(raw, "publicnode", apps);
  const poll = (a, block) => materialize(HEAD_POLL.actions[a], block)[0][0];
  const seq = roundPlan(apps, 1).find((p) => p.app.id === "head-poll" && p.a === 0).seq;
  assert.ok(schedule.cells.some((c) => c.seq === seq && c.faults[0].kind === "lag"));
  const req = poll(0, "0x20");
  injector.beginRound(1, [{ seq, keys: [requestKey(req.method, req.params)] }], 0);
  const ask = (parsed, slug = "publicnode") => injector.decide({ tag: "lasso", slug, parsed, items: [{ key: requestKey(parsed.method, parsed.params) }], t: 100 });
  assert.equal(ask({ id: 1, ...req }).log.skip, "unexercised-no-history");
  // Earlier real replies to head-poll reads from other actions and rounds, and to eth_blockNumber.
  for (const [t, n] of [[10, 100], [20, 101], [30, 102], [40, 103], [50, 104]]) {
    const earlier = poll(n % 4, "0x" + (n - 10).toString(16));
    injector.observe({ slug: "publicnode", parsed: earlier, json: { jsonrpc: "2.0", id: 9, result: "0x" + n.toString(16).padStart(64, "0") }, t });
  }
  injector.observe({ slug: "blockpi", parsed: { method: "eth_blockNumber", params: [] }, json: { jsonrpc: "2.0", id: 9, result: "0x" + (200).toString(16) }, t: 60 });
  const d = ask({ id: 42, ...req });
  assert.equal(d.log.applied, true);
  assert.equal(d.log.replayHead, 101);
  assert.deepEqual(JSON.parse(d.respond.body), { jsonrpc: "2.0", id: 42, result: "0x" + (101).toString(16).padStart(64, "0") });
  assert.equal(answerHead(req.method, req.params, JSON.parse(d.respond.body).result), 101);
  // The other upstream's history is never used for this one.
  assert.equal(ask({ id: 2, ...req }, "blockpi").log, undefined);
  // The stale answer is judged against the highest real head seen by the time it came back.
  const realHeads = [[10, 100], [20, 101], [30, 102], [40, 103], [50, 104], [60, 200]].map(([t, head]) => ({ t, head }));
  assert.equal(headOutcome({ head: 101, doneAt: 95 }, realHeads, 2), "wrong");
  assert.equal(headOutcome({ head: 198, doneAt: 95 }, realHeads, 2), "correct");
  // Before blockpi's 200 arrives the best real head is 104: 101 is 3 behind it, more than the 2
  // allowed, and 102 is within it.
  assert.equal(headOutcome({ head: 101, doneAt: 59.9 }, realHeads, 2), "wrong");
  assert.equal(headOutcome({ head: 102, doneAt: 59.9 }, realHeads, 2), "correct");
  assert.equal(headOutcome({ head: 1, doneAt: 5 }, realHeads, 2), "unverifiable");
  assert.equal(headOutcome({ error: "x", doneAt: 95 }, realHeads, 2), null);
});

test("pinned reads are never lagged", () => {
  const raw = { ...SPEC, headPoll: true, phases: [{ name: "fault", rounds: 1, faults: [{ kind: "lag", blocks: 1 }] }] };
  const { injector } = injectorFor(raw, "publicnode", [...APPS, HEAD_POLL]);
  const pinned = { method: "eth_getBalance", params: ["0x1", "0x10"] };
  injector.beginRound(1, [{ seq: 0, keys: [requestKey(pinned.method, pinned.params)] }], 0);
  injector.observe({ slug: "publicnode", parsed: { method: "eth_blockNumber", params: [] }, json: { result: "0x20" }, t: 0 });
  assert.equal(injector.decide({ tag: "erpc", slug: "publicnode", parsed: { id: 1, ...pinned }, items: [{ key: requestKey(pinned.method, pinned.params) }], t: 1 }).log.skip, "pinned");
});

const recorder = (dir, faults, perSecond = 1000) => new Recorder({
  logFile: path.join(dir, "calls.ndjson"), throttleFile: path.join(dir, "throttles.ndjson"), maxDispatches: 1000, clock: () => performance.now(),
  ceilings: { publicnode: { perSecond }, blockpi: { perSecond } }, faults,
});
// Closes the recorder and mock once, when the test asks or when it ends, failing or not, so no
// listener outlives its test.
const closer = (t, ...servers) => {
  let closing;
  const close = () => (closing ??= (async () => { for (const x of servers) await x.close(); })());
  t.after(close);
  return close;
};
const post = (url, body, signal) => fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body), signal });
const lines = (f) => fs.readFileSync(f, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));

test("a stalled dispatch never reaches the upstream, a delayed one reaches it once, and both layers are counted", async (t) => {
  const dir = scratch();
  const mock = await startMockUpstream({ latencyMs: 1 });
  const raw = { ...SPEC, stallCapMs: 200, phases: [{ name: "fault", rounds: 1, faults: [{ kind: "stall", actions: [0, 1] }, { kind: "delay", ms: 50, actions: [1, 2] }] }] };
  const { injector } = injectorFor(raw);
  const rec = recorder(dir, injector);
  const close = closer(t, rec, mock);
  const url = await rec.listen("erpc", "publicnode", mock.url);
  const call = (n) => ({ jsonrpc: "2.0", id: 1, method: "eth_getBalance", params: ["0x" + String(n).repeat(40), "0x10"] });
  const key = (n) => `eth_getBalance|0x${String(n).repeat(40)}|0x10`;
  injector.beginRound(1, [{ seq: 0, keys: [key(1)] }, { seq: 1, keys: [key(2)] }], 0);
  await assert.rejects(post(url, call(1)));
  const abort = new AbortController();
  setTimeout(() => abort.abort(), 20);
  await assert.rejects(post(url, call(1), abort.signal));
  const delayed = await post(url, call(2)).then((r) => r.json());
  assert.ok(delayed.result);
  const mixed = await post(url, [call(1), { jsonrpc: "2.0", id: 2, method: "eth_chainId" }]).then((r) => r.json());
  assert.equal(mixed.length, 2);
  await close();
  const all = lines(path.join(dir, "calls.ndjson"));
  assert.deepEqual(all.filter((d) => d.unattributed).map((d) => [d.unattributed, forwarded(d), d.fault]), [["mixed-batch", true, undefined]]);
  const log = all.filter((d) => !d.unattributed);
  assert.equal(rec.counts.erpc, 2);
  assert.equal(rec.absorbed.erpc, 2);
  assert.equal(rec.total, 2);
  assert.deepEqual(log.map((d) => `${d.fault.kind}:${forwarded(d)}`).sort(), ["delay:true", "stall:false", "stall:false"]);
  assert.equal(log.filter((d) => d.fault.kind === "stall" && d.error === "stalled, connection dropped").length, 1);
  assert.equal(log.filter((d) => d.fault.kind === "stall" && d.cancelled).length, 1);
  assert.ok(log.find((d) => d.fault.kind === "delay").ms >= 50);
});

test("a read held as long as the client waits is a give-up, never an answer in time", async (t) => {
  // The shipped stall holds exactly as long as the client waits, and every workload deadline is
  // shorter than that, so even an answer at the boundary could not be useful.
  const shipped = JSON.parse(fs.readFileSync(path.join(path.dirname(fileURLToPath(import.meta.url)), "faults/stall-10s.json"), "utf8"));
  assert.equal(shipped.phases[1].faults[0].answerAfterMs, SCORING.clientGiveUpMs);
  assert.ok(APPS.every((w) => w.deadlineMs < SCORING.clientGiveUpMs));
  // The same boundary at 200 ms: the client's timer starts when it sends, before the proxy's hold
  // starts, so it always fires first.
  const giveUpMs = 200;
  const dir = scratch();
  const mock = await startMockUpstream({ latencyMs: 1 });
  const { injector } = injectorFor({ ...SPEC, phases: [{ name: "stall", rounds: 1, faults: [{ kind: "stall", answerAfterMs: giveUpMs }] }] });
  const rec = recorder(dir, injector);
  const close = closer(t, rec, mock);
  const url = await rec.listen("lasso", "publicnode", mock.url);
  const call = { jsonrpc: "2.0", id: 1, method: "eth_getBalance", params: ["0x" + "1".repeat(40), "0x10"] };
  injector.beginRound(1, [{ seq: 0, keys: [requestKey(call.method, call.params)] }], 0);
  const abort = new AbortController();
  const timer = setTimeout(() => abort.abort(), giveUpMs);
  const sentAt = performance.now();
  await assert.rejects(post(url, call, abort.signal).then((r) => r.json()), { name: "AbortError" });
  clearTimeout(timer);
  assert.ok(performance.now() - sentAt >= giveUpMs - 1);
  await new Promise((r) => setTimeout(r, 50));
  await close();
  const [line] = lines(path.join(dir, "calls.ndjson"));
  assert.deepEqual([line.fault.kind, line.fault.holdMs], ["stall", giveUpMs]);
});

test("closing the recorder while a fault holds requests keeps counts plus absorbed equal to the log", async (t) => {
  // The stall holds and the upstream answers long after close, so when close begins three reads
  // are held by the fault and two are upstream.
  const mock = await startMockUpstream({ latencyMs: 3000 });
  t.after(() => mock.close());
  const read = (n) => ({ jsonrpc: "2.0", id: n, method: "eth_getBalance", params: ["0x" + String(n).repeat(40), "0x10"] });
  for (let i = 0; i < 10; i++) {
    const dir = scratch();
    const { injector } = injectorFor({ ...SPEC, phases: [{ name: "stall", rounds: 1, faults: [{ kind: "stall", answerAfterMs: 5000 }] }] });
    const rec = recorder(dir, injector);
    const close = closer(t, rec);
    const url = await rec.listen("lasso", "publicnode", mock.url);
    injector.beginRound(1, [1, 2, 3].map((n, seq) => ({ seq, keys: [requestKey(read(n).method, read(n).params)] })), performance.now());
    const bodies = [...[1, 2, 3].map(read), ...[4, 5].map((id) => ({ jsonrpc: "2.0", id, method: "eth_chainId", params: [] }))];
    const answers = bodies.map((b) => post(url, b).then((r) => r.text(), () => "closed"));
    for (let waited = 0; (rec.counts.lasso ?? 0) < 2 && waited < 2000; waited += 5) await new Promise((r) => setTimeout(r, 5));
    await new Promise((r) => setTimeout(r, 100));
    assert.equal(rec.counts.lasso, 2, "both unfaulted reads are upstream when close begins");
    assert.equal(rec.absorbed.lasso ?? 0, 0, "the stalled reads are still held when close begins");
    await close();
    assert.deepEqual(await Promise.all(answers), answers.map(() => "closed"));
    const log = lines(path.join(dir, "calls.ndjson")).filter((d) => d.tag === "lasso");
    assert.equal(rec.counts.lasso + (rec.absorbed.lasso ?? 0), log.filter(isCall).length, `run ${i}: ${JSON.stringify(log)}`);
    assert.equal(log.filter((d) => d.absorbed && d.cancelled && d.fault?.kind === "stall").length, 3, `run ${i}: ${JSON.stringify(log)}`);
    assert.equal(log.filter(forwarded).length, 2, `run ${i}: ${JSON.stringify(log)}`);
  }
});

test("a failure recording an answer is logged with the dispatch at once, and the answer still goes back", async (t) => {
  const mock = await startMockUpstream({ latencyMs: 1 });
  const dir = scratch();
  const rec = recorder(dir, { decide: () => null, observe: () => { throw new Error("observe broke"); } });
  closer(t, rec, mock);
  const url = await rec.listen("lasso", "publicnode", mock.url);
  const answer = await (await post(url, { jsonrpc: "2.0", id: 1, method: "eth_chainId", params: [] })).json();
  assert.equal(answer.id, 1);
  assert.ok(answer.result, JSON.stringify(answer));
  const log = lines(path.join(dir, "calls.ndjson"));
  assert.equal(log.length, 1, JSON.stringify(log));
  assert.equal(log[0].status, 200);
  assert.equal(log[0].proxyError, "observe broke");
});

test("close logs requests still held or upstream when its drain ends, and counts each held one once", async (t) => {
  // The listener's sockets outlive close, so the stall keeps holding and the upstream keeps
  // answering past the drain: only close's own sweep can log those requests.
  const mock = await startMockUpstream({ latencyMs: 3000 });
  t.after(() => mock.close());
  const dir = scratch();
  const read = (n) => ({ jsonrpc: "2.0", id: n, method: "eth_getBalance", params: ["0x" + String(n).repeat(40), "0x10"] });
  const { injector } = injectorFor({ ...SPEC, phases: [{ name: "stall", rounds: 1, faults: [{ kind: "stall", answerAfterMs: 5000 }] }] });
  const rec = recorder(dir, injector);
  const url = await rec.listen("lasso", "publicnode", mock.url);
  const [server] = rec.servers;
  const stopListening = server.close.bind(server);
  server.closeAllConnections = () => {};
  server.close = (done) => { stopListening(); done(); };
  const dropSockets = () => http.Server.prototype.closeAllConnections.call(server);
  t.after(dropSockets);
  injector.beginRound(1, [1, 2, 3].map((n, seq) => ({ seq, keys: [requestKey(read(n).method, read(n).params)] })), performance.now());
  const bodies = [...[1, 2, 3].map(read), ...[4, 5].map((id) => ({ jsonrpc: "2.0", id, method: "eth_chainId", params: [] }))];
  const answers = bodies.map((b) => post(url, b).then((r) => r.text(), () => "closed"));
  for (let waited = 0; (rec.counts.lasso ?? 0) < 2 && waited < 2000; waited += 5) await new Promise((r) => setTimeout(r, 5));
  await new Promise((r) => setTimeout(r, 100));
  await rec.close({ drainMs: 50 });
  const log = lines(path.join(dir, "calls.ndjson")).filter((d) => d.tag === "lasso");
  const where = JSON.stringify(log);
  assert.equal(log.filter((d) => d.absorbed && d.cancelled && d.error === "proxy closed" && d.fault?.kind === "stall").length, 3, where);
  assert.equal(log.filter((d) => forwarded(d) && d.cancelled && d.error === "proxy closed").length, 2, where);
  assert.equal(rec.counts.lasso + rec.absorbed.lasso, log.filter(isCall).length, where);
  // The held requests' own handlers end once their sockets drop, and must not count them again.
  dropSockets();
  assert.deepEqual(await Promise.all(answers), answers.map(() => "closed"));
  await new Promise((r) => setTimeout(r, 50));
  assert.equal(rec.absorbed.lasso, 3);
});

test("every candidate meets identical faults for overlapping actions and late retries, and probes meet none", async (t) => {
  const dir = scratch();
  const mock = await startMockUpstream({ latencyMs: 1 });
  const raw = { ...SPEC, phases: [{ name: "fault", rounds: 2, faults: [{ kind: "429", retryAfterS: 1, actions: [0, 1] }, { kind: "delay", ms: 30, actions: [1, 2] }] }] };
  const { injector } = injectorFor(raw);
  const rec = recorder(dir, injector);
  const close = closer(t, rec, mock);
  const tags = ["lasso", "erpc", "viem"];
  const urls = Object.fromEntries(await Promise.all(tags.map(async (t) => [t, await rec.listen(t, "publicnode", mock.url)])));
  const req = (round, seq) => ({ method: "eth_getBalance", params: ["0x" + String(seq + 1).repeat(40), "0x" + (100 + round).toString(16)] });
  const register = (round) => injector.beginRound(round, [0, 1, 2].map((seq) => ({ seq, keys: [requestKey(req(round, seq).method, req(round, seq).params)] })), performance.now());
  const send = (tag, r) => post(urls[tag], { jsonrpc: "2.0", id: Math.floor(Math.random() * 1e6), ...r }).then((x) => x.text());
  const probe = (tag) => post(urls[tag], { jsonrpc: "2.0", id: 1, method: "eth_blockNumber", params: [] }).then((x) => x.text());
  register(1);
  // lasso plays actions in order; erpc overlaps them in reverse; viem sends seq 0, then seq 2, and
  // retries seq 0 only after round 2 has begun.
  await Promise.all([send("lasso", req(1, 0)), send("lasso", req(1, 1)), send("lasso", req(1, 2)), probe("lasso")]);
  await Promise.all([send("erpc", req(1, 2)), send("erpc", req(1, 1)), send("erpc", req(1, 0)), probe("erpc")]);
  await send("viem", req(1, 0));
  await send("viem", req(1, 2));
  await send("viem", req(1, 1));
  register(2);
  await Promise.all([send("viem", req(1, 0)), send("viem", req(2, 1)), probe("viem")]);
  await Promise.all(tags.map((tag) => send(tag, req(1, 0))));
  await close();
  const log = lines(path.join(dir, "calls.ndjson"));
  const assigned = (tag) => {
    const byKey = {};
    for (const d of log.filter((x) => x.tag === tag && x.items[0].key)) {
      const k = d.items[0].key;
      byKey[k] = [...(byKey[k] ?? []), `${d.at.round}.${d.at.seq}:${d.fault?.kind ?? "none"}`];
    }
    return Object.fromEntries(Object.entries(byKey).map(([k, v]) => [k, [...new Set(v)]]));
  };
  const lasso = assigned("lasso");
  assert.deepEqual(Object.values(lasso).flat().sort(), ["1.0:429", "1.1:delay", "1.2:none"]);
  assert.deepEqual(assigned("erpc"), lasso);
  const viem = assigned("viem");
  for (const k of Object.keys(lasso)) assert.deepEqual(viem[k], lasso[k]);
  assert.deepEqual(viem[requestKey(req(2, 1).method, req(2, 1).params)], ["2.1:delay"]);
  const late = log.filter((d) => d.items[0].key === requestKey(req(1, 0).method, req(1, 0).params));
  assert.ok(late.length >= 7 && late.every((d) => d.fault?.kind === "429" && d.at.round === 1 && d.at.seq === 0));
  const probes = log.filter((d) => !d.items[0].key);
  assert.equal(probes.length, 3);
  assert.ok(probes.every((d) => d.unattributed === "no-workload-key" && !d.fault && !d.at && forwarded(d)));
});

test("a send the limiter paces still meets its fault, and the fault's hold is never limiter delay", async (t) => {
  const dir = scratch();
  const mock = await startMockUpstream({ latencyMs: 1 });
  const raw = { ...SPEC, phases: [{ name: "fault", rounds: 1, faults: [{ kind: "delay", ms: 40, actions: [0, 1] }, { kind: "429", retryAfterS: 1, actions: [1, 2] }] }] };
  const { injector } = injectorFor(raw);
  const rec = recorder(dir, injector, 1);
  const close = closer(t, rec, mock);
  const url = await rec.listen("lasso", "publicnode", mock.url);
  const req = (seq) => ({ jsonrpc: "2.0", id: seq, method: "eth_getBalance", params: ["0x" + String(seq + 1).repeat(40), "0x10"] });
  injector.beginRound(1, [0, 1, 2].map((seq) => ({ seq, keys: [requestKey(req(seq).method, req(seq).params)] })), performance.now());
  // seq 2 takes the one place in the window; seq 1's 429 is answered locally and never enters the
  // limiter; seq 0 is held for its delay, then waits in the limiter for the next place.
  assert.equal((await post(url, req(2))).status, 200);
  assert.equal((await post(url, req(1))).status, 429);
  assert.equal(rec.rateReport().publicnode.pacedRequests, 0);
  assert.equal((await post(url, req(0))).status, 200);
  await close();
  const log = lines(path.join(dir, "calls.ndjson"));
  const [delayed] = log.filter((d) => d.fault?.kind === "delay");
  assert.equal(delayed.fault.applied, true);
  assert.equal(delayed.paced, true);
  assert.ok(delayed.queuedMs > 0);
  assert.ok(delayed.ms >= delayed.fault.holdMs + delayed.queuedMs - 0.05, "the hold runs before the limiter and is not part of queuedMs");
  const [refused] = log.filter((d) => d.fault?.kind === "429");
  assert.deepEqual([refused.absorbed, refused.paced, refused.queuedMs, forwarded(refused)], [true, undefined, undefined, false]);
  assert.equal(rec.total, 2);
  assert.equal(rec.rateReport().publicnode.pacedRequests, 1);
});

test("a real 429 with Retry-After holds every tag's sends to that upstream, reaches the candidate with its Retry-After, and is kept as real evidence", async (t) => {
  const dir = scratch();
  const mock = await startMockUpstream({ latencyMs: 1, limitEvery: 2 });
  const rec = recorder(dir, null);
  const close = closer(t, rec, mock);
  const lasso = await rec.listen("lasso", "publicnode", mock.url);
  const erpc = await rec.listen("erpc", "publicnode", mock.url);
  const q = (n) => ({ jsonrpc: "2.0", id: n, method: "eth_getBalance", params: ["0x" + String(n).repeat(40), "0x10"] });
  assert.equal((await post(lasso, q(1))).status, 200);
  const throttled = await post(lasso, q(2));
  assert.equal(throttled.status, 429);
  assert.equal(throttled.headers.get("retry-after"), "1");
  assert.equal((await post(erpc, q(3))).status, 503);
  assert.ok(rec.pauseLeftMs("publicnode") > 0);
  await new Promise((r) => setTimeout(r, rec.pauseLeftMs("publicnode") + 20));
  assert.equal((await post(erpc, q(4))).status, 200);
  await close();
  const log = lines(path.join(dir, "calls.ndjson"));
  assert.deepEqual(log.map((d) => [d.tag, forwarded(d), Boolean(d.held)]), [["lasso", true, false], ["lasso", true, false], ["erpc", false, true], ["erpc", true, false]]);
  assert.equal(rec.total, 3);
  const [evidence] = lines(path.join(dir, "throttles.ndjson"));
  assert.deepEqual([evidence.real, evidence.tag, evidence.status, evidence.retryAfterS, evidence.headers["retry-after"]], [true, "lasso", 429, 1, "1"]);
  assert.match(evidence.body, /Too Many Requests/);
});

test("only exposure before a read completes supports recovery, failure or a silent error", () => {
  const rounds = [1, 2, 3, 4, 5, 6, 7, 8];
  const schedule = {
    actionsPerRound: 2,
    phases: [{ name: "fault", rounds, firstBurstActions: 1, faults: 1 }],
    cells: rounds.map((round) => ({ round, seq: 0, workload: "w", action: 0, upstream: "u1", faults: [{ id: "fault.0", kind: "stall" }] })),
  };
  const planned = rounds.map((round) => ({ round, seq: 0, reads: [{ key: `r${round}`, attributable: true }, { key: "shared", attributable: false }] }));
  const act = (candidate, round, ms, outcome) => ({ candidate, round, seq: 0, scheduledMs: round * 100, requests: [{ key: `r${round}`, sentAt: round * 100, doneAt: round * 100 + ms, outcome }] });
  const at = (round) => ({ round, seq: 0, via: "key" });
  const send = (tag, round, up, dt, fault) => ({ tag, up, t: round * 100 + dt, at: at(round), items: [{ key: `r${round}` }], ...(fault ? { fault: { id: "fault.0", kind: "stall", applied: true } } : {}) });
  const actions = [
    act("a", 1, 60, "correct"), // met the stall, then answered in time: a recovery
    act("a", 2, 150, "correct"), // met the stall, answered after the deadline: a late recovery
    act("a", 3, 40, "correct"), // went only to the healthy upstream after meeting the fault: avoided
    act("a", 4, 40, "wrong"), // avoided, but wrong: visible, never a silent error
    act("a", 5, 40, "correct"), // sent only inside a mixed batch: unexercised
    // round 6: never sent
    act("a", 7, 20, "error"), // the faulted dispatch came after the read completed: unexercised
    act("a", 8, 40, "wrong"), // met the stall and answered wrong: a silent error
    act("b", 3, 40, "correct"), // never met the fault: going elsewhere is no avoidance
  ];
  const dispatches = [
    send("a", 1, "u1", 5, true), send("a", 1, "u2", 30),
    send("a", 2, "u1", 5, true), send("a", 2, "u2", 120),
    send("a", 3, "u2", 5), send("a", 4, "u2", 5),
    { tag: "a", up: "u2", t: 505, unattributed: "mixed-batch", items: [{ key: "r5" }, { key: null }] },
    send("a", 7, "u1", 50, true),
    send("a", 8, "u1", 5, true), send("a", 8, "u2", 20),
    send("b", 3, "u2", 5),
  ];
  const [r] = exposureReport({ schedule, candidates: ["a", "b"], actions, lines: dispatches, planned, deadlines: { w: 100 } });
  const [all, onset, recurring] = r.segments;
  assert.deepEqual(r.segments.map((x) => x.name), ["all", "onset", "recurring-bursts"]);
  assert.match(onset.label, /^first fault onset \(warm system\)/);
  assert.match(recurring.label, /^recurring bursts/);
  assert.ok(r.segments.every((x) => !/cold/i.test(x.label)));
  const [a, b] = all.results;
  assert.deepEqual([a.exposedReads, a.avoidedReads, a.unexercisedReads], [3, 2, 3]);
  assert.deepEqual([a.recovered, a.recoveredLate, a.failed, a.silentError], [1, 1, 0, 1]);
  assert.deepEqual([a.avoided, a.avoidedButWrong], [1, 1]);
  assert.deepEqual([a.buckets.unexercised.neverSent, a.buckets.unexercised.useful, a.buckets.unexercised.error], [1, 1, 1]);
  assert.deepEqual([b.status, b.avoidedReads, b.unexercisedReads, b.buckets.unexercised.neverSent], ["unexercised", 0, 8, 7]);
  assert.deepEqual([onset.results[0].recovered, onset.results[0].exposedReads], [1, 1]);
  assert.equal(recurring.results[0].exposedReads, 2);
  assert.equal(r.windows, 8);
});

test("a shared read held with its stalled actions is listed apart and never enters the per-read counts", () => {
  const schedule = {
    actionsPerRound: 2,
    phases: [{ name: "stall", rounds: [1, 2], firstBurstActions: 0, faults: 1 }],
    cells: [1, 2].flatMap((round) => [0, 1].map((seq) => ({ round, seq, workload: "w", action: seq, upstream: "u1", faults: [{ id: "stall.0", kind: "stall" }] }))),
  };
  const planned = [1, 2].flatMap((round) => [0, 1].map((seq) => ({ round, seq, reads: [{ key: `r${round}${seq}`, attributable: true }, { key: `s${round}`, attributable: false }] })));
  const actions = [{ candidate: "a", round: 2, seq: 0, scheduledMs: 200, requests: [{ key: "r20", sentAt: 200, doneAt: 240, outcome: "correct" }, { key: "s2", sentAt: 200, doneAt: 240, outcome: "correct" }] }];
  const held = (t) => ({ tag: "a", up: "u1", t, at: { round: 1, seqs: [0, 1], via: "shared" }, items: [{ key: "s1" }], fault: { id: "stall.0", kind: "stall", applied: true, holdMs: 10_000 }, absorbed: true });
  const dispatches = [
    held(101), held(150),
    // Round 2 goes only to the healthy upstream. Meeting the fault through the shared read alone
    // does not make that an avoidance.
    { tag: "a", up: "u2", t: 205, at: { round: 2, seq: 0, via: "key" }, items: [{ key: "r20" }] },
  ];
  const [r] = exposureReport({ schedule, candidates: ["a"], actions, lines: dispatches, planned, deadlines: { w: 100 } });
  const a = r.segments[0].results[0];
  assert.deepEqual([a.exposedReads, a.avoidedReads, a.recovered, a.avoided], [0, 0, 0, 0]);
  assert.equal(r.dispatchesIntoFault.a, 0);
  assert.deepEqual(r.sharedReadsHeld.byCandidate.a, { dispatches: 2, reads: 1 });
  assert.match(r.sharedReadsHeld.label, /counts in those actions' results, never in the per-read counts/);
});

test("phases split their onset from recurring bursts and never call either a cold start", () => {
  const names = (p) => splitsOf(p, 6).map((x) => `${x.name}:${x.scheduled}`);
  assert.deepEqual(names({ name: "fault", rounds: [4, 5, 6], firstBurstActions: 3, faults: 1 }), ["all:18", "onset:3", "recurring-bursts:6", "after-bursts:9"]);
  assert.deepEqual(names({ name: "control", rounds: [1], firstBurstActions: 0, faults: 0 }), ["all:6"]);
  const labels = splitsOf({ name: "fault", rounds: [4, 5], firstBurstActions: 2, faults: 1 }, 6).map((x) => x.label);
  assert.match(labels[1], /^first fault onset \(warm system\): round 4, actions 0-1$/);
  assert.ok(labels.every((l) => !/cold/i.test(l)));
});

test("a read that reached the faulted upstream inside a mixed batch before completing is never avoided", () => {
  const schedule = {
    actionsPerRound: 1,
    phases: [{ name: "fault", rounds: [1, 2], firstBurstActions: 0, faults: 1 }],
    cells: [1, 2].map((round) => ({ round, seq: 0, workload: "w", action: 0, upstream: "u1", faults: [{ id: "fault.0", kind: "stall" }] })),
  };
  const planned = [1, 2].map((round) => ({ round, seq: 0, reads: [{ key: `r${round}`, attributable: true }] }));
  const actions = [1, 2].map((round) => ({ candidate: "a", round, seq: 0, scheduledMs: round * 100, requests: [{ key: `r${round}`, sentAt: round * 100, doneAt: round * 100 + 40, outcome: "correct" }] }));
  const dispatches = [
    // Round 1: the candidate meets the fault, so a later reroute could count as avoidance.
    { tag: "a", up: "u1", t: 105, at: { round: 1, seq: 0, via: "key" }, items: [{ key: "r1" }], fault: { id: "fault.0", kind: "stall", applied: true } },
    { tag: "a", up: "u2", t: 120, at: { round: 1, seq: 0, via: "key" }, items: [{ key: "r1" }] },
    // Round 2: the read goes to the faulted upstream in a mixed batch, which the proxy leaves
    // untouched and unattributed, then alone to the healthy upstream before it completes.
    { tag: "a", up: "u1", t: 203, unattributed: "mixed-batch", items: [{ key: "r2" }, { key: null }] },
    { tag: "a", up: "u2", t: 210, at: { round: 2, seq: 0, via: "key" }, items: [{ key: "r2" }] },
  ];
  const [r] = exposureReport({ schedule, candidates: ["a"], actions, lines: dispatches, planned, deadlines: { w: 100 } });
  const a = r.segments[0].results[0];
  assert.deepEqual([a.exposedReads, a.avoidedReads, a.unexercisedReads, a.buckets.unexercised.useful], [1, 0, 1, 1]);
});

test("a fault answered within the same millisecond still counts as exposure, and deadlines match the action scorer", () => {
  const schedule = {
    actionsPerRound: 1,
    phases: [{ name: "fault", rounds: [1], firstBurstActions: 0, faults: 1 }],
    cells: [0, 1, 2].map((seq) => ({ round: 1, seq, workload: "head-poll", action: 0, upstream: "u1", faults: [{ id: "fault.0", kind: "lag" }] })),
  };
  const planned = [0, 1, 2].map((seq) => ({ round: 1, seq, reads: [{ key: `h${seq}`, attributable: true }] }));
  const deadline = 1000;
  // Seq 0 is answered locally 0.15 ms after the client sent it, inside the millisecond the
  // dispatch reached the proxy. Seq 1 finishes exactly on the deadline, seq 2 0.3 ms after it.
  const reads = [
    { seq: 0, scheduledMs: 3106, sentAt: 3106.98, doneAt: 3107.13, dispatchAt: 3107.03, outcome: "wrong" },
    { seq: 1, scheduledMs: 4000, sentAt: 4000, doneAt: 5000, dispatchAt: 4000.4, outcome: "correct" },
    { seq: 2, scheduledMs: 6000, sentAt: 6000, doneAt: 7000.3, dispatchAt: 6000.4, outcome: "correct" },
  ];
  const actions = reads.map((r) => ({ candidate: "direct-u1", round: 1, seq: r.seq, scheduledMs: r.scheduledMs, requests: [{ key: `h${r.seq}`, sentAt: r.sentAt, doneAt: r.doneAt, outcome: r.outcome }] }));
  const dispatches = reads.map((r) => ({ tag: "direct-u1", up: "u1", t: r.dispatchAt, at: { round: 1, seq: r.seq, via: "key" }, items: [{ key: `h${r.seq}` }], fault: { id: "fault.0", kind: "lag", applied: true } }));
  const [r] = exposureReport({ schedule, candidates: ["direct-u1"], actions, lines: dispatches, planned, deadlines: { "head-poll": deadline } });
  const res = r.segments[0].results[0];
  assert.deepEqual([res.exposedReads, res.silentError, res.recovered, res.recoveredLate, res.unexercisedReads], [3, 1, 1, 1, 0]);
  assert.equal(actionOutcome(["correct"], reads[1].doneAt - reads[1].scheduledMs, deadline), "useful");
  assert.equal(actionOutcome(["correct"], reads[2].doneAt - reads[2].scheduledMs, deadline), "late");
});

test("live scoring and a rescore of the run directory give the same injected result, head-poll included", () => {
  const holder = "0x" + "11".repeat(20);
  const workloads = [
    { id: "w", label: "w", source: "s", deadlineMs: 100, actions: [[[{ method: "eth_getBalance", params: [holder, "{block}"] }]]] },
    { id: HEAD_POLL.id, label: "head", source: "s", deadlineMs: HEAD_POLL.deadlineMs, actions: [[[{ method: "eth_call", params: [{ to: "0xca11", data: "0x42cbb15c" }, "latest"] }]]] },
  ];
  const candidates = ["lasso", "direct-u1"];
  const ups = ["u1", "u2"];
  const spec = parseSpec({ ...SPEC, headPoll: true, phases: [
    { name: "control", rounds: 1 }, { name: "fault", rounds: 2, faults: [{ kind: "lag", blocks: 4 }] }, { name: "recovery", rounds: 1 },
  ] }, { upstreams: ups, faulted: "u1" });
  const schedule = expandSchedule(spec, workloads, ups);
  const records = [], references = {}, lines = [], planned = [], roundStarts = [{ round: 0, t: 0 }];
  // Rounds 1 to 3 ran; round 4 never started.
  for (let round = 1; round <= 3; round++) {
    const block = "0x" + (100 + round).toString(16);
    const best = 1000 + 10 * round;
    roundStarts.push({ round, t: round * 1000 - 100 });
    lines.push({ t: round * 1000 - 90, sentAt: round * 1000 - 90, tag: "reference", up: "u2", items: [{ method: "eth_blockNumber", key: requestKey("eth_blockNumber", []) }], batch: false, status: 200, ms: 3, head: best, headAt: round * 1000 - 87 });
    for (const { app, a, seq } of roundPlan(workloads, round)) {
      const method = app.id === "w" ? "eth_getBalance" : "eth_call";
      const key = app.id === "w" ? requestKey(method, [holder, block]) : requestKey(method, [{ to: "0xca11", data: "0x42cbb15c" + block.slice(2) }, "latest"]);
      if (app.id === "w") references[key] = { round, block, key, agreed: true, sha: "ok" };
      planned.push({ round, seq, reads: [{ key, attributable: true }] });
      for (const [ci, candidate] of candidates.entries()) {
        const schedAt = round * 1000 + seq * 40 + ci * 20;
        const stale = candidate === "direct-u1" && app.id === HEAD_POLL.id && round !== 1;
        const doneAt = schedAt + (stale ? 0.4 : 12.25);
        const answer = app.id === "w" ? { sha: candidate === "direct-u1" && round === 2 ? "bad" : "ok" } : { sha: "h", head: stale ? best - 5 : best };
        records.push({ round, block, workload: app.id, action: a, seq, candidate, scheduledMs: schedAt, sent: true, schedAt, doneAt, latencyMs: Math.round(doneAt - schedAt),
          requests: [{ method, key, sentAt: schedAt + 0.1, doneAt, sentLagMs: 0, ms: Math.round(doneAt - schedAt), bytes: 66, error: null, ...answer }] });
        const at = { round, seq, via: "key" };
        if (stale) lines.push({ t: schedAt + 0.2, tag: candidate, up: "u1", items: [{ method, key }], at, absorbed: true, ms: 0.1, fault: { id: "fault.0", kind: "lag", applied: true, replayHead: best - 5, currentHead: best, bestHead: best, replayAgeMs: 24000 }, status: 200 });
        else lines.push({ t: schedAt + 0.2, sentAt: schedAt + 0.2, tag: candidate, up: ci ? "u1" : "u2", items: [{ method, key }], at, batch: false, status: 200, ms: 10 });
      }
    }
  }
  const counters = Object.fromEntries(candidates.map((c) => [c, lines.filter((d) => d.tag === c).length]));
  const facts = { stopReason: null, upstreams: ups.map((slug) => ({ slug, eligible: true, url: "local mock" })), heldRequests: {}, blockedMethods: {}, pilot: false, host: { cpus: 8, loadAverage: { start: [1, 1, 1], end: [2, 2, 2] } } };
  const measureStartMs = 800, measureEndMs = 4200;
  const live = scoreInjected({ workloads, candidates, records, references, lines, measureStartMs, measureEndMs, counters, facts, schedule, roundStarts, planned, headStaleBlocks: 2 });

  // The run directory as the live run writes it.
  const dir = scratch();
  const ndjson = (rows) => rows.map((r) => JSON.stringify(r) + "\n").join("");
  fs.mkdirSync(path.join(dir, "frozen"));
  fs.writeFileSync(path.join(dir, "frozen/workloads.json"), JSON.stringify(workloads));
  fs.writeFileSync(path.join(dir, "frozen/schedule.json"), JSON.stringify(schedule));
  fs.writeFileSync(path.join(dir, "frozen/scoring.json"), JSON.stringify({ headStaleBlocks: 2 }));
  fs.writeFileSync(path.join(dir, "calls.ndjson"), ndjson(lines));
  fs.writeFileSync(path.join(dir, "requests.ndjson"), ndjson(records));
  fs.writeFileSync(path.join(dir, "references.ndjson"), ndjson(Object.values(references)));
  fs.writeFileSync(path.join(dir, "summary.json"), JSON.stringify({ kind: "injected", pilot: false, candidates: candidates.map((id) => ({ id })), rounds: { planned: 4, completed: 3 } }));
  fs.writeFileSync(path.join(dir, "provenance.json"), JSON.stringify({
    measureStartMs, measureEndMs, stopReason: null, upstreams: facts.upstreams, heldRequests: {}, blockedMethods: {}, loadAverage: facts.host.loadAverage, cpus: 8,
    crossCheck: live.crossCheck, roundStarts, plannedReads: planned,
  }));
  const rescored = scoreInjected(loadRun(dir));
  for (const k of ["workloads", "actions", "phases", "exposure", "crossCheck", "bypass"]) assert.deepEqual(rescored[k], live[k], k);

  // The head-poll verdict is judged by the staleness rule over the fault phase, not dropped as unverifiable.
  const head = live.workloads.find((w) => w.id === HEAD_POLL.id).results;
  assert.deepEqual(head.map((r) => [r.candidate, r.useful, r.wrong, r.unverifiable, r.neverSent]), [["lasso", 2, 0, 0, 0], ["direct-u1", 0, 2, 0, 0]]);
  assert.deepEqual(live.workloads.find((w) => w.id === "w").results.map((r) => [r.candidate, r.useful, r.wrong]), [["lasso", 2, 0], ["direct-u1", 1, 1]]);
  assert.ok(Object.values(live.crossCheck).every((c) => c.ok), JSON.stringify(live.crossCheck));
  assert.equal(live.actions.filter((a) => a.round === 4 && a.outcome === "neverSent").length, 2 * workloads.length);
  const lag = live.exposure.find((e) => e.kind === "lag").segments[0].results.find((r) => r.candidate === "direct-u1");
  assert.deepEqual([lag.exposedReads, lag.silentError], [2, 2]);
});

test("a router that rewrites latest to a block number escapes the fault, so the fault phase is inconclusive and the reason names it", () => {
  const to = "0x" + "22".repeat(20);
  const read = (round, block) => [{ to, data: "0x1234" + String(round).padStart(4, "0") }, block];
  const workloads = [{ id: "w", label: "w", source: "s", deadlineMs: 100, actions: [[[{ method: "eth_call", params: [{ to, data: "0x1234" }, "latest"] }]]] }];
  const candidates = ["lasso", "erpc", "direct-u1"];
  const ups = ["u1", "u2"];
  const spec = parseSpec({ ...SPEC, phases: [{ name: "control", rounds: 1 }, { name: "fault", rounds: 8, faults: [{ kind: "delay", ms: 1 }] }] }, { upstreams: ups, faulted: "u1" });
  const schedule = expandSchedule(spec, workloads, ups);
  const scoreWith = (rewrites) => {
    const injector = new FaultInjector({ spec, schedule });
    const records = [], references = {}, lines = [], roundStarts = [{ round: 0, t: 0 }];
    for (let round = 1; round <= schedule.rounds; round++) {
      const key = requestKey("eth_call", read(round, "latest"));
      roundStarts.push({ round, t: round * 1000 - 100 });
      injector.beginRound(round, [{ seq: 0, keys: [key] }], round * 1000 - 100);
      references[key] = { round, key, agreed: true, sha: "ok" };
      for (const [ci, candidate] of candidates.entries()) {
        const schedAt = round * 1000 + ci * 20;
        // The router sends the read on with latest replaced by a block number.
        const sent = rewrites && candidate === "erpc" ? requestKey("eth_call", read(round, "0x" + (100 + round).toString(16))) : key;
        const d = injector.decide({ tag: candidate, slug: "u1", parsed: { id: 1, method: "eth_call" }, items: [{ key: sent }], t: schedAt });
        lines.push({ t: schedAt + 0.2, sentAt: schedAt + 0.2, tag: candidate, up: "u1", items: [{ method: "eth_call", key: sent }], batch: false, status: 200, ms: 10,
          ...(d?.at ? { at: d.at } : {}), ...(d?.unattributed ? { unattributed: d.unattributed } : {}), ...(d?.log ? { fault: d.log } : {}) });
        records.push({ round, block: null, workload: "w", action: 0, seq: 0, candidate, scheduledMs: schedAt, sent: true, schedAt, doneAt: schedAt + 12, latencyMs: 12,
          requests: [{ method: "eth_call", key, sentAt: schedAt + 0.1, doneAt: schedAt + 12, ms: 12, bytes: 66, error: null, sha: "ok" }] });
      }
    }
    const counters = Object.fromEntries(candidates.map((c) => [c, lines.filter((d) => d.tag === c).length]));
    const facts = { stopReason: null, upstreams: ups.map((slug) => ({ slug, eligible: true, url: "local mock" })), heldRequests: {}, blockedMethods: {}, pilot: false, host: { cpus: 8, loadAverage: { start: [1, 1, 1], end: [1, 1, 1] } } };
    return scoreInjected({ workloads, candidates, records, references, lines, measureStartMs: 800, measureEndMs: 9200, counters, facts, schedule, roundStarts, planned: [], headStaleBlocks: 2 });
  };
  const clean = scoreWith(false), rewritten = scoreWith(true);
  assert.deepEqual(clean.untiedToFault, {});
  assert.doesNotMatch(clean.workloads[0].reason, /could be tied to/);
  assert.deepEqual(rewritten.untiedToFault, { erpc: { "unknown-key": 8 } });
  const w = rewritten.workloads[0];
  assert.equal(w.verdict, "inconclusive");
  assert.match(w.reason, /erpc sent 8 workload dispatches to the faulted upstream in the fault phase that no scheduled fault could be tied to \(unknown-key 8\)/);
  assert.doesNotMatch(w.reason, /(lasso|direct-u1) sent \d+ workload dispatches/);
});

test("both daily runs and their guards are off limits, every day", () => {
  const at = (iso) => Date.parse(`2026-12-21T${iso}Z`);
  // The laptop daily run at 02:20 for 6 min, 30 min on each side.
  assert.equal(untilDailyGuard(at("01:49:59")), 1000);
  assert.equal(untilDailyGuard(at("01:50:00")), 0);
  assert.equal(untilDailyGuard(at("02:23:00")), 0);
  assert.equal(untilDailyGuard(at("02:55:59.999")), 0);
  assert.equal(untilDailyGuard(at("02:56:00")), 131 * 60_000);
  // The Actions cron at 05:37, from 30 min before to 90 min after.
  assert.equal(untilDailyGuard(at("05:06:59")), 1000);
  assert.equal(untilDailyGuard(at("05:07:00")), 0);
  assert.equal(untilDailyGuard(at("06:30:00")), 0);
  assert.equal(untilDailyGuard(at("07:06:59.999")), 0);
  assert.equal(untilDailyGuard(at("07:07:00")), (18 * 60 + 43) * 60_000);
  // Across midnight, and the evening window 03:05 to 04:50 UTC stays clear of both.
  assert.equal(untilDailyGuard(at("00:00:00")), 110 * 60_000);
  assert.equal(untilDailyGuard(at("23:59:00")), 111 * 60_000);
  assert.equal(untilDailyGuard(at("03:05:00")), 122 * 60_000);
  assert.equal(untilDailyGuard(at("04:50:00")), 17 * 60_000);
  assert.equal(describeDailyGuards(), "01:50 to 02:56 UTC (laptop daily run at 02:20) and 05:07 to 07:07 UTC (actions daily run at 05:37)");
});

test("the guard never stops a daily run, and stops a real-provider injected run, in either window", () => {
  const at = (iso) => Date.parse(`2026-12-21T${iso}Z`);
  // The options live.mjs parses. Both daily runs pass no --mode: the laptop's own daily job, and the
  // workflow through daily/run.sh with --chain ethereum.
  const daily = { chain: "ethereum", pilot: false, mock: false, mode: "live" };
  const injected = { ...daily, mode: "injected" };
  const windows = {
    laptop: ["01:50:00", "02:20:00", "02:23:00", "02:55:59.999"],
    actions: ["05:07:00", "05:37:00", "06:22:00", "07:06:59.999"],
  };
  for (const [slot, times] of Object.entries(windows)) {
    for (const t of times) {
      assert.equal(dailyGuardStops(daily, at(t)), false, `daily run at ${t} (${slot})`);
      assert.equal(dailyGuardStops({ ...daily, pilot: true }, at(t)), false, `pilot at ${t} (${slot})`);
      assert.equal(dailyGuardStops(injected, at(t)), true, `injected run at ${t} (${slot})`);
      assert.equal(dailyGuardStops({ ...injected, mock: true }, at(t)), false, `injected mock at ${t} (${slot})`);
    }
  }
  // A daily job that starts late, near the end of its own window, still runs to the end of it.
  for (const t of ["02:50:00", "07:00:00"]) assert.equal(dailyGuardStops(daily, at(t)), false);
  // Outside both windows an injected run is free to send.
  for (const t of ["01:49:59.999", "02:56:00", "03:05:00", "05:06:59.999", "07:07:00"]) assert.equal(dailyGuardStops(injected, at(t)), false, t);
});

test("live.mjs reads the guard at start: inside a daily slot a real-provider injected run sends nothing, and a mock one runs", () => {
  // The child's clock reads 02:20 UTC, inside the laptop daily run's slot, and runs on from there.
  const dir = scratch();
  const clock = path.join(dir, "clock.mjs");
  fs.writeFileSync(clock, 'const shift = Date.parse("2026-12-21T02:20:00Z") - Date.now(); const now = Date.now; Date.now = () => now() + shift;\n');
  const env = { NODE_OPTIONS: `--import=${pathToFileURL(clock).href}` };
  const spec = writeSpec({ ...SPEC, phases: [{ name: "control", rounds: 1 }, { name: "fault", rounds: 1, faults: [{ kind: "delay", ms: 1, actions: [0, 1] }] }] });
  // --expect-plan cannot match, so a regression that let this run past the guard stops at exit 2
  // after freezing, still before anything is sent.
  const out = path.join(dir, "real");
  const real = run(["--mode", "injected", "--faults", spec, "--faulted", "publicnode", "--expect-plan", "0".repeat(64), "--out", out], env);
  assert.equal(real.status, 3, real.stderr);
  assert.match(real.stderr, /inside a daily run's guarded slot \(01:50 to 02:56 UTC .*\), so nothing was sent/);
  assert.equal(fs.existsSync(out), false);
  const mockOut = path.join(dir, "mock");
  const mock = run(["--mode", "injected", "--faults", spec, "--faulted", "mock1", "--mock", "--gap-ms", "20", "--out", mockOut], env);
  assert.equal(mock.status, 0, mock.stderr);
  assert.equal(JSON.parse(fs.readFileSync(path.join(mockOut, "summary.json"), "utf8")).scope, "injected-mock");
});

const SUMMARY = () => ({
  schema: 1, kind: "injected", startedAt: "2026-12-21T00:00:00.000Z", finishedAt: "2026-12-21T00:10:00.000Z", chain: "ethereum", region: "r", command: "c", methodology: "m",
  candidates: [
    { id: "lasso", label: "l", version: "0.14.0", config: `lasso-trial.yml sha256:${"a".repeat(64)}, lasso-public.yml sha256:${"b".repeat(64)}` },
    { id: "viem", label: "v", version: "2", config: `viem.json sha256:${"c".repeat(64)}` },
    { id: "direct-publicnode", label: "p", version: "public endpoint", config: "client posts straight to https://ethereum-rpc.publicnode.com" },
  ],
  workloads: [{ id: "w", label: "w", source: "s", deadlineMs: 1000, verdict: "inconclusive", reason: "r", winners: [], fixUrl: null,
    results: [{ candidate: "lasso", total: 3, useful: 1, late: 1, wrong: 0, errors: 1, p50Ms: 10, p95Ms: null, calls: 4, scheduled: 5, unverifiable: 1, neverSent: 1 }] }],
  scenario: { id: "stall-first-burst.publicnode-faulted", label: "l", description: "d", conditions: { seed: "s", faulted: "publicnode", gapMs: 400 }, controls: ["viem", "direct-publicnode"] },
  faults: { scheduleSha256: "f".repeat(64) },
});

test("an injected summary needs a scenario with stable conditions, controls and config strings", () => {
  assert.deepEqual(validateSummary(SUMMARY()), []);
  const broken = [
    (s) => { delete s.scenario; },
    (s) => { s.scenario.conditions.proxy = "http://127.0.0.1:4000"; },
    (s) => { s.scenario.conditions.out = "/Users/someone/run"; },
    (s) => { s.scenario.conditions.at = "2026-12-21T10:00:00Z"; },
    (s) => { s.scenario.controls = ["lasso", "viem"]; },
    (s) => { s.scenario.controls = ["erpc"]; },
    (s) => { s.candidates[1].config = `frozen/viem.json sha256:${"c".repeat(64)}`; },
    (s) => { s.candidates[0].config = "lasso-trial.yml with port 4000"; },
    (s) => { delete s.faults; },
    (s) => { s.workloads[0].results[0].scheduled = 9; },
  ];
  for (const [i, f] of broken.entries()) {
    const s = SUMMARY();
    f(s);
    assert.ok(validateSummary(s).length > 0, `case ${i} should fail`);
  }
});

test("injected runs refuse daily history", () => {
  const spec = writeSpec(SPEC);
  const target = path.join(scratch(), "proof/summary.json");
  const base = ["--mode", "injected", "--faults", spec, "--faulted", "mock1", "--mock", "--out", path.join(scratch(), "run")];
  const out = run(base, { ROUTING_PROOF_OUTPUT: target });
  assert.equal(out.status, 2);
  assert.match(out.stderr, /never write daily history; unset ROUTING_PROOF_OUTPUT/);
  assert.equal(fs.existsSync(target), false);
  const dir = run(base, { ROUTING_PROOF_DIR: scratch() });
  assert.equal(dir.status, 2);
  assert.match(dir.stderr, /unset ROUTING_PROOF_DIR/);
  assert.equal(run(["--mode", "injected", "--faults", spec, "--mock", "--out", scratch()]).status, 2);
});

test("an injected run sends nothing while any LIVE_HOLD_FILE path exists, and plan-only still freezes", () => {
  const hold = path.join(scratch(), "STAGE_RUNNING");
  fs.writeFileSync(hold, "");
  const env = { LIVE_HOLD_FILE: `${path.join(scratch(), "absent")}:${hold}` };
  const args = ["--mode", "injected", "--faults", writeSpec(SPEC), "--faulted", "publicnode"];
  const out = path.join(scratch(), "run");
  const r = run([...args, "--out", out], env);
  assert.equal(r.status, 3, r.stderr);
  assert.match(r.stderr, /hold file .*STAGE_RUNNING exists, so nothing was sent/);
  assert.equal(fs.existsSync(out), false);
  const plan = run([...args, "--plan-only", "--out", path.join(scratch(), "plan")], env);
  assert.equal(plan.status, 0, plan.stderr);
  assert.match(plan.stdout.trim().split("\n").at(-1), /^[0-9a-f]{64}$/);
});

test("the frozen plan is the same on every machine and run, and --expect-plan holds a run to it", () => {
  const spec = writeSpec(SPEC);
  // A hold file is in place, so a regression that made plan-only send would be refused.
  const hold = path.join(scratch(), "STAGE_RUNNING");
  fs.writeFileSync(hold, "");
  const plan = (faulted = "publicnode") => {
    const out = path.join(scratch(), "plan");
    const r = run(["--mode", "injected", "--faults", spec, "--faulted", faulted, "--plan-only", "--out", out], { LIVE_HOLD_FILE: hold });
    for (const f of ["calls.ndjson", "throttles.ndjson", "requests.ndjson", "references.ndjson"]) assert.equal(fs.existsSync(path.join(out, f)), false, `plan-only wrote ${f}`);
    return r;
  };
  const a = plan(), b = plan();
  assert.equal(a.status, 0, a.stderr);
  const sha = a.stdout.trim().split("\n").at(-1);
  assert.match(sha, /^[0-9a-f]{64}$/);
  assert.equal(b.stdout.trim().split("\n").at(-1), sha);
  const other = plan("blockpi");
  assert.notEqual(other.stdout.trim().split("\n").at(-1), sha);
  const mismatch = run(["--mode", "injected", "--faults", spec, "--faulted", "mock1", "--mock", "--expect-plan", "0".repeat(64), "--out", path.join(scratch(), "run")]);
  assert.equal(mismatch.status, 2);
  assert.match(mismatch.stderr, /does not match --expect-plan/);
});

test("in an injected mock run every mock answers alike, so swapping --upstreams changes only their order", () => {
  const spec = writeSpec({ ...SPEC, phases: [{ name: "control", rounds: 1 }, { name: "fault", rounds: 1, faults: [{ kind: "delay", ms: 1, actions: [0, 1] }] }] });
  const runWith = (ups) => {
    const out = path.join(scratch(), "run");
    const r = run(["--mode", "injected", "--faults", spec, "--faulted", "mock1", "--mock", "--upstreams", ups, "--gap-ms", "20", "--out", out]);
    assert.equal(r.status, 0, r.stderr);
    return JSON.parse(fs.readFileSync(path.join(out, "summary.json"), "utf8"));
  };
  const settings = (s) => Object.fromEntries(s.upstreams.map((u) => [u.slug, u.mock]));
  const [forward, swapped] = [runWith("mock1,mock2"), runWith("mock2,mock1")];
  for (const s of [forward, swapped]) {
    for (const p of s.phases) for (const split of p.splits) for (const row of split.results) assert.equal(row.wrong, 0, `${p.name} ${split.name} ${row.candidate}`);
    assert.deepEqual(settings(s).mock1, settings(s).mock2);
    assert.equal(settings(s).mock1.wrongEvery, 0);
  }
  assert.deepEqual(settings(forward), settings(swapped));
});

test("an injected mock run completes with a valid scenario summary, fault evidence and matching call layers", () => {
  const spec = writeSpec({ ...SPEC, stallCapMs: 300, headPoll: true, phases: [
    { name: "control", rounds: 1 },
    { name: "fault", rounds: 2, firstBurstActions: 3, faults: [{ kind: "stall", actions: [0, 3] }, { kind: "429", retryAfterS: 1, actions: [3, 6] }, { kind: "lag", blocks: 2, actions: [6, 16] }] },
    { name: "recovery", rounds: 1, firstBurstActions: 3 },
  ] });
  const out = path.join(scratch(), "run");
  const r = run(["--mode", "injected", "--faults", spec, "--faulted", "mock1", "--mock", "--gap-ms", "20", "--out", out]);
  assert.equal(r.status, 0, r.stderr);
  const summary = JSON.parse(fs.readFileSync(path.join(out, "summary.json"), "utf8"));
  assert.deepEqual(validateSummary(summary), []);
  assert.equal(summary.kind, "injected");
  assert.equal(summary.scope, "injected-mock");
  assert.equal(summary.scenario.id, "stall-first-burst.mock1-faulted");
  assert.deepEqual(summary.scenario.controls, ["direct-mock1", "direct-mock2"]);
  assert.deepEqual(summary.phases.map((p) => p.name), ["control", "fault", "recovery"]);
  assert.deepEqual(summary.phases[1].splits.map((s) => s.name), ["all", "onset", "recurring-bursts", "after-bursts"]);
  assert.match(summary.methodology, /health checks to the faulted upstream still succeed/);
  assert.ok(summary.workloads.some((w) => w.id === "head-poll"));
  const result = (fault, c) => fault.segments[0].results.find((x) => x.candidate === c);
  const stall = summary.exposure.find((e) => e.kind === "stall");
  const direct1 = result(stall, "direct-mock1");
  const direct2 = result(stall, "direct-mock2");
  assert.ok(direct1.exposedReads > 0);
  assert.equal(direct1.exposedReads, direct1.failed);
  assert.equal(direct1.recovered + direct1.recoveredLate + direct1.avoidedReads, 0);
  // The other direct client never meets the fault, so it neither avoids nor recovers from it.
  assert.deepEqual([direct2.status, direct2.exposedReads, direct2.avoidedReads], ["unexercised", 0, 0]);
  assert.deepEqual(stall.segments.map((x) => x.name), ["all", "onset", "recurring-bursts"]);
  // A lagged head-poll is a genuine earlier head, so every exposure is a stale answer; a read with
  // no earlier head to replay stays unexercised.
  const lag = summary.exposure.find((e) => e.kind === "lag");
  const lag1 = result(lag, "direct-mock1");
  assert.ok(lag1.exposedReads > 0);
  assert.deepEqual([lag1.silentError, lag1.recovered], [lag1.exposedReads, 0]);
  assert.equal(result(lag, "direct-mock2").status, "unexercised");
  assert.ok(lag.lag.all.replays > 0);
  assert.ok(lag.lag.byUpstream.mock1.blocksBehindOwnHead.min >= 2);
  assert.ok(lag.lag.byCandidate["direct-mock1"].replays > 0);
  // A direct client never retries, so every attributable read a fault met is an exposed read.
  const calls0 = lines(path.join(out, "calls.ndjson"));
  const cells = JSON.parse(fs.readFileSync(path.join(out, "frozen/schedule.json"), "utf8")).cells;
  for (const fault of summary.exposure) {
    const judged = new Set(cells.filter((c) => c.faults.some((f) => f.id === fault.id) && (fault.kind !== "lag" || c.workload === "head-poll")).map((c) => `${c.round}|${c.seq}`));
    const hit = new Set(calls0.filter((d) => d.tag === "direct-mock1" && d.fault?.id === fault.id && d.fault.applied && judged.has(`${d.at.round}|${d.at.seq}`))
      .flatMap((d) => d.items.map((i) => `${d.at.round}|${d.at.seq}|${i.key}`)));
    assert.equal(result(fault, "direct-mock1").exposedReads, hit.size, fault.id);
  }
  const provenance = JSON.parse(fs.readFileSync(path.join(out, "provenance.json"), "utf8"));
  assert.ok(Object.values(provenance.crossCheck).every((c) => c.ok), JSON.stringify(provenance.crossCheck));
  const calls = lines(path.join(out, "calls.ndjson"));
  assert.ok(calls.filter((d) => d.fault?.kind === "stall" && d.fault.applied).every((d) => !forwarded(d)));
  assert.ok(calls.filter((d) => d.tag === "reference" || d.tag === "eligibility").every((d) => !d.fault));
  const lags = calls.filter((d) => d.fault?.kind === "lag");
  assert.ok(lags.every((d) => (d.fault.applied && !forwarded(d) && d.fault.replayHead < d.fault.currentHead) || ["pinned", "unexercised-no-history"].includes(d.fault.skip)));
  assert.ok(lags.filter((d) => d.fault.skip === "pinned").every((d) => d.items.every((i) => !/\|latest$/.test(i.key ?? ""))));
  assert.ok(calls.filter((d) => d.unattributed).every((d) => !d.fault && !d.at));
  assert.ok(calls.filter((d) => d.tag.startsWith("direct-")).some((d) => d.unattributed === "shared-key"));
  assert.equal(fs.existsSync(path.join(out, "frozen/schedule.json")), true);
  assert.equal(JSON.parse(fs.readFileSync(path.join(out, "frozen/schedule.json"), "utf8")).cells.length, summary.faults.scheduledCells);
});
