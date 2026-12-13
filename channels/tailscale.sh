#!/bin/bash
#
# channels/tailscale.sh — the Tailscale subnet-routes channel of
# multiple-vpn-coexisting.sh (the dependency-free variant: no sing-box, no brook)
#
# A channel module is sourceable and carries no top-level side effects beyond
# variable definitions. Preconditions at source time: STATE_DIR points at this
# run's state directory, and CHANNEL / PROXY_FOR_AWS_VPN are set. Everything
# specific to the scheme lives here — ssh helpers for the SG node,
# advertise-routes management, the UDP OpenVPN handshake probe — behind the
# interface the entry point drives:
#   channel_check_deps      proxy-mode dependency checks (exit on failure)
#   channel_step0_extra     idempotent stale-state cleanup for step 0
#   channel_cleanup_extra   exit cleanup
#   channel_start_proxy     the proxy-mode steps (leaves UNIQUE_IPS / TS_IF)
#   channel_status_extra    the channel's own status lines
#   channel_watch           block until the run ends (no owned process here)
#
# ===== Proxy scheme configuration =====
# VPN_BASE (AWS endpoint) and SG_SSH (SG node ssh target) live in config.sh
# (auto-loaded when the shared library is sourced; gitignored; env overrides supported)

# Whether to withdraw the /32 routes this run added on the server (1=withdraw, 0=keep;
# when kept, the next startup still withdraws the old ones before adding new ones)
CLEANUP_SERVER_ROUTES="${CLEANUP_SERVER_ROUTES:-1}"

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=accept-new)

# ===== Proxy scheme state files =====
ADVERTISED_FILE="$STATE_DIR/advertised_routes"   # the /32s added on the server this run (space-separated)

# The ready banner this channel shows once it is up
# (read by the entry point's status display)
# shellcheck disable=SC2034
CHANNEL_BANNER="AWS VPN proxy is ready! (Tailscale scheme)"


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
# 100.64.0.0/10 (100.64.x through 100.127.x). One ifconfig for all utuns, lowest
# number wins — this used to be one ifconfig per utun0..15.
# No `exit` in the awk: it would leave ifconfig writing into a closed pipe, which
# pipefail reports as a failure
detect_tailscale_if() {
  ifconfig 2>/dev/null | awk '
    /^[a-z0-9]+:/ { ifc = $1; sub(/:$/, "", ifc) }
    /inet / && !seen[ifc]++ && ifc ~ /^utun([0-9]|1[0-5])$/ &&
      $2 ~ /^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\./ { hit[substr(ifc, 5) + 0] = ifc }
    END {
      lo = -1
      for (i = 0; i <= 15; i++) if (i in hit && (lo < 0 || i < lo)) { lo = i; out = hit[i] }
      if (out != "") print out
    }' || true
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

# ========================================================================
# Channel interface — what the single entry point drives
# ========================================================================

# Proxy-mode dependency checks; exits on failure
channel_check_deps() {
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
}

# Step-0 stale-state cleanup specific to this channel (idempotent): an abnormal exit
# (kill -9 etc.) may have left server routes in place; withdraw the old ones
channel_step0_extra() {
  withdraw_server_routes || warn "Failed to clean up stale server routes (ssh may be down); continuing..."
}

# Exit cleanup specific to this channel: withdraw the advertised routes this run
# added on the server (tailscaled removes the corresponding local OS routes
# automatically)
channel_cleanup_extra() {
  if [ "$CLEANUP_SERVER_ROUTES" = "1" ]; then
    withdraw_server_routes || true
  else
    log "CLEANUP_SERVER_ROUTES=0; keeping server-side routes"
  fi
}

# The proxy-mode steps, in order; leaves UNIQUE_IPS / TS_IF for the status display.
# A failure aborts the run (the caller exits, the trap cleans up)
channel_start_proxy() {
# ===== Step 1: resolve endpoint IPs remotely on the SG node (batch resolve in one ssh) =====
# The AWS clientvpn endpoint supports wildcard prefix resolution; random prefixes
# bypass caches and collect multiple IPs.
# Generate 10 random hostnames locally, carry them all over in a single ssh, resolve
# in a remote loop (dig; dns.google DoH as fallback without dig), and stop early once
# 3 distinct IPs are collected — exactly 1 ssh login in total.
log "Step 1: Resolving endpoint IPs remotely on the SG node via ssh (batch resolve in a single connection)..."
HOSTS=""
for _ in $(seq 1 10); do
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
}

# The channel's own status lines; the generic guard PIDs are printed by the entry
channel_status_extra() {
  echo ""
  echo "Traffic path: endpoint IP -> ${TS_IF:-tailscale utun} -> SG node ($SG_SSH) -> internet"
  echo "(no exit node enabled locally; other traffic / GP / Tencent Cloud are unaffected)"
  echo ""
  echo "  Tailscale : ${TS_IF:-(not found)}"
  echo ""
  echo "Proxied endpoint IPs (server-advertised /32s):"
  for ip in $UNIQUE_IPS; do echo "  - $ip"; done
}

# No channel-owned process to watch: the entry idles until interrupted
channel_watch() {
  # sleep in the background and wait: bash defers its INT/TERM/EXIT traps while
  # it waits out a FOREGROUND command; in the background the traps run at once
  sleep 86400 & wait
}
