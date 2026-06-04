#!/bin/bash
# ============================================================
#  VPN Control Center — Server Setup
#  Sets up:
#  1. Agent API on port 8766 (receives client heartbeats)
#  2. Control dashboard at /vpn-control.html
#  3. Nginx proxy for /agent/* routes
#  4. OpenVPN management socket for force-disconnect
#
#  Run: sudo bash setup-control-center.sh
# ============================================================

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; WHITE='\033[1;37m'; NC='\033[0m'
print_ok()   { echo -e "  ${GREEN}✔${NC}  $1"; }
print_info() { echo -e "  ${YELLOW}ℹ${NC}  $1"; }
print_step() { echo -e "\n${CYAN}━━━  $1  ━━━${NC}\n"; }

[[ $EUID -ne 0 ]] && { echo -e "${RED}Run as root: sudo bash $0${NC}"; exit 1; }

PUBLIC_IP=$(curl -s --max-time 5 https://api.ipify.org 2>/dev/null || echo "YOUR-SERVER-IP")
NGINX_CONF="/etc/nginx/sites-available/vpn-dashboard"
WEB_ROOT="/var/www/html"

clear
echo -e "${CYAN}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${CYAN}║${WHITE}       VPN Control Center — Server Setup                  ${NC}${CYAN}║${NC}"
echo -e "${CYAN}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""

# ── Step 1: Find files ────────────────────────────────────────
print_step "Step 1 — Locating files"

find_file() {
    for loc in "/home/ubuntu/$1" "/root/$1" "$HOME/$1"; do
        [[ -f "$loc" ]] && echo "$loc" && return
    done
    echo ""
}

API_SRC=$(find_file "vpn-agent-api.py")
DASH_SRC=$(find_file "vpn-control-dashboard.html")
AGENT_SRC=$(find_file "vpn-agent.sh")

[[ -z "$API_SRC" ]]   && { echo -e "  ${RED}✘${NC}  vpn-agent-api.py not found — upload it first"; exit 1; }
[[ -z "$DASH_SRC" ]]  && { echo -e "  ${RED}✘${NC}  vpn-control-dashboard.html not found — upload it first"; exit 1; }
[[ -z "$AGENT_SRC" ]] && { echo -e "  ${RED}✘${NC}  vpn-agent.sh not found — upload it first"; exit 1; }

print_ok "vpn-agent-api.py found: $API_SRC"
print_ok "vpn-control-dashboard.html found: $DASH_SRC"
print_ok "vpn-agent.sh found: $AGENT_SRC"

# ── Step 2: Patch agent script with real server IP ────────────
print_step "Step 2 — Patching agent script with server IP"

sed -i "s|SERVER_IP=\"YOUR_SERVER_IP\"|SERVER_IP=\"${PUBLIC_IP}\"|g" "$AGENT_SRC"
sed -i "s|SERVER_IP=\".*\"\$|SERVER_IP=\"${PUBLIC_IP}\"|g" "$AGENT_SRC"

# Copy to file server directory so clients can download it
cp "$AGENT_SRC" /etc/openvpn/clients/vpn-agent.sh
chmod 755 /etc/openvpn/clients/vpn-agent.sh
print_ok "Agent script patched with IP: $PUBLIC_IP"
print_ok "Copied to /etc/openvpn/clients/vpn-agent.sh"

# ── Step 3: Enable OpenVPN management socket ──────────────────
print_step "Step 3 — Enabling OpenVPN management socket"

SERVER_CONF="/etc/openvpn/server.conf"
if ! grep -q "^management " "$SERVER_CONF" 2>/dev/null; then
    echo "management /var/run/openvpn/server.sock unix" >> "$SERVER_CONF"
    print_ok "Management socket added to server.conf"
else
    print_info "Management socket already configured"
fi

mkdir -p /var/run/openvpn
systemctl restart openvpn@server 2>/dev/null || true
sleep 2
systemctl is-active --quiet openvpn@server && \
    print_ok "OpenVPN restarted with management socket" || \
    print_info "OpenVPN restart — check: systemctl status openvpn@server"

# ── Step 4: Install agent API as service ──────────────────────
print_step "Step 4 — Installing Agent API service"

cp "$API_SRC" /usr/local/bin/vpn-agent-api.py
chmod +x /usr/local/bin/vpn-agent-api.py

cat > /etc/systemd/system/vpn-agent-api.service << 'EOF'
[Unit]
Description=VPN Agent API (receives client heartbeats)
After=network.target openvpn@server.service

[Service]
ExecStart=/usr/bin/python3 /usr/local/bin/vpn-agent-api.py
Restart=always
RestartSec=5
User=root

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable vpn-agent-api
systemctl restart vpn-agent-api
sleep 2

systemctl is-active --quiet vpn-agent-api && \
    print_ok "vpn-agent-api service running on port 8766" || \
    { echo "  Service failed:"; journalctl -u vpn-agent-api --no-pager -n 10; }

# ── Step 5: Deploy control dashboard ──────────────────────────
print_step "Step 5 — Deploying control dashboard"

cp "$DASH_SRC" "$WEB_ROOT/vpn-control.html"
chmod 644 "$WEB_ROOT/vpn-control.html"
chown www-data:www-data "$WEB_ROOT/vpn-control.html"
print_ok "Dashboard deployed: $WEB_ROOT/vpn-control.html"

# ── Step 6: Add /agent/* proxy to Nginx ──────────────────────
print_step "Step 6 — Adding agent proxy routes to Nginx"

# Check if agent routes already in nginx config
if grep -q "agent" "$NGINX_CONF" 2>/dev/null; then
    print_info "Agent routes already in Nginx config"
else
    # Add agent proxy block before closing brace
    python3 << PYEOF
conf = "$NGINX_CONF"
try:
    with open(conf) as f:
        content = f.read()

    agent_block = """
    # ── Agent API proxy ──────────────────────────────────────
    location /agent/ {
        rewrite ^/agent/(.*) /\$1 break;
        proxy_pass            http://127.0.0.1:8766;
        proxy_http_version    1.1;
        proxy_set_header      Host \$host;
        proxy_set_header      X-Real-IP \$remote_addr;
        proxy_read_timeout    15s;
        proxy_connect_timeout 5s;
    }

    # ── Control dashboard ────────────────────────────────────
    location = /vpn-control.html {
        root $WEB_ROOT;
        auth_basic           "VPN Control Center";
        auth_basic_user_file /etc/openvpn/auth/dashboard-users.htpasswd;
    }
"""
    # Insert before last closing brace
    last_brace = content.rfind('}')
    content = content[:last_brace] + agent_block + content[last_brace:]

    with open(conf, 'w') as f:
        f.write(content)
    print("  Nginx config updated with agent routes")
except Exception as e:
    print(f"  Warning: {e} — add manually if needed")
PYEOF
fi

# Test and reload nginx
nginx -t 2>/dev/null && \
    { systemctl reload nginx; print_ok "Nginx reloaded with agent routes"; } || \
    { echo "Nginx config error — run: nginx -t"; }

# ── Step 7: Firewall for port 8766 ───────────────────────────
print_step "Step 7 — Firewall rules for agent API"

# Port 8766 must be open so clients can send heartbeats
# Clients connect FROM their VPN IP (172.16.x.x)
ufw allow from 172.16.0.0/16 to any port 8766 proto tcp > /dev/null 2>&1
ufw allow from 127.0.0.1 to any port 8766 > /dev/null 2>&1
ufw reload > /dev/null 2>&1 || true
print_ok "Port 8766 open for VPN subnet (172.16.0.0/16)"
print_info "Clients connect via VPN tunnel — no need to expose on public internet"

# ── Step 8: Update profiles.txt ──────────────────────────────
print_step "Step 8 — Updating file server profiles"

ls /etc/openvpn/clients/*.ovpn 2>/dev/null | \
    xargs -I{} basename {} > /etc/openvpn/clients/profiles.txt 2>/dev/null || true
print_ok "profiles.txt updated"
print_info "vpn-agent.sh is now available at http://${PUBLIC_IP}:8080/vpn-agent.sh"

# ── Summary ───────────────────────────────────────────────────
echo ""
echo -e "${GREEN}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${GREEN}║           Control Center Setup Complete ✔                ║${NC}"
echo -e "${GREEN}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "  ${WHITE}Control Dashboard :${NC} http://${PUBLIC_IP}/vpn-control.html"
echo -e "  ${WHITE}Agent API         :${NC} http://${PUBLIC_IP}/agent/status"
echo -e "  ${WHITE}Old Dashboard     :${NC} http://${PUBLIC_IP}/vpn-dashboard.html  (unchanged)"
echo ""
echo -e "  ${YELLOW}Deploy agent on each Linux client:${NC}"
echo -e "  ${WHITE}wget -qO /tmp/agent.sh http://${PUBLIC_IP}:8080/vpn-agent.sh && sudo bash /tmp/agent.sh${NC}"
echo ""
echo -e "  ${YELLOW}Services:${NC}"
echo -e "  ${WHITE}vpn-agent-api   :${NC} $(systemctl is-active vpn-agent-api)"
echo -e "  ${WHITE}vpn-monitor     :${NC} $(systemctl is-active vpn-monitor)"
echo -e "  ${WHITE}nginx           :${NC} $(systemctl is-active nginx)"
echo -e "  ${WHITE}openvpn@server  :${NC} $(systemctl is-active openvpn@server)"
echo ""
echo -e "  ${YELLOW}Admin commands:${NC}"
echo -e "  ${WHITE}systemctl status vpn-agent-api${NC}"
echo -e "  ${WHITE}journalctl -u vpn-agent-api -f${NC}"
echo -e "  ${WHITE}curl http://localhost:8766/status | python3 -m json.tool${NC}"
echo ""
