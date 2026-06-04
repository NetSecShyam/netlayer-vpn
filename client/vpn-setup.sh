#!/bin/bash
# ============================================================
#  OpenVPN Client Auto-Setup Script v5.0
#
#  FIXED: No more tty freeze with wget pipe
#  Works via:
#    wget -qO /tmp/vpn-setup.sh http://IP:8080/vpn-setup.sh && sudo bash /tmp/vpn-setup.sh
#    curl -s -o /tmp/vpn-setup.sh http://IP:8080/vpn-setup.sh && sudo bash /tmp/vpn-setup.sh
#    sudo bash vpn-setup.sh   (manual)
# ============================================================

RED='\033[0;31m';  GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; WHITE='\033[1;37m'; BOLD='\033[1m'; NC='\033[0m'

print_ok()   { echo -e "  ${GREEN}✔${NC}  $1"; }
print_fail() { echo -e "  ${RED}✘${NC}  $1"; }
print_info() { echo -e "  ${YELLOW}ℹ${NC}  $1"; }
print_step() { echo -e "\n${CYAN}━━━  $1  ━━━${NC}\n"; }

# ── SERVER CONFIG ─────────────────────────────────────────────
SERVER_IP="43.204.186.196"
SERVER_PORT="8080"
BASE_URL="http://${SERVER_IP}:${SERVER_PORT}"

clear
echo -e "${CYAN}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${CYAN}║${WHITE}${BOLD}       OpenVPN Client Auto-Setup v5.0                     ${NC}${CYAN}║${NC}"
echo -e "${CYAN}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""

# ── Root check ────────────────────────────────────────────────
if [[ $EUID -ne 0 ]]; then
    print_fail "Run as root. Use:"
    echo ""
    echo -e "  ${WHITE}wget -qO /tmp/s.sh ${BASE_URL}/vpn-setup.sh && sudo bash /tmp/s.sh${NC}"
    echo ""
    exit 1
fi

# ── Step 1: Show available profiles ──────────────────────────
print_step "Step 1 — Available VPN Profiles"

PROFILES=""
if command -v curl &>/dev/null; then
    PROFILES=$(curl -s --max-time 5 "${BASE_URL}/profiles.txt" 2>/dev/null)
elif command -v wget &>/dev/null; then
    PROFILES=$(wget -qO- --timeout=5 "${BASE_URL}/profiles.txt" 2>/dev/null)
fi

if [[ -n "$PROFILES" ]]; then
    echo -e "  ${WHITE}Profiles available on server:${NC}"
    while IFS= read -r line; do
        [[ -n "$line" ]] && echo -e "    ${CYAN}•${NC} $line"
    done <<< "$PROFILES"
    echo ""
else
    print_info "Could not fetch profile list — type filename manually"
    echo ""
fi

# ── Step 2: Collect inputs ────────────────────────────────────
print_step "Step 2 — Enter Your Details"

# Standard read — works when script is run as a file (not piped)
read -rp "  .ovpn filename (e.g. alice.ovpn): " OVPN_NAME
OVPN_NAME="${OVPN_NAME%.ovpn}.ovpn"

if [[ -z "$OVPN_NAME" || "$OVPN_NAME" == ".ovpn" ]]; then
    print_fail "No filename entered."
    exit 1
fi

echo ""
read -rp "  VPN Username: " VPN_USER
if [[ -z "$VPN_USER" ]]; then
    print_fail "Username cannot be empty."
    exit 1
fi

while true; do
    read -rsp "  VPN Password: " VPN_PASS; echo
    read -rsp "  Confirm:      " VPN_PASS2; echo
    [[ -z "$VPN_PASS" ]]            && { print_fail "Password empty. Try again."; continue; }
    [[ "$VPN_PASS" != "$VPN_PASS2" ]] && { print_fail "Passwords do not match. Try again."; continue; }
    break
done

# ── Step 3: Install OpenVPN ───────────────────────────────────
print_step "Step 3 — Installing OpenVPN"

if ! command -v openvpn &>/dev/null; then
    print_info "Installing OpenVPN..."
    apt-get update -qq
    apt-get install -y -qq openvpn curl wget
    print_ok "OpenVPN installed"
else
    print_ok "OpenVPN already installed"
fi
mkdir -p /etc/openvpn/client && chmod 700 /etc/openvpn/client

# ── Step 4: Download .ovpn ────────────────────────────────────
print_step "Step 4 — Downloading VPN Profile"

DEST="/etc/openvpn/client/client.conf"
TMP="/tmp/${OVPN_NAME}"
OVPN_URL="${BASE_URL}/${OVPN_NAME}"
print_info "Fetching: ${OVPN_URL}"

DL_OK="no"
if command -v curl &>/dev/null; then
    CODE=$(curl -s -o "$TMP" -w "%{http_code}" --max-time 30 "$OVPN_URL")
    [[ "$CODE" == "200" ]] && DL_OK="yes"
elif command -v wget &>/dev/null; then
    wget -q -O "$TMP" --timeout=30 "$OVPN_URL" && DL_OK="yes"
fi

if [[ "$DL_OK" != "yes" ]]; then
    print_fail "Download failed — check filename and server"
    rm -f "$TMP"; exit 1
fi

if ! grep -qE "^client|^dev tun|^remote " "$TMP" 2>/dev/null; then
    print_fail "Not a valid .ovpn file"
    rm -f "$TMP"; exit 1
fi

cp "$TMP" "$DEST" && chmod 600 "$DEST" && rm -f "$TMP"
print_ok "Profile saved to ${DEST}"

# ── Step 5: Save credentials ──────────────────────────────────
print_step "Step 5 — Saving Credentials"

AUTH="/etc/openvpn/client/auth.txt"
printf '%s\n%s\n' "$VPN_USER" "$VPN_PASS" > "$AUTH"
chmod 600 "$AUTH"
VPN_PASS=""; VPN_PASS2=""
print_ok "Credentials saved (chmod 600)"

# ── Step 6: Patch config ──────────────────────────────────────
print_step "Step 6 — Applying Auto-Connect Settings"

for d in auth-user-pass resolv-retry nobind persist-key \
          persist-tun keepalive connect-retry connect-retry-max; do
    sed -i "/^${d}/d" "$DEST"
done

cat >> "$DEST" << 'CONF'

# Added by vpn-setup.sh v5.0
auth-user-pass /etc/openvpn/client/auth.txt
resolv-retry infinite
nobind
persist-key
persist-tun

# Idle disconnect fix — never timeout when idle
# IMPORTANT: only keepalive used here — never mix with ping/ping-restart
keepalive 10 0
reneg-sec 0
tls-timeout 30
hand-window 30
explicit-exit-notify 3
connect-retry 5 10
connect-retry-max unlimited
CONF

print_ok "Auto-connect settings applied"

# ── Step 7: Enable service ────────────────────────────────────
print_step "Step 7 — Enabling Auto-Start Service"

systemctl stop "openvpn-client@client" 2>/dev/null || true
systemctl stop "openvpn@client"        2>/dev/null || true
systemctl daemon-reload

SVC_NAME=""
if systemctl enable "openvpn-client@client" 2>/dev/null; then
    SVC_NAME="openvpn-client@client"
else
    systemctl enable "openvpn@client" 2>/dev/null || true
    SVC_NAME="openvpn@client"
fi
systemctl start "$SVC_NAME" 2>/dev/null || true
print_ok "Service enabled: ${SVC_NAME}"

# ── Step 8: Verify ────────────────────────────────────────────
print_step "Step 8 — Verifying Connection"

sleep 4
if systemctl is-active --quiet "$SVC_NAME" 2>/dev/null; then
    print_ok "Service RUNNING ✔"
else
    print_fail "Service did not start"
    journalctl -u "$SVC_NAME" --no-pager -n 10 2>/dev/null | sed 's/^/  /'
    exit 1
fi

sleep 2
if ip addr show tun0 &>/dev/null 2>&1; then
    VPN_IP=$(ip addr show tun0 | grep 'inet ' | awk '{print $2}' | cut -d/ -f1)
    print_ok "VPN tunnel UP — IP: ${GREEN}${BOLD}${VPN_IP}${NC}"
else
    print_info "tun0 not yet visible — check in 10s: ip addr show tun0"
fi

echo ""
echo -e "${GREEN}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${GREEN}║                  Setup Complete ✔                        ║${NC}"
echo -e "${GREEN}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "  ${BOLD}Profile :${NC} ${OVPN_NAME}"
echo -e "  ${BOLD}Username:${NC} ${VPN_USER}"
echo -e "  ${BOLD}Service :${NC} ${SVC_NAME}"
echo ""
echo -e "  ${GREEN}✔${NC}  Auto-connects on boot"
echo -e "  ${GREEN}✔${NC}  Reconnects after drops"
echo ""
echo -e "  ${WHITE}systemctl status ${SVC_NAME}${NC}"
echo -e "  ${WHITE}ip addr show tun0${NC}"
echo ""
