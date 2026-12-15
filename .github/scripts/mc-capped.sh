#!/usr/bin/env bash
# Runs an MC test command in a session and a cgroup of its own, capped under the runner's
# memory: `mc-capped.sh <command>...`.
#
# MC tests jobs died with "The hosted runner lost communication with the server" and no
# log, past the Test step's own limit (#2675): something took the runner down. Each way
# it could have is fenced and reported here, so the step fails with its log instead:
# - Memory. A run that grows past MC_MEMORY_MAX (no swap) is killed by the kernel, whose
#   OOM report names the process; HalC2.Test.MemoryWatch prints the VM's biggest
#   processes on the way up.
# - CPU and tasks. The run's CPU weight is a tenth of the runner's, and it may hold 4096
#   tasks at once.
# - Signals. Without a session of its own the run would share one with the step's shell
#   and the runner above it (the process tree printed first shows which), and a test that
#   signals its own group or session would take them down. The run gets a session of its
#   own, and a sentinel `sleep` in it and another in a session of their own say afterwards
#   whether anything signalled the run's group or every process of the user (`kill -1`).
# - What the run leaves behind. Leftover processes are listed, then killed with the cgroup.
# The cgroup's setup fails the step when it doesn't take: round one's cap was never seen
# to apply.
set -uo pipefail

max=${MC_MEMORY_MAX:-12G}
tasks=4096
root=/sys/fs/cgroup
cg=$root/mc-capped.$$
# Where a run notes its sentinel outside the cgroup, for a later run to stop if this one
# never reaches its cleanup.
notes=${RUNNER_TEMP:-${TMPDIR:-/tmp}}
fail() {
  echo "::error::mc-capped: $*"
  exit 1
}
alive() { [ -e "/proc/$1" ] && ! grep -q '^State:[[:space:]]*Z' "/proc/$1/status" 2>/dev/null; }
# Kills every process in cgroup $1, waits up to 5 s for them to go, and removes it.
drop() {
  echo 1 | sudo tee "$1/cgroup.kill" >/dev/null
  for _ in $(seq 50); do
    grep -qx 'populated 0' "$1/cgroup.events" && break
    sleep 0.1
  done
  # The run that made it may drop it at the same time, once the kill ends its command.
  sudo rmdir "$1" 2>/dev/null || [ ! -d "$1" ]
}
snapshot() {
  echo "mc-capped: $1: load $(cut -d' ' -f1-3 /proc/loadavg), $(ps -e --no-headers | wc -l) processes," \
    "$(free -m | awk '/^Mem:/ { print $7 "M of " $2 "M available" }')," \
    "$(df -h --output=avail / | tail -1 | tr -d ' ') free on /"
}

echo "mc-capped: the runner's processes:"
ps -eo pid,ppid,pgid,sid,user,rss,etimes,args --forest | cut -c1-200
echo "mc-capped: this shell is in cgroup $(cut -d: -f3 /proc/$$/cgroup)"
snapshot before

# A run whose step ran out of time never reached its own cleanup below: the runner
# signals the step's shell, not the run's session. What it left goes before this run.
for old in "$root"/mc-capped.*; do
  [ -d "$old" ] || continue
  left=$(paste -sd, "$old/cgroup.procs")
  echo "::warning::mc-capped: an earlier run left $old${left:+ holding $left}; killing it"
  [ -n "$left" ] && ps -o pid,ppid,pgid,sid,etimes,rss,args -p "$left" | cut -c1-200 | head -n 60
  drop "$old" || fail "can't remove $old"
  apart=$(cat "$notes/${old##*/}.apart" 2>/dev/null)
  [ -n "$apart" ] && kill "$apart" 2>/dev/null
  rm -f "$notes/${old##*/}.apart"
done

echo "mc-capped: $root/cgroup.subtree_control: $(cat "$root/cgroup.subtree_control")"
for c in memory cpu pids; do
  grep -qw "$c" "$root/cgroup.subtree_control" ||
    echo "+$c" | sudo tee "$root/cgroup.subtree_control" >/dev/null ||
    fail "can't enable the $c controller in $root"
done
sudo mkdir "$cg" || fail "can't create $cg"
controllers=$(cat "$cg/cgroup.controllers")
echo "mc-capped: $cg has the controllers: $controllers"
for c in memory cpu pids; do
  [[ " $controllers " == *" $c "* ]] || fail "$cg lacks the $c controller"
done
limit() {
  echo "$2" | sudo tee "$cg/$1" >/dev/null || fail "can't write $2 to $cg/$1"
  echo "mc-capped: $1 = $(cat "$cg/$1")"
}
limit memory.max "$max"
limit memory.swap.max 0
limit cpu.weight 10
limit pids.max "$tasks"

# In a session of its own, outside the run's cgroup: only a signal to every process of
# the user (`kill -1`) or to it by pid reaches it.
setsid sleep 86400 &
apart=$!
echo "$apart" >"$notes/${cg##*/}.apart"
pids=$(mktemp)

# The shell moves itself into the cgroup, starts the run's sentinel in its own session
# and group, and becomes the command, so all it starts is in here too.
# shellcheck disable=SC2016
setsid -w bash -c '
  echo $$ | sudo tee "$0/cgroup.procs" >/dev/null
  [ "/sys/fs/cgroup$(cut -d: -f3 /proc/$$/cgroup)" = "$0" ] || {
    echo "::error::mc-capped: the run did not join $0"
    exit 1
  }
  sleep 86400 &
  echo "$!" >"$1"
  echo "mc-capped: the run is pid $$ in cgroup $(cut -d: -f3 /proc/$$/cgroup):"
  ps -o pid,ppid,pgid,sid,args -p $$,$!
  exec "${@:2}"
' "$cg" "$pids" "$@"
status=$?
snapshot after

beside=$(cat "$pids")
if [ -n "$beside" ] && ! alive "$beside"; then
  echo "::error::mc-capped: something killed the sentinel in the run's own session and process group (pid $beside): a test signalled its process group or session, which outside this script is the runner's"
  [ "$status" = 0 ] && status=1
fi
if ! alive "$apart"; then
  echo "::error::mc-capped: something killed the sentinel in a session of its own (pid $apart): a test signalled every process of the user (kill -1) or a pid it doesn't own"
  [ "$status" = 0 ] && status=1
fi
kill "$apart" 2>/dev/null
rm -f "$pids" "$notes/${cg##*/}.apart"

peak=$(($(cat "$cg/memory.peak") / 1048576))
ooms=$(awk '$1 == "oom_kill" { print $2 }' "$cg/memory.events")
echo "mc-capped: exit $status, memory peaked at ${peak}M of $max, tasks at $(cat "$cg/pids.peak" 2>/dev/null) of $tasks"
if [ "${ooms:-0}" -gt 0 ]; then
  echo "::error::mc-capped: the run reached its $max memory cap and the kernel killed $ooms of its processes; the OOM report follows"
  sudo dmesg | grep -A 60 'invoked oom-killer' | tail -n 120
  [ "$status" = 0 ] && status=1
fi
refused=$(awk '$1 == "max" { print $2 }' "$cg/pids.events")
if [ "${refused:-0}" -gt 0 ]; then
  echo "::error::mc-capped: the run reached its $tasks-task cap and $refused forks were refused"
  [ "$status" = 0 ] && status=1
fi

# What the run left behind (durable programs, orphaned children of a killed VM) goes
# with it. The run's sentinel is one of them.
left=$(paste -sd, "$cg/cgroup.procs")
if [ -n "$left" ]; then
  echo "mc-capped: the run left these behind:"
  ps -o pid,ppid,pgid,sid,etimes,rss,args -p "$left" | cut -c1-200 | head -n 60
fi
drop "$cg" || echo "::warning::mc-capped: $cg still holds $(paste -sd, "$cg/cgroup.procs")"
exit "$status"
