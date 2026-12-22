#!/usr/bin/env bash
# Checks store.sh against a local bare repository: the branch is created on first use, the first
# accepted attempt for a day wins, later ones and failed ones are kept as attempts, the day is never
# changed, and history only ever gains files.
# Usage: store.test.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
store="$here/store.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
remote="file://$work/data.git"
branch=data
sha=0123456789abcdef0123456789abcdef01234567
git init -q --bare "$work/data.git"

fail() { echo "not ok: $1" >&2; exit 1; }
ok() { echo "ok: $1"; }

# An attempt as run.sh leaves it, with a summary of the given kind and scope started now.
attempt() {
  local dir=$work/attempt-$1 kind=$2 scope=$3 exit=${4:-0} now
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  mkdir -p "$dir/evidence/run"
  echo "$now" > "$dir/started-at"
  echo "$now" > "$dir/finished-at"
  echo "runner output" > "$dir/runner.log"
  jq -n --argjson exit "$exit" '{runnerExit: $exit, loopbackOnly: true, listeners: []}' > "$dir/checks.json"
  jq -n --arg kind "$kind" --arg scope "$scope" --arg sha "$sha" --arg at "${now%Z}.123Z" \
    '{schema: 1, kind: $kind, scope: $scope, gitSha: $sha, startedAt: $at, finishedAt: $at}' > "$dir/evidence/run/summary.json"
  echo "$dir"
}
record() {
  local code=0
  GITHUB_RUN_ID=$1 GITHUB_RUN_ATTEMPT=0 "$store" record "$2" "$remote" "$branch" "$sha" > "$work/out" 2>&1 || code=$?
  echo "$code"
}
tree() { git --git-dir="$work/data.git" ls-tree -r --name-only "$branch"; }
day=$(date -u +%F)

"$store" taken "$remote" "$branch" "$day" && fail "a missing branch reports the day as taken"
ok "a missing branch leaves the day free"

[[ $(record 1 "$(attempt 1 mock mock)") == 3 ]] || fail "a mock attempt was not refused: $(cat "$work/out")"
tree | grep -qx README.md || fail "the new branch has no README"
tree | grep -q '^attempts/.*-run1-0/evidence/run/summary.json$' || fail "the refused attempt kept no evidence"
tree | grep -q '^days/' && fail "a mock attempt became a day"
ok "the first attempt creates the branch and a refused attempt is kept"

[[ $(record 2 "$(attempt 2 live daily 1)") == 3 ]] || fail "a failed runner was accepted"
grep -q "the runner exited 1" "$work/out" || fail "the failed runner's reason is missing"
ok "a failed runner is kept as a refused attempt"

[[ $(record 3 "$(attempt 3 live daily)") == 0 ]] || fail "a live daily attempt was refused: $(cat "$work/out")"
tree | grep -qx "days/$day/summary.json" || fail "the accepted day has no summary"
tree | grep -qx "days/$day/evidence/run/summary.json" || fail "the accepted day has no evidence"
[[ $(git --git-dir="$work/data.git" show "$branch:days/$day/run.json" | jq -r .outcome) == accepted ]] || fail "run.json does not say accepted"
"$store" taken "$remote" "$branch" "$day" || fail "the stored day is reported free"
ok "the first live daily attempt becomes its day"

before=$(git --git-dir="$work/data.git" rev-parse "$branch:days/$day")
[[ $(record 4 "$(attempt 4 live daily)") == 3 ]] || fail "a second attempt for the day was accepted"
grep -q "was already stored" "$work/out" || fail "the second attempt does not say the day was stored"
[[ $(git --git-dir="$work/data.git" rev-parse "$branch:days/$day") == "$before" ]] || fail "the stored day changed"
tree | grep -q '^attempts/.*-run4-0/run.json$' || fail "the second attempt was not kept"
ok "a later attempt for a stored day is kept apart and the day is unchanged"

[[ -z $(git --git-dir="$work/data.git" log --format= --name-status --no-renames "$branch" | grep -v '^A') ]] || fail "a commit changed or removed a file"
[[ $(git --git-dir="$work/data.git" rev-list --count "$branch") == 4 ]] || fail "expected four commits"
ok "every commit only adds files"

# Someone else moves the branch between store.sh's clone and its push: a post-checkout hook in
# the clone's template moves it. A force push would overwrite the move; the push must fail instead.
git clone -q "$remote" "$work/other" 2>/dev/null
git -C "$work/other" -c user.name=t -c user.email=t@t commit -q --allow-empty -m other
moved=$(git -C "$work/other" rev-parse HEAD)
git -C "$work/other" push -q origin "HEAD:refs/heads/elsewhere"
mkdir -p "$work/template/hooks"
printf '#!/bin/sh\ngit --git-dir="%s" update-ref refs/heads/%s %s\n' "$work/data.git" "$branch" "$moved" > "$work/template/hooks/post-checkout"
chmod +x "$work/template/hooks/post-checkout"
code=0
GIT_TEMPLATE_DIR=$work/template GITHUB_RUN_ID=5 GITHUB_RUN_ATTEMPT=0 "$store" record "$(attempt 5 mock mock)" "$remote" "$branch" "$sha" > "$work/out" 2>&1 || code=$?
[[ $code == 1 ]] || fail "a push over a moved branch did not fail (exit $code): $(cat "$work/out")"
grep -q "nothing was overwritten" "$work/out" || fail "the refused push does not say so"
[[ $(git --git-dir="$work/data.git" rev-parse "$branch") == "$moved" ]] || fail "the moved branch was overwritten"
ok "a push over a moved branch fails without overwriting it"
