# Automated Installation Guide

One-command install for the entire Enterprise OpenVPN Control Center stack.

`deploy.sh` does everything — packages, PKI, server config, both APIs,
Nginx Basic Auth, both dashboards, file server, admin commands, and
production tuning — in a single script. You answer 5 questions at the
start, then it runs unattended for ~10 minutes.

---

## When to use this vs. the manual install

| | `deploy.sh` (automated) | `INSTALL.md` (manual) |
|---|---|---|
| Best for | Fresh Ubuntu, want it running fast | Existing OpenVPN, partial install, learning each step |
| Time | ~10 minutes | ~30 minutes |
| User input | 5 prompts at the start | Multiple prompts across several scripts |
| Output | One unified install with summary | Step-by-step with verification at each phase |

Both produce identical final state. Pick whichever fits your situation.

---

## Prerequisites

1. **AWS EC2 instance** with Ubuntu 22.04 or 24.04 LTS
   - Recommended: `t3.medium` (2 vCPU / 4 GB RAM) — handles 2000+ users
   - 20 GB gp3 storage
   - Elastic IP attached (so the IP never changes)

2. **AWS Security Group** with these inbound rules:

   | Port | Protocol | Source | Purpose |
   |---|---|---|---|
   | 22 | TCP | your office IP | SSH |
   | 80 | TCP | `0.0.0.0/0` | Dashboard (Nginx Basic Auth protects it) |
   | 1194 | UDP | `0.0.0.0/0` | OpenVPN |

   Do **not** open 8080 / 8765 / 8766 publicly — they're meant to be
   reached only via Nginx (80) or the VPN tunnel.

3. **The `Openvpn/` folder** uploaded to the server. Easiest way:
   ```bash
   # On your laptop
   scp -i your-key.pem -r Openvpn ubuntu@YOUR-SERVER-IP:~/
   ```
   …or download from GitHub on the server:
   ```bash
   sudo apt install -y git
   cd ~
   git clone https://github.com/YOUR-USERNAME/openvpn-control-center.git Openvpn
   ```

---

## Running the installer

SSH to the server, then:

```bash
cd ~/Openvpn
chmod +x deploy.sh
sudo bash deploy.sh
```

That's it. The script takes over from here.

---

## What the script asks you (5 prompts)

```
?  Public / Elastic IP of this server [<auto-detected>]:
```
Press Enter to accept the auto-detected IP (the script queries
`api.ipify.org`). If the auto-detection is wrong (e.g. you're behind
extra NAT), type the right one.

```
?  Dashboard admin username [admin]:
```
The username you'll use to log into the web dashboards. Default: `admin`.

```
?  Dashboard admin password (min 8 chars):
?  Confirm password:
```
Pick something strong. Password is hidden as you type. You can add more
admin users later with `htpasswd`.

```
?  First VPN user — username [user1]:
```
The first VPN user that gets created automatically. You can add more
through the dashboard or `vpn-manager.sh` later.

```
?  VPN user password (min 8 chars):
?  Confirm password:
```
Password for the first VPN user. Hidden as you type.

```
?  Proceed with install? [y/N]:
```
Type `y` and Enter. The script then runs unattended.

---

## What you'll see during install

Progress is printed in colored phase blocks:

```
═══════════════════════════════════════════════════════════
  Step 3 / 13 — Building PKI (certificates + DH params)
═══════════════════════════════════════════════════════════
  ℹ  Generating DH parameters (~30s)...
  ✔  PKI built
```

There are **13 phases**:

| # | Phase | What happens |
|---|---|---|
| 1 | Configuration | Collects the 5 inputs above |
| 2 | Dependencies | `apt-get install openvpn easy-rsa nginx apache2-utils python3 …` |
| 3 | PKI | Builds CA, server cert, client cert, DH params, TLS auth key |
| 4 | server.conf | Writes the OpenVPN server config with all production-tuned values |
| 5 | Tuning | Kernel UDP buffers, conntrack timeouts, systemd FD limit raised to 65 536 |
| 6 | First user | Generates the .ovpn for the user you named, with embedded certs |
| 7 | Start OpenVPN | `systemctl enable && start openvpn@server` |
| 8 | Monitor API | Installs `vpn-monitor-api.py` as `vpn-monitor.service` on port 8765 |
| 9 | Agent API | Installs `vpn-agent-api.py` as `vpn-agent-api.service` on port 8766 |
| 10 | Nginx | Configures Basic Auth + reverse proxy for `/api/*` and `/agent/*` |
| 11 | Dashboards | Copies both HTML dashboards into `/var/www/html/` |
| 12 | File server | Installs `vpn-fileserver.service` (port 8080) + admin shortcut commands |
| 13 | Crons | Installs ghost-purge (every 5 min, 2-min during 07:00–10:59) + capacity watch (every minute) |

Each phase ends with a green `✔` line. If anything goes wrong, the
script shows a red `✘` with the error and aborts.

---

## When the script finishes — the final summary

You'll see a summary block like this:

```
═══════════════════════════════════════════════════════════
  Installation complete ✔
═══════════════════════════════════════════════════════════

  Dashboards
    Live Monitor   : http://13.234.45.67/vpn-dashboard.html
    Control Center : http://13.234.45.67/vpn-control.html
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

  AWS Security Group reminder — make sure these are open inbound:
    22/tcp   from your office IP
    80/tcp   from anywhere (Nginx Basic Auth protects it)
    1194/udp from anywhere (VPN clients)
  Do NOT expose 8080 / 8765 / 8766 publicly.

  Next steps
    1. Download user1.ovpn via WinSCP and import into OpenVPN Connect
    2. Open http://13.234.45.67/vpn-control.html to see the dashboard
    3. Add more users:  sudo bash ~/Openvpn/server/vpn-manager.sh  (menu 3 → 1)
    4. Mass-deploy Linux clients:
         vpn-fileserver-start
         # on each client:
         wget -qO /tmp/s.sh http://13.234.45.67:8080/vpn-setup.sh && sudo bash /tmp/s.sh
         wget -qO /tmp/a.sh http://13.234.45.67:8080/vpn-agent.sh  && sudo bash /tmp/a.sh
         vpn-fileserver-stop   # when done

  Useful commands
    vpn-status                       — live service + session count
    sudo bash ~/Openvpn/server/vpn-snapshot.sh — full diagnostic
    sudo tail -f /var/log/vpn-capacity.log — per-minute capacity log
    sudo tail -f /var/log/vpn-purge.log    — ghost cleanup log
```

---

## First-time verification (60 seconds)

After the script finishes, confirm everything's healthy:

```bash
# All services up?
vpn-status

# Dashboard reachable from your laptop's browser?
# Open in browser:
http://YOUR-SERVER-IP/vpn-control.html
# Browser prompts for login → enter admin / your password → dashboard loads
```

Then try connecting your first user:

1. On the server: `vpn-fileserver-start`
2. Download `user1.ovpn` via WinSCP (or `scp ubuntu@SERVER:/etc/openvpn/clients/user1.ovpn .`)
3. On Windows: install [OpenVPN Connect](https://openvpn.net/client/), import the `.ovpn`, connect with `user1` / your password
4. Within 30 seconds you should see `user1` appear in the **Live Monitor** dashboard (the Control Center will only show clients with the agent installed — Windows doesn't have an agent yet)

---

## Adding more users

The dashboards don't have a "create user" button (yet). For now:

```bash
sudo bash ~/Openvpn/server/vpn-manager.sh
# Menu 3 → 1 → Create User
```

After creating the user, the `.ovpn` appears in `/etc/openvpn/clients/`
and the dashboard reflects the new user automatically (the API
auto-detects new entries in `users.db`).

To make the new `.ovpn` available to clients via the file server:

```bash
vpn-profiles-refresh
vpn-fileserver-start
```

---

## Re-running the script

`deploy.sh` is **not** fully idempotent. If you re-run it:

- ✅ Safe to re-run: Phases 4 (server.conf), 5 (sysctls), 8–13 (services, dashboards, crons) — they overwrite cleanly
- ⚠️ Will skip PKI if `/etc/openvpn/ca.crt` already exists (good — don't want to rebuild certs and invalidate everyone's `.ovpn`)
- ⚠️ Will create a new VPN user every time if you give a different name. Same name → easy-rsa will refuse to re-sign the cert. Use `vpn-manager.sh` for user management after the initial install.

If you need to re-run to fix something specific, just edit the file
and run that section by hand instead.

---

## If something fails

The script aborts on any error (`set -e`). The phase header tells you
where it stopped. Common issues:

| Symptom | Likely cause | Fix |
|---|---|---|
| `Public IP required` | `curl api.ipify.org` failed | Type the IP manually at the prompt |
| `Mismatch or too short` on password | Typo or <8 chars | Re-enter |
| Package install failure in step 2 | apt sources misconfigured / no internet | `apt-get update` by hand, see what's broken |
| `openvpn@server failed to start` | Bad cert or port conflict | Check `journalctl -u openvpn@server -n 30` |
| `Nginx config invalid` | Conflicting site in `/etc/nginx/sites-enabled/` | Remove other conflicting sites |
| Dashboard returns 500 in browser | `htpasswd` file unreadable by Nginx | `sudo chmod 644 /etc/nginx/dashboard-users.htpasswd && sudo systemctl reload nginx` |

For anything else, run the diagnostic:

```bash
sudo bash ~/Openvpn/server/vpn-snapshot.sh
```

Output goes to `/tmp/vpn-snapshot-<timestamp>.txt`. Share that file
when asking for help.

---

## Uninstall

If you ever need to start over:

```bash
sudo bash ~/Openvpn/server/vpn-uninstall.sh
```

Removes packages, configs, certs, services, logs, firewall NAT, and
optionally reboots. Run `deploy.sh` again afterwards for a clean install.
