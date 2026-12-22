#!/usr/bin/env bash
# Shows a stranger can rescore a stored day from the allow-listed files alone. Checks that the run
# store.sh redact copied holds exactly those files, copies them into an empty directory, runs the
# pinned runner's rescore.mjs there, and checks it reproduces every workload result of the redacted
# summary, and the same verdicts and counts as the runner's own unredacted summary. Prints no results.
# Usage: rescore.test.sh RUNNER_DIR REDACTED_DIR RAW_ATTEMPT_DIR
set -euo pipefail
shopt -s nullglob

fail() { echo "not ok: $1" >&2; exit 1; }
(($# == 3)) || fail "usage: rescore.test.sh RUNNER_DIR REDACTED_DIR RAW_ATTEMPT_DIR"
runner=$(cd "$1" && pwd)
runs=("$2"/evidence/*/)
((${#runs[@]} == 1)) || fail "expected one staged run directory, found ${#runs[@]}"
src=${runs[0]%/}
run=$(basename "$src")
raw=$3/evidence/$run/summary.json

files=(summary.json provenance.json calls.ndjson requests.ndjson references.ndjson outcomes.ndjson throttles.ndjson frozen/SHA256SUMS)
while read -r _ name; do files+=("frozen/$name"); done < "$src/frozen/SHA256SUMS"
[[ $(cd "$src" && find . -type f | sed 's#^\./##' | sort) == "$(printf '%s\n' "${files[@]}" | sort)" ]] ||
  fail "the staged run holds other files than the allow-list: $(cd "$src" && find . -type f | sort | tr '\n' ' ')"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
dir=$work/$run
mkdir -p "$dir/frozen"
for f in "${files[@]}"; do cp "$src/$f" "$dir/$f"; done
(cd "$runner" && node scripts/trial/live/rescore.mjs "$dir") > "$work/rescore.log" 2>&1 || fail "rescore.mjs failed"
rescored=("$dir"/summary.rescored-v*.json)
((${#rescored[@]} == 1)) || fail "rescore.mjs wrote no rescored summary"
jq -e -n --slurpfile a "$dir/summary.json" --slurpfile b "${rescored[0]}" '$a[0].workloads == $b[0].workloads' > /dev/null ||
  fail "rescoring the allow-listed files does not reproduce the stored workload results"
jq -e -n --slurpfile a "$raw" --slurpfile b "${rescored[0]}" '[$a[0].workloads[] | del(.reason)] == [$b[0].workloads[] | del(.reason)]' > /dev/null ||
  fail "rescoring the redacted files changes a verdict or a count"
echo "ok: rescoring exactly the allow-listed files reproduces all $(jq '.workloads | length' "$dir/summary.json") workload results, and redaction changed no verdict or count"
