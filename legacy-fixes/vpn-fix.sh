#!/bin/bash
# ============================================================
#  VPN Speed Fix + Session Log Fix
#  Run: sudo bash vpn-fix.sh
# ============================================================
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; WHITE='\033[1;37m'; NC='\033[0m'
print_ok()   { echo -e "  ${GREEN}✔${NC}  $1"; }
print_info() { echo -e "  ${YELLOW}ℹ${NC}  $1"; }
print_step() { echo -e "\n  ${CYAN}▶${NC}  $1"; }

[[ $EUID -ne 0 ]] && { echo -e "${RED}Run as root: sudo bash $0${NC}"; exit 1; }

SERVER_CONF="/etc/openvpn/server.conf"
[[ ! -f "$SERVER_CONF" ]] && { echo "server.conf not found"; exit 1; }

# ── Fix 1: Speed — disable compression ───────────────────────
print_step "Fix 1 — Disabling LZ4 compression (speed fix)"
print_info "Compression causes ~80% speed drop on fast connections (300 Mbps+)"
print_info "Removing 'compress lz4-v2' and push compress from server.conf"

cp "$SERVER_CONF" "${SERVER_CONF}.bak.$(date +%s)"
print_ok "Backup saved"

# Remove compression lines from server.conf
sed -i '/^compress/d'           "$SERVER_CONF"
sed -i '/push "compress/d'      "$SERVER_CONF"

# Add explicit disable so clients can't negotiate it either
grep -q "compress stub-v2" "$SERVER_CONF" || \
    echo "compress stub-v2" >> "$SERVER_CONF"

print_ok "Compression disabled in server.conf"

# Regenerate all .ovpn files without compress lines
print_step "Removing compress lines from all .ovpn client profiles"
for f in /etc/openvpn/clients/*.ovpn; do
    [[ -f "$f" ]] || continue
    sed -i '/^compress/d' "$f"
    echo "  ${GREEN}✔${NC}  Updated: $(basename "$f")"
done

# ── Fix 2: Session log — fix on-disconnect.sh rx/tx vars ─────
print_step "Fix 2 — Rewriting on-disconnect.sh with correct variable names"
print_info "OpenVPN uses 'bytes_received' and 'bytes_sent' (not rx/tx)"

cat > /etc/openvpn/on-disconnect.sh << 'EOF'
#!/bin/bash
AUDIT_LOG="/var/log/vpn-audit.log"
SESSION_LOG="/var/log/vpn-sessions.log"
TS=$(date '+%Y-%m-%d %H:%M:%S')

# OpenVPN environment variables available at disconnect:
USERNAME="${common_name:-unknown}"
REAL_IP="${trusted_ip:-unknown}"
VPN_IP="${ifconfig_pool_remote_ip:-unknown}"
DURATION_SEC="${time_duration:-0}"
BYTES_IN="${bytes_received:-0}"
BYTES_OUT="${bytes_sent:-0}"

HOURS=$((DURATION_SEC / 3600))
MINS=$(( (DURATION_SEC % 3600) / 60 ))
SECS=$((DURATION_SEC % 60))
DURATION_FMT="${HOURS}h ${MINS}m ${SECS}s"

echo "$TS DISCONNECT user=${USERNAME} real_ip=${REAL_IP} vpn_ip=${VPN_IP} duration=${DURATION_FMT} rx=${BYTES_IN} tx=${BYTES_OUT}" >> "$SESSION_LOG"
echo "[$TS] [DISCONNECT] User: ${USERNAME} | Duration: ${DURATION_FMT} | RX: ${BYTES_IN}B | TX: ${BYTES_OUT}B" >> "$AUDIT_LOG"
exit 0
EOF
chmod 700 /etc/openvpn/on-disconnect.sh
print_ok "on-disconnect.sh fixed"

# ── Fix 3: on-connect.sh — make sure it also logs correctly ──
print_step "Fix 3 — Rewriting on-connect.sh"
cat > /etc/openvpn/on-connect.sh << 'EOF'
#!/bin/bash
AUDIT_LOG="/var/log/vpn-audit.log"
SESSION_LOG="/var/log/vpn-sessions.log"
TS=$(date '+%Y-%m-%d %H:%M:%S')

USERNAME="${common_name:-unknown}"
REAL_IP="${trusted_ip:-unknown}"
REAL_PORT="${trusted_port:-unknown}"
VPN_IP="${ifconfig_pool_remote_ip:-unknown}"

echo "$TS CONNECT user=${USERNAME} real_ip=${REAL_IP}:${REAL_PORT} vpn_ip=${VPN_IP}" >> "$SESSION_LOG"
echo "[$TS] [CONNECT]    User: ${USERNAME} | From: ${REAL_IP}:${REAL_PORT} | VPN IP: ${VPN_IP}" >> "$AUDIT_LOG"
exit 0
EOF
chmod 700 /etc/openvpn/on-connect.sh
print_ok "on-connect.sh fixed"

# ── Verify session scripts in server.conf ─────────────────────
print_step "Verifying session scripts are in server.conf"
grep -q "client-connect"    "$SERVER_CONF" || \
    echo "client-connect    /etc/openvpn/on-connect.sh"    >> "$SERVER_CONF"
grep -q "client-disconnect" "$SERVER_CONF" || \
    echo "client-disconnect /etc/openvpn/on-disconnect.sh" >> "$SERVER_CONF"
grep -q "script-security 2" "$SERVER_CONF" || \
    echo "script-security 2" >> "$SERVER_CONF"
print_ok "Session hooks verified in server.conf"

# ── Restart service ───────────────────────────────────────────
print_step "Restarting OpenVPN service"
systemctl restart openvpn@server
sleep 2
if systemctl is-active --quiet openvpn@server; then
    print_ok "OpenVPN restarted successfully"
else
    echo -e "  ${RED}✘${NC}  Service failed — check: journalctl -xe | grep openvpn"
fi

# ── Summary ───────────────────────────────────────────────────
echo ""
echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${GREEN}  All fixes applied!${NC}"
echo ""
echo -e "  ${YELLOW}Speed fix:${NC}"
echo -e "    LZ4 compression disabled → expect 200-280 Mbps (was 20)"
echo ""
echo -e "  ${YELLOW}Session logging fix:${NC}"
echo -e "    Connect/disconnect now logged to /var/log/vpn-sessions.log"
echo -e "    Auth events logged to /var/log/vpn-audit.log"
echo ""
echo -e "  ${YELLOW}Next steps:${NC}"
echo -e "    1. Reconnect clients (re-import .ovpn — compression removed)"
echo -e "    2. Run API: sudo python3 vpn-monitor-api.py"
echo -e "    3. Open dashboard and set API_URL = http://$(hostname -I | awk '{print $1}'):8765/status"
echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""
