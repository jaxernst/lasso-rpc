import test from "node:test";
import crypto from "node:crypto";
import assert from "node:assert/strict";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { spawn, spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { actionOutcome, apportion, callBreakdown, directionalPossible, holm, requestOutcome, signTest, tally, validateSummary, verdict } from "./score.mjs";
import { limiterDelayCounts, limiterGaps, loadRun, runGaps, scoreRun } from "./evidence.mjs";
import { CONFIG_FILES, configString, frozenConfigs, runConfigs } from "./candidates.mjs";
import { Recorder, WindowLimiter, forwarded, isRateLimited, peakPerSecond, replayWindow, retryAfterSeconds } from "./proxy.mjs";
import { startMockUpstream } from "./mock-upstream.mjs";
import { aggregate3, encode, requestKey } from "./apps.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const LIVE = path.join(HERE, "../live.mjs");
const REPO = path.resolve(HERE, "../../..");
const RESCORE = path.join(HERE, "rescore.mjs");
const scratchDirs = [];
const scratch = () => { const d = fs.mkdtempSync(path.join(os.tmpdir(), "live-trial-")); scratchDirs.push(d); return d; };
test.after(() => { for (const d of scratchDirs) fs.rmSync(d, { recursive: true, force: true }); });
const missingArchive = () => path.join(scratch(), "missing.tar.gz");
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

const all8 = [4, 4, 4, 4, 4, 4, 4, 4];
const less8 = [3, 3, 3, 3, 3, 3, 3, 3];

test("verdicts come from paired rounds, Holm step-down, from Lasso's side", () => {
  const win = judge({ lasso: actions("lasso", all8), erpc: actions("erpc", less8), viem: actions("viem", less8) });
  assert.equal(win.verdict, "win");
  assert.deepEqual(win.winners, ["lasso"]);
  const loss = judge({ lasso: actions("lasso", less8), erpc: actions("erpc", all8), viem: actions("viem", less8) });
  assert.equal(loss.verdict, "loss");
  assert.deepEqual(loss.winners, ["erpc"]);
  assert.equal(judge({ lasso: actions("lasso", all8), erpc: actions("erpc", all8) }).verdict, "tie");
  assert.equal(judge({ lasso: actions("lasso", all8), erpc: actions("erpc", less8) }, ["pilot run"]).verdict, "inconclusive");
  assert.equal(judge({ lasso: actions("lasso", all8) }).verdict, "inconclusive", "Lasso alone is inconclusive");
  assert.equal(judge({ erpc: actions("erpc", all8), viem: actions("viem", all8) }).verdict, "inconclusive");
});

test("the run floor follows rivals x 2^(1 - rounds) < alpha", () => {
  assert.equal(directionalPossible(8, 4), true);
  assert.equal(directionalPossible(7, 4), false);
  assert.equal(directionalPossible(6, 1), true);
  assert.equal(directionalPossible(5, 1), false);
  const facts = { upstreams: [{ slug: "a", eligible: true }, { slug: "b", eligible: true }] };
  assert.deepEqual(runGaps({ ...facts, completedRounds: 8, rivals: 4 }), []);
  assert.match(runGaps({ ...facts, completedRounds: 7, rivals: 4 })[0], /no directional verdict was possible/);
  // Below the floor the verdict is inconclusive, and the paired counts are still reported.
  const rounds7 = all8.slice(0, 7), less7 = less8.slice(0, 7);
  const v = judge({ lasso: actions("lasso", rounds7), erpc: actions("erpc", less7) }, runGaps({ ...facts, completedRounds: 7, rivals: 4 }));
  assert.equal(v.verdict, "inconclusive");
  assert.deepEqual(v.winners, []);
  assert.equal(v.comparisons.erpc.discordantActions, 7);
  assert.equal(v.comparisons.erpc.informativeRounds, 7);
  assert.deepEqual(v.comparisons.erpc.netByRound, { 1: 1, 2: 1, 3: 1, 4: 1, 5: 1, 6: 1, 7: 1 });
});

test("Holm step-down: 7-1 is inconclusive, 7-0 with one tied round passes a later step", () => {
  // Seven rounds where Lasso is ahead and one where it is behind: p = 18/256, about 0.07.
  const v71 = judge({ lasso: actions("lasso", less8), erpc: actions("erpc", [2, 2, 2, 2, 2, 2, 2, 4]) });
  assert.equal(v71.comparisons.erpc.roundsAhead, 7);
  assert.equal(v71.comparisons.erpc.roundsBehind, 1);
  assert.equal(v71.verdict, "inconclusive");
  // Four rivals: A is behind in all eight rounds (p = 2/256), B in seven with one tied round
  // (p = 2/128), C and D identical. Holm: 4 x 2/256 = 0.03125, then 3 x 2/128 = 0.046875 < 0.05.
  const sweep = judge({
    lasso: actions("lasso", all8), a: actions("a", less8), b: actions("b", [3, 3, 3, 3, 3, 3, 3, 4]),
    c: actions("c", all8), d: actions("d", all8),
  });
  assert.equal(sweep.comparisons.a.significant, true);
  assert.equal(sweep.comparisons.b.significant, true);
  assert.equal(sweep.comparisons.b.pHolm, 0.047);
  assert.equal(sweep.verdict, "tie");
  assert.deepEqual(sweep.winners, ["lasso", "c", "d"]);
  // Without the sweeping pair, B alone at the first step: 4 x 2/128 = 0.0625 is not below 0.05.
  const alone = judge({ lasso: actions("lasso", all8), a: actions("a", all8), b: actions("b", [3, 3, 3, 3, 3, 3, 3, 4]), c: actions("c", all8), d: actions("d", all8) });
  assert.equal(alone.comparisons.b.significant, false);
  assert.equal(alone.verdict, "inconclusive");
});

test("a tie needs identical outcomes; discordant actions that cancel out are inconclusive", () => {
  const lasso = actions("lasso", [3, 3, 3, 3, 3, 3, 3, 3]);
  // Same useful count every round, on different actions.
  const shifted = lasso.map((a) => ({ ...a, candidate: "erpc", outcome: a.action === 0 ? "error" : "useful" }));
  const v = judge({ lasso, erpc: shifted });
  assert.equal(v.comparisons.erpc.informativeRounds, 0);
  assert.ok(v.comparisons.erpc.discordantActions > 0);
  assert.equal(v.verdict, "inconclusive");
  assert.equal(judge({ lasso, erpc: lasso.map((a) => ({ ...a, candidate: "erpc" })) }).verdict, "tie");
});

test("no useful action from any candidate is inconclusive, not a tie", () => {
  const none = [0, 0, 0, 0, 0, 0, 0, 0];
  const v = judge({ lasso: actions("lasso", none), erpc: actions("erpc", none) });
  assert.equal(v.verdict, "inconclusive");
  assert.match(v.reason, /no candidate had a useful action/);
});

test("deadlines are judged on raw times, with no tolerance", () => {
  const workloads = [{ id: "w", label: "w", source: "s", deadlineMs: 1500, actions: [[[{ method: "eth_getBalance", params: ["0x" + "11".repeat(20), "{block}"] }]]] }];
  const key = requestKey("eth_getBalance", ["0x" + "11".repeat(20), "0x10"]);
  const record = (candidate, doneAt) => ({ round: 1, block: "0x10", workload: "w", action: 0, candidate, sent: true, schedAt: 100, doneAt, latencyMs: Math.round(doneAt - 100), requests: [{ key, sha: "a", error: null, sentAt: 100.2, doneAt }] });
  const scored = scoreRun({
    workloads, candidates: ["lasso", "erpc"], records: [record("lasso", 1600), record("erpc", 1600.3)], references: { [key]: { agreed: true, sha: "a" } },
    lines: [{ t: 101, tag: "lasso", items: [{ key }] }, { t: 101, tag: "erpc", items: [{ key }] }], measureStartMs: 0, measureEndMs: 5000, plannedRounds: 1, counters: null,
    facts: { upstreams: [{ slug: "a", eligible: true }, { slug: "b", eligible: true }] },
  });
  const outcome = (c) => scored.actions.find((a) => a.candidate === c).outcome;
  assert.equal(outcome("lasso"), "useful", "exactly at the deadline is useful");
  assert.equal(outcome("erpc"), "late", "0.3 ms past the deadline is late even though it rounds to 1500");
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
  const facts = { upstreams: [{ slug: "a", eligible: true }, { slug: "b", eligible: true }] };
  const score = () => scoreRun({ workloads, candidates: ["lasso", "erpc"], records, references, lines: dispatches, measureStartMs: 0, measureEndMs: 1000, plannedRounds: 5, counters: null, facts });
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

test("the window limiter lets a run-3-like series through untouched and delays only past the cap", () => {
  // Two requests per action every 400 ms, a third every 1.2 s, then one busy second of nine.
  const series = [];
  for (let k = 0; k < 60; k++) {
    series.push({ at: k * 400, n: 1 }, { at: k * 400 + 3, n: 1 });
    if (k % 3 === 0) series.push({ at: k * 400 + 120, n: 1 });
  }
  for (let i = 0; i < 9; i++) series.push({ at: 30_000 + i * 10, n: 1 });
  assert.equal(peakPerSecond(series), 9);
  assert.ok(replayWindow(series, 10).every((w) => w === 0), "nothing waits under a cap of 10");
  const over = [...series, { at: 30_090, n: 1 }, { at: 30_100, n: 1 }, { at: 30_110, n: 1 }];
  const waits = replayWindow(over, 10);
  assert.deepEqual(waits.slice(-3), [0, 900, 900], "the 11th and 12th in one second wait for the window to slide");
  assert.ok(waits.slice(0, -2).every((w) => w === 0));
  assert.equal(peakPerSecond(over.map((e, i) => ({ at: e.at + waits[i], n: e.n }))), 10);
  // A batch counts per element.
  assert.deepEqual(replayWindow([{ at: 0, n: 6 }, { at: 1, n: 5 }, { at: 2, n: 4 }], 10), [0, 999, 998]);
  // A batch larger than the cap goes out alone into an empty window, and the next request waits it out.
  assert.deepEqual(replayWindow([{ at: 0, n: 5 }, { at: 10, n: 1 }], 2), [0, 990]);
  assert.deepEqual(replayWindow([{ at: 0, n: 1 }, { at: 10, n: 5 }, { at: 20, n: 1 }], 2), [0, 990, 1980]);
});

test("paced comes from the limiter's decision, never from elapsed time", async () => {
  // A busy host: every clock read is 5 ms after the last.
  let now = 0;
  const limiter = new WindowLimiter(1000, () => (now += 5));
  for (let i = 0; i < 50; i++) assert.equal((await limiter.take(1)).waited, false);
  const tight = new WindowLimiter(2, () => performance.now());
  const takes = await Promise.all([tight.take(1), tight.take(1), tight.take(1)]);
  assert.deepEqual(takes.map((t) => t.waited), [false, false, true]);
  assert.ok(takes[2].at - takes[0].at >= 999);
  await tight.close();
  const afterClose = await tight.take(1);
  assert.deepEqual([afterClose.waited, afterClose.dropped], [false, true], "a request after close is dropped, not paced");
});

test("the proxy marks paced from the limiter's decision, not from the time a request took", async () => {
  const dir = scratch();
  // A busy host: every clock read is 5 ms after the last, so each request spends time in the proxy.
  let now = 0;
  const mock = await startMockUpstream({ latencyMs: 1 });
  const recorder = new Recorder({ logFile: path.join(dir, "calls.ndjson"), throttleFile: path.join(dir, "throttles.ndjson"), maxDispatches: 100, clock: () => (now += 5), ceilings: { up: { perSecond: 1000 } } });
  const url = await recorder.listen("lasso", "up", mock.url);
  for (let id = 0; id < 5; id++) await fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id, method: "eth_chainId", params: [] }) }).then((r) => r.json());
  await recorder.close();
  await mock.close();
  const calls = fs.readFileSync(path.join(dir, "calls.ndjson"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
  assert.equal(calls.length, 5);
  assert.ok(calls.every((c) => c.sentAt - c.t >= 1), "each request took at least 1 ms to be granted");
  assert.ok(calls.every((c) => c.paced === undefined && c.queuedMs === undefined), JSON.stringify(calls));
  assert.equal(recorder.rateReport().up.pacedRequests, 0);
});

test("the proxy limits every kind of call to an upstream under its ceiling and drops none", async () => {
  const dir = scratch();
  const t0 = performance.now();
  const clock = () => performance.now() - t0;
  const mock = await startMockUpstream({ latencyMs: 1 });
  const recorder = new Recorder({ logFile: path.join(dir, "calls.ndjson"), throttleFile: path.join(dir, "throttles.ndjson"), maxDispatches: 1000, clock, ceilings: { up: { perSecond: 10 } } });
  const urls = {};
  for (const tag of ["eligibility", "reference", "lasso", "viem"]) urls[tag] = await recorder.listen(tag, "up", mock.url);
  const post = (tag, body) => fetch(urls[tag], { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) }).then((r) => r.json());
  const one = (method, params = []) => ({ jsonrpc: "2.0", id: 1, method, params });
  const read = one("eth_getBalance", ["0x" + "11".repeat(20), "0x10"]);
  // The batch goes first and alone, so exactly 4 single requests fill the rest of the first window.
  const batch = await post("lasso", Array.from({ length: 6 }, (_, i) => ({ ...read, id: i })));
  const sends = [
    ...Array.from({ length: 4 }, () => post("eligibility", one("eth_chainId"))),
    ...Array.from({ length: 8 }, () => post("reference", read)),
    ...Array.from({ length: 8 }, () => post("lasso", read)),
    ...Array.from({ length: 6 }, () => post("viem", one("net_listening"))),
  ];
  const answers = [batch, ...(await Promise.all(sends))];
  await recorder.close();
  await mock.close();
  assert.ok(answers.every((a) => (Array.isArray(a) ? a.every((x) => "result" in x) : "result" in a)), "every call was answered");
  const calls = fs.readFileSync(path.join(dir, "calls.ndjson"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
  assert.equal(calls.filter(forwarded).length, answers.length);
  const elements = (cs) => cs.reduce((n, c) => n + c.items.length, 0);
  assert.equal(elements(calls), 32);
  assert.ok(peakPerSecond(calls.map((c) => ({ at: c.sentAt, n: c.items.length }))) <= 10);
  assert.ok(calls.some((c) => c.paced && c.queuedMs > 0), "waits are recorded");
  assert.equal(elements(calls.filter((c) => !c.paced)), 10, "only requests the limiter held are marked paced");
  assert.ok(calls.filter((c) => !c.paced).every((c) => c.queuedMs === undefined));
  const report = recorder.rateReport().up;
  assert.ok(report.maxObservedPerSecond <= 10 && report.pacedRequests > 0, JSON.stringify(report));
  // 32 elements at 10 per window need four windows.
  assert.ok(Math.max(...calls.map((c) => c.sentAt)) >= 2900);
});

test("a request its client abandons in the limiter queue gives up its place in the window", async () => {
  const dir = scratch();
  const t0 = performance.now();
  const clock = () => performance.now() - t0;
  const mock = await startMockUpstream({ latencyMs: 1 });
  const recorder = new Recorder({ logFile: path.join(dir, "calls.ndjson"), throttleFile: path.join(dir, "throttles.ndjson"), maxDispatches: 100, clock, ceilings: { up: { perSecond: 1 } } });
  const url = await recorder.listen("lasso", "up", mock.url);
  const post = (id, signal) => fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id, method: "eth_chainId", params: [] }), signal }).then((r) => r.json());
  const settle = (ms) => new Promise((r) => setTimeout(r, ms));
  const first = post(1);
  await settle(30);
  const giveUp = new AbortController();
  const abandoned = post(2, giveUp.signal).catch(() => "gave up");
  await settle(30);
  const third = post(3);
  await settle(100);
  giveUp.abort();
  const answers = await Promise.all([first, abandoned, third]);
  await recorder.close();
  await mock.close();
  assert.equal(answers[1], "gave up");
  assert.ok("result" in answers[0] && "result" in answers[2]);
  const calls = fs.readFileSync(path.join(dir, "calls.ndjson"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
  const sent = calls.filter(forwarded);
  assert.equal(sent.length, 2);
  const gaveUp = calls.find((c) => c.abandoned);
  assert.ok(gaveUp?.paced && gaveUp.queuedMs > 0, "the abandoned request is logged as paced, so the delay gap sees it");
  // The third request takes the slot the abandoned one would have used: one window, not two.
  assert.ok(sent[1].sentAt - sent[0].sentAt < 1500, JSON.stringify(sent));
  assert.ok(peakPerSecond(sent.map((c) => ({ at: c.sentAt, n: c.items.length }))) <= 1);
});

test("closing the recorder drops queued requests without waiting out the window", async () => {
  const dir = scratch();
  const t0 = performance.now();
  const clock = () => performance.now() - t0;
  const unhandled = [];
  const onUnhandled = (e) => unhandled.push(e);
  process.on("unhandledRejection", onUnhandled);
  const mock = await startMockUpstream({ latencyMs: 1 });
  const recorder = new Recorder({ logFile: path.join(dir, "calls.ndjson"), throttleFile: path.join(dir, "throttles.ndjson"), maxDispatches: 100, clock, ceilings: { up: { perSecond: 1 } } });
  const url = await recorder.listen("lasso", "up", mock.url);
  const post = (id) => fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id, method: "eth_chainId", params: [] }) }).then((r) => r.json(), () => "closed");
  const answers = [post(1), post(2), post(3)];
  await new Promise((r) => setTimeout(r, 100));
  const closing = recorder.close();
  const settled = await Promise.all(answers);
  await closing;
  await new Promise((r) => setTimeout(r, 1200));
  process.off("unhandledRejection", onUnhandled);
  await mock.close();
  assert.deepEqual(unhandled, []);
  const calls = fs.readFileSync(path.join(dir, "calls.ndjson"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
  assert.equal(calls.filter(forwarded).length, 1);
  assert.equal(calls.filter((c) => c.closed && c.paced).length, 2, JSON.stringify(calls));
  assert.equal(settled.filter((a) => a !== "closed" && "result" in a).length, 1);
  assert.ok(clock() < 3000, "close does not wait out the window");
});

test("closing the recorder with requests in flight upstream logs every one it counted, as cancelled", async () => {
  const unhandled = [];
  const onUnhandled = (e) => unhandled.push(e);
  process.on("unhandledRejection", onUnhandled);
  // The upstream answers long after close cancels, so every counted request is still upstream then.
  const mock = await startMockUpstream({ latencyMs: 3000 });
  let open = null;
  try {
    // drainMs 0 exercises the shutdown fallback that writes lines for handlers still running.
    for (const drainMs of [undefined, 0]) {
      for (let i = 0; i < 20; i++) {
        const dir = scratch();
        const t0 = performance.now();
        const recorder = new Recorder({ logFile: path.join(dir, "calls.ndjson"), throttleFile: path.join(dir, "throttles.ndjson"), maxDispatches: 100, clock: () => performance.now() - t0, ceilings: { up: { perSecond: 100 } } });
        open = recorder;
        const url = await recorder.listen("viem", "up", mock.url);
        const answers = [1, 2, 3, 4, 5].map((id) => fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id, method: "eth_chainId", params: [] }) }).then((r) => r.json(), () => "closed"));
        for (let waited = 0; (recorder.counts.viem ?? 0) < answers.length && waited < 2000; waited += 5) await new Promise((r) => setTimeout(r, 5));
        assert.equal(recorder.counts.viem, answers.length, "every request is upstream when close begins");
        open = null;
        await recorder.close(drainMs === undefined ? undefined : { drainMs });
        assert.deepEqual(await Promise.all(answers), answers.map(() => "closed"));
        const calls = fs.readFileSync(path.join(dir, "calls.ndjson"), "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
        assert.equal(calls.filter(forwarded).length, recorder.counts.viem, `drainMs ${drainMs}, run ${i}: ${JSON.stringify(calls)}`);
        assert.ok(calls.every((c) => c.cancelled === true), JSON.stringify(calls));
      }
    }
    await new Promise((r) => setTimeout(r, 500));
  } finally {
    await open?.close();
    process.off("unhandledRejection", onUnhandled);
    await mock.close();
  }
  assert.deepEqual(unhandled, [], "closing with requests in flight throws nothing");
});

test("a client that drops in the middle of its body does not end the run", async () => {
  const unhandled = [];
  const onUnhandled = (e) => unhandled.push(e);
  process.on("unhandledRejection", onUnhandled);
  const mock = await startMockUpstream({ latencyMs: 1 });
  const dir = scratch();
  const recorder = new Recorder({ logFile: path.join(dir, "calls.ndjson"), throttleFile: path.join(dir, "throttles.ndjson"), maxDispatches: 100, clock: () => performance.now(), ceilings: { up: { perSecond: 100 } } });
  try {
    const url = new URL(await recorder.listen("viem", "up", mock.url));
    await new Promise((resolve) => {
      const socket = net.connect(Number(url.port), url.hostname, () => {
        socket.write("POST / HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: 100\r\n\r\n{\"jsonrpc\"");
        setTimeout(() => { socket.destroy(); resolve(); }, 50);
      });
    });
    await new Promise((r) => setTimeout(r, 200));
    const answer = await fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_chainId", params: [] }) }).then((r) => r.json());
    assert.equal(answer.result, "0x1");
    assert.equal(recorder.counts.viem, 1);
  } finally {
    await recorder.close();
    process.off("unhandledRejection", onUnhandled);
    await mock.close();
  }
  assert.deepEqual(unhandled, [], "a dropped client throws nothing");
});

test("a limiter delay on an action that was late, wrong or an error voids its workload, live and on rescore", () => {
  const holder = "0x" + "11".repeat(20);
  const workloads = [{ id: "w", label: "w", source: "s", deadlineMs: 1000, actions: [[[{ method: "eth_getBalance", params: [holder, "{block}"] }]]] }];
  const candidates = ["lasso", "erpc"];
  // late: erpc is late in round 8 after a limiter wait. useful: Lasso waits in round 8 and is still
  // useful. abandoned: erpc gives up on every request while it waits in the limiter, so its actions
  // error and the proxy forwards none of them. unverifiable: erpc waits in round 8, whose upstreams disagree.
  // outside: erpc is late in round 8 and a paced retry of the same key arrives after that action ended.
  // wrong: erpc answers wrongly in round 8 after a limiter wait.
  const pacedIn = { late: "erpc", useful: "lasso", unverifiable: "erpc", wrong: "erpc" };
  const build = (scenario) => {
    const records = [], references = {}, lines = [];
    for (let round = 1; round <= 8; round++) {
      const block = "0x" + (100 + round).toString(16);
      const key = requestKey("eth_getBalance", [holder, block]);
      references[key] = scenario === "unverifiable" && round === 8 ? { key, agreed: false } : { key, agreed: true, sha: "a" };
      for (const candidate of candidates) {
        const schedAt = round * 10_000;
        const abandoned = scenario === "abandoned" && candidate === "erpc";
        const late = (scenario === "late" || scenario === "outside") && candidate === "erpc" && round === 8;
        const doneAt = schedAt + (abandoned ? 2000 : late ? 1500 : 100);
        const wrong = scenario === "wrong" && candidate === "erpc" && round === 8;
        const answer = abandoned ? { sha: null, error: "router timed out" } : { sha: wrong ? "b" : "a", error: null };
        records.push({ round, block, workload: "w", action: 0, candidate, sent: true, scheduledMs: schedAt, schedAt, doneAt, latencyMs: Math.round(doneAt - schedAt), requests: [{ method: "eth_getBalance", key, ...answer, sentAt: schedAt, doneAt }] });
        const paced = abandoned ? { paced: true, queuedMs: 1900 } : round === 8 && pacedIn[scenario] === candidate ? { paced: true, queuedMs: 640.5 } : {};
        const fate = abandoned ? { abandoned: true } : { batch: false, status: 200 };
        lines.push({ t: schedAt, sentAt: schedAt + (paced.queuedMs ?? 0), ...paced, tag: candidate, up: "a", items: [{ method: "eth_getBalance", key }], ...fate });
        if (late && scenario === "outside") lines.push({ t: schedAt + 5000, sentAt: schedAt + 5640.5, paced: true, queuedMs: 640.5, tag: candidate, up: "a", items: [{ method: "eth_getBalance", key }], batch: false, status: 200 });
      }
    }
    return { records, references, lines };
  };
  const facts = { upstreams: [{ slug: "a", eligible: true }, { slug: "b", eligible: true }], heldRequests: {}, blockedMethods: {} };
  const live = (scenario) => scoreRun({ workloads, candidates, ...build(scenario), measureStartMs: 0, measureEndMs: 100_000, plannedRounds: 8, counters: null, facts });
  const rescore = (scenario) => {
    const { records, references, lines } = build(scenario);
    const dir = scratch();
    fs.mkdirSync(path.join(dir, "frozen"));
    const ndjson = (rows) => rows.map((r) => JSON.stringify(r) + "\n").join("");
    fs.writeFileSync(path.join(dir, "provenance.json"), JSON.stringify({ measureStartMs: 0, measureEndMs: 100_000, upstreams: facts.upstreams, heldRequests: {}, blockedMethods: {} }));
    fs.writeFileSync(path.join(dir, "summary.json"), JSON.stringify({ candidates: candidates.map((id) => ({ id })), rounds: { planned: 8 } }));
    fs.writeFileSync(path.join(dir, "frozen/workloads.json"), JSON.stringify(workloads));
    fs.writeFileSync(path.join(dir, "calls.ndjson"), ndjson(lines));
    fs.writeFileSync(path.join(dir, "references.ndjson"), ndjson(Object.values(references)));
    fs.writeFileSync(path.join(dir, "requests.ndjson"), ndjson(records));
    return scoreRun(loadRun(dir));
  };
  const row = (scored, c) => scored.workloads[0].results.find((r) => r.candidate === c);
  const counts = (scored, c) => [row(scored, c).limiterDelayed, row(scored, c).limiterDelayedNotUseful, row(scored, c).limiterMaxWaitMs];
  for (const score of [live, rescore]) {
    const late = score("late");
    assert.equal(late.workloads[0].verdict, "inconclusive");
    assert.match(late.workloads[0].reason, /rate limiter delayed actions that were not useful \(erpc 1, longest wait on those 640.5 ms\)/);
    assert.deepEqual(counts(late, "erpc"), [1, 1, 640.5]);
    assert.deepEqual(counts(late, "lasso"), [0, 0, 0]);

    const wrong = score("wrong");
    assert.equal(wrong.actions.find((a) => a.candidate === "erpc" && a.round === 8).outcome, "wrong");
    assert.match(wrong.workloads[0].reason, /rate limiter delayed actions that were not useful \(erpc 1, longest wait on those 640.5 ms\)/);
    assert.deepEqual(counts(wrong, "erpc"), [1, 1, 640.5]);

    const useful = score("useful");
    assert.doesNotMatch(useful.workloads[0].reason, /rate limiter/);
    assert.deepEqual(counts(useful, "lasso"), [1, 0, 640.5]);

    const abandoned = score("abandoned");
    assert.equal(abandoned.workloads[0].comparisons.erpc.significant, true, "without the limiter gap this would be a win");
    assert.equal(abandoned.workloads[0].verdict, "inconclusive");
    assert.match(abandoned.workloads[0].reason, /rate limiter delayed actions that were not useful \(erpc 8, longest wait on those 1900 ms\)/);
    assert.deepEqual(counts(abandoned, "erpc"), [8, 8, 1900]);
    assert.equal(row(abandoned, "erpc").errors, 8);
    assert.equal(row(abandoned, "erpc").calls, 0, "abandoned requests are not counted as calls");
    assert.ok(abandoned.crossCheck.erpc.ok);

    const outside = score("outside");
    assert.doesNotMatch(outside.workloads[0].reason, /rate limiter/, "a wait outside the action's span is not charged to it");
    assert.deepEqual(counts(outside, "erpc"), [0, 0, 0]);

    const unverifiable = score("unverifiable");
    assert.doesNotMatch(unverifiable.workloads[0].reason, /rate limiter/);
    assert.deepEqual(counts(unverifiable, "erpc"), [1, 0, 640.5]);
  }
  for (const scenario of ["late", "wrong", "useful", "abandoned", "outside", "unverifiable"]) assert.deepEqual(rescore(scenario).workloads, live(scenario).workloads, scenario);
});

test("daily rows and verdicts are what the per-workload scoring at 612adc34a produced", () => {
  // The per-workload block of scoreRun as it stood at 612adc34a, verbatim, fed the same scored
  // actions, breakdown and gaps.
  const before = (scored, { workloads, candidates, facts }) => {
    const load = facts.host?.loadAverage;
    const hostNote = load ? `host load average (1, 5, 15 min) ${load.start.join(", ")} at start and ${load.end.join(", ")} at end on ${facts.host.cpus} cores` : "";
    return workloads.map((w) => {
      const actionsByCandidate = Object.fromEntries(candidates.map((c) => [c, scored.actions.filter((a) => a.workload === w.id && a.candidate === c)]));
      const limiter = Object.fromEntries(candidates.map((c) => [c, limiterDelayCounts(actionsByCandidate[c])]));
      const rows = candidates.map((c) => {
        const t = tally(actionsByCandidate[c]);
        const b = scored.breakdown[c].perWorkload[w.id];
        return {
          candidate: c, total: t.total, useful: t.useful, late: t.late, wrong: t.wrong, errors: t.errors, p50Ms: t.p50Ms, p95Ms: t.p95Ms,
          calls: b.request + b.retry + b.hedge + b.probe,
          scheduled: t.scheduled, verified: t.total, neverSent: t.neverSent, unverifiable: t.unverifiable, attempts: t.attempts,
          usefulByRound: t.usefulByRound, usefulRoundSd: t.usefulRoundSd, ...limiter[c], callsBreakdown: b,
        };
      });
      const v = verdict(rows, actionsByCandidate, [...scored.gaps, ...limiterGaps(limiter)], undefined, hostNote);
      return { id: w.id, label: w.label, source: w.source, deadlineMs: w.deadlineMs, verdict: v.verdict, reason: v.reason, winners: v.winners, fixUrl: null, comparisons: v.comparisons, results: rows };
    });
  };
  const holder = (n) => "0x" + String(n).repeat(40);
  const workloads = [
    { id: "wallet", label: "wallet", source: "s", deadlineMs: 300, actions: [[[{ method: "eth_getBalance", params: [holder(1), "{block}"] }]], [[{ method: "eth_getBalance", params: [holder(2), "{block}"] }]]] },
    { id: "dex", label: "dex", source: "s", deadlineMs: 800, actions: [[[{ method: "eth_getBalance", params: [holder(3), "{block}"] }], [{ method: "eth_getBalance", params: [holder(4), "{block}"] }]]] },
  ];
  const candidates = ["lasso", "erpc", "viem", "direct-a"];
  const records = [], references = {}, lines = [];
  for (let round = 1; round <= 10; round++) {
    const block = "0x" + (200 + round).toString(16);
    let slot = 0;
    for (const w of workloads) for (const [action, stages] of w.actions.entries()) {
      const keys = stages.flat().map((r) => requestKey(r.method, [r.params[0], block]));
      for (const k of keys) references[k] = round === 4 && w.id === "dex" ? { key: k, agreed: false } : { key: k, agreed: true, sha: "a" };
      for (const [ci, candidate] of candidates.entries()) {
        const schedAt = round * 10_000 + slot++ * 50;
        if (round === 10 && ci === 3) { records.push({ round, block, workload: w.id, action, candidate, scheduledMs: schedAt, sent: false }); continue; }
        const slow = (round + ci) % 5 === 0 ? 900 : 0;
        const wrong = candidate === "viem" && round % 3 === 0;
        const error = candidate === "direct-a" && round % 4 === 0;
        const latency = 40 + 17 * ci + round + slow;
        const requests = keys.map((key, i) => ({ method: "eth_getBalance", key, sentAt: schedAt + i * 5, doneAt: schedAt + latency, sha: error ? null : wrong ? "b" : "a", error: error ? "boom" : null }));
        records.push({ round, block, workload: w.id, action, candidate, sent: true, scheduledMs: schedAt, schedAt, doneAt: schedAt + latency, latencyMs: latency, requests });
        for (const q of requests) {
          const paced = ci === 1 && round % 2 === 0 ? { paced: true, queuedMs: 120.5 } : {};
          lines.push({ t: q.sentAt, sentAt: q.sentAt + (paced.queuedMs ?? 0), ...paced, tag: candidate, up: "a", items: [{ method: q.method, key: q.key }], batch: false, status: 200 });
          if (candidate === "erpc" && round % 3 === 1) lines.push({ t: q.sentAt + 2, sentAt: q.sentAt + 2, tag: candidate, up: "b", items: [{ method: q.method, key: q.key }], batch: false, status: 200 });
        }
        if (round % 2) lines.push({ t: schedAt + 1, sentAt: schedAt + 1, tag: candidate, up: "a", items: [{ method: "eth_blockNumber", key: requestKey("eth_blockNumber", []) }], batch: false, status: 200 });
      }
    }
  }
  const facts = { stopReason: null, upstreams: [{ slug: "a", eligible: true }, { slug: "b", eligible: true }], heldRequests: {}, blockedMethods: {}, pilot: false, host: { cpus: 8, loadAverage: { start: [1.2, 1, 0.9], end: [2.1, 1.4, 1] } } };
  const input = { workloads, candidates, records, references, lines, measureStartMs: 5000, measureEndMs: 120_000, plannedRounds: 11, counters: null, facts };
  const scored = scoreRun(input);
  assert.deepEqual(scored.workloads, before(scored, input));
  assert.ok(scored.workloads.some((w) => w.results.some((r) => r.limiterDelayed > 0 && r.wrong + r.late + r.errors > 0)), "the fixture exercises limiter, wrong, late and error rows");
  assert.ok(scored.workloads.every((w) => w.results.every((r) => r.neverSent > 0)), "and never-sent actions");
});

test("a candidate's config string depends only on its settings, never on ports, proxy addresses or run directories", () => {
  const ups = ["publicnode", "blockpi"];
  const candidates = ["lasso", "erpc", "viem", "direct-publicnode", "direct-blockpi"];
  const strings = (files) => Object.fromEntries(candidates.map((c) => [c, configString(c, files)]));
  const a = frozenConfigs(candidates, ups), b = frozenConfigs(candidates, ups);
  assert.deepEqual(strings(a), strings(b));
  // Two runs on different ports and proxy addresses start from different files...
  const proxied = (base) => Object.fromEntries(["lasso", "erpc"].map((tag, i) => [tag, Object.fromEntries(ups.map((u, j) => [u, `http://127.0.0.1:${base + 10 * i + j}`]))]));
  const run1 = runConfigs(a, { proxied: proxied(41000), ports: { erpc: 4100, lassoClosed: 4101 } });
  const run2 = runConfigs(b, { proxied: proxied(52000), ports: { erpc: 5200, lassoClosed: 5201 } });
  for (const name of ["lasso-trial.yml", "lasso-public.yml", "erpc.yaml"]) {
    assert.notEqual(run1[name], run2[name], name);
    assert.doesNotMatch(run1[name], /\{\{/, `${name} has every placeholder filled`);
  }
  assert.match(run1["erpc.yaml"], /httpPortV4: 4100\n/);
  assert.match(run1["lasso-trial.yml"], /url: "http:\/\/127\.0\.0\.1:41000"/);
  // ...yet hash to the same strings, in the settled format.
  const sha = (text) => crypto.createHash("sha256").update(text).digest("hex");
  assert.deepEqual(strings(a), {
    lasso: `lasso-trial.yml sha256:${sha(a["lasso-trial.yml"])}, lasso-public.yml sha256:${sha(a["lasso-public.yml"])}`,
    erpc: `erpc.yaml sha256:${sha(a["erpc.yaml"])}`, viem: `viem.json sha256:${sha(a["viem.json"])}`,
    "direct-publicnode": "client posts straight to https://ethereum-rpc.publicnode.com",
    "direct-blockpi": "client posts straight to https://ethereum.public.blockpi.network/v1/rpc/public",
  });
  for (const c of Object.keys(CONFIG_FILES)) assert.match(strings(a)[c], /^([a-z0-9][a-z0-9._-]* sha256:[0-9a-f]{64})(, [a-z0-9][a-z0-9._-]* sha256:[0-9a-f]{64})*$/);
  for (const f of Object.values(a)) assert.doesNotMatch(f, /127\.0\.0\.1:\d|localhost|\/Users\/|\/home\/|\/tmp\//);
  // A real setting changes the string: the upstream order changes every router's, and dropping an
  // upstream changes them again.
  const reordered = strings(frozenConfigs(candidates, ["blockpi", "publicnode"]));
  const fewer = strings(frozenConfigs(candidates, ["publicnode"]));
  for (const c of ["lasso", "erpc", "viem"]) {
    assert.notEqual(reordered[c], strings(a)[c], c);
    assert.notEqual(fewer[c], strings(a)[c], c);
  }
  assert.equal(reordered["direct-publicnode"], strings(a)["direct-publicnode"]);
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
  assert.match(r.stdout, /run directory <run>\n/, "a run directory outside the repository stays redacted");
  assert.ok(!r.stdout.includes(out));
  assert.equal(fs.existsSync(target), false);
  const summary = JSON.parse(fs.readFileSync(path.join(out, "summary.json"), "utf8"));
  assert.deepEqual(validateSummary(summary), []);
  assert.equal(summary.kind, "mock");
  assert.equal(summary.region, "unspecified");
  assert.equal(summary.scoringVersion, 3);
  assert.ok(summary.host.cpus > 0 && summary.host.loadAverage.start.length === 3);
  const rec = JSON.parse(fs.readFileSync(path.join(out, "requests.ndjson"), "utf8").split("\n")[0]);
  // A timer can wake up to 1 ms early, so a read may start just before its scheduled time; latency still counts from schedAt.
  assert.ok(rec.schedAt > 0 && rec.doneAt > rec.schedAt && rec.requests.every((q) => q.sentAt > rec.schedAt - 2 && q.doneAt >= q.sentAt), JSON.stringify(rec));
  assert.ok(summary.workloads.every((w) => w.verdict === "inconclusive" && w.winners.length === 0));
  for (const f of ["calls.ndjson", "requests.ndjson", "references.ndjson", "outcomes.ndjson", "warmup.ndjson", "provenance.json", "frozen/SHA256SUMS"]) assert.ok(fs.existsSync(path.join(out, f)), f);
  const provenanceText = fs.readFileSync(path.join(out, "provenance.json"), "utf8");
  const provenance = JSON.parse(provenanceText);
  assert.ok(Object.values(provenance.crossCheck).every((c) => c.ok));
  assert.ok(provenance.measureStartMs < provenance.measureEndMs);
  assert.ok(!provenanceText.includes(out), "absolute run paths are stripped");
  for (const u of ["mock1", "mock2"]) {
    const c = summary.rateCeilings[u];
    assert.ok(c.maxObservedPerSecond > 0 && c.maxObservedPerSecond <= c.perSecond, JSON.stringify(c));
  }
  const blocks = fs.readFileSync(path.join(out, "requests.ndjson"), "utf8").trim().split("\n").map((l) => JSON.parse(l).block);
  const warm = JSON.parse(fs.readFileSync(path.join(out, "warmup.ndjson"), "utf8").split("\n")[0]).block;
  assert.equal(new Set([warm, ...blocks]).size, 3, "the warm-up and each round use their own block");
});

test("a pilot is marked and never writes to ROUTING_PROOF_OUTPUT", () => {
  const results = path.join(REPO, "scripts/trial/results");
  fs.mkdirSync(results, { recursive: true });
  const dir = fs.mkdtempSync(path.join(results, "live-test-"));
  scratchDirs.push(dir);
  const out = path.join(dir, "run");
  const r = run(["--mock", "--pilot", "--rounds", "1", "--gap-ms", "5", "--out", out]);
  assert.equal(r.status, 0, r.stderr);
  assert.ok(r.stdout.includes(`run directory ${path.relative(REPO, out)}\n`), "a run directory inside the repository is shown relative to its root");
  assert.ok(r.stdout.includes(`summary ${path.relative(REPO, path.join(out, "summary.json"))}\n`), "the summary path inside the repository is shown relative to its root");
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

test("a hold file at start exits 3 without sending", () => {
  const dir = scratch();
  const hold = path.join(dir, "hold");
  fs.writeFileSync(hold, "");
  // Each case also names a missing Lasso archive, so a regression fails before any upstream call.
  for (const mode of [["--mock"], []]) {
    const r = run([...mode, "--rounds", "2", "--out", path.join(dir, "run")], { LIVE_HOLD_FILE: `${path.join(dir, "absent")}:${hold}`, LASSO_ARCHIVE: missingArchive() });
    assert.equal(r.status, 3, r.stderr);
    assert.match(r.stderr, /hold file .* exists, so nothing was sent/);
    assert.equal(fs.existsSync(path.join(dir, "run")), false);
  }
});

test("a hold file that appears mid-run stops sending and exits 3 with an early-stop summary", async () => {
  const dir = scratch();
  const hold = path.join(dir, "hold");
  const out = path.join(dir, "run");
  const child = spawn(process.execPath, [LIVE, "--mock", "--rounds", "8", "--gap-ms", "20", "--out", out], { env: { ...process.env, LIVE_HOLD_FILE: hold } });
  let stdout = "";
  child.stdout.on("data", (b) => {
    stdout += b;
    if (stdout.includes("round 1/8") && !fs.existsSync(hold)) fs.writeFileSync(hold, "");
  });
  const status = await new Promise((resolve) => child.on("exit", resolve));
  assert.equal(status, 3, stdout);
  const summary = JSON.parse(fs.readFileSync(path.join(out, "summary.json"), "utf8"));
  assert.deepEqual(validateSummary(summary), []);
  assert.equal(summary.earlyStop, true);
  assert.match(summary.stopReason, /hold file .* appeared/);
  assert.ok(summary.rounds.completed < 8);
  assert.ok(summary.workloads.every((w) => w.verdict === "inconclusive" && w.winners.length === 0));
  const { holdSeenMs } = JSON.parse(fs.readFileSync(path.join(out, "provenance.json"), "utf8"));
  assert.ok(Number.isFinite(holdSeenMs));
  const calls = fs.readFileSync(path.join(out, "calls.ndjson"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
  assert.ok(calls.filter(forwarded).every((c) => c.sentAt <= holdSeenMs), "nothing was forwarded after the hold file was seen");
});

test("held requests and blocked methods make the same gaps live and on rescore", () => {
  const out = path.join(scratch(), "run");
  const r = run(["--mock", "--upstreams", "mock1,limited2", "--rounds", "2", "--gap-ms", "5", "--out", out]);
  assert.equal(r.status, 0, r.stderr);
  const live = JSON.parse(fs.readFileSync(path.join(out, "summary.json"), "utf8"));
  assert.ok(Object.values(live.heldRequests).some((n) => n > 0), JSON.stringify(live.heldRequests));
  assert.ok(live.workloads.every((w) => /were held after it asked to slow down/.test(w.reason)));
  const provenanceFile = path.join(out, "provenance.json");
  const provenance = JSON.parse(fs.readFileSync(provenanceFile, "utf8"));
  provenance.blockedMethods = { eth_sendRawTransaction: 1 };
  fs.writeFileSync(provenanceFile, JSON.stringify(provenance));
  const re = spawnSync(process.execPath, [RESCORE, out], { encoding: "utf8" });
  assert.equal(re.status, 0, re.stderr);
  const rescored = JSON.parse(fs.readFileSync(path.join(out, "summary.rescored-v3.json"), "utf8"));
  for (const w of rescored.workloads) {
    assert.equal(w.verdict, "inconclusive");
    assert.match(w.reason, /were held after it asked to slow down/);
    assert.match(w.reason, /methods outside the read-only list: eth_sendRawTransaction/);
  }
});

test("the proxy blocks methods outside the read-only list and counts them", async () => {
  const dir = scratch();
  const mock = await startMockUpstream({ latencyMs: 1 });
  const recorder = new Recorder({ logFile: path.join(dir, "calls.ndjson"), throttleFile: path.join(dir, "throttles.ndjson"), maxDispatches: 10, clock: () => performance.now(), ceilings: { up: { perSecond: 100 } } });
  const url = await recorder.listen("lasso", "up", mock.url);
  const res = await fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_sendRawTransaction", params: ["0x00"] }) });
  assert.equal(res.status, 403);
  assert.equal(recorder.total, 0);
  await recorder.close();
  await mock.close();
  assert.deepEqual(recorder.blocked, { eth_sendRawTransaction: 1 });
  assert.match(runGaps({ upstreams: [], blockedMethods: recorder.blocked }).join("; "), /eth_sendRawTransaction/);
});

test("execution failures exit nonzero and bad arguments exit 2", () => {
  const failed = run(["--mock", "--candidates", "lasso", "--rounds", "1", "--out", path.join(scratch(), "run")], { LASSO_ARCHIVE: missingArchive() });
  assert.equal(failed.status, 1);
  assert.match(failed.stderr, /Lasso archive not found/);
  const all = run(["--mock", "--candidates", "all", "--rounds", "1", "--out", path.join(scratch(), "run")], { LASSO_ARCHIVE: missingArchive() });
  assert.equal(all.status, 1, "--candidates all includes Lasso");
  assert.match(all.stderr, /Lasso archive not found/);
  assert.equal(run(["--mock", "--candidates", "all,lasso", "--out", scratch()]).status, 2);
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
  const r = run(["--mock", "--candidates", "all", "--rounds", "1", "--gap-ms", "20", "--out", out]);
  assert.equal(r.status, 0, r.stderr + r.stdout);
  const provenance = JSON.parse(fs.readFileSync(path.join(out, "provenance.json"), "utf8"));
  assert.ok(provenance.listeners.length >= 3 && provenance.listeners.every((l) => l.loopback), JSON.stringify(provenance.listeners));
  assert.match(provenance.lasso.bind.diff, /^\+ +http: \[ip: \{127, 0, 0, 1\}/m);
  assert.ok(Object.values(provenance.crossCheck).every((c) => c.ok), JSON.stringify(provenance.crossCheck));
  assert.ok(Object.values(provenance.bypass).every((b) => b.ok), JSON.stringify(provenance.bypass));
  assert.equal(fs.existsSync(path.join(out, "release")), false);
});
