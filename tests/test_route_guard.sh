#!/bin/bash
#
# tests/test_route_guard.sh — unit tests for one round of the shared route guard
# (fix_protected_routes_once in vpn-coexisting-shared.sh)
#
# No root required, never touches the real system:
#   - every command a round may run is a shell function here that notes the run and
#     then does the work: ifconfig / route / pgrep / lsof / dig / netbird are mocks
#     painting a machine out of documentation addresses (RFC 5737), the rest call the
#     real binary. PATH points at an empty directory, so a command without such a
#     function fails instead of slipping past the counting
#   - so these tests also state what a round may cost: a process per protected route
#     instead of per round breaks the budget assertions
#   - STATE_DIR / HOME / COEXISTING_CONFIG use a mktemp temp directory, cleaned up on exit
# Run with: bash tests/test_route_guard.sh
#
# Like the shared library, this script relies on bash features (process substitution/
# arrays/heredocs); when invoked via `sh tests/test_route_guard.sh`, it re-execs itself
# into bash automatically
if ! eval '( : < <(:) )' 2>/dev/null; then
  exec bash "$0" "$@"
fi

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="$REPO_DIR/vpn-coexisting-shared.sh"
[ -f "$LIB" ] || { echo "Error: $LIB not found"; exit 1; }

PASS=0
FAIL=0

# ===== Test helpers =====

record() { # record <actual rc> <expected rc> <description>
  local rc="$1" expect="$2" desc="$3"
  if [ "$rc" = "$expect" ]; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (rc=$rc, expected=$expect)"
  fi
}

t() { # t <expected rc: 0=pass/1=fail> <description> <command...>
  local expect="$1" desc="$2"; shift 2
  "$@" >/dev/null 2>&1
  record "$?" "$expect" "$desc"
}

is() { # is <description> <actual> <expected>
  local desc="$1"
  if [ "$2" = "$3" ]; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc"
    echo "      expected: $(printf '%s' "$3" | tr '\n' '|')"
    echo "      actual:   $(printf '%s' "$2" | tr '\n' '|')"
  fi
}

# ===== Temporary environment (mktemp isolation, cleaned up on exit) =====

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test_route_guard.XXXXXX")" || exit 1
trap 'rm -rf "$TMP_DIR"' EXIT
STATE_DIR="$TMP_DIR/state"      # exported below
mkdir -p "$STATE_DIR" "$TMP_DIR/home"

# ===== The commands a round may run =====
export ZC_CALLS="$TMP_DIR/calls"    # one line per run: the command's name
noted() { # noted <command> <args...>: count one run, then run the real binary
  echo "$1" >> "$ZC_CALLS"
  local real="REAL_$1"; shift
  "${!real}" "$@"
}
for c in awk cat cut date grep head mv rm sed sort stat sleep tail tr; do
  eval "REAL_$c=\$(type -P \"$c\")"
  if ! eval "[ -n \"\$REAL_$c\" ]"; then
    echo "Error: $c not found on PATH" >&2; exit 1
  fi
  eval "$c() { noted $c \"\$@\"; }"
done

# ===== Mock machine =====
# AWS VPN on utun3, GlobalProtect on utun5, Tencent Cloud OpenVPN on utun7, NetBird on
# utun9, Tailscale on utun4 — all of it documentation addresses. A scenario changes
# what is up through the MOCK_* variables exported further down.

# One write per block, like the real ifconfig does: a reader that quits early must not
# see a writer cut off by SIGPIPE, which pipefail calls a failure
_ifconfig_block() { # $1 = interface, $2 = its address or "-"
  local hdr
  printf -v hdr '%s: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1400\n\toptions=6460<TSO4,TSO6>' "$1"
  if [ "$2" = "-" ]; then
    printf '%s\n\tinet6 fe80::1234%%%s prefixlen 64 scopeid 0x12\n' "$hdr" "$1"
  elif [ "${1#utun}" != "$1" ]; then
    printf '%s\n\tinet %s --> %s netmask 0xffffffff\n\tinet6 fe80::1234%%%s prefixlen 64 scopeid 0x12\n' \
      "$hdr" "$2" "$2" "$1"
  else
    printf '%s\n\tinet %s netmask 0xffffff00 broadcast 192.0.2.255\n\tinet6 fe80::1234%%%s prefixlen 64 scopeid 0x12\n' \
      "$hdr" "$2" "$1"
  fi
}

# ifconfig — the interfaces of MOCK_IFACES="name=addr ..." (addr "-" = no IPv4 address)
ifconfig() {
  echo "ifconfig" >> "$ZC_CALLS"
  local i
  if [ "${1:-}" = "-l" ]; then
    for i in $MOCK_IFACES; do printf ' %s' "${i%%=*}"; done
    echo
    return 0
  fi
  if [ $# -eq 0 ]; then
    for i in $MOCK_IFACES; do _ifconfig_block "${i%%=*}" "${i#*=}"; echo; done
    return 0
  fi
  for i in $MOCK_IFACES; do
    if [ "${i%%=*}" = "$1" ]; then _ifconfig_block "$1" "${i#*=}"; echo; return 0; fi
  done
  echo "ifconfig: interface $1 does not exist" >&2
  return 1
}

# route — "route -n get IP" answers from MOCK_ROUTES="ip=interface ..." and from the
# host routes added so far (the file MOCK_ROUTE_STATE); add / delete change that state
route() {
  echo "route" >> "$ZC_CALLS"
  local state="$MOCK_ROUTE_STATE" line ip ifname kept=""
  case "$1 $2" in
    "-n get")
      ifname=""
      if [ -f "$state" ]; then
        while read -r line; do
          if [ "${line% *}" = "$3" ]; then ifname="${line#* }"; break; fi
        done < "$state"
      fi
      if [ -z "$ifname" ]; then
        for line in ${MOCK_ROUTES:-}; do
          if [ "${line%%=*}" = "$3" ]; then ifname="${line#*=}"; break; fi
        done
      fi
      printf '   route to: %s\ndestination: default\n       mask: default\n  interface: %s\n      flags: <UP,GATEWAY,DONE,STATIC>\n' \
        "$3" "${ifname:-en0}"
      ;;
    "-n add")
      # route -n add -host IP -interface IF
      ip="" ifname=""
      while [ $# -gt 0 ]; do
        case "$1" in -host) ip="$2" ;; -interface) ifname="$2" ;; esac
        shift
      done
      [ -n "$ip" ] && [ -n "$ifname" ] || return 1
      echo "$ip $ifname" >> "$state"
      ;;
    "-n delete")
      # route -n delete -host IP
      [ -f "$state" ] || return 1
      while read -r line; do
        if [ "${line% *}" != "$4" ]; then kept="$kept$line"$'\n'; fi
      done < "$state"
      printf '%s' "$kept" > "$state"
      ;;
    *) return 1 ;;
  esac
  return 0
}

# pgrep — "pgrep -f PATTERN": the pids on PATTERN's line of MOCK_PGREP_FILE ("pattern<TAB>pid")
pgrep() {
  echo "pgrep" >> "$ZC_CALLS"
  local pattern pid found=""
  [ "${1:-}" = "-f" ] && [ -f "${MOCK_PGREP_FILE:-}" ] || return 1
  while IFS=$'\t' read -r pattern pid; do
    if [ "$pattern" = "$2" ]; then found="$found$pid"$'\n'; fi
  done < "$MOCK_PGREP_FILE"
  [ -n "$found" ] || return 1
  printf '%s' "$found"
}

# lsof — "lsof -nP -p PID": one utun control line per unit recorded for the pid
# (MOCK_LSOF_FILE, "pid<TAB>unit,unit..."), in the format the library looks for — a
# process can hold an older control FD next to the one its tunnel uses
lsof() {
  echo "lsof" >> "$ZC_CALLS"
  local pid="" p units unit
  while [ $# -gt 0 ]; do
    if [ "$1" = "-p" ]; then pid="$2"; break; fi
    shift
  done
  [ -n "$pid" ] && [ -f "${MOCK_LSOF_FILE:-}" ] || return 1
  units=""
  while IFS=$'\t' read -r p units; do
    if [ "$p" = "$pid" ]; then break; fi
    units=""
  done < "$MOCK_LSOF_FILE"
  [ -n "$units" ] || return 1
  while [ -n "$units" ]; do
    unit="${units%%,*}"
    if [ "$unit" = "$units" ]; then units=""; else units="${units#*,}"; fi
    echo "openvpn   $pid   user   1${unit}u     raw 0x$unit 0t0 0x$unit [ctl com.apple.net.utun_control id 7 unit $unit]"
  done
}

# DNS names are case-insensitive: a pattern matching $1 in any letter case ("aB" → "[aA][Bb]"),
# left in ANYCASE
_anycase() {
  ANYCASE=""
  local i ch rest lower=abcdefghijklmnopqrstuvwxyz upper=ABCDEFGHIJKLMNOPQRSTUVWXYZ
  for ((i = 0; i < ${#1}; i++)); do
    ch="${1:$i:1}"
    case "$ch" in
      [abcdefghijklmnopqrstuvwxyz])
        rest="${lower#*"$ch"}"
        ANYCASE="$ANYCASE[$ch${upper:$(( ${#lower} - ${#rest} - 1 )):1}]"
        ;;
      [ABCDEFGHIJKLMNOPQRSTUVWXYZ])
        rest="${upper#*"$ch"}"
        ANYCASE="$ANYCASE[${lower:$(( ${#upper} - ${#rest} - 1 )):1}$ch]"
        ;;
      *) ANYCASE="$ANYCASE$ch" ;;
    esac
  done
}

# dig — answers come from MOCK_DIG_FILE ("name<TAB>answer,answer..."; "cname:<target>"
# is the CNAME record in front of the addresses). Printed the way dig prints them, in
# the +short form as well as in the question/answer listing. A name the system file
# does not know is looked up in MOCK_DIG_GP_FILE instead, but ONLY when an @server was
# given: those are the GP-only names, invisible to the system resolver
dig() {
  echo "dig" >> "$ZC_CALLS"
  local short=0 server="" a n answers name rec owner
  local names=()
  for a in "$@"; do
    case "$a" in
      +short) short=1 ;;
      @*) server="${a#@}" ;;
      +*|@*) ;;
      *) names+=("$a") ;;
    esac
  done
  [ -f "${MOCK_DIG_FILE:-}" ] || return 1
  [ ${#names[@]} -gt 0 ] || return 0
  for n in "${names[@]}"; do
    [ "$short" = 1 ] || printf ';%s.\t\t\tIN\tA\n' "$n"
    answers=""
    _anycase "$n"
    while IFS=$'\t' read -r name a; do
      if [[ "$name" == $ANYCASE ]]; then answers="$a"; break; fi
    done < "$MOCK_DIG_FILE"
    if [ -z "$answers" ] && [ -n "$server" ] && [ -f "${MOCK_DIG_GP_FILE:-}" ]; then
      while IFS=$'\t' read -r name a; do
        if [[ "$name" == $ANYCASE ]]; then answers="$a"; break; fi
      done < "$MOCK_DIG_GP_FILE"
    fi
    [ -n "$answers" ] || continue
    # owner of the records: the name itself, and the target once a CNAME was seen
    owner="$n"
    while [ -n "$answers" ]; do
      rec="${answers%%,*}"
      if [ "$rec" = "$answers" ]; then answers=""; else answers="${answers#*,}"; fi
      case "$rec" in
        cname:*)
          owner="${rec#cname:}"
          [ "$short" = 1 ] || printf '%s.\t300\tIN\tCNAME\t%s.\n' "$n" "$owner"
          ;;
        *)
          if [ "$short" = 1 ]; then echo "$rec"; else printf '%s.\t300\tIN\tA\t%s\n' "$owner" "$rec"; fi
          ;;
      esac
    done
  done
  return 0
}

# netbird — "status" knows the NetBird IP (MOCK_NETBIRD_IP; empty = not connected),
# "routes list" prints MOCK_NETBIRD_ROUTES
netbird() {
  echo "netbird" >> "$ZC_CALLS"
  local line
  case "${1:-}" in
    status)
      [ -n "${MOCK_NETBIRD_IP:-}" ] || { echo "Error: NetBird not connected" >&2; return 1; }
      echo "NetBird IP: $MOCK_NETBIRD_IP/16"
      echo "Interface type: Userspace"
      ;;
    routes)
      [ -f "${MOCK_NETBIRD_ROUTES:-}" ] || return 1
      while read -r line; do echo "$line"; done < "$MOCK_NETBIRD_ROUTES"
      ;;
    *) return 1 ;;
  esac
  return 0
}

# ===== The world =====
WORLD="$TMP_DIR/world"
mkdir -p "$WORLD"
# OpenVPN Connect's log, at its real location under the fake HOME (scenarios write it)
OVPN_LOG="$TMP_DIR/home/Library/Application Support/OpenVPN Connect/log/ovpn.log"
mkdir -p "${OVPN_LOG%/*}"
export MOCK_ROUTE_STATE="$WORLD/routes.txt"
export MOCK_PGREP_FILE="$WORLD/pgrep.tsv"
export MOCK_LSOF_FILE="$WORLD/lsof.tsv"
export MOCK_DIG_FILE="$WORLD/dig.tsv"
export MOCK_DIG_GP_FILE="$WORLD/dig-gp.tsv"
export MOCK_NETBIRD_ROUTES="$WORLD/netbird-routes.txt"

cat > "$MOCK_DIG_FILE" <<'EOF'
db-a.example.com	203.0.113.11
db-b.example.com	cname:db-b-cluster.example.com,203.0.113.12
gp-app.example.com	198.51.100.20
t-db.example.com	192.0.2.40,192.0.2.41
shared.example.net	198.51.100.99
legacy.example.com	203.0.113.13
nb-db.example.net	192.0.2.70
db.corp.example.test	192.0.2.80
EOF

# only GP's DNS knows this one (asked with an @server; the system resolver never sees it)
printf 'gponly.example.test\t192.0.2.90\n' > "$MOCK_DIG_GP_FILE"

cat > "$MOCK_NETBIRD_ROUTES" <<'EOF'
Available Networks:

  - ID: db-net
    Network: 198.51.100.96/27
    Status: Selected
    Resolved IPs: -

  - ID: deselected
    Network: 10.9.0.0/24
    Status: Deselected
    Resolved IPs: -

  - ID: pods
    Domains: *.nb.example.test
    Status: Selected
    Resolved IPs: 192.0.2.50, 192.0.2.51

  - ID: corp
    Domains: *.corp.example.test
    Status: Selected
    Resolved IPs: -
EOF

TEST_CONFIG="$TMP_DIR/config.sh"
cat > "$TEST_CONFIG" <<'EOF'
PINNED_PROTECTED_ROUTES=(
  "db-a.example.com:aws"           # one address
  "db-b.example.com:aws"           # a CNAME in front of the address
  "gp-app.example.com:gp"
  "198.51.100.21:gp"
  "t-db.example.com:tencent"       # two addresses
  "192.0.2.30:tencent"
  "192.0.2.31:tencent"
  "192.0.2.32:tencent"
  "192.0.2.33:tencent"
  "shared.example.net:aws"         # covered by a NetBird network
  "db.corp.example.test:tencent"   # covered by one of NetBird's domain routes
  "192.0.2.60:utun4"               # role = literal interface name
  "legacy.example.com"             # no role → aws
  "nb-db.example.net:netbird"      # role = NetBird itself
)
GP_DNS_SERVERS=(198.51.100.53 198.51.100.54)
GP_INTERNAL_DOMAINS=("intranet.example.test")
GP_IF_IP_PATTERN='^198\.51\.100\.'
EOF

# Everything up. Each scenario starts from here and changes what it needs
world_all_up() {
  MOCK_IFACES="lo0=127.0.0.1 en0=192.0.2.10 utun0=- utun1=- utun3=10.0.0.1 utun4=100.100.100.100 utun5=198.51.100.7 utun7=10.0.1.1 utun9=100.64.0.2"
  MOCK_ROUTES="198.51.100.53=utun5 198.51.100.54=utun5"     # GP's DNS servers route through GP
  MOCK_NETBIRD_IP="100.64.0.2"
  # unit N ↔ utun(N-1): AWS's openvpn on utun3, OpenVPN Connect on utun7 (next to an
  # older control FD, unit 2)
  printf 'acvc-openvpn\t501\nOpenVPN Connect.app/Contents/MacOS/OpenVPN Connect\t502\n' > "$MOCK_PGREP_FILE"
  printf '501\t4\n502\t2,8\n' > "$MOCK_LSOF_FILE"
  # Start without a leftover interface list of the GP detection (its cache lives 2 s)
  rm -f "$STATE_DIR/other_vpn_ifs.cache"
}
export MOCK_IFACES MOCK_ROUTES MOCK_NETBIRD_IP
world_all_up
: > "$MOCK_ROUTE_STATE"

export STATE_DIR HOME="$TMP_DIR/home" COEXISTING_CONFIG="$TEST_CONFIG"
# shellcheck source=/dev/null
source "$LIB"

# The AWS client's system-wide log lives under /Library, where no test variable can
# redirect it: keep the lookup, but read the same path under the fake HOME
eval "_library_vpn_if_by_log() $(declare -f _vpn_if_by_log | tail -n +2)"
_vpn_if_by_log() {
  case "$1" in
    /Library/*) set -- "$HOME$1" ;;
  esac
  _library_vpn_if_by_log "$@"
}

# From here on nothing can run that this file has not accounted for
mkdir -p "$TMP_DIR/empty"
export PATH="$TMP_DIR/empty"
NETBIRD_CLI_TIMEOUT=3           # the watchdog's leftover sleep need not outlive the test

# ===== Round helpers =====

used() { # how often the last round ran command $1
  local n=0 line
  while read -r line; do
    [ "$line" = "$1" ] && n=$((n + 1))
  done < "$ZC_CALLS"
  echo "$n"
}

breakdown() { # the last round's commands with their counts
  local line name seen=" "
  while read -r line; do
    case "$seen" in *" $line "*) ;; *) seen="$seen$line " ;; esac
  done < "$ZC_CALLS"
  for name in $seen; do printf '%s×%s ' "$name" "$(used "$name")"; done
}

ROUND_RC=0
ROUND_OUT=""
ROUND_PROCS=0
run_round() { # one round the way the guard daemon runs it: under set -euo pipefail
  local line
  : > "$ZC_CALLS"
  ROUND_RC=0
  ( set -euo pipefail; fix_protected_routes_once ) > "$TMP_DIR/round.log" 2>&1 || ROUND_RC=$?
  ROUND_OUT="$(< "$TMP_DIR/round.log")"       # read without a command: nothing else may land in the count
  ROUND_PROCS=0
  while read -r line; do ROUND_PROCS=$((ROUND_PROCS + 1)); done < "$ZC_CALLS"
}

t_round() { # t_round <description> — the last round ended cleanly (it may have printed repairs)
  if [ "$ROUND_RC" -eq 0 ]; then
    record 0 0 "$1"
  else
    record 1 0 "$1"
    echo "      rc=$ROUND_RC, output: $(printf '%s' "$ROUND_OUT" | tr '\n' '|')"
  fi
}

t_round_quiet() { # t_round_quiet <description> — the last round ended cleanly and had nothing to report
  if [ "$ROUND_RC" -eq 0 ] && [ -z "$ROUND_OUT" ]; then
    record 0 0 "$1"
  else
    record 1 0 "$1"
    echo "      rc=$ROUND_RC, output: $(printf '%s' "$ROUND_OUT" | tr '\n' '|')"
  fi
}

t_budget() { # t_budget <max> <description> — the last round ran at most <max> commands
  local max="$1" desc="$2"
  if [ "$ROUND_RC" -eq 0 ] && [ "$ROUND_PROCS" -le "$max" ]; then
    record 0 0 "$desc ($ROUND_PROCS)"
  else
    record 1 0 "$desc ($ROUND_PROCS, at most $max allowed; rc=$ROUND_RC)"
    echo "      $(breakdown)"
  fi
}

t_used() { # t_used <expected count> <command> <description>
  local expect="$1" cmd="$2" desc="$3" n
  n="$(used "$cmd")"
  if [ "$n" = "$expect" ]; then
    PASS=$((PASS + 1)); echo "PASS  $desc ($n)"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc ($n, expected $expect)"
  fi
}

routes_now() { # the host routes, as "IP interface" lines in the order they were added
  local line
  [ -f "$MOCK_ROUTE_STATE" ] || return 0
  while read -r line; do echo "$line"; done < "$MOCK_ROUTE_STATE"
}

route_of() { # the interface of host route $1 (empty when there is none)
  local ip ifname
  while read -r ip ifname; do
    [ "$ip" = "$1" ] && { echo "$ifname"; return 0; }
  done < "$MOCK_ROUTE_STATE" 2>/dev/null
  return 0
}

ALL_UP_ROUTES="203.0.113.11 utun3
203.0.113.12 utun3
198.51.100.20 utun5
198.51.100.21 utun5
192.0.2.40 utun7
192.0.2.41 utun7
192.0.2.30 utun7
192.0.2.31 utun7
192.0.2.32 utun7
192.0.2.33 utun7
198.51.100.99 utun9
192.0.2.80 utun9
192.0.2.60 utun4
203.0.113.13 utun3
192.0.2.70 utun9"

routes_with_aws_on() { # ALL_UP_ROUTES with the AWS routes on $1
  local ip ifname
  while read -r ip ifname; do
    case "$ip" in
      203.0.113.*) ifname="$1" ;;
    esac
    echo "$ip $ifname"
  done <<EOF
$ALL_UP_ROUTES
EOF
}

routes_without() { # ALL_UP_ROUTES without the lines of the addresses given
  local ip ifname skip
  while read -r ip ifname; do
    for skip in "$@"; do
      [ "$ip" = "$skip" ] && continue 2
    done
    echo "$ip $ifname"
  done <<EOF
$ALL_UP_ROUTES
EOF
}

# ===== Budgets =====
# What one steady-state round may run, counted for the 13 protected routes of the
# fixture above. The margin is deliberate, but not large enough for a command per
# protected route to fit again.
BUDGET_ALL_UP=46
BUDGET_IDLE=20

echo "== Syntax =="
t 0 "shared library passes bash -n"      "$BASH" -n "$LIB"

echo ""
echo "== Interface helpers =="
t 0 "utun with an address has one"        _if_has_ipv4 utun3
t 1 "utun without an address"             _if_has_ipv4 utun0
t 1 "interface that does not exist"       _if_has_ipv4 utun42
is "routed interface read in the shell"   "$(_route_interface 198.51.100.53)" "utun5"
is "route lookup falls back to the default interface" "$(_route_interface 192.0.2.99)" "en0"
is "unit N maps to utun(N-1) via lsof"    "$(detect_aws_vpn_if)" "utun3"
is "OpenVPN Connect's unit via lsof"      "$(_vpn_if_by_lsof "OpenVPN Connect.app/Contents/MacOS/OpenVPN Connect")" "utun7"

printf '2026-01-01 Connected via utun0\n2026-01-02 Connected via utun7\n' > "$OVPN_LOG"
is "log lookup takes the last 'Connected via utunX'" "$(_vpn_if_by_log "$OVPN_LOG")" "utun7"
# OpenVPN Connect's process not found by its name → the log has to tell
: > "$MOCK_PGREP_FILE"
is "Tencent Cloud's interface from its log" "$(detect_tencent_vpn_if)" "utun7"
# A stale line is not a connection: utun0 has no address, and the process is gone
printf '2026-01-01 Connected via utun0\n' > "$OVPN_LOG"
is "a log line naming a tunnel without an address is not a connection" "$(detect_tencent_vpn_if)" ""
rm -f "$OVPN_LOG"
is "missing log"                          "$(_vpn_if_by_log "$OVPN_LOG")" ""
is "entry without a role defaults to aws" "$(parse_protected_entry 192.0.2.30)" "$(printf '192.0.2.30\taws')"
is "entry with a role"                    "$(parse_protected_entry "db.example.com:gp")" "$(printf 'db.example.com\tgp')"

echo ""
echo "== Name resolution =="
# dig's question lines tell the names apart: a CNAME puts its target on the address
# records, a name without an answer has no lines at all, the case is the query's
is "one dig answers every name (CNAME, two addresses, unknown, case kept)" \
   "$(_resolve_names db-b.example.com t-db.example.com no-such.example db-a.EXAMPLE.com)" \
   "db-b.example.com 203.0.113.12
t-db.example.com 192.0.2.40
t-db.example.com 192.0.2.41
db-a.EXAMPLE.com 203.0.113.11"

ANSWERS="$(_resolve_names db-a.example.com db-b.example.com t-db.example.com gp-app.example.com shared.example.net legacy.example.com nb-db.example.net no-such.example)"
same_ips_both_ways() {
  local key
  for key in db-a.example.com db-b.example.com t-db.example.com gp-app.example.com shared.example.net legacy.example.net nb-db.example.net no-such.example; do
    [ "$(resolve_entry_ips "$key" "$ANSWERS")" = "$(resolve_entry_ips "$key")" ] || return 1
  done
}
t 0 "a name resolves the same through the round's answer and on its own" same_ips_both_ways
is "address of a name behind a CNAME"       "$(resolve_entry_ips db-b.example.com "$ANSWERS")" "203.0.113.12"
is "both addresses of a name"              "$(resolve_entry_ips t-db.example.com "$ANSWERS")" "$(printf '192.0.2.40\n192.0.2.41')"
is "unknown name has no addresses"          "$(resolve_entry_ips no-such.example "$ANSWERS")" ""
is "address keys are returned as they are"  "$(resolve_entry_ips 192.0.2.30 "$ANSWERS")" "192.0.2.30"
is "name written with its trailing dot"     "$(resolve_entry_ips db-a.example.com. "$ANSWERS")" "203.0.113.11"

echo ""
echo "== NetBird scope: asking costs no command =="
_netbird_refresh_scope_cache
: > "$ZC_CALLS"
_netbird_ip_in_scope 192.0.2.33 >/dev/null 2>&1
_netbird_domain_in_scope legacy.example.com >/dev/null 2>&1
is "coverage lookups run nothing" "$(< "$ZC_CALLS")" ""

echo ""
echo "== One round, everything up =="
world_all_up
: > "$MOCK_ROUTE_STATE"
run_round
t_round "round runs cleanly under set -euo pipefail"
is "every protected route lands on its VPN's interface" "$(routes_now)" "$ALL_UP_ROUTES"
is "a route NetBird covers goes to NetBird, not to its role's interface" "$(route_of 198.51.100.99)" "utun9"
is "a domain NetBird covers by a domain route goes to NetBird too" "$(route_of 192.0.2.80)" "utun9"
is "a name behind a CNAME is followed"     "$(route_of 203.0.113.12)" "utun3"
is "both addresses of a name"              "$(route_of 192.0.2.41)" "utun7"
is "a literal interface name as role"      "$(route_of 192.0.2.60)" "utun4"
is "an entry without a role goes to AWS"   "$(route_of 203.0.113.13)" "utun3"
is "role netbird"                          "$(route_of 192.0.2.70)" "utun9"

run_round
t_round_quiet "next round has nothing left to repair"
is "routes unchanged"                      "$(routes_now)" "$ALL_UP_ROUTES"
t_budget "$BUDGET_ALL_UP" "steady-state round stays within its budget"
t_used 2 dig "one dig per resolver: the system's and GP's"
t_used 2 pgrep "each VPN process is looked up once"
t_used 2 lsof "each VPN process's file descriptors are read once"
t_used 1 netbird "NetBird is asked once"
t_used 1 date "GP detection reuses the round's AWS/Tencent answer"
t_used 0 cat "... instead of reading their interfaces from a cache file"

echo ""
echo "== Drift: AWS reconnects on another tunnel =="
MOCK_IFACES="lo0=127.0.0.1 en0=192.0.2.10 utun0=- utun1=- utun4=100.100.100.100 utun5=198.51.100.7 utun6=10.0.0.9 utun7=10.0.1.1 utun9=100.64.0.2"
printf '501\t7\n502\t2,8\n' > "$MOCK_LSOF_FILE"
run_round
t_round "round after the change runs cleanly"
# Re-pinned routes are re-added at the end of the list, so compare as sets
is "AWS routes follow the new tunnel, the others stay" "$(routes_now | sort)" "$(routes_with_aws_on utun6 | sort)"

echo ""
echo "== NetBird goes down: its routes go back to the role's interface =="
world_all_up
: > "$MOCK_ROUTE_STATE"
MOCK_NETBIRD_IP=""
run_round
t_round "round without NetBird runs cleanly"
is "a route NetBird covered falls back to the role's interface" "$(route_of 198.51.100.99)" "utun3"
is "so does one it covered by a domain route" "$(route_of 192.0.2.80)" "utun7"
is "an entry whose role is NetBird has nowhere to go" "$(route_of 192.0.2.70)" ""

echo ""
echo "== GP down while AWS carries GP's DNS servers =="
# The AWS endpoint pushes redirect-gateway def1, so GP's DNS servers route through
# AWS's tunnel. That is not a GP connection
world_all_up
: > "$MOCK_ROUTE_STATE"
MOCK_IFACES="lo0=127.0.0.1 en0=192.0.2.10 utun3=10.0.0.1 utun4=100.100.100.100 utun7=10.0.1.1 utun9=100.64.0.2"
MOCK_ROUTES="198.51.100.53=utun3 198.51.100.54=utun3"
run_round
t_round "round without GP runs cleanly"
is "GP's DNS servers riding another VPN do not make GP look connected" "$(detect_gp_if)" ""
is "GP routes are left alone, the rest is pinned" "$(routes_now)" "$(routes_without 198.51.100.20 198.51.100.21)"

echo ""
echo "== Nothing connected =="
world_all_up
: > "$MOCK_ROUTE_STATE"
MOCK_IFACES="lo0=127.0.0.1 en0=192.0.2.10"
MOCK_ROUTES=""
MOCK_NETBIRD_IP=""
: > "$MOCK_PGREP_FILE"
: > "$MOCK_LSOF_FILE"
run_round
t_round_quiet "idle round runs cleanly"
is "no interface, no route"               "$(routes_now)" ""
t_budget "$BUDGET_IDLE" "idle round stays within its budget"
is "the round leaves no answer behind"   "${ROUND_AWS_IF+set}" ""

echo ""
echo "== The round's answers are reused, and stay inside the round =="
world_all_up
: > "$ZC_CALLS"
ROUND_AWS_IF=utun42
is "a role answered for this round is not probed again" "$(resolve_target_if aws)" "utun42"
ROUND_AWS_IF=""
is "an empty answer is an answer too (VPN down)"        "$(resolve_target_if aws)" ""
ROUND_TENCENT_IF=utun7
is "AWS/Tencent list for GP detection comes from the round" "$(_other_vpn_ifs)" "|utun7|"
is "none of that ran a command"         "$(< "$ZC_CALLS")" ""
unset ROUND_AWS_IF ROUND_TENCENT_IF
is "outside a round the probe runs live" "$(resolve_target_if aws)" "utun3"

echo ""
echo "== Only GP is configured =="
# GP detection still has to rule out the AWS and Tencent interfaces (see _utun_is_not_gp),
# so the round probes them too — once, like everything else
world_all_up
: > "$MOCK_ROUTE_STATE"
saved_routes=("${PINNED_PROTECTED_ROUTES[@]}")
PINNED_PROTECTED_ROUTES=("gp-app.example.com:gp" "198.51.100.21:gp")
run_round
PINNED_PROTECTED_ROUTES=("${saved_routes[@]}")
t_round "round with GP entries only runs cleanly"
is "GP routes are pinned"                  "$(routes_now)" "$(printf '198.51.100.20 utun5\n198.51.100.21 utun5')"
t_used 1 stat "the AWS/Tencent interfaces come from the round"
t_used 0 cat "... not from the interface list's cache file"

echo ""
echo "== A gp-role name that only GP's DNS can answer =="
# System DNS knows nothing of it (and does not read /etc/hosts either): before the
# per-role resolution, such an entry was silently never pinned
world_all_up
: > "$MOCK_ROUTE_STATE"
saved_routes=("${PINNED_PROTECTED_ROUTES[@]}")
PINNED_PROTECTED_ROUTES=("gponly.example.test:gp")
run_round
t_round "round with a GP-only name runs cleanly"
is "pinned onto GP's interface from GP's DNS answer"    "$(route_of 192.0.2.90)" "utun5"
is "the pin is recorded for cleanup"                    "$(grep -cx 192.0.2.90 "$STATE_DIR/protected_routes.pinned" 2>/dev/null || echo 0)" "1"

# GP down: nothing resolves, so nothing new gets pinned — and the route pinned while
# GP was up stays (the guard repairs, it never unpins on a disconnect)
MOCK_IFACES="lo0=127.0.0.1 en0=192.0.2.10"
MOCK_ROUTES=""
: > "$MOCK_PGREP_FILE"
: > "$MOCK_LSOF_FILE"
rm -f "$STATE_DIR/other_vpn_ifs.cache"
run_round
t_round "GP down: the GP-only name is skipped quietly"
is "... and the old pin stays"                          "$(route_of 192.0.2.90)" "utun5"

# ... but cleanup still removes it: from the record, not from a lookup no one can
# answer any more
PINNED_PROTECTED_ROUTES=()
delete_protected_routes
is "cleanup deletes the recorded pin even with GP down" "$(routes_now)" ""
PINNED_PROTECTED_ROUTES=("${saved_routes[@]}")

echo ""
echo "Results: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
