// Scores a finished run directory again with the current scoring code and writes
// summary.rescored-v<version>.json beside its summary.json. The original summary is left as it was;
// results from different scoring versions are not pooled.
// Usage: node scripts/trial/live/rescore.mjs <run directory>
import fs from "node:fs";
import path from "node:path";
import { SCORING, validateSummary } from "./score.mjs";
import { loadRun, scoreRun } from "./evidence.mjs";
import { fieldDetail } from "./field.mjs";

const runDir = process.argv[2];
if (!runDir || !fs.existsSync(path.join(runDir, "summary.json"))) {
  console.error("usage: node scripts/trial/live/rescore.mjs <run directory holding summary.json>");
  process.exit(2);
}
const run = loadRun(runDir);
const gaps = [];
if (run.provenance.stopReason) gaps.push(`run stopped early: ${run.provenance.stopReason}`);
for (const u of run.provenance.upstreams ?? []) if (!u.eligible) gaps.push(`upstream ${u.slug} was not eligible: ${u.reason}`);
if (run.summary.pilot) gaps.push("pilot run");
const field = fs.existsSync(path.join(runDir, "frozen/field-plan.json"));
const scored = scoreRun({ ...run, gaps, detail: field ? fieldDetail(run.references) : null });
const out = {
  ...run.summary,
  scoringVersion: SCORING.version,
  rescore: { of: "summary.json", originalScoringVersion: run.summary.scoringVersion ?? 1, measureStartMs: run.measureStartMs, measureEndMs: run.measureEndMs, boundary: run.boundary },
  candidates: run.summary.candidates.map((c) => ({ ...c, setupCalls: scored.breakdown[c.id].setup, teardownCalls: scored.breakdown[c.id].teardown, totalCalls: scored.breakdown[c.id].total, bypass: scored.bypass[c.id] })),
  workloads: scored.workloads,
  methodsObserved: scored.methodsObserved, eligibilityCalls: scored.eligibilityCalls, referenceCalls: scored.referenceCalls,
  crossCheck: scored.crossCheck,
};
const errors = validateSummary(out);
if (errors.length) { console.error(`rescored summary does not match the schema: ${errors.join("; ")}`); process.exit(1); }
const file = path.join(runDir, `summary.rescored-v${SCORING.version}.json`);
fs.writeFileSync(file, JSON.stringify(out, null, 2) + "\n");
for (const w of out.workloads) console.log(`${w.id}: ${w.verdict}. ${w.reason}`);
console.log(`boundary: ${run.boundary}`);
console.log(`wrote ${file}`);
