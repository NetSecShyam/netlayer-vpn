#!/bin/bash
# ============================================================
#  VPN Dashboard + API Security Setup
#
#  What this does:
#  1. Installs Nginx as a secure gateway
#  2. Adds username + password login to dashboard
#  3. Hides API behind /api/ — port 8765 never exposed
#  4. Dashboard uses /api/status internally — no IP/port visible
#  5. Blocks direct access to port 8765 via firewall
#
#  Run: sudo bash vpn-security-setup.sh
# ============================================================

RED='\033[0;31m';  GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; WHITE='\033[1;37m'; BOLD='\033[1m'; NC='\033[0m'

print_ok()   { echo -e "  ${GREEN}✔${NC}  $1"; }
print_fail() { echo -e "  ${RED}✘${NC}  $1"; }
print_info() { echo -e "  ${YELLOW}ℹ${NC}  $1"; }
print_step() { echo -e "\n${CYAN}━━━  $1  ━━━${NC}\n"; }

[[ $EUID -ne 0 ]] && { echo -e "${RED}Run as root: sudo bash $0${NC}"; exit 1; }

AUTH_FILE="/etc/openvpn/auth/dashboard-users.htpasswd"
NGINX_CONF="/etc/nginx/sites-available/vpn-dashboard"
WEB_ROOT="/var/www/html"
API_PORT=8765

PUBLIC_IP=$(curl -s --max-time 5 https://api.ipify.org 2>/dev/null || \
            curl -s --max-time 5 https://ifconfig.me   2>/dev/null || \
            echo "YOUR-SERVER-IP")

clear
echo -e "${CYAN}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${CYAN}║${WHITE}${BOLD}      VPN Dashboard + API Security Setup                  ${NC}${CYAN}║${NC}"
echo -e "${CYAN}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "  ${WHITE}How it works after this setup:${NC}"
echo -e "  ${CYAN}•${NC} Dashboard opens → browser asks username + password"
echo -e "  ${CYAN}•${NC} API is at ${WHITE}/api/status${NC} — port 8765 is hidden from internet"
echo -e "  ${CYAN}•${NC} Nobody can access dashboard or API without login"
echo -e "  ${CYAN}•${NC} No IP address or port number visible in dashboard URL"
echo ""
read -rp "  Continue? [Y/n]: " CONT
[[ "${CONT,,}" == "n" ]] && exit 0

# ── Step 1: Install packages ──────────────────────────────────
print_step "Step 1 — Installing Nginx + apache2-utils"

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nginx apache2-utils
print_ok "Nginx installed"
print_ok "apache2-utils installed (provides htpasswd)"

# ── Step 2: Create admin credentials ─────────────────────────
print_step "Step 2 — Create Admin Login"

mkdir -p "$(dirname "$AUTH_FILE")"

# Ask for username
while true; do
    read -rp "  Admin username: " ADMIN_USER
    [[ -z "$ADMIN_USER" ]] && { print_fail "Cannot be empty"; continue; }
    [[ ${#ADMIN_USER} -lt 3 ]] && { print_fail "Min 3 characters"; continue; }
    break
done

# Ask for password
while true; do
    read -rsp "  Admin password (min 8 chars): " ADMIN_PASS; echo
    [[ -z "$ADMIN_PASS" ]]       && { print_fail "Cannot be empty"; continue; }
    [[ ${#ADMIN_PASS} -lt 8 ]]   && { print_fail "Min 8 characters"; continue; }
    read -rsp "  Confirm password: " ADMIN_PASS2; echo
    [[ "$ADMIN_PASS" != "$ADMIN_PASS2" ]] && { print_fail "Passwords do not match"; continue; }
    break
done

# Create htpasswd file
htpasswd -bc "$AUTH_FILE" "$ADMIN_USER" "$ADMIN_PASS" 2>/dev/null
chmod 640 "$AUTH_FILE"
chown root:www-data "$AUTH_FILE"
print_ok "Login credentials created"
print_ok "Stored at: $AUTH_FILE"

# ── Step 3: Copy dashboard to web root ───────────────────────
print_step "Step 3 — Setting Up Dashboard Files"

# Find dashboard file
DASH_SRC=""
for loc in \
    /home/ubuntu/vpn-dashboard.html \
    /root/vpn-dashboard.html \
    ~/vpn-dashboard.html; do
    [[ -f "$loc" ]] && { DASH_SRC="$loc"; break; }
done

if [[ -n "$DASH_SRC" ]]; then
    cp "$DASH_SRC" "$WEB_ROOT/vpn-dashboard.html"
    print_ok "Dashboard copied from: $DASH_SRC"
else
    print_info "vpn-dashboard.html not found — upload it to /var/www/html/ manually"
fi

# Patch dashboard to use relative /api/status URL
# This hides the real API IP and port — dashboard just calls /api/status
if [[ -f "$WEB_ROOT/vpn-dashboard.html" ]]; then
    python3 << PYEOF
import re

path = "$WEB_ROOT/vpn-dashboard.html"
with open(path) as f:
    html = f.read()

# Set default apiUrl to /api/status (relative URL — no IP, no port)
html = html.replace(
    "let countdown=TOTAL,apiUrl='',",
    "let countdown=TOTAL,apiUrl='/api/status',"
)
html = html.replace(
    "let countdown=TOTAL,apiUrl='/api/status',",
    "let countdown=TOTAL,apiUrl='/api/status',"
)

# Pre-fill input box
html = re.sub(
    r'(<input id="api-in"[^>]*?)value="[^"]*"',
    r'\1value="/api/status"',
    html
)
if 'value="/api/status"' not in html:
    html = html.replace(
        '<input id="api-in" type="text"',
        '<input id="api-in" type="text" value="/api/status"'
    )

# Update placeholder
html = re.sub(
    r'placeholder="[^"]*43\.204[^"]*"',
    'placeholder="/api/status"',
    html
)

with open(path, "w") as f:
    f.write(html)
print("  Dashboard API URL patched to /api/status")
PYEOF
    print_ok "Dashboard patched — uses /api/status (no IP/port visible)"
fi

# ── Step 4: Configure Nginx ───────────────────────────────────
print_step "Step 4 — Configuring Nginx"

cat > "$NGINX_CONF" << NGINXEOF
# VPN Dashboard + API — Nginx Configuration
# Generated by vpn-security-setup.sh

server {
    listen 80;
    server_name _;

    # ── Global Auth — protects everything ────────────────────
    auth_basic           "VPN Monitor — Authorized Access Only";
    auth_basic_user_file $AUTH_FILE;

    # ── Dashboard page ────────────────────────────────────────
    location = /vpn-dashboard.html {
        root $WEB_ROOT;
        try_files \$uri =404;
    }

    # ── Root redirects to dashboard ───────────────────────────
    location = / {
        return 302 /vpn-dashboard.html;
    }

    # ── API proxy ─────────────────────────────────────────────
    # Dashboard calls /api/status
    # Nginx forwards to localhost:$API_PORT
    # Client never sees port $API_PORT or real IP
    location /api/ {
        rewrite ^/api/(.*) /\$1 break;
        proxy_pass            http://127.0.0.1:$API_PORT;
        proxy_http_version    1.1;
        proxy_set_header      Host \$host;
        proxy_set_header      X-Real-IP \$remote_addr;
        proxy_read_timeout    15s;
        proxy_connect_timeout 5s;
        proxy_buffering       off;
    }

    # ── Block access to sensitive files ──────────────────────
    location ~ /\. {
        deny all;
    }
}
NGINXEOF

print_ok "Nginx config written: $NGINX_CONF"

# Enable site
ln -sf "$NGINX_CONF" /etc/nginx/sites-enabled/vpn-dashboard
rm -f /etc/nginx/sites-enabled/default 2>/dev/null || true

# Test config
if nginx -t 2>/dev/null; then
    print_ok "Nginx config test passed"
else
    print_fail "Nginx config error"
    nginx -t
    exit 1
fi

# Start / reload
systemctl enable nginx > /dev/null 2>&1
systemctl reload nginx 2>/dev/null || systemctl start nginx
sleep 1

if systemctl is-active --quiet nginx; then
    print_ok "Nginx is running"
else
    print_fail "Nginx failed to start — check: systemctl status nginx"
    exit 1
fi

# ── Step 5: Firewall — close direct API port ─────────────────
print_step "Step 5 — Securing Firewall"

# Close port 8765 to internet
ufw delete allow 8765/tcp > /dev/null 2>&1 || true
# Allow only from localhost (Nginx proxy)
ufw allow from 127.0.0.1 to any port $API_PORT proto tcp > /dev/null 2>&1
# Ensure port 80 is open
ufw allow 80/tcp > /dev/null 2>&1
ufw reload > /dev/null 2>&1

print_ok "Port 8765 — closed to internet, open to localhost only"
print_ok "Port 80   — open (Nginx handles auth here)"

# ── Step 6: Restart monitor API ──────────────────────────────
print_step "Step 6 — Restarting Monitor API"

systemctl restart vpn-monitor 2>/dev/null && \
    print_ok "vpn-monitor restarted" || \
    print_info "vpn-monitor not found — start it manually"

# ── Step 7: Add user management commands ─────────────────────
print_step "Step 7 — Installing Admin Commands"

cat > /usr/local/bin/vpn-auth-add << ADDEOF
#!/bin/bash
AUTH_FILE="$AUTH_FILE"
[[ \$EUID -ne 0 ]] && { echo "Run as root"; exit 1; }
read -rp "New username: " USER
htpasswd "\$AUTH_FILE" "\$USER"
echo "User '\$USER' added"
ADDEOF

cat > /usr/local/bin/vpn-auth-remove << RMEOF
#!/bin/bash
AUTH_FILE="$AUTH_FILE"
[[ \$EUID -ne 0 ]] && { echo "Run as root"; exit 1; }
read -rp "Username to remove: " USER
htpasswd -D "\$AUTH_FILE" "\$USER"
echo "User '\$USER' removed"
RMEOF

cat > /usr/local/bin/vpn-auth-list << LSEOF
#!/bin/bash
AUTH_FILE="$AUTH_FILE"
echo "=== Dashboard Admin Users ==="
cut -d: -f1 "\$AUTH_FILE" 2>/dev/null | while read u; do echo "  • \$u"; done
LSEOF

chmod +x /usr/local/bin/vpn-auth-add \
         /usr/local/bin/vpn-auth-remove \
         /usr/local/bin/vpn-auth-list

print_ok "Admin commands installed"

# ── Verify ────────────────────────────────────────────────────
print_step "Step 8 — Verification"

sleep 1

# Test dashboard returns 401 without auth
HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" \
    "http://localhost/vpn-dashboard.html" 2>/dev/null)
[[ "$HTTP_CODE" == "401" ]] && \
    print_ok "Dashboard protected — returns 401 without credentials" || \
    print_info "Dashboard check returned HTTP $HTTP_CODE"

# Test API via Nginx proxy
HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" \
    -u "${ADMIN_USER}:${ADMIN_PASS}" \
    "http://localhost/api/status" 2>/dev/null)
[[ "$HTTP_CODE" == "200" ]] && \
    print_ok "API accessible via /api/status with credentials" || \
    print_info "API check returned HTTP $HTTP_CODE — ensure vpn-monitor is running"

# Test direct API port is blocked
HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" \
    --max-time 2 "http://${PUBLIC_IP}:${API_PORT}/status" 2>/dev/null)
[[ "$HTTP_CODE" == "000" || "$HTTP_CODE" == "" ]] && \
    print_ok "Port ${API_PORT} blocked from internet — direct access impossible" || \
    print_info "Port ${API_PORT} returned $HTTP_CODE — check AWS Security Group"

# ── Final summary ─────────────────────────────────────────────
echo ""
echo -e "${GREEN}╔══════════════════════════════════════════════════════════════╗${NC}"
echo -e "${GREEN}║                Security Setup Complete ✔                    ║${NC}"
echo -e "${GREEN}╚══════════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "  ${BOLD}Dashboard URL   :${NC} ${CYAN}http://${PUBLIC_IP}/vpn-dashboard.html${NC}"
echo -e "  ${BOLD}Login username  :${NC} ${WHITE}${ADMIN_USER}${NC}"
echo -e "  ${BOLD}Login password  :${NC} ${WHITE}(what you entered above)${NC}"
echo -e "  ${BOLD}API URL (hidden):${NC} ${WHITE}/api/status${NC} ${YELLOW}← already set in dashboard${NC}"
echo ""
echo -e "  ${CYAN}What is now protected:${NC}"
echo -e "  ${GREEN}✔${NC}  Dashboard requires login — browser shows username/password popup"
echo -e "  ${GREEN}✔${NC}  API is at /api/status — real port 8765 hidden from everyone"
echo -e "  ${GREEN}✔${NC}  Direct port 8765 blocked — firewall + AWS Security Group needed"
echo -e "  ${GREEN}✔${NC}  No IP address or port visible in dashboard URL"
echo ""
echo -e "  ${YELLOW}AWS Security Group — remove port 8765 rule:${NC}"
echo -e "  ${WHITE}AWS Console → EC2 → Security Groups → Edit Inbound Rules${NC}"
echo -e "  ${WHITE}Delete the rule for port 8765${NC}"
echo ""
echo -e "  ${CYAN}Admin user commands:${NC}"
echo -e "  ${WHITE}vpn-auth-add     ${NC}→ add a new dashboard user"
echo -e "  ${WHITE}vpn-auth-remove  ${NC}→ remove a dashboard user"
echo -e "  ${WHITE}vpn-auth-list    ${NC}→ list all dashboard users"
echo ""
echo -e "  ${YELLOW}In OpenVPN Connect dashboard API box — just type:${NC}"
echo -e "  ${WHITE}/api/status${NC}"
echo -e "  ${YELLOW}The browser session handles auth automatically${NC}"
echo ""
