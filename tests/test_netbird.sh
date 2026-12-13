#!/bin/bash
#
# tests/test_netbird.sh — unit tests for the NetBird-first routing in vpn-coexisting-shared.sh
#
# No root required, never touches the real routing table or system state:
#   - a mock netbird CLI is prepended to PATH (status/routes list output from a fixture)
#   - STATE_DIR uses a mktemp temp directory, cleaned up automatically on exit
#   - COEXISTING_CONFIG points to a minimal temp config (the real config.sh is
#     gitignored, so tests also run on a fresh clone)
# Run with: bash tests/test_netbird.sh
#
# Like the shared library, this script relies on bash features (process substitution/
# arrays/heredocs); when invoked via `sh tests/test_netbird.sh`, it re-execs itself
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

# ===== Temporary environment (mktemp isolation, cleaned up on exit) =====

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test_netbird.XXXXXX")" || exit 1
trap 'rm -rf "$TMP_DIR"' EXIT
STATE_DIR="$TMP_DIR/state"
mkdir -p "$STATE_DIR"

# Mock netbird CLI: status returns a fixed NetBird IP; routes list emits a fixture
FIXTURE="$TMP_DIR/fixture.txt"
cat > "$FIXTURE" <<'EOF'
Available Networks:

  - ID: Gitlab
    Domains: repo.example.net
    Status: Selected
    Resolved IPs: -

  - ID: deselected-route
    Network: 192.168.99.0/24
    Status: Deselected
    Resolved IPs: -

  - ID: multi-domain
    Domains: A.Example.com, b.example.com
    Status: Selected
    Resolved IPs: 1.2.3.4, 5.6.7.8

  - ID: wildcard
    Domains: *.corp.example.com
    Status: Selected
    Resolved IPs: -

  - ID: k8s-db
    Network: 203.0.113.10/32
    Status: Selected
EOF
mkdir -p "$TMP_DIR/mock"
cat > "$TMP_DIR/mock/netbird" <<EOF
#!/bin/bash
if [ "\$1" = "status" ]; then
  echo "NetBird IP: 100.64.0.2/16"
  echo "Interface type: Userspace"
else
  cat "$FIXTURE"
fi
EOF
chmod +x "$TMP_DIR/mock/netbird"
export PATH="$TMP_DIR/mock:$PATH"

echo "== Syntax checks =="
t 0 "shared library bash -n"                   bash -n "$LIB"
t 0 "entry script bash -n"                     bash -n "$REPO_DIR/multiple-vpn-coexisting.sh"
t 0 "brook wrapper bash -n"                    bash -n "$REPO_DIR/multiple-vpn-coexisting-brook.sh"
t 0 "tailscale wrapper bash -n"                bash -n "$REPO_DIR/multiple-vpn-coexisting-tailscale.sh"
t 0 "brook channel module bash -n"             bash -n "$REPO_DIR/channels/brook.sh"
t 0 "tailscale channel module bash -n"         bash -n "$REPO_DIR/channels/tailscale.sh"

echo ""
echo "== Load the shared library (mock environment) =="
# The shared library requires config.sh (the real one is gitignored): point the tests
# at a minimal temp config so a fresh clone (no config.sh) can still run them; also
# verify the explicit error when it's missing
TEST_CONFIG="$TMP_DIR/config.sh"
cat > "$TEST_CONFIG" <<'EOF'
PINNED_PROTECTED_ROUTES=("203.0.113.10:tencent" "db.example.amazonaws.com:aws")
GP_DNS_SERVERS=(192.0.2.53)
GP_INTERNAL_DOMAINS=("intranet.example.corp")
GP_IF_IP_PATTERN='^198\.51\.100\.'
EOF
export COEXISTING_CONFIG="$TEST_CONFIG"
source "$LIB"
echo "Loaded OK (STATE_DIR=${STATE_DIR}, config=${COEXISTING_CONFIG})"

# The fixture parse result should be exactly the following (Deselected entries excluded,
# domains lowercased, Resolved IPs converted to /32, multi-domain lines split)
scope_matches_expected() {
  local expected actual
  expected=$(printf '%s\n' \
    "D *.corp.example.com" \
    "D a.example.com" \
    "D b.example.com" \
    "D repo.example.net" \
    "N 1.2.3.4/32" \
    "N 203.0.113.10/32" \
    "N 5.6.7.8/32" | sort)
  actual=$(sort "$(_netbird_scope_file)")
  [ "$actual" = "$expected" ]
}

ttl_cache_hit() {
  local sf m1
  sf=$(_netbird_scope_file)
  m1=$(stat -f %m "$sf")
  _netbird_refresh_scope_cache || return 1
  [ "$(stat -f %m "$sf")" = "$m1" ]
}

# _pinned_target_if decision assertions
pinned_covered_prefers_nb() {
  [ "$(_pinned_target_if "203.0.113.10" tencent "203.0.113.10" utun100)" = "utun100" ]
}
pinned_uncovered_falls_back() {
  local r rt
  r=$(_pinned_target_if "8.8.8.8" tencent "8.8.8.8" utun100)
  rt=$(resolve_target_if tencent)
  [ -z "$r" ] && return 0   # target VPN not connected (empty probe) also counts as a correct fallback
  [ "$r" = "$rt" ]
}
pinned_no_nb_falls_back() {
  local r
  r=$(_pinned_target_if "203.0.113.10" gp "203.0.113.10" "")
  [ "$r" = "$(resolve_target_if gp)" ]
}

# NetBird not installed (no netbird CLI on PATH) → empty probe / refresh fails / empty
# scope / IP not matched
no_netbird_scope_check() (
  export PATH="/usr/bin:/bin"
  STATE_DIR="$TMP_DIR/state-nonb"
  export STATE_DIR
  mkdir -p "$STATE_DIR"
  source "$LIB"
  [ -z "$(detect_netbird_if)" ] || exit 1
  _netbird_refresh_scope_cache && exit 1
  [ ! -s "$(_netbird_scope_file)" ] || exit 1
  _netbird_ip_in_scope 203.0.113.10 && exit 1
  exit 0
)

# NetBird not installed → decisions fall back to the role interface
no_netbird_falls_back() (
  export PATH="/usr/bin:/bin"
  STATE_DIR="$TMP_DIR/state-nonb"
  export STATE_DIR
  mkdir -p "$STATE_DIR"
  source "$LIB"
  local r
  r=$(_pinned_target_if "203.0.113.10" tencent "203.0.113.10" "") || exit 1
  [ "$r" = "$(resolve_target_if tencent)" ]
)

echo ""
echo "== Scope parsing =="
t 0 "refresh scope"                 _netbird_refresh_scope_cache
t 0 "scope content matches exactly" scope_matches_expected
t 0 "TTL cache hit (mtime unchanged)" ttl_cache_hit

echo ""
echo "== CIDR boundaries =="
t 0 "/16 lower bound"               _ip_in_cidr 198.51.100.0 198.51.100.0/16
t 0 "/16 upper bound"               _ip_in_cidr 198.51.100.255 198.51.100.0/16
t 1 "outside /16"                   _ip_in_cidr 198.52.0.1 198.51.100.0/16
t 1 "overlapping prefix, different subnet" _ip_in_cidr 198.51.100.1 198.50.0.0/16
t 0 "/32 exact"                     _ip_in_cidr 203.0.113.10 203.0.113.10/32
t 1 "/32 different"                 _ip_in_cidr 203.0.113.11 203.0.113.10/32
t 0 "/0 matches all"                _ip_in_cidr 8.8.8.8 0.0.0.0/0
t 1 "invalid CIDR"                  _ip_in_cidr 1.2.3.4 "10.0.0.0"
t 1 "invalid IP"                    _ip_to_int "abc"

echo ""
echo "== IP coverage checks =="
t 0 "selected entry /32 match"      _netbird_ip_in_scope 203.0.113.10
t 0 "Resolved IPs match"            _netbird_ip_in_scope 1.2.3.4
t 1 "no match"                      _netbird_ip_in_scope 203.0.113.11
t 1 "Deselected entries excluded"   _netbird_ip_in_scope 192.168.99.10

echo ""
echo "== Domain coverage checks =="
t 0 "exact match"                   _netbird_domain_in_scope repo.example.net
t 0 "case-insensitive"              _netbird_domain_in_scope REPO.EXAMPLE.NET
t 1 "subdomain is not an exact match" _netbird_domain_in_scope sub.a.example.com
t 1 "unrelated domain"              _netbird_domain_in_scope db.private.example.test
t 0 "wildcard *.corp.example.com matches a subdomain"   _netbird_domain_in_scope foo.corp.example.com
t 0 "wildcard matches a multi-level subdomain"          _netbird_domain_in_scope a.b.corp.example.com
t 1 "wildcard does not match a sibling domain"          _netbird_domain_in_scope corp.example.com

echo ""
echo "== NetBird-first decisions =="
t 0 "IP covered → prefer nb_if"     pinned_covered_prefers_nb
t 0 "IP not covered → fall back to the role interface" pinned_uncovered_falls_back
t 0 "empty nb_if → fall back to the role interface"   pinned_no_nb_falls_back

echo ""
echo "== Interface detection =="
# The CLI's watchdog runs inside $(...) here, as it does on every guard round: a
# watchdog holding that pipe open made the caller wait out the whole
# NETBIRD_CLI_TIMEOUT after the CLI had already answered
watchdog_does_not_stall() (
  local nb t0=$SECONDS
  NETBIRD_CLI_TIMEOUT=5
  nb=$(detect_netbird_if)
  [ $(( SECONDS - t0 )) -lt 3 ]
)
t 0 "answered CLI returns at once (no watchdog stall)"      watchdog_does_not_stall

echo ""
echo "== Missing config.sh → explicit error =="
missing_config_errors() (
  export COEXISTING_CONFIG="$TMP_DIR/config-does-not-exist.sh"
  source "$LIB"
)
t 1 "sourcing fails when the config path doesn't exist"  missing_config_errors

echo ""
echo "== NetBird not installed → graceful fallback =="
t 0 "empty probe/refresh fails/empty scope/IP not matched"  no_netbird_scope_check
t 0 "decisions fall back to the role interface"             no_netbird_falls_back

echo ""
echo "Results: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
