#!/usr/bin/env bash
# A cargo test runner that runs the desktop's `hub` tests as a few processes,
# one after another, so that each gives its memory back when it ends:
# `CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUNNER=<this> cargo test ...`.
# Every other test program runs as it would without a runner.
#
# A stopgap (#3747): the tests leave memory behind, and in one process they
# outgrow a hosted runner. A part is whole test modules, in order, so the tests
# that share a compile stay together; PART_TESTS (150) is how many tests fill one.
set -euo pipefail

binary=$1
shift
case "${binary##*/}" in hub-*) ;; *) exec "$binary" "$@" ;; esac
# Asked for some of the tests: those, as asked.
[ $# -eq 0 ] || exec "$binary" "$@"

listed() { "$binary" --list --format terse "$@" | sed -n 's/: test$//p'; }

mapfile -t all < <(listed)
[ "${#all[@]}" -gt 0 ] || { echo "hub-in-parts: $binary lists no tests" >&2; exit 1; }

parts=()
part=()
module=
flush() {
  # A name the binary would not run, or would run twice, fails here.
  if ! diff <(printf '%s\n' "${part[@]}") <(listed --exact "${part[@]}"); then
    echo "hub-in-parts: the binary does not select the tests of a part" >&2
    exit 1
  fi
  parts+=("${#part[@]}")
  echo "hub-in-parts: part ${#parts[@]}, ${#part[@]} tests, ${part[0]%%::*} to ${part[-1]%%::*}"
  "$binary" --exact "${part[@]}" || status=$?
  part=()
}

status=0
for name in "${all[@]}"; do
  if [ "${name%%::*}" != "$module" ] && [ "${#part[@]}" -ge "${PART_TESTS:-150}" ]; then flush; fi
  module=${name%%::*}
  part+=("$name")
done
flush

ran=0
for n in "${parts[@]}"; do ran=$((ran + n)); done
if [ "$ran" -ne "${#all[@]}" ]; then
  echo "hub-in-parts: ran $ran of ${#all[@]} tests" >&2
  exit 1
fi
echo "hub-in-parts: ran all $ran tests in ${#parts[@]} parts"
exit "$status"
