// The daily comparison run's slot, widened by a guard on both sides. Injected runs against real
// providers never overlap it, so two real-provider runs never share a provider's rate cap.
export const DAILY_RUN = Object.freeze({ startUtc: "02:20", minutes: 6, guardMinutes: 30 });

const DAY_MS = 86_400_000;
const MINUTE_MS = 60_000;

// Milliseconds from `nowMs` (epoch time) until the next guarded span begins; 0 inside it.
export function untilDailyGuard(nowMs, daily = DAILY_RUN) {
  const [h, m] = daily.startUtc.split(":").map(Number);
  const today = Math.floor(nowMs / DAY_MS) * DAY_MS;
  for (const day of [today - DAY_MS, today, today + DAY_MS]) {
    const from = day + (h * 60 + m - daily.guardMinutes) * MINUTE_MS;
    const to = day + (h * 60 + m + daily.minutes + daily.guardMinutes) * MINUTE_MS;
    if (nowMs < from) return from - nowMs;
    if (nowMs < to) return 0;
  }
  throw new Error("unreachable: a guarded span starts every day");
}
