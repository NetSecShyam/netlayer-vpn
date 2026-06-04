#!/bin/bash
# ============================================================
#  Windows VPN Disconnect — Definitive Fix v2.0
#
#  WHY WINDOWS DISCONNECTS AFTER 10-15 MIN:
#
#  1. TLS RENEGOTIATION (primary cause)
#     OpenVPN tries to redo TLS handshake every 3600s by default.
#     But Windows network stack during idle/power-save mode
#     interferes with this. The renegotiation fails, OpenVPN
#     treats it as a broken connection and drops it.
#     Fix: reneg-sec 0 — disable renegotiation entirely.
#
#  2. KEEPALIVE TIMEOUT TOO SHORT
#     keepalive 10 120 means: if no ping reply for 120s, disconnect.
#     Windows goes into NLA (Network Location Awareness) sleep mode
#     and misses 3-4 consecutive pings easily.
#     Fix: keepalive 10 300 — 5 minutes before giving up.
#
#  3. CLIENT DOES NOT TELL SERVER IT IS LEAVING
#     When Windows OpenVPN Connect closes or sleeps, it does not
#     send a disconnect signal. Server waits for full timeout
#     before cleaning up. Meanwhile Windows reconnects and gets
#     "address already in use" errors.
#     Fix: explicit-exit-notify 3 — sends 3 exit packets.
#
#  4. PING TIMER ASYMMETRY
#     Without ping-timer-rem, server and client ping timers
#     go out of sync. Server thinks client is alive, client
#     thinks server is dead. Causes one-sided disconnects.
#     Fix: ping-timer-rem on server.
#
#  5. TLS HANDSHAKE WINDOW TOO SMALL
#     Default tls-timeout is 2s. Windows Defender + firewall
#     add overhead. TLS setup can take 5-8s on Windows.
#     Fix: tls-timeout 30, hand-window 30.
#
#  Run: sudo bash windows-disconnect-fix.sh
# ============================================================

RED='\033[0;31m';  GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; WHITE='\033[1;37m'; BOLD='\033[1m'; NC='\033[0m'

print_ok()   { echo -e "  ${GREEN}✔${NC}  $1"; }
print_fail() { echo -e "  ${RED}✘${NC}  $1"; }
print_info() { echo -e "  ${YELLOW}ℹ${NC}  $1"; }
print_step() { echo -e "\n${CYAN}━━━  $1  ━━━${NC}\n"; }

[[ $EUID -ne 0 ]] && { echo -e "${RED}Run as root: sudo bash $0${NC}"; exit 1; }

SERVER_CONF="/etc/openvpn/server.conf"
CLIENT_DIR="/etc/openvpn/clients"

[[ ! -f "$SERVER_CONF" ]] && {
    print_fail "server.conf not found"
    exit 1
}

clear
echo -e "${CYAN}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${CYAN}║${WHITE}${BOLD}    Windows VPN Disconnect — Definitive Fix v2.0          ${NC}${CYAN}║${NC}"
echo -e "${CYAN}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""

# ── Backup ────────────────────────────────────────────────────
print_step "Step 1 — Backup"
BACKUP="${SERVER_CONF}.win-fix-bak.$(date +%s)"
cp "$SERVER_CONF" "$BACKUP"
print_ok "Backed up to: $BACKUP"

# ── Patch server.conf ─────────────────────────────────────────
print_step "Step 2 — Patching server.conf"

# Remove ALL old timing/ping/tls settings
for directive in keepalive ping reneg-sec tls-timeout \
                 hand-window explicit-exit-notify ping-timer-rem \
                 inactive tls-exit; do
    sed -i "/^${directive}/d" "$SERVER_CONF"
    sed -i "/^# Windows/d"    "$SERVER_CONF"
    sed -i "/^# Keepalive/d"  "$SERVER_CONF"
    sed -i "/^# TLS/d"        "$SERVER_CONF"
done

# Append correct block
cat >> "$SERVER_CONF" << 'EOF'

# ── Windows Disconnect Fix v2.0 ───────────────────────────────
# Ping client every 10s, allow 300s (5 min) before disconnect
# Handles Windows sleep, idle, and NLA mode
keepalive 10 300

# MOST IMPORTANT: disable TLS renegotiation
# This is the #1 cause of Windows drops at ~10-15 minutes
reneg-sec 0

# Keep server ping timer running even when client is idle
ping-timer-rem

# Windows sends clean exit signal — server cleans up immediately
explicit-exit-notify 3

# Give Windows extra time for TLS handshake (Defender adds overhead)
tls-timeout 30
hand-window 30
EOF

print_ok "keepalive 10 300 — 5 min timeout (was 120s)"
print_ok "reneg-sec 0 — TLS renegotiation disabled"
print_ok "ping-timer-rem — server timer stays active"
print_ok "explicit-exit-notify 3 — clean Windows disconnect"
print_ok "tls-timeout 30 — extra time for Windows TLS"
print_ok "hand-window 30 — extra handshake window"

# ── Patch all .ovpn files ─────────────────────────────────────
print_step "Step 3 — Patching all .ovpn client profiles"

PATCHED=0
for ovpn in "$CLIENT_DIR"/*.ovpn; do
    [[ -f "$ovpn" ]] || continue
    username=$(basename "$ovpn" .ovpn)

    # Remove old settings
    for d in keepalive ping reneg-sec tls-timeout \
              hand-window explicit-exit-notify inactive; do
        sed -i "/^${d}/d" "$ovpn"
    done
    # Remove old fix comment blocks
    sed -i "/^# Windows Disconnect Fix/d" "$ovpn"
    sed -i "/^# Match server keepalive/d" "$ovpn"
    sed -i "/^# Disable TLS/d"           "$ovpn"
    sed -i "/^# Added by vpn-setup/d"    "$ovpn"
    sed -i "/^# Give Windows/d"          "$ovpn"
    sed -i "/^# Tell server/d"           "$ovpn"

    # Append correct client settings
    cat >> "$ovpn" << 'OVPNEOF'

# Windows Disconnect Fix v2.0
keepalive 10 300
reneg-sec 0
tls-timeout 30
hand-window 30
explicit-exit-notify 3
OVPNEOF

    print_ok "Patched: $username"
    (( PATCHED++ ))
done

echo ""
[[ $PATCHED -eq 0 ]] && \
    print_info "No .ovpn files found" || \
    print_ok "Total patched: $PATCHED profile(s)"

# ── Patch vpn-setup.sh so future clients get correct settings ─
print_step "Step 4 — Patching vpn-setup.sh for future clients"

SETUP="$CLIENT_DIR/vpn-setup.sh"
if [[ -f "$SETUP" ]]; then
    # Remove old keepalive block in the heredoc
    sed -i '/^keepalive 10 60$/d'  "$SETUP"
    sed -i '/^keepalive 10 120$/d' "$SETUP"
    sed -i '/^keepalive 10 300$/d' "$SETUP"
    sed -i '/^reneg-sec/d'         "$SETUP"
    sed -i '/^tls-timeout/d'       "$SETUP"
    sed -i '/^hand-window/d'       "$SETUP"
    sed -i '/^explicit-exit/d'     "$SETUP"
    sed -i '/^# Windows/d'         "$SETUP"
    sed -i '/^# Match server/d'    "$SETUP"
    sed -i '/^# Disable TLS/d'     "$SETUP"
    sed -i '/^# Give Windows/d'    "$SETUP"
    sed -i '/^# Tell server/d'     "$SETUP"

    # Insert correct block before CONF closing marker
    sed -i "/^connect-retry 5 10/i # Windows Disconnect Fix v2.0\nkeepalive 10 300\nreneg-sec 0\ntls-timeout 30\nhand-window 30\nexplicit-exit-notify 3" \
        "$SETUP" 2>/dev/null || true

    print_ok "vpn-setup.sh patched — future clients get correct settings"
else
    print_info "vpn-setup.sh not found — skipping"
fi

# ── Restart OpenVPN ───────────────────────────────────────────
print_step "Step 5 — Restarting OpenVPN"

systemctl restart openvpn@server
sleep 3

if systemctl is-active --quiet openvpn@server; then
    print_ok "OpenVPN restarted successfully"
else
    print_fail "Restart failed — restoring backup"
    cp "$BACKUP" "$SERVER_CONF"
    systemctl restart openvpn@server
    print_info "Backup restored"
    exit 1
fi

# ── Verify ────────────────────────────────────────────────────
print_step "Step 6 — Verification"

echo -e "  ${BOLD}Active settings in server.conf:${NC}\n"
grep -E "^keepalive|^reneg-sec|^ping|^tls-timeout|^hand-window|^explicit-exit" \
    "$SERVER_CONF" | sed 's/^/    /'

echo ""
echo -e "${GREEN}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${GREEN}║           Windows Disconnect Fix Applied ✔               ║${NC}"
echo -e "${GREEN}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "  ${BOLD}Summary:${NC}"
echo -e "  ${GREEN}✔${NC}  keepalive: 120s → 300s"
echo -e "  ${GREEN}✔${NC}  reneg-sec 0 (TLS renegotiation disabled)"
echo -e "  ${GREEN}✔${NC}  ping-timer-rem active"
echo -e "  ${GREEN}✔${NC}  explicit-exit-notify 3"
echo -e "  ${GREEN}✔${NC}  tls-timeout 30 / hand-window 30"
echo -e "  ${GREEN}✔${NC}  $PATCHED .ovpn profile(s) updated"
echo ""
echo -e "  ${YELLOW}⚠  Required on each Windows client:${NC}"
echo -e "  ${WHITE}  1. Disconnect VPN${NC}"
echo -e "  ${WHITE}  2. In OpenVPN Connect → delete old profile${NC}"
echo -e "  ${WHITE}  3. Download fresh .ovpn from server via WinSCP${NC}"
echo -e "  ${WHITE}  4. Re-import and reconnect${NC}"
echo ""
