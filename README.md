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
  domain naming GP's DNS servers, so the system resolver asks GP directly (removed
  automatically once GP drops).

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
sudo bash ./multiple-vpn-coexisting.sh --channel brook   # no flag: needs neither sing-box nor brook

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

## Repository layout

| File | Purpose |
|---|---|
| `multiple-vpn-coexisting.sh` | the single entry point: one lifecycle (lock, traps, step 0, guards, status, `--status` / `--stop`) + `--channel brook\|tailscale` |
| `channels/brook.sh` | brook channel module: sing-box + brook endpoint/bypass guards, endpoint discovery |
| `channels/tailscale.sh` | tailscale channel module: SG-node ssh, advertise-routes, UDP handshake probe |
| `vpn-coexisting-shared.sh` | shared library: interface detection, protected-route repair, GP DNS guard, routing-table event wait, run lock |
| `config.sh.example` | template for `config.sh` — your private network config (gitignored, never committed) |
| `tests/test_netbird.sh` | unit tests for the NetBird-first routing (`bash tests/test_netbird.sh`) |
| `tests/test_endpoint_guard.sh` | unit tests for the brook variant's endpoint + brook-bypass route guard (`bash tests/test_endpoint_guard.sh`) |
| `tests/test_dns_guard.sh` | unit tests for the library's GP interface detection and DNS guard (`bash tests/test_dns_guard.sh`) |
| `tests/test_route_guard.sh` | unit tests for one round of the library's route guard: where each protected route goes, and what a round is allowed to cost (`bash tests/test_route_guard.sh`) |
| `tests/test_route_events.sh` | unit tests for how the guards wait on routing-table changes (`wait_route_event`: mock monitor + one scenario against the real `route monitor`; `bash tests/test_route_events.sh`) |
| `tests/test_tailscale_channel.sh` | unit tests for the tailscale channel: CGNAT interface detection + server-route withdrawal (mocked `ifconfig`; ssh runs the remote script locally against a fake `tailscale`; `bash tests/test_tailscale_channel.sh`) |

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
  问 GP（GP 断开后自动移除）。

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
sudo bash ./multiple-vpn-coexisting.sh --channel brook   # 不带 flag：既不需要 sing-box 也不需要 brook

# 3. 家庭网络 / 中国大陆 —— 代理 endpoint + 共存管理
sudo bash ./multiple-vpn-coexisting.sh --channel brook --proxy-for-aws-vpn       # 需要 ./sing-box + brook(1080)
# 或
sudo bash ./multiple-vpn-coexisting.sh --channel tailscale --proxy-for-aws-vpn   # 需要 tailscale + 可免密 ssh 到 SG 节点
```

按 `Ctrl+C` 退出——路由、GP resolver 文件、服务器端的 advertised 路由都会自动清理。
然后正常连接各 VPN 客户端即可，AWS VPN Client 的 SSO 登录这次能通了。

**推荐连接顺序**：GP（如有）→ 本脚本 → AWS VPN Client + 腾讯云 OpenVPN。顺序乱了，
守护进程也会自动修复冲突。

## 仓库结构

| 文件 | 作用 |
|---|---|
| `multiple-vpn-coexisting.sh` | 单一入口：一套生命周期（锁、trap、step 0、守护、状态、`--status` / `--stop`）+ `--channel brook\|tailscale` |
| `channels/brook.sh` | brook 通道模块：sing-box + brook 的 endpoint/旁路守护与 IP 发现 |
| `channels/tailscale.sh` | tailscale 通道模块：SG 节点 ssh、advertise-routes、UDP 握手探测 |
| `vpn-coexisting-shared.sh` | 共享函数库：接口探测、保护路由修复、GP DNS 守护、路由表事件等待、运行锁 |
| `config.sh.example` | `config.sh` 的模板——你的私有网络配置（gitignore，不入库） |
| `tests/test_netbird.sh` | NetBird 优先路由的单元测试（`bash tests/test_netbird.sh`） |
| `tests/test_endpoint_guard.sh` | brook 方案端点路由守卫 + brook 上游旁路守卫的单元测试（`bash tests/test_endpoint_guard.sh`） |
| `tests/test_dns_guard.sh` | 共享库 GP 接口探测 + DNS 守护的单元测试（`bash tests/test_dns_guard.sh`） |
| `tests/test_route_guard.sh` | 共享库路由守护单轮的单元测试：每条保护路由落到哪个接口、一轮允许多少开销（`bash tests/test_route_guard.sh`） |
| `tests/test_route_events.sh` | 守护对路由表变化等待逻辑的单元测试（`wait_route_event`：mock 监听 + 一条真实 `route monitor` 场景；`bash tests/test_route_events.sh`） |
| `tests/test_tailscale_channel.sh` | tailscale 方案 CGNAT 接口探测 + 服务端路由撤回的单元测试（mock `ifconfig`；ssh 在本地直跑远端脚本、对着假 `tailscale`；`bash tests/test_tailscale_channel.sh`） |

## 文档

深入文档都在 [docs/](docs/) 目录：

| 文档 | 内容 |
|---|---|
| [docs/README-brook.md](docs/README-brook.md) | brook 方案详解：架构、隧道套娃模型、DB 路由与 GP DNS 配置、FAQ |
| [docs/README-tailscale.md](docs/README-tailscale.md) | Tailscale 方案：subnet routes 声明链、与 brook 方案的对比、前置条件 |
| [docs/network-troubleshooting-guide.md](docs/network-troubleshooting-guide.md) | 从真实案例提炼的分层排查方法论（DNS → 路由 → TCP → 应用层） |
