#!/usr/bin/env bash
# Says why a merge queue batch with one PR failed, for the comment that takes the PR out of
# the queue (merge-queue.sh): the jobs that failed or timed out, and from each job's log the
# failed tests (ExUnit's numbered failures), or else the log's last lines before the step
# failed.
#
# Usage: merge-queue-report.sh <run id> <run attempt> <failed jobs>
#   (the jobs as failed-jobs.jq gives them; GH_TOKEN, GITHUB_REPOSITORY)
set -euo pipefail

repo=${GITHUB_REPOSITORY:?}
run=${1:?run id} attempt=${2:?run attempt} jobs=${3:?failed jobs}

# A job's log, without timestamps or colour.
log() {
  curl -fsSL -H "Authorization: Bearer $GH_TOKEN" \
    "https://api.github.com/repos/$repo/actions/jobs/$1/logs" |
    sed -E 's/^[0-9T:.-]+Z ?//; s/\x1b\[[0-9;]*m//g; s/^##\[(error|warning)\]//'
}

# ExUnit's failures, each from its "N) test …" line to its stacktrace and each once (a
# retried property fails twice), with a PropCheck exception's first lines; else the log's
# last 25 lines before the step failed (or before it was cut off). 80 lines at most.
excerpt() {
  awk '
    /^Result: \{:exception/ { x = 3 }
    x > 0 { x--; if (!seen[$0]++) print; next }
    /^ +[0-9]+\) (test|property|doctest|feature|scenario) / { on = !seen[$0]++; found = 1; if (!on) next }
    on && /^ +stacktrace:/ { on = 0; print ""; next }
    on { print; next }
    /^(Process completed with exit code|The operation was canceled|Post job cleanup)/ { exit }
    { tail[n % 25] = $0; n++ }
    END { if (!found) for (i = (n > 25 ? n - 25 : 0); i < n; i++) print tail[i % 25] }
  ' | head -80
}

body="Left the merge queue: its tests failed in [run $run]"
body+="(https://github.com/$repo/actions/runs/$run/attempts/$attempt), which tested this PR"
body+=" alone on main."$'\n'
while IFS=$'\t' read -r id name url ended; do
  [ -n "$id" ] || continue
  body+=$'\n'"### [$name]($url) $ended"$'\n'
  text=$(log "$id" | excerpt || true)
  [ -n "$text" ] && body+=$'\n```\n'"$text"$'\n```\n'
done < <(jq -r '.[] | [.id, .name, .url, if .timed_out then "timed out" else "failed" end] | @tsv' <<<"$jobs")
printf '%s\n' "$body"
