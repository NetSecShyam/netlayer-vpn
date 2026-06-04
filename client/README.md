# client/ — scripts to run on each Linux client

These two scripts are also served by the file server on the AWS host
(port 8080) so clients can install themselves with one command.

| Script | Purpose |
|---|---|
| `vpn-setup.sh` | Installs OpenVPN, downloads the user's `.ovpn`, configures `auth.txt` with username + password, enables `openvpn-client@client.service` to start on boot |
| `vpn-agent.sh` | Installs the heartbeat agent — runs every 25 s under `vpn-agent.service`. Reports back to the Control Center API. Honours `reconnect` and `speedtest` actions from the server |

## Install from the server

On the server, start the file server first:

```bash
vpn-fileserver-start
```

Then on each client:

```bash
# Step 1 — set up the VPN connection
wget -qO /tmp/s.sh http://YOUR-SERVER-IP:8080/vpn-setup.sh && sudo bash /tmp/s.sh

# Step 2 — install the agent (Linux clients only — Windows uses OpenVPN Connect)
wget -qO /tmp/a.sh http://YOUR-SERVER-IP:8080/vpn-agent.sh && sudo bash /tmp/a.sh
```

`vpn-setup.sh` will prompt for:
- Which `.ovpn` to use (matches the username you created)
- VPN username
- VPN password (hidden as you type)

`vpn-agent.sh` is fully automatic — no prompts.

## Verify

```bash
sudo systemctl status openvpn-client@client    # tunnel
sudo systemctl status vpn-agent                # agent
sudo journalctl -u vpn-agent -n 5 | grep "detected VPN unit"
ip addr show tun0                              # 172.16.x.x
```

The client appears on the Control Center dashboard within ~30 seconds.
