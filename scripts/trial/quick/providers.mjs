// Fake providers for one setup: every chain gets the four plans, each plan enforcing its own window and listening on
// its own port, so one can go down by itself. node providers.mjs <port> <seed> <chain id>...
// Plan i of chain k listens on <port> + 1 + 4k + i. The control port <port> takes POST /fault {chain, kind} and
// GET /log, which returns every call as [time, chain, plan, method, refused, held].
//
// The faults start when told and last to the end:
//   down        stops listening; connections are refused
//   hang-reads  takes state reads (calls, balances, nonces, receipts, logs) and never answers them; chain id,
//               block number and blocks still answer
//   hang-all    takes everything and never answers
//   slow        answers right, with a median of 2 s and the same long tail
//   refuses     answers everything with its plan's used-up reply
//   behind      answers right for a block 5 behind the newest
//   ahead       makes up the next block: one past the newest, with a hash no other provider has, and state at it
import http from "node:http";
import { setTimeout as sleep } from "node:timers/promises";
import { PLANS, NAMES, Window, rng } from "./plans.mjs";
import { answer, headAt, madeUpHash } from "./chain.mjs";

const [port, seed, ...ids] = process.argv.slice(2).map(Number);
const r = rng(seed * 7 + 1), log = [], faults = {}, servers = {};
const STATE_READS = new Set(["eth_call", "eth_getBalance", "eth_getTransactionCount", "eth_getTransactionReceipt", "eth_getLogs"]);
const windows = ids.map(() => Object.fromEntries(NAMES.map((n) => [n, new Window(PLANS[n].window)])));
const body = async (req) => { let b = ""; for await (const c of req) b += c; return b; };

async function serve(k, name, req, res) {
  const arrived = Date.now(), many = JSON.parse(await body(req)), calls = Array.isArray(many) ? many : [many];
  const plan = PLANS[name], fault = faults[k]?.plan === name ? faults[k].kind : null;
  if (fault === "hang-all" || (fault === "hang-reads" && calls.some((c) => STATE_READS.has(c.method)))) {
    for (const c of calls) log.push([arrived, k, name, c.method, 0, 1]);
    return;
  }
  let status = 200, retry = null;
  const out = calls.map((c) => {
    const entry = [arrived, k, name, c.method, 0, 0];
    log.push(entry);
    const units = plan.cost(c.method);
    let error;
    if (fault === "refuses") { status = plan.usedUp.status; error = { code: plan.usedUp.code, message: plan.usedUp.message }; }
    else if (!windows[k][name].fits(units, arrived)) { status = 429; retry = plan.retryAfter; error = { code: 429, message: "too many requests, slow down" }; }
    if (error) { entry[4] = 1; return { jsonrpc: "2.0", id: c.id, error }; }
    windows[k][name].add(units, arrived);
    // A new block reaches each plan's node up to 300 ms late.
    const head = headAt(arrived - 75 * (NAMES.indexOf(name) + 1)) + (fault === "behind" ? -5 : fault === "ahead" ? 1 : 0);
    const result = answer(c.method, c.params ?? [], head, ids[k]);
    if (fault === "ahead" && result?.number && Number(result.number) === head) result.hash = madeUpHash(head);
    return result === undefined ? { jsonrpc: "2.0", id: c.id, error: { code: -32601, message: "method not found" } } : { jsonrpc: "2.0", id: c.id, result };
  });
  // Delay: a median per plan with a long tail (about 1 in 100 takes four times as long); refusals come back at once.
  const z = Math.sqrt(-2 * Math.log(1 - r())) * Math.cos(2 * Math.PI * r());
  await sleep(out.every((o) => o.error) ? 20 : (fault === "slow" ? 2000 : plan.latency) * Math.exp(0.6 * z));
  if (res.destroyed) return;
  res.statusCode = status;
  res.setHeader("content-type", "application/json");
  if (status === 429 && retry) res.setHeader("retry-after", String(retry));
  res.end(JSON.stringify(Array.isArray(many) ? out : out[0]));
}

http.createServer(async (req, res) => {
  if (req.method === "POST" && req.url === "/fault") {
    const { chain, kind } = JSON.parse(await body(req));
    faults[chain] = { kind, plan: NAMES[0] };
    if (kind === "down") { servers[[chain, NAMES[0]]].close(); servers[[chain, NAMES[0]]].closeAllConnections(); }
    return res.end("{}");
  }
  res.setHeader("content-type", "application/json");
  res.end(req.url === "/log" ? JSON.stringify(log) : "{}");
}).listen(port, "127.0.0.1");
ids.forEach((_, k) => NAMES.forEach((name, i) => {
  servers[[k, name]] = http.createServer((req, res) => serve(k, name, req, res).catch(() => res.destroy())).listen(port + 1 + 4 * k + i, "127.0.0.1");
}));
