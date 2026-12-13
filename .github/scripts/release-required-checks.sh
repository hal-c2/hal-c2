#!/usr/bin/env bash
# Fails unless <sha> passed what a release stands on:
# - ci.yml's main check: a push to main runs only `MC check`, so the rest
#   (properties, scenarios, proofs) is the scheduled or dispatched ci.yml run
#   on main. Every such run on <sha> must have succeeded, and there must be
#   one: a check that finds nothing new since `verified` passes without
#   testing, so an earlier failure on the same commit still counts. The main
#   check tests the commits since `verified`, `MC check` and its
#   proof-coverage check among them whenever the MC changed;
# - every desktop-ljos.yml job, its scenario shards included, as the main
#   check runs them (ci.yml's `Desktop` job calls that workflow, so each check
#   is named `Desktop / <job>`). A shard added there must be added here, or a
#   release never sees it; one removed there fails here as never run. A job
#   gated by `Desktop changes` (the macOS check) sits in
#   `required_unless_skipped`: it must still have run on the commit, but a
#   skip passes as well as a success.
# A job that never ran on the commit (the main check runs the desktop only
# when it changed since `verified`; a dispatched ci.yml runs everything)
# counts as missing, not as passed.
set -euo pipefail

sha="${1:?usage: release-required-checks.sh <sha>}"
repo="${GITHUB_REPOSITORY:?release-required-checks: GITHUB_REPOSITORY is unset}"

required=(
  "Desktop / Desktop changes"
  "Desktop / Format"
  "Desktop / Clippy"
  "Desktop / QML compile check"
  "Desktop / Unit and hub tests"
  "Desktop / Features (navigation)"
  "Desktop / Features (settings)"
  "Desktop / Features (threads)"
  "Desktop / Features (composer)"
  "Desktop / Features (timeline)"
)

# Conditional desktop-ljos.yml jobs gated by `Desktop changes`: must have
# completed on $sha and either succeeded or skipped (never failed/cancelled).
required_unless_skipped=(
  "Desktop / macOS check"
)

# The newest run of each name on the commit (a re-run supersedes the old one).
runs="$(gh api --paginate "repos/$repo/commits/$sha/check-runs?per_page=100" \
  --jq '.check_runs[] | [.id, .name, .status, (.conclusion // "")] | @tsv' |
  sort -k2,2 -k1,1n |
  awk -F '\t' '{ line[$2] = $0 } END { for (name in line) print line[name] }')"

status=0

main_checks="$(gh api --paginate "repos/$repo/actions/workflows/ci.yml/runs?head_sha=$sha&branch=main&per_page=100" \
  --jq '.workflow_runs[] | select(.event == "schedule" or .event == "workflow_dispatch") | [.id, .status, (.conclusion // "")] | @tsv')"
if [[ -z "$main_checks" ]]; then
  echo "release-required-checks: no main check ran on $sha; dispatch ci.yml on main (gh workflow run ci.yml --ref main) once it is main's head" >&2
  status=1
elif printf '%s\n' "$main_checks" | awk -F '\t' '$2 != "completed" || $3 != "success"' | grep -q .; then
  echo "release-required-checks: a main check on $sha did not pass:" >&2
  printf '%s\n' "$main_checks" | awk -F '\t' '$2 != "completed" || $3 != "success" { print "  run " $1 ": " $2 "/" $3 }' >&2
  status=1
fi

for name in "${required[@]}"; do
  row="$(printf '%s\n' "$runs" | awk -F '\t' -v name="$name" '$2 == name')"
  if [[ -z "$row" ]]; then
    echo "release-required-checks: '$name' never ran on $sha; dispatch ci.yml on main (gh workflow run ci.yml --ref main) once it is main's head" >&2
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

for name in "${required_unless_skipped[@]}"; do
  row="$(printf '%s\n' "$runs" | awk -F '\t' -v name="$name" '$2 == name')"
  if [[ -z "$row" ]]; then
    echo "release-required-checks: '$name' never ran on $sha; dispatch ci.yml on main (gh workflow run ci.yml --ref main) once it is main's head" >&2
    status=1
    continue
  fi
  run_status="$(printf '%s' "$row" | cut -f3)"
  conclusion="$(printf '%s' "$row" | cut -f4)"
  if [[ "$run_status" != completed || ( "$conclusion" != success && "$conclusion" != skipped ) ]]; then
    echo "release-required-checks: '$name' on $sha is $run_status/${conclusion:-none}, not completed/success|skipped" >&2
    status=1
  fi
done

exit "$status"
