# Architecture

How the components fit together and why each one exists.

---

## Data flow

```
┌──────────────────────────────┐                  ┌────────────────────────────────────────────┐
│      Linux / Windows         │                  │             AWS Ubuntu Server              │
│                              │                  │                                            │
│  OpenVPN client                                 │                                            │
│  └─── UDP 1194 (encrypted) ──┼─── tun0 ─────►   │  openvpn@server (PID 1)                    │
│         tunnel                                  │   │                                        │
│  vpn-agent (Linux only)                         │   ├── reads /etc/openvpn/auth/users.db     │
│  └─ HTTP POST /heartbeat ────┼─── over tun0 ──► │   ├── writes /var/log/openvpn-status.log   │
│       every 25 s                                │   ├── writes /var/log/vpn-sessions.log     │
│       to 172.16.0.1:8766                        │   └── management socket (Unix)              │
└──────────────────────────────┘                  │                                            │
                                                  │  vpn-monitor-api.py  (port 8765)           │
                                                  │   reads status + session logs;             │
                                                  │   serves JSON for Live Monitor             │
                                                  │                                            │
                                                  │  vpn-agent-api.py    (port 8766)           │
                                                  │   receives heartbeats from clients;        │
                                                  │   queues actions (disconnect, speedtest);  │
                                                  │   talks to mgmt socket;                    │
                                                  │   persists state to /var/lib/vpn-agent/    │
                                                  │                                            │
                                                  │  nginx (port 80, Basic Auth)               │
                                                  │   ├── /vpn-dashboard.html  → Live Monitor  │
                                                  │   ├── /vpn-control.html    → Control       │
                                                  │   ├── /api/*   → 127.0.0.1:8765            │
                                                  │   └── /agent/* → 127.0.0.1:8766            │
                                                  │                                            │
                                                  │  vpn-fileserver      (port 8080)           │
                                                  │   serves vpn-setup.sh + .ovpn files        │
                                                  │   only when admin runs vpn-fileserver-start│
                                                  └────────────────────────────────────────────┘
```

---

## Why two APIs

| | Live Monitor API (8765) | Agent API (8766) |
|---|---|---|
| Source of truth | OpenVPN's own logs | Client agents reporting in |
| Knows about | OpenVPN-tracked sessions | True client reachability |
| Used for | Historical sessions, connect/disconnect times, bandwidth from logs | Real-time online/offline, per-user actions, ghost detection |
| Why both? | Log-based view doesn't tell you whether a client is *actually* reachable. Agent heartbeat does. | Agent view doesn't have historical disconnect timestamps. Log view does. |

The two are complementary. Disconnect happens via the Agent API (8766)
which talks to OpenVPN's management socket; bandwidth and history
queries hit the Monitor API (8765).

---

## Network design

- **Subnet**: `172.16.0.0/16` — gives 65 k addresses, plenty of room for growth
- **Server VPN IP**: `172.16.0.1` — what clients heartbeat to
- **Topology**: `subnet` (not the older `net30`) so clients can ping each other
- **Routing**: pushes only `route 172.16.0.0 255.255.0.0`, **not** `redirect-gateway`. Clients' public-internet traffic stays on their own connection — saves bandwidth, no MITM on user traffic
- **Auth**: username + SHA-512 password hash via `auth-user-pass-verify` script (no PAM)
- **TLS**: `tls-auth` HMAC firewall on top of standard TLS
- **Cipher**: AES-256-GCM (AES-NI accelerated, ~0.1 % CPU per tunnel at light load)

---

## Client-side agent design

The agent is a bash loop (`/usr/local/bin/vpn-agent-runner.sh`) running
under a systemd unit (`vpn-agent.service`). Every 25 s it:

1. Reads `tun0` IP and `/etc/openvpn/client/auth.txt` line 1 for username
2. Samples 2-second window of RX/TX bytes
3. Pings `172.16.0.1` through the tunnel
4. Builds a JSON payload (~600 bytes)
5. POSTs to `http://172.16.0.1:8766/heartbeat` over the VPN
6. Parses the response — if it includes `{"action":"reconnect", "hold_sec":N}`
   the agent does `systemctl stop openvpn-client@client; sleep N;
   systemctl start openvpn-client@client`
7. If response says `{"action":"speedtest"}`, the next heartbeat downloads
   a 512 KB blob from the API and includes the measured bandwidth

Why bash and not Go/Python? Zero deps. Already installed on every Linux
client. systemd handles restart, logs to journal.

Why heartbeat only (not constant speed test)? On 700 clients a 512 KB
test every 25 s = ~1.2 TB/day of useless VPN traffic. On-demand
testing keeps the average to ~2 GB/day total.

---

## Server-side tuning rationale

| Setting | Default | We use | Why |
|---|---|---|---|
| `max-clients` | 100 | 1500 | OpenVPN's default refuses connection #101 |
| `ping-restart` (server) | 0 (never) | 600 (10 min) | Without this, dead Windows-sleep sessions hold their slot forever |
| `net.core.rmem_max` | 212 992 (208 KB) | 16 777 216 (16 MB) | Kernel drops UDP handshake packets under load; clients see "TLS key negotiation failed" |
| `LimitNOFILE` on openvpn@.service | 1024 | 65536 | A thousand client sockets exceed the default fd table |
| Client keepalive | (none) | `10 86400` | Client tolerates 24h server silence — survives network blips, laptop sleep |
| Client `connect-retry-max` | 5 | `unlimited` | Client never gives up |
| Client `reneg-sec` | 3600 | `0` | Disables TLS renegotiation (was disconnecting Windows clients every 60 min) |

---

## State persistence

The Agent API keeps heartbeat state in `/var/lib/vpn-agent/state.json`,
flushed every 30 s and on shutdown. This means restarting the API
(or rebooting the server) doesn't blank out the dashboard — clients
that haven't yet sent a fresh heartbeat are still visible with their
last-known status.

Stale entries (>5 min old at load time) are dropped on startup.

---

## Why this beats ZeroTier for our case

- **Fixed cost** — one `t3.medium` (~$30/mo) vs per-user pricing
- **Full data ownership** — logs and audit trail never leave AWS
- **Custom features** ZeroTier doesn't expose:
  - Per-user remote disconnect button
  - Real-time agent monitoring (not log-derived)
  - Ghost-session detection (OpenVPN's view vs reality)
  - On-demand bandwidth test against the server
  - Internal-only routing that doesn't proxy public traffic
- **Standard protocol** — any OpenVPN client works (no ZeroTier client lock-in)
