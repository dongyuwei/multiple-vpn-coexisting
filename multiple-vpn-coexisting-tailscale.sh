#!/bin/bash
#
# multiple-vpn-coexisting-tailscale.sh — the Tailscale variant of multi-VPN coexistence
#
# The channel-specific code lives in channels/tailscale.sh; this script is the
# lifecycle driver (arguments, root check, lock, traps, step 0, guards, status,
# idle wait) with the Tailscale channel preselected.
#
# Usage: sudo bash ./multiple-vpn-coexisting-tailscale.sh [--proxy-for-aws-vpn]
#   After startup, press Ctrl+C to exit; cleanup happens automatically (including
#   withdrawing the advertised routes this run added on the server side)
#
# Flags:
#   --proxy-for-aws-vpn    enable proxy mode (needed on home networks, not on office networks)
#                          default false: VPN coexistence management only (protected-route
#                          repair + GP DNS guard)
#
# How it works (Option A: subnet routes):
#   1. ssh to the SG (Singapore) node and resolve the current AWS VPN endpoint IP
#      remotely (avoids local DNS pollution)
#   2. Merge the /32s of those IPs into the SG node's tailscale advertise-routes
#      (that node is already an exit node with ip_forward/NAT in place; only append
#      the surgical routes, touching nothing else)
#   3. Once the routes are approved in the admin console, the local tailscale
#      (accept-routes) installs the /32 routes -> tailscale's utun automatically.
#      This machine does NOT enable an exit node, so only endpoint traffic goes via
#      SG; GP / Tencent Cloud / default traffic are completely unaffected
#   4. Background guards: repair protected-route conflicts + GP internal-domain DNS
#      (same as the brook variant)
#   5. On exit (trap), automatically withdraw the /32s added this run + clean up
#      protected routes + /etc/hosts
#
# Prerequisites (proxy mode only):
#   - Local tailscale is logged in (BackendState=Running) and no exit node is in use
#   - The current user can ssh to the SG node WITHOUT a password (BatchMode never
#     prompts); SG_SSH should be a tailscale IP (100.x.x.x) so ssh still works over
#     the tailnet even when GP/Tencent VPNs hijack the public routes. Do NOT use a
#     MagicDNS name (xxx.ts.net): "Use Tailscale DNS settings" is disabled on this
#     machine (see README — prevents MagicDNS from hijacking system DNS and causing
#     RDS SERVFAIL), so MagicDNS names don't resolve
#   - Newly advertised routes must be approved once in the admin console:
#       https://login.tailscale.com/admin/machines → find the SG node → Edit route settings
#     (or configure autoApprovers in the ACL to approve automatically)
#   - Endpoint IPs change over time: just re-run this script to refresh the server-side routes
#
# Known caveats:
#   - The Tailscale utun has MTU 1280; the AWS VPN riding on it is tunnel-in-tunnel
#     encapsulation. If the VPN lags once connected, add mssfix to the AWS OpenVPN
#     config (or switch to a TCP 443 profile)
#   - This script is mutually exclusive with multiple-vpn-coexisting-brook.sh (the brook
#     variant); they must not run at the same time (the script checks)
#

set -euo pipefail

# cd to the script's own directory so relative paths always work
cd "$(dirname "$0")"

# ===== Source the shared library (STATE_DIR must be set before sourcing) =====
STATE_DIR="/tmp/aws-vpn-proxy-tailscale"
# shellcheck disable=SC1091  # the shared library sits next to this script
source ./vpn-coexisting-shared.sh

# ===== Source the Tailscale channel (STATE_DIR must be set before sourcing) =====
# (the channel contract; the entry point derives it from --channel)
# shellcheck disable=SC2034
CHANNEL=tailscale
# shellcheck disable=SC1091  # the channel module sits next to this script
source ./channels/tailscale.sh

# The brook variant's state dir (for the mutual-exclusion check)
BROOK_STATE_DIR="/tmp/aws-vpn-proxy"

# ===== Parse arguments =====
parse_coexisting_args "$@"

# ===== Check root =====
if [ "$(id -u)" -ne 0 ]; then
  err "Root privileges required (to change routes / /etc/hosts). Use: sudo bash $0"
  exit 1
fi

# ===== Initialization =====
init_coexisting

# ===== Dependency checks =====
if $PROXY_FOR_AWS_VPN; then
  channel_check_deps
fi

# ===== Mutual exclusion with the brook variant (running both would fight over protected
# routes and /etc/hosts) =====
refuse_if_sibling_running "$BROOK_STATE_DIR" "multiple-vpn-coexisting-brook.sh (brook variant)"
ok "Environment checks passed"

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
# Proxy mode: Tailscale subnet routes
# ========================================================================
if $PROXY_FOR_AWS_VPN; then
  channel_start_proxy
fi

# ========================================================================
# VPN coexistence: protected-route repair + GP internal-domain DNS guard (always running)
# ========================================================================

# Start the route guard daemon (repairs protected-route conflicts)
log "Step 5: Starting the route guard daemon (monitors protected-route conflicts, auto-detects interfaces)..."
start_route_guard

# Repair the protected routes once right away
log "Step 6: Repairing protected routes once (prints only what was actually repaired)..."
fix_protected_routes_once
log "(no output = routes already correct or interfaces not ready; the guard will repair those automatically once the VPN is up)"

# Start the DNS guard daemon (GP internal-domain resolution)
log "Step 7: Starting the DNS guard daemon (GP internal-domain resolution)..."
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
  channel_status_extra
fi

show_coexisting_status

RG_PID=$(cat "$ROUTE_GUARD_PID_FILE" 2>/dev/null || echo ?)
DG_PID=$(cat "$DNS_GUARD_PID_FILE" 2>/dev/null || echo ?)
echo ""
echo "Route guard PID: $RG_PID (log: $STATE_DIR/route_guard.log)"
echo "DNS guard PID: $DG_PID (log: $STATE_DIR/dns_guard.log)"
echo "Press Ctrl+C to exit; the server /32 routes are withdrawn and protected routes + /etc/hosts cleaned up automatically."
echo ""

# Keep running (Ctrl+C fires the INT trap -> exit -> EXIT trap does the unified cleanup)
log "Running... (Ctrl+C to exit)"
channel_watch
