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
# - Time, memory, disk and sockets the runner needs. A watchdog notes the run's progress
#   every MC_PROGRESS_EVERY seconds (five minutes), and stops the run with a report of
#   what it was doing when it reaches MC_DEADLINE seconds (set under the step's limit,
#   which would otherwise end it from the runner), or before it leaves the runner under
#   1 GiB of memory or of disk, stalls on memory at its cap half of a minute, or holds
#   20,000 TCP sockets. The report names the tests started and not done when the run
#   writes HAL_C2_TEST_TRACE (HalC2.Test.TraceFormatter). The scenario shard holding
#   mc/platform took runners down, logs and all, every main check since 2026-12-14
#   (#2579), so the notes and the report also go to a check run (MC_REPORT_TOKEN), which
#   GitHub keeps when it loses the runner. Those notes stop when it is lost, as the
#   watchdog is the runner's: runner-guard.sh watches the runner's processes as root
#   beside it, and posts what ended them, with the signals they were sent and by whom.
# The cgroup's setup fails the step when it doesn't take: round one's cap was never seen
# to apply.
set -uo pipefail

max=${MC_MEMORY_MAX:-12G}
tasks=4096
root=${MC_CGROUP_ROOT:-/sys/fs/cgroup}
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
  rm -f "$notes/${old##*/}".guard{,.log,.report}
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

deadline=${MC_DEADLINE:-0}
every=${MC_PROGRESS_EVERY:-300}
trace=${HAL_C2_TEST_TRACE:-}
stopped=$(mktemp)
# The watchdog stops the run with a plain write: sudo in the way of the kill is one more
# thing that can hang or fail just when the runner is short of something.
sudo chown "$(id -u)" "$cg/cgroup.kill" || fail "can't hand $cg/cgroup.kill to $(id -un)"
# A lost runner takes the step's log and summary with it, and the annotations of every
# step, ended or not; what reached GitHub through its API stays (a probe, #2579). With
# MC_REPORT_TOKEN (checks: write), the watchdog keeps its notes, and the report of a run
# it stops, in a check run of their own named MC_REPORT_NAME. The run doesn't get the
# token.
token=${MC_REPORT_TOKEN:-}
unset MC_REPORT_TOKEN
notes_log=$(mktemp)
check=$(mktemp)
# Adds $2 to the notes and posts them all under the title $1, the first time creating
# the check run. Bounded, and silent on the step's output: a failure is a note.
post() {
  printf '%s\n' "$2" >>"$notes_log"
  [ -n "$token" ] || return 0
  local body id url=${GITHUB_API_URL:-https://api.github.com}/repos/${GITHUB_REPOSITORY:-}/check-runs
  id=$(cat "$check")
  # Only a new check run names its commit: an update that does is refused (422).
  body=$(jq -n --rawfile notes "$notes_log" --arg name "${MC_REPORT_NAME:-mc-capped}" \
    --arg sha "${GITHUB_SHA:-}" --arg title "$1" --arg new "${id:+no}" '
      {status: "completed", conclusion: "neutral",
       output: {title: $title, summary: ("```\n" + $notes[-60000:] + "```")}}
      + if $new == "" then {name: $name, head_sha: $sha} else {} end')
  # The token goes in through a config, not an argument the run's processes could read,
  # and the body on stdin, as notes near 60k characters are past what one argument holds.
  set -- -fsS --max-time 10 -H "Accept: application/vnd.github+json" \
    -H "Content-Type: application/json" --data-binary @-
  if [ -z "$id" ]; then
    curl "$@" -K <(printf 'header = "Authorization: Bearer %s"\n' "$token") -X POST "$url" \
      <<<"$body" 2>>"$notes_log" | jq -r '.id // empty' >"$check"
  else
    curl "$@" -K <(printf 'header = "Authorization: Bearer %s"\n' "$token") -o /dev/null \
      -X PATCH "$url/$id" <<<"$body" 2>>"$notes_log"
  fi
}
# The tests the trace shows started and not done, longest running first.
running() {
  [ -n "$trace" ] && [ -f "$trace" ] || return 0
  awk -F'\t' -v now="$(date +%s)" '
    $1 == "start" { key = $3 FS $4 FS $5; since[key] = $2 }
    $1 == "done" { delete since[$5 FS $6 FS $7] }
    END { for (key in since) { split(key, f, FS); printf "%6ds %s %s [%s]\n", now - since[key], f[2], f[3], f[1] } }
  ' "$trace" | sort -rn
}
# How many tests the trace shows failed (or invalid, as a failed setup_all leaves them).
failed() {
  [ -n "$trace" ] && [ -f "$trace" ] || {
    echo 0
    return
  }
  awk -F'\t' '$1 == "done" && $4 != "passed" { n++ } END { print n + 0 }' "$trace"
}
# Names the tests the trace shows failed, numbers $1 to $2 (all) in the order they did,
# by file:line and name, at most 20 of them: the scenarios a lost runner's log took with
# it (#2579).
failures() {
  [ -n "$trace" ] && [ -f "$trace" ] || return 0
  awk -F'\t' -v from="${1:-1}" -v to="${2:-0}" -v most=20 '
    $1 == "done" && $4 != "passed" && ++n >= from && (to == 0 || n <= to) && ++shown <= most {
      print substr("mc-capped: " $4 " " $5 " " $7, 1, 300)
    }
    END { if (shown > most) printf "mc-capped: and %d more failed\n", shown - most }
  ' "$trace"
}
sockets() { cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | grep -vc 'local_address'; }
# Free space on / in MiB, which holds the workspace, the runner and its logs.
disk() { df -Pm / | awk 'NR == 2 { print $4 }'; }
# The share of the last minute in which every task in the run, or on the runner, waited
# on what pressure file $1 names: a run thrashing at its memory cap leaves the runner's
# memory free while it floods the disk. 0 on a kernel without pressure stall information.
stall() { awk '$1 == "full" { split($3, a, "="); print int(a[2]) }' "$1" 2>/dev/null || echo 0; }
progress() {
  local tests=
  if [ -n "$trace" ] && [ -f "$trace" ]; then
    tests="$(grep -c '^done' "$trace") tests done"
    tests+=" ($(failed) failed),"
    tests+=" $(running | wc -l) running;"
  fi
  echo "mc-capped: $1 min:${tests:+ $tests}" \
    "memory $(($(cat "$cg/memory.current") / 1048576))M (peak $(($(cat "$cg/memory.peak") / 1048576))M," \
    "stalled $(stall "$cg/memory.pressure")%)," \
    "CPU $(awk '$1 == "usage_usec" { print int($2 / 1000000) }' "$cg/cpu.stat")s," \
    "$(wc -l <"$cg/cgroup.procs") processes, load $(cut -d' ' -f1 /proc/loadavg)," \
    "$(awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo)M available," \
    "IO stalled $(stall /proc/pressure/io)%, $(disk)M free on /, $(sockets) TCP sockets"
}
# Stops the run with what it was doing, for a run that would otherwise take the runner
# or the step's limit with it, and its log too.
stop_run() {
  local procs report sockets_now
  echo "$1" >"$stopped"
  # The watchdog ends once it has stopped the run, which is no loss for the guard to report.
  rm -f "$guard"
  # Read before the kill, but bounded: reading a process's command line waits on its
  # memory map, which a process stuck in reclaim holds.
  procs=$(timeout -k 1 10 ps -o pid,ppid,etimes,time,rss,args --sort=-time \
    -p "$(paste -sd, "$cg/cgroup.procs")" | cut -c1-160 | head -n 25)
  report=$(
    echo "mc-capped: the run $1, and was stopped."
    progress "$(((SECONDS - started) / 60))"
  )
  sockets_now=$(timeout -k 1 10 ss -s)
  # The kill comes before anything is posted or printed, and what is printed is bounded:
  # the step's output is a pipe the runner reads, and one that stopped reading would
  # hold the report.
  echo 1 >"$cg/cgroup.kill"
  report=$(
    echo "$report"
    failures
    echo "mc-capped: the tests still running, longest first:"
    running | head -n 25
    echo "mc-capped: the run's processes by CPU time:"
    echo "$procs"
    echo "mc-capped: the machine's sockets:"
    echo "$sockets_now"
  )
  post "Stopped: the run $1" "$report"
  {
    echo "::error::mc-capped: the run $1; stopped it. What it was doing:"
    echo "$report"
    echo "mc-capped: the slowest tests done:"
    [ -n "$trace" ] && [ -f "$trace" ] && awk -F'\t' '$1 == "done" { printf "%8d ms %s %s %s [%s]\n", $3, $4, $6, $7, $5 }' "$trace" | sort -rn | head -n 20
    echo "mc-capped: every test still running:"
    running
  } | timeout -k 1 30 cat
}
started=$SECONDS
watch() {
  local elapsed avail free stalled line now noted=0 next=$every sleeper=
  # Told to stop, it finishes the step it is on (each is bounded), so a post in flight
  # still fills $check; only its sleep, which it waits on, gives way at once, and goes
  # with it rather than hold the step's output open.
  trap '[ -n "$sleeper" ] && kill "$sleeper" 2>/dev/null; exit 0' TERM
  while sleep 15 & sleeper=$!; wait "$sleeper"; do
    sleeper=
    elapsed=$((SECONDS - started))
    avail=$(awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo)
    free=$(disk)
    stalled=$(stall "$cg/memory.pressure")
    if [ "$deadline" -gt 0 ] && [ "$elapsed" -ge "$deadline" ]; then
      stop_run "reached its ${deadline}s deadline"
      return
    elif [ "$avail" -lt 1024 ]; then
      stop_run "left the runner ${avail}M of memory"
      return
    elif [ "$free" -lt 1024 ]; then
      stop_run "left ${free}M free on /"
      return
    elif [ "$stalled" -ge 50 ]; then
      stop_run "stalled on memory ${stalled}% of the last minute"
      return
    elif [ "$(sockets)" -gt 20000 ]; then
      stop_run "holds $(sockets) TCP sockets"
      return
    fi
    if [ "$elapsed" -ge "$next" ]; then
      # Each note names the tests that failed since the one before, so the notes name
      # every failure once, as it happens, and the tests running now: a runner lost
      # mid-test leaves only the last note to say what took it.
      now=$(failed)
      line=$(
        [ "$next" = "$every" ] && [ -f "$trace" ] && awk -F'\t' '$1 == "seed" { print "mc-capped: seed " $2 }' "$trace"
        progress $((elapsed / 60))
        [ "$now" -gt "$noted" ] && failures $((noted + 1)) "$now"
        running | head -n 3 | cut -c1-300 | sed 's/^ */mc-capped: running /'
      )
      noted=$now
      post "Running: $((elapsed / 60)) min" "$line"
      # Through a bounded writer, so that a runner that stopped reading can't hold the
      # watchdog here, short of its kill.
      echo "$line" | timeout -k 1 10 cat
      next=$((next + every))
    fi
  done
}

# In a session of its own, outside the run's cgroup: only a signal to every process of
# the user (`kill -1`) or to it by pid reaches it.
setsid sleep 86400 &
apart=$!
echo "$apart" >"$notes/${cg##*/}.apart"
pids=$(mktemp)

# Removed when the run is over, which ends the guard.
guard=$notes/${cg##*/}.guard
touch "$guard"

# The watchdog runs outside the cgroup, beside the run; the run stays in the foreground,
# as a background job would ignore SIGINT and pass that on to every program it starts.
watch &
watchdog=$!

# The guard watches the watchdog, the sentinel apart and every process from this shell up
# to the runner's agent. It runs as root in a session of its own, which nothing of the
# runner's user can signal, and sudo leaves at once (`setsid -f`), so that no signal it
# relays reaches the guard.
guarded=$watchdog,$apart
p=$$
while [ -n "$p" ] && [ "$p" -gt 1 ]; do
  guarded+=,$p
  p=$(awk '/^PPid:/ { print $2 }' "/proc/$p/status" 2>/dev/null)
done
echo "mc-capped: the guard watches $guarded"
# The log is this shell's to write, not root's.
# shellcheck disable=SC2024
printf '%s\n' "$token" | sudo env GITHUB_SHA="${GITHUB_SHA:-}" GITHUB_API_URL="${GITHUB_API_URL:-}" \
  GITHUB_REPOSITORY="${GITHUB_REPOSITORY:-}" setsid -f "$(dirname "$0")/runner-guard.sh" "$guard" \
  "$guarded" "$trace" "Runner lost (${MC_REPORT_NAME:-mc-capped})" >"$guard.log" 2>&1 ||
  echo "::warning::mc-capped: the runner guard didn't start: $(cat "$guard.log")"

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
rm -f "$guard"
# A guard that saw a process go mid-run left its report here too; PR runs post none.
[ -s "$guard.report" ] && cat "$guard.report"
rm -f "$guard".{log,report}
# A watchdog that stopped the run reports after its kill, so it is let finish; any other
# ends once the step it is on, such as a post, has.
[ -s "$stopped" ] || kill "$watchdog" 2>/dev/null
wait "$watchdog" 2>/dev/null
snapshot after
# The watchdog's kill took the run's sentinel with the rest, and fails the run through its
# status. A run that ended well just before the kill keeps its 0.
stopped_why=$(cat "$stopped")
rm -f "$stopped"
[ -s "$check" ] && post "Ended: exit $status" "$(
  echo "mc-capped: the run ended with exit $status${trace:+, $(failed) tests failed}"
  failures
)"
rm -f "$check" "$notes_log"

beside=$(cat "$pids")
if [ -z "$stopped_why" ] && [ -n "$beside" ] && ! alive "$beside"; then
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
