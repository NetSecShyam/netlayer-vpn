#!/bin/bash
# ============================================================
#  Enterprise OpenVPN Control Center — Automated Installer
#
#  Run on a fresh Ubuntu 22.04 / 24.04 AWS instance:
#      sudo bash deploy.sh
#
#  Asks ~5 questions, then installs unattended in ~10 minutes:
#    - OpenVPN server (production-tuned for 1000+ clients)
#    - Monitor API (port 8765) + Live Monitor dashboard
#    - Agent  API (port 8766) + Control Center dashboard
#    - Nginx Basic Auth in front of both
#    - File server (port 8080) for client distribution
#    - Admin shortcut commands + maintenance crons
#    - First VPN user with .ovpn ready to download
# ============================================================

set -e
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BASE="$SCRIPT_DIR"

R='\033[0;31m'; G='\033[0;32m'; Y='\033[1;33m'
C='\033[0;36m'; W='\033[1;37m'; N='\033[0m'

H()    { echo; echo -e "${C}═══════════════════════════════════════════════════════════${N}";
         echo -e "${C}  $1${N}";
         echo -e "${C}═══════════════════════════════════════════════════════════${N}"; }
OK()   { echo -e "  ${G}✔${N}  $1"; }
ERR()  { echo -e "  ${R}✘${N}  $1"; }
INFO() { echo -e "  ${Y}ℹ${N}  $1"; }
ASK()  { echo -en "  ${W}?${N}  $1"; }

# ── Pre-flight ──────────────────────────────────────────────
[[ $EUID -ne 0 ]] && { ERR "Run as root: sudo bash $0"; exit 1; }
. /etc/os-release 2>/dev/null || true
[[ "$ID" != "ubuntu" ]] && { ERR "Ubuntu required (detected: $ID)"; exit 1; }

for f in server/vpn-monitor-api.py server/vpn-agent-api.py \
         client/vpn-setup.sh client/vpn-agent.sh \
         dashboards/vpn-dashboard.html dashboards/vpn-control-dashboard.html; do
    [[ -f "$BASE/$f" ]] || { ERR "Missing required file: $BASE/$f"; exit 1; }
done

clear
H "Enterprise OpenVPN Control Center — Automated Installer"
echo "  This script will install everything in ~10 minutes."
echo "  You'll be asked a few questions, then it runs unattended."
echo

# ── Phase 1 — Gather inputs ─────────────────────────────────
H "Step 1 / 13 — Configuration"

DETECTED_IP=$(curl -s --max-time 5 https://api.ipify.org 2>/dev/null)
ASK "Public / Elastic IP of this server [${DETECTED_IP}]: "; read PUBLIC_IP
PUBLIC_IP=${PUBLIC_IP:-$DETECTED_IP}
[[ -z "$PUBLIC_IP" ]] && { ERR "Public IP required"; exit 1; }

ASK "Dashboard admin username [admin]: "; read DASH_USER
DASH_USER=${DASH_USER:-admin}

while true; do
    ASK "Dashboard admin password (min 8 chars): "; read -s DASH_PASS; echo
    ASK "Confirm password: ";                       read -s DASH_PASS2; echo
    [[ "$DASH_PASS" == "$DASH_PASS2" && ${#DASH_PASS} -ge 8 ]] && break
    ERR "Mismatch or too short — try again."
done

ASK "First VPN user — username [user1]: "; read VPN_USER
VPN_USER=${VPN_USER:-user1}

while true; do
    ASK "VPN user password (min 8 chars): "; read -s VPN_PASS; echo
    ASK "Confirm password: ";                read -s VPN_PASS2; echo
    [[ "$VPN_PASS" == "$VPN_PASS2" && ${#VPN_PASS} -ge 8 ]] && break
    ERR "Mismatch or too short — try again."
done

echo
echo "  Summary:"
echo "    Public IP         : $PUBLIC_IP"
echo "    Dashboard admin   : $DASH_USER"
echo "    First VPN user    : $VPN_USER"
echo "    Production tuning : enabled (max-clients 1500, kernel buffers, FD limits)"
echo
ASK "Proceed with install? [y/N]: "; read CONFIRM
[[ "$CONFIRM" =~ ^[Yy]$ ]] || { INFO "Aborted by user"; exit 0; }

# ── Phase 2 — Packages ──────────────────────────────────────
H "Step 2 / 13 — Installing dependencies"
DEBIAN_FRONTEND=noninteractive apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    openvpn easy-rsa curl wget nginx apache2-utils python3 net-tools >/dev/null
OK "Packages installed"

# ── Phase 3 — PKI ───────────────────────────────────────────
H "Step 3 / 13 — Building PKI (certificates + DH params)"
EASYRSA_DIR=/etc/openvpn/easy-rsa
mkdir -p "$EASYRSA_DIR" /etc/openvpn/{ccd,clients,auth} /var/run/openvpn

if [[ ! -f /etc/openvpn/ca.crt ]]; then
    cp -r /usr/share/easy-rsa/* "$EASYRSA_DIR/"
    cd "$EASYRSA_DIR"
    ./easyrsa init-pki >/dev/null
    EASYRSA_BATCH=1 EASYRSA_REQ_CN=server  ./easyrsa build-ca nopass >/dev/null 2>&1
    EASYRSA_BATCH=1 ./easyrsa gen-req  server nopass >/dev/null 2>&1
    EASYRSA_BATCH=1 ./easyrsa sign-req server server >/dev/null 2>&1
    INFO "Generating DH parameters (~30s)..."
    ./easyrsa gen-dh >/dev/null 2>&1
    openvpn --genkey secret /etc/openvpn/ta.key
    cp pki/ca.crt           /etc/openvpn/
    cp pki/issued/server.crt /etc/openvpn/
    cp pki/private/server.key /etc/openvpn/
    cp pki/dh.pem            /etc/openvpn/
    OK "PKI built"
    cd "$BASE"
else
    INFO "PKI already exists, skipping"
fi

# ── Phase 4 — server.conf + auth + session hooks (mirror v4) ─
H "Step 4 / 13 — Writing server.conf, auth script, session hooks"

# Auth script (matches vpn-manager.sh v4 — with full audit logging)
chmod 750 /etc/openvpn/auth
cat > /etc/openvpn/auth/checkpswd.sh << 'AUTHEOF'
#!/bin/bash
USERS_FILE="/etc/openvpn/auth/users.db"
AUDIT_LOG="/var/log/vpn-audit.log"
SESSION_LOG="/var/log/vpn-sessions.log"
CREDFILE="$1"
[[ -z "$CREDFILE" || ! -f "$CREDFILE" ]] && exit 1
username=$(sed -n '1p' "$CREDFILE")
password=$(sed -n '2p' "$CREDFILE")
[[ -z "$username" || -z "$password" ]] && exit 1
stored=$(grep "^${username}:" "$USERS_FILE" | cut -d: -f2)
[[ -z "$stored" ]] && {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [AUTH-FAIL] Unknown user: $username | IP: ${untrusted_ip:-unknown}" >> "$AUDIT_LOG"
    exit 1
}
salt=$(echo "$stored" | awk -F'$' '{print $3}')
entered_hash=$(openssl passwd -6 -salt "$salt" "$password")
if [[ "$entered_hash" == "$stored" ]]; then
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [AUTH-OK]   User: $username | IP: ${untrusted_ip:-unknown}" >> "$AUDIT_LOG"
    exit 0
fi
echo "[$(date '+%Y-%m-%d %H:%M:%S')] [AUTH-FAIL] Bad password: $username | IP: ${untrusted_ip:-unknown}" >> "$AUDIT_LOG"
exit 1
AUTHEOF
chmod 700 /etc/openvpn/auth/checkpswd.sh
touch /etc/openvpn/auth/users.db
chmod 600 /etc/openvpn/auth/users.db
OK "Auth script written (via-file, audit-enabled)"

# Session-tracking hooks (matches vpn-manager.sh v4)
cat > /etc/openvpn/on-connect.sh << 'EOF'
#!/bin/bash
AUDIT_LOG="/var/log/vpn-audit.log"
SESSION_LOG="/var/log/vpn-sessions.log"
TS=$(date '+%Y-%m-%d %H:%M:%S')
echo "$TS CONNECT   user=${common_name} real_ip=${trusted_ip}:${trusted_port} vpn_ip=${ifconfig_pool_remote_ip}" >> "$SESSION_LOG"
echo "[$TS] [CONNECT]    User: ${common_name} | From: ${trusted_ip}:${trusted_port} | VPN IP: ${ifconfig_pool_remote_ip}" >> "$AUDIT_LOG"
exit 0
EOF
cat > /etc/openvpn/on-disconnect.sh << 'EOF'
#!/bin/bash
AUDIT_LOG="/var/log/vpn-audit.log"
SESSION_LOG="/var/log/vpn-sessions.log"
TS=$(date '+%Y-%m-%d %H:%M:%S')
DURATION_SEC="${time_duration:-0}"
HOURS=$((DURATION_SEC/3600)); MINS=$(((DURATION_SEC%3600)/60)); SECS=$((DURATION_SEC%60))
DURATION_FMT="${HOURS}h ${MINS}m ${SECS}s"
BYTES_IN="${bytes_received:-0}"
BYTES_OUT="${bytes_sent:-0}"
echo "$TS DISCONNECT user=${common_name} real_ip=${trusted_ip} vpn_ip=${ifconfig_pool_remote_ip} duration=${DURATION_FMT} rx=${BYTES_IN} tx=${BYTES_OUT}" >> "$SESSION_LOG"
echo "[$TS] [DISCONNECT] User: ${common_name} | Duration: ${DURATION_FMT} | RX: ${BYTES_IN}B | TX: ${BYTES_OUT}B" >> "$AUDIT_LOG"
exit 0
EOF
chmod 700 /etc/openvpn/on-connect.sh /etc/openvpn/on-disconnect.sh
touch /var/log/vpn-audit.log /var/log/vpn-sessions.log
chmod 640 /var/log/vpn-audit.log /var/log/vpn-sessions.log
OK "Session tracking scripts written"

# server.conf — mirrors vpn-manager.sh v4 with production overrides:
#   max-clients 1500 (v4 ships 100 — too low for 1000+ users)
#   no compress lz4-v2 (v4 has it — known to cap throughput at ~20 Mbps)
cat > /etc/openvpn/server.conf << EOF
# ─────────────────────────────────────────────────────────────
#  OpenVPN Server — Internal-Only Routing
#  Generated by Openvpn/deploy.sh  |  $(date)
#  Routing: Internal VPN subnet only — internet NOT tunnelled
# ─────────────────────────────────────────────────────────────

port 1194
proto udp
dev tun

# topology subnet allows static IP users to communicate
# with each other (same as dynamic IP users)
topology subnet

ca   /etc/openvpn/ca.crt
cert /etc/openvpn/server.crt
key  /etc/openvpn/server.key
dh   /etc/openvpn/dh.pem
tls-auth /etc/openvpn/ta.key 0

# ── Network (Class B 172.16.0.0/16) ──────────────────────────
server 172.16.0.0 255.255.0.0
ifconfig-pool-persist /var/log/ipp.txt
client-config-dir /etc/openvpn/ccd

# Client-to-client communication
client-to-client

# ── INTERNAL-ONLY ROUTING ────────────────────────────────────
# NO redirect-gateway. Only the VPN subnet is pushed.
# Clients reach the internet via their own local gateway.
push "route 172.16.0.0 255.255.0.0"

# ── Windows stability + production timing ────────────────────
# Server reaps idle clients after ping-restart of 600s (10 min)
ping 10
ping-restart 600
ping-timer-rem
persist-key
persist-tun
reneg-sec 0
explicit-exit-notify 3
tls-timeout 30
hand-window 30

# ── Encryption ───────────────────────────────────────────────
cipher AES-256-GCM
auth SHA256
tls-version-min 1.2

# ── Auth: username + password via-file (systemd safe) ────────
auth-user-pass-verify /etc/openvpn/auth/checkpswd.sh via-file
script-security 2
verify-client-cert none
username-as-common-name

# ── Session tracking (connect/disconnect events) ─────────────
client-connect    /etc/openvpn/on-connect.sh
client-disconnect /etc/openvpn/on-disconnect.sh

# ── Management socket (for dashboard remote disconnect) ──────
management /var/run/openvpn/server.sock unix

# ── Logging ──────────────────────────────────────────────────
status  /var/log/openvpn-status.log 30
log-append /var/log/openvpn.log
verb 3

# ── Production tuning (overrides v4 defaults) ────────────────
max-clients 1500
EOF
OK "server.conf written (internal-only routing, production-tuned)"

# server-meta.conf — read by vpn-manager.sh for status bar
cat > /etc/openvpn/server-meta.conf << EOF
SERVER_IP1=$PUBLIC_IP
SERVER_IP2=
SERVER_IP3=
SERVER_PORT=1194
SERVER_PROTO=udp
SERVER_CIPHER=AES-256-GCM
SERVER_ROUTING=internal-only
EOF
OK "server-meta.conf written (used by vpn-manager.sh status bar)"

# IP forwarding
echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-vpn-forward.conf
sysctl -w net.ipv4.ip_forward=1 >/dev/null
OK "IP forwarding enabled"

# ── Phase 5 — Production tuning ─────────────────────────────
H "Step 5 / 13 — Production tuning (kernel + systemd)"
cat > /etc/sysctl.d/99-vpn.conf << 'EOF'
net.core.rmem_max     = 16777216
net.core.wmem_max     = 16777216
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.ipv4.udp_mem      = 65536 131072 262144
net.netfilter.nf_conntrack_udp_timeout         = 60
net.netfilter.nf_conntrack_udp_timeout_stream  = 300
EOF
sysctl --system >/dev/null 2>&1
OK "Kernel UDP buffers + conntrack tuned"

mkdir -p /etc/systemd/system/openvpn@.service.d
cat > /etc/systemd/system/openvpn@.service.d/limits.conf << 'EOF'
[Service]
LimitNOFILE=65536
LimitNPROC=65536
EOF
systemctl daemon-reload
OK "systemd FD limit raised to 65536"

# ── Phase 6 — First user ────────────────────────────────────
H "Step 6 / 13 — Creating first VPN user: $VPN_USER"
cd "$EASYRSA_DIR"
EASYRSA_BATCH=1 ./easyrsa gen-req  "$VPN_USER" nopass >/dev/null 2>&1
EASYRSA_BATCH=1 ./easyrsa sign-req client "$VPN_USER" >/dev/null 2>&1
HASH=$(openssl passwd -6 "$VPN_PASS")
echo "${VPN_USER}:${HASH}" >> /etc/openvpn/auth/users.db

CA=$(cat /etc/openvpn/ca.crt)
CERT=$(awk '/BEGIN CERTIFICATE/,/END CERTIFICATE/' "pki/issued/${VPN_USER}.crt")
KEY=$(cat "pki/private/${VPN_USER}.key")
TA=$(cat /etc/openvpn/ta.key)

# .ovpn template — mirrors vpn-manager.sh v4 _generate_ovpn()
# Internal-only routing (route-nopull + explicit route push)
# 3-WAN failover lines included (extras blank until you set WAN2/WAN3 via the menu)
{
echo "# ────────────────────────────────────────────────────────"
echo "# OpenVPN Client Profile — Internal-Only Routing"
echo "# User      : $VPN_USER"
echo "# Generated : $(date)"
echo "# Routing   : Only 172.16.0.0/16 goes through VPN"
echo "#             Internet uses your normal connection"
echo "# ────────────────────────────────────────────────────────"
echo ""
echo "client"
echo "dev tun"
echo "proto udp"
echo ""
echo "# ── 3-WAN Failover ─────────────────────────────────────"
echo "remote $PUBLIC_IP 1194"
echo "resolv-retry infinite"
echo "connect-retry 3 10"
echo "connect-retry-max unlimited"
echo ""
echo "nobind"
echo "persist-key"
echo "persist-tun"
echo ""
echo "# ── Internal-Only Routing ───────────────────────────────"
echo "# route-nopull stops server from overriding your gateway"
echo "route-nopull"
echo "# Only pull the VPN subnet route from server"
echo "route 172.16.0.0 255.255.0.0"
echo ""
echo "# ── Auth ────────────────────────────────────────────────"
echo "auth-user-pass"
echo "auth-nocache"
echo ""
echo "# ── Encryption ──────────────────────────────────────────"
echo "cipher AES-256-GCM"
echo "auth SHA256"
echo "tls-version-min 1.2"
echo "key-direction 1"
echo ""
echo "# ── Stability (Windows-friendly) ────────────────────────"
echo "keepalive 10 86400"
echo "reneg-sec 0"
echo "tls-timeout 30"
echo "hand-window 30"
echo "explicit-exit-notify 3"
echo "remote-cert-tls server"
echo "verb 3"
echo "mute 20"
echo ""
echo "# ── Embedded Certs ──────────────────────────────────────"
echo "<ca>"
echo "$CA"
echo "</ca>"
echo ""
echo "<cert>"
echo "$CERT"
echo "</cert>"
echo ""
echo "<key>"
echo "$KEY"
echo "</key>"
echo ""
echo "<tls-auth>"
echo "$TA"
echo "</tls-auth>"
} > /etc/openvpn/clients/${VPN_USER}.ovpn
chmod 600 /etc/openvpn/clients/${VPN_USER}.ovpn
cd "$BASE"
OK "User created; .ovpn at /etc/openvpn/clients/${VPN_USER}.ovpn"

# ── Phase 7 — Start OpenVPN ─────────────────────────────────
H "Step 7 / 13 — Starting OpenVPN server"
systemctl enable openvpn@server >/dev/null 2>&1
systemctl restart openvpn@server
sleep 3
if systemctl is-active --quiet openvpn@server; then
    OK "openvpn@server running"
else
    ERR "openvpn@server failed to start"
    journalctl -u openvpn@server -n 20 --no-pager
    exit 1
fi

# ── Phase 8 — Monitor API ───────────────────────────────────
H "Step 8 / 13 — Monitor API service (port 8765)"
cp "$BASE/server/vpn-monitor-api.py" /usr/local/bin/vpn-monitor-api.py
chmod +x /usr/local/bin/vpn-monitor-api.py
cat > /etc/systemd/system/vpn-monitor.service << 'EOF'
[Unit]
Description=VPN Monitor API
After=network.target openvpn@server.service

[Service]
ExecStart=/usr/bin/python3 /usr/local/bin/vpn-monitor-api.py
Restart=always
RestartSec=5
User=root

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now vpn-monitor >/dev/null 2>&1
sleep 2
systemctl is-active --quiet vpn-monitor && OK "vpn-monitor running" || ERR "vpn-monitor failed"

# ── Phase 9 — Agent API ─────────────────────────────────────
H "Step 9 / 13 — Agent API service (port 8766)"
cp "$BASE/server/vpn-agent-api.py" /usr/local/bin/vpn-agent-api.py
chmod +x /usr/local/bin/vpn-agent-api.py
mkdir -p /var/lib/vpn-agent
chmod 700 /var/lib/vpn-agent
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
systemctl enable --now vpn-agent-api >/dev/null 2>&1
sleep 2
systemctl is-active --quiet vpn-agent-api && OK "vpn-agent-api running" || ERR "vpn-agent-api failed"

# ── Phase 10 — Nginx Basic Auth + proxy ─────────────────────
H "Step 10 / 13 — Nginx Basic Auth + reverse proxy"
htpasswd -bc /etc/nginx/dashboard-users.htpasswd "$DASH_USER" "$DASH_PASS" >/dev/null
chmod 640 /etc/nginx/dashboard-users.htpasswd
chown root:www-data /etc/nginx/dashboard-users.htpasswd

cat > /etc/nginx/sites-available/vpn-dashboard << 'EOF'
server {
    listen 80 default_server;
    server_name _;
    root /var/www/html;
    index index.html;

    auth_basic           "VPN Dashboard";
    auth_basic_user_file /etc/nginx/dashboard-users.htpasswd;

    location / { try_files $uri $uri/ =404; }

    location /api/ {
        rewrite ^/api/(.*) /$1 break;
        proxy_pass            http://127.0.0.1:8765;
        proxy_http_version    1.1;
        proxy_set_header      Host $host;
        proxy_read_timeout    15s;
        proxy_connect_timeout 5s;
    }

    location /agent/ {
        rewrite ^/agent/(.*) /$1 break;
        proxy_pass            http://127.0.0.1:8766;
        proxy_http_version    1.1;
        proxy_set_header      Host $host;
        proxy_read_timeout    15s;
        proxy_connect_timeout 5s;
    }
}
EOF
ln -sf /etc/nginx/sites-available/vpn-dashboard /etc/nginx/sites-enabled/vpn-dashboard
rm -f /etc/nginx/sites-enabled/default
if nginx -t >/dev/null 2>&1; then
    systemctl reload nginx
    OK "Nginx configured + reloaded"
else
    ERR "Nginx config invalid"
    nginx -t
    exit 1
fi

# ── Phase 11 — Dashboards ───────────────────────────────────
H "Step 11 / 13 — Deploying dashboards"
cp "$BASE/dashboards/vpn-dashboard.html"         /var/www/html/vpn-dashboard.html
cp "$BASE/dashboards/vpn-control-dashboard.html" /var/www/html/vpn-control.html
chmod 644 /var/www/html/vpn-*.html
chown www-data:www-data /var/www/html/vpn-*.html
OK "Live Monitor + Control Center dashboards live"

# ── Phase 12 — File server + admin commands ─────────────────
H "Step 12 / 13 — File server + admin commands"
cp "$BASE/client/vpn-setup.sh" /etc/openvpn/clients/vpn-setup.sh
cp "$BASE/client/vpn-agent.sh" /etc/openvpn/clients/vpn-agent.sh
sed -i "s|SERVER_IP=\"YOUR_SERVER_IP\"|SERVER_IP=\"$PUBLIC_IP\"|" /etc/openvpn/clients/vpn-setup.sh
sed -i "s|SERVER_IP=\"YOUR_SERVER_IP\"|SERVER_IP=\"$PUBLIC_IP\"|" /etc/openvpn/clients/vpn-agent.sh
chmod 755 /etc/openvpn/clients/vpn-setup.sh /etc/openvpn/clients/vpn-agent.sh
ls /etc/openvpn/clients/*.ovpn 2>/dev/null | xargs -I{} basename {} \
    > /etc/openvpn/clients/profiles.txt 2>/dev/null || true

cat > /usr/local/bin/vpn-fileserver.py << 'EOF'
#!/usr/bin/env python3
import http.server, os, socketserver
os.chdir("/etc/openvpn/clients")
class H(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a): pass
class S(socketserver.TCPServer): allow_reuse_address = True
with S(("0.0.0.0", 8080), H) as s: s.serve_forever()
EOF
chmod +x /usr/local/bin/vpn-fileserver.py
cat > /etc/systemd/system/vpn-fileserver.service << 'EOF'
[Unit]
Description=VPN File Server (serves .ovpn + installers)
After=network.target

[Service]
ExecStart=/usr/bin/python3 /usr/local/bin/vpn-fileserver.py
Restart=on-failure
User=root

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload

# Admin shortcuts
cat > /usr/local/bin/vpn-fileserver-start << 'EOF'
#!/bin/bash
ls /etc/openvpn/clients/*.ovpn 2>/dev/null | xargs -I{} basename {} \
    > /etc/openvpn/clients/profiles.txt
systemctl start vpn-fileserver
echo "File server running on port 8080"
EOF
cat > /usr/local/bin/vpn-fileserver-stop << 'EOF'
#!/bin/bash
systemctl stop vpn-fileserver
echo "File server stopped"
EOF
cat > /usr/local/bin/vpn-fileserver-status << 'EOF'
#!/bin/bash
systemctl status vpn-fileserver --no-pager
EOF
cat > /usr/local/bin/vpn-profiles-refresh << 'EOF'
#!/bin/bash
ls /etc/openvpn/clients/*.ovpn 2>/dev/null | xargs -I{} basename {} \
    > /etc/openvpn/clients/profiles.txt
echo "Profiles refreshed: $(wc -l < /etc/openvpn/clients/profiles.txt) file(s)"
EOF
cat > /usr/local/bin/vpn-status << 'EOF'
#!/bin/bash
echo "=== Services ==="
for s in openvpn@server vpn-monitor vpn-agent-api vpn-fileserver nginx; do
    printf "  %-22s %s\n" "$s" "$(systemctl is-active $s 2>/dev/null)"
done
echo
echo "=== Sessions ==="
n=$(awk 'NF>=4 && $1!~/^(Common|ROUTING|Updated|OpenVPN|GLOBAL)/' \
   /var/log/openvpn-status.log 2>/dev/null | wc -l)
echo "  $n active"
EOF
chmod +x /usr/local/bin/vpn-fileserver-* /usr/local/bin/vpn-profiles-refresh /usr/local/bin/vpn-status

# Full management menu — vpn-manager.sh installed as both names.
# 'vpn-manager' is the canonical command; 'vpn-menu' is a friendly alias.
# vpn-manager.sh has the original 8-option menu from v4 FINAL:
#   1) Install / Upgrade   2) Configure server   3) User Management
#   4) Routing Options     5) WAN / Failover     6) Monitoring & Logs
#   7) Config Summary      8) Exit
cp "$BASE/server/vpn-manager.sh" /usr/local/bin/vpn-manager
chmod +x /usr/local/bin/vpn-manager
ln -sf /usr/local/bin/vpn-manager /usr/local/bin/vpn-menu

# CLI shortcuts for scripted user management (one-liners, no menu).
# Backed by vpn-user.sh which edits the same files as the menu.
cp "$BASE/server/vpn-user.sh" /usr/local/bin/vpn-user
chmod +x /usr/local/bin/vpn-user
for sub in add del list show reset; do
    ln -sf /usr/local/bin/vpn-user /usr/local/bin/vpn-user-${sub}
done
OK "File server unit + admin commands installed (vpn-menu / vpn-manager, vpn-user-*)"

# ── Phase 13 — Maintenance crons ────────────────────────────
H "Step 13 / 13 — Maintenance crons"
cat > /usr/local/bin/vpn-purge-ghosts.sh << 'EOF'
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
        except Exception: pass
print(f"purged {killed} ghost session(s)")
PY
EOF
chmod +x /usr/local/bin/vpn-purge-ghosts.sh

cat > /usr/local/bin/vpn-watch.sh << 'EOF'
#!/bin/bash
MAX=$(grep -E '^max-clients' /etc/openvpn/server.conf | awk '{print $2}')
NOW=$(awk 'NF>=4 && $1!~/^(Common|ROUTING|Updated|OpenVPN|GLOBAL)/' \
      /var/log/openvpn-status.log 2>/dev/null | wc -l)
PCT=$(( NOW * 100 / MAX ))
echo "$(date '+%F %T')  sessions=$NOW / max=$MAX  ($PCT%)" \
     >> /var/log/vpn-capacity.log
EOF
chmod +x /usr/local/bin/vpn-watch.sh

( crontab -l 2>/dev/null | grep -v -E 'vpn-purge-ghosts|vpn-watch' ;
  echo "0   6 * * 1-5    /usr/local/bin/vpn-purge-ghosts.sh >> /var/log/vpn-purge.log 2>&1"
  echo "*/2 7-10 * * 1-5 /usr/local/bin/vpn-purge-ghosts.sh >> /var/log/vpn-purge.log 2>&1"
  echo "*/5 *   * * *    /usr/local/bin/vpn-purge-ghosts.sh >> /var/log/vpn-purge.log 2>&1"
  echo "*   *   * * *    /usr/local/bin/vpn-watch.sh"
) | crontab -
OK "Cron jobs installed (ghost-purge + capacity-watch)"

# ── Final report ────────────────────────────────────────────
SESSIONS=$(awk 'NF>=4 && $1!~/^(Common|ROUTING|Updated|OpenVPN|GLOBAL)/' \
           /var/log/openvpn-status.log 2>/dev/null | wc -l)

H "Installation complete ✔"
echo
echo -e "  ${W}Dashboards${N}"
echo    "    Live Monitor   : http://$PUBLIC_IP/vpn-dashboard.html"
echo    "    Control Center : http://$PUBLIC_IP/vpn-control.html"
echo    "    Login          : $DASH_USER / (your chosen password)"
echo
echo -e "  ${W}First VPN user${N}"
echo    "    Username       : $VPN_USER"
echo    "    .ovpn file     : /etc/openvpn/clients/${VPN_USER}.ovpn"
echo
echo -e "  ${W}Service status${N}"
for s in openvpn@server vpn-monitor vpn-agent-api nginx; do
    printf "    %-15s %s\n" "$s" "$(systemctl is-active $s)"
done
echo "    sessions now    $SESSIONS"
echo
echo -e "  ${W}AWS Security Group reminder — make sure these are open inbound:${N}"
echo    "    22/tcp   from your office IP"
echo    "    80/tcp   from anywhere (Nginx Basic Auth protects it)"
echo    "    1194/udp from anywhere (VPN clients)"
echo    "  Do NOT expose 8080 / 8765 / 8766 publicly."
echo
echo -e "  ${W}Next steps${N}"
echo    "    1. Download ${VPN_USER}.ovpn via WinSCP and import into OpenVPN Connect"
echo    "    2. Open http://$PUBLIC_IP/vpn-control.html to see the dashboard"
echo    "    3. Manage the server — sudo vpn-menu  (full 8-option menu):"
echo    "         1) Install / Upgrade     2) Configure server   3) User Management"
echo    "         4) Routing Options       5) WAN / Failover     6) Monitoring & Logs"
echo    "         7) Configuration Summary 8) Exit"
echo    "       Or for scripted one-liners:"
echo    "         sudo vpn-user-add <name>    sudo vpn-user-del <name>"
echo    "         sudo vpn-user-list          sudo vpn-user-reset <name>"
echo    "    4. Mass-deploy Linux clients:"
echo    "         vpn-fileserver-start"
echo    "         # on each client:"
echo    "         wget -qO /tmp/s.sh http://$PUBLIC_IP:8080/vpn-setup.sh && sudo bash /tmp/s.sh"
echo    "         wget -qO /tmp/a.sh http://$PUBLIC_IP:8080/vpn-agent.sh  && sudo bash /tmp/a.sh"
echo    "         vpn-fileserver-stop   # when done"
echo
echo -e "  ${W}Useful commands${N}"
echo    "    vpn-status                       — live service + session count"
echo    "    sudo bash $BASE/server/vpn-snapshot.sh — full diagnostic"
echo    "    sudo tail -f /var/log/vpn-capacity.log — per-minute capacity log"
echo    "    sudo tail -f /var/log/vpn-purge.log    — ghost cleanup log"
echo
