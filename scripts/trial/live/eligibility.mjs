// Startup eligibility for each upstream of a chain, and the capability conditions recorded beside
// it. Eligible means: reachable over TLS, the plan's chain id, a head within the chain's allowed lag
// of the highest head, and the same self-consistent block hash at the lowest reported finalized
// block as the other upstreams. Capabilities (log ranges, block receipts, proofs, state at each
// historical depth) never decide eligibility; they are conditions of the run.
//
// Run directly to probe a plan's candidate upstreams before freezing it:
//   node scripts/trial/live/eligibility.mjs --plan PLAN.json --chain base [--upstreams a,b] [--out FILE]
// With --out, the proxy's call and throttle logs are kept in a directory beside FILE.
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { CHAINS, upstreamInfo, defaultCeiling } from "./chains.mjs";
import { Recorder, FIELD_METHODS, forwarded } from "./proxy.mjs";
import { checkHeader, checkReceipts, provenAccount } from "./verify.mjs";
import { HOLD_EXIT, heldBy, ProviderHolds } from "./guard.mjs";

const ARCHIVE_REFUSAL = /missing trie node|pruned|historical state|state (is )?not available|state.*unavailable|header not found|unknown block|archive|beyond .*history|too old|state histor|not.*(found|available).*state|block .*not found/i;
export const isArchiveRefusal = (message) => ARCHIVE_REFUSAL.test(String(message ?? ""));

const hex = (n) => "0x" + BigInt(n).toString(16);
const slot = (s) => "0x" + BigInt(s).toString(16).padStart(64, "0");
const short = (e) => String(e?.cause?.code ?? e?.message ?? e).slice(0, 200);

// Probes `slugs` on `chain` through `rpc(slug, method, params)`. Returns one record per upstream and
// the finalized anchor the eligible ones agree on.
export async function probeChain({ chain, plan, slugs, rpc, pause = () => {} }) {
  const spec = CHAINS[chain];
  const records = Object.fromEntries(slugs.map((s) => [s, { slug: s, eligible: false, reasons: [], conditions: {} }]));
  const call = async (slug, method, params = []) => { await pause(slug); return rpc(slug, method, params); };

  for (const s of slugs) {
    const r = records[s];
    try {
      r.chainId = await call(s, "eth_chainId");
    } catch (e) { r.reasons.push(`unreachable: ${short(e)}`); continue; }
    if (Number(r.chainId) !== spec.chainId) r.reasons.push(`chain id ${r.chainId}, wanted ${spec.chainId}`);
  }
  // Heads are read at the same moment, so a fast chain does not make a later probe look ahead.
  await Promise.all(slugs.filter((s) => !records[s].reasons.length).map(async (s) => {
    try { records[s].head = Number(await rpc(s, "eth_blockNumber", [])); } catch (e) { records[s].reasons.push(`head unavailable: ${short(e)}`); }
  }));
  for (const s of slugs.filter((x) => !records[x].reasons.length)) {
    try {
      const fin = await call(s, "eth_getBlockByNumber", ["finalized", false]);
      records[s].finalized = { number: Number(fin.number), hash: fin.hash };
    } catch (e) { records[s].reasons.push(`finalized block unavailable: ${short(e)}`); }
  }

  const live = slugs.filter((s) => !records[s].reasons.length);
  const maxHead = Math.max(...live.map((s) => records[s].head));
  const anchorNumber = Math.min(...live.map((s) => records[s].finalized.number));
  const anchors = {};
  for (const s of live) {
    const r = records[s];
    if (maxHead - r.head > spec.maxHeadLag) r.reasons.push(`head ${r.head} is ${maxHead - r.head} blocks behind ${maxHead}`);
    try {
      const block = await call(s, "eth_getBlockByNumber", [hex(anchorNumber), false]);
      const bad = checkHeader(block, anchorNumber);
      if (bad) r.reasons.push(`finalized block ${anchorNumber}: ${bad}`);
      else anchors[s] = block;
    } catch (e) { r.reasons.push(`finalized block ${anchorNumber} unavailable: ${short(e)}`); }
  }
  const hashes = Object.values(anchors).map((b) => b.hash);
  const majority = hashes.find((h) => hashes.filter((x) => x === h).length * 2 > hashes.length) ?? null;
  for (const [s, b] of Object.entries(anchors)) if (b.hash !== majority) records[s].reasons.push(`finalized block ${anchorNumber} hash ${b.hash} is not the majority hash`);
  const anchor = majority ? Object.values(anchors).find((b) => b.hash === majority) : null;

  // Capabilities, recorded for every upstream that answered at all.
  const field = plan?.chains?.[chain];
  const pin = Number.isFinite(maxHead) ? Math.min(...live.map((s) => records[s].head)) - spec.pinBehind : null;
  for (const s of live) {
    const c = records[s].conditions;
    const attempt = async (name, fn) => { try { c[name] = { ok: true, ...(await fn()) }; } catch (e) { c[name] = { ok: false, archiveRefusal: isArchiveRefusal(short(e)), error: short(e) }; } };
    if (field?.recentLogs && pin) {
      const { rangeBlocks, filters } = field.recentLogs;
      await attempt("recentLogs", async () => {
        const logs = await call(s, "eth_getLogs", [{ address: filters[0].address, topics: filters[0].topics, fromBlock: hex(pin - rangeBlocks + 1), toBlock: hex(pin) }]);
        return { rangeBlocks, logs: logs.length };
      });
    }
    if (anchor) {
      await attempt("blockReceipts", async () => {
        const receipts = await call(s, "eth_getBlockReceipts", [hex(anchorNumber)]);
        const bad = checkReceipts(anchor, receipts);
        if (bad) throw new Error(`receipts do not verify: ${bad}`);
        return { receipts: receipts.length, receiptsRootVerified: true };
      });
      if (field?.historical) {
        await attempt("proof", async () => {
          const proof = await call(s, "eth_getProof", [field.historical.token, [slot(field.historical.tokenSupplySlot)], hex(anchorNumber)]);
          const proven = provenAccount(anchor.stateRoot, field.historical.token, proof);
          if (!proven) throw new Error("proof does not verify against the finalized stateRoot");
          return { proofVerified: true };
        });
      }
    }
    if (field?.historical && pin) {
      for (const [name, depth] of Object.entries(field.historical.depths)) {
        await attempt(`state-${name}`, async () => ({ depth, block: pin - depth, balance: await call(s, "eth_getBalance", [field.historical.native, hex(pin - depth)]) }));
      }
    }
  }
  for (const s of slugs) records[s].eligible = records[s].reasons.length === 0;
  return { chain, records: slugs.map((s) => records[s]), anchor: anchor && { number: anchorNumber, hash: anchor.hash }, pin };
}

// Which upstreams a plan would use, from probe records: the required ones, then eligible ones in
// order whose published limits cover the plan's log range and intermediate depth.
export function selectUpstreams(chain, plan, records) {
  const field = plan.chains[chain];
  const { order, required, count } = field.upstreams.selection;
  const chosen = order.slice(0, required);
  const exclusions = [];
  for (const s of order.slice(required)) {
    const r = records.find((x) => x.slug === s);
    const lim = upstreamInfo(chain, s).limits;
    const why = [];
    if (!r) why.push("not probed");
    else if (!r.eligible) why.push(...r.reasons);
    if (lim.stateHistoryBlocks !== null && field.historical && lim.stateHistoryBlocks < field.historical.depths.intermediate) why.push(`published state history ${lim.stateHistoryBlocks} blocks is under the intermediate depth ${field.historical.depths.intermediate}`);
    if (lim.maxBlockRange !== null && field.recentLogs && lim.maxBlockRange < field.recentLogs.rangeBlocks) why.push(`published log range ${lim.maxBlockRange} is under ${field.recentLogs.rangeBlocks} blocks`);
    if (r && r.conditions.recentLogs && !r.conditions.recentLogs.ok) why.push(`eth_getLogs failed: ${r.conditions.recentLogs.error}`);
    if (chosen.length >= count) { exclusions.push({ slug: s, reason: "not needed: enough upstreams chosen earlier in the order" }); continue; }
    if (why.length) exclusions.push({ slug: s, reason: why.join("; ") });
    else chosen.push(s);
  }
  return { chosen, exclusions, gap: chosen.length < count ? `only ${chosen.length} of ${count} upstreams qualified` : null };
}

// Every probe goes through the recording proxy, so the plan's window limits, provider Retry-After
// holds and the hold files in LIVE_HOLD_FILE apply to it as they do to a run.
async function cli(argv) {
  const arg = (name) => { const i = argv.indexOf(name); return i >= 0 ? argv[i + 1] : undefined; };
  const plan = JSON.parse(fs.readFileSync(arg("--plan"), "utf8"));
  const chain = arg("--chain");
  const field = plan.chains[chain];
  const slugs = arg("--upstreams")?.split(",") ?? [...field.upstreams.selection.order, ...(field.upstreams.witnesses ?? [])];
  const hold = heldBy();
  if (hold) { console.error(`hold file ${hold} exists, so nothing was sent; probe again once it is gone`); return HOLD_EXIT; }
  const here = path.dirname(fileURLToPath(import.meta.url));
  const cache = process.env.LIVE_CACHE || path.join(here, "../results/.cache");
  const out = arg("--out");
  fs.mkdirSync(out ? path.dirname(out) : cache, { recursive: true });
  const logDir = fs.mkdtempSync(out ? `${out}.` : path.join(cache, "eligibility-"));
  const ceilings = Object.fromEntries(slugs.map((s) => [s, field.rateCeilings?.[s] ?? defaultCeiling(chain, s)]));
  const recorder = new Recorder({
    logFile: path.join(logDir, "calls.ndjson"), throttleFile: path.join(logDir, "throttles.ndjson"), maxDispatches: 50 * slugs.length,
    clock: () => performance.now(), methods: FIELD_METHODS, holds: new ProviderHolds(path.join(cache, "holds.json")), heldBy, ceilings, chain,
  });
  const ports = {};
  for (const s of slugs) ports[s] = await recorder.listen("eligibility", s, upstreamInfo(chain, s).url);
  const rpc = async (slug, method, params) => {
    const r = await fetch(ports[slug], { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }), signal: AbortSignal.timeout(15_000) });
    const text = await r.text();
    let j;
    try { j = JSON.parse(text); } catch { throw new Error(`HTTP ${r.status}: not JSON`); }
    if (j.error) throw new Error(`rpc ${j.error.code}: ${String(j.error.message).slice(0, 160)}`);
    return j.result;
  };
  let result;
  try { result = await probeChain({ chain, plan, slugs, rpc, pause: (s) => new Promise((r) => setTimeout(r, recorder.pauseLeftMs(s))) }); }
  finally { await recorder.close(); }
  const calls = fs.readFileSync(path.join(logDir, "calls.ndjson"), "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
  const report = {
    at: new Date().toISOString(), ...result, requests: recorder.counts.eligibility ?? 0, requestsBySlug: Object.fromEntries(slugs.map((s) => [s, calls.filter((c) => c.up === s && forwarded(c)).length])),
    rateCeilings: Object.fromEntries(Object.entries(recorder.rateReport()).map(([u, x]) => [u, { ...x, ...ceilings[u] }])), throttles: recorder.rateLimits, stoppedByHold: Boolean(recorder.holdFile),
    selection: selectUpstreams(chain, plan, result.records),
  };
  const text = JSON.stringify(report, null, 2) + "\n";
  if (out) fs.writeFileSync(out, text);
  else fs.rmSync(logDir, { recursive: true, force: true });
  console.log(text);
  return recorder.holdFile ? HOLD_EXIT : 0;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) cli(process.argv.slice(2)).then((code) => process.exit(code), (e) => { console.error(e.stack); process.exit(1); });
