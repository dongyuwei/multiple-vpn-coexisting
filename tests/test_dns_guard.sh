#!/bin/bash
#
# tests/test_dns_guard.sh — unit tests for the GP interface detection and the GP
# internal-domain DNS guard in vpn-coexisting-shared.sh
#
# No root required, never touches the real routing table or system state:
#   - route / ifconfig / pgrep / lsof / dig / dscacheutil / killall are replaced by
#     shell functions driven by a few variables (interface table, routed interface,
#     running VPN client processes); their output follows the real commands' format
#   - RESOLVER_DIR, STATE_DIR and COEXISTING_CONFIG all point to temp files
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
dig() { # dig [+noall +answer] [+short] +time=2 +tries=1 [@<server>] <name>...
  # DIG_ANSWERS rows are "<dns server> <name> <value>", one match printed per queried
  # name; the token SYSTEM stands for the calls the library makes without an @server
  # (the default resolver). A value "cname:<target>" answers with a CNAME. +noall asks
  # for the owner style the library parses ("name. 300 IN TYPE value"), anything else
  # gets +short's bare values
  local server="SYSTEM" noall="" name row
  while [ $# -gt 0 ]; do
    case "$1" in
      @*) server="${1#@}" ;;
      +noall) noall=1 ;;
      +*) ;;
      -*) ;;
      *)  break ;;
    esac
    shift
  done
  for name in "$@"; do
    echo "$server $name" >> "$DIG_CALLS"
    while read -r row; do
      set -- $row
      [ "${1:-}" = "$server" ] || continue
      [ "${2:-}" = "$name" ] || continue
      case "${3:-}" in
        cname:*)
          if [ -n "$noall" ]; then
            printf '%s.\t300\tIN\tCNAME\t%s.\n' "$name" "${3#cname:}"
          else
            printf '%s.\n' "${3#cname:}"
          fi ;;
        *)
          if [ -n "$noall" ]; then
            printf '%s.\t300\tIN\tA\t%s\n' "$name" "${3:-}"
          else
            printf '%s\n' "${3:-}"
          fi ;;
      esac
    done <<< "$DIG_ANSWERS"
  done
  return 0
}

FLUSH_CALLS="$TMP_DIR/flush.calls"; : > "$FLUSH_CALLS"
dscacheutil() { echo flush >> "$FLUSH_CALLS"; }
killall() { :; }

echo "== Syntax =="
t 0 "shared library bash -n" bash -n "$LIB"

# shellcheck source=/dev/null
source "$LIB"
echo "Loaded OK (RESOLVER_DIR=$RESOLVER_DIR)"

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

resolver_round() { # resolver_round <ifaces> <routed if> [aws unit] → "rc=<n>" of one update_resolver_files call
  (
    IFACES="$1"; ROUTE_IF="$2"
    set_vpn_clients "${3:-}"
    local rc=0
    update_resolver_files >/dev/null 2>&1 || rc=$?
    echo "rc=$rc"
  )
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
echo "== DNS guard: the GP resolver files, only while GP is connected =="
# In this mode the guard never resolves anything itself: it drops one file per
# internal domain naming GP's DNS servers, and the system resolver does the asking
RESOLVER_DIR="$TMP_DIR/resolver"
RESOLVER_LIST_FILE="$TMP_DIR/state/resolver_files.list"
mkdir -p "$RESOLVER_DIR"
: > "$DIG_CALLS"

managed_files() { # the managed files as "<domain>:<nameserver space...>" in glob order
  local f d=""
  for f in "$RESOLVER_DIR"/*; do
    [ -f "$f" ] || continue
    d="$d$(basename "$f"):$(grep '^nameserver ' "$f" 2>/dev/null | tr '\n' ' ')"
  done
  printf '%s' "$d"
}

t 0 "GP not connected, no files: nothing to do, rc=1" \
  holds '[ "$(resolver_round "" en0)" = rc=1 ] && [ -z "$(managed_files)" ]'

t 0 "GP connected: one file per internal domain (even one the script cannot resolve itself), rc=0" \
  holds '[ "$(resolver_round "utun3 10.212.7.9" utun3)" = rc=0 ] && [ "$(managed_files)" = "offline.example.corp:nameserver 192.0.2.53 nameserver 192.0.2.54 portal.example.corp:nameserver 192.0.2.53 nameserver 192.0.2.54 wiki.example.corp:nameserver 192.0.2.53 nameserver 192.0.2.54 " ]'

t 0 "the files carry the marker, name every GP DNS server, and the round asked both GP servers for all 3 domains (2 batched digs, 6 names logged)" \
  holds '[ "$(head -1 "$RESOLVER_DIR/portal.example.corp")" = "# managed by multiple-vpn-coexisting (GP internal domains)" ] && [ "$(grep -c "^nameserver " "$RESOLVER_DIR/wiki.example.corp")" = 2 ] && [ "$(grep -c . "$DIG_CALLS")" = 6 ]'

t 0 "same content on the next round: nothing rewritten, rc=1" \
  holds '[ "$(resolver_round "utun3 10.212.7.9" utun3)" = rc=1 ]'

shrink_domains() ( # a domain dropped from the config: its file must go, rc=0
  IFACES="utun3 10.212.7.9"; ROUTE_IF=utun3
  set_vpn_clients ""
  GP_INTERNAL_DOMAINS=("portal.example.corp")
  local rc=0
  update_resolver_files >/dev/null 2>&1 || rc=$?
  echo "$rc $(managed_files)"
)
t 0 "a domain dropped from the config loses its file, rc=0" \
  holds '[ "$(shrink_domains)" = "0 portal.example.corp:nameserver 192.0.2.53 nameserver 192.0.2.54 " ]'

t 0 "GP disconnects: the remaining files are removed again, rc=2" \
  holds '[ "$(resolver_round "" en0)" = rc=2 ] && [ -z "$(managed_files)" ] && [ ! -e "$RESOLVER_LIST_FILE" ]'

t 0 "GP reconnects: they come back, rc=0" \
  holds '[ "$(resolver_round "utun3 10.212.7.9" utun3)" = rc=0 ] && [ "$(managed_files)" != "" ]'

t 0 "GP down + AWS VPN full tunnel: the DNS guard stays idle instead of steering at GP's DNS, rc=2" \
  holds '[ "$(resolver_round "utun8 10.8.0.56" utun8 9)" = rc=2 ] && [ -z "$(managed_files)" ]'

t 0 "coexisting_cleanup removes the managed files too" \
  holds 'coexisting_cleanup >/dev/null 2>&1; [ -z "$(managed_files)" ] && [ ! -e "$RESOLVER_LIST_FILE" ]'

echo ""
echo "== DNS guard: CNAME targets discovered and pinned by themselves =="
# macOS chases a CNAME across resolver scopes: after the scoped resolver answers with
# a CNAME, mDNSResponder re-resolves the target with the resolver owning the target's
# domain. A leaf whose record is a CNAME to another GP-internal name (one no public
# resolver knows) therefore needs the target pinned too — so the guard asks GP's DNS
# for the whole chain every round and pins what the default resolver cannot reach
cname_rows_pin="192.0.2.53 portal.example.corp cname:db-internal.example.corp
192.0.2.53 db-internal.example.corp 192.0.2.77"
cname_rows_public="192.0.2.53 portal.example.corp cname:portal-elb.amazonaws.com
192.0.2.53 portal-elb.amazonaws.com 192.0.2.88
SYSTEM portal-elb.amazonaws.com 192.0.2.88"
cname_rows_direct="192.0.2.53 portal.example.corp 192.0.2.11"
cname_round() { # cname_round <rows> <domain...> → "rc=<n> <managed files>" — one guard
  # round with its own dig answers, GP_INTERNAL_DOMAINS and, via CNAME_IFACES, its own
  # interface table
  local rc=0
  DIG_ANSWERS="$1"; shift
  GP_INTERNAL_DOMAINS=("$@")
  IFACES="${CNAME_IFACES:-utun3 10.212.7.9}"; ROUTE_IF=utun3
  set_vpn_clients
  update_resolver_files >/dev/null 2>&1 || rc=$?
  echo "rc=$rc $(managed_files)"
}

t 0 "a CNAME to another GP-internal name: the target gets its own file, rc=0" \
  holds '[ "$(cname_round "$cname_rows_pin" portal.example.corp)" = "rc=0 db-internal.example.corp:nameserver 192.0.2.53 nameserver 192.0.2.54 portal.example.corp:nameserver 192.0.2.53 nameserver 192.0.2.54 " ]'

t 0 "a CNAME to a public name the default resolver resolves: no file for the target, and GP's silence about an earlier target prunes it, rc=0" \
  holds '[ "$(cname_round "$cname_rows_public" portal.example.corp)" = "rc=0 portal.example.corp:nameserver 192.0.2.53 nameserver 192.0.2.54 " ]'

t 0 "a candidate already covered by a configured parent domain: no extra file, rc=0" \
  holds '[ "$(cname_round "192.0.2.53 example.corp cname:apps.example.corp
192.0.2.53 apps.example.corp 192.0.2.90" example.corp)" = "rc=0 example.corp:nameserver 192.0.2.53 nameserver 192.0.2.54 " ]'

prune_scenario() { # re-pin the target, then GP stops answering for it
  cname_round "$cname_rows_pin" portal.example.corp >/dev/null
  cname_round "$cname_rows_direct" portal.example.corp
}
t 0 "GP stops answering for a pinned target: the file is pruned, rc=0" \
  holds '[ "$(prune_scenario)" = "rc=0 portal.example.corp:nameserver 192.0.2.53 nameserver 192.0.2.54 " ]'

dig_broken_inert() ( # a failing dig must leave the configured files alone
  dig() { return 127; }
  cname_round "$cname_rows_pin" portal.example.corp
)
t 0 "a failing dig makes discovery inert: only the configured file, rc=1" \
  holds '[ "$(dig_broken_inert)" = "rc=1 portal.example.corp:nameserver 192.0.2.53 nameserver 192.0.2.54 " ]'

netbird_takes_over() ( # netbird owns the target's domain: it must not stay pinned
  cname_round "$cname_rows_pin" portal.example.corp >/dev/null
  mkdir -p "$TMP_DIR/nbmock"
  cat > "$TMP_DIR/nbmock/netbird" <<'EOF'
#!/bin/bash
case "$1" in
  status) echo "NetBird IP: 100.64.0.2/16" ;;
  *) cat <<'ROUTES'
  - ID: db-route
    Domains: db-internal.example.corp
    Status: Selected
    Resolved IPs: -
ROUTES
  ;;
esac
EOF
  chmod +x "$TMP_DIR/nbmock/netbird"
  CNAME_IFACES=$'utun3 10.212.7.9\nutun9 100.64.0.2' \
    PATH="$TMP_DIR/nbmock:$PATH" \
    cname_round "$cname_rows_pin" portal.example.corp
)
t 0 "netbird takes the target's domain over: its file is dropped, rc=0" \
  holds '[ "$(netbird_takes_over)" = "rc=0 portal.example.corp:nameserver 192.0.2.53 nameserver 192.0.2.54 " ]'

t 0 "GP disconnects: the discovered files go with the configured ones, rc=2" \
  holds '[ "$(resolver_round "" en0)" = rc=2 ] && [ -z "$(managed_files)" ] && [ ! -e "$RESOLVER_LIST_FILE" ]'

echo ""
echo "== exit cleanup keeps the resolver files while GP is connected =="
# A GP tunnel outlives the script, and while it lives its internal domains resolve
# ONLY through the managed files — removing them on exit re-breaks what the DNS
# guard exists to fix (observed: --stop with GP connected left a GP intranet site
# unresolvable). The next start's step 0 cleans and rebuilds them either way.
cleanup_keeps_files_while_gp_connected() (
  IFACES="utun3 10.212.7.9"; ROUTE_IF=utun3; set_vpn_clients
  printf '%s\n' "$RESOLVER_MARKER" > "$RESOLVER_DIR/portal.example.corp"
  coexisting_cleanup >/dev/null 2>&1
  [ -f "$RESOLVER_DIR/portal.example.corp" ]
)
t 0 "cleanup with GP still connected: the managed files are kept" cleanup_keeps_files_while_gp_connected

cleanup_removes_when_gp_down() (
  IFACES=""; ROUTE_IF=en0; set_vpn_clients
  coexisting_cleanup >/dev/null 2>&1
  [ ! -f "$RESOLVER_DIR/portal.example.corp" ] && [ ! -e "$RESOLVER_LIST_FILE" ]
)
t 0 "cleanup with GP down: the kept files are removed after all" cleanup_removes_when_gp_down

echo ""
echo "== GP DNS auto-derivation: config override / log parsing / route validation =="
# The gateway rotates its DNS pool across reconnects and the GP macOS client never
# registers the servers with the system — the only discovery source is the client's
# own connect-time logs (the tunnel-config XML with a <dns> block). Every candidate
# must route via the detected GP interface, so stale logs cannot poison the result.
GP_LOG_DIR="$TMP_DIR/gplogs"; mkdir -p "$GP_LOG_DIR"
cat > "$GP_LOG_DIR/PanGPS.log" <<'EOF'
P1-T1 12/15/2026 09:00:00: Debug: an older tunnel config
		<gw-address>203.0.113.9</gw-address>
		<dns>
			<member>192.0.2.53</member>
			<member>192.0.2.99</member>
		</dns>
P1-T1 12/15/2026 10:00:00: Debug: the newest tunnel config
		<gw-address>203.0.113.9</gw-address>
		<dns>
			<member>192.0.2.54</member>
		</dns>
EOF

t 0 "a configured GP_DNS_SERVERS overrides the logs" \
  holds '[ "$(gp_dns_servers)" = "192.0.2.53
192.0.2.54" ]'

derive_from_logs() (
  unset GP_DNS_SERVERS
  IFACES="utun3 10.212.7.9"; ROUTE_IF=utun3; set_vpn_clients
  rm -f "$STATE_DIR/gp_dns.cache"
  gp_dns_servers
)
t 0 "without config: the newest <dns> block wins, route-validated via GP" \
  holds '[ "$(derive_from_logs)" = "192.0.2.54" ]'

derive_rejects_non_gp() (
  unset GP_DNS_SERVERS
  IFACES="utun3 10.212.7.9"; ROUTE_IF=utun3
  ROUTE_IF_BY_DEST="192.0.2.54 en0"      # the newest block's server routed elsewhere
  set_vpn_clients
  rm -f "$STATE_DIR/gp_dns.cache"
  gp_dns_servers
)
t 0 "a candidate not routed via the GP interface is rejected" \
  holds '[ -z "$(derive_rejects_non_gp)" ]'

derive_no_logs() (
  unset GP_DNS_SERVERS
  IFACES="utun3 10.212.7.9"; ROUTE_IF=utun3; set_vpn_clients
  rm -f "$STATE_DIR/gp_dns.cache"
  GP_LOG_DIR="$TMP_DIR/absent-gplogs" gp_dns_servers
)
t 0 "no GP logs: derivation yields nothing" \
  holds '[ -z "$(derive_no_logs)" ]'

rm -rf "$GP_LOG_DIR"

echo ""
echo "== the whole path survives set -euo pipefail (like the guard subshells) =="
survives_set_e() (
  set -euo pipefail
  IFACES=""; ROUTE_IF=en0
  update_resolver_files >/dev/null 2>&1 || true
  IFACES="utun8 10.8.0.56"; ROUTE_IF=utun8; set_vpn_clients 9
  update_resolver_files >/dev/null 2>&1 || true
  detect_gp_if >/dev/null
  [ -z "$(_pinned_target_if "intranet.example.corp" gp "10.212.60.5" "" || true)" ]
  IFACES="utun3 10.212.7.9"; ROUTE_IF=utun3; set_vpn_clients
  detect_gp_if >/dev/null
  update_resolver_files >/dev/null 2>&1 || true
  DIG_ANSWERS="$cname_rows_pin"
  update_resolver_files >/dev/null 2>&1 || true
  echo ok
)
t 0 "GP down, AWS up and GP up: nothing kills the shell" survives_set_e

echo ""
echo "Results: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
