#!/bin/bash
#
# tests/test_tailscale_channel.sh — unit tests for the Tailscale channel module
# (channels/tailscale.sh): interface detection and server-route withdrawal
#
# No root required, never touches the real system or any ssh host:
#   - ifconfig is a shell function painting documentation-address interfaces
#   - sg_ssh is overridden to run the remote script locally, with a fake `tailscale`
#     on PATH recording its arguments — so withdraw_server_routes' remote script runs
#     as-is, against a mocked server state
#   - STATE_DIR / COEXISTING_CONFIG use a mktemp temp directory, cleaned up on exit
# Run with: bash tests/test_tailscale_channel.sh
#
# Like the shared library, this script relies on bash features (process substitution);
# when invoked via `sh`, it re-execs itself into bash automatically
if ! eval '( : < <(:) )' 2>/dev/null; then
  exec bash "$0" "$@"
fi

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="$REPO_DIR/vpn-coexisting-shared.sh"
MODULE="$REPO_DIR/channels/tailscale.sh"
[ -f "$LIB" ] || { echo "Error: $LIB not found" >&2; exit 1; }
[ -f "$MODULE" ] || { echo "Error: $MODULE not found" >&2; exit 1; }

PASS=0
FAIL=0
is() { # is <description> <actual> <expected>
  local desc="$1" actual="$2" expect="$3"
  if [ "$actual" = "$expect" ]; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc"
    echo "      expected: $expect"
    echo "      actual:   $actual"
  fi
}

# ===== Temporary environment =====

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test_tailscale.XXXXXX")" || exit 1
trap 'rm -rf "$TMP_DIR"' EXIT
STATE_DIR="$TMP_DIR/state"
mkdir -p "$STATE_DIR"
TEST_CONFIG="$TMP_DIR/config.sh"
cat > "$TEST_CONFIG" <<'EOF'
GP_DNS_SERVERS=(192.0.2.53)
GP_INTERNAL_DOMAINS=()
PINNED_PROTECTED_ROUTES=()
GP_IF_IP_PATTERN=''
VPN_BASE="endpoint.example.com"
SG_SSH="user@100.x.x.x"
EOF

export STATE_DIR COEXISTING_CONFIG="$TEST_CONFIG"
# shellcheck source=/dev/null
source "$LIB"
# shellcheck source=/dev/null
source "$MODULE"

# ===== Mocked ifconfig (documentation addresses only) =====
# MOCK_IFACES="name=addr ..." (addr "-" = no IPv4); handles both `ifconfig` and
# `ifconfig <name>`, like the real one
MOCK_IFACES=""
ifconfig() {
  local entry name addr
  for entry in $MOCK_IFACES; do
    name="${entry%%=*}"; addr="${entry#*=}"
    if [ $# -gt 0 ] && [ "$1" != "$name" ]; then continue; fi
    printf '%s: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1380\n' "$name"
    [ "$addr" = "-" ] || printf '\tinet %s --> %s netmask 0xffffffff\n' "$addr" "$addr"
    printf '\tinet6 fe80::1234%%%s prefixlen 64 scopeid 0x12\n' "$name"
    [ $# -gt 0 ] && return 0
  done
  [ $# -eq 0 ] || return 1
}

# ===== detect_tailscale_if =====

MOCK_IFACES="utun3=100.64.0.2 utun5=100.99.1.1 utun7=192.0.2.1 en0=192.0.2.10"
is "T1 lowest-numbered CGNAT utun wins" "$(detect_tailscale_if)" "utun3"
MOCK_IFACES="utun9=100.120.0.5 utun12=192.0.2.1"
is "T2 100.120.x counts as CGNAT" "$(detect_tailscale_if)" "utun9"
MOCK_IFACES="utun7=192.0.2.1 en0=192.0.2.10"
is "T3 no CGNAT interface -> empty" "$(detect_tailscale_if)" ""
MOCK_IFACES="utun2=- utun8=-"
is "T4 a utun without IPv4 is skipped" "$(detect_tailscale_if)" ""

# ===== withdraw_server_routes =====
# sg_ssh runs the remote script locally: `bash -s -- "$ours"` with the heredoc as stdin.
# The remote `tailscale` is a fake on PATH recording every call to TS_LOG
TS_LOG="$TMP_DIR/ts_calls"
FAKEBIN="$TMP_DIR/bin"
mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/tailscale" <<'EOF'
#!/bin/bash
echo "$*" >> "$TS_LOG"
[ "$1 $2" = "debug prefs" ] && cat "$TS_PREFS_FILE"
exit 0
EOF
chmod +x "$FAKEBIN/tailscale"
export TS_LOG TS_PREFS_FILE="$TMP_DIR/prefs.json"
PATH="$FAKEBIN:$PATH"
sg_ssh() { shift 3; bash -s -- "$@"; }   # sg_ssh bash -s -- <routes>

# Server state: two routes this script added last run + two belonging to someone else
printf '%s\n' '{"AdvertiseRoutes": ["192.0.2.10/32", "10.0.0.0/16", "192.0.2.11/32", "0.0.0.0/16"]}' > "$TS_PREFS_FILE"

# The remote script reads the server prefs first; only the write command is asserted
withdraw_calls() { grep -v '^debug prefs$' "$TS_LOG"; }

# W1: no record file -> a no-op, no ssh at all
: > "$TS_LOG"
rm -f "$ADVERTISED_FILE"
withdraw_server_routes >/dev/null 2>&1
is "W1 no record file: rc 0" "$?" "0"
is "W1 no record file: no ssh" "$(withdraw_calls)" ""

# W2: empty record file -> no ssh
: > "$TS_LOG"
: > "$ADVERTISED_FILE"
withdraw_server_routes >/dev/null 2>&1
is "W2 empty record file: no ssh" "$(withdraw_calls)" ""

# W3: our two /32s are withdrawn; the others keep their order and stay
: > "$TS_LOG"
printf '%s\n' "192.0.2.10/32 192.0.2.11/32" > "$ADVERTISED_FILE"
withdraw_server_routes >/dev/null 2>&1
is "W3 withdraw: rc 0" "$?" "0"
is "W3 withdraw: only the others remain" "$(withdraw_calls)" "set --advertise-routes=10.0.0.0/16,0.0.0.0/16"
is "W3 withdraw: the record file is consumed" "$([ -f "$ADVERTISED_FILE" ] && echo yes || echo no)" "no"

# W4: our routes cover everything -> tailscale up with an empty list
: > "$TS_LOG"
printf '%s\n' "192.0.2.10/32 192.0.2.11/32" > "$ADVERTISED_FILE"
printf '%s\n' '{"AdvertiseRoutes": ["192.0.2.10/32", "192.0.2.11/32"]}' > "$TS_PREFS_FILE"
withdraw_server_routes >/dev/null 2>&1
is "W4 withdraw everything: up with an empty list" "$(withdraw_calls)" "up --advertise-routes="

echo ""
echo "PASSED: $PASS  FAILED: $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
