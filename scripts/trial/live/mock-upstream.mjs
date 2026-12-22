// A local stand-in for a public Ethereum endpoint, for `--mock` runs and tests. Answers are a
// deterministic function of the request, so every honest mock agrees, and heads advance every
// `blockMs` (eth_blockNumber and Multicall3.getBlockNumber() report them); `wrongEvery` makes one
// return a different answer on every nth state read, and `throttleEvery` answers every nth request
// with HTTP 429 and `retryAfter` (omitted when null).
import http from "node:http";
import crypto from "node:crypto";

export async function startMockUpstream({ latencyMs = 10, wrongEvery = 0, headStart = 20_000_000, blockMs = 12_000, throttleEvery = 0, retryAfter = "1" } = {}) {
  let reads = 0, requests = 0;
  const started = Date.now();
  const answer = (p) => {
    if (p.method === "eth_chainId") return "0x1";
    if (p.method === "net_listening") return true;
    const head = headStart + Math.floor((Date.now() - started) / blockMs);
    if (p.method === "eth_blockNumber") return "0x" + head.toString(16);
    if (p.method === "eth_call" && String(p.params?.[0]?.data).startsWith("0x42cbb15c")) return "0x" + head.toString(16).padStart(64, "0");
    const digest = crypto.createHash("sha256").update(JSON.stringify([p.method, p.params])).digest("hex");
    reads++;
    return "0x" + (wrongEvery && reads % wrongEvery === 0 ? "ff" : "00") + digest;
  };
  const server = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const c of req) chunks.push(c);
    const body = JSON.parse(Buffer.concat(chunks).toString("utf8"));
    await new Promise((r) => setTimeout(r, latencyMs));
    if (throttleEvery && ++requests % throttleEvery === 0) {
      const headers = { "content-type": "application/json", ...(retryAfter === null ? {} : { "retry-after": retryAfter }) };
      res.writeHead(429, headers).end(JSON.stringify({ jsonrpc: "2.0", id: body.id ?? null, error: { code: 429, message: "Too Many Requests" } }));
      return;
    }
    const one = (p) => ({ jsonrpc: "2.0", id: p.id, result: answer(p) });
    res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify(Array.isArray(body) ? body.map(one) : one(body)));
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  return { url: `http://127.0.0.1:${server.address().port}`, close: () => new Promise((r) => { server.closeAllConnections(); server.close(r); }) };
}
