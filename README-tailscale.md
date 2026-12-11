# AWS VPN 代理及多VPN共存方案（Tailscale 版）
Created by Kimi K3，refactored by DeepSeek V4 Pro.

`multiple-vpn-coexisting-brook.sh`（brook + sing-box 方案）的去依赖版：用 **Tailscale subnet routes** 精准代理 AWS Client VPN endpoint，Mac 端不再需要 sing-box 二进制和 brook 客户端。

> 问题背景（GFW 阻断 / 多 VPN 网段冲突）、两层故障模型（hosts vs route）、保护路由与 GP DNS 守护的原理，均与 brook 版相同，见 [README-brook.md](README-brook.md)，本文不重复。

## 两种方案对比

### 架构差异

```
brook 版:   AWS endpoint UDP 443 → utun101(sing-box) → brook socks5(1080) → VPS → AWS
Tailscale:  AWS endpoint UDP 443 → utunX(tailscaled) → WireGuard 隧道      → SG 节点 → AWS
```

| 维度 | brook + sing-box 版 | Tailscale 版 |
|---|---|---|
| Mac 端组件 | sing-box（建 utun101）+ brook 客户端 | 仅 tailscaled（本来常驻，零新增） |
| 服务器端组件 | brook WSS server | tailscaled（复用已有 SG 节点，兼 exit node） |
| 代理协议 | socks5（UDP ASSOCIATE 转发 UDP） | WireGuard（原生三层 IP 转发 + NAT） |
| UDP 443 数据通道 | UDP-over-socks5 封装，有队头阻塞风险 | 原生 UDP 直达，更适合 OpenVPN |
| 远程解析 endpoint | curl 经 brook socks5h 查 dns.google（每轮 1 次代理请求） | 一次 ssh 在 SG 上批量 dig（10 个随机前缀域名，1 次登录） |
| 精准导流实现 | 脚本手动 `route add` /32 → utun101 | SG `advertise-routes` + Mac `accept-routes`，tailscaled 自动装 /32 |
| 路由清理 | 脚本删本机路由 + 杀 sing-box | 远端撤 advertised routes（1 次 ssh），tailscaled 自动删本机路由 |
| 第三方依赖 | 无（完全自建） | 依赖 Tailscale 控制平面（协调服务器）+ 免密 ssh 到 SG |
| 手工步骤 | 无 | 新 /32 需 admin 批准 → 配一次 ACL `autoApprovers` 后免手工 |
| MTU | sing-box TUN 1500 | Tailscale utun 1280，双层封装更明显，必要时 OpenVPN 加 `mssfix` |
| 配置文件 | 需动态生成 sing-box 配置（原子写 + 校验 + .orig 恢复） | 无配置文件 |

### 优劣小结

**Tailscale 版优势**
- Mac 端去掉两个活动部件（sing-box / brook），故障面小；无配置文件生成环节
- UDP 原生转发，OpenVPN 数据通道性能/稳定性更好
- 服务器端复用常驻 tailscale 节点，不用维护 brook WSS
- WireGuard 加密 + tailnet 设备互信

**Tailscale 版代价**
- 依赖 Tailscale 控制平面可达（本机已验证可直连 SG；若网络封 WireGuard/协调服务器则不适用，brook TCP/WSS 更抗封锁）
- 需免密 ssh 到 SG（用于解析 + 路由管理；建议用 tailscale IP，**不要用 MagicDNS 名**——本机已按 README 关闭 Tailscale DNS，MagicDNS 名解析不了）
- 首次要配 `autoApprovers`（否则 endpoint IP 一变就得去 admin 后台点批准）

**结论**：Tailscale 控制平面可用、且有 SG 节点 ssh 权限时，优先 Tailscale 版（更简单、UDP 更好）；网络环境封 Tailscale 时回退 brook 版。两脚本**互斥**，不能同时跑（脚本会检查对方的运行锁）。

## 架构

```
Mac
├─ 日常上网 / coding agent   →  en0 直连（零干扰）
├─ AWS endpoint UDP 443      →  tailscale utun → WireGuard → SG 节点 → AWS   ← 外层通道
├─ AWS VPN Client            →  稳定连接 (utun*)
├─ RDS 10.99.0.56:5432     →  内层走 AWS VPN 隧道 (utun*) → AWS 内网；
│                              被 OpenVPN 封装后，以外层包身份走上面那条通道
├─ 腾讯云 DB 10.x.x.x        →  腾讯云 VPN (utun*)
└─ GlobalProtect (utun*)     →  客户/公司 VPN（与本方案共存）

（* utun 编号脚本实时自动探测；本机【不启用 exit node】，以上只有 endpoint /32 走 SG）

SG 节点 (tailscale 名 vultr, 100.x.x.x)
└─ tailscaled：exit node + subnet router（ip_forward/NAT 复用 exit node 现有配置）
```

> 与 brook 版同理：RDS 等内网业务流量**从不直接进入** tailscale 的 utun，tailscale
> 只承载 OpenVPN 隧道的外层传输包。逐跳路径与内外两层模型见
> [README-brook.md](README-brook.md) 的「套娃模型」与「FAQ」。

## 工作原理详解

### 核心机制：让 tailscaled 替你加路由

brook 版在本机维护三个部件：sing-box TUN（utun101）+ 脚本手动 `route add` + sing-box 分拣规则。本方案把"精准导流"整个委托给 Tailscale 的 **subnet routes** 机制，全流程是一条声明链：

```
① 脚本 ssh 到 SG，批量 dig 解析出 endpoint 当前 IP（≥3 个）
② 脚本把 IP/32 三方合并进 SG 的 advertise-routes：tailscale set --advertise-routes=...
③ 控制平面批准（autoApprovers 秒过；没配则需 admin 手动点）
④ Mac 端 tailscaled（accept-routes=true）自动把这些 /32 装进系统路由表 → tailscale utun
⑤ OpenVPN 的 endpoint 流量从此走 WireGuard → SG → NAT → AWS
```

也就是说，brook 版里"脚本步骤 4 手动 `route add`"这件事（"大门 / 门内分拣"分工见
[README-brook.md](README-brook.md) FAQ Q3），在这里由 tailscaled 代劳，**脚本只操纵服务器端的声明列表**。

与 brook 版的另一个本质区别：本方案**没有"大门 + 门内分拣"两层**。WireGuard 是纯三层转发，
包一旦进了 tailscale utun 就直接被送到 SG，不需要应用层规则决定"走代理还是直连"——
"代理谁"的决策完全体现在"哪些 /32 被声明并批准"上。

### 五个步骤在做什么（代理模式，步骤 0~4）

| 步骤 | 做什么 | 关键点 |
|---|---|---|
| 0 清理 | 撤掉服务器端上次声明的 /32 + 通用清理（守护 / hosts / 保护路由） | 上次 `kill -9` 退出时 SG 仍在 advertise 旧路由；只撤 `$ADVERTISED_FILE` 里记录的"本脚本加的"，其他声明（含 exit node 的 0.0.0.0/0）一律保留 |
| 1 解析 | **一次 ssh** 批量远程解析 | 生成 10 个随机前缀域名一次带到 SG，远端循环 `dig`（无 dig 用 dns.google DoH 兜底），去重凑够 3 个 IP 提前结束 |
| 2 声明 | 三方合并更新 advertise-routes | `(服务器现有 − 本脚本上次加的) + 本次新解析的`，保留既有顺序，不误删别人的路由 |
| 3 生效 | 等待路由生效，**两级验证**（最长 90 秒） | 控制平面视角：`status --json` 的 `PrimaryRoutes` 覆盖全部 /32（**卡 admin 手动批准就卡在这一步**）；OS 视角：`route -n get` 确认指向 tailscale utun（inet 落在 CGNAT 段 100.64.0.0/10 的 utun 即 tailscale 接口） |
| 4 探测 | 真 OpenVPN 首包握手验证 | UDP 无连接，`nc -uz` 空包探测无意义；构造 `P_CONTROL_HARD_RESET_CLIENT_V2`（0x38），收到 `HARD_RESET_SERVER` 即确认**全链路**（本机 → tailscale → SG → NAT → endpoint 的 UDP 443）可达；tls-crypt 静默丢弃时不误报，以 VPN Client 实际连接为准 |

（步骤 5~7 与 brook 版完全相同：保护路由守护每 5 秒一修 + GP 内网域名 DNS 守护每 30 秒一写，见 `vpn-coexisting-shared.sh`。）

### 两个容易忽略的细节

- **ssh 管理通道本身走 tailnet**：`SG_SSH` 建议用 tailscale IP（100.x）。GP / 腾讯云抢公网路由、或 GFW 干扰公网时，脚本对 SG 的管理通道依然稳定——管理和数据走同一条 WireGuard 隧道。
- **ssh 以真实用户身份执行**：脚本 sudo 运行后是 root，直接 ssh 会用 `/var/root/.ssh`，免密配置全失效。`sg_ssh` 用 `sudo -u $SUDO_USER` 并还原 `HOME` / `SSH_AUTH_SOCK`，复用真实用户的密钥与 agent。

## 关键技术点

| 技术点 | 说明 |
|---|---|
| `advertise-routes` | SG 节点向控制平面声明「这些 /32 可经我转发」；只追加脚本自己的 /32，不动已有路由（含 exit node 广告） |
| 不开 exit node | Mac 不选 exit node，默认流量 / GP / 腾讯云完全不受影响，只有 endpoint /32 走 SG |
| `accept-routes` | Mac 端接受 subnet routes 的开关，脚本自动开启（`tailscale set --accept-routes=true`） |
| `autoApprovers` | ACL 一次性配置：`"routes": {"0.0.0.0/0": ["你的邮箱"]}`，新 /32 自动批准，免手工 |
| ssh 批量解析 | 本地生成 10 个随机前缀域名，**一次 ssh** 全带到 SG 远端循环 dig（无 dig 用 dns.google DoH 兜底），凑够 3 个 IP 提前结束 |
| UDP OpenVPN 探测 | 构造 `P_CONTROL_HARD_RESET_CLIENT_V2` 首包，服务器回 `HARD_RESET_SERVER` 即确认 UDP 443 存活（`nc -uz` 空包探测无意义；TCP 探测仅兜底） |
| 单会话操作 | 解析 / 撤路由都是 **1 次 ssh 登录**：远端 `bash -s` 一个会话内完成读 prefs → 算差集 → 写回 |
| 路由 / DNS 守护 | 与 brook 版完全一致（保护路由 5 秒一修；GP 内部域名 30 秒一解析写 /etc/hosts） |

## 使用方法

### 前置条件

1. **Tailscale 已登录**（`BackendState=Running`），且**未启用 exit node**（脚本会检测并警告）
2. **SG 节点是 tailscale 节点**：已是 exit node 即可（说明 `ip_forward`/NAT 已配好）
3. **免密 ssh 到 SG**：配置 config.sh 里的 `SG_SSH`（建议 tailscale IP，如 `root@100.x.x.x`；勿用 MagicDNS 名，见上）
   已经在 ~/.ssh/config中配置了对应的 HOST and ssh IdentityFile, and ssh User.
4. **ACL 配好 `autoApprovers`**（admin → ACLs）：
   https://console.tailscale.com/admin/acls/file

   ```json
    {
    "grants": [
      {
        "src": [
          "*"
        ],
        "dst": [
          "*"
        ],
        "ip": [
          "*"
        ]
      }
    ],
    "autoApprovers": {
      "routes": {
        "0.0.0.0/0": [
          "dongyuwei@github"
        ]
      }
    },
    "ssh": [
      {
        "action": "check",
        "src": [
          "autogroup:member"
        ],
        "dst": [
          "autogroup:self"
        ],
        "users": [
          "autogroup:nonroot",
          "root"
        ]
      }
    ]
  }
  ```

1. **Tailscale DNS 已关闭**（同 brook 版，避免 MagicDNS 抢系统 DNS 导致 RDS SERVFAIL，见 [README-brook.md](README-brook.md)）

### 一键启动

```bash
# 公司网络（不需要代理 AWS VPN，只做 VPN 共存管理）
sudo bash ./multiple-vpn-coexisting-tailscale.sh

# 家庭网络（需要代理 AWS VPN endpoint）
sudo bash ./multiple-vpn-coexisting-tailscale.sh --proxy-for-aws-vpn
```

> - `--proxy-for-aws-vpn` 参数默认 `false`（不代理），适合公司网络直连
> - 家庭网络（GFW 环境）需加此参数启用代理模式（Tailscale subnet routes）
> - 不带代理模式时，脚本仍然运行保护路由修复 + GP DNS 守护

**推荐连接顺序**（同 brook 版）：先 GP → 再本脚本 → 最后 AWS VPN Client + 腾讯云 OpenVPN。顺序乱了守护进程也会自动修复。

### 脚本自动完成的工作

脚本始终运行 VPN 共存管理（保护路由修复 + GP DNS 守护），带 `--proxy-for-aws-vpn` 时额外启动代理：

**代理模式（步骤 0~4）**：
0. **清理上次残留**（杀旧守护 + 清 /etc/hosts + 撤服务器上次的路由，幂等）
1. **ssh 批量解析 endpoint IP**（1 次登录，SG 远端 dig）
2. **更新 SG advertise-routes**（读 prefs → 合并：保留已有路由 - 撤旧 + 加新 → 写回）
3. **等待路由生效**（`autoApprovers` 秒过；否则提示去 admin 批准，最长等 90 秒）
4. **UDP OpenVPN 握手探测**（确认 endpoint UDP 443 存活）

**VPN 共存管理（步骤 5~7，始终运行）**：
5. **启动路由守护进程**（每 5 秒修 DB 路由冲突）
6. **立即修复一次 DB 路由**
7. **启动 DNS 守护进程**（每 30 秒用 GP DNS 解析内部域名写 /etc/hosts）

`Ctrl+C` 退出自动清理：撤服务器 /32（1 次 ssh，tailscaled 自动删本机路由）+ 删保护路由 + 清 /etc/hosts。

启动后打开 **AWS VPN Client** 连接即可。

## 故障排查

| 现象 | 排查 |
|---|---|
| 步骤 1 报 ssh 失败 | 免密登录是否配好；`SG_SSH` 是否用了 MagicDNS 名（应改 tailscale IP） |
| 步骤 3 卡满 90 秒超时 | `autoApprovers` 没配/没生效，去 admin → Machines → SG 节点手动批准 |
| 步骤 4 UDP 探测无响应 | endpoint 可能开了 tls-crypt（静默丢弃），以 VPN Client 实际连接为准 |
| VPN 连上后卡顿 | Tailscale MTU 1280 双层封装，OpenVPN 配置加 `mssfix` |
| RDS "Unknown host" | Tailscale DNS 没关，或系统 DNS 被 GP 抢占 |
| RDS "Connection reset" | GP 网段冲突，查 `/tmp/aws-vpn-proxy-tailscale/route_guard.log` |

### 查看日志

```bash
tail -f /tmp/aws-vpn-proxy-tailscale/route_guard.log   # 路由守护
tail -f /tmp/aws-vpn-proxy-tailscale/dns_guard.log     # DNS 守护
```

## 注意事项

- **与 brook 版互斥**：两套方案抢同一批保护路由和 /etc/hosts，脚本会检查对方运行锁并拒绝启动
- **endpoint IP 会变**：重跑脚本即可全自动完成「解析 → advertise → 自动批准 → 生效」闭环
- **`kill -9` 安全**：异常退出没来得及撤服务器路由，下次启动步骤 0 会先撤旧再加新
- **退出清理可用 `CLEANUP_SERVER_ROUTES=0` 关闭**（保留服务器端路由，下次启动仍会先撤旧再加新）
- **全程 ssh 次数**：启动 4 次（检查 1 + 解析 1 + 更新路由 2），退出清理 1 次

## 文件清单

| 文件 | 作用 |
|---|---|
| `./vpn-coexisting-shared.sh` | **公共函数库**（接口探测 / 保护路由修复 / GP DNS 守护 / 运行锁），被两个主脚本 source 引用；自动 source 同目录 `config.sh` |
| `./config.sh` | **用户网络配置**（保护路由 / GP DNS / 内部域名 / GP 指纹 / VPN_BASE / SG_SSH）。**已 gitignore 不入库**，从 `config.sh.example` 复制填写 |
| `./multiple-vpn-coexisting-tailscale.sh` | 一键启动脚本（Tailscale 代理方案；ssh 批量解析 + advertise-routes 管理 + UDP 探测 + 路由/DNS 守护 + 运行锁 + trap 清理） |
| `/tmp/aws-vpn-proxy-tailscale/` | 运行状态目录（PID 文件、日志、解析到的 IP、本次 advertised 列表、运行锁） |

> 不再需要 `./sing-box` 二进制和 `./sing-box-aws-vpn.json` 配置（仅 brook 版使用）。
