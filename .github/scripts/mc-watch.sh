#!/usr/bin/env bash
# Runs an MC test command so that a run which hangs or eats the runner still leaves a
# diagnosis: `mc-watch.sh <command>...`, with ERL_CRASH_DUMP set.
#
# Two ways a run went wrong on CI (#2675):
# - The BEAM hangs. Past MC_WATCH_DEADLINE (30m) `timeout` sends it SIGUSR1, so it writes
#   ERL_CRASH_DUMP (every process with its stack and message queue) and exits.
# - The runner itself goes silent: memory runs out, the box thrashes, and neither the
#   step's nor the job's timeout leaves a log. So every MC_WATCH_INTERVAL seconds this
#   reads the free memory and disk, and when either falls under its floor it prints the
#   top processes and sends the BEAM SIGUSR1 while the machine can still write and upload
#   the dump. Samples go to the step log only when they move, and all of them to
#   MC_WATCH_LOG, which is uploaded with the dump.
#
# The BEAM is `timeout`'s child: `mix` is `env elixir`, which execs `erl`, which execs
# `erlexec`, which execs `beam.smp`, all in one pid.
set -uo pipefail

deadline=${MC_WATCH_DEADLINE:-30m}
interval=${MC_WATCH_INTERVAL:-5}
min_mem_mb=${MC_WATCH_MIN_MEM_MB:-1536}
min_disk_mb=${MC_WATCH_MIN_DISK_MB:-2048}
artifact=${MC_WATCH_ARTIFACT:-the crash dump artifact}
log=${MC_WATCH_LOG:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/mc-watch.log}
disk=${RUNNER_TEMP:-$PWD}
tripped=$log.tripped
rm -f "$tripped"

meminfo() { awk -v k="$1:" '$1 == k { print int($2 / 1024) }' /proc/meminfo; }

top_processes() { ps -eo pid,ppid,rss,etimes,comm,args --sort=-rss | head -n "${1:-12}" | cut -c1-200; }

watch() {
  local tpid=$1 beam="" last_avail=-1 last_swap=-1 last_print=0 now avail swap free_disk line top
  while kill -0 "$tpid" 2>/dev/null; do
    [ -n "$beam" ] || read -r beam _ <"/proc/$tpid/task/$tpid/children" 2>/dev/null
    now=$(date +%s)
    avail=$(meminfo MemAvailable)
    swap=$(($(meminfo SwapTotal) - $(meminfo SwapFree)))
    free_disk=$(df -Pm "$disk" | awk 'NR == 2 { print $4 }')
    top=$(ps -eo rss,comm --sort=-rss | awk 'NR > 1 && NR <= 4 { printf " %s=%dM", $2, $1 / 1024 }')
    line="mc-watch $(date -u +%T) available=${avail}M swap=${swap}M disk=${free_disk}M top:$top"
    echo "$line" >>"$log"
    # The step log gets a line when memory or swap moved by 512M, and once a minute.
    if [ $((avail - last_avail)) -ge 512 ] || [ $((last_avail - avail)) -ge 512 ] \
      || [ $((swap - last_swap)) -ge 512 ] || [ $((last_swap - swap)) -ge 512 ] \
      || [ $((now - last_print)) -ge 60 ]; then
      echo "$line"
      last_avail=$avail last_swap=$swap last_print=$now
    fi
    if [ -n "$beam" ] && [ ! -e "$tripped" ] \
      && { [ "$avail" -lt "$min_mem_mb" ] || [ "$free_disk" -lt "$min_disk_mb" ]; }; then
      echo "available=${avail}M disk=${free_disk}M" >"$tripped"
      { echo "mc-watch: under the floor (memory ${min_mem_mb}M, disk ${min_disk_mb}M); SIGUSR1 to the BEAM, pid $beam"
        top_processes 15; } | tee -a "$log"
      kill -USR1 "$beam"
    fi
    sleep "$interval"
  done
}

timeout --signal=USR1 --kill-after=60 "$deadline" "$@" &
tpid=$!
watch "$tpid" &
wpid=$!
trap 'kill "$wpid" 2>/dev/null' EXIT
wait "$tpid"
status=$?
kill "$wpid" 2>/dev/null
wait "$wpid" 2>/dev/null

if [ -e "$tripped" ]; then
  echo "::error::the runner ran low ($(cat "$tripped")), so the BEAM was made to dump; see $artifact"
elif [ "$status" = 124 ]; then
  echo "::error::the run hung past $deadline; the BEAM's crash dump is $artifact"
fi
exit "$status"
