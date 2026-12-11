#!/bin/bash
#
# multiple-vpn-coexisting-without-proxy.sh — 仅做多 VPN 共存管理（无代理模式）
#
# 用法: sudo bash ./multiple-vpn-coexisting-without-proxy.sh
#   启动后按 Ctrl+C 退出，会自动清理保护路由 + /etc/hosts
#
# 说明:
#   - 本脚本【不支持】--proxy-for-aws-vpn 参数（传了会直接报错退出）
#     需要代理 AWS VPN endpoint（家庭网络/GFW 环境）时，请改用:
#       sudo bash ./multiple-vpn-coexisting-brook.sh --proxy-for-aws-vpn
#       sudo bash ./multiple-vpn-coexisting-tailscale.sh --proxy-for-aws-vpn
#   - 只做 VPN 共存管理（与不带参数运行另外两个脚本等价）:
#       - 保护路由修复守护：自动探测各 VPN 接口，用 /32 host 路由覆盖网段冲突
#       - GP 内部域名 DNS 守护：用 GP DNS 解析内部域名并更新 /etc/hosts
#   - 与 brook 版 / tailscale 版互斥（共用保护路由和 /etc/hosts 标记块），
#     启动时检查对方的运行锁，对方在跑则拒绝启动
#
# VPN 共存（本脚本的全部功能）:
#   - 保护路由修复守护：自动探测各 VPN 接口，修复网段冲突
#   - GP 内部域名 DNS 守护：用 GP DNS 解析内部域名并更新 /etc/hosts
#

set -euo pipefail

# 切到脚本所在目录，保证相对路径在任意目录下运行都有效
cd "$(dirname "$0")"

# ===== source 共享库（STATE_DIR 必须在 source 前设置） =====
STATE_DIR="/tmp/aws-vpn-coexisting"
source ./vpn-coexisting-shared.sh

# ===== 其他两个方案的运行锁（互斥检查用，与它们共用保护路由和 /etc/hosts） =====
BROOK_LOCK_DIR="/tmp/aws-vpn-proxy/run.lock"
TAILSCALE_LOCK_DIR="/tmp/aws-vpn-proxy-tailscale/run.lock"

# ===== 参数检查：本脚本不支持 --proxy-for-aws-vpn =====
for arg in "$@"; do
  case "$arg" in
    --proxy-for-aws-vpn|--proxy-for-aws-vpn=*)
      err "本脚本不支持 --proxy-for-aws-vpn（无代理模式，只做 VPN 共存管理）。"
      err "需要代理 AWS VPN endpoint 时请使用:"
      err "  sudo bash ./multiple-vpn-coexisting-brook.sh --proxy-for-aws-vpn"
      err "  sudo bash ./multiple-vpn-coexisting-tailscale.sh --proxy-for-aws-vpn"
      exit 1
      ;;
  esac
done

# ===== 检查 root =====
if [ "$(id -u)" -ne 0 ]; then
  err "需要 root 权限（改路由 / /etc/hosts）。请用: sudo bash $0"
  exit 1
fi

# ===== 初始化 =====
init_coexisting

# ===== 与其他方案互斥（同时跑会互相抢保护路由和 /etc/hosts） =====
check_other_lock() {
  local lock_dir="$1" name="$2"
  [ -d "$lock_dir" ] || return 0
  local p=""
  [ -f "$lock_dir/pid" ] && p=$(cat "$lock_dir/pid" 2>/dev/null || true)
  if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
    err "$name 正在运行 (PID $p)，本脚本与其互斥，请先停止它。"
    exit 1
  fi
  # 对方锁存在但进程已退出（残留锁）：本脚本的锁机制会各自处理自己的残留锁，放行
}
check_other_lock "$BROOK_LOCK_DIR" "multiple-vpn-coexisting-brook.sh (brook 版)"
check_other_lock "$TAILSCALE_LOCK_DIR" "multiple-vpn-coexisting-tailscale.sh (tailscale 版)"
ok "环境检查通过（未检测到其他方案实例）"

# ===== 运行锁 =====
acquire_coexisting_lock

# ===== 清理函数 =====
cleanup() {
  set +e  # 清理必须完整跑完（尤其要释放运行锁），任何单步失败都不中断
  log "开始清理..."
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

# ========================================================================
# VPN 共存：保护路由修复 + GP 内部域名 DNS 守护（本脚本的全部功能）
# ========================================================================

# 启动路由守护进程（修复保护路由冲突）
log "步骤 1: 启动路由守护进程（监控保护路由冲突，自动探测接口）..."
start_route_guard

# 立即尝试修复一次保护路由
log "步骤 2: 立即修复一次保护路由（只输出实际修复的条目）..."
fix_protected_routes_once
log "（无输出 = 路由已正确或接口未就绪；未就绪的条目，守护进程会在 VPN 连上后自动修复）"

# 启动 DNS 守护进程（GP 内部域名解析）
log "步骤 3: 启动 DNS 守护进程（GP 内部域名解析）..."
start_dns_guard

# ===== 状态展示 =====
echo ""
echo -e "${GREEN}========================================${NC}"
echo -e "${GREEN}  VPN 共存管理已就绪！（无代理模式）${NC}"
echo -e "${GREEN}========================================${NC}"
echo ""
echo "本脚本只做多 VPN 共存管理（保护路由修复 + GP DNS 守护），不支持 --proxy-for-aws-vpn。"
echo "如需代理 AWS VPN endpoint（家庭网络/GFW 环境），请使用:"
echo "  sudo bash ./multiple-vpn-coexisting-brook.sh --proxy-for-aws-vpn"
echo "  或"
echo "  sudo bash ./multiple-vpn-coexisting-tailscale.sh --proxy-for-aws-vpn"
echo ""

show_coexisting_status

RG_PID=$(cat "$ROUTE_GUARD_PID_FILE" 2>/dev/null || echo ?)
DG_PID=$(cat "$DNS_GUARD_PID_FILE" 2>/dev/null || echo ?)
echo ""
echo "路由守护 PID: $RG_PID (日志: $STATE_DIR/route_guard.log)"
echo "DNS 守护 PID: $DG_PID (日志: $STATE_DIR/dns_guard.log)"
echo "按 Ctrl+C 退出，会自动清理保护路由 + /etc/hosts。"
echo ""

# 持续运行
log "运行中... (Ctrl+C 退出)"
while true; do sleep 86400; done
