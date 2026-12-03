#!/usr/bin/env bash
# Fails unless every required check on <sha> completed successfully. The
# required names are job names of the two workflows a release stands on:
# - ci.yml's gate, `CI result`;
# - ci.yml's `MC check`, which carries the proof-coverage check. It is named
#   on its own because `CI result` passes when a docs-only commit skips the
#   MC; dispatch ci.yml on such a commit before tagging it;
# - every desktop-ljos.yml job, its scenario shards included. A shard added
#   there must be added here, or a release never sees it; one removed there
#   fails here as never run.
# A workflow that never ran on the commit (desktop-ljos runs only on its
# paths, so dispatch it on the release commit first) counts as missing, not
# as passed.
set -euo pipefail

sha="${1:?usage: release-required-checks.sh <sha>}"
repo="${GITHUB_REPOSITORY:?release-required-checks: GITHUB_REPOSITORY is unset}"

required=(
  "CI result"
  "MC check"
  "Format"
  "Clippy"
  "QML compile check"
  "Unit and hub tests"
  "Features (navigation)"
  "Features (settings)"
  "Features (threads)"
  "Features (composer)"
  "Features (timeline)"
)

# The newest run of each name on the commit (a re-run supersedes the old one).
runs="$(gh api --paginate "repos/$repo/commits/$sha/check-runs?per_page=100" \
  --jq '.check_runs[] | [.id, .name, .status, (.conclusion // "")] | @tsv' |
  sort -k2,2 -k1,1n |
  awk -F '\t' '{ line[$2] = $0 } END { for (name in line) print line[name] }')"

status=0
for name in "${required[@]}"; do
  row="$(printf '%s\n' "$runs" | awk -F '\t' -v name="$name" '$2 == name')"
  if [[ -z "$row" ]]; then
    echo "release-required-checks: '$name' never ran on $sha" >&2
    status=1
    continue
  fi
  run_status="$(printf '%s' "$row" | cut -f3)"
  conclusion="$(printf '%s' "$row" | cut -f4)"
  if [[ "$run_status" != completed || "$conclusion" != success ]]; then
    echo "release-required-checks: '$name' on $sha is $run_status/${conclusion:-none}, not completed/success" >&2
    status=1
  fi
done

exit "$status"
