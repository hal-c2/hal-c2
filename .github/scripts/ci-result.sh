#!/usr/bin/env bash
# Decides ci.yml's `CI result` from NEEDS, the run's `needs` as JSON: a skipped job passes;
# a failed or cancelled one fails it, and is named in an error annotation, which the check
# shows on the PR and in the run's summary.
#
# Usage: ci-result.sh   (NEEDS)
set -euo pipefail

unfinished=$(jq -r 'to_entries[] | select(.value.result != "success" and .value.result != "skipped")
                    | "\(.key): \(.value.result)"' <<<"$NEEDS")
if [ -n "$unfinished" ]; then
  while IFS= read -r job; do
    echo "::error title=CI result::$job"
  done <<<"$unfinished"
  exit 1
fi
