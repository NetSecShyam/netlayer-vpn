# server/ — scripts to run on the AWS Ubuntu server

| Script | Purpose | When to run |
|---|---|---|
| `vpn-manager.sh` | Menu-driven OpenVPN install, server config, user management | Once for install, then any time to add/remove users |
| `server-setup.sh` | Set up the HTTP file server on port 8080 that serves `vpn-setup.sh` and `.ovpn` files | Once during initial setup |
| `setup-control-center.sh` | Install the agent API service, agent installer in file server dir, Nginx `/agent/*` proxy, deploy control dashboard | Once during initial setup |
| `vpn-security-setup.sh` | Add Nginx Basic Auth and lock down direct API ports | Once during initial setup |
| `install-vpn-cmds.sh` | Drop the admin shortcut commands into `/usr/local/bin/` (`vpn-status`, `vpn-fileserver-start`, etc.) | Once during initial setup |
| `vpn-monitor-api.py` | Live Monitor API on port 8765 — reads OpenVPN logs, serves JSON | Installed by hand as a systemd service (see INSTALL.md §2) |
| `vpn-agent-api.py` | Control Center API on port 8766 — receives heartbeats, queues actions | Installed by `setup-control-center.sh` |
| `deploy-dashboard.sh` | Copy `vpn-dashboard.html` (Live Monitor) to `/var/www/html/` | After updating the dashboard HTML |
| `vpn-snapshot.sh` | Read-only diagnostic — captures system + OpenVPN state | Any time something feels off |
| `vpn-uninstall.sh` | Full removal: packages, configs, certs, services, logs | If you ever need a clean slate |

## Running

```bash
chmod +x *.sh
sudo bash <script-name>.sh
```

See [../INSTALL.md](../INSTALL.md) for the recommended order.
