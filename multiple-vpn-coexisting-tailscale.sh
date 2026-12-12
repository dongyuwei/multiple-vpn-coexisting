#!/bin/bash
#
# multiple-vpn-coexisting-tailscale.sh — proxy the AWS Client VPN endpoint precisely via
#   Tailscale subnet routes (Tailscale variant of multiple-vpn-coexisting-brook.sh:
#   drops the brook + sing-box dependencies)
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

# ===== Proxy scheme configuration =====
# VPN_BASE (AWS endpoint) and SG_SSH (SG node ssh target) live in config.sh
# (auto-loaded when the shared library is sourced; gitignored; env overrides supported)

# Whether to withdraw the /32 routes this run added on the server (1=withdraw, 0=keep;
# when kept, the next startup still withdraws the old ones before adding new ones)
CLEANUP_SERVER_ROUTES="${CLEANUP_SERVER_ROUTES:-1}"

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=accept-new)

# ===== Source the shared library (STATE_DIR must be set before sourcing) =====
STATE_DIR="/tmp/aws-vpn-proxy-tailscale"
# shellcheck disable=SC1091  # the shared library sits next to this script
source ./vpn-coexisting-shared.sh

# ===== Proxy scheme state files =====
ADVERTISED_FILE="$STATE_DIR/advertised_routes"   # the /32s added on the server this run (space-separated)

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

# ===== ssh wrapper: run ssh as the real user (reusing their ~/.ssh/config, keys, and agent) =====
# The script runs under sudo; a plain ssh would use root's /var/root/.ssh and all of
# the user's passwordless-ssh setup would be lost
REAL_USER="${SUDO_USER:-}"
REAL_HOME=""
[ -n "$REAL_USER" ] && REAL_HOME=$(eval echo "~${REAL_USER}")

sg_ssh() {
  # (the arguments are meant to expand on this side, before the remote shell sees them)
  # shellcheck disable=SC2029
  if [ -n "$REAL_USER" ]; then
    sudo -u "$REAL_USER" env HOME="$REAL_HOME" ${SSH_AUTH_SOCK:+SSH_AUTH_SOCK="$SSH_AUTH_SOCK"} \
      ssh "${SSH_OPTS[@]}" "$SG_SSH" "$@"
  else
    ssh "${SSH_OPTS[@]}" "$SG_SSH" "$@"
  fi
}

# Set the server-side advertised routes (full list; caller handles merging)
# Prefer tailscale set (changes only this one setting); fall back to tailscale up when
# set is unavailable on older versions
# (modern tailscale up only applies explicitly given flags, leaving exit-node and other
# settings untouched)
sg_set_routes() {
  # shellcheck disable=SC2029  # $routes_csv is meant to expand on this side
  local routes_csv="$1"
  if [ -n "$routes_csv" ]; then
    sg_ssh "tailscale set --advertise-routes='${routes_csv}'" >/dev/null 2>&1 && return 0
  fi
  sg_ssh "tailscale up --advertise-routes='${routes_csv}'" >/dev/null 2>&1
}

# Tailscale interface: the utun whose inet address falls in the CGNAT range
# 100.64.0.0/10 (100.64.x through 100.127.x)
detect_tailscale_if() {
  local i ip
  for i in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    ip=$(ifconfig "utun$i" 2>/dev/null | awk '/inet /{print $2}' || true)
    if [ -n "$ip" ] && echo "$ip" | grep -qE '^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.'; then
      echo "utun$i"; return 0
    fi
  done
  return 0
}

# Withdraw the /32s recorded in ADVERTISED_FILE from the server (shared by step 0's
# stale-state cleanup and cleanup())
# Only withdraws "what this script added last time"; all other advertised routes on the
# server (including the exit node) are always preserved.
# Exactly 1 ssh session: read prefs → compute the diff → write back, all in one remote session
withdraw_server_routes() {
  [ -f "$ADVERTISED_FILE" ] || return 0
  local ours
  ours=$(cat "$ADVERTISED_FILE" 2>/dev/null || true)
  rm -f "$ADVERTISED_FILE"
  [ -z "$ours" ] && return 0
  if sg_ssh bash -s -- "$ours" >/dev/null 2>&1 <<'REMOTE_EOF'
OURS=" $1 "
CUR=$(tailscale debug prefs 2>/dev/null \
  | python3 -c 'import sys,json;print(" ".join(json.load(sys.stdin).get("AdvertiseRoutes") or []))' 2>/dev/null)
if [ -z "$CUR" ]; then
  # Fallback when the server has no python3: only AdvertiseRoutes in prefs is a CIDR
  # list, so extract it crudely
  CUR=$(tailscale debug prefs 2>/dev/null | grep -oE '"[0-9a-fA-F:.]+/[0-9]{1,3}"' | tr -d '"' | tr '\n' ' ')
fi
KEPT=""
for r in $CUR; do
  case "$OURS" in
    *" $r "*) ;;                    # added by this script; withdraw it
    *) KEPT="$KEPT,$r" ;;           # keep everything else
  esac
done
KEPT="${KEPT#,}"
if [ -n "$KEPT" ]; then
  tailscale set --advertise-routes="$KEPT" 2>/dev/null && exit 0
fi
tailscale up --advertise-routes="$KEPT"
REMOTE_EOF
  then
    ok "Withdrew server routes: $ours"
  else
    warn "Failed to withdraw server routes; do it manually: ssh $SG_SSH 'tailscale up --advertise-routes=<list with $ours removed>'"
    return 1
  fi
}

# ===== Dependency checks =====
if $PROXY_FOR_AWS_VPN; then
  # tailscale CLI (the GUI version may not be on root's PATH; look inside the app)
  TS_BIN=$(command -v tailscale 2>/dev/null || true)
  if [ -z "$TS_BIN" ] && [ -x "/Applications/Tailscale.app/Contents/MacOS/Tailscale" ]; then
    TS_BIN="/Applications/Tailscale.app/Contents/MacOS/Tailscale"
  fi
  [ -n "$TS_BIN" ] || { err "tailscale CLI not found (brew version or /Applications/Tailscale.app)"; exit 1; }
  command -v python3 >/dev/null 2>&1 || { err "python3 not found (needed to parse tailscale JSON)"; exit 1; }

  # tailscale is logged in
  BS=$("$TS_BIN" status --json 2>/dev/null | python3 -c 'import sys,json;print(json.load(sys.stdin).get("BackendState",""))' 2>/dev/null || true)
  [ "$BS" = "Running" ] || { err "tailscale is not connected (BackendState=${BS:-unknown}). Log in to tailscale first."; exit 1; }
  ok "tailscale status: Running"

  # Local prefs: make sure accept-routes is on; warn if an exit node is enabled
  # (it would send ALL traffic via SG, conflicting with the other VPNs)
  TS_PREFS=$("$TS_BIN" debug prefs 2>/dev/null || true)
  if [ -n "$TS_PREFS" ]; then
    ROUTE_ALL=$(printf '%s' "$TS_PREFS" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("RouteAll", False))' 2>/dev/null || echo unknown)
    EXIT_NODE=$(printf '%s' "$TS_PREFS" | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d.get("ExitNodeID") or d.get("ExitNodeIP") or "")' 2>/dev/null || true)
    if [ -n "$EXIT_NODE" ]; then
      warn "An exit node is currently enabled on this machine; ALL traffic would go through it and conflict with GP/Tencent VPNs!"
      warn "Suggested fix: $TS_BIN set --exit-node= (this scheme only needs subnet routes)"
    fi
    if [ "$ROUTE_ALL" != "True" ]; then
      log "Enabling accept-routes (accept subnet routes)..."
      if "$TS_BIN" set --accept-routes=true; then
        ok "accept-routes enabled"
      else
        warn "Failed to enable; do it manually: $TS_BIN set --accept-routes=true"
      fi
    fi
  fi

  # Passwordless ssh connectivity (BatchMode fails fast; never hangs on a password prompt)
  if ! sg_ssh true 2>/dev/null; then
    err "Cannot passwordless-ssh to the SG node: $SG_SSH
  Please verify:
  1. SG_SSH is configured correctly (currently: $SG_SSH; edit config.sh or override with SG_SSH=user@100.x.x.x)
  2. User ${REAL_USER:-root} has passwordless (ssh key) login to that node
  3. Prefer the tailscale IP (not a MagicDNS name — Tailscale DNS is disabled on this machine, so it won't resolve)"
    exit 1
  fi
  ok "ssh $SG_SSH reachable"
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

  # ---- Proxy-specific cleanup ----
  # Withdraw the advertised routes this run added on the server (tailscaled removes the
  # corresponding local OS routes automatically)
  if [ "$CLEANUP_SERVER_ROUTES" = "1" ]; then
    withdraw_server_routes || true
  else
    log "CLEANUP_SERVER_ROUTES=0; keeping server-side routes"
  fi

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
# Proxy-specific: an abnormal exit (kill -9 etc.) may have left server routes in place;
# withdraw the old ones before adding new ones
withdraw_server_routes || warn "Failed to clean up stale server routes (ssh may be down); continuing..."

# ========================================================================
# Proxy mode: Tailscale subnet routes
# ========================================================================
if $PROXY_FOR_AWS_VPN; then

  # ===== Step 1: resolve endpoint IPs remotely on the SG node (batch resolve in one ssh) =====
  # The AWS clientvpn endpoint supports wildcard prefix resolution; random prefixes
  # bypass caches and collect multiple IPs.
  # Generate 10 random hostnames locally, carry them all over in a single ssh, resolve
  # in a remote loop (dig; dns.google DoH as fallback without dig), and stop early once
  # 3 distinct IPs are collected — exactly 1 ssh login in total.
  log "Step 1: Resolving endpoint IPs remotely on the SG node via ssh (batch resolve in a single connection)..."
  HOSTS=""
  for i in $(seq 1 10); do
    PREFIX=$(head -c 5 /dev/urandom | xxd -p 2>/dev/null)
    HOSTS="$HOSTS ${PREFIX}.${VPN_BASE}"
  done

  # Note: the heredoc must not sit inside $( ) (macOS bash 3.2 scans heredoc content for
  # parentheses and would mistake the case pattern's *) for the end of $( )), so output
  # is redirected to a temp file and read back
  RESOLVED_FILE="$STATE_DIR/resolved_ips"
  # shellcheck disable=SC2086  # one hostname per word is what the remote loop reads
  if ! sg_ssh bash -s -- $HOSTS > "$RESOLVED_FILE" <<'REMOTE_EOF'
IPS=""
for H in "$@"; do
  IP=$(dig +short +time=3 +tries=1 "$H" A 2>/dev/null | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' | head -1)
  if [ -z "$IP" ]; then
    IP=$(curl -s --max-time 6 "https://dns.google/resolve?name=$H&type=A" 2>/dev/null \
      | grep -oE '"data":"([0-9]{1,3}\.){3}[0-9]{1,3}"' | head -1 | cut -d'"' -f4)
  fi
  if [ -n "$IP" ]; then
    case " $IPS " in
      *" $IP "*) ;;                  # already collected; skip
      *) IPS="$IPS $IP" ;;
    esac
    [ "$(echo $IPS | wc -w)" -ge 3 ] && break
  fi
done
# || true: when nothing resolves, grep returns 1; a non-zero remote exit must not leak
# out (the local side would misread it as an ssh failure)
echo $IPS | tr ' ' '\n' | grep -v '^$' || true
REMOTE_EOF
  then
    err "ssh to the SG node failed ($SG_SSH). Check passwordless login / tailscale connectivity."
    exit 1
  fi

  UNIQUE_IPS=$(sort -u "$RESOLVED_FILE" | grep -v '^$' || true)
  IP_COUNT=$(echo "$UNIQUE_IPS" | wc -l | tr -d ' ')

  if [ "$IP_COUNT" -eq 0 ]; then
    err "Failed to resolve endpoint IPs on the SG node. Check that node's DNS / internet access."
    exit 1
  fi

  ok "Resolved $IP_COUNT endpoint IP(s):"
  for ip in $UNIQUE_IPS; do echo "   - $ip"; done

  # The /32 list to advertise this run (space-separated)
  NEED_ROUTES=$(for ip in $UNIQUE_IPS; do printf '%s/32 ' "$ip"; done | sed 's/ $//')

  # ===== Step 2: update the SG node's advertise-routes (merge; existing routes untouched) =====
  log "Step 2: Updating the SG node's advertise-routes..."
  SG_PREFS=$(sg_ssh 'tailscale debug prefs' 2>/dev/null || true)
  if [ -z "$SG_PREFS" ]; then
    err "Failed to read server tailscale prefs (is tailscale OK on that server?). Aborted; no routes were changed."
    exit 1
  fi
  CUR_ROUTES=$(printf '%s' "$SG_PREFS" | python3 -c 'import sys,json;print(",".join(json.load(sys.stdin).get("AdvertiseRoutes") or []))' 2>/dev/null || true)
  PREV_ROUTES=""
  [ -f "$ADVERTISED_FILE" ] && PREV_ROUTES=$(cat "$ADVERTISED_FILE" 2>/dev/null || true)

  # Merge: (server's current list − what this script added last time) + newly resolved
  # IPs (existing order preserved, so routes owned by others/other purposes are never
  # removed by mistake)
  MERGED=$(CUR="$CUR_ROUTES" PREV="$PREV_ROUTES" NEW="$UNIQUE_IPS" python3 -c '
import os
cur = [x for x in os.environ.get("CUR", "").replace(",", " ").split() if x]
prev = set(os.environ.get("PREV", "").split())
new = [ip + "/32" for ip in os.environ.get("NEW", "").split() if ip]
kept = [r for r in cur if r not in prev]
add = [r for r in new if r not in kept]
print(",".join(kept + add))
')

  if ! sg_set_routes "$MERGED"; then
    err "Failed to update server advertise-routes (ssh/tailscale problem). Aborted."
    exit 1
  fi
  echo "$NEED_ROUTES" > "$ADVERTISED_FILE"
  ok "Server advertised routes updated: ${MERGED:-(empty)}"

  # ===== Step 3: wait for the routes to take effect locally =====
  log "Step 3: Waiting for routes to take effect locally (up to 90 seconds)..."
  log "  If it stalls forever: approve the SG node's new /32 routes in the admin console:"
  log "  https://login.tailscale.com/admin/machines → node → Edit route settings"
  TS_IF=""
  DEADLINE=$((SECONDS + 90))
  while [ $SECONDS -lt $DEADLINE ]; do
    # Control-plane view: does any peer's PrimaryRoutes (= approved, active routes)
    # already cover every /32 from this run?
    MISSING=$("$TS_BIN" status --json 2>/dev/null | NEED="$NEED_ROUTES" python3 -c '
import sys, json, os
need = set(os.environ["NEED"].split())
have = set()
d = json.load(sys.stdin)
for p in (d.get("Peer") or {}).values():
    for r in (p.get("PrimaryRoutes") or []):
        have.add(r)
print(" ".join(sorted(need - have)))
' 2>/dev/null || echo "$NEED_ROUTES")
    if [ -z "$MISSING" ]; then
      # OS view: the kernel routing table really points at tailscale's utun now
      TS_IF=$(detect_tailscale_if || true)
      if [ -n "$TS_IF" ]; then
        FIRST_IP=$(echo "$UNIQUE_IPS" | head -1)
        CUR_IF=$(route -n get "$FIRST_IP" 2>/dev/null | awk '/interface/{print $2}' || true)
        [ "$CUR_IF" = "$TS_IF" ] && break
      fi
    fi
    sleep 3
  done

  if [ $SECONDS -ge $DEADLINE ]; then
    err "Routes did not take effect. Check:
  1. Whether the SG node's /32 routes were approved in the admin console (link above; configure autoApprover to skip manual approval)
  2. Whether accept-routes is on locally (the script tried to enable it: $TS_BIN set --accept-routes=true)
  3. Whether $TS_BIN status --json shows the SG node's PrimaryRoutes containing this run's /32s"
    exit 1
  fi
  ok "Routes are in effect: endpoint IP -> $TS_IF (tailscale)"

  # ===== Step 4: verify endpoint reachability (UDP OpenVPN handshake probe first) =====
  # AWS Client VPN uses UDP 443 by default. UDP is connectionless, so an empty-packet
  # nc -uz probe proves nothing;
  # the right approach: craft the OpenVPN first packet P_CONTROL_HARD_RESET_CLIENT_V2
  # and send it; a live server replies with P_CONTROL_HARD_RESET_SERVER (opcode 8/2).
  # Note: if the endpoint uses tls-crypt, invalid packets are silently dropped →
  # timeout; in that case the probe is inconclusive (not an error; defer to the actual
  # VPN Client connection).
  log "Step 4: Verifying endpoint reachability (UDP OpenVPN handshake probe via tailscale -> SG)..."
  sleep 1
  for ip in $UNIQUE_IPS; do
    UDP_MSG=""
    if UDP_MSG=$(PROBE_IP="$ip" python3 - <<'PYEOF'
import socket, sys, os
ip = os.environ["PROBE_IP"]
# P_CONTROL_HARD_RESET_CLIENT_V2: opcode 7 << 3 | key_id 0 = 0x38
# Layout: opcode(1) + session_id(8) + ack array length(1)=0 + packet_id(4)=0
pkt = bytes([0x38]) + os.urandom(8) + b"\x00" + b"\x00\x00\x00\x00"
refused = False
for _ in range(3):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(1.2)
    try:
        s.connect((ip, 443))
        s.send(pkt)
        data = s.recv(2048)
        op = (data[0] >> 3) if data else -1
        if op in (2, 8):  # P_CONTROL_HARD_RESET_SERVER_V1 / V2
            print("HARD_RESET_SERVER response")
            sys.exit(0)
        print("unexpected opcode %d" % op)
        sys.exit(1)
    except ConnectionRefusedError:
        refused = True  # ICMP port unreachable: host reachable but the UDP port is closed
    except (socket.timeout, TimeoutError):
        pass
    except OSError as e:
        print("network error: %s" % e)
        sys.exit(4)
    finally:
        s.close()
sys.exit(2 if refused else 3)
PYEOF
); then
      ok "  $ip:443 UDP OpenVPN reachable ✅ ($UDP_MSG)"
    else
      RC=$?
      case $RC in
        2) warn "  $ip:443 UDP explicitly refused (ICMP unreachable) — port closed; the VPN may not connect" ;;
        *) log "  $ip:443 UDP probe got no response (possibly tls-crypt silently dropping; inconclusive — defer to the actual VPN Client connection)" ;;
      esac
      # TCP fallback for reference: only meaningful when the profile is TCP
      if nc -z -w 3 "$ip" 443 2>/dev/null; then
        ok "  $ip:443 TCP reachable ✅"
      fi
    fi
  done

fi  # ---- end proxy mode ----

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
  echo -e "${GREEN}========================================${NC}"
  echo -e "${GREEN}  AWS VPN proxy is ready! (Tailscale scheme)${NC}"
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
  echo "Traffic path: endpoint IP -> ${TS_IF:-tailscale utun} -> SG node ($SG_SSH) -> internet"
  echo "(no exit node enabled locally; other traffic / GP / Tencent Cloud are unaffected)"
  echo ""
  echo "  Tailscale : ${TS_IF:-(not found)}"
fi

show_coexisting_status

if $PROXY_FOR_AWS_VPN; then
  echo ""
  echo "Proxied endpoint IPs (server-advertised /32s):"
  for ip in $UNIQUE_IPS; do echo "  - $ip"; done
fi
RG_PID=$(cat "$ROUTE_GUARD_PID_FILE" 2>/dev/null || echo ?)
DG_PID=$(cat "$DNS_GUARD_PID_FILE" 2>/dev/null || echo ?)
echo ""
echo "Route guard PID: $RG_PID (log: $STATE_DIR/route_guard.log)"
echo "DNS guard PID: $DG_PID (log: $STATE_DIR/dns_guard.log)"
echo "Press Ctrl+C to exit; the server /32 routes are withdrawn and protected routes + /etc/hosts cleaned up automatically."
echo ""

# Keep running (Ctrl+C fires the INT trap -> exit -> EXIT trap does the unified cleanup)
log "Running... (Ctrl+C to exit)"
# sleep in the background and wait: bash defers its INT/TERM/EXIT traps while it
# waits out a FOREGROUND command, so `kill <pid>` on this script would sit there
# for a day without cleaning anything up (measured on this bash 3.2: still alive
# 2 s after SIGTERM). In the background the traps run at once
sleep 86400 & wait
