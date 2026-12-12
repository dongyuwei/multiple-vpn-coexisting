#!/bin/bash
#
# tests/test_dns_guard.sh — unit tests for the GP interface detection and the GP
# internal-domain DNS guard in vpn-coexisting-shared.sh
#
# No root required, never touches the real routing table, /etc/hosts or system state:
#   - route / ifconfig / pgrep / lsof / dig / dscacheutil / killall are replaced by
#     shell functions driven by a few variables (interface table, routed interface,
#     running VPN client processes); their output follows the real commands' format
#   - HOSTS_FILE, STATE_DIR and COEXISTING_CONFIG all point to temp files
# Run with: bash tests/test_dns_guard.sh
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

is() { # is <expected output> <command...>: passes when the command prints exactly that
  local expect="$1" got; shift
  got="$("$@")"
  [ "$got" = "$expect" ]
}

holds() { # holds <bash expression>: passes when the expression is true
  eval "$1"
}

with() { # with <VAR=value>... -- <command...>: run the command with those variables set
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do
    export "${1%%=*}=${1#*=}"
    shift
  done
  shift
  "$@"
}

# ===== Temporary environment =====

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test_dns_guard.XXXXXX")" || exit 1
trap 'rm -rf "$TMP_DIR"' EXIT
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"   # hide a netbird CLI that may be installed
STATE_DIR="$TMP_DIR/state"
mkdir -p "$STATE_DIR"
HOSTS_FILE="$TMP_DIR/hosts"
export HOSTS_FILE

TEST_CONFIG="$TMP_DIR/config.sh"
cat > "$TEST_CONFIG" <<'EOF'
PINNED_PROTECTED_ROUTES=("203.0.113.10:aws" "intranet.example.corp:gp")
GP_DNS_SERVERS=(192.0.2.53 192.0.2.54)
GP_INTERNAL_DOMAINS=("portal.example.corp" "wiki.example.corp" "offline.example.corp")
GP_IF_IP_PATTERN='^10\.212\.'
EOF
export COEXISTING_CONFIG="$TEST_CONFIG"

# ===== Mocked system commands =====

IFACES=""             # "<name> <ipv4>" per line; an empty ipv4 = an IPv6-only interface
ROUTE_IF=en0          # the interface `route -n get` reports
ROUTE_IF_BY_DEST=""   # optional per-destination overrides: "<destination> <interface>" per line
AWS_PID=""; AWS_UNIT=""                # acvc-openvpn process + the utun_control unit it holds
TENCENT_PID=""; TENCENT_UNIT=""        # OpenVPN Connect process + its unit
DIG_ANSWERS=""        # "<dns server> <domain> <ip>" per line; anything else gets no answer

route() { # route -n get <destination>
  [ "$1 $2" = "-n get" ] || return 2
  local ifc="$ROUTE_IF" dest d line
  while read -r d line _; do
    if [ "$d" = "$3" ]; then ifc="$line"; fi
  done <<< "$ROUTE_IF_BY_DEST"
  printf '   route to: %s\ndestination: %s\n       mask: default\n    gateway: %s\n  interface: %s\n      flags: <UP,HOST,DONE>\n' \
    "$3" "$3" "$ifc" "$ifc"
}

_ifconfig_block() { # _ifconfig_block <name> <ipv4> — real formatting: tab-indented lines
  printf '%s: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1400\n' "$1"
  printf '\toptions=6460<TSO4,TSO6,CHANNEL_IO>\n'
  if [ -n "$2" ]; then
    printf '\tinet %s --> %s netmask 0xffffffff\n' "$2" "$2"
  fi
  printf '\tinet6 fe80::1c2d:3e4f:5a6b:7c8d%%%s prefixlen 64 secured scopeid 0x18\n' "$1"
}

ifconfig() {
  local name addr
  case "${1:-}" in
    -l) # interface names only
        while read -r name _; do
          if [ -n "$name" ]; then printf '%s ' "$name"; fi
        done <<< "$IFACES"
        echo
        return 0 ;;
    "") # every interface
        while read -r name addr _; do
          if [ -n "$name" ]; then _ifconfig_block "$name" "$addr"; fi
        done <<< "$IFACES"
        return 0 ;;
    *)  # one interface; "not found" otherwise
        while read -r name addr _; do
          if [ "$name" = "$1" ]; then
            _ifconfig_block "$name" "$addr"
            return 0
          fi
        done <<< "$IFACES"
        return 1 ;;
  esac
}

LSOF_CALLS="$TMP_DIR/lsof.calls"; : > "$LSOF_CALLS"
pgrep() { # pgrep -f <pattern>: the PID of that VPN client, when it is running
  case "$*" in
    *acvc-openvpn*)          [ -n "$AWS_PID" ] && echo "$AWS_PID" ;;
    *"OpenVPN Connect.app"*) [ -n "$TENCENT_PID" ] && echo "$TENCENT_PID" ;;
  esac
  return 0
}
lsof() { # lsof -nP -p <pid> ...: the utun_control line of that process, real format
  local pid=""
  echo x >> "$LSOF_CALLS"
  while [ $# -gt 0 ]; do
    if [ "$1" = "-p" ]; then pid="$2"; fi
    shift
  done
  if [ "$pid" = "$AWS_PID" ] && [ -n "$AWS_UNIT" ]; then
    echo "acvc-op 4242 u 12u ctl com.apple.net.utun_control id 12 unit $AWS_UNIT"
  elif [ "$pid" = "$TENCENT_PID" ] && [ -n "$TENCENT_UNIT" ]; then
    echo "OpenVPN 5151 u 9u ctl com.apple.net.utun_control id 9 unit $TENCENT_UNIT"
  fi
  return 0
}

DIG_CALLS="$TMP_DIR/dig.calls"; : > "$DIG_CALLS"
dig() { # dig +short ... @<server> <domain>
  local server="" domain=""
  while [ $# -gt 0 ]; do
    case "$1" in
      @*) server="${1#@}" ;;
      -*) ;;
      *)  domain="$1" ;;
    esac
    shift
  done
  echo "$server $domain" >> "$DIG_CALLS"
  local s d ip
  while read -r s d ip _; do
    if [ "$s" = "$server" ] && [ "$d" = "$domain" ]; then
      echo "$ip"
      return 0
    fi
  done <<< "$DIG_ANSWERS"
  return 0
}

FLUSH_CALLS="$TMP_DIR/flush.calls"; : > "$FLUSH_CALLS"
dscacheutil() { echo flush >> "$FLUSH_CALLS"; }
killall() { :; }

echo "== Syntax =="
t 0 "shared library bash -n" bash -n "$LIB"

# shellcheck source=/dev/null
source "$LIB"
echo "Loaded OK (HOSTS_FILE=$HOSTS_FILE)"

# The real machine may hold VPN client logs; the tests must not depend on them
_vpn_if_by_log() { return 0; }

# ===== Helpers that need the loaded library =====

set_vpn_clients() { # set_vpn_clients [aws unit] [tencent unit]: make those clients "running"
  AWS_PID=""; AWS_UNIT=""; TENCENT_PID=""; TENCENT_UNIT=""
  if [ -n "${1:-}" ]; then AWS_PID=4242; AWS_UNIT="$1"; fi
  if [ -n "${2:-}" ]; then TENCENT_PID=5151; TENCENT_UNIT="$2"; fi
  rm -f "$STATE_DIR/other_vpn_ifs.cache"   # never answer from another scenario's cache
}

gp_probe() { # gp_probe <ifaces> <routed if> [aws unit] [tencent unit] → detect_gp_if's answer
  (
    IFACES="$1"; ROUTE_IF="$2"
    set_vpn_clients "${3:-}" "${4:-}"
    detect_gp_if
  )
}

hosts_round() { # hosts_round <ifaces> <routed if> [aws unit] → "rc=<n>" of one update_hosts call
  (
    IFACES="$1"; ROUTE_IF="$2"
    set_vpn_clients "${3:-}"
    local rc=0
    update_hosts >/dev/null 2>&1 || rc=$?
    echo "rc=$rc"
  )
}

block_entries() { # the marker block's own lines, ";"-joined
  sed -n "/${HOSTS_MARKER_BEGIN}/,/${HOSTS_MARKER_END}/p" "$HOSTS_FILE" \
    | grep -v -x -F -e "$HOSTS_MARKER_BEGIN" -e "$HOSTS_MARKER_END" | tr '\n' ';'
}

old_fallback() { # the fingerprint scan as it was before (kept here as the reference): one
  # ifconfig + awk pair per utun, utun0..lowest first, skipping the proxy's own TUN_IF.
  # It stops after the highest utun number present, which does not change its answer
  local i ip max=0 name
  while read -r name _; do
    case "$name" in utun[0-9]*) [ "${name#utun}" -le "$max" ] || max="${name#utun}" ;; esac
  done <<< "$IFACES"
  for ((i = 0; i <= max; i++)); do
    [ -n "${TUN_IF:-}" ] && [ "utun$i" = "$TUN_IF" ] && continue
    ip=$(ifconfig "utun$i" 2>/dev/null | awk '/inet /{print $2}' || true)
    # the old code ran `echo "$ip" | grep -qE`; bash's =~ is the same system ERE engine
    if [ -n "$ip" ] && [ -n "${GP_IF_IP_PATTERN:-}" ] && [[ "$ip" =~ $GP_IF_IP_PATTERN ]]; then
      echo "utun$i"; return 0
    fi
  done
  return 0
}

# ===== detect_gp_if: which tunnel counts as GP =====

echo ""
echo "== detect_gp_if: which tunnel counts as GP =="
GP_AND_AWS=$'utun8 10.8.0.56\nutun3 10.212.7.9'
t 0 "nothing connected → no GP interface"                    is "" gp_probe "" en0
t 0 "GP connected → its own utun"                             is utun3 gp_probe "utun3 10.212.7.9" utun3
t 0 "GP app merely running in the background (no tunnel) → no GP interface" is "" gp_probe "" en0
t 0 "GP down + AWS VPN full tunnel (def1) → not GP"           is "" gp_probe "utun8 10.8.0.56" utun8 9
t 0 "GP down + Tailscale exit node (CGNAT address) → not GP"  is "" gp_probe "utun4 100.64.1.4" utun4
t 0 "GP down + Tencent VPN carrying the route → not GP"       is "" gp_probe "utun6 10.60.0.2" utun6 "" 7
t 0 "GP up + AWS up, GP DNS routed via GP → GP"               is utun3 gp_probe "$GP_AND_AWS" utun3 9
t 0 "GP up + AWS up, GP DNS captured by the AWS tunnel → GP, found by its fingerprint" \
  is utun3 gp_probe "$GP_AND_AWS" utun8 9
t 0 "first DNS server captured by AWS, second routed via GP → GP" \
  is utun3 with "ROUTE_IF_BY_DEST=192.0.2.53 utun8" -- gp_probe "$GP_AND_AWS" utun3 9
t 0 "fingerprint fallback picks the lowest-numbered matching utun" \
  is utun3 gp_probe $'utun7 10.212.1.7\nutun3 10.212.1.3' en0
t 0 "the proxy's own TUN_IF is never GP" \
  is "" with "TUN_IF=utun3" -- gp_probe "utun3 10.212.7.9" utun3
t 0 "a too-broad fingerprint cannot promote the AWS tunnel to GP" \
  is "" with "GP_IF_IP_PATTERN=^10\\." -- gp_probe "utun8 10.8.0.56" en0 9
t 0 "a too-broad fingerprint cannot promote an overlay network to GP" \
  is "" with "GP_IF_IP_PATTERN=^100\\." -- gp_probe "utun4 100.64.1.4" en0
t 0 "IPv6-only utuns are ignored"                             is "" gp_probe "utun3 " en0
t 0 "without a fingerprint: route probing only"               is utun3 with "GP_IF_IP_PATTERN=" -- gp_probe "utun3 10.212.7.9" utun3
t 0 "without a fingerprint: nothing routed via a utun → empty" is "" with "GP_IF_IP_PATTERN=" -- gp_probe "utun3 10.212.7.9" en0
t 0 "utun16 and beyond are outside the fingerprint scan"      is "" gp_probe "utun16 10.212.0.16" en0

echo ""
echo "== detect_gp_if: the one-call fingerprint scan matches the old 16-call loop =="
# One case per line: <ifaces> | <fingerprint> | <TUN_IF>. Interfaces of other VPNs (CGNAT
# overlays, the AWS / Tencent tunnels) are left out on purpose: rejecting them is the
# intended difference, covered above
old_scan_matches_new() (
  local c table pattern tun old new
  while IFS='|' read -r table pattern tun; do
    table=${table//\\n/$'\n'}
    IFACES="$table"; ROUTE_IF=en0; GP_IF_IP_PATTERN="$pattern"; TUN_IF="$tun"
    old=$(old_fallback)
    new=$(detect_gp_if)
    if [ "$old" != "$new" ]; then
      echo "table=[$table] pattern=[$pattern] TUN_IF=[$tun] old=[$old] new=[$new]" >&2
      exit 1
    fi
  done <<'CASES'
||^10\.212\.
utun3 10.212.7.9||
utun3 10.212.7.9|^10\.212\.|
utun3 10.212.7.9|^100\.|
utun3 10.212.7.9|^10\.212\.|utun3
utun7 10.212.1.7\nutun3 10.212.1.3|10\.212|utun3
utun15 10.212.0.1\nutun16 10.212.0.2|^.*$|
utun5 \nutun6 10.212.5.6|^10\.|
lo0 127.0.0.1|127|
CASES
  return 0
)
t 0 "old 16-call loop and one-call scan give the same answer on 9 representative cases" old_scan_matches_new

echo ""
echo "== the other VPNs' interfaces are probed once per guard round, not once per ask =="
foreign_list_cached() (
  set_vpn_clients 9
  IFACES="utun8 10.8.0.56"; ROUTE_IF=utun8
  : > "$LSOF_CALLS"
  local a b c
  a=$(detect_gp_if); b=$(detect_gp_if)
  [ -z "$a" ] && [ -z "$b" ] && [ "$(grep -c . "$LSOF_CALLS")" = 1 ] || return 1
  # Age the cache by 5 s instead of waiting out the 2 s TTL
  touch -t "$(python3 -c 'import time; print(time.strftime("%Y%m%d%H%M.%S", time.localtime(time.time() - 5)))')" \
    "$STATE_DIR/other_vpn_ifs.cache"
  c=$(detect_gp_if)
  [ -z "$c" ] && [ "$(grep -c . "$LSOF_CALLS")" = 2 ]
)
t 0 "lsof runs once for two asks in a row, and again once the cached list is stale" foreign_list_cached

echo ""
echo "== protected routes with role gp follow the same judgement =="
gp_role_not_pinned_onto_aws() (
  set_vpn_clients 9
  IFACES="utun8 10.8.0.56"; ROUTE_IF=utun8
  [ -z "$(_pinned_target_if "intranet.example.corp" gp "10.212.60.5" "" || true)" ]
)
gp_role_pinned_when_both_up() (
  set_vpn_clients 9
  IFACES="$GP_AND_AWS"; ROUTE_IF=utun3
  [ "$(_pinned_target_if "intranet.example.corp" gp "10.212.60.5" "" || true)" = utun3 ]
)
t 0 "GP down + AWS up: a gp-role entry is skipped instead of pinned onto the AWS tunnel" gp_role_not_pinned_onto_aws
t 0 "GP up + AWS up: a gp-role entry goes to GP's own utun"                  gp_role_pinned_when_both_up

# ===== DNS guard: GP_INTERNAL_DOMAINS are only touched while GP is connected =====

echo ""
echo "== DNS guard: GP_INTERNAL_DOMAINS are only touched while GP is connected =="
printf '127.0.0.1\tlocalhost\n255.255.255.255\tbroadcasthost\n::1             localhost\n' > "$HOSTS_FILE"
cp "$HOSTS_FILE" "$TMP_DIR/hosts.orig"
: > "$DIG_CALLS"
t 0 "GP not connected, nothing to clean: no lookup, hosts untouched, rc=1" \
  holds '[ "$(hosts_round "" en0)" = rc=1 ] && [ ! -s "$DIG_CALLS" ] && cmp -s "$HOSTS_FILE" "$TMP_DIR/hosts.orig"'

printf '%s\n10.212.9.9\tportal.example.corp\n%s\n' "$HOSTS_MARKER_BEGIN" "$HOSTS_MARKER_END" >> "$HOSTS_FILE"
t 0 "GP not connected, entries left over from an earlier GP session: removed, rc=2, the rest of the file intact" \
  holds '[ "$(hosts_round "" en0)" = rc=2 ] && [ ! -s "$DIG_CALLS" ] && cmp -s "$HOSTS_FILE" "$TMP_DIR/hosts.orig"'

DIG_ANSWERS="192.0.2.53 portal.example.corp 10.212.50.1
192.0.2.53 wiki.example.corp 10.212.50.2"
t 0 "GP connected: resolves via GP's DNS servers, rc=0" \
  holds '[ "$(hosts_round "utun3 10.212.7.9" utun3)" = rc=0 ] && [ "$(sed -n 1p "$DIG_CALLS")" = "192.0.2.53 portal.example.corp" ]'
t 0 "...and writes exactly the resolvable domains into the marker block" \
  holds '[ "$(block_entries)" = "$(printf "10.212.50.1\tportal.example.corp;10.212.50.2\twiki.example.corp;")" ] && ! grep -q offline "$HOSTS_FILE"'

cp "$HOSTS_FILE" "$TMP_DIR/hosts.saved"
t 0 "same answers on the next round: nothing rewritten, rc=1" \
  holds '[ "$(hosts_round "utun3 10.212.7.9" utun3)" = rc=1 ] && cmp -s "$HOSTS_FILE" "$TMP_DIR/hosts.saved"'

DIG_ANSWERS="192.0.2.53 portal.example.corp 10.212.50.1
192.0.2.53 wiki.example.corp 10.212.50.9"
t 0 "an IP change is followed: rewritten, rc=0" \
  holds '[ "$(hosts_round "utun3 10.212.7.9" utun3)" = rc=0 ] && grep -q "^10[.]212[.]50[.]9[[:space:]]wiki[.]example[.]corp$" "$HOSTS_FILE"'

t 0 "GP disconnects: the block is removed again, rc=2" \
  holds '[ "$(hosts_round "" en0)" = rc=2 ] && cmp -s "$HOSTS_FILE" "$TMP_DIR/hosts.orig"'

: > "$DIG_CALLS"
DIG_ANSWERS=""
t 0 "GP connected but no domain resolves: nothing written, rc=1" \
  holds '[ "$(hosts_round "utun3 10.212.7.9" utun3)" = rc=1 ] && cmp -s "$HOSTS_FILE" "$TMP_DIR/hosts.orig" && [ "$(grep -c . "$DIG_CALLS")" -gt 0 ]'

DIG_ANSWERS="192.0.2.54 portal.example.corp 10.212.50.1
192.0.2.54 wiki.example.corp 10.212.50.2"
: > "$DIG_CALLS"
t 0 "the second GP DNS server is asked when the first stays silent" \
  holds '[ "$(hosts_round "utun3 10.212.7.9" utun3)" = rc=0 ] && [ "$(grep -c "^192.0.2.54 " "$DIG_CALLS")" = 3 ] && [ "$(grep -c "^192.0.2.53 " "$DIG_CALLS")" = 3 ] && [ "$(sed -n 1p "$DIG_CALLS")" = "192.0.2.53 portal.example.corp" ] && [ "$(sed -n 2p "$DIG_CALLS")" = "192.0.2.54 portal.example.corp" ]'

: > "$DIG_CALLS"
t 0 "GP down + AWS VPN full tunnel: the DNS guard stays idle instead of digging through the tunnel, rc=2" \
  holds '[ "$(hosts_round "utun8 10.8.0.56" utun8 9)" = rc=2 ] && [ ! -s "$DIG_CALLS" ] && cmp -s "$HOSTS_FILE" "$TMP_DIR/hosts.orig"'

echo ""
echo "== the whole path survives set -euo pipefail (like the guard subshells) =="
survives_set_e() (
  set -euo pipefail
  IFACES=""; ROUTE_IF=en0
  update_hosts >/dev/null 2>&1 || true
  IFACES="utun8 10.8.0.56"; ROUTE_IF=utun8; set_vpn_clients 9
  update_hosts >/dev/null 2>&1 || true
  detect_gp_if >/dev/null
  [ -z "$(_pinned_target_if "intranet.example.corp" gp "10.212.60.5" "" || true)" ]
  IFACES="utun3 10.212.7.9"; ROUTE_IF=utun3; set_vpn_clients
  detect_gp_if >/dev/null
  update_hosts >/dev/null 2>&1 || true
  echo ok
)
t 0 "GP down, AWS up and GP up: nothing kills the shell" survives_set_e

echo ""
echo "== resolver mode (GP_DNS_GUARD_MODE=resolver): /etc/resolver files instead of hosts =="
# In this mode the guard never resolves anything itself: it drops one file per
# internal domain naming GP's DNS servers, and the system resolver does the asking
RESOLVER_DIR="$TMP_DIR/resolver"
RESOLVER_LIST_FILE="$TMP_DIR/state/resolver_files.list"
mkdir -p "$RESOLVER_DIR"
: > "$DIG_CALLS"     # earlier sections dug in hosts mode; the resolver section counts from zero

resolver_round() { # resolver_round <ifaces> <routed if> [aws unit] → "rc=<n>" of one update_hosts call
  (
    GP_DNS_GUARD_MODE=resolver
    IFACES="$1"; ROUTE_IF="$2"
    set_vpn_clients "${3:-}"
    local rc=0
    update_hosts >/dev/null 2>&1 || rc=$?
    echo "rc=$rc"
  )
}

managed_files() { # the managed files as "<domain>:<nameserver space...>" in glob order
  local f d=""
  for f in "$RESOLVER_DIR"/*; do
    [ -f "$f" ] || continue
    d="$d$(basename "$f"):$(grep '^nameserver ' "$f" 2>/dev/null | tr '\n' ' ')"
  done
  printf '%s' "$d"
}

printf '127.0.0.1\tlocalhost\n' > "$HOSTS_FILE"
cp "$HOSTS_FILE" "$TMP_DIR/hosts.resolver-base"

t 0 "GP not connected, no files: nothing to do, rc=1, hosts untouched" \
  holds '[ "$(resolver_round "" en0)" = rc=1 ] && [ -z "$(managed_files)" ] && cmp -s "$HOSTS_FILE" "$TMP_DIR/hosts.resolver-base"'

t 0 "GP connected: one file per internal domain (even one the script cannot resolve itself), rc=0" \
  holds '[ "$(resolver_round "utun3 10.212.7.9" utun3)" = rc=0 ] && [ "$(managed_files)" = "offline.example.corp:nameserver 192.0.2.53 nameserver 192.0.2.54 portal.example.corp:nameserver 192.0.2.53 nameserver 192.0.2.54 wiki.example.corp:nameserver 192.0.2.53 nameserver 192.0.2.54 " ]'

t 0 "the files carry the marker, name every GP DNS server, and no DNS query was made" \
  holds '[ "$(head -1 "$RESOLVER_DIR/portal.example.corp")" = "# managed by multiple-vpn-coexisting (GP internal domains)" ] && [ "$(grep -c "^nameserver " "$RESOLVER_DIR/wiki.example.corp")" = 2 ] && [ ! -s "$DIG_CALLS" ]'

t 0 "same content on the next round: nothing rewritten, rc=1" \
  holds '[ "$(resolver_round "utun3 10.212.7.9" utun3)" = rc=1 ]'

shrink_domains() ( # a domain dropped from the config: its file must go, rc=0
  GP_DNS_GUARD_MODE=resolver
  IFACES="utun3 10.212.7.9"; ROUTE_IF=utun3
  set_vpn_clients ""
  GP_INTERNAL_DOMAINS=("portal.example.corp")
  local rc=0
  update_hosts >/dev/null 2>&1 || rc=$?
  echo "$rc $(managed_files)"
)
t 0 "a domain dropped from the config loses its file, rc=0" \
  holds '[ "$(shrink_domains)" = "0 portal.example.corp:nameserver 192.0.2.53 nameserver 192.0.2.54 " ]'

t 0 "GP disconnects: the remaining files are removed again, rc=2" \
  holds '[ "$(resolver_round "" en0)" = rc=2 ] && [ -z "$(managed_files)" ] && [ ! -e "$RESOLVER_LIST_FILE" ]'

t 0 "GP reconnects: they come back, rc=0" \
  holds '[ "$(resolver_round "utun3 10.212.7.9" utun3)" = rc=0 ] && [ "$(managed_files)" != "" ]'

t 0 "coexisting_cleanup removes the managed files too" \
  holds 'coexisting_cleanup >/dev/null 2>&1; [ -z "$(managed_files)" ] && [ ! -e "$RESOLVER_LIST_FILE" ]'

GP_DNS_GUARD_MODE=hosts
t 0 "back in hosts mode the marker block is written again (the mode is a per-call switch)" \
  holds '[ "$(hosts_round "utun3 10.212.7.9" utun3)" = rc=0 ] && grep -qF "$HOSTS_MARKER_BEGIN" "$HOSTS_FILE"'

echo ""
echo "Results: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
