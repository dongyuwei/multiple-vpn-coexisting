#!/bin/bash
#
# multiple-vpn-coexisting-brook.sh — one-shot sing-box proxy for the AWS Client VPN endpoint
#
# Usage: sudo bash ./multiple-vpn-coexisting-brook.sh [--proxy-for-aws-vpn]
#   After startup, press Ctrl+C to exit; routes are cleaned up automatically
#
# Flags:
#   --proxy-for-aws-vpn    enable proxy mode (needed on home networks, not on office networks)
#                          default false: VPN coexistence management only (protected-route
#                          repair + GP DNS guard)
#
# How it works (proxy mode):
#   1. Resolve the current AWS VPN endpoint IP through brook (socks5 1080)
#   2. Generate the sing-box config dynamically (write the IPs into ip_cidr rules so
#      direct-to-IP traffic also goes through the proxy)
#   3. Start the sing-box TUN (utun101, auto_route=false)
#   4. Point the endpoint IP host routes at utun101 (surgical steering, no other traffic touched)
#   5. Background guard monitors and repairs protected routes (covers subnet conflicts
#      with GP and other VPNs)
#   6. On exit (trap), routes are removed and sing-box is stopped automatically
#
# VPN coexistence (always running, independent of proxy mode):
#   - Protected-route repair guard: detects each VPN interface automatically, repairs subnet conflicts
#   - GP internal-domain DNS guard: resolves internal domains via GP DNS and updates /etc/hosts
#

set -euo pipefail

# cd to the script's own directory so relative paths (./sing-box, ./sing-box-aws-vpn.json,
# etc.) work no matter where the script is invoked from
cd "$(dirname "$0")"

# ===== Proxy scheme configuration =====
SING_BOX="./sing-box"
CONFIG="./sing-box-aws-vpn.json"
TUN_IF="utun101"
BROOK_SOCKS="socks5h://127.0.0.1:1080"
# Endpoint IP auto-refresh: re-resolve via brook every N seconds and pin newly appeared
# endpoint /32s onto $TUN_IF (AWS rotates its endpoint ENI set mid-session)
ENDPOINT_REFRESH_INTERVAL="${ENDPOINT_REFRESH_INTERVAL:-120}"
# Dedicated endpoint guard cadence (seconds): re-pin stolen endpoint routes. Must stay
# far below the OpenVPN ping-restart window (pushed as 20 s) — the client steals the
# route on EVERY (re)connect, and a slow response kills the tunnel
ENDPOINT_REPIN_INTERVAL="${ENDPOINT_REPIN_INTERVAL:-2}"
# VPN_BASE (the AWS VPN endpoint) lives in config.sh (auto-loaded when the shared
# library is sourced; gitignored)

# ===== Source the shared library (STATE_DIR must be set before sourcing) =====
STATE_DIR="/tmp/aws-vpn-proxy"
source ./vpn-coexisting-shared.sh

# ===== Proxy scheme state files =====
RESOLVED_IPS_FILE="$STATE_DIR/resolved_ips"
SINGBOX_PID_FILE="$STATE_DIR/singbox.pid"
ENDPOINT_GUARD_PID_FILE="$STATE_DIR/endpoint_guard.pid"

# ===== Endpoint route maintenance =====
# Two failure modes attack the endpoint routes, both observed live:
#   1. Route steal on EVERY (re)connect: the OpenVPN client receives
#      `redirect-gateway def1` from the server and, to avoid a routing loop, adds a
#      host route for the dialed endpoint IP via the ORIGINAL gateway (en0) —
#      clobbering our utun101 pin. Endpoint packets then go direct → GFW drops them →
#      the server receives no pings → the client dies on pushed `ping-restart 20`
#      (~25 s cycle with the 5 s restart pause, plus a fresh SSO/SAML challenge).
#   2. AWS rotates its endpoint ENI set: startup's resolve (random-prefix DNS returns
#      a random SUBSET of the pool) misses IPs the client may dial later.
# Countermeasures (two independent loops, both no-ops when everything is fine):
#   - dedicated endpoint guard (every ENDPOINT_REPIN_INTERVAL seconds, default 2):
#     a cheap route-table check over the KNOWN endpoint set, purging and re-pinning
#     anything not on $TUN_IF — ~2 s recovery outruns the 20 s ping-restart clock.
#     Runs in its own fast subshell: the shared route guard's cycle is bloated by
#     protected-route dig timeouts and netbird probes (10-30 s), far too slow here.
#   - discovery (every ENDPOINT_REFRESH_INTERVAL seconds, default 120, via the shared
#     guard hook): resolve fresh IPs through brook and grow the known set.
# With sing-box's `final: brook-proxy`, a pinned route alone is sufficient — no config
# rewrite or sing-box restart is ever needed for a new or re-stolen endpoint IP.
KNOWN_IPS_FILE="$STATE_DIR/endpoint_ips.known"
BYPASS_IPS_FILE="$STATE_DIR/bypass_ips"

# All netstat lines carrying a route for $ip (interface column). `route -n get` is NOT
# enough for steal detection: the client's anti-loop route (gateway-style) and ours
# (-interface style) can COEXIST in the table, with route get showing only ours — the
# table itself is the source of truth
_routes_for_ip() {  # $1 = ip → prints interfaces, one per line, deduplicated
  netstat -rn -f inet 2>/dev/null \
    | awk -v ip="$1" '{d=$1; sub(/\/32$/, "", d)} d == ip {print $4}' | sort -u
}

known_endpoint_ips() {
  # Known set = persisted pool ∪ this session's resolved IPs (persisted across restarts)
  cat "$KNOWN_IPS_FILE" "$RESOLVED_IPS_FILE" 2>/dev/null \
    | sort -u | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || true
}

pin_endpoint_route() {  # $1 = ip; ensures exactly ONE /32 for it, on $TUN_IF
  local ip="$1" was n ifs
  ifs=$(_routes_for_ip "$ip")
  # No-op only when the table carries exactly our route (no foreign duplicates)
  [ "$ifs" = "$TUN_IF" ] && return 0
  was=$(route -n get "$ip" 2>/dev/null | awk '/interface/{print $2}' || true)
  # Purge EVERY route for this destination before pinning: the client's anti-loop entry
  # coexists with ours and `route get` may show either — only a full purge converges
  n=0
  while [ "$n" -lt 8 ] && route -n delete -host "$ip" 2>/dev/null; do
    n=$((n + 1))
  done
  if route -n add -host "$ip" -interface "$TUN_IF" 2>/dev/null; then
    echo "[$(date +%H:%M:%S)] 🔄 Pinned endpoint route: $ip -> $TUN_IF (was: ${was:-none}, purged $n)"
    echo "$ip" >> "$RESOLVED_IPS_FILE" 2>/dev/null || true
    grep -qx "$ip" "$KNOWN_IPS_FILE" 2>/dev/null || echo "$ip" >> "$KNOWN_IPS_FILE"
  fi
}

repin_endpoint_routes() {
  local ip
  while IFS= read -r ip; do
    [ -n "$ip" ] || continue
    pin_endpoint_route "$ip"
  done < <(known_endpoint_ips)
  return 0
}

# ===== Brook upstream bypass =====
# The VPN server pushes `redirect-gateway def1`: after connect, 0.0.0.0/1 + 128.0.0.0/1
# send EVERYTHING (except the endpoint /32 the client exempts) through the tunnel —
# including the brook client's own upstream connections (WSS to the VPS / its reverse
# proxy). That drags the tunnel's own transport into the tunnel (a loop), the data
# channel starves, and OpenVPN ping-restart (20 s) tears the session down.
# Countermeasure: pin brook's upstream peers to the PHYSICAL default path.
# def1 never replaces the default route entry itself — it only outranks it with /1s —
# so `route -n get default` always yields the physical gateway, even mid-tunnel.
#
# The pin must exist ONLY while those /1 routes are installed. When nothing captures
# the upstream, the default route already takes it out the physical path, and keeping
# a static host route anyway is actively harmful: a standing static route OUTLIVES a
# DHCP address change (e.g. after a router reboot) still bound to the interface's old
# address, after which every connect() to that IP fails instantly on this machine with
# EADDRNOTAVAIL ("Can't assign requested address") — taking the whole brook channel
# down while the script is merely running, AWS VPN connected or not.
# While pinned, the route is re-created whenever the physical path it was pinned on
# (interface, gateway, or interface address) is no longer the current one.
# State file (bypass_ips): one line per known upstream IP —
#   "<ip> <iface>|<gw>|<ifaddr>"  pinned, on that exact physical path
#   "<ip> -"                      known, not pinned
_default_path() {  # prints "<iface> <gateway|->" (an interface route's "link#N" gateway → "-")
  route -n get default 2>/dev/null \
    | awk '/interface/{ifc=$2} /gateway/{gw=$2} END {if (gw ~ /^link#/) gw="-"; if (ifc != "") printf "%s %s\n", ifc, (gw != "" ? gw : "-")}'
}

_ifaddr4() {  # $1 = iface → its first IPv4 address (empty if none)
  ifconfig "$1" 2>/dev/null | awk '/inet /{print $2; exit}'
}

_def1_active() {  # true while redirect-gateway def1 style routes (0/1 + 128.0/1) are installed
  netstat -rn -f inet 2>/dev/null | awk '$1 == "0/1" || $1 == "128.0/1" {f=1} END {exit !f}'
}

_route_paths_for_ip() {  # $1 = ip → one "<iface>|<gateway>" per table row (link# → "-")
  netstat -rn -f inet 2>/dev/null \
    | awk -v ip="$1" '{d=$1; sub(/\/32$/, "", d)} d == ip {g=$2; if (g ~ /^link#/) g="-"; print $4 "|" g}' \
    | sort -u
}

_bypass_key() {  # identity of the physical path RIGHT NOW: "<iface>|<gw>|<iface addr>"
  local path ifc gw
  path=$(_default_path) || return 1
  ifc="${path%% *}"; gw="${path#* }"
  [ -n "$ifc" ] || return 1
  printf '%s|%s|%s' "$ifc" "$gw" "$(_ifaddr4 "$ifc")"
}

_bypass_record() {  # $1 = ip, $2 = key ("-" = known but not pinned); rewrites that line
  local tmp="$BYPASS_IPS_FILE.$$"
  awk -v ip="$1" '$1 != ip' "$BYPASS_IPS_FILE" 2>/dev/null > "$tmp"
  echo "$1 $2" >> "$tmp"
  mv -f "$tmp" "$BYPASS_IPS_FILE" 2>/dev/null || rm -f "$tmp"
}

brook_peer_ips() {  # established remote peers of whatever listens on the brook socks5 port
  local pid line remote rip
  for pid in $(lsof -nP -iTCP:1080 -sTCP:LISTEN -t 2>/dev/null); do
    while IFS= read -r line; do
      line="${line%% (*}"
      remote="${line#*->}"
      [ "$remote" = "$line" ] && continue
      rip="${remote%%:*}"
      echo "$rip" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || continue
      case "$rip" in 127.*) continue ;; esac
      echo "$rip"
    done < <(lsof -nP -a -p "$pid" -iTCP -sTCP:ESTABLISHED 2>/dev/null | awk 'NR>1 {print $9}')
  done | sort -u
}

# Drop every pin we own: used when nothing captures the upstream any more
_release_bypass_pins() {
  local ip key n
  while read -r ip key; do
    [ -n "$ip" ] && [ "$key" != "-" ] || continue
    n=0
    while [ "$n" -lt 8 ] && route -n delete -host "$ip" 2>/dev/null; do
      n=$((n + 1))
    done
    _bypass_record "$ip" "-"
    [ "$n" -gt 0 ] && echo "[$(date +%H:%M:%S)] ♻️ Released brook bypass: $ip (no full-tunnel capture; the default route applies)"
  done < "$BYPASS_IPS_FILE"
  return 0
}

repin_bypass_routes() {
  local ip peers key path ifc gw recorded paths n
  # Keep learning brook's upstream peers even when nothing needs pinning yet, so the
  # IP is already known by the time a full tunnel appears (a dial made during the
  # capture hangs and never shows up as an established socket)
  peers=$(brook_peer_ips)
  while IFS= read -r ip; do
    [ -n "$ip" ] || continue
    awk -v ip="$ip" '$1 == ip {f=1} END {exit !f}' "$BYPASS_IPS_FILE" 2>/dev/null \
      || echo "$ip -" >> "$BYPASS_IPS_FILE"
  done <<< "$peers"
  if ! _def1_active; then
    _release_bypass_pins
    return 0
  fi
  key=$(_bypass_key) || return 0
  ifc="${key%%|*}"
  path="${key#*|}"; gw="${path%%|*}"
  while read -r ip recorded; do
    [ -n "$ip" ] || continue
    paths=$(_route_paths_for_ip "$ip")
    # Fresh = exactly one row, on this very path, pinned on the path as it is NOW
    if [ -n "$paths" ] && [ "$recorded" = "$key" ] && [ "$paths" = "$ifc|$gw" ]; then
      continue
    fi
    n=0
    while [ "$n" -lt 8 ] && route -n delete -host "$ip" 2>/dev/null; do
      n=$((n + 1))
    done
    if [ "$gw" = "-" ]; then
      route -n add -host "$ip" -interface "$ifc" 2>/dev/null || continue
    else
      route -n add -host "$ip" "$gw" 2>/dev/null || continue
    fi
    _bypass_record "$ip" "$key"
    echo "[$(date +%H:%M:%S)] 🔄 Pinned brook bypass: $ip -> ${gw} (${ifc}) (was: ${paths:-default})"
  done < "$BYPASS_IPS_FILE"
  return 0
}

# Remove the bypass routes we pinned (exit cleanup + step-0 leftovers).
# Only entries recorded as pinned are touched — a merely known IP may have host
# routes owned by someone else
delete_bypass_routes() {
  [ -f "$BYPASS_IPS_FILE" ] || return 0
  local ip key n
  while read -r ip key; do
    [ -n "$ip" ] && [ "$key" != "-" ] || continue
    n=0
    while [ "$n" -lt 8 ] && route -n delete -host "$ip" 2>/dev/null; do
      n=$((n + 1))
    done
  done < "$BYPASS_IPS_FILE"
  rm -f "$BYPASS_IPS_FILE"
}

# Dedicated fast guard: only cheap route/netstat/lsof lookups — no DNS or netbird calls
start_endpoint_guard() {
  (
    while true; do
      repin_endpoint_routes
      repin_bypass_routes
      sleep "$ENDPOINT_REPIN_INTERVAL"
    done
  ) >> "$STATE_DIR/endpoint_guard.log" 2>&1 &
  echo $! > "$ENDPOINT_GUARD_PID_FILE"
  ok "Endpoint guard daemon started (PID $(cat "$ENDPOINT_GUARD_PID_FILE")), re-pinning endpoint + brook bypass routes every ${ENDPOINT_REPIN_INTERVAL}s"
}

discover_endpoint_ips() {
  local now last stamp prefix host ip i
  now=$(date +%s)
  stamp="$STATE_DIR/endpoint_refresh.stamp"
  last=$(cat "$stamp" 2>/dev/null || echo 0)
  if [ $(( now - last )) -lt "$ENDPOINT_REFRESH_INTERVAL" ]; then
    return 0
  fi
  echo "$now" > "$stamp" 2>/dev/null || true
  # Resolve a few random-prefix hostnames through brook, like step 1 does
  for i in 1 2 3 4 5; do
    prefix=$(head -c 5 /dev/urandom | xxd -p 2>/dev/null)
    host="${prefix}.${VPN_BASE}"
    ip=$(curl -s --max-time 6 -x "$BROOK_SOCKS" "https://dns.google/resolve?name=${host}&type=A" \
      | python3 -c "import sys,json;d=json.load(sys.stdin);print((d.get('Answer') or [{}])[0].get('data',''))" 2>/dev/null || true)
    echo "$ip" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || continue
    pin_endpoint_route "$ip"
  done
  return 0
}
# Hook called by the shared route guard every round (see vpn-coexisting-shared.sh).
# Only the slow discovery lives here; the fast re-pin loop is start_endpoint_guard.
coexisting_guard_hook() {
  # Endpoint maintenance only makes sense in proxy mode (utun101 exists then)
  $PROXY_FOR_AWS_VPN || return 0
  discover_endpoint_ips
}

# ===== Parse arguments =====
parse_coexisting_args "$@"

# ===== Check root =====
if [ "$(id -u)" -ne 0 ]; then
  err "Root privileges required (to create the TUN interface). Use: sudo bash $0"
  exit 1
fi

# ===== Initialization =====
init_coexisting

# ===== Dependency checks =====
if $PROXY_FOR_AWS_VPN; then
  [ -x "$SING_BOX" ] || { err "sing-box not found: $SING_BOX"; exit 1; }
  [ -f "$CONFIG" ] || { err "config not found: $CONFIG"; exit 1; }
  # Check that brook is listening on 1080
  if ! nc -z -w 2 127.0.0.1 1080 2>/dev/null; then
    err "brook socks5 port 1080 is not listening. Start Brook first."
    exit 1
  fi
  ok "Dependency checks passed (sing-box + brook)"
fi

# ===== Run lock =====
acquire_coexisting_lock

# ===== Cleanup function =====
cleanup() {
  set +e  # cleanup must run to completion (especially releasing the run lock); no single failure may abort it
  log "Starting cleanup..."

  # ---- Proxy-specific cleanup ----
  # Remove endpoint routes
  if [ -f "$RESOLVED_IPS_FILE" ]; then
    while IFS= read -r ip; do
      [ -z "$ip" ] && continue
      if route -n get "$ip" 2>/dev/null | grep -q "$TUN_IF"; then
        route -n delete -host "$ip" 2>/dev/null && ok "Removed route $ip -> $TUN_IF" || warn "Failed to remove route $ip"
      fi
    done < "$RESOLVED_IPS_FILE"
    rm -f "$RESOLVED_IPS_FILE"
  fi

  # Stop the endpoint guard daemon
  kill_from_pidfile "$ENDPOINT_GUARD_PID_FILE" "endpoint guard daemon"
  # Remove the brook upstream bypass routes we added
  delete_bypass_routes

  # Stop sing-box
  if [ -f "$SINGBOX_PID_FILE" ]; then
    SB_PID=$(cat "$SINGBOX_PID_FILE" 2>/dev/null || true)
    if [ -n "$SB_PID" ] && kill -0 "$SB_PID" 2>/dev/null; then
      log "Stopping sing-box (PID $SB_PID)..."
      kill "$SB_PID" 2>/dev/null || true
      sleep 1
      kill -9 "$SB_PID" 2>/dev/null || true
      ok "sing-box stopped"
    fi
    rm -f "$SINGBOX_PID_FILE"
  fi

  # Clean up leftover routes pointing at utun101
  netstat -rn -f inet 2>/dev/null | awk -v tun="$TUN_IF" 'NR>2 && $1 !~ /^(default|default-link)/ && $4==tun {print $1}' | while read -r dest; do
    case "$dest" in
      */*) ;;
      *) route -n delete -host "$dest" 2>/dev/null && ok "Cleaned up leftover route $dest" || true ;;
    esac
  done

  # ---- Generic cleanup ----
  coexisting_cleanup

  ok "Cleanup done. Bye 👋"
}
# EXIT does all the cleanup; INT/TERM only exit (exit fires the EXIT trap), so cleanup never runs twice
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ===== Step 0: clean up state left over from the last run (idempotent) =====
log "Step 0: Cleaning up state from the previous run..."
# Generic cleanup: stale daemons + /etc/hosts + protected routes
coexisting_step0_cleanup

# Proxy-specific step 0
kill_from_pidfile "$ENDPOINT_GUARD_PID_FILE" "endpoint guard daemon"
delete_bypass_routes  # bypass routes left over from an abnormal exit
OLD_SB=$(pgrep -f "sing-box run -c $CONFIG" 2>/dev/null || true)
if [ -n "$OLD_SB" ]; then
  warn "Found an old sing-box process (PID $OLD_SB), stopping it first"
  kill "$OLD_SB" 2>/dev/null || true
  sleep 1
  kill -9 "$OLD_SB" 2>/dev/null || true
fi
log "Cleaning up old routes pointing at $TUN_IF..."
netstat -rn -f inet 2>/dev/null | awk -v tun="$TUN_IF" 'NR>2 && $1 !~ /^(default|default-link)/ && $4==tun {print $1}' | while read -r dest; do
  case "$dest" in
    */*) ;;
    *) route -n delete -host "$dest" 2>/dev/null && ok "Removed old route $dest" || true ;;
  esac
done
: > "$RESOLVED_IPS_FILE"

# ========================================================================
# Proxy mode: brook + sing-box
# ========================================================================
if $PROXY_FOR_AWS_VPN; then

  # ===== Step 1: resolve the AWS endpoint IP (remotely, via brook) =====
  log "Step 1: Resolving the AWS VPN endpoint IP via brook..."
  IPS=""
  for i in $(seq 1 10); do
    PREFIX=$(head -c 5 /dev/urandom | xxd -p 2>/dev/null)
    HOST="${PREFIX}.${VPN_BASE}"
    IP=$(curl -s --max-time 6 -x "$BROOK_SOCKS" "https://dns.google/resolve?name=${HOST}&type=A" \
      | python3 -c "import sys,json;d=json.load(sys.stdin);print((d.get('Answer') or [{}])[0].get('data',''))" 2>/dev/null || true)
    if [ -n "$IP" ]; then
      IPS="$IPS $IP"
      echo "$IP" >> "$RESOLVED_IPS_FILE"
    fi
    UNIQUE_COUNT=$(echo "$IPS" | tr ' ' '\n' | sort -u | wc -l | tr -d ' ')
    [ "$UNIQUE_COUNT" -ge 3 ] && break
  done

  UNIQUE_IPS=$(echo "$IPS" | tr ' ' '\n' | sort -u | grep -v '^$')
  IP_COUNT=$(echo "$UNIQUE_IPS" | wc -l | tr -d ' ')

  if [ "$IP_COUNT" -eq 0 ]; then
    err "Failed to resolve the endpoint IP. Check that brook (1080) is working."
    exit 1
  fi

  ok "Resolved $IP_COUNT endpoint IP(s):"
  for ip in $UNIQUE_IPS; do echo "   - $ip"; done
  # Seed the persistent known-endpoint pool (survives restarts; feeds the 5 s repin loop)
  for ip in $UNIQUE_IPS; do
    grep -qx "$ip" "$KNOWN_IPS_FILE" 2>/dev/null || echo "$ip" >> "$KNOWN_IPS_FILE"
  done

  # ===== Step 2: generate the sing-box config dynamically (write ip_cidr rules) =====
  log "Step 2: Generating the sing-box config dynamically (writing endpoint IPs into ip_cidr rules)..."
  # Build the ip_cidr array (append /32 to each IP)
  IP_CIDR_JSON=""
  for ip in $UNIQUE_IPS; do
    if [ -n "$IP_CIDR_JSON" ]; then
      IP_CIDR_JSON="$IP_CIDR_JSON,"
    fi
    IP_CIDR_JSON="$IP_CIDR_JSON\"${ip}/32\""
  done

  # Back up the pristine config (create .orig only once, keeping an untouched "golden master")
  # Afterwards every write is atomic (temp file + os.replace), so the config can never
  # end up half-written
  CONFIG_ORIG="${CONFIG}.orig"
  if [ ! -f "$CONFIG_ORIG" ]; then
    cp "$CONFIG" "$CONFIG_ORIG" && ok "Backed up the original config to $CONFIG_ORIG"
  fi

  # Remember the current config file's permissions and restore them after writing
  # (see the note below the PYEOF block)
  CONFIG_MODE=$(stat -f '%Lp' "$CONFIG" 2>/dev/null || echo 644)

  # Update the ip_cidr rules in the config with python3
  # Note: variables are passed via environment variables to avoid quoting conflicts
  # during shell expansion
  # Atomic write: temp file in the same directory, then os.replace (atomic on the same
  # filesystem)
  CONFIG_PATH="$CONFIG" IP_CIDR_LIST="$IP_CIDR_JSON" python3 <<'PYEOF'
import json, os, tempfile
config_path = os.environ['CONFIG_PATH']
ip_cidr_str = os.environ['IP_CIDR_LIST']
ip_cidr_list = [s.strip().strip('"') for s in ip_cidr_str.split(',') if s.strip()]

with open(config_path, 'r') as f:
    config = json.load(f)

# Structure validation: error out if required fields are missing, avoiding an invalid config
assert isinstance(config, dict), "config root is not an object"
assert "route" in config and isinstance(config["route"], dict), "missing route section"
assert "rules" in config["route"] and isinstance(config["route"]["rules"], list), "missing route.rules array"

ip_cidr_rule = {"ip_cidr": ip_cidr_list, "outbound": "brook-proxy"}
rules = config["route"]["rules"]
updated = False
for i, rule in enumerate(rules):
    if isinstance(rule, dict) and "ip_cidr" in rule:
        rules[i] = ip_cidr_rule
        updated = True
        break
if not updated:
    rules.append(ip_cidr_rule)

# Atomic write: temp file in the same directory → os.replace
dirname = os.path.dirname(os.path.abspath(config_path))
fd, tmp = tempfile.mkstemp(dir=dirname, prefix=".sing-box-")
try:
    with os.fdopen(fd, 'w') as f:
        json.dump(config, f, indent=2)
    os.replace(tmp, config_path)
except Exception:
    try: os.unlink(tmp)
    except OSError: pass
    raise
print("  ip_cidr rules updated:", ip_cidr_list)
PYEOF

  # The script runs under sudo; the mkstemp-written config ends up root-owned with mode
  # 600, unreadable by the real user (even `git diff` would report Permission denied).
  # Give ownership back to the real user and restore the original mode.
  # The .orig created by the first cp is root-owned too; handle both.
  if [ -n "${SUDO_USER:-}" ]; then
    chown "$SUDO_USER:staff" "$CONFIG" "$CONFIG_ORIG" 2>/dev/null || true
  fi
  chmod "$CONFIG_MODE" "$CONFIG" 2>/dev/null || true

  # Validate the config; restore from .orig on failure so the next start has a clean baseline
  if ! "$SING_BOX" check -c "$CONFIG" 2>/dev/null; then
    err "Config validation failed"
    if [ -f "$CONFIG_ORIG" ]; then
      cp "$CONFIG_ORIG" "$CONFIG" && warn "Restored the original config from $CONFIG_ORIG"
    fi
    exit 1
  fi
  ok "Config validation passed"

  # ===== Step 3: start sing-box =====
  log "Step 3: Starting sing-box (TUN $TUN_IF)..."
  SB_LOG="$STATE_DIR/singbox.log"
  : > "$SB_LOG"
  # Redirect straight to the log file: don't use "... | tee", otherwise $! is tee's PID,
  # cleanup would kill the wrong process, and sing-box would be orphaned still holding utun101
  "$SING_BOX" run -c "$CONFIG" >"$SB_LOG" 2>&1 &
  SB_PID=$!
  echo "$SB_PID" > "$SINGBOX_PID_FILE"

  sleep 2
  if ! ifconfig "$TUN_IF" >/dev/null 2>&1; then
    err "The $TUN_IF interface did not appear after starting sing-box. Log:"
    tail -20 "$SB_LOG"
    exit 1
  fi
  ok "sing-box started (PID $SB_PID), TUN interface $TUN_IF ready"

  # ===== Step 4: add endpoint host routes =====
  log "Step 4: Adding endpoint host routes -> $TUN_IF..."
  for ip in $UNIQUE_IPS; do
    if route -n get "$ip" 2>/dev/null | grep -q "$TUN_IF"; then
      warn "$ip is already on $TUN_IF, skipping"
    else
      route -n add -host "$ip" -interface "$TUN_IF" 2>/dev/null && ok "Route: $ip -> $TUN_IF" || warn "Failed to add route $ip"
    fi
  done
  # Dedicated fast guard: the VPN client re-adds an anti-loop route for the dialed
  # endpoint on every (re)connect; restoring within ~2 s outruns its ping-restart (20 s)
  start_endpoint_guard

  # ===== Step 5: verify endpoint reachability =====
  log "Step 5: Verifying endpoint reachability..."
  sleep 1
  for ip in $UNIQUE_IPS; do
    if nc -z -w 4 "$ip" 443 2>/dev/null; then
      ok "  $ip:443 TCP reachable ✅"
    else
      warn "  $ip:443 TCP unreachable (UDP may still work)"
    fi
  done

fi  # ---- end proxy mode ----

# ========================================================================
# VPN coexistence: protected-route repair + GP internal-domain DNS guard (always running)
# ========================================================================

# Start the route guard daemon (repairs protected-route conflicts)
log "Step 6: Starting the route guard daemon (monitors protected-route conflicts, auto-detects interfaces)..."
start_route_guard

# Repair the protected routes once right away
log "Step 7: Repairing protected routes once (prints only what was actually repaired)..."
fix_protected_routes_once
log "(no output = routes already correct or interfaces not ready; the guard will repair those automatically once the VPN is up)"

# Start the DNS guard daemon (GP internal-domain resolution)
log "Step 8: Starting the DNS guard daemon (GP internal-domain resolution)..."
start_dns_guard

# ===== Status display =====
echo ""
if $PROXY_FOR_AWS_VPN; then
  echo -e "${GREEN}========================================${NC}"
  echo -e "${GREEN}  AWS VPN proxy is ready! (sing-box scheme)${NC}"
  echo -e "${GREEN}========================================${NC}"
else
  echo -e "${GREEN}========================================${NC}"
  echo -e "${GREEN}  VPN coexistence management is ready!${NC}"
  echo -e "${GREEN}========================================${NC}"
  echo ""
  echo -e "  Proxy mode: ${YELLOW}off${NC} (office network; no need to proxy the AWS VPN)"
  echo -e "  To enable the proxy: sudo bash $0 --proxy-for-aws-vpn"
fi

echo ""
if $PROXY_FOR_AWS_VPN; then
  echo "Now open the AWS VPN Client and connect."
  echo ""
fi

show_coexisting_status

if $PROXY_FOR_AWS_VPN; then
  echo ""
  echo "Proxied endpoint IPs:"
  for ip in $UNIQUE_IPS; do echo "  - $ip"; done
  echo ""
  echo "sing-box PID: $SB_PID (log: $SB_LOG)"
  echo "Endpoint guard PID: $(cat "$ENDPOINT_GUARD_PID_FILE" 2>/dev/null || echo ?) (log: $STATE_DIR/endpoint_guard.log)"
  echo "Brook bypass: $(awk 'NF' "$BYPASS_IPS_FILE" 2>/dev/null | wc -l | tr -d ' ') upstream IP(s) known (pinned to the physical gateway only while a full-tunnel capture is active)"
fi
RG_PID=$(cat "$ROUTE_GUARD_PID_FILE" 2>/dev/null || echo ?)
DG_PID=$(cat "$DNS_GUARD_PID_FILE" 2>/dev/null || echo ?)
echo "Route guard PID: $RG_PID (log: $STATE_DIR/route_guard.log)"
echo "DNS guard PID: $DG_PID (log: $STATE_DIR/dns_guard.log)"
echo "Press Ctrl+C to exit; routes + /etc/hosts are cleaned up and sing-box stopped automatically."
echo ""

# Keep running
log "Running... (Ctrl+C to exit)"
if $PROXY_FOR_AWS_VPN; then
  wait "$SB_PID" 2>/dev/null || true
else
  while true; do sleep 86400; done
fi
