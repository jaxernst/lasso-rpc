// Starting and stopping the quick check's processes: fake providers, Lasso and drivers, each in its own process group.
import fs from "node:fs";
import path from "node:path";
import crypto from "node:crypto";
import { spawn } from "node:child_process";
import { setTimeout as sleep } from "node:timers/promises";

const kids = [];
export const stopAll = () => { for (const k of kids.splice(0)) try { process.kill(-k.pid, "SIGKILL"); } catch {} };
process.on("exit", stopAll);
for (const s of ["SIGINT", "SIGTERM", "SIGHUP"]) process.on(s, () => process.exit(1));

export function launch(cmd, args, env, log) {
  const fd = fs.openSync(log, "w"), k = spawn(cmd, args, { env, stdio: ["ignore", fd, fd], detached: true });
  kids.push(k);
  return k;
}
export const exited = (k) => new Promise((resolve) => (k.exitCode !== null ? resolve(k.exitCode) : k.once("exit", resolve)));
export async function until(url, seconds) {
  for (const end = Date.now() + seconds * 1000; Date.now() < end; await sleep(200)) {
    try { if ((await fetch(url, { signal: AbortSignal.timeout(1000) })).ok) return; } catch {}
  }
  throw new Error(`${url} did not answer within ${seconds} s`);
}

// A profile named public, so the default route /rpc/<chain> serves it. chains: [{ key, id, urls, blockMs? }]: each chain
// gets its id and URLs, and block_time_ms only when it sets blockMs.
export function profile(chains) {
  const lines = ["---", "name: Quick", "slug: public", "---", "chains:"];
  for (const c of chains) {
    lines.push(`  ${c.key}:`, `    chain_id: ${c.id}`, ...(c.blockMs ? [`    block_time_ms: ${c.blockMs}`] : []), "    providers:");
    for (const [name, url] of c.urls) lines.push(`      - id: ${name}`, `        url: ${url}`);
  }
  return lines.join("\n") + "\n";
}

// Starts the release at `rel` on `port` with its home in `dir`, and resolves once it is ready.
export async function startLasso(rel, dir, port, name, chains) {
  for (const sub of ["profiles", "data/benchmark_snapshots", "tmp"]) fs.mkdirSync(path.join(dir, sub), { recursive: true });
  fs.writeFileSync(path.join(dir, "profiles/public.yml"), profile(chains));
  launch(path.join(rel, "bin/lasso"), ["start"], { ...process.env, HOME: dir, TMPDIR: `${dir}/tmp`, RELEASE_TMP: `${dir}/tmp`, PORT: String(port),
    LASSO_DATA_DIR: `${dir}/data`, LASSO_PROFILES_DIR: `${dir}/profiles`, LASSO_SNAPSHOTS_DIR: `${dir}/data/benchmark_snapshots`,
    RELEASE_DISTRIBUTION: "none", LASSO_NODE_ID: `quick-${name}`, PHX_HOST: "localhost", SECRET_KEY_BASE: crypto.randomBytes(48).toString("base64") },
    path.join(dir, "lasso.log"));
  await until(`http://127.0.0.1:${port}/api/ready`, 120);
  return `http://127.0.0.1:${port}/rpc`;
}
