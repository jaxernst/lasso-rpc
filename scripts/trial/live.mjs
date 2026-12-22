// Live comparison on Ethereum mainnet: Lasso, eRPC, a viem fallback client and each upstream alone,
// all through one recording proxy, on three app workloads pinned to agreed blocks.
// Usage: node live.mjs --help
import { spawn, execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import net from "node:net";
import crypto from "node:crypto";
import { fileURLToPath, pathToFileURL } from "node:url";
import { APPS as BASE_APPS, materialize, requestKey } from "./live/apps.mjs";
import { Recorder } from "./live/proxy.mjs";
import { SCORING, requestOutcome, actionOutcome, tally, verdict, callBreakdown, validateSummary } from "./live/score.mjs";
import { startMockUpstream } from "./live/mock-upstream.mjs";
import { HEAD_POLL, FaultInjector, answerHead, expandSchedule, headOutcome, isHeadRead, parseSpec, roundPlan } from "./live/faults.mjs";
import { exposureReport, outcomeRow, phaseReport } from "./live/injected-report.mjs";

const KIT = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(KIT, "../..");
const PINS = JSON.parse(fs.readFileSync(path.join(KIT, "live/pins.json"), "utf8"));
const CACHE = process.env.LIVE_CACHE || path.join(KIT, "results/.cache");

const HELP = `Live routing comparison on Ethereum mainnet.

Usage: scripts/trial/live.sh [--chain ethereum] [--rounds N] [--out DIR] [options]

Runs lasso, erpc, viem and direct-<upstream> through a recording proxy on three app workloads
(wallet-portfolio, dex-quote, lending-market), pinned to a block a few behind head each round,
and writes summary.json plus raw evidence. Read-only methods, public keyless upstreams only.

Options:
  --chain ethereum        Chain to run (only ethereum).
  --rounds N              Scored rounds (default 8; 3 with --pilot).
  --out DIR               Run directory. summary.json goes to DIR/summary.json.
  --candidates LIST       Comma list (default lasso,erpc,viem and direct-<slug> per upstream).
  --upstreams LIST        Comma list of upstream slugs (default publicnode,blockpi; also drpc).
  --pilot                 Small exploratory run: marked "scope": "pilot" and never written to
                          ROUTING_PROOF_OUTPUT.
  --gap-ms MS             Spacing between scheduled actions across all candidates (default 400).
  --max-dispatches N      Hard cap on upstream dispatches for the whole run (default 6000).
  --stop-after-rate-limits N  Stop the run once an upstream has asked to slow down N times (default 20).
  --settle-s S            Idle seconds after all candidates are healthy, before warm-up (default 30).
  --region TEXT           Host region recorded in the summary (default: host time zone).
  --mock                  Use two local mock upstreams instead of mainnet (kind "mock").
  -h, --help              Show this help.

Injected faults (kind "injected", never daily history):
  --mode injected         Run the real upstreams behind a fault-injecting proxy. Needs --faults and
                          --faulted; rounds come from the spec's phases. Refuses to start when
                          ROUTING_PROOF_OUTPUT or ROUTING_PROOF_DIR is set.
  --faults FILE           Fault spec (see live/faults.mjs): phases, each with rounds and faults keyed
                          by action and upstream.
  --faulted SLUG          The upstream in the faulted position for this run.
  --plan-only             Freeze the configs, workloads, scoring and fault schedule, print the plan
                          sha256 and exit without sending anything.
  --expect-plan SHA       Refuse to send anything unless the frozen plan has this sha256.

Environment:
  ROUTING_PROOF_OUTPUT    When set, summary.json is written to this path instead of DIR/summary.json
                          (a copy stays in the run directory). Ignored with --pilot.
  ROUTING_PROOF_DIR       When set, the run directory is created under it as <UTC time>-<scope>,
                          and --out is not needed.
  LASSO_ARCHIVE           Path to a local Lasso ${PINS.lasso.version} archive; it must match the pinned sha256.
  LIVE_CACHE              Where downloads and the viem install are kept (default scripts/trial/results/.cache).
  LIVE_HOLD_FILE          One path, or several separated by ":". Unset, nothing is checked. Every
                          forward to an upstream (held and delayed sends when released, eligibility
                          probes and reference reads included) first checks that none of them exists.
                          One that exists at start: the run sends nothing and exits 3. One that
                          appears mid-run: sending stops, the summary is written as an early stop
                          with inconclusive verdicts, and the run exits 3. The same in every mode.

Exit status: 0 when the run completes, whatever the verdicts; 1 when execution fails (a candidate
does not start, the runner crashes, or the summary cannot be written); 2 for bad arguments or a
plan that does not match --expect-plan; 3 when a LIVE_HOLD_FILE path exists at start or appears
during the run.`;

// Public keyless upstreams from config/profiles/public.yml, with the Lasso provider settings that
// profile ships for each.
const UPSTREAMS = {
  publicnode: {
    url: "https://ethereum-rpc.publicnode.com", label: "PublicNode",
    lasso: `      - id: "ethereum_publicnode"
        name: "PublicNode Ethereum"
        priority: 3
        url: "{{url}}"
        capabilities:
          unsupported_categories: [debug, trace, txpool, eip4844, filters]
          limits:
            history_from: {age: 128}
          error_rules:
            - code: -32701
              category: capability_violation
            - message_contains: "pruned"
              category: requires_archival`,
  },
  blockpi: {
    url: "https://ethereum.public.blockpi.network/v1/rpc/public", label: "BlockPI",
    lasso: `      - id: "ethereum_blockpi"
        name: "BlockPI Ethereum"
        priority: 7
        url: "{{url}}"
        capabilities:
          limits:
            max_block_range: 1024`,
  },
  drpc: {
    url: "https://eth.drpc.org", label: "dRPC",
    lasso: `      - id: "ethereum_drpc"
        name: "dRPC Ethereum"
        priority: 2
        url: "{{url}}"
        capabilities:
          limits:
            max_block_range: 10000
          error_rules:
            - code: 30
              message_contains: "timeout on the free tier"
              category: rate_limit
            - code: 30
              category: rate_limit
            - code: 35
              category: capability_violation`,
  },
};
const DEFAULT_UPSTREAMS = ["publicnode", "blockpi"];
const LEFT_OUT = {
  drpc: "eth.drpc.org failed the TLS handshake from the run host with both Node and curl on 2026-12-21, so it is not a default upstream",
};

// ---------- arguments ----------
function parseArgs(argv) {
  const o = { chain: "ethereum", pilot: false, mock: false, mode: "live", planOnly: false };
  const value = (i) => { if (argv[i + 1] === undefined) usage(`${argv[i]} needs a value`); return argv[i + 1]; };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "-h" || a === "--help") { console.log(HELP); process.exit(0); }
    else if (a === "--pilot") o.pilot = true;
    else if (a === "--mock") o.mock = true;
    else if (a === "--chain") o.chain = value(i++);
    else if (a === "--rounds") o.rounds = positive(value(i++), a);
    else if (a === "--out") o.out = value(i++);
    else if (a === "--candidates") o.candidates = value(i++).split(",").filter(Boolean);
    else if (a === "--upstreams") o.upstreams = value(i++).split(",").filter(Boolean);
    else if (a === "--gap-ms") o.gapMs = positive(value(i++), a);
    else if (a === "--max-dispatches") o.maxDispatches = positive(value(i++), a);
    else if (a === "--stop-after-rate-limits") o.stopAfterRateLimits = positive(value(i++), a);
    else if (a === "--settle-s") o.settleS = nonNegative(value(i++), a);
    else if (a === "--region") o.region = value(i++);
    else if (a === "--mode") o.mode = value(i++);
    else if (a === "--faults") o.faultsFile = value(i++);
    else if (a === "--faulted") o.faulted = value(i++);
    else if (a === "--plan-only") o.planOnly = true;
    else if (a === "--expect-plan") o.expectPlan = value(i++);
    else usage(`unknown argument ${a}`);
  }
  if (!["live", "injected"].includes(o.mode)) usage("--mode must be live or injected");
  const injected = o.mode === "injected";
  if (injected !== Boolean(o.faultsFile) || injected !== Boolean(o.faulted)) usage("--faults and --faulted go with --mode injected, and it needs both");
  if (injected) {
    for (const v of ["ROUTING_PROOF_OUTPUT", "ROUTING_PROOF_DIR"]) if (process.env[v]) usage(`injected runs never write daily history; unset ${v}`);
    if (o.rounds) usage("injected runs take their rounds from the spec's phases");
  }
  if (o.chain !== "ethereum") usage("only --chain ethereum is supported");
  o.upstreams ??= o.mock ? ["mock1", "mock2"] : DEFAULT_UPSTREAMS;
  for (const u of o.upstreams) if (!o.mock && !UPSTREAMS[u]) usage(`unknown upstream ${u}; known: ${Object.keys(UPSTREAMS).join(", ")}`);
  o.candidates ??= [...(o.mock ? [] : ["lasso", "erpc", "viem"]), ...o.upstreams.map((u) => `direct-${u}`)];
  for (const c of o.candidates) {
    if (!["lasso", "erpc", "viem"].includes(c) && !(c.startsWith("direct-") && o.upstreams.includes(c.slice(7)))) usage(`unknown candidate ${c}`);
  }
  if (injected) {
    let raw;
    try { raw = JSON.parse(fs.readFileSync(o.faultsFile, "utf8")); } catch (e) { usage(`cannot read --faults ${o.faultsFile}: ${e.message}`); }
    try { o.spec = parseSpec(raw, { upstreams: o.upstreams, faulted: o.faulted }); } catch (e) { usage(`fault spec: ${e.message}`); }
    o.rounds = o.spec.phases.reduce((n, p) => n + p.rounds, 0);
  }
  o.rounds ??= o.pilot ? 3 : 8;
  o.gapMs ??= o.mock ? 20 : 400;
  o.maxDispatches ??= 6000;
  o.stopAfterRateLimits ??= 20;
  o.settleS ??= o.mock ? 0 : o.pilot ? 15 : 30;
  if (!o.out && !process.env.ROUTING_PROOF_DIR) usage("give --out DIR or set ROUTING_PROOF_DIR");
  return o;
}
function usage(msg) { console.error(`${msg}\n\n${HELP}`); process.exit(2); }
class Refusal extends Error { constructor(message, exitCode) { super(message); this.exitCode = exitCode; } }
const holdFile = () => {
  const found = (process.env.LIVE_HOLD_FILE ?? "").split(":").find((p) => p && fs.existsSync(p));
  return found ? `hold file ${found} exists` : null;
};
function positive(v, name) { const n = Number(v); if (!Number.isInteger(n) || n < 1) usage(`${name} must be a positive integer`); return n; }
function nonNegative(v, name) { const n = Number(v); if (!Number.isFinite(n) || n < 0) usage(`${name} must be a number >= 0`); return n; }

// ---------- small helpers ----------
const t0 = performance.now();
// Unrounded, and shared with the proxy, so a dispatch and the answer it produced always compare in order.
const clock = () => performance.now() - t0;
const sleep = (ms) => new Promise((r) => setTimeout(r, Math.max(0, ms)));
const sha256 = (data) => crypto.createHash("sha256").update(data).digest("hex");
const fileSha = (f) => sha256(fs.readFileSync(f));
const HOME = os.homedir();
const sanitize = (text) => String(text)
  .split(HOME).join("~")
  .replace(/\b(?!127\.0\.0\.1\b)(\d{1,3}\.){3}\d{1,3}\b/g, "<ip>")
  .replace(/\b([0-9a-f]{1,4}:){4,7}[0-9a-f]{1,4}\b/gi, "<ip>");
function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.once("error", reject);
    s.listen(0, "127.0.0.1", () => { const { port } = s.address(); s.close(() => resolve(port)); });
  });
}
async function rpc(url, method, params = [], timeoutMs = 5000) {
  const r = await fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }), signal: AbortSignal.timeout(timeoutMs) });
  const j = await r.json();
  if (j.error) throw new Error(`${method}: ${j.error.code} ${j.error.message}`);
  return j.result;
}

const children = [];
function start(cmd, args, opts, logFile) {
  const out = fs.openSync(logFile, "a");
  const child = spawn(cmd, args, { ...opts, detached: true, stdio: ["ignore", out, out] });
  child.once("error", (e) => { child.spawnError = e; });
  children.push(child);
  return child;
}
const groupAlive = (pid) => { try { process.kill(-pid, 0); return true; } catch (e) { return e.code === "EPERM"; } };
async function stop(child, graceMs = 10_000) {
  if (!child?.pid || !groupAlive(child.pid)) return;
  try { process.kill(-child.pid, "SIGTERM"); } catch {}
  for (const end = Date.now() + graceMs; groupAlive(child.pid) && Date.now() < end;) await sleep(100);
  try { process.kill(-child.pid, "SIGKILL"); } catch {}
}
for (const [signal, code] of [["SIGINT", 130], ["SIGTERM", 143]]) {
  process.once(signal, async () => { await Promise.all(children.map((c) => stop(c, 2000))); process.exit(code); });
}

// ---------- pinned software ----------
async function download(url, dest) {
  const r = await fetch(url);
  if (!r.ok) throw new Error(`download failed: ${url} (HTTP ${r.status})`);
  fs.mkdirSync(path.dirname(dest), { recursive: true });
  fs.writeFileSync(dest + ".part", Buffer.from(await r.arrayBuffer()));
  fs.renameSync(dest + ".part", dest);
}
const lassoPlatform = () => ({ "darwin-arm64": "macos-aarch64", "linux-x64": "linux-x86_64", "linux-arm64": "linux-aarch64" })[`${process.platform}-${process.arch}`];
const erpcPlatform = () => ({ "darwin-arm64": "darwin_arm64", "darwin-x64": "darwin_x86_64", "linux-x64": "linux_x86_64", "linux-arm64": "linux_arm64" })[`${process.platform}-${process.arch}`];

// The Lasso release, unpacked into the run directory from an archive whose sha256 matches the pin.
async function lassoRelease(runDir) {
  const platform = lassoPlatform();
  const want = PINS.lasso.sha256[platform];
  if (!want) throw new Error(`no pinned Lasso archive for ${process.platform} ${process.arch}`);
  let archive = process.env.LASSO_ARCHIVE, source = "LASSO_ARCHIVE";
  if (!archive) {
    archive = path.join(CACHE, `lasso-${PINS.lasso.version}-${platform}.tar.gz`);
    source = PINS.lasso.url.replace("{platform}", platform);
    if (!fs.existsSync(archive)) await download(source, archive);
  }
  if (!fs.existsSync(archive)) throw new Error(`Lasso archive not found: ${archive}`);
  const got = fileSha(archive);
  if (got !== want) throw new Error(`Lasso archive sha256 ${got} does not match the pinned ${want}`);
  const dest = path.join(runDir, "release");
  fs.mkdirSync(dest, { recursive: true });
  execFileSync("tar", ["-xzf", archive, "-C", dest]);
  return { bin: path.join(dest, "lasso/bin/lasso"), dir: dest, version: PINS.lasso.version, sha256: got, archive: path.basename(archive), source: sanitize(source) };
}

async function erpcBinary() {
  const platform = erpcPlatform();
  const want = PINS.erpc.sha256[platform];
  if (!want) throw new Error(`no pinned eRPC binary for ${process.platform} ${process.arch}`);
  const bin = path.join(CACHE, `erpc-${PINS.erpc.version}`, `erpc_${platform}`);
  if (!fs.existsSync(bin)) await download(PINS.erpc.url.replace("{platform}", platform), bin);
  const got = fileSha(bin);
  if (got !== want) throw new Error(`eRPC binary sha256 ${got} does not match the pinned ${want}`);
  fs.chmodSync(bin, 0o755);
  return { bin, version: PINS.erpc.version, sha256: got };
}

async function viemModule() {
  const dir = path.join(CACHE, `viem-${PINS.viem.version}`);
  const lockFile = path.join(dir, "package-lock.json");
  if (!fs.existsSync(lockFile)) {
    fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(path.join(dir, "package.json"), JSON.stringify({ name: "live-viem", private: true, type: "module" }));
    execFileSync("npm", ["install", "--ignore-scripts", "--no-audit", "--no-fund", `viem@${PINS.viem.version}`], { cwd: dir, stdio: "ignore" });
  }
  const entry = JSON.parse(fs.readFileSync(lockFile, "utf8")).packages["node_modules/viem"];
  if (entry?.version !== PINS.viem.version || entry?.integrity !== PINS.viem.integrity) throw new Error(`viem install in ${dir} does not match the pinned ${PINS.viem.version} integrity`);
  const viem = await import(pathToFileURL(path.join(dir, "node_modules/viem/_esm/index.js")));
  const chains = await import(pathToFileURL(path.join(dir, "node_modules/viem/_esm/chains/index.js")));
  return { viem, mainnet: chains.mainnet, version: entry.version, integrity: entry.integrity };
}

// ---------- candidate configuration ----------
const LASSO_PUBLIC = `---
name: Public RPC
slug: public
---
# Lasso requires a public profile at startup. This one points at a closed local port.
chains:
  ethereum:
    chain_id: 1
    providers:
      - id: "unused_local"
        url: "http://127.0.0.1:{{closed}}"
`;
// The ethereum chain settings from config/profiles/public.yml, without WebSocket (the recording
// proxy is HTTP only, as are the other candidates).
function lassoProfile(urls, upstreams) {
  const providers = upstreams.map((u) => UPSTREAMS[u]?.lasso.replace("{{url}}", urls[u]) ?? `      - id: "${u}"\n        url: "${urls[u]}"`).join("\n\n");
  return `---
name: Live trial
slug: trial
---
chains:
  ethereum:
    chain_id: 1
    name: "Ethereum Mainnet"
    block_time_ms: 12000
    monitoring:
      probe_interval_ms: 12000
      lag_alert_threshold_blocks: 5
    providers:
${providers}
`;
}

// eRPC's recommended starting point (docs.erpc.cloud/config/example, 0.7.0): network-scope
// timeout, retry and p70 hedge; upstream-scope retry and circuit breaker; in-memory cache.
function erpcConfig(port, urls, upstreams) {
  const ups = upstreams.map((u) => `      - id: ${u}\n        endpoint: ${urls[u]}\n        evm:\n          chainId: 1`).join("\n");
  return `logLevel: warn
server:
  listenV4: true
  httpHostV4: 127.0.0.1
  httpPortV4: ${port}
  waitAfterShutdown: 0s
metrics:
  enabled: false
database:
  evmJsonRpcCache:
    connectors:
      - id: hot
        driver: memory
    policies:
      - connector: hot
        finality: finalized
      - connector: hot
        finality: unfinalized
        ttl: 5s
projects:
  - id: main
    upstreams:
${ups}
    networkDefaults:
      failsafe:
        - matchMethod: "*"
          timeout:
            duration: 30s
          retry:
            maxAttempts: 3
          hedge:
            delay:
              quantile: 0.7
              min: 100ms
              max: 2s
            maxCount: 1
    upstreamDefaults:
      failsafe:
        - matchMethod: "*"
          retry:
            maxAttempts: 1
          circuitBreaker:
            failureThresholdCount: 20
            failureThresholdCapacity: 80
            halfOpenAfter: 5m
            successThresholdCount: 8
    networks:
      - architecture: evm
        evm:
          chainId: 1
        alias: ethereum
`;
}

// viem fallback over the upstreams in configured order, ranked by viem's own latency and stability
// sampling. One retry of the whole fallback chain and a 1 s per-attempt timeout, so a failover still
// fits inside the tightest workload deadline.
const VIEM_CONFIG = { rank: true, retryCount: 1, retryDelay: 50, attemptTimeoutMs: 1000 };

const REFERENCE_METHOD = "pinned reads: every eligible upstream, through an unfaulted proxy tag after the round, must return identical bytes at the round's block";
const HEAD_REFERENCE = "head reads: stale when below the highest head any upstream really returned through the proxy by the time the answer came back, minus headStaleBlocks";

function httpClient(url) {
  let id = 0;
  return async (method, params, signal) => {
    const r = await fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: ++id, method, params }), signal });
    const text = await r.text();
    let j;
    try { j = JSON.parse(text); } catch { throw new Error(`HTTP ${r.status}: not JSON`); }
    if (j?.error) throw new Error(`rpc ${j.error.code}: ${String(j.error.message).slice(0, 160)}`);
    if (!j || !("result" in j)) throw new Error(`HTTP ${r.status}: no result`);
    return j.result;
  };
}

async function waitFor(check, child, timeoutMs, what) {
  for (const end = Date.now() + timeoutMs; Date.now() < end;) {
    if (child?.spawnError) throw new Error(`${what} failed to start: ${child.spawnError.message}`);
    if (child && child.exitCode !== null) throw new Error(`${what} exited during startup (code ${child.exitCode})`);
    try { if (await check()) return; } catch {}
    await sleep(250);
  }
  throw new Error(`${what} did not become ready in ${timeoutMs / 1000} s`);
}

// ---------- the run ----------
async function main() {
  const o = parseArgs(process.argv.slice(2));
  const injected = o.mode === "injected";
  const scope = injected ? (o.mock ? "injected-mock" : "injected") : o.pilot ? "pilot" : o.mock ? "mock" : "daily";
  if (!o.planOnly && holdFile()) throw new Refusal(`refusing to send anything: ${holdFile()}`, 3);
  const APPS = injected && o.spec.headPoll ? [...BASE_APPS, HEAD_POLL] : BASE_APPS;
  const schedule = injected ? expandSchedule(o.spec, APPS, o.upstreams) : null;
  const startedAt = new Date();
  const loadAtStart = os.loadavg().map((x) => Math.round(x * 10) / 10);
  const runnerShas = Object.fromEntries(["live.mjs", "live/apps.mjs", "live/proxy.mjs", "live/score.mjs", "live/faults.mjs", "live/injected-report.mjs", "live/pins.json"].map((f) => [f, fileSha(path.join(KIT, f))]));
  const git = (...args) => { try { return execFileSync("git", ["-C", REPO, ...args], { encoding: "utf8" }).trim(); } catch { return null; } };
  const gitSha = git("rev-parse", "HEAD");
  const trialStatus = git("status", "--porcelain", "--", "scripts/trial");
  const gitDirty = trialStatus === null ? null : trialStatus !== "";
  const stamp = startedAt.toISOString().replace(/[-:]/g, "").replace(/\.\d+Z$/, "Z");
  const runDir = path.resolve(process.env.ROUTING_PROOF_DIR ? path.join(process.env.ROUTING_PROOF_DIR, `${stamp}-${scope}`) : o.out);
  if (fs.existsSync(runDir) && fs.readdirSync(runDir).length) throw new Error(`run directory is not empty: ${runDir}`);
  for (const d of ["frozen", "logs", "run-config"]) fs.mkdirSync(path.join(runDir, d), { recursive: true });
  const say = (msg) => console.log(`${new Date().toISOString().slice(11, 19)} ${msg}`);
  const command = sanitize(["scripts/trial/live.sh", ...process.argv.slice(2)].join(" "));
  say(`run directory ${sanitize(runDir)}`);

  // Upstreams: real endpoints, or local mocks. The second mock is slower and answers every 7th
  // read wrongly; a mock slug starting with "dead" points at a closed port.
  const mocks = [];
  const upstreamUrl = {};
  if (o.mock) {
    for (const [i, u] of o.upstreams.entries()) {
      if (u.startsWith("dead")) { upstreamUrl[u] = `http://127.0.0.1:${await freePort()}`; continue; }
      const m = await startMockUpstream({ latencyMs: 5 + 15 * i, wrongEvery: i === 1 ? 7 : 0, ...(injected ? { blockMs: 250 } : {}) });
      mocks.push(m);
      upstreamUrl[u] = m.url;
    }
  } else for (const u of o.upstreams) upstreamUrl[u] = UPSTREAMS[u].url;

  const injector = injected ? new FaultInjector({ spec: o.spec, schedule }) : null;
  const recorder = new Recorder({
    logFile: path.join(runDir, "calls.ndjson"), throttleFile: path.join(runDir, "throttles.ndjson"), maxDispatches: o.maxDispatches, clock,
    faults: injector, guard: holdFile,
  });
  const proxied = {};
  for (const tag of [...o.candidates, "eligibility", "reference"]) {
    proxied[tag] = {};
    for (const u of o.upstreams) proxied[tag][u] = await recorder.listen(tag, u, upstreamUrl[u]);
  }

  let release = null, erpc = null, viemPkg = null;
  const cleanup = async () => {
    await Promise.all(children.map((c) => stop(c)));
    await recorder.close().catch(() => {});
    await Promise.all(mocks.map((m) => m.close()));
    if (release) fs.rmSync(release.dir, { recursive: true, force: true });
  };

  try {
    // Frozen plan, then pinned software, before the first request to any upstream. Frozen files are
    // canonical: proxy URLs and ports appear as placeholders, so the same settings always hash the
    // same. Every requested upstream stays in the configs even if it later fails eligibility.
    const frozen = {};
    const freeze = (name, text) => { fs.writeFileSync(path.join(runDir, "frozen", name), text); frozen[name] = sha256(text); };
    const placeholders = Object.fromEntries(o.upstreams.map((u) => [u, `{{proxy:${u}}}`]));
    if (o.candidates.includes("lasso")) {
      freeze("lasso-trial.yml", lassoProfile(placeholders, o.upstreams));
      freeze("lasso-public.yml", LASSO_PUBLIC);
    }
    if (o.candidates.includes("erpc")) freeze("erpc.yaml", erpcConfig("{{port}}", placeholders, o.upstreams));
    if (o.candidates.includes("viem")) freeze("viem.json", JSON.stringify({ transport: "fallback", order: o.upstreams, ...VIEM_CONFIG }, null, 2) + "\n");
    freeze("scoring.json", JSON.stringify({ ...SCORING, deadlinesMs: Object.fromEntries(APPS.map((a) => [a.id, a.deadlineMs])), ...(injected ? { headStaleBlocks: o.spec.headStaleBlocks, headReference: HEAD_REFERENCE } : {}), code: { "live/score.mjs": runnerShas["live/score.mjs"], "live/apps.mjs": runnerShas["live/apps.mjs"] } }, null, 2) + "\n");
    freeze("workloads.json", JSON.stringify(APPS.map((a) => ({ id: a.id, label: a.label, source: a.source, deadlineMs: a.deadlineMs, actions: a.actions.map((stages) => materialize(stages, "{block}")) })), null, 2) + "\n");
    const caps = {
      gapMs: o.gapMs, maxClientActionsPerSecond: Math.round(10_000 / o.gapMs) / 10, maxDispatches: o.maxDispatches,
      stopAfterRateLimits: o.stopAfterRateLimits, rounds: o.rounds, methods: ["eth_call", "eth_getBalance", "eth_blockNumber", "eth_chainId"],
    };
    if (injected) {
      freeze("faults.json", JSON.stringify({ ...o.spec, faulted: o.faulted }, null, 2) + "\n");
      freeze("schedule.json", JSON.stringify(schedule, null, 2) + "\n");
    }
    freeze("plan.json", JSON.stringify({
      scope, mode: o.mode, chain: o.chain, candidates: o.candidates, upstreams: o.upstreams, ...(injected ? { faulted: o.faulted, scenario: o.spec.id } : {}),
      caps, settleS: o.settleS, order: "per round: workloads rotate; within each action the candidate order rotates (Latin square)", runner: runnerShas,
    }, null, 2) + "\n");
    const sums = Object.entries(frozen).map(([f, h]) => `${h}  ${f}`).join("\n") + "\n";
    fs.writeFileSync(path.join(runDir, "frozen/SHA256SUMS"), sums);
    const frozenSha256 = sha256(sums);
    say(`frozen plan ${frozenSha256}`);
    if (o.expectPlan && o.expectPlan !== frozenSha256) throw new Refusal(`frozen plan ${frozenSha256} does not match --expect-plan ${o.expectPlan}; nothing was sent`, 2);
    if (o.planOnly) { await cleanup(); console.log(frozenSha256); return; }
    const configString = (...names) => names.map((n) => `${n} sha256:${frozen[n]}`).join(", ");

    if (o.candidates.includes("lasso")) release = await lassoRelease(runDir);
    if (o.candidates.includes("erpc")) erpc = await erpcBinary();
    if (o.candidates.includes("viem")) viemPkg = await viemModule();
    const ports = { lasso: await freePort(), lassoDist: await freePort(), lassoClosed: await freePort(), erpc: await freePort() };
    const runConfig = (name, text) => fs.writeFileSync(path.join(runDir, "run-config", name), text);
    const withProxies = (text, tag) => o.upstreams.reduce((t, u) => t.replaceAll(`{{proxy:${u}}}`, proxied[tag][u]), text);
    if (release) {
      runConfig("lasso-trial.yml", withProxies(lassoProfile(placeholders, o.upstreams), "lasso"));
      runConfig("lasso-public.yml", LASSO_PUBLIC.replace("{{closed}}", ports.lassoClosed));
    }
    if (erpc) runConfig("erpc.yaml", withProxies(erpcConfig(ports.erpc, placeholders, o.upstreams), "erpc"));

    // Eligibility: each upstream must answer chain id 1, a head, and a pinned state read.
    const eligibility = [];
    for (const u of o.upstreams) {
      try {
        const chainId = await rpc(proxied.eligibility[u], "eth_chainId");
        if (chainId !== "0x1") throw new Error(`chain id ${chainId}`);
        const head = Number(await rpc(proxied.eligibility[u], "eth_blockNumber"));
        const [probe] = materialize(APPS[0].actions[0], "0x" + (head - 3).toString(16))[0];
        await rpc(proxied.eligibility[u], probe.method, probe.params, 10_000);
        eligibility.push({ slug: u, eligible: true });
      } catch (e) {
        eligibility.push({ slug: u, eligible: false, reason: sanitize(e.message) });
      }
    }
    const eligible = eligibility.filter((e) => e.eligible).map((e) => e.slug);
    for (const e of eligibility) say(`upstream ${e.slug}: ${e.eligible ? "eligible" : `not eligible (${e.reason})`}`);
    const gaps = eligibility.filter((e) => !e.eligible).map((e) => `upstream ${e.slug} was not eligible: ${e.reason}`);
    if (eligible.length < 2) gaps.push("fewer than two eligible upstreams, so no comparison ran");
    // An ineligible upstream drops its direct candidate; the routers keep it configured, as frozen.
    const candidates = o.candidates.filter((c) => !c.startsWith("direct-") || eligible.includes(c.slice(7)));
    const runnable = eligible.length >= 2;

    // Start the candidates.
    const clients = {};
    let measureStartMs = Infinity;
    if (runnable) {
      for (const c of candidates.filter((x) => x.startsWith("direct-"))) clients[c] = httpClient(proxied[c][c.slice(7)]);
      if (release) {
        const data = path.join(runDir, "lasso-data");
        fs.mkdirSync(path.join(data, "config/profiles"), { recursive: true });
        fs.copyFileSync(path.join(runDir, "run-config/lasso-public.yml"), path.join(data, "config/profiles/public.yml"));
        fs.copyFileSync(path.join(runDir, "run-config/lasso-trial.yml"), path.join(data, "config/profiles/trial.yml"));
        const env = {
          ...process.env, LASSO_DATA_DIR: data, SECRET_KEY_BASE: crypto.randomBytes(64).toString("base64"), PHX_HOST: "localhost",
          LASSO_NODE_ID: "live-trial", PORT: String(ports.lasso),
          RELEASE_NODE: `lasso_live_${process.pid}@127.0.0.1`, RELEASE_COOKIE: crypto.randomBytes(16).toString("hex"),
          ERL_AFLAGS: `-kernel inet_dist_listen_min ${ports.lassoDist} inet_dist_listen_max ${ports.lassoDist}`,
        };
        const child = start(release.bin, ["start"], { env, cwd: runDir }, path.join(runDir, "logs/lasso.log"));
        const url = `http://127.0.0.1:${ports.lasso}/rpc/profile/trial/ethereum`;
        await waitFor(async () => (await rpc(url, "eth_chainId", [], 2000)) === "0x1", child, 120_000, "lasso");
        clients.lasso = httpClient(url);
        say("lasso ready");
      }
      if (erpc) {
        const child = start(erpc.bin, ["--require-config", "--config", path.join(runDir, "run-config/erpc.yaml"), "start"], { cwd: runDir }, path.join(runDir, "logs/erpc.log"));
        const url = `http://127.0.0.1:${ports.erpc}/main/evm/1`;
        await waitFor(async () => (await rpc(url, "eth_chainId", [], 2000)) === "0x1", child, 120_000, "erpc");
        clients.erpc = httpClient(url);
        say("erpc ready");
      }
      if (viemPkg) {
        const { createPublicClient, fallback, http } = viemPkg.viem;
        const client = createPublicClient({
          chain: viemPkg.mainnet,
          transport: fallback(o.upstreams.map((u) => http(proxied.viem[u], { timeout: VIEM_CONFIG.attemptTimeoutMs })), { rank: VIEM_CONFIG.rank, retryCount: VIEM_CONFIG.retryCount, retryDelay: VIEM_CONFIG.retryDelay }),
        });
        clients.viem = (method, params) => client.request({ method, params });
        await client.request({ method: "eth_chainId", params: [] });
        say("viem ready");
      }
      if (o.settleS) { say(`settling ${o.settleS} s`); await sleep(o.settleS * 1000); }
    }

    // One request through a candidate, with the client giving up after SCORING.clientGiveUpMs.
    const send = async (cand, req) => {
      const sentMs = clock();
      const abort = new AbortController();
      let timer;
      const giveUp = new Promise((_, reject) => { timer = setTimeout(() => { abort.abort(); reject(new Error("client gave up")); }, SCORING.clientGiveUpMs); });
      try {
        const result = await Promise.race([clients[cand](req.method, req.params, abort.signal), giveUp]);
        const text = JSON.stringify(result);
        const head = answerHead(req.method, req.params, result);
        return { method: req.method, key: requestKey(req.method, req.params), sentMs, ms: clock() - sentMs, sha: sha256(text), bytes: text.length, error: null, ...(head !== undefined ? { head } : {}) };
      } catch (e) {
        return { method: req.method, key: requestKey(req.method, req.params), sentMs, ms: clock() - sentMs, sha: null, bytes: 0, error: sanitize(e.shortMessage ?? e.message).slice(0, 200) };
      } finally { clearTimeout(timer); }
    };
    const runAction = async (cand, stages) => {
      const answers = [];
      for (const stage of stages) {
        const got = await Promise.all(stage.map((r) => send(cand, r)));
        answers.push(...got);
        if (got.some((a) => a.error)) break;
      }
      return { answers, doneMs: clock() };
    };

    // Picks the round's block: a few behind the lowest head the upstreams report.
    // In an injected run every round gets a block no earlier round used, so each request key
    // belongs to one round and late retries keep their round's faults.
    const usedBlocks = new Set();
    const pickBlock = async () => {
      for (let tries = 0; ; tries++) {
        await sleep(recorder.pauseLeftMs());
        const heads = await Promise.all(eligible.map((u) => rpc(proxied.reference[u], "eth_blockNumber").then(Number)));
        const block = Math.min(...heads) - 3;
        if (!injector || !usedBlocks.has(block)) { usedBlocks.add(block); return "0x" + block.toString(16); }
        if (tries >= 10) throw new Error(`the upstream heads did not pass block ${block}`);
        await sleep(o.mock ? 100 : 3000);
      }
    };
    let stopReason = null;
    // A hold file overrides any other reason, since it may be what made a read fail.
    const checkStop = () => {
      if (recorder.haltReason) stopReason = `halted: ${recorder.haltReason}`;
      if (stopReason) return true;
      if (recorder.total >= o.maxDispatches) stopReason = `dispatch budget of ${o.maxDispatches} spent`;
      for (const [u, n] of Object.entries(recorder.rateLimits)) if (n >= o.stopAfterRateLimits) stopReason = `upstream ${u} asked to slow down ${n} times`;
      for (const [u, s] of Object.entries(recorder.retryAfterS)) if (s > 60) stopReason = `upstream ${u} asked for a ${s} s pause`;
      return Boolean(stopReason);
    };

    // A round sends every action of every workload to every candidate on an open-loop schedule.
    const runRound = async (round, workloadActions) => {
      const block = await pickBlock();
      const plan = roundPlan(APPS, round, workloadActions);
      injector?.beginRound(round, plan.map((p) => ({ seq: p.seq, keys: materialize(p.app.actions[p.a], block).flat().map((r) => requestKey(r.method, r.params)) })), clock());
      const slots = [];
      for (const { app, a, seq } of plan) {
        const rot = (round + a) % candidates.length;
        for (const cand of [...candidates.slice(rot), ...candidates.slice(0, rot)]) slots.push({ app, a, seq, cand });
      }
      const startMs = clock() + 200;
      const pending = [];
      for (const [i, s] of slots.entries()) {
        const scheduledMs = startMs + i * o.gapMs;
        await sleep(scheduledMs - clock());
        if (checkStop()) break;
        const stages = materialize(s.app.actions[s.a], block);
        pending.push(runAction(s.cand, stages).then((r) => ({ round, block, workload: s.app.id, action: s.a, seq: s.seq, candidate: s.cand, scheduledMs, stages, ...r })));
      }
      const done = await Promise.all(pending);
      return { block, startMs, done };
    };

    // Reference answers: every eligible upstream, through the reference tag, must return the same bytes.
    const references = async (done) => {
      const unique = new Map();
      for (const d of done) for (const r of d.stages.flat()) { const k = requestKey(r.method, r.params); if (k && !isHeadRead(r.method, r.params)) unique.set(k, r); }
      const out = {};
      for (const [key, r] of unique) {
        await sleep(recorder.pauseLeftMs());
        const got = await Promise.all(eligible.map((u) => rpc(proxied.reference[u], r.method, r.params, 15_000).then((x) => sha256(JSON.stringify(x)), (e) => ({ error: sanitize(e.message).slice(0, 160) }))));
        const agreed = got.every((g) => typeof g === "string" && g === got[0]);
        out[key] = agreed ? { agreed, sha: got[0] } : { agreed, answers: got };
        await sleep(o.mock ? 0 : 100);
      }
      return out;
    };

    const actions = [], sends = Object.fromEntries(candidates.map((c) => [c, []]));
    const refLog = fs.openSync(path.join(runDir, "references.ndjson"), "a");
    const reqLog = fs.openSync(path.join(runDir, "requests.ndjson"), "a");
    let roundsDone = 0, rateLimitsSeen = 0, backoffs = 0;
    if (runnable) {
      say("warm-up round (not scored)");
      try { await runRound(0, 1); } catch (e) { stopReason = `could not read upstream heads: ${sanitize(e.message)}`; checkStop(); }
      measureStartMs = clock();
      for (let round = 1; round <= o.rounds && !checkStop(); round++) {
        let block, done;
        try { ({ block, done } = await runRound(round, Infinity)); } catch (e) { stopReason = `could not read upstream heads: ${sanitize(e.message)}`; checkStop(); break; }
        const refs = await references(done);
        for (const [key, ref] of Object.entries(refs)) fs.writeSync(refLog, JSON.stringify({ round, block, key, ...ref }) + "\n");
        for (const d of done) {
          const deadlineMs = APPS.find((a) => a.id === d.workload).deadlineMs;
          const outcomes = d.answers.map((a) => (injector && headOutcome(a, injector.realHeads, o.spec.headStaleBlocks)) ?? requestOutcome(a, refs[a.key]));
          const latencyMs = Math.round(d.doneMs - d.scheduledMs);
          const outcome = actionOutcome(outcomes, d.doneMs - d.scheduledMs, deadlineMs);
          const record = { round, block, workload: d.workload, action: d.action, seq: d.seq, candidate: d.candidate, scheduledMs: d.scheduledMs, latencyMs, outcome, doneAt: d.doneMs,
            requests: d.answers.map((a, i) => ({ method: a.method, key: a.key, sentLagMs: Math.round(a.sentMs - d.scheduledMs), ms: Math.round(a.ms), bytes: a.bytes, sha: a.sha, error: a.error, outcome: outcomes[i], ...(a.head !== undefined ? { head: a.head } : {}), sentAt: a.sentMs, doneAt: a.sentMs + a.ms })) };
          actions.push(record);
          fs.writeSync(reqLog, JSON.stringify(record) + "\n");
          for (const a of d.answers) sends[d.candidate].push({ key: a.key, workload: d.workload });
        }
        roundsDone = round;
        const tallyNow = Object.values(recorder.rateLimits).reduce((x, y) => x + y, 0);
        const useful = done.length ? actions.filter((x) => x.round === round && x.outcome === "useful").length : 0;
        say(`round ${round}/${o.rounds} block ${Number(block)}: ${done.length} actions, ${useful} useful, ${recorder.total} dispatches so far`);
        if (tallyNow > rateLimitsSeen && round < o.rounds) {
          const wait = Math.min(60, 5 * 2 ** backoffs++);
          say(`upstreams asked to slow down ${tallyNow - rateLimitsSeen} times; backing off ${wait} s`);
          await sleep(wait * 1000);
        }
        rateLimitsSeen = tallyNow;
      }
    }
    fs.closeSync(refLog);
    fs.closeSync(reqLog);
    const measureEndMs = clock();

    // Stop the candidates before reading the log, so every dispatch is in it.
    await Promise.all(children.map((c) => stop(c)));
    const liveCounts = { ...recorder.counts };
    const liveForwarded = { ...recorder.forwarded };
    const forwardedTotal = recorder.total;
    const refused = recorder.refused;
    await recorder.close();
    const dispatches = fs.readFileSync(path.join(runDir, "calls.ndjson"), "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l)).filter((d) => !d.refused);

    // Score.
    const workloadIds = APPS.map((a) => a.id);
    const breakdown = {}, crossCheck = {};
    for (const c of candidates) {
      const mine = dispatches.filter((d) => d.tag === c);
      breakdown[c] = callBreakdown(mine, { sends: sends[c], measureStartMs, workloads: workloadIds });
      const categorized = breakdown[c].setup + Object.values(breakdown[c].perWorkload).reduce((s, w) => s + w.request + w.retry + w.hedge + w.probe, 0);
      const forwardedLines = mine.filter((d) => d.fwd).length;
      crossCheck[c] = {
        proxyCounter: liveCounts[c] ?? 0, logLines: mine.length, categorized, forwardedCounter: liveForwarded[c] ?? 0, forwardedLines,
        ok: (liveCounts[c] ?? 0) === mine.length && mine.length === categorized && (liveForwarded[c] ?? 0) === forwardedLines,
      };
    }
    const forwardedLogged = dispatches.filter((d) => d.fwd).length;
    const callGaps = candidates.filter((c) => !crossCheck[c].ok).map((c) => `${c} call counts disagree (counter ${crossCheck[c].proxyCounter}, log ${crossCheck[c].logLines}, categorized ${crossCheck[c].categorized}, forwarded ${crossCheck[c].forwardedCounter} vs ${crossCheck[c].forwardedLines} logged)`);
    if (forwardedLogged !== forwardedTotal) callGaps.push(`forwarded calls disagree (counter ${forwardedTotal}, log ${forwardedLogged})`);
    const runGaps = [...gaps, ...callGaps];
    if (recorder.haltReason) stopReason = `halted: ${recorder.haltReason}`;
    if (stopReason) runGaps.push(`run stopped early: ${stopReason}`);
    // An injected run's verdicts cover its first faulted phase; the other phases are in `phases`.
    const primary = injected ? schedule.phases.find((p) => p.faults > 0) : null;
    const primaryRounds = primary ? new Set(primary.rounds) : null;
    const scored = primary ? actions.filter((x) => primaryRounds.has(x.round)) : actions;
    const scoredRounds = primary ? primary.rounds.filter((r) => r <= roundsDone).length : roundsDone;
    if (scoredRounds < SCORING.minRounds) runGaps.push(`${scoredRounds} scored rounds, under ${SCORING.minRounds}`);
    if (o.pilot) runGaps.push("pilot run");
    const primaryBreakdown = primary && Object.fromEntries(candidates.map((c) => [c, callBreakdown(dispatches.filter((d) => d.tag === c && d.at && primaryRounds.has(d.at.round)), {
      sends: scored.filter((x) => x.candidate === c).flatMap((x) => x.requests.map((r) => ({ key: r.key, workload: x.workload }))), measureStartMs: -Infinity, workloads: workloadIds,
    })]));
    const workloads = APPS.map((app) => {
      const results = candidates.map((c) => {
        const mine = scored.filter((x) => x.workload === app.id && x.candidate === c);
        const t = tally(mine);
        const b = (primaryBreakdown ?? breakdown)[c].perWorkload[app.id];
        const extra = primary ? (({ scheduled, neverSent, verified, p95Descriptive, windows }) => ({ scheduled, neverSent, verified, p95Descriptive, windows }))(outcomeRow(c, mine, primary.rounds.length * app.actions.length)) : {};
        return { candidate: c, total: t.total, useful: t.useful, late: t.late, wrong: t.wrong, errors: t.errors, p50Ms: t.p50Ms, p95Ms: t.p95Ms,
          calls: b.request + b.retry + b.hedge + b.probe, unverifiable: t.unverifiable, usefulByRound: t.usefulByRound, usefulRoundSd: t.usefulRoundSd, callsBreakdown: b, ...extra };
      });
      const v = verdict(results, runGaps);
      return { id: app.id, label: app.label, source: app.source, deadlineMs: app.deadlineMs, verdict: v.verdict, reason: v.reason, winners: v.winners, fixUrl: null, results };
    });

    const cand = (id) => {
      if (id === "lasso") return { id, label: "Lasso, default route", version: PINS.lasso.version, config: configString("lasso-trial.yml", "lasso-public.yml") };
      if (id === "erpc") return { id, label: "eRPC, recommended failsafe config", version: PINS.erpc.version, config: configString("erpc.yaml") };
      if (id === "viem") return { id, label: "viem fallback transport, ranked", version: PINS.viem.version, config: configString("viem.json") };
      const slug = id.slice(7);
      return { id, label: `${UPSTREAMS[slug]?.label ?? slug} alone`, version: o.mock ? "local mock" : "public endpoint", config: o.mock ? "local mock upstream" : `client posts straight to ${UPSTREAMS[slug].url}` };
    };
    const candidateRows = candidates.map((id) => ({ ...cand(id), setupCalls: breakdown[id].setup, totalCalls: breakdown[id].total }));
    const region = o.region ?? process.env.LIVE_REGION ?? `${Intl.DateTimeFormat().resolvedOptions().timeZone} (host time zone)`;
    const methodology = [
      `${roundsDone} scored rounds after one unscored warm-up round. Each round pins every request to one block, three below the lowest head the upstreams report, shared by all candidates.`,
      `Actions are scheduled open-loop every ${o.gapMs} ms across all candidates; workloads rotate each round and the candidate order rotates for every action. Latency and deadlines run from the scheduled send time; stages within an action run one after another as the app does.`,
      `An action is useful when every answer matches the bytes all upstreams agree on at that block and it finishes within the workload deadline; late when correct but slower; wrong when any answer differs; an error when any request fails or takes over ${SCORING.clientGiveUpMs / 1000} s. Actions whose answers the upstreams did not agree on are unverifiable and left out of totals.`,
      `calls counts every dispatch the recording proxy forwarded for a candidate during measurement, including probes (shared out across workloads), retries and hedges; setup and warm-up dispatches are reported per candidate as setupCalls.`,
      `Verdicts compare useful shares with a two-proportion test (|z| > ${SCORING.z} and at least ${SCORING.minEffect * 100} points); fewer than ${SCORING.minRounds} rounds or ${SCORING.minActions} actions per candidate, more than ${SCORING.maxUnverifiableShare * 100}% unverifiable, an early stop, an ineligible upstream or a call-count mismatch make the verdict inconclusive.`,
      `Configs and scoring are frozen with sha256 before the first request. Read-only methods, at most ${caps.maxClientActionsPerSecond} client actions per second, at most ${o.maxDispatches} upstream dispatches, stop after ${o.stopAfterRateLimits} rate-limit answers from one upstream; a real 429 with Retry-After pauses every send to that upstream for the full pause.`,
      ...(injected ? [
        `Injected faults: the recording proxy holds, delays or answers locally according to a schedule keyed by round, action and upstream, frozen with sha256 before the first request and identical for every candidate. A held request is forwarded at most once, never when the candidate gave up; a lagged head read is a real earlier reply from the same upstream, and pinned reads are never lagged.`,
        `Faults touch only requests that one app action owns. Health checks, probes and reads several actions share pass through untouched and are counted, so health checks to the faulted upstream still succeed during a fault; a provider-wide outage is a separate scenario. A batch whose reads do not all belong to one action is left wholly untouched and its reason recorded.`,
        `Verdicts and workload totals cover the ${primary.name} phase (rounds ${primary.rounds[0]}-${primary.rounds.at(-1)}); phases lists every phase with its onset, recurring-burst and later actions apart and two-layer call cost; the other phases are too short for a verdict and are descriptive only. The fault phase starts on a warm system: its onset is the first fault onset (warm system), its later bursts are recurring bursts, and neither is a cold start.`,
        `exposure judges each read one action owns, per fault and candidate. Exposed: a dispatch for it met the fault before the read completed; then useful is a recovery, late a late recovery, an error a failure, and a wrong answer a silent error. Avoided: before completing, it went only to a healthy upstream, after this candidate had already met the fault in the phase; wrong answers there are listed apart. Anything else, a read never sent, sent only in a mixed batch, or sent to the faulted upstream only after it completed, is unexercised and supports no claim. Lag is unexercised when the upstream has no earlier head to replay. ${HEAD_REFERENCE}.`,
        `calls counts candidate dispatches to the proxy, including those a fault absorbed; forwarded counts what reached the real upstreams.`,
      ] : []),
    ].join(" ");
    const provenance = {
      command, gitSha, gitDirty, node: process.version, os: `${process.platform} ${process.arch} ${os.release()}`, cpus: os.cpus().length, region, scope,
      loadAverage: { start: loadAtStart, end: os.loadavg().map((x) => Math.round(x * 10) / 10) },
      runner: runnerShas,
      lasso: release && { version: release.version, archive: release.archive, sha256: release.sha256, source: release.source },
      erpc: erpc && { version: erpc.version, binary: path.basename(erpc.bin), sha256: erpc.sha256 },
      viem: viemPkg && { version: viemPkg.version, integrity: viemPkg.integrity },
      upstreams: eligibility.map((e) => ({ ...e, url: o.mock ? "local mock" : UPSTREAMS[e.slug].url })),
      leftOut: o.mock ? [] : Object.entries(LEFT_OUT).filter(([u]) => !o.upstreams.includes(u)).map(([slug, reason]) => ({ slug, url: UPSTREAMS[slug].url, reason })),
      frozen, frozenSha256, caps, refusedDispatches: refused, rateLimits: recorder.rateLimits, realThrottles: recorder.realThrottles, stopReason, crossCheck,
      forwarded: { total: forwardedTotal, logged: forwardedLogged, byTag: liveForwarded },
      measureWindowMs: Number.isFinite(measureStartMs) ? Math.round(measureEndMs - measureStartMs) : 0,
    };
    fs.writeFileSync(path.join(runDir, "provenance.json"), JSON.stringify(provenance, null, 2) + "\n");

    const overhead = Object.fromEntries(["eligibility", "reference"].map((tag) => {
      const lines = dispatches.filter((d) => d.tag === tag);
      return [tag, { attempts: lines.length, forwarded: lines.filter((d) => d.fwd).length }];
    }));
    const injectedFields = injected ? (() => {
      const kinds = {}, skips = {};
      for (const d of dispatches) {
        if (!d.fault) continue;
        if (d.fault.applied) kinds[d.fault.kind] = (kinds[d.fault.kind] ?? 0) + 1;
        else skips[`${d.fault.kind}-${d.fault.skip}`] = (skips[`${d.fault.kind}-${d.fault.skip}`] ?? 0) + 1;
      }
      const controls = ["viem", "erpc", ...o.upstreams.map((u) => `direct-${u}`)].filter((c) => candidates.includes(c));
      const label = (u) => (o.mock ? u : UPSTREAMS[u].label);
      return {
        scenario: {
          id: `${o.spec.id}.${o.faulted}-faulted`, label: `${o.spec.label}, ${label(o.faulted)} faulted`, description: o.spec.description,
          conditions: {
            chain: o.chain, upstreamOrder: o.upstreams, faulted: o.faulted, seed: o.spec.seed, phases: o.spec.phases, primaryPhase: primary.name,
            headPoll: o.spec.headPoll, headStaleBlocks: o.spec.headStaleBlocks, stallCapMs: o.spec.stallCapMs,
            scheduleSha256: frozen["schedule.json"], workloadsSha256: frozen["workloads.json"], scoringSha256: frozen["scoring.json"],
            deadlinesMs: Object.fromEntries(APPS.map((a) => [a.id, a.deadlineMs])),
            sampling: { warmupRounds: 1, roundsPlanned: o.rounds, gapMs: o.gapMs, settleS: o.settleS, clientGiveUpMs: SCORING.clientGiveUpMs, order: "per round: workloads rotate; within each action the candidate order rotates (Latin square)" },
            budget: { maxDispatches: o.maxDispatches, stopAfterRateLimits: o.stopAfterRateLimits, realRetryAfter: "every send to the upstream pauses for the full Retry-After" },
            reference: REFERENCE_METHOD, headReference: HEAD_REFERENCE,
          },
          controls,
        },
        faults: { spec: o.spec.id, faulted: o.faulted, seed: o.spec.seed, scheduleSha256: frozen["schedule.json"], scheduledCells: schedule.cells.length, appliedDispatches: kinds, skippedDispatches: skips, realThrottles: recorder.realThrottles },
        phases: phaseReport({ schedule, candidates, workloads: workloadIds, actions, dispatches, roundAt: injector.roundAt }),
        exposure: exposureReport({ schedule, candidates, actions, dispatches, planned: injector.planned, deadlines: Object.fromEntries(APPS.map((a) => [a.id, a.deadlineMs])) }),
      };
    })() : {};

    const summary = {
      schema: 1, kind: injected ? "injected" : o.mock ? "mock" : "live", scope, pilot: o.pilot,
      startedAt: startedAt.toISOString(), finishedAt: new Date().toISOString(),
      chain: o.chain, region, command, methodology,
      candidates: candidateRows, workloads,
      rounds: { planned: o.rounds, completed: roundsDone }, stopReason, caps, frozenSha256, gitSha,
      upstreams: provenance.upstreams, leftOut: provenance.leftOut,
      forwardedCalls: forwardedTotal, overheadCalls: overhead,
      ...injectedFields,
    };
    const errors = validateSummary(summary);
    if (errors.length) throw new Error(`summary does not match the schema: ${errors.join("; ")}`);
    const text = JSON.stringify(summary, null, 2) + "\n";
    fs.writeFileSync(path.join(runDir, "summary.json"), text);
    const target = !o.pilot && !injected && process.env.ROUTING_PROOF_OUTPUT ? path.resolve(process.env.ROUTING_PROOF_OUTPUT) : null;
    if (target) { fs.mkdirSync(path.dirname(target), { recursive: true }); fs.writeFileSync(target, text); }
    await cleanup();
    release = null;
    sanitizeTree(runDir);
    for (const w of workloads) say(`${w.id}: ${w.verdict}. ${w.reason}`);
    say(`summary ${sanitize(target ?? path.join(runDir, "summary.json"))}`);
    if (recorder.haltReason) { console.error(`stopped early: ${recorder.haltReason}`); return 3; }
    return 0;
  } catch (e) {
    await cleanup();
    throw e;
  }
}

// Strips the home directory and any non-loopback address from every text file the run kept. The
// frozen files are left as hashed; they hold placeholders, not addresses.
function sanitizeTree(dir) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const p = path.join(dir, entry.name);
    if (entry.isDirectory()) { if (entry.name !== "frozen") sanitizeTree(p); }
    else if (/\.(ndjson|json|log|yml|yaml|txt)$/.test(entry.name) && fs.statSync(p).size < 200 * 1024 * 1024) {
      const before = fs.readFileSync(p, "utf8");
      const after = sanitize(before);
      if (after !== before) fs.writeFileSync(p, after);
    }
  }
}

// viem's ranking loop never ends on its own, so the run exits explicitly.
main().then((code) => process.exit(code ?? 0), (e) => {
  console.error(e instanceof Refusal ? e.message : `live run failed: ${sanitize(e.stack ?? e.message)}`);
  process.exit(e.exitCode ?? 1);
});
