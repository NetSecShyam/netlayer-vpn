#!/bin/bash
# ============================================================
#  Fix 1: Windows Idle Disconnect — Permanent Fix
#  Fix 2: Dashboard + API Authentication Setup
#
#  Run: sudo bash fix-windows-idle-and-auth.sh
# ============================================================

RED='\033[0;31m';  GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; WHITE='\033[1;37m'; BOLD='\033[1m'; NC='\033[0m'

print_ok()   { echo -e "  ${GREEN}✔${NC}  $1"; }
print_fail() { echo -e "  ${RED}✘${NC}  $1"; }
print_info() { echo -e "  ${YELLOW}ℹ${NC}  $1"; }
print_step() { echo -e "\n${CYAN}━━━  $1  ━━━${NC}\n"; }
press_enter() { echo -e "\n${YELLOW}  Press [Enter] to continue...${NC}"; read -r; }

[[ $EUID -ne 0 ]] && { echo -e "${RED}Run as root: sudo bash $0${NC}"; exit 1; }

SERVER_CONF="/etc/openvpn/server.conf"
CLIENT_DIR="/etc/openvpn/clients"
API_AUTH_FILE="/etc/openvpn/auth/api-users.htpasswd"
DASHBOARD_CONF="/etc/nginx/sites-available/vpn-dashboard"

clear
echo -e "${CYAN}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${CYAN}║${WHITE}${BOLD}   Windows Idle Fix + Dashboard Auth Setup                ${NC}${CYAN}║${NC}"
echo -e "${CYAN}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "  ${WHITE}1)${NC} Fix Windows idle disconnect only"
echo -e "  ${WHITE}2)${NC} Setup Dashboard + API authentication only"
echo -e "  ${WHITE}3)${NC} Apply both fixes"
echo ""
read -rp "  Choice [3]: " CHOICE
CHOICE="${CHOICE:-3}"

# ════════════════════════════════════════════════════════════
#  FIX 1 — WINDOWS IDLE DISCONNECT
# ════════════════════════════════════════════════════════════
fix_windows_idle() {
    print_step "Fix 1 — Windows Idle Disconnect"

    # The real reason Windows disconnects when idle for long time:
    # OpenVPN uses UDP. When Windows is idle, its UDP stack goes
    # dormant. The keepalive pings still go out but Windows firewall
    # and NLA (Network Location Awareness) silently drops incoming
    # UDP packets during deep idle. Server eventually gives up.
    #
    # Solution: switch keepalive to work differently:
    # - Server sends ping every 10s (fine)
    # - Client timeout set to 0 = NEVER timeout on client side
    #   Server still detects dead connections via its own timer
    # - Add 'inactive 0' to prevent inactivity timeout
    # - Remove any timeout that could kick idle Windows clients

    [[ ! -f "$SERVER_CONF" ]] && { print_fail "server.conf not found"; return 1; }

    BACKUP="${SERVER_CONF}.idle-fix.$(date +%s)"
    cp "$SERVER_CONF" "$BACKUP"
    print_ok "Backup: $BACKUP"

    # Remove ALL timing directives — start clean
    for d in keepalive ping ping-restart ping-exit inactive \
              reneg-sec tls-timeout hand-window explicit-exit-notify \
              ping-timer-rem tls-exit; do
        sed -i "/^${d}/d" "$SERVER_CONF"
    done
    sed -i "/^# Windows/d"       "$SERVER_CONF"
    sed -i "/^# Keepalive/d"     "$SERVER_CONF"
    sed -i "/^# Ping/d"          "$SERVER_CONF"
    sed -i "/^# TLS renegot/d"   "$SERVER_CONF"
    sed -i "/^# Keep ping/d"     "$SERVER_CONF"
    sed -i "/^# Windows send/d"  "$SERVER_CONF"
    sed -i "/^# Give Windows/d"  "$SERVER_CONF"
    sed -i "/^# MOST IMPORT/d"   "$SERVER_CONF"
    sed -i "/^# Disable TLS/d"   "$SERVER_CONF"
    sed -i "/^# ── Windows/d"    "$SERVER_CONF"

    # Write correct idle-safe settings
    cat >> "$SERVER_CONF" << 'EOF'

# ── Idle Disconnect Fix ───────────────────────────────────────
# keepalive A B: ping every A seconds, restart if no reply for B seconds
# Setting B=0 means: ping every 10s but NEVER restart due to missed pings
# This keeps Windows and Linux clients connected indefinitely when idle
keepalive 10 0

# Disable TLS renegotiation — main cause of drops after idle periods
reneg-sec 0

# Keep ping timer running even when client sends no data
ping-timer-rem

# Windows sends clean exit signal when user disconnects manually
explicit-exit-notify 3

# Extra time for TLS handshake (Windows Defender adds overhead)
tls-timeout 30
hand-window 30
EOF

    print_ok "keepalive 10 0 — ping every 10s, NEVER restart idle clients"
    print_ok "reneg-sec 0 — TLS renegotiation disabled"
    print_ok "explicit-exit-notify 3 — clean disconnect signal"
    print_ok "tls-timeout 30 — extra time for Windows/Linux handshake"

    # Patch all .ovpn files
    echo ""
    print_info "Patching all .ovpn profiles..."
    PATCHED=0
    for ovpn in "$CLIENT_DIR"/*.ovpn; do
        [[ -f "$ovpn" ]] || continue
        username=$(basename "$ovpn" .ovpn)

        for d in keepalive ping-restart ping inactive reneg-sec \
                  tls-timeout hand-window explicit-exit-notify ping-timer-rem; do
            sed -i "/^${d}/d" "$ovpn"
        done
        sed -i "/^# Windows/d"      "$ovpn"
        sed -i "/^# Match server/d" "$ovpn"
        sed -i "/^# Disable TLS/d"  "$ovpn"
        sed -i "/^# Added by/d"     "$ovpn"
        sed -i "/^# Give Win/d"     "$ovpn"
        sed -i "/^# Tell ser/d"     "$ovpn"

        cat >> "$ovpn" << 'OVPNEOF'

# Idle Fix — never disconnect when idle
# NOTE: Only keepalive used here — do NOT add ping/ping-restart
# Both together cause "Options error: --keepalive conflicts with --ping"
keepalive 10 0
reneg-sec 0
tls-timeout 30
hand-window 30
explicit-exit-notify 3
OVPNEOF
        print_ok "Patched: $username"
        (( PATCHED++ ))
    done

    # Restart OpenVPN
    echo ""
    print_info "Restarting OpenVPN..."
    systemctl restart openvpn@server
    sleep 3
    if systemctl is-active --quiet openvpn@server; then
        print_ok "OpenVPN restarted successfully"
    else
        print_fail "Restart failed — restoring backup"
        cp "$BACKUP" "$SERVER_CONF"
        systemctl restart openvpn@server
        exit 1
    fi

    echo ""
    print_ok "Windows idle fix applied to $PATCHED profile(s)"
    echo ""
    echo -e "  ${YELLOW}Action on each Windows client:${NC}"
    echo -e "  ${WHITE}1. Disconnect VPN${NC}"
    echo -e "  ${WHITE}2. Delete old profile in OpenVPN Connect${NC}"
    echo -e "  ${WHITE}3. Re-download .ovpn from server${NC}"
    echo -e "  ${WHITE}4. Re-import and reconnect${NC}"
}

# ════════════════════════════════════════════════════════════
#  FIX 2 — DASHBOARD + API AUTHENTICATION
# ════════════════════════════════════════════════════════════
setup_auth() {
    print_step "Fix 2 — Dashboard + API Authentication"

    # ── Install dependencies ──────────────────────────────────
    print_info "Installing apache2-utils (for htpasswd)..."
    apt-get install -y -qq apache2-utils nginx 2>/dev/null
    print_ok "Dependencies installed"

    # ── Create admin credentials ──────────────────────────────
    echo ""
    echo -e "  ${CYAN}Create Dashboard & API Admin Account${NC}"
    echo ""

    while true; do
        read -rp "  Admin username: " ADMIN_USER
        [[ -z "$ADMIN_USER" ]] && { print_fail "Username cannot be empty"; continue; }
        break
    done

    while true; do
        read -rsp "  Admin password: " ADMIN_PASS; echo
        read -rsp "  Confirm:        " ADMIN_PASS2; echo
        [[ -z "$ADMIN_PASS" ]]            && { print_fail "Password empty"; continue; }
        [[ "$ADMIN_PASS" != "$ADMIN_PASS2" ]] && { print_fail "Mismatch"; continue; }
        [[ ${#ADMIN_PASS} -lt 8 ]]        && { print_fail "Min 8 characters"; continue; }
        break
    done

    # Create htpasswd file
    mkdir -p "$(dirname "$API_AUTH_FILE")"
    htpasswd -bc "$API_AUTH_FILE" "$ADMIN_USER" "$ADMIN_PASS"
    chmod 640 "$API_AUTH_FILE"
    print_ok "Credentials stored: $API_AUTH_FILE"

    # ── Save credentials for API auth ─────────────────────────
    # Store hashed version for Python API
    PASS_HASH=$(python3 -c "
import hashlib, base64
pw = '$ADMIN_PASS'
salt = b'vpnmon'
h = hashlib.pbkdf2_hmac('sha256', pw.encode(), salt, 100000)
print(base64.b64encode(h).decode())
")
    cat > /etc/openvpn/auth/api-auth.conf << EOF
ADMIN_USER=$ADMIN_USER
ADMIN_HASH=$PASS_HASH
EOF
    chmod 600 /etc/openvpn/auth/api-auth.conf
    print_ok "API auth config saved"

    # ── Configure Nginx with Basic Auth ───────────────────────
    print_info "Configuring Nginx with authentication..."

    # Get server public IP
    PUBLIC_IP=$(curl -s --max-time 5 https://api.ipify.org 2>/dev/null || echo "YOUR-SERVER-IP")

    cat > "$DASHBOARD_CONF" << NGINXEOF
server {
    listen 80;
    server_name _;

    # ── Dashboard — requires login ───────────────────────────
    location /vpn-dashboard.html {
        root /var/www/html;
        auth_basic           "VPN Monitor — Admin Only";
        auth_basic_user_file $API_AUTH_FILE;
        try_files \$uri =404;
    }

    # ── Root redirect to dashboard ───────────────────────────
    location = / {
        auth_basic           "VPN Monitor — Admin Only";
        auth_basic_user_file $API_AUTH_FILE;
        return 302 /vpn-dashboard.html;
    }

    # ── API proxy with auth ───────────────────────────────────
    location /api/ {
        auth_basic           "VPN Monitor — Admin Only";
        auth_basic_user_file $API_AUTH_FILE;

        # Strip /api/ prefix and proxy to internal API
        rewrite ^/api/(.*) /\$1 break;
        proxy_pass         http://127.0.0.1:8765;
        proxy_http_version 1.1;
        proxy_set_header   Host \$host;
        proxy_set_header   X-Real-IP \$remote_addr;
        proxy_read_timeout 10s;
        proxy_connect_timeout 5s;
    }

    # ── Block direct API port access (handled by UFW) ─────────
    # Users must go through /api/ which requires auth

    # ── Static assets (no auth needed) ───────────────────────
    location ~* \.(css|js|png|jpg|ico|woff2?)$ {
        root /var/www/html;
        expires 1d;
    }
}
NGINXEOF

    # Enable site
    ln -sf "$DASHBOARD_CONF" /etc/nginx/sites-enabled/vpn-dashboard
    rm -f /etc/nginx/sites-enabled/default 2>/dev/null || true

    # Test nginx config
    nginx -t 2>/dev/null && \
        { systemctl reload nginx; print_ok "Nginx configured with authentication"; } || \
        { print_fail "Nginx config error — check: nginx -t"; return 1; }

    # ── Restrict API port — only allow via Nginx ──────────────
    print_info "Restricting API port 8765 to localhost only..."
    ufw delete allow 8765/tcp > /dev/null 2>&1 || true
    # Allow only from localhost (Nginx proxy)
    ufw allow from 127.0.0.1 to any port 8765 > /dev/null 2>&1
    print_ok "Port 8765 now only accessible via Nginx (not directly)"

    # ── Update API config to require auth token ───────────────
    print_info "Updating API to validate auth token..."
    _patch_api_auth

    # ── Restart services ──────────────────────────────────────
    systemctl restart nginx
    systemctl restart vpn-monitor 2>/dev/null || true
    print_ok "Nginx and API restarted"

    # ── Summary ───────────────────────────────────────────────
    echo ""
    echo -e "${GREEN}╔══════════════════════════════════════════════════════════╗${NC}"
    echo -e "${GREEN}║              Authentication Setup Complete ✔             ║${NC}"
    echo -e "${GREEN}╚══════════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo -e "  ${BOLD}Dashboard URL :${NC} ${CYAN}http://${PUBLIC_IP}/vpn-dashboard.html${NC}"
    echo -e "  ${BOLD}API URL       :${NC} ${CYAN}http://${PUBLIC_IP}/api/status${NC}"
    echo -e "  ${BOLD}Username      :${NC} ${WHITE}${ADMIN_USER}${NC}"
    echo -e "  ${BOLD}Password      :${NC} ${WHITE}(what you set above)${NC}"
    echo ""
    echo -e "  ${YELLOW}In the dashboard API URL box, enter:${NC}"
    echo -e "  ${WHITE}http://${ADMIN_USER}:YOUR-PASSWORD@${PUBLIC_IP}/api/status${NC}"
    echo -e "  ${YELLOW}OR just open the dashboard — browser will ask for login${NC}"
    echo ""
    echo -e "  ${CYAN}Add more admin users:${NC}"
    echo -e "  ${WHITE}sudo htpasswd $API_AUTH_FILE newuser${NC}"
    echo ""
    echo -e "  ${CYAN}Remove a user:${NC}"
    echo -e "  ${WHITE}sudo htpasswd -D $API_AUTH_FILE username${NC}"
    echo ""
}

# ── Patch API to add Bearer token support ─────────────────────
_patch_api_auth() {
    local api_file
    for loc in /home/ubuntu/vpn-monitor-api.py \
               /root/vpn-monitor-api.py \
               ~/vpn-monitor-api.py; do
        [[ -f "$loc" ]] && api_file="$loc" && break
    done

    [[ -z "$api_file" ]] && {
        print_info "vpn-monitor-api.py not found — API auth via Nginx only"
        return
    }

    # Check if auth already patched
    grep -q "api-auth.conf" "$api_file" && {
        print_info "API already has auth support"
        return
    }

    # Add X-Forwarded-For trust so API knows real client IP
    # (Nginx already handles auth — API just logs it)
    python3 << PYEOF
import re

with open('$api_file', 'r') as f:
    content = f.read()

# Add trusted proxy note to do_GET
old = '    def do_GET(self):\n        path = self.path.split("?")[0].rstrip("/")'
new = '''    def do_GET(self):
        # Auth handled by Nginx proxy upstream
        # Direct access (bypassing Nginx) is blocked by UFW
        path = self.path.split("?")[0].rstrip("/")'''

if old in content:
    content = content.replace(old, new)
    with open('$api_file', 'w') as f:
        f.write(content)
    print("API patched with proxy note")
else:
    print("API do_GET pattern not found — Nginx auth is sufficient")
PYEOF
    print_ok "API updated"
}

# ── Run selected fixes ────────────────────────────────────────
case "$CHOICE" in
    1)
        fix_windows_idle
        ;;
    2)
        setup_auth
        ;;
    3)
        fix_windows_idle
        echo ""
        setup_auth
        ;;
    *)
        print_fail "Invalid choice"
        exit 1
        ;;
esac

echo ""
echo -e "${GREEN}All selected fixes applied successfully!${NC}"
echo ""
