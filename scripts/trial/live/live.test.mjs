import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { actionOutcome, callBreakdown, compare, requestOutcome, tally, validateSummary, verdict, apportion } from "./score.mjs";
import { aggregate3, encode, requestKey } from "./apps.mjs";

const LIVE = path.join(path.dirname(fileURLToPath(import.meta.url)), "../live.mjs");
const scratch = () => fs.mkdtempSync(path.join(os.tmpdir(), "live-trial-"));
const run = (args, env = {}) => spawnSync(process.execPath, [LIVE, ...args], { encoding: "utf8", env: { ...process.env, ...env }, timeout: 60_000 });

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
  assert.equal(requestOutcome({ sha: "a" }, { agreed: false }), "unverifiable");
  assert.equal(requestOutcome({ sha: "b" }, { agreed: true, sha: "a" }), "wrong");
  assert.equal(actionOutcome(["correct", "wrong", "error"], 10, 100), "wrong");
  assert.equal(actionOutcome(["correct", "error"], 10, 100), "error");
  assert.equal(actionOutcome(["correct", "unverifiable"], 10, 100), "unverifiable");
  assert.equal(actionOutcome(["correct"], 101, 100), "late");
  assert.equal(actionOutcome(["correct"], 100, 100), "useful");
  const t = tally([{ outcome: "useful", latencyMs: 5, round: 1 }, { outcome: "late", latencyMs: 50, round: 1 }, { outcome: "unverifiable", latencyMs: 1, round: 2 }, { outcome: "error", latencyMs: 9, round: 2 }]);
  assert.deepEqual([t.total, t.useful, t.late, t.wrong, t.errors, t.unverifiable], [3, 1, 1, 0, 1, 1]);
});

const row = (candidate, useful, total) => ({ candidate, total, useful, late: total - useful, wrong: 0, errors: 0, unverifiable: 0 });

test("verdicts follow the two-proportion rule from Lasso's side", () => {
  assert.equal(compare(row("a", 60, 60), row("b", 60, 60)).sign, 0);
  assert.equal(verdict([row("lasso", 60, 60), row("erpc", 40, 60), row("viem", 45, 60)], []).verdict, "win");
  const loss = verdict([row("lasso", 40, 60), row("erpc", 60, 60), row("viem", 30, 60)], []);
  assert.equal(loss.verdict, "loss");
  assert.deepEqual(loss.winners, ["erpc"]);
  assert.equal(verdict([row("lasso", 59, 60), row("erpc", 60, 60)], []).verdict, "tie");
  assert.equal(verdict([row("lasso", 60, 60), row("erpc", 10, 60)], ["pilot run"]).verdict, "inconclusive");
  assert.equal(verdict([row("lasso", 10, 10), row("erpc", 1, 10)], []).verdict, "inconclusive");
  assert.equal(verdict([row("erpc", 10, 60)], []).verdict, "inconclusive");
});

test("call breakdown sorts every dispatch into one category", () => {
  const d = (t, ms, key) => ({ t, ms, items: [{ key }] });
  const dispatches = [d(1, 5, "warm"), d(2, 5, null), d(20, 50, "k1"), d(30, 10, "k1"), d(80, 5, "k1"), d(90, 5, "k2"), d(95, 5, null), d(96, 5, null), d(97, 5, null), d(98, 5, null)];
  const b = callBreakdown(dispatches, { sends: [{ key: "k1", workload: "w1" }, { key: "k2", workload: "w2" }], setupKeys: new Set(["warm"]), measureStartMs: 10, workloads: ["w1", "w2"] });
  assert.equal(b.setup, 2);
  assert.deepEqual(b.perWorkload.w1, { request: 1, hedge: 1, retry: 1, probe: 3 });
  assert.deepEqual(b.perWorkload.w2, { request: 1, hedge: 0, retry: 0, probe: 1 });
  assert.equal(b.total, dispatches.length);
  assert.deepEqual(apportion(5, [1, 1, 1]), [2, 2, 1]);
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
  bad.candidates[1].id = "direct-PublicNode";
  bad.workloads[0].verdict = "maybe";
  assert.equal(validateSummary(bad).length, 3);
});

test("a completed mock run exits 0 with a valid summary, whatever the verdicts", () => {
  const out = path.join(scratch(), "run");
  const target = path.join(scratch(), "proof/summary.json");
  const r = run(["--mock", "--rounds", "2", "--gap-ms", "5", "--out", out], { ROUTING_PROOF_OUTPUT: target });
  assert.equal(r.status, 0, r.stderr);
  const summary = JSON.parse(fs.readFileSync(target, "utf8"));
  assert.deepEqual(validateSummary(summary), []);
  assert.equal(summary.kind, "mock");
  assert.ok(summary.workloads.every((w) => w.verdict === "inconclusive"));
  for (const f of ["calls.ndjson", "requests.ndjson", "references.ndjson", "provenance.json", "frozen/SHA256SUMS"]) assert.ok(fs.existsSync(path.join(out, f)), f);
  const provenance = JSON.parse(fs.readFileSync(path.join(out, "provenance.json"), "utf8"));
  assert.ok(Object.values(provenance.crossCheck).every((c) => c.ok));
});

test("a pilot never writes to ROUTING_PROOF_OUTPUT and marks itself", () => {
  const out = path.join(scratch(), "run");
  const target = path.join(scratch(), "proof/summary.json");
  const r = run(["--mock", "--pilot", "--rounds", "1", "--gap-ms", "5", "--out", out], { ROUTING_PROOF_OUTPUT: target });
  assert.equal(r.status, 0, r.stderr);
  assert.equal(fs.existsSync(target), false);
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

test("execution failures exit nonzero and bad arguments exit 2", () => {
  const failed = run(["--mock", "--candidates", "lasso", "--rounds", "1", "--out", path.join(scratch(), "run")], { LASSO_ARCHIVE: path.join(scratch(), "missing.tar.gz") });
  assert.equal(failed.status, 1);
  assert.match(failed.stderr, /Lasso archive not found/);
  assert.equal(run(["--rounds", "0", "--out", scratch()]).status, 2);
  assert.equal(run(["--nope"]).status, 2);
});
