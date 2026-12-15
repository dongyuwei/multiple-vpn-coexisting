#!/bin/bash
#
# multiple-vpn-coexisting.sh — the single entry point of multi-VPN coexistence
#
# One lifecycle (arguments, root check, run lock, traps, step 0, guards, status,
# idle wait) and pluggable outer channels for the AWS VPN endpoint proxy. Each
# channel is a sourceable module under channels/ implementing:
#   channel_check_deps      proxy-mode dependency checks (exit on failure)
#   channel_step0_extra     idempotent stale-state cleanup for step 0
#   channel_cleanup_extra   exit cleanup
#   channel_start_proxy     the proxy-mode steps
#   channel_status_extra    the channel's own status lines
#   channel_watch           block until the channel's main process ends
#
# Usage: sudo bash ./multiple-vpn-coexisting.sh [--channel brook|tailscale] [--proxy-for-aws-vpn]
#   After startup, press Ctrl+C to exit; routes are cleaned up automatically
#
#   --channel brook|tailscale  which outer channel carries the AWS VPN endpoint:
#                              brook     sing-box TUN (utun101) + local brook socks5 -> VPS
#                              tailscale subnet routes via the SG node (no extra client deps)
#                              required only with --proxy-for-aws-vpn; without it the
#                              built-in channel-less "coexistence" mode runs
#   --proxy-for-aws-vpn        enable proxy mode (home networks); default false: VPN
#                              coexistence management only (protected-route repair +
#                              GP DNS guard)
#
# Both channels share one run lock — exactly one variant can run at a time, whichever
# it is.
#
# VPN coexistence (always running, independent of proxy mode and channel):
#   - Protected-route repair guard: detects each VPN interface automatically, repairs
#     subnet conflicts, woken by routing-table changes
#   - GP internal-domain DNS guard: keeps GP's internal domains resolvable via
#     /etc/resolver files, only while GP is actually connected
#

set -euo pipefail

# cd to the script's own directory so relative paths (./sing-box, ./sing-box-aws-vpn.json,
# ./channels/...) work no matter where the script is invoked from
cd "$(dirname "$0")"

# ===== Parse arguments =====
# --channel is ours; everything else goes to the shared parser (it acts only on
# --proxy-for-aws-vpn and ignores the rest)
CHANNEL="${COEXISTING_CHANNEL:-}"
ACTION=""                       # "" = run; "status" / "stop" = ask or stop the running instance
_prev=""
for _a in "$@"; do
  case "$_a" in
    --channel=*) CHANNEL="${_a#*=}" ;;
    --channel)   : ;;
    --status)    ACTION="status" ;;
    --stop)      ACTION="stop" ;;
    *) [ "$_prev" = "--channel" ] && CHANNEL="$_a" ;;
  esac
  _prev="$_a"
done

usage() {
  cat <<'EOF'
Usage: sudo bash ./multiple-vpn-coexisting.sh [--channel brook|tailscale] [--proxy-for-aws-vpn]

  --channel brook|tailscale  which outer channel carries the AWS VPN endpoint
                             brook      sing-box TUN + local brook socks5 -> your VPS
                             tailscale  subnet routes via the SG node (no extra client deps)
                             required only with --proxy-for-aws-vpn; without it the
                             built-in channel-less "coexistence" mode runs
  --proxy-for-aws-vpn        enable proxy mode (home networks); default false: VPN
                             coexistence management only
  --status                    show whether a run is live, and its VPN status (no root needed)
  --stop                      stop the running instance (its trap cleans everything up)
EOF
}

# ===== State: one parent directory, per-channel subdirectories, one shared lock =====
# The lock lives at the parent, so exactly one variant — of either channel — can run
# at a time; logs and state files stay separated per channel
STATE_DIR="/tmp/vpn-coexisting/$CHANNEL"
# (read by the shared library's lock; it must be set before sourcing)
# shellcheck disable=SC2034
LOCK_DIR="/tmp/vpn-coexisting/run.lock"

# ===== Source the shared library (STATE_DIR must be set before sourcing) =====
# shellcheck disable=SC1091  # the shared library sits next to this script
source ./vpn-coexisting-shared.sh

# Legacy state dirs of the pre-single-entry checkouts. A live run there must block
# this one (its guards would fight ours over the same routes); the
# stale leftovers of dead runs are swept in step 0
LEGACY_STATE_DIRS=("/tmp/aws-vpn-proxy" "/tmp/aws-vpn-proxy-tailscale")

# ===== --status: ask without touching anything (no root needed) =====
# Works against a root run: the lock is kept world-readable (acquire_coexisting_lock),
# and liveness uses _pid_alive, which counts EPERM (the run's root process) as alive
if [ "$ACTION" = status ]; then
  RUN_PID=""
  [ -f "$LOCK_DIR/pid" ] && RUN_PID=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
  if [ -n "$RUN_PID" ] && _pid_alive "$RUN_PID"; then
    RUN_CHANNEL=""
    [ -f "$LOCK_DIR/channel" ] && RUN_CHANNEL=$(cat "$LOCK_DIR/channel" 2>/dev/null || true)
    ok "multiple-vpn-coexisting is running: PID $RUN_PID${RUN_CHANNEL:+, channel $RUN_CHANNEL}"
    show_coexisting_status
    exit 0
  fi
  warn "Not running (no live lock in $LOCK_DIR)"
  exit 1
fi

# Parse the remaining flags
parse_coexisting_args "$@"

# ===== Check root =====
if [ "$(id -u)" -ne 0 ]; then
  err "Root privileges required (to create the TUN interface / change routes / write /etc/resolver). Use: sudo bash $0"
  exit 1
fi

# ===== --stop: TERM to the running main script; its EXIT trap does the cleanup =====
if [ "$ACTION" = stop ]; then
  RUN_PID=""
  [ -f "$LOCK_DIR/pid" ] && RUN_PID=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
  if [ -n "$RUN_PID" ] && kill -0 "$RUN_PID" 2>/dev/null; then
    log "Stopping the run (PID $RUN_PID); its cleanup runs on exit..."
    kill "$RUN_PID"
    i=0
    while [ "$i" -lt 30 ] && kill -0 "$RUN_PID" 2>/dev/null; do
      sleep 0.5
      i=$((i + 1))
    done
    if kill -0 "$RUN_PID" 2>/dev/null; then
      err "The run (PID $RUN_PID) did not exit within 15 s; check its logs in $STATE_DIR"
      exit 1
    fi
    ok "Stopped; routes cleaned up (the GP resolver files follow the GP tunnel's lifetime)"
  else
    warn "Not running (no live lock in $LOCK_DIR)"
  fi
  exit 0
fi

# ===== Validate the channel, then source its module =====
# (after --status/--stop: those two act on the shared run and need no channel)
# VPN coexistence management alone is channel-agnostic: without proxy mode there is
# no outer channel to pick, so --channel may be omitted and the built-in
# "coexistence" channel runs in its own state namespace. It stays accepted with a
# channel too (same behavior as before, for anyone's scripts and muscle memory).
if [ -z "$CHANNEL" ] && ! $PROXY_FOR_AWS_VPN; then
  CHANNEL="coexistence"
fi
case "$CHANNEL" in
  brook|tailscale)
    # shellcheck disable=SC1090  # the channel name is validated just above
    source "./channels/$CHANNEL.sh"
    ;;
  coexistence)
    # The entry calls these channel hooks unconditionally, so the channel-less mode
    # provides its own: the idle wait supervises the guards, and everything the
    # outer channels exist to do is a no-op here
    channel_check_deps()    { return 0; }
    channel_step0_extra()   { return 0; }
    channel_cleanup_extra() { return 0; }
    channel_start_proxy()   { return 0; }
    channel_status_extra()  { return 0; }
    channel_watch() { idle_with_supervision ""; }   # "" = no owned process: supervise forever
    ;;
  *)
    if [ -n "$CHANNEL" ]; then
      err "Unknown channel: $CHANNEL"
    else
      err "Proxy mode needs an outer channel: pass --channel brook or --channel tailscale"
    fi
    usage
    exit 1 ;;
esac

# ===== Initialization =====
init_coexisting

# ===== Dependency checks (proxy mode) =====
if $PROXY_FOR_AWS_VPN; then
  channel_check_deps
fi

# ===== Refuse live legacy-checkout runs =====
for _d in "${LEGACY_STATE_DIRS[@]}"; do
  refuse_if_sibling_running "$_d" "a run of an older checkout (lock in $_d)"
done
ok "Environment checks passed"

# ===== Run lock (shared across channels: exactly one variant at a time) =====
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
# Generic cleanup: stale daemons + resolver files + protected routes
coexisting_step0_cleanup
# Legacy leftovers: dead guards' pid files, stale locks (their pinned-route records are
# swept by delete_protected_routes via LEGACY_STATE_DIRS)
for _d in "${LEGACY_STATE_DIRS[@]}"; do
  [ -d "$_d" ] || continue
  kill_from_pidfile "$_d/route_guard.pid" "legacy route guard daemon"
  kill_from_pidfile "$_d/dns_guard.pid" "legacy DNS guard daemon"
  kill_from_pidfile "$_d/endpoint_guard.pid" "legacy endpoint guard daemon"
  rm -rf "$_d/run.lock" 2>/dev/null || true
  log "Swept the legacy state directory $_d (logs kept)"
done
# Channel-specific stale state
channel_step0_extra

# ========================================================================
# Proxy mode: the channel brings up its outer channel for the AWS endpoint
# ========================================================================
if $PROXY_FOR_AWS_VPN; then
  channel_start_proxy
fi

# ========================================================================
# VPN coexistence: protected-route repair + GP internal-domain DNS guard (always running)
# ========================================================================

# Set before any guard forks: every guard reads it in main_gone to exit when
# this script is killed outside the cleanup traps (an assignment after the
# guards started would never reach their already-inherited environment)
MAIN_PID=$$

# Start the route guard daemon (repairs protected-route conflicts)
log "Starting the route guard daemon (monitors protected-route conflicts, auto-detects interfaces)..."
start_route_guard

# Repair the protected routes once right away
log "Repairing protected routes once (prints only what was actually repaired)..."
fix_protected_routes_once
log "(no output = routes already correct or interfaces not ready; the guard will repair those automatically once the VPN is up)"

# Start the DNS guard daemon (GP internal-domain resolution)
log "Starting the DNS guard daemon (GP internal-domain resolution)..."
start_dns_guard

# ===== Status display =====
echo ""
if $PROXY_FOR_AWS_VPN; then
  banner "$CHANNEL_BANNER"
else
  banner "VPN coexistence management is ready!"
  echo ""
  echo -e "  Outer channel: ${YELLOW}none (coexistence only)${NC}"
  echo -e "  Proxy mode:    ${YELLOW}off${NC} (office network; no need to proxy the AWS VPN)"
  echo -e "  To enable it:  sudo bash $0 --channel brook --proxy-for-aws-vpn   # or --channel tailscale"
fi

echo ""
if $PROXY_FOR_AWS_VPN; then
  echo "Now open the AWS VPN Client and connect."
  echo ""
  channel_status_extra
fi

show_coexisting_status

RG_PID=$(cat "$ROUTE_GUARD_PID_FILE" 2>/dev/null || echo ?)
DG_PID=$(cat "$DNS_GUARD_PID_FILE" 2>/dev/null || echo ?)
echo ""
echo "Route guard PID: $RG_PID (log: $STATE_DIR/route_guard.log)"
echo "DNS guard PID: $DG_PID (log: $STATE_DIR/dns_guard.log)"
echo "Press Ctrl+C to exit; routes are cleaned up, and the GP resolver files are kept while GP stays connected."
echo ""

# Keep running; MAIN_PID (set before the guards forked) lets every guard know
# this script is its parent, so a killed main cannot leave orphan guards behind
# (main_gone in the shared library); channel_watch supervises the guards
log "Running... (Ctrl+C to exit)"
channel_watch
