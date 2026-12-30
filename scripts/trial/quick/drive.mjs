// Sends one setup's reads on a fixed timetable, whether or not earlier ones have come back, and records each.
// node drive.mjs <out.json> <start at, epoch ms> <seed> <providers port> <lasso URL base | script | script-c>
// Every setup starts at the same moment with the same seed, so all of them get the same reads at the same times.
import fs from "node:fs";
import { setTimeout as sleep } from "node:timers/promises";
import { MIX, NAMES, rng, DEADLINE_MS, WARM_S, SHARING, FAILURES, failuresStart, failuresRound } from "./plans.mjs";
import { makeRead } from "./chain.mjs";
import { script, send } from "./script.mjs";

const [out, startArg, seedArg, portArg, client] = process.argv.slice(2);
const T = Number(startArg), seed = Number(seedArg), port = Number(portArg), reads = [], open = new Set();
const callFor = (k) => client.startsWith("http")
  ? (method, params, deadline) => send(`${client}/chain_${k}`, method, params, deadline - Date.now())
  : script((name) => `http://127.0.0.1:${port + 1 + 4 * k + NAMES.indexOf(name)}/`, { checks: client === "script-c" });
const methods = Object.entries(MIX);

function chainDriver(k, call) {
  const r = rng(seed * 1000 + k);
  const pick = () => { let x = r(); for (const [m, p] of methods) if ((x -= p) < 0) return m; return methods[0][0]; };
  const read = (line, step, at) => {
    const q = makeRead(pick(), r), t = Date.now(), rec = { l: line, k, step, t: t - T, late: Math.round(t - at), m: q.method };
    const p = call(q.method, q.params, Math.floor(at) + DEADLINE_MS).then(
      (x) => { let v = "wrong"; try { v = q.ok(x); } catch {} if (v !== true) rec.bad = v; },
      // Cut off at the deadline is late. Timers and rounding can put that a few ms early.
      (e) => { rec.bad = e.name === "TimeoutError" && Date.now() >= at + DEADLINE_MS - 5 ? "late" : String(e.message).slice(0, 90); },
    ).then(() => { rec.ms = Date.now() - t; reads.push(rec); open.delete(p); });
    open.add(p);
  };
  // Reads at `rate` a second for `seconds`, starting `from` ms after T.
  return async (line, step, from, seconds, rate) => {
    for (let i = 0, at = T + from; at < T + from + seconds * 1000; at = T + from + ++i * 1000 / rate) {
      const w = at - Date.now();
      if (w > 1) await sleep(w);
      read(line, step, at);
    }
  };
}

const ms = (s) => s * 1000;
const sharing = chainDriver(0, callFor(0));
await sharing(1, "warm", 0, WARM_S, 5);
for (const [i, load] of SHARING.loads.entries()) await sharing(1, load, ms(WARM_S + i * SHARING.stepS), SHARING.stepS, load);

// Failures starts once sharing's last reads are past their deadline, and runs its cases atOnce at a time, each round
// starting once the last one's reads are past theirs.
const L2 = failuresStart(), ROUND = failuresRound();
const faultAt = {};
await Promise.all(FAILURES.cases.map(async (kase, i) => {
  const k = i + 1, drive = chainDriver(k, callFor(k)), from = L2 + Math.floor(i / FAILURES.atOnce) * ROUND;
  faultAt[k] = from + ms(WARM_S + FAILURES.healthyS);
  await drive(2, "warm", from, WARM_S, 5);
  await drive(2, "before", from + ms(WARM_S), FAILURES.healthyS, FAILURES.rate);
  if (kase !== "none") {
    await fetch(`http://127.0.0.1:${port}/fault`, { method: "POST", body: JSON.stringify({ chain: k, kind: kase }) });
  }
  await drive(2, "fault", faultAt[k], FAILURES.faultS, FAILURES.rate);
}));
await Promise.all(open);
fs.writeFileSync(out, JSON.stringify({ t0: T, faultAt, reads }));
process.exit(0);
