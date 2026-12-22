// Freezes a field plan's series schedule at approval: the exact UTC windows from the start the
// owner sets, the approval time and the windows' hash. Run once, before any traffic.
// Usage: node scripts/trial/live/freeze-schedule.mjs --plan PLAN.json --start YYYY-MM-DD --approved-at ISO-TIME --out FROZEN.json
import fs from "node:fs";
import { pathToFileURL } from "node:url";
import { freezeSchedule, UNFROZEN } from "./field.mjs";

function cli(argv) {
  const arg = (name) => { const i = argv.indexOf(name); return i >= 0 ? argv[i + 1] : undefined; };
  const [planFile, start, approvedAt, out] = ["--plan", "--start", "--approved-at", "--out"].map(arg);
  if (!planFile || !start || !approvedAt || !out) { console.error("usage: node scripts/trial/live/freeze-schedule.mjs --plan PLAN.json --start YYYY-MM-DD --approved-at ISO-TIME --out FROZEN.json"); return 2; }
  const plan = JSON.parse(fs.readFileSync(planFile, "utf8"));
  if (plan.schedule?.status !== UNFROZEN) { console.error(`plan ${plan.id} schedule is not ${UNFROZEN}`); return 2; }
  const frozen = freezeSchedule(plan, { start, approvedAt: new Date(approvedAt).toISOString() });
  fs.writeFileSync(out, JSON.stringify(frozen, null, 2) + "\n");
  const w = frozen.schedule.windows;
  console.log(`${w.length} windows, ${w[0].startUtc} to ${w.at(-1).endUtc}, windowsSha256 ${frozen.schedule.windowsSha256}`);
  return 0;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  try { process.exit(cli(process.argv.slice(2))); } catch (e) { console.error(e.message); process.exit(1); }
}
