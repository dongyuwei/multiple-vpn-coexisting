#!/bin/bash
#
# multiple-vpn-coexisting-tailscale.sh — 用 Tailscale subnet routes 精准代理 AWS Client VPN endpoint
#   （multiple-vpn-coexisting-brook.sh 的 Tailscale 版：去掉 brook + sing-box 依赖）
#
# 用法: sudo bash ./multiple-vpn-coexisting-tailscale.sh [--proxy-for-aws-vpn]
#   启动后按 Ctrl+C 退出，会自动清理（含撤掉服务器端本次添加的 advertised routes）
#
# 参数:
#   --proxy-for-aws-vpn    启用代理模式（家庭网络需要，公司网络不需要）
#                           默认 false：只做 VPN 共存管理（保护路由修复 + GP DNS 守护）
#
# 原理 (Option A: subnet routes):
#   1. ssh 到新加坡节点远程解析 AWS VPN endpoint 当前 IP（避免本地 DNS 污染）
#   2. 把这些 IP 的 /32 合并进新加坡节点的 tailscale advertise-routes
#      （该节点已是 exit node，ip_forward/NAT 已就绪；只追加精准路由，不动其他配置）
#   3. 路由在 admin 后台批准后，本机 tailscale (accept-routes) 自动安装
#      /32 路由 -> tailscale 的 utun。本机【不启用 exit node】，所以只有
#      endpoint 流量走新加坡，GP / 腾讯云 / 默认流量完全不受影响
#   4. 后台守护：修复保护路由冲突 + GP 内部域名 DNS（与 brook 版相同）
#   5. 退出时(trap)自动撤掉本次添加的 /32 + 清理保护路由 + /etc/hosts
#
# 前置条件 (仅代理模式需要):
#   - 本机 tailscale 已登录 (BackendState=Running)，且当前没有启用 exit node
#   - 当前用户可【免密】ssh 到新加坡节点（BatchMode 不会提示输密码）；
#     SG_SSH 建议直接用 tailscale IP (100.x.x.x)，这样 GP/腾讯 VPN 抢了
#     公网路由时，ssh 依然走 tailnet 可达。注意不要用 MagicDNS 名
#     (xxx.ts.net)：本机已关闭 "Use Tailscale DNS settings"（见 README，
#     防止 MagicDNS 抢系统 DNS 导致 RDS SERVFAIL），MagicDNS 名解析不了
#   - 新增的 advertised routes 需要在 admin 后台批准一次：
#       https://login.tailscale.com/admin/machines → 找到 SG 节点 → Edit route settings
#     （或在 ACL 里配 autoApprover 自动批准，免每次手动）
#   - endpoint IP 会变：重跑本脚本即可自动更新服务器端路由
#
# 常见问题:
#   - Tailscale utun MTU 1280，AWS VPN 走它属于套娃封装；若 VPN 连上后卡顿，
#     可在 AWS OpenVPN 配置里加 mssfix（或换 TCP 443 的 profile）
#   - 本脚本与 multiple-vpn-coexisting-brook.sh (brook 版) 互斥，不能同时跑（脚本会检查）
#

set -euo pipefail

# 切到脚本所在目录，保证相对路径在任意目录下运行都有效
cd "$(dirname "$0")"

# ===== 代理方案配置 =====
# VPN_BASE（AWS endpoint）和 SG_SSH（SG 节点 ssh 目标）在 config.sh
# （共享库 source 时自动加载，已 gitignore；可用环境变量覆盖）

# 退出时是否撤掉服务器上本次添加的 /32 路由（1=撤掉, 0=保留；保留时下次启动会先撤旧再加新）
CLEANUP_SERVER_ROUTES="${CLEANUP_SERVER_ROUTES:-1}"

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=accept-new)

# ===== source 共享库（STATE_DIR 必须在 source 前设置） =====
STATE_DIR="/tmp/aws-vpn-proxy-tailscale"
source ./vpn-coexisting-shared.sh

# ===== 代理方案 state 文件 =====
ADVERTISED_FILE="$STATE_DIR/advertised_routes"   # 本次添加到服务器的 /32 列表（空格分隔）

# brook 版的运行锁（互斥检查用）
BROOK_LOCK_DIR="/tmp/aws-vpn-proxy/run.lock"

# ===== 解析参数 =====
parse_coexisting_args "$@"

# ===== 检查 root =====
if [ "$(id -u)" -ne 0 ]; then
  err "需要 root 权限（改路由 / /etc/hosts）。请用: sudo bash $0"
  exit 1
fi

# ===== 初始化 =====
init_coexisting

# ===== ssh 包装：以真实用户身份 ssh（复用其 ~/.ssh/config、私钥与 agent）=====
# 脚本以 sudo 运行，直接 ssh 会用 root 的 /var/root/.ssh，用户的免密配置全落空
REAL_USER="${SUDO_USER:-}"
REAL_HOME=""
[ -n "$REAL_USER" ] && REAL_HOME=$(eval echo "~${REAL_USER}")

sg_ssh() {
  if [ -n "$REAL_USER" ]; then
    sudo -u "$REAL_USER" env HOME="$REAL_HOME" ${SSH_AUTH_SOCK:+SSH_AUTH_SOCK="$SSH_AUTH_SOCK"} \
      ssh "${SSH_OPTS[@]}" "$SG_SSH" "$@"
  else
    ssh "${SSH_OPTS[@]}" "$SG_SSH" "$@"
  fi
}

# 设置服务器端 advertised routes（完整列表，调用方负责合并）
# 优先 tailscale set（只改这一项）；老版本没有 set 则退回 tailscale up
# （现代 tailscale up 只应用显式给出的 flag，不会影响 exit-node 等其他配置）
sg_set_routes() {
  local routes_csv="$1"
  if [ -n "$routes_csv" ]; then
    sg_ssh "tailscale set --advertise-routes='${routes_csv}'" >/dev/null 2>&1 && return 0
  fi
  sg_ssh "tailscale up --advertise-routes='${routes_csv}'" >/dev/null 2>&1
}

# Tailscale 接口：找 inet 地址落在 CGNAT 段 100.64.0.0/10 (100.64.x~100.127.x) 的 utun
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

# 从服务器撤掉 ADVERTISED_FILE 里记录的 /32（步骤 0 清残留 + cleanup 共用）
# 只撤"本脚本上次加的"，服务器上原有的其他 advertised routes（含 exit node）一律保留。
# 全程 1 次 ssh：读 prefs → 算差集 → 写回，都在远端一个会话里完成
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
  # 服务器无 python3 的兜底：prefs 里只有 AdvertiseRoutes 是 CIDR 列表，直接粗暴提取
  CUR=$(tailscale debug prefs 2>/dev/null | grep -oE '"[0-9a-fA-F:.]+/[0-9]{1,3}"' | tr -d '"' | tr '\n' ' ')
fi
KEPT=""
for r in $CUR; do
  case "$OURS" in
    *" $r "*) ;;                    # 本次脚本加的，撤掉
    *) KEPT="$KEPT,$r" ;;           # 其余一律保留
  esac
done
KEPT="${KEPT#,}"
if [ -n "$KEPT" ]; then
  tailscale set --advertise-routes="$KEPT" 2>/dev/null && exit 0
fi
tailscale up --advertise-routes="$KEPT"
REMOTE_EOF
  then
    ok "已撤掉服务器路由: $ours"
  else
    warn "撤掉服务器路由失败，请手动: ssh $SG_SSH 'tailscale up --advertise-routes=<去掉 $ours 后的列表>'"
    return 1
  fi
}

# ===== 依赖检查 =====
if $PROXY_FOR_AWS_VPN; then
  # tailscale CLI（GUI 版可能不在 root 的 PATH 里，找一下 App 里的）
  TS_BIN=$(command -v tailscale 2>/dev/null || true)
  if [ -z "$TS_BIN" ] && [ -x "/Applications/Tailscale.app/Contents/MacOS/Tailscale" ]; then
    TS_BIN="/Applications/Tailscale.app/Contents/MacOS/Tailscale"
  fi
  [ -n "$TS_BIN" ] || { err "找不到 tailscale CLI（brew 版或 /Applications/Tailscale.app）"; exit 1; }
  command -v python3 >/dev/null 2>&1 || { err "找不到 python3（解析 tailscale JSON 需要）"; exit 1; }

  # tailscale 已登录
  BS=$("$TS_BIN" status --json 2>/dev/null | python3 -c 'import sys,json;print(json.load(sys.stdin).get("BackendState",""))' 2>/dev/null || true)
  [ "$BS" = "Running" ] || { err "tailscale 未连接 (BackendState=${BS:-未知})。请先登录 tailscale。"; exit 1; }
  ok "tailscale 状态: Running"

  # 本机 prefs：确保 accept-routes 开启；若启用了 exit node 则警告（会让所有流量走 SG，与其他 VPN 冲突）
  TS_PREFS=$("$TS_BIN" debug prefs 2>/dev/null || true)
  if [ -n "$TS_PREFS" ]; then
    ROUTE_ALL=$(printf '%s' "$TS_PREFS" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("RouteAll", False))' 2>/dev/null || echo unknown)
    EXIT_NODE=$(printf '%s' "$TS_PREFS" | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d.get("ExitNodeID") or d.get("ExitNodeIP") or "")' 2>/dev/null || true)
    if [ -n "$EXIT_NODE" ]; then
      warn "本机当前启用了 exit node，所有流量都会走它，与 GP/腾讯 VPN 冲突！"
      warn "建议执行: $TS_BIN set --exit-node= （本方案只需要 subnet routes）"
    fi
    if [ "$ROUTE_ALL" != "True" ]; then
      log "开启 accept-routes (接受 subnet routes)..."
      "$TS_BIN" set --accept-routes=true && ok "accept-routes 已开启" || warn "开启失败，请手动: $TS_BIN set --accept-routes=true"
    fi
  fi

  # ssh 免密连通性（BatchMode 失败即返回，不会卡在密码提示）
  if ! sg_ssh true 2>/dev/null; then
    err "无法免密 ssh 到新加坡节点: $SG_SSH
  请确认:
  1. SG_SSH 配置正确（当前: $SG_SSH；可改 config.sh 或用 SG_SSH=user@100.x.x.x 覆盖）
  2. 用户 ${REAL_USER:-root} 已配置对该节点的免密登录（ssh key）
  3. 建议用 tailscale IP（不要用 MagicDNS 名——本机 Tailscale DNS 已关，解析不了）"
    exit 1
  fi
  ok "ssh $SG_SSH 可达"
fi

# ===== 与 brook 版互斥（同时跑会互相抢保护路由和 /etc/hosts） =====
if [ -f "$BROOK_LOCK_DIR/pid" ]; then
  BP=$(cat "$BROOK_LOCK_DIR/pid" 2>/dev/null || true)
  if [ -n "$BP" ] && kill -0 "$BP" 2>/dev/null; then
    err "multiple-vpn-coexisting-brook.sh (brook 版) 正在运行 (PID $BP)，请先停止它（两个方案互斥）。"
    exit 1
  fi
fi
ok "环境检查通过"

# ===== 运行锁 =====
acquire_coexisting_lock

# ===== 清理函数 =====
cleanup() {
  set +e  # 清理必须完整跑完（尤其要释放运行锁），任何单步失败都不中断
  log "开始清理..."

  # ---- 代理特定清理 ----
  # 撤掉服务器端本次添加的 advertised routes（tailscaled 会自动移除本机对应 OS 路由）
  if [ "$CLEANUP_SERVER_ROUTES" = "1" ]; then
    withdraw_server_routes || true
  else
    log "CLEANUP_SERVER_ROUTES=0，保留服务器端路由"
  fi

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
# 代理特定：上次异常退出（kill -9 等）可能没来得及撤服务器路由，先撤旧再加新
withdraw_server_routes || warn "清理服务器残留路由失败（可能 ssh 不通），继续..."

# ========================================================================
# 代理模式：Tailscale subnet routes
# ========================================================================
if $PROXY_FOR_AWS_VPN; then

  # ===== 步骤 1: 在新加坡节点远程解析 endpoint IP（一次 ssh 批量解析） =====
  # AWS clientvpn endpoint 支持通配符前缀解析，用随机前缀绕过缓存、收集多个 IP。
  # 本地生成 10 个随机域名，一次 ssh 全带过去，远程循环解析（dig，无 dig 用
  # dns.google DoH 兜底），凑够 3 个不同 IP 提前结束——全程只有 1 次 ssh 登录。
  log "步骤 1: 通过 ssh 在新加坡节点远程解析 endpoint IP（单次连接批量解析）..."
  HOSTS=""
  for i in $(seq 1 10); do
    PREFIX=$(head -c 5 /dev/urandom | xxd -p 2>/dev/null)
    HOSTS="$HOSTS ${PREFIX}.${VPN_BASE}"
  done

  # 注意：heredoc 不能放在 $( ) 里（macOS bash 3.2 会扫描 heredoc 内容里的括号，
  # case 的 *) 会被误认为 $( ) 结束），所以输出重定向到临时文件再读
  RESOLVED_FILE="$STATE_DIR/resolved_ips"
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
      *" $IP "*) ;;                  # 已收集过，跳过
      *) IPS="$IPS $IP" ;;
    esac
    [ "$(echo $IPS | wc -w)" -ge 3 ] && break
  fi
done
# || true：一个都没解析到时 grep 返回 1，不能让远端非零退出（否则本地误判为 ssh 失败）
echo $IPS | tr ' ' '\n' | grep -v '^$' || true
REMOTE_EOF
  then
    err "ssh 到新加坡节点失败（$SG_SSH）。请检查免密登录 / tailscale 连通性。"
    exit 1
  fi

  UNIQUE_IPS=$(sort -u "$RESOLVED_FILE" | grep -v '^$' || true)
  IP_COUNT=$(echo "$UNIQUE_IPS" | wc -l | tr -d ' ')

  if [ "$IP_COUNT" -eq 0 ]; then
    err "无法在新加坡节点解析 endpoint IP。请检查该节点的 DNS/外网。"
    exit 1
  fi

  ok "解析到 $IP_COUNT 个 endpoint IP:"
  for ip in $UNIQUE_IPS; do echo "   - $ip"; done

  # 本次要 advertise 的 /32 列表（空格分隔）
  NEED_ROUTES=$(for ip in $UNIQUE_IPS; do printf '%s/32 ' "$ip"; done | sed 's/ $//')

  # ===== 步骤 2: 更新新加坡节点 advertise-routes（合并，不动已有路由） =====
  log "步骤 2: 更新新加坡节点 advertise-routes..."
  SG_PREFS=$(sg_ssh 'tailscale debug prefs' 2>/dev/null || true)
  if [ -z "$SG_PREFS" ]; then
    err "读取服务器 tailscale prefs 失败（服务器上 tailscale 正常吗？）。已中止，未改动任何路由。"
    exit 1
  fi
  CUR_ROUTES=$(printf '%s' "$SG_PREFS" | python3 -c 'import sys,json;print(",".join(json.load(sys.stdin).get("AdvertiseRoutes") or []))' 2>/dev/null || true)
  PREV_ROUTES=""
  [ -f "$ADVERTISED_FILE" ] && PREV_ROUTES=$(cat "$ADVERTISED_FILE" 2>/dev/null || true)

  # 合并：服务器当前列表 - 本脚本上次加的 + 本次新解析的（保留既有顺序，避免误删别人/其他用途的路由）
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
    err "更新服务器 advertise-routes 失败（ssh/tailscale 问题）。已中止。"
    exit 1
  fi
  echo "$NEED_ROUTES" > "$ADVERTISED_FILE"
  ok "服务器 advertised routes 已更新: ${MERGED:-（空）}"

  # ===== 步骤 3: 等待路由在本机生效 =====
  log "步骤 3: 等待路由在本机生效（最长 90 秒）..."
  log "  若一直卡住：请到 admin 后台批准新加坡节点的新 /32 路由:"
  log "  https://login.tailscale.com/admin/machines → 节点 → Edit route settings"
  TS_IF=""
  DEADLINE=$((SECONDS + 90))
  while [ $SECONDS -lt $DEADLINE ]; do
    # 控制平面视角：任一 peer 的 PrimaryRoutes（=已批准生效的路由）是否已覆盖本次全部 /32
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
      # 系统视角：OS 路由表确实已指向 tailscale 的 utun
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
    err "路由未生效。请检查:
  1. admin 后台是否批准了新加坡节点的 /32 路由（见上面链接；配 autoApprover 可免手动）
  2. 本机 accept-routes 是否开启（脚本已尝试自动开启: $TS_BIN set --accept-routes=true）
  3. $TS_BIN status --json 中新加坡节点的 PrimaryRoutes 是否包含本次 /32"
    exit 1
  fi
  ok "路由已生效: endpoint IP -> $TS_IF (tailscale)"

  # ===== 步骤 4: 验证 endpoint 连通性（优先 UDP 探测 OpenVPN 握手） =====
  # AWS Client VPN 默认走 UDP 443。UDP 无连接，nc -uz 空包探测结果无意义；
  # 正确手法：构造 OpenVPN 首包 P_CONTROL_HARD_RESET_CLIENT_V2 发过去，
  # 服务器存活会回 P_CONTROL_HARD_RESET_SERVER（opcode 8/2）。
  # 注意：若 endpoint 开了 tls-crypt，非法包会被静默丢弃 → 超时，此时探测
  # 无法下结论（不报错，以 VPN Client 实际连接为准）。
  log "步骤 4: 验证 endpoint 连通性（UDP OpenVPN 握手探测，经 tailscale -> 新加坡）..."
  sleep 1
  for ip in $UNIQUE_IPS; do
    UDP_MSG=""
    if UDP_MSG=$(PROBE_IP="$ip" python3 - <<'PYEOF'
import socket, sys, os
ip = os.environ["PROBE_IP"]
# P_CONTROL_HARD_RESET_CLIENT_V2: opcode 7 << 3 | key_id 0 = 0x38
# 结构: opcode(1) + session_id(8) + ack数组长度(1)=0 + packet_id(4)=0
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
            print("HARD_RESET_SERVER 响应")
            sys.exit(0)
        print("非预期 opcode %d" % op)
        sys.exit(1)
    except ConnectionRefusedError:
        refused = True  # ICMP port unreachable：主机到了但 UDP 端口没开
    except (socket.timeout, TimeoutError):
        pass
    except OSError as e:
        print("网络错误: %s" % e)
        sys.exit(4)
    finally:
        s.close()
sys.exit(2 if refused else 3)
PYEOF
); then
      ok "  $ip:443 UDP OpenVPN 可达 ✅ ($UDP_MSG)"
    else
      RC=$?
      case $RC in
        2) warn "  $ip:443 UDP 被明确拒绝（ICMP unreachable）——端口未开放，VPN 可能连不上" ;;
        *) log "  $ip:443 UDP 探测无响应（可能 tls-crypt 静默丢弃，无法确认；以 VPN Client 实际连接为准）" ;;
      esac
      # TCP 兜底参考：仅当 profile 是 TCP 时才有意义
      if nc -z -w 3 "$ip" 443 2>/dev/null; then
        ok "  $ip:443 TCP 可达 ✅"
      fi
    fi
  done

fi  # ---- 结束代理模式 ----

# ========================================================================
# VPN 共存：保护路由修复 + GP 内部域名 DNS 守护（始终运行）
# ========================================================================

# 启动路由守护进程（修复保护路由冲突）
log "步骤 5: 启动路由守护进程（监控保护路由冲突，自动探测接口）..."
start_route_guard

# 立即尝试修复一次保护路由
log "步骤 6: 立即修复一次保护路由（只输出实际修复的条目）..."
fix_protected_routes_once
log "（无输出 = 路由已正确或接口未就绪；未就绪的条目，守护进程会在 VPN 连上后自动修复）"

# 启动 DNS 守护进程（GP 内部域名解析）
log "步骤 7: 启动 DNS 守护进程（GP 内部域名解析）..."
start_dns_guard

# ===== 状态展示 =====
echo ""
if $PROXY_FOR_AWS_VPN; then
  echo -e "${GREEN}========================================${NC}"
  echo -e "${GREEN}  AWS VPN 代理已就绪！(Tailscale 方案)${NC}"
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
  echo "流量路径: endpoint IP -> ${TS_IF:-tailscale utun} -> 新加坡节点 ($SG_SSH) -> 公网"
  echo "（本机未启用 exit node，其他流量/GP/腾讯云不受影响）"
  echo ""
  echo "  Tailscale : ${TS_IF:-（未找到）}"
fi

show_coexisting_status

if $PROXY_FOR_AWS_VPN; then
  echo ""
  echo "代理端点 IP（服务器 advertised /32）:"
  for ip in $UNIQUE_IPS; do echo "  - $ip"; done
fi
RG_PID=$(cat "$ROUTE_GUARD_PID_FILE" 2>/dev/null || echo ?)
DG_PID=$(cat "$DNS_GUARD_PID_FILE" 2>/dev/null || echo ?)
echo ""
echo "路由守护 PID: $RG_PID (日志: $STATE_DIR/route_guard.log)"
echo "DNS 守护 PID: $DG_PID (日志: $STATE_DIR/dns_guard.log)"
echo "按 Ctrl+C 退出，会自动撤掉服务器 /32 路由 + 清理保护路由 + /etc/hosts。"
echo ""

# 持续运行（Ctrl+C 触发 INT trap -> exit -> EXIT trap 统一清理）
log "运行中... (Ctrl+C 退出)"
while true; do sleep 86400; done
