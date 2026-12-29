#!/usr/bin/env bash
# Reports a main check: on a pass moves `verified` to the commit it checked and closes the
# open `main-check` issue; otherwise opens that issue (or comments on the open one) with the
# failed jobs and the commits since `verified`, the range that broke.
#
# Usage: main-check.sh <the CI result job's result>
#   (GH_TOKEN, GITHUB_REPOSITORY, GITHUB_SHA, GITHUB_SERVER_URL, RUN_ID, RUN_ATTEMPT)
set -euo pipefail

# shellcheck source=.github/scripts/check-issue.sh
source "$(dirname "${BASH_SOURCE[0]}")/check-issue.sh"
result=${1:?}

# Empty when there is no `verified` yet. Not `gh api …/git/ref || true`: on a 404 gh prints
# the error body to stdout, which then reads as a commit.
verified=$(git ls-remote origin refs/heads/verified | cut -f1)

if [ "$result" = success ]; then
  if [ -z "$verified" ]; then
    gh api "repos/$repo/git/refs" -f ref=refs/heads/verified -f sha="$sha" >/dev/null
  elif [ "$verified" != "$sha" ]; then
    # Never backwards: only a commit that holds `verified` replaces it.
    status=$(gh api "repos/$repo/compare/$verified...$sha" --jq .status)
    if [ "$status" != ahead ]; then
      echo "::warning::$short is not ahead of verified ($verified, $status); left verified where it is"
      exit 0
    fi
    gh api -X PATCH "repos/$repo/git/refs/heads/verified" -f sha="$sha" >/dev/null
  fi
  echo "verified is now $sha"
  number=$(open_issue main-check)
  if [ -n "$number" ]; then
    gh issue close "$number" --repo "$repo" --comment "The main check passes at $sha ([run]($run_url)); \`verified\` is there now."
  fi
  exit 0
fi

failed=$(failed_jobs | jq -r 'select(.name != "CI result" and .name != "Main check report")
  | "- [\(.name)](\(.html_url)): \(.conclusion)"')
if [ -n "$verified" ]; then
  range="Commits since \`verified\` ([compare]($server/$repo/compare/$verified...$sha)):"$'\n'
  range+=$(gh api "repos/$repo/compare/$verified...$sha" \
    --jq '.commits[] | "- \(.sha[0:10]) \(.commit.message | split("\n")[0])"')
else
  range="There is no \`verified\` commit yet, so any commit up to $short may have broken it."
fi
body="The main check fails at $sha ([run]($run_url)).

Failed jobs:
${failed:-"- none failed, the result job itself did ($result)"}

$range"

file_issue main-check "The main check fails; the issue says which jobs and commits" \
  "Main check fails at $short" "$body"
exit 1
