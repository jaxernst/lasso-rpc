// Runs one scenario for several candidates concurrently. Each candidate gets its own
// mock upstream process and port block, so upstream logs never mix.
// Usage: node runner.mjs <scenario> [candidates comma list] [duration_s]
// See README.md for candidates, scenarios and environment variables.
import { spawn, execFile, execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import crypto from "node:crypto";
import os from "node:os";
import net from "node:net";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";
import { headAt, mulberry32, chainLogs } from "./mock.mjs";
import { signedTransfer, txHash } from "./tx.mjs";
import { loadSpec, traceSha } from "./workload.mjs";

const exec = promisify(execFile);
const KIT = path.dirname(fileURLToPath(import.meta.url));
const PORT_BASE = Number(process.env.PORT_BASE || 43000);
const BLOCK = 60;

// Every routing effect Lasso learns from traffic, by the setting that turns it off. The unlearned
// arm sets each to off; a newly ported effect adds its setting here.
const LEARNED_EFFECT_MODES = [
  "LASSO_PROVIDER_KNOWLEDGE_METHOD_REFUSAL_MODE",
  "LASSO_PROVIDER_KNOWLEDGE_HISTORICAL_DEPTH_MODE",
  "LASSO_PROVIDER_KNOWLEDGE_SPAN_LIMIT_MODE",
  "LASSO_PROVIDER_KNOWLEDGE_FAILURE_RATE_DEFERRAL_MODE",
];
const learningOff = Object.fromEntries(LEARNED_EFFECT_MODES.map((name) => [name, "off"]));
const DEFS = {
  endpoint: { proxy: "endpoint" },
  direct: {},
  // Serial fallback over up1, up2, up3 that starts each request at the upstream that last returned
  // a result, beginning with `first`. Every attempt ends at its own timeout or at the client's
  // 10 s give-up, whichever comes first. `fallback-last` gives an attempt 250 ms, half the
  // latest-reads deadline, so a second attempt still fits; the default waits out the whole 10 s.
  "fallback-last": { fallback: { attempt_timeout_ms: 250, first: 0 } },
  "fallback-last-up2": { fallback: { attempt_timeout_ms: 250, first: 1 } },
  "fallback-last-up3": { fallback: { attempt_timeout_ms: 250, first: 2 } },
  "fallback-last-150ms": { fallback: { attempt_timeout_ms: 150, first: 0 } },
  "fallback-last-default": { fallback: { attempt_timeout_ms: 10_000, first: 0 } },
  race2: {},
  lasso: { proxy: "lasso", route: "/rpc/profile/trial/{chain}" },
  "lasso-fastest": { proxy: "lasso", route: "/rpc/profile/trial/fastest/{chain}" },
  "lasso-bf": { proxy: "lasso", route: "/rpc/profile/trial/balanced-fast/{chain}" },
  // A tuned configuration: the fastest route with upstream heads polled every second.
  "lasso-fastest-probe1s": { proxy: "lasso", route: "/rpc/profile/trial/fastest/{chain}", monitoring: { probe_interval_ms: 1000 } },
  "lasso-lb": { proxy: "lasso", route: "/rpc/profile/trial/load-balanced/{chain}" },
  // Learning arms: the same load-balanced route, with learned effects on (the default) or off.
  "lasso-learned": { proxy: "lasso", route: "/rpc/profile/trial/load-balanced/{chain}",
    env: process.env.TRIAL_LEARNING_OFF === "1" ? learningOff : undefined },
  "lasso-unlearned": { proxy: "lasso", route: "/rpc/profile/trial/load-balanced/{chain}",
    env: learningOff },
};

const S6_UP = [{ latency_ms: 20 }, { latency_ms: 60 }, { latency_ms: 120 }];
const S9B_UP = [{ latency_ms: 20, send_timeout: true }, { latency_ms: 60 }, { latency_ms: 120 }];
const IDLE_CHAINS = [1, 10, 56, 100, 137, 250, 324, 8453, 42161, 43114, 59144, 81457, 534352];
const SCENARIOS = {
  S1: { up: [{ closed: true }, { closed: true }, { latency_ms: 50 }] },
  S2: { up: [{ hang: true }, { hang: true }, { latency_ms: 50 }] },
  S3: { up: [{ latency_ms: 20, rate_429: 0.6 }, { latency_ms: 60 }, { latency_ms: 120 }] },
  S4: { up: [{ latency_ms: 10, behind: 5 }, { latency_ms: 60 }, { latency_ms: 60 }] },
  S5: { up: [{ latency_ms: 20, refuse_methods: ["eth_getLogs", "eth_getTransactionReceipt"] }, { latency_ms: 60 }, { latency_ms: 120 }] },
  S6: { up: S6_UP },
  S8: { up: S6_UP, idle_s: 600 },
  S9a: { up: S6_UP, broadcast: 50 },
  S9b: { up: S9B_UP, broadcast: 50 },
  // All healthy at start; up1 and up2 start accepting and never answering at 60 s.
  S2m: { up: [{ latency_ms: 20 }, { latency_ms: 30 }, { latency_ms: 50 }], switch_at_s: 60, switch: { up1: { hang: true }, up2: { hang: true } } },
  // up1 and up2, the quicker two, accept connections and never answer until 60 s, then answer again.
  // It always runs 480 s: Lasso ranks a route on its hang-time evidence until that expires five
  // minutes later, so traffic can return only from about 300 s on.
  S2r: { up: [{ latency_ms: 20, hang: true }, { latency_ms: 30, hang: true }, { latency_ms: 50 }], switch_at_s: 60, switch: { up1: { hang: false }, up2: { hang: false } }, duration_s: 480 },
  // Read mix at 5 per second plus one send every 2 s. S9s: up1 hangs on sends from the start.
  // S9m: all healthy at start; up1 starts hanging on sends at 60 s.
  S9s: { up: S9B_UP, sends_every_ms: 2000 },
  S9m: { up: S6_UP, sends_every_ms: 2000, switch_at_s: 60, switch: { up1: { send_timeout: true } } },
  // Head faults that start mid-run. S4m: the quickest upstream's head stops at 60 s and stays stopped.
  // S4r: it stops at 60 s and rejoins the chain at 120 s. S4n: no upstream is quicker; up1 stops at 60 s.
  S4m: { up: [{ latency_ms: 10 }, { latency_ms: 60 }, { latency_ms: 60 }], switch_at_s: 60, switch: { up1: { stall: true } } },
  S4r: { up: [{ latency_ms: 10 }, { latency_ms: 60 }, { latency_ms: 60 }], switch_at_s: 60, switch: { up1: { stall: true } }, then: [{ at_s: 120, switch: { up1: { stall: false } } }] },
  S4n: { up: [{ latency_ms: 40 }, { latency_ms: 40 }, { latency_ms: 40 }], switch_at_s: 60, switch: { up1: { stall: true } } },
  // S11: the quickest upstream keeps answering but takes 2 s from 60 s on.
  S11: { up: S6_UP, switch_at_s: 60, switch: { up1: { latency_ms: 2000 } } },
  // Partial degradation: the quickest upstream holds every tenth client read it receives and never
  // answers it, so that read waits out the attempt timeout before another upstream serves it.
  S12: { up: [{ latency_ms: 20, hang_every: 10 }, { latency_ms: 60 }, { latency_ms: 120 }] },
  // 13 chains with 3 healthy upstreams each (20, 60, 120 ms), no client traffic.
  S10: { up: S6_UP, chains: IDLE_CHAINS, idle_s: 600 },
  // Wide backfill. Each upstream caps the eth_getLogs block range differently, and up2 also
  // throttles 30% of its calls. Every 6 s a client starts a pass over 100,000 blocks, sent as
  // ten 10,000-block windows one after another.
  B1: {
    up: [
      { latency_ms: 20, max_range: 1_000 },
      { latency_ms: 60, max_range: 10_000, range_error: { code: -32000, message: "exceed maximum block range: {cap}" }, rate_429: 0.3 },
      { latency_ms: 120 },
    ],
    backfill: { span: 100_000, window: 10_000, every_ms: 6000 },
  },
  // The embedded request API can fail over from a pin.
  P1: { up: [{ latency_ms: 20, refuse_methods: ["eth_getBalance"] }, { latency_ms: 60 }, { latency_ms: 120 }], pinned: true },
  // Real endpoints from UPSTREAMS, read mix only, no injected faults.
  R: { up: [], real: true },
};
// Scenarios defined as data, with a description each (the learning scenarios).
// An entry with `base` starts from that scenario's definition.
for (const [name, def] of Object.entries(JSON.parse(fs.readFileSync(path.join(KIT, "scenarios.json"), "utf8")))) {
  if (SCENARIOS[name]) throw new Error(`scenarios.json redefines ${name}`);
  SCENARIOS[name] = def.base ? { ...SCENARIOS[def.base], ...def } : def;
}
const JITTER = 0.2;
const RATE = 5;
const CLIENT_TIMEOUT_MS = 10_000;
const SEED = 527;

const [scenarioName, candArg, durArg] = process.argv.slice(2);
const scenario = SCENARIOS[scenarioName];
if (!scenario) throw new Error("unknown scenario " + scenarioName);
const requested = (candArg || "direct,race2,lasso,lasso-fastest,lasso-bf").split(",");
for (const n of requested) if (!DEFS[n]) throw new Error("unknown candidate " + n);
// Port block per candidate: `endpoint` takes block 0, so its mock upstreams sit at PORT_BASE+1, +2
// and +3; every other candidate takes the block at its place in the candidate list, from 1. In a
// block: upstreams base+1..base+39, distribution base+48, mock control base+49, proxy base+50.
// base+59 stays closed (Lasso's placeholder public provider).
const others = requested.filter((n) => n !== "endpoint");
const CANDIDATES = Object.fromEntries(requested.map((n) => {
  const base = PORT_BASE + BLOCK * (n === "endpoint" ? 0 : others.indexOf(n) + 1);
  return [n, { ...DEFS[n], base, port: base + 50, control: base + 49, dist: base + 48, closed: base + 59 }];
}));
// Idle scenarios measure a proxy process the kit starts, so they run the Lasso candidates only.
const candNames = (scenario.idle_s || scenario.pinned) ? requested.filter((n) => CANDIDATES[n].proxy === "lasso") : requested;
if (candNames.length < requested.length) console.log(`${scenarioName} uses Lasso alone; skipping ${requested.filter((n) => !candNames.includes(n)).join(", ")}`);
// A workload scenario takes its request side (duration, mix, arrivals) from its pinned spec in workloads/.
const WORKLOAD = scenario.workload ? loadSpec(scenario.workload) : null;
const TRACE = WORKLOAD?.trace(scenario.arrival_rate_per_s);
const DURATION_S = Number(scenario.duration_s || WORKLOAD?.spec.duration_s || durArg || 180);
const RUN_ID = process.env.RUN_ID || `${scenarioName}-${new Date().toISOString().replace(/[-:]|\.\d+/g, "")}`;
const OUT = path.resolve(process.env.RESULTS_DIR || path.join(KIT, "results", "runs"), RUN_ID);
// Claim the run directory before anything else, so a repeated RUN_ID never touches the earlier run.
fs.mkdirSync(path.dirname(OUT), { recursive: true });
try { fs.mkdirSync(OUT); } catch (e) {
  if (e.code === "EEXIST") throw new Error(`${OUT} already exists; choose another RUN_ID or RESULTS_DIR`);
  throw e;
}
const REAL = process.env.UPSTREAMS ? process.env.UPSTREAMS.split(",").map((u) => u.trim()).filter(Boolean) : null;
if (Boolean(REAL) !== Boolean(scenario.real)) throw new Error("scenario R needs UPSTREAMS, and UPSTREAMS works only with scenario R");
if (REAL) console.error("warning: R mode writes the UPSTREAMS URLs into configuration files under " + OUT + ". Remove any keys before sharing results.");
if (candNames.includes("endpoint") && !process.env.ENDPOINT_URL) throw new Error("the endpoint candidate needs ENDPOINT_URL");
const CHAINS = REAL ? [Number(requireEnv("CHAIN_ID"))] : scenario.chains ?? [137];
const BLOCK_TIME_MS = Number(process.env.BLOCK_TIME_MS || 2000);
const BLOCKS = scenario.blocks ?? process.env.BLOCK_PATTERN ?? "steady";
// With real endpoints the head comes from polling the first upstream; with mocks it is the mock clock.
let realHead = null;
// Transaction hashes mined a few blocks below the real head, for the receipt reads in R.
let realTxs = [];
const trueHead = (t = Date.now()) => headAt(BLOCKS, t);
const headNow = () => (REAL ? realHead : trueHead());

function requireEnv(name) {
  const v = process.env[name];
  if (!v) throw new Error(`${name} is not set`);
  return v;
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const hex = (n) => "0x" + BigInt(n).toString(16);
const pad = (n, w) => BigInt(n).toString(16).padStart(w, "0");
const now = () => Date.now();

const MIX = [
  ["eth_chainId", 5], ["eth_blockNumber", 15], ["eth_getBalance", 25], ["eth_call", 35],
  ["eth_getTransactionCount", 5], ["eth_gasPrice", 5], ["eth_getLogs", 5], ["eth_getTransactionReceipt", 5],
];
function methodSequence(n) {
  const rand = mulberry32(SEED);
  const total = MIX.reduce((a, [, w]) => a + w, 0);
  return Array.from({ length: n }, () => {
    let x = rand() * total;
    for (const [m, w] of MIX) { if ((x -= w) < 0) return m; }
    return MIX[MIX.length - 1][0];
  });
}

// A scenario's `history` sends `share` of balance and call reads to the block `depth` below the
// head, the same reads for every candidate.
const historical = (seq) => Boolean(scenario.history) && ((seq * 2654435761) >>> 0) % 1000 < scenario.history.share * 1000;

function buildRequest(seq, method, nonce) {
  const H = headNow();
  const s = pad(seq, 10);
  const id = seq + 1;
  const at = historical(seq) && (method === "eth_getBalance" || method === "eth_call") ? H - scenario.history.depth : null;
  const tag = at === null ? "latest" : hex(at);
  switch (method) {
    case "eth_getBalance": return { id, method, params: ["0xb1" + s.padStart(38, "0"), tag], atBlock: at };
    case "eth_getTransactionCount": return { id, method, params: ["0xa1" + s.padStart(38, "0"), "latest"] };
    case "eth_call": return { id, method, params: [{ to: "0x00000000000000000000000000000000c0ffee01", data: "0x70a08231" + s.padStart(64, "0") }, tag], atBlock: at };
    case "eth_getLogs": return getLogs(seq, H - 100, H - 1);
    case "eth_getTransactionReceipt": return { id, method, params: [REAL ? realTxs[seq % realTxs.length] : "0x" + pad(H - 3, 16) + s.padStart(48, "0")] };
    case "eth_sendRawTransaction": return { id, method, params: [signedTransfer({ chainId: CHAINS[0], nonce }).raw] };
    default: return { id, method, params: [] };
  }
}
// A result must hold exactly the logs the mock chain holds for the request, each once: the same
// block and log index, and the same address, topics, data, hashes, transaction index and removed
// flag, compared without regard to hex case. Fields beyond these are ignored.
const LOG_FIELDS = ["address", "topics", "data", "blockNumber", "blockHash", "transactionHash", "transactionIndex", "logIndex", "removed"];
const logSlot = (log) => `${log?.blockNumber}:${log?.logIndex}`.toLowerCase();
const logContents = (log) => JSON.stringify(LOG_FIELDS.map((k) => log?.[k] ?? null)).toLowerCase();
function checkLogs(result, req) {
  if (!Array.isArray(result)) return "logs_not_array";
  const want = new Map(chainLogs(req.params[0].address, req.expectLogs.from, req.expectLogs.to).map((log) => [logSlot(log), logContents(log)]));
  const seen = new Set();
  for (const log of result) {
    const slot = logSlot(log);
    if (!want.has(slot)) return "logs_wrong_block";
    if (seen.has(slot)) return "logs_duplicate";
    if (logContents(log) !== want.get(slot)) return "logs_wrong_content";
    seen.add(slot);
  }
  return seen.size === want.size ? null : "logs_missing";
}
function getLogs(seq, from, to) {
  return { id: seq + 1, method: "eth_getLogs", params: [{ address: "0x10" + pad(seq, 10).padStart(38, "0"), fromBlock: hex(from), toBlock: hex(to) }], expectLogs: { from, to } };
}
const tagOfReq = (r) => {
  const p = r.params;
  switch (r.method) {
    case "eth_getBalance": case "eth_getTransactionCount": case "eth_getTransactionReceipt": case "eth_sendRawTransaction": return String(p[0]).toLowerCase();
    case "eth_call": return p[0].data.toLowerCase();
    case "eth_getLogs": return p[0].address.toLowerCase();
    default: return null;
  }
};

function servedBlock(method, result) {
  if (REAL || typeof result !== "string") return null;
  if (["eth_blockNumber", "eth_getBalance", "eth_getTransactionCount", "eth_call"].includes(method)) return Number(BigInt(result));
  return null;
}

// ---------- process management ----------
// Every child starts in its own process group, and cleanup signals the whole group, so a
// server that outlives the shell or script that launched it still stops.
const children = [];
function start(cmd, args, opts, logFile) {
  const out = fs.openSync(logFile, "a");
  const child = spawn(cmd, args, { ...opts, detached: true, stdio: ["ignore", out, out] });
  child.startedAt = now();
  // A child that fails to start (missing executable) reports through startupFailure, so its
  // candidate records the error and the run still cleans up.
  child.once("error", (e) => { child.spawnError = e; });
  children.push(child);
  return child;
}
const startupFailure = (child) =>
  child?.spawnError ? `process failed to start: ${child.spawnError.message}` : child && child.exitCode !== null ? "proxy exited during startup" : null;
const groupAlive = (pid) => { try { process.kill(-pid, 0); return true; } catch (e) { return e.code === "EPERM"; } };
async function stop(child, graceMs = 10_000) {
  if (!child || !groupAlive(child.pid)) return;
  try { process.kill(-child.pid, "SIGTERM"); } catch {}
  for (const deadline = now() + graceMs; groupAlive(child.pid) && now() < deadline;) await sleep(100);
  if (!groupAlive(child.pid)) return;
  try { process.kill(-child.pid, "SIGKILL"); } catch {}
  for (const deadline = now() + 3000; groupAlive(child.pid) && now() < deadline;) await sleep(100);
}
let exiting = false;
for (const [signal, code] of [["SIGINT", 130], ["SIGTERM", 143]]) {
  process.on(signal, async () => {
    if (exiting) return;
    exiting = true;
    await Promise.all(children.map((c) => stop(c, 2000)));
    process.exit(code);
  });
}

// A port is free when nothing accepts a connection on it and this process can bind it.
function portFree(port) {
  const accepts = new Promise((resolve) => {
    const sock = net.connect({ port, host: "127.0.0.1" });
    sock.setTimeout(500, () => { sock.destroy(); resolve(false); });
    sock.once("connect", () => { sock.destroy(); resolve(true); });
    sock.once("error", () => resolve(false));
  });
  const binds = new Promise((resolve) => {
    const srv = net.createServer();
    srv.once("error", () => resolve(false));
    srv.listen(port, "127.0.0.1", () => srv.close(() => resolve(true)));
  });
  return Promise.all([accepts, binds]).then(([a, b]) => !a && b);
}
async function assertPortsFree(c) {
  const ports = REAL ? [] : [...CHAINS.flatMap((_, k) => upstreamPorts(c, k)), c.control];
  if (c.proxy === "lasso") ports.push(c.port, c.dist, c.closed);
  const busy = [];
  for (const p of ports) if (!(await portFree(p))) busy.push(p);
  if (busy.length) throw new Error(`ports in use: ${busy.join(", ")}. Another run may hold this PORT_BASE; pick another.`);
}

function processTree(rootPid) {
  const rows = execFileSync("ps", ["-A", "-o", "pid=,ppid=,rss=,time=,comm="], { encoding: "utf8" }).trim().split("\n")
    .map((l) => l.trim().split(/\s+/)).map(([pid, ppid, rss, time, ...comm]) => ({ pid: +pid, ppid: +ppid, rss: +rss, time, comm: comm.join(" ") }));
  const set = new Set([rootPid]);
  let grew = true;
  while (grew) { grew = false; for (const r of rows) if (!set.has(r.pid) && set.has(r.ppid)) { set.add(r.pid); grew = true; } }
  const cpuSec = (t) => { const p = t.split(":").map(Number); return p.length === 3 ? p[0] * 3600 + p[1] * 60 + p[2] : p[0] * 60 + p[1]; };
  const procs = rows.filter((r) => set.has(r.pid));
  return { rss_kb: procs.reduce((a, r) => a + r.rss, 0), cpu_s: procs.reduce((a, r) => a + cpuSec(r.time), 0), procs: procs.map((p) => `${p.pid}:${path.basename(p.comm)}`) };
}

// ---------- candidate setup ----------
// Upstream i (0-based) of chain index k uses port base + 1 + k*3 + i.
const upstreamPorts = (c, k = 0) => scenario.up.map((_, i) => c.base + 1 + k * 3 + i);
const upstreamUrls = (c, k = 0) => REAL ?? upstreamPorts(c, k).map((p) => `http://127.0.0.1:${p}`);
const instName = (k, i) => (CHAINS.length > 1 ? `c${CHAINS[k]}-up${i + 1}` : `up${i + 1}`);
const routeFor = (c, chain = CHAINS[0]) => c.route.replace("{chain}", String(chain));

async function startMocks(name, c, dir) {
  if (REAL) return null;
  const instances = CHAINS.flatMap((chainId, k) => {
    const ports = upstreamPorts(c, k);
    return scenario.up.map((u, i) => ({ name: instName(k, i), port: ports[i], chain_id: chainId, blocks: BLOCKS, jitter: JITTER, seed: SEED * 31 + k * 3 + i, ...u }));
  }).filter((u) => !u.closed);
  const token = `${RUN_ID}/${name}/${crypto.randomBytes(8).toString("hex")}`;
  const cfg = { log: path.join(dir, "upstream.jsonl"), receipt: path.join(dir, "upstream-receipt.json"), control_port: c.control, token, instances };
  fs.writeFileSync(path.join(dir, "mock-config.json"), JSON.stringify(cfg, null, 2));
  const child = start(process.execPath, [path.join(KIT, "mock.mjs"), path.join(dir, "mock-config.json")], {}, path.join(dir, "mock.log"));
  for (const deadline = now() + 10_000; now() < deadline;) {
    if (child.exitCode !== null) throw new Error(`mock exited: ${fs.readFileSync(path.join(dir, "mock.log"), "utf8").trim().slice(-300)}`);
    try {
      const r = await fetch(`http://127.0.0.1:${c.control}/`, { signal: AbortSignal.timeout(1000) });
      const body = await r.json();
      if (body.token === token) return child;
      throw new Error(`control port ${c.control} answers for another run (${body.token})`);
    } catch (e) {
      if (String(e.message).startsWith("control port")) throw e;
      await sleep(100);
    }
  }
  throw new Error("mock did not start for " + name);
}

function lassoProfile(c) {
  const declaration = scenario.provider_template
    ? fs.readFileSync(path.join(KIT, "templates", scenario.provider_template), "utf8").trimEnd()
    : "";
  const chains = CHAINS.map((chainId, k) => {
    const providers = upstreamUrls(c, k).map((u, i) => `      - id: "${CHAINS.length > 1 ? `c${chainId}_` : ""}up${i + 1}"\n        url: "${u}"${i < scenario.declared_upstreams ? `\n${declaration}` : ""}`).join("\n");
    const key = `chain_${chainId}`;
    // LASSO_PROBE_MS sets monitoring.probe_interval_ms; LASSO_MONITORING adds other monitoring keys as JSON, e.g. {"http_heads_interval_ms":5000}.
    const monitoringKeys = { ...(process.env.LASSO_PROBE_MS ? { probe_interval_ms: Number(process.env.LASSO_PROBE_MS) } : {}), ...JSON.parse(process.env.LASSO_MONITORING || "{}"), ...c.monitoring };
    const monitoring = Object.keys(monitoringKeys).length ? `    monitoring:\n${Object.entries(monitoringKeys).map(([k, v]) => `      ${k}: ${v}\n`).join("")}` : "";
    return `  ${key}:\n    chain_id: ${chainId}\n    block_time_ms: ${BLOCK_TIME_MS}\n${monitoring}    providers:\n${providers}`;
  }).join("\n");
  return `---\nname: Trial\nslug: trial\n---\nchains:\n${chains}\n`;
}

function startProxy(name, c, dir) {
  if (c.proxy === "lasso") {
    const rel = path.resolve(requireEnv("LASSO_REL"));
    const data = path.join(dir, "lasso-data");
    fs.mkdirSync(path.join(data, "config/profiles"), { recursive: true });
    fs.mkdirSync(path.join(data, "benchmark_snapshots"), { recursive: true });
    fs.writeFileSync(path.join(data, "config/profiles/public.yml"),
      fs.readFileSync(path.join(KIT, "templates/public.yml"), "utf8").replace("{{CLOSED}}", c.closed));
    fs.writeFileSync(path.join(data, "config/profiles/trial.yml"), lassoProfile(c));
    const env = { ...process.env, ...(c.env ?? {}), LASSO_DATA_DIR: data, SECRET_KEY_BASE: crypto.randomBytes(64).toString("base64"), PHX_HOST: "localhost",
      LASSO_NODE_ID: `trial-${name}`, PORT: String(c.port),
      // The release always starts distributed; give each instance its own node name and pin its
      // distribution port inside this candidate's port block.
      RELEASE_NODE: `lasso_trial_${name.replace(/-/g, "_")}_${process.pid}@127.0.0.1`, RELEASE_COOKIE: crypto.randomBytes(16).toString("hex"),
      ERL_AFLAGS: `-kernel inet_dist_listen_min ${c.dist} inet_dist_listen_max ${c.dist}` };
    const bin = path.join(rel, "bin/lasso");
    const child = start(bin, ["start"], { env, cwd: dir }, path.join(dir, "proxy.log"));
    if (scenario.pinned) {
      // The RPC helper is a separate node, so it needs its own distribution port.
      const rpcEnv = { ...env, ERL_AFLAGS: "" };
      child.sendPinned = async (body) => {
        const encoded = Buffer.from(JSON.stringify(body)).toString("base64");
        const request = `Code.require_file(${JSON.stringify(path.join(KIT, "pinned.exs"))}); TrialPinned.request(${CHAINS[0]}, "${encoded}")`;
        const { stdout } = await exec(bin, ["rpc", request], { env: rpcEnv, cwd: dir, timeout: CLIENT_TIMEOUT_MS });
        return { status: 200, json: JSON.parse(stdout.trim()) };
      };
    }
    return child;
  }
  if (c.proxy === "endpoint" && process.env.ENDPOINT_CMD) {
    const env = { ...process.env, TRIAL_UPSTREAMS: upstreamUrls(c).join(",") };
    return start("/bin/sh", ["-c", process.env.ENDPOINT_CMD], { env, cwd: dir }, path.join(dir, "proxy.log"));
  }
  return null;
}

// Lasso is healthy when its health route answers. A reader's endpoint is healthy once it
// answers eth_chainId through to the mocks. Either gets ENDPOINT_WAIT_S seconds (default 120).
async function waitHealthy(c, child) {
  const deadline = now() + Number(process.env.ENDPOINT_WAIT_S || 120) * 1000;
  // Declared max_block_age needs a head reference to interpret an absolute block number.
  const healthPath = scenarioName === "L1d" ? "/api/ready?profile=trial" : "/api/health";
  for (;;) {
    const failure = startupFailure(child);
    if (failure) throw new Error(failure);
    if (now() > deadline) throw new Error(c.proxy === "endpoint" ? "ENDPOINT_URL did not answer eth_chainId" : "proxy did not become healthy");
    if (c.proxy === "endpoint") {
      try { const r = await postJson(process.env.ENDPOINT_URL, { jsonrpc: "2.0", id: 1, method: "eth_chainId", params: [] }, 2000); if (r.json?.result) return now(); } catch {}
      await sleep(500);
      continue;
    }
    try { const r = await fetch(`http://127.0.0.1:${c.port}${healthPath}`, { signal: AbortSignal.timeout(1000) }); if (r.ok) return now(); } catch {}
    await sleep(50);
  }
}

function printEndpointUpstreams(c) {
  if (REAL) return;
  const lines = upstreamUrls(c).map((u, i) => `  up${i + 1} ${u}${scenario.up[i]?.closed ? " (closed in this scenario)" : ""}`);
  console.log(`${RUN_ID} endpoint: mock upstreams for chain ${CHAINS[0]}\n${lines.join("\n")}\n${RUN_ID} endpoint: waiting for ${process.env.ENDPOINT_URL}`);
}

// ---------- request senders ----------
async function postJson(url, body, timeoutMs = CLIENT_TIMEOUT_MS) {
  const r = await fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body), signal: AbortSignal.timeout(timeoutMs) });
  const text = await r.text();
  let json = null;
  try { json = JSON.parse(text); } catch {}
  return { status: r.status, json, text: json ? undefined : text.slice(0, 200) };
}

function makeSender(name, c) {
  const urls = upstreamUrls(c);
  if (name === "direct") return (body) => postJson(urls[0], body);
  if (c.fallback) {
    let last = c.fallback.first;
    return async (body) => {
      const giveUp = now() + CLIENT_TIMEOUT_MS;
      let failure = { error: Object.assign(new Error("client deadline"), { name: "TimeoutError" }) };
      for (const i of [last, ...urls.keys()].filter((i, k, order) => order.indexOf(i) === k)) {
        if (giveUp <= now()) break;
        try {
          const r = await postJson(urls[i], body, Math.min(c.fallback.attempt_timeout_ms, giveUp - now()));
          if (r.status === 200 && r.json?.result !== undefined && !r.json.error) { last = i; return { ...r, winner: `up${i + 1}` }; }
          failure = { response: r };
        } catch (e) { failure = { error: e }; }
      }
      if (failure.response) return failure.response;
      throw failure.error;
    };
  }
  if (name === "race2") {
    // A client that races two endpoints on every call; the first JSON-RPC result wins.
    return async (body) => {
      const attempts = urls.slice(0, 2).map((u, i) => postJson(u, body).then((r) => {
        const entries = Array.isArray(body) ? r.json : [r.json];
        if (r.status === 200 && Array.isArray(entries) && entries.length === (Array.isArray(body) ? body.length : 1) &&
            entries.every((entry) => entry?.result !== undefined && !entry.error)) return { ...r, winner: `up${i + 1}` };
        throw Object.assign(new Error("rpc_error"), { resp: r });
      }));
      try { return await Promise.any(attempts); }
      catch (e) { const last = e.errors.map((x) => x.resp).filter(Boolean).pop(); if (last) return last; throw e.errors[e.errors.length - 1]; }
    };
  }
  if (name === "endpoint") return (body) => postJson(process.env.ENDPOINT_URL, body);
  const meta = scenario.batch_size ? "?include_meta=body" : "";
  return (body) => postJson(`http://127.0.0.1:${c.port}${routeFor(c)}${meta}`, body);
}

// Builds the schedule: [{ at_ms, seq, method }]. Reads at RATE per second, sends either as a
// burst of `broadcast` at RATE per second or every `sends_every_ms` alongside the reads.
function schedule() {
  if (WORKLOAD) return TRACE.map(({ at, method, burst }, seq) => ({ at, seq, method, burst }));
  if (scenario.broadcast) return Array.from({ length: scenario.broadcast }, (_, i) => ({ at: (i * 1000) / RATE, seq: i, method: "eth_sendRawTransaction", nonce: i }));
  const n = DURATION_S * RATE;
  const methods = scenario.pinned ? Array(n).fill("eth_getBalance") : methodSequence(n);
  const reads = methods.map((m, i) => ({ at: (i * 1000) / RATE, seq: i, method: scenario.method ?? m }));
  if (!scenario.sends_every_ms) return reads;
  const sends = Array.from({ length: Math.floor((DURATION_S * 1000) / scenario.sends_every_ms) }, (_, k) =>
    ({ at: k * scenario.sends_every_ms + 100, seq: 100_000 + k, method: "eth_sendRawTransaction", nonce: k }));
  return [...reads, ...sends].sort((a, b) => a.at - b.at);
}

async function applySwitch(c, meta, runStart) {
  const wait = runStart + scenario.switch_at_s * 1000 - now();
  if (wait > 0) await sleep(wait);
  meta.switch_at = now();
  meta.switch_since_ready_ms = meta.switch_at - runStart;
  const apply = async (changes) => {
    for (const [inst, change] of Object.entries(changes)) {
      await fetch(`http://127.0.0.1:${c.control}/config/${inst}`, { method: "POST", body: JSON.stringify(change) });
    }
  };
  await apply(scenario.switch);
  for (const step of scenario.then ?? []) {
    const later = runStart + step.at_s * 1000 - now();
    if (later > 0) await sleep(later);
    await apply(step.switch);
  }
}

async function pollRealHead() {
  const rpc = async (method, params) => (await postJson(REAL[0], { jsonrpc: "2.0", id: 1, method, params }, 5000)).json?.result;
  const poll = async () => { try { const h = await rpc("eth_blockNumber", []); if (h) realHead = Number(BigInt(h)); } catch {} };
  const findTxs = async () => {
    for (let n = realHead - 3; n > realHead - 23; n--) {
      try { const b = await rpc("eth_getBlockByNumber", [hex(n), false]); if (b?.transactions?.length) return (realTxs = b.transactions.slice(0, 50)); } catch {}
    }
  };
  const deadline = now() + Number(process.env.ENDPOINT_WAIT_S || 120) * 1000;
  while (realHead === null) {
    if (now() > deadline) throw new Error("the first UPSTREAMS URL returned no eth_blockNumber");
    await poll();
    if (realHead === null) await sleep(1000);
  }
  await findTxs();
  if (!realTxs.length) throw new Error("found no transactions in the 20 blocks below the head of the first UPSTREAMS URL");
  const heads = setInterval(poll, 1000);
  const txs = setInterval(findTxs, 15_000);
  return { stop: () => { clearInterval(heads); clearInterval(txs); } };
}

async function runWorkload(name, c, dir, meta, startAt, proxy) {
  const send = proxy?.sendPinned ?? makeSender(name, c);
  const rec = fs.createWriteStream(path.join(dir, "client.jsonl"));
  await sleep(startAt - now());
  const runStart = now();
  const switching = scenario.switch ? applySwitch(c, meta, runStart) : null;

  const sendOne = (req, extra = {}) => {
    const { method } = req;
    const seq = req.id - 1;
    const tag = tagOfReq(req);
    const body = { jsonrpc: "2.0", id: req.id, method, params: req.params };
    const tSend = now();
    const atBlock = req.atBlock ?? null;
    const headAtSend = REAL ? realHead : trueHead(tSend);
    return send(body).then((r) => {
      const tRecv = now();
      const headAtRecv = REAL ? realHead : trueHead(tRecv);
      const result = r.json && !Array.isArray(r.json) ? r.json.result : undefined;
      const error = r.json && !Array.isArray(r.json) ? r.json.error : undefined;
      // rpc_ok: a JSON-RPC result arrived. ok: that result also passed the checks below.
      const rpcOk = r.status === 200 && result !== undefined && !error;
      let dataProblem = null;
      if (rpcOk && method === "eth_getTransactionReceipt" && result === null) dataProblem = "null_receipt";
      if (!REAL && rpcOk && method === "eth_getLogs" && req.expectLogs) dataProblem = checkLogs(result, req);
      if (rpcOk && method === "eth_chainId" && result !== hex(CHAINS[0])) dataProblem = "wrong_chain";
      if (rpcOk && method === "eth_sendRawTransaction" && result !== txHash(req.params[0])) dataProblem = "wrong_tx_hash";
      if (rpcOk && r.json.id !== req.id) dataProblem = "wrong_id";
      // A read at a fixed block must be answered at that block; it is not a freshness sample.
      if (!REAL && rpcOk && atBlock !== null && servedBlock(method, result) !== atBlock) dataProblem = "wrong_block";
      const ok = rpcOk && !dataProblem;
      const served = ok && atBlock === null ? servedBlock(method, result) : null;
      rec.write(JSON.stringify({ seq, method, tag, ...extra, ...(atBlock !== null ? { at_block: atBlock } : {}), t_send: tSend, t_recv: tRecv,
        latency_ms: tRecv - tSend, since_ready_ms: tSend - runStart, status: r.status, rpc_ok: rpcOk, ok, error: error ? { code: error.code, message: String(error.message).slice(0, 160) } : (ok ? undefined : (r.text ?? "non-jsonrpc")),
        served_block: served, head_at_send: headAtSend, head_at_recv: headAtRecv, lag_blocks: served !== null ? headAtRecv - served : null,
        data_problem: dataProblem, winner: r.winner, result: method === "eth_sendRawTransaction" || WORKLOAD ? result : undefined }) + "\n");
      return ok;
    }).catch((e) => {
      const tRecv = now();
      const cause = e?.cause?.code || e?.name || String(e);
      rec.write(JSON.stringify({ seq, method, tag, ...extra, t_send: tSend, t_recv: tRecv, latency_ms: tRecv - tSend, since_ready_ms: tSend - runStart,
        status: 0, rpc_ok: false, ok: false, error: cause, head_at_send: headAtSend }) + "\n");
      return false;
    });
  };

  let requests;
  if (scenario.batch_size) {
    const count = Math.floor(DURATION_S * RATE / scenario.batch_size);
    const pending = [];
    for (let batch = 0; batch < count; batch++) {
      await sleep(runStart + batch * scenario.batch_size * 1000 / RATE - now());
      const reqs = Array.from({ length: scenario.batch_size }, (_, i) => {
        const { id, method, params } = buildRequest(batch * scenario.batch_size + i, scenario.method);
        return { jsonrpc: "2.0", id, method, params };
      });
      const tSend = now();
      pending.push(send(reqs).catch((e) => ({ status: 0, text: e?.cause?.code || e?.name || String(e) })).then(({ status, json, text }) => {
        const tRecv = now();
        const entries = new Map((Array.isArray(json) ? json : []).map((entry) => [entry?.id, entry]));
        for (const req of reqs) {
          const entry = entries.get(req.id);
          const ok = status === 200 && entry?.result !== undefined && !entry.error;
          rec.write(JSON.stringify({ seq: req.id - 1, method: req.method, tag: tagOfReq(req),
            batch, route_evidence: Boolean(entry?.lasso_meta?.executed_channel),
            t_send: tSend, t_recv: tRecv, since_ready_ms: tSend - runStart, latency_ms: tRecv - tSend,
            status, rpc_ok: ok, ok, error: ok ? undefined : entry?.error ?? text ?? "missing batch result" }) + "\n");
        }
      }));
    }
    await Promise.all(pending);
    requests = count * scenario.batch_size;
  } else if (scenario.backfill) {
    // Each pass walks its span window by window and moves on after a failed window, as an
    // indexer without its own retries would. Passes start on a fixed clock and may overlap.
    const { span, window, every_ms } = scenario.backfill;
    const perPass = Math.ceil(span / window);
    const passes = Math.max(1, Math.floor((DURATION_S * 1000) / every_ms));
    const runPass = async (pass) => {
      const wait = runStart + pass * every_ms - now();
      if (wait > 0) await sleep(wait);
      const from = headNow() - 10_000 - span;
      for (let w = 0; w < perPass; w++) {
        const lo = from + w * window;
        await sendOne(getLogs(pass * perPass + w, lo, Math.min(lo + window, from + span) - 1), { pass, window: w });
      }
    };
    await Promise.all(Array.from({ length: passes }, (_, pass) => runPass(pass)));
    requests = passes * perPass;
  } else {
    const plan = schedule();
    const pending = [];
    for (const { at, seq, method, nonce, burst } of plan) {
      const wait = runStart + at - now();
      if (wait > 0) await sleep(wait);
      pending.push(sendOne(buildRequest(seq, method, nonce), WORKLOAD ? { t_sched: runStart + at, burst } : {}));
    }
    await Promise.all(pending);
    if (plan.some((p) => p.method === "eth_sendRawTransaction")) await sleep(5000);
    requests = plan.length;
  }
  if (switching) await switching;
  await new Promise((r) => rec.end(r));
  return { run_start: runStart, run_end: now(), requests };
}

async function idleRun(name, c, dir, child) {
  // Time from process start to first successful RPC response on every chain, then pure idle.
  const t0 = child.startedAt;
  const firstOk = {};
  const deadline = now() + Number(process.env.ENDPOINT_WAIT_S || 120) * 1000;
  for (const chain of CHAINS) {
    while (!firstOk[chain]) {
      const failure = startupFailure(child);
      if (failure) throw new Error(failure);
      if (now() > deadline) throw new Error(`no successful eth_blockNumber on chain ${chain}`);
      try { const r = await postJson(`http://127.0.0.1:${c.port}${routeFor(c, chain)}`, { jsonrpc: "2.0", id: 1, method: "eth_blockNumber", params: [] }, 2000);
        if (r.status === 200 && r.json?.result) firstOk[chain] = now(); } catch {}
      if (!firstOk[chain]) await sleep(50);
    }
  }
  const samples = [];
  const idleStart = now();
  let prev = null;
  while (now() - idleStart < Number(process.env.IDLE_S || scenario.idle_s) * 1000) {
    const t = now();
    const s = processTree(child.pid);
    samples.push({ t, since_idle_s: (t - idleStart) / 1000, rss_mb: +(s.rss_kb / 1024).toFixed(1), cpu_s: s.cpu_s,
      cpu_pct: prev ? +((100 * (s.cpu_s - prev.cpu_s)) / ((t - prev.t) / 1000)).toFixed(2) : null, procs: s.procs });
    prev = { t, cpu_s: s.cpu_s };
    await sleep(10_000);
  }
  const first = Math.min(...Object.values(firstOk)), last = Math.max(...Object.values(firstOk));
  fs.writeFileSync(path.join(dir, "resources.json"), JSON.stringify({ start_to_first_success_ms: first - t0, start_to_all_chains_ms: last - t0, idle_start: idleStart, idle_end: now(), samples }, null, 2));
  return { start_to_first_success_ms: first - t0, start_to_all_chains_ms: last - t0, idle_start: idleStart, idle_end: now() };
}

// Every candidate is prepared (mocks up, proxy healthy) before any workload starts, then all
// workloads start at the same moment.
async function prepare(name) {
  const c = CANDIDATES[name];
  const dir = path.join(OUT, name);
  fs.mkdirSync(dir);
  const meta = { scenario: scenarioName, candidate: name, run_id: RUN_ID, rate: RATE, duration_s: DURATION_S, jitter: JITTER, seed: SEED, real: Boolean(REAL), idle_s: scenario.idle_s ?? null,
    upstreams: scenario.up, chains: CHAINS, switch_at_s: scenario.switch_at_s ?? null, switch: scenario.switch ?? null, then: scenario.then ?? null,
    blocks: BLOCKS, client: c.fallback ?? null, monitoring: c.monitoring ?? null,
    workload: WORKLOAD && { name: scenario.workload, spec_sha256: WORKLOAD.sha256, arrival_rate_per_s: scenario.arrival_rate_per_s ?? null, trace_sha256: traceSha(TRACE) },
    sends_every_ms: scenario.sends_every_ms ?? null, backfill: scenario.backfill ?? null, batch_size: scenario.batch_size ?? null };
  if (c.proxy === "lasso") {
    meta.learned_effect_modes = Object.fromEntries(LEARNED_EFFECT_MODES.map((key) =>
      [key, c.env?.[key] ?? process.env[key] ?? "on"]));
  }
  const ctx = { name, c, dir, meta, mock: null, proxy: null };
  try {
    await assertPortsFree(c);
    ctx.mock = await startMocks(name, c, dir);
    meta.mock_ready = now();
    if (c.proxy) {
      ctx.proxy = startProxy(name, c, dir);
      meta.proxy_started = ctx.proxy?.startedAt ?? now();
      meta.proxy_pid = ctx.proxy?.pid ?? null;
      if (c.proxy === "endpoint") printEndpointUpstreams(c);
      if (!scenario.idle_s) {
        meta.healthy_at = await waitHealthy(c, ctx.proxy);
        meta.start_to_healthy_ms = meta.healthy_at - meta.proxy_started;
        if (!REAL && scenarioName === "S5" && c.proxy === "lasso") {
          // Give only up2 client state latency evidence before measuring discovery of up1.
          const { id, method, params } = buildRequest(1_000_000, "eth_call");
          const url = `http://127.0.0.1:${c.port}${routeFor(c)}?provider=up2`;
          const { json } = await postJson(url, { jsonrpc: "2.0", id, method, params });
          if (json?.result === undefined) throw new Error("up2 did not answer the S5 setup call");
        }
      }
    }
  } catch (e) {
    meta.error = String(e?.stack || e);
  }
  return ctx;
}

async function execute({ name, c, dir, meta, proxy }, startAt) {
  if (meta.error) return;
  try {
    meta.load_avg_start = os.loadavg().map((x) => +x.toFixed(2));
    if (scenario.idle_s) return Object.assign(meta, await idleRun(name, c, dir, proxy));
    const s0 = proxy && processTree(proxy.pid);
    Object.assign(meta, await runWorkload(name, c, dir, meta, startAt, proxy));
    const s1 = proxy && processTree(proxy.pid);
    if (proxy) meta.resources_during_run = { rss_mb_end: +(s1.rss_kb / 1024).toFixed(1), cpu_s: +(s1.cpu_s - s0.cpu_s).toFixed(2) };
  } catch (e) {
    meta.error = String(e?.stack || e);
  }
}

async function finish({ name, dir, meta, mock, proxy }) {
  await stop(proxy);
  await stop(mock, 3000);
  meta.stopped_at = now();
  meta.load_avg_end = os.loadavg().map((x) => +x.toFixed(2));
  fs.writeFileSync(path.join(dir, "meta.json"), JSON.stringify(meta, null, 2));
  console.log(`${RUN_ID} ${name} done${meta.error ? " ERROR " + meta.error : ""}`);
}

// What a rerun needs to reproduce this run. Endpoint URLs and commands can carry keys, so they
// are never recorded.
function runIdentity() {
  const git = (...args) => {
    try { return execFileSync("git", ["-C", KIT, ...args], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }); } catch { return null; }
  };
  const lassoVersion = () => {
    try { return fs.readFileSync(path.join(process.env.LASSO_REL, "releases", "start_erl.data"), "utf8").trim().split(/\s+/)[1] ?? null; } catch { return null; }
  };
  const status = git("status", "--porcelain", "--", ".");
  return {
    kit: { commit: git("rev-parse", "HEAD")?.trim() ?? null, modified: status === null ? null : status.split("\n").filter(Boolean).map((l) => l.slice(3)) },
    lasso_version: candNames.some((n) => CANDIDATES[n].proxy === "lasso") ? lassoVersion() : null,
    node: process.version, platform: `${os.platform()}-${os.arch()}`,
    scenario: { name: scenarioName, ...scenario, up: REAL ? `${REAL.length} real endpoints, not recorded` : scenario.up },
    seed: SEED, rate_per_s: RATE, duration_s: DURATION_S, jitter: JITTER, client_timeout_ms: CLIENT_TIMEOUT_MS, chains: CHAINS,
    block_time_ms: BLOCK_TIME_MS, block_pattern: BLOCKS,
    settings: Object.fromEntries(["LASSO_PROBE_MS", "LASSO_MONITORING", "TRIAL_LEARNING_OFF", "IDLE_S", ...LEARNED_EFFECT_MODES]
      .filter((k) => process.env[k] !== undefined).map((k) => [k, process.env[k]])),
    endpoint: candNames.includes("endpoint") ? { url: "not recorded", started_by_kit: Boolean(process.env.ENDPOINT_CMD) } : null,
  };
}
fs.writeFileSync(path.join(OUT, "run.json"), JSON.stringify({ scenario: scenarioName, candidates: candNames, duration_s: DURATION_S, identity: runIdentity() }, null, 2));
const realPoller = REAL ? await pollRealHead() : null;
const ctxs = await Promise.all(candNames.map(prepare));
const startAt = now() + 250;
await Promise.all(ctxs.map((ctx) => execute(ctx, startAt)));
realPoller?.stop();
await Promise.all(ctxs.map(finish));
process.exit(ctxs.some((ctx) => ctx.meta.error) ? 1 : 0);
