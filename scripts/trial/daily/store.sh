#!/usr/bin/env bash
# Keeps the daily comparison on a data branch. The first accepted live summary for a UTC day becomes
# days/<day>.json, with its run directory at days/evidence/<run>/; every other attempt, failed or
# refused, goes to attempts/<id>/. A commit only adds files, and the push never forces: if the
# branch moved, the push fails and nothing is overwritten.
#
# Usage:
#   store.sh taken REMOTE BRANCH DAY
#     Exits 0 when DAY is already stored, 1 when it is free.
#   store.sh record ATTEMPT_DIR REMOTE BRANCH RUNNER_SHA
#     Stores the attempt run.sh left in ATTEMPT_DIR. Exits 0 when it became its day, 3 when it was
#     stored as a refused attempt, 1 when nothing could be stored.
set -euo pipefail

usage() { sed -n '8,13p' "$0" >&2; exit 2; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# A clone of BRANCH that holds no file contents and checks out only the top level, or a new
# orphan BRANCH when the remote has none.
clone() {
  local remote=$1 branch=$2 dir=$3 found=0
  git ls-remote --exit-code --heads "$remote" "$branch" > /dev/null || found=$?
  if ((found == 0)); then
    git clone -q --depth 1 --filter=blob:none --sparse --branch "$branch" "$remote" "$dir"
  elif ((found == 2)); then
    git init -q "$dir"
    git -C "$dir" checkout -q --orphan "$branch"
    git -C "$dir" remote add origin "$remote"
    write_readme > "$dir/README.md"
    git -C "$dir" add README.md
  else
    echo "could not read $branch from the remote" >&2
    exit 1
  fi
}

write_readme() {
  cat <<'EOF'
# Daily comparison data

Written by `.github/workflows/daily-comparison.yml` on the default branch. Each day it runs
`scripts/trial/live.sh` from one pinned runner commit on a GitHub-hosted runner.

- `days/<YYYY-MM-DD>.json`: the first accepted run of that UTC day, byte for byte the
  `summary.json` the runner wrote.
- `days/evidence/<run>/`: that run's full evidence directory, where `<run>` is the summary's
  `startedAt` without separators or milliseconds plus `-daily` (`2026-12-23T05:37:12.345Z` gives
  `20261223T053712Z-daily`). Beside the runner's files it holds `run.json` (the workflow run, runner
  commit, runner image and the checks applied), `checks.json` and `runner.log` (everything the
  runner printed).
- `attempts/<id>/`: every other attempt, failed or refused, with the same files and its evidence
  under `evidence/<run>/`, and the reasons in `run.json`.

A day is written once and never changed. A missing day means no attempt was accepted that day.
To check a day, check out the runner commit named in its `run.json` and run
`node scripts/trial/live/rescore.mjs days/evidence/<run>`.
EOF
}

taken() {
  (($# == 3)) || usage
  if ! git ls-remote --exit-code --heads "$1" "$2" > /dev/null; then return 1; fi
  clone "$1" "$2" "$work/data"
  [[ -n "$(git -C "$work/data" ls-tree HEAD "days/$3.json")" ]]
}

record() {
  (($# == 4)) || usage
  local attempt remote=$2 branch=$3 sha=$4
  attempt=$(cd "$1" && pwd)

  local started finished id
  started=$(cat "$attempt/started-at" 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)
  finished=$(cat "$attempt/finished-at" 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)
  id="$(tr -d ':-' <<< "$started")-run${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-0}"

  # The day a summary claims, and every reason it may not have one.
  local summaries=("$attempt"/evidence/*/summary.json)
  local summary=/dev/null run="" bytes=0
  if ((${#summaries[@]} == 1)) && [[ -f "${summaries[0]}" ]] && jq -e 'type == "object"' "${summaries[0]}" > /dev/null 2>&1; then
    summary=${summaries[0]}
    run=$(basename "$(dirname "${summaries[0]}")")
    bytes=$(wc -c < "${summaries[0]}" | tr -d ' ')
  fi
  local checks=/dev/null
  [[ -f "$attempt/checks.json" ]] && checks=$attempt/checks.json
  local verdict
  verdict=$(jq -n --slurpfile summary "$summary" --slurpfile checks "$checks" --arg sha "$sha" --arg started "$started" --arg finished "$finished" \
    --arg run "$run" --argjson bytes "$bytes" '
    def secs: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
    $summary[0] as $s | $checks[0] as $c |
    [
      (if $c == null then "the runner did not run" else empty end),
      (if $c != null and $c.runnerExit != 0 then "the runner exited \($c.runnerExit)" else empty end),
      (if $c != null and $c.loopbackOnly != true then "something listened beyond loopback" else empty end),
      (if $s == null then "no single summary.json in the evidence" else
        (if $s.schema != 1 then "summary schema is not 1" else empty end),
        (if $s.kind != "live" then "summary kind is \($s.kind | tojson), not \"live\"" else empty end),
        (if $s.scope != "daily" then "summary scope is \($s.scope | tojson), not \"daily\"" else empty end),
        (if $s.gitSha != $sha then "summary gitSha is not the pinned runner commit" else empty end),
        (if (try (($s.startedAt | secs) >= ($started | secs) - 60 and ($s.finishedAt | secs) <= ($finished | secs) + 60) catch false) | not
          then "summary times fall outside this attempt" else empty end),
        (if $bytes > 524288 then "summary is \($bytes) bytes, over 512 KiB" else empty end),
        (if (try ($run == ($s.startedAt | gsub("[-:]"; "") | sub("\\.[0-9]+Z$"; "Z")) + "-daily") catch false) | not
          then "the run directory is not named after the summary startedAt" else empty end)
      end)
    ] as $problems
    | {problems: $problems, day: (if $problems == [] then $s.startedAt[0:10] else null end)}')

  clone "$remote" "$branch" "$work/data"
  local data=$work/data day dest meta
  day=$(jq -r '.day // empty' <<< "$verdict")
  if [[ -n "$day" && -n "$(git -C "$data" ls-tree HEAD "days/$day.json" "days/evidence/$run" 2>/dev/null)" ]]; then
    verdict=$(jq '.problems += ["days/\(.day).json was already stored"] | .day = null' <<< "$verdict")
    day=""
  fi
  if [[ -n "$day" ]]; then dest="days/$day.json"; meta="days/evidence/$run"; else dest="attempts/$id"; meta=$dest; fi
  if [[ -n "$(git -C "$data" ls-tree HEAD "$dest" "$meta" 2>/dev/null)" ]]; then
    echo "$dest already exists on $branch" >&2
    exit 1
  fi

  if [[ -n "$day" ]]; then
    mkdir -p "$data/days/evidence"
    cp -R "$attempt/evidence/$run" "$data/$meta"
    cp "${summaries[0]}" "$data/$dest"
  else
    mkdir -p "$data/$meta"
    if [[ -d "$attempt/evidence" ]]; then cp -R "$attempt/evidence" "$data/$meta/evidence"; fi
  fi
  for f in runner.log checks.json; do [[ -f "$attempt/$f" ]] && cp "$attempt/$f" "$data/$meta/$f"; done
  local workflow_run=null
  [[ -n "${GITHUB_REPOSITORY:-}" ]] && workflow_run="\"$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/attempts/$GITHUB_RUN_ATTEMPT\""
  jq -n --argjson v "$verdict" --arg id "$id" --arg sha "$sha" --arg started "$started" --arg finished "$finished" \
    --argjson run "$workflow_run" --arg event "${GITHUB_EVENT_NAME:-local}" \
    --arg image "${ImageOS:-} ${ImageVersion:-}" --arg arch "${RUNNER_ARCH:-}" '{
      attempt: $id, outcome: (if $v.day then "accepted" else "refused" end), day: $v.day, problems: $v.problems,
      startedAt: $started, finishedAt: $finished, runnerCommit: $sha, workflowRun: $run, event: $event,
      runnerImage: $image, runnerArch: $arch
    }' > "$data/$meta/run.json"

  git -C "$data" add --sparse -A "$dest" "$meta"
  local changed
  changed=$(git -C "$data" diff --cached --name-status --no-renames | grep -v '^A' || true)
  if [[ -n "$changed" ]]; then
    echo "refusing to commit anything but new files:" >&2
    echo "$changed" >&2
    exit 1
  fi
  git -C "$data" -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
    commit -q -m "Record ${dest}"
  if ! git -C "$data" push -q origin "HEAD:refs/heads/$branch" 2>/dev/null; then
    echo "push to $branch was refused; nothing was overwritten" >&2
    exit 1
  fi
  echo "stored $dest"
  if [[ -z "$day" ]]; then
    jq -r '.problems[] | "refused: " + .' <<< "$verdict"
    return 3
  fi
}

case "${1:-}" in
  taken) shift; taken "$@" ;;
  record) shift; record "$@" ;;
  *) usage ;;
esac
