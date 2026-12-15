#!/bin/bash
#
# tests/test_lint.sh — structural checks that need no mocks and no execution:
# small failure modes with large consequences, caught by looking at the text.
# Run with: bash tests/test_lint.sh
#
# When invoked via `sh`, re-exec into bash (process substitution etc.)
if ! eval '( : < <(:) )' 2>/dev/null; then
  exec bash "$0" "$@"
fi

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SH="$REPO_DIR/vpn-coexisting-shared.sh"
BROOK_CHANNEL="$REPO_DIR/channels/brook.sh"
TS_CHANNEL="$REPO_DIR/channels/tailscale.sh"
ENTRY="$REPO_DIR/multiple-vpn-coexisting.sh"

PASS=0
FAIL=0

ok()  { PASS=$((PASS + 1)); echo "PASS  $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; }

absent() { # absent <description> <ERE> <files...>
  local desc="$1" pat="$2" hits
  shift 2
  hits=$(grep -nE -- "$pat" "$@" 2>/dev/null || true)
  if [ -z "$hits" ]; then
    ok "$desc"
  else
    bad "$desc"
    printf '%s\n' "$hits" | head -5 | sed 's/^/      /'
  fi
}

present() { # present <description> <ERE> <files...>
  local desc="$1" pat="$2"
  shift 2
  if grep -qE -- "$pat" "$@" 2>/dev/null; then
    ok "$desc"
  else
    bad "$desc (pattern: $pat)"
  fi
}

body_has() { # body_has <description> <file> <function name> <ERE>
  local desc="$1" file="$2" fn="$3" pat="$4" body
  body=$(awk "/^${fn}\\(\\) \\{/,/^\\}/" "$file" 2>/dev/null || true)
  if printf '%s' "$body" | grep -qE -- "$pat"; then
    ok "$desc"
  else
    bad "$desc (body of $fn lacks: $pat)"
  fi
}

for f in "$SH" "$ENTRY" "$BROOK_CHANNEL" "$TS_CHANNEL"; do
  [ -f "$f" ] || { echo "Error: $f not found"; exit 1; }
done

echo "== A foreground sleep would defer the INT/TERM/EXIT traps =="
# bash runs no trap while it waits out a foreground command, so `kill <pid>` on
# the main script would sit there without cleaning anything up. The idle wait
# must be `sleep <n> & wait`, which a signal interrupts at once (measured on
# the bash 3.2 of macOS)
absent "no \`while true; do sleep ...\; done\` loop anywhere"        'while +true; *do +sleep' "$SH" "$ENTRY" "$BROOK_CHANNEL" "$TS_CHANNEL"
present "the supervised idle loop waits out a background sleep (traps run at once)" \
  'sleep "\$SUPERVISOR_INTERVAL" & wait "\$!"' "$SH"
absent "no channel-owned 86400 idling remains (supervision owns the idle wait)" \
  'sleep 86400 & wait' "$BROOK_CHANNEL" "$TS_CHANNEL"

echo ""
echo "== Every guard subshell owns its route monitor, and cleans it up =="
body_has "the route guard subshell installs the TERM/EXIT traps"   "$SH"    "start_route_guard"    "_guard_shell_init"
body_has "the DNS guard subshell installs the TERM/EXIT traps"     "$SH"    "start_dns_guard"      "_guard_shell_init"
body_has "the endpoint guard subshell installs the TERM/EXIT traps" "$BROOK_CHANNEL" "start_endpoint_guard" "_guard_shell_init"
body_has "the guard init traps TERM so the EXIT trap runs"          "$SH"    "_guard_shell_init"    "exit 143"
body_has "the guard init ignores stray SIGALRM (bash 3.2 read -t race)" "$SH" "_guard_shell_init"   "trap '' ALRM"
body_has "the EXIT trap stops the monitor"                          "$SH"    "_route_monitor_close" "kill"
body_has "the route guard registers for supervision"                "$SH"    "start_route_guard"    "register_guard_watch"
body_has "the DNS guard registers for supervision"                  "$SH"    "start_dns_guard"      "register_guard_watch"
body_has "the endpoint guard registers for supervision"             "$BROOK_CHANNEL" "start_endpoint_guard" "register_guard_watch"
body_has "the idle loop runs the guard supervision"                 "$SH"    "idle_with_supervision" "supervise_guards"
body_has "channel_watch supervises the guards (brook)"              "$BROOK_CHANNEL" "channel_watch"        "idle_with_supervision"
body_has "channel_watch supervises the guards (tailscale)"          "$TS_CHANNEL"   "channel_watch"        "idle_with_supervision"

echo ""
echo "== Every exec with a redirection only must not carry a permanent one =="
# `exec fd<x 2>/dev/null` makes the stderr redirect PERMANENT for the shell,
# silencing every later error message. The close wraps it in a group instead
body_has "the monitor's descriptor is closed inside a group" "$SH" "_route_monitor_close" '\{ exec [0-9]+<&-; \}'
absent "no bare \`exec fd<... 2>...\` anywhere"                      'exec +[0-9]+[<>][^ ]* +2>' "$SH"

echo ""
echo "== The single entry, and what must stay gone =="
present "the shared check exists"                          'refuse_if_sibling_running\(\) \{' "$SH"
present "the entry refuses live legacy-checkout runs"  'refuse_if_sibling_running' "$ENTRY"
present "channel-less non-proxy mode exists (coexistence runs without --channel)" \
  'CHANNEL="coexistence"' "$ENTRY"
present "proxy mode without a channel errors out with guidance" \
  'Proxy mode needs an outer channel' "$ENTRY"
present "the built-in channel-less mode supervises the guards" \
  'channel_watch\(\) \{ idle_with_supervision' "$ENTRY"
absent "no hosts-writing DNS guard remains (resolver is the only mode)" \
  'update_hosts|GP_DNS_GUARD_MODE|HOSTS_MARKER|clean_hosts' "$SH"
body_has "cleanup judges a delete by route's output, not its exit code" \
  "$SH" "delete_protected_routes" '"\$out" = "delete host \$ip"'
body_has "cleanup reads only the pin record, never the DNS" \
  "$SH" "delete_protected_routes" 'protected_routes.pinned'

echo ""
echo "Results: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
