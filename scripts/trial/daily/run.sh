#!/usr/bin/env bash
# Runs scripts/trial/live.sh from a checkout of the pinned runner commit, for the daily comparison
# workflow and its mock check. Everything the runner prints goes to ATTEMPT_DIR/runner.log and never
# to this script's output: Actions logs are public and the runner prints per-workload verdicts.
# While the runner works, TCP listeners are sampled with ss; any new one beyond loopback fails the
# attempt. SIGTERM or SIGINT is passed on to the runner as SIGTERM, which makes it clean up, and this
# script waits for it; the first signal is the one recorded. The workflow step execs this script so
# that the signals Actions sends the step's shell on a timeout or cancellation reach it. ATTEMPT_DIR/checks.json records what happened for store.sh; it is written before the runner
# starts and again when it ends, so an attempt killed in between still says so.
#
# Usage: run.sh RUNNER_DIR RUNNER_SHA ATTEMPT_DIR [live.sh arguments...]
set -euo pipefail

if (($# < 3)); then
  echo "usage: run.sh RUNNER_DIR RUNNER_SHA ATTEMPT_DIR [live.sh arguments...]" >&2
  exit 2
fi
runner_arg=$1
want=$2
attempt=$3
shift 3
if [[ -e "$attempt" ]]; then
  echo "attempt directory already exists: $attempt" >&2
  exit 1
fi
mkdir -p "$attempt/evidence"
attempt=$(cd "$attempt" && pwd)

# checks.json for an attempt that never started the runner, with this script's one-line reason.
refuse() {
  printf '{"finished": true, "runnerExit": null, "refused": "%s"}\n' "$1" > "$attempt/checks.json"
  echo "$1" >&2
  exit 1
}

missing=()
for tool in git ss jq curl awk; do
  command -v "$tool" > /dev/null || missing+=("$tool")
done
if ((${#missing[@]})); then
  printf '{"finished": true, "runnerExit": null, "missingTools": ["%s"]}\n' "$(printf '%s", "' "${missing[@]}" | sed 's/", "$//')" > "$attempt/checks.json"
  echo "missing on the runner: ${missing[*]}" >&2
  exit 1
fi

runner=$(cd "$runner_arg" && pwd) || refuse "the runner checkout is missing"
got=$(git -C "$runner" rev-parse HEAD 2> /dev/null || true)
[[ "$got" == "$want" ]] || refuse "the runner checkout is not at the pinned commit"
[[ -z "$(git -C "$runner" status --porcelain)" ]] || refuse "the runner checkout has local changes"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# GitHub tells a job its image and architecture, not where the runner is. Azure's instance metadata
# names the datacenter region when it answers; it is recorded as that, and the workflow cannot pick it.
location=$(curl -s --max-time 2 -H Metadata:true \
  "http://169.254.169.254/metadata/instance/compute/location?api-version=2021-02-01&format=text" 2> /dev/null || true)
region="GitHub-hosted runner, ${ImageOS:-unknown image} ${ImageVersion:-} ${RUNNER_ARCH:-}; the workflow does not choose the location and GitHub does not report it to the job"
if [[ "$location" =~ ^[a-z0-9]+$ ]]; then
  region="$region; Azure instance metadata reports $location"
fi
echo "region: $region"

echo '{"finished": false}' > "$attempt/checks.json"
date -u +%Y-%m-%dT%H:%M:%SZ > "$attempt/started-at"
ss -Hltn 2> /dev/null | awk '{print $4}' | sort -u > "$work/before" || true
(
  cd "$runner"
  LIVE_REGION=$region ROUTING_PROOF_DIR="$attempt/evidence" exec scripts/trial/live.sh "$@"
) > "$attempt/runner.log" 2>&1 &
pid=$!

stopped_by=""
stop() {
  stopped_by=${stopped_by:-$1}
  kill -TERM "$pid" 2> /dev/null || true
}
trap 'stop TERM' TERM
trap 'stop INT' INT

samples=0
touch "$work/samples"
while kill -0 "$pid" 2> /dev/null; do
  if ss -Hltnp >> "$work/samples" 2> /dev/null; then samples=$((samples + 1)); fi
  sleep 0.2
done
code=0
while :; do
  code=0
  wait "$pid" || code=$?
  kill -0 "$pid" 2> /dev/null || break
done
date -u +%Y-%m-%dT%H:%M:%SZ > "$attempt/finished-at"

# Listeners that appeared during the run, as address class and process name when ss can see it.
awk 'NR == FNR { seen[$1] = 1; next } !($4 in seen) {
  name = "?"
  if (match($0, /users:\(\("[^"]+"/)) name = substr($0, RSTART + 9, RLENGTH - 10)
  print $4, name
}' "$work/before" "$work/samples" | sort -u |
  awk '{
    class = ($1 ~ /^(127\.[0-9]+\.[0-9]+\.[0-9]+|\[::1\]|\[::ffff:127\.[0-9]+\.[0-9]+\.[0-9]+\]):[0-9]+$/) ? "loopback" : "non-loopback"
    print class, $2
  }' > "$work/new"
exposed=$(grep -c '^non-loopback ' "$work/new" || true)

jq -n --argjson exit "$code" --argjson exposed "$exposed" --argjson samples "$samples" \
  --arg stopped "$stopped_by" --rawfile new "$work/new" '{
  finished: true,
  runnerExit: $exit,
  stoppedBy: (if $stopped == "" then null else $stopped end),
  samples: $samples,
  loopbackOnly: ($samples > 0 and $exposed == 0),
  listeners: [$new | split("\n")[] | select(length > 0) | split(" ") | {class: .[0], process: .[1]}]
}' > "$attempt/checks.json"

processes=$(awk '{print $2}' "$work/new" | sort -u | tr '\n' ' ')
echo "runner exit $code${stopped_by:+ after SIG$stopped_by}; $samples listener samples; new listeners: $(grep -c '^loopback ' "$work/new" || true) loopback, $exposed non-loopback, from ${processes:-none}"
