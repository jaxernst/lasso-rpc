// A recording proxy in front of each upstream. Every candidate gets its own port per upstream, so
// each dispatch is tagged with the candidate that sent it. The proxy logs one line per dispatch
// (no addresses, no headers), keeps its own counters as a cross-check on that log, refuses to
// forward once the run's dispatch budget is spent, and notes when an upstream asks it to slow down.
//
// Calls are counted at two layers: every dispatch a candidate sends to the proxy (`counts`), and
// every one the proxy forwards to the real upstream (`forwarded`, `total`). They differ only when
// the proxy answers locally: an injected fault, or a pause the upstream asked for.
//
// A real 429 with Retry-After is passed back to the candidate, logged as evidence, and stops every
// forward to that upstream, from every tag, until the pause ends; dispatches in the pause are
// answered locally with the remaining Retry-After. A `guard` that returns a reason refuses every
// forward while it does.
import http from "node:http";
import fs from "node:fs";
import { requestKey } from "./apps.mjs";

const RATE_LIMIT_CODES = new Set([-32005, 429]);
const RATE_LIMIT_TEXT = /rate.?limit|too many requests|throttl|request limit|quota/i;
const PRIVATE_HEADER = /cookie|auth|token|key|ip|forwarded/i;

export function isRateLimited(status, json) {
  if (status === 429) return true;
  const errors = (Array.isArray(json) ? json : [json]).map((j) => j?.error).filter(Boolean);
  return errors.some((e) => RATE_LIMIT_CODES.has(e.code) || RATE_LIMIT_TEXT.test(String(e.message)));
}

// Retry-After in seconds, from delta-seconds or an HTTP date; null when absent or unreadable.
export function retryAfterSeconds(value, nowMs = Date.now()) {
  if (value === null || value === undefined || value === "") return null;
  const n = Number(value);
  if (Number.isFinite(n) && n >= 0) return n;
  const at = Date.parse(value);
  return Number.isNaN(at) ? null : Math.max(0, (at - nowMs) / 1000);
}

export class Recorder {
  constructor({ logFile, throttleFile = null, maxDispatches, clock, faults = null, guard = () => null }) {
    this.log = fs.openSync(logFile, "a");
    this.throttleLog = throttleFile ? fs.openSync(throttleFile, "a") : null;
    this.maxDispatches = maxDispatches;
    this.clock = clock;
    this.faults = faults;
    this.guard = guard;
    this.counts = {};
    this.forwarded = {};
    this.total = 0;
    this.refused = 0;
    this.rateLimits = {};
    this.retryAfterS = {};
    this.pausedUntil = {};
    this.realThrottles = 0;
    this.haltReason = null;
    this.servers = [];
    this.inflight = new Set();
  }

  // Starts a listener that forwards to `upstream.url` and tags dispatches with `tag`.
  async listen(tag, slug, url) {
    const server = http.createServer((req, res) => {
      const p = this.#handle(tag, slug, url, req, res).catch(() => {});
      this.inflight.add(p);
      p.finally(() => this.inflight.delete(p));
    });
    server.keepAliveTimeout = 30_000;
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    this.servers.push(server);
    return `http://127.0.0.1:${server.address().port}`;
  }

  // Milliseconds until every upstream pause has ended.
  pauseLeftMs() { const now = this.clock(); return Math.max(0, ...Object.values(this.pausedUntil).map((u) => u - now)); }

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
      reply(res, 503, {}, rpcError(parsed, -32603, "live trial dispatch budget spent"));
      return;
    }
    this.counts[tag] = (this.counts[tag] ?? 0) + 1;
    const entry = { t: startMs, tag, up: slug, items, batch: Array.isArray(parsed), fwd: false };
    const decision = this.faults?.decide({ tag, slug, parsed, items, t: startMs }) ?? null;
    if (decision?.at) entry.at = decision.at;
    if (decision?.unattributed) entry.unattributed = decision.unattributed;
    if (decision?.log) entry.fault = decision.log;
    if (decision?.holdMs > 0 && !(await hold(decision.holdMs, res))) {
      Object.assign(entry, { ms: this.clock() - startMs, cancelled: true, error: "client cancelled" });
      this.#write(entry);
      return;
    }
    if (decision?.respond) {
      Object.assign(entry, { ms: this.clock() - startMs, status: decision.respond.status, local: "fault" });
      this.#write(entry);
      reply(res, decision.respond.status, decision.respond.headers, decision.respond.body);
      return;
    }
    if (decision?.then === "drop") {
      Object.assign(entry, { ms: this.clock() - startMs, local: "fault", error: "stalled, connection dropped" });
      this.#write(entry);
      res.socket?.destroy();
      return;
    }
    await this.#forward(tag, slug, url, body, parsed, res, entry);
  }

  async #forward(tag, slug, url, body, parsed, res, entry) {
    const now = this.clock();
    const halt = this.guard();
    if (halt) {
      this.haltReason ??= halt;
      Object.assign(entry, { ms: now - entry.t, local: "halted", error: halt });
      this.#write(entry);
      reply(res, 503, {}, rpcError(parsed, -32603, "live trial halted"));
      return;
    }
    if ((this.pausedUntil[slug] ?? 0) > now || this.total >= this.maxDispatches) {
      const paused = (this.pausedUntil[slug] ?? 0) > now;
      const left = Math.ceil(((this.pausedUntil[slug] ?? now) - now) / 1000);
      Object.assign(entry, { ms: now - entry.t, local: paused ? "upstream-pause" : "budget", status: paused ? 429 : 503 });
      this.#write(entry);
      if (paused) reply(res, 429, { "retry-after": String(left) }, rpcError(parsed, -32005, `rate limited: upstream asked to retry after ${left} s`));
      else reply(res, 503, {}, rpcError(parsed, -32603, "live trial dispatch budget spent"));
      return;
    }
    this.total++;
    this.forwarded[tag] = (this.forwarded[tag] ?? 0) + 1;
    entry.fwd = true;
    const abort = new AbortController();
    let cancelled = false;
    res.on("close", () => { if (!res.writableFinished) { cancelled = true; abort.abort(); } });
    try {
      const r = await fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body, signal: abort.signal });
      const text = await r.text();
      let json = null;
      try { json = JSON.parse(text); } catch {}
      const doneMs = this.clock();
      entry.status = r.status;
      entry.ms = doneMs - entry.t;
      entry.bytes = text.length;
      if (json && !Array.isArray(json) && json.error) entry.rpcError = { code: json.error.code, message: String(json.error.message).slice(0, 160) };
      if (isRateLimited(r.status, json)) {
        entry.rateLimited = true;
        this.rateLimits[slug] = (this.rateLimits[slug] ?? 0) + 1;
        const after = retryAfterSeconds(r.headers.get("retry-after"));
        if (after !== null) this.retryAfterS[slug] = Math.max(this.retryAfterS[slug] ?? 0, after);
        if (r.status === 429) this.#throttled(tag, slug, r, text, after, doneMs);
      }
      const head = this.faults?.observe({ slug, parsed, json, t: doneMs });
      if (head !== undefined) entry.head = head;
      this.#write(entry);
      if (!res.destroyed) reply(res, r.status, { "content-type": r.headers.get("content-type") ?? "application/json", ...(r.headers.get("retry-after") ? { "retry-after": r.headers.get("retry-after") } : {}) }, text);
    } catch (e) {
      entry.ms = this.clock() - entry.t;
      entry.cancelled = cancelled;
      entry.error = cancelled ? "client cancelled" : String(e.cause?.code ?? e.message).slice(0, 120);
      this.#write(entry);
      if (!res.destroyed) reply(res, 502, {}, rpcError(parsed, -32603, `upstream unreachable: ${entry.error}`));
    }
  }

  // A real 429 from an upstream: evidence, and a pause on that upstream for its Retry-After.
  #throttled(tag, slug, r, text, after, doneMs) {
    this.realThrottles++;
    if (after !== null) this.pausedUntil[slug] = Math.max(this.pausedUntil[slug] ?? 0, doneMs + after * 1000);
    if (!this.throttleLog) return;
    const headers = Object.fromEntries([...r.headers].filter(([k]) => !PRIVATE_HEADER.test(k) || k === "retry-after"));
    fs.writeSync(this.throttleLog, JSON.stringify({
      real: true, at: new Date().toISOString(), t: doneMs, up: slug, triggeredBy: tag, status: r.status, retryAfterS: after,
      pausedUntilT: this.pausedUntil[slug] ?? null, headers, body: text.slice(0, 2000),
    }) + "\n");
  }

  #write(entry) { if (this.log !== null) fs.writeSync(this.log, JSON.stringify(entry) + "\n"); }

  async close() {
    for (const s of this.servers) s.closeAllConnections?.();
    await Promise.all(this.servers.map((s) => new Promise((resolve) => s.close(resolve))));
    await Promise.allSettled([...this.inflight]);
    fs.closeSync(this.log);
    this.log = null;
    if (this.throttleLog !== null) fs.closeSync(this.throttleLog);
  }
}

function rpcError(parsed, code, message) {
  return JSON.stringify({ jsonrpc: "2.0", id: Array.isArray(parsed) ? null : parsed?.id ?? null, error: { code, message } });
}

function reply(res, status, headers, body) {
  if (res.destroyed || res.headersSent) return;
  res.writeHead(status, { "content-type": "application/json", ...headers }).end(body);
}

// Holds a dispatch for `ms`. Resolves false if the candidate closed the connection first.
function hold(ms, res) {
  return new Promise((resolve) => {
    if (res.destroyed) return resolve(false);
    const onClose = () => { clearTimeout(timer); resolve(false); };
    const timer = setTimeout(() => { res.off("close", onClose); resolve(true); }, ms);
    res.once("close", onClose);
  });
}
