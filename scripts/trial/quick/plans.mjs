// Four plans with published free-tier limits, and the read mix. Each plan has a cost per method in its own units,
// a window (at most `max` units in any `ms`) and a reply for when it is used up. A plan's used-up reply differs
// from the others in status and code, as real ones do.
export const MIX = {
  eth_call: 0.40, eth_blockNumber: 0.20, eth_getBalance: 0.20, eth_getBlockByNumber: 0.10,
  eth_getTransactionReceipt: 0.07, eth_getLogs: 0.03,
};
const p1Cost = { eth_call: 26, eth_blockNumber: 10, eth_getBalance: 20, eth_getBlockByNumber: 20, eth_getTransactionReceipt: 20, eth_getLogs: 60, eth_chainId: 0 };
export const PLANS = {
  p1: { cost: (m) => p1Cost[m] ?? 20, window: { ms: 10_000, max: 3000 }, latency: 60, retryAfter: 1,
    usedUp: { status: 429, code: 429, message: "monthly capacity limit reached for this plan" } },
  p2: { cost: () => 20, window: { ms: 1000, max: 500 }, latency: 90,
    usedUp: { status: 200, code: 35, message: "monthly limit of this plan reached" } },
  p3: { cost: () => 1, window: { ms: 1000, max: 25 }, latency: 70,
    usedUp: { status: 403, code: -32005, message: "monthly request quota used up" } },
  p4: { cost: () => 200, window: { ms: 60_000, max: 360_000 }, latency: 110,
    usedUp: { status: 429, code: -32090, message: "plan credits used up" } },
};
export const NAMES = Object.keys(PLANS);
export const meanCost = (name) => Object.entries(MIX).reduce((s, [m, p]) => s + p * PLANS[name].cost(m), 0);
// Reads a second the four plans allow together for this mix.
export const ALLOWED = NAMES.reduce((t, n) => t + PLANS[n].window.max / (PLANS[n].window.ms / 1000) / meanCost(n), 0);

// The check's shape. Sharing steps through loads on one chain. Failures runs each case on its own chain at 60% of
// ALLOWED, QUICK_AT_ONCE cases at a time, and after the healthy part the case's fault hits p1's provider, the quickest,
// which Lasso uses most; the script takes turns.
// A read is right only when its answer is right and arrives within DEADLINE_MS of its scheduled time.
export const DEADLINE_MS = 3000, WARM_S = 10;
// A row where any setup's reads leave late this often isn't judged: the machine, not the setups, decided it.
export const LATE_MS = 100, LATE_SHARE = 0.01;
export const SHARING = { chainId: 10, loads: [25, 55, 70, 85, 100], stepS: 60 };
export const FAILURES = { rate: 0.6 * ALLOWED, healthyS: 30, faultS: 120, atOnce: Number(process.env.QUICK_AT_ONCE || 4),
  cases: ["none", "down", "hang-reads", "hang-all", "slow", "refuses", "behind", "ahead"],
  chainIds: [8453, 137, 42161, 100, 56, 43114, 59144, 81457] };
// When failures starts, and how long each of its rounds takes, in ms after the start; and the whole run in seconds.
export const failuresStart = () => (WARM_S + SHARING.loads.length * SHARING.stepS) * 1000 + DEADLINE_MS + 2000;
export const failuresRound = () => (WARM_S + FAILURES.healthyS + FAILURES.faultS) * 1000 + DEADLINE_MS + 2000;
export const runSeconds = () => (failuresStart() + Math.ceil(FAILURES.cases.length / FAILURES.atOnce) * failuresRound()) / 1000;
// Every chain id in the profile, the sharing chain's first.
export const CHAIN_IDS = [SHARING.chainId, ...FAILURES.chainIds];

// A sliding window of spent units.
export class Window {
  constructor({ ms, max }) { this.ms = ms; this.max = max; this.q = []; this.at = 0; this.sum = 0; }
  drop(now) {
    while (this.at < this.q.length && this.q[this.at][0] <= now - this.ms) this.sum -= this.q[this.at++][1];
    if (this.at > 5000) { this.q = this.q.slice(this.at); this.at = 0; }
  }
  fits(units, now) { this.drop(now); return this.sum + units <= this.max; }
  add(units, now) { this.q.push([now, units]); this.sum += units; }
  // In how many ms `units` would fit.
  wait(units, now) {
    this.drop(now);
    let s = this.sum;
    for (let i = this.at; i < this.q.length; i++) {
      if (s + units <= this.max) break;
      s -= this.q[i][1];
      if (s + units <= this.max) return this.q[i][0] + this.ms - now;
    }
    return 0;
  }
}

// Seeded generator, so every setup gets the same reads and the same delays.
export function rng(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}
