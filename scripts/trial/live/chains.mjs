// Chains the live comparison can run on, with their upstreams read from the Core public profile
// (config/profiles/public.yml), so Lasso's provider settings and every URL come from one place.
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const PROFILE = path.resolve(HERE, "../../../config/profiles/public.yml");

// `pinBehind` is how far below the lowest reported head a round pins its block; `maxHeadLag` is how
// far an upstream's head may trail the highest before it is ineligible.
export const CHAINS = {
  ethereum: { chainId: 1, viemChain: "mainnet", blockTimeMs: 12000, pinBehind: 3, maxHeadLag: 3 },
  base: { chainId: 8453, viemChain: "base", blockTimeMs: 2000, pinBehind: 5, maxHeadLag: 10 },
  arbitrum: { chainId: 42161, viemChain: "arbitrum", blockTimeMs: 250, pinBehind: 20, maxHeadLag: 80 },
};

let profileText = null;
const profile = () => (profileText ??= fs.readFileSync(PROFILE, "utf8"));

// The lines of one chain's section, without comments.
function chainLines(chain) {
  const lines = profile().split("\n");
  const start = lines.indexOf(`  ${chain}:`);
  if (start < 0) throw new Error(`chain ${chain} is not in the public profile`);
  const out = [];
  for (let i = start + 1; i < lines.length && !/^  \S/.test(lines[i]); i++) out.push(lines[i]);
  return out.map((l) => l.replace(/\s+#.*$/, "")).filter((l) => l.trim() && !l.trim().startsWith("#"));
}

// One provider entry, as YAML lines at its profile indentation.
function providerLines(chain, slug) {
  const lines = chainLines(chain);
  const start = lines.indexOf(`      - id: "${chain}_${slug}"`);
  if (start < 0) throw new Error(`provider ${chain}_${slug} is not in the public profile`);
  let end = start + 1;
  while (end < lines.length && !/^ {0,6}\S/.test(lines[end])) end++;
  return lines.slice(start, end);
}

// The URL and published limits of one provider.
export function upstreamInfo(chain, slug) {
  const lines = providerLines(chain, slug);
  const text = lines.join("\n");
  const num = (re) => { const m = text.match(re); return m ? Number(m[1]) : null; };
  const list = (key) => { const m = text.match(new RegExp(`${key}:\\s*\\[([^\\]]*)\\]`)); return m ? m[1].split(",").map((s) => s.trim().replace(/"/g, "")).filter(Boolean) : []; };
  const history = text.match(/history_from:\s*(\{.*\})/)?.[1] ?? null;
  const stateAge = history ? Number((history.match(/state:\s*\{age:\s*(\d+)\}/) ?? history.match(/^\{age:\s*(\d+)\}$/))?.[1] ?? NaN) : null;
  return {
    slug, id: `${chain}_${slug}`,
    url: text.match(/^\s+url:\s*"([^"]+)"/m)[1],
    label: text.match(/^\s+name:\s*"([^"]+)"/m)?.[1] ?? slug,
    limits: {
      maxBlockRange: num(/max_block_range:\s*(\d+)/), historyFrom: history, stateHistoryBlocks: Number.isNaN(stateAge) ? null : stateAge,
      requestsPerSecond: num(/requests_per_second:\s*(\d+)/), burst: num(/burst:\s*(\d+)/),
      unsupportedMethods: list("unsupported_methods"), unsupportedCategories: list("unsupported_categories"),
    },
  };
}

// Lasso's provider entry for `slug`, as the public profile ships it, pointed at `url` and without
// WebSocket settings (the recording proxy is HTTP only, as are the other candidates).
export function lassoProvider(chain, slug, url) {
  return providerLines(chain, slug)
    .filter((l) => !/^\s+(ws_url|subscribe_new_heads):/.test(l))
    .map((l) => (/^\s+url:/.test(l) ? l.replace(/"[^"]*"/, `"${url}"`) : l))
    .join("\n");
}

// The chain's own settings from the public profile, without WebSocket and dashboard sections.
export function lassoChainSettings(chain) {
  const out = [];
  let skip = false;
  for (const l of chainLines(chain)) {
    if (/^    \S/.test(l)) skip = /^    (websocket|ui-topology|providers):/.test(l);
    if (!skip) out.push(l);
  }
  return out.join("\n");
}

// The window limit the proxy holds one upstream to when no plan names one, in live/pins.json's
// form: requests in any sliding one-second window, each batch element counted. The lower of the
// provider's entry in live/pins.json and the limit Lasso's public profile ships for the endpoint,
// or a conservative fallback when neither gives one. `setBy` names which of the three it is.
export const DEFAULT_PER_SECOND = 10;
export function defaultCeiling(chain, slug) {
  const known = [];
  const pinned = JSON.parse(fs.readFileSync(path.join(HERE, "pins.json"), "utf8")).rateCeilings[slug];
  if (pinned) known.push({ perSecond: pinned.perSecond, setBy: "pins.json", source: pinned.source, reason: pinned.reason });
  const { id, limits } = upstreamInfo(chain, slug);
  if (limits.requestsPerSecond) known.push({ perSecond: limits.requestsPerSecond, setBy: "public profile", source: `config/profiles/public.yml ${id}`, reason: "The rate limit Lasso's public profile ships for this keyless endpoint." });
  if (!known.length) return { perSecond: DEFAULT_PER_SECOND, setBy: "fallback", source: null, reason: `No published keyless limit is recorded for this endpoint. ${DEFAULT_PER_SECOND} per second is the conservative fallback, the default live/pins.json gives dRPC.` };
  return known.reduce((low, c) => (c.perSecond < low.perSecond ? c : low));
}

// The ceiling a run holds `slug` to: the plan's entry when it names one, marked as set by the plan
// with the plan's own basis kept as planSetBy, else the default above.
export function ceilingFor(chain, slug, planned) {
  const entry = planned?.[slug];
  return entry ? { ...entry, setBy: "plan", planSetBy: entry.setBy ?? null } : defaultCeiling(chain, slug);
}
