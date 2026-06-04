# Deployment Manual

End-to-end guide for deploying the **Enterprise OpenVPN Control Center**
on a fresh AWS Ubuntu server — from "I just cloned the repo" to a
production-ready VPN with web dashboards and 1000+ user capacity.

Plus a full command reference at the bottom for day-to-day operations.

---

## 0. What you're deploying

A self-hosted VPN management system:

- **OpenVPN server** with username/password auth and per-user certs
- **Two web dashboards** behind Nginx Basic Auth (Live Monitor + Control Center)
- **REST APIs** for monitoring and per-user remote actions
- **Client agent** for real-time heartbeat-based monitoring
- **One-line client installer** via a built-in file server
- **Full audit log** of every connect / disconnect / auth event
- **Production-tuned** for 1000+ concurrent users on a single AWS `t3.medium`

---

## 1. Prerequisites

### 1.1 — AWS infrastructure

Launch an EC2 instance:

| Setting | Value |
|---|---|
| AMI | **Ubuntu Server 24.04 LTS** (or 22.04) |
| Type | `t3.medium` (2 vCPU, 4 GB RAM) — handles 2000+ users |
| Storage | 20 GB gp3 |
| Network | Public IP enabled; **assign an Elastic IP** so it never changes |

### 1.2 — AWS Security Group rules

In the EC2 console → Security Groups → inbound rules:

| Port | Protocol | Source | Purpose |
|---|---|---|---|
| 22 | TCP | your office IP | SSH admin |
| 80 | TCP | `0.0.0.0/0` | Dashboard (Nginx Basic Auth protects it) |
| 1194 | UDP | `0.0.0.0/0` | OpenVPN clients connect here |

**Do not** open 8080 / 8765 / 8766 publicly — they're meant to be
reached only via Nginx or through the VPN tunnel.

### 1.3 — Get the project onto the server

Three options:

**A. Git clone (cleanest):**
```bash
sudo apt update && sudo apt install -y git
cd ~
git clone https://github.com/NetSecShyam/openvpn-control-center.git Openvpn
```

**B. SCP from your laptop:**
```powershell
# from Windows PowerShell:
scp -i your-key.pem -r C:\path\to\Openvpn ubuntu@YOUR-SERVER-IP:~/
```

**C. WinSCP:** drag the entire `Openvpn` folder to `/home/ubuntu/`.

After upload, the structure on the server should be:

```
/home/ubuntu/Openvpn/
├── deploy.sh                ← the installer
├── server/                  ← scripts run on the server
├── client/                  ← scripts deployed to clients
├── dashboards/              ← web UIs
└── (docs + LICENSE etc.)
```

---

## 2. Install — one command

```bash
cd ~/Openvpn
chmod +x deploy.sh
sudo bash deploy.sh
```

You'll be asked **five questions** at the start, then the script runs
unattended for ~10 minutes.

### The five prompts

1. **Public / Elastic IP** — auto-detected; press Enter to accept or type your real IP if detection is wrong
2. **Dashboard admin username** — defaults to `admin`. This is for opening the web dashboards, **separate** from VPN credentials
3. **Dashboard admin password** — minimum 8 chars, typed twice, hidden
4. **First VPN user — username** — defaults to `user1`. Will get their `.ovpn` ready immediately
5. **VPN user password** — minimum 8 chars, typed twice, hidden

Then `Proceed with install? [y/N]:` → type `y`.

### What happens during the 13 install phases

| # | Phase | What gets installed |
|---|---|---|
| 1 | Configuration | The 5 inputs above |
| 2 | Dependencies | OpenVPN, Easy-RSA, Nginx, Python 3, apache2-utils |
| 3 | PKI | CA, server cert, DH params, TLS auth key (~30s for DH) |
| 4 | server.conf + auth + hooks | Internal-only routing config, auth script with audit log, session-tracking hooks |
| 5 | Kernel + systemd tuning | 16 MB UDP buffers, conntrack timeouts, 65 536 file descriptor limit |
| 6 | First VPN user | Client cert + `.ovpn` file ready to download |
| 7 | Start OpenVPN | `systemctl enable && start openvpn@server` |
| 8 | Monitor API service | `vpn-monitor` on port 8765 |
| 9 | Agent API service | `vpn-agent-api` on port 8766, state persists across restarts |
| 10 | Nginx Basic Auth | Reverse proxy with `/api/*` and `/agent/*` paths |
| 11 | Dashboards deployed | Both HTML files copied to `/var/www/html/` |
| 12 | File server + admin commands | `vpn-fileserver` unit + `vpn-menu`, `vpn-user-*`, `vpn-fileserver-*`, `vpn-status`, etc. |
| 13 | Maintenance crons | Ghost-session purge + per-minute capacity log |

Each phase ends with a green `✔`. Any failure aborts with a red `✘`
and the script tells you exactly where it stopped.

### What you'll see at the end

```
═══════════════════════════════════════════════════════════
  Installation complete ✔
═══════════════════════════════════════════════════════════

  Dashboards
    Live Monitor   : http://YOUR-IP/vpn-dashboard.html
    Control Center : http://YOUR-IP/vpn-control.html
    Login          : admin / (your chosen password)

  First VPN user
    Username       : user1
    .ovpn file     : /etc/openvpn/clients/user1.ovpn

  Service status
    openvpn@server  active
    vpn-monitor     active
    vpn-agent-api   active
    nginx           active
    sessions now    0

  Next steps
    1. Download user1.ovpn via WinSCP and import into OpenVPN Connect
    2. Open http://YOUR-IP/vpn-control.html
    3. Manage the server — sudo vpn-menu  (full 8-option menu)
    4. Mass-deploy Linux clients:
         vpn-fileserver-start
         # on each client:
         wget -qO /tmp/s.sh http://YOUR-IP:8080/vpn-setup.sh && sudo bash /tmp/s.sh
         wget -qO /tmp/a.sh http://YOUR-IP:8080/vpn-agent.sh  && sudo bash /tmp/a.sh
         vpn-fileserver-stop
```

---

## 3. Verify the install

Three checks, ~60 seconds total.

### 3.1 — Services are running

```bash
sudo vpn-status
```

Expected:
```
=== Services ===
  openvpn@server       active
  vpn-monitor          active
  vpn-agent-api        active
  vpn-fileserver       inactive    ← intentional, start when needed
  nginx                active
```

### 3.2 — Dashboards reachable

In a browser on your laptop:

- `http://YOUR-SERVER-IP/vpn-dashboard.html` — prompts for login → enter admin + your password → Live Monitor loads
- `http://YOUR-SERVER-IP/vpn-control.html` — same login → Control Center loads

The status cards at the top should show `Total: 1`, `Offline: 1` (your
first user, who hasn't connected yet).

### 3.3 — First user's `.ovpn` is ready

```bash
sudo ls -la /etc/openvpn/clients/
```

You should see `user1.ovpn` (or whatever name you chose). It's
self-contained — embedded CA, cert, key, TLS auth key.

---

## 4. Connect the first user

### 4.1 — Download the `.ovpn`

**Windows / WinSCP:** drag `/etc/openvpn/clients/user1.ovpn` to your laptop.

**SCP from your laptop:**
```powershell
scp -i your-key.pem ubuntu@YOUR-SERVER:/etc/openvpn/clients/user1.ovpn .
```

### 4.2 — Import into OpenVPN Connect (Windows / macOS)

1. Install [OpenVPN Connect](https://openvpn.net/client/) (free)
2. File → Import Profile → select `user1.ovpn`
3. Enter `user1` and the password you set during deploy
4. Click **Connect**

Within seconds the tunnel is up. You can now SSH to the server via its
private VPN IP `172.16.0.1` instead of the public IP.

### 4.3 — Confirm on the dashboard

Refresh the dashboard. `user1` should show as **online** with VPN IP
`172.16.x.x` and a live duration counter ticking up.

---

## 5. Deploy more clients (Linux, one-liner)

For Linux machines, the file server makes installation a single command.

### 5.1 — On the server, open the file server

```bash
sudo vpn-fileserver-start
```

This refreshes `profiles.txt`, starts the HTTP server on port 8080.

### 5.2 — On each Linux client

```bash
# Install the VPN
wget -qO /tmp/s.sh http://YOUR-SERVER-IP:8080/vpn-setup.sh && sudo bash /tmp/s.sh

# Install the monitoring agent (for live status + remote disconnect)
wget -qO /tmp/a.sh http://YOUR-SERVER-IP:8080/vpn-agent.sh && sudo bash /tmp/a.sh
```

The first script prompts for:
- Which profile (e.g., `alice.ovpn`)
- VPN username
- VPN password (hidden)

The second is fully automatic.

### 5.3 — When you're done with the batch

```bash
sudo vpn-fileserver-stop
```

Closes port 8080. Restart whenever you need to onboard more clients.

---

## 6. Day-to-day operations

After deploy, **everything** is reachable from one command:

```bash
sudo vpn-menu
```

That opens the full 8-option menu (Install / Configure / User Management /
Routing / WAN Failover / Monitoring / Configuration Summary / Exit).

For one-liners and scripting, the dedicated commands are below in §8.

### Common tasks

#### Add a new user

**Menu:** `sudo vpn-menu` → 3 → 1 → walk through prompts.

**CLI:** `sudo vpn-user-add alice` → asks for password.

Either path generates the `.ovpn`, refreshes the profile list, and the
dashboards pick up the new user within 30 s automatically.

#### Remove a user

**Menu:** `sudo vpn-menu` → 3 → 3.

**CLI:** `sudo vpn-user-del alice`.

The session is disconnected immediately, the certificate is revoked, the
`.ovpn` is deleted. Even if alice kept a copy of the file, it stops
working straight away.

#### Reset a password

**Menu:** `sudo vpn-menu` → 3 → 5.

**CLI:** `sudo vpn-user-reset alice`.

Certificate stays — the user keeps the same `.ovpn`. Existing sessions
stay live until they reconnect.

#### See who's online

**Dashboard** at `/vpn-dashboard.html` (Live Monitor) or
`/vpn-control.html` (Control Center).

**CLI:**
```bash
sudo vpn-user-list online
```

#### Disconnect someone remotely

Open the **Control Center** dashboard → find the user → click
**Disconnect**. The tunnel drops for 15 s (so you can verify with a ping),
then the client auto-reconnects.

#### Run an on-demand bandwidth test

Control Center dashboard → click **↻ TEST** next to the user. The result
appears in the DL Speed column with a "tested 30 s ago" timestamp.

#### Check capacity

```bash
sudo tail -20 /var/log/vpn-capacity.log
```

Shows the session count every minute — should stay well under `max-clients`.

---

## 7. Logs to know about

| Path | What's in it |
|---|---|
| `/var/log/openvpn.log` | OpenVPN daemon — TLS handshakes, errors, connects |
| `/var/log/openvpn-status.log` | Live snapshot of OpenVPN-tracked sessions (refreshed every 30 s) |
| `/var/log/vpn-sessions.log` | Connect time, disconnect time, duration, bytes — full history |
| `/var/log/vpn-audit.log` | Auth success / failure / admin actions |
| `/var/log/vpn-manager.log` | `vpn-menu` script operations |
| `/var/log/vpn-agent-api.log` | Control Center API events + actions |
| `/var/log/vpn-capacity.log` | Per-minute session count vs. max-clients |
| `/var/log/vpn-purge.log` | Ghost-session cleanup events |
| `/var/log/nginx/access.log` | Dashboard accesses |
| `/var/log/nginx/error.log` | Auth / proxy errors |

---

## 8. Full command reference

Every command you'll use day-to-day. Run as root (sudo).

### 8.1 — Single entry point

```bash
sudo vpn-menu                         # full 8-option management menu
sudo vpn-manager                      # exact same thing (canonical name)
```

### 8.2 — User management (CLI alternatives)

```bash
sudo vpn-user-add    <username>       # create user, generate .ovpn
sudo vpn-user-del    <username>       # delete + revoke + disconnect
sudo vpn-user-list                    # list everyone
sudo vpn-user-list   online           # only online
sudo vpn-user-list   offline          # only offline
sudo vpn-user-show   <username>       # full details for one user
sudo vpn-user-reset  <username>       # change password only
sudo vpn-user        help             # subcommand reference
```

### 8.3 — File server (for client batch installs)

```bash
sudo vpn-fileserver-start             # open port 8080, refresh profiles.txt
sudo vpn-fileserver-stop              # close port 8080
sudo vpn-fileserver-status            # check service state
sudo vpn-profiles-refresh             # manually refresh profiles.txt
                                       # (almost never needed — menu/CLI auto-refresh)
```

### 8.4 — Service control

```bash
sudo systemctl status   openvpn@server         # OpenVPN daemon
sudo systemctl restart  openvpn@server         # restart OpenVPN (10s disruption)
sudo systemctl status   vpn-monitor            # Monitor API (port 8765)
sudo systemctl restart  vpn-monitor
sudo systemctl status   vpn-agent-api          # Agent API (port 8766)
sudo systemctl restart  vpn-agent-api
sudo systemctl status   vpn-fileserver         # File server (port 8080)
sudo systemctl status   nginx                  # Reverse proxy + auth
sudo systemctl reload   nginx                  # apply nginx config changes
```

### 8.5 — Live status

```bash
sudo vpn-status                                # services + active session count
sudo tail -f /var/log/openvpn.log              # live OpenVPN events
sudo tail -f /var/log/vpn-sessions.log         # live connect/disconnect events
sudo tail -f /var/log/vpn-audit.log            # live auth events
sudo tail -f /var/log/vpn-capacity.log         # per-minute session count

# Active sessions right now (from OpenVPN's status log)
awk 'NF>=4 && $1!~/^(Common|ROUTING|Updated|OpenVPN|GLOBAL)/' \
    /var/log/openvpn-status.log | wc -l
```

### 8.6 — Diagnostics

```bash
sudo bash ~/Openvpn/server/vpn-snapshot.sh     # read-only diagnostic dump
# Output goes to /tmp/vpn-snapshot-<timestamp>.txt — share when asking for help
```

### 8.7 — Dashboard user management

```bash
sudo htpasswd /etc/nginx/dashboard-users.htpasswd <newuser>     # add dashboard user
sudo htpasswd -D /etc/nginx/dashboard-users.htpasswd <user>     # remove dashboard user
```

### 8.8 — Remote actions via API (without dashboard)

```bash
# Disconnect a user (15 s hold, then auto-reconnect)
curl -s -X POST http://127.0.0.1:8766/disconnect/<username>

# Custom hold time:
curl -s -X POST "http://127.0.0.1:8766/disconnect/<username>?hold=30"

# Request a one-shot speed test
curl -s -X POST http://127.0.0.1:8766/speedtest/<username>

# Full status JSON
curl -s http://127.0.0.1:8766/status | python3 -m json.tool | head -30
```

### 8.9 — Tuning + production

```bash
# Apply kernel + OpenVPN tuning (already done by deploy.sh)
sudo sysctl --system
sudo systemctl daemon-reload && sudo systemctl restart openvpn@server

# Show the current OpenVPN tuning
sudo grep -E "^max-clients|^ping|^keepalive|^reneg-sec" /etc/openvpn/server.conf
```

### 8.10 — Uninstall (back to a clean Ubuntu)

```bash
sudo bash ~/Openvpn/server/vpn-uninstall.sh
```

Removes packages, configs, certs, services, logs. Optionally reboots.

---

## 9. Troubleshooting (quick answers)

| Symptom | Try |
|---|---|
| Dashboard returns 500 Internal Server Error | `sudo chmod 644 /etc/nginx/dashboard-users.htpasswd && sudo systemctl reload nginx` |
| `/agent/status` returns 502 Bad Gateway | `sudo systemctl restart vpn-agent-api` |
| Login popup keeps reappearing | Wrong dashboard credentials — these are **not** VPN credentials |
| User can't connect — "AUTH_FAILED" | `sudo tail /var/log/vpn-audit.log` to see the actual reason |
| User can't connect — "connection timed out" in the morning | `sudo bash ~/Openvpn/server/vpn-snapshot.sh` — likely `max-clients` exhaustion |
| Linux client agent shows wrong username | Re-run `wget -qO /tmp/a.sh http://SERVER:8080/vpn-agent.sh && sudo bash /tmp/a.sh` on the client |
| Disconnect button does nothing | Check `sudo journalctl -u vpn-agent -n 5 \| grep "detected VPN unit"` on the client |

For deeper troubleshooting, see [TROUBLESHOOTING.md](TROUBLESHOOTING.md).

---

## 10. Where everything lives

```
On the AWS server
─────────────────
/usr/local/bin/vpn-menu                          → vpn-manager.sh (full menu)
/usr/local/bin/vpn-user                          user-management CLI dispatcher
/usr/local/bin/vpn-user-add / -del / -list / -show / -reset
/usr/local/bin/vpn-fileserver-start / -stop / -status
/usr/local/bin/vpn-profiles-refresh
/usr/local/bin/vpn-status
/usr/local/bin/vpn-purge-ghosts.sh               cron-driven cleanup
/usr/local/bin/vpn-watch.sh                      cron-driven capacity log

/etc/openvpn/server.conf                         OpenVPN server config
/etc/openvpn/server-meta.conf                    metadata for the menu's status bar
/etc/openvpn/ca.crt                              CA certificate
/etc/openvpn/dh.pem                              DH parameters
/etc/openvpn/ta.key                              TLS-auth key
/etc/openvpn/easy-rsa/                           PKI working directory
/etc/openvpn/auth/users.db                       username:password-hash pairs
/etc/openvpn/auth/checkpswd.sh                   auth script (audit-logging)
/etc/openvpn/on-connect.sh                       client-connect hook
/etc/openvpn/on-disconnect.sh                    client-disconnect hook
/etc/openvpn/clients/                            generated .ovpn files
/etc/openvpn/clients/profiles.txt                file-server listing
/etc/openvpn/ccd/                                per-user config (static IPs)

/var/lib/vpn-agent/state.json                    Agent API persisted state
/var/www/html/vpn-dashboard.html                 Live Monitor
/var/www/html/vpn-control.html                   Control Center
/etc/nginx/sites-available/vpn-dashboard         Nginx config
/etc/nginx/dashboard-users.htpasswd              dashboard credentials
/etc/sysctl.d/99-vpn.conf                        kernel tuning
/etc/systemd/system/openvpn@.service.d/limits.conf   FD limit override

On each Linux client
────────────────────
/usr/local/bin/vpn-agent-runner.sh               agent script
/etc/systemd/system/vpn-agent.service            agent unit
/etc/systemd/system/openvpn-client@.service.d/auto-retry.conf   auto-retry
/etc/openvpn/client/client.conf                  imported .ovpn rendered here
/etc/openvpn/client/auth.txt                     username + password (chmod 600)
```

---

## 11. Next reads

| Document | When to read it |
|---|---|
| [AUTO_INSTALL.md](AUTO_INSTALL.md) | Deep dive on the deploy.sh installer |
| [INSTALL.md](INSTALL.md) | Manual install (if you don't want to use deploy.sh) |
| [USER_MANAGEMENT.md](USER_MANAGEMENT.md) | Every user-management option explained |
| [ARCHITECTURE.md](ARCHITECTURE.md) | How the components fit together and why |
| [TROUBLESHOOTING.md](TROUBLESHOOTING.md) | Every issue from the pilot + the fix |
| [docs/Live_Monitor_User_Manual.pdf](docs/Live_Monitor_User_Manual.pdf) | End-user guide for the Live Monitor |
