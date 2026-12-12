#!/bin/bash
#
# tests/test_endpoint_guard.sh — unit tests for the endpoint + brook-bypass route guard
# in multiple-vpn-coexisting-brook.sh
#
# No root required, never touches the real routing table or system state:
#   - the guard functions are lifted out of the main script by name (the script itself
#     cannot be sourced: it parses arguments and requires root)
#   - route / netstat / lsof / ifconfig / curl are replaced by shell functions that keep
#     a routing table in a variable
#   - all state files live in a mktemp temp directory, cleaned up automatically on exit
# Run with: bash tests/test_endpoint_guard.sh
#
# Every scenario runs under `set -euo pipefail`, exactly like the guard subshell in
# production — so a path that would kill the guard shows up as assertions that never ran.
#
# When invoked via `sh`, re-exec into bash (process substitution etc.)
if ! eval '( : < <(:) )' 2>/dev/null; then
  exec bash "$0" "$@"
fi

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_DIR/multiple-vpn-coexisting-brook.sh"
[ -f "$SCRIPT" ] || { echo "Error: $SCRIPT not found"; exit 1; }

# ===== Temporary environment =====

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test_endpoint_guard.XXXXXX")" || exit 1
trap 'rm -rf "$TMP_DIR"' EXIT
RESULTS="$TMP_DIR/results"
: > "$RESULTS"   # file-based: assertions run inside scenario subshells
PASS=0
FAIL=0

# ===== Test helpers =====

check() { # check <description> <bash expression>
  local desc="$1" expr="$2"
  if eval "$expr"; then
    echo "PASS  $desc" >> "$RESULTS"
  else
    echo "FAIL  $desc" >> "$RESULTS"
  fi
}
survived() { echo "SURVIVED  $1" >> "$RESULTS"; }

# ===== Load the guard functions =====

GUARD_FUNCTIONS="_route_table_refresh _route_scan _known_endpoint_feed _known_touch pin_endpoint_route \
repin_endpoint_routes _default_path _ifaddr4 _def1_active _bypass_key _bypass_has \
_bypass_record brook_peer_ips _release_bypass_pins repin_bypass_routes \
delete_bypass_routes discover_endpoint_ips coexisting_guard_hook"
for f in $GUARD_FUNCTIONS; do
  body=$(awk "/^${f}\(\)/,/^}\$/" "$SCRIPT")
  case "$body" in
    *"}") eval "$body" ;;
    *) echo "Error: function $f not found (or not closed) in $SCRIPT — update GUARD_FUNCTIONS"; exit 1 ;;
  esac
done

# ===== Mocked system commands (a routing table held in a variable) =====
# Layout mirrors `netstat -rn -f inet`: Destination Gateway Flags Netif

TABLE=""          # the routing table
DELS=0            # successful `route delete` calls
ADDS=0            # successful `route add` calls
ADD_OK=1          # set to 0 to make every `route add` fail
DEF_IF=""         # interface of the default route
DEF_GW=""         # its gateway ("link#N" for an interface route)
EN0_ADDR=""       # IPv4 address of the physical interface
BROOK_UP=0        # is anything listening on the socks5 port?
PEERS=""          # brook's established remote peers

route() {
  case "$1 $2" in
    "-n get")
      if [ "$3" = default ]; then
        echo "   route to: default"
        echo "destination: default"
        echo "       mask: default"
        echo "    gateway: $DEF_GW"
        echo "  interface: $DEF_IF"
        return 0
      fi
      ifc=$(printf '%s\n' "$TABLE" | awk -v ip="$3" '{d=$1; sub(/\/32$/, "", d)} d==ip {print $4; exit}')
      echo "  interface: ${ifc:-en0}"
      return 0 ;;
    "-n delete")
      ip="$4"
      new=$(printf '%s\n' "$TABLE" | awk -v ip="$ip" '{d=$1; sub(/\/32$/, "", d)} d!=ip')
      before=$(printf '%s\n' "$TABLE" | grep -c . || true)
      after=$(printf '%s\n' "$new" | grep -c . || true)
      TABLE="$new"
      [ "$after" -lt "$before" ] && { DELS=$((DELS + 1)); return 0; }
      return 1 ;;
    "-n add")
      [ "$ADD_OK" = 1 ] || return 1
      ADDS=$((ADDS + 1))
      if [ "$5" = "-interface" ]; then
        TABLE="${TABLE}
$4  link#1  UHS  $6"
      else
        TABLE="${TABLE}
$4  $5  UGHS  $DEF_IF"
      fi
      return 0 ;;
  esac
  return 0
}
netstat() { printf '%s\n' "$TABLE"; return 0; }
ifconfig() {
  echo "flags=8863<UP>"
  [ -n "$EN0_ADDR" ] && echo "	inet $EN0_ADDR netmask 0xffffff00 broadcast x"
  echo "status: active"
  return 0
}
LSOF_CALLS="$TMP_DIR/lsof.calls"; : > "$LSOF_CALLS"
lsofc() { grep -c . "$LSOF_CALLS" | tr -d " " || true; return 0; }
lsof() {
  echo x >> "$LSOF_CALLS"
  case " $* " in
    *" -t "*) [ "$BROOK_UP" = 1 ] && echo 4242; return 0 ;;
  esac
  echo "COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME"
  if [ "$BROOK_UP" = 1 ]; then
    echo "brook 4242 u 7u IPv4 0 0t0 TCP 127.0.0.1:1080->127.0.0.1:53863 (ESTABLISHED)"
    local p
    for p in $PEERS; do
      echo "brook 4242 u 8u IPv4 0 0t0 TCP 192.0.2.10:1->$p:443 (ESTABLISHED)"
    done
  fi
  return 0
}

# ===== Scenario helpers =====

EP1=198.51.100.10   # known AWS endpoint IPs
EP2=198.51.100.7
VPS1=203.0.113.9    # brook upstream peers
VPS2=203.0.113.10
GW=192.0.2.1        # physical default gateway
ADDR=192.0.2.2      # physical interface address
TUN_GW=192.0.2.200  # gateway of the full-tunnel VPN

init() { # init <scenario name>: fresh state files
  STATE_DIR="$TMP_DIR/state-$1"; mkdir -p "$STATE_DIR"; TUN_IF=utun101
  RESOLVED_IPS_FILE="$STATE_DIR/resolved_ips"
  KNOWN_IPS_FILE="$STATE_DIR/endpoint_ips.known"
  BYPASS_IPS_FILE="$STATE_DIR/bypass_ips"
  BROOK_LEARN_INTERVAL=15; BROOK_LAST_LEARN=-1000000; ROUTE_TABLE=""
  ENDPOINT_IP_TTL=604800
}
round() { { _route_table_refresh; repin_endpoint_routes; repin_bypass_routes; } >> "$STATE_DIR/round.log" 2>&1; }
rows()   { printf '%s\n' "$TABLE" | awk -v ip="$1" '{d=$1; sub(/\/32$/, "", d)} d==ip'; return 0; }
nrows()  { rows "$1" | grep -c . || true; return 0; }
rec()    { [ -f "$BYPASS_IPS_FILE" ] && awk -v ip="$1" '$1==ip' "$BYPASS_IPS_FILE"; return 0; }
capture_on() {  # the full-tunnel VPN connects: redirect-gateway def1 routes appear
  TABLE="${TABLE}
0/1  $TUN_GW  UGScg  utun7
128.0/1  $TUN_GW  UGSc  utun7"; return 0; }
capture_off() { TABLE=$(printf '%s\n' "$TABLE" | awk '$1!="0/1" && $1!="128.0/1"'); return 0; }
drop_row()    { TABLE=$(printf '%s\n' "$TABLE" | awk -v ip="$1" '{d=$1; sub(/\/32$/, "", d)} d!=ip'); return 0; }
lan() { # lan <default gateway> <interface address>
  DEF_IF=en0; DEF_GW="$1"; EN0_ADDR="$2"
}

# ===== Scenarios =====
# Scenario 1: brook has no upstream socket at all and nothing has been learned yet

( set -euo pipefail; init s1; lan "$GW" "$ADDR"; BROOK_UP=0; PEERS=""
  echo "$EP1" > "$KNOWN_IPS_FILE"
  round; round
  check "S1a no upstream socket and no state file: the guard survives" '[ 1 = 1 ]'
  check "S1b no bypass file is created; the only add is the endpoint pin" \
    '[ ! -f "$BYPASS_IPS_FILE" ] && [ "$ADDS" = 1 ] && [ "$(nrows $EP1)" = 1 ] && [ "$(rows $EP1 | grep -c utun101)" = 1 ]'
  check "S1c no error lines in the log while the state file is missing" \
    '! grep -q "No such file" "$STATE_DIR/round.log"'
  survived s1 )

# Scenario 2: a full tunnel is up but no upstream IP is known yet — learn on every round

( set -euo pipefail; init s2; lan "$GW" "$ADDR"; BROOK_UP=0; PEERS=""
  capture_on; round; round
  check "S2a tunnel up, nothing known, no state file: the guard survives" '[ 1 = 1 ]'
  check "S2b in that state lsof is asked on every round" '[ "$(lsofc)" -ge 2 ]'
  survived s2 )

# Scenario 3: the brook upstream bypass through a full tunnel's whole life cycle

( set -euo pipefail; init s3; lan "$GW" "$ADDR"; BROOK_UP=1; PEERS="$VPS1"
  round; L0=$(lsofc)
  check "B1 first round learns the upstream: recorded as known-not-pinned, no route" \
    '[ "$(rec $VPS1)" = "$VPS1 -" ] && [ -z "$(rows $VPS1)" ] && [ "$ADDS" = 0 ]'
  round; round; round; round
  check "B2 later rounds within the learn interval do not call lsof" '[ "$(lsofc)" = "$L0" ]'
  capture_on; round
  check "B3 tunnel appears: pin the upstream and record the physical path" \
    '[ "$(rows $VPS1)" = "$VPS1  $GW  UGHS  en0" ] && [ "$(rec $VPS1)" = "$VPS1 en0|$GW|$ADDR" ]'
  D0=$DELS; A0=$ADDS; round
  check "B4 nothing changed: zero route operations" '[ "$DELS" = "$D0" ] && [ "$ADDS" = "$A0" ]'
  lan "$GW" 192.0.2.99; D0=$DELS; A0=$ADDS; round
  check "B5 interface address changed: re-pinned on the new path" \
    '[ "$DELS" -gt "$D0" ] && [ "$ADDS" -gt "$A0" ] && [ "$(rec $VPS1)" = "$VPS1 en0|$GW|192.0.2.99" ]'
  lan 192.0.2.254 192.0.2.99; A0=$ADDS; round
  check "B6 gateway changed (same interface): re-pinned to the new gateway" \
    '[ "$ADDS" -gt "$A0" ] && [ "$(rows $VPS1)" = "$VPS1  192.0.2.254  UGHS  en0" ]'
  capture_off; round
  check "B7 tunnel gone: the pin is released" '[ -z "$(rows $VPS1)" ] && [ "$(rec $VPS1)" = "$VPS1 -" ]'
  capture_on; round; capture_off; round
  check "B8 regression (standing pin + tunnel gone): released on the next round" '[ -z "$(rows $VPS1)" ]'
  printf '%s\n' "$VPS1" > "$BYPASS_IPS_FILE"
  TABLE="${TABLE}
$VPS1  192.0.2.254  UGHS  en0"; round
  check "B9 leftover record in the old format (IP only): released and normalised" \
    '[ -z "$(rows $VPS1)" ] && [ "$(rec $VPS1)" = "$VPS1 -" ]'
  capture_on; round; BROOK_UP=0; drop_row "$VPS1"; L0=$(lsofc); A0=$ADDS; round
  check "B10 upstream sockets all gone and the pin lost: re-pinned from the known list (no lsof)" \
    '[ "$ADDS" -gt "$A0" ] && [ "$(nrows $VPS1)" = 1 ] && [ "$(lsofc)" = "$L0" ]'
  BROOK_UP=1; PEERS="$VPS1 $VPS2"; BROOK_LAST_LEARN=$((SECONDS - 20)); round; capture_off; round
  check "B15 a new upstream is learned once the learn interval has elapsed" '[ "$(rec $VPS2)" = "$VPS2 -" ]'
  check "B16 the old pin is released after the tunnel is gone" '[ -z "$(rows $VPS1)" ]'
  survived s3 )

# Scenario 4: endpoint /32 re-pinning (route steal by the OpenVPN client, duplicates)

( set -euo pipefail; init s4; lan "$GW" "$ADDR"; BROOK_UP=0; PEERS=""
  echo "$EP1" > "$KNOWN_IPS_FILE"; printf 'garbage\n%s\n%s\n' "$EP1" "$EP2" > "$RESOLVED_IPS_FILE"
  TABLE="default  $GW  UGScg  en0
$EP1  link#9  UHS  utun101
$EP2  link#9  UHS  utun101"
  round; D0=$DELS; A0=$ADDS; round
  check "P1 routes correct: zero operations (invalid lines filtered, duplicates merged)" \
    '[ "$DELS" = "$D0" ] && [ "$ADDS" = "$A0" ]'
  TABLE="${TABLE}
$EP1/32  $GW  UGSc  en0"
  D0=$DELS; round
  check "P2 client's anti-loop route coexisting with ours: purged, exactly one left" \
    '[ "$DELS" -gt "$D0" ] && [ "$(nrows $EP1)" = 1 ]'
  TABLE="default  $GW  UGScg  en0
$EP2/32  $GW  UGSc  en0
$EP1/32  $GW  UGSc  en0"
  round
  check "P3+P4 stolen outright or missing: all re-pinned onto utun101" \
    '[ "$(nrows $EP2)" = 1 ] && [ "$(nrows $EP1)" = 1 ] && [ "$(rows $EP2 | grep -c utun101)" = 1 ]'
  TABLE="default  $GW  UGScg  en0
$EP2  link#9  UHS  utun101
$EP1  link#9  UHS  utun101
$EP1/32  link#9  UHS  utun101"
  D0=$DELS; A0=$ADDS; round
  check "P5 both rows are our own utun101: correct as is, zero operations" \
    '[ "$DELS" = "$D0" ] && [ "$ADDS" = "$A0" ]'
  TABLE="default  $GW  UGScg  en0"; C0=$(wc -l < "$RESOLVED_IPS_FILE" | tr -d " ")
  ADD_OK=0; round; ADD_OK=1
  check 'P6 `route add` fails: no crash, nothing recorded' \
    '[ "$(wc -l < "$RESOLVED_IPS_FILE" | tr -d " ")" = "$C0" ]'
  A0=$ADDS; D0=$DELS; rm -f "$KNOWN_IPS_FILE" "$RESOLVED_IPS_FILE"; round
  check "P7 neither known-set file exists: the guard survives and leaves the routes alone" \
    '[ "$ADDS" = "$A0" ] && [ "$DELS" = "$D0" ]'
  echo "$EP2" > "$KNOWN_IPS_FILE"
  TABLE="default  $GW  UGScg  en0
$EP2  link#9  UHS  utun101"
  netstat() { return 1; }   # netstat itself fails
  round
  check "P8 netstat fails: the guard survives" '[ 1 = 1 ]'
  netstat() { printf '%s\n' "$TABLE"; return 0; }
  D0=$DELS; A0=$ADDS; round
  check "P8b after netstat recovers the next round judges normally again (zero operations)" \
    '[ "$DELS" = "$D0" ] && [ "$ADDS" = "$A0" ]'
  survived s4 )

# Scenario 5: the routing-table snapshot and point-to-point default paths

( set -euo pipefail; init s5
  ROUTE_TABLE="192.0.2.50  link#7  UHS  utun9"; _route_scan 192.0.2.50
  check "B13a a link# gateway is normalised to -" '[ "$ROUTE_ROWS" = "|utun9|-|" ]'
  ROUTE_TABLE="a  b  c  d
$EP2/32  192.0.2.200  UGSc  utun7
$EP2  link#9  UHS  utun101
$EP2  link#9  UHS  utun101"; _route_scan "$EP2"
  check "B13b /32 suffix normalised + duplicate rows merged" \
    '[ "$ROUTE_ROWS" = "|utun7|192.0.2.200|utun101|-|" ] && [ "$ROUTE_IFACES" = "|utun7|utun101|" ]'
  ROUTE_TABLE="default  x  UGSc  en0"; _route_scan 192.0.2.60
  check "B13g destination without a row of its own: delimiters only" '[ "$ROUTE_ROWS" = "|" ] && [ "$ROUTE_IFACES" = "|" ]'
  r=""; ROUTE_TABLE="default  x  UGSc  en0
0/1  1  U  utun7"; _def1_active && r=yes || r=no
  check "B13c 0/1 alone counts as a full tunnel" '[ "$r" = yes ]'
  r=""; ROUTE_TABLE="default  x  UGSc  en0
128.0/1  1  U  utun7"; _def1_active && r=yes || r=no
  check "B13d 128.0/1 alone counts as well" '[ "$r" = yes ]'
  r=""; ROUTE_TABLE="default  x  UGSc  en0
0/2  1  U  utun7"; _def1_active && r=yes || r=no
  check "B13e 0/2 does not count" '[ "$r" = no ]'
  r=""; ROUTE_TABLE="default  x  UGSc  en0
192.0.2.200  1  U  utun7"; _def1_active && r=yes || r=no
  check "B13f an ordinary route with a similar prefix does not count" '[ "$r" = no ]'
  DEF_IF=utun9; DEF_GW=link#7; EN0_ADDR=""; BROOK_UP=0; PEERS=""; echo "192.0.2.50 -" > "$BYPASS_IPS_FILE"
  TABLE="default  link#7  UGScg  utun9
0/1  1  U  utun9"; round
  check "B14 point-to-point default path: pinned with -interface" \
    '[ "$(rows 192.0.2.50)" = "192.0.2.50  link#1  UHS  utun9" ] && [ "$(rec 192.0.2.50)" = "192.0.2.50 utun9|-|" ]'
  D0=$DELS; round
  check "B14b the next round sees it as fresh (zero operations)" '[ "$DELS" = "$D0" ]'
  TABLE="192.0.2.50  link#1  UHS  utun9
192.0.2.60  192.0.2.200  UGHS  utun3"
  printf '192.0.2.60 -\n192.0.2.50 utun9|-|\n' > "$BYPASS_IPS_FILE"; delete_bypass_routes
  check "B12 cleanup only deletes what the guard pinned" \
    '[ -z "$(rows 192.0.2.50)" ] && [ -n "$(rows 192.0.2.60)" ] && [ ! -f "$BYPASS_IPS_FILE" ]'
  survived s5 )

# Scenario 6: endpoint discovery (runs inside the shared route guard's loop)

CURL_CALLS="$TMP_DIR/curl.calls"; PINS="$TMP_DIR/pins"; : > "$CURL_CALLS"; : > "$PINS"
curlc() { grep -c . "$CURL_CALLS" | tr -d " " || true; return 0; }
pins()  { grep -c . "$PINS" | tr -d " " || true; return 0; }
curl() { # each call follows the next word of CURL_PLAN: fail (timeout) / empty reply / ok
  local i step
  i=$(( $(curlc) - CURL_BASE )); echo x >> "$CURL_CALLS"
  step=$(printf '%s\n' $CURL_PLAN | sed -n "$((i + 1))p")
  case "${step:-fail}" in
    fail)  return 28 ;;
    empty) echo '{"Status":3}' ;;
    ok)    echo "{\"Answer\":[{\"data\":\"$EP1\"}]}" ;;
  esac
}
plan() { CURL_PLAN="$1"; CURL_BASE=$(curlc); }   # the plan is indexed from where it starts

( set -euo pipefail; init s6
  pin_endpoint_route() { echo "$1" >> "$PINS"; }
  VPN_BASE=example.test; ENDPOINT_REFRESH_INTERVAL=120; BROOK_SOCKS=socks5h://127.0.0.1:1080
  PROXY_FOR_AWS_VPN=true
  plan "fail fail fail fail fail"; coexisting_guard_hook
  check "D1 every request fails or times out: stops after the first one" '[ "$(curlc)" = 1 ] && [ "$(pins)" = 0 ]'
  rm -f "$STATE_DIR/endpoint_refresh.stamp"; plan "ok ok ok fail ok"; coexisting_guard_hook
  check "D2 the 4th request fails: stops at 4, the first 3 results are kept" '[ "$(curlc)" = 5 ] && [ "$(pins)" = 3 ]'
  rm -f "$STATE_DIR/endpoint_refresh.stamp"; plan "empty empty ok ok ok"; coexisting_guard_hook
  check "D3 a reply without an A record is not a failure: lookups continue" '[ "$(curlc)" = 10 ] && [ "$(pins)" = 6 ]'
  plan "ok ok ok ok ok"; coexisting_guard_hook
  check "D4 just ran (inside the interval): no request" '[ "$(curlc)" = 10 ]'
  rm -f "$STATE_DIR/endpoint_refresh.stamp"; PROXY_FOR_AWS_VPN=false; coexisting_guard_hook
  check "D5 not in proxy mode: no request" '[ "$(curlc)" = 10 ]'
  survived s6 )

NETSTAT_CALLS="$TMP_DIR/netstat.calls"; : > "$NETSTAT_CALLS"

( set -euo pipefail; init s7; lan "$GW" "$ADDR"; TABLE="default  $GW  UGScg  en0"
  netstat() { echo x >> "$NETSTAT_CALLS"; printf '%s\n' "$TABLE"; return 0; }
  VPN_BASE=example.test; ENDPOINT_REFRESH_INTERVAL=120; BROOK_SOCKS=socks5h://127.0.0.1:1080
  curl() { echo "{\"Answer\":[{\"data\":\"$EP1\"}]}"; }
  # a snapshot left in this shell by an earlier discovery run, claiming the IP is pinned
  ROUTE_TABLE="stale  x  y  z
$EP1  link#9  UHS  utun101"
  discover_endpoint_ips
  check "D6 discovery does not trust a leftover snapshot: fresh table, the missing route is pinned" \
    '[ "$(grep -c . "$NETSTAT_CALLS")" = 1 ] && [ "$(nrows $EP1)" = 1 ]'
  check "D7 within one discovery run the table is read once (snapshot reused)" \
    '[ "$(grep -c . "$NETSTAT_CALLS")" = 1 ] && [ "$ADDS" = 5 ]'
  survived s7 )

# Scenario 8: the known-endpoint pool ages

( set -euo pipefail; init s8; lan "$GW" "$ADDR"; BROOK_UP=0; PEERS=""
  printf '%s %s\n' "$EP1" "$(( $(date +%s) - 5 ))" > "$KNOWN_IPS_FILE"
  printf '%s %s\n' "$EP2" "$(( $(date +%s) - ENDPOINT_IP_TTL - 60 ))" >> "$KNOWN_IPS_FILE"
  printf 'garbage\n%s\n' "$EP1" > "$RESOLVED_IPS_FILE"
  round
  check "K1 a fresh known IP is pinned, an expired one is not" \
    '[ "$(nrows $EP1)" = 1 ] && [ "$(rows $EP1 | grep -c utun101)" = 1 ] && [ -z "$(rows $EP2)" ]'
  D0=$ADDS; round
  check "K2 the next round stays idle (the expired IP stays out)" \
    '[ "$ADDS" = "$D0" ] && [ -z "$(rows $EP2)" ]'
  printf '%s %s\n' "$EP2" 1000 > "$KNOWN_IPS_FILE"
  rm -f "$RESOLVED_IPS_FILE"
  _known_touch "$EP2"
  round
  check "K3 _known_touch refreshes the stamp: the IP is pooled again" '[ "$(nrows $EP2)" = 1 ]'
  printf '%s %s\n' "$EP1" "$(( $(date +%s) - 5 ))" > "$KNOWN_IPS_FILE"
  printf '%s %s\n' "$EP2" "$(( $(date +%s) - ENDPOINT_IP_TTL - 60 ))" >> "$KNOWN_IPS_FILE"
  pin_endpoint_route() { :; }
  VPN_BASE=example.test; ENDPOINT_REFRESH_INTERVAL=120; BROOK_SOCKS=socks5h://127.0.0.1:1080
  PROXY_FOR_AWS_VPN=true
  plan "ok fail fail fail fail"; rm -f "$STATE_DIR/endpoint_refresh.stamp"
  coexisting_guard_hook
  check "K4 discovery prunes the expired IP from the pool file, keeps the fresh one" \
    '[ "$(grep -c "^$EP2 " "$KNOWN_IPS_FILE")" = 0 ] && [ "$(grep -c "^$EP1 " "$KNOWN_IPS_FILE")" = 1 ]'
  survived s8 )

# ===== Summary =====

EXPECTED=46   # assertions in this file: fewer means a scenario subshell died on the way
cat "$RESULTS"
scenarios=$(grep -c '^SURVIVED' "$RESULTS" | tr -d ' ')
PASS=$(grep -c '^PASS' "$RESULTS" | tr -d ' ')
FAIL=$(grep -c '^FAIL' "$RESULTS" | tr -d ' ')
ran=$((PASS + FAIL))
if [ "$ran" -ne "$EXPECTED" ]; then
  FAIL=$((FAIL + 1))
  echo "FAIL  only $ran of $EXPECTED assertions ran — a guard subshell was killed by set -e"
fi
echo ""
echo "Scenarios survived: $scenarios / 8"
echo "Results: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
