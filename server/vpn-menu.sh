#!/bin/bash
# ============================================================
#  vpn-menu — thin launcher for the full VPN Manager menu
#
#  Just runs vpn-manager.sh (v4 FINAL) which already provides
#  every feature: Install / Configure / User Management /
#  Routing / WAN Failover / Monitoring & Logs / Config Summary.
#
#  Run:                       sudo vpn-menu
#  Resolves the backend at:   /usr/local/bin/vpn-manager
#                             or  <dir-of-this-script>/vpn-manager.sh
# ============================================================

set -u
[[ $EUID -ne 0 ]] && { echo "Run as root: sudo $0"; exit 1; }

for candidate in \
    /usr/local/bin/vpn-manager \
    "$(dirname "$0")/vpn-manager.sh" \
    /home/ubuntu/Openvpn/server/vpn-manager.sh \
    ~ubuntu/Openvpn/server/vpn-manager.sh ; do
    if [[ -x "$candidate" || -f "$candidate" ]]; then
        exec bash "$candidate" "$@"
    fi
done

echo "ERROR: vpn-manager.sh not found." >&2
echo "Install it:  sudo cp <repo>/server/vpn-manager.sh /usr/local/bin/vpn-manager && sudo chmod +x /usr/local/bin/vpn-manager" >&2
exit 1
