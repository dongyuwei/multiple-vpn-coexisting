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
BROOK="$REPO_DIR/multiple-vpn-coexisting-brook.sh"
TS="$REPO_DIR/multiple-vpn-coexisting-tailscale.sh"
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

for f in "$SH" "$ENTRY" "$BROOK" "$TS" "$BROOK_CHANNEL" "$TS_CHANNEL"; do
  [ -f "$f" ] || { echo "Error: $f not found"; exit 1; }
done

echo "== A foreground sleep would defer the INT/TERM/EXIT traps =="
# bash runs no trap while it waits out a foreground command, so `kill <pid>` on
# the main script would sit there without cleaning anything up. The idle wait
# must be `sleep <n> & wait`, which a signal interrupts at once (measured on
# the bash 3.2 of macOS)
absent "no \`while true; do sleep ...\; done\` loop anywhere"        'while +true; *do +sleep' \"$SH\" \"$ENTRY\" \"$BROOK\" \"$TS\" \"$BROOK_CHANNEL\" \"$TS_CHANNEL\"
present "the brook channel idles with a background sleep and wait"     'sleep 86400 & wait' "$BROOK_CHANNEL"
present "the tailscale channel idles with a background sleep and wait" 'sleep 86400 & wait' "$TS_CHANNEL"

echo ""
echo "== Every guard subshell owns its route monitor, and cleans it up =="
body_has "the route guard subshell installs the TERM/EXIT traps"   "$SH"    "start_route_guard"    "_guard_shell_init"
body_has "the DNS guard subshell installs the TERM/EXIT traps"     "$SH"    "start_dns_guard"      "_guard_shell_init"
body_has "the endpoint guard subshell installs the TERM/EXIT traps" "$BROOK_CHANNEL" "start_endpoint_guard" "_guard_shell_init"
body_has "the guard init traps TERM so the EXIT trap runs"          "$SH"    "_guard_shell_init"    "exit 143"
body_has "the EXIT trap stops the monitor"                          "$SH"    "_route_monitor_close" "kill"

echo ""
echo "== Every exec with a redirection only must not carry a permanent one =="
# `exec fd<x 2>/dev/null` makes the stderr redirect PERMANENT for the shell,
# silencing every later error message. The close wraps it in a group instead
body_has "the monitor's descriptor is closed inside a group" "$SH" "_route_monitor_close" '\{ exec [0-9]+<&-; \}'
absent "no bare \`exec fd<... 2>...\` anywhere"                      'exec +[0-9]+[<>][^ ]* +2>' "$SH" "$BROOK" "$TS"

echo ""
echo "== The single entry, and the wrappers that forward to it =="
present "the shared check exists"                          'refuse_if_sibling_running\(\) \{' "$SH"
present "the entry refuses live legacy-checkout runs"  'refuse_if_sibling_running' "$ENTRY"
present "the brook wrapper forwards with --channel brook"      'exec bash ./multiple-vpn-coexisting.sh --channel brook "\$@"' "$BROOK"
present "the tailscale wrapper forwards with --channel tailscale" 'exec bash ./multiple-vpn-coexisting.sh --channel tailscale "\$@"' "$TS"

echo ""
echo "Results: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
