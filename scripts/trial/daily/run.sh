#!/usr/bin/env bash
# Runs scripts/trial/live.sh from a checkout of the pinned runner commit, for the daily comparison
# workflow and its mock check. Everything the runner prints goes to ATTEMPT_DIR/runner.log and never
# to this script's output: Actions logs are public and the runner prints per-workload verdicts.
# While the runner works, TCP listeners are sampled with ss; any new one beyond loopback fails the
# attempt. Facts about the attempt go to ATTEMPT_DIR/checks.json for store.sh.
#
# Usage: run.sh RUNNER_DIR RUNNER_SHA ATTEMPT_DIR [live.sh arguments...]
set -euo pipefail

if (($# < 3)); then
  echo "usage: run.sh RUNNER_DIR RUNNER_SHA ATTEMPT_DIR [live.sh arguments...]" >&2
  exit 2
fi
runner=$(cd "$1" && pwd)
want=$2
attempt=$3
shift 3

got=$(git -C "$runner" rev-parse HEAD)
if [[ "$got" != "$want" ]]; then
  echo "runner checkout is at $got, not the pinned $want" >&2
  exit 1
fi
if [[ -n "$(git -C "$runner" status --porcelain)" ]]; then
  echo "runner checkout has local changes" >&2
  exit 1
fi
if [[ -e "$attempt" ]]; then
  echo "attempt directory already exists: $attempt" >&2
  exit 1
fi
mkdir -p "$attempt/evidence"
attempt=$(cd "$attempt" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# GitHub tells a job its image and architecture, not where the runner is. Azure's instance metadata
# names the datacenter region when it answers; it is recorded as that, and the workflow cannot pick it.
location=$(curl -s --max-time 2 -H Metadata:true \
  "http://169.254.169.254/metadata/instance/compute/location?api-version=2021-02-01&format=text" 2>/dev/null || true)
region="GitHub-hosted runner, ${ImageOS:-unknown image} ${ImageVersion:-} ${RUNNER_ARCH:-}; the workflow does not choose the location and GitHub does not report it to the job"
if [[ "$location" =~ ^[a-z0-9]+$ ]]; then
  region="$region; Azure instance metadata reports $location"
fi
echo "region: $region"

date -u +%Y-%m-%dT%H:%M:%SZ > "$attempt/started-at"
ss -Hltn | awk '{print $4}' | sort -u > "$work/before"
(
  cd "$runner"
  LIVE_REGION=$region ROUTING_PROOF_DIR="$attempt/evidence" exec scripts/trial/live.sh "$@"
) > "$attempt/runner.log" 2>&1 &
pid=$!
while kill -0 "$pid" 2>/dev/null; do
  ss -Hltnp >> "$work/samples" 2>/dev/null || true
  sleep 0.2
done
code=0
wait "$pid" || code=$?
date -u +%Y-%m-%dT%H:%M:%SZ > "$attempt/finished-at"

# Listeners that appeared during the run: "address process", the process name when ss can see it.
touch "$work/samples"
awk 'NR == FNR { seen[$1] = 1; next } !($4 in seen) {
  name = "?"
  if (match($0, /users:\(\("[^"]+"/)) name = substr($0, RSTART + 9, RLENGTH - 10)
  print $4, name
}' "$work/before" "$work/samples" | sort -u > "$work/new"
loopback='^(127\.[0-9]+\.[0-9]+\.[0-9]+|\[::1\]|\[::ffff:127\.[0-9]+\.[0-9]+\.[0-9]+\]):[0-9]+ '
exposed=$(grep -cvE "$loopback" "$work/new" || true)

jq -n --argjson exit "$code" --argjson exposed "$exposed" --rawfile new "$work/new" '{
  runnerExit: $exit,
  loopbackOnly: ($exposed == 0),
  listeners: [$new | split("\n")[] | select(length > 0) | split(" ") | {address: .[0], process: .[1]}]
}' > "$attempt/checks.json"

processes=$(awk '{print $2}' "$work/new" | sort -u | tr '\n' ' ')
echo "runner exit $code; listeners seen during the run: $(wc -l < "$work/new" | tr -d ' ') from ${processes:-none}"
if ((exposed > 0)); then
  echo "listening beyond loopback:" >&2
  grep -vE "$loopback" "$work/new" >&2
fi
