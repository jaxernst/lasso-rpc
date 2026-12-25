// What each candidate runs with: the public upstreams, Lasso's profile, eRPC's config and viem's
// transport settings, frozen with placeholders for every proxy address and port.
//
// A candidate's config string is part of the published record: the page shows injected runs of two
// Lasso versions side by side, never as a paired comparison, and only when every control's version
// and config string are identical.
// Its format is fixed: for lasso, erpc and viem, "<file> sha256:<hex>" for each frozen file in the order of
// CONFIG_FILES, joined by ", "; for a direct client, "client posts straight to <url>", or
// "local mock upstream". The same settings give the same string on every machine, run directory,
// port and runner revision; only a change to a setting changes it.
import crypto from "node:crypto";

const sha256 = (text) => crypto.createHash("sha256").update(text).digest("hex");

// Public keyless upstreams from config/profiles/public.yml, with the Lasso provider settings that
// profile ships for each.
export const UPSTREAMS = {
  publicnode: {
    url: "https://ethereum-rpc.publicnode.com", label: "PublicNode",
    lasso: `      - id: "ethereum_publicnode"
        name: "PublicNode Ethereum"
        priority: 3
        url: "{{url}}"
        capabilities:
          unsupported_categories: [debug, trace, txpool, eip4844, filters]
          limits:
            history_from: {age: 128}
          error_rules:
            - code: -32701
              category: capability_violation
            - message_contains: "pruned"
              category: requires_archival`,
  },
  blockpi: {
    url: "https://ethereum.public.blockpi.network/v1/rpc/public", label: "BlockPI",
    lasso: `      - id: "ethereum_blockpi"
        name: "BlockPI Ethereum"
        priority: 7
        url: "{{url}}"
        capabilities:
          limits:
            max_block_range: 1024`,
  },
  drpc: {
    url: "https://eth.drpc.org", label: "dRPC",
    lasso: `      - id: "ethereum_drpc"
        name: "dRPC Ethereum"
        priority: 2
        url: "{{url}}"
        capabilities:
          limits:
            max_block_range: 10000
          error_rules:
            - code: 30
              message_contains: "timeout on the free tier"
              category: rate_limit
            - code: 30
              category: rate_limit
            - code: 35
              category: capability_violation`,
  },
};
export const DEFAULT_UPSTREAMS = ["publicnode", "blockpi"];
export const LEFT_OUT = {
  drpc: "eth.drpc.org failed the TLS handshake from the run host with both Node and curl on 2026-12-21, so it is not a default upstream",
};
const LASSO_PUBLIC = `---
name: Public RPC
slug: public
---
# Lasso requires a public profile at startup. This one names an unused chain on a closed local port.
chains:
  placeholder:
    chain_id: 999999999
    providers:
      - id: "unused_local"
        url: "http://127.0.0.1:{{closed}}"
`;
// The ethereum chain settings from config/profiles/public.yml, without WebSocket (the recording
// proxy is HTTP only, as are the other candidates).
function lassoProfile(urls, upstreams) {
  const providers = upstreams.map((u) => UPSTREAMS[u]?.lasso.replace("{{url}}", urls[u]) ?? `      - id: "${u}"\n        url: "${urls[u]}"`).join("\n\n");
  return `---
name: Live trial
slug: trial
---
chains:
  ethereum:
    chain_id: 1
    name: "Ethereum Mainnet"
    block_time_ms: 12000
    monitoring:
      probe_interval_ms: 12000
      lag_alert_threshold_blocks: 5
    providers:
${providers}
`;
}

// eRPC's recommended starting point (docs.erpc.cloud/config/example, 0.7.0): network-scope
// timeout, retry and p70 hedge; upstream-scope retry and circuit breaker; in-memory cache.
function erpcConfig(port, urls, upstreams) {
  const ups = upstreams.map((u) => `      - id: ${u}\n        endpoint: ${urls[u]}\n        evm:\n          chainId: 1`).join("\n");
  return `logLevel: warn
server:
  listenV4: true
  httpHostV4: 127.0.0.1
  httpPortV4: ${port}
  waitAfterShutdown: 0s
metrics:
  enabled: false
database:
  evmJsonRpcCache:
    connectors:
      - id: hot
        driver: memory
    policies:
      - connector: hot
        finality: finalized
      - connector: hot
        finality: unfinalized
        ttl: 5s
projects:
  - id: main
    upstreams:
${ups}
    networkDefaults:
      failsafe:
        - matchMethod: "*"
          timeout:
            duration: 30s
          retry:
            maxAttempts: 3
          hedge:
            delay:
              quantile: 0.7
              min: 100ms
              max: 2s
            maxCount: 1
    upstreamDefaults:
      failsafe:
        - matchMethod: "*"
          retry:
            maxAttempts: 1
          circuitBreaker:
            failureThresholdCount: 20
            failureThresholdCapacity: 80
            halfOpenAfter: 5m
            successThresholdCount: 8
    networks:
      - architecture: evm
        evm:
          chainId: 1
        alias: ethereum
`;
}

// viem fallback over the upstreams in configured order, ranked by viem's own latency and stability
// sampling. One retry of the whole fallback chain and a 1 s per-attempt timeout, so a failover still
// fits inside the tightest workload deadline.
export const VIEM_CONFIG = { rank: true, retryCount: 1, retryDelay: 50, attemptTimeoutMs: 1000 };

export const CONFIG_FILES = Object.freeze({ lasso: ["lasso-trial.yml", "lasso-public.yml"], erpc: ["erpc.yaml"], viem: ["viem.json"] });

// The frozen config files for the candidates that use one, with every proxy address as
// {{proxy:<upstream>}} and every port as a placeholder.
export function frozenConfigs(candidates, upstreams) {
  const urls = Object.fromEntries(upstreams.map((u) => [u, `{{proxy:${u}}}`]));
  const files = {};
  if (candidates.includes("lasso")) {
    files["lasso-trial.yml"] = lassoProfile(urls, upstreams);
    files["lasso-public.yml"] = LASSO_PUBLIC;
  }
  if (candidates.includes("erpc")) files["erpc.yaml"] = erpcConfig("{{port}}", urls, upstreams);
  if (candidates.includes("viem")) files["viem.json"] = JSON.stringify({ transport: "fallback", order: upstreams, ...VIEM_CONFIG }, null, 2) + "\n";
  return files;
}

// The files Lasso and eRPC start from: the frozen ones with this run's proxy addresses and ports.
export function runConfigs(files, { proxied, ports }) {
  const fill = (text, tag) => text.replace(/\{\{proxy:([a-z0-9]+)\}\}/g, (_, u) => proxied[tag][u]);
  const out = {};
  if (files["lasso-trial.yml"]) out["lasso-trial.yml"] = fill(files["lasso-trial.yml"], "lasso");
  if (files["lasso-public.yml"]) out["lasso-public.yml"] = files["lasso-public.yml"].replace("{{closed}}", ports.lassoClosed);
  if (files["erpc.yaml"]) out["erpc.yaml"] = fill(files["erpc.yaml"], "erpc").replace("{{port}}", ports.erpc);
  return out;
}

export function configString(id, files, { mock = false } = {}) {
  if (CONFIG_FILES[id]) return CONFIG_FILES[id].map((n) => `${n} sha256:${sha256(files[n])}`).join(", ");
  return mock ? "local mock upstream" : `client posts straight to ${UPSTREAMS[id.slice(7)].url}`;
}
