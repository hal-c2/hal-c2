#!/usr/bin/env bash
# Decides ci.yml's last job (`CI result`, or `Merge batch` in a merge queue batch run) from
# NEEDS, the run's `needs` as JSON: a skipped job passes; a failed or cancelled one fails it.
#
# Usage: ci-result.sh   (NEEDS)
set -euo pipefail

unfinished=$(jq -r 'to_entries[] | select(.value.result != "success" and .value.result != "skipped")
                    | "\(.key): \(.value.result)"' <<<"$NEEDS")
if [ -n "$unfinished" ]; then
  echo "$unfinished" >&2
  exit 1
fi
