// A local stand-in for a public Ethereum endpoint, for `--mock` runs and tests. Answers are a
// deterministic function of the normalized request, so every honest mock agrees however a router
// reformats it, and Multicall3.getBlockNumber() reports the same head as eth_blockNumber.
// `wrongEvery` makes one return a different answer on every nth state read, and `limitEvery`
// answers every nth state read with HTTP 429 and a one-second Retry-After.
import http from "node:http";
import crypto from "node:crypto";
import { requestKey } from "./apps.mjs";

const hash = (x) => "0x" + crypto.createHash("sha256").update(JSON.stringify(x)).digest("hex");
const hex = (n) => "0x" + n.toString(16);

export async function startMockUpstream({ latencyMs = 10, wrongEvery = 0, limitEvery = 0, headStart = 20_000_000, blockMs = 12_000 } = {}) {
  let reads = 0, limited = 0;
  const started = Date.now();
  const head = () => headStart + Math.floor((Date.now() - started) / blockMs);
  const block = (tag) => {
    const n = tag === "latest" || tag === "pending" ? head() : tag === "finalized" || tag === "safe" ? head() - 64 : tag === "earliest" ? 0 : Number(tag);
    return { number: hex(n), hash: hash(["block", n]), parentHash: hash(["block", n - 1]), timestamp: hex(1_700_000_000 + n * 12), gasLimit: "0x1c9c380", gasUsed: "0x0", baseFeePerGas: "0x1", transactions: [], uncles: [] };
  };
  const answer = (p) => {
    if (p.method === "eth_chainId") return "0x1";
    if (p.method === "net_version") return "1";
    if (p.method === "net_listening") return true;
    if (p.method === "eth_syncing") return false;
    if (p.method === "eth_blockNumber") return hex(head());
    if (p.method === "eth_getBlockByNumber") return block(p.params?.[0] ?? "latest");
    if (p.method === "eth_call" && String(p.params?.[0]?.data).startsWith("0x42cbb15c")) return "0x" + head().toString(16).padStart(64, "0");
    reads++;
    return "0x" + (wrongEvery && reads % wrongEvery === 0 ? "ff" : "00") + hash(requestKey(p.method, p.params) ?? [p.method, p.params]).slice(2);
  };
  const server = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const c of req) chunks.push(c);
    const body = JSON.parse(Buffer.concat(chunks).toString("utf8"));
    await new Promise((r) => setTimeout(r, latencyMs));
    const stateReads = (Array.isArray(body) ? body : [body]).filter((p) => p.method === "eth_call" || p.method === "eth_getBalance").length;
    if (limitEvery && stateReads && ++limited % limitEvery === 0) {
      res.writeHead(429, { "content-type": "application/json", "retry-after": "1" }).end(JSON.stringify({ jsonrpc: "2.0", id: body.id ?? null, error: { code: 429, message: "Too Many Requests" } }));
      return;
    }
    const one = (p) => ({ jsonrpc: "2.0", id: p.id, result: answer(p) });
    res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify(Array.isArray(body) ? body.map(one) : one(body)));
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  return { url: `http://127.0.0.1:${server.address().port}`, close: () => new Promise((r) => { server.closeAllConnections(); server.close(r); }) };
}
