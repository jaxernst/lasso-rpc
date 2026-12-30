// The script Lasso is measured against: what a careful author writes with every plan's limits typed in from its page.
// Each is (method, params, deadline) => result, or throws.
//
// The default, `script`, takes turns. It never checks which block a plan is on. It spends at most 95% of each plan's window, counting each method's cost, and when every plan
// is full it waits for the soonest room, up to the read's deadline. Each attempt gets 1.5 s, and any error moves the read
// to the next plan. A refusal rests that plan for its Retry-After, else 1 s doubling to 60 s.
//
// script-c is the default with three cheap additions. It also rests a plan after a refused connection or an attempt that
// used its whole 1.5 s; an attempt cut short by the read's own deadline says nothing about the plan. A little
// more often than once a block it asks every plan for its block number, charged to that plan like any read, and skips a plan more than one block
// behind the best of the others, or ahead of all the others on two checks in a row, since one provider alone can't
// vouch for a block. A skipped plan gets no reads unless every plan is skipped.
import { setTimeout as sleep } from "node:timers/promises";
import { PLANS, NAMES, Window } from "./plans.mjs";
import { BLOCK_MS } from "./chain.mjs";

const TIMEOUT = 1500, REST_MS = 1000, MAX_REST_MS = 60_000, MARGIN = 0.95;

export async function send(url, method, params, ms) {
  const res = await fetch(url, { method: "POST", headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }), signal: AbortSignal.timeout(Math.max(1, Math.floor(ms))) });
  const text = await res.text();
  let body;
  try { body = JSON.parse(text); } catch { body = {}; }
  if (!res.ok || body.error || !("result" in body)) {
    throw Object.assign(new Error(body.error?.message ?? `HTTP ${res.status}`), { status: res.status, code: body.error?.code,
      retryAfter: Number(res.headers.get("retry-after")) || 0 });
  }
  return body.result;
}
const refusal = (e) => e.status === 429 || e.status === 403 || /limit|quota|credits|too many/i.test(e.message);

export function script(urlOf, { checks = false } = {}) {
  const ps = NAMES.map((name) => ({ name, plan: PLANS[name], url: urlOf(name), until: 0, rest: REST_MS, head: null, ahead: 0, skip: false,
    window: new Window({ ms: PLANS[name].window.ms, max: PLANS[name].window.max * MARGIN }) }));
  const rest = (p, ms) => { p.until = Date.now() + (ms || p.rest); p.rest = Math.min(p.rest * 2, MAX_REST_MS); };
  if (checks) {
    const check = async () => {
      await Promise.all(ps.map(async (p) => {
        const now = Date.now(), units = p.plan.cost("eth_blockNumber");
        if (!p.window.fits(units, now)) { p.head = null; return; }
        p.window.add(units, now);
        try { p.head = Number(await send(p.url, "eth_blockNumber", [], Math.min(TIMEOUT, BLOCK_MS))); } catch { p.head = null; }
      }));
      for (const p of ps) {
        const others = ps.filter((q) => q !== p && q.head !== null).map((q) => q.head);
        if (p.head === null || !others.length) { p.skip = false; continue; }
        p.ahead = p.head > Math.max(...others) ? p.ahead + 1 : 0;
        p.skip = p.head < Math.max(...others) - 1 || p.ahead >= 2;
      }
    };
    // Not the block time itself: checks at the same point in every block could keep finding the plan that gets blocks
    // first alone ahead, and skip it while it is healthy.
    setInterval(check, 0.9 * BLOCK_MS).unref();
    check();
  }
  let turn = 0;
  return async (method, params, deadline) => {
    const start = turn++, tried = new Set();
    let last = new Error("no plan has room");
    while (Date.now() < deadline) {
      const now = Date.now(), usable = ps.some((p) => !p.skip) ? ps.filter((p) => !p.skip) : ps;
      const pool = usable.map((_, i) => usable[(start + i) % usable.length]).filter((p) => !tried.has(p));
      const p = pool.find((p) => p.until <= now && p.window.fits(p.plan.cost(method), now));
      if (!p) {
        const waits = pool.map((p) => Math.max(p.until - now, p.window.wait(p.plan.cost(method), now)));
        const w = Math.min(...waits);
        if (!waits.length || now + w >= deadline) break;
        await sleep(Math.max(5, w));
        continue;
      }
      const budget = Math.min(TIMEOUT, deadline - now);
      p.window.add(p.plan.cost(method), now);
      tried.add(p);
      try {
        const x = await send(p.url, method, params, budget);
        p.rest = REST_MS;
        return x;
      } catch (e) {
        last = e;
        if (refusal(e)) rest(p, e.retryAfter * 1000);
        else if (checks && e.status === undefined && (e.name !== "TimeoutError" || budget >= TIMEOUT)) rest(p);
      }
    }
    throw last;
  };
}
