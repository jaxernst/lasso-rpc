// Live comparison: Lasso, eRPC, a viem fallback client and each upstream alone, all through one
// recording proxy, on app workloads pinned to agreed blocks. One chain per process; a comma list
// of chains runs them one after another.
// Usage: node live.mjs --help
import { spawn, execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import net from "node:net";
import crypto from "node:crypto";
import { fileURLToPath, pathToFileURL } from "node:url";
import { APPS, materialize, requestKey } from "./live/apps.mjs";
import { Recorder } from "./live/proxy.mjs";
import { SCORING, requestOutcome, actionOutcome, tally, verdict, callBreakdown, validateSummary } from "./live/score.mjs";
import { startMockUpstream } from "./live/mock-upstream.mjs";
import { mockChain } from "./live/mock-chain.mjs";
import { CHAINS, upstreamInfo, lassoProvider, lassoChainSettings } from "./live/chains.mjs";
import { probeChain, isArchiveRefusal } from "./live/eligibility.mjs";
import { referenceBuilder, TIERS } from "./live/reference.mjs";
import { fieldWorkloads, prepareRound, scenario as fieldScenario, detail, markFirstBurst } from "./live/field.mjs";
import { canonical } from "./live/verify.mjs";
import { activeHold, holdMessage, HOLD_EXIT, ProviderHolds } from "./live/guard.mjs";

const KIT = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(KIT, "../..");
const PINS = JSON.parse(fs.readFileSync(path.join(KIT, "live/pins.json"), "utf8"));
const CACHE = process.env.LIVE_CACHE || path.join(KIT, "results/.cache");

const HELP = `Live routing comparison on public keyless upstreams.

Usage: scripts/trial/live.sh [--chain ethereum] [--rounds N] [--out DIR] [options]
       scripts/trial/live.sh --plan FILE --chain ethereum,base,arbitrum --out DIR [options]

Runs lasso, erpc, viem and direct-<upstream> through a recording proxy, pinned to a block a few
behind head each round, and writes summary.json plus raw evidence. Read-only methods only.

Without --plan it runs the three Ethereum app workloads (wallet-portfolio, dex-quote,
lending-market) on PublicNode and BlockPI and checks answers by upstream agreement. With --plan it
runs the plan's workloads and upstreams for each chain, checks answers against an independent
reference (header hashes, receipts roots, Merkle proofs, split log ranges; see live/reference.mjs),
and writes one summary per chain to DIR/<chain>/summary.json and an index to DIR/index.json.

Options:
  --chain LIST            Chains to run, comma separated (default ethereum). Known: ${Object.keys(CHAINS).join(", ")}.
                          Chains other than ethereum need --plan.
  --plan FILE             Executable plan JSON (shape: testPlan() in live/field.test.mjs): per chain the
                          upstreams to use, reference-only witnesses, workloads, log ranges, depths,
                          plus deadlines and caps. Plan runs never write to ROUTING_PROOF_OUTPUT or
                          ROUTING_PROOF_DIR.
  --workloads LIST        Comma list of workload ids to run (default: all the plan lists for the chain).
  --rounds N              Scored rounds (default 8, or the plan's; 3 with --pilot).
  --out DIR               Run directory. summary.json goes to DIR/summary.json.
  --candidates LIST       Comma list (default lasso,erpc,viem and direct-<slug> per upstream).
  --upstreams LIST        Comma list of upstream slugs (default publicnode,blockpi, or the plan's use list).
  --witnesses LIST        Comma list of upstreams that answer only eligibility and reference reads, never
                          a candidate (default: the plan's witnesses; none with --mock).
  --pilot                 Small exploratory run: marked "scope": "pilot" and never written to
                          ROUTING_PROOF_OUTPUT.
  --gap-ms MS             Spacing between scheduled actions across all candidates (default 400).
  --max-dispatches N      Hard cap on upstream dispatches for the whole run (default 6000).
  --stop-after-rate-limits N  Stop the run once an upstream has asked to slow down N times (default 20).
  --settle-s S            Idle seconds after all candidates are healthy, before warm-up (default 30).
  --region TEXT           Host region recorded in the summary (default: host time zone).
  --mock                  Use two local mock upstreams instead of real ones (kind "mock").
  -h, --help              Show this help.

Environment:
  ROUTING_PROOF_OUTPUT    When set, summary.json is written to this path instead of DIR/summary.json
                          (a copy stays in the run directory). Ignored with --pilot and --plan.
  ROUTING_PROOF_DIR       When set, the run directory is created under it as <UTC time>-<scope>,
                          and --out is not needed. Ignored with --plan.
  LASSO_ARCHIVE           Path to a local Lasso ${PINS.lasso.version} archive; it must match the pinned sha256,
                          unless LASSO_REVISION names the unreleased build it holds.
  LASSO_REVISION          Git revision of the Lasso build in LASSO_ARCHIVE; it becomes lasso's version.
  LIVE_CACHE              Where downloads, the viem install and provider holds are kept
                          (default scripts/trial/results/.cache).
  LIVE_HOLD_FILE          Colon list of files whose presence forbids real traffic on this host.

Exit status: 0 when every run completes, whatever the verdicts; 1 when execution fails (a candidate
does not start, the runner crashes, or a summary cannot be written); 2 for bad arguments; ${HOLD_EXIT} when
a hold file forbids real traffic (nothing was sent).`;

// Ethereum upstreams that are left out of the default set, and why.
const LEFT_OUT = {
  drpc: "eth.drpc.org failed the TLS handshake from the run host with both Node and curl on 2026-12-21, so it is not a default upstream",
};

// ---------- arguments ----------
function parseArgs(argv) {
  const o = { chains: ["ethereum"], pilot: false, mock: false };
  const value = (i) => { if (argv[i + 1] === undefined) usage(`${argv[i]} needs a value`); return argv[i + 1]; };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "-h" || a === "--help") { console.log(HELP); process.exit(0); }
    else if (a === "--pilot") o.pilot = true;
    else if (a === "--mock") o.mock = true;
    else if (a === "--chain") o.chains = value(i++).split(",").filter(Boolean);
    else if (a === "--plan") o.planFile = value(i++);
    else if (a === "--workloads") o.workloads = value(i++).split(",").filter(Boolean);
    else if (a === "--rounds") o.rounds = positive(value(i++), a);
    else if (a === "--out") o.out = value(i++);
    else if (a === "--candidates") o.candidates = value(i++).split(",").filter(Boolean);
    else if (a === "--upstreams") o.upstreams = value(i++).split(",").filter(Boolean);
    else if (a === "--witnesses") o.witnesses = value(i++).split(",").filter(Boolean);
    else if (a === "--gap-ms") o.gapMs = positive(value(i++), a);
    else if (a === "--max-dispatches") o.maxDispatches = positive(value(i++), a);
    else if (a === "--stop-after-rate-limits") o.stopAfterRateLimits = positive(value(i++), a);
    else if (a === "--settle-s") o.settleS = nonNegative(value(i++), a);
    else if (a === "--region") o.region = value(i++);
    else usage(`unknown argument ${a}`);
  }
  for (const c of o.chains) if (!CHAINS[c]) usage(`unknown chain ${c}; known: ${Object.keys(CHAINS).join(", ")}`);
  if (o.planFile) {
    try { o.plan = JSON.parse(fs.readFileSync(o.planFile, "utf8")); } catch (e) { usage(`cannot read plan ${o.planFile}: ${e.message}`); }
    for (const c of o.chains) if (!o.plan.chains?.[c]) usage(`plan ${o.plan.id} has no chain ${c}`);
    if (!o.out) usage("a plan run needs --out DIR");
  } else if (o.chains.some((c) => c !== "ethereum")) usage("chains other than ethereum need --plan");
  if (o.chains.length > 1) return o;
  o.chain = o.chains[0];
  const planned = o.plan?.chains[o.chain];
  o.upstreams ??= o.mock ? ["mock1", "mock2"] : planned ? planned.upstreams.use : ["publicnode", "blockpi"];
  o.witnesses = (o.witnesses ?? (!o.mock && planned ? planned.upstreams.witnesses : [])).filter((w) => !o.upstreams.includes(w));
  if (!o.mock) for (const u of [...o.upstreams, ...o.witnesses]) { try { upstreamInfo(o.chain, u); } catch { usage(`unknown upstream ${u} on ${o.chain}`); } }
  o.candidates ??= [...(o.mock ? [] : ["lasso", "erpc", "viem"]), ...o.upstreams.map((u) => `direct-${u}`)];
  for (const c of o.candidates) {
    if (!["lasso", "erpc", "viem"].includes(c) && !(c.startsWith("direct-") && o.upstreams.includes(c.slice(7)))) usage(`unknown candidate ${c}`);
  }
  const known = [...(o.chain === "ethereum" ? APPS.map((a) => a.id) : []), ...(o.plan ? fieldWorkloads(o.plan, o.chain).map((w) => w.id) : [])];
  o.workloads ??= planned ? planned.workloads : APPS.map((a) => a.id);
  for (const w of o.workloads) if (!known.includes(w)) usage(`unknown workload ${w} on ${o.chain}; known: ${known.join(", ")}`);
  const caps = o.plan?.caps ?? {};
  o.rounds ??= o.pilot ? 3 : planned?.rounds ?? o.plan?.rounds ?? 8;
  o.gapMs ??= o.mock ? 20 : caps.gapMs ?? 400;
  o.maxDispatches ??= planned?.maxDispatches ?? caps.maxDispatches ?? 6000;
  o.stopAfterRateLimits ??= caps.stopAfterRateLimits ?? 20;
  o.settleS ??= o.mock ? 0 : o.pilot ? 15 : caps.settleS ?? 30;
  if (!o.out && !process.env.ROUTING_PROOF_DIR) usage("give --out DIR or set ROUTING_PROOF_DIR");
  return o;
}
function usage(msg) { console.error(`${msg}\n\n${HELP}`); process.exit(2); }
function positive(v, name) { const n = Number(v); if (!Number.isInteger(n) || n < 1) usage(`${name} must be a positive integer`); return n; }
function nonNegative(v, name) { const n = Number(v); if (!Number.isFinite(n) || n < 0) usage(`${name} must be a number >= 0`); return n; }

// ---------- small helpers ----------
const t0 = performance.now();
const clock = () => Math.round((performance.now() - t0) * 10) / 10;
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
  const revision = process.env.LASSO_REVISION || null;
  if (got !== want && !revision) throw new Error(`Lasso archive sha256 ${got} does not match the pinned ${want}`);
  const dest = path.join(runDir, "release");
  fs.mkdirSync(dest, { recursive: true });
  execFileSync("tar", ["-xzf", archive, "-C", dest]);
  return { bin: path.join(dest, "lasso/bin/lasso"), dir: dest, version: revision ?? PINS.lasso.version, revision, sha256: got, archive: path.basename(archive), source: sanitize(source) };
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
  return { viem, chains, version: entry.version, integrity: entry.integrity };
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
// The chain's settings and providers from config/profiles/public.yml, without WebSocket (the
// recording proxy is HTTP only, as are the other candidates). Mock upstreams get a bare entry.
function lassoProfile(chain, urls, upstreams, mock = false) {
  const providers = upstreams.map((u) => (mock ? `      - id: "${u}"\n        url: "${urls[u]}"` : lassoProvider(chain, u, urls[u]))).join("\n\n");
  return `---
name: Live trial
slug: trial
---
chains:
  ${chain}:
${lassoChainSettings(chain)}
    providers:
${providers}
`;
}

// eRPC's recommended starting point (docs.erpc.cloud/config/example, 0.7.0): network-scope
// timeout, retry and p70 hedge; upstream-scope retry and circuit breaker; in-memory cache.
function erpcConfig(port, urls, upstreams, chain) {
  const { chainId } = CHAINS[chain];
  const ups = upstreams.map((u) => `      - id: ${u}\n        endpoint: ${urls[u]}\n        evm:\n          chainId: ${chainId}`).join("\n");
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
          chainId: ${chainId}
        alias: ${chain}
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

async function waitFor(check, child, timeoutMs, what) {
  for (const end = Date.now() + timeoutMs; Date.now() < end;) {
    if (child?.spawnError) throw new Error(`${what} failed to start: ${child.spawnError.message}`);
    if (child && child.exitCode !== null) throw new Error(`${what} exited during startup (code ${child.exitCode})`);
    try { if (await check()) return; } catch {}
    await sleep(250);
  }
  throw new Error(`${what} did not become ready in ${timeoutMs / 1000} s`);
}

// ---------- several chains ----------
// Runs each chain in its own process, one after another, into DIR/<chain>, and writes DIR/index.json.
async function runChains(o) {
  const argv = process.argv.slice(2);
  const rest = [];
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === "--chain" || argv[i] === "--out") { i++; continue; }
    rest.push(argv[i]);
  }
  const root = path.resolve(o.out);
  fs.mkdirSync(root, { recursive: true });
  const index = [];
  let held = false;
  for (const chain of o.chains) {
    const hold = o.mock ? null : activeHold();
    if (held || hold) {
      if (hold && !held) console.error(holdMessage(hold));
      held = true;
      index.push({ chain, status: "not run", exitCode: null, summary: null, reason: "host hold" });
      continue;
    }
    const code = await new Promise((resolve) => {
      const child = spawn(process.execPath, [fileURLToPath(import.meta.url), ...rest, "--chain", chain, "--out", path.join(root, chain)], { stdio: "inherit" });
      child.once("exit", (c, signal) => resolve(c ?? (signal ? 1 : 0)));
    });
    if (code === HOLD_EXIT) held = true;
    const summary = path.join(chain, "summary.json");
    index.push({ chain, status: code === 0 ? "completed" : code === HOLD_EXIT ? "held" : "failed", exitCode: code, summary: code === 0 && fs.existsSync(path.join(root, summary)) ? summary : null });
  }
  fs.writeFileSync(path.join(root, "index.json"), JSON.stringify({ schema: 1, plan: o.plan?.id ?? null, chains: index }, null, 2) + "\n");
  const failed = index.some((x) => x.status === "failed");
  return failed ? 1 : held ? HOLD_EXIT : 0;
}

// ---------- the run ----------
async function main() {
  const o = parseArgs(process.argv.slice(2));
  const hold = o.mock ? null : activeHold();
  if (hold) { console.error(holdMessage(hold)); return HOLD_EXIT; }
  if (o.chains.length > 1) return runChains(o);
  const spec = CHAINS[o.chain];
  const plan = o.plan ?? null;
  const scope = o.pilot ? "pilot" : o.mock ? "mock" : plan ? "field" : "daily";
  const startedAt = new Date();
  const loadAtStart = os.loadavg().map((x) => Math.round(x * 10) / 10);
  const runnerFiles = ["live.mjs", "live/apps.mjs", "live/proxy.mjs", "live/score.mjs", "live/pins.json", "live/chains.mjs", "live/eligibility.mjs", "live/field.mjs", "live/reference.mjs", "live/verify.mjs", "live/keccak.mjs", "live/guard.mjs"];
  const runnerShas = Object.fromEntries(runnerFiles.map((f) => [f, fileSha(path.join(KIT, f))]));
  const git = (...args) => { try { return execFileSync("git", ["-C", REPO, ...args], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim(); } catch { return null; } };
  const gitSha = git("rev-parse", "HEAD");
  const trialStatus = git("status", "--porcelain", "--", "scripts/trial");
  const gitDirty = trialStatus === null ? null : trialStatus !== "";
  const stamp = startedAt.toISOString().replace(/[-:]/g, "").replace(/\.\d+Z$/, "Z");
  const runDir = path.resolve(!plan && process.env.ROUTING_PROOF_DIR ? path.join(process.env.ROUTING_PROOF_DIR, `${stamp}-${scope}`) : o.out);
  if (fs.existsSync(runDir) && fs.readdirSync(runDir).length) throw new Error(`run directory is not empty: ${runDir}`);
  for (const d of ["frozen", "logs"]) fs.mkdirSync(path.join(runDir, d), { recursive: true });
  const say = (msg) => console.log(`${new Date().toISOString().slice(11, 19)} ${o.chain} ${msg}`);
  const command = sanitize(["scripts/trial/live.sh", ...process.argv.slice(2)].join(" "));
  say(`run directory ${sanitize(runDir)}`);

  const workloads = [...(o.chain === "ethereum" ? APPS : []), ...(plan ? fieldWorkloads(plan, o.chain) : [])].filter((w) => o.workloads.includes(w.id));
  const deadlinesMs = Object.fromEntries(workloads.map((w) => [w.id, w.deadlineMs]));

  // Upstreams: real endpoints, or local mocks serving one small shared chain. The second mock is
  // slower, answers every 7th state read wrongly and drops a log from every 5th log answer. By slug
  // prefix: "dead" points at a closed port, "omit" drops the last log from every log answer, and
  // "throttle" answers its 40th request with 429 and Retry-After: 2, and "pruned" refuses state
  // reads more than 3 blocks below head.
  const mocks = [];
  const upstreamUrl = {};
  if (o.mock) {
    const addresses = plan?.chains[o.chain].recentLogs?.filters.map((f) => f.address.toLowerCase()) ?? ["0x" + "11".repeat(20)];
    const chain = mockChain({ head0: 400, addresses });
    for (const [i, u] of [...o.upstreams, ...o.witnesses].entries()) {
      if (u.startsWith("dead")) { upstreamUrl[u] = `http://127.0.0.1:${await freePort()}`; continue; }
      const m = await startMockUpstream({
        latencyMs: 5 + 15 * i, wrongEvery: i === 1 ? 7 : 0, omitLogEvery: u.startsWith("omit") ? 1 : i === 1 ? 5 : 0, chainId: spec.chainId, chain,
        ...(u.startsWith("throttle") ? { throttleAt: 40, retryAfterS: 2 } : {}),
        ...(u.startsWith("pruned") ? { pruneDepth: 3 } : {}),
      });
      mocks.push(m);
      upstreamUrl[u] = m.url;
    }
  } else for (const u of [...o.upstreams, ...o.witnesses]) upstreamUrl[u] = upstreamInfo(o.chain, u).url;

  // Retry-After holds outlive the run for real providers, so later runs on this host honor them.
  const holds = new ProviderHolds(o.mock ? path.join(runDir, "holds.json") : path.join(CACHE, "holds.json"));
  const recorder = new Recorder({ logFile: path.join(runDir, "calls.ndjson"), maxDispatches: o.maxDispatches, clock, holds, throttleFile: path.join(runDir, "throttles.ndjson"), chain: o.chain });
  const proxied = {};
  for (const tag of [...o.candidates, "eligibility", "prepare", "reference"]) {
    proxied[tag] = {};
    for (const u of o.upstreams) proxied[tag][u] = await recorder.listen(tag, u, upstreamUrl[u]);
  }
  // Reference witnesses answer the eligibility probe and the reference only.
  for (const w of o.witnesses) for (const tag of ["eligibility", "reference"]) proxied[tag][w] = await recorder.listen(tag, w, upstreamUrl[w]);

  let release = null, erpc = null, viemPkg = null;
  const cleanup = async () => {
    await Promise.all(children.map((c) => stop(c)));
    await recorder.close().catch(() => {});
    await Promise.all(mocks.map((m) => m.close()));
    if (release) fs.rmSync(release.dir, { recursive: true, force: true });
  };

  try {
    // Pinned software, then frozen configs, before the first request to any upstream. Every
    // requested upstream stays in the configs even if it later fails eligibility. Frozen configs
    // name upstreams and ports by placeholder, so a config's sha256 is the same in every run.
    if (o.candidates.includes("lasso")) release = await lassoRelease(runDir);
    if (o.candidates.includes("erpc")) erpc = await erpcBinary();
    if (o.candidates.includes("viem")) viemPkg = await viemModule();
    const ports = { lasso: await freePort(), lassoDist: await freePort(), lassoClosed: await freePort(), erpc: await freePort() };
    const placeholders = Object.fromEntries(o.upstreams.map((u) => [u, `{{upstream:${u}}}`]));
    const frozen = {};
    const freeze = (name, text) => { fs.writeFileSync(path.join(runDir, "frozen", name), text); frozen[name] = sha256(text); };
    if (release) {
      freeze("lasso-trial.yml", lassoProfile(o.chain, placeholders, o.upstreams, o.mock));
      freeze("lasso-public.yml", LASSO_PUBLIC);
    }
    if (erpc) freeze("erpc.yaml", erpcConfig("{{port}}", placeholders, o.upstreams, o.chain));
    if (viemPkg) freeze("viem.json", JSON.stringify({ transport: "fallback", chain: spec.viemChain, order: o.upstreams, ...VIEM_CONFIG }, null, 2) + "\n");
    if (plan) freeze("field-plan.json", fs.readFileSync(o.planFile, "utf8"));
    freeze("scoring.json", JSON.stringify({ ...SCORING, deadlinesMs, reference: plan ? { method: "independent", tiers: TIERS } : { method: "agreement" }, code: { "live/score.mjs": runnerShas["live/score.mjs"], "live/apps.mjs": runnerShas["live/apps.mjs"], "live/reference.mjs": runnerShas["live/reference.mjs"], "live/verify.mjs": runnerShas["live/verify.mjs"] } }, null, 2) + "\n");
    const example = { pin: 1_000_000, items: { recent: "{tx}", intermediate: "{tx}", older: "{tx}" } };
    freeze("workloads.json", JSON.stringify(workloads.map((a) => ({ id: a.id, label: a.label, source: a.source, deadlineMs: a.deadlineMs, actions: a.actions.map((stages) => materialize(stages, plan ? "0xf4240" : "{block}", example)) })), null, 2) + "\n");
    // The schedule never asks one upstream for more than its published rate, even if every request
    // of an action's widest stage went to it.
    const widest = Math.max(1, ...workloads.flatMap((w) => w.actions.flatMap((stages) => stages.map((s) => s.length))));
    const published = o.mock ? [] : o.upstreams.map((u) => [u, upstreamInfo(o.chain, u).limits.requestsPerSecond]).filter(([, r]) => r);
    const gapFloor = Math.max(0, ...published.map(([, r]) => Math.ceil((1000 * widest) / r)));
    const gapMs = Math.max(o.gapMs, gapFloor);
    const caps = {
      gapMs, maxClientActionsPerSecond: Math.round(10_000 / gapMs) / 10, maxDispatches: o.maxDispatches,
      stopAfterRateLimits: o.stopAfterRateLimits, rounds: o.rounds, pinBehind: spec.pinBehind,
      methods: [...new Set(workloads.flatMap((w) => w.actions.flatMap((stages) => stages.flat().map((r) => r.method))))].sort(),
      ...(gapMs > o.gapMs ? { gapRaisedFor: Object.fromEntries(published) } : {}),
      ...(plan ? { referenceGapMs: o.mock ? 0 : plan.caps.referenceGapMs } : {}),
    };
    freeze("plan.json", JSON.stringify({ scope, chain: o.chain, plan: plan?.id ?? null, workloads: o.workloads, candidates: o.candidates, upstreams: o.upstreams, witnesses: o.witnesses, caps, settleS: o.settleS, order: "per round: workloads rotate; within each action the candidate order rotates (Latin square)" }, null, 2) + "\n");
    const sums = Object.entries(frozen).map(([f, h]) => `${h}  ${f}`).join("\n") + "\n";
    fs.writeFileSync(path.join(runDir, "frozen/SHA256SUMS"), sums);
    const frozenSha256 = sha256(sums);
    say(`frozen configs ${frozenSha256.slice(0, 12)}`);

    // Eligibility: reachable, the right chain, a current head and the agreed finalized block. Plan
    // runs also record each upstream's capabilities as conditions.
    const probe = await probeChain({ chain: o.chain, plan, slugs: [...o.upstreams, ...o.witnesses], rpc: (u, m, p) => rpc(proxied.eligibility[u], m, p, 15_000) });
    const row = (r) => (r.eligible ? { slug: r.slug, eligible: true } : { slug: r.slug, eligible: false, reason: sanitize(r.reasons.join("; ")) });
    const eligibility = probe.records.filter((r) => o.upstreams.includes(r.slug)).map(row);
    const witnessRows = probe.records.filter((r) => o.witnesses.includes(r.slug)).map(row);
    const referenceUpstreams = [...probe.records.filter((r) => r.eligible && o.upstreams.includes(r.slug)), ...probe.records.filter((r) => r.eligible && o.witnesses.includes(r.slug))].map((r) => r.slug);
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
        fs.writeFileSync(path.join(data, "config/profiles/public.yml"), LASSO_PUBLIC.replace("{{closed}}", ports.lassoClosed));
        fs.writeFileSync(path.join(data, "config/profiles/trial.yml"), lassoProfile(o.chain, proxied.lasso, o.upstreams, o.mock));
        const env = {
          ...process.env, LASSO_DATA_DIR: data, SECRET_KEY_BASE: crypto.randomBytes(64).toString("base64"), PHX_HOST: "localhost",
          LASSO_NODE_ID: "live-trial", PORT: String(ports.lasso),
          RELEASE_NODE: `lasso_live_${process.pid}@127.0.0.1`, RELEASE_COOKIE: crypto.randomBytes(16).toString("hex"),
          ERL_AFLAGS: `-kernel inet_dist_listen_min ${ports.lassoDist} inet_dist_listen_max ${ports.lassoDist}`,
        };
        const child = start(release.bin, ["start"], { env, cwd: runDir }, path.join(runDir, "logs/lasso.log"));
        const url = `http://127.0.0.1:${ports.lasso}/rpc/profile/trial/${o.chain}`;
        await waitFor(async () => Number(await rpc(url, "eth_chainId", [], 2000)) === spec.chainId, child, 120_000, "lasso");
        clients.lasso = httpClient(url);
        say("lasso ready");
      }
      if (erpc) {
        const config = path.join(runDir, "erpc.yaml");
        fs.writeFileSync(config, erpcConfig(ports.erpc, proxied.erpc, o.upstreams, o.chain));
        const child = start(erpc.bin, ["--require-config", "--config", config, "start"], { cwd: runDir }, path.join(runDir, "logs/erpc.log"));
        const url = `http://127.0.0.1:${ports.erpc}/main/evm/${spec.chainId}`;
        await waitFor(async () => Number(await rpc(url, "eth_chainId", [], 2000)) === spec.chainId, child, 120_000, "erpc");
        clients.erpc = httpClient(url);
        say("erpc ready");
      }
      if (viemPkg) {
        const { createPublicClient, fallback, http } = viemPkg.viem;
        const client = createPublicClient({
          chain: viemPkg.chains[spec.viemChain],
          transport: fallback(o.upstreams.map((u) => http(proxied.viem[u], { timeout: VIEM_CONFIG.attemptTimeoutMs })), { rank: VIEM_CONFIG.rank, retryCount: VIEM_CONFIG.retryCount, retryDelay: VIEM_CONFIG.retryDelay }),
        });
        clients.viem = (method, params) => client.request({ method, params });
        await client.request({ method: "eth_chainId", params: [] });
        say("viem ready");
      }
      if (o.settleS) { say(`settling ${o.settleS} s`); await sleep(o.settleS * 1000); }
    }

    // One request through a candidate, with the client giving up after SCORING.clientGiveUpMs.
    // Answers are compared in canonical form (verify.mjs), so informational fields do not count.
    const send = async (cand, req) => {
      const sentMs = clock();
      const abort = new AbortController();
      let timer;
      const giveUp = new Promise((_, reject) => { timer = setTimeout(() => { abort.abort(); reject(new Error("client gave up")); }, SCORING.clientGiveUpMs); });
      try {
        const result = await Promise.race([clients[cand](req.method, req.params, abort.signal), giveUp]);
        const text = JSON.stringify(canonical(req.method, result));
        return { method: req.method, key: requestKey(req.method, req.params), sentMs, ms: clock() - sentMs, sha: sha256(text ?? "undefined"), bytes: text?.length ?? 0, error: null };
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
    const pickBlock = async () => {
      const heads = await Promise.all(eligible.map((u) => rpc(proxied.reference[u], "eth_blockNumber").then(Number)));
      const pin = Math.min(...heads) - spec.pinBehind;
      return { block: "0x" + pin.toString(16), pin };
    };
    // A read for round preparation: the first eligible upstream that answers.
    const prepareRead = async (method, params) => {
      let last;
      for (const u of eligible) { try { return await rpc(proxied.prepare[u], method, params, 15_000); } catch (e) { last = e; } }
      throw last;
    };
    const needsItems = workloads.some((w) => w.id.startsWith("historical-item-"));
    let stopReason = null;
    const checkStop = () => {
      if (stopReason) return true;
      if (recorder.total >= o.maxDispatches) stopReason = `dispatch budget of ${o.maxDispatches} spent`;
      for (const [u, n] of Object.entries(recorder.rateLimits)) if (n >= o.stopAfterRateLimits) stopReason = `upstream ${u} asked to slow down ${n} times`;
      for (const [u, s] of Object.entries(recorder.retryAfterS)) if (s > (plan?.caps.stopAfterRetryAfterS ?? 60)) stopReason = `upstream ${u} asked for a ${s} s pause`;
      const hostHold = o.mock ? null : activeHold();
      if (hostHold) stopReason = holdMessage(hostHold);
      return Boolean(stopReason);
    };

    // A round sends every action of every workload to every candidate on an open-loop schedule.
    // Slots left when the run stops, or that would send a direct candidate to a provider held by
    // Retry-After, are recorded as never sent.
    const prepLog = fs.openSync(path.join(runDir, "prepare.ndjson"), "a");
    const runRound = async (round, workloadActions) => {
      const { block, pin } = await pickBlock();
      const ctx = { pin, items: {} };
      if (needsItems) {
        const prep = await prepareRound(plan, o.chain, pin, prepareRead);
        ctx.items = prep.items;
        fs.writeSync(prepLog, JSON.stringify({ round, pin, ...prep }) + "\n");
      }
      const order = workloads.map((_, i) => workloads[(i + round) % workloads.length]);
      const slots = [];
      for (const app of order) {
        const n = Math.min(workloadActions, app.actions.length);
        for (let a = 0; a < n; a++) {
          const rot = (round + a) % candidates.length;
          for (const cand of [...candidates.slice(rot), ...candidates.slice(0, rot)]) slots.push({ app, a, cand });
        }
      }
      const startMs = clock() + 200;
      const pending = [];
      for (const [i, s] of slots.entries()) {
        const scheduledMs = startMs + i * gapMs;
        const stages = materialize(s.app.actions[s.a], block, ctx);
        const base = { round, block, workload: s.app.id, action: s.a, candidate: s.cand, scheduledMs, stages };
        if (stopReason) { pending.push({ ...base, answers: [], neverSent: stopReason }); continue; }
        await sleep(scheduledMs - clock());
        if (checkStop()) { pending.push({ ...base, answers: [], neverSent: stopReason }); continue; }
        const heldMs = s.cand.startsWith("direct-") ? holds.remainingMs(s.cand.slice(7)) : 0;
        if (heldMs) { pending.push({ ...base, answers: [], neverSent: `provider held by Retry-After for ${Math.ceil(heldMs / 1000)} s` }); continue; }
        pending.push(runAction(s.cand, stages).then((r) => ({ ...base, ...r })));
      }
      const done = await Promise.all(pending);
      return { block, startMs, done };
    };

    // Reference answers. Without a plan, every eligible upstream must return the same canonical
    // answer. With a plan, live/reference.mjs checks answers against block commitments.
    const references = async (round, done) => {
      const unique = new Map();
      for (const d of done) if (!d.neverSent) for (const r of d.stages.flat()) unique.set(requestKey(r.method, r.params), r);
      const out = {};
      if (plan) {
        const pause = () => sleep(caps.referenceGapMs);
        const reference = referenceBuilder({ rpc: (u, m, p) => rpc(proxied.reference[u], m, p, 15_000), upstreams: referenceUpstreams, seed: round, pause });
        for (const [key, r] of unique) {
          try { out[key] = await reference(r.method, r.params); } catch (e) { out[key] = { agreed: false, reason: `no reference: ${sanitize(e.message).slice(0, 160)}` }; }
        }
        return out;
      }
      for (const [key, r] of unique) {
        const got = await Promise.all(eligible.map((u) => rpc(proxied.reference[u], r.method, r.params, 15_000).then((x) => sha256(JSON.stringify(canonical(r.method, x))), (e) => ({ error: sanitize(e.message).slice(0, 160) }))));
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
    const weakest = (tiers) => tiers.reduce((w, t) => (TIERS.indexOf(t) > TIERS.indexOf(w) ? t : w), tiers[0]);
    if (runnable) {
      say("warm-up round (not scored)");
      try { await runRound(0, 1); } catch (e) { stopReason = `could not read upstream heads: ${sanitize(e.message)}`; }
      measureStartMs = clock();
      for (let round = 1; round <= o.rounds && !checkStop(); round++) {
        let block, done;
        try { ({ block, done } = await runRound(round, Infinity)); } catch (e) { stopReason = `could not read upstream heads: ${sanitize(e.message)}`; break; }
        const refs = await references(round, done);
        for (const [key, ref] of Object.entries(refs)) fs.writeSync(refLog, JSON.stringify({ round, block, key, ...ref }) + "\n");
        for (const d of done) {
          const deadlineMs = deadlinesMs[d.workload];
          const outcomes = d.answers.map((a) => requestOutcome(a, refs[a.key]));
          const latencyMs = d.neverSent ? null : Math.round(d.doneMs - d.scheduledMs);
          const outcome = d.neverSent ? "never-sent" : actionOutcome(outcomes, latencyMs, deadlineMs);
          const tiers = d.answers.map((a) => refs[a.key]?.tier).filter(Boolean);
          const record = { round, block, workload: d.workload, action: d.action, candidate: d.candidate, scheduledMs: d.scheduledMs, latencyMs, outcome,
            ...(d.neverSent ? { neverSent: d.neverSent } : {}),
            ...(tiers.length && outcome !== "unverifiable" && outcome !== "never-sent" ? { tier: weakest(tiers) } : {}),
            ...(d.answers.some((a) => a.error && isArchiveRefusal(a.error)) ? { archiveRefusal: true } : {}),
            requests: d.answers.map((a, i) => ({ method: a.method, key: a.key, sentLagMs: Math.round(a.sentMs - d.scheduledMs), ms: Math.round(a.ms), bytes: a.bytes, sha: a.sha, error: a.error, outcome: outcomes[i] })) };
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
    fs.closeSync(prepLog);
    const measureEndMs = clock();

    // Stop the candidates before reading the log, so every dispatch is in it.
    await Promise.all(children.map((c) => stop(c)));
    const liveCounts = { ...recorder.counts };
    const attempts = { ...recorder.attempts };
    const refused = recorder.refused;
    await recorder.close();
    const logged = fs.readFileSync(path.join(runDir, "calls.ndjson"), "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
    const dispatches = logged.filter((d) => !d.refused && !d.held);
    const heldByProvider = {};
    for (const d of logged) if (d.held) heldByProvider[d.up] = (heldByProvider[d.up] ?? 0) + 1;

    // Score.
    const workloadIds = workloads.map((a) => a.id);
    const breakdown = {}, crossCheck = {};
    for (const c of candidates) {
      const mine = dispatches.filter((d) => d.tag === c);
      breakdown[c] = callBreakdown(mine, { sends: sends[c], measureStartMs, workloads: workloadIds });
      const categorized = breakdown[c].setup + Object.values(breakdown[c].perWorkload).reduce((s, w) => s + w.request + w.retry + w.hedge + w.probe, 0);
      crossCheck[c] = { proxyCounter: liveCounts[c] ?? 0, logLines: mine.length, categorized, ok: (liveCounts[c] ?? 0) === mine.length && mine.length === categorized };
    }
    const runCalls = Object.fromEntries(["eligibility", "prepare", "reference"].map((t) => [t, dispatches.filter((d) => d.tag === t).length]));
    const callGaps = candidates.filter((c) => !crossCheck[c].ok).map((c) => `${c} call counts disagree (counter ${crossCheck[c].proxyCounter}, log ${crossCheck[c].logLines}, categorized ${crossCheck[c].categorized})`);
    const runGaps = [...gaps, ...callGaps];
    if (stopReason) runGaps.push(`run stopped early: ${stopReason}`);
    if (roundsDone < SCORING.minRounds) runGaps.push(`${roundsDone} scored rounds, under ${SCORING.minRounds}`);
    for (const [u, n] of Object.entries(heldByProvider)) runGaps.push(`provider ${u} was held by Retry-After for ${n} requests`);
    if (o.pilot) runGaps.push("pilot run");
    if (plan) markFirstBurst(actions);
    const workloadRows = workloads.map((app) => {
      const results = candidates.map((c) => {
        const mine = actions.filter((x) => x.workload === app.id && x.candidate === c);
        const t = tally(mine);
        const b = breakdown[c].perWorkload[app.id];
        const extra = detail(mine, app.tags);
        return { candidate: c, total: t.total, useful: t.useful, late: t.late, wrong: t.wrong, errors: t.errors, p50Ms: t.p50Ms, p95Ms: t.p95Ms,
          calls: b.request + b.retry + b.hedge + b.probe, unverifiable: t.unverifiable, neverSent: extra.neverSent, scheduled: extra.scheduled,
          archiveRefusals: extra.archiveRefusals, verifiedByTier: extra.verifiedByTier, ...(plan ? { firstBurst: extra.firstBurst, afterFirstBurst: extra.afterFirstBurst } : {}), ...(extra.byTag ? { byTag: extra.byTag } : {}),
          usefulByRound: t.usefulByRound, usefulRoundSd: t.usefulRoundSd, callsBreakdown: b };
      });
      const v = verdict(results, runGaps);
      return { id: app.id, label: app.label, source: app.source, deadlineMs: app.deadlineMs, verdict: v.verdict, reason: v.reason, winners: v.winners, fixUrl: null, results };
    });

    const lassoVersion = release?.revision ? release.revision.slice(0, 12) : PINS.lasso.version;
    const cand = (id) => {
      if (id === "lasso") return { id, label: "Lasso, default route", version: lassoVersion, config: `frozen/lasso-trial.yml sha256:${frozen["lasso-trial.yml"]}` };
      if (id === "erpc") return { id, label: "eRPC, recommended failsafe config", version: PINS.erpc.version, config: `frozen/erpc.yaml sha256:${frozen["erpc.yaml"]}` };
      if (id === "viem") return { id, label: "viem fallback transport, ranked", version: PINS.viem.version, config: `frozen/viem.json sha256:${frozen["viem.json"]}` };
      const slug = id.slice(7);
      if (o.mock) return { id, label: `${slug} alone`, version: "local mock", config: "local mock upstream" };
      const info = upstreamInfo(o.chain, slug);
      return { id, label: `${info.label} alone`, version: "public endpoint", config: `client posts straight to ${info.url}` };
    };
    const candidateRows = candidates.map((id) => ({ ...cand(id), setupCalls: breakdown[id].setup, totalCalls: breakdown[id].total, attempts: attempts[id] ?? 0 }));
    const region = o.region ?? process.env.LIVE_REGION ?? `${Intl.DateTimeFormat().resolvedOptions().timeZone} (host time zone)`;
    const methodology = [
      `${roundsDone} scored rounds after one unscored warm-up round. Each round pins every request to one block, ${spec.pinBehind} below the lowest head the upstreams report, shared by all candidates; historical reads sit fixed depths below it.`,
      `Actions are scheduled open-loop every ${gapMs} ms across all candidates; workloads rotate each round and the candidate order rotates for every action. Latency and deadlines run from the scheduled send time; stages within an action run one after another as the app does.`,
      plan
        ? `An action is useful when every answer matches an independent reference and it finishes within the workload deadline; late when correct but slower; wrong when any answer differs (a shared omission the receipts show is wrong); an error when any request fails or takes over ${SCORING.clientGiveUpMs / 1000} s (archive refusals are counted apart as archiveRefusals); never sent when the run stopped or the provider was held by Retry-After before its slot. The reference checks header hashes, receipts roots, Merkle proofs and split log ranges, and falls back to agreement of every answering upstream (tier "agreement"); without either the action is unverifiable. total is the verified denominator; scheduled counts every slot.`
        : `An action is useful when every answer matches the bytes all upstreams agree on at that block and it finishes within the workload deadline; late when correct but slower; wrong when any answer differs; an error when any request fails or takes over ${SCORING.clientGiveUpMs / 1000} s. Actions whose answers the upstreams did not agree on are unverifiable and left out of totals.`,
      `calls counts every dispatch the recording proxy forwarded for a candidate during measurement, including probes (shared out across workloads), retries and hedges; setup and warm-up dispatches are reported per candidate as setupCalls, attempts counts every request a candidate made of the proxy, forwarded or not, and eligibility, preparation and reference dispatches are reported in runCalls.`,
      `Verdicts compare useful shares with a two-proportion test (|z| > ${SCORING.z} and at least ${SCORING.minEffect * 100} points); fewer than ${SCORING.minRounds} rounds or ${SCORING.minActions} actions per candidate, more than ${SCORING.maxUnverifiableShare * 100}% unverifiable, an early stop, an ineligible upstream, a Retry-After hold or a call-count mismatch make the verdict inconclusive.`,
      `Configs and scoring are frozen with sha256 before the first request. Read-only methods, at most ${caps.maxClientActionsPerSecond} client actions per second, at most ${o.maxDispatches} upstream dispatches, stop after ${o.stopAfterRateLimits} rate-limit answers from one upstream; a real Retry-After holds that provider for every candidate until it passes.`,
    ].join(" ");
    const throttles = fs.existsSync(path.join(runDir, "throttles.ndjson")) ? fs.readFileSync(path.join(runDir, "throttles.ndjson"), "utf8").trim().split("\n").filter(Boolean).length : 0;
    const withUrl = (e) => ({ ...e, url: o.mock ? "local mock" : upstreamInfo(o.chain, e.slug).url });
    const upstreamRows = eligibility.map(withUrl);
    const witnessesOut = witnessRows.map(withUrl);
    const leftOut = o.mock ? [] : plan ? plan.chains[o.chain].upstreams.exclusions : Object.entries(LEFT_OUT).filter(([u]) => !o.upstreams.includes(u)).map(([slug, reason]) => ({ slug, url: upstreamInfo("ethereum", slug).url, reason }));
    const conditions = {
      chain: o.chain, anchor: probe.anchor, pin: probe.pin,
      upstreams: probe.records.map((r) => ({ slug: r.slug, eligible: r.eligible, reasons: r.reasons.map(sanitize), head: r.head ?? null, finalized: r.finalized ?? null, capabilities: r.conditions, ...(o.mock ? {} : { publishedLimits: upstreamInfo(o.chain, r.slug).limits }) })),
      rateLimits: recorder.rateLimits, retryAfterS: recorder.retryAfterS, heldRequests: heldByProvider, throttles,
    };
    fs.writeFileSync(path.join(runDir, "conditions.json"), JSON.stringify(conditions, null, 2) + "\n");
    const provenance = {
      command, gitSha, gitDirty, node: process.version, os: `${process.platform} ${process.arch} ${os.release()}`, cpus: os.cpus().length, region, scope,
      loadAverage: { start: loadAtStart, end: os.loadavg().map((x) => Math.round(x * 10) / 10) },
      runner: runnerShas,
      lasso: release && { version: lassoVersion, archive: release.archive, sha256: release.sha256, source: release.source },
      erpc: erpc && { version: erpc.version, binary: path.basename(erpc.bin), sha256: erpc.sha256 },
      viem: viemPkg && { version: viemPkg.version, integrity: viemPkg.integrity },
      upstreams: upstreamRows, witnesses: witnessesOut, leftOut, plan: plan && { id: plan.id, status: plan.status, sha256: frozen["field-plan.json"] },
      frozen, frozenSha256, caps, refusedDispatches: refused, rateLimits: recorder.rateLimits, stopReason, crossCheck, runCalls, attempts,
      measureWindowMs: Number.isFinite(measureStartMs) ? Math.round(measureEndMs - measureStartMs) : 0,
    };
    fs.writeFileSync(path.join(runDir, "provenance.json"), JSON.stringify(provenance, null, 2) + "\n");

    const scenario = plan
      ? fieldScenario(plan, o.chain, { upstreams: o.upstreams, witnesses: o.witnesses, workloads: o.workloads, candidates: o.candidates, caps, deadlinesMs })
      : {
        id: `live/${o.chain}`, label: `Live comparison: ${o.chain}`, description: "Live, read-only comparison on public keyless upstreams, checked by upstream agreement, with no injected faults.",
        conditions: { chain: o.chain, workloads: o.workloads, deadlinesMs, upstreamOrder: o.upstreams, sampling: { rounds: o.rounds, pinBehind: spec.pinBehind }, budget: { gapMs, maxDispatches: o.maxDispatches, stopAfterRateLimits: o.stopAfterRateLimits }, reference: "agreement of every eligible upstream" },
        controls: o.candidates.filter((c) => c !== "lasso"),
      };
    const summary = {
      schema: 1, kind: o.mock ? "mock" : "live", scope, pilot: o.pilot,
      startedAt: startedAt.toISOString(), finishedAt: new Date().toISOString(),
      chain: o.chain, region, command, methodology, scenario,
      candidates: candidateRows, workloads: workloadRows,
      rounds: { planned: o.rounds, completed: roundsDone }, stopReason, caps, frozenSha256, gitSha,
      upstreams: upstreamRows, ...(plan ? { witnesses: witnessesOut } : {}), leftOut, runCalls, throttles, heldRequests: heldByProvider,
    };
    const errors = validateSummary(summary);
    if (errors.length) throw new Error(`summary does not match the schema: ${errors.join("; ")}`);
    const text = JSON.stringify(summary, null, 2) + "\n";
    fs.writeFileSync(path.join(runDir, "summary.json"), text);
    const target = !o.pilot && !plan && process.env.ROUTING_PROOF_OUTPUT ? path.resolve(process.env.ROUTING_PROOF_OUTPUT) : null;
    if (target) { fs.mkdirSync(path.dirname(target), { recursive: true }); fs.writeFileSync(target, text); }
    await cleanup();
    release = null;
    sanitizeTree(runDir);
    for (const w of workloadRows) say(`${w.id}: ${w.verdict}. ${w.reason}`);
    say(`summary ${sanitize(target ?? path.join(runDir, "summary.json"))}`);
    return 0;
  } catch (e) {
    await cleanup();
    throw e;
  }
}

// Strips the home directory and any non-loopback address from every text file the run kept. The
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
