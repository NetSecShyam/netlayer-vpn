#!/bin/bash
# ============================================================
#  Quick Fix — Client Config Conflict
#  Fixes: "keepalive conflicts with ping/ping-restart" error
#  Run on each affected Linux client:
#  sudo bash client-config-fix.sh
# ============================================================

CONF="/etc/openvpn/client/client.conf"

[[ $EUID -ne 0 ]] && { echo "Run as root: sudo bash $0"; exit 1; }
[[ ! -f "$CONF" ]] && { echo "Config not found: $CONF"; exit 1; }

echo "Fixing OpenVPN client config conflict..."

# Remove ALL conflicting ping/keepalive directives
sudo sed -i '/^ping /d'                "$CONF"
sudo sed -i '/^ping-restart /d'        "$CONF"
sudo sed -i '/^ping-exit /d'           "$CONF"
sudo sed -i '/^keepalive /d'           "$CONF"
sudo sed -i '/^inactive /d'            "$CONF"
sudo sed -i '/^reneg-sec /d'           "$CONF"
sudo sed -i '/^tls-timeout /d'         "$CONF"
sudo sed -i '/^hand-window /d'         "$CONF"
sudo sed -i '/^explicit-exit-notify /d' "$CONF"
sudo sed -i '/^# Windows/d'            "$CONF"
sudo sed -i '/^# Idle Fix/d'           "$CONF"
sudo sed -i '/^# Match server/d'       "$CONF"
sudo sed -i '/^# IMPORTANT/d'          "$CONF"
sudo sed -i '/^# NOTE:/d'              "$CONF"

# Add clean correct settings
cat >> "$CONF" << 'EOF'

# Idle disconnect fix — keepalive only (no ping/ping-restart)
keepalive 10 0
reneg-sec 0
tls-timeout 30
hand-window 30
explicit-exit-notify 3
EOF

echo "✔  Config fixed"

# Restart service
sudo systemctl restart openvpn-client@client 2>/dev/null || \
    sudo systemctl restart openvpn@client 2>/dev/null

sleep 2

if systemctl is-active --quiet openvpn-client@client 2>/dev/null || \
   systemctl is-active --quiet openvpn@client 2>/dev/null; then
    echo "✔  VPN service running"
    ip addr show tun0 2>/dev/null | grep 'inet ' | \
        awk '{print "✔  VPN IP: " $2}'
else
    echo "✘  Service still failing — check:"
    echo "   sudo journalctl -u openvpn-client@client --no-pager -n 20"
fi
