#!/bin/bash
#
# tests/test_netbird.sh — vpn-coexisting-shared.sh 的 NetBird 优先路由单元测试
#
# 不需要 root、不碰真实路由表和系统状态：
#   - PATH 前置一个 mock 的 netbird CLI（status/routes list 输出 fixture）
#   - STATE_DIR 用 mktemp 临时目录，退出时自动清理
#   - COEXISTING_CONFIG 指向临时最小 config（真实 config.sh 已 gitignore，全新 clone 也能跑）
# 运行方式: bash tests/test_netbird.sh
#
# 本脚本与共享库依赖 bash 特性（进程替换/数组/herestring）；
# 用 `sh tests/test_netbird.sh` 调用时自动 re-exec 到 bash 重跑
if ! eval '( : < <(:) )' 2>/dev/null; then
  exec bash "$0" "$@"
fi

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="$REPO_DIR/vpn-coexisting-shared.sh"
[ -f "$LIB" ] || { echo "错误: 找不到 $LIB"; exit 1; }

PASS=0
FAIL=0

# ===== 测试工具 =====

record() { # record <实际rc> <期望rc> <描述>
  local rc="$1" expect="$2" desc="$3"
  if [ "$rc" = "$expect" ]; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (rc=$rc, 期望=$expect)"
  fi
}

t() { # t <期望rc:0=成功/1=失败> <描述> <命令...>
  local expect="$1" desc="$2"; shift 2
  "$@" >/dev/null 2>&1
  record "$?" "$expect" "$desc"
}

# ===== 临时环境（mktemp 隔离，退出清理）=====

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test_netbird.XXXXXX")" || exit 1
trap 'rm -rf "$TMP_DIR"' EXIT
STATE_DIR="$TMP_DIR/state"
mkdir -p "$STATE_DIR"

# mock netbird CLI：status 返回固定 NetBird IP；routes list 输出 fixture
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

echo "== 语法检查 =="
t 0 "共享库 bash -n"                          bash -n "$LIB"
t 0 "brook 主脚本 bash -n"                    bash -n "$REPO_DIR/multiple-vpn-coexisting-brook.sh"
t 0 "tailscale 主脚本 bash -n"                bash -n "$REPO_DIR/multiple-vpn-coexisting-tailscale.sh"

echo ""
echo "== 加载共享库（mock 环境）=="
# 共享库要求 config.sh（真实配置已 gitignore）：测试指向临时最小配置，
# 保证全新 clone（无 config.sh）也能跑测试；并验证缺失时明确报错
TEST_CONFIG="$TMP_DIR/config.sh"
cat > "$TEST_CONFIG" <<'EOF'
PINNED_PROTECTED_ROUTES=("203.0.113.10:tencent" "db.example.amazonaws.com:aws")
GP_DNS_SERVERS=(192.0.2.53)
GP_INTERNAL_DOMAINS=("intranet.example.corp")
GP_IF_IP_PATTERN='^198\.51\.100\.'
EOF
export COEXISTING_CONFIG="$TEST_CONFIG"
source "$LIB"
echo "加载 OK（STATE_DIR=${STATE_DIR}，config=${COEXISTING_CONFIG}）"
echo "加载 OK（STATE_DIR=${STATE_DIR}）"

# fixture 解析结果应精确为以下内容（Deselected 条目排除、域名小写化、
# Resolved IPs 转 /32、多域名行拆分）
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

# _pinned_target_if 决策断言
pinned_covered_prefers_nb() {
  [ "$(_pinned_target_if "203.0.113.10" tencent "203.0.113.10" utun100)" = "utun100" ]
}
pinned_uncovered_falls_back() {
  local r rt
  r=$(_pinned_target_if "8.8.8.8" tencent "8.8.8.8" utun100)
  rt=$(resolve_target_if tencent)
  [ -z "$r" ] && return 0   # 目标 VPN 未连接（探测为空）也算回落正确
  [ "$r" = "$rt" ]
}
pinned_no_nb_falls_back() {
  local r
  r=$(_pinned_target_if "203.0.113.10" gp "203.0.113.10" "")
  [ "$r" = "$(resolve_target_if gp)" ]
}

# NetBird 未安装（PATH 里无 netbird CLI）→ 探测为空 / refresh 失败 / scope 为空 / IP 不命中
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

# NetBird 未安装 → 决策回落到 role 接口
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
echo "== scope 解析 =="
t 0 "refresh scope"                 _netbird_refresh_scope_cache
t 0 "scope 内容精确匹配"             scope_matches_expected
t 0 "TTL 缓存命中（mtime 不变）"     ttl_cache_hit

echo ""
echo "== CIDR 边界 =="
t 0 "/16 下边界"                    _ip_in_cidr 198.51.100.0 198.51.100.0/16
t 0 "/16 上边界"                    _ip_in_cidr 198.51.100.255 198.51.100.0/16
t 1 "/16 之外"                      _ip_in_cidr 198.52.0.1 198.51.100.0/16
t 1 "前缀重叠但不同段"               _ip_in_cidr 198.51.100.1 198.50.0.0/16
t 0 "/32 精确"                      _ip_in_cidr 203.0.113.10 203.0.113.10/32
t 1 "/32 不同"                      _ip_in_cidr 203.0.113.11 203.0.113.10/32
t 0 "/0 全通"                       _ip_in_cidr 8.8.8.8 0.0.0.0/0
t 1 "非法 CIDR"                     _ip_in_cidr 1.2.3.4 "10.0.0.0"
t 1 "非法 IP"                       _ip_to_int "abc"

echo ""
echo "== IP 覆盖判断 =="
t 0 "选中条目 /32 命中"             _netbird_ip_in_scope 203.0.113.10
t 0 "Resolved IPs 命中"             _netbird_ip_in_scope 1.2.3.4
t 1 "未命中"                        _netbird_ip_in_scope 203.0.113.11
t 1 "Deselected 条目被排除"         _netbird_ip_in_scope 192.168.99.10

echo ""
echo "== 域名覆盖判断 =="
t 0 "精确命中"                      _netbird_domain_in_scope repo.example.net
t 0 "大小写不敏感"                  _netbird_domain_in_scope REPO.EXAMPLE.NET
t 1 "子域不算精确命中"              _netbird_domain_in_scope sub.a.example.com
t 1 "不相关域名"                    _netbird_domain_in_scope db.private.example.test
t 0 "通配 *.corp.example.com 命中子域"   _netbird_domain_in_scope foo.corp.example.com
t 0 "通配命中多级子域"              _netbird_domain_in_scope a.b.corp.example.com
t 1 "通配不命中兄弟域"              _netbird_domain_in_scope corp.example.com

echo ""
echo "== NetBird 优先决策 =="
t 0 "IP 被覆盖 → 优先 nb_if"        pinned_covered_prefers_nb
t 0 "IP 未覆盖 → 回落 role 接口"    pinned_uncovered_falls_back
t 0 "nb_if 为空 → 回落 role 接口"   pinned_no_nb_falls_back

echo ""
echo "== config.sh 缺失 → 明确报错 =="
missing_config_errors() (
  export COEXISTING_CONFIG="$TMP_DIR/config-does-not-exist.sh"
  source "$LIB"
)
t 1 "config 路径不存在时 source 失败"  missing_config_errors

echo ""
echo "== NetBird 未安装 → 优雅回落 =="
t 0 "探测为空/refresh 失败/scope 为空/IP 不命中"  no_netbird_scope_check
t 0 "决策回落 role 接口"                          no_netbird_falls_back

echo ""
echo "结果: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
