// A recording proxy in front of each upstream. Every candidate gets its own port per upstream, so
// each dispatch is tagged with the candidate that sent it. The proxy logs one line per dispatch
// (no addresses, no headers), keeps its own counters as a cross-check on that log, forwards only
// read-only methods, paces every upstream under its rate ceiling, forwards nothing while a hold file
// exists, refuses to forward once the run's dispatch budget is spent, and pauses every sender to an
// upstream that asks it to slow down.
import http from "node:http";
import fs from "node:fs";
import { requestKey } from "./apps.mjs";

export const READ_ONLY_METHODS = Object.freeze([
  "eth_chainId", "eth_blockNumber", "eth_call", "eth_getBalance", "eth_getBlockByNumber", "eth_syncing", "net_listening", "net_version",
]);

const RATE_LIMIT_CODES = new Set([-32005, 429]);
const RATE_LIMIT_TEXT = /rate.?limit|too many requests|throttl|request limit|quota/i;
const BACKOFF_FIRST_S = 5;
const BACKOFF_MAX_S = 60;

export function isRateLimited(status, json) {
  if (status === 429) return true;
  const errors = (Array.isArray(json) ? json : [json]).map((j) => j?.error).filter(Boolean);
  return errors.some((e) => RATE_LIMIT_CODES.has(e.code) || RATE_LIMIT_TEXT.test(String(e.message)));
}

// Seconds an upstream asked for in Retry-After, as delta seconds or an HTTP date; null when absent.
export function retryAfterSeconds(header, nowMs = Date.now()) {
  if (header === null || header === undefined || header === "") return null;
  const n = Number(header);
  if (Number.isFinite(n)) return Math.max(0, n);
  const at = Date.parse(header);
  return Number.isNaN(at) ? null : Math.max(0, Math.ceil((at - nowMs) / 1000));
}

const sleep = (ms) => new Promise((r) => setTimeout(r, Math.max(0, ms)));

// Whether a calls.ndjson line is a request the proxy forwarded upstream.
export const forwarded = (d) => !d.refused && !d.held && !d.blocked && !d.halted && !d.abandoned;

// The most requests in any one-second window, from events of { at, n } in milliseconds.
export function peakPerSecond(events) {
  const ev = [...events].sort((a, b) => a.at - b.at);
  let peak = 0, sum = 0, j = 0;
  for (let i = 0; i < ev.length; i++) {
    sum += ev[i].n;
    while (ev[i].at - ev[j].at >= 1000) sum -= ev[j++].n;
    peak = Math.max(peak, sum);
  }
  return peak;
}

// A first-in, first-out token bucket: `take(n)` resolves once n requests may go out, so at most
// `burst` go at once and the bucket refills at `rps` per second. A batch larger than the burst
// waits for a full bucket and then runs it into debt, which later requests wait out.
class Pacer {
  constructor({ rps, burst }, clock) {
    this.rate = rps / 1000;
    this.burst = burst;
    this.tokens = burst;
    this.last = null;
    this.clock = clock;
    this.tail = Promise.resolve();
  }

  take(n) {
    const turn = this.tail.then(async () => {
      for (;;) {
        const now = this.clock();
        if (this.last !== null) this.tokens = Math.min(this.burst, this.tokens + (now - this.last) * this.rate);
        this.last = now;
        const need = Math.min(n, this.burst);
        if (this.tokens >= need) { this.tokens -= n; return; }
        await sleep((need - this.tokens) / this.rate);
      }
    });
    this.tail = turn;
    return turn;
  }
}

const reply = (res, status, id, message) => res.writeHead(status, { "content-type": "application/json" }).end(JSON.stringify({ jsonrpc: "2.0", id, error: { code: -32603, message } }));

export class Recorder {
  constructor({ logFile, throttleFile, maxDispatches, clock, ceilings, sanitize = (s) => s, heldBy = () => null }) {
    this.log = fs.openSync(logFile, "a");
    this.throttleLog = fs.openSync(throttleFile, "a");
    this.maxDispatches = maxDispatches;
    this.clock = clock;
    this.sanitize = sanitize;
    this.heldBy = heldBy;
    this.holdFile = null;
    this.holdSeenMs = null;
    this.ceilings = ceilings;
    this.pacers = {};
    this.sent = {};
    this.paced = {};
    this.maxQueuedMs = {};
    this.counts = {};
    this.total = 0;
    this.refused = 0;
    this.blocked = {};
    this.held = {};
    this.rateLimits = {};
    this.retryAfterS = {};
    this.pausedUntil = {};
    this.backoffs = {};
    this.servers = [];
  }

  // Milliseconds until `slug` may be sent to again.
  pauseLeftMs(slug) { return Math.max(0, (this.pausedUntil[slug] ?? 0) - this.clock()); }

  // Requests forwarded to each upstream against its ceiling: the busiest one-second window, how
  // many waited for the pacer and the longest wait.
  rateReport() {
    return Object.fromEntries(Object.keys(this.pacers).map((slug) => [slug, {
      ...this.ceilings[slug], maxObservedPerSecond: peakPerSecond(this.sent[slug]), pacedRequests: this.paced[slug] ?? 0, maxQueuedMs: this.maxQueuedMs[slug] ?? 0,
    }]));
  }

  // Starts a listener that forwards to `url` and tags dispatches with `tag`.
  async listen(tag, slug, url) {
    const ceiling = this.ceilings[slug];
    if (!(ceiling?.rps > 0 && ceiling?.burst >= 1)) throw new Error(`upstream ${slug} has no rate ceiling`);
    this.pacers[slug] ??= new Pacer(ceiling, this.clock);
    this.sent[slug] ??= [];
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
    const id = Array.isArray(parsed) ? null : parsed?.id ?? null;
    const items = (Array.isArray(parsed) ? parsed : [parsed]).filter(Boolean).map((p) => ({ method: p.method, key: requestKey(p.method, p.params) }));
    const startMs = this.clock();
    const notAllowed = items.length ? items.filter((i) => !READ_ONLY_METHODS.includes(i.method)).map((i) => String(i.method)) : ["unparseable body"];
    if (notAllowed.length) {
      for (const m of notAllowed) this.blocked[m] = (this.blocked[m] ?? 0) + 1;
      this.#write({ t: startMs, tag, up: slug, items, blocked: true });
      return reply(res, 403, id, `live trial forwards read-only methods only; blocked ${notAllowed.join(", ")}`);
    }
    let gone = false;
    res.on("close", () => { if (!res.writableFinished) gone = true; });
    await this.pacers[slug].take(items.length);
    const sentAt = this.clock();
    const queuedMs = Math.round((sentAt - startMs) * 10) / 10;
    const pacing = queuedMs >= 1 ? { queuedMs, paced: true } : {};
    if (pacing.paced) {
      this.paced[slug] = (this.paced[slug] ?? 0) + 1;
      this.maxQueuedMs[slug] = Math.max(this.maxQueuedMs[slug] ?? 0, queuedMs);
    }
    if (gone) {
      this.#write({ t: startMs, sentAt, tag, up: slug, items, ...pacing, abandoned: true });
      return;
    }
    const hold = this.heldBy();
    if (hold) {
      this.holdFile ??= hold;
      this.holdSeenMs ??= sentAt;
      this.#write({ t: startMs, sentAt, tag, up: slug, items, ...pacing, halted: true });
      return reply(res, 503, id, "live trial stopped sending: a hold file exists");
    }
    if (this.pauseLeftMs(slug) > 0) {
      this.held[slug] = (this.held[slug] ?? 0) + 1;
      this.#write({ t: startMs, sentAt, tag, up: slug, items, ...pacing, held: true });
      return reply(res, 503, id, `live trial is holding requests to ${slug} after it asked to slow down`);
    }
    if (this.total >= this.maxDispatches) {
      this.refused++;
      this.#write({ t: startMs, sentAt, tag, up: slug, items, ...pacing, refused: true });
      return reply(res, 503, id, "live trial dispatch budget spent");
    }
    this.total++;
    this.counts[tag] = (this.counts[tag] ?? 0) + 1;
    this.sent[slug].push({ at: sentAt, n: items.length });
    const abort = new AbortController();
    let cancelled = false;
    res.on("close", () => { if (!res.writableFinished) { cancelled = true; abort.abort(); } });
    const entry = { t: startMs, sentAt, ...pacing, tag, up: slug, items, batch: Array.isArray(parsed) };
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
        this.#throttled(tag, slug, r, text);
      }
      this.#write(entry);
      if (!res.destroyed) res.writeHead(r.status, { "content-type": r.headers.get("content-type") ?? "application/json" }).end(text);
    } catch (e) {
      entry.ms = this.clock() - startMs;
      entry.cancelled = cancelled;
      entry.error = cancelled ? "client cancelled" : String(e.cause?.code ?? e.message).slice(0, 120);
      this.#write(entry);
      if (!res.destroyed) reply(res, 502, id, `upstream unreachable: ${entry.error}`);
    }
  }

  // Pauses every sender to `slug` for as long as it asked, or with doubling backoff when it gave no
  // Retry-After, and keeps the answer as evidence.
  #throttled(tag, slug, r, text) {
    this.rateLimits[slug] = (this.rateLimits[slug] ?? 0) + 1;
    const asked = retryAfterSeconds(r.headers.get("retry-after"));
    let pauseS = asked;
    if (asked === null) {
      pauseS = Math.min(BACKOFF_MAX_S, BACKOFF_FIRST_S * 2 ** (this.backoffs[slug] ?? 0));
      this.backoffs[slug] = (this.backoffs[slug] ?? 0) + 1;
    } else this.retryAfterS[slug] = Math.max(this.retryAfterS[slug] ?? 0, asked);
    this.pausedUntil[slug] = Math.max(this.pausedUntil[slug] ?? 0, this.clock() + pauseS * 1000);
    const headers = Object.fromEntries([...r.headers].filter(([k]) => /^(retry-after|x?-?ratelimit|content-type)/i.test(k)));
    fs.writeSync(this.throttleLog, JSON.stringify({ t: this.clock(), tag, up: slug, status: r.status, headers, body: this.sanitize(text.slice(0, 500)), retryAfterS: asked, pauseS }) + "\n");
  }

  #write(entry) { fs.writeSync(this.log, JSON.stringify(entry) + "\n"); }

  async close() {
    await Promise.all(this.servers.map((s) => new Promise((resolve) => { s.closeAllConnections?.(); s.close(resolve); })));
    fs.closeSync(this.log);
    fs.closeSync(this.throttleLog);
  }
}
