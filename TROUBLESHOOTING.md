# Troubleshooting

Solutions to the issues we hit during the pilot.

---

## Server side

### Windows clients can't connect in the morning — "connection timed out"

Root cause: `max-clients` reached because of overnight ghost-session
accumulation. Fix:

```bash
sudo sed -i 's/^max-clients.*/max-clients 1500/'   /etc/openvpn/server.conf
sudo sed -i 's/^ping-restart 0$/ping-restart 600/' /etc/openvpn/server.conf
sudo systemctl restart openvpn@server
```

Plus install the ghost-purge cron (see [INSTALL.md §6](INSTALL.md#6-production-tuning-for-1000-clients)).

### Log shows "TLS key negotiation failed to occur within 30 seconds"

The kernel is dropping UDP handshake packets because socket buffers
are at the default 208 KB. Fix:

```bash
sudo tee /etc/sysctl.d/99-vpn.conf > /dev/null << 'EOF'
net.core.rmem_max     = 16777216
net.core.wmem_max     = 16777216
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
EOF
sudo sysctl --system
```

### Dashboard returns 502 Bad Gateway on `/agent/status`

Agent API isn't running:

```bash
sudo systemctl restart vpn-agent-api
sudo journalctl -u vpn-agent-api -n 20
```

### Dashboard returns 500 Internal Server Error

Usually a permissions issue on the htpasswd file:

```bash
sudo chmod 644 /etc/openvpn/auth/dashboard-users.htpasswd
sudo chmod 755 /etc/openvpn/auth
sudo systemctl reload nginx
```

### Dashboard data is stale after a service restart

The Agent API persists state to `/var/lib/vpn-agent/state.json` every
30 s, so a restart shouldn't lose more than 30 s of data. If it does:

```bash
ls -la /var/lib/vpn-agent/state.json     # check file exists
sudo systemctl status vpn-agent-api      # service running?
sudo journalctl -u vpn-agent-api | grep STATE   # load/save logs
```

### "UFW disable" or firewall config breaks VPN clients reaching the API

The agent connects to `172.16.0.1:8766` *over the VPN tunnel*. If you
enable UFW, make sure:

```bash
sudo ufw allow from 172.16.0.0/16 to any port 8766 proto tcp
sudo ufw allow from 127.0.0.1     to any port 8766
```

### Auth-script auth fails — "Auth Username/Password verification failed"

Test the script directly:

```bash
TMP=$(mktemp); printf 'alice\nherpassword\n' > "$TMP"
sudo bash /etc/openvpn/auth/checkpswd.sh "$TMP"; echo "exit=$?"
```

`exit=0` = success, `exit=1` = wrong creds or hash format mismatch.
Re-create the user's hash:

```bash
HASH=$(openssl passwd -6 "newpassword")
sudo sed -i '/^alice:/d' /etc/openvpn/auth/users.db
echo "alice:$HASH" | sudo tee -a /etc/openvpn/auth/users.db
```

---

## Client side

### Linux: `openvpn-client@client.service` won't start, "keepalive conflicts with ping"

`.ovpn` file has both `keepalive` and `ping`/`ping-restart`. Remove the
conflicting lines:

```bash
sudo sed -i '/^ping /d;/^ping-restart /d;/^ping-exit /d' \
  /etc/openvpn/client/client.conf
sudo systemctl restart openvpn-client@client
```

### Linux: VPN connects but two clients can't ping each other

The server is missing `topology subnet` or the static IPs in `ccd/`
files have the wrong format. Run the static-IP fix from
`legacy-fixes/vpn-static-fix.sh` once on the server.

### Windows: disconnects every 10–15 minutes when idle

TLS renegotiation + keepalive defaults are too aggressive. The .ovpn
needs:

```
keepalive 10 86400
reneg-sec 0
tls-timeout 30
explicit-exit-notify 3
```

Use `legacy-fixes/fix-windows-idle-and-auth.sh` on the server, then
re-import the `.ovpn` on the Windows client.

### Agent shows wrong username on the dashboard

Symptom: every client appears as "root" or "unknown" or all overwrite
the same name. Cause: agent installer's heredoc was unquoted on an
older version. Re-download the agent — current `vpn-agent.sh` uses
single-quoted heredoc so each runtime invocation reads the local
`auth.txt` correctly:

```bash
wget -qO /tmp/a.sh http://YOUR-SERVER:8080/vpn-agent.sh
sudo bash /tmp/a.sh
sudo journalctl -u vpn-agent -n 5 | grep "detected VPN unit"
```

### Disconnect button on dashboard does nothing

Check what unit the agent detected:

```bash
sudo journalctl -u vpn-agent -n 30 | grep "detected VPN unit"
```

Must say `openvpn-client@client.service` (or whatever your real unit is).
If it shows `openvpn.service` on a system where the actual VPN runs
under `openvpn-client@client`, the agent picked the wrong one.

Test by hand: `sudo systemctl is-active openvpn-client@client` — that's
the unit the agent should be controlling.

---

## When to use the diagnostic snapshot

Any time something feels off:

```bash
sudo bash /home/ubuntu/Openvpn/server/vpn-snapshot.sh
```

Read-only. Gathers system, OpenVPN config, kernel sysctls, service
status, recent log failures. Output goes to `/tmp/vpn-snapshot-*.txt`
and to stdout. Share that file for help.

---

## Useful log files

| Path | Contents |
|---|---|
| `/var/log/openvpn.log` | OpenVPN daemon — TLS, handshakes, errors |
| `/var/log/openvpn-status.log` | Live snapshot of OpenVPN-tracked sessions (refreshed every 30 s) |
| `/var/log/vpn-sessions.log` | Connect time, disconnect time, duration, bytes |
| `/var/log/vpn-audit.log` | Auth success, auth failures, admin actions |
| `/var/log/vpn-manager.log` | vpn-manager.sh script operations |
| `/var/log/vpn-agent-api.log` | Agent API access + actions |
| `/var/log/vpn-capacity.log` | Per-minute capacity samples |
| `/var/log/vpn-purge.log` | Ghost cleanup events |
| `/var/log/nginx/access.log` | Dashboard accesses |
| `/var/log/nginx/error.log` | Auth / proxy errors |
