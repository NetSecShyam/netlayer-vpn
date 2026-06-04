# Installation Guide

Complete deployment from a fresh AWS Ubuntu instance to a 1000-user
production VPN with dashboards and monitoring.

---

## 0. Prerequisites

- AWS EC2 instance: **Ubuntu 24.04 LTS** on `t3.medium` (2 vCPU, 4 GB)
- 20 GB gp3 root volume
- Elastic IP allocated and associated
- AWS Security Group inbound rules:

| Port | Protocol | Source | Purpose |
|---|---|---|---|
| 22 | TCP | your office IP | SSH admin |
| 80 | TCP | `0.0.0.0/0` | Dashboard (Nginx Basic Auth) |
| 1194 | UDP | `0.0.0.0/0` | OpenVPN clients |

> Do **not** open 8080, 8765 or 8766 publicly. The dashboard hits them
> through Nginx; clients hit 8766 through the VPN tunnel.

Upload the entire `Openvpn/` folder to `/home/ubuntu/Openvpn/` on the
server (use WinSCP or `scp -r`).

---

## 1. OpenVPN server install + first user

```bash
cd /home/ubuntu/Openvpn/server
chmod +x *.sh
sudo bash vpn-manager.sh
```

Menu flow:
1. **Install / Upgrade** → 1) install
2. **Configure VPN Server** → 1) auto mode → enter your public IP, port `1194`
3. **User Management** → 1) create user → set username + password → choose dynamic or static IP

Generated `.ovpn` files live in `/etc/openvpn/clients/`.

Verify:

```bash
sudo systemctl status openvpn@server
sudo cat /etc/openvpn/auth/users.db    # one line per user
```

---

## 2. Live Monitor (legacy dashboard, port 8765)

```bash
sudo cp vpn-monitor-api.py /usr/local/bin/
sudo tee /etc/systemd/system/vpn-monitor.service > /dev/null << 'EOF'
[Unit]
Description=VPN Monitor API
After=openvpn@server.service

[Service]
ExecStart=/usr/bin/python3 /usr/local/bin/vpn-monitor-api.py
Restart=always
User=root

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable --now vpn-monitor

# Deploy the Live Monitor HTML
sudo bash deploy-dashboard.sh
```

---

## 3. Dashboard authentication (Nginx Basic Auth)

```bash
sudo bash vpn-security-setup.sh
```

You'll be prompted for an admin username + password. After this:

- Dashboard URL: `http://YOUR-SERVER-IP/vpn-dashboard.html`
- Browser prompts for the credentials; APIs are no longer reachable
  directly from the public internet (only through the Nginx proxy).

---

## 4. Control Center (per-user actions, port 8766)

```bash
sudo bash setup-control-center.sh
```

This installer:
- Copies `vpn-agent-api.py` to `/usr/local/bin/`
- Registers and starts the `vpn-agent-api` systemd service
- Adds the OpenVPN management socket to `server.conf`
- Adds `/agent/*` proxy block to Nginx
- Copies the agent installer to `/etc/openvpn/clients/vpn-agent.sh`
- Deploys `vpn-control-dashboard.html`

Open `http://YOUR-SERVER-IP/vpn-control.html` and log in.

---

## 5. File server for client distribution

```bash
sudo bash server-setup.sh
```

Starts a Python HTTP server on `:8080` serving `vpn-setup.sh` and the
`.ovpn` files only when you need it. Control with:

```bash
vpn-fileserver-start    # before a client install session
vpn-fileserver-stop     # when finished
vpn-fileserver-status
```

Install the admin shortcut commands once:

```bash
sudo bash install-vpn-cmds.sh
```

This adds: `vpn-status`, `vpn-monitor-restart`, `vpn-monitor-status`,
`vpn-monitor-log`, `vpn-profiles-refresh`.

---

## 6. Production tuning for 1000+ clients

After a clean install, apply the kernel + OpenVPN tuning that lets the
same hardware handle 1000+ concurrent clients without disconnect issues.

```bash
sudo bash << 'PATCH'
set -e

# Kernel — larger UDP buffers (fixes morning-rush TLS handshake drops)
tee /etc/sysctl.d/99-vpn.conf > /dev/null << 'EOF'
net.core.rmem_max     = 16777216
net.core.wmem_max     = 16777216
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.ipv4.udp_mem      = 65536 131072 262144
net.netfilter.nf_conntrack_udp_timeout         = 60
net.netfilter.nf_conntrack_udp_timeout_stream  = 300
EOF
sysctl --system

# systemd — raise FD limit
mkdir -p /etc/systemd/system/openvpn@.service.d
tee /etc/systemd/system/openvpn@.service.d/limits.conf > /dev/null << 'EOF'
[Service]
LimitNOFILE=65536
LimitNPROC=65536
EOF
systemctl daemon-reload

# OpenVPN — raise max-clients, fix ping-restart
cp /etc/openvpn/server.conf /etc/openvpn/server.conf.bak.$(date +%F)
sed -i 's/^max-clients.*/max-clients 1500/'   /etc/openvpn/server.conf
sed -i 's/^ping-restart 0$/ping-restart 600/' /etc/openvpn/server.conf

# Apply
systemctl restart openvpn@server
PATCH
```

Then install the maintenance crons (ghost-session purge + capacity
monitor):

```bash
sudo tee /usr/local/bin/vpn-purge-ghosts.sh > /dev/null << 'EOF'
#!/bin/bash
curl -s http://127.0.0.1:8766/status | python3 - << 'PY'
import json, sys, urllib.request
d = json.load(sys.stdin)
killed = 0
for c in d.get("clients", []):
    if c.get("is_ghost"):
        try:
            urllib.request.urlopen(
                f"http://127.0.0.1:8766/disconnect/{c['username']}",
                data=b"", timeout=5)
            killed += 1
        except Exception as e:
            print(f"failed {c['username']}: {e}")
print(f"purged {killed} ghost session(s)")
PY
EOF
sudo chmod +x /usr/local/bin/vpn-purge-ghosts.sh

sudo tee /usr/local/bin/vpn-watch.sh > /dev/null << 'EOF'
#!/bin/bash
MAX=$(grep -E '^max-clients' /etc/openvpn/server.conf | awk '{print $2}')
NOW=$(awk 'NF>=4 && $1!~/^(Common|ROUTING|Updated|OpenVPN|GLOBAL)/' \
      /var/log/openvpn-status.log 2>/dev/null | wc -l)
PCT=$(( NOW * 100 / MAX ))
TS=$(date '+%F %T')
echo "$TS  sessions=$NOW / max=$MAX  ($PCT%)" >> /var/log/vpn-capacity.log
EOF
sudo chmod +x /usr/local/bin/vpn-watch.sh

( sudo crontab -l 2>/dev/null ;
  echo "0   6 * * 1-5    /usr/local/bin/vpn-purge-ghosts.sh >> /var/log/vpn-purge.log 2>&1"
  echo "*/2 7-10 * * 1-5 /usr/local/bin/vpn-purge-ghosts.sh >> /var/log/vpn-purge.log 2>&1"
  echo "*/5 *   * * *    /usr/local/bin/vpn-purge-ghosts.sh >> /var/log/vpn-purge.log 2>&1"
  echo "*   *   * * *    /usr/local/bin/vpn-watch.sh"
) | sudo crontab -
```

---

## 7. Client install

### Windows

1. Install [OpenVPN Connect](https://openvpn.net/client/) from openvpn.net
2. On the server, start the file server: `vpn-fileserver-start`
3. Download the user's `.ovpn` via WinSCP from `/etc/openvpn/clients/`
4. Import into OpenVPN Connect → enter username + password → connect

### Linux (one command)

On the server: `vpn-fileserver-start`

On the client:

```bash
# Step 1: install the VPN
wget -qO /tmp/s.sh http://YOUR-SERVER-IP:8080/vpn-setup.sh \
  && sudo bash /tmp/s.sh

# Step 2: install the agent (for live monitoring + remote disconnect)
wget -qO /tmp/a.sh http://YOUR-SERVER-IP:8080/vpn-agent.sh \
  && sudo bash /tmp/a.sh
```

When done with the batch: `vpn-fileserver-stop` on the server.

Verify on the client:

```bash
sudo systemctl status openvpn-client@client    # tunnel up
sudo systemctl status vpn-agent                # agent running
ip addr show tun0                              # has 172.16.x.x
```

The client appears on the Control dashboard within ~30 seconds.

---

## 8. Daily operations

```bash
# Live status of everything
vpn-status

# Add/remove users (then dashboard auto-refreshes)
sudo bash /home/ubuntu/Openvpn/server/vpn-manager.sh   # menu 3

# After adding a user
vpn-profiles-refresh

# Manage services
sudo systemctl restart openvpn@server
sudo systemctl restart vpn-monitor
sudo systemctl restart vpn-agent-api

# Watch capacity
sudo tail -f /var/log/vpn-capacity.log

# Watch ghost cleanup
sudo tail -f /var/log/vpn-purge.log

# Session events
sudo tail -f /var/log/vpn-sessions.log
```

---

## 9. Diagnostic snapshot

If anything misbehaves, run this **read-only** diagnostic and share the
output:

```bash
sudo bash /home/ubuntu/Openvpn/server/vpn-snapshot.sh
```

Captures system state, OpenVPN config, kernel sysctls, session count,
recent log failures — without modifying anything.

---

## 10. Uninstall

If you ever need to tear it all down:

```bash
sudo bash /home/ubuntu/Openvpn/server/vpn-uninstall.sh
```

Removes packages, configs, certs, firewall rules, services, and logs.
Offers a reboot at the end.
