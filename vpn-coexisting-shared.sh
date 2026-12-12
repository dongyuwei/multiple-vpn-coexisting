#!/bin/bash
#
# vpn-coexisting-shared.sh — shared function library for multi-VPN coexistence
#
# Sourced by multiple-vpn-coexisting-brook.sh and multiple-vpn-coexisting-tailscale.sh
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
#   coexisting_step0_cleanup          - step 0: clean up stale daemons/hosts/protected routes
#   coexisting_cleanup                - generic cleanup in cleanup() (stop daemons/hosts/protected routes/lock)
#   start_route_guard                 - start the route guard daemon
#   start_dns_guard                   - start the DNS guard daemon
#   show_coexisting_status            - show VPN interface/protected route/domain status
#   detect_netbird_if                 - detect the NetBird interface (empty if not installed/connected)
#

# ===== Precondition: STATE_DIR must be set by the main script before sourcing =====
if [ -z "${STATE_DIR:-}" ]; then
  echo "Error: STATE_DIR must be set before sourcing vpn-coexisting-shared.sh" >&2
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
  return 1 2>/dev/null || exit 1
fi
# shellcheck source=/dev/null
source "$COEXISTING_CONFIG"

# ===== Derived paths =====
: "${ROUTE_GUARD_PID_FILE:=$STATE_DIR/route_guard.pid}"
: "${DNS_GUARD_PID_FILE:=$STATE_DIR/dns_guard.pid}"
: "${LOCK_DIR:=$STATE_DIR/run.lock}"

# ===== Shared configuration =====
# User network config (PINNED_PROTECTED_ROUTES / GP_DNS_SERVERS / GP_INTERNAL_DOMAINS /
# GP_IF_IP_PATTERN) lives in config.sh (sourced above); the main script may still
# override it after sourcing. Entry format is documented in config.sh.example and
# README-brook.md.

# Marker for dynamic entries in /etc/hosts (used for cleanup)
HOSTS_MARKER_BEGIN="# --- aws-vpn-proxy hosts begin ---"
HOSTS_MARKER_END="# --- aws-vpn-proxy hosts end ---"
# The hosts file the DNS guard maintains; overridable so the tests never touch the real one
: "${HOSTS_FILE:=/etc/hosts}"

# Whether to proxy the AWS VPN (default false: office networks don't need it, home networks do)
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
        PROXY_FOR_AWS_VPN=false
        ;;
    esac
  done
}

# ===== Automatic interface detection =====
# macOS: openvpn-like processes hold a utun_control FD when creating a utun;
#        lsof shows [ctl com.apple.net.utun_control id X unit N];
#        verified that unit N maps to utun(N-1) (OpenVPN Connect: unit=9 ↔ utun8).
# Args: $1 = process match pattern (for pgrep -f)
# Output: utun interface name (e.g. utun8); empty if not connected/not found
_vpn_if_by_lsof() {
  local pattern="$1" pid unit cand
  for pid in $(pgrep -f "$pattern" 2>/dev/null || true); do
    unit=$(lsof -nP -p "$pid" 2>/dev/null \
            | grep -oE 'utun_control id [0-9]+ unit [0-9]+' \
            | grep -oE 'unit [0-9]+' | awk '{print $2}' | tail -1 || true)
    [ -z "$unit" ] && continue
    # unit N → utun(N-1); verify it exists and has an inet address; try utunN as well (defensive)
    cand="utun$((unit - 1))"
    if ifconfig "$cand" 2>/dev/null | grep -q 'inet '; then echo "$cand"; return 0; fi
    cand="utun${unit}"
    if ifconfig "$cand" 2>/dev/null | grep -q 'inet '; then echo "$cand"; return 0; fi
  done
  return 0
}

# Find the last "Connected via utunX" in an OpenVPN-style app log
# Args: $1 = log file path
_vpn_if_by_log() {
  local logf="$1" cand
  [ -f "$logf" ] || return 0
  cand=$(grep -oE 'Connected via utun[0-9]+' "$logf" 2>/dev/null | tail -1 | grep -oE 'utun[0-9]+' || true)
  [ -n "$cand" ] && ifconfig "$cand" 2>/dev/null | grep -q 'inet ' && echo "$cand"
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
  local status_file nbip cand
  status_file="$STATE_DIR/netbird_status.raw"
  _netbird_cli_to_file "$status_file" "$NETBIRD_CLI_TIMEOUT" netbird status \
    || { rm -f "$status_file" 2>/dev/null; return 0; }
  nbip=$(grep -m1 '^NetBird IP:' "$status_file" 2>/dev/null \
           | awk '{print $3}' | cut -d/ -f1)
  rm -f "$status_file" 2>/dev/null
  [ -z "$nbip" ] && return 0
  for cand in $(ifconfig -l 2>/dev/null | tr ' ' '\n' | grep '^utun'); do
    if ifconfig "$cand" 2>/dev/null | awk '/inet /{print $2}' | grep -qx "$nbip"; then
      echo "$cand"
      return 0
    fi
  done
  return 0
}

# Path of the NetBird route scope cache file
_netbird_scope_file() { printf '%s/netbird_scope.txt' "$STATE_DIR"; }

# Refresh the NetBird route scope cache (reused within the TTL)
# Parses netbird routes list (Selected entries only) into "N <cidr>" / "D <domain>" lines:
#   N lines come from the Network: field (CIDR subnets) and the Resolved IPs: field (recorded as /32)
#   D lines come from the Domains: field (domains covered by netbird DNS/domain routes)
# netbird not installed / CLI failed → write an empty file (treated as no coverage,
# falling back to the interface configured on the entry)
_netbird_refresh_scope_cache() {
  local scope_file tmp parsed now mtime
  scope_file=$(_netbird_scope_file)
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

# IPv4 → 32-bit integer; non-zero on invalid input
_ip_to_int() {
  local a b c d
  echo "$1" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  IFS=. read -r a b c d <<< "$1"
  echo $(( (a << 24) + (b << 16) + (c << 8) + d ))
}

# Whether an IP falls inside a CIDR subnet (IPv4 only)
_ip_in_cidr() {
  local ip="$1" cidr="$2" len mask ip_int net_int
  [[ "$cidr" == */* ]] || return 1
  len="${cidr#*/}"
  echo "$len" | grep -qE '^[0-9]+$' || return 1
  [ "$len" -ge 0 ] && [ "$len" -le 32 ] || return 1
  [ "$len" -eq 0 ] && return 0
  ip_int=$(_ip_to_int "$ip") || return 1
  net_int=$(_ip_to_int "${cidr%/*}") || return 1
  mask=$(( (0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF ))
  [ $(( ip_int & mask )) -eq $(( net_int & mask )) ]
}

# Whether an IP is inside the NetBird route scope (refresh the scope cache via
# _netbird_refresh_scope_cache first)
_netbird_ip_in_scope() {
  local scope_file cidr
  scope_file=$(_netbird_scope_file)
  [ -s "$scope_file" ] || return 1
  while IFS= read -r cidr; do
    _ip_in_cidr "$1" "$cidr" && return 0
  done < <(grep '^N ' "$scope_file" 2>/dev/null | awk '{print $2}')
  return 1
}

# Whether a domain is inside the NetBird route scope (exact match + "*.xxx" wildcard suffix)
_netbird_domain_in_scope() {
  local scope_file d pat
  scope_file=$(_netbird_scope_file)
  [ -s "$scope_file" ] || return 1
  d=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
  while IFS= read -r pat; do
    case "$pat" in
      "$d") return 0 ;;
      "*"*) [[ "$d" == *."${pat#\*.}" ]] && return 0 ;;
    esac
  done < <(grep '^D ' "$scope_file" 2>/dev/null | awk '{print $2}')
  return 1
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
detect_gp_if() {
  local ns ifname hits
  for ns in "${GP_DNS_SERVERS[@]}"; do
    ifname=$(route -n get "$ns" 2>/dev/null | awk '/interface/{print $2}' || true)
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
resolve_target_if() {
  case "$1" in
    aws|"")   detect_aws_vpn_if ;;
    gp)       detect_gp_if ;;
    tencent)  detect_tencent_vpn_if ;;
    netbird)  detect_netbird_if ;;
    *)        echo "$1" ;;
  esac
}

# ===== Protected routes =====

# Parse a PINNED_PROTECTED_ROUTES entry into key + role
# Output: "key\trole" (role=aws when there's no colon)
parse_protected_entry() {
  local entry="$1"
  if [[ "$entry" == *:* ]]; then
    printf '%s\t%s' "${entry%%:*}" "${entry##*:}"
  else
    printf '%s\taws' "$entry"
  fi
}

# Resolve a protected-route entry's key into a list of IPs: domain → dig (keep pure IP
# lines only), IP → returned as-is
resolve_entry_ips() {
  local key="$1"
  if echo "$key" | grep -qE "[a-zA-Z]"; then
    dig +short +time=2 +tries=1 "$key" 2>/dev/null | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || true
  else
    echo "$key"
  fi
}

# Delete all protected routes (shared by cleanup and step 0; the interface name doesn't
# matter for deletion — deleting by IP is enough)
delete_protected_routes() {
  local entry key ip
  for entry in "${PINNED_PROTECTED_ROUTES[@]}"; do
    IFS=$'\t' read -r key _ <<< "$(parse_protected_entry "$entry")"
    for ip in $(resolve_entry_ips "$key"); do
      route -n delete -host "$ip" 2>/dev/null && ok "Deleted protected route $ip ($key)" || true
    done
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
  local entry key role target_if ip current_if nb_if
  _netbird_refresh_scope_cache || true
  nb_if=$(detect_netbird_if || true)
  if [ -n "$nb_if" ] && ! ifconfig "$nb_if" >/dev/null 2>&1; then
    nb_if=""
  fi
  for entry in "${PINNED_PROTECTED_ROUTES[@]}"; do
    IFS=$'\t' read -r key role <<< "$(parse_protected_entry "$entry")"
    for ip in $(resolve_entry_ips "$key"); do
      target_if=$(_pinned_target_if "$key" "$role" "$ip" "$nb_if" || true)
      # Interface not ready (VPN not connected) → skip, probe again next round
      if [ -z "$target_if" ] || ! ifconfig "$target_if" >/dev/null 2>&1; then
        continue
      fi
      current_if=$(route -n get "$ip" 2>/dev/null | awk '/interface/{print $2}')
      if [ "$current_if" != "$target_if" ]; then
        # Note || true: deleting a non-existent route fails, which must not let set -e
        # kill the guard daemon
        route -n delete -host "$ip" 2>/dev/null || true
        route -n add -host "$ip" -interface "$target_if" 2>/dev/null \
          && echo "[$(date +%H:%M:%S)] 🔄 Repaired protected route: $ip ($key) -> $target_if (was: ${current_if:-none})" || true
      fi
    done
  done
}

# ===== GP internal-domain DNS guard =====

# Remove the dynamic entries this script added to /etc/hosts (by marker block)
clean_hosts() {
  if [ ! -f "$HOSTS_FILE" ]; then
    return
  fi
  if ! _hosts_block_present; then
    return
  fi
  # Note: sed -i needs -i '' on macOS
  sed -i '' -e "/${HOSTS_MARKER_BEGIN}/,/${HOSTS_MARKER_END}/d" "$HOSTS_FILE" 2>/dev/null
  ok "Cleaned dynamic entries from /etc/hosts"
}

# True while the marker block is in the hosts file
_hosts_block_present() {
  grep -qF "$HOSTS_MARKER_BEGIN" "$HOSTS_FILE" 2>/dev/null
}

# Resolve internal domains via GP's DNS and update /etc/hosts — but only while GP is
# really connected. With GP down there is nothing to resolve, and entries written
# earlier would keep overriding the system resolver (and NetBird's DNS) for domains
# this script has no business answering for any more
# Returns 0 = /etc/hosts was updated (the caller should flush the DNS cache)
# Returns 2 = the entries were removed because GP is not connected (flush as well)
# Returns 1 = nothing changed (GP not connected and nothing to remove / all resolutions
#            failed / content unchanged)
update_hosts() {
  local gp_if nb_if
  gp_if=$(detect_gp_if || true)
  if [ -z "$gp_if" ] || ! ifconfig "$gp_if" >/dev/null 2>&1; then
    _hosts_block_present && { clean_hosts; return 2; }
    return 1
  fi
  # When NetBird is connected, domains covered by its route scope are left to netbird
  # DNS for dynamic resolution; do not write static /etc/hosts entries (a static entry
  # would bypass netbird, and Pod IPs can drift)
  nb_if=$(detect_netbird_if || true)
  if [ -n "$nb_if" ]; then
    _netbird_refresh_scope_cache || true
  fi
  local entries="" domain ns ip
  for domain in "${GP_INTERNAL_DOMAINS[@]}"; do
    if [ -n "$nb_if" ] && _netbird_domain_in_scope "$domain"; then
      continue
    fi
    ip=""
    for ns in "${GP_DNS_SERVERS[@]}"; do
      ip=$(dig +short +time=2 +tries=1 @${ns} "$domain" 2>/dev/null | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' | head -1)
      [ -n "$ip" ] && break
    done
    if [ -n "$ip" ]; then
      entries="${entries}${ip}\t${domain}\n"
    else
      warn "DNS guard: failed to resolve $domain"
    fi
  done
  [ -z "$entries" ] && return 1
  # Compare against the existing marker block: skip rewriting when unchanged, to avoid
  # needlessly touching /etc/hosts + flushing the DNS cache every 30 seconds
  local current
  current=$(sed -n "/${HOSTS_MARKER_BEGIN}/,/${HOSTS_MARKER_END}/p" "$HOSTS_FILE" 2>/dev/null \
            | grep -vxF -e "$HOSTS_MARKER_BEGIN" -e "$HOSTS_MARKER_END" || true)
  [ "$current" = "$(printf "$entries")" ] && return 1
  _hosts_block_present && sed -i '' -e "/${HOSTS_MARKER_BEGIN}/,/${HOSTS_MARKER_END}/d" "$HOSTS_FILE" 2>/dev/null
  printf "%s\n" "$HOSTS_MARKER_BEGIN" >> "$HOSTS_FILE"
  printf "$entries" >> "$HOSTS_FILE"
  printf "%s\n" "$HOSTS_MARKER_END" >> "$HOSTS_FILE"
  return 0
}

# ===== Generic utilities =====

# Stop a leftover process by PID file (a guard daemon left behind by a previous
# kill -9 or other abnormal exit)
kill_from_pidfile() {
  local pidfile="$1" name="$2" pid
  [ -f "$pidfile" ] || return 0
  pid=$(cat "$pidfile" 2>/dev/null || true)
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    warn "Found leftover $name (PID $pid), stopping it first"
    kill "$pid" 2>/dev/null || true
    sleep 1
    kill -9 "$pid" 2>/dev/null || true
  fi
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
  ok "Run lock acquired (PID $$)"
}

# Release the run lock
release_coexisting_lock() {
  rm -rf "$LOCK_DIR" 2>/dev/null || true
}

# ===== Step 0: clean up state left over from the last run (idempotent) =====
# Cleans up stale daemons + /etc/hosts + protected routes
coexisting_step0_cleanup() {
  kill_from_pidfile "$ROUTE_GUARD_PID_FILE" "route guard daemon"
  kill_from_pidfile "$DNS_GUARD_PID_FILE" "DNS guard daemon"
  clean_hosts
  delete_protected_routes
}

# ===== Daemon management =====

# Start the route guard daemon (repairs protected-route conflicts)
# Each round also invokes coexisting_guard_hook when the main script defined one
# (the brook variant uses it to refresh endpoint routes); hook failures are ignored
start_route_guard() {
  (
    while true; do
      fix_protected_routes_once
      if command -v coexisting_guard_hook >/dev/null 2>&1; then
        coexisting_guard_hook || true
      fi
      sleep 5
    done
  ) >> "$STATE_DIR/route_guard.log" 2>&1 &
  local rg_pid=$!
  echo "$rg_pid" > "$ROUTE_GUARD_PID_FILE"
  ok "Route guard daemon started (PID $rg_pid), checking protected routes every 5 seconds"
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
  local hosts_rc=0
  # Resolve once immediately
  update_hosts || hosts_rc=$?
  case "$hosts_rc" in
    0) ok "/etc/hosts updated with GP internal domains" ;;
    2) ok "Removed the GP internal domains from /etc/hosts (GP is not connected)" ;;
    *) log "GP is not connected: its internal domains are left alone until GP connects" ;;
  esac
  # Flush the DNS cache
  _flush_dns_cache
  # Daemon: re-resolve every 30 seconds (IPs can change; GP may connect or drop any time)
  (
    while true; do
      sleep 30
      hosts_rc=0
      update_hosts 2>/dev/null || hosts_rc=$?
      case "$hosts_rc" in
        0)
          _flush_dns_cache
          echo "[$(date +%H:%M:%S)] 🔄 Updated /etc/hosts (GP internal domains)"
          ;;
        2)
          _flush_dns_cache
          echo "[$(date +%H:%M:%S)] 🔄 Removed the GP internal domains from /etc/hosts (GP is not connected)"
          ;;
      esac
    done
  ) >> "$STATE_DIR/dns_guard.log" 2>&1 &
  local dg_pid=$!
  echo "$dg_pid" > "$DNS_GUARD_PID_FILE"
  ok "DNS guard daemon started (PID $dg_pid), re-resolving GP internal domains every 30 seconds"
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
  # Remove dynamic entries from /etc/hosts
  clean_hosts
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
  for entry in "${PINNED_PROTECTED_ROUTES[@]}"; do
    IFS=$'\t' read -r key role <<< "$(parse_protected_entry "$entry")"
    covered=""
    if [ -n "$nb_if_now" ]; then
      # Same criteria as the guard: check the netbird domain list first for domains,
      # then whether the resolved IP falls inside a scope subnet
      ips=$(resolve_entry_ips "$key")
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
  local d
  for d in "${GP_INTERNAL_DOMAINS[@]}"; do
    if [ -n "$nb_if_now" ] && _netbird_domain_in_scope "$d"; then
      echo "  - $d ← taken over by netbird"
    else
      echo "  - $d"
    fi
  done
}
