#!/usr/bin/env bash
# Keeps the daily comparison on a public data branch. Only files on a fixed list are ever stored.
# The first accepted live summary for a UTC day becomes days/<day>.json, and its run's evidence goes
# to days/evidence/<run>/: provenance.json, frozen/ (the files its SHA256SUMS names), calls.ndjson,
# requests.ndjson, references.ndjson, outcomes.ndjson, throttles.ndjson, and this script's run.json
# and checks.json. Error text from upstreams, routers and transports is replaced by a code and a
# category (redact.jq). Every other attempt, failed or refused, stores only run.json and checks.json
# under attempts/<id>/, with a one-line reason this script wrote. A commit only adds files, and the
# push never forces: if the branch moved, the store is retried once from a fresh clone and otherwise
# fails without overwriting anything.
#
# Usage:
#   store.sh taken REMOTE BRANCH DAY
#     Exits 0 when DAY is already stored, 1 when it is free, 4 when the branch cannot be read.
#   store.sh stage ATTEMPT_DIR STAGED_DIR RUNNER_SHA
#     Judges a run.sh attempt and copies what would be stored to STAGED_DIR: its checks and times,
#     and its allow-listed evidence, redacted, only when it would be accepted. A refused attempt's
#     one-line reason goes to STAGED_DIR/staged.json.
#   store.sh redact ATTEMPT_DIR OUT_DIR
#     Copies the allow-listed evidence of a clean run, redacted, whatever its verdict. The mock check
#     uses it to rescore exactly what an accepted day would store.
#   store.sh record ATTEMPT_DIR REMOTE BRANCH RUNNER_SHA
#     Stores an attempt, staging it first unless it is already staged. A staged directory holding
#     any file outside the allow-list is refused. Exits 0 when it became its day, 3 when it was
#     stored as a refused attempt, 1 when nothing could be stored.
set -euo pipefail
shopt -s nullglob

here=$(cd "$(dirname "$0")" && pwd)
usage() { sed -n '/^# Usage:/,/^set -euo/p' "$0" | sed '$d' >&2; exit 2; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

RUN_FILES=(calls requests references outcomes throttles)

# A clone of BRANCH that holds no file contents and checks out only the top level, or a new orphan
# BRANCH when the remote has none. Returns 4 when the remote cannot be read.
clone() {
  local remote=$1 branch=$2 dir=$3 found=0
  rm -rf "$dir"
  git ls-remote --exit-code --heads "$remote" "$branch" > /dev/null || found=$?
  if ((found == 0)); then
    git clone -q --depth 1 --filter=blob:none --sparse --branch "$branch" "$remote" "$dir" || return 4
  elif ((found == 2)); then
    git init -q "$dir" || return 4
    git -C "$dir" checkout -q --orphan "$branch" || return 4
    git -C "$dir" remote add origin "$remote" || return 4
    write_readme > "$dir/README.md"
    git -C "$dir" add README.md || return 4
  else
    return 4
  fi
}

write_readme() {
  cat <<'EOF'
# Daily comparison data

Written by `.github/workflows/daily-comparison.yml` on the default branch. Each day it runs
`scripts/trial/live.sh` from one pinned runner commit on a GitHub-hosted runner. Only the files
below are stored; runner logs, router logs and data directories never are.

- `days/<YYYY-MM-DD>.json`: the first accepted run of that UTC day, the runner's `summary.json`.
- `days/evidence/<run>/`: that run's evidence, where `<run>` is the summary's `startedAt` without
  separators or milliseconds plus `-daily` (`2026-12-23T05:37:12.345Z` gives
  `20261223T053712Z-daily`): `provenance.json`, `frozen/`, `calls.ndjson`, `requests.ndjson`,
  `references.ndjson`, `outcomes.ndjson`, `throttles.ndjson`, and `run.json` and `checks.json`
  (the workflow run, runner commit and image, and the checks applied).
- `attempts/<id>/`: every other attempt, failed or refused, with only `run.json` (its `reason`)
  and `checks.json`.

Error text from upstreams, routers and transports is replaced by its JSON-RPC code and a category,
in the summary and in the evidence alike; scoring only needs whether a request failed.

A day is written once and never changed. A missing day means no attempt was accepted that day.
To check a day, check out the runner commit named in its `run.json`, copy `days/<day>.json` into
its evidence directory as `summary.json`, and run `node scripts/trial/live/rescore.mjs <that directory>`.
EOF
}

taken() {
  (($# == 3)) || usage
  local found=0
  git ls-remote --exit-code --heads "$1" "$2" > /dev/null || found=$?
  if ((found == 2)); then return 1; fi
  if ((found != 0)) || ! clone "$1" "$2" "$work/data"; then
    echo "could not read $2 from the remote" >&2
    exit 4
  fi
  [[ -n "$(git -C "$work/data" ls-tree HEAD "days/$3.json")" ]]
}

# Whether the runner exited cleanly: run.sh finished, the runner exited 0 and left no release/.
clean() {
  jq -e '.finished == true and .runnerExit == 0' "$1/checks.json" > /dev/null 2>&1 || return 1
  [[ -z "$(find "$1/evidence" -name release 2> /dev/null)" ]]
}

# Copies one run directory's allow-listed files, redacted. Returns 1 when one cannot be read.
stage_run() {
  local dir=$1 dest=$2 f name sources=()
  mkdir -p "$dest/frozen" || return 1
  if [[ -f "$dir/frozen/SHA256SUMS" ]]; then
    cp "$dir/frozen/SHA256SUMS" "$dest/frozen/SHA256SUMS" || return 1
    while read -r _ name; do
      if [[ "$name" =~ ^[A-Za-z0-9._-]+$ && -f "$dir/frozen/$name" ]]; then cp "$dir/frozen/$name" "$dest/frozen/$name" || return 1; fi
    done < "$dir/frozen/SHA256SUMS"
  fi
  for f in "${RUN_FILES[@]}"; do
    if [[ -f "$dir/$f.ndjson" ]]; then
      jq -c -L "$here" "include \"redact\"; redact_$f" "$dir/$f.ndjson" > "$dest/$f.ndjson" || return 1
    fi
  done
  for f in summary provenance; do
    if [[ -f "$dir/$f.json" ]]; then sources+=("$dir/$f.json"); fi
  done
  ((${#sources[@]})) || return 0
  jq -s -L "$here" 'include "redact"; map(reason_pairs) | add | unique' "${sources[@]}" > "$work/pairs.json" || return 1
  for f in summary provenance; do
    if [[ -f "$dir/$f.json" ]]; then
      jq -L "$here" --slurpfile pairs "$work/pairs.json" 'include "redact"; rewrite($pairs[0])' "$dir/$f.json" > "$dest/$f.json" || return 1
    fi
  done
}

# The allow-listed files of an attempt, redacted, and OUT/staged.json saying whether the runner exited
# cleanly and its evidence could be read. Evidence is copied only after a clean exit.
redact() {
  (($# == 2)) || usage
  local attempt=$1 out=$2 is_clean=false readable=true dir f
  mkdir -p "$out"
  for f in started-at finished-at checks.json compare-result; do
    if [[ -f "$attempt/$f" ]]; then cp "$attempt/$f" "$out/$f"; fi
  done
  if clean "$attempt"; then
    is_clean=true
    for dir in "$attempt"/evidence/*/; do
      if ! stage_run "$dir" "$out/evidence/$(basename "$dir")"; then
        readable=false
        rm -rf "$out/evidence"
        break
      fi
    done
  fi
  jq -n --argjson clean "$is_clean" --argjson readable "$readable" '{clean: $clean, readable: $readable}' > "$out/staged.json"
}

# The time in FILE, or now when it is missing.
stamp() { cat "$1" 2> /dev/null || date -u +%Y-%m-%dT%H:%M:%SZ; }

stage() {
  (($# == 3)) || usage
  local attempt=$1 out=$2 sha=$3 full=$work/full verdict f
  redact "$attempt" "$full"
  verdict=$(judge "$full" "$sha" "$(stamp "$full/started-at")" "$(stamp "$full/finished-at")" | jq -c .)
  mkdir -p "$out"
  for f in started-at finished-at checks.json compare-result; do
    if [[ -f "$full/$f" ]]; then cp "$full/$f" "$out/$f"; fi
  done
  if jq -e '.reason == null' <<< "$verdict" > /dev/null; then cp -R "$full/evidence" "$out/evidence"; fi
  jq --argjson v "$verdict" '. + {refused: $v.reason}' "$full/staged.json" > "$out/staged.json"
}

# Paths in a staged attempt that are not on the allow-list, one per line. Links count as outside.
outside() {
  local staged=$1 path files
  files=$(IFS='|'; echo "${RUN_FILES[*]}")
  (cd "$staged" && find . ! -type d) | sed 's#^\./##' | while IFS= read -r path; do
    if [[ -L "$staged/$path" || ! -f "$staged/$path" ]]; then echo "$path"; continue; fi
    case $path in
      started-at | finished-at | checks.json | compare-result | staged.json) continue ;;
    esac
    if [[ $path =~ ^evidence/[A-Za-z0-9._-]+/(summary\.json|provenance\.json|($files)\.ndjson|frozen/SHA256SUMS)$ ]]; then continue; fi
    if [[ $path =~ ^evidence/([A-Za-z0-9._-]+)/frozen/([A-Za-z0-9._-]+)$ ]] &&
      awk -v n="${BASH_REMATCH[2]}" '$2 == n { found = 1 } END { exit !found }' "$staged/evidence/${BASH_REMATCH[1]}/frozen/SHA256SUMS" 2> /dev/null; then
      continue
    fi
    echo "$path"
  done
}

# The one-line reason an attempt is refused (null when it is accepted), the day it claims and its run.
judge() {
  local staged=$1 sha=$2 started=$3 finished=$4
  local summaries=("$staged"/evidence/*/summary.json)
  local summary=/dev/null checks=/dev/null run="" bytes=0
  if ((${#summaries[@]} == 1)) && jq -e 'type == "object"' "${summaries[0]}" > /dev/null 2>&1; then
    summary=${summaries[0]}
    run=$(basename "$(dirname "$summary")")
    bytes=$(wc -c < "$summary" | tr -d ' ')
  fi
  if [[ -f "$staged/checks.json" ]]; then checks=$staged/checks.json; fi
  local missing=() f
  if [[ -n "$run" ]]; then
    for f in provenance.json frozen/SHA256SUMS frozen/workloads.json calls.ndjson requests.ndjson references.ndjson outcomes.ndjson throttles.ndjson; do
      if [[ ! -f "$staged/evidence/$run/$f" ]]; then missing+=("$f"); fi
    done
  fi
  local compare=""
  if [[ -f "$staged/compare-result" ]]; then compare=$(head -c 40 "$staged/compare-result" | tr -cd 'a-z_'); fi
  jq -n --slurpfile summary "$summary" --slurpfile checks "$checks" --slurpfile staged "$staged/staged.json" \
    --arg sha "$sha" --arg started "$started" --arg finished "$finished" --arg run "$run" \
    --argjson bytes "$bytes" --argjson count "${#summaries[@]}" --arg compare "$compare" \
    --arg missing "${missing[*]:-}" '
    def secs: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
    $summary[0] as $s | $checks[0] as $c |
    [
      if $c == null then
        (if $compare != "" then "the compare job ended as \($compare) before run.sh recorded anything" else "run.sh did not run" end)
      elif $c.refused then $c.refused
      elif ($c.missingTools // []) != [] then "missing on the runner: \($c.missingTools | join(", "))"
      elif $c.finished != true then "run.sh was stopped before it recorded the runner exit"
      elif $c.stoppedBy then "the run was stopped by SIG\($c.stoppedBy) before it finished (step timeout or cancellation)"
      elif $c.runnerExit != 0 then "the runner exited \($c.runnerExit)"
      elif ($c.samples // 0) < 1 then "ss took no listener sample, so loopback was not checked"
      elif $c.loopbackOnly != true then "a listener was not on loopback"
      elif $staged[0].clean != true then "the runner cleanup did not finish (release/ was left behind)"
      elif $staged[0].readable != true then "the evidence could not be read for redaction"
      else empty end,
      if $c == null or $c.finished != true or $c.runnerExit != 0 or $staged[0].clean != true or $staged[0].readable != true then empty
      elif $count == 0 then "no summary.json in the evidence"
      elif $count > 1 then "\($count) run directories with a summary.json, not one"
      elif $s == null then "summary.json is not a JSON object"
      else
        (if $s.schema != 1 then "summary schema is not 1" else empty end),
        (if $s.kind != "live" then "summary kind is \($s.kind | tojson), not \"live\"" else empty end),
        (if $s.scope != "daily" then "summary scope is \($s.scope | tojson), not \"daily\"" else empty end),
        (if $s.gitSha != $sha then "summary gitSha is not the pinned runner commit" else empty end),
        (if (try (($s.startedAt | secs) >= ($started | secs) - 60 and ($s.finishedAt | secs) <= ($finished | secs) + 60) catch false) | not
          then "summary times fall outside this attempt" else empty end),
        (if $bytes > 524288 then "summary is \($bytes) bytes, over 512 KiB" else empty end),
        (if $missing != "" then "the evidence lacks \($missing | split(" ") | join(", "))" else empty end),
        (if (try ($run == ($s.startedAt | gsub("[-:]"; "") | sub("\\.[0-9]+Z$"; "Z")) + "-daily") catch false) | not
          then "the run directory is not named after the summary startedAt" else empty end)
      end
    ] as $problems
    | {reason: (if $problems == [] then null else $problems | join("; ") end),
       day: (if $problems == [] then $s.startedAt[0:10] else null end), run: $run}'
}

# One try at committing and pushing the attempt. Returns 1 when the clone or the push fails.
store_once() {
  local staged=$1 remote=$2 branch=$3 sha=$4 id=$5 started=$6 finished=$7 verdict=$8
  local data=$work/data day run dest meta
  clone "$remote" "$branch" "$data" || return 1
  day=$(jq -r '.day // empty' <<< "$verdict")
  run=$(jq -r '.run' <<< "$verdict")
  if [[ -n "$day" && -n "$(git -C "$data" ls-tree HEAD "days/$day.json" "days/evidence/$run")" ]]; then
    verdict=$(jq -c '.reason = "days/\(.day).json was already stored" | .day = null' <<< "$verdict")
    day=""
  fi
  if [[ -n "$day" ]]; then dest="days/$day.json"; meta="days/evidence/$run"; else dest="attempts/$id"; meta=$dest; fi
  if [[ -n "$(git -C "$data" ls-tree HEAD "$dest" "$meta")" ]]; then
    echo "$dest already exists on $branch" >&2
    exit 1
  fi

  mkdir -p "$data/$meta"
  if [[ -n "$day" ]]; then
    cp -R "$staged/evidence/$run/." "$data/$meta/" || exit 1
    mv "$data/$meta/summary.json" "$data/$dest" || exit 1
  fi
  if [[ -f "$staged/checks.json" ]]; then cp "$staged/checks.json" "$data/$meta/checks.json"; fi
  local workflow_run=null
  if [[ -n "${GITHUB_REPOSITORY:-}" ]]; then
    workflow_run="\"$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/attempts/$GITHUB_RUN_ATTEMPT\""
  fi
  jq -n --argjson v "$verdict" --arg id "$id" --arg sha "$sha" --arg started "$started" --arg finished "$finished" \
    --argjson run "$workflow_run" --arg event "${GITHUB_EVENT_NAME:-local}" \
    --arg image "${ImageOS:-} ${ImageVersion:-}" --arg arch "${RUNNER_ARCH:-}" '{
      attempt: $id, outcome: (if $v.day then "accepted" else "refused" end), day: $v.day, reason: $v.reason,
      startedAt: $started, finishedAt: $finished, runnerCommit: $sha, workflowRun: $run, event: $event,
      runnerImage: $image, runnerArch: $arch
    }' > "$data/$meta/run.json" || exit 1

  git -C "$data" add --sparse -A -- "$dest" "$meta" || return 1
  local changed
  changed=$(git -C "$data" diff --cached --name-status --no-renames | grep -v '^A' || true)
  if [[ -n "$changed" ]]; then
    echo "refusing to commit anything but new files:" >&2
    echo "$changed" >&2
    exit 1
  fi
  git -C "$data" -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
    commit -q -m "Record ${dest}" || return 1
  git -C "$data" push -q origin "HEAD:refs/heads/$branch" 2> /dev/null || return 1
  echo "stored $dest"
  if [[ -z "$day" ]]; then
    echo "refused: $(jq -r .reason <<< "$verdict")"
    return 3
  fi
}

record() {
  (($# == 4)) || usage
  local input remote=$2 branch=$3 sha=$4 staged
  input=$(cd "$1" && pwd)
  if [[ -f "$input/staged.json" ]]; then
    staged=$input
  else
    staged=$work/staged
    stage "$input" "$staged" "$sha"
  fi

  local started finished id verdict
  started=$(stamp "$staged/started-at")
  finished=$(stamp "$staged/finished-at")
  id="$(tr -d ':-' <<< "$started")-run${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-0}"
  if [[ -n "$(outside "$staged")" ]]; then
    verdict='{"reason": "the staged attempt holds files outside the allow-list", "day": null, "run": ""}'
  elif jq -e '.refused | type == "string"' "$staged/staged.json" > /dev/null 2>&1; then
    verdict=$(jq -c '{reason: (.refused | gsub("[^ -~]"; "") | .[0:300]), day: null, run: ""}' "$staged/staged.json")
  else
    verdict=$(judge "$staged" "$sha" "$started" "$finished" | jq -c .)
  fi

  local code=0
  store_once "$staged" "$remote" "$branch" "$sha" "$id" "$started" "$finished" "$verdict" || code=$?
  if ((code == 1)); then
    echo "the clone or push failed; retrying once from a fresh clone" >&2
    code=0
    store_once "$staged" "$remote" "$branch" "$sha" "$id" "$started" "$finished" "$verdict" || code=$?
    if ((code == 1)); then
      echo "push to $branch was refused again; nothing was overwritten" >&2
      exit 1
    fi
  fi
  return "$code"
}

case "${1:-}" in
  taken) shift; taken "$@" ;;
  stage) shift; stage "$@" ;;
  redact) shift; redact "$@" ;;
  record) shift; record "$@" ;;
  *) usage ;;
esac
