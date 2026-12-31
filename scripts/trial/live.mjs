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
import { APPS, materialize, requestKey } from "./live/apps.mjs";
import { Recorder, READ_ONLY_METHODS } from "./live/proxy.mjs";
import { SCORING, validateSummary } from "./live/score.mjs";
import { scoreRun } from "./live/evidence.mjs";
import { startMockUpstream } from "./live/mock-upstream.mjs";

const KIT = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(KIT, "../..");
const PINS = JSON.parse(fs.readFileSync(path.join(KIT, "live/pins.json"), "utf8"));
const CACHE = process.env.LIVE_CACHE || path.join(KIT, "results/.cache");
const HOME = os.homedir();
const HOLD_FILES = (process.env.LIVE_HOLD_FILE ?? "").split(":").filter(Boolean);

const HELP = `Live routing comparison on Ethereum mainnet.

Usage: scripts/trial/live.sh [--chain ethereum] [--rounds N] [--out DIR] [options]

Runs lasso, erpc, viem and direct-<upstream> through a recording proxy on three app workloads
(wallet-portfolio, dex-quote, lending-market), pinned to a block a few behind head each round,
and writes summary.json plus raw evidence. Read-only methods, public keyless upstreams only.

Options:
  --chain ethereum        Chain to run (only ethereum).
  --rounds N              Scored rounds (default 8; 3 with --pilot).
  --out DIR               Run directory. summary.json goes to DIR/summary.json.
  --candidates LIST       Comma list, or "all" (default lasso,erpc,viem and direct-<slug> per
                          upstream; with --mock, only direct-<slug>).
  --upstreams LIST        Comma list of upstream slugs, lowercase letters and digits
                          (default publicnode,blockpi; also drpc).
  --pilot                 Small exploratory run: marked "scope": "pilot" and never written to
                          ROUTING_PROOF_OUTPUT.
  --gap-ms MS             Spacing between scheduled actions across all candidates
                          (default 400; 400 to 10000 against real upstreams).
  --max-dispatches N      Hard cap on upstream dispatches for the whole run
                          (default 6000; 100 to 6000 against real upstreams).
  --stop-after-rate-limits N  Stop once an upstream has asked to slow down N times
                          (default 20; 1 to 20 against real upstreams).
  --settle-s S            Idle seconds after all candidates are healthy, before warm-up (default 30).
  --region TEXT           Host region recorded in the summary (default LIVE_REGION, else "unspecified").
  --mock                  Use local mock upstreams instead of mainnet (kind "mock"). A mock run
                          never writes ROUTING_PROOF_OUTPUT.
  -h, --help              Show this help.

Environment:
  ROUTING_PROOF_OUTPUT    When set, summary.json is also written to this path. Ignored with --pilot
                          and --mock.
  ROUTING_PROOF_DIR       When set, the run directory is created under it as <UTC time>-<scope>.
                          It overrides --out.
  LIVE_REGION             Host region recorded in the summary when --region is not given.
  LIVE_HOLD_FILE          A path, or a colon-separated list of paths, that forbids sending while any
                          exists. It is checked before every forward to an upstream. If one exists at
                          start the run exits 3 without sending; if one appears mid-run, sending stops,
                          the summary is written as an early stop with inconclusive verdicts, and the
                          run exits 3. Unset means no hold check.
  LASSO_ARCHIVE           Path to a local Lasso ${PINS.lasso.version} archive; it must match the pinned sha256.
  LIVE_CACHE              Where downloads and the viem install are kept (default scripts/trial/results/.cache).

Exit status: 0 when the run completes, whatever the verdicts; 1 when execution fails or is refused
(a candidate does not start or listens beyond loopback, the runner crashes, or the summary cannot be
written); 2 for bad arguments; 3 when a hold file stopped the run or kept it from starting.`;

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
// Bounds that apply whenever real upstreams are used.
const REAL_LIMITS = { gapMs: [400, 10_000], maxDispatches: [100, 6000], stopAfterRateLimits: [1, 20] };
const BLOCK_WAIT_MS = 60_000;

// ---------- arguments ----------
function parseArgs(argv) {
  const o = { chain: "ethereum", pilot: false, mock: false };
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
    else usage(`unknown argument ${a}`);
  }
  if (o.chain !== "ethereum") usage("only --chain ethereum is supported");
  o.upstreams ??= o.mock ? ["mock1", "mock2"] : DEFAULT_UPSTREAMS;
  for (const u of o.upstreams) {
    if (!/^[a-z0-9]+$/.test(u)) usage(`upstream slug ${u} must be lowercase letters and digits`);
    if (!o.mock && !UPSTREAMS[u]) usage(`unknown upstream ${u}; known: ${Object.keys(UPSTREAMS).join(", ")}`);
  }
  const directs = o.upstreams.map((u) => `direct-${u}`);
  if (o.candidates?.includes("all")) {
    if (o.candidates.length > 1) usage("--candidates all cannot be combined with other candidates");
    o.candidates = ["lasso", "erpc", "viem", ...directs];
  }
  o.candidates ??= [...(o.mock ? [] : ["lasso", "erpc", "viem"]), ...directs];
  for (const c of o.candidates) {
    if (!["lasso", "erpc", "viem"].includes(c) && !(c.startsWith("direct-") && o.upstreams.includes(c.slice(7)))) usage(`unknown candidate ${c}`);
  }
  o.rounds ??= o.pilot ? 3 : 8;
  o.gapMs ??= o.mock ? 20 : 400;
  o.maxDispatches ??= 6000;
  o.stopAfterRateLimits ??= 20;
  o.settleS ??= o.mock ? 0 : o.pilot ? 15 : 30;
  if (!o.mock) {
    for (const [k, [lo, hi]] of Object.entries(REAL_LIMITS)) {
      if (o[k] < lo || o[k] > hi) usage(`--${k.replace(/[A-Z]/g, (c) => "-" + c.toLowerCase())} must be between ${lo} and ${hi} against real upstreams`);
    }
  }
  if (!o.out && !process.env.ROUTING_PROOF_DIR) usage("give --out DIR or set ROUTING_PROOF_DIR");
  return o;
}
function usage(msg) { console.error(`${msg}\n\n${HELP}`); process.exit(2); }
function positive(v, name) { const n = Number(v); if (!Number.isInteger(n) || n < 1) usage(`${name} must be a positive integer`); return n; }
function nonNegative(v, name) { const n = Number(v); if (!Number.isFinite(n) || n < 0) usage(`${name} must be a number >= 0`); return n; }

// ---------- small helpers ----------
const t0 = performance.now();
// One unrounded clock for the runner and the proxy, so their times compare exactly.
const clock = () => performance.now() - t0;
const sleep = (ms) => new Promise((r) => setTimeout(r, Math.max(0, ms)));
const sha256 = (data) => crypto.createHash("sha256").update(data).digest("hex");
const fileSha = (f) => sha256(fs.readFileSync(f));
const readLines = (f) => fs.readFileSync(f, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l));
const heldBy = () => HOLD_FILES.find((f) => fs.existsSync(f)) ?? null;

// Absolute paths kept out of evidence, longest first, each under its real path too.
const redactions = [];
function redact(dir, label) {
  let real = dir;
  try { real = fs.realpathSync(dir); } catch {}
  for (const p of new Set([dir, real])) redactions.push([p, label]);
  redactions.sort((a, b) => b[0].length - a[0].length);
}
redact(CACHE, "<cache>");
redact(REPO, "<repo>");
redact(HOME, "~");
// A dotted quad right after a version marker (erts-16.4.0.8, OTP 28.5.0.9, v1.2.3.4) is a version,
// not an address.
const VERSION_BEFORE = /(?:\b(?:erts|otp|elixir|erlang|version|vsn|node)[\s:=-]*|[\w-]v|[-.])$/i;
const sanitize = (text) => redactions.reduce((s, [p, label]) => s.split(p).join(label), String(text))
  .replace(/\b(?!127\.0\.0\.1\b)(?:\d{1,3}\.){3}\d{1,3}\b(?!\.\d)/g, (ip, at, all) => (VERSION_BEFORE.test(all.slice(Math.max(0, at - 12), at)) ? ip : "<ip>"))
  .replace(/\b([0-9a-f]{1,4}:){4,7}[0-9a-f]{1,4}\b/gi, "<ip>");
// An existing directory inside the repository, relative to its root; null for any other.
const repoRelative = (dir) => {
  const rel = path.relative(fs.realpathSync(REPO), fs.realpathSync(dir));
  return rel && rel.split(path.sep)[0] !== ".." && !path.isAbsolute(rel) ? rel : null;
};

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
  fs.closeSync(out);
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
let teardown = async () => { await Promise.all(children.map((c) => stop(c, 2000))); };
for (const [signal, code] of [["SIGINT", 130], ["SIGTERM", 143], ["SIGHUP", 129]]) {
  process.once(signal, async () => {
    console.error(`live run interrupted by ${signal}; cleaning up`);
    try { await teardown(); } catch {}
    process.exit(code);
  });
}

// TCP listeners of the given process groups and pids, from lsof. Null when lsof is unavailable.
function listeners(pids) {
  let text;
  try { text = execFileSync("lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", pids.join(",")], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }); }
  catch (e) { if (e.code === "ENOENT") return null; text = e.stdout ?? ""; }
  return text.split("\n").slice(1).filter(Boolean).map((line) => {
    const cols = line.trim().split(/\s+/);
    return { command: cols[0], pid: Number(cols[1]), address: cols.at(-2) };
  });
}
const groupPids = (pgid) => execFileSync("ps", ["-A", "-o", "pid=,pgid="], { encoding: "utf8" }).split("\n")
  .map((l) => l.trim().split(/\s+/).map(Number)).filter(([pid, g]) => pid && g === pgid).map(([pid]) => pid);
const isLoopback = (address) => /^(127\.\d+\.\d+\.\d+|\[::1\]|localhost):\d+$/.test(address);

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

// The Lasso release, unpacked into the run directory from an archive whose sha256 matches the pin,
// with its HTTP endpoint bound to loopback.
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
  return { bin: path.join(dest, "lasso/bin/lasso"), dir: dest, version: PINS.lasso.version, sha256: got, archive: path.basename(archive), source: sanitize(source), bind: bindLoopback(dest) };
}

// The release's runtime.exs binds HTTP to every interface. This edits that one line in the
// unpacked copy to bind loopback, leaving the archive and everything else as released.
function bindLoopback(releaseDir) {
  const rel = path.join(releaseDir, "lasso/releases");
  const files = fs.readdirSync(rel, { withFileTypes: true }).filter((d) => d.isDirectory()).map((d) => path.join(rel, d.name, "runtime.exs")).filter((f) => fs.existsSync(f));
  if (files.length !== 1) throw new Error(`expected one runtime.exs in the Lasso release, found ${files.length}`);
  const [file] = files;
  const from = "ip: {0, 0, 0, 0}", to = "ip: {127, 0, 0, 1}";
  const before = fs.readFileSync(file, "utf8");
  if (before.split(from).length !== 2) throw new Error(`expected exactly one "${from}" in the Lasso release runtime.exs`);
  const after = before.replace(from, to);
  fs.writeFileSync(file, after);
  const at = before.indexOf(from);
  const line = before.slice(0, at).split("\n").length;
  const oldLine = before.split("\n")[line - 1];
  return {
    file: path.relative(path.join(releaseDir, "lasso"), file), sha256Before: sha256(before), sha256After: sha256(after),
    diff: `@@ -${line} +${line} @@\n-${oldLine}\n+${oldLine.replace(from, to)}`,
  };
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

// viem from the committed lockfile, installed with `npm ci --ignore-scripts` and checked on every run.
async function viemModule() {
  const src = path.join(KIT, "live/viem");
  const dir = path.join(CACHE, `viem-${PINS.viem.version}`);
  const files = ["package.json", "package-lock.json"];
  const same = (f) => fs.existsSync(path.join(dir, f)) && fileSha(path.join(dir, f)) === fileSha(path.join(src, f));
  if (!files.every(same) || !fs.existsSync(path.join(dir, "node_modules/viem/package.json"))) {
    fs.rmSync(dir, { recursive: true, force: true });
    fs.mkdirSync(dir, { recursive: true });
    for (const f of files) fs.copyFileSync(path.join(src, f), path.join(dir, f));
    execFileSync("npm", ["ci", "--ignore-scripts", "--no-audit", "--no-fund"], { cwd: dir, stdio: "ignore" });
  }
  const entry = JSON.parse(fs.readFileSync(path.join(src, "package-lock.json"), "utf8")).packages["node_modules/viem"];
  if (entry?.version !== PINS.viem.version || entry?.integrity !== PINS.viem.integrity) throw new Error(`live/viem/package-lock.json does not pin viem ${PINS.viem.version} with the pinned integrity`);
  const installed = JSON.parse(fs.readFileSync(path.join(dir, "node_modules/viem/package.json"), "utf8")).version;
  if (installed !== PINS.viem.version) throw new Error(`installed viem is ${installed}, not the pinned ${PINS.viem.version}`);
  const viem = await import(pathToFileURL(path.join(dir, "node_modules/viem/_esm/index.js")));
  const chains = await import(pathToFileURL(path.join(dir, "node_modules/viem/_esm/chains/index.js")));
  return { viem, mainnet: chains.mainnet, version: installed, integrity: entry.integrity, lockSha256: fileSha(path.join(src, "package-lock.json")) };
}

// ---------- candidate configuration ----------
const LASSO_PUBLIC = `---
name: Public RPC
slug: public
---
# Lasso requires a public profile at startup. This one names an unused chain on a closed local port.
chains:
  placeholder:
    chain_id: 999999999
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

// Waits until `check` passes. Returns false, without waiting further, once `halted` is true.
async function waitFor(check, child, timeoutMs, what, halted) {
  for (const end = Date.now() + timeoutMs; Date.now() < end;) {
    if (halted()) return false;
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
  const say = (msg) => console.log(`${new Date().toISOString().slice(11, 19)} ${msg}`);
  const holdAtStart = heldBy();
  if (holdAtStart) {
    console.error(`hold file ${sanitize(holdAtStart)} exists, so nothing was sent; run again once it is gone`);
    return 3;
  }
  const scope = o.pilot ? "pilot" : o.mock ? "mock" : "daily";
  const startedAt = new Date();
  const loadAtStart = os.loadavg().map((x) => Math.round(x * 10) / 10);
  const runnerShas = Object.fromEntries(["live.mjs", "live/apps.mjs", "live/proxy.mjs", "live/score.mjs", "live/evidence.mjs", "live/pins.json", "live/viem/package-lock.json"].map((f) => [f, fileSha(path.join(KIT, f))]));
  const git = (...args) => { try { return execFileSync("git", ["-C", REPO, ...args], { encoding: "utf8" }).trim(); } catch { return null; } };
  const gitSha = git("rev-parse", "HEAD");
  const trialStatus = git("status", "--porcelain", "--", "scripts/trial");
  const gitDirty = trialStatus === null ? null : trialStatus !== "";
  const stamp = startedAt.toISOString().replace(/[-:]/g, "").replace(/\.\d+Z$/, "Z");
  if (process.env.ROUTING_PROOF_DIR && o.out) console.warn(`ROUTING_PROOF_DIR is set, so --out ${o.out} is ignored`);
  const runDir = path.resolve(process.env.ROUTING_PROOF_DIR ? path.join(process.env.ROUTING_PROOF_DIR, `${stamp}-${scope}`) : o.out);
  if (fs.existsSync(runDir) && fs.readdirSync(runDir).length) throw new Error(`run directory is not empty: ${runDir}`);
  for (const d of ["frozen", "logs"]) fs.mkdirSync(path.join(runDir, d), { recursive: true });
  redact(runDir, "<run>");
  const command = sanitize(["scripts/trial/live.sh", ...process.argv.slice(2)].join(" "));
  say(`run directory ${repoRelative(runDir) ?? sanitize(runDir)}`);

  // Upstreams: real endpoints, or local mocks. The second mock is slower and answers every 7th
  // read wrongly; a mock slug starting with "dead" points at port 1, which nothing listens on and
  // no later server can be given, and one starting with "limited" answers every 25th read with a 429.
  const mocks = [];
  const upstreamUrl = {};
  if (o.mock) {
    for (const [i, u] of o.upstreams.entries()) {
      if (u.startsWith("dead")) { upstreamUrl[u] = "http://127.0.0.1:1"; continue; }
      const m = await startMockUpstream({ latencyMs: 5 + 15 * i, wrongEvery: i === 1 ? 7 : 0, limitEvery: u.startsWith("limited") ? 25 : 0, blockMs: 1000 });
      mocks.push(m);
      upstreamUrl[u] = m.url;
    }
  } else for (const u of o.upstreams) upstreamUrl[u] = UPSTREAMS[u].url;

  const recorder = new Recorder({ logFile: path.join(runDir, "calls.ndjson"), throttleFile: path.join(runDir, "throttles.ndjson"), maxDispatches: o.maxDispatches, clock, sanitize, heldBy,
    ceilings: Object.fromEntries(o.upstreams.map((u) => [u, PINS.rateCeilings[o.mock ? "mock" : u]])),
  });
  let holdSeenMs = null;
  const halted = () => {
    const hold = recorder.holdFile ?? heldBy();
    if (hold) holdSeenMs ??= recorder.holdSeenMs ?? clock();
    return hold;
  };
  const proxied = {};
  for (const tag of [...o.candidates, "eligibility", "reference"]) {
    proxied[tag] = {};
    for (const u of o.upstreams) proxied[tag][u] = await recorder.listen(tag, u, upstreamUrl[u]);
  }

  let release = null, erpc = null, viemPkg = null, recorderOpen = true;
  // Stops everything the run started, removes the unpacked release (even one interrupted mid
  // extraction) and sanitizes the evidence, on success, failure or interruption alike.
  let cleaned = false;
  const cleanup = async () => {
    if (cleaned) return;
    cleaned = true;
    await Promise.all(children.map((c) => stop(c)));
    if (recorderOpen) { recorderOpen = false; await recorder.close().catch(() => {}); }
    await Promise.all(mocks.splice(0).map((m) => m.close()));
    fs.rmSync(path.join(runDir, "release"), { recursive: true, force: true });
    sanitizeTree(runDir);
  };
  teardown = cleanup;

  try {
    // Pinned software, then frozen configs, before the first request to any upstream. Every
    // requested upstream stays in the configs even if it later fails eligibility.
    if (o.candidates.includes("lasso")) release = await lassoRelease(runDir);
    if (o.candidates.includes("erpc")) erpc = await erpcBinary();
    if (o.candidates.includes("viem")) viemPkg = await viemModule();
    const releaseInfo = release && { version: release.version, archive: release.archive, sha256: release.sha256, source: release.source, bind: release.bind };
    const ports = { lasso: await freePort(), lassoClosed: await freePort(), erpc: await freePort() };
    const frozen = {};
    const freeze = (name, text) => { fs.writeFileSync(path.join(runDir, "frozen", name), text); frozen[name] = sha256(text); };
    if (release) {
      freeze("lasso-trial.yml", lassoProfile(proxied.lasso, o.upstreams));
      freeze("lasso-public.yml", LASSO_PUBLIC.replace("{{closed}}", ports.lassoClosed));
    }
    if (erpc) freeze("erpc.yaml", erpcConfig(ports.erpc, proxied.erpc, o.upstreams));
    if (viemPkg) freeze("viem.json", JSON.stringify({ transport: "fallback", order: o.upstreams, ...VIEM_CONFIG }, null, 2) + "\n");
    freeze("scoring.json", JSON.stringify({ ...SCORING, deadlinesMs: Object.fromEntries(APPS.map((a) => [a.id, a.deadlineMs])), code: { "live/score.mjs": runnerShas["live/score.mjs"], "live/evidence.mjs": runnerShas["live/evidence.mjs"], "live/apps.mjs": runnerShas["live/apps.mjs"] } }, null, 2) + "\n");
    freeze("workloads.json", JSON.stringify(APPS.map((a) => ({ id: a.id, label: a.label, source: a.source, deadlineMs: a.deadlineMs, actions: a.actions.map((stages) => materialize(stages, "{block}")) })), null, 2) + "\n");
    const caps = {
      gapMs: o.gapMs, maxClientActionsPerSecond: Math.round(10_000 / o.gapMs) / 10, maxDispatches: o.maxDispatches,
      stopAfterRateLimits: o.stopAfterRateLimits, rounds: o.rounds, methodsAllowed: READ_ONLY_METHODS,
      rateCeilings: Object.fromEntries(o.upstreams.map((u) => [u, { perSecond: PINS.rateCeilings[o.mock ? "mock" : u].perSecond }])),
    };
    freeze("plan.json", JSON.stringify({ scope, chain: o.chain, candidates: o.candidates, upstreams: o.upstreams, caps, settleS: o.settleS, order: "per round: workloads rotate; within each action the candidate order rotates (Latin square)" }, null, 2) + "\n");
    const sums = Object.entries(frozen).map(([f, h]) => `${h}  ${f}`).join("\n") + "\n";
    fs.writeFileSync(path.join(runDir, "frozen/SHA256SUMS"), sums);
    const frozenSha256 = sha256(sums);
    say(`frozen configs ${frozenSha256.slice(0, 12)}`);

    // Eligibility: each upstream must answer chain id 1, a head, and a pinned state read.
    const eligibility = [];
    for (const u of o.upstreams) {
      try {
        const chainId = await rpc(proxied.eligibility[u], "eth_chainId");
        if (chainId !== "0x1") throw new Error(`chain id ${chainId}`);
        const head = Number(await rpc(proxied.eligibility[u], "eth_blockNumber"));
        if (!Number.isSafeInteger(head) || head < 4) throw new Error("no usable head");
        const [probe] = materialize(APPS[0].actions[0], "0x" + (head - 3).toString(16))[0];
        await rpc(proxied.eligibility[u], probe.method, probe.params, 10_000);
        eligibility.push({ slug: u, eligible: true });
      } catch (e) {
        eligibility.push({ slug: u, eligible: false, reason: sanitize(e.message) });
      }
    }
    const eligible = eligibility.filter((e) => e.eligible).map((e) => e.slug);
    for (const e of eligibility) say(`upstream ${e.slug}: ${e.eligible ? "eligible" : `not eligible (${e.reason})`}`);
    // An ineligible upstream drops its direct candidate; the routers keep it configured, as frozen.
    const candidates = o.candidates.filter((c) => !c.startsWith("direct-") || eligible.includes(c.slice(7)));
    const runnable = eligible.length >= 2 && !halted();

    // Start the candidates, then refuse to go on if anything listens beyond loopback.
    const clients = {};
    let listening = null;
    if (runnable) {
      for (const c of candidates.filter((x) => x.startsWith("direct-"))) clients[c] = httpClient(proxied[c][c.slice(7)]);
      if (release && !halted()) {
        const data = path.join(runDir, "lasso-data");
        fs.mkdirSync(path.join(data, "config/profiles"), { recursive: true });
        fs.copyFileSync(path.join(runDir, "frozen/lasso-public.yml"), path.join(data, "config/profiles/public.yml"));
        fs.copyFileSync(path.join(runDir, "frozen/lasso-trial.yml"), path.join(data, "config/profiles/trial.yml"));
        const env = { ...process.env, LASSO_DATA_DIR: data, SECRET_KEY_BASE: crypto.randomBytes(64).toString("base64"), PHX_HOST: "localhost", LASSO_NODE_ID: "live-trial", PORT: String(ports.lasso), RELEASE_DISTRIBUTION: "none" };
        for (const k of ["RELEASE_COOKIE", "RELEASE_NODE", "ERL_AFLAGS", "ERL_FLAGS", "ERL_ZFLAGS"]) delete env[k];
        const child = start(release.bin, ["start"], { env, cwd: runDir }, path.join(runDir, "logs/lasso.log"));
        const url = `http://127.0.0.1:${ports.lasso}/rpc/profile/trial/ethereum`;
        if (await waitFor(async () => (await rpc(url, "eth_chainId", [], 2000)) === "0x1", child, 120_000, "lasso", halted)) say("lasso ready");
        clients.lasso = httpClient(url);
      }
      if (erpc && !halted()) {
        const child = start(erpc.bin, ["--require-config", "--config", path.join(runDir, "frozen/erpc.yaml"), "start"], { cwd: runDir }, path.join(runDir, "logs/erpc.log"));
        const url = `http://127.0.0.1:${ports.erpc}/main/evm/1`;
        if (await waitFor(async () => (await rpc(url, "eth_chainId", [], 2000)) === "0x1", child, 120_000, "erpc", halted)) say("erpc ready");
        clients.erpc = httpClient(url);
      }
      if (viemPkg && !halted()) {
        const { createPublicClient, fallback, http } = viemPkg.viem;
        const client = createPublicClient({
          chain: viemPkg.mainnet,
          transport: fallback(o.upstreams.map((u) => http(proxied.viem[u], { timeout: VIEM_CONFIG.attemptTimeoutMs })), { rank: VIEM_CONFIG.rank, retryCount: VIEM_CONFIG.retryCount, retryDelay: VIEM_CONFIG.retryDelay }),
        });
        clients.viem = (method, params) => client.request({ method, params });
        await client.request({ method: "eth_chainId", params: [] }).then(() => say("viem ready"), (e) => { if (!halted()) throw e; });
      }
      const pids = [process.pid, ...children.flatMap((c) => groupPids(c.pid))];
      const found = listeners(pids);
      if (found === null && !o.mock) throw new Error("lsof is not available, so the runner cannot check that every listener is on loopback");
      listening = found?.map((l) => ({ ...l, loopback: isLoopback(l.address) })) ?? "not checked: lsof is not available";
      const exposed = Array.isArray(listening) ? listening.filter((l) => !l.loopback) : [];
      if (exposed.length) throw new Error(`refusing to run: listening beyond loopback: ${exposed.map((l) => `${l.command} ${l.address}`).join(", ")}`);
      if (o.settleS && !halted()) { say(`settling ${o.settleS} s`); await sleep(o.settleS * 1000); }
    }

    // One request through a candidate, with the client giving up after SCORING.clientGiveUpMs.
    // Times are raw readings of the clock the proxy stamps dispatches with.
    const send = async (cand, req) => {
      const sentMs = clock();
      const abort = new AbortController();
      let timer;
      const giveUp = new Promise((_, reject) => { timer = setTimeout(() => { abort.abort(); reject(new Error("client gave up")); }, SCORING.clientGiveUpMs); });
      try {
        const result = await Promise.race([clients[cand](req.method, req.params, abort.signal), giveUp]);
        const text = JSON.stringify(result);
        const doneMs = clock();
        return { method: req.method, key: requestKey(req.method, req.params), sentMs, doneMs, sha: sha256(text), bytes: text.length, error: null };
      } catch (e) {
        return { method: req.method, key: requestKey(req.method, req.params), sentMs, doneMs: clock(), sha: null, bytes: 0, error: sanitize(e.shortMessage ?? e.message).slice(0, 200) };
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

    let stopReason = null;
    const checkStop = () => {
      if (stopReason) return true;
      if (halted()) stopReason = `hold file ${sanitize(halted())} appeared`;
      if (recorder.total >= o.maxDispatches) stopReason = `dispatch budget of ${o.maxDispatches} spent`;
      for (const [u, n] of Object.entries(recorder.rateLimits)) if (n >= o.stopAfterRateLimits) stopReason = `upstream ${u} asked to slow down ${n} times`;
      for (const [u, s] of Object.entries(recorder.retryAfterS)) if (s > 60) stopReason = `upstream ${u} asked for a ${s} s pause`;
      return Boolean(stopReason);
    };
    // Waits out any pause an upstream asked for before the runner's own reads.
    const untilUnpaused = async () => {
      for (let left = Math.max(...eligible.map((u) => recorder.pauseLeftMs(u))); left > 0; left = Math.max(...eligible.map((u) => recorder.pauseLeftMs(u)))) await sleep(left);
    };

    // The round's block: three behind the lowest head the upstreams report, and newer than the
    // previous round's (the warm-up's included), so no round reuses another's answers.
    let lastBlock = -1;
    const pickBlock = async () => {
      for (const end = clock() + BLOCK_WAIT_MS; ;) {
        await untilUnpaused();
        const heads = await Promise.all(eligible.map((u) => rpc(proxied.reference[u], "eth_blockNumber")));
        const nums = heads.map((h) => (typeof h === "string" && /^0x[0-9a-f]+$/i.test(h) ? Number(h) : NaN));
        if (nums.some((n) => !Number.isSafeInteger(n))) throw new Error(`an upstream returned no usable head (${heads.map((h) => JSON.stringify(h)).join(", ")})`);
        const n = Math.min(...nums) - 3;
        if (n > lastBlock) { lastBlock = n; return "0x" + n.toString(16); }
        if (clock() > end) throw new Error(`no block newer than ${lastBlock} within ${BLOCK_WAIT_MS / 1000} s`);
        await sleep(o.mock ? 50 : 3000);
      }
    };

    // A round schedules every action of every workload for every candidate on an open-loop
    // timetable. A scheduled action the run stopped before sending is recorded as not sent.
    const runRound = async (round, workloadActions) => {
      const block = await pickBlock();
      const order = APPS.map((_, i) => APPS[(i + round) % APPS.length]);
      const slots = [];
      for (const app of order) {
        const n = Math.min(workloadActions, app.actions.length);
        for (let a = 0; a < n; a++) {
          const rot = (round + a) % candidates.length;
          for (const cand of [...candidates.slice(rot), ...candidates.slice(0, rot)]) slots.push({ app, a, cand });
        }
      }
      const startMs = clock() + 200;
      const records = [], pending = [], requests = new Map();
      let stopped = false;
      for (const [i, s] of slots.entries()) {
        const scheduledMs = startMs + i * o.gapMs;
        const record = { round, block, workload: s.app.id, action: s.a, candidate: s.cand, scheduledMs };
        records.push(record);
        if (!stopped) {
          // A timer can wake a few milliseconds early, and latency counts from the scheduled time.
          while (clock() < scheduledMs) await sleep(scheduledMs - clock());
          stopped = checkStop();
        }
        if (stopped) { record.sent = false; continue; }
        const stages = materialize(s.app.actions[s.a], block);
        for (const r of stages.flat()) requests.set(requestKey(r.method, r.params), r);
        pending.push(runAction(s.cand, stages).then((r) => Object.assign(record, {
          sent: true, schedAt: scheduledMs, doneAt: r.doneMs, latencyMs: Math.round(r.doneMs - scheduledMs),
          requests: r.answers.map((a) => ({
            method: a.method, key: a.key, sentAt: a.sentMs, doneAt: a.doneMs,
            sentLagMs: Math.round(a.sentMs - scheduledMs), ms: Math.round(a.doneMs - a.sentMs), bytes: a.bytes, sha: a.sha, error: a.error,
          })),
        })));
      }
      await Promise.all(pending);
      return { block, records, requests };
    };

    // Reference answers for every request of every sent action, all stages included: every
    // eligible upstream, through the reference tag, must return the same bytes.
    const references = async (requests) => {
      const out = {};
      for (const [key, r] of requests) {
        if (halted()) break;
        await untilUnpaused();
        const got = await Promise.all(eligible.map((u) => rpc(proxied.reference[u], r.method, r.params, 15_000).then((x) => sha256(JSON.stringify(x)), (e) => ({ error: sanitize(e.message).slice(0, 160) }))));
        const agreed = got.every((g) => typeof g === "string" && g === got[0]);
        out[key] = agreed ? { agreed, sha: got[0] } : { agreed, answers: got };
        await sleep(o.mock ? 0 : 100);
      }
      return out;
    };

    const records = [], refs = {};
    const refLog = fs.openSync(path.join(runDir, "references.ndjson"), "a");
    const reqLog = fs.openSync(path.join(runDir, "requests.ndjson"), "a");
    let roundsDone = 0, measureStartMs = Infinity;
    if (runnable) {
      say("warm-up round (not scored)");
      try {
        const w = await runRound(0, 1);
        fs.writeFileSync(path.join(runDir, "warmup.ndjson"), w.records.map((r) => JSON.stringify(r) + "\n").join(""));
      } catch (e) { stopReason = `could not read upstream heads: ${sanitize(e.message)}`; }
      measureStartMs = clock();
      for (let round = 1; round <= o.rounds && !checkStop(); round++) {
        let r;
        try { r = await runRound(round, Infinity); } catch (e) { stopReason = `could not read upstream heads: ${sanitize(e.message)}`; break; }
        const got = await references(r.requests);
        for (const [key, ref] of Object.entries(got)) fs.writeSync(refLog, JSON.stringify({ round, block: r.block, key, ...ref }) + "\n");
        Object.assign(refs, got);
        for (const rec of r.records) fs.writeSync(reqLog, JSON.stringify(rec) + "\n");
        records.push(...r.records);
        roundsDone = round;
        say(`round ${round}/${o.rounds} block ${Number(r.block)}: ${r.records.filter((x) => x.sent).length}/${r.records.length} actions sent, ${recorder.total} dispatches so far`);
      }
    }
    fs.closeSync(refLog);
    fs.closeSync(reqLog);
    const measureEndMs = clock();
    checkStop();
    const holdFile = halted();
    if (holdFile) stopReason = `hold file ${sanitize(holdFile)} appeared`;

    // Stop the candidates before reading the log, so every dispatch is in it.
    await Promise.all(children.map((c) => stop(c)));
    // Counters are read after close, which logs every dispatch still in flight, so a request that
    // arrives while the run winds down is in both the counters and the log.
    recorderOpen = false;
    await recorder.close();
    const counters = Object.fromEntries(candidates.map((c) => [c, recorder.counts[c] ?? 0]));
    const { refused, blocked, held, rateLimits } = recorder;
    const rateCeilings = Object.fromEntries(Object.entries(recorder.rateReport()).map(([u, r]) => [u, { ...r, ...PINS.rateCeilings[o.mock ? "mock" : u], batchCounting: "per element" }]));
    const lines = readLines(path.join(runDir, "calls.ndjson"));

    // Score. The facts are the ones provenance keeps, so a rescore names the same gaps.
    const upstreamFacts = eligibility.map((e) => ({ ...e, url: o.mock ? "local mock" : UPSTREAMS[e.slug].url }));
    const host = { cpus: os.cpus().length, loadAverage: { start: loadAtStart, end: os.loadavg().map((x) => Math.round(x * 10) / 10) } };
    const facts = { stopReason, upstreams: upstreamFacts, heldRequests: held, blockedMethods: blocked, pilot: o.pilot, host };
    const workloadDefs = JSON.parse(fs.readFileSync(path.join(runDir, "frozen/workloads.json"), "utf8"));
    const scored = scoreRun({ workloads: workloadDefs, candidates, records, references: refs, lines, measureStartMs, measureEndMs, plannedRounds: o.rounds, counters, facts });
    fs.writeFileSync(path.join(runDir, "outcomes.ndjson"), scored.actions.map((a) => JSON.stringify({ round: a.round, workload: a.workload, action: a.action, candidate: a.candidate, outcome: a.outcome, latencyMs: a.latencyExactMs ?? null, attempts: a.attempts, limiterWaitMs: a.limiterWaitMs }) + "\n").join(""));

    const cand = (id) => {
      if (id === "lasso") return { id, label: "Lasso, default route", version: PINS.lasso.version, config: `frozen/lasso-trial.yml sha256:${frozen["lasso-trial.yml"]}` };
      if (id === "erpc") return { id, label: "eRPC, recommended failsafe config", version: PINS.erpc.version, config: `frozen/erpc.yaml sha256:${frozen["erpc.yaml"]}` };
      if (id === "viem") return { id, label: "viem fallback transport, ranked", version: PINS.viem.version, config: `frozen/viem.json sha256:${frozen["viem.json"]}` };
      const slug = id.slice(7);
      return { id, label: `${UPSTREAMS[slug]?.label ?? slug} alone`, version: o.mock ? "local mock" : "public endpoint", config: o.mock ? "local mock upstream" : `client posts straight to ${UPSTREAMS[slug].url}` };
    };
    const candidateRows = candidates.map((id) => ({ ...cand(id), setupCalls: scored.breakdown[id].setup, teardownCalls: scored.breakdown[id].teardown, totalCalls: scored.breakdown[id].total, bypass: scored.bypass[id] }));
    const region = o.region ?? process.env.LIVE_REGION ?? "unspecified";
    const methodology = [
      `${roundsDone} scored rounds after one unscored warm-up round. Each round pins every request to one block, three below the lowest head the upstreams report and newer than the previous round's block, shared by all candidates.`,
      `Actions are scheduled open-loop every ${o.gapMs} ms across all candidates; workloads rotate each round and the candidate order rotates for every action. Latency and deadlines run from the scheduled send time; stages within an action run one after another as the app does.`,
      `An action is verifiable when every request in all of its stages has bytes all eligible upstreams agree on at that block. That is decided from the reference reads alone, before any candidate's answer is looked at, and an unverifiable action is dropped for every candidate. A verifiable action is useful when every answer matches and it finishes within the workload deadline; late when correct but slower; wrong when any answer differs; an error when any request fails or takes over ${SCORING.clientGiveUpMs / 1000} s. Each result reports its scheduled actions, the verified total, never-sent and unverifiable counts, and attempts (client requests).`,
      `calls counts every dispatch the recording proxy forwarded for the candidate during measurement, including probes (shared out across workloads), retries and hedges, cancelled ones too. Dispatches before measurement (startup, settling and the warm-up round) are setupCalls and those after it teardownCalls; eligibility and reference reads are counted separately. An answer with no matching dispatch on the candidate's own proxy port fails the run for every candidate except eRPC, whose cache may answer without one; eRPC's count is reported.`,
      `Verdicts compare useful actions paired by scheduled action, within each workload: per round, the actions Lasso answered usefully and the other candidate did not, minus the reverse. An exact two-sided sign test runs over the rounds whose difference is not zero, and Holm's step-down runs across Lasso's comparisons in that workload: sort the p-values, compare the smallest times the number of rivals with alpha ${SCORING.alpha}, the next times one fewer, and so on, stopping at the first that is not below alpha. Comparisons use unrounded p-values. Loss when any rival is significantly ahead of Lasso; win when Lasso is significantly ahead of every rival; tie when every rival that is not significantly behind has identical useful outcomes to Lasso on every paired action; otherwise inconclusive, including when discordant actions cancel out. A directional verdict is only possible when rivals x 2^(1 - completed rounds) is below alpha, which with 4 rivals takes at least 8 completed rounds; below that floor every verdict is inconclusive, and the counts are still reported. p50 and p95 cover correct answers only and are descriptive, shown with the host load average. More than ${SCORING.maxExcludedShare * 100}% of a candidate's scheduled actions never sent or unverifiable, no useful action from any candidate, an early stop, an ineligible upstream, a held request, a blocked method, a call-count mismatch or a bypassed proxy make the verdict inconclusive. Scoring version ${SCORING.version}; results from other scoring versions are not pooled.`,
      `Lasso serves HTTP only, without WebSocket newHeads subscriptions (the proxy is HTTP only), so it learns heads from its probes. The released Lasso binds HTTP to every interface; the runner changes that one line of the unpacked release's runtime.exs to bind loopback (bind address changed to loopback; routing code untouched; sha256 before and after and the diff are in provenance), runs it without Erlang distribution, and refuses to run if any candidate or the proxy listens on a non-loopback TCP address.`,
      `Configs and scoring are frozen with sha256 before the first request. The proxy forwards only ${READ_ONLY_METHODS.join(", ")}; at most ${caps.maxClientActionsPerSecond} client actions per second and ${o.maxDispatches} upstream dispatches. When an upstream answers 429 or a rate-limit error, the proxy holds every candidate's requests to it for its Retry-After time (5 s doubling to 60 s without one); the run stops after ${o.stopAfterRateLimits} such answers from one upstream or a requested pause over 60 s. Before every forward the proxy checks the hold files named in LIVE_HOLD_FILE; once one exists it sends nothing more and the run ends as an early stop.`,
      `Every request to an upstream, from any candidate, the eligibility check or the reference reads, and including probes, retries, hedges and each element of a batch, passes one first-in, first-out limiter per upstream that allows at most that upstream's ceiling in live/pins.json in any sliding one-second window. The window is measured at the proxy when the limiter grants a send, not at the upstream, so differences in connection setup or network delay can let the upstream count more than the ceiling in its own second. Until shutdown the limiter delays a send and never drops one its sender still waits for; a request whose sender gives up while it waits never goes upstream and frees its place in the window, and requests still queued at shutdown are dropped and logged as closed. A dispatch it held carries paced and queuedMs in calls.ndjson, and the summary reports each upstream's busiest one-second window. Because the limiter is shared, one candidate's traffic can delay another's requests to the same upstream, so it can affect latency fairness between candidates; latency runs from the scheduled send time and includes any wait. Each result row counts the actions the limiter delayed (limiterDelayed), those of them that were late, wrong or an error (limiterDelayedNotUseful), and the longest wait on each set, including requests a router gave up on while they waited; a workload in which the limiter delayed any late, wrong or error action, for any candidate, is inconclusive.`,
    ].join(" ");
    const throttles = readLines(path.join(runDir, "throttles.ndjson")).length;
    const provenance = {
      command, gitSha, gitDirty, node: process.version, os: `${process.platform} ${process.arch} ${os.release()}`, cpus: os.cpus().length, region, scope,
      loadAverage: host.loadAverage,
      runner: runnerShas, scoringVersion: SCORING.version,
      lasso: releaseInfo, erpc: erpc && { version: erpc.version, binary: path.basename(erpc.bin), sha256: erpc.sha256 },
      viem: viemPkg && { version: viemPkg.version, integrity: viemPkg.integrity, lockSha256: viemPkg.lockSha256 },
      listeners: listening, holdFiles: HOLD_FILES.map(sanitize), holdSeenMs,
      upstreams: upstreamFacts,
      leftOut: o.mock ? [] : Object.entries(LEFT_OUT).filter(([u]) => !o.upstreams.includes(u)).map(([slug, reason]) => ({ slug, url: UPSTREAMS[slug].url, reason })),
      frozen, frozenSha256, caps, rateCeilings, refusedDispatches: refused, blockedMethods: blocked, heldRequests: held, rateLimits, throttles, stopReason,
      crossCheck: scored.crossCheck, bypass: scored.bypass,
      measureStartMs: Number.isFinite(measureStartMs) ? measureStartMs : null, measureEndMs,
      measureWindowMs: Number.isFinite(measureStartMs) ? Math.round(measureEndMs - measureStartMs) : 0,
    };
    fs.writeFileSync(path.join(runDir, "provenance.json"), JSON.stringify(provenance, null, 2) + "\n");

    const summary = {
      schema: 1, kind: o.mock ? "mock" : "live", scope, pilot: o.pilot, scoringVersion: SCORING.version, scoringSha256: frozen["scoring.json"],
      startedAt: startedAt.toISOString(), finishedAt: new Date().toISOString(),
      chain: o.chain, region, command, methodology, host,
      candidates: candidateRows, workloads: scored.workloads,
      rounds: { planned: o.rounds, completed: roundsDone }, earlyStop: Boolean(stopReason), stopReason, caps, frozenSha256, gitSha,
      methodsObserved: scored.methodsObserved, blockedMethods: blocked, heldRequests: held, rateCeilings,
      eligibilityCalls: scored.eligibilityCalls, referenceCalls: scored.referenceCalls,
      upstreams: provenance.upstreams, leftOut: provenance.leftOut,
    };
    const errors = validateSummary(summary);
    if (errors.length) throw new Error(`summary does not match the schema: ${errors.join("; ")}`);
    const text = JSON.stringify(summary, null, 2) + "\n";
    fs.writeFileSync(path.join(runDir, "summary.json"), text);
    const target = !o.pilot && !o.mock && process.env.ROUTING_PROOF_OUTPUT ? path.resolve(process.env.ROUTING_PROOF_OUTPUT) : null;
    if (target) { fs.mkdirSync(path.dirname(target), { recursive: true }); fs.writeFileSync(target, text); }
    await cleanup();
    for (const w of scored.workloads) say(`${w.id}: ${w.verdict}. ${w.reason}`);
    const summaryPath = target ?? path.join(runDir, "summary.json");
    say(`summary ${repoRelative(summaryPath) ?? sanitize(summaryPath)}`);
    if (holdFile) { say(`stopped early: ${stopReason}`); return 3; }
    return 0;
  } catch (e) {
    await cleanup();
    throw e;
  }
}

// Strips absolute paths and any non-loopback address from every text file the run kept. The
// frozen configs are left as hashed; they hold only loopback URLs.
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
main().then((code) => process.exit(code), (e) => {
  console.error(`live run failed: ${sanitize(e.stack ?? e.message)}`);
  process.exit(1);
});
