# 网络排查方法论（小白版）

> 基于 AWS VPN 代理方案中遇到的真实问题总结。适用于任何"连不上网络"的场景。

## 核心心法：分层排查 + 二分定位

网络问题就像"快递送不到"，要一层层查：地址错了？路口堵了？还是收件人不在？

按这个顺序排查：

```
1. DNS 解析     → "查地址簿" → 域名能解析到 IP 吗？
2. 路由走向     → "查快递路线" → 流量走对网卡了吗？
3. TCP 连通性   → "查能不能打通电话" → 端口能连吗？
4. 应用层       → "查说话对不对" → 连上了但报什么错？
```

## 三个黄金排查命令

记住这三个，能解决 80% 的网络问题：

```bash
# 1. 查地址（DNS）—— 域名能不能解析到 IP
dig +short 某个域名

# 2. 查路线（路由）—— 流量走哪个网卡
route -n get 某个IP

# 3. 查连通（TCP）—— 端口通不通
nc -z -w 4 某个IP 端口
```

## 第一层：DNS 解析（"查地址簿"）

### 症状
- `Unknown host`
- 网页打不开
- 数据库连接报域名找不到

### 排查命令
```bash
# 查域名对应的 IP
dig +short 某个域名
nslookup 某个域名

# 查系统当前用哪个 DNS 服务器
scutil --dns | grep "nameserver\["
```

### 判断逻辑
```
dig 能解析到 IP 吗？
  → 不能：DNS 问题
      → 检查系统 DNS 是谁（scutil --dns）
      → 可能是某个 VPN 抢占了系统 DNS
      → 可能需要用特定的 DNS 服务器（如 VPN 内部 DNS）
  → 能：进入下一层
```

### 看懂输出
```
dig +short 域名
10.99.0.56       ← 有这行 = DNS 正常，IP 是这个
（空）              ← 空 = DNS 解析失败
```

### 真实案例
- **RDS 报 "Unknown host"** → `dig` 发现系统 DNS 解析不了 → 发现是 Tailscale 的 MagicDNS（`100.100.100.100`）抢了系统 DNS，它解析不了 RDS 域名
- **GP 内部网页打不开** → `dig` 解析不到 → 发现该域名是 GP 私有域名，必须用 GP 的内部 DNS（`GP_DNS_SERVERS`，见 config.sh）才能解析
- **RDS 私有 IP 公网可查** → AWS RDS 的域名是公网注册的，DNS 返回私有 IP（`10.x.x.x`）。这是 AWS 有意设计，无需 VPN DNS 也能解析到 IP，但只有能路由到该私有 IP 的网络（VPN/VPC 内）才能访问

## 第二层：路由走向（"查快递走哪条路"）

### 症状
- `Connection timed out`
- `Connection reset`
- 时通时不通
- 能 ping 通但连不上

### 排查命令
```bash
# 查某个 IP 的流量走哪个网卡
route -n get 某个IP

# 看所有路由表（看可能的路线）
netstat -rn -f inet

# 查看所有 utun 接口（VPN 的虚拟网卡）
for u in $(ifconfig | grep "^utun" | sed 's/:.*//'); do
  ip=$(ifconfig $u 2>/dev/null | grep "inet " | awk '{print $2}')
  [ -n "$ip" ] && echo "$u: $ip"
done
```

### 判断逻辑
```
流量走对网卡了吗？
  → 走错了：路由冲突
      → 有多个 VPN 时，某个 VPN 推送的网段可能覆盖了目标 IP
      → 用 host 路由（/32）覆盖网段路由（更精确的优先）
      → 命令: sudo route -n add -host 目标IP -interface 正确的网卡
  → 走对了：进入下一层
```

### 看懂输出
```
route -n get 10.99.0.56
  interface: utun8    ← 流量走这个网卡（正确）
  interface: utun5    ← 走错网卡了（被别的 VPN 截走）
  interface: en0      ← 走本地网卡（可能被 GFW 拦截）
```

### 路由优先级（重要）
- **更精确的路由优先**：host 路由（`/32`）> 网段路由（`/24` > `/16` > `/8`）> 默认路由（`/0`）
- 所以用 `route -n add -host IP`（/32）能覆盖任何网段路由
- 这是我们解决 GP 网段冲突的核心方法

### 真实案例
- **RDS Connection reset** → `route -n get 10.99.0.56` 发现走 utun5（GP）而不是 utun8（AWS VPN）→ GP 推了 `10.99.0/22` 网段冲突 → 加 host 路由 `sudo route -n add -host 10.99.0.56 -interface utun8` 修复
- **AWS VPN 连不上** → `route -n get endpoint IP` 发现走 en0（本地网卡）→ 被 GFW 拦截 → 需要走 utun101（sing-box 代理）

## 第三层：TCP 连通性（"查能不能打通电话"）

### 症状
- 连不上
- 超时

### 排查命令
```bash
# 测 TCP 端口通不通
nc -z -w 4 某个IP 端口

# ping 看网络通不通（注意：很多服务器禁 ping）
ping -c 3 某个IP

# 带代理测试（排除代理问题）
curl -x socks5h://127.0.0.1:1080 -o /dev/null -w "%{http_code}\n" https://某域名
```

### 判断逻辑
```
nc 能连上吗？
  → 不能：网络层问题
      → 回到第二层查路由
      → 检查防火墙/安全组
  → 能：网络通了，进入应用层
```

### 看懂输出
```
nc -z -w 4 10.99.0.56 5432
succeeded!          ← 通了
timed out           ← 不通
```

### 真实案例
- **验证 AWS endpoint 是否可达** → `nc -z endpoint 443` 测出来 succeeded，证明网络层通，问题在别处
- **验证 brook 代理是否正常** → `curl -x socks5h://127.0.0.1:1080 google.com` 返回 200，证明代理链路正常

## 第四层：应用层（"查说话对不对"）

### 症状
- 能连上但报错（SSL error / 认证失败 / 404 / 502）

### 排查命令
```bash
# 看详细的 HTTP 通信过程
curl -v https://某个域名

# 看 TLS 握手过程
openssl s_client -connect 某个IP:443

# 看应用日志
tail -f /tmp/aws-vpn-proxy/singbox.log
tail -f /tmp/aws-vpn-proxy/route_guard.log
```

### 判断逻辑
```
连上了但报什么错？
  → SSL error: 可能是路由到错误的服务器，或中间有代理干扰
  → 认证失败: 检查用户名密码/证书
  → 404/502: 服务端问题，不是网络问题
```

### 真实案例
- **curl google 返回 000** → 不是网络问题，是 DNS 解析到的 IP 不对（本地 DNS 被污染）
- **AWS endpoint 的 TLS 超时** → 其实是正常的，endpoint 只响应 OpenVPN 协议，不响应普通 TLS

## 完整排查流程图

```
遇到"连不上"问题：

1. dig +short 域名
   → 解析不到？→ DNS 问题（检查系统 DNS / 换 DNS 服务器）
   ↓ 能解析到 IP
2. route -n get IP
   → 走错网卡？→ 路由冲突（加 host 路由覆盖）
   ↓ 走对网卡
3. nc -z IP 端口
   → 连不上？→ 网络层问题（防火墙/安全组/VPN 没连）
   ↓ 能连上
4. curl -v / 看日志
   → 应用层错误（SSL/认证/404）
```

## 常见症状速查表

| 症状 | 第一层 dig | 第二层 route | 第三层 nc | 真正原因 | 解决方法 |
|---|---|---|---|---|---|
| Unknown host | ❌ 解析不到 | - | - | DNS 被抢占 | 关 Tailscale DNS / 用内部 DNS |
| Connection timed out | ✅ | ❌ 走错网卡 | - | 路由冲突 | 加 host 路由 |
| Connection reset | ✅ | ❌ 走错网卡 | - | 网段冲突 | 加 host 路由覆盖 |
| SSL error | ✅ | ✅ | ✅ | 中间代理干扰 | 检查代理链路 |
| 能连上但报错 | ✅ | ✅ | ✅ | 应用层 | 看应用日志 |

## 多 VPN 环境的常见坑

### 1. DNS 抢占
- 多个 VPN 都想设系统 DNS，互相覆盖
- 排查：`scutil --dns` 看当前 DNS 是谁
- 解决：关掉不需要的 VPN DNS，或用 `/etc/hosts` 固定解析

### 2. 网段冲突
- 多个 VPN 推送重叠的网段（如都推 `10.x.x.x`）
- 排查：`route -n get IP` 看走哪个网卡
- 解决：用 host 路由（`/32`）强制指向正确的网卡

### 3. 默认路由抢占
- Full Tunnel VPN 抢占 `0.0.0.0/0` 默认路由
- 排查：`netstat -rn -f inet | grep default`
- 解决：用更精确的路由覆盖，或改 VPN 配置为 Split Tunnel

### 4. 接口编号变化
- macOS 的 utun 编号按连接顺序分配，重启后会变
- 排查：`ifconfig | grep utun` 看实际编号
- 解决：保持固定的连接顺序，或动态识别接口

## 实用技巧

### 对比"正常"和"异常"
能连的时候和不能连的时候，路由表差在哪：
```bash
# 正常时
netstat -rn -f inet > /tmp/route-normal.txt
# 异常时
netstat -rn -f inet > /tmp/route-bad.txt
# 对比
diff /tmp/route-normal.txt /tmp/route-bad.txt
```

### 看流量实际走向
sing-box 日志能看到流量经没经过代理：
```bash
tail -f /tmp/aws-vpn-proxy/singbox.log
# 看是否有 "outbound/brook-proxy"（走了代理）
# 还是 "outbound/direct"（没走代理，可能被别的路由截走）
```

### 改动后要验证
改完任何配置，用三个黄金命令重新测一遍：
```bash
dig +short 域名        # DNS 还正常吗
route -n get IP        # 路由对吗
nc -z IP 端口          # 还能连吗
```

## 给小白的最后建议

1. **不要慌**，按分层顺序查：DNS → 路由 → TCP → 应用
2. **先确认现象**：是"解析不了"还是"连不上"还是"连上了但报错"
3. **一次只改一个东西**，改完测一次，避免引入新问题
4. **善用日志**：`tail -f` 看各种日志，能看到实际发生了什么
5. **记住三个黄金命令**：`dig` / `route -n get` / `nc -z`
