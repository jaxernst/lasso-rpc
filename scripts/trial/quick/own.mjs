// Own-URL mode: Lasso and the script on URLs you pass, at a low rate, through a local proxy that counts every call.
// QUICK_OWN=<file> scripts/trial/run.sh quick. The file has one plan per line: `<url> <units> <window ms> [<units per read>]`,
// for example `https://example.invalid/key 25 1000`. Blank lines and lines starting with # are skipped.
//
// It can't show pooling: at this rate no plan's limit is reached. It shows that Lasso serves reads through these URLs,
// how its answers compare with the script's, and what each costs in upstream calls.
//
// The URLs stay in this process. Lasso and the script get 127.0.0.1 addresses, and every table names plans p1, p2 and so
// on. The proxy forwards only read-only methods, at most PER_URL_RATE calls a second to any one URL, and nothing past the
// budget printed before the run starts.
import fs from "node:fs";
import path from "node:path";
import http from "node:http";
import readline from "node:readline/promises";
import { setTimeout as sleep } from "node:timers/promises";
import { Window, rng, DEADLINE_MS } from "./plans.mjs";
import { script, send } from "./script.mjs";
import { startLasso, stopAll } from "./lasso.mjs";

const RATE = 2, HARD_CAP = 5000, PER_URL_RATE = 5, BACKGROUND_PER_URL_S = 1;
const READ_ONLY = new Set(["eth_chainId", "net_version", "eth_syncing", "web3_clientVersion", "eth_blockNumber", "eth_getBlockByNumber",
  "eth_getBlockByHash", "eth_call", "eth_getBalance", "eth_getTransactionCount", "eth_getTransactionReceipt", "eth_getLogs", "eth_gasPrice",
  "eth_maxPriorityFeePerGas", "eth_feeHistory", "eth_getCode"]);
// Receipts need a real transaction, so this mix reads nonces in their place.
const MIX = { eth_call: 0.40, eth_blockNumber: 0.20, eth_getBalance: 0.20, eth_getBlockByNumber: 0.10, eth_getTransactionCount: 0.07, eth_getLogs: 0.03 };
const hex = (n) => "0x" + BigInt(n).toString(16);
const addr = (n) => "0x" + BigInt(n).toString(16).padStart(40, "0");

function plansFrom(file) {
  return fs.readFileSync(file, "utf8").split("\n").map((l) => l.trim()).filter((l) => l && !l.startsWith("#")).map((l, i) => {
    const [url, units, ms, perRead = "1"] = l.split(/\s+/);
    if (!/^https?:\/\//.test(url) || !(Number(units) > 0) || !(Number(ms) > 0) || !(Number(perRead) > 0)) throw new Error(`line ${i + 1} of QUICK_OWN is not <url> <units> <window ms> [<units per read>]`);
    return { name: `p${i + 1}`, url, cost: () => Number(perRead), window: { ms: Number(ms), max: Number(units) } };
  });
}

// One local port per setup and URL, so each setup's calls are counted apart. Every forwarded call counts against one
// shared budget and one per-URL rate; past either, or for a method that isn't read-only, the proxy answers by itself
// and sends nothing.
function proxy(plans, setups, basePort, budget) {
  const counts = Object.fromEntries(setups.map((s) => [s, Object.fromEntries(plans.map((p) => [p.name, { calls: 0, errors: 0 }]))]));
  const state = { sent: 0, head: 0 }, seconds = plans.map(() => new Window({ ms: 1000, max: PER_URL_RATE }));
  const port = (s, i) => basePort + 20 * s + i;
  const servers = setups.flatMap((setup, s) => plans.map((p, i) => {
    const second = seconds[i], count = counts[setup][p.name];
    return http.createServer(async (req, res) => {
      let body = "";
      for await (const c of req) body += c;
      const reply = (status, obj) => { res.statusCode = status; res.setHeader("content-type", "application/json"); res.end(JSON.stringify(obj)); };
      let items;
      try { items = [JSON.parse(body)].flat(); } catch { return reply(400, { jsonrpc: "2.0", id: null, error: { code: -32700, message: "parse error" } }); }
      const id = items[0]?.id ?? null;
      if (!items.every((x) => READ_ONLY.has(x?.method))) return reply(200, { jsonrpc: "2.0", id, error: { code: -32601, message: "not forwarded by the quick check" } });
      const now = Date.now();
      if (state.sent + items.length > budget || !second.fits(items.length, now)) return reply(429, { jsonrpc: "2.0", id, error: { code: 429, message: "quick check budget: too many requests" } });
      second.add(items.length, now);
      state.sent += items.length;
      count.calls += items.length;
      try {
        const r = await fetch(p.url, { method: "POST", headers: { "content-type": "application/json" }, body, signal: AbortSignal.timeout(10_000) });
        const text = await r.text();
        for (const x of [JSON.parse(text)].flat()) {
          if (x?.error) count.errors++;
          const n = typeof x?.result === "string" && items.find((y) => y.id === x.id)?.method === "eth_blockNumber" ? Number(x.result) : Number(x?.result?.number);
          if (n > state.head) state.head = n;
        }
        res.statusCode = r.status;
        res.setHeader("content-type", "application/json");
        if (r.headers.get("retry-after")) res.setHeader("retry-after", r.headers.get("retry-after"));
        res.end(text);
      } catch {
        count.errors++;
        reply(502, { jsonrpc: "2.0", id, error: { code: -32603, message: `${p.name} did not answer` } });
      }
    }).listen(port(s, i), "127.0.0.1");
  }));
  const local = (setup) => (name) => `http://127.0.0.1:${port(setups.indexOf(setup), plans.findIndex((p) => p.name === name))}/`;
  return { counts, state, local, close: () => servers.forEach((x) => x.close()) };
}

export async function own(out, rel, { file, reads, basePort, scriptName }) {
  const plans = plansFrom(file);
  if (plans.length < 2) throw new Error("QUICK_OWN needs at least two URLs");
  const seconds = Math.ceil(reads / RATE), background = plans.length * BACKGROUND_PER_URL_S * (seconds + 60) * (scriptName === "script-c" ? 2 : 1);
  const startCalls = plans.length + 1, budget = 2 * reads + background + startCalls;
  console.log([
    `Own URLs: ${plans.map((p) => p.name).join(", ")}. Lasso and ${scriptName} each send ${reads} reads at ${RATE} a second (${seconds} s), ${2 * reads} in all.`,
    `Lasso's health checks${scriptName === "script-c" ? " and the script's head checks" : ""} may add up to ${background}, and checking the chain id and head adds ${startCalls}: at most ${budget} requests, at most ${PER_URL_RATE} a second to any one URL.`,
    "Only read-only methods are forwarded; nothing is ever sent as a transaction.",
    "This can't show pooling: at this rate no plan's limit is reached. It shows that Lasso serves reads through these URLs and what that costs in calls.",
  ].join("\n"));
  if (budget > HARD_CAP) { console.error(`that is over the hard cap of ${HARD_CAP} requests; lower QUICK_READS`); return 1; }
  const rl = readline.createInterface({ input: process.stdin, output: process.stdout });
  const ok = (await rl.question("Type yes to send them: ")).trim() === "yes";
  rl.close();
  if (!ok) { console.log("Nothing sent."); return 1; }

  const setups = ["lasso", scriptName], px = proxy(plans, setups, basePort, budget), start = px.local(scriptName);
  const chainIds = await Promise.all(plans.map((p) => send(start(p.name), "eth_chainId", [], 10_000).then(Number, () => null)));
  if (chainIds.some((c) => c === null || c !== chainIds[0])) { console.error(`the URLs don't agree on a chain id: ${chainIds.map((c, i) => `${plans[i].name} ${c}`).join(", ")}`); px.close(); return 1; }
  const pinned = Number(await send(start(plans[0].name), "eth_blockNumber", [], 10_000)) - 5;
  const lassoUrl = await startLasso(rel, path.join(out, "lasso"), basePort + 50, "own",
    [{ key: "own", id: chainIds[0], urls: plans.map((p) => [p.name, px.local("lasso")(p.name)]) }]);
  // The script reads its limits from the file, as an author types them in from each plan's page.
  const ownPlans = Object.fromEntries(plans.map((p) => [p.name, p]));
  const clients = { lasso: (m, p, d) => send(`${lassoUrl}/own`, m, p, d - Date.now()), [scriptName]: script(px.local(scriptName), { checks: scriptName === "script-c", plans: ownPlans }) };

  // Pinned reads ask for block `pinned`, so two right answers are equal. Latest reads must be within one block of the
  // highest head any URL has reported.
  const r = rng(7), methods = Object.entries(MIX), rows = { lasso: [], [scriptName]: [] }, open = [];
  const pick = () => { let x = r(); for (const [m, p] of methods) if ((x -= p) < 0) return m; return methods[0][0]; };
  const T = Date.now() + 1000;
  for (let i = 0; i < reads; i++) {
    const at = T + (i * 1000) / RATE, w = at - Date.now();
    if (w > 1) await sleep(w);
    const m = pick(), a = Math.floor(r() * 0xffffff) + 1;
    const params = { eth_call: [{ to: addr(a), data: "0x" }, hex(pinned)], eth_getBalance: [addr(a), hex(pinned)], eth_getTransactionCount: [addr(a), hex(pinned)],
      eth_getLogs: [{ address: addr(a), fromBlock: hex(pinned - 9), toBlock: hex(pinned) }], eth_blockNumber: [], eth_getBlockByNumber: ["latest", false] }[m];
    for (const [name, call] of Object.entries(clients)) {
      const t = Date.now();
      open.push(call(m, params, Math.floor(at) + DEADLINE_MS).then((x) => ({ x }), (e) => ({ e: String(e.message).slice(0, 80) })).then((o) => {
        const ms = Date.now() - at, latest = m === "eth_blockNumber" ? Number(o.x) : m === "eth_getBlockByNumber" ? Number(o.x?.number) : null;
        rows[name][i] = { m, ms, ...o, stale: latest !== null && !o.e && !(latest >= px.state.head - 1), t };
      }));
    }
  }
  await Promise.all(open);
  stopAll();
  px.close();

  const names = Object.keys(clients), [L, S] = names, line = (xs) => `| ${xs.join(" | ")} |`;
  const outcome = (name, i) => {
    const y = rows[name][i], other = rows[name === L ? S : L][i];
    if (y.e) return "error";
    if (y.ms > DEADLINE_MS) return "late";
    if (y.stale) return "behind";
    if (!["eth_blockNumber", "eth_getBlockByNumber"].includes(y.m) && !other.e && JSON.stringify(y.x) !== JSON.stringify(other.x)) return "disagrees";
    return "answered";
  };
  const text = ["# Quick check on your URLs", "",
    "This can't show pooling: at this rate no plan's limit is reached. It shows that Lasso serves reads through these URLs and what that costs in calls.",
    "Pinned reads that disagree are marked for both setups; with two answers there is no telling which is right.", "",
    line(["Setup", "Reads", "Answered in time", "Behind the newest head", "Disagree", "Late", "Errors", "p50 / p99 ms"]), line(Array(8).fill("---"))];
  for (const name of names) {
    const tally = {}; rows[name].forEach((_, i) => { const o = outcome(name, i); tally[o] = (tally[o] ?? 0) + 1; });
    const ms = rows[name].filter((y) => !y.e).map((y) => Math.round(y.ms)).sort((a, b) => a - b), q = (p) => ms[Math.min(ms.length - 1, Math.floor(p * ms.length))] ?? "-";
    text.push(line([name, reads, tally.answered ?? 0, tally.behind ?? 0, tally.disagrees ?? 0, tally.late ?? 0, tally.error ?? 0, `${q(0.5)} / ${q(0.99)}`]));
  }
  text.push("", line(["Plan", ...setups.map((s) => `${s}: calls / errors`)]), line(["---", ...setups.map(() => "---")]),
    ...plans.map((p) => line([p.name, ...setups.map((s) => `${px.counts[s][p.name].calls} / ${px.counts[s][p.name].errors}`)])),
    line(["calls per read", ...setups.map((s) => (plans.reduce((t, p) => t + px.counts[s][p.name].calls, 0) / reads).toFixed(2))]),
    "", `Forwarded in all: ${px.state.sent} of a budget of ${budget}, for ${2 * reads} reads. The script's count includes the start's chain id and block number checks; Lasso's includes its health checks.`);
  fs.writeFileSync(path.join(out, "report.md"), text.join("\n") + "\n");
  console.log(text.join("\n"));
  return 0;
}
