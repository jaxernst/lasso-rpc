import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { APPS } from "./apps.mjs";
import { FaultInjector, HEAD_POLL, expandSchedule, headOutcome, isHeadRead, parseSpec, roundPlan, sha256 } from "./faults.mjs";
import { Recorder } from "./proxy.mjs";
import { startMockUpstream } from "./mock-upstream.mjs";
import { validateSummary } from "./score.mjs";
import { exposureReport } from "./injected-report.mjs";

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

test("faults apply to the scheduled action whatever the candidate, and never to reference reads", () => {
  const { injector } = injectorFor(SPEC);
  injector.beginRound(2, [{ seq: 0, keys: ["k0"] }, { seq: 5, keys: ["k5"] }]);
  const ask = (tag, key, slug = "publicnode") => injector.decide({ tag, slug, parsed: { id: 1, method: "eth_call" }, items: [{ key }], t: 0 });
  for (const tag of ["lasso", "erpc", "viem", "direct-publicnode"]) {
    const d = ask(tag, "k0");
    assert.equal(d.log.kind, "stall");
    assert.equal(d.then, "drop");
    assert.deepEqual(d.at, { round: 2, seq: 0, via: "key" });
  }
  assert.equal(ask("lasso", "k5").log, undefined);
  assert.equal(ask("lasso", "k0", "blockpi").log, undefined);
  assert.equal(ask("reference", "k0"), null);
  // A probe takes the candidate's latest started action.
  injector.enter("lasso", 2, 1);
  assert.deepEqual(injector.decide({ tag: "lasso", slug: "publicnode", parsed: { id: 1, method: "eth_blockNumber" }, items: [{ key: null }], t: 0 }).at, { round: 2, seq: 1, via: "position" });
});

test("delay jitter is seeded by action and dispatch order, and 429 answers carry Retry-After", () => {
  const raw = { ...SPEC, phases: [{ name: "fault", rounds: 1, faults: [{ kind: "delay", ms: 100, jitterMs: 50, actions: [0, 1] }, { kind: "429", retryAfterS: 3, actions: [1, 2] }] }] };
  const holds = () => {
    const { injector } = injectorFor(raw);
    injector.beginRound(1, [{ seq: 0, keys: ["a"] }, { seq: 1, keys: ["b"] }]);
    return [1, 2, 3].map(() => injector.decide({ tag: "erpc", slug: "publicnode", parsed: { id: 1 }, items: [{ key: "a" }], t: 0 }).holdMs);
  };
  assert.deepEqual(holds(), holds());
  assert.ok(holds().every((ms) => ms >= 100 && ms <= 150));
  const { injector } = injectorFor(raw);
  injector.beginRound(1, [{ seq: 1, keys: ["b"] }]);
  const d = injector.decide({ tag: "viem", slug: "publicnode", parsed: { id: 7 }, items: [{ key: "b" }], t: 0 });
  assert.equal(d.respond.status, 429);
  assert.equal(d.respond.headers["retry-after"], "3");
  assert.equal(JSON.parse(d.respond.body).id, 7);
});

test("a lagged head read replays a real earlier reply from the same upstream and leaves pinned reads alone", () => {
  const raw = { ...SPEC, headPoll: true, phases: [{ name: "fault", rounds: 1, faults: [{ kind: "lag", blocks: 3 }] }] };
  const { injector } = injectorFor(raw, "publicnode", [...APPS, HEAD_POLL]);
  injector.enter("lasso", 1, 0);
  const ask = (parsed) => injector.decide({ tag: "lasso", slug: "publicnode", parsed, items: [{ key: null }], t: 100 });
  assert.equal(ask({ id: 1, method: "eth_blockNumber", params: [] }).log.skip, "no-history");
  for (const [t, n] of [[10, 100], [20, 101], [30, 102], [40, 103], [50, 104]]) {
    injector.observe({ slug: "publicnode", parsed: { method: "eth_blockNumber", params: [] }, json: { jsonrpc: "2.0", id: 9, result: "0x" + n.toString(16) }, t });
  }
  injector.observe({ slug: "blockpi", parsed: { method: "eth_blockNumber", params: [] }, json: { jsonrpc: "2.0", id: 9, result: "0x" + (200).toString(16) }, t: 60 });
  const d = ask({ id: 42, method: "eth_blockNumber", params: [] });
  assert.equal(d.log.applied, true);
  assert.equal(d.log.replayHead, 101);
  assert.deepEqual(JSON.parse(d.respond.body), { jsonrpc: "2.0", id: 42, result: "0x65" });
  assert.equal(ask({ id: 2, method: "eth_getBalance", params: ["0x1", "0x10"] }).log.skip, "pinned");
  // The stale answer is judged against the highest real head seen by the time it came back.
  assert.equal(headOutcome({ head: 101, sentMs: 90, ms: 5 }, injector.realHeads, 2), "wrong");
  assert.equal(headOutcome({ head: 198, sentMs: 90, ms: 5 }, injector.realHeads, 2), "correct");
  assert.equal(headOutcome({ head: 1, sentMs: 0, ms: 5 }, injector.realHeads, 2), "unverifiable");
  assert.equal(headOutcome({ error: "x", sentMs: 0, ms: 5 }, injector.realHeads, 2), null);
});

const post = (url, body, signal) => fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body), signal });
const lines = (f) => fs.readFileSync(f, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));

test("a stalled dispatch never reaches the upstream, a delayed one reaches it once, and both layers are counted", async () => {
  const dir = scratch();
  const mock = await startMockUpstream({ latencyMs: 1 });
  const raw = { ...SPEC, stallCapMs: 200, phases: [{ name: "fault", rounds: 1, faults: [{ kind: "stall", actions: [0, 1] }, { kind: "delay", ms: 50, actions: [1, 2] }] }] };
  const { injector } = injectorFor(raw);
  const t0 = performance.now();
  const rec = new Recorder({ logFile: path.join(dir, "calls.ndjson"), maxDispatches: 100, clock: () => performance.now() - t0, faults: injector });
  const url = await rec.listen("erpc", "publicnode", mock.url);
  const call = (n) => ({ jsonrpc: "2.0", id: 1, method: "eth_getBalance", params: ["0x" + String(n).repeat(40), "0x10"] });
  const key = (n) => `eth_getBalance|0x${String(n).repeat(40)}|0x10`;
  injector.beginRound(1, [{ seq: 0, keys: [key(1)] }, { seq: 1, keys: [key(2)] }]);
  await assert.rejects(post(url, call(1)));
  const abort = new AbortController();
  setTimeout(() => abort.abort(), 20);
  await assert.rejects(post(url, call(1), abort.signal));
  const delayed = await post(url, call(2)).then((r) => r.json());
  assert.ok(delayed.result);
  await rec.close();
  await mock.close();
  const log = lines(path.join(dir, "calls.ndjson"));
  assert.equal(rec.counts.erpc, 3);
  assert.equal(rec.forwarded.erpc, 1);
  assert.equal(rec.total, 1);
  assert.deepEqual(log.map((d) => `${d.fault.kind}:${d.fwd}`).sort(), ["delay:true", "stall:false", "stall:false"]);
  assert.equal(log.filter((d) => d.fault.kind === "stall" && d.error === "stalled, connection dropped").length, 1);
  assert.equal(log.filter((d) => d.fault.kind === "stall" && d.cancelled).length, 1);
  assert.ok(log.find((d) => d.fault.kind === "delay").ms >= 50);
});

test("a real 429 with Retry-After pauses every tag's sends to that upstream, reaches the candidate, and is kept as evidence", async () => {
  const dir = scratch();
  const mock = await startMockUpstream({ latencyMs: 1, throttleEvery: 2, retryAfter: "1" });
  const t0 = performance.now();
  const rec = new Recorder({ logFile: path.join(dir, "calls.ndjson"), throttleFile: path.join(dir, "throttles.ndjson"), maxDispatches: 100, clock: () => performance.now() - t0 });
  const lasso = await rec.listen("lasso", "publicnode", mock.url);
  const erpc = await rec.listen("erpc", "publicnode", mock.url);
  const q = { jsonrpc: "2.0", id: 3, method: "eth_chainId", params: [] };
  assert.equal((await post(lasso, q)).status, 200);
  const throttled = await post(lasso, q);
  assert.equal(throttled.status, 429);
  assert.equal(throttled.headers.get("retry-after"), "1");
  const paused = await post(erpc, q);
  assert.equal(paused.status, 429);
  assert.ok(rec.pauseLeftMs() > 0);
  await new Promise((r) => setTimeout(r, rec.pauseLeftMs() + 20));
  assert.equal((await post(erpc, q)).status, 200);
  await rec.close();
  await mock.close();
  const log = lines(path.join(dir, "calls.ndjson"));
  assert.deepEqual(log.map((d) => [d.tag, d.fwd, d.local ?? null]), [["lasso", true, null], ["lasso", true, null], ["erpc", false, "upstream-pause"], ["erpc", true, null]]);
  assert.equal(rec.total, 3);
  const [evidence] = lines(path.join(dir, "throttles.ndjson"));
  assert.equal(evidence.real, true);
  assert.equal(evidence.triggeredBy, "lasso");
  assert.equal(evidence.status, 429);
  assert.equal(evidence.retryAfterS, 1);
  assert.equal(evidence.headers["retry-after"], "1");
  assert.match(evidence.body, /Too Many Requests/);
});

test("a real 429 without Retry-After is passed on and does not pause the upstream", async () => {
  const dir = scratch();
  const mock = await startMockUpstream({ latencyMs: 1, throttleEvery: 1, retryAfter: null });
  const rec = new Recorder({ logFile: path.join(dir, "calls.ndjson"), throttleFile: path.join(dir, "throttles.ndjson"), maxDispatches: 100, clock: () => performance.now() });
  const url = await rec.listen("viem", "blockpi", mock.url);
  assert.equal((await post(url, { jsonrpc: "2.0", id: 1, method: "eth_chainId" })).status, 429);
  assert.equal(rec.pauseLeftMs(), 0);
  assert.equal(rec.rateLimits.blockpi, 1);
  await rec.close();
  await mock.close();
});

test("the guard refuses every forward while it holds", async () => {
  const dir = scratch();
  const mock = await startMockUpstream({ latencyMs: 1 });
  let busy = "hold file exists";
  const rec = new Recorder({ logFile: path.join(dir, "calls.ndjson"), maxDispatches: 100, clock: () => performance.now(), guard: () => busy });
  const url = await rec.listen("reference", "publicnode", mock.url);
  assert.equal((await post(url, { jsonrpc: "2.0", id: 1, method: "eth_chainId" })).status, 503);
  assert.equal(rec.total, 0);
  assert.equal(rec.haltReason, "hold file exists");
  busy = null;
  assert.equal((await post(url, { jsonrpc: "2.0", id: 1, method: "eth_chainId" })).status, 200);
  await rec.close();
  await mock.close();
});

test("exposure separates avoided, exposed and failed cells, and claims no recovery without exposure", () => {
  const schedule = { cells: [{ round: 1, seq: 0, workload: "w", action: 0, upstream: "u1", faults: [{ id: "fault.0", kind: "stall" }] }, { round: 2, seq: 0, workload: "w", action: 0, upstream: "u1", faults: [{ id: "fault.0", kind: "stall" }] }] };
  const actions = [
    { candidate: "a", round: 1, seq: 0, outcome: "useful" }, { candidate: "a", round: 2, seq: 0, outcome: "late" },
    { candidate: "b", round: 1, seq: 0, outcome: "useful" }, { candidate: "b", round: 2, seq: 0, outcome: "error" },
  ];
  const at = (round) => ({ round, seq: 0, via: "key" });
  const dispatches = [
    { tag: "a", up: "u1", at: at(1), fault: { id: "fault.0", kind: "stall", applied: true } }, { tag: "a", up: "u2", at: at(1) },
    { tag: "b", up: "u2", at: at(1) }, { tag: "b", up: "u1", at: at(2), fault: { id: "fault.0", kind: "stall", applied: true } },
  ];
  const [r] = exposureReport({ schedule, candidates: ["a", "b"], actions, dispatches });
  const [a, b] = r.results;
  assert.deepEqual([a.avoided, a.recovered, a.recoveredOnTime, a.failed, a.exposedCells], [1, 1, 1, 0, 1]);
  assert.deepEqual([b.avoided, b.recovered, b.failed, b.exposedCells], [1, 0, 1, 1]);
  assert.equal(r.windows, 2);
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

test("injected runs refuse daily history and need a hold file for real endpoints", () => {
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
  const real = run(["--mode", "injected", "--faults", writeSpec(SPEC), "--faulted", "publicnode", "--out", path.join(scratch(), "run")]);
  assert.equal(real.status, 2);
  assert.match(real.stderr, /need LIVE_HOLD_FILE/);
  assert.equal(run(["--mode", "injected", "--faults", spec, "--mock", "--out", scratch()]).status, 2);
});

test("nothing real is sent while the hold file exists", () => {
  const hold = path.join(scratch(), "STAGE_RUNNING");
  fs.writeFileSync(hold, "");
  const out = path.join(scratch(), "run");
  const r = run(["--candidates", "direct-publicnode", "--upstreams", "publicnode", "--out", out], { LIVE_HOLD_FILE: hold });
  assert.equal(r.status, 3);
  assert.match(r.stderr, /refusing to send real traffic: hold file .* exists/);
  assert.equal(fs.existsSync(out), false);
});

test("the frozen plan is the same on every machine and run, and --expect-plan holds a run to it", () => {
  const spec = writeSpec(SPEC);
  const plan = () => run(["--mode", "injected", "--faults", spec, "--faulted", "publicnode", "--plan-only", "--out", path.join(scratch(), "plan")]);
  const a = plan(), b = plan();
  assert.equal(a.status, 0, a.stderr);
  const sha = a.stdout.trim().split("\n").at(-1);
  assert.match(sha, /^[0-9a-f]{64}$/);
  assert.equal(b.stdout.trim().split("\n").at(-1), sha);
  const other = run(["--mode", "injected", "--faults", spec, "--faulted", "blockpi", "--plan-only", "--out", path.join(scratch(), "plan")]);
  assert.notEqual(other.stdout.trim().split("\n").at(-1), sha);
  const mismatch = run(["--mode", "injected", "--faults", spec, "--faulted", "mock1", "--mock", "--expect-plan", "0".repeat(64), "--out", path.join(scratch(), "run")]);
  assert.equal(mismatch.status, 2);
  assert.match(mismatch.stderr, /does not match --expect-plan/);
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
  assert.deepEqual(summary.phases[1].splits.map((s) => s.name), ["all", "first-burst", "after-first-burst"]);
  assert.ok(summary.workloads.some((w) => w.id === "head-poll"));
  const stall = summary.exposure.find((e) => e.kind === "stall");
  const direct1 = stall.results.find((x) => x.candidate === "direct-mock1");
  const direct2 = stall.results.find((x) => x.candidate === "direct-mock2");
  assert.equal(direct1.exposedCells, stall.scheduledCells);
  assert.equal(direct1.recovered, 0);
  // The second mock answers some reads wrongly, so its cells are avoided but not all correct.
  assert.equal(direct2.exposedCells, 0);
  assert.equal(Object.values(direct2.buckets.avoided).reduce((a, b) => a + b, 0), stall.scheduledCells);
  const provenance = JSON.parse(fs.readFileSync(path.join(out, "provenance.json"), "utf8"));
  assert.ok(Object.values(provenance.crossCheck).every((c) => c.ok), JSON.stringify(provenance.crossCheck));
  assert.equal(provenance.forwarded.total, provenance.forwarded.logged);
  const calls = lines(path.join(out, "calls.ndjson"));
  assert.ok(calls.filter((d) => d.fault?.kind === "stall" && d.fault.applied).every((d) => !d.fwd));
  assert.ok(calls.filter((d) => d.tag === "reference" || d.tag === "eligibility").every((d) => !d.fault));
  assert.ok(calls.filter((d) => d.fault?.kind === "lag" && d.items.some((i) => i.key)).every((d) => !d.fault.applied));
  assert.equal(fs.existsSync(path.join(out, "frozen/schedule.json")), true);
  assert.equal(JSON.parse(fs.readFileSync(path.join(out, "frozen/schedule.json"), "utf8")).cells.length, summary.faults.scheduledCells);
});
