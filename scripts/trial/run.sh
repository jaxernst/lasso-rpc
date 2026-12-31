#!/usr/bin/env bash
# Runs a scenario set REPEATS times, then analyze.mjs. See README.md.
# Usage: [QUALIFY=<spec>] scripts/trial/run.sh [default|backfill|midrun|degraded|learning|idle|all|S2,S4,...]
#        scripts/trial/run.sh quick   (Lasso against a script on four rate-limited plans; see quick/quick.mjs)
# QUALIFY names a spec in qualify/ (or a path); its scenarios, candidates, arms and repeats become the
# defaults, and the run ends with its verdict. Without LASSO_REL it downloads and checks this
# checkout's release archive from GitHub.
# Exits nonzero when any run failed, when an expected outcome failed in an exploratory run, or when a
# qualification failed or is incomplete; the remaining runs still go ahead.
set -eu
node -e 'process.exit(Number(process.versions.node.split(".")[0]) < 18 ? 1 : 0)' 2> /dev/null || { echo "run.sh needs Node.js 18 or newer on PATH" >&2; exit 1; }

KIT="$(cd "$(dirname "$0")" && pwd)"
SPEC=""
if [ -n "${QUALIFY:-}" ]; then
  if [ -f "$QUALIFY" ]; then SPEC="$QUALIFY"; else SPEC="$KIT/qualify/$QUALIFY.json"; fi
  if [ ! -f "$SPEC" ]; then echo "no qualification spec $QUALIFY in $KIT/qualify" >&2; exit 1; fi
fi
spec_value() {
  node -e 'const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).required;
    const u = (xs) => [...new Set(xs)].join(",");
    console.log({ scenarios: u(r.map((x) => x.scenario)), candidates: u(r.flatMap((x) => [...x.candidates, ...(x.arms ?? [])])),
      repeats: Math.max(...r.map((x) => x.repeats)) }[process.argv[2]]);' "$SPEC" "$1"
}
if [ -n "$SPEC" ]; then
  SET="${1:-$(spec_value scenarios)}"
  CANDIDATES="${CANDIDATES:-$(spec_value candidates)}"
  REPEATS="${REPEATS:-$(spec_value repeats)}"
else
  SET="${1:-default}"
fi
case "$SET" in
  default) SCENARIOS="S1 S2 S2m S3 S4 S5 S6 S9b S9s S9m" ;;
  backfill) SCENARIOS="B1" ;;
  midrun) SCENARIOS="S2r S4m S4r S4n S11" ;;
  degraded) SCENARIOS="S12" ;;
  learning) SCENARIOS="L1 L2 S5 S12 B1 S3 L3 L1d" ;;
  idle) SCENARIOS="S8 S10" ;;
  quick) SCENARIOS=""; CANDIDATES=lasso ;;
  all) SCENARIOS="S1 S2 S2m S2r S3 S4 S5 S6 S9b S9s S9m B1 S4m S4r S4n S11 S12 L1 L2 L3 L1d D1 D2 D2a D3 S9a S8 S10 P1" ;;
  *) SCENARIOS="$(printf '%s' "$SET" | tr ',' ' ')" ;;
esac

REPEATS="${REPEATS:-3}"
DURATION="${DURATION:-180}"
if [ -z "${CANDIDATES:-}" ] && [ "$SET" = learning ]; then
  CANDIDATES="lasso-learned,lasso-unlearned"
elif [ -z "${CANDIDATES:-}" ]; then
  CANDIDATES="direct,race2,lasso,lasso-fastest,lasso-bf"
  if [ -n "${ENDPOINT_URL:-}" ]; then CANDIDATES="$CANDIDATES,endpoint"; fi
fi
OUT="${OUT:-$KIT/results/$(date -u +%Y%m%dT%H%M%SZ)}"
mkdir -p "$(dirname "$OUT")"
if ! mkdir "$OUT" 2>/dev/null; then
  echo "results directory already exists: $OUT (set OUT to a new path)" >&2
  exit 1
fi
case "$CANDIDATES" in
  *lasso*)
    if [ -z "${LASSO_REL:-}" ]; then
      VERSION="$(sed -n 's/^ *version: "\(.*\)",$/\1/p' "$KIT/../../mix.exs" | head -n 1)"
      case "$(uname -s)-$(uname -m)" in
        Darwin-arm64) PLATFORM=macos-aarch64 ;;
        Linux-x86_64) PLATFORM=linux-x86_64 ;;
        Linux-aarch64 | Linux-arm64) PLATFORM=linux-aarch64 ;;
        *) echo "no Lasso $VERSION archive for $(uname -s) $(uname -m); build one and set LASSO_REL" >&2; exit 1 ;;
      esac
      NAME="lasso-$VERSION-$PLATFORM"
      URL="https://github.com/jaxernst/lasso-rpc/releases/download/v$VERSION"
      command -v curl > /dev/null || { echo "downloading the release needs curl; or set LASSO_REL to a release directory" >&2; exit 1; }
      echo "downloading $NAME from $URL"
      mkdir "$OUT/release"
      if ! curl -fsSL -o "$OUT/release/$NAME.tar.gz" "$URL/$NAME.tar.gz" || ! curl -fsSL -o "$OUT/release/$NAME.sha256" "$URL/$NAME.sha256"; then
        echo "could not download $NAME from the v$VERSION release. Each platform's archives are attached once its own checks pass, so macOS can come after Linux; try again later or set LASSO_REL to a release directory" >&2
        exit 1
      fi
      if command -v sha256sum > /dev/null; then sum="$(sha256sum "$OUT/release/$NAME.tar.gz")"; else sum="$(shasum -a 256 "$OUT/release/$NAME.tar.gz")"; fi
      if [ "${sum%% *}" != "$(cut -d ' ' -f 1 "$OUT/release/$NAME.sha256")" ]; then
        echo "checksum mismatch for $NAME.tar.gz" >&2
        exit 1
      fi
      tar -xzf "$OUT/release/$NAME.tar.gz" -C "$OUT/release"
      LASSO_REL="$OUT/release/lasso"
      LASSO_ARCHIVE="$NAME.tar.gz"
      LASSO_SHA256="${sum%% *}"
      export LASSO_REL
    fi
    echo "lasso: $LASSO_REL"
    ;;
esac
if [ "$SET" = quick ]; then exec node "$KIT/quick/quick.mjs" "$OUT"; fi
SCENARIOS="$SCENARIOS" CANDIDATES="$CANDIDATES" REPEATS="$REPEATS" DURATION="$DURATION" SPEC="$SPEC" \
  LASSO_ARCHIVE="${LASSO_ARCHIVE:-}" LASSO_SHA256="${LASSO_SHA256:-}" node -e '
    const fs = require("fs"), path = require("path"), e = process.env;
    const list = (s) => s.split(/[ ,]+/).filter(Boolean);
    const candidates = list(e.CANDIDATES);
    const lasso = e.LASSO_ARCHIVE ? { archive: e.LASSO_ARCHIVE, sha256: e.LASSO_SHA256 }
      : candidates.some((c) => c.startsWith("lasso")) ? { source: "LASSO_REL" } : null;
    const qualify = e.SPEC ? { name: path.basename(e.SPEC, ".json"), ...JSON.parse(fs.readFileSync(e.SPEC, "utf8")) } : null;
    console.log(JSON.stringify({ scenarios: list(e.SCENARIOS), candidates, repeats: Number(e.REPEATS), duration_s: Number(e.DURATION), lasso, qualify }, null, 2));
  ' > "$OUT/plan.json"

if [ -n "$SPEC" ]; then echo "qualification: $SPEC"; else echo "exploratory run: no qualification spec"; fi
echo "scenarios: $SCENARIOS"
echo "candidates: $CANDIDATES"
echo "repeats: $REPEATS, duration: ${DURATION} s, results: $OUT"

failed=""
r=1
while [ "$r" -le "$REPEATS" ]; do
  for s in $SCENARIOS; do
    echo "$(date +%H:%M:%S) start $s-r$r"
    RUN_ID="$s-r$r" RESULTS_DIR="$OUT" node "$KIT/runner.mjs" "$s" "$CANDIDATES" "$DURATION" || failed="$failed $s-r$r"
  done
  r=$((r + 1))
done

status=0
node "$KIT/analyze.mjs" "$OUT" > /dev/null || status=$?
case "$status" in 0 | 2 | 3) ;; *) exit "$status" ;; esac
echo "$(date +%H:%M:%S) done. Tables: $OUT/tables.md"
head -n 5 "$OUT/tables.md"
if [ -n "$failed" ]; then echo "failed runs:$failed" >&2; fi
if [ -z "$SPEC" ] && [ "$status" -eq 2 ]; then echo "expected outcomes failed; see Expected outcomes in $OUT/tables.md" >&2; fi
if [ -n "$SPEC" ] && [ "$status" -ne 0 ]; then echo "qualification did not pass; see Verdict in $OUT/tables.md" >&2; fi
if [ -n "$failed" ] || [ "$status" -ne 0 ]; then exit 1; fi
