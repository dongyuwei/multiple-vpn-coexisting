# Network Troubleshooting Methodology (Beginner's Guide)

> Summarized from real problems encountered with the AWS VPN proxy scheme. Applies to
> any "can't connect" scenario.

## The core approach: layered checks + binary localization

A network problem is like a "package that never arrives": check layer by layer — wrong
address? blocked road? or the recipient isn't there?

Check in this order:

```
1. DNS resolution   → "check the address book" → does the domain resolve to an IP?
2. Route direction  → "check the delivery route" → does the traffic take the right interface?
3. TCP connectivity → "check the phone line" → does the port connect?
4. Application layer → "check what's being said" → connected, but what's the error?
```

## The three golden troubleshooting commands

Remember these three; they solve 80% of network problems:

```bash
# 1. Look up the address (DNS) — does the domain resolve to an IP
dig +short some-domain

# 2. Look up the route — which interface does the traffic take
route -n get some-IP

# 3. Check connectivity (TCP) — does the port connect
nc -z -w 4 some-IP port
```

## Layer 1: DNS resolution ("checking the address book")

### Symptoms
- `Unknown host`
- Pages won't open
- Database connection reports the domain can't be found

### Commands
```bash
# Find the IP for a domain
dig +short some-domain
nslookup some-domain

# Find which DNS server the system currently uses
scutil --dns | grep "nameserver\["
```

### Decision logic
```
Does dig resolve to an IP?
  → No: DNS problem
      → check who the system DNS is (scutil --dns)
      → some VPN may have hijacked the system DNS
      → a specific DNS server may be needed (e.g. the VPN's internal DNS)
  → Yes: proceed to the next layer
```

### Reading the output
```
dig +short domain
10.99.0.56         ← this line present = DNS works, this is the IP
(empty)            ← empty = DNS resolution failed
```

### Real cases
- **RDS reports "Unknown host"** → `dig` shows system DNS can't resolve → turns out
  Tailscale's MagicDNS (`100.100.100.100`) hijacked the system DNS, and it can't resolve
  RDS domains
- **GP intranet site won't open** → `dig` can't resolve → turns out the domain is a GP
  private domain that only GP's internal DNS (`GP_DNS_SERVERS`, see config.sh) can resolve;
  note that **reconnecting the GP VPN does NOT help** — the GP macOS client never
  registers its DNS with the system (it appears nowhere in `scutil --dns`, even while the
  tunnel is up), so the only domain → GP-DNS mapping lives in the script's `/etc/resolver`
  files: restart the script instead
- **RDS private IPs are publicly queryable** → AWS RDS domains are publicly registered;
  DNS returns a private IP (`10.x.x.x`). This is intentional AWS design: the IP resolves
  without VPN DNS, but only a network (VPN/VPC) that can route to that private IP can
  actually reach it

## Layer 2: Route direction ("checking which road the delivery takes")

### Symptoms
- `Connection timed out`
- `Connection reset`
- Intermittently working
- Ping works but connections fail

### Commands
```bash
# Find which interface a given IP's traffic takes
route -n get some-IP

# See the whole routing table (the possible roads)
netstat -rn -f inet

# List all utun interfaces (the VPN virtual NICs)
for u in $(ifconfig | grep "^utun" | sed 's/:.*//'); do
  ip=$(ifconfig $u 2>/dev/null | grep "inet " | awk '{print $2}')
  [ -n "$ip" ] && echo "$u: $ip"
done
```

### Decision logic
```
Is the traffic on the right interface?
  → Wrong interface: route conflict
      → with multiple VPNs, some VPN's pushed subnet may cover the destination IP
      → a host route (/32) overrides subnet routes (the more specific wins)
      → command: sudo route -n add -host destination-IP -interface correct-interface
  → Right interface: proceed to the next layer
```

### Reading the output
```
route -n get 10.99.0.56
  interface: utun8    ← traffic takes this interface (correct)
  interface: utun5    ← wrong interface (hijacked by another VPN)
  interface: en0      ← local interface (may be blocked by the GFW)
```

### Route precedence (important)
- **More specific routes win**: host routes (`/32`) > subnet routes (`/24` > `/16` > `/8`) > default route (`/0`)
- That's why `route -n add -host IP` (/32) can override any subnet route
- This is the core technique for solving GP subnet conflicts

### Real cases
- **RDS Connection reset** → `route -n get 10.99.0.56` shows utun5 (GP) instead of
  utun8 (AWS VPN) → GP pushed `10.99.0/22` which conflicts → fixed by adding the host
  route `sudo route -n add -host 10.99.0.56 -interface utun8`
- **AWS VPN won't connect** → `route -n get endpoint IP` shows en0 (local) → blocked by
  the GFW → needs to go via utun101 (the sing-box proxy)

## Layer 3: TCP connectivity ("checking whether the phone connects")

### Symptoms
- Can't connect
- Timeouts

### Commands
```bash
# Test whether a TCP port connects
nc -z -w 4 some-IP port

# ping for basic reachability (note: many servers block ping)
ping -c 3 some-IP

# Test through the proxy (to rule the proxy in/out)
curl -x socks5h://127.0.0.1:1080 -o /dev/null -w "%{http_code}\n" https://some-domain
```

### Decision logic
```
Does nc connect?
  → No: network-layer problem
      → go back to layer 2 and check routing
      → check firewall/security groups
  → Yes: network is fine, proceed to the application layer
```

### Reading the output
```
nc -z -w 4 10.99.0.56 5432
succeeded!          ← connected
timed out           ← not connected
```

### Real cases
- **Verifying the AWS endpoint is reachable** → `nc -z endpoint 443` succeeded, proving
  the network layer is fine and the problem is elsewhere
- **Verifying the brook proxy works** → `curl -x socks5h://127.0.0.1:1080 google.com`
  returned 200, proving the proxy chain works

## Layer 4: Application layer ("checking whether what's said is right")

### Symptoms
- Connects but reports errors (SSL error / auth failure / 404 / 502)

### Commands
```bash
# See the full HTTP conversation
curl -v https://some-domain

# Watch the TLS handshake
openssl s_client -connect some-IP:443

# Read the application logs
tail -f /tmp/vpn-coexisting/brook/singbox.log
tail -f /tmp/vpn-coexisting/brook/route_guard.log
```

### Decision logic
```
Connected, but what's the error?
  → SSL error: possibly routed to the wrong server, or a proxy is interfering
  → auth failure: check username/password/certificate
  → 404/502: a server-side problem, not a network problem
```

### Real cases
- **curl to google returned 000** → not a network problem; DNS resolved to a wrong IP
  (local DNS polluted)
- **TLS timeout to the AWS endpoint** → actually normal: the endpoint only speaks the
  OpenVPN protocol, not plain TLS

## The complete troubleshooting flow

```
Facing a "can't connect" problem:

1. dig +short domain
   → doesn't resolve? → DNS problem (check system DNS / switch DNS servers)
   ↓ resolves to an IP
2. route -n get IP
   → wrong interface? → route conflict (add a host route to override)
   ↓ right interface
3. nc -z IP port
   → won't connect? → network-layer problem (firewall/security group/VPN down)
   ↓ connects
4. curl -v / read the logs
   → application-layer error (SSL/auth/404)
```

## Quick symptom reference

| Symptom | Layer 1 dig | Layer 2 route | Layer 3 nc | Real cause | Fix |
|---|---|---|---|---|---|
| Unknown host | ❌ doesn't resolve | - | - | DNS hijacked | disable Tailscale DNS / use internal DNS |
| Connection timed out | ✅ | ❌ wrong interface | - | route conflict | add a host route |
| Connection reset | ✅ | ❌ wrong interface | - | subnet conflict | add an overriding host route |
| SSL error | ✅ | ✅ | ✅ | proxy interference | check the proxy chain |
| Connects but errors | ✅ | ✅ | ✅ | application layer | read the app logs |

## Common pitfalls in multi-VPN environments

### 1. DNS hijacking
- Multiple VPNs all want to set the system DNS and overwrite each other
- Diagnose: `scutil --dns` shows who the current DNS is
- Fix: turn off the DNS of VPNs you don't need, or pin resolutions in `/etc/hosts`

### 2. Subnet conflicts
- Multiple VPNs push overlapping subnets (e.g. both push `10.x.x.x`)
- Diagnose: `route -n get IP` shows which interface is used
- Fix: force the correct interface with a host route (`/32`)

### 3. Default route hijacking
- A full-tunnel VPN grabs the `0.0.0.0/0` default route
- Diagnose: `netstat -rn -f inet | grep default`
- Fix: override with more specific routes, or change the VPN config to split tunnel

### 4. Interface number changes
- macOS assigns utun numbers by connection order; they change after a restart
- Diagnose: `ifconfig | grep utun` shows the actual numbers
- Fix: keep a fixed connection order, or detect interfaces dynamically

## Practical tips

### Compare "working" vs "broken"
When it works and when it doesn't, where do the routing tables differ:
```bash
# Working
netstat -rn -f inet > /tmp/route-normal.txt
# Broken
netstat -rn -f inet > /tmp/route-bad.txt
# Compare
diff /tmp/route-normal.txt /tmp/route-bad.txt
```

### Watch where traffic actually goes
The sing-box log shows whether traffic passed through the proxy:
```bash
tail -f /tmp/vpn-coexisting/brook/singbox.log
# look for "outbound/brook-proxy" (went through the proxy)
# vs "outbound/direct" (didn't; possibly hijacked by another route)
```

### Verify after every change
After changing any config, re-run the three golden commands:
```bash
dig +short domain        # does DNS still work
route -n get IP          # is the route right
nc -z IP port            # does it still connect
```

## Final advice for beginners

1. **Don't panic**; check layer by layer: DNS → route → TCP → application
2. **Pin down the symptom first**: "can't resolve" vs "can't connect" vs "connects but errors"
3. **Change one thing at a time**, and test after each change to avoid introducing new problems
4. **Use the logs**: `tail -f` on the various logs shows what's actually happening
5. **Remember the three golden commands**: `dig` / `route -n get` / `nc -z`
