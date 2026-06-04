#!/bin/bash
# ============================================================
#  OpenVPN Static IP Fix Script
#  Problem: Static IP users can't ping/SSH each other
#  Cause:   Wrong ifconfig-push format in CCD files
#  Fix:     Correct point-to-point IP pair + route push
# ============================================================

RED='\033[0;31m';  GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; WHITE='\033[1;37m'; BOLD='\033[1m'; NC='\033[0m'

print_ok()   { echo -e "  ${GREEN}✔${NC}  $1"; }
print_fail() { echo -e "  ${RED}✘${NC}  $1"; }
print_info() { echo -e "  ${YELLOW}ℹ${NC}  $1"; }
print_step() { echo -e "\n  ${CYAN}━━  $1  ━━${NC}\n"; }

[[ $EUID -ne 0 ]] && { echo -e "${RED}Run as root: sudo bash $0${NC}"; exit 1; }

CCD_DIR="/etc/openvpn/ccd"
SERVER_CONF="/etc/openvpn/server.conf"

# ════════════════════════════════════════════════════════════
#  WHY STATIC IPs BREAK CLIENT-TO-CLIENT
# ════════════════════════════════════════════════════════════
# OpenVPN uses a routing model for static IPs.
# 
# WRONG (what v4 script wrote):
#   ifconfig-push 172.16.1.10 172.16.1.11
#   ↑ This is a point-to-point pair (client ↔ server endpoint)
#   ↑ Other clients have NO route to reach 172.16.1.10
#
# CORRECT approach — two options:
#
# OPTION A: Use topology subnet (recommended — same as dynamic)
#   server.conf:  topology subnet
#   CCD:          ifconfig-push 172.16.10.5 255.255.0.0
#   ↑ Client gets 172.16.10.5 with full subnet visibility
#   ↑ All clients can reach each other via 172.16.0.0/16
#
# OPTION B: Keep p2p but add iroute
#   CCD: ifconfig-push 172.16.1.10 172.16.1.11
#   CCD: iroute 172.16.1.10 255.255.255.255
#   ↑ Tells server to route packets TO that client
#   ↑ But other clients still need routes pushed to them
#
# We use OPTION A — it's simpler, reliable, matches dynamic behavior
# ════════════════════════════════════════════════════════════

print_step "Step 1 — Check current server topology"

CURRENT_TOPO=$(grep "^topology" "$SERVER_CONF" 2>/dev/null || echo "none")
echo -e "  Current topology setting: ${WHITE}${CURRENT_TOPO:-not set (defaults to net30)}${NC}"

if ! grep -q "^topology subnet" "$SERVER_CONF"; then
    print_info "Adding 'topology subnet' to server.conf"
    # Remove any old topology line first
    sed -i '/^topology/d' "$SERVER_CONF"
    # Add after the 'dev tun' line
    sed -i '/^dev tun/a topology subnet' "$SERVER_CONF"
    print_ok "topology subnet added"
else
    print_ok "topology subnet already set"
fi

print_step "Step 2 — Fix all existing CCD files"

if [[ ! -d "$CCD_DIR" ]] || [[ -z "$(ls -A "$CCD_DIR" 2>/dev/null)" ]]; then
    print_info "No CCD files found — nothing to fix"
else
    for ccd_file in "$CCD_DIR"/*; do
        [[ -f "$ccd_file" ]] || continue
        username=$(basename "$ccd_file")
        current=$(cat "$ccd_file")
        echo -e "\n  ${YELLOW}User: $username${NC}"
        echo -e "  Current CCD: ${WHITE}$current${NC}"

        # Extract the client IP from current entry
        # Handles both formats:
        #   ifconfig-push 172.16.1.10 172.16.1.11   (wrong p2p)
        #   ifconfig-push 172.16.1.10 255.255.0.0   (correct subnet)
        client_ip=$(echo "$current" | awk '/ifconfig-push/{print $2}')
        second=$(echo "$current"    | awk '/ifconfig-push/{print $3}')

        if [[ -z "$client_ip" ]]; then
            print_info "No ifconfig-push found in $username CCD — skipping"
            continue
        fi

        # Check if second field is a netmask (correct) or another IP (wrong p2p)
        if [[ "$second" == 255.* ]]; then
            print_ok "Already in correct format — no change needed"
            continue
        fi

        # Fix: write correct subnet format
        echo "ifconfig-push $client_ip 255.255.0.0" > "$ccd_file"
        print_ok "Fixed → ifconfig-push $client_ip 255.255.0.0"
    done
fi

print_step "Step 3 — Ensure client-to-client and correct route push in server.conf"

# Make sure client-to-client is present
if ! grep -q "^client-to-client" "$SERVER_CONF"; then
    echo "client-to-client" >> "$SERVER_CONF"
    print_ok "client-to-client added"
else
    print_ok "client-to-client already present"
fi

# Make sure the VPN subnet route is being pushed
if ! grep -q 'push "route 172.16' "$SERVER_CONF"; then
    echo 'push "route 172.16.0.0 255.255.0.0"' >> "$SERVER_CONF"
    print_ok "VPN subnet route push added"
else
    print_ok "Route push already present"
fi

# Remove redirect-gateway if present (we want internal-only)
if grep -q "redirect-gateway" "$SERVER_CONF"; then
    sed -i '/redirect-gateway/d' "$SERVER_CONF"
    print_info "Removed redirect-gateway (using internal-only mode)"
fi

print_step "Step 4 — Restart OpenVPN"

systemctl restart openvpn@server
sleep 3

if systemctl is-active --quiet openvpn@server; then
    print_ok "OpenVPN restarted successfully"
else
    print_fail "Service failed to start"
    echo ""
    journalctl -u openvpn@server --no-pager -n 20
    exit 1
fi

print_step "Step 5 — Show current CCD files (verification)"
echo ""
for f in "$CCD_DIR"/*; do
    [[ -f "$f" ]] || continue
    echo -e "  ${CYAN}$(basename "$f")${NC} → $(cat "$f")"
done
[[ -z "$(ls -A "$CCD_DIR" 2>/dev/null)" ]] && print_info "No CCD files"

echo ""
echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${GREEN}  Fix applied!${NC}"
echo ""
echo -e "  ${BOLD}What was wrong:${NC}"
echo -e "  Static IP used point-to-point pair format (172.16.x.x 172.16.x.x)"
echo -e "  This creates isolated tunnels — clients had no route to each other"
echo ""
echo -e "  ${BOLD}What was fixed:${NC}"
echo -e "  1. topology subnet  → all clients share the same 172.16.0.0/16 space"
echo -e "  2. CCD format fixed → ifconfig-push IP 255.255.0.0 (subnet mask)"
echo -e "  3. Route push confirmed → all clients know to reach 172.16.0.0/16 via VPN"
echo ""
echo -e "  ${BOLD}${YELLOW}Action required on clients:${NC}"
echo -e "  Disconnect and reconnect VPN on BOTH machines after this fix"
echo -e "  Then test: ping 172.16.x.x  and  ssh user@172.16.x.x"
echo ""
echo -e "  ${BOLD}Check assigned IPs:${NC}"
echo -e "  On each client machine run:  ${WHITE}ip addr show tun0${NC}"
echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""
