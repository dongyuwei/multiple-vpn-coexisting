# AWS VPN Proxy & Multi-VPN Coexistence (Tailscale variant)
Created by Kimi K3, refactored by DeepSeek V4 Pro.

A dependency-free version of the brook variant (the brook + sing-box
scheme): uses **Tailscale subnet routes** to proxy the AWS Client VPN endpoint
precisely, so the Mac no longer needs the sing-box binary or the brook client.

> The problem background (GFW blocking / multi-VPN subnet conflicts), the two-layer
> failure model (resolver vs route), and how protected routes and the GP DNS guard work are
> all identical to the brook variant — see [README-brook.md](README-brook.md); this
> document does not repeat them.

## Comparing the two schemes

### Architecture difference

```
brook variant:     AWS endpoint UDP 443 → utun101(sing-box) → brook socks5(1080) → VPS → AWS
Tailscale variant: AWS endpoint UDP 443 → utunX(tailscaled) → WireGuard tunnel      → SG node → AWS
```

| Dimension | brook + sing-box variant | Tailscale variant |
|---|---|---|
| Components on the Mac | sing-box (creates utun101) + brook client | tailscaled only (already resident; zero additions) |
| Components on the server | brook WSS server | tailscaled (reuses the existing SG node, doubles as exit node) |
| Proxy protocol | socks5 (UDP ASSOCIATE forwards UDP) | WireGuard (native L3 IP forwarding + NAT) |
| UDP 443 data channel | UDP-over-socks5 encapsulation, head-of-line blocking risk | native UDP end to end, better suited to OpenVPN |
| Remote endpoint resolution | curl through the brook socks5h to dns.google (1 proxy request per round) | one ssh batch-digs on the SG (10 random-prefix hostnames, 1 login) |
| Surgical steering | script adds /32 `route add` → utun101 manually | SG `advertise-routes` + Mac `accept-routes`; tailscaled installs the /32s automatically |
| Route cleanup | script removes local routes + kills sing-box | remote withdraws advertised routes (1 ssh); tailscaled removes local routes automatically |
| Third-party dependencies | none (fully self-hosted) | the Tailscale control plane (coordination server) + passwordless ssh to SG |
| Manual steps | none | each new /32 needs admin approval → configure ACL `autoApprovers` once and it's hands-off |
| MTU | sing-box TUN 1500 | Tailscale utun 1280; more pronounced with double encapsulation; add `mssfix` to OpenVPN if needed |
| Config file | requires generating the sing-box config dynamically (atomic write + validation + .orig restore) | no config file |

### Pros and cons in brief

**Tailscale variant advantages**
- Removes two moving parts on the Mac (sing-box / brook); smaller failure surface; no config-generation step
- Native UDP forwarding: better OpenVPN data-channel performance/stability
- Server side reuses an already-resident tailscale node; no brook WSS to maintain
- WireGuard encryption + mutual trust within the tailnet

**Tailscale variant costs**
- Depends on the Tailscale control plane being reachable (verified reachable from this machine to SG; if the network blocks WireGuard/the coordinator, it won't work — brook TCP/WSS resists blocking better)
- Needs passwordless ssh to SG (for resolution + route management; a tailscale IP is recommended, **not a MagicDNS name** — Tailscale DNS was disabled on this machine per the README, so MagicDNS names don't resolve)
- First-time `autoApprovers` setup (otherwise every endpoint IP change requires clicking approve in the admin console)

**Conclusion**: when the Tailscale control plane is reachable and you have ssh access to
the SG node, prefer the Tailscale variant (simpler, better UDP); fall back to the brook
variant when the network blocks Tailscale. The two scripts are **mutually exclusive**,
they must not run simultaneously (each checks for the other's run lock).

## Architecture

```
Mac
├─ Everyday browsing / coding agent →  en0 direct (zero interference)
├─ AWS endpoint UDP 443      →  tailscale utun → WireGuard → SG node → AWS   ← outer channel
├─ AWS VPN Client            →  stable connection (utun*)
├─ RDS 10.99.0.56:5432       →  inner layer rides the AWS VPN tunnel (utun*) → AWS private network;
│                               once encapsulated by OpenVPN it travels as the outer
│                               packet over the channel above
├─ Tencent Cloud DB 10.x.x.x →  Tencent Cloud VPN (utun*)
└─ GlobalProtect (utun*)     →  customer/corporate VPN (coexists with this scheme)

(* utun numbers are probed live by the script; no exit node is enabled on this machine,
   only the endpoint /32s go via SG)

SG node (tailscale name vultr, 100.x.x.x)
└─ tailscaled: exit node + subnet router (ip_forward/NAT reused from the exit node's setup)
```

> Same principle as the brook variant: intranet business traffic such as RDS **never
> directly enters** the tailscale utun; tailscale only carries the OpenVPN tunnel's
> outer transport packets. For the hop-by-hop path and the inner/outer two-layer model,
> see the "tunnel-in-tunnel model" and FAQ in [README-brook.md](README-brook.md).

## How it works in detail

### Core mechanism: let tailscaled install the routes for you

The brook variant maintains three moving parts locally: the sing-box TUN (utun101) +
manual `route add` + sing-box routing rules. This scheme delegates "surgical steering"
entirely to Tailscale's **subnet routes** mechanism, and the whole flow is one
declaration chain:

```
① The script sshes to SG and batch-resolves the endpoint's current IPs (≥3 of them)
② The script merges those IPs' /32s three-way into SG's advertise-routes: tailscale set --advertise-routes=...
③ The control plane approves (autoApprovers approves instantly; otherwise an admin clicks manually)
④ The local tailscaled (accept-routes=true) installs those /32s into the system routing
   table → tailscale utun
⑤ OpenVPN's endpoint traffic now goes via WireGuard → SG → NAT → AWS
```

In other words, what the brook variant's "script step 4 manual `route add`" does (the
"front gate / sorting inside the gate" division is in the
[README-brook.md](README-brook.md) FAQ Q3) is done by tailscaled here, and **the script
only manipulates the server-side declaration list**.

Another essential difference from the brook variant: this scheme has **no "front gate +
sorting inside the gate" two layers**. WireGuard is pure L3 forwarding; once a packet
enters the tailscale utun it goes straight to SG — no application-layer rules decide
"proxy or direct". The "who gets proxied" decision lives entirely in "which /32s are
declared and approved".

### What the five steps do (proxy mode, steps 0–4)

| Step | What it does | Key point |
|---|---|---|
| 0 Cleanup | withdraw the /32s the server declared last time + generic cleanup (guards / resolver files / protected routes) | a previous `kill -9` exit leaves SG still advertising old routes; only withdraws what's recorded in `$ADVERTISED_FILE` as "added by this script"; all other declarations (including the exit node's 0.0.0.0/0) are preserved |
| 1 Resolve | **one ssh** batch-resolves remotely | generates 10 random-prefix hostnames and carries them all to SG in one go; a remote loop `dig`s (dns.google DoH fallback without dig); stops early once 3 distinct IPs are collected |
| 2 Declare | three-way merge updates advertise-routes | `(server's current − what this script added last time) + newly resolved`; existing order preserved, so nobody else's routes get removed by mistake |
| 3 Take effect | wait for routes, **two-level verification** (up to 90 seconds) | control-plane view: `status --json`'s `PrimaryRoutes` covers all /32s (**stuck here means stuck on manual admin approval**); OS view: `route -n get` confirms the tailscale utun (the utun whose inet address falls in the CGNAT range 100.64.0.0/10 is the tailscale interface) |
| 4 Probe | a real OpenVPN first-packet handshake | UDP is connectionless, so an `nc -uz` empty-packet probe proves nothing; crafting `P_CONTROL_HARD_RESET_CLIENT_V2` (0x38) and receiving `HARD_RESET_SERVER` confirms the **entire path** (local → tailscale → SG → NAT → endpoint UDP 443) is reachable; inconclusive when tls-crypt silently drops — defer to the actual VPN Client connection |

(Steps 5–7 are identical to the brook variant: the protected-route guard and the GP
internal-domain DNS guard are woken by routing-table changes and poll at most every
30 s; see `vpn-coexisting-shared.sh`.)

### Two easily missed details

- **The ssh management channel itself rides the tailnet**: `SG_SSH` should be a
  tailscale IP (100.x). When GP / Tencent Cloud hijack the public routes, or the GFW
  interferes with the public internet, the script's management channel to SG stays
  stable — management and data share the same WireGuard tunnel.
- **ssh executes as the real user**: after sudo the script is root, and a direct ssh
  would use `/var/root/.ssh`, voiding all the passwordless setup. `sg_ssh` uses
  `sudo -u $SUDO_USER` and restores `HOME` / `SSH_AUTH_SOCK`, reusing the real user's
  keys and agent.

## Key techniques

| Technique | Notes |
|---|---|
| `advertise-routes` | the SG node declares to the control plane "these /32s can be forwarded through me"; only appends this script's own /32s, never touches existing routes (including exit-node advertisements) |
| No exit node | the Mac doesn't select an exit node; default traffic / GP / Tencent Cloud are completely unaffected, only the endpoint /32s go via SG |
| `accept-routes` | the Mac-side switch for accepting subnet routes; the script enables it automatically (`tailscale set --accept-routes=true`) |
| `autoApprovers` | one-time ACL config: `"routes": {"0.0.0.0/0": ["your-email"]}`, so new /32s are approved automatically without manual work |
| Batch resolution over ssh | generates 10 random-prefix hostnames locally and carries them all to SG in **one ssh** for a remote dig loop (dns.google DoH fallback without dig); stops early once 3 IPs are collected |
| UDP OpenVPN probe | crafts the `P_CONTROL_HARD_RESET_CLIENT_V2` first packet; a `HARD_RESET_SERVER` reply confirms UDP 443 is alive (an `nc -uz` empty-packet probe proves nothing; TCP probing is fallback only) |
| Single-session operations | resolution / withdrawal are both **1 ssh login**: the remote `bash -s` reads prefs → computes the diff → writes back within one session |
| Route / DNS guards | identical to the brook variant (both woken by routing-table changes with a 30 s fallback poll; while GP is connected the DNS guard drops one `/etc/resolver` file per internal domain naming GP's DNS servers, and removes them once GP drops; internal-only CNAME targets are discovered and pinned by themselves; the main loop restarts dead guards — see the brook doc) |

## Usage

### Prerequisites

1. **Tailscale logged in** (`BackendState=Running`) and **no exit node enabled** (the script detects and warns)
2. **The SG node is a tailscale node**: already being an exit node suffices (it proves `ip_forward`/NAT are configured)
3. **Passwordless ssh to SG**: configure `SG_SSH` in config.sh (a tailscale IP recommended, e.g. `root@100.x.x.x`; do not use a MagicDNS name, see above)
   The corresponding HOST, ssh IdentityFile, and ssh User are already configured in ~/.ssh/config.
4. **ACL configured with `autoApprovers`** (admin → ACLs):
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

5. **Tailscale DNS disabled** (same as the brook variant, to prevent MagicDNS hijacking
   system DNS and causing RDS SERVFAIL — see [README-brook.md](README-brook.md))

### Quick start

```bash
# Office network (no need to proxy the AWS VPN; VPN coexistence management only)
sudo bash ./multiple-vpn-coexisting.sh                     # --channel is only needed with --proxy-for-aws-vpn

# Home network (needs to proxy the AWS VPN endpoint)
sudo bash ./multiple-vpn-coexisting.sh --channel tailscale --proxy-for-aws-vpn
```

> - `--proxy-for-aws-vpn` defaults to `false` (no proxy), suitable for direct connection
>   on an office network
> - On a home network (behind the GFW), add this flag to enable proxy mode (Tailscale subnet routes)
> - Without proxy mode, the script still runs the protected-route repair + GP DNS guard

**Recommended connection order** (same as the brook variant): GP first → this script →
finally AWS VPN Client + Tencent Cloud OpenVPN. Even if the order gets mixed up, the
guard repairs automatically.

### What the script does automatically

The script always runs VPN coexistence management (protected-route repair + GP DNS
guard); with `--proxy-for-aws-vpn` it additionally starts the proxy:

**Proxy mode (steps 0–4)**:
0. **Clean up the previous run's leftovers** (kill old guards + remove stale resolver files + withdraw the server's old routes, idempotent)
1. **Batch-resolve endpoint IPs over ssh** (1 login, remote dig on SG)
2. **Update SG advertise-routes** (read prefs → merge: keep existing − withdraw old + add new → write back)
3. **Wait for routes to take effect** (`autoApprovers` approves instantly; otherwise prompts to approve in admin, waits up to 90 seconds)
4. **UDP OpenVPN handshake probe** (confirms endpoint UDP 443 is alive)

**VPN coexistence management (steps 5–7, always running)**:
5. **Start the route guard daemon** (repairs protected-route conflicts every 5 seconds)
6. **Repair the protected routes once immediately**
7. **Start the DNS guard daemon** (while GP is connected it drops one `/etc/resolver` file per internal domain naming GP's DNS servers, and removes them once GP drops; internal-only CNAME targets get pinned automatically)

`Ctrl+C` exit cleans up automatically: withdraws the server /32s (1 ssh; tailscaled
removes the local routes automatically) + removes protected routes + the GP resolver
files (kept while GP stays connected, since its internal domains resolve only
through them; the next start cleans and rebuilds them).

After startup, open the **AWS VPN Client** and connect.

## Troubleshooting

| Symptom | What to check |
|---|---|
| Step 1 reports ssh failure | passwordless login configured? `SG_SSH` using a MagicDNS name (should be a tailscale IP) |
| Step 3 burns the full 90 seconds | `autoApprovers` not configured/effective; approve the SG node manually in admin → Machines |
| Step 4 UDP probe gets no response | the endpoint may have tls-crypt enabled (silent drop); defer to the actual VPN Client connection |
| Lag once the VPN connects | Tailscale MTU 1280 with double encapsulation; add `mssfix` to the OpenVPN config |
| RDS "Unknown host" | Tailscale DNS not disabled, or system DNS hijacked by GP |
| RDS "Connection reset" | GP subnet conflict; check `/tmp/vpn-coexisting/tailscale/route_guard.log` |

### Viewing logs

```bash
tail -f /tmp/vpn-coexisting/tailscale/route_guard.log   # route guard
tail -f /tmp/vpn-coexisting/tailscale/dns_guard.log     # DNS guard
```

## Notes

- **Mutually exclusive with the brook variant**: both channels share one run lock
  (`/tmp/vpn-coexisting/run.lock`), so exactly one variant — of either channel — can
  run at a time; the entry refuses any second start structurally
- **Endpoint IPs change**: re-running the script completes the whole
  "resolve → advertise → auto-approve → take effect" loop automatically
- **`kill -9` safe**: an abnormal exit that didn't withdraw server routes is handled —
  the next startup's step 0 withdraws the old ones before adding new ones
- **Exit cleanup can be disabled with `CLEANUP_SERVER_ROUTES=0`** (keeps server-side
  routes; the next startup still withdraws old ones before adding new ones)
- **Total ssh sessions**: 4 at startup (1 check + 1 resolve + 2 route updates), 1 at exit cleanup

## File inventory

| File | Purpose |
|---|---|
| `./vpn-coexisting-shared.sh` | **shared function library** (interface detection / protected-route repair / GP DNS guard / run lock), sourced by the entry script; sources `config.sh` from the same directory automatically |
| `./config.sh` | **user network configuration** (protected routes / GP DNS / internal domains / GP fingerprint / VPN_BASE / SG_SSH). **Gitignored, never committed**; copy from `config.sh.example` and fill in |
| `./multiple-vpn-coexisting.sh` / `./channels/tailscale.sh` | the single entry point (one lifecycle + shared run lock + `--status` / `--stop`; `--channel tailscale` selects this variant) and the tailscale channel module (ssh batch resolution + advertise-routes management + UDP probe behind the channel_* interface) |
| `/tmp/vpn-coexisting/tailscale/` | this channel's runtime state directory (PID files, logs, resolved IPs, this run's advertised list; the run lock is shared, at `/tmp/vpn-coexisting/run.lock`) |

> The `./sing-box` binary and `./sing-box-aws-vpn.json` config are no longer needed (used
> by the brook variant only).
