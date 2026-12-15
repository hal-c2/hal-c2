#!/usr/bin/env bash
# Runs the k-th of n slices of the MC's test files, in a memory-capped cgroup:
# `mc-test-chunk.sh <k> <n>`, from apps/server-ex, k counting from 1. With `--list` after
# them it prints the slice's files instead, one a line.
#
# The MC tests job lost its runner mid-suite with no log at all (#2675). A step's log
# reaches GitHub when the step ends, so the job runs the suite as n steps: the chunks that
# finished keep their logs, and the one the runner died in names a few dozen files.
# The slices are contiguous runs of the sorted file list, so a file stays in its chunk
# until files are added or removed before it.
set -euo pipefail

k=$1
n=$2
mapfile -t all < <(find test -name '*_test.exs' -not -path 'test/steps/*' | LC_ALL=C sort)
from=$(((k - 1) * ${#all[@]} / n))
to=$((k * ${#all[@]} / n))
files=("${all[@]:from:to-from}")
if [ "${3:-}" = --list ]; then
  printf '%s\n' "${files[@]}"
  exit 0
fi

echo "mc-test-chunk: chunk $k of $n, files $((from + 1))-$to of ${#all[@]}:"
printf '  %s\n' "${files[@]}"
exec "$GITHUB_WORKSPACE"/.github/scripts/mc-capped.sh mix test "${files[@]}"
