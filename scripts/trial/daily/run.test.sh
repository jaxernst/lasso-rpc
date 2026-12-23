#!/usr/bin/env bash
# Checks run.sh with a stand-in runner, started by the daily workflow's own run step line in a bash
# shell the way Actions starts a step. A signal sent to that step shell, as Actions sends on a step
# timeout or cancellation, reaches the runner; run.sh waits for its cleanup through a second signal
# and records the first. store.sh then keeps only run.json and checks.json for that attempt, none of
# the raw evidence the runner left. Needs ss, so it runs on Linux.
# Usage: run.test.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
work=$(mktemp -d)
shell=""
trap 'if [[ -n "$shell" ]]; then kill -KILL -- "-$shell" 2> /dev/null || true; fi; rm -rf "$work"' EXIT

fail() { echo "not ok: $1" >&2; exit 1; }
ok() { echo "ok: $1"; }

# A runner that records its arguments and leaves raw evidence, then waits; on SIGTERM it takes a
# second to clean up.
step=$work/step
runner=$step/runner
mkdir -p "$runner/scripts/trial" "$work/tmp"
ln -s "$repo" "$step/ci"
cat > "$runner/scripts/trial/live.sh" <<'RUNNER'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$ROUTING_PROOF_DIR/../args"
mkdir -p "$ROUTING_PROOF_DIR/20990101T000000Z-daily/release" "$ROUTING_PROOF_DIR/20990101T000000Z-daily/logs"
echo '{"rpcError": {"message": "raw upstream text"}}' > "$ROUTING_PROOF_DIR/20990101T000000Z-daily/calls.ndjson"
echo "raw router log" > "$ROUTING_PROOF_DIR/20990101T000000Z-daily/logs/lasso.log"
trap 'sleep 1; echo cleaned >> "$ROUTING_PROOF_DIR/../cleaned"; exit 143' TERM
touch "$ROUTING_PROOF_DIR/../started"
while :; do sleep 0.1; done
RUNNER
chmod +x "$runner/scripts/trial/live.sh"
git -C "$runner" init -q
git -C "$runner" add -A
git -C "$runner" -c user.name=t -c user.email=t@t commit -q -m runner
sha=$(git -C "$runner" rev-parse HEAD)

line=$(sed -n 's/^ *run: \(.*daily\/run\.sh .*\)$/\1/p' "$repo/.github/workflows/daily-comparison.yml")
[[ -n "$line" ]] || fail "the daily workflow has no one-line run.sh step"
echo "$line" > "$work/step.sh"

# Job control gives the step shell its own process group and keeps SIGINT deliverable to it, as it
# is when Actions starts a step.
attempt=$work/tmp/attempt
set -m
(cd "$step" && RUNNER_SHA=$sha RUNNER_TEMP=$work/tmp exec bash -e "$work/step.sh") > "$work/run.out" 2>&1 &
shell=$!
set +m
for _ in $(seq 100); do [[ -e "$attempt/started" ]] && break; sleep 0.1; done
[[ -e "$attempt/started" ]] || fail "the stand-in runner never started: $(cat "$work/run.out")"
[[ $(cat "$attempt/args") == $'--chain\nethereum' ]] || fail "the runner got other arguments than the step gave run.sh after its own: $(cat "$attempt/args")"

kill -INT "$shell"
sleep 0.3
kill -TERM "$shell" 2> /dev/null || true
for _ in $(seq 100); do kill -0 "$shell" 2> /dev/null || break; sleep 0.1; done
kill -0 "$shell" 2> /dev/null && fail "the step's signals did not reach run.sh and the runner"
wait "$shell" || true
[[ -e "$attempt/cleaned" ]] || fail "the runner did not get SIGTERM or run.sh did not wait for its cleanup"
jq -e '.finished == true and .stoppedBy == "INT" and .runnerExit == 143' "$attempt/checks.json" > /dev/null ||
  fail "checks.json does not record the stop: $(cat "$attempt/checks.json")"
ok "signals sent to the workflow step's shell reach the runner, and run.sh waits for its cleanup and records the stop"

git init -q --bare "$work/data.git"
code=0
GITHUB_RUN_ID=1 GITHUB_RUN_ATTEMPT=0 "$here/store.sh" record "$attempt" "file://$work/data.git" data "$sha" > "$work/store.out" 2>&1 || code=$?
[[ $code == 3 ]] || fail "the stopped attempt was not refused (exit $code): $(cat "$work/store.out")"
grep -q "stopped by SIGINT" "$work/store.out" || fail "the refusal does not name the stop: $(cat "$work/store.out")"
files=$(git --git-dir="$work/data.git" ls-tree -r --name-only data | grep -v '^README.md$' | sed 's#^attempts/[^/]*/##' | sort | tr '\n' ' ')
[[ $files == "checks.json run.json " ]] || fail "the stopped attempt stored more than run.json and checks.json: $files"
ok "a stopped attempt stores only run.json and checks.json"
