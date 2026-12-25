#!/usr/bin/env bash
# Checks store.sh against a local bare repository: only allow-listed files are stored, provider error
# text never is, each acceptance rule refuses on its own, the first accepted attempt for a day wins,
# a refused attempt is staged and stored with only run.json and checks.json, a staged attempt holding
# any other file is refused, history only gains files, and a push over a moved branch is retried
# once and never forced.
# Usage: store.test.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
store="$here/store.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
bare=$work/data.git
remote="file://$bare"
branch=data
sha=0123456789abcdef0123456789abcdef01234567
secret=node7.provider.example
git init -q --bare "$bare"

fail() { echo "not ok: $1" >&2; exit 1; }
ok() { echo "ok: $1"; }

# A clean attempt as run.sh leaves it: a valid live daily run, with provider text naming $secret in
# every field that can carry it, and files that must never be stored. AT overrides startedAt.
attempt() {
  local dir=$work/attempt-$1 kind=${2:-live} scope=${3:-daily} now at run d
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  at=${AT:-${now%Z}.123Z}
  run="$(sed -E 's/[-:]//g; s/\.[0-9]+Z$/Z/' <<< "$at")-daily"
  d=$dir/evidence/$run
  mkdir -p "$d/frozen" "$d/logs" "$d/lasso-data"
  echo "$now" > "$dir/started-at"
  echo "$now" > "$dir/finished-at"
  echo "runner output naming $secret" > "$dir/runner.log"
  echo '{"finished": true, "runnerExit": 0, "stoppedBy": null, "samples": 5, "loopbackOnly": true, "listeners": [{"class": "loopback", "process": "node"}]}' > "$dir/checks.json"
  local reason="eth_chainId: -32603 upstream at $secret refused"
  jq -n --arg kind "$kind" --arg scope "$scope" --arg sha "$sha" --arg at "$at" --arg reason "$reason" '{
    schema: 1, kind: $kind, scope: $scope, gitSha: $sha, startedAt: $at, finishedAt: $at,
    upstreams: [{slug: "a", eligible: false, reason: $reason}, {slug: "b", eligible: true}],
    workloads: [{id: "w", verdict: "inconclusive", reason: "upstream a was not eligible: \($reason). Useful: 1/1"}]
  }' > "$d/summary.json"
  jq -n --arg reason "$reason" '{upstreams: [{slug: "a", eligible: false, reason: $reason}, {slug: "b", eligible: true}], stopReason: null}' > "$d/provenance.json"
  echo '[]' > "$d/frozen/workloads.json"
  echo '{}' > "$d/frozen/plan.json"
  printf '%s  workloads.json\n%s  plan.json\n' aaaa bbbb > "$d/frozen/SHA256SUMS"
  echo "unlisted" > "$d/frozen/unlisted.yml"
  echo "{\"t\": 1.5, \"tag\": \"lasso\", \"rpcError\": {\"code\": -32000, \"message\": \"header not found at $secret\"}}" > "$d/calls.ndjson"
  echo "{\"t\": 1.6, \"tag\": \"lasso\", \"status\": 200, \"replyError\": \"write failed near $secret\"}" >> "$d/calls.ndjson"
  echo "{\"t\": 1.7, \"tag\": \"lasso\", \"cancelled\": true, \"error\": \"proxy closed\"}" >> "$d/calls.ndjson"
  echo "{\"round\": 1, \"requests\": [{\"error\": \"rpc -32000: header not found at $secret\"}, {\"error\": null}]}" > "$d/requests.ndjson"
  echo "{\"key\": \"k\", \"agreed\": false, \"answers\": [\"0xab\", {\"error\": \"eth_call: -32000 reverted at $secret\"}]}" > "$d/references.ndjson"
  echo '{"round": 1, "outcome": "useful"}' > "$d/outcomes.ndjson"
  jq -nc --arg body "{\"error\": {\"code\": 429, \"message\": \"slow down, $secret\"}}" '{t: 2, status: 429, headers: {"retry-after": "1"}, body: $body}' > "$d/throttles.ndjson"
  for f in warmup.ndjson extra.txt future.ndjson erl_crash.dump logs/lasso.log lasso-data/state; do echo "$secret" > "$d/$f"; done
  echo "$dir"
}
# The attempt's run directory.
rundir() { echo "$1"/evidence/*/; }
record() {
  local code=0
  GITHUB_RUN_ID=$1 GITHUB_RUN_ATTEMPT=0 "$store" record "$2" "$remote" "$branch" "$sha" > "$work/out" 2>&1 || code=$?
  echo "$code"
}
tree() { git --git-dir="$bare" ls-tree -r --name-only "$branch"; }
show() { git --git-dir="$bare" show "$branch:$1"; }
# The files a refused attempt stored, relative to attempts/<id>/.
attempt_files() { tree | sed -n "s#^attempts/[^/]*-run$1-0/##p" | sort | tr '\n' ' '; }
# Records attempt $2 as run $1 and expects a refusal with a reason matching $3 and only run.json and
# checks.json stored.
refused() {
  local code
  code=$(record "$1" "$2")
  [[ $code == 3 ]] || fail "$4: expected a refusal, got exit $code: $(cat "$work/out")"
  grep -q -- "$3" "$work/out" || fail "$4: the reason does not say \"$3\": $(cat "$work/out")"
  [[ $(attempt_files "$1") == "checks.json run.json " || ( $(attempt_files "$1") == "run.json " && ! -f "$2/checks.json" ) ]] ||
    fail "$4: stored more than run.json and checks.json: $(attempt_files "$1")"
  ok "$4"
}
day=$(date -u +%F)

code=0; "$store" taken "$remote" "$branch" "$day" || code=$?
[[ $code == 1 ]] || fail "a missing branch did not report the day free (exit $code)"
code=0; "$store" taken "file://$work/nowhere.git" "$branch" "$day" 2> /dev/null || code=$?
[[ $code == 4 ]] || fail "an unreadable remote did not report an error (exit $code)"
ok "taken: a missing branch leaves the day free and an unreadable remote is an error"

refused 1 "$(attempt 1 mock mock)" 'summary kind is "mock"' "a mock attempt is refused"
tree | grep -qx README.md || fail "the new branch has no README"

a=$(attempt 2); jq '.runnerExit = 1' "$a/checks.json" > "$work/c" && mv "$work/c" "$a/checks.json"
refused 2 "$a" "the runner exited 1" "a runner that exited 1 is refused"
mkdir "$work/attempt-3"
refused 3 "$work/attempt-3" "run.sh did not run" "an attempt where run.sh never ran is refused"
mkdir "$work/attempt-4"; echo failure > "$work/attempt-4/compare-result"
refused 4 "$work/attempt-4" "the compare job ended as failure" "an attempt lost with its compare job is refused"
a=$(attempt 5); echo '{"finished": false}' > "$a/checks.json"
refused 5 "$a" "run.sh was stopped before it recorded" "an attempt whose run.sh was killed is refused"
a=$(attempt 6); jq '.runnerExit = 143 | .stoppedBy = "TERM"' "$a/checks.json" > "$work/c" && mv "$work/c" "$a/checks.json"
refused 6 "$a" "stopped by SIGTERM" "a run stopped by a timeout is refused"
a=$(attempt 7); echo '{"finished": true, "runnerExit": null, "missingTools": ["ss"]}' > "$a/checks.json"
refused 7 "$a" "missing on the runner: ss" "a runner without ss is refused"
a=$(attempt 8); jq '.samples = 0' "$a/checks.json" > "$work/c" && mv "$work/c" "$a/checks.json"
refused 8 "$a" "ss took no listener sample" "a run with no ss sample is refused"
a=$(attempt 9); jq '.loopbackOnly = false' "$a/checks.json" > "$work/c" && mv "$work/c" "$a/checks.json"
refused 9 "$a" "a listener was not on loopback" "a listener beyond loopback is refused"
a=$(attempt 10); mkdir -p "$(rundir "$a")release/lasso"
refused 10 "$a" "cleanup did not finish" "a run that left release/ is refused"
a=$(attempt 11); jq --arg s 1111111111111111111111111111111111111111 '.gitSha = $s' "$(rundir "$a")summary.json" > "$work/s" && mv "$work/s" "$(rundir "$a")summary.json"
refused 11 "$a" "not the pinned runner commit" "a summary from another commit is refused"
a=$(AT=2001-01-01T00:00:00.000Z attempt 12)
refused 12 "$a" "summary times fall outside this attempt" "a summary started outside the attempt is refused"
a=$(attempt 13); mv "$(rundir "$a")" "$a/evidence/other-daily"
refused 13 "$a" "not named after the summary startedAt" "a misnamed run directory is refused"
a=$(attempt 14); cp -R "$(rundir "$a")" "$a/evidence/second-daily"
refused 14 "$a" "2 run directories with a summary.json" "two summaries are refused"
a=$(attempt 15); jq '.pad = ("x" * 530000)' "$(rundir "$a")summary.json" > "$work/s" && mv "$work/s" "$(rundir "$a")summary.json"
refused 15 "$a" "over 512 KiB" "a summary over 512 KiB is refused"
a=$(attempt 16); rm "$(rundir "$a")calls.ndjson"
refused 16 "$a" "the evidence lacks calls.ndjson" "evidence a rescore needs is required"
tree | grep -q '^days/' && fail "a refused attempt became a day"

a=$(attempt 20)
[[ $(record 20 "$a") == 0 ]] || fail "a valid live daily attempt was refused: $(cat "$work/out")"
run=$(basename "$(rundir "$a")")
want="days/$day.json
days/evidence/$run/calls.ndjson
days/evidence/$run/checks.json
days/evidence/$run/frozen/SHA256SUMS
days/evidence/$run/frozen/plan.json
days/evidence/$run/frozen/workloads.json
days/evidence/$run/outcomes.ndjson
days/evidence/$run/provenance.json
days/evidence/$run/references.ndjson
days/evidence/$run/requests.ndjson
days/evidence/$run/run.json
days/evidence/$run/throttles.ndjson"
[[ $(tree | grep '^days/' | sort) == "$want" ]] || fail "the accepted day stored other files than the allow-list: $(tree | grep '^days/')"
[[ $(show "days/evidence/$run/run.json" | jq -r .outcome) == accepted ]] || fail "run.json does not say accepted"
"$store" taken "$remote" "$branch" "$day" || fail "the stored day is reported free"
ok "an accepted day stores exactly the allow-listed files"

[[ -z $(git --git-dir="$bare" grep -l "$secret" "$branch" || true) ]] || fail "provider text reached the branch: $(git --git-dir="$bare" grep -l "$secret" "$branch")"
show "days/evidence/$run/calls.ndjson" | jq -se '.[0].rpcError == {code: -32000, category: "server_error"}' > /dev/null || fail "calls.ndjson rpcError is not code and category"
show "days/evidence/$run/calls.ndjson" | jq -se '.[1].replyError == "error text withheld (other)" and .[2].error == "proxy closed"' > /dev/null ||
  fail "calls.ndjson replyError is not redacted, or the runner's own close reason was not kept"
show "days/evidence/$run/requests.ndjson" | jq -e '.requests == [{error: "rpc -32000 (server_error)"}, {error: null}]' > /dev/null || fail "requests.ndjson errors are not code and category"
show "days/evidence/$run/throttles.ndjson" | jq -e '.body == {code: 429, category: "rate_limited"}' > /dev/null || fail "throttles.ndjson body is not code and category"
reason=$(show "days/evidence/$run/provenance.json" | jq -r '.upstreams[0].reason')
[[ $reason == "eth_chainId: -32603 (internal_error)" ]] || fail "the eligibility reason was not redacted: $reason"
show "days/$day.json" | jq -e --arg r "$reason" '.upstreams[0].reason == $r and .workloads[0].reason == "upstream a was not eligible: \($r). Useful: 1/1"' > /dev/null ||
  fail "the summary's reasons were not rewritten like provenance"
ok "provider error text is replaced by code and category everywhere, consistently"

before=$(git --git-dir="$bare" rev-parse "$branch:days")
refused 21 "$(attempt 21)" "days/$day.json was already stored" "a later attempt for a stored day is refused"
[[ $(git --git-dir="$bare" rev-parse "$branch:days") == "$before" ]] || fail "the stored day changed"

a=$(attempt 40); jq '.loopbackOnly = false | .listeners += [{class: "non-loopback", process: "node"}]' "$a/checks.json" > "$work/c" && mv "$work/c" "$a/checks.json"
"$store" stage "$a" "$work/staged-40" "$sha"
[[ $(cd "$work/staged-40" && find . ! -type d | sort | tr '\n' ' ') == "./checks.json ./finished-at ./staged.json ./started-at " ]] ||
  fail "a refused attempt staged more than its checks and times: $(cd "$work/staged-40" && find . ! -type d)"
jq -e '.refused == "a listener was not on loopback"' "$work/staged-40/staged.json" > /dev/null || fail "staged.json does not carry the refusal: $(cat "$work/staged-40/staged.json")"
"$store" stage "$(attempt 41)" "$work/staged-41" "$sha"
[[ -f $(rundir "$work/staged-41")summary.json ]] || fail "an attempt that would be accepted was staged without its evidence"
ok "stage keeps evidence only for an attempt that would be accepted"

echo "$secret" > "$(rundir "$work/staged-41")extra.txt"
refused 41 "$work/staged-41" "files outside the allow-list" "a staged attempt with a file outside the allow-list is refused"
[[ -z $(git --git-dir="$bare" grep -l "$secret" "$branch" || true) ]] || fail "the planted file reached the branch"

[[ -z $(git --git-dir="$bare" log --format= --name-status --no-renames "$branch" | grep -v '^A') ]] || fail "a commit changed or removed a file"
ok "every commit only adds files"

# Someone else moves the branch between store.sh's clone and its push: a git wrapper first in PATH
# adds a commit to the remote just before each push. Once, the store retries and lands on top of it;
# every time, it fails. Either way the other commit stays.
real_git=$(command -v git)
race() {
  mkdir -p "$work/racebin"
  cat > "$work/racebin/git" <<EOF
#!/bin/sh
for arg; do
  [ "\$arg" = push ] || continue
  [ -e "$work/moved-once" ] && [ $1 = once ] && break
  touch "$work/moved-once"
  new=\$("$real_git" -c user.name=other -c user.email=other@example.invalid --git-dir="$bare" \\
    commit-tree -p $branch -m other "$branch^{tree}") || exit 99
  "$real_git" --git-dir="$bare" update-ref refs/heads/$branch "\$new" || exit 99
  echo "\$new" > "$work/moved"
  break
done
exec "$real_git" "\$@"
EOF
  chmod +x "$work/racebin/git"
}
race once
code=0
PATH="$work/racebin:$PATH" GITHUB_RUN_ID=30 GITHUB_RUN_ATTEMPT=0 "$store" record "$(attempt 30 mock mock)" "$remote" "$branch" "$sha" > "$work/out" 2>&1 || code=$?
[[ $code == 3 ]] || fail "a store raced once did not succeed on its retry (exit $code): $(cat "$work/out")"
grep -q "retrying once" "$work/out" || fail "the raced store did not retry"
git --git-dir="$bare" merge-base --is-ancestor "$(cat "$work/moved")" "$branch" || fail "the retry overwrote the other commit"
ok "a store raced once retries from a fresh clone and keeps the other commit"

rm -f "$work/moved-once"
race always
code=0
PATH="$work/racebin:$PATH" GITHUB_RUN_ID=31 GITHUB_RUN_ATTEMPT=0 "$store" record "$(attempt 31 mock mock)" "$remote" "$branch" "$sha" > "$work/out" 2>&1 || code=$?
[[ $code == 1 ]] || fail "a store raced twice did not fail (exit $code): $(cat "$work/out")"
grep -q "nothing was overwritten" "$work/out" || fail "the failed store does not say so"
[[ $(git --git-dir="$bare" rev-parse "$branch") == "$(cat "$work/moved")" ]] || fail "the moved branch was overwritten"
ok "a store raced twice fails without overwriting the branch"
