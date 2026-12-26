// A recording proxy in front of each upstream. Every candidate gets its own port per upstream, so
// each dispatch is tagged with the candidate that sent it. The proxy logs one line per dispatch
// (no addresses, no headers), keeps its own counters as a cross-check on that log, forwards only
// read-only methods, keeps every upstream under its requests-per-second ceiling, forwards nothing while a hold file
// exists, refuses to forward once the run's dispatch budget is spent, and pauses every sender to an
// upstream that asks it to slow down.
//
// In an injected run a fault injector decides each request's fault when it arrives, before the rate
// limiter, so a request the limiter delays still meets its scheduled fault. A fault's hold runs
// before the request enters the limiter and is logged in its `fault`, never as limiter delay. A
// request a fault answers locally, drops, or loses to a client that gave up during its hold is
// `absorbed`: it never reaches the limiter or the upstream, and is counted apart from forwards.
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

// Resolves when `promise` settles or `ms` pass, whichever is first, leaving no timer behind.
const settledWithin = (promise, ms) => {
  let timer;
  const limit = new Promise((r) => { timer = setTimeout(r, ms); });
  return Promise.race([promise.then(() => {}, () => {}), limit]).finally(() => clearTimeout(timer));
};

const CLOSE_DRAIN_MS = 2000;

// Whether a calls.ndjson line is a request the proxy forwarded upstream.
export const forwarded = (d) => !d.refused && !d.held && !d.blocked && !d.halted && !d.abandoned && !d.closed && !d.absorbed;

// Holds a request for `ms`. Resolves false if the client closed the connection first.
function holdFor(ms, res) {
  return new Promise((resolve) => {
    if (res.destroyed) return resolve(false);
    const onClose = () => { clearTimeout(timer); resolve(false); };
    const timer = setTimeout(() => { res.off("close", onClose); resolve(true); }, ms);
    res.once("close", onClose);
  });
}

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

// Milliseconds from `now` until n more requests fit a window of at most `cap`, given earlier sends
// of { at, n }; 0 when they fit already.
export function windowWaitMs(sent, n, now, cap) {
  const live = sent.filter((e) => now - e.at < 1000);
  let inWindow = live.reduce((sum, e) => sum + e.n, 0);
  if (inWindow === 0 || inWindow + n <= cap) return 0;
  for (const e of live) {
    inWindow -= e.n;
    if (inWindow === 0 || inWindow + n <= cap) return e.at + 1000 - now;
  }
  return 0;
}

// Replays arrivals of { at, n }, in order, through a first-in, first-out window of `cap` and
// returns each one's wait in milliseconds, so recorded send times can be checked offline.
export function replayWindow(arrivals, cap) {
  const sent = [];
  let last = -Infinity;
  return arrivals.map(({ at, n }) => {
    let t = Math.max(at, last);
    for (let ms = windowWaitMs(sent, n, t, cap); ms > 0; ms = windowWaitMs(sent, n, t, cap)) t += ms;
    sent.push({ at: t, n });
    last = t;
    return t - at;
  });
}

// A first-in, first-out cap on requests per sliding one-second window: a send at time t counts
// against every window that holds t, so no window of 1000 ms carries more than `perSecond`. A batch
// counts once per element; one larger than the cap goes out alone into an empty window. Only a
// granted request takes a place in the window.
export class WindowLimiter {
  constructor(perSecond, clock) {
    this.cap = perSecond;
    this.clock = clock;
    this.sent = [];
    this.waiting = 0;
    this.tail = Promise.resolve();
    this.closed = false;
    this.stopped = new Promise((resolve) => { this.stop = resolve; });
  }

  waitMs(n, now) {
    while (this.sent.length && now - this.sent[0].at >= 1000) this.sent.shift();
    return windowWaitMs(this.sent, n, now, this.cap);
  }

  // Resolves to { at, waited, dropped } once n requests may go out at `at`. `waited` is true only
  // when the limiter held this request: the window was full, or earlier requests were already
  // waiting. A queued request whose sender is `gone` before its grant, or that is still queued at
  // close, is dropped without a place in the window; one that arrives after close is dropped
  // without waiting.
  take(n, gone = () => false) {
    const now = this.clock();
    if (this.closed) return Promise.resolve({ at: now, waited: false, dropped: true });
    if (this.waiting === 0 && this.waitMs(n, now) === 0) {
      this.sent.push({ at: now, n });
      return Promise.resolve({ at: now, waited: false, dropped: false });
    }
    this.waiting++;
    const turn = this.tail.then(async () => {
      for (;;) {
        if (this.closed || gone()) {
          this.waiting--;
          return { at: this.clock(), waited: true, dropped: true };
        }
        const ms = this.waitMs(n, this.clock());
        if (ms <= 0) break;
        await Promise.race([sleep(ms), this.stopped]);
      }
      const at = this.clock();
      this.sent.push({ at, n });
      this.waiting--;
      return { at, waited: true, dropped: false };
    });
    this.tail = turn;
    return turn;
  }

  // Drops every queued request and resolves once the queue is empty.
  close() {
    this.closed = true;
    this.stop();
    return this.tail;
  }
}

const reply = (res, status, id, message) => res.writeHead(status, { "content-type": "application/json" }).end(JSON.stringify({ jsonrpc: "2.0", id, error: { code: -32603, message } }));

export class Recorder {
  constructor({ logFile, throttleFile, maxDispatches, clock, ceilings, sanitize = (s) => s, heldBy = () => null, faults = null }) {
    this.log = fs.openSync(logFile, "a");
    this.throttleLog = fs.openSync(throttleFile, "a");
    this.maxDispatches = maxDispatches;
    this.clock = clock;
    this.sanitize = sanitize;
    this.heldBy = heldBy;
    this.holdFile = null;
    this.holdSeenMs = null;
    this.ceilings = ceilings;
    this.closed = false;
    this.limiters = {};
    this.sent = {};
    this.paced = {};
    this.maxQueuedMs = {};
    this.counts = {};
    this.faults = faults;
    this.absorbed = {};
    this.total = 0;
    this.refused = 0;
    this.blocked = {};
    this.held = {};
    this.rateLimits = {};
    this.retryAfterS = {};
    this.pausedUntil = {};
    this.backoffs = {};
    this.servers = [];
    this.handlers = new Set();
    this.unwritten = new Set();
  }

  // Milliseconds until `slug` may be sent to again.
  pauseLeftMs(slug) { return Math.max(0, (this.pausedUntil[slug] ?? 0) - this.clock()); }

  // Each upstream against its ceiling: the busiest one-second window of forwarded requests, and
  // how many requests the limiter held, whatever became of them after, with the longest wait.
  rateReport() {
    return Object.fromEntries(Object.keys(this.limiters).map((slug) => [slug, {
      perSecond: this.ceilings[slug].perSecond, maxObservedPerSecond: peakPerSecond(this.sent[slug]), pacedRequests: this.paced[slug] ?? 0, maxQueuedMs: this.maxQueuedMs[slug] ?? 0,
    }]));
  }

  // Starts a listener that forwards to `url` and tags dispatches with `tag`.
  async listen(tag, slug, url) {
    const ceiling = this.ceilings[slug];
    if (!(ceiling?.perSecond >= 1)) throw new Error(`upstream ${slug} has no rate ceiling`);
    this.limiters[slug] ??= new WindowLimiter(ceiling.perSecond, this.clock);
    this.sent[slug] ??= [];
    const server = http.createServer((req, res) => {
      // A handler that throws must not end the run; a dispatch it counted still gets its line at close.
      const handler = this.#handle(tag, slug, url, req, res).catch((e) => {
        console.error(`live trial proxy: a ${tag} request to ${slug} failed in the proxy: ${e.message}`);
        if (!res.destroyed) res.destroy();
      });
      this.handlers.add(handler);
      handler.finally(() => this.handlers.delete(handler));
    });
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
    const decision = this.faults?.decide({ tag, slug, parsed, items, t: startMs }) ?? null;
    const tags = { ...(decision?.at ? { at: decision.at } : {}), ...(decision?.unattributed ? { unattributed: decision.unattributed } : {}), ...(decision?.log ? { fault: decision.log } : {}) };
    if (decision?.holdMs > 0 || decision?.respond || decision?.then === "drop") {
      // Unwritten while held, so close logs it whether or not its hold has ended by then.
      const held = { t: startMs, tag, up: slug, items, ...tags, absorbed: true };
      this.unwritten.add(held);
      const kept = decision.holdMs > 0 ? await holdFor(decision.holdMs, res) : true;
      const absorb = (more) => this.#absorb(held, { ms: this.clock() - startMs, ...more });
      if (!kept) return absorb({ cancelled: true, error: "client cancelled" });
      if (decision.respond) {
        absorb({ status: decision.respond.status });
        if (!res.destroyed) res.writeHead(decision.respond.status, { "content-type": "application/json", ...decision.respond.headers }).end(decision.respond.body);
        return;
      }
      if (decision.then === "drop") {
        absorb({ error: "stalled, connection dropped" });
        res.socket?.destroy();
        return;
      }
      this.unwritten.delete(held);
    }
    const enterMs = this.clock();
    const { at: sentAt, waited, dropped } = await this.limiters[slug].take(items.length, () => gone);
    const queuedMs = Math.round((sentAt - enterMs) * 10) / 10;
    const pacing = waited ? { queuedMs, paced: true } : {};
    if (waited) {
      this.paced[slug] = (this.paced[slug] ?? 0) + 1;
      this.maxQueuedMs[slug] = Math.max(this.maxQueuedMs[slug] ?? 0, queuedMs);
    }
    if (gone) {
      this.#write({ t: startMs, sentAt, tag, up: slug, items, ...tags, ...pacing, abandoned: true });
      return;
    }
    if (dropped) {
      this.#write({ t: startMs, sentAt, tag, up: slug, items, ...tags, ...pacing, closed: true });
      return reply(res, 503, id, "live trial proxy is closing");
    }
    const hold = this.heldBy();
    if (hold) {
      this.holdFile ??= hold;
      this.holdSeenMs ??= sentAt;
      this.#write({ t: startMs, sentAt, tag, up: slug, items, ...tags, ...pacing, halted: true });
      return reply(res, 503, id, "live trial stopped sending: a hold file exists");
    }
    if (this.pauseLeftMs(slug) > 0) {
      this.held[slug] = (this.held[slug] ?? 0) + 1;
      this.#write({ t: startMs, sentAt, tag, up: slug, items, ...tags, ...pacing, held: true });
      return reply(res, 503, id, `live trial is holding requests to ${slug} after it asked to slow down`);
    }
    if (this.total >= this.maxDispatches) {
      this.refused++;
      this.#write({ t: startMs, sentAt, tag, up: slug, items, ...tags, ...pacing, refused: true });
      return reply(res, 503, id, "live trial dispatch budget spent");
    }
    this.total++;
    this.counts[tag] = (this.counts[tag] ?? 0) + 1;
    this.sent[slug].push({ at: sentAt, n: items.length });
    const abort = new AbortController();
    let cancelled = false;
    res.on("close", () => { if (!res.writableFinished) { cancelled = true; abort.abort(); } });
    const entry = { t: startMs, sentAt, ...pacing, tag, up: slug, items, batch: Array.isArray(parsed), ...tags };
    this.unwritten.add(entry);
    let r, text;
    try {
      r = await fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body, signal: abort.signal });
      text = await r.text();
    } catch (e) {
      entry.ms = this.clock() - startMs;
      entry.cancelled = cancelled;
      entry.error = cancelled ? "client cancelled" : String(e.cause?.code ?? e.message).slice(0, 120);
      this.#write(entry);
      if (!res.destroyed) reply(res, 502, id, `upstream unreachable: ${entry.error}`);
      return;
    }
    let json = null;
    try { json = JSON.parse(text); } catch {}
    const doneMs = this.clock();
    entry.status = r.status;
    entry.ms = doneMs - startMs;
    entry.bytes = text.length;
    if (json && !Array.isArray(json) && json.error) entry.rpcError = { code: json.error.code, message: String(json.error.message).slice(0, 160) };
    // The answer still goes back if the proxy's own bookkeeping fails; the failure is logged with the
    // dispatch. A real rate limit is handled first, so its pause holds either way.
    try {
      if (isRateLimited(r.status, json)) {
        entry.rateLimited = true;
        this.#throttled(tag, slug, r, text);
      }
      const head = this.faults?.observe({ slug, parsed, json, t: doneMs });
      if (head !== undefined) Object.assign(entry, { head, headAt: doneMs });
    } catch (e) {
      entry.proxyError = String(e.message).slice(0, 120);
      console.error(`live trial proxy: recording a ${tag} answer from ${slug} failed: ${entry.proxyError}`);
    }
    // Retry-After passes through, so a router sees a real 429 as it sees an injected one.
    const retryAfter = r.headers.get("retry-after");
    if (!res.destroyed) {
      try {
        res.writeHead(r.status, { "content-type": r.headers.get("content-type") ?? "application/json", ...(retryAfter === null ? {} : { "retry-after": retryAfter }) }).end(text);
      } catch (e) {
        entry.replyError = String(e.code ?? e.message).slice(0, 120);
        res.destroy();
      }
    }
    this.#write(entry);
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
    if (!this.closed) fs.writeSync(this.throttleLog, JSON.stringify({ t: this.clock(), real: true, tag, up: slug, status: r.status, headers, body: this.sanitize(text.slice(0, 500)), retryAfterS: asked, pauseS }) + "\n");
  }

  // Counts and logs a request a fault answered, held or dropped, unless close has logged it already.
  #absorb(entry, more) {
    if (!this.unwritten.has(entry)) return;
    this.absorbed[entry.tag] = (this.absorbed[entry.tag] ?? 0) + 1;
    this.#write(Object.assign(entry, more));
  }

  #write(entry) {
    this.unwritten.delete(entry);
    if (!this.closed) fs.writeSync(this.log, JSON.stringify(entry) + "\n");
  }

  // Drops queued requests (each logged as closed), stops the listeners and cancels requests still
  // upstream, waits up to `drainMs` for their handlers to log them, and logs any still unwritten as
  // cancelled at shutdown, so every counted dispatch has a line. Then closes the logs; a handler
  // that finishes later writes nothing.
  async close({ drainMs = CLOSE_DRAIN_MS } = {}) {
    await Promise.all(Object.values(this.limiters).map((l) => l.close()));
    await new Promise((resolve) => setImmediate(resolve));
    await Promise.all(this.servers.map((s) => new Promise((resolve) => { s.closeAllConnections?.(); s.close(resolve); })));
    await settledWithin(Promise.allSettled([...this.handlers]), drainMs);
    for (const entry of [...this.unwritten]) {
      const more = { ms: this.clock() - entry.t, cancelled: true, error: "proxy closed" };
      if (entry.absorbed) this.#absorb(entry, more);
      else this.#write({ ...entry, ...more });
    }
    this.unwritten.clear();
    this.closed = true;
    fs.closeSync(this.log);
    fs.closeSync(this.throttleLog);
  }
}
