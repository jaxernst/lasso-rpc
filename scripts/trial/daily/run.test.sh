#!/usr/bin/env bash
# Checks run.sh with a stand-in runner: SIGTERM reaches the runner, run.sh waits for its cleanup and
# records the stop, and store.sh then keeps only run.json and checks.json for that attempt, none of
# the raw evidence the runner left. Needs ss, so it runs on Linux.
# Usage: run.test.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() { echo "not ok: $1" >&2; exit 1; }
ok() { echo "ok: $1"; }

# A runner that records its arguments and leaves raw evidence, then waits; on SIGTERM it takes a
# second to clean up.
runner=$work/runner
mkdir -p "$runner/scripts/trial"
cat > "$runner/scripts/trial/live.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$ROUTING_PROOF_DIR/../args"
mkdir -p "$ROUTING_PROOF_DIR/20990101T000000Z-daily/release" "$ROUTING_PROOF_DIR/20990101T000000Z-daily/logs"
echo '{"rpcError": {"message": "raw upstream text"}}' > "$ROUTING_PROOF_DIR/20990101T000000Z-daily/calls.ndjson"
echo "raw router log" > "$ROUTING_PROOF_DIR/20990101T000000Z-daily/logs/lasso.log"
trap 'sleep 1; echo cleaned > "$ROUTING_PROOF_DIR/../cleaned"; exit 143' TERM
touch "$ROUTING_PROOF_DIR/../started"
while :; do sleep 0.1; done
EOF
chmod +x "$runner/scripts/trial/live.sh"
git -C "$runner" init -q
git -C "$runner" add -A
git -C "$runner" -c user.name=t -c user.email=t@t commit -q -m runner
sha=$(git -C "$runner" rev-parse HEAD)

attempt=$work/attempt
"$here/run.sh" "$runner" "$sha" "$attempt" --chain "two words" > "$work/run.out" 2>&1 &
pid=$!
for _ in $(seq 100); do [[ -e "$attempt/started" ]] && break; sleep 0.1; done
[[ -e "$attempt/started" ]] || fail "the stand-in runner never started: $(cat "$work/run.out")"
[[ $(cat "$attempt/args") == $'--chain\ntwo words' ]] || fail "the runner got other arguments than run.sh was given after its own: $(cat "$attempt/args")"
kill -TERM "$pid"
code=0
wait "$pid" || code=$?
[[ -e "$attempt/cleaned" ]] || fail "the runner did not get SIGTERM or run.sh did not wait for its cleanup"
jq -e '.finished == true and .stoppedBy == "TERM" and .runnerExit == 143' "$attempt/checks.json" > /dev/null ||
  fail "checks.json does not record the stop: $(cat "$attempt/checks.json")"
ok "SIGTERM reaches the runner, run.sh waits for its cleanup and records the stop"

git init -q --bare "$work/data.git"
code=0
GITHUB_RUN_ID=1 GITHUB_RUN_ATTEMPT=0 "$here/store.sh" record "$attempt" "file://$work/data.git" data "$sha" > "$work/store.out" 2>&1 || code=$?
[[ $code == 3 ]] || fail "the stopped attempt was not refused (exit $code): $(cat "$work/store.out")"
grep -q "stopped by SIGTERM" "$work/store.out" || fail "the refusal does not name the stop: $(cat "$work/store.out")"
files=$(git --git-dir="$work/data.git" ls-tree -r --name-only data | grep -v '^README.md$' | sed 's#^attempts/[^/]*/##' | sort | tr '\n' ' ')
[[ $files == "checks.json run.json " ]] || fail "the stopped attempt stored more than run.json and checks.json: $files"
ok "a stopped attempt stores only run.json and checks.json"
