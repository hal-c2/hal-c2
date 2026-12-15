#!/usr/bin/env bash
# Runs an MC test command in a cgroup of its own, capped under the runner's memory:
# `mc-capped.sh <command>...`.
#
# MC tests jobs died with "The hosted runner lost communication with the server" and no
# log, past the Test step's own limit (#2675): the runner itself was starved. In here a
# run that grows past MC_MEMORY_MAX (no swap) is killed by the kernel instead, and the
# step fails with its log. HalC2.Test.MemoryWatch prints the VM's biggest processes on
# the way up, and the kernel's OOM report here names the process it killed. The run's
# CPU weight is a tenth of the runner's, so the runner gets the CPU it asks for.
set -uo pipefail

max=${MC_MEMORY_MAX:-12G}
cg=/sys/fs/cgroup/mc-capped

sudo mkdir -p "$cg"
echo "$max" | sudo tee "$cg/memory.max" >/dev/null
echo 0 | sudo tee "$cg/memory.swap.max" >/dev/null
echo 10 | sudo tee "$cg/cpu.weight" >/dev/null
echo 4096 | sudo tee "$cg/pids.max" >/dev/null

# The shell moves itself in and becomes the command, so all it starts is in here too.
bash -c 'echo $$ | sudo tee "$0/cgroup.procs" >/dev/null && exec "$@"' "$cg" "$@"
status=$?

peak=$(($(cat "$cg/memory.peak") / 1048576))
ooms=$(awk '$1 == "oom_kill" { print $2 }' "$cg/memory.events")
echo "mc-capped: exit $status, memory peaked at ${peak}M of $max, tasks at $(cat "$cg/pids.peak" 2>/dev/null) of 4096"
if [ "${ooms:-0}" -gt 0 ]; then
  echo "::error::the run reached its $max memory cap and the kernel killed $ooms of its processes; the OOM report follows"
  sudo dmesg | grep -A 60 'invoked oom-killer' | tail -n 120
  [ "$status" = 0 ] && status=1
fi
refused=$(awk '$1 == "max" { print $2 }' "$cg/pids.events")
if [ "${refused:-0}" -gt 0 ]; then
  echo "::error::the run reached its 4096-task cap and $refused forks were refused"
  [ "$status" = 0 ] && status=1
fi

# What the run left behind (orphaned children of a killed VM) goes with it.
echo 1 | sudo tee "$cg/cgroup.kill" >/dev/null
exit "$status"
