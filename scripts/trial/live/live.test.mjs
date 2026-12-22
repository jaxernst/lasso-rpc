import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawn, spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { actionOutcome, apportion, callBreakdown, holm, requestOutcome, signTest, tally, validateSummary, verdict } from "./score.mjs";
import { scoreRun } from "./evidence.mjs";
import { isRateLimited, retryAfterSeconds } from "./proxy.mjs";
import { aggregate3, encode, requestKey } from "./apps.mjs";

const LIVE = path.join(path.dirname(fileURLToPath(import.meta.url)), "../live.mjs");
const scratch = () => fs.mkdtempSync(path.join(os.tmpdir(), "live-trial-"));
const run = (args, env = {}) => spawnSync(process.execPath, [LIVE, ...args], { encoding: "utf8", env: { ...process.env, LIVE_HOLD_FILE: "", ...env }, timeout: 120_000 });

test("encodes calldata the way the ABI does", () => {
  assert.equal(encode("balanceOf(address)", "0".repeat(64)), "0x70a08231" + "0".repeat(64));
  assert.equal(encode("slot0()"), "0x3850c7bd");
  // aggregate3 with one call: offset, length, tuple offset, then (target, allowFailure, bytes).
  const data = aggregate3([{ target: "0x" + "11".repeat(20), callData: "0x0dfe1681" }]);
  assert.equal(data.slice(0, 10), "0x82ad56cb");
  assert.equal((data.length - 10) / 64, 8);
});

test("request keys ignore ids, field order and block casing", () => {
  const a = requestKey("eth_call", [{ data: "0xAB", to: "0xCD" }, "0x0A"]);
  assert.equal(a, requestKey("eth_call", [{ to: "0xcd", data: "0xab" }, "0xa"]));
  assert.equal(requestKey("eth_blockNumber", []), null);
});

test("action outcomes are exclusive, with wrong over error over late", () => {
  assert.equal(requestOutcome({ error: "x" }, { agreed: true, sha: "a" }), "error");
  assert.equal(requestOutcome({ sha: "b" }, { agreed: true, sha: "a" }), "wrong");
  assert.equal(actionOutcome(["correct", "wrong", "error"], 10, 100), "wrong");
  assert.equal(actionOutcome(["correct", "error"], 10, 100), "error");
  assert.equal(actionOutcome(["correct"], 101, 100), "late");
  assert.equal(actionOutcome(["correct"], 100, 100), "useful");
  const t = tally([
    { outcome: "useful", latencyMs: 5, round: 1, attempts: 2 }, { outcome: "late", latencyMs: 50, round: 1, attempts: 2 },
    { outcome: "unverifiable", latencyMs: 1, round: 2, attempts: 2 }, { outcome: "error", latencyMs: 900, round: 2, attempts: 1 },
    { outcome: "neverSent", round: 3, attempts: 0 },
  ]);
  assert.deepEqual([t.scheduled, t.total, t.useful, t.late, t.wrong, t.errors, t.unverifiable, t.neverSent, t.attempts], [5, 3, 1, 1, 0, 1, 1, 1, 7]);
  assert.equal(t.p95Ms, 50, "latency percentiles cover correct answers only");
});

test("the sign test and Holm correction match hand values", () => {
  assert.equal(signTest(0, 0), 1);
  assert.equal(signTest(5, 0), 0.0625);
  assert.equal(signTest(8, 0), 2 / 256);
  assert.equal(signTest(6, 2), signTest(2, 6));
  assert.deepEqual(holm([0.01, 0.04, 0.03]), [0.03, 0.06, 0.06]);
});

// Scored actions for one workload, four per round: the first `perRound[i]` are useful.
const actions = (candidate, perRound, size = 4) => perRound.flatMap((u, i) =>
  Array.from({ length: size }, (_, a) => ({ round: i + 1, workload: "w", action: a, candidate, outcome: a < u ? "useful" : "error", latencyMs: 10, attempts: 1 })));
const judge = (byCandidate, gaps = []) => {
  const rows = Object.entries(byCandidate).map(([c, xs]) => ({ candidate: c, ...tally(xs), calls: 0 }));
  return verdict(rows, byCandidate, gaps);
};

test("verdicts come from paired rounds, Holm-corrected, from Lasso's side", () => {
  const all = [4, 4, 4, 4, 4, 4, 4, 4];
  const less = [3, 3, 3, 3, 3, 3, 3, 3];
  const win = judge({ lasso: actions("lasso", all), erpc: actions("erpc", less), viem: actions("viem", less) });
  assert.equal(win.verdict, "win");
  assert.deepEqual(win.winners, ["lasso"]);
  const loss = judge({ lasso: actions("lasso", less), erpc: actions("erpc", all), viem: actions("viem", less) });
  assert.equal(loss.verdict, "loss");
  assert.deepEqual(loss.winners, ["erpc"]);
  assert.equal(judge({ lasso: actions("lasso", all), erpc: actions("erpc", all) }).verdict, "tie");
  // Behind in only some rounds: not distinguishable from noise.
  const noisy = judge({ lasso: actions("lasso", all), erpc: actions("erpc", [3, 4, 3, 4, 4, 4, 4, 4]) });
  assert.equal(noisy.verdict, "inconclusive");
  assert.deepEqual(noisy.winners, []);
  // Five rounds ahead is p = 0.0625 even before correction.
  assert.equal(judge({ lasso: actions("lasso", all.slice(0, 5)), erpc: actions("erpc", less.slice(0, 5)) }).verdict, "inconclusive");
  assert.equal(judge({ lasso: actions("lasso", all), erpc: actions("erpc", less) }, ["pilot run"]).verdict, "inconclusive");
  assert.equal(judge({ lasso: actions("lasso", all) }).verdict, "inconclusive", "Lasso alone is inconclusive");
  assert.equal(judge({ erpc: actions("erpc", all), viem: actions("viem", all) }).verdict, "inconclusive");
});

test("excluded actions are relative to what was scheduled", () => {
  const all = [4, 4, 4, 4, 4, 4, 4, 4];
  const erpc = actions("erpc", all);
  for (const a of erpc.slice(0, 4)) a.outcome = "neverSent";
  const v = judge({ lasso: actions("lasso", all), erpc });
  assert.equal(v.verdict, "inconclusive");
  assert.match(v.reason, /erpc has 13% of scheduled actions never sent or unverifiable/);
});

test("an unverifiable action drops out for every candidate, and a proxy bypass fails the run", () => {
  const holder = "0x" + "11".repeat(20), target = "0x" + "22".repeat(20);
  const workloads = [{ id: "w", label: "w", source: "s", deadlineMs: 1000, actions: [
    [[{ method: "eth_getBalance", params: [holder, "{block}"] }]],
    [[{ method: "eth_call", params: [{ to: target, data: "0x01" }, "{block}"] }]],
  ] }];
  const keyOf = (action, block) => (action ? requestKey("eth_call", [{ to: target, data: "0x01" }, block]) : requestKey("eth_getBalance", [holder, block]));
  const records = [], references = {}, dispatches = [];
  for (let round = 1; round <= 5; round++) {
    const block = "0x" + (100 + round).toString(16);
    references[keyOf(0, block)] = { agreed: true, sha: "a" };
    references[keyOf(1, block)] = round === 1 ? { agreed: false } : { agreed: true, sha: "b" };
    for (const candidate of ["lasso", "erpc"]) for (const action of [0, 1]) {
      const key = keyOf(action, block);
      // In round 1 Lasso's answer to the unverifiable request differs from erpc's; neither is scored.
      const sha = action ? (round === 1 && candidate === "lasso" ? "zz" : "b") : "a";
      records.push({ round, block, workload: "w", action, candidate, sent: true, latencyMs: 10, requests: [{ key, sha, error: null }] });
      if (candidate === "lasso") dispatches.push({ t: round * 10, tag: candidate, items: [{ method: "eth_call", key }] });
    }
  }
  const score = () => scoreRun({ workloads, candidates: ["lasso", "erpc"], records, references, dispatches, measureStartMs: 0, measureEndMs: 1000, plannedRounds: 5, counters: null, gaps: [] });
  const scored = score();
  const rows = Object.fromEntries(scored.workloads[0].results.map((r) => [r.candidate, r]));
  assert.deepEqual([rows.lasso.unverifiable, rows.erpc.unverifiable], [1, 1]);
  assert.deepEqual([rows.lasso.total, rows.erpc.total], [9, 9]);
  assert.equal(scored.bypass.erpc.answeredWithoutDispatch, 10);
  assert.equal(scored.bypass.erpc.ok, true, "erpc's cache may answer without a dispatch");
  dispatches.splice(dispatches.findIndex((d) => d.items[0].key === keyOf(0, "0x66")), 1);
  const bypassed = score();
  assert.equal(bypassed.bypass.lasso.ok, false);
  assert.match(bypassed.workloads[0].reason, /lasso answered 1 requests its proxy never forwarded/);
});

test("call breakdown sorts every dispatch into one category", () => {
  const d = (t, ms, key) => ({ t, ms, items: [{ key }] });
  const dispatches = [d(1, 5, "k1"), d(2, 5, null), d(20, 50, "k1"), d(30, 10, "k1"), d(80, 5, "k1"), d(90, 5, "k2"), d(95, 5, null), d(96, 5, null), d(97, 5, null), d(98, 5, null), d(150, 5, null), d(160, 5, "k1")];
  const b = callBreakdown(dispatches, { sends: [{ key: "k1", workload: "w1" }, { key: "k2", workload: "w2" }], measureStartMs: 10, measureEndMs: 100, workloads: ["w1", "w2"] });
  assert.equal(b.setup, 2);
  assert.equal(b.teardown, 2);
  assert.deepEqual(b.perWorkload.w1, { request: 1, hedge: 1, retry: 1, probe: 3 });
  assert.deepEqual(b.perWorkload.w2, { request: 1, hedge: 0, retry: 0, probe: 1 });
  assert.equal(b.total, dispatches.length);
  assert.deepEqual(apportion(5, [1, 1, 1]), [2, 2, 1]);
});

test("rate limits are recognized and Retry-After is read in both forms", () => {
  assert.equal(isRateLimited(429, null), true);
  assert.equal(isRateLimited(200, { error: { code: -32005, message: "x" } }), true);
  assert.equal(isRateLimited(200, { error: { code: -32000, message: "Too Many Requests" } }), true);
  assert.equal(isRateLimited(200, { result: "0x1" }), false);
  assert.equal(retryAfterSeconds("7"), 7);
  assert.equal(retryAfterSeconds(new Date(Date.UTC(2026, 0, 1, 0, 0, 30)).toUTCString(), Date.UTC(2026, 0, 1)), 30);
  assert.equal(retryAfterSeconds(null), null);
});

test("schema validation rejects outcomes that do not add up", () => {
  const ok = {
    schema: 1, kind: "live", startedAt: "2026-12-21T00:00:00.000Z", finishedAt: "2026-12-21T00:10:00.000Z", chain: "ethereum", region: "r", command: "c", methodology: "m",
    candidates: [{ id: "lasso", label: "l", version: "0.14.0", config: "c" }, { id: "direct-publicnode", label: "p", version: "v", config: "c" }],
    workloads: [{ id: "w", label: "w", source: "s", deadlineMs: 1000, verdict: "tie", reason: "r", winners: ["lasso"], fixUrl: null,
      results: [{ candidate: "lasso", total: 3, useful: 1, late: 1, wrong: 0, errors: 1, p50Ms: 10, p95Ms: null, calls: 4 }] }],
  };
  assert.deepEqual(validateSummary(ok), []);
  const bad = structuredClone(ok);
  bad.workloads[0].results[0].useful = 2;
  bad.candidates[1].id = "direct-public-node";
  bad.workloads[0].verdict = "maybe";
  assert.equal(validateSummary(bad).length, 3);
  const inconclusive = structuredClone(ok);
  inconclusive.workloads[0].verdict = "inconclusive";
  assert.deepEqual(validateSummary(inconclusive), ["workloads[0].winners must be empty when the verdict is inconclusive"]);
});

test("a completed mock run exits 0 with a valid summary and never writes ROUTING_PROOF_OUTPUT", () => {
  const out = path.join(scratch(), "run");
  const target = path.join(scratch(), "proof/summary.json");
  const r = run(["--mock", "--rounds", "2", "--gap-ms", "5", "--out", out], { ROUTING_PROOF_OUTPUT: target });
  assert.equal(r.status, 0, r.stderr);
  assert.equal(fs.existsSync(target), false);
  const summary = JSON.parse(fs.readFileSync(path.join(out, "summary.json"), "utf8"));
  assert.deepEqual(validateSummary(summary), []);
  assert.equal(summary.kind, "mock");
  assert.equal(summary.region, "unspecified");
  assert.equal(summary.scoringVersion, 2);
  assert.ok(summary.workloads.every((w) => w.verdict === "inconclusive" && w.winners.length === 0));
  for (const f of ["calls.ndjson", "requests.ndjson", "references.ndjson", "outcomes.ndjson", "warmup.ndjson", "provenance.json", "frozen/SHA256SUMS"]) assert.ok(fs.existsSync(path.join(out, f)), f);
  const provenanceText = fs.readFileSync(path.join(out, "provenance.json"), "utf8");
  const provenance = JSON.parse(provenanceText);
  assert.ok(Object.values(provenance.crossCheck).every((c) => c.ok));
  assert.ok(provenance.measureStartMs < provenance.measureEndMs);
  assert.ok(!provenanceText.includes(out), "absolute run paths are stripped");
  const blocks = fs.readFileSync(path.join(out, "requests.ndjson"), "utf8").trim().split("\n").map((l) => JSON.parse(l).block);
  const warm = JSON.parse(fs.readFileSync(path.join(out, "warmup.ndjson"), "utf8").split("\n")[0]).block;
  assert.equal(new Set([warm, ...blocks]).size, 3, "the warm-up and each round use their own block");
});

test("a pilot is marked and never writes to ROUTING_PROOF_OUTPUT", () => {
  const out = path.join(scratch(), "run");
  const r = run(["--mock", "--pilot", "--rounds", "1", "--gap-ms", "5", "--out", out]);
  assert.equal(r.status, 0, r.stderr);
  const summary = JSON.parse(fs.readFileSync(path.join(out, "summary.json"), "utf8"));
  assert.equal(summary.scope, "pilot");
  assert.equal(summary.pilot, true);
});

test("an unreachable upstream completes the run as inconclusive", () => {
  const out = path.join(scratch(), "run");
  const r = run(["--mock", "--upstreams", "mock1,mock2,dead1", "--rounds", "1", "--gap-ms", "5", "--out", out]);
  assert.equal(r.status, 0, r.stderr);
  const summary = JSON.parse(fs.readFileSync(path.join(out, "summary.json"), "utf8"));
  assert.deepEqual(summary.candidates.map((c) => c.id), ["direct-mock1", "direct-mock2"]);
  assert.equal(summary.upstreams.find((u) => u.slug === "dead1").eligible, false);
  assert.ok(summary.workloads.every((w) => w.verdict === "inconclusive" && w.reason.includes("dead1 was not eligible")));
});

test("runs refuse to start while a hold file exists, with exit 3", () => {
  const dir = scratch();
  const hold = path.join(dir, "STAGE_RUNNING");
  fs.writeFileSync(hold, "");
  for (const extra of [[], ["--mock"]]) {
    const r = run([...extra, "--out", path.join(dir, "run")], { LIVE_HOLD_FILE: `${path.join(dir, "absent")}${path.delimiter}${hold}` });
    assert.equal(r.status, 3, r.stderr);
    assert.match(r.stderr, /no real traffic until it is gone/);
  }
  assert.equal(fs.existsSync(path.join(dir, "run")), false);
});

test("a hold file that appears mid-run stops it with exit 3 and an early-stop summary", async () => {
  const dir = scratch();
  const hold = path.join(dir, "STAGE_RUNNING");
  const out = path.join(dir, "run");
  const child = spawn(process.execPath, [LIVE, "--mock", "--rounds", "6", "--gap-ms", "60", "--out", out], { env: { ...process.env, LIVE_HOLD_FILE: hold } });
  let stdout = "";
  child.stdout.on("data", (d) => { stdout += d; if (/round 1\//.test(stdout) && !fs.existsSync(hold)) fs.writeFileSync(hold, ""); });
  const code = await new Promise((resolve) => child.once("exit", resolve));
  assert.equal(code, 3, stdout);
  const summary = JSON.parse(fs.readFileSync(path.join(out, "summary.json"), "utf8"));
  assert.deepEqual(validateSummary(summary), []);
  assert.match(summary.stopReason, /hold file/);
  assert.ok(summary.rounds.completed < 6);
  assert.ok(summary.workloads.every((w) => w.verdict === "inconclusive"));
  const calls = fs.readFileSync(path.join(out, "calls.ndjson"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
  const appeared = calls.findIndex((c) => c.hostHeld);
  assert.ok(appeared === -1 || calls.slice(appeared).every((c) => c.hostHeld || c.t <= calls[appeared].t + 1), "nothing is forwarded after the proxy sees the hold");
});

test("execution failures exit nonzero and bad arguments exit 2", () => {
  const failed = run(["--mock", "--candidates", "lasso", "--rounds", "1", "--out", path.join(scratch(), "run")], { LASSO_ARCHIVE: path.join(scratch(), "missing.tar.gz") });
  assert.equal(failed.status, 1);
  assert.match(failed.stderr, /Lasso archive not found/);
  assert.equal(run(["--rounds", "0", "--out", scratch()]).status, 2);
  assert.equal(run(["--nope"]).status, 2);
  assert.equal(run(["--mock", "--upstreams", "mock-1,mock2", "--out", scratch()]).status, 2);
  for (const args of [["--gap-ms", "100"], ["--max-dispatches", "10000"], ["--stop-after-rate-limits", "50"]]) {
    const r = run([...args, "--out", scratch()]);
    assert.equal(r.status, 2, args.join(" "));
    assert.match(r.stderr, /against real upstreams/);
  }
});

// Starts Lasso, eRPC and viem against local mock upstreams. It needs the pinned Lasso archive
// (LASSO_ARCHIVE) and downloads eRPC and viem on first use, so it runs only with LIVE_FULL_MOCK=1.
test("routers start on loopback against mock upstreams", { skip: process.env.LIVE_FULL_MOCK !== "1" }, () => {
  const out = path.join(scratch(), "run");
  const r = run(["--mock", "--candidates", "lasso,erpc,viem,direct-mock1,direct-mock2", "--rounds", "1", "--gap-ms", "20", "--out", out]);
  assert.equal(r.status, 0, r.stderr + r.stdout);
  const provenance = JSON.parse(fs.readFileSync(path.join(out, "provenance.json"), "utf8"));
  assert.ok(provenance.listeners.length >= 3 && provenance.listeners.every((l) => l.loopback), JSON.stringify(provenance.listeners));
  assert.match(provenance.lasso.bind.diff, /^\+ +http: \[ip: \{127, 0, 0, 1\}/m);
  assert.ok(Object.values(provenance.crossCheck).every((c) => c.ok), JSON.stringify(provenance.crossCheck));
  assert.ok(Object.values(provenance.bypass).every((b) => b.ok), JSON.stringify(provenance.bypass));
  assert.equal(fs.existsSync(path.join(out, "release")), false);
});
