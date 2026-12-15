#!/bin/bash
#
# vpn-coexisting-shared.sh — shared function library for multi-VPN coexistence
#
# Sourced by multiple-vpn-coexisting.sh
# Provides: automatic interface detection, protected-route repair, GP internal-domain
# DNS guard, run lock, and other common capabilities
#
# Usage:
#   STATE_DIR="/tmp/xxx"                   # set by the main script before sourcing
#   source ./vpn-coexisting-shared.sh      # then source this library
#
# User network configuration is loaded automatically from config.sh in the same
# directory (gitignored; see config.sh.example for the template):
#   PINNED_PROTECTED_ROUTES / GP_DNS_SERVERS / GP_INTERNAL_DOMAINS / GP_IF_IP_PATTERN
# The main script may optionally override these variables after sourcing
#
# Public functions callable from main scripts:
#   parse_coexisting_args "$@"        - parse the --proxy-for-aws-vpn flag
#   init_coexisting                   - initialization (create STATE_DIR, trap cleanup)
#   acquire_coexisting_lock           - acquire the run lock
#   coexisting_step0_cleanup          - step 0: clean up stale daemons/resolver files/protected routes
#   coexisting_cleanup                - generic cleanup in cleanup() (stop daemons/resolver
#                                       files/protected routes/lock)
#   start_route_guard                 - start the route guard daemon
#   start_dns_guard                   - start the DNS guard daemon
#   clean_resolver_files              - remove the managed /etc/resolver files
#   update_resolver_files             - create/update/remove the managed /etc/resolver files
#   kill_pid                          - stop a process by PID: TERM, a second of grace, then KILL
#   kill_from_pidfile                 - stop a leftover process by PID file
#   wait_route_event                  - wait for a change of the routing table (or a timeout)
#   show_coexisting_status            - show VPN interface/protected route/domain status
#   detect_netbird_if                 - detect the NetBird interface (empty if not installed/connected)
#

# ===== Precondition: STATE_DIR must be set by the main script before sourcing =====
if [ -z "${STATE_DIR:-}" ]; then
  echo "Error: STATE_DIR must be set before sourcing vpn-coexisting-shared.sh" >&2
  # shellcheck disable=SC2317  # reached only when sourcing fails
  return 1 2>/dev/null || exit 1
fi

# This library relies on bash features (process substitution/arrays/heredocs); POSIX sh
# errors out when its parser hits this syntax, causing a "half-loaded" state (later
# functions silently missing). Use eval to probe process substitution support and fail
# early with a clear message.
# eval is required: sh's parser rejects the literal < <( ) syntax outright, so even the
# guard itself wouldn't parse without it.
if ! eval '( : < <(:) )' 2>/dev/null; then
  echo "Error: vpn-coexisting-shared.sh must be run/sourced with bash (current shell does not support process substitution)" >&2
  # shellcheck disable=SC2317  # reached only when sourcing fails
  return 1 2>/dev/null || exit 1
fi

# ===== User network configuration =====
# Real network info (protected routes / GP DNS / internal domains / GP interface
# fingerprint) lives in config.sh, which is gitignored.
# Fresh environment: cp config.sh.example config.sh and fill it in; the path can be
# overridden via COEXISTING_CONFIG (used by unit tests for isolation).
COEXISTING_CONFIG="${COEXISTING_CONFIG:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/config.sh}"
if [ ! -f "$COEXISTING_CONFIG" ]; then
  echo "Error: missing user network config $COEXISTING_CONFIG (gitignored; copy it from config.sh.example and fill it in)" >&2
  # shellcheck disable=SC2317  # reached only when sourcing fails
  return 1 2>/dev/null || exit 1
fi
# shellcheck source=/dev/null
source "$COEXISTING_CONFIG"

# ===== Derived paths =====
: "${ROUTE_GUARD_PID_FILE:=$STATE_DIR/route_guard.pid}"
: "${DNS_GUARD_PID_FILE:=$STATE_DIR/dns_guard.pid}"
: "${LOCK_DIR:=$STATE_DIR/run.lock}"
: "${RESOLVER_LIST_FILE:=$STATE_DIR/resolver_files.list}"
# Every IP this script has pinned as a protected route, so cleanup can undo the pins
# even when the name behind them can no longer be resolved
: "${PINNED_ROUTES_FILE:=$STATE_DIR/protected_routes.pinned}"

# ===== Shared configuration =====
# User network config (PINNED_PROTECTED_ROUTES / GP_DNS_SERVERS / GP_INTERNAL_DOMAINS /
# GP_IF_IP_PATTERN) lives in config.sh (sourced above); the main script may still
# override it after sourcing. Entry format is documented in config.sh.example and
# docs/README-brook.md.

# The DNS guard makes GP's internal domains resolvable by dropping one per-domain
# file into /etc/resolver naming GP's DNS servers, so the system resolver asks GP
# directly — every name under the domain is covered, TTLs are honoured, and there is
# nothing to refresh. (This replaced an earlier variant that wrote the answers into
# /etc/hosts; see update_resolver_files.)
# Where the per-domain resolver files live; overridable for the tests
: "${RESOLVER_DIR:=/etc/resolver}"
# Every managed resolver file starts with this line; only such files are ever removed
RESOLVER_MARKER="# managed by multiple-vpn-coexisting (GP internal domains)"

# ===== Guard cadence =====
# Every guard waits for a change of the routing table (wait_route_event) and
# runs a round only then, or when its fallback time is up. The monitor of the
# routing table is trusted only once it has delivered an event: until then a
# guard polls at its short interval, as often as it did before there were events
ROUTE_GUARD_INTERVAL="${ROUTE_GUARD_INTERVAL:-5}"                      # route guard, monitor not trusted yet
ROUTE_GUARD_FALLBACK_INTERVAL="${ROUTE_GUARD_FALLBACK_INTERVAL:-30}"    # route guard, monitor trusted
DNS_GUARD_INTERVAL="${DNS_GUARD_INTERVAL:-30}"                         # DNS guard, trusted or not
SUPERVISOR_INTERVAL="${SUPERVISOR_INTERVAL:-15}"                       # main loop, guard liveness checks
GP_LOG_DIR="${GP_LOG_DIR:-/Library/Logs/PaloAltoNetworks/GlobalProtect}"  # the GP client's own logs (tunnel-DNS discovery)
GP_DNS_CACHE_TTL="${GP_DNS_CACHE_TTL:-60}"                             # how long a derived GP DNS list is trusted

# Whether to proxy the AWS VPN (default false: office networks don't need it, home networks do)
# (read by the main scripts)
# shellcheck disable=SC2034
PROXY_FOR_AWS_VPN=false

# ===== NetBird-first routing =====
# The route scope list comes from netbird routes list (Selected entries only), parsed
# into STATE_DIR/netbird_scope.txt ("N <cidr>" / "D <domain>" lines) and cached
NETBIRD_SCOPE_TTL=60
# Per-call timeout (seconds) for the netbird CLI: an unresponsive daemon must not block the guards
NETBIRD_CLI_TIMEOUT=8

# ===== Colors =====
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

# ===== Logging helpers =====
log()  { echo -e "${CYAN}[$(date +%H:%M:%S)]${NC} $*"; }
ok()   { echo -e "${GREEN}[$(date +%H:%M:%S)] ✅ $*${NC}"; }
warn() { echo -e "${YELLOW}[$(date +%H:%M:%S)] ⚠️  $*${NC}"; }
err()  { echo -e "${RED}[$(date +%H:%M:%S)] ❌ $*${NC}"; }
banner() { echo -e "${GREEN}========================================${NC}"; echo -e "${GREEN}  $*${NC}"; echo -e "${GREEN}========================================${NC}"; }

# ===== Argument parsing =====
# Parse the --proxy-for-aws-vpn flag
# Usage: parse_coexisting_args "$@"
parse_coexisting_args() {
  for arg in "$@"; do
    case "$arg" in
      --proxy-for-aws-vpn)
        PROXY_FOR_AWS_VPN=true
        ;;
      --proxy-for-aws-vpn=true|--proxy-for-aws-vpn=1|--proxy-for-aws-vpn=yes)
        PROXY_FOR_AWS_VPN=true
        ;;
      --proxy-for-aws-vpn=*)
        # shellcheck disable=SC2034
        PROXY_FOR_AWS_VPN=false
        ;;
    esac
  done
}

# ===== Automatic interface detection =====
# True when interface $1 has an IPv4 address
# No `ifconfig | grep -q` for this: grep -q quits at the first match, and when that
# cuts ifconfig off with a SIGPIPE, pipefail turns the pipeline into a failure — an
# interface that does have an address would then look like one without
_if_has_ipv4() {
  case "$(ifconfig "$1" 2>/dev/null || true)" in *"inet "*) return 0 ;; esac
  return 1
}

# macOS: openvpn-like processes hold a utun_control FD when creating a utun;
#        lsof shows [ctl com.apple.net.utun_control id X unit N];
#        verified that unit N maps to utun(N-1) (OpenVPN Connect: unit=9 ↔ utun8).
# Args: $1 = process match pattern (for pgrep -f)
# Output: utun interface name (e.g. utun8); empty if not connected/not found
_vpn_if_by_lsof() {
  local pattern="$1" pid hit unit cand
  for pid in $(pgrep -f "$pattern" 2>/dev/null || true); do
    # Last "[ctl com.apple.net.utun_control id X unit N]" line of that process
    hit=$(lsof -nP -p "$pid" 2>/dev/null \
            | grep -oE 'utun_control id [0-9]+ unit [0-9]+' | tail -1 || true)
    [ -z "$hit" ] && continue
    unit="${hit##* }"
    # unit N → utun(N-1); verify it exists and has an inet address; try utunN as well (defensive)
    cand="utun$((unit - 1))"
    if _if_has_ipv4 "$cand"; then echo "$cand"; return 0; fi
    cand="utun${unit}"
    if _if_has_ipv4 "$cand"; then echo "$cand"; return 0; fi
  done
  return 0
}

# Find the last "Connected via utunX" in an OpenVPN-style app log
# Args: $1 = log file path
_vpn_if_by_log() {
  local logf="$1" cand
  [ -f "$logf" ] || return 0
  # Last "Connected via utunX" in the log, then the interface name alone
  cand=$(grep -oE 'Connected via utun[0-9]+' "$logf" 2>/dev/null | tail -1 || true)
  cand="${cand##* }"
  [ -n "$cand" ] && _if_has_ipv4 "$cand" && echo "$cand"
  return 0
}

# AWS VPN (acvc-openvpn) interface; empty if not connected
detect_aws_vpn_if() {
  local ifname
  ifname=$(_vpn_if_by_lsof "acvc-openvpn" || true)
  [ -n "$ifname" ] && { echo "$ifname"; return 0; }
  # Fallback: AWS VPN Client's openvpn log (location varies; try several spots)
  ifname=$(_vpn_if_by_log "/Library/Application Support/AWSVPNClient/ovpn.log" || true)
  [ -n "$ifname" ] && { echo "$ifname"; return 0; }
  ifname=$(_vpn_if_by_log "$HOME/Library/Application Support/AWSVPNClient/ovpn.log" || true)
  [ -n "$ifname" ] && echo "$ifname"
  return 0
}

# Tencent Cloud VPN (OpenVPN Connect) interface; empty if not connected
detect_tencent_vpn_if() {
  local ifname
  ifname=$(_vpn_if_by_log "$HOME/Library/Application Support/OpenVPN Connect/log/ovpn.log" || true)
  [ -n "$ifname" ] && { echo "$ifname"; return 0; }
  ifname=$(_vpn_if_by_lsof "OpenVPN Connect.app/Contents/MacOS/OpenVPN Connect" || true)
  [ -n "$ifname" ] && echo "$ifname"
  return 0
}

# ===== NetBird support =====

# Run the netbird CLI with a timeout, writing stdout to $1; non-zero on timeout/failure
# (must never block the guards)
_netbird_cli_to_file() {
  local outfile="$1" secs="$2"; shift 2
  ( "$@" > "$outfile" 2>/dev/null ) &
  local pid=$! killer rc=0
  # The watchdog must not keep the caller's stdout: inside a $(...) it would hold
  # that pipe open, and the sleep it leaves behind after being cancelled below made
  # every caller wait out the full timeout — NETBIRD_CLI_TIMEOUT seconds per guard
  # round
  ( sleep "$secs" && kill "$pid" 2>/dev/null ) >/dev/null 2>&1 &
  killer=$!
  wait "$pid" 2>/dev/null || rc=$?
  kill "$killer" 2>/dev/null || true
  wait "$killer" 2>/dev/null || true
  return "$rc"
}

# NetBird (netbird daemon) interface detection: take the NetBird IP from `status`,
# then find the utun holding that IP
# Not installed / daemon not connected / interface missing → returns empty
detect_netbird_if() {
  command -v netbird >/dev/null 2>&1 || return 0
  local status_file nbip line
  # A per-user temp file, NOT STATE_DIR: --status runs as an ordinary user, and a
  # root run's STATE_DIR (0700) would refuse the write
  status_file="${TMPDIR:-/tmp}/netbird_status.$$.raw"
  _netbird_cli_to_file "$status_file" "$NETBIRD_CLI_TIMEOUT" netbird status \
    || { rm -f "$status_file" 2>/dev/null; return 0; }
  # "NetBird IP: 100.64.0.2/16" → the address without its prefix length
  nbip=""
  while IFS= read -r line; do
    case "$line" in
      "NetBird IP:"*)
        read -r _ _ nbip _ <<< "$line"
        nbip="${nbip%%/*}"
        break
        ;;
    esac
  done < "$status_file" 2>/dev/null
  rm -f "$status_file" 2>/dev/null
  [ -z "$nbip" ] && return 0
  # One ifconfig for every tunnel — this used to be an ifconfig + awk + grep trio per
  # utun on every guard round. First utun in interface order whose IPv4 is the NetBird
  # IP wins. No `exit` in the awk: pipefail would report the ifconfig side as a failure
  ifconfig 2>/dev/null | awk -v ip="$nbip" '
    /^[a-z0-9]+:/ { ifc = $1; sub(/:$/, "", ifc) }
    /inet / { if (ifc ~ /^utun/ && $2 == ip && !found++) print ifc }' || true
  return 0
}

# Path of the NetBird route scope cache file. Given $1, it is stored in the variable of
# that name instead of printed: the coverage checks ask on every protected route, and a
# command substitution is a fork each time
_netbird_scope_file() {
  if [ $# -gt 0 ]; then printf -v "$1" '%s/netbird_scope.txt' "$STATE_DIR"
  else printf '%s/netbird_scope.txt' "$STATE_DIR"; fi
}

# Refresh the NetBird route scope cache (reused within the TTL)
# Parses netbird routes list (Selected entries only) into "N <cidr>" / "D <domain>" lines:
#   N lines come from the Network: field (CIDR subnets) and the Resolved IPs: field (recorded as /32)
#   D lines come from the Domains: field (domains covered by netbird DNS/domain routes)
# netbird not installed / CLI failed → write an empty file (treated as no coverage,
# falling back to the interface configured on the entry)
_netbird_refresh_scope_cache() {
  local scope_file tmp parsed now mtime
  _netbird_scope_file scope_file
  if [ -f "$scope_file" ]; then
    now=$(date +%s)
    mtime=$(stat -f %m "$scope_file" 2>/dev/null || echo 0)
    [ $(( now - mtime )) -lt "$NETBIRD_SCOPE_TTL" ] && return 0
  fi
  command -v netbird >/dev/null 2>&1 || { : > "$scope_file" 2>/dev/null; return 1; }
  tmp="$scope_file.$$.raw"
  _netbird_cli_to_file "$tmp" "$NETBIRD_CLI_TIMEOUT" netbird routes list || {
    rm -f "$tmp" 2>/dev/null
    : > "$scope_file" 2>/dev/null
    return 1
  }
  parsed="$scope_file.$$.new"
  awk '
    /^[[:space:]]*-[[:space:]]*ID:/ { if (sel) emit(); sel=0; net=""; doms=""; rips="" }
    /^[[:space:]]*Network:/      { v=$0; sub(/^[[:space:]]*Network:[[:space:]]*/, "", v); net=v }
    /^[[:space:]]*Domains:/      { v=$0; sub(/^[[:space:]]*Domains:[[:space:]]*/, "", v); doms=v }
    /^[[:space:]]*Resolved IPs:/ { v=$0; sub(/^[[:space:]]*Resolved IPs:[[:space:]]*/, "", v); rips=v }
    /^[[:space:]]*Status:/       { if (tolower($2) ~ /^selected/) sel=1 }
    END                          { if (sel) emit() }
    function emit(   n, i, arr, d) {
      if (net != "" && net != "-") printf "N %s\n", net
      if (rips != "" && rips != "-") {
        n=split(rips, arr, /[[:space:],]+/)
        for (i=1; i<=n; i++) if (arr[i] ~ /^[0-9]+\./) printf "N %s/32\n", arr[i]
      }
      if (doms != "" && doms != "-") {
        d=tolower(doms); gsub(/[[:space:],]+/, ",", d); gsub(/^,|,$/, "", d)
        n=split(d, arr, ",")
        for (i=1; i<=n; i++) if (arr[i] != "") printf "D %s\n", arr[i]
      }
    }
  ' "$tmp" > "$parsed" 2>/dev/null
  rm -f "$tmp" 2>/dev/null
  mv -f "$parsed" "$scope_file" 2>/dev/null \
    || { rm -f "$parsed" 2>/dev/null; : > "$scope_file" 2>/dev/null; return 1; }
  return 0
}

# IPv4 → 32-bit integer, left in IP_INT (empty on invalid input, with a non-zero status)
# No echo to capture: _netbird_ip_in_scope converts two addresses per network for every
# protected route, and a command substitution is a fork each time. The matching itself
# stays in the shell as well — those greps were the largest single share of a guard
# round's processes
_ip_to_int() {
  local a b c d
  IP_INT=""
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS=. read -r a b c d <<< "$1"
  IP_INT=$(( (a << 24) + (b << 16) + (c << 8) + d ))
}

# Whether an IP falls inside a CIDR subnet (IPv4 only)
_ip_in_cidr() {
  local ip="$1" cidr="$2" len mask ip_int net_int
  [[ "$cidr" == */* ]] || return 1
  len="${cidr#*/}"
  [[ "$len" =~ ^[0-9]+$ ]] || return 1
  [ "$len" -ge 0 ] && [ "$len" -le 32 ] || return 1
  [ "$len" -eq 0 ] && return 0
  _ip_to_int "$ip" || return 1
  ip_int="$IP_INT"
  _ip_to_int "${cidr%/*}" || return 1
  net_int="$IP_INT"
  mask=$(( (0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF ))
  [ $(( ip_int & mask )) -eq $(( net_int & mask )) ]
}

# Whether an IP is inside the NetBird route scope (refresh the scope cache via
# _netbird_refresh_scope_cache first)
_netbird_ip_in_scope() {
  local scope_file line
  _netbird_scope_file scope_file
  [ -s "$scope_file" ] || return 1
  # The scope file is read as it is; a grep | awk pair used to feed this loop once
  # per protected route. `|| [ -n "$line" ]`: a last line without its newline still counts
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "N "*) _ip_in_cidr "$1" "${line#N }" && return 0 ;;
    esac
  done 2>/dev/null < "$scope_file"
  return 1
}

# Whether a domain is inside the NetBird route scope (exact match + "*.xxx" wildcard suffix)
_netbird_domain_in_scope() {
  local scope_file d pat line
  _netbird_scope_file scope_file
  [ -s "$scope_file" ] || return 1
  # The scope's domains are lowercase; a key needs a `tr` only when it has capitals
  # (the usual lowercase name then costs no process, and every protected route asks)
  case "$1" in
    *[ABCDEFGHIJKLMNOPQRSTUVWXYZ]*) d=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]') ;;
    *) d="$1" ;;
  esac
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "D "*) pat="${line#D }" ;;
      *) continue ;;
    esac
    case "$pat" in
      "$d") return 0 ;;
      "*"*) [[ "$d" == *."${pat#\*.}" ]] && return 0 ;;
    esac
  done 2>/dev/null < "$scope_file"
  return 1
}

# The interface the kernel routes $1 through (empty when there is no route)
# The `interface:` line is picked out in the shell; an awk at the end of the pipeline
# used to double the processes of every lookup
_route_interface() {
  local field value
  while read -r field value; do
    if [ "$field" = "interface:" ]; then printf '%s' "$value"; return 0; fi
  done <<< "$(route -n get "$1" 2>/dev/null || true)"
  return 0
}

# GlobalProtect interface (NetworkExtension framework; lsof doesn't apply); empty
# unless GP is CONNECTED — its app may sit in the background without a tunnel.
# Two probes:
#   1. the interface that routes to a GP DNS server, as long as that utun is GP's own
#   2. fallback: the lowest-numbered utun whose IPv4 matches the GP_IF_IP_PATTERN
#      subnet fingerprint from config.sh
# Probe 1 alone is not enough: a full-tunnel VPN — the AWS endpoint pushes
# `redirect-gateway def1`, which covers GP's DNS servers like any other address —
# would lend GP its own utun and make GP look connected. _utun_is_not_gp keeps such
# interfaces out of both probes

# The tunnel DNS servers GP's gateway actually pushed, parsed from the client's own
# connect-time logs: every connect appends the tunnel-config XML with a <dns> block
# to /Library/Logs/PaloAltoNetworks/GlobalProtect/PanGPS*.log (the client itself
# never registers the servers with the system resolver — scutil --dns shows
# nothing). The most recently modified log's LAST block wins. Every candidate is
# validated to route via the GP interface, so a stale log or a gateway-side change
# cannot poison the result. Empty when no logs parse or nothing routes via it.
# The GP macOS client's log format — a vendor detail; GP_DNS_SERVERS overrides.
_detect_gp_dns_from_logs() {
  [ -d "$GP_LOG_DIR" ] || return 0
  local f
  # the most recently modified PanGPS log carries the newest connect
  f=$(find "$GP_LOG_DIR" -maxdepth 1 -name 'PanGPS*.log' -type f -exec stat -f '%m %N' {} + 2>/dev/null \
    | sort -rn | head -1 | cut -d' ' -f2-)
  [ -n "$f" ] || return 0
  awk '/<dns>/{on=1; buf=""} on{buf=buf"\n"$0} /<\/dns>/{if(on)last=buf; on=0} END{print last}' "$f" \
    | sed -n 's/.*<member>\([^<]*\)<\/member>.*/\1/p'
}

detect_gp_dns_servers() { # detect_gp_dns_servers <gp-interface>
  local ip addrs=""
  [ -n "$1" ] || return 0
  # shellcheck disable=SC2086  # one candidate per word
  for ip in $(_detect_gp_dns_from_logs); do
    case "$ip" in
      ''|*[!0-9.]*) continue ;;                # IPv4 members only: the XML carries no v6 here
    esac
    if route -n get "$ip" 2>/dev/null | grep -q "interface: $1"; then
      addrs="$addrs$ip "
    fi
  done
  printf '%s' "$addrs"
}

# The effective tunnel DNS servers of GP: the GP_DNS_SERVERS override when set,
# else derived from GP's own connect-time logs and validated against the detected
# GP interface. One server per line; empty when nothing is known. Derived results
# are cached for GP_DNS_CACHE_TTL seconds — the log scan must not run on every
# resolve.
gp_dns_servers() {
  case "${GP_DNS_SERVERS[*]-}" in
    "") ;;                                       # unset or empty: auto-derive
    *) printf '%s\n' "${GP_DNS_SERVERS[@]}"; return 0 ;;   # configured: override
  esac
  local cache="$STATE_DIR/gp_dns.cache" now mtime addrs
  if [ -f "$cache" ]; then
    now=$(date +%s)
    mtime=$(stat -f %m "$cache" 2>/dev/null || echo 0)
    if [ $(( now - mtime )) -lt "$GP_DNS_CACHE_TTL" ]; then
      cat "$cache" 2>/dev/null
      return 0
    fi
  fi
  addrs=$(detect_gp_dns_servers "$(detect_gp_if || true)")
  printf '%s\n' "$addrs" | tr ' ' '\n' > "$cache" 2>/dev/null || true
  printf '%s\n' "$addrs" | tr ' ' '\n'
  return 0
}

detect_gp_if() {
  local ns ifname hits
  # Probe 1 only applies with configured servers (an empty GP_DNS_SERVERS means
  # auto-derivation, which needs the interface first — the fingerprint finds it)
  for ns in ${GP_DNS_SERVERS[@]+"${GP_DNS_SERVERS[@]}"}; do   # bash 3.2 + set -u: an empty array must not look unbound
    ifname=$(_route_interface "$ns")
    case "$ifname" in
      utun[0-9]*) ;;
      *) continue ;;
    esac
    _utun_is_not_gp "$ifname" && continue
    echo "$ifname"
    return 0
  done
  [ -n "${GP_IF_IP_PATTERN:-}" ] || return 0
  # One ifconfig for all interfaces, lowest utun number first — this used to be an
  # ifconfig + awk pair for each of utun0..15 on every probe. `inet ` with the trailing
  # space does not match `inet6`; the first IPv4 of an interface is the one that counts.
  # The fingerprint reaches awk through its environment (on the awk command itself: an
  # assignment prefixed to the ifconfig half of the pipeline would not carry over)
  hits=$(ifconfig 2>/dev/null | GP_FINGERPRINT="$GP_IF_IP_PATTERN" awk -v skip="${TUN_IF:-}" '
    /^[a-z0-9]+:/ { ifc = $1; sub(/:$/, "", ifc) }
    /inet / && !seen[ifc]++ {
      if (ifc ~ /^utun([0-9]|1[0-5])$/ && ifc != skip && $2 ~ ENVIRON["GP_FINGERPRINT"]) {
        n = substr(ifc, 5) + 0
        hit[n] = ifc
      }
    }
    END { for (i = 0; i <= 15; i++) if (i in hit) print hit[i] }')
  while IFS= read -r ifname; do
    _utun_is_not_gp "$ifname" && continue
    echo "$ifname"
    return 0
  done <<< "$hits"
  return 0
}

# First IPv4 address of interface $1 (empty if it has none)
_if_ipv4() {
  # No `exit` in the awk: it would leave ifconfig writing into a closed pipe, which
  # pipefail reports as a failure
  ifconfig "$1" 2>/dev/null | awk '/inet / && !found++ {print $2}' || true
  return 0
}

# True when utun $1 is a tunnel of something other than GP. Routing to GP's DNS servers
# through it then only means that VPN carries those addresses — not that GP is up
_utun_is_not_gp() {
  [ "$1" != "${TUN_IF:-}" ] || return 0
  local addr
  addr=$(_if_ipv4 "$1")
  # Overlay networks (Tailscale, NetBird, ...) address their tunnels from the CGNAT
  # range 100.64.0.0/10
  case "$addr" in
    100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*) return 0 ;;
  esac
  case "$(_other_vpn_ifs)" in
    *"|$1|"*) return 0 ;;
  esac
  return 1
}

# Interfaces of the VPNs this library knows by name — every one except GP — as
# "|utunX|utunY|". NetBird needs no probe of its own: like Tailscale it lives in the
# CGNAT range, which _utun_is_not_gp rejects before it gets here
# Probing costs an lsof or two, and the guards ask several times within one round, so
# the answer is kept in STATE_DIR for OTHER_VPN_IFS_TTL seconds
OTHER_VPN_IFS_TTL=2
_other_vpn_ifs() {
  local cache="$STATE_DIR/other_vpn_ifs.cache" now mtime list="|" ifname
  # Inside a guard round that has probed both of them (see resolve_target_if — every
  # round with a GP entry has): answer from that instead of the cache, which has
  # always expired by the next round and would cost the lsof/log probing all over
  if [ -n "${ROUND_AWS_IF+set}" ] && [ -n "${ROUND_TENCENT_IF+set}" ]; then
    [ -z "$ROUND_AWS_IF" ] || list="$list$ROUND_AWS_IF|"
    [ -z "$ROUND_TENCENT_IF" ] || list="$list$ROUND_TENCENT_IF|"
    printf '%s' "$list"
    return 0
  fi
  now=$(date +%s)
  mtime=$(stat -f %m "$cache" 2>/dev/null || echo 0)
  if [ $(( now - mtime )) -lt "$OTHER_VPN_IFS_TTL" ] && [ -s "$cache" ]; then
    cat "$cache"
    return 0
  fi
  for ifname in $(detect_aws_vpn_if || true) $(detect_tencent_vpn_if || true); do
    list="$list$ifname|"
  done
  printf '%s\n' "$list" > "$cache" 2>/dev/null || true
  printf '%s' "$list"
  return 0
}

# Role name → actual interface (probed live on every call, handling connect/disconnect)
#   aws → AWS VPN, gp → GlobalProtect, tencent → Tencent Cloud,
#   netbird → NetBird, anything else → literal interface name
# Inside a guard round the answer is ROUND_<ROLE>_IF: fix_protected_routes_once probes
# each role once per round and fills these, however many protected routes name the
# role (it used to be one probe chain per route). A probed role leaves its variable
# set even when nothing was found. For a role the round did not probe — and anywhere
# outside a round, such as the status display and the DNS guard — the variable is
# unset and the probe runs live
resolve_target_if() {
  local ifname
  case "$1" in
    aws|"")   ifname="${ROUND_AWS_IF-$(detect_aws_vpn_if)}" ;;
    gp)       ifname="${ROUND_GP_IF-$(detect_gp_if)}" ;;
    tencent)  ifname="${ROUND_TENCENT_IF-$(detect_tencent_vpn_if)}" ;;
    netbird)  ifname="${ROUND_NB_IF-$(detect_netbird_if)}" ;;
    *)        ifname="$1" ;;
  esac
  [ -z "$ifname" ] || echo "$ifname"
  return 0
}

# ===== Protected routes =====

# Split a PINNED_PROTECTED_ROUTES entry into the variables named by $2 (key) and $3
# (role; aws when the entry has no colon)
_split_protected_entry() {
  if [[ "$1" == *:* ]]; then
    printf -v "$2" '%s' "${1%%:*}"
    printf -v "$3" '%s' "${1##*:}"
  else
    printf -v "$2" '%s' "$1"
    printf -v "$3" '%s' aws
  fi
}

# Parse a PINNED_PROTECTED_ROUTES entry into key + role
# Output: "key\trole" (role=aws when there's no colon)
parse_protected_entry() {
  local key role
  _split_protected_entry "$1" key role
  printf '%s\t%s' "$key" "$role"
}

# dig the names in one process; prints "<name> <ip>" for every A record, grouped by
# name. One guard round resolves all of its domains this way — it used to run one dig
# per protected route. The question lines tell the names apart: behind a CNAME the A
# records carry the target's name, so the owner name alone could not
# Nothing is printed for a name dig got no answer for, or when dig itself fails
_resolve_names() {
  local out name type ip q=""
  [ $# -gt 0 ] || return 0
  out=$(dig +noall +question +answer +time=2 +tries=1 "$@" 2>/dev/null || true)
  while read -r name _ _ type ip _; do
    case "$name" in
      ';;'*) ;;                                     # section headers of other dig builds
      ';'*) q="${name#;}"; q="${q%.}" ;;            # a question: the answers belong to it
      *) [ -n "$q" ] && [ "$type" = "A" ] && printf '%s %s\n' "$q" "$ip" ;;
    esac
  done <<< "$out"
  return 0
}

# dig the given names at GP's DNS servers — first server that answers wins — and
# print "<name> <ip>" for every A record, the same output format as _resolve_names
# so callers can treat the two alike. A gp-role entry can only be resolved this way:
# system DNS neither knows GP's internal zones nor routes its queries at GP's servers
_resolve_names_gp() {
  local name ns ip ns_list
  [ $# -gt 0 ] || return 0
  ns_list=$(gp_dns_servers)
  [ -n "$ns_list" ] || return 0
  for name in "$@"; do
    # shellcheck disable=SC2086  # one server per word
    for ns in $ns_list; do
      ip=$(dig +short +time=2 +tries=1 "@$ns" "$name" 2>/dev/null | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' | head -1 || true)
      [ -n "$ip" ] && { printf '%s %s\n' "$name" "$ip"; break; }
    done
  done
  return 0
}

# Parse dig "+noall +answer" output from stdin: print one name per line — every owner
# the answer section names plus every CNAME target — deduped, trailing dots stripped.
# Answer lines look like "owner. 300 IN CNAME target." / "owner. 300 IN A 1.2.3.4"
_gp_answer_names() {
  local owner type rest seen=" " name names
  while read -r owner _ _ type rest; do
    case "$owner" in
      ';;'*) continue ;;                        # section headers of other dig builds
    esac
    names="${owner%.}"
    case "$type" in
      CNAME) names="$names ${rest%% *}" ;;      # the target the owner points at
    esac
    # shellcheck disable=SC2086  # the two words never contain spaces
    for name in $names; do
      name="${name%.}"
      case "$name" in "") continue ;; esac
      case "$seen" in *" $name "*) continue ;; esac
      seen="$seen$name "
      printf '%s\n' "$name"
    done
  done
  return 0
}

# The names one batched dig at GP's DNS answered for — every owner plus every CNAME
# target of the whole chain (see _gp_answer_names). One dig for all names, first GP
# server that produces any answer wins — the same economy as _resolve_names. Empty
# when dig is missing, no server answers, or there is nothing to ask: discovery then
# simply finds nothing and the guard keeps its plain configured-domain behavior.
_gp_cname_answers() { # _gp_cname_answers <name...>
  local ns out ns_list
  [ $# -gt 0 ] || return 0
  command -v dig >/dev/null 2>&1 || return 0
  ns_list=$(gp_dns_servers)
  [ -n "$ns_list" ] || return 0
  # shellcheck disable=SC2086  # one server per word
  for ns in $ns_list; do
    out=$(dig +noall +answer +time=2 +tries=1 "@$ns" "$@" 2>/dev/null || true)
    [ -n "$out" ] && { printf '%s\n' "$out" | _gp_answer_names; return 0; }
  done
  return 0
}

# The same parse via the default resolver (no @server): the names the system resolver
# path can already resolve on its own. CNAME discovery pins only the targets this
# misses — targets public DNS knows (an amazonaws.com ELB behind store-ops, say) are
# chased by mDNSResponder without any help
_system_dns_answers() { # _system_dns_answers <name...>
  local out
  [ $# -gt 0 ] || return 0
  command -v dig >/dev/null 2>&1 || return 0
  out=$(dig +noall +answer +time=2 +tries=1 "$@" 2>/dev/null || true)
  [ -n "$out" ] && printf '%s\n' "$out" | _gp_answer_names
  return 0
}

# True when name is the entry itself or a subdomain of it — the resolver-selection
# rule for which /etc/resolver file owns a name. Case-folded the same way
# _netbird_domain_in_scope folds (a tr only when there are capitals)
_resolver_domain_covered() { # _resolver_domain_covered <name> <entry>
  local name entry
  case "$1" in
    *[ABCDEFGHIJKLMNOPQRSTUVWXYZ]*) name=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]') ;;
    *) name="$1" ;;
  esac
  case "$2" in
    *[ABCDEFGHIJKLMNOPQRSTUVWXYZ]*) entry=$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]') ;;
    *) entry="$2" ;;
  esac
  case "$name" in
    "$entry"|*."$entry") return 0 ;;
  esac
  return 1
}

# Resolve a protected-route entry's key into a list of IPs: domain → dig (A records
# only), IP → returned as-is
# With $2 — the _resolve_names output for a whole round — the domain is looked up
# there instead of getting a dig of its own
resolve_entry_ips() {
  local key="${1%.}" name ip
  case "$key" in
    *[a-zA-Z]*) ;;
    *) printf '%s\n' "$1"; return 0 ;;
  esac
  [ $# -ge 2 ] || set -- "$key" "$(_resolve_names "$key")"
  while read -r name ip _; do
    [ "$name" = "$key" ] && [ -n "$ip" ] && printf '%s\n' "$ip"
  done <<< "$2"
  return 0
}

# Delete all protected routes (shared by cleanup and step 0; the interface name doesn't
# matter for deletion — deleting by IP is enough). The only source is the record of
# every IP this script ever pinned (STATE_DIR survives a disconnect, so a GP route is
# undone even after GP's DNS became unreachable). Re-resolving the configured entries
# used to be a second source: it cost a DNS round trip per entry — with GP down,
# seconds per gp-role name — to find pins the record already knows about, so it is
# gone. What the record can miss are pins by another channel of the same parent state
# dir or by a legacy checkout (a run killed -9 there never cleaned up, and older
# checkouts kept no record at all): their record files are swept too — this variant
# holds the run lock, so its cleanup is the last chance for those routes.
#
# macOS prints "delete host <ip>: not in table" for a route that is already gone —
# on stdout, with exit 0 — and only "delete host <ip>" for a real delete. The output
# is what decides whether a deletion is announced, never the exit code.
delete_protected_routes() {
  local f ip out
  # shellcheck disable=SC2044  # one record file per word is what the glob yields
  for f in "$PINNED_ROUTES_FILE" \
           "$(dirname "$STATE_DIR")"/*/protected_routes.pinned \
           "${LEGACY_STATE_DIRS[@]+"${LEGACY_STATE_DIRS[@]}"}"/protected_routes.pinned; do
    [ -f "$f" ] || continue
    while IFS= read -r ip; do
      [ -n "$ip" ] || continue
      out=$(route -n delete -host "$ip" 2>/dev/null) || true
      [ "$out" = "delete host $ip" ] && ok "Deleted protected route $ip (recorded)"
    done < "$f"
    rm -f "$f"
  done
}

# Pick the target interface for a single protected route (NetBird first):
# if NetBird is connected and covers the entry (the key domain is in the netbird route
# scope, or the resolved IP falls inside a scope subnet) → NetBird interface;
# otherwise fall back to the role interface configured on the entry
# $1=key $2=role $3=ip (domain resolution result, may be empty) $4=nb_if (NetBird
# interface already probed by the caller)
_pinned_target_if() {
  local key="$1" role="$2" ip="$3" nb_if="$4"
  if [ -n "$nb_if" ]; then
    _netbird_domain_in_scope "$key" && { echo "$nb_if"; return 0; }
    if [ -n "$ip" ]; then
      _netbird_ip_in_scope "$ip" && { echo "$nb_if"; return 0; }
    fi
  fi
  resolve_target_if "$role"
}

# Repair one round of protected routes (shared by the guard daemon and the startup phase):
# probe the target interface live on every round (handling interface drift caused by
# VPN connect/disconnect);
# when NetBird is connected, entries covered by its route scope prefer the NetBird interface
# Only prints when an actual repair happens; silently skips when the interface isn't
# ready or the route is already correct
fix_protected_routes_once() {
  local entry key role target_if ip current_if nb_if answers="" answers_gp="" answers_role checked="|" name_list gp_list
  # What the round finds out once and then reuses for every protected route: each
  # role's interface and each domain's addresses. Probing and digging again for every
  # route, as this used to, was most of a round's cost
  local roles=" " names=" " gp_names=" "
  local ROUND_AWS_IF ROUND_GP_IF ROUND_TENCENT_IF ROUND_NB_IF
  # Unset, not merely declared: bash 3.2 creates a `local X` that has no outer
  # counterpart as SET to an empty value — and "set" is what tells resolve_target_if and
  # _other_vpn_ifs that this round has probed the role
  unset ROUND_AWS_IF ROUND_GP_IF ROUND_TENCENT_IF ROUND_NB_IF
  _netbird_refresh_scope_cache || true
  nb_if=$(detect_netbird_if || true)
  if [ -n "$nb_if" ] && ! ifconfig "$nb_if" >/dev/null 2>&1; then
    nb_if=""
  fi
  for entry in ${PINNED_PROTECTED_ROUTES[@]+"${PINNED_PROTECTED_ROUTES[@]}"}; do   # bash 3.2 + set -u: an empty array must not look unbound
    _split_protected_entry "$entry" key role
    case "$roles" in *" ${role:-aws} "*) ;; *) roles="$roles${role:-aws} " ;; esac
    case "$key" in
      *[a-zA-Z]*) case "$names" in *" $key "*) ;; *) names="$names$key " ;; esac ;;
    esac
    if [ "${role:-aws}" = gp ]; then
      case "$key" in
        *[a-zA-Z]*) case "$gp_names" in *" $key "*) ;; *) gp_names="$gp_names$key " ;; esac ;;
      esac
    fi
  done
  # The GP probe rules out the AWS and Tencent interfaces (see _utun_is_not_gp), so a
  # round that needs GP needs those two as well — probed here, in that order
  case "$roles" in
    *" gp "*)
      for role in aws tencent; do
        case "$roles" in *" $role "*) ;; *) roles="$roles$role " ;; esac
      done
      ;;
  esac
  if [ "$names" != " " ]; then
    IFS=' ' read -r -a name_list <<< "$names"     # split into words, no globbing
    answers=$(_resolve_names "${name_list[@]}")
  fi
  # gp-role names need their own resolver (see _resolve_names_gp) — asked once for
  # the whole round, like the system ones
  if [ "$gp_names" != " " ]; then
    IFS=' ' read -r -a gp_list <<< "$gp_names"
    answers_gp=$(_resolve_names_gp "${gp_list[@]}")
  fi
  case "$roles" in *" aws "*)    ROUND_AWS_IF=$(detect_aws_vpn_if || true) ;; esac
  case "$roles" in *" tencent "*) ROUND_TENCENT_IF=$(detect_tencent_vpn_if || true) ;; esac
  case "$roles" in *" gp "*)     ROUND_GP_IF=$(detect_gp_if || true) ;; esac
  case "$roles" in *" netbird "*) ROUND_NB_IF="$nb_if" ;; esac
  for entry in ${PINNED_PROTECTED_ROUTES[@]+"${PINNED_PROTECTED_ROUTES[@]}"}; do   # bash 3.2 + set -u: an empty array must not look unbound
    _split_protected_entry "$entry" key role
    case "${role:-aws}" in gp) answers_role="$answers_gp" ;; *) answers_role="$answers" ;; esac
    for ip in $(resolve_entry_ips "$key" "$answers_role"); do
      target_if=$(_pinned_target_if "$key" "$role" "$ip" "$nb_if" || true)
      # Interface not ready (VPN not connected) → skip, probe again next round
      if [ -z "$target_if" ]; then
        continue
      fi
      # ifconfig once per interface per round, not once per route
      case "$checked" in
        *"|$target_if|"*) ;;
        *) ifconfig "$target_if" >/dev/null 2>&1 || continue; checked="$checked$target_if|" ;;
      esac
      current_if=$(_route_interface "$ip")
      if [ "$current_if" != "$target_if" ]; then
        # Note || true: deleting a non-existent route fails, which must not let set -e
        # kill the guard daemon
        route -n delete -host "$ip" 2>/dev/null || true
        if route -n add -host "$ip" -interface "$target_if" 2>/dev/null; then
          echo "[$(date +%H:%M:%S)] 🔄 Repaired protected route: $ip ($key) -> $target_if (was: ${current_if:-none})"
          # remember the pin, so cleanup can undo it even when the name no longer resolves
          grep -qxF "$ip" "$PINNED_ROUTES_FILE" 2>/dev/null || printf '%s\n' "$ip" >> "$PINNED_ROUTES_FILE" 2>/dev/null || true
        fi
      fi
    done
  done
}

# ===== GP internal-domain DNS guard =====

# The resolver files this script manages carry the marker on their first line; only
# such files are ever removed
_resolver_file_is_ours() {
  grep -qF "$RESOLVER_MARKER" "$1" 2>/dev/null
}

# True while at least one managed resolver file exists — leftovers from an older run
# included, they carry the marker too
_resolver_ours_present() {
  local f
  [ -d "$RESOLVER_DIR" ] || return 1
  for f in "$RESOLVER_DIR"/*; do
    [ -f "$f" ] || continue
    _resolver_file_is_ours "$f" && return 0
  done
  return 1
}

# Remove every managed resolver file: the ones on the recorded list, plus every
# configured domain whose file carries the marker (an older run's list may be lost)
clean_resolver_files() {
  local f removed=0
  for f in $(cat "$RESOLVER_LIST_FILE" 2>/dev/null) ${GP_INTERNAL_DOMAINS[@]+"${GP_INTERNAL_DOMAINS[@]}"}; do
    case "$f" in ""|*/*) continue ;; esac
    [ -f "$RESOLVER_DIR/$f" ] || continue
    _resolver_file_is_ours "$RESOLVER_DIR/$f" || continue
    rm -f "$RESOLVER_DIR/$f" && removed=1
  done
  rm -f "$RESOLVER_LIST_FILE"
  [ "$removed" = 1 ] && ok "Removed the managed GP resolver files from $RESOLVER_DIR"
  return 0
}

# Create, update and remove the managed per-domain resolver files under $RESOLVER_DIR —
# but only while GP is really connected. With GP down there is nothing to steer at GP's
# DNS, and files left in place would keep overriding the system resolver (and NetBird's
# DNS) for domains this script has no business answering for any more.
# The managed set also grows by itself: a configured domain whose record is a CNAME to
# another GP-internal name gets that target pinned too (see the discovery phase below).
# Returns 0 = something was created/updated/removed (the caller should flush the DNS cache)
# Returns 2 = the files were removed because GP is not connected (flush as well)
# Returns 1 = nothing changed (GP not connected and nothing to remove / content unchanged)
update_resolver_files() {
  local gp_if nb_if domain ns entry file tmp want want_list=" " recorded changed=0
  local asked=" " kept=" " answers answered_sp cands=" " resolvable resolvable_sp covered
  gp_if=$(detect_gp_if || true)
  if [ -z "$gp_if" ] || ! ifconfig "$gp_if" >/dev/null 2>&1; then
    _resolver_ours_present && { clean_resolver_files; return 2; }
    return 1
  fi
  # When NetBird is connected, domains covered by its route scope are left to netbird
  # DNS for dynamic resolution; a resolver file would bypass netbird the same way a
  # static /etc/hosts entry would
  nb_if=$(detect_netbird_if || true)
  if [ -n "$nb_if" ]; then
    _netbird_refresh_scope_cache || true
  fi
  # Phase 1: the configured domains — the file names this guard is told to manage
  for domain in ${GP_INTERNAL_DOMAINS[@]+"${GP_INTERNAL_DOMAINS[@]}"}; do
    # the domain is the file name: nothing path-like belongs in it
    case "$domain" in ""|*/*|.*)
      warn "DNS guard: not a usable resolver domain: $domain"
      continue ;;
    esac
    if [ -n "$nb_if" ] && _netbird_domain_in_scope "$domain"; then
      continue
    fi
    want_list="$want_list$domain "
  done
  # Phase 2: CNAME-target discovery. macOS chases a CNAME across resolver scopes:
  # after our scoped resolver answers with a CNAME, mDNSResponder re-resolves the
  # target with the resolver owning the target's domain. A domain whose record is a
  # CNAME to another GP-internal name (one no public resolver knows) therefore breaks
  # unless the target gets a resolver file of its own — so every round asks GP's DNS
  # for the whole chain and pins the targets the default resolver cannot reach. A
  # target pinned by an earlier round stays pinned while GP's DNS keeps answering for
  # it, and is pruned by the sweep below as soon as it does not.
  # shellcheck disable=SC2013  # the list is one domain per word on purpose
  for recorded in $(cat "$RESOLVER_LIST_FILE" 2>/dev/null); do
    case "$recorded" in ""|*/*) continue ;; esac
    case "$want_list" in *" $recorded "*) continue ;; esac    # a configured domain
    asked="$asked$recorded "
    kept="$kept$recorded "
  done
  # shellcheck disable=SC2086  # both lists are one domain per word on purpose
  answers=$(_gp_cname_answers $want_list $asked)
  answered_sp=" ${answers//$'\n'/ } "
  # shellcheck disable=SC2086  # the kept list is one domain per word on purpose
  for recorded in $kept; do
    if [ -n "$nb_if" ] && _netbird_domain_in_scope "$recorded"; then
      continue                                   # netbird took the domain over meanwhile
    fi
    case "$answered_sp" in *" $recorded "*) want_list="$want_list$recorded " ;; esac
  done
  # fresh candidates: answer names no managed entry already covers
  # shellcheck disable=SC2086  # the answers are one name per line
  for cand in $answers; do
    case "$want_list" in *" $cand "*) continue ;; esac        # asked or just re-pinned
    covered=0
    # shellcheck disable=SC2086  # one domain per word on purpose
    for entry in $want_list; do
      if _resolver_domain_covered "$cand" "$entry"; then covered=1; break; fi
    done
    [ "$covered" = 1 ] && continue
    if [ -n "$nb_if" ] && _netbird_domain_in_scope "$cand"; then
      continue                                                # netbird's business
    fi
    cands="$cands$cand "
  done
  if [ -n "$cands" ]; then
    # pin only what the default resolver cannot get on its own
    # shellcheck disable=SC2086  # one name per word on purpose
    resolvable=$(_system_dns_answers $cands)
    resolvable_sp=" ${resolvable//$'\n'/ } "
    # shellcheck disable=SC2086  # the candidates are one name per word on purpose
    for cand in $cands; do
      case "$resolvable_sp" in *" $cand "*) continue ;; esac
      want_list="$want_list$cand "
    done
  fi
  # Phase 3: write one resolver file per managed domain; content-identical files stay
  want="$RESOLVER_MARKER"
  # shellcheck disable=SC2086  # one server per word
  for ns in $(gp_dns_servers); do
    want="$want
nameserver $ns"
  done
  case "$want" in
    "$RESOLVER_MARKER")
      warn "DNS guard: cannot determine GP's DNS servers; resolver files left untouched"
      return 1 ;;
  esac
  # shellcheck disable=SC2086  # the list is one domain per word on purpose
  for domain in $want_list; do
    file="$RESOLVER_DIR/$domain"
    # unchanged: nothing to write
    [ -f "$file" ] && [ "$(cat "$file" 2>/dev/null)" = "$want" ] && continue
    mkdir -p "$RESOLVER_DIR" 2>/dev/null || { err "DNS guard: cannot create $RESOLVER_DIR"; return 1; }
    tmp="$file.$$.tmp"
    printf '%s\n' "$want" > "$tmp" || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$file" || { rm -f "$tmp"; return 1; }
    changed=1
  done
  # files from earlier rounds (or an older run) that are no longer wanted would keep
  # steering their domain's queries at GP's DNS
  # shellcheck disable=SC2013  # the list is one domain per word on purpose
  for recorded in $(cat "$RESOLVER_LIST_FILE" 2>/dev/null); do
    case "$want_list" in *" $recorded "*) continue ;; esac
    if [ -f "$RESOLVER_DIR/$recorded" ] && _resolver_file_is_ours "$RESOLVER_DIR/$recorded"; then
      rm -f "$RESOLVER_DIR/$recorded" && changed=1
    fi
  done
  # shellcheck disable=SC2086  # one domain per word is what the list file holds
  printf '%s\n' $want_list > "$RESOLVER_LIST_FILE" 2>/dev/null || true
  [ "$changed" = 1 ] && return 0
  return 1
}

# ===== Generic utilities =====

# Stop a process by PID: TERM, a second of grace, then KILL (nothing on the way out
# of a cleanup or a restart may block on a process that ignores TERM)
kill_pid() {
  local pid="$1" name="$2"
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null || return 0
  warn "Stopping $name (PID $pid)"
  kill "$pid" 2>/dev/null || true
  sleep 1
  kill -9 "$pid" 2>/dev/null || true
}

# Stop a leftover process by PID file (a guard daemon left behind by a previous
# kill -9 or other abnormal exit)
kill_from_pidfile() {
  local pidfile="$1" name="$2" pid
  [ -f "$pidfile" ] || return 0
  pid=$(cat "$pidfile" 2>/dev/null || true)
  kill_pid "$pid" "$name"
  rm -f "$pidfile"
}

# ===== Initialization =====
# Create STATE_DIR and set permissions
init_coexisting() {
  mkdir -p "$STATE_DIR"
  # || true: the directory may be root-owned (left over from a previous sudo run);
  # chmod fails when running as non-root, and set -e must not kill us here, otherwise
  # the friendly "root required" message below would never be seen
  chmod 700 "$STATE_DIR" 2>/dev/null || true
  # The parent (/tmp/vpn-coexisting) stays traversable: an ordinary user's --status
  # walks through it to read the run lock, whatever the umask was
  chmod 755 "${STATE_DIR%/*}" 2>/dev/null || true
}

# ===== Run lock (atomic mkdir lock; prevents concurrent instances) =====
acquire_coexisting_lock() {
  mkdir "$LOCK_DIR" 2>/dev/null || {
    local OLD_PID=""
    [ -f "$LOCK_DIR/pid" ] && OLD_PID=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
      err "Another instance is running (PID $OLD_PID). If you're sure there is none, delete $LOCK_DIR and retry."
      exit 1
    fi
    warn "Found a stale lock (old PID ${OLD_PID:-unknown} already exited), taking it over"
    rm -rf "$LOCK_DIR" 2>/dev/null
    mkdir "$LOCK_DIR" 2>/dev/null || { err "Cannot create lock $LOCK_DIR"; exit 1; }
  }
  echo $$ > "$LOCK_DIR/pid"
  # --status reads this back: the lock is shared, so it knows the running channel
  echo "${CHANNEL:-?}" > "$LOCK_DIR/channel"
  # --status runs WITHOUT sudo and must see the lock: keep it world-readable
  # whatever the umask was (the parent is made traversable in init_coexisting)
  chmod 755 "$LOCK_DIR" 2>/dev/null || true
  ok "Run lock acquired (PID $$)"
}

# Release the run lock
release_coexisting_lock() {
  rm -rf "$LOCK_DIR" 2>/dev/null || true
}

# Refuse to start while the sibling variant runs: the two schemes fight over the
# same protected routes and /etc/hosts. Each variant checks the other's run lock;
# should a shared entry point make the two locks one, the check stays as a belt —
# it also catches a variant left running from an older checkout
# Usage: refuse_if_sibling_running <sibling STATE_DIR> <sibling name>
refuse_if_sibling_running() {
  local pidfile="$1/run.lock/pid" old_pid
  [ -f "$pidfile" ] || return 0
  old_pid=$(cat "$pidfile" 2>/dev/null || true)
  if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
    err "$2 is running (PID $old_pid); stop it first (the two schemes are mutually exclusive)."
    exit 1
  fi
  return 0
}

# ===== Step 0: clean up state left over from the last run (idempotent) =====
# Cleans up stale daemons + the managed resolver files + protected routes
coexisting_step0_cleanup() {
  kill_from_pidfile "$ROUTE_GUARD_PID_FILE" "route guard daemon"
  kill_from_pidfile "$DNS_GUARD_PID_FILE" "DNS guard daemon"
  clean_resolver_files
  delete_protected_routes
}

# ===== Routing-table change events =====
# macOS reports every change of the routing table on a routing socket, and
# `route -n monitor` prints a few lines for each report. A guard that waits for
# those lines instead of sleeping is woken by the change itself, and runs no
# round while the table is quiet.
#
# The monitor is trusted only once it has delivered an event to this shell.
# Until then — no change seen yet, or none can be monitored here — a guard
# polls at the interval it always used, so nothing reacts slower than before.
# A monitor that exits is noticed (its output ends), and the wait after that
# starts another
#
# The monitor is read on descriptor 99, far above the low numbers a script's
# own ad-hoc redirections tend to reach for
# (read after wait_route_event by callers and tests)
# shellcheck disable=SC2034
ROUTE_EVENT=""                   # how the last wait_route_event ended: change | timeout
ROUTE_EVENT_QUIET=1              # seconds of quiet that end a burst of events
ROUTE_EVENT_MAX_WAIT=5           # a burst longer than this gets its round anyway
_ROUTE_MONITOR_RETRY=60          # seconds before a monitor that could not run is tried again
_ROUTE_MONITOR_PID=""            # the `route -n monitor` this shell reads from ("" = none)
_ROUTE_MONITOR_TRUSTED=0         # 1 once the monitor delivered an event to this shell
_ROUTE_MONITOR_RETRY_AT=0        # a monitor is not started before this SECONDS value
_ROUTE_READ=""                   # what _route_event_read ended with: line | quiet | gone
_ROUTE_EVENT_LINE=""

# Read one line of what the monitor prints, waiting at most $1 seconds
# Leaves in _ROUTE_READ: line, or quiet (the time passed), or gone (the monitor
# exited). bash 3.2 reports a timeout and an end of file alike — what tells
# them apart is that an end of file returns at once, a timeout only after the
# whole time
_route_event_read() {
  local secs="$1" t0 rc=0
  _ROUTE_READ="quiet"
  t0=$SECONDS
  IFS= read -r -t "$secs" -u 99 _ROUTE_EVENT_LINE 2>/dev/null || rc=$?
  if [ "$rc" -eq 0 ]; then
    _ROUTE_READ="line"
  elif [ "$rc" -le 128 ] && [ $(( SECONDS - t0 )) -lt "$secs" ]; then
    _ROUTE_READ="gone"
  fi
  return 0
}

# Stop and forget this shell's monitor
_route_monitor_close() {
  [ -n "${_ROUTE_MONITOR_PID:-}" ] || return 0
  kill "$_ROUTE_MONITOR_PID" 2>/dev/null || true
  wait "$_ROUTE_MONITOR_PID" 2>/dev/null || true
  # The redirection belongs to the group, not to the exec: on an `exec` of its
  # own it would be permanent, leaving this shell without its error output
  { exec 99<&-; } 2>/dev/null || true
  _ROUTE_MONITOR_PID=""
  _ROUTE_MONITOR_TRUSTED=0
  return 0
}

# True when this shell has a monitor to read from, starting one if it may.
# What a monitor prints at once is no event (a banner, or the exit of one that
# cannot run here): it gets a second, and whatever it prints in it is dropped
_route_monitor_open() {
  [ -n "${_ROUTE_MONITOR_PID:-}" ] && return 0
  [ "$SECONDS" -ge "$_ROUTE_MONITOR_RETRY_AT" ] || return 1
  if ! command -v route >/dev/null 2>&1; then
    _ROUTE_MONITOR_RETRY_AT=$(( SECONDS + _ROUTE_MONITOR_RETRY ))
    return 1
  fi
  _ROUTE_MONITOR_TRUSTED=0
  # The `exec` leaves the process substitution's PID route's own — the one
  # _route_monitor_close stops
  exec 99< <(exec route -n monitor 2>/dev/null)
  _ROUTE_MONITOR_PID=$!
  _route_event_read 1
  if [ "$_ROUTE_READ" = "gone" ]; then
    _route_monitor_close
    _ROUTE_MONITOR_RETRY_AT=$(( SECONDS + _ROUTE_MONITOR_RETRY ))
    return 1
  fi
  return 0
}

# Wait for a change of the routing table, leaving in ROUTE_EVENT what ended the
# wait: change, or timeout once the time was up
# $1 is that time; with $2 it is only how long to wait once the monitor is
# trusted — the fallback for an event that never came
wait_route_event() {
  local secs="$1" first=0
  # shellcheck disable=SC2034
  ROUTE_EVENT="timeout"
  if ! _route_monitor_open; then
    sleep "$secs"
    return 0
  fi
  if [ "$_ROUTE_MONITOR_TRUSTED" = 1 ] && [ $# -ge 2 ]; then secs="$2"; fi
  _route_event_read "$secs"
  if [ "$_ROUTE_READ" != "line" ]; then
    # The time passed, or the monitor exited: nothing to act on until the next round
    [ "$_ROUTE_READ" = "gone" ] && _route_monitor_close
    return 0
  fi
  _ROUTE_MONITOR_TRUSTED=1
  first=$SECONDS
  # One change comes as several lines and a VPN connecting as dozens of
  # messages: wait for one quiet second before acting on the burst, but no
  # longer than ROUTE_EVENT_MAX_WAIT of real time — what is still arriving then
  # gets a round of its own
  while [ $(( SECONDS - first )) -lt "$ROUTE_EVENT_MAX_WAIT" ]; do
    _route_event_read "$ROUTE_EVENT_QUIET"
    [ "$_ROUTE_READ" = "line" ] || break
  done
  [ "$_ROUTE_READ" = "gone" ] && _route_monitor_close
  # shellcheck disable=SC2034
  ROUTE_EVENT="change"
  return 0
}

# True when the process $1 exists. EPERM (a process of another user) counts as
# ALIVE: --status runs as an ordinary user, and `kill -0` on a root run answers
# EPERM exactly when the process is really there — the run must not be
# misreported as dead. Only a real "no such process" means dead
_pid_alive() {
  local err
  err=$(kill -0 "$1" 2>&1) && return 0
  case "$err" in *"not permitted"*) return 0 ;; esac
  return 1
}

# True when the main script that started this guard is gone. A guard that keeps
# running then is an orphan — changing routes and /etc/hosts with nobody watching —
# so every guard loop checks once per round and exits
main_gone() {
  [ -n "${MAIN_PID:-}" ] || return 1
  kill -0 "$MAIN_PID" 2>/dev/null && return 1
  return 0
}

# What every guard subshell does first. It owns a route monitor, and must not
# leave it behind: TERM is trapped so that stopping the guard runs the EXIT trap
# (bash runs neither when it dies of an untrapped signal)
_guard_shell_init() {
  trap 'exit 143' TERM
  trap '_route_monitor_close' EXIT
  # read -t implements its timeout via alarm()/SIGALRM, and bash 3.2 has known
  # delivery races around that: under a chatty route monitor (RTM_MISS events
  # arrive every second or so on some networks) the alarm can fire outside
  # read's own handler window, and the default disposition then kills the whole
  # guard — all three daemons were once lost to "Alarm clock: 14" within a
  # minute of startup, silently, while the main script kept running. Outside a
  # read window SIGALRM has no meaning in this design, and read installs its
  # own handler over ours and restores it afterwards, so ignoring it here is
  # exactly the right disposition. A main-loop supervisor additionally catches
  # whatever else might still kill a guard (see supervise_guards).
  trap '' ALRM
}

# ===== Daemon management =====

# Start the route guard daemon (repairs protected-route conflicts)
# Each round also invokes coexisting_guard_hook when the main script defined one
# (the brook variant uses it to refresh endpoint routes); hook failures are ignored
start_route_guard() {
  (
    _guard_shell_init
    while true; do
      fix_protected_routes_once
      if command -v coexisting_guard_hook >/dev/null 2>&1; then
        coexisting_guard_hook || true
      fi
      main_gone && exit 0
      wait_route_event "$ROUTE_GUARD_INTERVAL" "$ROUTE_GUARD_FALLBACK_INTERVAL"
    done
  ) >> "$STATE_DIR/route_guard.log" 2>&1 &
  local rg_pid=$!
  echo "$rg_pid" > "$ROUTE_GUARD_PID_FILE"
  ok "Route guard daemon started (PID $rg_pid): a round on every routing-table change, polling at most ${ROUTE_GUARD_FALLBACK_INTERVAL}s apart"
  register_guard_watch "$ROUTE_GUARD_PID_FILE" start_route_guard
}

# Flush the system DNS cache so a hosts change takes effect at once
_flush_dns_cache() {
  dscacheutil -flushcache 2>/dev/null
  killall -HUP mDNSResponder 2>/dev/null || true
}

# Start the DNS guard daemon (GP internal-domain resolution)
# GP_INTERNAL_DOMAINS are only touched while GP is connected: with GP down the daemon
# just re-checks the interface every 30 seconds and otherwise stays idle
start_dns_guard() {
  local rc=0
  # Write the resolver files once immediately
  update_resolver_files || rc=$?
  case "$rc" in
    0) ok "GP resolver files created in $RESOLVER_DIR" ;;
    2) ok "Removed the GP resolver files (GP is not connected)" ;;
    *) log "GP is not connected: its internal domains are left alone until GP connects" ;;
  esac
  # Flush the DNS cache
  _flush_dns_cache
  # Daemon: re-check every DNS_GUARD_INTERVAL seconds (GP can connect or drop), and at
  # once when the routing table changes — GP connecting or dropping is one
  (
    _guard_shell_init
    while true; do
      wait_route_event "$DNS_GUARD_INTERVAL"
      main_gone && exit 0
      rc=0
      update_resolver_files 2>/dev/null || rc=$?
      case "$rc" in
        0)
          _flush_dns_cache
          echo "[$(date +%H:%M:%S)] 🔄 Created/updated the GP resolver files in $RESOLVER_DIR"
          ;;
        2)
          _flush_dns_cache
          echo "[$(date +%H:%M:%S)] 🔄 Removed the GP resolver files (GP is not connected)"
          ;;
      esac
    done
  ) >> "$STATE_DIR/dns_guard.log" 2>&1 &
  local dg_pid=$!
  echo "$dg_pid" > "$DNS_GUARD_PID_FILE"
  ok "DNS guard daemon started (PID $dg_pid), woken by routing-table changes and otherwise re-checking every ${DNS_GUARD_INTERVAL}s"
  register_guard_watch "$DNS_GUARD_PID_FILE" start_dns_guard
}

# ===== Guard supervision =====
# The main loop checks every registered guard daemon's pid once per
# SUPERVISOR_INTERVAL and restarts the dead ones: a guard killed by something
# the traps do not cover used to stay dead silently for the whole run (all
# three were once lost to SIGALRM while the main script kept going). Guards
# register themselves when they start, so supervision covers exactly what is
# running — and a future daemon gets it for free by registering in its starter.

GUARD_WATCHES=" "                    # "pidfile|start-function" entries, space-padded
                                     # (the leading space makes the exact-entry dedupe work)

register_guard_watch() { # register_guard_watch <pidfile> <start-function>
  local entry="$1|$2"
  case "$GUARD_WATCHES" in *" $entry "*) return 0 ;; esac
  GUARD_WATCHES="$GUARD_WATCHES$entry "
  return 0
}

supervise_guards() { # supervise_guards — restart every registered guard whose pid is dead
  local pair pf fn pid
  # shellcheck disable=SC2086  # the list is one pidfile|function pair per word
  for pair in $GUARD_WATCHES; do
    pf="${pair%%|*}"
    fn="${pair#*|}"
    pid=$(cat "$pf" 2>/dev/null || true)
    case "$pid" in ''|*[!0-9]*) pid="" ;; esac
    if [ -z "$pid" ] || ! _pid_alive "$pid"; then
      warn "The $fn guard is not running (pid ${pid:-none}); restarting it"
      "$fn" || true
    fi
  done
  return 0
}

idle_with_supervision() { # idle_with_supervision [watch-pid] — supervise the guard
  # daemons until the given process dies ("" = run forever, until a signal ends
  # the run). The sleep runs in the background and is waited on: bash defers its
  # INT/TERM/EXIT traps while it waits out a FOREGROUND command, and in the
  # background the traps run at once. The waits also reap any dead guard, so the
  # pid checks below never see a zombie as alive
  while :; do
    if [ -n "${1:-}" ]; then
      _pid_alive "$1" 2>/dev/null || return 0
    fi
    sleep "$SUPERVISOR_INTERVAL" & wait "$!" || true
    supervise_guards || true
  done
}

# ===== Cleanup (generic part) =====
# Main scripts should call this from their own cleanup() for the generic cleanup
coexisting_cleanup() {
  log "Cleaning up VPN coexistence components..."
  # Stop the route guard daemon
  if [ -f "$ROUTE_GUARD_PID_FILE" ]; then
    local rg_pid
    rg_pid=$(cat "$ROUTE_GUARD_PID_FILE" 2>/dev/null || true)
    if [ -n "$rg_pid" ] && kill -0 "$rg_pid" 2>/dev/null; then
      kill "$rg_pid" 2>/dev/null || true
      ok "Route guard daemon stopped"
    fi
    rm -f "$ROUTE_GUARD_PID_FILE"
  fi
  # Stop the DNS guard daemon
  if [ -f "$DNS_GUARD_PID_FILE" ]; then
    local dg_pid
    dg_pid=$(cat "$DNS_GUARD_PID_FILE" 2>/dev/null || true)
    if [ -n "$dg_pid" ] && kill -0 "$dg_pid" 2>/dev/null; then
      kill "$dg_pid" 2>/dev/null || true
      ok "DNS guard daemon stopped"
    fi
    rm -f "$DNS_GUARD_PID_FILE"
  fi
  # The managed resolver files are only safe to remove when GP is actually down.
  # A GP tunnel outlives this script, and while it lives its internal domains are
  # resolvable ONLY through these files — removing them while GP is still
  # connected re-breaks exactly what the DNS guard exists to fix. Keep them and
  # let the next start's step 0 clean and rebuild them; stale files after a later
  # GP drop merely mean slow timeouts for those domains.
  if _resolver_ours_present && [ -n "$(detect_gp_if || true)" ]; then
    ok "GP is still connected: the GP resolver files are kept so its internal domains keep resolving"
  else
    clean_resolver_files
  fi
  # Delete protected routes
  delete_protected_routes
  # Release the run lock
  release_coexisting_lock
}

# ===== Status display =====
# Show current detection results for each VPN interface, the protected-route list, and the domain list
show_coexisting_status() {
  local aws_if_now gp_if_now tencent_if_now nb_if_now
  aws_if_now=$(detect_aws_vpn_if || true)
  gp_if_now=$(detect_gp_if || true)
  tencent_if_now=$(detect_tencent_vpn_if || true)
  nb_if_now=$(detect_netbird_if || true)
  if [ -n "$nb_if_now" ]; then
    _netbird_refresh_scope_cache || true
  fi

  echo ""
  echo "Auto-detected VPN interfaces:"
  echo "  AWS VPN : ${aws_if_now:-(not connected; the guard daemon will detect it automatically)}"
  echo "  GP      : ${gp_if_now:-(not connected)}"
  echo "  Tencent : ${tencent_if_now:-(not connected)}"
  echo "  NetBird : ${nb_if_now:-(not connected / not installed)}"
  echo ""
  echo "Guarded protected routes:"
  local entry key role covered ips ip
  for entry in ${PINNED_PROTECTED_ROUTES[@]+"${PINNED_PROTECTED_ROUTES[@]}"}; do   # bash 3.2 + set -u: an empty array must not look unbound
    IFS=$'\t' read -r key role <<< "$(parse_protected_entry "$entry")"
    covered=""
    if [ -n "$nb_if_now" ]; then
      # Same criteria as the guard: check the netbird domain list first for domains,
      # then whether the resolved IP falls inside a scope subnet — with the same
      # per-role resolver choice
      if [ "$role" = gp ]; then
        ips=$(resolve_entry_ips "$key" "$(_resolve_names_gp "$key")")
      else
        ips=$(resolve_entry_ips "$key")
      fi
      if [ -n "$ips" ]; then
        for ip in $ips; do
          if [ "$(_pinned_target_if "$key" "$role" "$ip" "$nb_if_now" || true)" = "$nb_if_now" ]; then
            covered=" ← taken over by netbird"
            break
          fi
        done
      elif [ "$(_pinned_target_if "$key" "$role" "" "$nb_if_now" || true)" = "$nb_if_now" ]; then
        covered=" ← taken over by netbird"
      fi
    fi
    echo "  - $key -> $role$covered"
  done
  echo ""
  echo "Guarded GP internal domains:"
  local d f dd known
  for d in ${GP_INTERNAL_DOMAINS[@]+"${GP_INTERNAL_DOMAINS[@]}"}; do
    if [ -n "$nb_if_now" ] && _netbird_domain_in_scope "$d"; then
      echo "  - $d ← taken over by netbird"
    else
      echo "  - $d"
    fi
  done
  # CNAME targets the DNS guard pinned by itself during its rounds — not listed in
  # the config, so only files actually present (and ours by the marker) are shown
  for f in "$RESOLVER_DIR"/*; do
    [ -f "$f" ] || continue
    _resolver_file_is_ours "$f" || continue
    d=$(basename "$f")
    known=""
    for dd in ${GP_INTERNAL_DOMAINS[@]+"${GP_INTERNAL_DOMAINS[@]}"}; do
      [ "$d" = "$dd" ] && { known=1; break; }
    done
    [ "$known" = 1 ] && continue
    echo "  - $d (auto-discovered CNAME target)"
  done
}
