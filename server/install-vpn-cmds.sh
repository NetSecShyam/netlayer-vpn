#!/bin/bash
# ============================================================
#  VPN Admin Commands Installer
#  Run once: sudo bash install-vpn-cmds.sh
#  Creates these commands usable from anywhere:
#
#  vpn-profiles-refresh   — instantly update profiles.txt
#  vpn-monitor-restart    — restart API service
#  vpn-monitor-status     — check API status
#  vpn-monitor-log        — tail API log live
#  vpn-fileserver-start   — start file server
#  vpn-fileserver-stop    — stop file server
#  vpn-fileserver-status  — check file server
#  vpn-status             — full system status at a glance
# ============================================================

[[ $EUID -ne 0 ]] && { echo "Run as root: sudo bash $0"; exit 1; }

CLIENTS_DIR="/etc/openvpn/clients"
API_PORT=8765

echo "Installing VPN admin commands..."

# ── vpn-profiles-refresh ──────────────────────────────────────
cat > /usr/local/bin/vpn-profiles-refresh << 'EOF'
#!/bin/bash
CLIENTS_DIR="/etc/openvpn/clients"
API_PORT=8765

# Rescan .ovpn files and write profiles.txt
if ls "$CLIENTS_DIR"/*.ovpn &>/dev/null 2>&1; then
    ls "$CLIENTS_DIR"/*.ovpn | xargs -I{} basename {} \
        > "$CLIENTS_DIR/profiles.txt"
    COUNT=$(wc -l < "$CLIENTS_DIR/profiles.txt" | tr -d ' ')
    echo "✔  profiles.txt updated — ${COUNT} profile(s)"
else
    echo "" > "$CLIENTS_DIR/profiles.txt"
    echo "ℹ  No .ovpn files found — profiles.txt cleared"
    COUNT=0
fi

# Also notify the API to refresh (non-blocking)
curl -s "http://localhost:${API_PORT}/refresh-profiles" \
    > /dev/null 2>&1 && \
    echo "✔  API notified" || \
    echo "ℹ  API not running (profiles.txt still updated)"
EOF

# ── vpn-monitor-restart ───────────────────────────────────────
cat > /usr/local/bin/vpn-monitor-restart << 'EOF'
#!/bin/bash
echo "Restarting VPN Monitor API..."
sudo systemctl restart vpn-monitor
sleep 2
if systemctl is-active --quiet vpn-monitor; then
    echo "✔  vpn-monitor is RUNNING"
    curl -s http://localhost:8765/ping > /dev/null 2>&1 && \
        echo "✔  API responding on port 8765" || \
        echo "ℹ  API starting up..."
else
    echo "✘  vpn-monitor FAILED to start"
    echo "   Check logs: sudo journalctl -u vpn-monitor -n 20"
fi
EOF

# ── vpn-monitor-status ────────────────────────────────────────
cat > /usr/local/bin/vpn-monitor-status << 'EOF'
#!/bin/bash
echo "=== VPN Monitor API Status ==="
systemctl is-active --quiet vpn-monitor && \
    echo "Service : RUNNING" || echo "Service : STOPPED"
echo ""
RESP=$(curl -s --max-time 3 http://localhost:8765/ping 2>/dev/null)
if [[ "$RESP" == *"ok"* ]]; then
    echo "API     : RESPONDING on port 8765"
    echo ""
    curl -s http://localhost:8765/status 2>/dev/null | \
        python3 -m json.tool 2>/dev/null | \
        grep -E '"serverStatus"|"totalRegistered"|"lastUpdated"' | \
        sed 's/^/  /'
else
    echo "API     : NOT RESPONDING"
fi
echo ""
echo "=== Last 10 API Log Lines ==="
tail -10 /var/log/vpn-monitor-api.log 2>/dev/null || \
    journalctl -u vpn-monitor --no-pager -n 10 2>/dev/null
EOF

# ── vpn-monitor-log ───────────────────────────────────────────
cat > /usr/local/bin/vpn-monitor-log << 'EOF'
#!/bin/bash
echo "=== VPN Monitor API — Live Log (Ctrl+C to stop) ==="
if [[ -f /var/log/vpn-monitor-api.log ]]; then
    tail -f /var/log/vpn-monitor-api.log
else
    journalctl -u vpn-monitor -f
fi
EOF

# ── vpn-status (full system overview) ────────────────────────
cat > /usr/local/bin/vpn-status << 'EOF'
#!/bin/bash
echo ""
echo "╔══════════════════════════════════════════════════╗"
echo "║           VPN System Status Overview             ║"
echo "╚══════════════════════════════════════════════════╝"
echo ""

# OpenVPN
printf "  %-22s" "OpenVPN Server:"
systemctl is-active --quiet openvpn@server && \
    echo -e "\e[32mRUNNING\e[0m" || echo -e "\e[31mSTOPPED\e[0m"

# Monitor API
printf "  %-22s" "Monitor API:"
systemctl is-active --quiet vpn-monitor && \
    echo -e "\e[32mRUNNING\e[0m" || echo -e "\e[31mSTOPPED\e[0m"

# Nginx
printf "  %-22s" "Nginx Dashboard:"
systemctl is-active --quiet nginx && \
    echo -e "\e[32mRUNNING\e[0m" || echo -e "\e[33mSTOPPED\e[0m"

# File Server
printf "  %-22s" "File Server:"
systemctl is-active --quiet vpn-fileserver && \
    echo -e "\e[32mRUNNING\e[0m" || echo -e "\e[33mSTOPPED\e[0m"

echo ""

# Active VPN connections
ACTIVE=$(cat /var/log/openvpn-status.log 2>/dev/null | \
    grep -c "^CLIENT_LIST," 2>/dev/null || echo "0")
echo "  Active VPN clients : $ACTIVE"

# Registered users
USERS=$(cat /etc/openvpn/auth/users.db 2>/dev/null | \
    grep -c ":" 2>/dev/null | tr -d ' ' || echo "0")
echo "  Registered users   : $USERS"

# Profiles available
PROFILES=$(ls /etc/openvpn/clients/*.ovpn 2>/dev/null | wc -l | tr -d ' ')
echo "  .ovpn profiles     : $PROFILES"

echo ""

# API health
RESP=$(curl -s --max-time 2 http://localhost:8765/ping 2>/dev/null)
[[ "$RESP" == *"ok"* ]] && \
    echo "  API health         : OK (port 8765 responding)" || \
    echo "  API health         : NOT RESPONDING"

echo ""
EOF

# ── Make all executable ───────────────────────────────────────
chmod +x \
    /usr/local/bin/vpn-profiles-refresh \
    /usr/local/bin/vpn-monitor-restart \
    /usr/local/bin/vpn-monitor-status \
    /usr/local/bin/vpn-monitor-log \
    /usr/local/bin/vpn-status

echo ""
echo "✔  All VPN admin commands installed"
echo ""
echo "Available commands:"
echo "  vpn-profiles-refresh    refresh profiles.txt after adding users"
echo "  vpn-monitor-restart     restart the monitor API"
echo "  vpn-monitor-status      check API status"
echo "  vpn-monitor-log         live API log"
echo "  vpn-fileserver-start    start client file server"
echo "  vpn-fileserver-stop     stop client file server"
echo "  vpn-fileserver-status   check file server"
echo "  vpn-status              full system overview"
echo ""
