# Enterprise OpenVPN Control Center

> **Developed by [NetSecShyam](https://github.com/NetSecShyam)**  
> 📧 shyamkumarjob2188@gmail.com &nbsp;·&nbsp; 💼 [LinkedIn](https://linkedin.com/in/shyam-kumar-0a6b482a3) &nbsp;·&nbsp; 🐙 [GitHub](https://github.com/NetSecShyam)

A self-hosted, full-featured OpenVPN management system designed as a
free, in-house alternative to ZeroTier / Tailscale Business — built for
**1000+ concurrent clients on a single `t3.medium` AWS instance**.

Username/password auth · internal-only site-to-site routing · real-time
agent-based monitoring · one-click per-user disconnect · on-demand
speed test · ghost-session detection · full audit log.

> Pilot-tested with **350 concurrent users** at < 1 % CPU.

---

## Highlights

- 🛰️ **OpenVPN server** (UDP 1194) with username+password and per-user certs
- 🌐 **Internal-only routing** (`172.16.0.0/16`) — no public-internet bottleneck, just site-to-site
- 📊 **Live Monitor dashboard** — connect / disconnect history, session duration, bandwidth per user
- 🎛️ **Control Center dashboard** — per-user disconnect, on-demand speed test, ghost-session detection, real-time online status
- 🔍 **Client agent** — heartbeats every 25 s over the VPN tunnel; reports system stats; runs speed tests on demand only (no continuous bandwidth waste)
- 📦 **One-command client install** via authenticated file server
- 📜 **Full audit log** — connect time, disconnect time, session duration, bytes Rx/Tx
- 🔐 **Auth dashboard via Nginx Basic Auth**; API port not exposed publicly
- ⚙️ **Tuned for scale** — `max-clients 1500`, kernel UDP buffers, FD limits, ghost-purge cron, capacity monitor
- 🪟 Tested clients: Windows (OpenVPN Connect), Ubuntu Linux

---

## Architecture

```
                                  ┌────────────────────────────────────┐
   ┌────────────┐                 │  AWS Ubuntu Server (t3.medium)     │
   │ Win client │ ── OpenVPN ──►  │                                    │
   └────────────┘    UDP 1194     │  • openvpn@server                  │
                                  │  • nginx (Basic-Auth, TLS-ready)   │
   ┌────────────┐                 │      ├─ /vpn-dashboard.html        │
   │Linux client│ ── tun0 ──►     │      ├─ /vpn-control.html          │
   └─────┬──────┘                 │      ├─ /api/*  → :8765 (monitor)  │
         │ heartbeat              │      └─ /agent/* → :8766 (control) │
         └── HTTP → 172.16.0.1    │  • vpn-monitor-api.py (8765)       │
                  :8766           │  • vpn-agent-api.py   (8766)       │
                                  │  • vpn-fileserver     (8080)       │
                                  └────────────────────────────────────┘
```

Two parallel dashboards, two parallel APIs:

| Component | Port | Purpose |
|---|---|---|
| `vpn-monitor-api.py` | 8765 | Reads OpenVPN status/session logs; powers the Live Monitor |
| `vpn-agent-api.py` | 8766 | Receives client-agent heartbeats; runs disconnect / speed-test actions |
| Nginx | 80 | Single login-protected entry point; reverse-proxies to both APIs |
| `vpn-fileserver` | 8080 | Serves `.ovpn` and `vpn-setup.sh` to clients during install windows |

---

## Folder layout

```
Openvpn/
├── README.md                    ← you are here
├── DEPLOYMENT.md                ← primary read: full install + commands ⭐
├── deploy.sh                    ← one-shot automated installer
├── AUTO_INSTALL.md              ← deep dive on the installer
├── INSTALL.md                   ← manual step-by-step deployment
├── USER_MANAGEMENT.md           ← user add / remove / reset
├── ARCHITECTURE.md              ← system design + why two APIs
├── TROUBLESHOOTING.md           ← every pilot issue + fix
├── PUBLISH_TO_GITHUB.md         ← (owner-only) repo publishing steps
├── requirements.txt             ← Python deps (stdlib only)
├── LICENSE                      ← MIT
├── .gitignore
│
├── server/                      ← run these on the AWS server
│   ├── vpn-manager.sh             OpenVPN install + user management
│   ├── server-setup.sh            HTTP file-server for client deployment
│   ├── vpn-security-setup.sh      Nginx Basic Auth + lockdown
│   ├── setup-control-center.sh    Agent API + control dashboard installer
│   ├── install-vpn-cmds.sh        Admin shortcut commands
│   ├── vpn-monitor-api.py         Monitor API (port 8765)
│   ├── vpn-agent-api.py           Agent API (port 8766)
│   ├── deploy-dashboard.sh        Live Monitor deployer
│   ├── vpn-snapshot.sh            Read-only diagnostic
│   └── vpn-uninstall.sh           Complete removal
│
├── client/                      ← deployed to client machines
│   ├── vpn-setup.sh               One-liner installer
│   └── vpn-agent.sh               Agent installer (heartbeat + actions)
│
├── dashboards/
│   ├── vpn-dashboard.html         Live Monitor UI
│   └── vpn-control-dashboard.html Control Center UI
│
└── legacy-fixes/                ← historical patches, kept for reference
    ├── client-config-fix.sh
    ├── fix-windows-idle-and-auth.sh
    ├── vpn-fix.sh
    ├── vpn-static-fix.sh
    └── windows-disconnect-fix.sh
```

---

## Quick start

```bash
# On a fresh Ubuntu 24.04 AWS instance
git clone https://github.com/NetSecShyam/openvpn-control-center.git Openvpn
cd Openvpn
chmod +x deploy.sh
sudo bash deploy.sh
```

Answer 5 questions (public IP, dashboard admin, first VPN user). The
installer takes ~10 minutes and the entire stack is live at the end.

**📘 Full deployment guide:** **[DEPLOYMENT.md](DEPLOYMENT.md)** — single
document with every step, every verification, and a complete command
reference.

Other paths if needed:

- **[AUTO_INSTALL.md](AUTO_INSTALL.md)** — deep dive on the installer's 13 phases
- **[INSTALL.md](INSTALL.md)** — manual step-by-step (if you're integrating with an existing OpenVPN)
- **[USER_MANAGEMENT.md](USER_MANAGEMENT.md)** — daily user operations
- **[ARCHITECTURE.md](ARCHITECTURE.md)** — system design + why two APIs
- **[TROUBLESHOOTING.md](TROUBLESHOOTING.md)** — every issue from the pilot + fix

### Client deployment

After either install path, each Linux client just runs:

```bash
# Step 1 — VPN tunnel
wget -qO /tmp/s.sh http://YOUR-SERVER:8080/vpn-setup.sh && sudo bash /tmp/s.sh
# Step 2 — Monitoring agent
wget -qO /tmp/a.sh http://YOUR-SERVER:8080/vpn-agent.sh  && sudo bash /tmp/a.sh
```

Windows clients install [OpenVPN Connect](https://openvpn.net/client/)
and import the `.ovpn` file generated by the server.

---

## System requirements

**Server**

| | Minimum | Recommended for ≥ 700 users |
|---|---|---|
| OS | Ubuntu 22.04 / 24.04 | Ubuntu 24.04 LTS |
| CPU | 1 vCPU | 2 vCPU (`t3.medium`) |
| RAM | 1 GB | 4 GB |
| Disk | 10 GB | 20 GB gp3 |
| Network | Public IPv4, UDP 1194 open | Elastic IP |

**Client**

- Windows: OpenVPN Connect (free)
- Linux: `openvpn` package + the bundled `vpn-agent.sh`
- macOS: Tunnelblick or OpenVPN Connect

---

## License

**Source-available — No Commercial Use.**
Free for personal and internal business use. Commercial use, resale,
or SaaS offering requires written permission from the author.
See [LICENSE](LICENSE) for full terms.

---

## Author

**NetSecShyam** — Network Security & Infrastructure Engineer

| | |
|---|---|
| 📧 Email | shyamkumarjob2188@gmail.com |
| 💼 LinkedIn | [linkedin.com/in/shyam-kumar-0a6b482a3](https://linkedin.com/in/shyam-kumar-0a6b482a3) |
| 🐙 GitHub | [github.com/NetSecShyam](https://github.com/NetSecShyam) |

Built and hardened over a multi-week production pilot with 350+
concurrent users. Every script and tuning parameter in this repo
was validated under real load.

> For commercial licensing or enterprise support inquiries,
> email shyamkumarjob2188@gmail.com
