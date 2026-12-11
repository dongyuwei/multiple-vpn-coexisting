#!/bin/bash
#
# multiple-vpn-coexisting-without-proxy.sh — VPN coexistence management only (no proxy mode)
#
# Usage: sudo bash ./multiple-vpn-coexisting-without-proxy.sh
#   After startup, press Ctrl+C to exit; protected routes + /etc/hosts are cleaned up automatically
#
# Notes:
#   - This script does NOT support --proxy-for-aws-vpn (passing it fails immediately)
#     To proxy the AWS VPN endpoint (home network / behind the GFW), use instead:
#       sudo bash ./multiple-vpn-coexisting-brook.sh --proxy-for-aws-vpn
#       sudo bash ./multiple-vpn-coexisting-tailscale.sh --proxy-for-aws-vpn
#   - VPN coexistence management only (equivalent to running either of the other two
#     scripts without arguments):
#       - Protected-route repair guard: detects each VPN interface automatically and
#         covers subnet conflicts with /32 host routes
#       - GP internal-domain DNS guard: resolves internal domains via GP DNS and
#         updates /etc/hosts
#   - Mutually exclusive with the brook and tailscale variants (they share the protected
#     routes and the /etc/hosts marker block); at startup the other variants' run locks
#     are checked and startup is refused if one is running
#
# VPN coexistence (this script's entire feature set):
#   - Protected-route repair guard: detects each VPN interface automatically, repairs subnet conflicts
#   - GP internal-domain DNS guard: resolves internal domains via GP DNS and updates /etc/hosts
#

set -euo pipefail

# cd to the script's own directory so relative paths always work
cd "$(dirname "$0")"

# ===== Source the shared library (STATE_DIR must be set before sourcing) =====
STATE_DIR="/tmp/aws-vpn-coexisting"
source ./vpn-coexisting-shared.sh

# ===== The other two schemes' run locks (for mutual-exclusion checks; protected routes
# and /etc/hosts are shared with them) =====
BROOK_LOCK_DIR="/tmp/aws-vpn-proxy/run.lock"
TAILSCALE_LOCK_DIR="/tmp/aws-vpn-proxy-tailscale/run.lock"

# ===== Argument check: this script does not support --proxy-for-aws-vpn =====
for arg in "$@"; do
  case "$arg" in
    --proxy-for-aws-vpn|--proxy-for-aws-vpn=*)
      err "This script does not support --proxy-for-aws-vpn (no-proxy mode; VPN coexistence management only)."
      err "To proxy the AWS VPN endpoint, use:"
      err "  sudo bash ./multiple-vpn-coexisting-brook.sh --proxy-for-aws-vpn"
      err "  sudo bash ./multiple-vpn-coexisting-tailscale.sh --proxy-for-aws-vpn"
      exit 1
      ;;
  esac
done

# ===== Check root =====
if [ "$(id -u)" -ne 0 ]; then
  err "Root privileges required (to change routes / /etc/hosts). Use: sudo bash $0"
  exit 1
fi

# ===== Initialization =====
init_coexisting

# ===== Mutual exclusion with the other schemes (running both would fight over protected
# routes and /etc/hosts) =====
check_other_lock() {
  local lock_dir="$1" name="$2"
  [ -d "$lock_dir" ] || return 0
  local p=""
  [ -f "$lock_dir/pid" ] && p=$(cat "$lock_dir/pid" 2>/dev/null || true)
  if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
    err "$name is running (PID $p); this script is mutually exclusive with it — stop it first."
    exit 1
  fi
  # The other lock exists but its process already exited (stale lock): each script's own
  # lock mechanism reclaims its own stale locks, so proceed
}
check_other_lock "$BROOK_LOCK_DIR" "multiple-vpn-coexisting-brook.sh (brook variant)"
check_other_lock "$TAILSCALE_LOCK_DIR" "multiple-vpn-coexisting-tailscale.sh (tailscale variant)"
ok "Environment checks passed (no other scheme instance detected)"

# ===== Run lock =====
acquire_coexisting_lock

# ===== Cleanup function =====
cleanup() {
  set +e  # cleanup must run to completion (especially releasing the run lock); no single failure may abort it
  log "Starting cleanup..."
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

# ========================================================================
# VPN coexistence: protected-route repair + GP internal-domain DNS guard (this script's
# entire feature set)
# ========================================================================

# Start the route guard daemon (repairs protected-route conflicts)
log "Step 1: Starting the route guard daemon (monitors protected-route conflicts, auto-detects interfaces)..."
start_route_guard

# Repair the protected routes once right away
log "Step 2: Repairing protected routes once (prints only what was actually repaired)..."
fix_protected_routes_once
log "(no output = routes already correct or interfaces not ready; the guard will repair those automatically once the VPN is up)"

# Start the DNS guard daemon (GP internal-domain resolution)
log "Step 3: Starting the DNS guard daemon (GP internal-domain resolution)..."
start_dns_guard

# ===== Status display =====
echo ""
echo -e "${GREEN}========================================${NC}"
echo -e "${GREEN}  VPN coexistence management is ready! (no-proxy mode)${NC}"
echo -e "${GREEN}========================================${NC}"
echo ""
echo "This script only manages VPN coexistence (protected-route repair + GP DNS guard); --proxy-for-aws-vpn is not supported."
echo "To proxy the AWS VPN endpoint (home network / behind the GFW), use:"
echo "  sudo bash ./multiple-vpn-coexisting-brook.sh --proxy-for-aws-vpn"
echo "  or"
echo "  sudo bash ./multiple-vpn-coexisting-tailscale.sh --proxy-for-aws-vpn"
echo ""

show_coexisting_status

RG_PID=$(cat "$ROUTE_GUARD_PID_FILE" 2>/dev/null || echo ?)
DG_PID=$(cat "$DNS_GUARD_PID_FILE" 2>/dev/null || echo ?)
echo ""
echo "Route guard PID: $RG_PID (log: $STATE_DIR/route_guard.log)"
echo "DNS guard PID: $DG_PID (log: $STATE_DIR/dns_guard.log)"
echo "Press Ctrl+C to exit; protected routes + /etc/hosts are cleaned up automatically."
echo ""

# Keep running
log "Running... (Ctrl+C to exit)"
while true; do sleep 86400; done
