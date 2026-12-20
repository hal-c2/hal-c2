#!/usr/bin/env bash
# Watches the runner's own processes from beside an MC test run and says what ended
# them: `sudo runner-guard.sh <stop file> <pids> <trace> <check run name>`, with the
# check-run token (if any) on stdin. mc-capped.sh starts it and removes <stop file>
# when the run is over, which ends it.
#
# The scenario shard holding mc/platform loses its runner mid-run (#2579): the runner's
# agent stops talking to GitHub with memory, disk and sockets healthy, and the log goes
# with it. mc-capped.sh's notes stop at the same moment, as its watchdog is a process of
# the runner's user in the runner's process group, which is what a stray `kill -1` or a
# kill of that group would take. This runs as root, so neither reaches it. The kernel
# notes every signal sent to <pids> (the runner's agent and worker, the step's shell,
# mc-capped.sh and its sentinel) on the signal_generate tracepoint, with the sender. Once
# one of them is gone, this posts which, the signals they got and from whom, the tests
# the run started last (HAL_C2_TEST_TRACE), the processes, the network and the kernel's
# last words to a check run named <name>, retrying for 20 minutes while the network is
# down. A guard that never posts means the machine or its network went.
set -uo pipefail

stop=$1
pids=$2
trace=$3
name=$4
token=
read -r token || true

tracing=/sys/kernel/tracing
event=$tracing/events/signal/signal_generate
traced=
[ -d "$tracing/events" ] || mount -t tracefs nodev "$tracing" 2>/dev/null
if [ -d "$event" ]; then
  # signal_generate's `pid` is the target's; the sender is the line's task.
  filter=$(tr ',' '\n' <<<"$pids" | sed 's/^/pid == /' | paste -sd'|' | sed 's/|/ || /g')
  if echo "$filter" >"$event/filter" && echo 1 >"$event/enable"; then
    traced=1
  fi
fi
quit() {
  if [ -n "$traced" ]; then
    echo 0 >"$event/enable"
    echo 0 >"$event/filter"
  fi
  exit 0
}
trap quit TERM INT

gone=
while sleep 2; do
  [ -e "$stop" ] || quit
  for pid in ${pids//,/ }; do
    [ -e "/proc/$pid" ] || gone+=" $pid"
  done
  [ -n "$gone" ] && break
done

report=$(
  echo "runner-guard: at $(date -u +%T) these of the runner's processes ($pids) are gone:$gone"
  if [ -n "$traced" ]; then
    echo "runner-guard: the signals sent to them (sender, then target):"
    grep -h 'signal_generate' "$tracing/trace" | tail -n 30 | cut -c1-200
  else
    echo "runner-guard: no signal trace on this kernel"
  fi
  echo "runner-guard: the tests last started or done:"
  [ -f "$trace" ] && { grep -m1 '^seed' "$trace"; tail -n 20 "$trace" | cut -c1-250; }
  echo "runner-guard: the processes left:"
  ps --ppid 2 -p 2 --deselect -o pid,ppid,pgid,sid,user,etimes,args --forest | cut -c1-160 | head -n 70
  echo "runner-guard: the network:"
  ip -br addr 2>&1 | head -n 10
  ip route 2>&1 | head -n 10
  echo "runner-guard: the kernel's last lines:"
  dmesg 2>&1 | tail -n 25 | cut -c1-200
)
[ -n "$traced" ] && echo 0 >"$event/enable" && echo 0 >"$event/filter"
echo "$report" >"$stop.report" 2>/dev/null

[ -n "$token" ] || exit 0
body=$(jq -n --arg report "$report" --arg name "$name" --arg sha "${GITHUB_SHA:-}" '
  {name: $name, head_sha: $sha, status: "completed", conclusion: "neutral",
   output: {title: "The runner lost a process", summary: ("```\n" + $report[-60000:] + "\n```")}}')
for _ in $(seq 40); do
  curl -fsS --max-time 10 -o /dev/null -H "Accept: application/vnd.github+json" \
    -H "Content-Type: application/json" --data-binary @- \
    -K <(printf 'header = "Authorization: Bearer %s"\n' "$token") \
    -X POST "${GITHUB_API_URL:-https://api.github.com}/repos/${GITHUB_REPOSITORY:-}/check-runs" \
    <<<"$body" && exit 0
  sleep 30
done
