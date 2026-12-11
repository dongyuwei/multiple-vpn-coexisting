#!/bin/bash
#
# vpn-coexisting-shared.sh — 多 VPN 共存通用函数库
#
# 被 multiple-vpn-coexisting-brook.sh 和 multiple-vpn-coexisting-tailscale.sh source 引用
# 提供：接口自动探测、保护路由修复、GP 内部域名 DNS 守护、运行锁等公共能力
#
# 使用方式:
#   STATE_DIR="/tmp/xxx"           # 主脚本在 source 前设置
#   source ./vpn-coexisting-shared.sh      # 然后 source 本库
#
# 用户网络配置从同目录 config.sh 自动加载（已 gitignore，模板见 config.sh.example）:
#   PINNED_PROTECTED_ROUTES / GP_DNS_SERVERS / GP_INTERNAL_DOMAINS / GP_IF_IP_PATTERN
# 主脚本 source 后可选覆盖以上配置变量
#
# 主脚本可调用以下公共函数:
#   parse_coexisting_args "$@"        - 解析 --proxy-for-aws-vpn 参数
#   init_coexisting                   - 初始化（创建 STATE_DIR、trap cleanup）
#   acquire_coexisting_lock           - 获取运行锁
#   coexisting_step0_cleanup          - 步骤 0: 清理残留守护进程/ hosts/保护路由
#   coexisting_cleanup                - cleanup 中的通用清理（停止守护进程/hosts/保护路由/锁）
#   start_route_guard                 - 启动路由守护进程
#   start_dns_guard                   - 启动 DNS 守护进程
#   show_coexisting_status            - 显示 VPN 接口/保护路由/域名状态
#   detect_netbird_if                 - 探测 NetBird 接口（未安装/未连接返回空）
#

# ===== 前置检查：STATE_DIR 必须由主脚本在 source 前设置 =====
if [ -z "${STATE_DIR:-}" ]; then
  echo "错误: vpn-coexisting-shared.sh 被 source 前必须设置 STATE_DIR 变量" >&2
  return 1 2>/dev/null || exit 1
fi

# 本库依赖 bash 特性（进程替换/数组/herestring）；POSIX sh 会在解析到这些语法时报错，
# 导致"半加载"（后面的函数静默缺失）。用 eval 探测进程替换支持，提前给出明确错误。
# eval 是必须的：sh 的解析器会直接拒绝字面量的 < <( ) 写法，连守卫都过不了。
if ! eval '( : < <(:) )' 2>/dev/null; then
  echo "错误: vpn-coexisting-shared.sh 需要 bash 运行/source（当前 shell 不支持进程替换）" >&2
  return 1 2>/dev/null || exit 1
fi

# ===== 用户网络配置 =====
# 真实网络信息（保护路由 / GP DNS / 内部域名 / GP 接口指纹）在 config.sh，已 gitignore。
# 新环境: cp config.sh.example config.sh 并填写；路径可用 COEXISTING_CONFIG 覆盖（单元测试隔离用）。
COEXISTING_CONFIG="${COEXISTING_CONFIG:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/config.sh}"
if [ ! -f "$COEXISTING_CONFIG" ]; then
  echo "错误: 缺少用户网络配置 $COEXISTING_CONFIG（已 gitignore，请从 config.sh.example 复制填写）" >&2
  return 1 2>/dev/null || exit 1
fi
# shellcheck source=/dev/null
source "$COEXISTING_CONFIG"

# ===== 派生路径 =====
: "${ROUTE_GUARD_PID_FILE:=$STATE_DIR/route_guard.pid}"
: "${DNS_GUARD_PID_FILE:=$STATE_DIR/dns_guard.pid}"
: "${LOCK_DIR:=$STATE_DIR/run.lock}"

# ===== 公共配置 =====
# 用户网络相关配置（PINNED_PROTECTED_ROUTES / GP_DNS_SERVERS / GP_INTERNAL_DOMAINS /
# GP_IF_IP_PATTERN）在 config.sh（上方已 source），主脚本 source 后仍可覆盖。
# 条目格式说明见 config.sh.example 与 README-brook.md。

# /etc/hosts 中动态条目的标记（用于清理）
HOSTS_MARKER_BEGIN="# --- aws-vpn-proxy hosts begin ---"
HOSTS_MARKER_END="# --- aws-vpn-proxy hosts end ---"

# 是否代理 AWS VPN（默认 false：公司网络不需要代理，家庭网络才需要）
PROXY_FOR_AWS_VPN=false

# ===== NetBird 优先路由 =====
# 路由范围清单来自 netbird routes list（仅 Selected 条目），解析为
# STATE_DIR/netbird_scope.txt（"N <cidr>" / "D <domain>" 行）并缓存
NETBIRD_SCOPE_TTL=60
# netbird CLI 单次调用超时（秒）：daemon 无响应时不阻塞守护进程
NETBIRD_CLI_TIMEOUT=8

# ===== 颜色 =====
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

# ===== 日志函数 =====
log()  { echo -e "${CYAN}[$(date +%H:%M:%S)]${NC} $*"; }
ok()   { echo -e "${GREEN}[$(date +%H:%M:%S)] ✅ $*${NC}"; }
warn() { echo -e "${YELLOW}[$(date +%H:%M:%S)] ⚠️  $*${NC}"; }
err()  { echo -e "${RED}[$(date +%H:%M:%S)] ❌ $*${NC}"; }

# ===== 参数解析 =====
# 解析 --proxy-for-aws-vpn 参数
# 用法: parse_coexisting_args "$@"
parse_coexisting_args() {
  for arg in "$@"; do
    case "$arg" in
      --proxy-for-aws-vpn)
        PROXY_FOR_AWS_VPN=true
        ;;
      --proxy-for-aws-vpn=true|--proxy-for-aws-vpn=1|--proxy-for-aws-vpn=yes)
        PROXY_FOR_AWS_VPN=true
        ;;
      --proxy-for-aws-vpn=*)
        PROXY_FOR_AWS_VPN=false
        ;;
    esac
  done
}

# ===== 接口自动探测 =====
# macOS: openvpn 类进程创建 utun 时会持有 utun_control FD，
#        lsof 显示 [ctl com.apple.net.utun_control id X unit N]，
#        经验证 unit N 对应 utun(N-1) (OpenVPN Connect: unit=9 ↔ utun8)。
# 参数: $1 = 进程匹配模式 (pgrep -f)
# 输出: utun 接口名 (如 utun8)；未连接/未找到则空
_vpn_if_by_lsof() {
  local pattern="$1" pid unit cand
  for pid in $(pgrep -f "$pattern" 2>/dev/null || true); do
    unit=$(lsof -nP -p "$pid" 2>/dev/null \
            | grep -oE 'utun_control id [0-9]+ unit [0-9]+' \
            | grep -oE 'unit [0-9]+' | awk '{print $2}' | tail -1 || true)
    [ -z "$unit" ] && continue
    # unit N → utun(N-1)；校验存在且有 inet IP；不匹配再试 utunN（防御性）
    cand="utun$((unit - 1))"
    if ifconfig "$cand" 2>/dev/null | grep -q 'inet '; then echo "$cand"; return 0; fi
    cand="utun${unit}"
    if ifconfig "$cand" 2>/dev/null | grep -q 'inet '; then echo "$cand"; return 0; fi
  done
  return 0
}

# 从 OpenVPN 类应用日志找最后一次 "Connected via utunX"
# 参数: $1 = 日志文件路径
_vpn_if_by_log() {
  local logf="$1" cand
  [ -f "$logf" ] || return 0
  cand=$(grep -oE 'Connected via utun[0-9]+' "$logf" 2>/dev/null | tail -1 | grep -oE 'utun[0-9]+' || true)
  [ -n "$cand" ] && ifconfig "$cand" 2>/dev/null | grep -q 'inet ' && echo "$cand"
  return 0
}

# AWS VPN (acvc-openvpn) 接口；未连接返回空
detect_aws_vpn_if() {
  local ifname
  ifname=$(_vpn_if_by_lsof "acvc-openvpn" || true)
  [ -n "$ifname" ] && { echo "$ifname"; return 0; }
  # 兜底：AWS VPN Client 的 openvpn 日志（位置不定，多找几处）
  ifname=$(_vpn_if_by_log "/Library/Application Support/AWSVPNClient/ovpn.log" || true)
  [ -n "$ifname" ] && { echo "$ifname"; return 0; }
  ifname=$(_vpn_if_by_log "$HOME/Library/Application Support/AWSVPNClient/ovpn.log" || true)
  [ -n "$ifname" ] && echo "$ifname"
  return 0
}

# 腾讯云 VPN (OpenVPN Connect) 接口；未连接返回空
detect_tencent_vpn_if() {
  local ifname
  ifname=$(_vpn_if_by_log "$HOME/Library/Application Support/OpenVPN Connect/log/ovpn.log" || true)
  [ -n "$ifname" ] && { echo "$ifname"; return 0; }
  ifname=$(_vpn_if_by_lsof "OpenVPN Connect.app/Contents/MacOS/OpenVPN Connect" || true)
  [ -n "$ifname" ] && echo "$ifname"
  return 0
}

# ===== NetBird 支持 =====

# netbird CLI 带超时执行，stdout 写入 $1；超时/失败返回非 0（不阻塞守护进程）
_netbird_cli_to_file() {
  local outfile="$1" secs="$2"; shift 2
  ( "$@" > "$outfile" 2>/dev/null ) &
  local pid=$! killer rc=0
  ( sleep "$secs" && kill "$pid" 2>/dev/null ) &
  killer=$!
  wait "$pid" 2>/dev/null || rc=$?
  kill "$killer" 2>/dev/null || true
  wait "$killer" 2>/dev/null || true
  return "$rc"
}

# NetBird (netbird daemon) 接口探测：取 status 里的 NetBird IP，再找持有该 IP 的 utun
# 未安装 / daemon 未连接 / 接口不存在 → 返回空
detect_netbird_if() {
  command -v netbird >/dev/null 2>&1 || return 0
  local status_file nbip cand
  status_file="$STATE_DIR/netbird_status.raw"
  _netbird_cli_to_file "$status_file" "$NETBIRD_CLI_TIMEOUT" netbird status \
    || { rm -f "$status_file" 2>/dev/null; return 0; }
  nbip=$(grep -m1 '^NetBird IP:' "$status_file" 2>/dev/null \
           | awk '{print $3}' | cut -d/ -f1)
  rm -f "$status_file" 2>/dev/null
  [ -z "$nbip" ] && return 0
  for cand in $(ifconfig -l 2>/dev/null | tr ' ' '\n' | grep '^utun'); do
    if ifconfig "$cand" 2>/dev/null | awk '/inet /{print $2}' | grep -qx "$nbip"; then
      echo "$cand"
      return 0
    fi
  done
  return 0
}

# NetBird 路由范围缓存文件路径
_netbird_scope_file() { printf '%s/netbird_scope.txt' "$STATE_DIR"; }

# 刷新 NetBird 路由范围缓存（TTL 内直接复用）
# 解析 netbird routes list（仅 Selected 条目）为 "N <cidr>" / "D <domain>" 行：
#   N 行来自 Network: 字段（CIDR 网段）和 Resolved IPs: 字段（按 /32 记录）
#   D 行来自 Domains: 字段（netbird DNS/域名路由覆盖的域名）
# netbird 未安装 / CLI 失败 → 写空文件（视为无覆盖，回落到条目配置的接口）
_netbird_refresh_scope_cache() {
  local scope_file tmp parsed now mtime
  scope_file=$(_netbird_scope_file)
  if [ -f "$scope_file" ]; then
    now=$(date +%s)
    mtime=$(stat -f %m "$scope_file" 2>/dev/null || echo 0)
    [ $(( now - mtime )) -lt "$NETBIRD_SCOPE_TTL" ] && return 0
  fi
  command -v netbird >/dev/null 2>&1 || { : > "$scope_file" 2>/dev/null; return 1; }
  tmp="$scope_file.$$.raw"
  _netbird_cli_to_file "$tmp" "$NETBIRD_CLI_TIMEOUT" netbird routes list || {
    rm -f "$tmp" 2>/dev/null
    : > "$scope_file" 2>/dev/null
    return 1
  }
  parsed="$scope_file.$$.new"
  awk '
    /^[[:space:]]*-[[:space:]]*ID:/ { if (sel) emit(); sel=0; net=""; doms=""; rips="" }
    /^[[:space:]]*Network:/      { v=$0; sub(/^[[:space:]]*Network:[[:space:]]*/, "", v); net=v }
    /^[[:space:]]*Domains:/      { v=$0; sub(/^[[:space:]]*Domains:[[:space:]]*/, "", v); doms=v }
    /^[[:space:]]*Resolved IPs:/ { v=$0; sub(/^[[:space:]]*Resolved IPs:[[:space:]]*/, "", v); rips=v }
    /^[[:space:]]*Status:/       { if (tolower($2) ~ /^selected/) sel=1 }
    END                          { if (sel) emit() }
    function emit(   n, i, arr, d) {
      if (net != "" && net != "-") printf "N %s\n", net
      if (rips != "" && rips != "-") {
        n=split(rips, arr, /[[:space:],]+/)
        for (i=1; i<=n; i++) if (arr[i] ~ /^[0-9]+\./) printf "N %s/32\n", arr[i]
      }
      if (doms != "" && doms != "-") {
        d=tolower(doms); gsub(/[[:space:],]+/, ",", d); gsub(/^,|,$/, "", d)
        n=split(d, arr, ",")
        for (i=1; i<=n; i++) if (arr[i] != "") printf "D %s\n", arr[i]
      }
    }
  ' "$tmp" > "$parsed" 2>/dev/null
  rm -f "$tmp" 2>/dev/null
  mv -f "$parsed" "$scope_file" 2>/dev/null \
    || { rm -f "$parsed" 2>/dev/null; : > "$scope_file" 2>/dev/null; return 1; }
  return 0
}

# IPv4 → 32 位整数；非法输入返回非 0
_ip_to_int() {
  local a b c d
  echo "$1" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  IFS=. read -r a b c d <<< "$1"
  echo $(( (a << 24) + (b << 16) + (c << 8) + d ))
}

# IP 是否落在 CIDR 网段内（仅 IPv4）
_ip_in_cidr() {
  local ip="$1" cidr="$2" len mask ip_int net_int
  [[ "$cidr" == */* ]] || return 1
  len="${cidr#*/}"
  echo "$len" | grep -qE '^[0-9]+$' || return 1
  [ "$len" -ge 0 ] && [ "$len" -le 32 ] || return 1
  [ "$len" -eq 0 ] && return 0
  ip_int=$(_ip_to_int "$ip") || return 1
  net_int=$(_ip_to_int "${cidr%/*}") || return 1
  mask=$(( (0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF ))
  [ $(( ip_int & mask )) -eq $(( net_int & mask )) ]
}

# IP 是否在 NetBird 路由范围内（scope 缓存需先经 _netbird_refresh_scope_cache 刷新）
_netbird_ip_in_scope() {
  local scope_file cidr
  scope_file=$(_netbird_scope_file)
  [ -s "$scope_file" ] || return 1
  while IFS= read -r cidr; do
    _ip_in_cidr "$1" "$cidr" && return 0
  done < <(grep '^N ' "$scope_file" 2>/dev/null | awk '{print $2}')
  return 1
}

# 域名是否在 NetBird 路由范围内（精确匹配 + "*.xxx" 通配后缀匹配）
_netbird_domain_in_scope() {
  local scope_file d pat
  scope_file=$(_netbird_scope_file)
  [ -s "$scope_file" ] || return 1
  d=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
  while IFS= read -r pat; do
    case "$pat" in
      "$d") return 0 ;;
      "*"*) [[ "$d" == *."${pat#\*.}" ]] && return 0 ;;
    esac
  done < <(grep '^D ' "$scope_file" 2>/dev/null | awk '{print $2}')
  return 1
}

# GlobalProtect 接口 (NetworkExtension 框架，lsof 不适用)
# 用"路由到 GP DNS 服务器的接口"探测；兜底用 config.sh 的 GP_IF_IP_PATTERN 网段指纹
detect_gp_if() {
  local ns ifname i ip
  for ns in "${GP_DNS_SERVERS[@]}"; do
    ifname=$(route -n get "$ns" 2>/dev/null | awk '/interface/{print $2}' || true)
    case "$ifname" in
      utun[0-9]*) echo "$ifname"; return 0 ;;
    esac
  done
  for i in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    # 跳过代理专用接口（由主脚本定义 TUN_IF 标记）
    [ -n "${TUN_IF:-}" ] && [ "utun$i" = "$TUN_IF" ] && continue
    ip=$(ifconfig "utun$i" 2>/dev/null | awk '/inet /{print $2}' || true)
    if [ -n "$ip" ] && [ -n "${GP_IF_IP_PATTERN:-}" ] \
       && echo "$ip" | grep -qE "$GP_IF_IP_PATTERN"; then
      echo "utun$i"; return 0
    fi
  done
  return 0
}

# 角色名 → 实际接口（每次调用实时探测，应对连接/断开）
#   aws → AWS VPN, gp → GlobalProtect, tencent → 腾讯云,
#   netbird → NetBird, 其它 → 字面接口名
resolve_target_if() {
  case "$1" in
    aws|"")   detect_aws_vpn_if ;;
    gp)       detect_gp_if ;;
    tencent)  detect_tencent_vpn_if ;;
    netbird)  detect_netbird_if ;;
    *)        echo "$1" ;;
  esac
}

# ===== 保护路由 =====

# 解析 PINNED_PROTECTED_ROUTES 条目为 key + role
# 输出: "key\trole"（无冒号时 role=aws）
parse_protected_entry() {
  local entry="$1"
  if [[ "$entry" == *:* ]]; then
    printf '%s\t%s' "${entry%%:*}" "${entry##*:}"
  else
    printf '%s\taws' "$entry"
  fi
}

# 解析保护路由条目的 key 为 IP 列表：域名 → dig（只保留纯 IP 行），IP → 原样返回
resolve_entry_ips() {
  local key="$1"
  if echo "$key" | grep -qE "[a-zA-Z]"; then
    dig +short +time=2 +tries=1 "$key" 2>/dev/null | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || true
  else
    echo "$key"
  fi
}

# 删除所有保护路由（cleanup 和步骤 0 共用；接口名不影响删除，按 IP 删即可）
delete_protected_routes() {
  local entry key ip
  for entry in "${PINNED_PROTECTED_ROUTES[@]}"; do
    IFS=$'\t' read -r key _ <<< "$(parse_protected_entry "$entry")"
    for ip in $(resolve_entry_ips "$key"); do
      route -n delete -host "$ip" 2>/dev/null && ok "已删除保护路由 $ip ($key)" || true
    done
  done
}

# 为单条保护路由选定目标接口（NetBird 优先）：
# NetBird 已连接且覆盖（key 域名在 netbird 路由范围，或解析出的 IP 落在范围网段）
#   → NetBird 接口；否则回落到条目配置的角色接口
# $1=key $2=role $3=ip（域名解析结果，可能为空）$4=nb_if（调用方已探测的 NetBird 接口）
_pinned_target_if() {
  local key="$1" role="$2" ip="$3" nb_if="$4"
  if [ -n "$nb_if" ]; then
    _netbird_domain_in_scope "$key" && { echo "$nb_if"; return 0; }
    if [ -n "$ip" ]; then
      _netbird_ip_in_scope "$ip" && { echo "$nb_if"; return 0; }
    fi
  fi
  resolve_target_if "$role"
}

# 修复一轮保护路由（守护进程和启动阶段共用）：
# 每轮实时探测目标接口（应对 VPN 连接/断开导致的接口漂移）；
# NetBird 已连接时，其路由范围覆盖的条目优先走 NetBird 接口
# 只在实际修复时输出；接口未就绪 / 路由已正确时静默跳过
fix_protected_routes_once() {
  local entry key role target_if ip current_if nb_if
  _netbird_refresh_scope_cache || true
  nb_if=$(detect_netbird_if || true)
  if [ -n "$nb_if" ] && ! ifconfig "$nb_if" >/dev/null 2>&1; then
    nb_if=""
  fi
  for entry in "${PINNED_PROTECTED_ROUTES[@]}"; do
    IFS=$'\t' read -r key role <<< "$(parse_protected_entry "$entry")"
    for ip in $(resolve_entry_ips "$key"); do
      target_if=$(_pinned_target_if "$key" "$role" "$ip" "$nb_if" || true)
      # 接口未就绪（VPN 未连接）→ 跳过，等下轮再探测
      if [ -z "$target_if" ] || ! ifconfig "$target_if" >/dev/null 2>&1; then
        continue
      fi
      current_if=$(route -n get "$ip" 2>/dev/null | awk '/interface/{print $2}')
      if [ "$current_if" != "$target_if" ]; then
        # 注意 || true：delete 一个不存在的路由会失败，不能让 set -e 杀掉守护进程
        route -n delete -host "$ip" 2>/dev/null || true
        route -n add -host "$ip" -interface "$target_if" 2>/dev/null \
          && echo "[$(date +%H:%M:%S)] 🔄 修复保护路由: $ip ($key) -> $target_if (原: ${current_if:-无})" || true
      fi
    done
  done
}

# ===== GP 内部域名 DNS 守护 =====

# 清理 /etc/hosts 中由本脚本添加的动态条目（根据标记块）
clean_hosts() {
  if [ ! -f /etc/hosts ]; then
    return
  fi
  if ! grep -qF "$HOSTS_MARKER_BEGIN" /etc/hosts 2>/dev/null; then
    return
  fi
  # 注意：sed -i 在 macOS 需要 -i ''
  sed -i '' -e "/${HOSTS_MARKER_BEGIN}/,/${HOSTS_MARKER_END}/d" /etc/hosts 2>/dev/null
  ok "已清理 /etc/hosts 中的动态条目"
}

# 用 GP 的 DNS 解析内部域名，更新 /etc/hosts
# 返回 0 = /etc/hosts 有更新（调用方应 flush DNS 缓存）
# 返回 1 = 未更新（GP 未就绪 / 全部解析失败 / 内容无变化）
update_hosts() {
  local gp_if nb_if
  gp_if=$(detect_gp_if || true)
  if [ -z "$gp_if" ] || ! ifconfig "$gp_if" >/dev/null 2>&1; then
    return 1
  fi
  # NetBird 已连接时，其路由范围覆盖的域名交给 netbird DNS 动态解析，
  # 不写 /etc/hosts 静态条目（静态写死会绕过 netbird，且 Pod IP 可能漂移）
  nb_if=$(detect_netbird_if || true)
  if [ -n "$nb_if" ]; then
    _netbird_refresh_scope_cache || true
  fi
  local entries="" domain ns ip
  for domain in "${GP_INTERNAL_DOMAINS[@]}"; do
    if [ -n "$nb_if" ] && _netbird_domain_in_scope "$domain"; then
      continue
    fi
    ip=""
    for ns in "${GP_DNS_SERVERS[@]}"; do
      ip=$(dig +short +time=2 +tries=1 @${ns} "$domain" 2>/dev/null | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' | head -1)
      [ -n "$ip" ] && break
    done
    if [ -n "$ip" ]; then
      entries="${entries}${ip}\t${domain}\n"
    else
      warn "DNS 守护: 无法解析 $domain"
    fi
  done
  [ -z "$entries" ] && return 1
  # 与现有标记块比对：内容没变就不重写，避免每 30 秒无谓地改 /etc/hosts + flush DNS 缓存
  local current
  current=$(sed -n "/${HOSTS_MARKER_BEGIN}/,/${HOSTS_MARKER_END}/p" /etc/hosts 2>/dev/null \
            | grep -vxF -e "$HOSTS_MARKER_BEGIN" -e "$HOSTS_MARKER_END" || true)
  [ "$current" = "$(printf "$entries")" ] && return 1
  if grep -qF "$HOSTS_MARKER_BEGIN" /etc/hosts 2>/dev/null; then
    sed -i '' -e "/${HOSTS_MARKER_BEGIN}/,/${HOSTS_MARKER_END}/d" /etc/hosts 2>/dev/null
  fi
  printf "%s\n" "$HOSTS_MARKER_BEGIN" >> /etc/hosts
  printf "$entries" >> /etc/hosts
  printf "%s\n" "$HOSTS_MARKER_END" >> /etc/hosts
  return 0
}

# ===== 通用工具函数 =====

# 按 PID 文件停止残留进程（上次 kill -9 等异常退出留下的守护进程）
kill_from_pidfile() {
  local pidfile="$1" name="$2" pid
  [ -f "$pidfile" ] || return 0
  pid=$(cat "$pidfile" 2>/dev/null || true)
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    warn "发现残留的$name (PID $pid)，先停止"
    kill "$pid" 2>/dev/null || true
    sleep 1
    kill -9 "$pid" 2>/dev/null || true
  fi
  rm -f "$pidfile"
}

# ===== 初始化 =====
# 创建 STATE_DIR、设置权限
init_coexisting() {
  mkdir -p "$STATE_DIR"
  # || true：目录可能属 root（上次 sudo 运行留下），非 root 运行时 chmod 会失败，
  # 不能在这里被 set -e 杀掉，否则看不到后面"需要 root 权限"的友好提示
  chmod 700 "$STATE_DIR" 2>/dev/null || true
}

# ===== 运行锁（mkdir 原子锁，防止多实例并发） =====
acquire_coexisting_lock() {
  mkdir "$LOCK_DIR" 2>/dev/null || {
    local OLD_PID=""
    [ -f "$LOCK_DIR/pid" ] && OLD_PID=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
      err "已有实例在运行 (PID $OLD_PID)。如确认无实例，删除 $LOCK_DIR 后重试。"
      exit 1
    fi
    warn "发现残留锁 (旧 PID ${OLD_PID:-未知} 已退出)，抢占之"
    rm -rf "$LOCK_DIR" 2>/dev/null
    mkdir "$LOCK_DIR" 2>/dev/null || { err "无法创建锁 $LOCK_DIR"; exit 1; }
  }
  echo $$ > "$LOCK_DIR/pid"
  ok "运行锁已获取 (PID $$)"
}

# 释放运行锁
release_coexisting_lock() {
  rm -rf "$LOCK_DIR" 2>/dev/null || true
}

# ===== 步骤 0: 清理上次残留状态（幂等） =====
# 清理残留守护进程 + /etc/hosts + 保护路由
coexisting_step0_cleanup() {
  kill_from_pidfile "$ROUTE_GUARD_PID_FILE" "路由守护进程"
  kill_from_pidfile "$DNS_GUARD_PID_FILE" "DNS 守护进程"
  clean_hosts
  delete_protected_routes
}

# ===== 守护进程管理 =====

# 启动路由守护进程（修复保护路由冲突）
start_route_guard() {
  (
    while true; do
      fix_protected_routes_once
      sleep 5
    done
  ) >> "$STATE_DIR/route_guard.log" 2>&1 &
  local rg_pid=$!
  echo "$rg_pid" > "$ROUTE_GUARD_PID_FILE"
  ok "路由守护进程已启动 (PID $rg_pid)，每 5 秒检查保护路由"
}

# 启动 DNS 守护进程（GP 内部域名解析）
start_dns_guard() {
  # 先立即解析一次
  update_hosts && ok "/etc/hosts 已更新 GP 内部域名" || warn "GP 接口未就绪，等待 GP 连接后守护进程会自动解析"
  # 刷新 DNS 缓存
  dscacheutil -flushcache 2>/dev/null; killall -HUP mDNSResponder 2>/dev/null || true
  # 守护进程：每 30 秒重新解析一次（IP 可能会变）
  (
    while true; do
      sleep 30
      if update_hosts 2>/dev/null; then
        dscacheutil -flushcache 2>/dev/null; killall -HUP mDNSResponder 2>/dev/null || true
        echo "[$(date +%H:%M:%S)] 🔄 已更新 /etc/hosts (GP 内部域名)"
      fi
    done
  ) >> "$STATE_DIR/dns_guard.log" 2>&1 &
  local dg_pid=$!
  echo "$dg_pid" > "$DNS_GUARD_PID_FILE"
  ok "DNS 守护进程已启动 (PID $dg_pid)，每 30 秒重新解析 GP 内部域名"
}

# ===== 清理（通用部分） =====
# 主脚本应在自己的 cleanup() 中调用此函数，完成通用清理
coexisting_cleanup() {
  log "清理 VPN 共存组件..."
  # 停止路由守护进程
  if [ -f "$ROUTE_GUARD_PID_FILE" ]; then
    local rg_pid
    rg_pid=$(cat "$ROUTE_GUARD_PID_FILE" 2>/dev/null || true)
    if [ -n "$rg_pid" ] && kill -0 "$rg_pid" 2>/dev/null; then
      kill "$rg_pid" 2>/dev/null || true
      ok "路由守护进程已停止"
    fi
    rm -f "$ROUTE_GUARD_PID_FILE"
  fi
  # 停止 DNS 守护进程
  if [ -f "$DNS_GUARD_PID_FILE" ]; then
    local dg_pid
    dg_pid=$(cat "$DNS_GUARD_PID_FILE" 2>/dev/null || true)
    if [ -n "$dg_pid" ] && kill -0 "$dg_pid" 2>/dev/null; then
      kill "$dg_pid" 2>/dev/null || true
      ok "DNS 守护进程已停止"
    fi
    rm -f "$DNS_GUARD_PID_FILE"
  fi
  # 清理 /etc/hosts 中的动态条目
  clean_hosts
  # 删除保护路由
  delete_protected_routes
  # 释放运行锁
  release_coexisting_lock
}

# ===== 状态展示 =====
# 显示当前各 VPN 接口探测结果、保护路由列表、域名列表
show_coexisting_status() {
  local aws_if_now gp_if_now tencent_if_now nb_if_now
  aws_if_now=$(detect_aws_vpn_if || true)
  gp_if_now=$(detect_gp_if || true)
  tencent_if_now=$(detect_tencent_vpn_if || true)
  nb_if_now=$(detect_netbird_if || true)
  if [ -n "$nb_if_now" ]; then
    _netbird_refresh_scope_cache || true
  fi

  echo ""
  echo "自动探测的 VPN 接口:"
  echo "  AWS VPN : ${aws_if_now:-（未连接，守护进程会自动探测）}"
  echo "  GP      : ${gp_if_now:-（未连接）}"
  echo "  腾讯云   : ${tencent_if_now:-（未连接）}"
  echo "  NetBird : ${nb_if_now:-（未连接/未安装）}"
  echo ""
  echo "守护的保护路由:"
  local entry key role covered ips ip
  for entry in "${PINNED_PROTECTED_ROUTES[@]}"; do
    IFS=$'\t' read -r key role <<< "$(parse_protected_entry "$entry")"
    covered=""
    if [ -n "$nb_if_now" ]; then
      # 与 guard 同口径：域名先看 netbird 域名清单，再看解析 IP 是否落在范围网段
      ips=$(resolve_entry_ips "$key")
      if [ -n "$ips" ]; then
        for ip in $ips; do
          if [ "$(_pinned_target_if "$key" "$role" "$ip" "$nb_if_now" || true)" = "$nb_if_now" ]; then
            covered=" ← netbird 接管"
            break
          fi
        done
      elif [ "$(_pinned_target_if "$key" "$role" "" "$nb_if_now" || true)" = "$nb_if_now" ]; then
        covered=" ← netbird 接管"
      fi
    fi
    echo "  - $key -> $role$covered"
  done
  echo ""
  echo "守护的 GP 内部域名:"
  local d
  for d in "${GP_INTERNAL_DOMAINS[@]}"; do
    if [ -n "$nb_if_now" ] && _netbird_domain_in_scope "$d"; then
      echo "  - $d ← netbird 接管"
    else
      echo "  - $d"
    fi
  done
}
