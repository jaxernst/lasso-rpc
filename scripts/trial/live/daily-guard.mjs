// The daily comparison's slots, each widened by a guard. Injected runs against real providers never
// overlap one, so two real-provider runs never share a provider's rate cap.
// - laptop: the local daily run at 02:20 UTC, about 6 min, with 30 min on each side.
// - actions: the Daily comparison workflow's cron at 05:37 UTC. Its run job may take 40 min and its
//   store job 10, and a scheduled start can be late, so the guard runs from 30 min before the cron to
//   90 min after it.
export const DAILY_RUNS = Object.freeze([
  Object.freeze({ id: "laptop", startUtc: "02:20", minutes: 6, beforeMinutes: 30, afterMinutes: 30 }),
  Object.freeze({ id: "actions", startUtc: "05:37", minutes: 50, beforeMinutes: 30, afterMinutes: 40 }),
]);

const DAY_MS = 86_400_000;
const MINUTE_MS = 60_000;

function spanMinutes(d) {
  const [h, m] = d.startUtc.split(":").map(Number);
  return [h * 60 + m - d.beforeMinutes, h * 60 + m + d.minutes + d.afterMinutes];
}

const clock = (min) => `${String(Math.floor(min / 60) % 24).padStart(2, "0")}:${String(min % 60).padStart(2, "0")}`;

// "01:50 to 02:56 UTC (laptop daily run at 02:20) and 05:07 to 07:07 UTC (actions daily run at 05:37)"
export function describeDailyGuards(runs = DAILY_RUNS) {
  return runs.map((d) => { const [from, to] = spanMinutes(d); return `${clock(from)} to ${clock(to)} UTC (${d.id} daily run at ${d.startUtc})`; }).join(" and ");
}

// Milliseconds from `nowMs` (epoch time) until the next guarded span begins; 0 inside one.
export function untilDailyGuard(nowMs, runs = DAILY_RUNS) {
  const today = Math.floor(nowMs / DAY_MS) * DAY_MS;
  let next = Infinity;
  for (const d of runs) {
    const [fromMin, toMin] = spanMinutes(d);
    for (const day of [today - DAY_MS, today, today + DAY_MS]) {
      const from = day + fromMin * MINUTE_MS;
      const to = day + toMin * MINUTE_MS;
      if (nowMs >= from && nowMs < to) return 0;
      if (nowMs < from) next = Math.min(next, from - nowMs);
    }
  }
  return next;
}

// Whether the guard stops a run at `nowMs`. Only an injected run against real upstreams is stopped,
// whoever started it. A run in live mode, which is what both daily runs are, is never stopped, so a
// daily job that starts late still runs inside its own window; mock runs reach no provider.
export function dailyGuardStops({ mode, mock }, nowMs, runs = DAILY_RUNS) {
  return mode === "injected" && !mock && untilDailyGuard(nowMs, runs) === 0;
}
