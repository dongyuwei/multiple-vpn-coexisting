#!/bin/bash
#
# multiple-vpn-coexisting-brook.sh — the brook variant of multi-VPN coexistence
#
# The channel-specific code lives in channels/brook.sh; this script is the
# lifecycle driver (arguments, root check, lock, traps, step 0, guards, status,
# idle wait) with the brook channel preselected.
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
#   2. Validate the sing-box config as it is — no ip_cidr rewriting: `final:
#      brook-proxy` makes the routing table the single source of truth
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

# ===== Source the shared library (STATE_DIR must be set before sourcing) =====
STATE_DIR="/tmp/aws-vpn-proxy"
# shellcheck disable=SC1091  # the shared library sits next to this script
source ./vpn-coexisting-shared.sh

# ===== Source the brook channel (STATE_DIR must be set before sourcing) =====
# (the channel contract; the entry point derives it from --channel)
# shellcheck disable=SC2034
CHANNEL=brook
# shellcheck disable=SC1091  # the channel module sits next to this script
source ./channels/brook.sh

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
  channel_check_deps
fi

# ===== Mutual exclusion with the tailscale variant (running both would fight over
# protected routes and /etc/hosts) =====
refuse_if_sibling_running "${TS_STATE_DIR:-/tmp/aws-vpn-proxy-tailscale}" "multiple-vpn-coexisting-tailscale.sh (Tailscale variant)"

# ===== Run lock =====
acquire_coexisting_lock

# ===== Cleanup function =====
cleanup() {
  set +e  # cleanup must run to completion (especially releasing the run lock); no single failure may abort it
  log "Starting cleanup..."
  channel_cleanup_extra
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
# Channel-specific stale state
channel_step0_extra

# ========================================================================
# Proxy mode: brook + sing-box
# ========================================================================
if $PROXY_FOR_AWS_VPN; then
  channel_start_proxy
fi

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
  banner "$CHANNEL_BANNER"
else
  banner "VPN coexistence management is ready!"
  echo ""
  echo -e "  Proxy mode: ${YELLOW}off${NC} (office network; no need to proxy the AWS VPN)"
  echo -e "  To enable the proxy: sudo bash $0 --proxy-for-aws-vpn"
fi

echo ""
if $PROXY_FOR_AWS_VPN; then
  echo "Now open the AWS VPN Client and connect."
  echo ""
  channel_status_extra
fi
RG_PID=$(cat "$ROUTE_GUARD_PID_FILE" 2>/dev/null || echo ?)
DG_PID=$(cat "$DNS_GUARD_PID_FILE" 2>/dev/null || echo ?)
echo "Route guard PID: $RG_PID (log: $STATE_DIR/route_guard.log)"
echo "DNS guard PID: $DG_PID (log: $STATE_DIR/dns_guard.log)"
echo "Press Ctrl+C to exit; routes + /etc/hosts are cleaned up and sing-box stopped automatically."
echo ""

# Keep running
log "Running... (Ctrl+C to exit)"
channel_watch
