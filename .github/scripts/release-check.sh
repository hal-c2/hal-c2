#!/usr/bin/env bash
# Reports a weekly run of release.yml: on a pass closes the open `release-check` issue;
# otherwise opens that issue (or comments on the open one) with each failed job, the step
# that failed and its log up to the first error. A platform row that may fail (Windows) is left out.
#
# Usage: release-check.sh <the preflight job's result> <the build job's result>
#   (GH_TOKEN, GITHUB_REPOSITORY, GITHUB_SHA, GITHUB_SERVER_URL, RUN_ID, RUN_ATTEMPT)
set -euo pipefail
# shellcheck source=.github/scripts/check-issue.sh
source "$(dirname "${BASH_SOURCE[0]}")/check-issue.sh"

if [ "${1:?}" = success ] && [ "${2:?}" = success ]; then
  number=$(open_issue release-check)
  if [ -n "$number" ]; then
    gh issue close "$number" --repo "$repo" --comment "The weekly release build passes at $sha ([run]($run_url))."
  fi
  exit 0
fi

# The last lines a job wrote up to its first error, without timestamps or colours. A job that
# never got a runner wrote none: then it is what GitHub says about it.
log_end() {
  local log url="repos/$repo/actions/jobs/$1/logs"
  # A newer gh refuses a log with colours unless told, an older one has no such flag. Not
  # piped on: on a 404 gh prints the error's body to stdout.
  log=$(gh api --allow-escape-sequences "$url" 2>/dev/null) || log=$(gh api "$url" 2>/dev/null) || {
    log=$(gh api "repos/$repo/check-runs/$1/annotations" --jq '.[] | select(.annotation_level == "failure") | .message' 2>/dev/null) || return 0
    printf '%s' "$log"
    return
  }
  sed -E $'s/\r$//; s/^\xef\xbb\xbf//; s/^[0-9TZ:.-]+ //; s/\x1b\\[[0-9;]*[A-Za-z]//g' <<<"$log" |
    awk '{ print } /^##\[error\]/ { exit }' | tail -n 20 | cut -c1-300 || true
}

# As release.yml names its build jobs.
skipped=$(jq -c '[.[] | select(.os == "windows") | "Build and smoke (\(.id))"]' \
  "$(dirname "${BASH_SOURCE[0]}")/../release-platforms.json")
# Listed before the loop, so a listing that fails fails this script.
jobs=$(failed_jobs)
failed=
while IFS=$'\t' read -r id line; do
  [ -n "$id" ] || continue
  failed+="- $line"$'\n'
  log=$(log_end "$id")
  # A fence longer than any a log line would hold.
  [ -z "$log" ] || failed+=$'\n~~~~~~~~~~~~text\n'"$log"$'\n~~~~~~~~~~~~\n\n'
done < <(jq -r --argjson skipped "$skipped" 'select(.name | IN($skipped[]) | not)
  | "\(.id)\t[\(.name)](\(.html_url)): \(.conclusion)" + (if .steps == [] then "" else " in “\(.steps | join("”, “"))”" end)' <<<"$jobs")

file_issue release-check "The weekly release build fails; the issue says which jobs and where" \
  "The weekly release build fails at $short" \
  "The weekly release build fails at $sha ([run]($run_url)), so a release tagged now would fail too.

Failed jobs:
${failed:-"- none that must pass is listed as failed (preflight: $1, build: $2)"}"
