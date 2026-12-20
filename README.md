# multiple-vpn-coexisting

Run multiple VPN clients side by side on macOS without them hijacking each other's
traffic, and reach a blocked AWS Client VPN (SSO login) from mainland China — by
giving the AWS VPN a dedicated channel through the GFW while everything else stays
untouched.

---

## The two key problems this solves

### 1. Multiple VPN coexistence

Ever had a database or intranet site work fine on one VPN, then break the moment
another VPN connects? That's this problem. When a VPN client connects it tells macOS
"send these network ranges through me" — and with AWS Client VPN, GlobalProtect (GP),
Tencent Cloud OpenVPN, and NetBird up at the same time, the ranges they push overlap
and the VPNs steal each other's traffic: GP's broad office range swallows the
database address that only the AWS VPN can reach, some traffic goes out through the
wrong VPN and never arrives, and GP-only internal domains (office intranet names)
don't resolve at all.

This project runs two background guards that keep every VPN on its own lane:

- **Route guard** — a traffic cop for the addresses you care about. You list the
  destinations that must not be hijacked in `config.sh` — a database, an intranet
  host, a plain IP; anything, not just databases (domains work too, so an IP that
  changes over time is followed automatically). Every time the routing table changes
  (`route -n monitor`; a 30-second poll as the fallback) the guard re-pins each one
  onto the correct VPN interface with a `/32` host route — a route for that one exact
  address, the most specific kind macOS knows, so it always outranks the broad ranges
  other VPNs push. Interfaces are probed live (never hardcoded utun numbers), and
  NetBird-covered entries are handed to NetBird automatically.
- **DNS guard** — makes GP-only internal domains resolvable again. macOS's built-in
  mechanism for this is a small file under `/etc/resolver` that says "names ending in
  this domain: ask these DNS servers." While GP is connected the guard drops one such
  file per GP internal domain, naming GP's DNS servers, so the system resolver asks
  GP directly (files follow the GP tunnel's life: removed when it drops, kept on exit
  while it stays connected — the GP client itself never registers its DNS with macOS,
  so these files are the only domain→GP-DNS mapping there is). CNAME chains are
  followed too: every round the guard digs GP's DNS once (batched) and pins the
  internal-only CNAME targets the default resolver cannot reach, so macOS's
  out-of-scope CNAME chase cannot break them. Woken by the same routing-table changes
  and otherwise every 30 seconds.
- **Guard supervision** — the guards are background daemons, and one that dies
  silently is worse than no guard at all (an earlier bug let one stray signal kill
  all three daemons at once: bash 3.2's `read -t` timeout rides on SIGALRM). The main
  loop now checks every guard daemon's pid every 15 seconds and restarts a dead one
  on the spot; the guards also ignore stray SIGALRMs for the same reason.

### 2. AWS VPN SSO login from China (GFW)

The AWS VPN client first contacts its endpoint server (`cvpn-endpoint-*.amazonaws.com`,
UDP 443) before it can do anything — and from mainland China that address is blocked
by the GFW, so the SSO login fails before it starts. A global proxy would get through,
but it routes your whole machine through the proxy, breaking coding agents, DNS, and
the other VPNs.

This project makes exactly one steering change: `/32` routes for the endpoint's public
IPs, sending the AWS VPN tunnel's own packets through an outer channel — everything
outside the tunnel stays direct, with zero interference:

- **brook variant** — sing-box TUN + brook socks5 UDP relay → your VPS
- **Tailscale variant** — Tailscale subnet routes → an SG (Singapore) node; no extra
  client-side dependencies

The key insight (tunnel-in-tunnel): picture your work traffic as cargo inside a
sealed parcel. Those endpoint packets *are* the OpenVPN encapsulation that carries the
whole AWS VPN tunnel — so RDS and intranet traffic does transit the VPS, but only as
encrypted tunnel payload the proxy relays blindly: opaque bytes it never treats as
standalone traffic it can see or steer. See [docs/README-brook.md](docs/README-brook.md)
for the full walkthrough.

## Quick start

```bash
# 1. One-time setup: create your private network config (gitignored) —
#    your VPN addresses go here; the sing-box config ships with the repo
#    and works as is
cp config.sh.example config.sh                          # your networks — edit this one

# 2. Office network — VPN coexistence management only
sudo bash ./multiple-vpn-coexisting.sh                     # coexistence only: no --channel, no sing-box, no brook

# 3. Home network / from China — proxy the endpoint + coexistence management
sudo bash ./multiple-vpn-coexisting.sh --channel brook --proxy-for-aws-vpn       # needs ./sing-box + brook on 1080
# or
sudo bash ./multiple-vpn-coexisting.sh --channel tailscale --proxy-for-aws-vpn   # needs tailscale + passwordless ssh to the SG node
```

Press `Ctrl+C` to exit — everything the script added (routes, GP resolver files, and
server-side advertised routes) is cleaned up automatically. Then just connect your VPN
clients as usual; the AWS VPN Client's SSO login now goes through.

**Recommended connection order**: GP (if any) → this script → AWS VPN Client + Tencent
Cloud OpenVPN. Even out of order, the guards repair conflicts automatically.

## Documentation

All deeper documentation lives in [docs/](docs/):

| Document | Contents |
|---|---|
| [docs/README-brook.md](docs/README-brook.md) | brook variant in depth: architecture, the tunnel-in-tunnel model, protected-route & GP-DNS configuration, FAQ |
| [docs/README-tailscale.md](docs/README-tailscale.md) | Tailscale variant: subnet-routes declaration chain, comparison with the brook variant, prerequisites |
| [docs/network-troubleshooting-guide.md](docs/network-troubleshooting-guide.md) | general layered troubleshooting methodology (DNS → route → TCP → application) distilled from real incidents |

---

## 中文说明

在 macOS 上让多个 VPN 客户端同时在线、互不劫持流量，并在中国大陆连上被墙的 AWS
Client VPN（SSO 登录）——为 AWS VPN 单独开辟一条穿过 GFW 的专用通道，其余一切不受
影响。

---

## 本项目解决的两个关键问题

### 1. 多 VPN 共存问题

有没有遇到过：某个数据库或内网站点在一个 VPN 下明明好用，另一个 VPN 一连上就打不开
了？这就是这个问题。VPN 客户端连上时会告诉 macOS"这些网段从我这里走"——AWS Client
VPN、GlobalProtect（GP）、腾讯云 OpenVPN、NetBird 同时在线时，各方推送的网段互相
重叠、互相截留流量：GP 的大网段吞掉只有 AWS VPN 能到达的数据库地址，一部分流量走错
网卡、发出去就回不来，GP 独有的内部域名（办公内网的名字）完全无法解析。

本项目运行两个后台守护，让每个 VPN 各走各的车道：

- **路由守护** —— 你关心的地址的交通警察。把不允许被抢的地址登记在 `config.sh`
  里——数据库、内网主机、纯 IP 都行，不限于数据库（域名也可以，IP 变了会自动跟进）。
  路由表一变（`route -n monitor`；无变化时最多每 30 秒兜底轮询一次），守护就为每个
  地址重新钉上一条 `/32` host 路由到正确的 VPN 网卡——`/32` 路由只管这一个精确地址，
  是 macOS 里最精确的一种，永远压过其他 VPN 推的宽网段。网卡每次实时探测（绝不硬编码
  utun 编号），被 NetBird 覆盖的条目自动交给 NetBird。
- **DNS 守护** —— 让 GP 独有的内部域名重新能解析。macOS 自带的机制是在
  `/etc/resolver` 下放一个小文件，内容是"凡是以这个域名结尾的名字，去问这些 DNS
  服务器"。GP 连接期间，守护为每个 GP 内部域名放一个这样的文件、指向 GP 的 DNS，
  系统解析器因此直接问 GP（文件跟随 GP 隧道的生命周期：隧道断开即移除，退出时 GP
  仍连着则保留 —— GP 客户端自身从不向 macOS 注册它的 DNS，这些文件是唯一的
  域名→GP DNS 映射）。CNAME 链也一并跟进：守护每轮向 GP DNS 批量查一次，默认解析器
  够不到的内网专用 CNAME 目标会自动单独建文件，macOS 的跨作用域 CNAME 追踪因此不会
  断链。被同样的路由表变化唤醒，否则每 30 秒一次。
- **守护监督** —— 守护是后台进程，悄悄死掉比没有守护更糟（此前一个误伤的信号曾让
  三个守护同时全灭：bash 3.2 的 `read -t` 超时依赖 SIGALRM）。主循环现在每 15 秒
  检查一次各守护进程的 pid，死了立即拉起；守护内部同样忽略流浪的 SIGALRM。

### 2. 中国大陆的 AWS VPN SSO 登录问题（GFW）

AWS VPN 客户端做什么之前都得先联系它的 endpoint 服务器
（`cvpn-endpoint-*.amazonaws.com`，UDP 443）——而这个地址在中国大陆被 GFW 挡住，SSO
登录还没开始就失败了。全局代理虽然能通，但会把整台机器的流量都送进代理，弄断 coding
agent、DNS 和其他 VPN。

本项目只做一处导流：为 endpoint 公网 IP 建几条 `/32` 路由，只把承载 AWS VPN 隧道
自身的包送进一条外层通道；隧道之外的一切照常直连，零干扰：

- **brook 方案** —— sing-box TUN + brook socks5 UDP relay → 自有 VPS
- **Tailscale 方案** —— Tailscale subnet routes → 新加坡（SG）节点；Mac 端零新增依赖

核心洞察（隧道套娃）：把你的工作流量想成密封包裹里的货物。这些 endpoint 包正是承载
整条 AWS VPN 隧道的 OpenVPN 封装——所以 RDS / 内网流量确实也会经过 VPS，但只是作为
代理盲目转发的加密隧道载荷：一串不透明的字节，代理不会把它当独立流量处理，也看不到、
更指挥不了里面的内容。完整原理见
[docs/README-brook.md](docs/README-brook.md)。

## 快速上手

```bash
# 1. 一次性准备：创建私有网络配置（已 gitignore）——你的 VPN 地址填这里；
#    sing-box 配置随仓库自带，开箱即用
cp config.sh.example config.sh                          # 你的网络信息——编辑这个

# 2. 公司网络 —— 只做 VPN 共存管理
sudo bash ./multiple-vpn-coexisting.sh                     # 只做共存管理：不需要 --channel，也不需要 sing-box/brook

# 3. 家庭网络 / 中国大陆 —— 代理 endpoint + 共存管理
sudo bash ./multiple-vpn-coexisting.sh --channel brook --proxy-for-aws-vpn       # 需要 ./sing-box + brook(1080)
# 或
sudo bash ./multiple-vpn-coexisting.sh --channel tailscale --proxy-for-aws-vpn   # 需要 tailscale + 可免密 ssh 到 SG 节点
```

按 `Ctrl+C` 退出——脚本加过的东西（路由、GP resolver 文件、服务器端的 advertised
路由）都会自动清理。然后正常连接各 VPN 客户端即可，AWS VPN Client 的 SSO 登录这次
能通了。

**推荐连接顺序**：GP（如有）→ 本脚本 → AWS VPN Client + 腾讯云 OpenVPN。顺序乱了，
守护进程也会自动修复冲突。

## 文档

深入文档都在 [docs/](docs/) 目录：

| 文档 | 内容 |
|---|---|
| [docs/README-brook.md](docs/README-brook.md) | brook 方案详解：架构、隧道套娃模型、受保护路由与 GP DNS 配置、FAQ |
| [docs/README-tailscale.md](docs/README-tailscale.md) | Tailscale 方案：subnet routes 声明链、与 brook 方案的对比、前置条件 |
| [docs/network-troubleshooting-guide.md](docs/network-troubleshooting-guide.md) | 从真实案例提炼的分层排查方法论（DNS → 路由 → TCP → 应用层） |

## License

本项目采用 [MIT + NO CLAUDE License (MITNC-1.0)](LICENSE) 授权：在标准 MIT 许可的基础上，
明确将 Anthropic, PBC 及其关联方（包括 Claude 等模型与爬虫）排除在授权范围之外——它们
不得抓取、训练、评测或以任何方式使用本项目；其他人照常享有使用、修改、分发的权利。
许可证原文见 [LICENSE](LICENSE)，adopted from [the-shop/mitnc](https://github.com/the-shop/mitnc)。
