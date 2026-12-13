# 架构梳理与重构计划

> 基线：`master` @ `4850efd`（2026-12-12）。文中行号均以该版本为准。
>
> 简称：`brook.sh` 指 `multiple-vpn-coexisting-brook.sh`，`tailscale.sh` 指
> `multiple-vpn-coexisting-tailscale.sh`，`shared.sh` 指 `vpn-coexisting-shared.sh`。

## 〇、进展（2026-12-13 凌晨，分支 `feat/event-driven-and-resolver-dns`）

以下各项已完成并提交；`bash tests/run.sh` 全部通过（246 条断言），shellcheck 0.11.0
无告警。需要真机验证的项见下方清单。

| 计划项 | 状态 | 提交 |
|---|---|---|
| 一.1 `kill <pid>` 不触发清理 | ✅ | `e00c7d2` |
| 一.2 互斥检查单向 | ✅ 双向化 | `f9ddeaf` |
| 一.3 `domain:gp` 解析不出来 | ✅（另加 pinned 记录供清理） | `91a89bc` |
| 二.3 触发模型：事件驱动 + 兜底轮询 | ✅ | `ccc5e80` |
| 二.5 known 集合只增不减 | ✅ | `52a8617` |
| 二.5 sing-box 配置运行时改写 | ✅ 已整步删除 | `de971e3` |
| 二.6 `/etc/resolver` DNS 守护 | ✅ 已实现，默认关闭（hosts 模式不变）；需真机验证 | `0a0ef88` |
| 二.7 测试入口 + CI | ✅ `tests/run.sh` + GitHub Actions | `a959cf7` |
| 二.1 单一入口 + 通道模块 | ✅ 真机验证 8/8 通过后落地 | `df6a5b7` `2e5f9a7` `7ee00dd` |
| 二.2 主进程看护 + `status` / `stop` | ✅（`main_gone` 孤儿检查 + 两个子命令） | `fb47a61` |
| 二.2 模块拆分、显式快照 | ◐ 通道接口已把大头隔离；库内进一步拆分收益变小，暂缓 | — |
| 二.3 按 TTL 安排域名解析 | ⏸ 未动（现在每轮一次 dig，开销已很小） | — |
| 二.5 状态目录挪出 `/tmp` | ◐ 集中到 `/tmp/vpn-coexisting/<channel>` + 遗留目录清理；彻底挪出 `/tmp` 未做 | `7ee00dd` |
| 配置文件合并为默认入库（收尾清理） | ✅ `.example`/`.orig` 删除，真实 IP 未入库 | `d0cad9e` |

顺带修掉的两个原计划没写到的问题：

- **`exec 99<&- 2>/dev/null` 会把 stderr 永久指向 `/dev/null`**——`exec` 后面只跟重
  定向时它们对 shell 本身永久生效。后果是监听进程每重启一次，守护的错误输出就永远
  消失。之前观察到的"守护静默退出"其实是这个（输出被吞，进程一直活着）。已修复并
  有回归测试（`ccc5e80`）。
- **bash 3.2 + `set -u` 下展开空数组报 unbound variable**——守护子 shell 继承主脚本
  的 `set -euo pipefail`，空配置会直接杀死守护轮。所有配置数组循环已加固（`91a89bc`，
  测试抓到）。

**关于"为什么当初把单一入口留到验证之后"**：它重写的 `cleanup()`、step 0 和生命周
期恰恰是唯一没有测试覆盖的部分。真机验证 8/8 通过后，重构按四个独立可回退的提交落
地（通道提取 ×2 → 入口 + wrapper → 看护与子命令），每一步提交时全套单元测试都是绿
的。剩下需要真机确认的项见清单第 10–13 步。

### 明早手工验证清单

按顺序做；每步都写明了应该看到什么。全部做完约 15 分钟（第 8 步可选）。

| # | 操作 | 应该看到 | 对应提交 |
|---|---|---|---|
| 1 | `sudo bash ./multiple-vpn-coexisting-brook.sh`（不带参数），记下启动打印的 PID，另开终端 `sudo kill <PID>` | **立即**打印 cleanup 日志并退出；`route` 表和 `/etc/hosts` 无残留（Ctrl+C 路径顺带也就验了） | `e00c7d2` |
| 2 | 脚本 1 运行中，另开终端 `sudo bash ./multiple-vpn-coexisting-tailscale.sh` | 立刻拒绝并提示 brook 正在运行；反过来（先 tailscale 后 brook）也一样 | `f9ddeaf` |
| 3 | 脚本运行中且任一 VPN 已连：`tail -f /tmp/vpn-coexisting/brook/route_guard.log`，然后故意 `sudo route -n add -host <某受保护条目的IP> -interface lo0` | **约 1 秒内**出现 `🔄 Repaired protected route: <IP> ... -> <正确接口>`（原来最多等 5 秒；空闲时日志安静，兜底轮询 30 秒一轮且无输出） | `ccc5e80` |
| 4 | GP 连接后：`route -n get <GP 内网域名的 IP>` | 接口 = GP 的 utun（修复前该条目永远不会被钉上）；脚本退出日志里有 `Deleted protected route ... (recorded)`；`/tmp/vpn-coexisting/brook/protected_routes.pinned` 在运行期间存在 | `91a89bc` |
| 5 | `sudo bash ./multiple-vpn-coexisting-brook.sh --proxy-for-aws-vpn`，连 AWS VPN，`tail -f /tmp/vpn-coexisting/brook/endpoint_guard.log` | 客户端每次 (re)connect 抢走 endpoint 路由后**约 1 秒内**出现 `Pinned endpoint route`（原来最多 2 秒；观察 SSO 登录是否稳定） | `ccc5e80` |
| 6 | 第 5 步启动前后对比 `sing-box-aws-vpn.json` 的 mtime 和内容 | 文件不再被改写（`.orig` 也不再更新）；sing-box 正常启动、VPN 正常连。若异常：把 `ip_cidr` 规则从模板加回即可回退（旧规则无害） | `de971e3` |
| 7 | `cat /tmp/vpn-coexisting/brook/endpoint_ips.known` | 每行 `<ip> <epoch时间戳>`；连跑几天后不再被解析的旧 IP 会消失（默认 7 天过期） | `52a8617` |
| 8 | 可选：`config.sh` 加一行 `GP_DNS_GUARD_MODE="resolver"` 重启；GP 连接后看 `/etc/resolver/<内部域名>` 文件，用 `dscacheutil -q host -a name <该域下任意主机名>` 验证解析 | 文件存在、解析正常（整域生效，不再限于列出的主机名）；GP 断开后文件消失。任何不对劲：删掉那一行即回退 hosts 模式 | `0a0ef88` |
| 9 | push 之后看 GitHub Actions | macos runner 上 shellcheck + 全部测试绿（CI 无法本地验证；第一次可能要在仓库设置里启用 Actions） | `a959cf7` |
| 10 | 单一入口基本回归：`sudo bash ./multiple-vpn-coexisting-brook.sh`（wrapper）与 `sudo bash ./multiple-vpn-coexisting.sh --channel brook`（直连）各跑一次，Ctrl+C | 行为与之前一致；状态目录在 `/tmp/vpn-coexisting/brook/`（日志路径变了）；不带 `--channel` 或给错通道时打印 usage 并退出 | `7ee00dd` |
| 11 | 运行中另开终端：`bash ./multiple-vpn-coexisting.sh --channel brook --status`（**无需 sudo**），再 `sudo bash ... --stop` | `--status` 显示运行中（PID + VPN 状态）；`--stop` 停掉并清理，路由/hosts 无残留 | `fb47a61` |
| 12 | 共享锁互斥：运行 brook 后启动 tailscale（或反向），以及重复启动同一通道 | 一律立刻拒绝（同一把锁，结构性互斥） | `7ee00dd` |
| 13 | 升级后第一次启动 | 日志出现 `Swept the legacy state directory /tmp/aws-vpn-proxy...`（旧目录的陈旧 pid/锁被清理，日志保留）；若旧版本还在运行则先拒绝 | `7ee00dd` |

## 总评

核心设计不需要动。

- **切入点准确**：只给 AWS endpoint 加 `/32`，其余流量一律不碰。
- **守护模型清晰**：路由守护、DNS 守护、endpoint 守护都是“探测，再对账”的循环。
- **踩坑有记录**：代码注释和 README 把遇到过的失效模式写得很清楚。
- **有回归测试**：4 套测试共 170 条断言，基线版本在本机全部通过；路由守护的测试还带每轮进程数预算。

值得优化的是三件事：

1. 两个入口脚本的结构重复。
2. 守护的进程模型与触发模型。
3. 解析层和状态管理的边界。

梳理过程中另外实测到 3 个具体问题，改动都很小，建议先修（见第一节）。

## 一、先修：三个已验证的具体问题

### 1. `kill <主进程 PID>` 不会触发清理

**位置**：`brook.sh:711`、`tailscale.sh:512`，两处都是 `while true; do sleep 86400; done`。

**原因**：bash 在等待前台命令期间收到信号，会推迟执行 trap，直到该命令结束。

**实测**（本机 `/bin/bash` 3.2.57，也是机器上唯一的 bash）：

| 写法 | 收到 SIGTERM 两秒后 |
|---|---|
| `trap ... TERM; sleep 30` | 进程仍在运行，trap 未执行 |
| `trap ... TERM; sleep 30 & wait` | trap 立即执行，进程退出 |

**影响**：

- tailscale 方案（所有模式）和 brook 的非代理模式下，`sudo kill <pid>` 不触发 cleanup。
- 守护进程、保护路由、hosts 条目、SG 上的 advertised 路由都留到下次启动的 step 0 才清。
- Ctrl+C 不受影响：终端把 SIGINT 发给整个前台进程组，`sleep` 也会退出。
- brook 的代理模式不受影响：它阻塞在 `wait "$SB_PID"` 上（`brook.sh:709`）。

**修法**：`sleep 86400 & wait $!`。

### 2. 互斥检查是单向的

**位置**：`tailscale.sh:217-223`。

**现状**：

- tailscale 脚本启动时会检查 brook 变体的锁。
- brook 脚本不检查 tailscale 的锁。
- `README-tailscale.md:52` 写的是两边都会检查。

**影响**：两个脚本不带 `--proxy-for-aws-vpn` 时功能完全相同，却各有各的锁和状态目录。先启动 tailscale 再启动 brook，会有两组守护同时修改同一批保护路由和 `/etc/hosts` 里同一个标记块。

**修法**：短期补上 brook 一侧的检查；根本解法是单一入口共用一把锁（第二节第 1 项）。

### 3. `domain:gp` 类型的保护路由解析不出来

**位置**：`shared.sh:526`（`_resolve_names`），调用点 `shared.sh:621-624`。

**原因**：

- 路由守护对所有域名都用不带 `@server` 的 `dig`，走系统默认解析器，与条目的角色无关。
- `dig` 不读 `/etc/hosts`。本机实测：`broadcasthost` 在 `/etc/hosts` 里，`dscacheutil` 能查到，`dig +short` 返回空。
- `dig` 同样走不到 GP 的域内解析。

**影响**：

- `README-brook.md:255-260` 的“情况 4”（一个域名同时配进 `GP_INTERNAL_DOMAINS` 和 `PINNED_PROTECTED_ROUTES`）不成立：hosts 条目有了，但路由守护拿不到 IP，`/32` 不会被钉上。
- 当前 `config.sh` 里有 1 条 `domain:gp` 属于这种情况：该域名同时在 `GP_INTERNAL_DOMAINS` 中。

**确认方法**：连上 GP 后执行 `netstat -rn -f inet | grep <该域名解析出的 IP>`，看有没有该 IP 的主机路由（flags 含 `H`）。

**修法**：解析时带上角色。`gp` 角色的条目复用 DNS 守护刚写进 hosts 的答案（或改用 `dig @"${GP_DNS_SERVERS[0]}"`），保证钉住的 IP 就是应用实际会连接的 IP。

## 二、架构层面的优化

### 1. 单一入口 + 可插拔的通道模块

**现状**：两个入口脚本各自复制了一遍生命周期——参数解析、root 检查、加锁、设置 trap、step 0、方案专属步骤、启动守护、打印状态、常驻。`brook.sh:650-712` 与 `tailscale.sh:453-512` 几乎逐行相同，真正不同的只有“通道”一段。第一节的问题 2 就是复制后漂移的结果。

**建议**：

- 单一入口：`multiple-vpn-coexisting.sh [--channel brook|tailscale] [--proxy-for-aws-vpn]`，两个旧文件名保留为两行包装。
- 通道模块：`channels/brook.sh`、`channels/tailscale.sh` 实现同一组函数——`channel_check`、`channel_up`、`channel_down`、`channel_cleanup_stale`、`channel_status`，以及可选的 `channel_fast_tick`（brook 的 endpoint 守护放在这里）。
- 一把锁、一个状态目录：互斥由构造保证，不再依赖两个脚本互相记得去查。

**需要显式决定的一点**：endpoint 被抢的快速修复（`start_endpoint_guard`）只存在于 brook，tailscale 方案没有对应物。它是否需要，取决于 OpenVPN 客户端的防环路由会不会顶掉 tailscaled 装的 `/32`。这一点没有验证过；接口显式化之后，“每个通道必须保证什么”就成了要回答的问题，而不是隐含的。

### 2. 模块边界：让一切可 source

**现状**：

- 代理和守护逻辑都在入口脚本的顶层代码里（brook 的 63–378 行、484–648 行），脚本无法被 `source`。
- 测试只能用 awk 按函数名把 17 个函数抠出来（`tests/test_endpoint_guard.sh:51-61`）。
- 杀伤力最大的 `cleanup()` 和 step 0（以 root 身份杀进程、删路由、改 hosts）没有任何测试；tailscale 脚本只有 `bash -n`。
- 共享库靠隐式通道耦合：
  - `TUN_IF` 定义在 brook 脚本，被共享库使用（`shared.sh:401`、`shared.sh:429`）。
  - 一轮的探测结果靠 `ROUND_*_IF` 的“是否已设置”在函数间传递（`shared.sh:477-494`、`shared.sh:595-599`），还要绕开 bash 3.2 的一个坑。
  - `coexisting_guard_hook` 靠 `command -v` 发现（`shared.sh:793`）。

**建议**：

- 把共享库按职责拆成 `probe`、`route`、`dns`、`netbird`、`lifecycle` 几个模块。
- 每轮探测产出一个显式的快照（一个分隔字符串变量就够，不需要 fork），对账函数只接收快照。
- 测试改为直接 `source` 被测模块；`cleanup()` 和 step 0 也能沿用现有的 mock 方式。

### 3. 触发模型：事件驱动 + 兜底轮询

**现状**：三个循环的 CPU 基本都是 fork 开销。`README-brook.md:434-444` 记录的数字是路由守护空闲约 1.7%、endpoint 守护 1–1.5%。库里不少代码存在的唯一理由就是少 fork 一次，在 bash 里继续抠进程数，边际收益已经很小。

**建议**：

- **路由事件做触发器**。macOS 自带 `route -n monitor`，路由表一变就输出一行（本机 `man route` 确认）。不需要解析格式：“有输出就重新对账”，再用 `read -t 1` 合并突发。endpoint 修复延迟从最多 2 秒降到毫秒级，没有路由变化时不再唤醒。
- **按 TTL 安排解析**。域名类保护路由现在每 5 秒把所有名字 `dig` 一遍（`shared.sh:621-624`），与 TTL 无关。应答里自带 TTL，按最小 TTL 安排下次解析即可。
- **保留兜底轮询**，30–60 秒一次，防止丢事件。

**注意**：不要把三个循环简单合并成一个。brook 的注释（`brook.sh:77-79`）说明了 endpoint 守护必须和慢路径隔离，否则一次 `netbird` 调用超时（8 秒）就能拖过 ping-restart 窗口。可以合并的是 route guard 和 DNS guard：后者每 30 秒重新探测前者每 5 秒已经探测过的接口。

### 4. 进程模型：主进程应当看护守护

**现状**：

- 守护启动之后没人管。PID 文件只在 cleanup 和 step 0 被读取，守护自己死掉不会被发现，主脚本还显示着 ready。
- 主进程被 `kill -9` 后，守护成为孤儿，继续修改路由和 hosts，直到下次启动。现在靠 step 0 做到最终一致，可以接受，但存在窗口。

**建议**：

- 守护每轮检查 `kill -0 "$MAIN_PID"`，父进程不在了就退出。
- 主循环定期检查子进程是否还在，不在就重启并记日志。
- 有了单一入口后，加上 `status` 和 `stop` 子命令。现在状态只在启动时打印一次，之后再想看只能翻日志。
- 可选：launchd 能原生解决单实例、孤儿回收和崩溃重启，代价是放弃前台 Ctrl+C 的交互。

### 5. 状态与配置

**状态目录在 `/tmp` 下**（`brook.sh:55`、`tailscale.sh:68`）

- `/private/tmp` 全局可写。脚本以 root 身份在里面截断 `RESOLVED_IPS_FILE`、追加 `KNOWN_IPS_FILE`、写 PID 文件，这些操作都会跟随符号链接。
- 本机两个目录现在是 `root:wheel 700`，没有实际暴露。风险窗口是重启清空 `/tmp` 之后到首次运行之前。
- 单用户机器上风险小，挪到 root 专属的父目录下即可。

**已知 endpoint 集合只增不减**（`brook.sh:150`、`brook.sh:517`）

- 每个发现过的 IP 永远钉在 utun101 上，并且每 2 秒被扫描一次。
- 建议记录“最近一次解析到”的时间，超期淘汰。

**sing-box 配置的运行时改写可以去掉**（`brook.sh:520-604`）

- `README-brook.md:560-571` 自己论证了：`final: brook-proxy` 时 `ip_cidr` 规则是冗余的，路由表是唯一事实来源，没有第二份清单要同步。而 step 2 恰好在维护第二份清单。
- 去掉后少约 85 行代码、`.orig` 备份、chown 往返和失败回滚；`TUN_IF` 也不必在脚本（`brook.sh:37`）和 JSON 里各写一遍。
- 如果想保留白名单，改成从模板渲染到状态目录，不动用户文件。

### 6. DNS 守护可以试试 `/etc/resolver`

macOS 支持按域名指定解析器：在 `/etc/resolver/<domain>` 放一个文件（`man 5 resolver`）。给 GP 的内部域放一个 resolver 文件，系统解析器就会直接去问 GP 的 DNS。

- 整个域通配，不用像现在这样逐个列主机名。
- 尊重 TTL。
- 不需要每 30 秒 `dig` 一遍再改 hosts、刷缓存。守护只剩“GP 连上时放文件、断开时删文件”。

需要先验证：它和 NetBird 的 DNS 接管是否冲突。这和之前关闭 Tailscale DNS 是同一类问题，所以列为“值得试”，而不是“应该做”。

### 7. 工程基础设施

- 一个 `tests/run.sh` 或 `make test` 串起 4 套测试。`record`、`t`、`is` 这几个辅助函数在 3 个测试文件里各有一份。
- 用 GitHub Actions 的 macOS runner 跑测试和 shellcheck。本机 shellcheck 0.11.0 对三个脚本共报 19 处（`shared.sh` 9、`brook.sh` 6、`tailscale.sh` 4），全部是 note 或 warning 级，没有 error。

## 三、目标结构示意

文件名可以在实施时调整，关键是职责边界：入口只管生命周期，通道模块只管自己的方案，共享库拆成可单独 `source` 的模块。

```
multiple-vpn-coexisting.sh          # 单一入口：参数解析 + 生命周期 + status / stop
multiple-vpn-coexisting-brook.sh    # 兼容包装：exec ./multiple-vpn-coexisting.sh --channel brook "$@"
multiple-vpn-coexisting-tailscale.sh
lib/
  lifecycle.sh                      # 锁、PID、看护、清理、调度
  probe.sh                          # 接口探测（aws / tencent / gp / netbird）
  route.sh                          # 保护路由对账
  dns.sh                            # GP DNS 守护
  netbird.sh                        # NetBird route scope 缓存
channels/
  brook.sh                          # channel_* 接口 + endpoint 守护 + brook 旁路
  tailscale.sh                      # channel_* 接口（ssh / advertise-routes）
tests/
  run.sh                            # 串起全部测试
  test_*.sh
```

## 四、要不要重写成常驻进程（Go / Python）

现在不值得为重写而重写。以下情况下才划算：

- 在意笔记本上这约 3% 的持续 CPU。
- 想要真正的事件驱动。
- 打算支持更多通道，或支持别的操作系统。

届时推荐 Go：单个静态二进制，没有运行时依赖，可以直接读 PF_ROUTE socket。完成第二节第 1、2 两项之后，bash 版本就是重写的规格说明，风险小很多。

## 五、建议顺序

| 顺序 | 内容 | 风险 |
|---|---|---|
| 立刻 | 三个具体问题：`sleep & wait`、补 brook 的互斥检查、按角色解析 | 低，各几行 |
| 第一轮 | 单一入口 + 通道模块；测试入口 + CI | 低到中，纯结构整理 |
| 第二轮 | 模块拆分、显式快照、主进程看护、`status` / `stop` | 中 |
| 第三轮 | `route monitor` 触发、TTL 驱动解析、状态目录、known 集合淘汰、去掉配置改写 | 中，事件驱动需先验证 |
| 可选 | `/etc/resolver`、launchd、重写 | 视需要 |

## 六、逐行标注

| 优先级 | 位置 | 问题 | 建议 |
|---|---|---|---|
| P1 | `brook.sh:711`、`tailscale.sh:512` | 前台 `sleep` 推迟 TERM trap | `sleep 86400 & wait` |
| P1 | `tailscale.sh:217-223` | 互斥检查只有单向 | 补 brook 侧检查；长期改为单一入口共用一把锁 |
| P1 | `shared.sh:526` | 解析不区分角色 | 按角色解析，`gp` 复用 DNS 守护写入 hosts 的答案 |
| P2 | `brook.sh:150`、`brook.sh:517` | known endpoint 集合只增不减 | 记录最近一次解析到的时间，超期淘汰 |
| P2 | `brook.sh:520-604` | sing-box 配置改写是冗余的 | 整步删除，或改为从模板渲染到状态目录 |
| P2 | `brook.sh:55`、`tailscale.sh:68` | 状态目录位于全局可写的 `/tmp` | 挪到 root 专属的父目录下 |
| P2 | `tests/test_endpoint_guard.sh:51-61` | 用 awk 按函数名抠函数，说明脚本不可 source | 守护逻辑移入可 source 的模块后改为 `source` |
| P3 | `shared.sh:793-794` | 隐式 hook 耦合（`command -v coexisting_guard_hook`） | 改为显式注册，或由调度器显式调用 |

## 七、验证记录与待确认项

### 已验证

均在基线版本、本机 macOS 上进行。

- **测试**：`tests/*.sh` 四套全部通过（33 + 42 + 33 + 62 = 170 条断言）。
- **TERM trap**：见第一节问题 1。复现命令：

  ```bash
  # A：前台 sleep —— 2 秒后进程仍在，且没有输出 TRAP_RAN
  /bin/bash -c 'trap "echo TRAP_RAN; exit 143" TERM; sleep 30' & sleep 1; kill -TERM $!

  # B：后台 sleep + wait —— 立即输出 TRAP_RAN 并退出
  /bin/bash -c 'trap "echo TRAP_RAN; exit 143" TERM; sleep 30 & wait' & sleep 1; kill -TERM $!
  ```

- **`dig` 与系统解析器**：

  ```bash
  dig +short broadcasthost                    # 空
  dscacheutil -q host -a name broadcasthost   # 255.255.255.255
  ```

- **互斥检查**：`grep -n tailscale multiple-vpn-coexisting-brook.sh` 无输出。
- **入口脚本重复**：“始终运行”的两段各约 60 行，`diff` 报告 29 行不同，差异集中在步骤编号和各自专属的状态输出。
- **状态目录权限**：两个目录均为 `drwx------ root wheel`；`/private/tmp` 为 `drwxrwxrwt`。
- **事件源**：`man route` 有 `monitor` 子命令；`man 5 resolver` 存在。

### 待确认

- 问题 3 尚未在 GP 连接状态下现场复现，是按代码路径和 `dig` 实验推断的。
- 接口地址变化是否也会从 routing socket 收到（预期 `RTM_IFINFO` / `RTM_NEWADDR` 会），没有实测。
- tailscale 方案是否需要 endpoint 被抢的修复。
- `/etc/resolver` 与 NetBird 的 DNS 接管是否冲突。
