#!/bin/bash
# ============================================================
#  OpenVPN Complete Uninstaller
#  Removes: OpenVPN, Easy-RSA, all certs, configs,
#           firewall rules, NAT, logs, client profiles
# ============================================================

RED='\033[0;31m';  GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m';  WHITE='\033[1;37m'
BOLD='\033[1m';    NC='\033[0m'

print_header() {
    clear
    echo -e "${RED}╔══════════════════════════════════════════════════════════╗${NC}"
    echo -e "${RED}║${WHITE}${BOLD}        OpenVPN Complete Uninstaller                      ${NC}${RED}║${NC}"
    echo -e "${RED}║${YELLOW}        This will remove EVERYTHING — irreversible!        ${NC}${RED}║${NC}"
    echo -e "${RED}╚══════════════════════════════════════════════════════════╝${NC}"
    echo ""
}

print_ok()   { echo -e "  ${GREEN}✔${NC}  $1"; }
print_info() { echo -e "  ${YELLOW}ℹ${NC}  $1"; }
print_step() { echo -e "\n  ${CYAN}▶${NC}  ${BOLD}$1${NC}"; }

check_root() {
    [[ $EUID -ne 0 ]] && { echo -e "${RED}[!] Run as root: sudo bash $0${NC}"; exit 1; }
}

check_root
print_header

echo -e "  ${WHITE}This script will permanently remove:${NC}"
echo -e "   • OpenVPN and Easy-RSA packages"
echo -e "   • All certificates and keys  (/etc/openvpn/)"
echo -e "   • All client .ovpn profiles"
echo -e "   • All user credentials"
echo -e "   • Firewall rules added for VPN"
echo -e "   • NAT masquerade rules"
echo -e "   • All VPN log files"
echo -e "   • Systemd service configuration"
echo ""
echo -e "  ${RED}${BOLD}There is NO undo. All VPN data will be lost.${NC}"
echo ""
read -rp "  Type CONFIRM to proceed: " confirm
[[ "$confirm" != "CONFIRM" ]] && { echo -e "\n  ${YELLOW}Aborted.${NC}\n"; exit 0; }
echo ""

# ── Step 1 — Stop and disable service ────────────────────────
print_step "Stopping OpenVPN service"
systemctl stop    openvpn@server   2>/dev/null || true
systemctl stop    openvpn          2>/dev/null || true
systemctl disable openvpn@server   2>/dev/null || true
systemctl disable openvpn          2>/dev/null || true
systemctl daemon-reload            2>/dev/null || true
print_ok "Service stopped and disabled"

# ── Step 2 — Remove firewall rules ───────────────────────────
print_step "Removing firewall rules"

# Get VPN port from saved config
VPN_PORT=1194; VPN_PROTO="udp"
[[ -f /etc/openvpn/server-meta.conf ]] && {
    source /etc/openvpn/server-meta.conf 2>/dev/null || true
    VPN_PORT="${SERVER_PORT:-1194}"
    VPN_PROTO="${SERVER_PROTO:-udp}"
}

ufw delete allow "$VPN_PORT/$VPN_PROTO" > /dev/null 2>&1 || true
ufw delete allow 1194/udp              > /dev/null 2>&1 || true
ufw delete allow 1194/tcp              > /dev/null 2>&1 || true
print_ok "UFW VPN rules removed"

# Remove NAT masquerade from before.rules
if grep -q "VPN NAT" /etc/ufw/before.rules 2>/dev/null; then
    # Remove the block we added between "# VPN NAT" and the second COMMIT
    python3 - << 'PYEOF'
import re, sys
try:
    with open("/etc/ufw/before.rules", "r") as f:
        content = f.read()
    # Remove the VPN NAT block (from "# VPN NAT" to "COMMIT\n" that follows)
    cleaned = re.sub(r'# VPN NAT\n\*nat\n:POSTROUTING.*?COMMIT\n\n', '',
                     content, flags=re.DOTALL)
    with open("/etc/ufw/before.rules", "w") as f:
        f.write(cleaned)
    print("  \033[0;32m✔\033[0m  NAT masquerade rules removed from before.rules")
except Exception as e:
    print(f"  \033[1;33mℹ\033[0m  Could not auto-remove NAT rules: {e}")
    print("  \033[1;33mℹ\033[0m  Please manually check /etc/ufw/before.rules")
PYEOF
fi

# Restore DROP forward policy
if grep -q 'DEFAULT_FORWARD_POLICY="ACCEPT"' /etc/default/ufw 2>/dev/null; then
    sed -i 's/DEFAULT_FORWARD_POLICY="ACCEPT"/DEFAULT_FORWARD_POLICY="DROP"/' \
        /etc/default/ufw
    print_ok "UFW forward policy restored to DROP"
fi

ufw --force reload > /dev/null 2>&1 || true
print_ok "Firewall reloaded"

# Remove iptables NAT rule directly (in case UFW didn't catch it)
iptables -t nat -D POSTROUTING -s 172.16.0.0/16 -j MASQUERADE 2>/dev/null || true
print_ok "iptables NAT rule cleared"

# ── Step 3 — Remove TUN/TAP interface ────────────────────────
print_step "Removing TUN interface"
ip link delete tun0 2>/dev/null || true
print_ok "tun0 removed (if it existed)"

# ── Step 4 — Remove IP forwarding ────────────────────────────
print_step "Reverting IP forwarding"
sed -i 's/^net.ipv4.ip_forward=1/#net.ipv4.ip_forward=1/' /etc/sysctl.conf 2>/dev/null || true
sysctl -p > /dev/null 2>&1 || true
print_ok "IP forwarding disabled in sysctl.conf"

# ── Step 5 — Remove all config files and certs ───────────────
print_step "Removing OpenVPN configuration and certificates"
rm -rf /etc/openvpn/
print_ok "/etc/openvpn/ fully removed (certs, keys, configs, profiles, CCD, auth)"

# ── Step 6 — Remove log files ────────────────────────────────
print_step "Removing log files"
for f in \
    /var/log/openvpn.log \
    /var/log/openvpn-status.log \
    /var/log/vpn-manager.log \
    /var/log/vpn-audit.log \
    /var/log/vpn-sessions.log \
    /var/log/vpn-disconnect-history.json \
    /var/log/ipp.txt
do
    [[ -f "$f" ]] && { rm -f "$f"; print_ok "Removed: $f"; }
done

# ── Step 7 — Remove packages ─────────────────────────────────
print_step "Uninstalling OpenVPN and Easy-RSA packages"
DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq openvpn easy-rsa 2>/dev/null || true
apt-get autoremove -y -qq 2>/dev/null || true
print_ok "Packages removed"

# ── Step 8 — Remove leftover package config ───────────────────
print_step "Cleaning up residual package files"
apt-get purge -y -qq openvpn easy-rsa 2>/dev/null || true
rm -rf /usr/share/easy-rsa 2>/dev/null || true
print_ok "Residual files cleaned"

# ── Step 9 — Verify ──────────────────────────────────────────
print_step "Verification"
echo ""
if dpkg -l openvpn 2>/dev/null | grep -q "^ii"; then
    echo -e "  ${YELLOW}⚠  OpenVPN package still shows installed (may need manual: apt purge openvpn)${NC}"
else
    print_ok "OpenVPN package: NOT installed ✔"
fi
[[ -d /etc/openvpn ]] && \
    echo -e "  ${YELLOW}⚠  /etc/openvpn still exists — remove manually if needed${NC}" || \
    print_ok "/etc/openvpn directory: removed ✔"
[[ -f /var/log/openvpn.log ]] && \
    echo -e "  ${YELLOW}⚠  openvpn.log still exists${NC}" || \
    print_ok "Log files: removed ✔"

ip addr show tun0 > /dev/null 2>&1 && \
    echo -e "  ${YELLOW}⚠  tun0 still present — will disappear after reboot${NC}" || \
    print_ok "tun0 interface: gone ✔"

# ── Done ──────────────────────────────────────────────────────
echo ""
echo -e "${GREEN}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${GREEN}║              Uninstall Complete ✔                        ║${NC}"
echo -e "${GREEN}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "  ${WHITE}OpenVPN has been fully removed from this system.${NC}"
echo -e "  ${YELLOW}A reboot is recommended to clear any remaining kernel state.${NC}"
echo ""
read -rp "  Reboot now? [y/N]: " rb
[[ "${rb,,}" == "y" ]] && reboot
