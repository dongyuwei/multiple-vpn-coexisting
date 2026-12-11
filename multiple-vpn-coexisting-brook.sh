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
# VPN_BASE (the AWS VPN endpoint) lives in config.sh (auto-loaded when the shared
# library is sourced; gitignored)

# ===== Source the shared library (STATE_DIR must be set before sourcing) =====
STATE_DIR="/tmp/aws-vpn-proxy"
source ./vpn-coexisting-shared.sh

# ===== Proxy scheme state files =====
RESOLVED_IPS_FILE="$STATE_DIR/resolved_ips"
SINGBOX_PID_FILE="$STATE_DIR/singbox.pid"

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
