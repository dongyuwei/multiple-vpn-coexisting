#!/bin/bash
#
# multiple-vpn-coexisting-brook.sh — 一键启动 sing-box 精准代理 AWS Client VPN endpoint
#
# 用法: sudo bash ./multiple-vpn-coexisting-brook.sh [--proxy-for-aws-vpn]
#   启动后按 Ctrl+C 退出，会自动清理路由
#
# 参数:
#   --proxy-for-aws-vpn    启用代理模式（家庭网络需要，公司网络不需要）
#                           默认 false：只做 VPN 共存管理（保护路由修复 + GP DNS 守护）
#
# 原理 (代理模式):
#   1. 通过 brook(socks5 1080) 解析 AWS VPN endpoint 当前 IP
#   2. 动态生成 sing-box 配置（把 IP 写入 ip_cidr 规则，确保 IP 直连也走代理）
#   3. 启动 sing-box TUN(utun101, auto_route=false)
#   4. 把 endpoint IP 的主机路由指向 utun101（精准导流，不影响其他流量）
#   5. 后台监控并修复保护路由（覆盖 GP/其他 VPN 的网段冲突）
#   6. 退出时(trap)自动删除路由 + 停止 sing-box
#
# VPN 共存（始终运行，与代理模式无关）:
#   - 保护路由修复守护：自动探测各 VPN 接口，修复网段冲突
#   - GP 内部域名 DNS 守护：用 GP DNS 解析内部域名并更新 /etc/hosts
#

set -euo pipefail

# 切到脚本所在目录，保证 ./sing-box、./sing-box-aws-vpn.json 等相对路径在任意目录下运行都有效
cd "$(dirname "$0")"

# ===== 代理方案配置 =====
SING_BOX="./sing-box"
CONFIG="./sing-box-aws-vpn.json"
TUN_IF="utun101"
BROOK_SOCKS="socks5h://127.0.0.1:1080"
# VPN_BASE（AWS VPN endpoint）在 config.sh（共享库 source 时自动加载，已 gitignore）

# ===== source 共享库（STATE_DIR 必须在 source 前设置） =====
STATE_DIR="/tmp/aws-vpn-proxy"
source ./vpn-coexisting-shared.sh

# ===== 代理方案 state 文件 =====
RESOLVED_IPS_FILE="$STATE_DIR/resolved_ips"
SINGBOX_PID_FILE="$STATE_DIR/singbox.pid"

# ===== 解析参数 =====
parse_coexisting_args "$@"

# ===== 检查 root =====
if [ "$(id -u)" -ne 0 ]; then
  err "需要 root 权限（建 TUN 接口）。请用: sudo bash $0"
  exit 1
fi

# ===== 初始化 =====
init_coexisting

# ===== 依赖检查 =====
if $PROXY_FOR_AWS_VPN; then
  [ -x "$SING_BOX" ] || { err "找不到 sing-box: $SING_BOX"; exit 1; }
  [ -f "$CONFIG" ] || { err "找不到配置: $CONFIG"; exit 1; }
  # 检查 brook 是否在监听 1080
  if ! nc -z -w 2 127.0.0.1 1080 2>/dev/null; then
    err "brook socks5 端口 1080 未监听。请先启动 Brook。"
    exit 1
  fi
  ok "依赖检查通过 (sing-box + brook)"
fi

# ===== 运行锁 =====
acquire_coexisting_lock

# ===== 清理函数 =====
cleanup() {
  set +e  # 清理必须完整跑完（尤其要释放运行锁），任何单步失败都不中断
  log "开始清理..."

  # ---- 代理特定清理 ----
  # 删除 endpoint 路由
  if [ -f "$RESOLVED_IPS_FILE" ]; then
    while IFS= read -r ip; do
      [ -z "$ip" ] && continue
      if route -n get "$ip" 2>/dev/null | grep -q "$TUN_IF"; then
        route -n delete -host "$ip" 2>/dev/null && ok "已删除路由 $ip -> $TUN_IF" || warn "删除路由 $ip 失败"
      fi
    done < "$RESOLVED_IPS_FILE"
    rm -f "$RESOLVED_IPS_FILE"
  fi

  # 停止 sing-box
  if [ -f "$SINGBOX_PID_FILE" ]; then
    SB_PID=$(cat "$SINGBOX_PID_FILE" 2>/dev/null || true)
    if [ -n "$SB_PID" ] && kill -0 "$SB_PID" 2>/dev/null; then
      log "停止 sing-box (PID $SB_PID)..."
      kill "$SB_PID" 2>/dev/null || true
      sleep 1
      kill -9 "$SB_PID" 2>/dev/null || true
      ok "sing-box 已停止"
    fi
    rm -f "$SINGBOX_PID_FILE"
  fi

  # 清理指向 utun101 的残留路由
  netstat -rn -f inet 2>/dev/null | awk -v tun="$TUN_IF" 'NR>2 && $1 !~ /^(default|default-link)/ && $4==tun {print $1}' | while read -r dest; do
    case "$dest" in
      */*) ;;
      *) route -n delete -host "$dest" 2>/dev/null && ok "清理残留路由 $dest" || true ;;
    esac
  done

  # ---- 通用清理 ----
  coexisting_cleanup

  ok "清理完成。再见 👋"
}
# EXIT 统一做清理；INT/TERM 只负责退出（exit 会触发 EXIT trap），避免 cleanup 跑两遍
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ===== 步骤 0: 清理上次残留状态（幂等） =====
log "步骤 0: 清理上次残留状态..."
# 通用清理：残留守护进程 + /etc/hosts + 保护路由
coexisting_step0_cleanup

# 代理特定步骤 0
OLD_SB=$(pgrep -f "sing-box run -c $CONFIG" 2>/dev/null || true)
if [ -n "$OLD_SB" ]; then
  warn "发现旧的 sing-box 进程 (PID $OLD_SB)，先停止"
  kill "$OLD_SB" 2>/dev/null || true
  sleep 1
  kill -9 "$OLD_SB" 2>/dev/null || true
fi
log "清理指向 $TUN_IF 的旧路由..."
netstat -rn -f inet 2>/dev/null | awk -v tun="$TUN_IF" 'NR>2 && $1 !~ /^(default|default-link)/ && $4==tun {print $1}' | while read -r dest; do
  case "$dest" in
    */*) ;;
    *) route -n delete -host "$dest" 2>/dev/null && ok "删除旧路由 $dest" || true ;;
  esac
done
: > "$RESOLVED_IPS_FILE"

# ========================================================================
# 代理模式：brook + sing-box
# ========================================================================
if $PROXY_FOR_AWS_VPN; then

  # ===== 步骤 1: 解析 AWS endpoint IP（经 brook 远程解析） =====
  log "步骤 1: 通过 brook 解析 AWS VPN endpoint IP..."
  IPS=""
  for i in $(seq 1 10); do
    PREFIX=$(head -c 5 /dev/urandom | xxd -p 2>/dev/null)
    HOST="${PREFIX}.${VPN_BASE}"
    IP=$(curl -s --max-time 6 -x "$BROOK_SOCKS" "https://dns.google/resolve?name=${HOST}&type=A" \
      | python3 -c "import sys,json;d=json.load(sys.stdin);print((d.get('Answer') or [{}])[0].get('data',''))" 2>/dev/null || true)
    if [ -n "$IP" ]; then
      IPS="$IPS $IP"
      echo "$IP" >> "$RESOLVED_IPS_FILE"
    fi
    UNIQUE_COUNT=$(echo "$IPS" | tr ' ' '\n' | sort -u | wc -l | tr -d ' ')
    [ "$UNIQUE_COUNT" -ge 3 ] && break
  done

  UNIQUE_IPS=$(echo "$IPS" | tr ' ' '\n' | sort -u | grep -v '^$')
  IP_COUNT=$(echo "$UNIQUE_IPS" | wc -l | tr -d ' ')

  if [ "$IP_COUNT" -eq 0 ]; then
    err "无法解析 endpoint IP。请检查 brook(1080) 是否正常。"
    exit 1
  fi

  ok "解析到 $IP_COUNT 个 endpoint IP:"
  for ip in $UNIQUE_IPS; do echo "   - $ip"; done

  # ===== 步骤 2: 动态生成 sing-box 配置（写入 ip_cidr 规则） =====
  log "步骤 2: 动态生成 sing-box 配置（写入 endpoint IP 到 ip_cidr 规则）..."
  # 构建 ip_cidr 数组（每个 IP 加 /32）
  IP_CIDR_JSON=""
  for ip in $UNIQUE_IPS; do
    if [ -n "$IP_CIDR_JSON" ]; then
      IP_CIDR_JSON="$IP_CIDR_JSON,"
    fi
    IP_CIDR_JSON="$IP_CIDR_JSON\"${ip}/32\""
  done

  # 备份原始配置（仅首次创建 .orig，保留一份未被脚本修改过的"黄金母版"）
  # 之后每次都用原子写（temp + os.replace），保证配置文件永远不会被写坏到一半
  CONFIG_ORIG="${CONFIG}.orig"
  if [ ! -f "$CONFIG_ORIG" ]; then
    cp "$CONFIG" "$CONFIG_ORIG" && ok "已备份原始配置到 $CONFIG_ORIG"
  fi

  # 记住当前配置文件的权限，写完后恢复（见 PYEOF 下方的说明）
  CONFIG_MODE=$(stat -f '%Lp' "$CONFIG" 2>/dev/null || echo 644)

  # 用 python3 动态更新配置文件的 ip_cidr 规则
  # 注意：变量通过环境变量传入，避免 shell 变量展开时的引号冲突
  # 原子写：先写到同目录临时文件，再 os.replace 原子替换（同文件系统保证原子性）
  CONFIG_PATH="$CONFIG" IP_CIDR_LIST="$IP_CIDR_JSON" python3 <<'PYEOF'
import json, os, tempfile
config_path = os.environ['CONFIG_PATH']
ip_cidr_str = os.environ['IP_CIDR_LIST']
ip_cidr_list = [s.strip().strip('"') for s in ip_cidr_str.split(',') if s.strip()]

with open(config_path, 'r') as f:
    config = json.load(f)

# 结构校验：缺失关键字段就报错，避免写出无效配置
assert isinstance(config, dict), "配置根不是 object"
assert "route" in config and isinstance(config["route"], dict), "缺少 route 节点"
assert "rules" in config["route"] and isinstance(config["route"]["rules"], list), "缺少 route.rules 数组"

ip_cidr_rule = {"ip_cidr": ip_cidr_list, "outbound": "brook-proxy"}
rules = config["route"]["rules"]
updated = False
for i, rule in enumerate(rules):
    if isinstance(rule, dict) and "ip_cidr" in rule:
        rules[i] = ip_cidr_rule
        updated = True
        break
if not updated:
    rules.append(ip_cidr_rule)

# 原子写：同目录临时文件 → os.replace
dirname = os.path.dirname(os.path.abspath(config_path))
fd, tmp = tempfile.mkstemp(dir=dirname, prefix=".sing-box-")
try:
    with os.fdopen(fd, 'w') as f:
        json.dump(config, f, indent=2)
    os.replace(tmp, config_path)
except Exception:
    try: os.unlink(tmp)
    except OSError: pass
    raise
print("  ip_cidr 规则已更新:", ip_cidr_list)
PYEOF

  # 脚本以 sudo 运行，mkstemp 写出的配置文件属 root 且权限 600，真实用户会读不了
  # （git diff 都报 Permission denied）。把所有权还给真实用户、权限恢复原样。
  # .orig 首次 cp 时也是 root 创建的，一并处理。
  if [ -n "${SUDO_USER:-}" ]; then
    chown "$SUDO_USER:staff" "$CONFIG" "$CONFIG_ORIG" 2>/dev/null || true
  fi
  chmod "$CONFIG_MODE" "$CONFIG" 2>/dev/null || true

  # 校验配置；失败则从 .orig 恢复，保证下次启动有个干净基线
  if ! "$SING_BOX" check -c "$CONFIG" 2>/dev/null; then
    err "配置校验失败"
    if [ -f "$CONFIG_ORIG" ]; then
      cp "$CONFIG_ORIG" "$CONFIG" && warn "已从 $CONFIG_ORIG 恢复原始配置"
    fi
    exit 1
  fi
  ok "配置校验通过"

  # ===== 步骤 3: 启动 sing-box =====
  log "步骤 3: 启动 sing-box (TUN $TUN_IF)..."
  SB_LOG="$STATE_DIR/singbox.log"
  : > "$SB_LOG"
  # 直接重定向到日志文件：不要用 "... | tee"，否则 $! 拿到的是 tee 的 PID，
  # 会导致 cleanup 杀错进程、sing-box 变孤儿继续持有 utun101
  "$SING_BOX" run -c "$CONFIG" >"$SB_LOG" 2>&1 &
  SB_PID=$!
  echo "$SB_PID" > "$SINGBOX_PID_FILE"

  sleep 2
  if ! ifconfig "$TUN_IF" >/dev/null 2>&1; then
    err "sing-box 启动后 $TUN_IF 接口未出现。日志:"
    tail -20 "$SB_LOG"
    exit 1
  fi
  ok "sing-box 已启动 (PID $SB_PID)，TUN 接口 $TUN_IF 就绪"

  # ===== 步骤 4: 添加 endpoint 主机路由 =====
  log "步骤 4: 添加 endpoint 主机路由 -> $TUN_IF..."
  for ip in $UNIQUE_IPS; do
    if route -n get "$ip" 2>/dev/null | grep -q "$TUN_IF"; then
      warn "$ip 已在 $TUN_IF 上，跳过"
    else
      route -n add -host "$ip" -interface "$TUN_IF" 2>/dev/null && ok "路由: $ip -> $TUN_IF" || warn "添加路由 $ip 失败"
    fi
  done

  # ===== 步骤 5: 验证 endpoint 连通性 =====
  log "步骤 5: 验证 endpoint 连通性..."
  sleep 1
  for ip in $UNIQUE_IPS; do
    if nc -z -w 4 "$ip" 443 2>/dev/null; then
      ok "  $ip:443 TCP 可达 ✅"
    else
      warn "  $ip:443 TCP 不可达（UDP 可能仍通）"
    fi
  done

fi  # ---- 结束代理模式 ----

# ========================================================================
# VPN 共存：保护路由修复 + GP 内部域名 DNS 守护（始终运行）
# ========================================================================

# 启动路由守护进程（修复保护路由冲突）
log "步骤 6: 启动路由守护进程（监控保护路由冲突，自动探测接口）..."
start_route_guard

# 立即尝试修复一次保护路由
log "步骤 7: 立即修复一次保护路由（只输出实际修复的条目）..."
fix_protected_routes_once
log "（无输出 = 路由已正确或接口未就绪；未就绪的条目，守护进程会在 VPN 连上后自动修复）"

# 启动 DNS 守护进程（GP 内部域名解析）
log "步骤 8: 启动 DNS 守护进程（GP 内部域名解析）..."
start_dns_guard

# ===== 状态展示 =====
echo ""
if $PROXY_FOR_AWS_VPN; then
  echo -e "${GREEN}========================================${NC}"
  echo -e "${GREEN}  AWS VPN 代理已就绪！(sing-box 方案)${NC}"
  echo -e "${GREEN}========================================${NC}"
else
  echo -e "${GREEN}========================================${NC}"
  echo -e "${GREEN}  VPN 共存管理已就绪！${NC}"
  echo -e "${GREEN}========================================${NC}"
  echo ""
  echo -e "  代理模式: ${YELLOW}关闭${NC}（公司网络，无需代理 AWS VPN）"
  echo -e "  如需启用代理: sudo bash $0 --proxy-for-aws-vpn"
fi

echo ""
if $PROXY_FOR_AWS_VPN; then
  echo "现在请打开 AWS VPN Client 连接。"
  echo ""
fi

show_coexisting_status

if $PROXY_FOR_AWS_VPN; then
  echo ""
  echo "代理端点 IP:"
  for ip in $UNIQUE_IPS; do echo "  - $ip"; done
  echo ""
  echo "sing-box PID: $SB_PID (日志: $SB_LOG)"
fi
RG_PID=$(cat "$ROUTE_GUARD_PID_FILE" 2>/dev/null || echo ?)
DG_PID=$(cat "$DNS_GUARD_PID_FILE" 2>/dev/null || echo ?)
echo "路由守护 PID: $RG_PID (日志: $STATE_DIR/route_guard.log)"
echo "DNS 守护 PID: $DG_PID (日志: $STATE_DIR/dns_guard.log)"
echo "按 Ctrl+C 退出，会自动清理路由 + /etc/hosts + 停止 sing-box。"
echo ""

# 持续运行
log "运行中... (Ctrl+C 退出)"
if $PROXY_FOR_AWS_VPN; then
  wait "$SB_PID" 2>/dev/null || true
else
  while true; do sleep 86400; done
fi
