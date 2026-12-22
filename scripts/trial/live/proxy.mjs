// A recording proxy in front of each upstream. Every candidate gets its own port per upstream, so
// each dispatch is tagged with the candidate that sent it. The proxy logs one line per dispatch
// (no addresses, no headers), keeps its own counters as a cross-check on that log, refuses to
// forward once the run's dispatch budget is spent, and notes when an upstream asks it to slow down.
import http from "node:http";
import fs from "node:fs";
import { requestKey } from "./apps.mjs";

const RATE_LIMIT_CODES = new Set([-32005, 429]);
const RATE_LIMIT_TEXT = /rate.?limit|too many requests|throttl|request limit|quota/i;

export function isRateLimited(status, json) {
  if (status === 429) return true;
  const errors = (Array.isArray(json) ? json : [json]).map((j) => j?.error).filter(Boolean);
  return errors.some((e) => RATE_LIMIT_CODES.has(e.code) || RATE_LIMIT_TEXT.test(String(e.message)));
}

export class Recorder {
  constructor({ logFile, maxDispatches, clock }) {
    this.log = fs.openSync(logFile, "a");
    this.maxDispatches = maxDispatches;
    this.clock = clock;
    this.counts = {};
    this.total = 0;
    this.refused = 0;
    this.rateLimits = {};
    this.retryAfterS = {};
    this.servers = [];
  }

  // Starts a listener that forwards to `upstream.url` and tags dispatches with `tag`.
  async listen(tag, slug, url) {
    const server = http.createServer((req, res) => this.#handle(tag, slug, url, req, res));
    server.keepAliveTimeout = 30_000;
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    this.servers.push(server);
    return `http://127.0.0.1:${server.address().port}`;
  }

  async #handle(tag, slug, url, req, res) {
    const chunks = [];
    for await (const c of req) chunks.push(c);
    const body = Buffer.concat(chunks);
    let parsed = null;
    try { parsed = JSON.parse(body.toString("utf8")); } catch {}
    const items = (Array.isArray(parsed) ? parsed : [parsed]).filter(Boolean).map((p) => ({ method: p.method, key: requestKey(p.method, p.params) }));
    const startMs = this.clock();
    if (this.total >= this.maxDispatches) {
      this.refused++;
      this.#write({ t: startMs, tag, up: slug, items, refused: true });
      res.writeHead(503, { "content-type": "application/json" }).end(JSON.stringify({ jsonrpc: "2.0", id: parsed?.id ?? null, error: { code: -32603, message: "live trial dispatch budget spent" } }));
      return;
    }
    this.total++;
    this.counts[tag] = (this.counts[tag] ?? 0) + 1;
    const abort = new AbortController();
    let cancelled = false;
    res.on("close", () => { if (!res.writableFinished) { cancelled = true; abort.abort(); } });
    const entry = { t: startMs, tag, up: slug, items, batch: Array.isArray(parsed) };
    try {
      const r = await fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body, signal: abort.signal });
      const text = await r.text();
      let json = null;
      try { json = JSON.parse(text); } catch {}
      entry.status = r.status;
      entry.ms = this.clock() - startMs;
      entry.bytes = text.length;
      if (json && !Array.isArray(json) && json.error) entry.rpcError = { code: json.error.code, message: String(json.error.message).slice(0, 160) };
      if (isRateLimited(r.status, json)) {
        entry.rateLimited = true;
        this.rateLimits[slug] = (this.rateLimits[slug] ?? 0) + 1;
        const after = Number(r.headers.get("retry-after"));
        if (Number.isFinite(after)) this.retryAfterS[slug] = Math.max(this.retryAfterS[slug] ?? 0, after);
      }
      this.#write(entry);
      if (!res.destroyed) res.writeHead(r.status, { "content-type": r.headers.get("content-type") ?? "application/json" }).end(text);
    } catch (e) {
      entry.ms = this.clock() - startMs;
      entry.cancelled = cancelled;
      entry.error = cancelled ? "client cancelled" : String(e.cause?.code ?? e.message).slice(0, 120);
      this.#write(entry);
      if (!res.destroyed) res.writeHead(502, { "content-type": "application/json" }).end(JSON.stringify({ jsonrpc: "2.0", id: parsed?.id ?? null, error: { code: -32603, message: `upstream unreachable: ${entry.error}` } }));
    }
  }

  #write(entry) { fs.writeSync(this.log, JSON.stringify(entry) + "\n"); }

  async close() {
    await Promise.all(this.servers.map((s) => new Promise((resolve) => { s.closeAllConnections?.(); s.close(resolve); })));
    fs.closeSync(this.log);
  }
}
