#!/bin/sh
# A coding agent CLI for the triage scenarios, copied in as `claude` or `codex`.
# Records the folder it ran in and its arguments (NUL-separated) beside itself in
# <name>.call, then exits with the status in <name>.exit, 0 without one.
dir=${0%/*}
name=${0##*/}
{
  printf '%s\n' "$PWD"
  for arg in "$@"; do printf '%s\0' "$arg"; done
} >"$dir/$name.call"
status=0
[ -f "$dir/$name.exit" ] && read -r status <"$dir/$name.exit"
exit "$status"
