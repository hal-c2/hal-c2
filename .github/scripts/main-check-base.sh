#!/usr/bin/env bash
# Says how much the scheduled main check tests, as `mode=` for ci-changes.sh, and sets
# CI_BASE to `verified`, the last main commit that passed it:
#   skip    HEAD is `verified`, or a main check already ran on it and failed (its issue
#           is open; the next commit to main gets the next look)
#   check   what changed since `verified`
#   all     there is no `verified` yet
#
# Usage: main-check-base.sh   (GH_TOKEN, GITHUB_REPOSITORY, GITHUB_ENV)
set -euo pipefail

head=$(git rev-parse HEAD)
if ! git fetch --no-tags --depth=1 --filter=blob:none origin refs/heads/verified 2>/dev/null; then
  echo "mode=all"
  exit 0
fi
base=$(git rev-parse FETCH_HEAD)

checked=$(gh run list --repo "${GITHUB_REPOSITORY:?}" --workflow ci.yml --event schedule \
  --commit "$head" --status completed --limit 1 --json databaseId --jq length)
if [ "$base" = "$head" ] || [ "$checked" != 0 ]; then
  echo "mode=skip"
  exit 0
fi

echo "CI_BASE=$base" >>"${GITHUB_ENV:?}"
echo "mode=check"
