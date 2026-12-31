// The quick check: Lasso against a script with every limit typed in, on four plans, in about 11 minutes.
// node quick.mjs <results dir>, with LASSO_REL set to a release directory. QUICK_SCRIPT=script-c swaps the script,
// REPEATS runs the whole check again with the next seed, QUICK_AT_ONCE sets how many failure cases run at a time
// (default 4; 2 suits a slow machine), QUICK_PORT moves the ports (default 25000).
//
// It doesn't judge a row when the machine was too busy for it: if more than LATE_SHARE of any setup's reads in that row
// left more than LATE_MS after their scheduled time, the timing came from the machine, not from the setups.
//
// Exits 2 when Lasso loses a row, else 3 when a row has no verdict, else 0. 1 means the check didn't finish.
//
// Setups: Lasso, a second copy of the same Lasso, and the script, each with its own fake providers. The second copy is
// the noise: how far two copies of one build land apart is how far a gap has to be before it means anything.
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { NAMES, ALLOWED, DEADLINE_MS, SHARING, FAILURES, CHAIN_IDS, LATE_MS, LATE_SHARE, failuresStart, failuresRound, runSeconds } from "./plans.mjs";
import { BLOCK_MS } from "./chain.mjs";
import { launch, exited, until, startLasso, stopAll } from "./lasso.mjs";

const OUT = path.resolve(process.argv[2]), REL = path.resolve(process.env.LASSO_REL ?? "");
const SCRIPT = process.env.QUICK_SCRIPT || "script", REPEATS = Number(process.env.REPEATS || 1), BASE = Number(process.env.QUICK_PORT || 25000);
const SETUPS = ["lasso", "lasso-again", SCRIPT];
const stop = (why) => { console.error(why); process.exit(1); };
if (!["script", "script-c"].includes(SCRIPT)) stop(`QUICK_SCRIPT is script or script-c, not ${SCRIPT}`);
if (!(Number.isInteger(FAILURES.atOnce) && FAILURES.atOnce > 0)) stop(`QUICK_AT_ONCE is a whole number from 1, not ${process.env.QUICK_AT_ONCE}`);
if (!(Number.isInteger(REPEATS) && REPEATS > 0)) stop(`REPEATS is a whole number from 1, not ${process.env.REPEATS}`);
const here = (f) => new URL(f, import.meta.url).pathname;
if (!fs.existsSync(path.join(REL, "bin/lasso"))) { console.error(`no Lasso release at LASSO_REL=${REL}`); process.exit(1); }
// Each setup uses a control port, four provider ports per chain, and Lasso's port, all on 127.0.0.1.
const PORTS = SETUPS.flatMap((_, s) => [...Array(1 + 4 * CHAIN_IDS.length).keys(), 100].map((i) => BASE + 200 * s + i));
const free = (port) => new Promise((ok) => { const srv = net.createServer().once("error", () => ok(false)).listen(port, "127.0.0.1", () => srv.close(() => ok(true))); });
const taken = (await Promise.all(PORTS.map(async (p) => ((await free(p)) ? null : p)))).filter(Boolean);
if (taken.length) {
  console.error(`ports in use on 127.0.0.1: ${taken.join(", ")}. Set QUICK_PORT to the start of a free block of ${200 * SETUPS.length} ports (now ${BASE}).`);
  process.exit(1);
}
const cores = os.availableParallelism?.() ?? os.cpus().length;
if (cores < 4) console.log(`This machine shows ${cores} cores; the check wants 4. If the report says the machine was too busy, run again with QUICK_AT_ONCE=2.`);

async function repeat(seed) {
  const dir = path.join(OUT, `r${seed}`);
  const ports = SETUPS.map((_, s) => BASE + 200 * s);
  const clients = await Promise.all(SETUPS.map(async (name, s) => {
    const d = path.join(dir, name);
    fs.mkdirSync(d, { recursive: true });
    launch(process.execPath, [here("./providers.mjs"), ports[s], seed, ...CHAIN_IDS], process.env, path.join(d, "providers.log"));
    await until(`http://127.0.0.1:${ports[s]}/`, 30);
    if (!name.startsWith("lasso")) return name;
    // Sharing (chain 0) gives Lasso the URLs and the chain id only. Each failure chain also gets the block time.
    const chains = CHAIN_IDS.map((id, k) => ({ key: `chain_${k}`, id, ...(k > 0 && { blockMs: BLOCK_MS }),
      urls: NAMES.map((n, i) => [`${n}_${k}`, `http://127.0.0.1:${ports[s] + 1 + 4 * k + i}/`]) }));
    return startLasso(REL, path.join(d, "lasso"), ports[s] + 100, name, chains);
  }));
  const startAt = Date.now() + 3000;
  const drivers = SETUPS.map((name, s) => launch(process.execPath, [here("./drive.mjs"), path.join(dir, name, "reads.json"), startAt, seed, ports[s], clients[s]],
    process.env, path.join(dir, name, "drive.log")));
  const ticker = setInterval(() => console.log(`${clock()} ${phase(Date.now() - startAt)}`), 30_000);
  const codes = await Promise.all(drivers.map(exited));
  clearInterval(ticker);
  if (codes.some((c) => c !== 0)) throw new Error(`a setup's driver failed; see ${dir}/*/drive.log`);
  const runs = await Promise.all(SETUPS.map(async (name, s) => ({ name, ...JSON.parse(fs.readFileSync(path.join(dir, name, "reads.json"))),
    calls: await (await fetch(`http://127.0.0.1:${ports[s]}/log`)).json() })));
  stopAll();
  return runs;
}

const clock = () => new Date().toTimeString().slice(0, 8), mmss = (ms) => `${Math.floor(ms / 60_000)}:${String(Math.floor(ms / 1000) % 60).padStart(2, "0")}`;
// What the drivers are doing `t` ms after they started, and how far through the repeat that is.
function phase(t) {
  const of = `${mmss(t)} of ${mmss(runSeconds() * 1000)}`, rounds = Math.ceil(FAILURES.cases.length / FAILURES.atOnce);
  if (t < failuresStart()) {
    const step = SHARING.loads[Math.floor((t / 1000 - 10) / SHARING.stepS)];
    return `sharing: ${step ? `${step} reads a second` : "warming up"} (${of})`;
  }
  const r = Math.min(rounds - 1, Math.floor((t - failuresStart()) / failuresRound()));
  return `failures: ${FAILURES.cases.slice(r * FAILURES.atOnce, (r + 1) * FAILURES.atOnce).join(", ")} (${of})`;
}

const right = (y) => !y.bad && y.ms + y.late <= DEADLINE_MS;
const why = (y) => (right(y) ? null : !y.bad ? "late" : ["late", "stale", "future", "wrong"].includes(y.bad) ? y.bad : "error");
// One cell per setup: right reads, reads, why the rest weren't right, and whether too many left late to judge.
function cell(run, keep) {
  const xs = run.reads.filter(keep), lost = {};
  for (const y of xs) { const w = why(y); if (w) lost[w] = (lost[w] ?? 0) + 1; }
  return { ok: xs.filter(right).length, n: xs.length, lost, busy: xs.filter((y) => y.late > LATE_MS).length > LATE_SHARE * xs.length };
}
// Against the script. The margin is the gap between Lasso's two copies or 0.5% of the reads, whichever is larger.
// Loses when any repeat is below the script by more than the margin, and wins when every repeat is above it by more.
// The margin already covers the copies' gap, so these two stand however far apart the copies are. Otherwise it is level,
// unless the copies are more than 1% apart, when it can't be judged. Close: a gap between half the margin and twice it.
function verdict(per) {
  if (per.some((p) => SETUPS.some((s) => p[s].busy))) return { v: "not judged", close: false, margin: "-" };
  const n = Math.min(...per.map((p) => p.lasso.n)), noise = Math.max(...per.map((p) => Math.abs(p.lasso.ok - p["lasso-again"].ok)));
  const margin = Math.max(noise, 0.005 * n), gaps = per.map((p) => p.lasso.ok - p[SCRIPT].ok);
  const v = gaps.some((g) => g < -margin) ? "loses" : gaps.every((g) => g > margin) ? "wins" : noise > 0.01 * n ? "can't be judged" : "level";
  const close = v !== "can't be judged" && gaps.some((g) => Math.abs(g) > margin / 2 && Math.abs(g) <= 2 * margin);
  return { v, close, margin: Math.round(margin) };
}
const counts = (per, setup) => per.map((p) => `${p[setup].ok}/${p[setup].n}`).join(", ");
// Why reads weren't right, per repeat.
const lostText = (per, setup) => per.map((p) => Object.entries(p[setup].lost).map(([k, v]) => `${v} ${k}`).join(", ") || "none").join(" / ");
const row = (xs) => `| ${xs.join(" | ")} |`, header = (xs) => [row(xs), row(xs.map(() => "---"))];

function report(results) {
  const loses = [], close = [], unsettled = [], tooBusy = [], out = [];
  let sent = 0, lateReads = 0, latest = 0;
  for (const x of results.flat()) for (const y of x.reads) { sent++; if (y.late > LATE_MS) lateReads++; if (y.late > latest) latest = y.late; }
  const judge = (name, per) => {
    const v = verdict(per);
    ({ loses, "can't be judged": unsettled, "not judged": tooBusy })[v.v]?.push(name);
    if (v.close) close.push(name);
    return v;
  };
  const line1 = SHARING.loads.map((load) => {
    const per = results.map((runs) => Object.fromEntries(runs.map((x) => [x.name, cell(x, (y) => y.l === 1 && y.step === load)])));
    const v = judge(`sharing at ${load}/s`, per);
    return row([`${load}/s`, ...SETUPS.map((s) => counts(per, s)), `${v.v}${v.close ? ", close" : ""} (margin ${v.margin})`]);
  });
  const line2 = FAILURES.cases.map((kase, i) => {
    const k = i + 1, per = results.map((runs) => Object.fromEntries(runs.map((x) => [x.name, cell(x, (y) => y.l === 2 && y.k === k && y.step === "fault")])));
    const calls = results.map((runs) => Object.fromEntries(runs.map((x) => {
      const from = x.t0 + x.faultAt[k], to = from + FAILURES.faultS * 1000 + DEADLINE_MS;
      const cs = x.calls.filter((c) => c[1] === k && c[0] >= from && c[0] < to);
      return [x.name, { all: cs.length, failing: cs.filter((c) => c[2] === NAMES[0]).length }];
    })));
    const v = kase === "ahead" ? null : judge(`failures, ${kase}`, per);
    return { kase, per, calls, v };
  });
  out.push("# Quick check", "", `Lasso: ${REL}. Script: ${SCRIPT}. Repeats: ${results.length}.`, "");
  out.push(`Loses: ${loses.join("; ") || "none"}.`, "");
  if (unsettled.length) out.push(`Can't be judged, because Lasso's two copies landed more than 1% apart: ${unsettled.join("; ")}.`, "");
  if (tooBusy.length) out.push(`Not judged, because this machine was too busy: ${tooBusy.join("; ")}.`, "");
  out.push(`Close: ${close.join("; ") || "none"}.${close.length ? " Settle these with REPEATS=3." : ""}`, "");
  out.push(`## Sharing: reads right as load rises, on four plans that allow ${Math.round(ALLOWED)} reads a second together`, "");
  out.push(...header(["Load", ...SETUPS, "Lasso against the script"]), ...line1, "");
  out.push(`## Failures: one provider fails, at ${Math.round(FAILURES.rate)} reads a second (60% of what the plans allow)`, "",
    `Counted: the reads scheduled during the ${FAILURES.faultS} s fault. The fault is on the quickest provider, which Lasso uses most; the script takes turns. Cases at a time: ${FAILURES.atOnce}.`, "");
  out.push(...header(["Case", ...SETUPS, "Lasso against the script", "Not right, Lasso", `Not right, ${SCRIPT}`, "Calls per read", "Calls to the failing provider"]));
  for (const c of line2.filter((c) => c.v)) {
    out.push(row([c.kase, ...SETUPS.map((s) => counts(c.per, s)), `${c.v.v}${c.v.close ? ", close" : ""} (margin ${c.v.margin})`,
      lostText(c.per, "lasso"), lostText(c.per, SCRIPT),
      SETUPS.map((s) => c.calls.map((x, r) => (x[s].all / c.per[r][s].n).toFixed(2)).join("/")).join(", "),
      // A provider that is down never sees the calls it refuses.
      c.kase === "down" ? "-" : SETUPS.map((s) => c.calls.map((x) => x[s].failing).join("/")).join(", ")]));
  }
  const ahead = line2.find((c) => c.kase === "ahead");
  out.push("", "## Shown apart: a provider that makes up the next block", "",
    "It answers one block past the newest, with a hash nobody else has. " +
    (SCRIPT === "script" ? "In this test, both Lasso and the default script can return answers from the made-up block."
      : `In this test, Lasso can return answers from the made-up block. ${SCRIPT} skips a plan that is alone ahead on two checks in a row.`) + " This case gets no verdict.", "",
    ...header(["Setup", "Right", "Not right"]), ...SETUPS.map((s) => row([s, counts(ahead.per, s), lostText(ahead.per, s)])));
  out.push("", `Reads that left more than ${LATE_MS} ms after their scheduled time: ${lateReads} of ${sent}; the latest left ${latest} ms late.`);
  return { text: out.join("\n") + "\n", loses, unsettled, tooBusy };
}

fs.mkdirSync(OUT, { recursive: true });
console.log(`This takes about ${Math.round((REPEATS * (runSeconds() + 45)) / 60)} minutes: ${REPEATS} repeat${REPEATS > 1 ? "s" : ""} of ${mmss(runSeconds() * 1000)}, each after about 45 s starting the setups. Failure cases run ${FAILURES.atOnce} at a time.`);
const results = [];
for (let seed = 1; seed <= REPEATS; seed++) {
  console.log(`${clock()} repeat ${seed} of ${REPEATS}: starting the setups`);
  results.push(await repeat(seed));
}
const { text, loses, unsettled, tooBusy } = report(results);
fs.writeFileSync(path.join(OUT, "report.md"), text);
console.log(text);
if (loses.length) console.log(`Lasso loses: ${loses.join("; ")}.`);
if (unsettled.length) console.log(`Can't be judged, Lasso's two copies are too far apart: ${unsettled.join("; ")}.`);
if (tooBusy.length) console.log(`Not judged, this machine was too busy: ${tooBusy.join("; ")}. Free some cores, or run again with QUICK_AT_ONCE=2.`);
const open = unsettled.length + tooBusy.length;
if (!loses.length) console.log(open ? "Lasso loses none of the other rows." : "Lasso loses nothing here.");
console.log(`Report: ${path.join(OUT, "report.md")}. Each setup's logs: ${OUT}/r<repeat>/<setup>/.`);
process.exit(loses.length ? 2 : open ? 3 : 0);
