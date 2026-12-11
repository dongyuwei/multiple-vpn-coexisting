# AWS VPN 代理及多VPN共存方案文档

Created by GLM5.2，reviewed/refactored by Kimi K3

## 问题

在中国大陆使用 AWS Client VPN 连接公司内网和 RDS 数据库，面临两个核心障碍：

1. **GFW 阻断**：AWS VPN endpoint（`cvpn-endpoint-xxxxxxxxxxxx`，UDP 443）在国内无法直连
2. **全局代理的副作用**：用 FlClash TUN 模式全局代理虽能绕过 GFW，但会劫持所有流量，导致：
   - pi coding agent 等工具断网
   - 与 AWS VPN 自身的 TUN 接口冲突，VPN 不稳定
   - DNS 解析混乱（RDS 报 "Unknown host"）
   - 路由表冲突，RDS 连接超时

3. **多 VPN 网段冲突**（后续发现）：同时连 GlobalProtect (GP)、AWS VPN、腾讯云 OpenVPN 时，GP 推送的网段会和 AWS RDS / 腾讯云 DB 的网段重叠，截走 DB 流量

## 解决方案

**sing-box 精准 TUN + brook socks5 UDP relay + 路由守护**：只代理 AWS VPN endpoint 的流量，其余全部直连，零干扰；并自动修复多 VPN 之间的网段冲突。

### 架构

```
Mac
├─ 日常上网 / coding agent   →  en0 直连（零干扰）
├─ AWS endpoint UDP 443      →  utun101(sing-box) → brook(1080) → VPS → AWS   ← 外层通道
├─ AWS VPN Client            →  稳定连接 (utun8*)
├─ RDS 10.99.0.56:5432     →  内层走 utun8*（VPN 隧道）→ AWS 内网；
│                              被 AWS VPN 封装后，以外层包身份走上面那条通道
├─ 腾讯云 DB 10.x.x.x        →  腾讯云 VPN (utun10*)
└─ GlobalProtect (utun5*)    →  客户/公司 VPN（与本方案共存）

（* utun 编号仅为示例，脚本会实时自动探测，连接顺序变了也能适配）

VPS (公网 IP，示例 203.0.113.10)
└─ brook WSS server v20260101 (127.0.0.1:9999，经反代对外)
```

### 套娃模型：utun101 到底承载什么

这是本方案最容易误解的一点：**RDS 等内网业务流量从不直接进入 utun101**。utun101 从头到尾只认识一种东西——AWS endpoint 的公网 IP。数据包的真实路径（逐跳）：

```
DBeaver / 应用
   │ 目标: 10.99.0.56:5432（RDS 私网 IP）
   ▼ 【路由表】RDS /32 路由 → AWS VPN 自己的隧道接口（如 utun8）
utun8 —— AWS VPN Client 的 OpenVPN 接口：RDS 流量在这里被加密封装，
   │    外层包的目标变成 endpoint 公网 IP:443/udp（如 18.141.127.172）
   ▼ 【路由表】endpoint IP 的 /32 host 路由 → utun101
utun101 —— sing-box TUN：只见到隧道外层包，按 ip_cidr 规则匹配
   ▼ socks5（含 UDP ASSOCIATE）
brook(1080) → VPS → AWS endpoint
```

两层各自独立、各管一段：

| 层 | 流量内容 | 走哪条路 | 谁负责 |
|---|---|---|---|
| 内层（业务） | 应用 ↔ RDS `10.99.0.56:5432` | AWS VPN 自己的 utun8 | AWS VPN Client 推送的路由 + 本方案保护路由守护（防 GP 抢走） |
| 外层（隧道传输） | OpenVPN 封装包 ↔ endpoint 公网 IP:443/udp | utun101 → brook → VPS | 本脚本的 /32 host 路由 + sing-box `ip_cidr` 规则 |

内层流量不可能被 sing-box 误代理：路由表里没有任何 RDS / 私网网段指向 utun101，sing-box 配置里还有 `ip_is_private: true → direct` 兜底。私网网段冲突（GP 抢 RDS 之类）由路由守护进程用 /32 保护路由解决，与 utun101 无关。

（图里两跳【路由表】分别由谁维护、sing-box config 到底负责什么，见 FAQ Q3。）

### 关键技术点

| 技术点 | 说明 |
|---|---|
| `auto_route: false` | sing-box TUN **不抢默认路由**，只处理被路由进来的流量 |
| 主机路由 | 把 AWS endpoint IP 指向 utun101，实现精准导流 |
| 套娃（tunnel-in-tunnel） | RDS 等内网流量走 AWS VPN 自己的 utun，被 OpenVPN 封装后**以外层包身份**路过 utun101；utun101 不碰任何私网网段（详见「套娃模型」） |
| brook UDP relay | brook 的 socks5 **支持 UDP ASSOCIATE**，可转发 OpenVPN 的 UDP 443 数据通道 |
| 远程 DNS 解析 | endpoint 域名经 brook 在远端解析，避免 GFW DNS 污染 |
| 动态配置生成 | 脚本解析 endpoint IP 后，**动态写入 sing-box 配置的 `ip_cidr` 规则**（AWS 换 IP 自动适配） |
| `ip_cidr` 规则（必加） | AWS VPN Client 直连 IP 不走域名，sniff 嗅探不到域名，**必须用 `ip_cidr` 匹配**，不能只靠 `domain_suffix: amazonaws.com` |
| `remote-random-hostname` | AWS endpoint 每次随机前缀，IP 动态变化，脚本通过 socks5h proxy 动态解析 |
| 路由守护进程 | 后台每 5 秒检查 DB 路由，被 GP 等覆盖就自动修复（支持域名，IP 变化也能跟上） |

### 排查过的死胡同（避免重复踩坑）

| 尝试 | 为什么不行 |
|---|---|
| OpenVPN `http-proxy` / `socks-proxy` | 只支持 TCP，但 endpoint 是 UDP 443 |
| proxychains4 | 只钩 TCP `connect()`，不代理 UDP |
| FlClash TUN + DNS 各种配置（fake-ip / redir-host / nameserver-policy） | 全局劫持导致 VPN TUN 冲突、coding agent 断网 |
| AWS endpoint TCP 443 | 实测该 endpoint **未开 TCP**，只有 UDP |
| 只用 `domain_suffix` 路由规则 | AWS VPN Client 直连 IP，sniff 嗅探不到域名，必须加 `ip_cidr` 规则 |
| 写死 endpoint IP | AWS 会增减 ENI，IP 会变。必须动态解析 + 动态写入配置 |

## 使用方法

### 前置条件

1. **sing-box 二进制在仓库根目录**：二进制不随仓库提交（约 50 MB，已加入 `.gitignore`），首次使用需手动下载（1.13.14, darwin-arm64）：

   ```bash
   curl -L -o /tmp/sing-box.tar.gz https://github.com/SagerNet/sing-box/releases/download/v1.13.14/sing-box-1.13.14-darwin-arm64.tar.gz
   tar -xzf /tmp/sing-box.tar.gz -C /tmp
   cp /tmp/sing-box-1.13.14-darwin-arm64/sing-box .
   chmod +x sing-box && ./sing-box version   # 应输出 1.13.14
   ```

2. **Brook** 在运行（Mac GUI 客户端 `v20210701`，监听 `127.0.0.1:1080` socks5 / `8010` http）
3. **Tailscale DNS 已关闭**：在 Tailscale Mac 客户端取消勾选 "Use Tailscale DNS settings"（避免它的 MagicDNS `100.100.100.100` 解析不了 RDS，报 SERVFAIL）。Tailscale 本身可以一直开着
4. VPS 上的 brook server 正常运行（v20260101）

### 一键启动

```bash
# 公司网络（不需要代理 AWS VPN，只做 VPN 共存管理）
sudo bash ./multiple-vpn-coexisting-brook.sh

# 家庭网络（需要代理 AWS VPN endpoint）
sudo bash ./multiple-vpn-coexisting-brook.sh --proxy-for-aws-vpn
```

> - `--proxy-for-aws-vpn` 参数默认 `false`（不代理），适合公司网络直连
> - 家庭网络（GFW 环境）需加此参数启用代理模式（brook + sing-box）
> - 不带代理模式时，脚本仍然运行保护路由修复 + GP DNS 守护
> - 脚本启动时会自动 `cd` 到自身所在目录（`./sing-box`、`./sing-box-aws-vpn.json` 用相对路径引用），在任意目录下运行都可以。

**推荐连接顺序**（避免路由冲突）：
1. 先连 GlobalProtect（如有）
2. 再运行 `multiple-vpn-coexisting-brook.sh`
3. 最后连 AWS VPN Client + 腾讯云 OpenVPN

> 即使顺序乱了，路由守护进程也会自动修复冲突。

### 脚本自动完成的工作

脚本始终运行 VPN 共存管理（保护路由修复 + GP DNS 守护），带 `--proxy-for-aws-vpn` 时额外启动代理：

**代理模式（步骤 0~5）**：
0. **清理上次残留状态**（杀旧 sing-box + 删旧路由 + 清 /etc/hosts，幂等）
1. **解析 AWS endpoint 当前 IP**（经 brook socks5h 远程解析，避免 GFW 污染；取 ≥3 个唯一 IP）
2. **动态生成 sing-box 配置**（把解析到的 IP 写入 `ip_cidr` 规则；首次备份 `.orig` 黄金母版，原子写入 + `sing-box check` 校验，失败自动恢复）
3. **启动 sing-box TUN**（utun101，auto_route=false）
4. **添加 endpoint 主机路由** → utun101
5. **验证 endpoint 连通性**（TCP 探测 443 端口）

**VPN 共存管理（步骤 6~8，始终运行）**：
6. **启动路由守护进程**（每 5 秒检查 DB 路由冲突并修复，每轮实时探测目标接口）
7. **立即修复一次 DB 路由**（AWS VPN 没连的话，守护进程会在连上后自动修）
8. **启动 DNS 守护进程**（每 30 秒用 GP 的 DNS 解析客户内部域名，更新 /etc/hosts）

启动后按 `Ctrl+C` 退出，**自动清理路由 + /etc/hosts + 停止 sing-box**（`trap` 捕获 INT/TERM/EXIT，覆盖所有退出场景）。

### 连接 VPN

脚本启动后，打开 **AWS VPN Client** 点连接即可。连上后 dbeaver 即可访问 RDS。

## 两层故障模型：hosts vs route

脚本同时用了两种看似重叠的机制——更新 `/etc/hosts` 和更新路由表 `route`。它们工作在数据包旅程的**两个不同阶段**，任一阶段失败都连不上，且失败原因不同。

### 一个数据包要过两关

```
应用想连 GP 内部网页域名（如 intranet.example.corp）
        │
        ▼
【第 1 关：解析】域名 → IP        ← /etc/hosts 在这里生效
        │  （DNS 查询，或查 /etc/hosts）
        ▼
   拿到 IP，比如 10.x.x.x
        │
        ▼
【第 2 关：路由】IP → 从哪个网卡出  ← route 在这里生效
        │  （查路由表，挑最长前缀匹配）
        ▼
   包从 utun5(GP) 发出
```

两关**完全独立**：第 1 关只回答"这个域名是哪个 IP"，第 2 关只回答"这个 IP 的包走哪张网卡"。

### 两种机制的本质对比

| | 更新 `/etc/hosts` | 更新路由表 `route` |
|---|---|---|
| **作用层** | DNS 解析层（名字→IP） | 网络层（IP→网卡） |
| **解决的问题** | "这个域名到底对应哪个 IP？" | "这个 IP 的包该走哪个 VPN？" |
| **何时需要** | 系统默认 DNS **解析不了**这个域名 | 域名能解析，但解析出的 IP **会被别的 VPN 抢走** |
| **脚本里用于** | `GP_INTERNAL_DOMAINS`（GP 内部网页） | `PINNED_PROTECTED_ROUTES`（RDS / 腾讯云 DB） |
| **工作方式** | 用 GP 的 DNS 解析，把结果**绕过系统 DNS** 直接写死 | 加 `/32` host 路由，用最长前缀匹配**覆盖**网段路由 |

### 对照脚本里的两个实际场景

**场景 A：GP 内部网页域名（`GP_INTERNAL_DOMAINS`）→ 只需 hosts**

- 这是 GP 私网里的域名，**只在 GP 的 DNS（config.sh 里 `GP_DNS_SERVERS`）上有记录**。
- 系统默认 DNS 根本不认识它 → 第 1 关就挂了，连 IP 都拿不到，根本谈不上路由。
- 所以脚本用 `dig @GP-DNS 域名` 解析出 IP，写进 `/etc/hosts`（`/etc/hosts` 优先级高于 DNS 查询）。
- 一旦拿到 IP，这个 IP 在 GP 网段内，**GP 自己就会路由**，第 2 关不用管。

**场景 B：AWS RDS `pos-backend-...rds.amazonaws.com` → 只需 route**

- 这是公网 amazonaws 域名，系统 DNS **能正常解析**，第 1 关没问题。
- 但解析出的 IP 是 `10.99.0.56` 这种私网 IP，而 GP 也推了 `10.x` 网段 → 第 2 关 GP 把流量抢走了。
- 所以脚本加 `route -n add -host 10.99.0.56 -interface utun8`，用 `/32` 精确路由覆盖 GP 的 `/16`/`/21` 网段路由（最长前缀匹配优先）。
- 第 1 关不用管。

### 四种组合

两个故障点组合起来有四种情况：

| 解析 | 路由 | 需要做什么 | 例子 |
|---|---|---|---|
| ✅ 正常 | ✅ 正常 | 啥都不用 | 普通公网网站 |
| ✅ 正常 | ❌ 冲突 | 只 `route` | RDS / 腾讯云 DB（脚本里 `PINNED_PROTECTED_ROUTES`） |
| ❌ 解析不了 | ✅ 正常 | 只 `hosts` | GP 内部网页（脚本里 `GP_INTERNAL_DOMAINS`） |
| ❌ 解析不了 | ❌ 冲突 | **既要 `hosts` 又要 `route`** | 一个"只能用 GP DNS 解析、且 IP 在冲突网段"的内网 DB |

脚本目前把两类目标分开配置，正好覆盖情况 2 和情况 3。如果一个目标同时落在情况 4，那就得两个都配：先把它加进 `GP_INTERNAL_DOMAINS`（让系统能解析出 IP），再加进 `PINNED_PROTECTED_ROUTES`（让 IP 走对的网卡）。

### 一个容易混淆的点

`/etc/hosts` 里写的是 `IP 域名`，看起来好像也"指定了 IP"，但它**不指定走哪个网卡**——它只回答"这个域名是哪个 IP"。拿到 IP 之后，系统还是会去查路由表决定走哪个网卡。所以 hosts 永远替代不了 route，反之亦然：route 表里写的是 IP，它不管这个 IP 是哪个域名解析来的，也替代不了 hosts。

---

## 配置 DB 路由（重要）

`config.sh`（已 gitignore，真实值不入库；模板见 `config.sh.example`）里的 `PINNED_PROTECTED_ROUTES` 数组配置需要守护的 DB，**支持域名和 IP 两种格式，并用角色名指定走哪个 VPN**：

```bash
PINNED_PROTECTED_ROUTES=(
  "my-db.cluster-xxxxx.ap-southeast-1.rds.amazonaws.com:aws"
  "my-db.cluster-yyyyy.ap-southeast-1.rds.amazonaws.com:aws"
  # 腾讯云 DB：其网段与 GP 网段重叠，GP 的网段路由会抢走，必须 /32 强制走腾讯 VPN
  "10.x.x.x:tencent"
)
```

### 角色名（自动探测接口，不再硬编码 utun 编号）

由于多 VPN 连接顺序会让 utun 编号漂移，脚本**每次都实时探测接口**，不再写死 `utun8`/`utun10`/`utun5`。条目冒号后的部分支持以下写法：

| 角色 | 含义 | 探测方式 |
|---|---|---|
| `aws` | AWS Client VPN 接口 | `lsof` 查 `acvc-openvpn` 进程持有的 utun；兜底查 AWSVPNClient 日志的 `Connected via utunX` |
| `tencent` | 腾讯云 OpenVPN Connect 接口 | 查 OpenVPN Connect 日志；兜底 `lsof` 查进程 |
| `gp` | GlobalProtect 接口 | 路由到 GP DNS 服务器的接口；兜底用 `GP_IF_IP_PATTERN` 网段指纹（config.sh）扫 utun0~15 |
| `netbird` | NetBird 接口 | 取 `netbird status` 的 NetBird IP，找持有该 IP 的 utun |
| `utunN` | 字面接口名（兼容旧写法，不推荐） | 直接使用，不探测 |
| （无冒号） | 默认 `aws` | 同 `aws` |

> VPN 没连时探测不到接口，守护进程会跳过该条目，等下一轮再探测，连上后自动修复。

### NetBird 优先路由

装了 NetBird（`netbird` CLI + daemon）后，脚本会自动启用"NetBird 优先"策略，`PINNED_PROTECTED_ROUTES` 和 `GP_INTERNAL_DOMAINS` 都生效：

- **判定规则**：条目 key（IP 或域名）落在 netbird 路由范围内（`netbird routes list` 里 Selected 条目的 `Network:` 网段 / `Domains:` 域名，含解析出的 IP），且 NetBird 已连接 → 走 NetBird 接口；未覆盖或 NetBird 未连接 → 才走条目配置的 `tencent`/`gp`/`aws` 接口。也就是**配置的角色变成"回落"而不是"强制"**。
- **实现**：路由守护每轮从 netbird 路由清单缓存（`$STATE_DIR/netbird_scope.txt`，TTL 60 秒）判断覆盖关系，然后照常打 /32 host 路由。NetBird 断开时下轮自动回落到原接口，重连后自动切回。
- **DNS 守护**：域名被 netbird 覆盖时不再写 `/etc/hosts` 静态条目（避免绕过 netbird DNS、Pod IP 漂移写死），交给 netbird 动态解析。
- **不想让某条走 NetBird？** 目前是全局自动判定；如需对个别条目豁免，把它们从 netbird 管理控制台的路由里排除即可（判定依据就是 netbird 下发的路由清单）。

### 如何添加新的 DB

编辑 `config.sh`（两个脚本共用此配置），在 `PINNED_PROTECTED_ROUTES` 数组里加一行：

```bash
"域名或IP:角色"
```

例如：
- AWS RDS → `"xxx.cluster-xxx.ap-southeast-1.rds.amazonaws.com:aws"`
- 腾讯云 DB → `"10.x.x.x:tencent"`
- 走 GP 的内网 DB → `"10.y.y.y:gp"`

然后重启脚本即可。

### 如何获取 RDS 域名的 IP

```bash
dig +short my-db.cluster-xxxxx.ap-southeast-1.rds.amazonaws.com
# 输出: 10.99.0.56
```

但**推荐直接配域名**（不用查 IP），脚本会自动解析，RDS failover 换 IP 也能跟上。

## 配置 GP 内部域名 DNS 守护（重要）

客户 GP 内部网页的域名只能用 GP 的 DNS 解析，系统默认 DNS 解析不了。脚本会用 GP 的 DNS 定期解析这些域名，自动更新 `/etc/hosts`。

`config.sh` 里的配置块（真实值已随文件 gitignore；GP 接口已自动探测，无需配置 `GP_IF`）：

```bash
GP_DNS_SERVERS=("10.x.x.x" "10.y.y.y") # GP 推送的 DNS 服务器（也用于探测 GP 接口）
GP_INTERNAL_DOMAINS=(
  "portal-qa.example.corp"
  "portal-dev.example.corp"
  "portal.example.corp"
)
```

### 如何添加新的内部域名

编辑 `config.sh`（两个脚本共用此配置），在 `GP_INTERNAL_DOMAINS` 数组里加一行：

```bash
GP_INTERNAL_DOMAINS=(
  "portal-qa.example.corp"
  "另一个内部网页.example.corp"
)
```

### 工作原理

- 启动时立即用 GP 的 DNS 解析所有内部域名，写入 `/etc/hosts`（带标记块）
- 守护进程每 30 秒重新解析，更新 `/etc/hosts`（IP 变化也能跟上）
- 退出时自动清理 `/etc/hosts` 中的标记块
- 若域名出现在 netbird 路由范围内（NetBird 已连接），交给 netbird DNS 动态解析，**跳过** `/etc/hosts` 写入
- 标记块格式：`# --- aws-vpn-proxy hosts begin/end ---`，方便识别和清理

## 文件清单

| 文件 | 作用 |
|---|---|
| `./sing-box` | sing-box 二进制（1.13.14，darwin-arm64）。**不随仓库提交**，首次使用按"前置条件"下载 |
| `./sing-box-aws-vpn.json` | sing-box 配置（TUN + brook 上游 + 精准路由规则，脚本会动态更新 `ip_cidr`）；首次运行会备份成 `.orig` 黄金母版 |
| `./vpn-coexisting-shared.sh` | **公共函数库**（接口探测 / 保护路由修复 / GP DNS 守护 / 运行锁），被两个主脚本 source 引用；自动 source 同目录 `config.sh` |
| `./config.sh` | **用户网络配置**（保护路由 / GP DNS / 内部域名 / GP 指纹 / VPN_BASE / SG_SSH）。**已 gitignore 不入库**，从 `config.sh.example` 复制填写 |
| `./tests/test_netbird.sh` | 共享库 NetBird 优先路由的单元测试（mock netbird CLI，无需 root、不改系统状态），运行 `bash tests/test_netbird.sh` |
| `./multiple-vpn-coexisting-brook.sh` | 一键启动脚本（brook + sing-box 代理方案；动态解析 IP + 生成配置 + 加路由 + 路由守护 + DNS 守护 + 运行锁 + trap 清理） |
| `/tmp/aws-vpn-proxy/` | 运行状态目录（PID 文件、日志、解析到的 IP、运行锁） |

## 注意事项

- **AWS endpoint IP 可能变化**：AWS 会增减 ENI。脚本每次启动都重新解析，自动适配。将来连不上 VPN，重启脚本即可
- **`kill -9` 无法清理路由**：SIGKILL 不触发 trap。但下次启动脚本步骤 0 会清理残留，所以安全
- **多 VPN 网段冲突**：GP 可能推送和 RDS/腾讯云 DB 冲突的网段。路由守护进程会自动用 host /32 路由覆盖
- **接口自动探测**：AWS / 腾讯云 / GP 的 utun 编号都不再硬编码，连接顺序变了也能自动适配
- **腾讯云 OpenVPN**：通过日志自动探测接口，与本方案互不干扰，可同时使用
- **运行锁**：`/tmp/aws-vpn-proxy/run.lock`（`mkdir` 原子锁）防止两个实例同时跑；持有者进程死了会自动抢占残留锁
- **配置原子写**：sing-box 配置先写临时文件再 `os.replace` 原子替换，校验失败从 `.orig` 恢复，永远不会写坏到一半
- **Tailscale**：在 Mac 客户端取消 "Use Tailscale DNS settings" 即可，Tailscale 本身可一直开着，不影响 IP 互联
- **GlobalProtect 全隧道模式**：GP 是 Full Tunnel，会抢默认路由。但本方案的 host 路由优先级更高，能覆盖。建议连接顺序：GP → 脚本 → AWS VPN

## 故障排查

| 现象 | 排查 |
|---|---|
| AWS VPN 连不上 | 检查 sing-box 是否在跑、endpoint IP 路由是否指向 utun101、brook(1080) 是否正常 |
| RDS "Unknown host" | Tailscale DNS 没关，或系统 DNS 被 GP 抢占 |
| RDS "Connection reset" | GP 网段冲突截走了 RDS 流量，检查路由守护日志 `/tmp/aws-vpn-proxy/route_guard.log` |
| 腾讯云 DB 连不上 | 检查 DB IP 的 /32 路由是否被 GP 截走，手动加 host 路由或在 `PINNED_PROTECTED_ROUTES` 里配 `:tencent` |
| 脚本退出后路由残留 | 重启脚本会自动清理；或手动 `sudo route -n delete -host <IP>` |

### 查看日志

```bash
# sing-box 日志
tail -f /tmp/aws-vpn-proxy/singbox.log

# 路由守护日志（看是否在修复冲突）
tail -f /tmp/aws-vpn-proxy/route_guard.log

# DNS 守护日志（看是否在更新 /etc/hosts）
tail -f /tmp/aws-vpn-proxy/dns_guard.log
```

### 手动清理 /etc/hosts 残留

如果脚本异常退出（如 `kill -9`），`/etc/hosts` 可能残留动态条目，手动清理：

```bash
sudo sed -i '' '/# --- aws-vpn-proxy hosts begin ---/,/# --- aws-vpn-proxy hosts end ---/d' /etc/hosts
```

## FAQ

### Q1: AWS VPN SSO 登录后，后续的 RDS 等网络请求还要通过 sing-box 的 utun101 吗？

**要走，但不是直接走**——业务流量和隧道传输包是两层，utun101 只见外层：

- **业务流量（内层）**：应用 → AWS VPN 客户端自己的 utun 接口（如 utun8，编号由脚本实时探测）。路由表里没有任何 RDS / 私网网段指向 utun101，sing-box 配置里还有 `ip_is_private: true → direct` 兜底，内层流量不可能被 sing-box 代理。
- **隧道传输流量（外层）**：OpenVPN 把 RDS 包封装成发往 endpoint 公网 IP 的 UDP 443 包，只有这一层按 /32 host 路由进 utun101 → brook → VPS。

准确说法是：**RDS 流量"被 OpenVPN 封装之后路过 utun101"，不是作为独立流量走 utun101**。utun101 从头到尾只认识 endpoint 的公网 IP——这正是"零干扰"的关键：sing-box 不碰任何私网网段，多 VPN 之间的私网冲突完全交给路由守护（`PINNED_PROTECTED_ROUTES` 把 RDS /32 钉回 AWS VPN 接口）解决。

（数据包逐跳路径见上文「套娃模型」。）

### Q2: 那 RDS 连上后的吞吐 / 延迟受什么限制？

受**双层封装链路**的限制：RDS 流量 = OpenVPN（内层）+ brook WSS（外层）套娃，吞吐与延迟由 Mac ↔ VPS 和 VPS ↔ AWS（ap-southeast-1）两段链路共同决定；且 sing-box 的 UDP-over-socks5 转发有队头阻塞风险（与 Tailscale 版的差异对比见 [README-tailscale.md](README-tailscale.md)）。这是"精准导流、零干扰"换来的代价：除 endpoint IP 外，其他所有流量完全不受影响。若 RDS 大量拉数据觉得慢，瓶颈大概率在这条双层链路上，而不是 RDS 本身。

### Q3: 把 endpoint 包送进 utun101 的 /32 路由，是 sing-box config 配置的吗？sing-box config 的核心作用是什么？

**不是。** `/32 host 路由 → utun101` 由**脚本步骤 4** 的 `route -n add -host "$ip" -interface utun101` 完成；sing-box 配置反而明确写了 `auto_route: false`，**禁止** sing-box 自己动路由表。两者是分工关系，各回答一个不同的问题：

| | 谁控制 | 回答的问题 | 机制 |
|---|---|---|---|
| 路由表（"大门"） | 脚本（`route add`） | 哪些包**能进入** utun101 | macOS 内核按最长前缀匹配，把 endpoint IP 的包送进 TUN 设备 |
| sing-box config（"门内分拣"） | json | 进了 utun101 的包**接下来怎么转发** | sing-box 从 TUN 读包 → 匹配 route 规则 → 选 outbound |

sing-box config 的核心作用是四块：

1. **`inbounds`（tun）**：把 utun101 接口"生"出来（接口名、地址、`auto_route: false`）。只负责"存在"，不负责"有流量进来"；
2. **`route.rules`（灵魂）**：门内分拣——`ip_cidr` 匹配 endpoint IP 走 `brook-proxy`（必加：OpenVPN 客户端直连 IP，sniff 嗅探不到域名）；`ip_is_private → direct` + `final: direct` 保证零干扰；`auto_detect_interface: true` 让 direct 出站跟随当前默认网卡，避免直连包绕回 utun101 成环；
3. **`outbounds`**：定义去向——`brook-proxy`（socks5://127.0.0.1:1080，靠 brook 的 UDP ASSOCIATE 能力转发 UDP）、`direct`、`block`；
4. **`dns`**：门内的解析规则——`amazonaws.com` 后缀经 brook 远端 DoH 解析（防污染），其余走本地。

**关键推论——同一批 IP 必须写两遍、保持同步**：

- 只加路由、不写 `ip_cidr`：包进了 utun101 但匹配不到规则，落到 `final: direct` 又从 en0 原样发出，等于白进一趟，GFW 照样掐；
- 只写 `ip_cidr`、不加路由：`auto_route: false` 下根本没有包被送进 utun101，规则一条都匹配不上，等于白写。

所以脚本每次启动做两件事：步骤 2 把解析到的 IP 动态写进配置 `ip_cidr`（原子写 + `sing-box check` 校验），步骤 4 给同一批 IP 加 `/32` host 路由；AWS 换 IP 时两处一起换。

一句话：**路由表是"进门的门票"，sing-box 配置是"进门后的行程安排"**。`auto_route: false` + 脚本手动加路由，把"sing-box 用不用"和"代理谁"两个决策解耦开了——这也是与 FlClash 全局 TUN 模式（sing-box 自己抢默认路由）的本质区别。
