# AWS VPN Proxy & Multi-VPN Coexistence

Created by GLM5.2, reviewed/refactored by Kimi K3, GLM5.3/GLM5.4, and Qwen4-35B-A3b.

## The Problem

Using AWS Client VPN from mainland China to reach a corporate intranet and RDS databases
means facing two core obstacles:

1. **GFW blocking**: the AWS VPN endpoint (`cvpn-endpoint-xxxxxxxxxxxx`, UDP 443) cannot
   be reached directly from mainland China
2. **Side effects of global proxying**: FlClash TUN mode with global proxy does bypass
   the GFW, but it hijacks all traffic, which causes:
   - tools like the pi coding agent losing network access
   - conflicts with the AWS VPN's own TUN interface, making the VPN unstable
   - DNS resolution chaos (RDS reports "Unknown host")
   - routing table conflicts and RDS connection timeouts

3. **Multi-VPN subnet conflicts** (discovered later): when GlobalProtect (GP), AWS VPN,
   and Tencent Cloud OpenVPN are connected at the same time, the subnets GP pushes
   overlap with the AWS RDS / Tencent Cloud DB subnets and hijack DB traffic

## The Solution

**sing-box surgical TUN + brook socks5 UDP relay + route guard**: only the packets
addressed to the AWS VPN endpoint are steered into the proxy channel (they carry the
whole AWS VPN tunnel — see the tunnel-in-tunnel model below); everything outside the
tunnel goes direct with zero interference — and subnet conflicts between multiple VPNs
are repaired automatically.

### Architecture

```
Mac
├─ Everyday browsing / coding agent →  en0 direct (zero interference)
├─ AWS endpoint UDP 443      →  utun101(sing-box) → brook(1080) → VPS → AWS   ← outer channel
├─ AWS VPN Client            →  stable connection (utun8*)
├─ RDS 10.99.0.56:5432       →  inner layer rides utun8* (the VPN tunnel) → AWS private network;
│                               once encapsulated by the AWS VPN it travels as the outer
│                               packet over the channel above
├─ Tencent Cloud DB 10.x.x.x →  Tencent Cloud VPN (utun10*)
└─ GlobalProtect (utun5*)    →  customer/corporate VPN (coexists with this scheme)

(* utun numbers are examples only; the scripts probe them live, so a different
   connection order still works)

VPS (public IP, example 203.0.113.10)
└─ brook WSS server v20260101 (127.0.0.1:9999, exposed via a reverse proxy)
```

### The tunnel-in-tunnel model: what does utun101 actually carry?

This is the easiest part of the whole scheme to misunderstand: **intranet business
traffic such as RDS never enters utun101 directly**. From start to finish, utun101 only
ever sees one thing — the public IP of the AWS endpoint. The packet's real path, hop by hop:

```
DBeaver / application
   │ destination: 10.99.0.56:5432 (RDS private IP)
   ▼ [routing table] RDS /32 route → the AWS VPN's own tunnel interface (e.g. utun8)
utun8 —— the AWS VPN Client's OpenVPN interface: RDS traffic is encrypted/encapsulated here;
   │    the outer packet's destination becomes the endpoint's public IP:443/udp (e.g. 18.141.127.172)
   ▼ [routing table] /32 host route for the endpoint IP → utun101
utun101 —— sing-box TUN: only ever sees tunnel outer packets (final: brook-proxy → all of them ride the brook channel)
   ▼ socks5 (with UDP ASSOCIATE)
brook(1080) → VPS → AWS endpoint
```

The two layers are independent, each responsible for its own stretch:

| Layer | Traffic | Route taken | Who's responsible |
|---|---|---|---|
| Inner (business) | application ↔ RDS `10.99.0.56:5432` | the AWS VPN's own utun8 | routes pushed by AWS VPN Client + this scheme's route guard (so GP can't steal them) |
| Outer (tunnel transport) | OpenVPN-encapsulated packets ↔ endpoint public IP:443/udp | utun101 → brook → VPS | this script's /32 host routes; sing-box forwards everything that entered (`final: brook-proxy`) |

Inner traffic cannot be accidentally proxied by sing-box: no RDS / private subnet in the
routing table points at utun101, and the sing-box config also has an
`ip_is_private: true → direct` fallback. Private-subnet conflicts (GP stealing RDS, and
the like) are handled by the route guard daemon with /32 protected routes and have
nothing to do with utun101.

(For who maintains each [routing table] hop in the diagram, and what the sing-box config
is actually responsible for, see FAQ Q3.)

### Key techniques

| Technique | Notes |
|---|---|
| `auto_route: false` | the sing-box TUN does **not grab the default route**; it only handles traffic routed into it |
| Host routes | pointing the AWS endpoint IPs at utun101 achieves surgical traffic steering |
| Tunnel-in-tunnel | intranet traffic such as RDS rides the AWS VPN's own utun and, once encapsulated by OpenVPN, **passes through utun101 as the outer packet**; utun101 never touches any private subnet (see "The tunnel-in-tunnel model") |
| brook UDP relay | brook's socks5 **supports UDP ASSOCIATE**, so it can forward OpenVPN's UDP 443 data channel |
| Remote DNS resolution | the endpoint hostname is resolved remotely via brook, avoiding GFW DNS pollution |
| Config used as it is | the script never rewrites the config: with `final: brook-proxy` (see FAQ Q3) the routing table alone decides what gets proxied, so an `ip_cidr` allowlist in the config could never change an outcome — the file is only validated (`sing-box check`) at startup |
| `remote-random-hostname` | the AWS endpoint uses a random prefix each time and its IPs are dynamic; the script resolves them dynamically through the socks5h proxy |
| Route guard daemon | woken by every routing-table change (`route -n monitor`, a 30 s fallback poll) and repairs the protected routes automatically when GP or others take over (supports domains, so IP changes are followed too) |
| Endpoint guard | the OpenVPN client receives `redirect-gateway def1` and, on EVERY (re)connect, adds an anti-loop host route for the dialed endpoint IP via the original gateway (en0) — stealing it from utun101; the GFW then drops the direct endpoint packets and the client dies on its pushed `ping-restart 20` (~25 s reconnect cycle with a fresh SSO challenge). Worse, the client's route and ours can COEXIST in the table while `route get` shows only ours — so a dedicated guard (its own fast loop, woken by the routing-table change itself; until its monitor has delivered an event it polls every `ENDPOINT_REPIN_INTERVAL` seconds, default 2, and once trusted it idles at most `ENDPOINT_QUIET_INTERVAL` seconds) inspects the ROUTE TABLE itself, purges every route for a known endpoint IP, and re-pins exactly one on utun101; endpoint IPs are also re-discovered via brook every `ENDPOINT_REFRESH_INTERVAL` seconds (default 120) |
| Brook upstream bypass | `redirect-gateway def1` covers the whole IPv4 space except the endpoint /32 — including the brook client's own upstream (WSS to the VPS), dragging the tunnel's transport into the tunnel (a loop) and starving the data channel. The guard pins brook's established upstream peers back to the PHYSICAL default gateway (`route get default` — def1 outranks the default route but never replaces it), keeping the outer channel alive for the whole session. The pin exists **only while those /1 routes are installed** and is released as soon as they are gone: a standing static route would outlive a DHCP address change (e.g. after a router reboot) still bound to the interface's old address, after which every connection to the VPS fails locally with `EADDRNOTAVAIL` and the whole brook channel stays dead until the script is stopped. While pinned, the route is re-created whenever the physical path (interface, gateway, or interface address) changes |
| RTM_MISS silencing | the route monitor delivers the kernel's per-dial "no route" events too; Go programs dialing AAAA records on an IPv4-only network produce one per attempt and wake the guards near-constantly. `/etc/hosts` pins of the affected names (the WSS endpoint, `dns.google`) suppress the AAAA lookups at the source — see "When the guard wakes every second: RTM_MISS storms and /etc/hosts pins" |

### Dead ends already explored (so you don't have to)

| Attempt | Why it doesn't work |
|---|---|
| OpenVPN `http-proxy` / `socks-proxy` | TCP only, but the endpoint is UDP 443 |
| proxychains4 | hooks only TCP `connect()`; UDP is not proxied |
| FlClash TUN + various DNS configs (fake-ip / redir-host / nameserver-policy) | global hijacking conflicts with the VPN TUN and cuts off the coding agent's network |
| AWS endpoint on TCP 443 | tested: this endpoint has **no TCP**, UDP only |
| Relying only on a `domain_suffix` rule | the AWS VPN Client connects by IP and sniffing can't see a domain; the /32 host routes (and `final: brook-proxy`) are what make the IP dials work |
| Hardcoding endpoint IPs | AWS adds and removes ENIs; IPs change. Dynamic resolution + dynamic config writes are required |

## Usage

### Prerequisites

1. **sing-box binary in the repo root**: the binary is not committed (about 50 MB, already
   in `.gitignore`); download it manually on first use (1.13.14, darwin-arm64):

   ```bash
   curl -L -o /tmp/sing-box.tar.gz https://github.com/SagerNet/sing-box/releases/download/v1.13.14/sing-box-1.13.14-darwin-arm64.tar.gz
   tar -xzf /tmp/sing-box.tar.gz -C /tmp
   cp /tmp/sing-box-1.13.14-darwin-arm64/sing-box .
   chmod +x sing-box && ./sing-box version   # should print 1.13.14
   ```

2. **sing-box config in the repo root**: it ships with the repo (`sing-box-aws-vpn.json`,
   committed) and works as is — no copy step, no secrets in it. The script never rewrites
   the file; it is only validated at startup (`sing-box check`). If you ever check out an
   older revision (whose script still injected the endpoint IPs), do not commit that
   change — it would carry the real endpoint IPs
3. **Brook** running (Mac GUI client `v20210701`, listening on `127.0.0.1:1080` socks5 / `8010` http)
4. **Tailscale DNS disabled**: uncheck "Use Tailscale DNS settings" in the Tailscale Mac
   client (otherwise its MagicDNS `100.100.100.100` can't resolve RDS and reports
   SERVFAIL). Tailscale itself can stay on all the time
5. The brook server on the VPS is running normally (v20260101)
6. **python3** on PATH — the script parses the DNS-over-HTTPS JSON replies with it
   (ships with the Xcode Command Line Tools; the script checks for it at startup and
   fails fast with a clear message when it is missing)

### Quick start

```bash
# Office network (no need to proxy the AWS VPN; VPN coexistence management only)
sudo bash ./multiple-vpn-coexisting.sh                     # --channel is only needed with --proxy-for-aws-vpn

# Home network (needs to proxy the AWS VPN endpoint)
sudo bash ./multiple-vpn-coexisting.sh --channel brook --proxy-for-aws-vpn
```

> - `--proxy-for-aws-vpn` defaults to `false` (no proxy), suitable for direct connection
>   on an office network
> - On a home network (behind the GFW), add this flag to enable proxy mode (brook + sing-box)
> - Without proxy mode, the script still runs the protected-route repair + GP DNS guard
> - On startup the script automatically `cd`s to its own directory (`./sing-box`,
>   `./sing-box-aws-vpn.json` are referenced by relative paths), so it can be run from
>   any directory.

**Recommended connection order** (avoids route conflicts):
1. Connect GlobalProtect first (if any)
2. Then run `sudo bash ./multiple-vpn-coexisting.sh --channel brook`
3. Finally connect the AWS VPN Client + Tencent Cloud OpenVPN

> Even if the order gets mixed up, the route guard repairs the conflicts automatically.

### What the script does automatically

The script always runs VPN coexistence management (protected-route repair + GP DNS
guard); with `--proxy-for-aws-vpn` it additionally starts the proxy:

**Proxy mode (steps 0–5)**:
0. **Clean up the previous run's leftovers** (kill the old sing-box + remove old routes, idempotent)
1. **Resolve the current AWS endpoint IPs** (remotely via brook socks5h to avoid GFW pollution; collects ≥3 unique IPs)
2. **Validate the sing-box config as it is** (`sing-box check`; the file is never rewritten — with `final: brook-proxy` the routing table is the single source of truth, see FAQ Q3)
3. **Start the sing-box TUN** (utun101, auto_route=false)
4. **Add endpoint host routes** → utun101
5. **Verify endpoint reachability** (TCP probe on port 443)

**VPN coexistence management (steps 6–8, always running)**:
6. **Start the route guard daemon** (woken by routing-table changes, polling at most 30 s apart; repairs protected-route conflicts, probing target interfaces live each round)
7. **Repair the protected routes once immediately** (if the AWS VPN isn't connected yet, the guard repairs them automatically once it is)
8. **Start the DNS guard daemon** (woken by routing-table changes and otherwise every 30 seconds; while GP is connected it drops one `/etc/resolver` file per internal domain naming GP's DNS servers, and removes them once GP drops)

After startup, press `Ctrl+C` to exit; **routes + the GP resolver files are cleaned up and sing-box
stopped automatically** (a `trap` catches INT/TERM/EXIT, covering every exit path).

### Connecting the VPN

Once the script is running, just open the **AWS VPN Client** and connect. Once
connected, dbeaver can reach RDS.

## The two-layer failure model: resolver vs route

The script uses two mechanisms that look redundant — dropping `/etc/resolver` files and
updating the routing table with `route`. They operate at **two different stages of a
packet's journey**; a failure at either stage breaks connectivity, and for different
reasons.

### Every packet passes two gates

```
An application wants to reach a GP intranet web domain (e.g. intranet.example.corp)
        │
        ▼
[Gate 1: resolution] domain → IP     ← the /etc/resolver files act here
        │  (the system resolver asks the DNS server the domain's resolver file names)
        ▼
   Got an IP, say 10.x.x.x
        │
        ▼
[Gate 2: routing] IP → which interface  ← route acts here
        │  (consult the routing table, pick the longest-prefix match)
        ▼
   The packet leaves via utun5(GP)
```

The two gates are **completely independent**: gate 1 only answers "which IP does this
domain map to", gate 2 only answers "which interface does this IP's packet leave from".

### What each mechanism fundamentally does

| | `/etc/resolver` files | Updating the routing table `route` |
|---|---|---|
| **Layer** | DNS resolution (name→IP) | network layer (IP→interface) |
| **Problem solved** | "which IP does this domain actually map to?" | "which VPN does this IP's packet take?" |
| **Needed when** | the system's default DNS **cannot resolve** the domain | the domain resolves, but the resulting IP **gets hijacked by another VPN** |
| **Used in this script for** | `GP_INTERNAL_DOMAINS` (GP intranet sites) | `PINNED_PROTECTED_ROUTES` (RDS / Tencent Cloud DB) |
| **How it works** | a per-domain file names GP's DNS servers, so the system resolver asks GP directly — **no pinning of answers**, TTLs are honoured | add a `/32` host route so longest-prefix match **overrides** the subnet route |

### The two real scenarios in this script

**Scenario A: a GP intranet web domain (`GP_INTERNAL_DOMAINS`) → only the resolver file needed**

- The domain lives in GP's private network and **only exists in GP's DNS** (the
  tunnel DNS servers the guard auto-derives from GlobalProtect's own logs, or the
  `GP_DNS_SERVERS` override in config.sh).
- The system's default DNS doesn't know it at all → gate 1 fails outright; without an IP,
  routing never even comes into play.
- So the script drops `/etc/resolver/<domain>` files naming GP's DNS servers
  (`man 5 resolver`): the system resolver sends every query under the domain to GP
  directly.
- Once we have the IP, it's inside GP's subnet and **GP routes it by itself** — gate 2
  needs no help.

**Scenario B: AWS RDS `pos-backend-...rds.amazonaws.com` → only route needed**

- This is a public amazonaws domain; system DNS **resolves it normally**, so gate 1 is fine.
- But the resolved IP is a private one like `10.99.0.56`, and GP also pushes `10.x`
  subnets → at gate 2, GP hijacks the traffic.
- So the script adds `route -n add -host 10.99.0.56 -interface utun8`, using a `/32`
  exact route to override GP's `/16`/`/21` subnet routes (longest-prefix match wins).
- Gate 1 needs no help.

### The four combinations

Two failure points combine into four situations:

| Resolution | Routing | What's needed | Example |
|---|---|---|---|
| ✅ works | ✅ works | nothing | ordinary public websites |
| ✅ works | ❌ conflict | `route` only | RDS / Tencent Cloud DB (`PINNED_PROTECTED_ROUTES` in the script) |
| ❌ can't resolve | ✅ works | resolver file only | GP intranet sites (`GP_INTERNAL_DOMAINS` in the script) |
| ❌ can't resolve | ❌ conflict | **both the resolver file and `route`** | an intranet DB that "only GP DNS can resolve, and whose IP sits in a conflicted subnet" |

The script currently keeps the two target types configured separately, which covers
situations 2 and 3 exactly. If a target lands in situation 4, configure both: add it to
`GP_INTERNAL_DOMAINS` first (so the system can resolve an IP), then to
`PINNED_PROTECTED_ROUTES` (so the IP takes the right interface).

### One commonly confused point

A resolver file names the **DNS server to ask**, not the answer itself — it only answers
"who can resolve this domain". Once the IP is known, the system still consults the
routing table to pick an interface. So resolver files can never replace routes, and
vice versa: the route table works on IPs and doesn't care which domain an IP came from,
so it can't replace the resolver files either.

---

## Configuring protected routes (important)

The `PINNED_PROTECTED_ROUTES` array in `config.sh` (gitignored, real values never
committed; template in `config.sh.example`) defines the destinations to guard —
databases, intranet hosts, plain IPs; anything, not just databases. **Both domain and
IP formats are supported, with a role name choosing which VPN carries the traffic**:

```bash
PINNED_PROTECTED_ROUTES=(
  "my-db.cluster-xxxxx.ap-southeast-1.rds.amazonaws.com:aws"
  "my-db.cluster-yyyyy.ap-southeast-1.rds.amazonaws.com:aws"
  # Tencent Cloud DB: its subnet overlaps GP's, and GP's subnet route would steal it —
  # a forced /32 via the Tencent VPN is required
  "10.x.x.x:tencent"
)
```

### Role names (interfaces auto-detected; no more hardcoded utun numbers)

Because connecting multiple VPNs in different orders makes utun numbers drift, the
script **probes interfaces live every time** instead of hardcoding `utun8`/`utun10`/
`utun5`. The part after the colon in an entry supports:

| Role | Meaning | Detection method |
|---|---|---|
| `aws` | the AWS Client VPN interface | `lsof` finds the utun held by the `acvc-openvpn` process; falls back to `Connected via utunX` in the AWSVPNClient log |
| `tencent` | the Tencent Cloud OpenVPN Connect interface | checks the OpenVPN Connect log; falls back to `lsof` on the process |
| `gp` | the GlobalProtect interface | the interface that routes to the GP DNS servers — unless that utun belongs to another VPN: a full-tunnel push (`redirect-gateway def1`) carries GP's DNS servers too, so the AWS / Tencent tunnels and CGNAT-addressed overlays (Tailscale, NetBird) are never taken for GP; falls back to the lowest-numbered utun0–15 whose address matches the `GP_IF_IP_PATTERN` fingerprint (config.sh) |
| `netbird` | the NetBird interface | takes the NetBird IP from `netbird status` and finds the utun holding it |
| `utunN` | literal interface name (legacy, not recommended) | used as-is, no probing |
| (no colon) | defaults to `aws` | same as `aws` |

> When a VPN is down, its interface can't be detected; the guard skips that entry and
> probes again next round, repairing automatically once the VPN connects.

### NetBird-first routing

With NetBird installed (`netbird` CLI + daemon), the script automatically enables the
"NetBird first" policy, effective for both `PINNED_PROTECTED_ROUTES` and
`GP_INTERNAL_DOMAINS`:

- **Decision rule**: if an entry's key (IP or domain) falls within netbird's route scope
  (`Network:` subnets / `Domains:` domains of Selected entries in `netbird routes list`,
  including resolved IPs) and NetBird is connected → use the NetBird interface; if not
  covered or NetBird is disconnected → use the interface configured on the entry
  (`tencent`/`gp`/`aws`). In other words, **the configured role becomes a fallback, not
  a mandate**.
- **Implementation**: each guard round judges coverage from the netbird route list cache
  (`$STATE_DIR/netbird_scope.txt`, 60-second TTL) and then adds the /32 host routes as
  usual. When NetBird disconnects, the next round falls back to the original interface
  automatically, and switches back when it reconnects.
- **DNS guard**: when a domain is covered by netbird, no resolver file is
  dropped for it (that would bypass netbird DNS and pin drifting Pod IPs); netbird
  handles resolution dynamically.
- **Don't want an entry to go via NetBird?** Judging is currently global and automatic;
  to exempt individual entries, exclude them from netbird's routes in the netbird admin
  console (the decision is based precisely on the route list netbird pushes down).

### How to add a new DB

Edit `config.sh` (shared by both scripts) and add a line to the
`PINNED_PROTECTED_ROUTES` array:

```bash
"domain-or-IP:role"
```

For example:
- AWS RDS → `"xxx.cluster-xxx.ap-southeast-1.rds.amazonaws.com:aws"`
- Tencent Cloud DB → `"10.x.x.x:tencent"`
- An intranet DB via GP → `"10.y.y.y:gp"`

Then restart the script.

### How to get the IP of an RDS domain

```bash
dig +short my-db.cluster-xxxxx.ap-southeast-1.rds.amazonaws.com
# output: 10.99.0.56
```

But **configuring the domain directly is recommended** (no need to look up the IP): the
script resolves it automatically and follows along when an RDS failover changes the IP.

## Configuring the GP internal-domain DNS guard (important)

Customer GP intranet sites can only be resolved by GP's DNS; the system's default DNS
can't. The script drops one file per domain into `/etc/resolver` naming GP's DNS
servers, so the system resolver asks GP directly.

The config block in `config.sh` (real values are gitignored along with the file; the GP
interface is auto-detected, so no `GP_IF` needs configuring):

```bash
GP_DNS_SERVERS=()                      # leave empty: auto-derived from GP's own connect-time logs (override to pin)
GP_INTERNAL_DOMAINS=(
  "portal-qa.example.corp"
  "portal-dev.example.corp"
  "portal.example.corp"
)
```

### How to add a new internal domain

Edit `config.sh` (shared by both scripts) and add a line to the `GP_INTERNAL_DOMAINS`
array:

```bash
GP_INTERNAL_DOMAINS=(
  "portal-qa.example.corp"
  "another-intranet-site.example.corp"
)
```

One thing you never have to worry about: a domain whose record is a **CNAME to another
GP-internal name**. macOS chases that target outside the resolver scope — mDNSResponder
re-resolves it with the resolver owning the target's domain — so the target needs a
resolver file of its own. The guard discovers such targets by itself, every round, and
pins the ones the default resolver cannot reach; they show up in `--status` as
"(auto-discovered CNAME target)" and are pruned again once GP's DNS stops answering for
them. Listing them in the config still works (and serves as a fallback for when `dig`
is unavailable), it is just no longer required.

### How it works

**The domains are only touched while GP is actually connected** — a GlobalProtect app
merely sitting in the background does not count, and neither does another VPN that
happens to route to GP's DNS servers. With GP down nothing is written and nothing is
queried; the daemon just re-checks the interface.

- Once GP is connected, the guard drops one `/etc/resolver/<domain>` file per internal
  domain, each naming GP's DNS servers (first line: the managed marker)
- GP's tunnel DNS servers are discovered automatically: on every reconnect the gateway
  pushes a tunnel-config XML — with a `<dns>` block — into GlobalProtect's own
  connect-time logs, and the guard parses the newest block, validating every candidate
  to route via the detected GP interface. The pool can rotate across reconnects and
  this follows along; a `GP_DNS_SERVERS` entry overrides the derivation
- Every host under the domain works — not only the ones listed; TTLs are honoured, and
  the system resolver does the asking. The guard itself digs GP's DNS once per round
  (one batched query, first GP server that answers wins) to follow CNAME chains: an
  internal-only CNAME target the default resolver cannot reach gets a resolver file of
  its own, and a target GP's DNS stops answering for is pruned again
- When GP disconnects, the files are removed again: stale files would keep steering
  their domains' queries at GP's DNS (overriding the system resolver and NetBird's DNS)
  for domains this script no longer answers for. They come back once GP reconnects
- On exit, the managed files are removed — **unless GP is still connected**: a GP
  tunnel outlives the script, and while it lives its internal domains are resolvable
  only through these files, so they are kept (the next start's step 0 cleans and
  rebuilds them; stale files after a later GP drop merely mean slow timeouts for
  those domains)
- If a domain falls within netbird's route scope (NetBird connected), netbird DNS
  resolves it dynamically and the resolver file is **not** dropped
- The guards themselves are supervised: the main loop checks every daemon's pid every
  15 seconds and restarts a dead one (a warning in the main output says so), so a
  lost daemon cannot stay lost for the whole run. Stray SIGALRMs — the signal bash
  3.2's `read -t` timeout is built on, which once killed all three daemons within a
  minute of startup — are ignored inside the guards

### Why reconnecting the GP VPN does not help

When a GP intranet site stops resolving after the script exits, the reflex is to
reconnect the GP VPN — which rebuilds the tunnel (routes come back, IP dials work)
but changes nothing about DNS:

- the GP macOS client never registers its DNS with the system: while the tunnel is
  up, GP's DNS servers appear **nowhere** in `scutil --dns` — no match domains, no
  takeover of the default resolver
- every FQDN that matches no supplemental resolver goes to the DEFAULT resolver —
  the LAN's DNS plus a public fallback, which knows nothing about GP-internal names:
  NXDOMAIN again, freshly negative-cached (the reconnect does flush the DNS cache,
  but the source of the answer is unchanged)

The domain → GP-DNS mapping exists only in the `/etc/resolver` files the script
creates, so its lifecycle is tied to the script, not to the VPN: **restart the
script** (the guard recreates the files at once) — reconnecting the VPN cannot
restore it.

## When the guard wakes every second: RTM_MISS storms and /etc/hosts pins

The route monitor (`route -n monitor`) delivers **every** routing-socket message,
and `RTM_MISS: Lookup failed` — the kernel's per-dial "no route to this address"
event — is one of them. On an IPv4-only network, any program that dials an AAAA
record (Go programs like brook try the resolved addresses in order) produces one
RTM_MISS per attempt, and every reconnect/keepalive repeats it: the monitor then
wakes the guards nearly every second. Since guard supervision landed this is
harmless (each wake is a cheap round), but it is worth silencing at the source —
and it was exactly this storm that exposed the bash 3.2 SIGALRM fragility.

### Finding who dials what

```bash
# sample the monitor and extract the missed destinations
( route -n monitor & MP=$!; sleep 10; kill $MP ) > /tmp/miss.txt 2>&1
grep -A4 RTM_MISS /tmp/miss.txt | grep -E '^ [0-9a-f:]+$' | sort | uniq -c

# attribute an address: reverse DNS, then catch the owning process during a burst
dig -x <the-ipv6-address> +short
lsof -nP -i6 | grep -E 'SYN|<address-prefix>'
```

RTM_MISS events carry no pid (`pid: 0`), so attribution combines three signals:
which provider the address range belongs to, which process holds IPv6 sockets while
a burst is happening, and which configured service references that name.

### The fix: pin the name to its IPv4 in /etc/hosts

A hosts entry puts the pinned IPv4 **first** in getaddrinfo's results (macOS merges
hosts and DNS answers rather than picking one, but hosts entries lead), so the
dialer succeeds on IPv4 and never falls through to the AAAA candidates:

```bash
203.0.113.10    wss.example.com     # the brook VPS (the WSS endpoint)
8.8.8.8         dns.google          # sing-box's DoH server (public name, safe to pin)
```

Notes:

- Go programs (brook) read `/etc/hosts`, so this works for them; existing
  connections keep running and new dials pick the pin up immediately — no restart
  of brook is needed
- `dig` does **not** read `/etc/hosts` — verify with
  `dscacheutil -q host -a name <domain>` instead: the pinned IPv4 must come first
  (macOS may still append the DNS answers after it — the dialer simply never
  reaches them once IPv4 connects)
- a hosts pin is static: remember it when the server IP changes (a VPS IP rarely
  does), and when the DNS record changes on purpose
- after pinning, re-sample the monitor: the RTM_MISS rate for that name should be
  zero

## File inventory

| File | Purpose |
|---|---|
| `./sing-box` | the sing-box binary (1.13.14, darwin-arm64). **Not committed to the repo**; download on first use per "Prerequisites" |
| `./sing-box-aws-vpn.json` | sing-box config, **committed** and used as it is (only validated at startup, never rewritten; no `ip_cidr` allowlist — with `final: brook-proxy` one would be inert anyway) |
| `./vpn-coexisting-shared.sh` | **shared function library** (interface detection / protected-route repair / GP DNS guard / run lock), sourced by the entry script; sources `config.sh` from the same directory automatically |
| `./config.sh` | **user network configuration** (protected routes / GP DNS / internal domains / GP fingerprint / VPN_BASE / SG_SSH). **Gitignored, never committed**; copy from `config.sh.example` and fill in |
| `./tests/test_netbird.sh` | unit tests for the library's NetBird-first routing (mock netbird CLI; no root, no system changes), run with `bash tests/test_netbird.sh` |
| `./tests/test_endpoint_guard.sh` | unit tests for the endpoint + brook-bypass route guard of this script (mocked `route`/`netstat`/`lsof`/`curl`, every scenario under `set -euo pipefail` like the real guard subshell; no root, no system changes), run with `bash tests/test_endpoint_guard.sh` |
| `./tests/test_dns_guard.sh` | unit tests for the library's GP interface detection and its DNS guard (mocked `route`/`ifconfig`/`pgrep`/`lsof`/`dig` and a temp resolver dir; no root, no system changes), run with `bash tests/test_dns_guard.sh` |
| `./tests/test_route_guard.sh` | unit tests for one round of the library's route guard: where every protected route goes, and what a round is allowed to cost (every command mocked or counted, each round under `set -euo pipefail` like the real guard; no root, no system changes), run with `bash tests/test_route_guard.sh` |
| `./tests/test_route_events.sh` | unit tests for how the guards wait on routing-table changes (`wait_route_event`: a mock monitor plus one scenario against the real `route monitor` — an unprivileged lookup miss reports on the routing socket; no root, no system changes), run with `bash tests/test_route_events.sh` |
| `./tests/test_tailscale_channel.sh` | unit tests for the tailscale channel module: CGNAT interface detection + server-route withdrawal (mocked `ifconfig`; ssh runs the remote script locally against a fake `tailscale`; no root, no system changes), run with `bash tests/test_tailscale_channel.sh` |
| `./multiple-vpn-coexisting.sh` | the single entry point: one lifecycle — arguments, root check, shared run lock, traps, step 0, guards, status display, `--status` / `--stop`; `--channel brook` selects this variant |
| `./channels/brook.sh` | the brook channel module (sourceable): endpoint/bypass guards, endpoint discovery, the proxy steps behind the channel_* interface |
| `/tmp/vpn-coexisting/brook/` | this channel's runtime state directory (PID files, logs, resolved IPs; the run lock is shared, at `/tmp/vpn-coexisting/run.lock`) |

## Notes

- **AWS endpoint IPs can change**: AWS adds and removes ENIs. Startup re-resolves and
  pins them; the endpoint guard re-discovers via brook every 120 seconds
  (`ENDPOINT_REFRESH_INTERVAL`) and re-pins stolen routes every 2 seconds
  (`ENDPOINT_REPIN_INTERVAL`) — mid-session drift and the client's anti-loop route
  steal both recover without a restart. The known set is bounded: a pool IP that
  discovery stops re-resolving for `ENDPOINT_IP_TTL` (default 7 days — a retired ENI)
  is dropped from the pool and unpinned. If the VPN ever stops connecting entirely, a
  restart is still the quickest reset
- **Full-tunnel push (`redirect-gateway def1`)**: the endpoint pushes 0.0.0.0/1 +
  128.0.0.0/1, covering ALL IPv4 except the endpoint /32 — the brook client's upstream
  WSS would be dragged into the AWS tunnel (a loop) and the data channel would starve.
  The endpoint guard pins brook's upstream peers to the physical gateway every round
  while those routes are installed — and releases the pin once they are gone, so with
  the VPN disconnected the script leaves no static route behind — making this
  automatic; before the guard existed this exact push caused a
  connect/drop cycle every ~25 s
- **Cost of the guards**: the route guard finds out each VPN's interface and each
  domain's addresses once per round and reuses them for every protected route (it used
  to probe and dig again for each one), and answers NetBird-coverage questions in the
  shell: 17 processes per round with no VPN up, 37 with AWS, GP, Tencent and NetBird
  all connected (it was 105 and 327) — about 1.7 % of one core while idle, down from
  6 %. The endpoint guard takes one routing-table snapshot per round
  and answers every lookup from it in the shell, asking `lsof` for brook's upstream
  peers only every `BROOK_LEARN_INTERVAL` seconds (default 15) — measured at about
  1-1.5 % of one core. Endpoint discovery stops at the first request that fails or
  times out, so a degraded brook channel delays the route guard by one timeout (6 s)
  per cycle instead of five. Since the guards are woken by routing-table changes
  rather than fixed sleeps, a quiet table costs nothing beyond the fallback round
  every 30 s
- **`kill -9` cannot clean up routes**: SIGKILL doesn't fire the trap. But step 0 of the
  next startup clears leftovers, so it's safe
- **Multi-VPN subnet conflicts**: GP may push subnets that conflict with RDS/Tencent
  Cloud DBs. The route guard overrides them automatically with host /32 routes
- **Automatic interface detection**: utun numbers for AWS / Tencent Cloud / GP are never
  hardcoded anymore; a different connection order still adapts automatically
- **Tencent Cloud OpenVPN**: interface detected automatically via logs; fully
  independent of this scheme, can be used at the same time
- **Run lock**: `/tmp/vpn-coexisting/run.lock` (atomic `mkdir` lock) is shared by
  both channels — exactly one variant at a time; a stale lock is reclaimed
  automatically once its holder dies
- **Tailscale**: just uncheck "Use Tailscale DNS settings" in the Mac client; Tailscale
  itself can stay on and doesn't affect IP connectivity
- **GlobalProtect full-tunnel mode**: GP is Full Tunnel and grabs the default route. But
  this scheme's host routes have higher precedence and override it. Recommended order:
  GP → script → AWS VPN

## Troubleshooting

| Symptom | What to check |
|---|---|
| AWS VPN won't connect | whether sing-box is running, whether the endpoint IP routes point at utun101, whether brook (1080) is healthy |
| RDS "Unknown host" | Tailscale DNS not disabled, or system DNS hijacked by GP |
| RDS "Connection reset" | a GP subnet conflict is stealing RDS traffic; check the route guard log `/tmp/vpn-coexisting/brook/route_guard.log` |
| Tencent Cloud DB unreachable | whether the DB IP's /32 route was stolen by GP; add a host route manually or configure `:tencent` in `PINNED_PROTECTED_ROUTES` |
| Leftover routes after the script exits | restarting the script cleans them up; or manually `sudo route -n delete -host <IP>` |

### Viewing logs

```bash
# sing-box log
tail -f /tmp/vpn-coexisting/brook/singbox.log

# Route guard log (whether conflicts are being repaired)
tail -f /tmp/vpn-coexisting/brook/route_guard.log

# DNS guard log (whether the GP resolver files are being created/removed)
tail -f /tmp/vpn-coexisting/brook/dns_guard.log
```

## FAQ

### Q1: After AWS VPN SSO login, do subsequent requests like RDS still go through sing-box's utun101?

**They do — but not directly.** Business traffic and tunnel transport packets are two
layers, and utun101 only sees the outer one:

- **Business traffic (inner layer)**: application → the AWS VPN client's own utun
  interface (e.g. utun8; the number is probed live by the script). No RDS / private
  subnet in the routing table points at utun101, and the sing-box config has an
  `ip_is_private: true → direct` fallback — inner traffic cannot possibly be proxied by sing-box.
- **Tunnel transport traffic (outer layer)**: OpenVPN encapsulates RDS packets into UDP
  443 packets addressed to the endpoint's public IP; only this layer enters utun101 via
  the /32 host route → brook → VPS.

The precise statement: **RDS traffic "passes through utun101 after being encapsulated by
OpenVPN"; it does not travel utun101 as standalone traffic**. From start to finish,
utun101 only knows the endpoint's public IP — which is exactly the key to "zero
interference": sing-box never touches any private subnet, and private-subnet conflicts
between VPNs are left entirely to the route guard (`PINNED_PROTECTED_ROUTES` pins the
RDS /32 back to the AWS VPN interface).

(For the packet's hop-by-hop path, see "The tunnel-in-tunnel model" above.)

### Q2: So what limits RDS throughput / latency once connected?

The **double-encapsulation link** does: RDS traffic = OpenVPN (inner) + brook WSS
(outer), nested; throughput and latency are determined jointly by the Mac ↔ VPS and
VPS ↔ AWS (ap-southeast-1) links, and sing-box's UDP-over-socks5 forwarding carries a
head-of-line blocking risk (see [README-tailscale.md](README-tailscale.md) for the
comparison with the Tailscale variant). This is the price of "surgical steering, zero
interference": apart from the endpoint IPs, all other traffic is completely unaffected.
If bulk RDS pulls feel slow, the bottleneck is almost certainly this double-layer link,
not RDS itself.

### Q3: Is the /32 route that feeds endpoint packets into utun101 configured in the sing-box config? What is the sing-box config's core role?

**No.** The `/32 host route → utun101` is done by **script step 4**'s
`route -n add -host "$ip" -interface utun101`; the sing-box config on the contrary
explicitly sets `auto_route: false`, **forbidding** sing-box from touching the routing
table itself. The two divide the labor, each answering a different question:

| | Controlled by | Question answered | Mechanism |
|---|---|---|---|
| Routing table (the "front gate") | the script (`route add`) | which packets **can enter** utun101 | the macOS kernel, by longest-prefix match, sends endpoint-IP packets into the TUN device |
| sing-box config ("sorting inside the gate") | the json | how packets that entered utun101 are **forwarded next** | sing-box reads packets from the TUN → matches route rules → picks an outbound |

The sing-box config's core role consists of four blocks:

1. **`inbounds` (tun)**: brings the utun101 interface into "existence" (name, address,
   `auto_route: false`). Only responsible for "being there", not for "traffic arriving";
2. **`route.rules` (the soul)**: sorting inside the gate — `ip_is_private → direct`
   + `final: brook-proxy` define the boundary: private destinations stay direct, and
   everything else that entered the gate rides the brook channel. (An `ip_cidr`
   allowlist of endpoint IPs may still sit in the rules from older setups — it is
   harmless but unnecessary, see the corollary below.) `auto_detect_interface: true`
   keeps the direct outbound on the current default interface, avoiding direct packets
   looping back into utun101;
3. **`outbounds`**: defines the destinations — `brook-proxy`
   (socks5://127.0.0.1:1080, relying on brook's UDP ASSOCIATE to forward UDP), `direct`,
   `block`;
4. **`dns`**: resolution rules inside the gate — `amazonaws.com` suffixes resolve via
   remote DoH through brook (pollution-proof), everything else resolves locally.

**Key corollary — the routing table is the single source of truth**:

Since `final: brook-proxy`, any packet that enters utun101 is proxied — and only the
script's `/32` routes ever send packets into utun101 (`auto_route: false`). The front
gate alone decides what gets proxied, so there is no second list to keep in sync:

- The script writes no `ip_cidr` list at all — such a list would duplicate what the
  routing table already decides (any `ip_cidr` rule left over from an older setup is
  inert);
- When AWS rotates endpoint IPs mid-session, the guard pins newly appeared `/32`s
  automatically — nothing in the config has to know;
- The `ip_is_private → direct` rule keeps private destinations safe even if something
  else ever routed them into utun101.

In one sentence: **the routing table is the "ticket into the gate"; the sing-box config
trusts the gate**. `auto_route: false` plus script-managed routes still decouple
"whether sing-box is used" from "who gets proxied" — which remains the essential
difference from FlClash's global TUN mode (where sing-box grabs the default route
itself).
