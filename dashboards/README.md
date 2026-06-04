# dashboards/ — web UIs served by Nginx

Static HTML files. No build step. Each one fetches JSON from its own API.

| File | URL after install | Backing API | What it shows |
|---|---|---|---|
| `vpn-dashboard.html` | `http://YOUR-SERVER/vpn-dashboard.html` | `/api/*` → `127.0.0.1:8765` | Live Monitor — all users, online/offline state, connect/disconnect history, session duration, per-user bandwidth |
| `vpn-control-dashboard.html` | `http://YOUR-SERVER/vpn-control.html` | `/agent/*` → `127.0.0.1:8766` | Control Center — real-time agent status, per-user disconnect button, on-demand speed test, ghost-session detection, online-since / last-seen timestamps |

Both pages are behind Nginx Basic Auth (`/etc/openvpn/auth/dashboard-users.htpasswd`).

## Deploy

```bash
# Live Monitor
sudo bash /home/ubuntu/Openvpn/server/deploy-dashboard.sh

# Control Center
sudo cp vpn-control-dashboard.html /var/www/html/vpn-control.html
sudo chown www-data:www-data /var/www/html/vpn-control.html
sudo chmod 644 /var/www/html/vpn-control.html
```

After updating the HTML, hard-refresh the browser (`Ctrl + Shift + R`)
to bypass cache.

## Add a dashboard user

```bash
sudo htpasswd /etc/openvpn/auth/dashboard-users.htpasswd <username>
```

## Remove a dashboard user

```bash
sudo htpasswd -D /etc/openvpn/auth/dashboard-users.htpasswd <username>
```
