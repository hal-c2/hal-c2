#!/usr/bin/env bash
# Runs a test command and says what it was doing if it goes silent:
# `stall-watch.sh <command...>`. Its output and exit code are the command's.
#
# It adds one line of free memory and swap every MEMORY_SECONDS (60). Once a
# test binary has started (compiling is not watched) and nothing has been
# printed for STALL_SECONDS (300), it names the tests still running, prints the
# stacks of every thread under the command, kills it and fails (#3747).
#
# Not nextest's slow-timeout: that runs each test in a process of its own, with
# other output than `cargo test`, and prints no stacks.
set -uo pipefail

stall=${STALL_SECONDS:-300}
every=${MEMORY_SECONDS:-60}
log=$(mktemp)
trap 'rm -f "$log"' EXIT

# A background job ignores SIGINT and SIGQUIT; the command must not.
env --default-signal=INT,QUIT "$@" >>"$log" 2>&1 &
pid=$!
tail -n +1 -f --pid="$pid" "$log" &
tail=$!

# The command and everything it started, parents first.
tree() {
  local child
  echo "$1"
  for child in $(ps -o pid= --ppid "$1"); do tree "$child"; done
}

stop() {
  local pids
  mapfile -t pids < <(tree "$pid")
  kill -TERM "${pids[@]}" 2>/dev/null
  sleep 5
  kill -KILL "${pids[@]}" 2>/dev/null
}
trap 'stop; exit 130' INT
trap 'stop; exit 143' TERM

memory() {
  awk '{ kb[$1] = $2 } END {
    printf "stall-watch: memory %d of %d MiB available, swap %d of %d MiB free\n",
      kb["MemAvailable:"] / 1024, kb["MemTotal:"] / 1024, kb["SwapFree:"] / 1024, kb["SwapTotal:"] / 1024
  }' /proc/meminfo
}

# The log without colours.
plain() { sed 's/\x1b\[[0-9;]*m//g' "$log"; }

# The test binary last started, and the tests in it that said they were slow and
# never finished: a test silent this long has said so (libtest, after 60 s).
running() {
  plain | awk '
    /^ *Running .*\(.*\)$/ { binary = $0; sub(/^ *Running /, "", binary) }
    /^running [0-9]+ tests?$/ { delete slow; n = 0 }
    match($0, /test [^ ]+ has been running for over/) {
      split(substr($0, RSTART), word, " "); if (!(word[2] in slow)) { slow[word[2]] = 1; order[++n] = word[2] }
    }
    match($0, /test [^ ]+( - should panic)? \.\.\. /) { split(substr($0, RSTART), word, " "); delete slow[word[2]] }
    END {
      print binary
      for (i = 1; i <= n; i++) if (order[i] in slow) print order[i]
    }'
}

stacks() {
  local target task as=()
  [ "$(id -u)" -ne 0 ] && sudo -n true 2>/dev/null && as=(sudo -n)
  for target in $(tree "$pid"); do
    [ -r "/proc/$target/cmdline" ] || continue
    echo "::group::stall-watch: threads of $target: $(tr '\0' ' ' <"/proc/$target/cmdline" | cut -c1-200)"
    for task in /proc/"$target"/task/*; do
      echo "thread ${task##*/}: $(cat "$task/comm" 2>/dev/null)"
    done
    # c++filt for the Rust names; no debuginfod to wait on.
    "${as[@]}" env DEBUGINFOD_URLS= timeout -k 5 120 eu-stack -p "$target" 2>&1 | c++filt ||
      echo "stall-watch: eu-stack could not read all of $target"
    echo "::endgroup::"
  done
}

size=0
changed=$SECONDS
noted=$SECONDS
while kill -0 "$pid" 2>/dev/null; do
  sleep 1
  if ((SECONDS - noted >= every)); then
    memory
    noted=$SECONDS
  fi
  now=$(stat -c %s "$log")
  if ((now != size)); then
    size=$now
    changed=$SECONDS
  # Not `plain | grep -q`: grep leaves at its first match, and under pipefail the
  # SIGPIPE that gives `plain` on a long log reads as no match.
  elif ((SECONDS - changed >= stall)) && grep -qE '^running [0-9]+ tests?$' <(plain); then
    mapfile -t found < <(running)
    names="${found[*]:1}"
    said="The tests stalled: no output for ${stall}s. Still running: ${names:-no test had said it was slow}. In: ${found[0]:-an unnamed test binary}"
    echo
    echo "stall-watch: $said"
    memory
    stacks
    stop
    wait "$tail"
    echo "::error title=The tests stalled::$said"
    exit 1
  fi
done

wait "$pid"
status=$?
wait "$tail"
exit "$status"
