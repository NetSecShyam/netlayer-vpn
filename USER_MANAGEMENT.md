# Server & User Management

After the server is installed (via `deploy.sh` or the manual path), you
manage everything through a single command:

```bash
sudo vpn-menu
```

This launches the full **VPN Manager v4** menu — the same battle-tested
script our pilot has been running on — with every feature in one place.

---

## The main menu (8 options)

```
╔════════════════════════════════════════════════════════════╗
║                       MAIN MENU                            ║
╚════════════════════════════════════════════════════════════╝

  1) Install / Upgrade OpenVPN
  2) Configure VPN Server
  3) User Management
  4) Routing Options
  5) WAN / Failover Management
  6) Monitoring & Logs
  7) Configuration Summary
  8) Exit

  ──────────────────────────────────────────────────
  Host    : ip-172-31-36-116 | 172.31.36.116
  WANs    : 43.204.186.196  |  -  |  -
  Routing : internal-only
  Service : active   Users: 228 registered
  ──────────────────────────────────────────────────

  Choice:
```

The status bar at the bottom always shows current host, WAN IPs,
routing mode, OpenVPN service status, and the count of registered
users — so you know the state of the server before picking an option.

### What each option does

| # | Option | When to use |
|---|---|---|
| **1** | **Install / Upgrade OpenVPN** | Reinstall packages or upgrade to a newer OpenVPN. Safe to re-run — won't break an existing install. |
| **2** | **Configure VPN Server** | Re-do the server config (Auto or Manual mode). Use with care — this rewrites `server.conf`. |
| **3** | **User Management** | Add, list, delete, revoke, reset passwords, view .ovpn paths. Daily use. |
| **4** | **Routing Options** | Switch between internal-only routing and full-tunnel; toggle client-to-client. |
| **5** | **WAN / Failover** | Update the WAN IP(s); add up to two backup WANs for `.ovpn` failover. |
| **6** | **Monitoring & Logs** | Live active-connection list, tail any of the log files, service status, interface stats. |
| **7** | **Configuration Summary** | Read-only overview — WAN, port/proto, cipher, routing, all .ovpn files. |
| **8** | **Exit** | Quits the menu. |

---

## Most common task — User Management (option 3)

Pick **3** from the main menu, then you see a sub-menu:

```
━━━  USER MANAGEMENT  ━━━

  1) Create user
  2) List users (with online status)
  3) Delete user
  4) Revoke user (keep account, kill cert)
  5) Reset password
  6) Show .ovpn path / contents
  0) Back
```

### 1 — Create user

Prompts for:
- Username
- Password (twice, hidden)
- Static IP or dynamic IP (pool assignment)
- Full tunnel or split tunnel (almost always split for internal-only)

Generates:
- Client certificate (Easy-RSA)
- Password hash in `/etc/openvpn/auth/users.db`
- Self-contained `.ovpn` in `/etc/openvpn/clients/<user>.ovpn`
- CCD entry in `/etc/openvpn/ccd/<user>` if static IP

### 2 — List users

Shows the full registered-user list with an online/offline marker for
each. Cross-references `users.db` with the live OpenVPN status log.

### 3 — Delete user

Removes the user completely:
- Disconnects current session (via management socket)
- Revokes the certificate (added to CRL)
- Removes the row from `users.db`
- Deletes `clients/<user>.ovpn`
- Deletes `ccd/<user>` (if static IP)

### 4 — Revoke user

Keeps the username on file but kills the certificate. Useful when you
want to disable someone but plan to re-issue access later — they
can't reconnect with the old `.ovpn` until you re-create the cert.

### 5 — Reset password

Updates only the password hash in `users.db`. The certificate is
untouched — the user keeps their existing `.ovpn`. Existing sessions
stay live; the new password is required on next reconnect.

### 6 — Show .ovpn path / contents

Prints the location of any user's `.ovpn` file plus a quick summary
of its embedded values — useful when you've forgotten the path.

---

## Optional — CLI commands for one-liners

When you want to script user operations (e.g., bulk-add from a CSV,
or hook into a HR off-boarding script), the menu has CLI equivalents:

```bash
sudo vpn-user-add    alice          # create user (interactive password)
sudo vpn-user-del    alice          # delete + revoke + disconnect
sudo vpn-user-list                  # all users with status
sudo vpn-user-list   online         # filter
sudo vpn-user-list   offline        # filter
sudo vpn-user-show   alice          # details for one user
sudo vpn-user-reset  alice          # change password only
sudo vpn-user        help           # full reference
```

These touch **exactly the same files** as the menu options — they're
interchangeable. Use whichever you prefer.

---

## Other menu options worth knowing about

### Option 4 — Routing Options

The default after `deploy.sh` is **internal-only** routing — clients
can reach `172.16.0.0/16` over the VPN but their public-internet
traffic stays on their own connection (faster, no bandwidth cost on
the server).

Switch to **full tunnel** here if you ever need clients' internet
traffic to come out of the server's public IP (e.g. for compliance).

You can also toggle **client-to-client** here — controls whether VPN
clients can talk to each other directly.

### Option 5 — WAN / Failover Management

For multi-IP redundancy. Set up to 3 WAN IPs; every `.ovpn` generated
afterwards lists all three as `remote` lines. OpenVPN Connect on the
client auto-tries the next one if the first is unreachable — no
client-side changes needed when one of your WANs fails.

### Option 6 — Monitoring & Logs

Read-only debugging:
- Live list of active connections (with VPN IP and real IP)
- Tail any of the log files (`openvpn.log`, `vpn-sessions.log`, `vpn-audit.log`)
- Show service status
- Interface stats (RX/TX on `tun0`)

This is text-mode equivalent of the web dashboard — useful over SSH
when the dashboard isn't reachable.

### Option 7 — Configuration Summary

Prints a structured read-only summary of the entire VPN config —
WAN IPs, PKI paths and cert names, encryption settings, all
registered users with their IP type, all log file locations, service
status. Useful for documentation or sharing setup state with
colleagues.

---

## Where everything lives

| Path | Content |
|---|---|
| `/etc/openvpn/auth/users.db` | One line per user: `username:$6$salt$hash` |
| `/etc/openvpn/easy-rsa/pki/issued/<user>.crt` | Client certificate |
| `/etc/openvpn/easy-rsa/pki/private/<user>.key` | Client private key |
| `/etc/openvpn/easy-rsa/pki/index.txt` | Easy-RSA's master list |
| `/etc/openvpn/easy-rsa/pki/crl.pem` → `/etc/openvpn/crl.pem` | Certificate revocation list |
| `/etc/openvpn/clients/<user>.ovpn` | Self-contained client profile |
| `/etc/openvpn/clients/profiles.txt` | List served by the file server |
| `/etc/openvpn/ccd/<user>` | Per-client config (static IP, route push) |
| `/etc/openvpn/server-meta.conf` | Status-bar metadata (WAN IPs, port, routing) |
| `/var/log/vpn-manager.log` | Menu actions audit |
| `/var/log/vpn-audit.log` | Auth success / failure / admin actions |
| `/var/log/vpn-sessions.log` | Connect / disconnect / duration / bytes |

---

## Common workflows

### Onboard a new employee

```bash
sudo vpn-menu      # → 3 → 1 → walk through prompts
```

Then hand off the generated `.ovpn` via WinSCP, or run
`vpn-fileserver-start` and give them the one-liner install command.

### Off-board a leaver

```bash
sudo vpn-menu      # → 3 → 3 → enter username
```

Single command path:

```bash
sudo vpn-user-del leaver
```

Both revoke the cert immediately — even if the leaver kept the
`.ovpn`, it stops working.

### Daily check — who's online?

```bash
sudo vpn-menu      # → 6 → 1 (active connections)
```

Or quicker:

```bash
sudo vpn-user-list online
```

Or open the web dashboard at `http://YOUR-SERVER/vpn-dashboard.html`.

### Audit a specific user

```bash
sudo vpn-menu      # → 3 → 2 (list) then 3 → 6 (show .ovpn)
sudo vpn-menu      # → 6 → tail vpn-sessions.log
```

Or:

```bash
sudo vpn-user-show alice
grep "^alice" /var/log/vpn-sessions.log
```

### Add a second WAN for failover

```bash
sudo vpn-menu      # → 5 → update WAN IPs → regenerate all .ovpn
```

Existing clients get the new failover IPs when they re-import the
regenerated `.ovpn`. If they don't re-import, they keep working on
the primary WAN until it fails — at which point they'd need the
updated file.

### Disable internet-over-VPN (default) and enable for compliance

```bash
sudo vpn-menu      # → 4 → toggle routing mode
sudo systemctl reload openvpn@server
```

---

## TL;DR

- **One command for everything:** `sudo vpn-menu`
- All 8 menu options work — same as the standalone `vpn-manager.sh`
- For scripts, the `vpn-user-*` CLI commands hit the same data
- The web **Control Center** dashboard (`vpn-control.html`) handles per-user disconnect and live monitoring, but creating / deleting users still happens through the menu (or the CLI)
