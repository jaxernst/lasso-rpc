import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import http from "node:http";
import crypto from "node:crypto";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { keccak256 as slowKeccak, rlp } from "../tx.mjs";
import { keccak256 } from "./keccak.mjs";
import { headerHash, checkHeader, checkParentChain, checkReceipts, orderedTrieRoot, bloomAdmits, provenAccount, canonical, logsMatching } from "./verify.mjs";
import { mockChain } from "./mock-chain.mjs";
import { referenceBuilder } from "./reference.mjs";
import { lassoProvider, upstreamInfo, CHAINS, defaultCeiling, ceilingFor } from "./chains.mjs";
import { probeChain, selectUpstreams, isArchiveRefusal } from "./eligibility.mjs";
import { validateSummary, validateScenario } from "./score.mjs";
import { fieldWorkloads, scenario } from "./field.mjs";
import { ProviderHolds } from "./guard.mjs";
import { Recorder, retryAfterSeconds } from "./proxy.mjs";
import { startMockUpstream } from "./mock-upstream.mjs";
import { materialize } from "./apps.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const LIVE = path.join(HERE, "../live.mjs");
const PLAN_FILE = path.join(HERE, "fixtures/field-plan.json");
const PLAN = JSON.parse(fs.readFileSync(PLAN_FILE, "utf8"));
const VECTORS = JSON.parse(fs.readFileSync(path.join(HERE, "fixtures/mainnet-vectors.json"), "utf8"));
const scratch = () => fs.mkdtempSync(path.join(os.tmpdir(), "live-field-"));
const run = (args, env = {}) => spawnSync(process.execPath, [LIVE, ...args], { encoding: "utf8", env: { ...process.env, ...env }, timeout: 120_000 });
const TRANSFER = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef";

// A plan with depths a small mock chain can serve.
function testPlan(extra = {}) {
  const p = structuredClone(PLAN);
  p.id = "field-test";
  for (const c of Object.values(p.chains)) c.historical.depths = { recent: 5, intermediate: 50, older: 300 };
  p.chains.ethereum.workloads = ["wallet-portfolio", "recent-logs", "historical-state-recent", "historical-item-recent", "historical-item-older"];
  Object.assign(p, extra);
  const file = path.join(scratch(), "plan.json");
  fs.writeFileSync(file, JSON.stringify(p));
  return file;
}

test("the fast keccak matches the reference implementation", () => {
  for (const n of [0, 1, 55, 135, 136, 137, 271, 272, 1000, 4096]) {
    const b = crypto.randomBytes(n);
    assert.equal(keccak256(b).toString("hex"), slowKeccak(b).toString("hex"), `length ${n}`);
  }
});

test("headers hash the way clients do, and tampering breaks them", () => {
  const genesis = {
    parentHash: "0x" + "00".repeat(32), sha3Uncles: "0x1dcc4de8dec75d7aab85b567b6ccd41ad312451b948a7413f0a142fd40d49347", miner: "0x" + "00".repeat(20),
    stateRoot: "0xd7f8974fb5ac78d9ac099b9ad5018bedc2ce0a72dad1827a1709da30580f0544", transactionsRoot: "0x56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421",
    receiptsRoot: "0x56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421", logsBloom: "0x" + "00".repeat(256), difficulty: "0x400000000", number: "0x0",
    gasLimit: "0x1388", gasUsed: "0x0", timestamp: "0x0", extraData: "0x11bbe8db4e347b4e8c937c1c8370e4b5ed33adb3db69cbdb7a38e1e50b1b82fa", mixHash: "0x" + "00".repeat(32),
    nonce: "0x0000000000000042", hash: "0xd4e56740f876aef8c010b86a40d5f56745a118d0906a34e69aec8c0db1cb8fa3", totalDifficulty: "0x400000000", size: "0x21c",
  };
  assert.equal(headerHash(genesis), genesis.hash);
  assert.equal(checkHeader(genesis, 0), null);
  assert.match(checkHeader({ ...genesis, gasLimit: "0x1389" }, 0), /hashes to/);
  assert.match(checkHeader(genesis, 1), /number/);
  assert.equal(orderedTrieRoot([]), "0x56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421");
});

test("receipts rebuild the receipts root and blooms; a dropped log is caught", () => {
  const chain = mockChain({ head0: 60, addresses: ["0x" + "aa".repeat(20), "0x" + "bb".repeat(20)] });
  const headers = [40, 41, 42, 43].map((n) => chain.answer("eth_getBlockByNumber", ["0x" + n.toString(16), false]));
  assert.equal(checkParentChain(headers), null);
  assert.match(checkParentChain([headers[0], headers[2]]), /gap/);
  for (const h of headers) assert.equal(checkHeader(h, Number(h.number)), null);
  const n = headers.findIndex((h) => chain.answer("eth_getBlockReceipts", [h.number]).some((r) => r.logs.length));
  const receipts = chain.answer("eth_getBlockReceipts", [headers[n].number]);
  assert.equal(checkReceipts(headers[n], receipts), null);
  const tampered = structuredClone(receipts);
  tampered.find((r) => r.logs.length).logs.pop();
  assert.ok(checkReceipts(headers[n], tampered));
  const log = receipts.flatMap((r) => r.logs)[0];
  assert.equal(bloomAdmits(headers[n].logsBloom, { address: log.address, topics: [TRANSFER] }), true);
  assert.deepEqual(logsMatching(receipts, { address: log.address, topics: [TRANSFER] }).length, receipts.flatMap((r) => r.logs).filter((l) => l.address === log.address).length);
});

test("Merkle proofs verify against the state root and reject a wrong value", () => {
  // Two accounts whose hashed keys differ in the first nibble: a branch with two hashed leaves.
  const hexPrefixLeaf = (nibs) => Buffer.from((nibs.length % 2 ? "3" : "20") + nibs.map((x) => x.toString(16)).join(""), "hex");
  const nib = (buf) => [...buf].flatMap((b) => [b >> 4, b & 15]);
  let a, b;
  for (let i = 1; ; i++) {
    a = Buffer.from(i.toString(16).padStart(40, "0"), "hex");
    b = Buffer.from((i + 1000).toString(16).padStart(40, "0"), "hex");
    if (nib(keccak256(a))[0] !== nib(keccak256(b))[0]) break;
  }
  const emptyStorage = Buffer.from("56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421", "hex");
  const leaf = (addr, balance) => rlp([hexPrefixLeaf(nib(keccak256(addr)).slice(1)), rlp([1n, balance, emptyStorage, keccak256(Buffer.alloc(0))])]);
  const la = leaf(a, 1000n), lb = leaf(b, 7n);
  const branch = Array.from({ length: 17 }, () => Buffer.alloc(0));
  branch[nib(keccak256(a))[0]] = keccak256(la);
  branch[nib(keccak256(b))[0]] = keccak256(lb);
  const root = "0x" + keccak256(rlp(branch)).toString("hex");
  const proof = { accountProof: ["0x" + rlp(branch).toString("hex"), "0x" + la.toString("hex")], storageProof: [] };
  assert.equal(provenAccount(root, "0x" + a.toString("hex"), proof).balance, "0x3e8");
  assert.equal(provenAccount(root, "0x" + a.toString("hex"), { ...proof, accountProof: [proof.accountProof[0], "0x" + leaf(a, 1001n).toString("hex")] }), null);
  assert.equal(provenAccount("0x" + "11".repeat(32), "0x" + a.toString("hex"), proof), null);
});

test("canonical answers ignore informational fields and log order", () => {
  const log = (i) => ({ address: "0xAA", topics: ["0xT"], data: "0x", blockNumber: "0x1", blockHash: "0xH", transactionHash: "0xX", transactionIndex: "0x0", logIndex: `0x${i}`, removed: false, blockTimestamp: "0x5" });
  assert.deepEqual(canonical("eth_getLogs", [log(2), log(1)]), canonical("eth_getLogs", [{ ...log(1), blockTimestamp: undefined }, log(2)]));
  assert.equal(canonical("eth_getStorageAt", "0x5"), "0x" + "0".repeat(63) + "5");
  assert.equal(canonical("eth_getBalance", "0x0005"), "0x5");
});

// A reference over mock upstreams that answer from `chain`, some with their own changes.
function mockRpc(chain, overrides = {}) {
  return async (slug, method, params) => {
    const o = overrides[slug]?.[method];
    if (o) return o(params, () => chain.answer(method, params));
    if (method === "eth_getProof") throw new Error("rpc -32601: method not found");
    if (method === "eth_call" || method === "eth_getBalance" || method === "eth_getStorageAt") return "0x" + crypto.createHash("sha256").update(JSON.stringify([method, params])).digest("hex");
    return chain.answer(method, params);
  };
}

test("the reference takes logs from verified receipts, so a shared omission is wrong", async () => {
  const address = "0x" + "aa".repeat(20);
  const chain = mockChain({ head0: 200, addresses: [address] });
  const omit = { "eth_getLogs": (params, real) => real().slice(0, -1) };
  const reference = referenceBuilder({ rpc: mockRpc(chain, { a: omit, b: omit }), upstreams: ["a", "b"] });
  const filter = { address, topics: [TRANSFER], fromBlock: "0x" + (150).toString(16), toBlock: "0x" + (159).toString(16) };
  const ref = await reference("eth_getLogs", [filter]);
  assert.equal(ref.agreed, true);
  assert.equal(ref.tier, "receipts");
  const truth = crypto.createHash("sha256").update(JSON.stringify(canonical("eth_getLogs", chain.answer("eth_getLogs", [filter])))).digest("hex");
  const shared = crypto.createHash("sha256").update(JSON.stringify(canonical("eth_getLogs", chain.answer("eth_getLogs", [filter]).slice(0, -1)))).digest("hex");
  assert.equal(ref.sha, truth);
  assert.notEqual(ref.sha, shared);
  assert.equal(ref.split.upstreams.length, 2);
});

test("without receipts, logs fall back to agreement with split and bloom checks, or stay unverifiable", async () => {
  const address = "0x" + "aa".repeat(20);
  const chain = mockChain({ head0: 200, addresses: [address] });
  const noReceipts = { "eth_getBlockReceipts": () => { throw new Error("rpc -32601: method not found"); } };
  const filter = { address, topics: [TRANSFER], fromBlock: "0x" + (150).toString(16), toBlock: "0x" + (159).toString(16) };
  const ok = await referenceBuilder({ rpc: mockRpc(chain, { a: noReceipts, b: noReceipts }), upstreams: ["a", "b"] })("eth_getLogs", [filter]);
  assert.equal(ok.agreed, true);
  assert.equal(ok.tier, "agreement");
  const omitB = { ...noReceipts, "eth_getLogs": (params, real) => real().slice(0, -1) };
  const bad = await referenceBuilder({ rpc: mockRpc(chain, { a: noReceipts, b: omitB }), upstreams: ["a", "b"] })("eth_getLogs", [filter]);
  assert.equal(bad.agreed, false);
});

test("finality comes from a verified anchor at the lowest reported finalized height, never from height alone", async () => {
  const chain = mockChain({ head0: 200 });
  const ref = referenceBuilder({ rpc: mockRpc(chain), upstreams: ["a", "b"] });
  const a = await ref.anchor();
  const fin = chain.answer("eth_getBlockByNumber", ["finalized", false]);
  assert.deepEqual([a.status, a.height, a.hash, a.headLagBlocks], ["verified", Number(fin.number), fin.hash.toLowerCase(), 200 - Number(fin.number)]);
  assert.equal((await ref("eth_getBlockByNumber", ["0x" + (a.height - 1).toString(16), false])).finality, "at-or-below-reported-finalized");
  assert.equal((await ref("eth_getBlockByNumber", ["0x" + (a.height + 1).toString(16), false])).finality, "above-reported-finalized");
  const forged = { "eth_getBlockByNumber": (params, real) => (params[0] === "finalized" ? { ...real(), hash: "0x" + "00".repeat(32) } : real()) };
  const lied = referenceBuilder({ rpc: mockRpc(chain, { a: forged, b: forged }), upstreams: ["a", "b"] });
  assert.equal((await lied.anchor()).status, "unknown");
  assert.equal((await lied("eth_getBlockByNumber", ["0x10", false])).finality, "unknown", "a height below the reported one is not final without a verified hash");
  const silent = { "eth_getBlockByNumber": (params, real) => { if (params[0] === "finalized") throw new Error("rpc -32601: finalized not supported"); return real(); } };
  assert.equal((await referenceBuilder({ rpc: mockRpc(chain, { a: silent, b: silent }), upstreams: ["a", "b"] }).anchor()).status, "unknown");
});

test("split log checks report conflicts apart from the receipt-backed reference", async () => {
  const address = "0x" + "aa".repeat(20);
  const chain = mockChain({ head0: 200, addresses: [address] });
  const filter = { address, topics: [TRANSFER], fromBlock: "0x" + (150).toString(16), toBlock: "0x" + (159).toString(16) };
  const clean = await referenceBuilder({ rpc: mockRpc(chain), upstreams: ["a", "b"] })("eth_getLogs", [filter]);
  assert.deepEqual(clean.conflicts, []);
  const wholeOnly = { "eth_getLogs": (params, real) => (params[0].fromBlock === filter.fromBlock && params[0].toBlock === filter.toBlock ? real().slice(0, -1) : real()) };
  const ref = await referenceBuilder({ rpc: mockRpc(chain, { b: wholeOnly }), upstreams: ["a", "b"] })("eth_getLogs", [filter]);
  assert.equal(ref.tier, "receipts", "receipts still decide the reference");
  assert.equal(ref.sha, clean.sha);
  assert.deepEqual(ref.conflicts.map((c) => [c.slug, c.kind]), [["b", "halves-differ-from-whole"]]);
  const short = { "eth_getLogs": (params, real) => real().slice(0, -1) };
  const both = await referenceBuilder({ rpc: mockRpc(chain, { a: short }), upstreams: ["a", "b"] })("eth_getLogs", [filter]);
  assert.ok(both.conflicts.some((c) => c.slug === "a"), JSON.stringify(both.conflicts));
  const down = { "eth_getLogs": () => { throw new Error("rpc -32005: range too large"); } };
  const err = await referenceBuilder({ rpc: mockRpc(chain, { b: down }), upstreams: ["a", "b"] })("eth_getLogs", [filter]);
  assert.deepEqual(err.conflicts.map((c) => [c.slug, c.kind]), [["b", "error"]]);
});

test("a default ceiling is the lower of pins.json and the public profile, else 10, and names what set it", () => {
  const set = (chain, slug) => { const c = defaultCeiling(chain, slug); return [c.perSecond, c.setBy]; };
  assert.deepEqual(set("ethereum", "blockpi"), [10, "pins.json"]);
  assert.deepEqual(set("base", "drpc"), [5, "public profile"], "the profile's 5 is lower than pins.json's 10");
  assert.deepEqual(set("arbitrum", "nodies"), [10, "fallback"]);
  for (const [chain, c] of Object.entries(PLAN.chains)) {
    for (const [slug, entry] of Object.entries(c.rateCeilings)) {
      const d = defaultCeiling(chain, slug);
      assert.deepEqual([entry.perSecond, entry.setBy, entry.source], [d.perSecond, d.setBy, d.source], `the plan's ${chain} ${slug} ceiling is the default`);
    }
  }
  assert.deepEqual([ceilingFor("base", "sentio", PLAN.chains.base.rateCeilings).setBy, ceilingFor("base", "sentio", PLAN.chains.base.rateCeilings).planSetBy], ["plan", "fallback"]);
});

test("a plan mock run with --plan-ceilings holds each upstream to the plan's window limit and reports its source", () => {
  const out = path.join(scratch(), "run");
  // A historical-item workload makes the runner prepare each round, so all three runner tags appear.
  const r = run(["--mock", "--plan-ceilings", "--plan", testPlan(), "--chain", "base", "--workloads", "recent-logs,historical-item-recent", "--rounds", "1", "--gap-ms", "5", "--out", out]);
  assert.equal(r.status, 0, r.stderr);
  const summary = JSON.parse(fs.readFileSync(path.join(out, "summary.json"), "utf8"));
  const planned = PLAN.chains.base.rateCeilings;
  for (const u of [...PLAN.chains.base.upstreams.use, ...PLAN.chains.base.upstreams.witnesses]) {
    const got = summary.rateCeilings[u];
    assert.deepEqual([got.perSecond, got.source, got.setBy, got.planSetBy], [planned[u].perSecond, planned[u].source, "plan", planned[u].setBy], u);
    assert.ok(got.maxObservedPerSecond <= got.perSecond, JSON.stringify(got));
    assert.equal(summary.caps.rateCeilings[u].perSecond, planned[u].perSecond);
  }
  assert.deepEqual(summary.scenario.conditions.rateCeilings.publicnode, { perSecond: planned.publicnode.perSecond, source: planned.publicnode.source });
  const calls = fs.readFileSync(path.join(out, "calls.ndjson"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
  for (const tag of ["eligibility", "prepare", "reference"]) assert.ok(calls.some((c) => c.tag === tag), `the runner's ${tag} reads pass the same proxy`);
});

test("historical reads: receipts and headers verify, a lone answer is unverifiable, refusals are recorded", async () => {
  const chain = mockChain({ head0: 200 });
  const block = chain.answer("eth_getBlockByNumber", ["0x64", false]);
  const ok = referenceBuilder({ rpc: mockRpc(chain), upstreams: ["a", "b"] });
  assert.equal((await ok("eth_getBlockByNumber", ["0x64", false])).tier, "header");
  assert.equal((await ok("eth_getTransactionReceipt", [block.transactions[0]])).tier, "receipts");
  assert.equal((await ok("eth_getBalance", ["0x" + "cc".repeat(20), "0x64"])).tier, "agreement");
  const pruned = { "eth_getBalance": () => { throw new Error("rpc -32000: missing trie node abc (path ) state 0x is not available"); } };
  const lone = await referenceBuilder({ rpc: mockRpc(chain, { b: pruned }), upstreams: ["a", "b"] })("eth_getBalance", ["0x" + "cc".repeat(20), "0x64"]);
  assert.equal(lone.agreed, false);
  assert.equal(lone.answers.find((x) => x.slug === "b").archiveRefusal, true);
  assert.equal(isArchiveRefusal("header not found"), true);
  assert.equal(isArchiveRefusal("execution reverted"), false);
});

test("eligibility needs the chain id, a current head and the agreed finalized block", async () => {
  const chain = mockChain({ head0: 300 });
  const forked = mockChain({ head0: 300, addresses: ["0x" + "99".repeat(20)] });
  const rpc = async (slug, method, params) => {
    if (slug === "down") throw Object.assign(new Error("fetch failed"), { cause: { code: "ERR_SSL_WRONG_VERSION_NUMBER" } });
    if (method === "eth_chainId") return slug === "other" ? "0x2105" : "0x1";
    if (slug === "behind" && method === "eth_blockNumber") return "0x" + (chain.head() - 10).toString(16);
    return (slug === "fork" ? forked : chain).answer(method, params);
  };
  const { records, anchor } = await probeChain({ chain: "ethereum", plan: null, slugs: ["a", "b", "down", "other", "behind"], rpc });
  const by = Object.fromEntries(records.map((r) => [r.slug, r]));
  assert.equal(by.a.eligible && by.b.eligible, true);
  assert.match(by.down.reasons[0], /unreachable: ERR_SSL/);
  assert.match(by.other.reasons[0], /chain id/);
  assert.match(by.behind.reasons[0], /behind/);
  assert.equal(anchor.number, chain.head() - 64);
  const split = await probeChain({ chain: "ethereum", plan: null, slugs: ["a", "fork"], rpc });
  assert.ok(split.records.every((r) => !r.eligible), "two upstreams that disagree on a finalized hash are both ineligible");
});

test("upstream selection follows the plan order and published limits, recording every exclusion", () => {
  const rec = (slug, eligible = true) => ({ slug, eligible, reasons: eligible ? [] : ["unreachable: ERR_SSL"], conditions: {} });
  const sel = selectUpstreams("base", PLAN, ["publicnode", "bloxroute", "tenderly", "sentio", "pocket", "drpc", "blockreq", "thirdweb"].map((s) => rec(s, s !== "drpc")));
  assert.deepEqual(sel.chosen, ["publicnode", "tenderly"]);
  assert.match(sel.exclusions.find((e) => e.slug === "bloxroute").reason, /state history 750/);
  assert.equal(sel.gap, null);
});

test("real mainnet headers, Arbitrum receipts and an Ethereum storage proof verify", () => {
  for (const [chain, header] of Object.entries(VECTORS.headers)) {
    assert.equal(checkHeader(header, Number(header.number)), null, chain);
    assert.match(checkHeader({ ...header, stateRoot: "0x" + "00".repeat(32) }, Number(header.number)), /hashes to/, chain);
  }
  assert.equal(checkReceipts(VECTORS.headers.arbitrum, VECTORS.arbitrumReceipts), null);
  assert.match(checkReceipts(VECTORS.headers.arbitrum, VECTORS.arbitrumReceipts.slice(0, -1)), /root/, "a missing receipt changes the root");
  const { stateRoot, proof } = VECTORS.ethereumProof;
  const account = provenAccount(stateRoot, proof.address, proof);
  assert.equal(BigInt(account.storage["0x" + "0".repeat(63) + "b"]), 0xa5305a4f4ee018n, "USDC totalSupply slot proven against the state root");
  assert.equal(provenAccount("0x" + "11".repeat(32), proof.address, proof), null, "a proof against another root fails");
});

test("Lasso's provider entries come from the public profile", () => {
  assert.equal(lassoProvider("ethereum", "blockpi", "{{url}}"), `      - id: "ethereum_blockpi"
        name: "BlockPI Ethereum"
        priority: 7
        url: "{{url}}"
        capabilities:
          limits:
            max_block_range: 1024`);
  assert.doesNotMatch(lassoProvider("base", "publicnode", "x"), /ws_url|subscribe_new_heads/);
  assert.equal(upstreamInfo("base", "thirdweb").limits.requestsPerSecond, 2);
  for (const c of Object.keys(PLAN.chains)) assert.ok(CHAINS[c], c);
});

test("a held provider gets no request from any tag or chain until Retry-After passes", async () => {
  const dir = scratch();
  const holdFile = path.join(dir, "holds.json");
  const upstream = await startMockUpstream({ throttleAt: 1, retryAfterS: 30 });
  const clock = () => performance.now();
  const recorders = ["ethereum", "base"].map((chain) => new Recorder({ logFile: path.join(dir, `${chain}.ndjson`), maxDispatches: 100, clock, ceilings: { up: { perSecond: 60 } }, holds: new ProviderHolds(holdFile), throttleFile: path.join(dir, `${chain}-throttles.ndjson`), chain }));
  const post = async (url) => { const r = await fetch(url, { method: "POST", body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_blockNumber", params: [] }) }); return { status: r.status, after: r.headers.get("retry-after") }; };
  try {
    const first = await post(await recorders[0].listen("lasso", "up", upstream.url));
    assert.equal(first.status, 429);
    assert.equal((await post(await recorders[0].listen("erpc", "up", upstream.url))).status, 503);
    assert.equal((await post(await recorders[1].listen("reference", "up", upstream.url))).status, 503);
    assert.deepEqual([recorders[0].held.up, recorders[1].held.up], [1, 1]);
    assert.equal(recorders[0].total + recorders[1].total, 1, "only the first request was forwarded");
    const evidence = JSON.parse(fs.readFileSync(path.join(dir, "ethereum-throttles.ndjson"), "utf8").trim());
    assert.deepEqual([evidence.status, evidence.tag, evidence.chain, evidence.up, evidence.headers["retry-after"]], [429, "lasso", "ethereum", "up", "30"]);
    assert.ok(new ProviderHolds(holdFile).remainingMs("up") > 25_000, "the hold is on disk for later runs");
  } finally {
    await Promise.all(recorders.map((r) => r.close()));
    await upstream.close();
  }
  assert.equal(retryAfterSeconds("7"), 7);
  assert.equal(retryAfterSeconds(new Date(Date.now() + 5000).toUTCString()) > 3, true);
  assert.equal(retryAfterSeconds(null), null);
});

test("a hold file stops a real run before any traffic, with exit 3", () => {
  const dir = scratch();
  const hold = path.join(dir, "hold");
  fs.writeFileSync(hold, "");
  const r = run(["--out", path.join(dir, "run")], { LIVE_HOLD_FILE: hold });
  assert.equal(r.status, 3, r.stderr);
  assert.match(r.stderr, /nothing was sent/);
  assert.equal(fs.existsSync(path.join(dir, "run")), false);
  const probe = spawnSync(process.execPath, [path.join(HERE, "eligibility.mjs"), "--plan", PLAN_FILE, "--chain", "base"], { encoding: "utf8", env: { ...process.env, LIVE_HOLD_FILE: hold } });
  assert.equal(probe.status, 3);
});

test("scenario validation pins stable controls and rejects volatile conditions", () => {
  const wl = fieldWorkloads(PLAN, "base").map((w) => w.id);
  const sc = scenario(PLAN, "base", { upstreams: ["publicnode", "tenderly"], witnesses: ["pocket"], workloads: wl, candidates: ["lasso", "erpc", "viem", "direct-publicnode", "direct-tenderly"], caps: { gapMs: 600, maxClientActionsPerSecond: 1.7, maxDispatches: 1500, stopAfterRateLimits: 20, rounds: 5, pinBehind: 5 }, deadlinesMs: PLAN.deadlinesMs, ceilings: PLAN.chains.base.rateCeilings });
  assert.deepEqual(validateScenario(sc), []);
  assert.deepEqual(sc.controls, ["erpc", "viem", "direct-publicnode", "direct-tenderly"]);
  assert.equal(sc.id, "field-example-base");
  assert.ok(validateScenario({ ...sc, id: "field-example/base" }).length, "a slash is not a slug");
  assert.ok(validateScenario({ ...sc, controls: ["lasso", "erpc"] }).length);
  assert.ok(validateScenario({ ...sc, conditions: { ...sc.conditions, url: "http://127.0.0.1:4100" } }).length);
  assert.ok(validateScenario({ ...sc, conditions: { ...sc.conditions, at: "2026-12-21T10:00:00Z" } }).length);
  assert.ok(validateScenario({ ...sc, conditions: { ...sc.conditions, dir: "/Users/someone/run" } }).length);
  const summary = {
    schema: 1, kind: "live", startedAt: "2026-12-21T00:00:00.000Z", finishedAt: "2026-12-21T00:10:00.000Z", chain: "base", region: "r", command: "c", methodology: "m", scenario: sc,
    candidates: [{ id: "lasso", label: "l", version: "0.14.0", config: "frozen/lasso-trial.yml sha256:ab" }],
    workloads: [],
  };
  assert.deepEqual(validateSummary(summary), []);
  assert.ok(validateSummary({ ...summary, candidates: [{ ...summary.candidates[0], config: "http://127.0.0.1:4000/x" }] }).length);
  assert.ok(validateSummary({ ...summary, scenario: { ...sc, controls: [] } }).length);
});

test("field workloads pin every request to the round", () => {
  const wl = Object.fromEntries(fieldWorkloads(PLAN, "arbitrum").map((w) => [w.id, w]));
  assert.deepEqual(Object.keys(wl), PLAN.chains.arbitrum.workloads, "the plan lists every workload the chain section defines");
  const [logs, state, item] = [wl["recent-logs"], wl["historical-state-older"], wl["historical-item-recent"]];
  const ctx = { pin: 1000_000, items: { recent: "0xabc", intermediate: null, older: "0xdef" } };
  const [[req]] = materialize(logs.actions[0], "0xf4240", ctx);
  assert.deepEqual([req.params[0].fromBlock, req.params[0].toBlock], ["0x" + (1000_000 - PLAN.chains.arbitrum.recentLogs.rangeBlocks + 1).toString(16), "0xf4240"]);
  assert.equal(materialize(state.actions[0], "0xf4240", ctx)[0][2].params[2], "0x" + (1000_000 - PLAN.chains.arbitrum.historical.depths.older).toString(16));
  assert.equal(materialize(wl["historical-item-intermediate"].actions[0], "0xf4240", ctx).length, 1, "no receipt stage when the depth had no transaction");
  assert.equal(materialize(item.actions[0], "0xf4240", ctx)[1][0].params[0], "0xabc");
});

test("a plan mock run writes a valid summary with a scenario and never touches ROUTING_PROOF_OUTPUT", () => {
  const out = path.join(scratch(), "run");
  const target = path.join(scratch(), "proof/summary.json");
  const r = run(["--mock", "--plan", testPlan(), "--upstreams", "omit1,omit2", "--rounds", "2", "--gap-ms", "5", "--out", out], { ROUTING_PROOF_OUTPUT: target });
  assert.equal(r.status, 0, r.stderr);
  assert.equal(fs.existsSync(target), false);
  const summary = JSON.parse(fs.readFileSync(path.join(out, "summary.json"), "utf8"));
  assert.deepEqual(validateSummary(summary), []);
  assert.equal(summary.scenario.id, "field-test-ethereum");
  assert.deepEqual(summary.workloads.map((w) => w.id), ["wallet-portfolio", "recent-logs", "historical-state-recent", "historical-item-recent", "historical-item-older"]);
  const logs = summary.workloads.find((w) => w.id === "recent-logs");
  // Both mocks drop a log from every answer; receipts show it, so neither direct candidate is right.
  assert.ok(logs.results.every((x) => x.wrong > 0 && x.useful < x.total), JSON.stringify(logs.results.map((x) => [x.candidate, x.useful, x.wrong])));
  const item = summary.workloads.find((w) => w.id === "historical-item-recent");
  assert.ok(item.results.every((x) => (x.verifiedByTier.receipts ?? 0) > 0));
  for (const f of ["conditions.json", "prepare.ndjson", "frozen/field-plan.json"]) assert.ok(fs.existsSync(path.join(out, f)), f);
  assert.ok(summary.referenceCalls > 0 && summary.eligibilityCalls > 0 && summary.prepareCalls > 0);
  for (const c of summary.candidates.map((x) => x.id)) {
    const mine = summary.workloads.map((w) => w.results.find((x) => x.candidate === c));
    assert.equal(mine.reduce((n, x) => n + x.firstBurst.scheduled, 0), 3, `${c} has a first burst of 3 actions`);
    for (const x of mine) assert.equal(x.firstBurst.scheduled + x.afterFirstBurst.scheduled, x.scheduled);
  }
  const again = path.join(scratch(), "run");
  assert.equal(run(["--mock", "--plan", testPlan(), "--upstreams", "omit1,omit2", "--rounds", "2", "--gap-ms", "5", "--out", again]).status, 0);
  const second = JSON.parse(fs.readFileSync(path.join(again, "summary.json"), "utf8"));
  assert.deepEqual(second.scenario, summary.scenario, "the scenario is identical across runs");
});

test("a witness answers only the reference, so a lone serving upstream can still be checked", () => {
  const plan = testPlan();
  const go = (extra) => {
    const out = path.join(scratch(), "run");
    const r = run(["--mock", "--plan", plan, "--workloads", "historical-state-recent", "--upstreams", "mock1,pruned2", ...extra, "--rounds", "2", "--gap-ms", "5", "--out", out]);
    assert.equal(r.status, 0, r.stderr);
    const calls = fs.readFileSync(path.join(out, "calls.ndjson"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
    const summary = JSON.parse(fs.readFileSync(path.join(out, "summary.json"), "utf8"));
    return { summary, mine: summary.workloads[0].results.find((x) => x.candidate === "direct-mock1"), calls };
  };
  const alone = go([]);
  assert.equal(alone.mine.useful, 0, "one answering upstream is no reference");
  assert.ok(alone.mine.unverifiable > 0, JSON.stringify(alone.mine));
  assert.ok(alone.summary.workloads[0].results.every((x) => x.verified === 0 && x.scheduled > 0), "rows with nothing verified are kept with their scheduled count");
  assert.equal(alone.summary.workloads[0].verdict, "inconclusive");
  const refused = alone.summary.workloads[0].results.find((x) => x.candidate === "direct-pruned2");
  assert.ok(refused.archiveRefusals > 0, JSON.stringify(refused));
  const witnessed = go(["--witnesses", "mock3"]);
  assert.ok(witnessed.mine.useful > 0 && (witnessed.mine.verifiedByTier.agreement ?? 0) > 0, JSON.stringify(witnessed.mine));
  assert.deepEqual(witnessed.summary.witnesses.map((w) => [w.slug, w.eligible]), [["mock3", true]]);
  assert.ok(!witnessed.summary.candidates.some((c) => c.id.includes("mock3")));
  const witnessTags = new Set(witnessed.calls.filter((c) => c.up === "mock3").map((c) => c.tag));
  assert.deepEqual([...witnessTags].sort(), ["eligibility", "reference"]);
  assert.deepEqual(validateSummary(witnessed.summary), []);
});

test("several chains run one after another into one index", () => {
  const out = path.join(scratch(), "multi");
  const r = run(["--mock", "--plan", testPlan(), "--chain", "base,arbitrum", "--rounds", "1", "--gap-ms", "5", "--out", out]);
  assert.equal(r.status, 0, r.stderr);
  const index = JSON.parse(fs.readFileSync(path.join(out, "index.json"), "utf8"));
  assert.deepEqual(index.chains.map((c) => [c.chain, c.status, c.summary]), [["base", "completed", "base/summary.json"], ["arbitrum", "completed", "arbitrum/summary.json"]]);
  for (const c of ["base", "arbitrum"]) {
    const s = JSON.parse(fs.readFileSync(path.join(out, c, "summary.json"), "utf8"));
    assert.equal(s.chain, c);
    assert.deepEqual(validateSummary(s), []);
  }
});
