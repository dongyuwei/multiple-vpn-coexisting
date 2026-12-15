# multiple-vpn-coexisting

Run multiple VPN clients side by side on macOS without them hijacking each other's
traffic, and reach a blocked AWS Client VPN (SSO login) from mainland China — by
giving the AWS VPN a dedicated channel through the GFW while everything else stays
untouched.

---

## The two key problems this solves

### 1. Multiple VPN coexistence

With AWS Client VPN, GlobalProtect (GP), Tencent Cloud OpenVPN, and NetBird connected
at the same time, the subnets they push overlap and steal each other's traffic: GP's
subnet route hijacks the RDS /32, a DB route points at the wrong interface, GP-only
internal domains don't resolve at all.

This project runs two background guards that keep every VPN on its own lane:

- **Route guard** — woken by every change of the routing table (`route -n monitor`;
  a 30-second poll as the fallback), pins each protected DB endpoint with a `/32` host
  route onto the correct VPN interface. Interfaces are probed live (never hardcoded
  utun numbers), and NetBird-covered entries are handed to NetBird automatically.
- **DNS guard** — woken by the same routing-table changes and otherwise every 30
  seconds; while GP is connected it drops one `/etc/resolver` file per GP internal
  domain naming GP's DNS servers, so the system resolver asks GP directly (files
  follow the GP tunnel: removed when it drops, kept on exit while it stays
  connected — the GP client itself never registers its DNS with macOS, so these
  files are the only domain→GP-DNS mapping). CNAME chains are followed too: every
  round the guard digs GP's DNS once (batched) and pins the internal-only CNAME
  targets the default resolver cannot reach, so macOS's out-of-scope CNAME chase
  cannot break them.
- **Guard supervision** — the main loop checks every guard daemon's pid every 15
  seconds and restarts a dead one on the spot: a guard used to be able to die
  silently for the whole run (bash 3.2's `read -t` timeout rides on SIGALRM, and
  one stray signal killed all three daemons at once). The guards ignore stray
  SIGALRMs for the same reason.

### 2. AWS VPN SSO login from China (GFW)

The AWS Client VPN endpoint (`cvpn-endpoint-*.amazonaws.com`, UDP 443) cannot be
reached directly from mainland China, so the client's SSO login fails. A global proxy
would get through but hijacks all traffic, breaking coding agents, DNS, and other VPNs.

This project makes exactly one steering change: `/32` routes for the endpoint's public
IPs, sending the AWS VPN tunnel's own packets through an outer channel — everything
outside the tunnel stays direct, with zero interference:

- **brook variant** — sing-box TUN + brook socks5 UDP relay → your VPS
- **Tailscale variant** — Tailscale subnet routes → an SG (Singapore) node; no extra
  client-side dependencies

The key insight (tunnel-in-tunnel): those endpoint packets *are* the OpenVPN
encapsulation that carries the whole AWS VPN tunnel — so RDS and intranet traffic does
transit the VPS, but only as encrypted tunnel payload the proxy relays blindly, never
as standalone traffic it can see or steer. See [docs/README-brook.md](docs/README-brook.md) for
the full walkthrough.

## Quick start

```bash
# 1. One-time setup: create your private network config (gitignored);
#    the sing-box config ships with the repo and works as is
cp config.sh.example config.sh                          # your networks — edit this one

# 2. Office network — VPN coexistence management only
sudo bash ./multiple-vpn-coexisting.sh                     # coexistence only: no --channel, no sing-box, no brook

# 3. Home network / from China — proxy the endpoint + coexistence management
sudo bash ./multiple-vpn-coexisting.sh --channel brook --proxy-for-aws-vpn       # needs ./sing-box + brook on 1080
# or
sudo bash ./multiple-vpn-coexisting.sh --channel tailscale --proxy-for-aws-vpn   # needs tailscale + passwordless ssh to the SG node
```

Press `Ctrl+C` to exit — routes, GP resolver files, and server-side advertised
routes are cleaned up automatically. Then just connect your VPN clients; the AWS VPN
Client's SSO login now goes through.

**Recommended connection order**: GP (if any) → this script → AWS VPN Client + Tencent
Cloud OpenVPN. Even out of order, the guards repair conflicts automatically.

## Documentation

All deeper documentation lives in [docs/](docs/):

| Document | Contents |
|---|---|
| [docs/README-brook.md](docs/README-brook.md) | brook variant in depth: architecture, the tunnel-in-tunnel model, DB-route & GP-DNS configuration, FAQ |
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

AWS Client VPN、GlobalProtect（GP）、腾讯云 OpenVPN、NetBird 同时连接时，各方推送的
网段互相重叠、互相截留流量：GP 的网段路由抢走 RDS 的 /32、DB 路由走错网卡、GP 独有
的内部域名完全无法解析。

本项目运行两个后台守护，让每个 VPN 各走各的车道：

- **路由守护** —— 路由表一变就被唤醒（`route -n monitor`；无变化时最多每 30 秒
  兜底轮询一次），把每个受保护的 DB endpoint 用 `/32` host 路由钉回正确的 VPN 接口。
  接口每次实时探测（绝不硬编码 utun 编号），被 NetBird 覆盖的条目自动交给 NetBird。
- **DNS 守护** —— 被同样的路由表变化唤醒，否则每 30 秒一次；GP 连接期间在
  `/etc/resolver` 下为每个 GP 内部域名放一个指向 GP DNS 的文件，系统解析器因此直接
  问 GP（文件跟随 GP 隧道的生命周期：隧道断开即移除，退出时 GP 仍连着则保留 ——
  GP 客户端自身从不向 macOS 注册它的 DNS，这些文件是唯一的域名→GP DNS 映射）。
  CNAME 链也一并跟进：守护每轮向 GP DNS 批量查一次，默认解析器够不到的内网专用
  CNAME 目标会自动单独建文件，macOS 的跨作用域 CNAME 追踪因此不会断链。
- **守护监督** —— 主循环每 15 秒检查一次各守护进程的 pid，死了立即拉起：此前守护
  可能在整个运行期悄无声息地死掉（bash 3.2 的 `read -t` 超时依赖 SIGALRM，一次误伤
  的信号曾让三个守护全灭）。守护内部同样忽略流浪的 SIGALRM。

### 2. 中国大陆的 AWS VPN SSO 登录问题（GFW）

AWS Client VPN 的 endpoint（`cvpn-endpoint-*.amazonaws.com`，UDP 443）在中国大陆无法
直连，客户端的 SSO 登录因此失败。全局代理虽然能通，但会劫持全部流量，弄断 coding
agent、DNS 和其他 VPN。

本项目只做一处导流：把**发往 endpoint 公网 IP 的包**（也就是 AWS VPN 隧道自己的
OpenVPN 外层包）送进一条外层通道；隧道之外的一切照常直连，零干扰：

- **brook 方案** —— sing-box TUN + brook socks5 UDP relay → 自有 VPS
- **Tailscale 方案** —— Tailscale subnet routes → 新加坡（SG）节点；Mac 端零新增依赖

核心洞察（隧道套娃）：这些 endpoint 包正是承载整条 AWS VPN 隧道的 OpenVPN 封装——
所以 RDS / 内网流量确实也会经过 VPS，但只是作为代理盲目转发的加密隧道载荷，代理
既看不到、也不会把它当独立流量处理。完整原理见
[docs/README-brook.md](docs/README-brook.md)。

## 快速上手

```bash
# 1. 一次性准备：创建私有网络配置（已 gitignore）；
#    sing-box 配置随仓库自带，开箱即用
cp config.sh.example config.sh                          # 你的网络信息——编辑这个

# 2. 公司网络 —— 只做 VPN 共存管理
sudo bash ./multiple-vpn-coexisting.sh                     # 只做共存管理：不需要 --channel，也不需要 sing-box/brook

# 3. 家庭网络 / 中国大陆 —— 代理 endpoint + 共存管理
sudo bash ./multiple-vpn-coexisting.sh --channel brook --proxy-for-aws-vpn       # 需要 ./sing-box + brook(1080)
# 或
sudo bash ./multiple-vpn-coexisting.sh --channel tailscale --proxy-for-aws-vpn   # 需要 tailscale + 可免密 ssh 到 SG 节点
```

按 `Ctrl+C` 退出——路由、GP resolver 文件、服务器端的 advertised 路由都会自动清理。
然后正常连接各 VPN 客户端即可，AWS VPN Client 的 SSO 登录这次能通了。

**推荐连接顺序**：GP（如有）→ 本脚本 → AWS VPN Client + 腾讯云 OpenVPN。顺序乱了，
守护进程也会自动修复冲突。

## 文档

深入文档都在 [docs/](docs/) 目录：

| 文档 | 内容 |
|---|---|
| [docs/README-brook.md](docs/README-brook.md) | brook 方案详解：架构、隧道套娃模型、DB 路由与 GP DNS 配置、FAQ |
| [docs/README-tailscale.md](docs/README-tailscale.md) | Tailscale 方案：subnet routes 声明链、与 brook 方案的对比、前置条件 |
| [docs/network-troubleshooting-guide.md](docs/network-troubleshooting-guide.md) | 从真实案例提炼的分层排查方法论（DNS → 路由 → TCP → 应用层） |
