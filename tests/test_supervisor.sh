#!/bin/bash
#
# tests/test_supervisor.sh — the guard supervision: registration, restart of dead
# guards, liveness of live ones, and the SIGALRM-ignore that keeps a guard alive
# under bash 3.2's read -t races (all three daemons were once lost to
# "Alarm clock: 14" within a minute of startup while the main script kept going)
#
# No root required, never touches the real routing table or system state:
# RESOLVER_DIR, STATE_DIR and COEXISTING_CONFIG all point to temp files.
# Run with: bash tests/test_supervisor.sh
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

is() { # is <expected output> <command...>: passes when the command prints exactly that
  local expect="$1" got; shift
  got="$("$@")"
  [ "$got" = "$expect" ]
}

holds() { # holds <bash expression>: passes when the expression is true
  eval "$1"
}

echo "== Syntax checks =="
t 0 "shared library bash -n" bash -n "$LIB"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test_supervisor.XXXXXX")" || exit 1
trap 'rm -rf "$TMP_DIR"' EXIT
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"   # hide real netbird and friends

TEST_CONFIG="$TMP_DIR/config.sh"
cat > "$TEST_CONFIG" <<'EOF'
PINNED_PROTECTED_ROUTES=()
GP_DNS_SERVERS=(192.0.2.53)
GP_INTERNAL_DOMAINS=()
GP_IF_IP_PATTERN=
EOF
export COEXISTING_CONFIG="$TEST_CONFIG"

# STATE_DIR is a sourcing precondition of the shared library
STATE_DIR="$TMP_DIR/state"
RESOLVER_DIR="$TMP_DIR/resolver"
mkdir -p "$STATE_DIR" "$RESOLVER_DIR"

# shellcheck source=/dev/null
source "$LIB"
echo "Loaded OK"

echo ""
echo "== the SIGALRM-ignore that keeps the guards alive =="
alrm_ignored() { # a stray SIGALRM (bash 3.2's read -t race) must not kill a guard:
  # a trapped subshell survives it and finishes its work; an untrapped one dies
  # with "Alarm clock" and produces no output
  ( _guard_shell_init; sleep 1.5; echo alive ) &
  local sub=$!
  sleep 0.3
  kill -ALRM "$sub" 2>/dev/null
  wait "$sub"
}
t 0 "a stray SIGALRM to a guard subshell is ignored, and its work goes on" \
  is alive alrm_ignored

echo ""
echo "== register_guard_watch =="
register_dedup() (
  GUARD_WATCHES=" "
  register_guard_watch "$TMP_DIR/a.pid" start_a
  register_guard_watch "$TMP_DIR/a.pid" start_a
  [ "$GUARD_WATCHES" = " $TMP_DIR/a.pid|start_a " ]
)
t 0 "a guard registers itself once, even when started twice" register_dedup

register_two() (
  GUARD_WATCHES=" "
  register_guard_watch "$TMP_DIR/a.pid" start_a
  register_guard_watch "$TMP_DIR/b.pid" start_b
  [ "$GUARD_WATCHES" = " $TMP_DIR/a.pid|start_a $TMP_DIR/b.pid|start_b " ]
)
t 0 "two guards both stay on the watch list" register_two

echo ""
echo "== supervise_guards =="
restarted_log="$TMP_DIR/restart.log"
start_route_guard() { echo "route" >> "$restarted_log"; sleep 30 & echo $! > "$TMP_DIR/route.pid"; return 0; }
start_dns_guard()    { echo "dns"    >> "$restarted_log"; sleep 30 & echo $! > "$TMP_DIR/dns.pid";  return 0; }
kill_started() { # the fakes leave short-lived sleeps behind: clean them up
  [ -f "$TMP_DIR/route.pid" ] && kill "$(cat "$TMP_DIR/route.pid")" 2>/dev/null
  [ -f "$TMP_DIR/dns.pid" ] && kill "$(cat "$TMP_DIR/dns.pid")" 2>/dev/null
  return 0
}

no_watch_no_op() (
  GUARD_WATCHES=" "
  supervise_guards
  [ ! -e "$restarted_log" ]
)
t 0 "nothing registered: supervision is a no-op" no_watch_no_op

restarts_dead() (
  GUARD_WATCHES=" "
  ( exit 0 ) & dead=$!; wait "$dead"        # a pid that is certainly gone
  echo "$dead" > "$TMP_DIR/route.pid"
  register_guard_watch "$TMP_DIR/route.pid" start_route_guard
  register_guard_watch "$TMP_DIR/dns.pid" start_dns_guard   # no pidfile at all yet
  supervise_guards
  [ "$(grep -c . "$restarted_log")" = 2 ] \
    && [ "$(cat "$TMP_DIR/route.pid")" != "$dead" ] \
    && kill -0 "$(cat "$TMP_DIR/route.pid")" 2>/dev/null \
    && kill -0 "$(cat "$TMP_DIR/dns.pid")" 2>/dev/null
)
rc=$?; kill_started
t "$rc" "a dead guard and a never-started one are both restarted" true

skips_alive() (
  GUARD_WATCHES=" "
  : > "$restarted_log"
  echo $$ > "$TMP_DIR/route.pid"            # this very subshell: certainly alive
  register_guard_watch "$TMP_DIR/route.pid" start_route_guard
  register_guard_watch "$TMP_DIR/dns.pid" start_dns_guard
  sleep 30 & echo $! > "$TMP_DIR/dns.pid"
  supervise_guards
  local rc=0
  [ -s "$restarted_log" ] && rc=1
  kill "$(cat "$TMP_DIR/dns.pid")" 2>/dev/null
  return "$rc"
)
t 0 "live guards are left alone" skips_alive

survives_set_e() (
  set -euo pipefail
  GUARD_WATCHES=" "
  ( exit 0 ) & dead=$!; wait "$dead"
  echo "$dead" > "$TMP_DIR/route.pid"
  register_guard_watch "$TMP_DIR/route.pid" start_route_guard
  supervise_guards
  kill "$(cat "$TMP_DIR/route.pid")" 2>/dev/null
  echo ok
)
t 0 "the whole path survives set -euo pipefail" survives_set_e

echo ""
echo "== idle_with_supervision =="
idle_returns_on_dead_watch() (
  ( exit 0 ) & dead=$!; wait "$dead"
  idle_with_supervision "$dead"             # a dead watch-pid: return at once, no sleep
  echo returned
)
t 0 "a dead watch-pid returns at once instead of idling" idle_returns_on_dead_watch

echo ""
echo "Results: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
