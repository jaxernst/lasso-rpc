// A local stand-in for a public EVM endpoint, for `--mock` runs and tests. Answers are a
// deterministic function of the normalized request, so every honest mock agrees however a router
// reformats it. `wrongEvery` makes one return a different answer on every nth state read, and
// `limitEvery` answers every nth state read with HTTP 429 and a one-second Retry-After. With
// `chain` (live/mock-chain.mjs) it serves blocks, receipts and logs from that chain; `omitLogEvery`
// drops the last log from every nth log answer, `throttleAt` answers that one request (counted from
// 1) with HTTP 429 and `Retry-After: retryAfterS`, and `pruneDepth` refuses state reads more than
// that many blocks below the chain head, as a pruned node does.
import http from "node:http";
import crypto from "node:crypto";
import { requestKey } from "./apps.mjs";

const hash = (x) => "0x" + crypto.createHash("sha256").update(JSON.stringify(x)).digest("hex");
const hex = (n) => "0x" + n.toString(16);
const STATE = new Set(["eth_getBalance", "eth_call", "eth_getStorageAt", "eth_getProof", "eth_getCode"]);

export async function startMockUpstream({ latencyMs = 10, wrongEvery = 0, limitEvery = 0, headStart = 20_000_000, blockMs = 12_000, chainId = 1, chain = null, omitLogEvery = 0, throttleAt = 0, retryAfterS = 1, pruneDepth = 0 } = {}) {
  let reads = 0, limited = 0, logReads = 0, requests = 0;
  const started = Date.now();
  const head = () => headStart + Math.floor((Date.now() - started) / blockMs);
  const block = (tag) => {
    const n = tag === "latest" || tag === "pending" ? head() : tag === "finalized" || tag === "safe" ? head() - 64 : tag === "earliest" ? 0 : Number(tag);
    return { number: hex(n), hash: hash(["block", n]), parentHash: hash(["block", n - 1]), timestamp: hex(1_700_000_000 + n * 12), gasLimit: "0x1c9c380", gasUsed: "0x0", baseFeePerGas: "0x1", transactions: [], uncles: [] };
  };
  const answer = (p) => {
    if (p.method === "eth_chainId") return hex(chainId);
    if (p.method === "net_version") return String(chainId);
    if (p.method === "net_listening") return true;
    if (p.method === "eth_syncing") return false;
    if (pruneDepth && chain && STATE.has(p.method) && Number(BigInt(p.params.at(-1))) < chain.head() - pruneDepth) throw new Error("missing trie node: historical state is not available");
    if (chain?.methods.has(p.method)) {
      const result = chain.answer(p.method, p.params);
      if (p.method === "eth_getLogs" && omitLogEvery && ++logReads % omitLogEvery === 0) return result.slice(0, -1);
      return result;
    }
    if (p.method === "eth_blockNumber") return hex(head());
    if (p.method === "eth_getBlockByNumber") return block(p.params?.[0] ?? "latest");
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
    if (throttleAt && ++requests === throttleAt) {
      res.writeHead(429, { "content-type": "application/json", "retry-after": String(retryAfterS) }).end(JSON.stringify({ jsonrpc: "2.0", id: null, error: { code: 429, message: "Too Many Requests" } }));
      return;
    }
    const one = (p) => { try { return { jsonrpc: "2.0", id: p.id, result: answer(p) }; } catch (e) { return { jsonrpc: "2.0", id: p.id, error: { code: -32000, message: e.message } }; } };
    res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify(Array.isArray(body) ? body.map(one) : one(body)));
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  return { url: `http://127.0.0.1:${server.address().port}`, close: () => new Promise((r) => { server.closeAllConnections(); server.close(r); }) };
}
