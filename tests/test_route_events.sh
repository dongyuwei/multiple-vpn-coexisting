#!/bin/bash
#
# tests/test_route_events.sh — unit tests for waiting on routing-table changes:
#   wait_route_event in vpn-coexisting-shared.sh, which is how every guard
#   decides when its next round runs
#
# No root required, never touches the real system:
#   - a mock `route` on PATH answers "route -n monitor" with whatever a test
#     drops into a spool directory (the real one prints a few lines per change
#     of the routing table)
#   - one scenario uses the REAL route monitor: an unprivileged lookup that
#     misses ("route -n get -ifscope lo0 <address>") makes the kernel report
#     on its routing socket and changes nothing — that report is the event
#   - STATE_DIR / COEXISTING_CONFIG use a mktemp temp directory, cleaned up on exit
# Run with: bash tests/test_route_events.sh
#
# A scenario runs like a guard subshell: in the background, under
# `set -euo pipefail` — so a path that would kill a guard shows up as a
# scenario that died. Times are whole seconds (bash 3.2 has nothing finer);
# the bounds are wide on purpose
#
# When invoked via `sh`, re-exec into bash (process substitution etc.)
if ! eval '( : < <(:) )' 2>/dev/null; then
  exec bash "$0" "$@"
fi

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="$REPO_DIR/vpn-coexisting-shared.sh"
[ -f "$LIB" ] || { echo "Error: $LIB not found"; exit 1; }

PASS=0
FAIL=0

# ===== Test helpers =====

record() { # record <actual rc> <expected rc> <description>
  local rc="$1" expect="$2" desc="$3"
  if [ "$rc" = "$expect" ]; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (rc=$rc, expected=$expect)"
  fi
}

t() { # t <expected rc: 0=pass/1=fail> <description> <command...>
  local expect="$1" desc="$2"; shift 2
  "$@" >/dev/null 2>&1
  record "$?" "$expect" "$desc"
}

is() { # is <description> <actual> <expected>
  local desc="$1"
  if [ "$2" = "$3" ]; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc"
    echo "      expected: $(printf '%s' "$3" | tr '\n' '|')"
    echo "      actual:   $(printf '%s' "$2" | tr '\n' '|')"
  fi
}

within() { # within <description> <min> <max> <seconds>
  if [ "$4" -ge "$2" ] && [ "$4" -le "$3" ]; then
    PASS=$((PASS + 1)); echo "PASS  $1 ($4 s)"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $1 ($4 s, allowed $2-$3)"
  fi
}

# ===== Temporary environment (mktemp isolation, cleaned up on exit) =====

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test_route_events.XXXXXX")" || exit 1
REAL_PATH="$PATH"                 # without the mock below: for the real route(8)
SPOOL="$TMP_DIR/spool"            # what the mock monitor has left to print
cleanup() {
  # A scenario that died before closing its monitor leaves it running
  pkill -f "$TMP_DIR/bin/route" 2>/dev/null
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
mkdir -p "$SPOOL" "$TMP_DIR/bin" "$TMP_DIR/state" "$TMP_DIR/home"
export MOCK_MONITOR_SPOOL="$SPOOL"

# The mock: only what wait_route_event asks of route(8). Each file dropped into
# the spool is one routing message; its lines are what the real monitor prints
# for one, and they come out a moment later (0.1 s)
cat > "$TMP_DIR/bin/route" <<'EOF'
#!/bin/bash
[ "${1:-}" = "-n" ] && [ "${2:-}" = "monitor" ] || { echo "mock route: only -n monitor" >&2; exit 64; }
case "${MOCK_MONITOR_MODE:-}" in
  dead)   exit 1 ;;               # a system where the monitor cannot run
  banner) echo "some banner" ;;   # output that is no event
esac
while :; do
  for f in "$MOCK_MONITOR_SPOOL"/*; do
    [ -e "$f" ] || continue       # nothing spooled: the name is the pattern itself
    /bin/cat "$f"
    /bin/rm -f "$f"
  done
  /bin/sleep 0.1
done
EOF
chmod +x "$TMP_DIR/bin/route"

export PATH="$TMP_DIR/bin:$PATH" STATE_DIR="$TMP_DIR/state" HOME="$TMP_DIR/home"
TEST_CONFIG="$TMP_DIR/config.sh"
cat > "$TEST_CONFIG" <<'EOF'
PINNED_PROTECTED_ROUTES=("203.0.113.10:aws")
GP_DNS_SERVERS=(192.0.2.53)
GP_INTERNAL_DOMAINS=("intranet.example.test")
GP_IF_IP_PATTERN='^10\.0\.'
EOF
export COEXISTING_CONFIG="$TEST_CONFIG"
# shellcheck source=/dev/null
source "$LIB"

# ===== Scenario helpers =====

emit() { # emit <lines...>: what the monitor prints for one routing message
  printf '%s\n' "$@" > "$SPOOL/$RANDOM$RANDOM"
}

now() { date +%s; }

wait_for() { # wait_for <file>: once it has content; false after 10 s
  local i=0
  while [ "$i" -lt 50 ]; do
    [ -s "$1" ] && return 0
    sleep 0.2
    i=$((i + 1))
  done
  return 1
}

start() { # start <scenario function>: like a guard subshell — background, set -euo pipefail
  rm -f "$TMP_DIR/out"
  ( set -euo pipefail; "$1" ) > "$TMP_DIR/out" 2>&1 &
  SCENARIO_PID=$!
}

done_scenario() { # done_scenario <description>: it ended without dying
  local rc=0
  wait "$SCENARIO_PID" 2>/dev/null || rc=$?
  if [ "$rc" -eq 0 ]; then
    record 0 0 "$1"
  else
    record "$rc" 0 "$1 (output: $(tr '\n' '|' < "$TMP_DIR/out"))"
  fi
  # DEBUG=1: what the scenario wrote, assertion by assertion
  [ -z "${DEBUG:-}" ] || sed 's/^/      | /' "$TMP_DIR/out"
}

line() { sed -n "${1}p" "$TMP_DIR/out"; }

differs() { # differs <value> <other>: the value is there, and is not the other
  [ -n "$1" ] && [ "$1" != "$2" ]
}

# One routing message as the real monitor prints it: a blank line, a header,
# the type, then the addresses (the last of which has no newline of its own
# until the next message)
CHANGE=(
  ""
  "got message of size 128 on Sat Dec 12 22:01:33 2026"
  "RTM_ADD: Add Route: len 128, pid: 501, seq 1, errno 0, flags:<UP,GATEWAY,HOST,DONE>"
  " locks:  inits: "
  "sockaddrs: <DST,GW>"
  " 203.0.113.10 192.0.2.1 "
)

# ===== Scenarios =====

echo "== A quiet table =="
quiet_wait() {
  _guard_shell_init
  local t0
  t0=$(now)
  wait_route_event 3
  echo "$ROUTE_EVENT $(( $(now) - t0 )) trusted=$_ROUTE_MONITOR_TRUSTED"
}
start quiet_wait
done_scenario "no event: the wait survives set -euo pipefail"
read -r EVENT SECS TRUSTED <<< "$(line 1)"
is "no event: the wait ends in a timeout"                      "$EVENT" "timeout"
within "no event: only once the whole interval passed"            3 6 "$SECS"
is "no event seen yet: the monitor is not trusted"             "$TRUSTED" "trusted=0"

echo ""
echo "== A change arrives =="
woken_by_event() {
  _guard_shell_init
  local t0
  t0=$(now)
  wait_route_event 9
  echo "$ROUTE_EVENT $(( $(now) - t0 )) trusted=$_ROUTE_MONITOR_TRUSTED"
}
start woken_by_event
sleep 2                         # past the monitor's first second (see _route_monitor_open)
emit "${CHANGE[@]}"
done_scenario "an event: the wait survives set -euo pipefail"
read -r EVENT SECS TRUSTED <<< "$(line 1)"
is "a change: the wait ends in a change"                      "$EVENT" "change"
within "a change: long before the fallback time (9 s)"           0 7 "$SECS"
is "the monitor delivered an event: it is trusted"            "$TRUSTED" "trusted=1"

echo ""
echo "== A burst of changes =="
one_round_per_burst() {
  _guard_shell_init
  local t0 changes=0
  t0=$(now)
  while [ $(( $(now) - t0 )) -lt 7 ]; do
    wait_route_event 2
    if [ "$ROUTE_EVENT" = change ]; then changes=$(( changes + 1 )); fi
  done
  echo "$changes"
}
start one_round_per_burst
sleep 2
emit "${CHANGE[@]}"; sleep 0.5
emit "${CHANGE[@]}"; sleep 0.5
emit "${CHANGE[@]}"
done_scenario "a burst: the wait survives set -euo pipefail"
is "three messages half a second apart wake the guard once"   "$(line 1)" "1"

echo ""
echo "== The monitor cannot run here =="
no_monitor() {
  _guard_shell_init
  local t0 t1
  t0=$(now)
  wait_route_event 2
  echo "$ROUTE_EVENT $(( $(now) - t0 )) trusted=$_ROUTE_MONITOR_TRUSTED pid=[$_ROUTE_MONITOR_PID] $(( _ROUTE_MONITOR_RETRY_AT - SECONDS ))"
  t1=$(now)
  wait_route_event 2
  echo "$ROUTE_EVENT $(( $(now) - t1 ))"
}
MOCK_MONITOR_MODE=dead; export MOCK_MONITOR_MODE
start no_monitor
done_scenario "a monitor that cannot run: the wait survives set -euo pipefail"
read -r EVENT SECS TRUSTED PID RETRY <<< "$(line 1)"
is "no monitor: the wait falls back to the interval"          "$EVENT" "timeout"
within "... lasting the whole of it"                             2 5 "$SECS"
is "no monitor: nothing is trusted"                           "$TRUSTED$PID" "trusted=0pid=[]"
within "no monitor: it is not tried again at once"               1 60 "$RETRY"
read -r EVENT SECS <<< "$(line 2)"
is "... and the next wait falls back the same way"            "$EVENT" "timeout"
within "... lasting the whole of it too"                         2 4 "$SECS"

echo ""
MOCK_MONITOR_MODE=""; export MOCK_MONITOR_MODE     # the mode is not for the scenarios after
echo "== The monitor exits =="
# This scenario also exercises the close path itself: whatever a monitor's
# death does to this shell — a descriptor left closed or an error output
# lost — shows up here
monitor_exits() {
  _guard_shell_init
  local t0 t1 t2
  t0=$(now)
  wait_route_event 9                                     # woken by the event the test sends
  echo "$_ROUTE_MONITOR_PID" > "$TMP_DIR/pid"
  t1=$(now)
  wait_route_event 8                                     # the test stops the monitor during this one
  echo "$ROUTE_EVENT $(( $(now) - t1 )) pid=[$_ROUTE_MONITOR_PID] trusted=$_ROUTE_MONITOR_TRUSTED"
  t2=$(now)
  wait_route_event 2                                     # starts another monitor
  echo "$ROUTE_EVENT $(( $(now) - t2 )) newpid=$_ROUTE_MONITOR_PID trusted=$_ROUTE_MONITOR_TRUSTED"
}
start monitor_exits
sleep 2
emit "${CHANGE[@]}"
wait_for "$TMP_DIR/pid" || echo "the scenario never wrote its monitor's PID" >&2
kill "$(cat "$TMP_DIR/pid" 2>/dev/null)" 2>/dev/null
done_scenario "the monitor exits mid-wait: the wait survives set -euo pipefail"
read -r EVENT SECS PID TRUSTED <<< "$(line 1)"
is "monitor gone: the wait ends at once, as a timeout"      "$EVENT" "timeout"
within "... without waiting out its interval (8 s)"            0 2 "$SECS"
is "... and the monitor is forgotten, its trust with it"    "$PID$TRUSTED" "pid=[]trusted=0"
read -r EVENT SECS NEWPID TRUSTED <<< "$(line 2)"
is "the wait after that ends in a timeout, on a monitor not yet trusted" "$EVENT $TRUSTED" "timeout trusted=0"
within "... lasting its own interval (2 s) plus the monitor's first"        2 5 "$SECS"
t 0 "... and that monitor is another process"               differs "$NEWPID" "newpid=$(cat "$TMP_DIR/pid")"

echo ""
echo "== The error output survives a monitor's death =="
# The close must not take the guard's stderr with it: an `exec` with only
# redirections makes them permanent, and one stray `2>/dev/null` there once
# silenced every later error message of a guard (its log kept growing empty)
stderr_survives() {
  _guard_shell_init
  wait_route_event 9
  echo "$_ROUTE_MONITOR_PID" > "$TMP_DIR/pid"
  wait_route_event 8
  echo "the guard can still complain after the close" >&2
  echo "$ROUTE_EVENT"
}
rm -f "$TMP_DIR/pid"                     # a stale pid file would have the test kill the wrong monitor
( set -euo pipefail; stderr_survives ) > "$TMP_DIR/out" 2> "$TMP_DIR/err" &
SCENARIO_PID=$!
sleep 2
emit "${CHANGE[@]}"
wait_for "$TMP_DIR/pid" || echo "the scenario never wrote its monitor's PID" >&2
kill "$(cat "$TMP_DIR/pid" 2>/dev/null)" 2>/dev/null
done_scenario "losing the monitor does not lose the guard's error output"
read -r EVENT SECS PID TRUSTED <<< "$(line 1)"
is "the wait after the monitor's death ends as a timeout"    "$EVENT" "timeout"
is "... and stderr still reaches the log"                    "$(cat "$TMP_DIR/err")" "the guard can still complain after the close"

echo ""
echo "== Output that is no event =="
banner_is_no_event() {
  _guard_shell_init
  local t0
  t0=$(now)
  wait_route_event 3
  echo "$ROUTE_EVENT $(( $(now) - t0 )) trusted=$_ROUTE_MONITOR_TRUSTED"
}
MOCK_MONITOR_MODE=banner; export MOCK_MONITOR_MODE
start banner_is_no_event
done_scenario "a monitor with a banner: the wait survives set -euo pipefail"
read -r EVENT SECS TRUSTED <<< "$(line 1)"
is "what a monitor prints at once does not end the wait"     "$EVENT" "timeout"
within "... the whole interval still passes"                    3 6 "$SECS"
is "... and does not make it trusted"                        "$TRUSTED" "trusted=0"

echo ""
echo "== The two intervals =="
two_intervals() {
  _guard_shell_init
  local t0 t1
  t0=$(now)
  wait_route_event 2 5                                   # not trusted yet: the short one
  echo "$ROUTE_EVENT $(( $(now) - t0 ))"
  wait_route_event 3 5                                   # ends in the event the test sends
  echo "$ROUTE_EVENT"
  t1=$(now)
  wait_route_event 2 5                                   # trusted now: the long one
  echo "$ROUTE_EVENT $(( $(now) - t1 ))"
}
MOCK_MONITOR_MODE=""; export MOCK_MONITOR_MODE
start two_intervals
sleep 4.5
emit "${CHANGE[@]}"
done_scenario "untrusted, then trusted: the wait survives set -euo pipefail"
read -r EVENT SECS <<< "$(line 1)"
is "not trusted: the short interval is the whole wait"       "$EVENT" "timeout"
within "... (2 s, not 5)"                                       2 4 "$SECS"
is "the event in between wakes the next wait"                "$(line 2)" "change"
read -r EVENT SECS <<< "$(line 3)"
is "trusted: a quiet wait lasts the fallback interval"       "$EVENT" "timeout"
within "... (5 s, not 2)"                                       5 8 "$SECS"

echo ""
echo "== Stopping a guard =="
stopped_guard() {
  _guard_shell_init
  _route_monitor_open
  echo "$_ROUTE_MONITOR_PID" > "$TMP_DIR/pid"
  wait_route_event 60
  echo "a round ran after the guard was stopped"
}
start stopped_guard
t 0 "the guard has a monitor while it runs"          wait_for "$TMP_DIR/pid"
MP=$(cat "$TMP_DIR/pid" 2>/dev/null)
kill -TERM "$SCENARIO_PID" 2>/dev/null
GONE=1
i=0
while [ "$i" -lt 25 ]; do
  kill -0 "$MP" 2>/dev/null || { GONE=0; break; }
  sleep 0.2
  i=$((i + 1))
done
t 0 "stopping the guard (TERM) stops its monitor too"        [ "$GONE" = 0 ]
rc=0
wait "$SCENARIO_PID" 2>/dev/null || rc=$?
is "the stopped guard exits 143"                              "$rc" "143"
is "... without running another round"                        "$(line 1)" ""

echo ""
echo "== The real route monitor =="
# The kernel reports a lookup that misses on its routing socket, for anyone
# listening: a real routing message, and nothing changed to get it
if [ "$(uname -s)" = Darwin ] && [ -x /sbin/route ]; then
  live_monitor() {
    _guard_shell_init
    PATH="$REAL_PATH"
    local t0
    t0=$(now)
    wait_route_event 12
    echo "$ROUTE_EVENT $(( $(now) - t0 )) trusted=$_ROUTE_MONITOR_TRUSTED"
  }
  start live_monitor
  sleep 3                         # the monitor is up, and its first second is over
  /sbin/route -n get -ifscope lo0 8.8.8.8 >/dev/null 2>&1
  done_scenario "the real monitor: the wait survives set -euo pipefail"
  read -r EVENT SECS TRUSTED <<< "$(line 1)"
  is "a report on the kernel's routing socket ends the wait as a change"      "$EVENT" "change"
  is "... and makes the monitor trusted"                                     "$TRUSTED" "trusted=1"
  if [ "$EVENT" != change ]; then
    echo "      (the kernel reported nothing a guard could hear: on this system the guards will keep polling)"
  else
    within "... well before the fallback time (12 s)"           0 9 "$SECS"
  fi
else
  echo "SKIP  not macOS: the real route monitor is not tried"
fi

echo ""
echo "== Guard supervision: an orphan guard knows its main died =="
is "no MAIN_PID set: the guard runs as before"        "$(unset MAIN_PID; main_gone && echo died || echo runs)" "runs"
is "a live main keeps the guard running"              "$(MAIN_PID=$$; main_gone && echo died || echo runs)" "runs"
is "a dead main is detected"                          "$(MAIN_PID=999999; main_gone && echo died || echo runs)" "died"

echo ""
echo "== _pid_alive: --status sees a root run without sudo =="
false & DEAD_PID=$!; wait "$DEAD_PID" 2>/dev/null
is "our own shell counts as alive"        "$(_pid_alive $$ && echo yes || echo no)" "yes"
is "a reaped PID does not"                "$(_pid_alive "$DEAD_PID" && echo yes || echo no)" "no"

echo ""
echo "Results: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
