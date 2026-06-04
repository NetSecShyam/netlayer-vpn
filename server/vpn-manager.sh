#!/bin/bash
# ============================================================
#  Enterprise OpenVPN Management System v4.0
#  Changes from v3.0:
#    - Internal-only routing (no internet disruption)
#    - Fixed static IP assignment (subnet mask corrected)
#    - Fixed split tunnel (route-nopull + push route)
#    - Enhanced session logging (connect/disconnect/duration)
#    - Post-setup configuration summary display
#    - Audit log for all user events
# ============================================================

# ── Colours ──────────────────────────────────────────────────
RED='\033[0;31m';    GREEN='\033[0;32m';  YELLOW='\033[1;33m'
BLUE='\033[0;34m';   CYAN='\033[0;36m';  WHITE='\033[1;37m'
MAGENTA='\033[0;35m';BOLD='\033[1m';     NC='\033[0m'

# ── Constants ─────────────────────────────────────────────────
SCRIPT_VERSION="4.0"
VPN_BASE_DIR="/etc/openvpn"
EASYRSA_DIR="/etc/openvpn/easy-rsa"
CLIENT_DIR="/etc/openvpn/clients"
AUTH_DIR="/etc/openvpn/auth"
CCD_DIR="/etc/openvpn/ccd"
AUTH_SCRIPT="$AUTH_DIR/checkpswd.sh"
AUTH_DB="$AUTH_DIR/users.db"
META_FILE="$VPN_BASE_DIR/server-meta.conf"
SERVER_CONF="$VPN_BASE_DIR/server.conf"
STATUS_FILE="/var/log/openvpn-status.log"
OVP_LOG="/var/log/openvpn.log"
MGR_LOG="/var/log/vpn-manager.log"
AUDIT_LOG="/var/log/vpn-audit.log"
SESSION_LOG="/var/log/vpn-sessions.log"
VPN_NETWORK="172.16.0.0"
VPN_NETMASK="255.255.0.0"
VPN_CIDR="172.16.0.0/16"

# ── Logging ───────────────────────────────────────────────────
log()         { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$1] ${*:2}" >> "$MGR_LOG"   2>/dev/null || true; }
audit_log()   { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [AUDIT] $*"  >> "$AUDIT_LOG" 2>/dev/null || true; }
session_log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"          >> "$SESSION_LOG" 2>/dev/null || true; }
log_info()    { log "INFO"    "$@"; }
log_success() { log "SUCCESS" "$@"; }
log_error()   { log "ERROR"   "$@"; }
log_warn()    { log "WARN"    "$@"; }

# ── Print helpers ─────────────────────────────────────────────
print_header() {
    clear
    echo -e "${BLUE}╔════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${BLUE}║${WHITE}${BOLD}    Enterprise OpenVPN Management System  v${SCRIPT_VERSION}          ${NC}${BLUE}║${NC}"
    echo -e "${BLUE}║${CYAN}    Internal Network VPN — Audit & Monitoring Edition       ${NC}${BLUE}║${NC}"
    echo -e "${BLUE}║${YELLOW}    Developed by NetSecShyam  •  github.com/NetSecShyam     ${NC}${BLUE}║${NC}"
    echo -e "${BLUE}╚════════════════════════════════════════════════════════════╝${NC}"
    echo ""
}
print_section() { echo -e "\n${CYAN}━━━  $1  ━━━${NC}\n"; }
print_ok()      { echo -e "  ${GREEN}✔${NC}  $1"; }
print_fail()    { echo -e "  ${RED}✘${NC}  $1"; }
print_info()    { echo -e "  ${YELLOW}ℹ${NC}  $1"; }
print_warn()    { echo -e "  ${MAGENTA}⚠${NC}  $1"; }
press_enter()   { echo -e "\n${YELLOW}  Press [Enter] to continue...${NC}"; read -r; }

# ── Root check ────────────────────────────────────────────────
check_root() {
    [[ $EUID -ne 0 ]] && { echo -e "${RED}[!] Run as root: sudo bash $0${NC}"; exit 1; }
}

# ── Validators ────────────────────────────────────────────────
validate_ip() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS='.' read -ra o <<< "$ip"
    for oct in "${o[@]}"; do [[ "$oct" -le 255 ]] || return 1; done
    return 0
}
validate_port()     { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 65535 )); }
validate_username() { [[ "$1" =~ ^[a-zA-Z0-9_\-]{3,32}$ ]]; }

get_public_ip() {
    curl -s --max-time 5 https://api.ipify.org 2>/dev/null ||
    curl -s --max-time 5 https://ifconfig.me   2>/dev/null ||
    echo ""
}

# ════════════════════════════════════════════════════════════
#  AUTH SCRIPT  (via-file — systemd safe)
# ════════════════════════════════════════════════════════════
write_auth_script() {
    mkdir -p "$AUTH_DIR"
    chmod 750 "$AUTH_DIR"
    touch "$AUTH_DB"; chmod 600 "$AUTH_DB"

    cat > "$AUTH_SCRIPT" << 'AUTHEOF'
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

    chmod 700 "$AUTH_SCRIPT"
    print_ok "Auth script written (via-file, audit-enabled)"
}

# ════════════════════════════════════════════════════════════
#  SESSION TRACKING SCRIPTS
#  OpenVPN calls these via client-connect / client-disconnect
# ════════════════════════════════════════════════════════════
write_session_scripts() {
    # client-connect script
    cat > "$VPN_BASE_DIR/on-connect.sh" << 'EOF'
#!/bin/bash
AUDIT_LOG="/var/log/vpn-audit.log"
SESSION_LOG="/var/log/vpn-sessions.log"
TS=$(date '+%Y-%m-%d %H:%M:%S')
echo "$TS CONNECT   user=${common_name} real_ip=${trusted_ip}:${trusted_port} vpn_ip=${ifconfig_pool_remote_ip}" >> "$SESSION_LOG"
echo "[$TS] [CONNECT]    User: ${common_name} | From: ${trusted_ip}:${trusted_port} | VPN IP: ${ifconfig_pool_remote_ip}" >> "$AUDIT_LOG"
exit 0
EOF

    # client-disconnect script
    cat > "$VPN_BASE_DIR/on-disconnect.sh" << 'EOF'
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

    chmod 700 "$VPN_BASE_DIR/on-connect.sh"
    chmod 700 "$VPN_BASE_DIR/on-disconnect.sh"
    touch "$AUDIT_LOG" "$SESSION_LOG"
    chmod 640 "$AUDIT_LOG" "$SESSION_LOG"
    print_ok "Session tracking scripts written"
}

# ════════════════════════════════════════════════════════════
#  CONFIG SUMMARY DISPLAY
# ════════════════════════════════════════════════════════════
show_config_summary() {
    [[ ! -f "$META_FILE" ]] && { print_warn "No configuration found. Run Configure first."; press_enter; return; }
    # shellcheck disable=SC1090
    source "$META_FILE"

    local ca_name server_cert_name
    ca_name=$(openssl x509 -in "$VPN_BASE_DIR/ca.crt" -noout -subject 2>/dev/null | grep -oP 'CN\s*=\s*\K[^,/]+' | head -1 || echo "Unknown")
    server_cert_name=$(openssl x509 -in "$VPN_BASE_DIR/server.crt" -noout -subject 2>/dev/null | grep -oP 'CN\s*=\s*\K[^,/]+' | head -1 || echo "vpnserver")

    # Count users — strip whitespace to avoid arithmetic errors
    local total_users=0 static_users=0 dynamic_users=0
    if [[ -f "$AUTH_DB" ]] && [[ -s "$AUTH_DB" ]]; then
        total_users=$(grep -c ':' "$AUTH_DB" 2>/dev/null || true)
        total_users=$(echo "$total_users" | tr -d '[:space:]')
        [[ "$total_users" =~ ^[0-9]+$ ]] || total_users=0
    fi
    if [[ -d "$CCD_DIR" ]]; then
        static_users=$(ls "$CCD_DIR" 2>/dev/null | wc -l | tr -d '[:space:]')
        [[ "$static_users" =~ ^[0-9]+$ ]] || static_users=0
    fi
    if (( total_users >= static_users )); then
        dynamic_users=$(( total_users - static_users ))
    else
        dynamic_users=0
    fi

    clear
    echo -e "${BLUE}╔══════════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${BLUE}║${WHITE}${BOLD}          VPN SERVER — CONFIGURATION SUMMARY                      ${NC}${BLUE}║${NC}"
    echo -e "${BLUE}╚══════════════════════════════════════════════════════════════════╝${NC}"
    echo ""

    # ── Network ──
    echo -e "${CYAN}  ┌─  NETWORK  ──────────────────────────────────────────────────┐${NC}"
    echo -e "  │  ${YELLOW}WAN 1 (Primary)   :${NC} ${WHITE}${SERVER_IP1:-not set}${NC}"
    echo -e "  │  ${YELLOW}WAN 2 (Secondary) :${NC} ${WHITE}${SERVER_IP2:-not configured}${NC}"
    echo -e "  │  ${YELLOW}WAN 3 (Tertiary)  :${NC} ${WHITE}${SERVER_IP3:-not configured}${NC}"
    echo -e "  │  ${YELLOW}Port / Protocol   :${NC} ${WHITE}${SERVER_PORT:-1194} / ${SERVER_PROTO:-udp}${NC}"
    echo -e "  │  ${YELLOW}VPN Subnet        :${NC} ${WHITE}${VPN_NETWORK} / ${VPN_NETMASK} (${VPN_CIDR})${NC}"
    echo -e "  │  ${YELLOW}IP Pool Range     :${NC} ${WHITE}172.16.10.1 → 172.16.254.254${NC}"
    echo -e "  │  ${YELLOW}Routing Mode      :${NC} ${WHITE}${SERVER_ROUTING:-internal-only (split)}${NC}"
    echo -e "  │  ${YELLOW}Client-to-Client  :${NC} ${WHITE}Enabled${NC}"
    echo -e "${CYAN}  └──────────────────────────────────────────────────────────────┘${NC}"
    echo ""

    # ── PKI / Certificates ──
    echo -e "${CYAN}  ┌─  PKI & CERTIFICATES  ──────────────────────────────────────┐${NC}"
    echo -e "  │  ${YELLOW}CA Certificate    :${NC} ${WHITE}${ca_name}${NC}"
    echo -e "  │  ${YELLOW}CA File           :${NC} ${WHITE}${VPN_BASE_DIR}/ca.crt${NC}"
    echo -e "  │  ${YELLOW}Server Cert CN    :${NC} ${WHITE}${server_cert_name}${NC}"
    echo -e "  │  ${YELLOW}Server Cert File  :${NC} ${WHITE}${VPN_BASE_DIR}/server.crt${NC}"
    echo -e "  │  ${YELLOW}Server Key File   :${NC} ${WHITE}${VPN_BASE_DIR}/server.key${NC}"
    echo -e "  │  ${YELLOW}DH Params File    :${NC} ${WHITE}${VPN_BASE_DIR}/dh.pem${NC}"
    echo -e "  │  ${YELLOW}TLS Auth Key      :${NC} ${WHITE}${VPN_BASE_DIR}/ta.key${NC}"
    echo -e "  │  ${YELLOW}Easy-RSA Dir      :${NC} ${WHITE}${EASYRSA_DIR}${NC}"
    echo -e "${CYAN}  └──────────────────────────────────────────────────────────────┘${NC}"
    echo ""

    # ── Encryption ──
    echo -e "${CYAN}  ┌─  ENCRYPTION & AUTH  ───────────────────────────────────────┐${NC}"
    echo -e "  │  ${YELLOW}Cipher            :${NC} ${WHITE}${SERVER_CIPHER:-AES-256-GCM}${NC}"
    echo -e "  │  ${YELLOW}Auth Digest       :${NC} ${WHITE}SHA256${NC}"
    echo -e "  │  ${YELLOW}TLS Minimum       :${NC} ${WHITE}TLSv1.2${NC}"
    echo -e "  │  ${YELLOW}Auth Method       :${NC} ${WHITE}Username + Password (SHA-512 hashed)${NC}"
    echo -e "  │  ${YELLOW}Auth Script       :${NC} ${WHITE}${AUTH_SCRIPT} (via-file)${NC}"
    echo -e "  │  ${YELLOW}Credentials DB    :${NC} ${WHITE}${AUTH_DB}${NC}"
    echo -e "${CYAN}  └──────────────────────────────────────────────────────────────┘${NC}"
    echo ""

    # ── Users ──
    echo -e "${CYAN}  ┌─  USER ACCOUNTS  ───────────────────────────────────────────┐${NC}"
    echo -e "  │  ${YELLOW}Total Users       :${NC} ${WHITE}${total_users}${NC}"
    echo -e "  │  ${YELLOW}Static IP Users   :${NC} ${WHITE}${static_users}${NC}"
    echo -e "  │  ${YELLOW}Dynamic IP Users  :${NC} ${WHITE}${dynamic_users}${NC}"
    echo -e "  │  ${YELLOW}Client Profiles   :${NC} ${WHITE}${CLIENT_DIR}/*.ovpn${NC}"
    echo -e "  │  ${YELLOW}CCD Directory     :${NC} ${WHITE}${CCD_DIR}${NC}"
    if [[ -f "$AUTH_DB" ]] && [[ -s "$AUTH_DB" ]]; then
        echo -e "  │"
        echo -e "  │  ${YELLOW}Registered Users:${NC}"
        while IFS=: read -r uname _; do
            local sip="dynamic"
            [[ -f "$CCD_DIR/$uname" ]] && sip=$(awk '{print $2}' "$CCD_DIR/$uname")
            local has_ovpn="${RED}no profile${NC}"
            [[ -f "$CLIENT_DIR/${uname}.ovpn" ]] && has_ovpn="${GREEN}profile ready${NC}"
            echo -e "  │    ${WHITE}•${NC} ${CYAN}${uname}${NC}  IP: ${WHITE}${sip}${NC}  ${has_ovpn}"
        done < "$AUTH_DB"
    fi
    echo -e "${CYAN}  └──────────────────────────────────────────────────────────────┘${NC}"
    echo ""

    # ── Logging ──
    echo -e "${CYAN}  ┌─  LOGGING & MONITORING  ────────────────────────────────────┐${NC}"
    echo -e "  │  ${YELLOW}OpenVPN Log       :${NC} ${WHITE}${OVP_LOG}${NC}"
    echo -e "  │  ${YELLOW}Manager Log       :${NC} ${WHITE}${MGR_LOG}${NC}"
    echo -e "  │  ${YELLOW}Audit Log         :${NC} ${WHITE}${AUDIT_LOG}${NC}  ← auth success/fail"
    echo -e "  │  ${YELLOW}Session Log       :${NC} ${WHITE}${SESSION_LOG}${NC}  ← connect/disconnect/duration"
    echo -e "  │  ${YELLOW}Status File       :${NC} ${WHITE}${STATUS_FILE}${NC}  ← updated every 30s"
    echo -e "${CYAN}  └──────────────────────────────────────────────────────────────┘${NC}"
    echo ""

    # ── Service ──
    local svc_status; svc_status=$(systemctl is-active openvpn@server 2>/dev/null || echo "inactive")
    local svc_color="${GREEN}"; [[ "$svc_status" != "active" ]] && svc_color="${RED}"
    echo -e "${CYAN}  ┌─  SERVICE STATUS  ──────────────────────────────────────────┐${NC}"
    echo -e "  │  ${YELLOW}OpenVPN Service   :${NC} ${svc_color}${svc_status}${NC}"
    echo -e "  │  ${YELLOW}Auto-Start        :${NC} ${WHITE}$(systemctl is-enabled openvpn@server 2>/dev/null || echo 'unknown')${NC}"
    echo -e "  │  ${YELLOW}Config File       :${NC} ${WHITE}${SERVER_CONF}${NC}"
    echo -e "${CYAN}  └──────────────────────────────────────────────────────────────┘${NC}"
    echo ""
    echo -e "  ${GREEN}Summary generated: $(date '+%Y-%m-%d %H:%M:%S')${NC}"
    echo ""
    press_enter
}

# ════════════════════════════════════════════════════════════
#  MENU 1 — INSTALL / UPGRADE
# ════════════════════════════════════════════════════════════
menu_install() {
    print_header
    print_section "Install / Upgrade OpenVPN"
    echo -e "  ${WHITE}1)${NC} Fresh Install"
    echo -e "  ${WHITE}2)${NC} Upgrade (preserve configs)"
    echo -e "  ${WHITE}0)${NC} Back"
    echo ""
    read -rp "  Choice: " c
    case "$c" in
        1) do_install ;;
        2) do_upgrade ;;
        0) return ;;
        *) print_fail "Invalid"; sleep 1; menu_install ;;
    esac
}

do_install() {
    print_section "Fresh Install"
    log_info "Starting fresh install"

    print_info "Updating package lists..."
    apt-get update -qq || { print_fail "apt update failed"; press_enter; return; }

    print_info "Installing packages..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
        openvpn easy-rsa ufw curl openssl net-tools \
        || { print_fail "Package install failed"; press_enter; return; }

    # IP forwarding (needed even for internal-only)
    grep -q "^net.ipv4.ip_forward=1" /etc/sysctl.conf || \
        echo "net.ipv4.ip_forward=1" >> /etc/sysctl.conf
    sed -i 's/^#net.ipv4.ip_forward=1/net.ipv4.ip_forward=1/' /etc/sysctl.conf
    sysctl -p > /dev/null 2>&1
    print_ok "IP forwarding enabled"

    mkdir -p "$CLIENT_DIR" "$CCD_DIR" "$AUTH_DIR"
    touch "$MGR_LOG" "$OVP_LOG" "$AUDIT_LOG" "$SESSION_LOG"
    chmod 750 "$AUTH_DIR"
    print_ok "Directories and log files created"

    if [[ ! -d "$EASYRSA_DIR" ]]; then
        make-cadir "$EASYRSA_DIR" 2>/dev/null || \
            cp -r /usr/share/easy-rsa "$EASYRSA_DIR"
    fi
    print_ok "Easy-RSA ready"

    write_auth_script
    write_session_scripts

    ufw --force enable > /dev/null 2>&1
    ufw allow OpenSSH > /dev/null 2>&1
    print_ok "UFW enabled (SSH allowed)"

    log_success "Install complete"
    echo -e "\n  ${GREEN}✔ Installation successful!${NC}"
    press_enter
}

do_upgrade() {
    print_section "Upgrading packages"
    apt-get update -qq && \
        apt-get install --only-upgrade -y -qq openvpn easy-rsa
    write_auth_script
    write_session_scripts
    print_ok "Upgrade complete"
    log_success "Upgrade done"
    press_enter
}

# ════════════════════════════════════════════════════════════
#  MENU 2 — CONFIGURE VPN SERVER
# ════════════════════════════════════════════════════════════
menu_configure() {
    print_header
    print_section "Configure VPN Server"
    echo -e "  ${WHITE}1)${NC} Auto Mode   (recommended)"
    echo -e "  ${WHITE}2)${NC} Manual Mode (advanced)"
    echo -e "  ${WHITE}0)${NC} Back"
    echo ""
    read -rp "  Choice: " c
    case "$c" in
        1) configure_auto ;;
        2) configure_manual ;;
        0) return ;;
        *) print_fail "Invalid"; sleep 1; menu_configure ;;
    esac
}

collect_wan_ips() {
    local detected; detected=$(get_public_ip)
    echo -e "\n  ${CYAN}━━  WAN / Public IP Configuration (3-WAN Failover)  ━━${NC}"
    echo -e "  ${WHITE}WAN 1 — Primary (required)${NC}"
    [[ -n "$detected" ]] && echo -e "  ${YELLOW}Detected: $detected${NC}"
    while true; do
        read -rp "  WAN 1 IP [$detected]: " WAN_IP1
        WAN_IP1="${WAN_IP1:-$detected}"
        validate_ip "$WAN_IP1" && break
        print_fail "Invalid IP"
    done
    echo -e "\n  ${WHITE}WAN 2 — Secondary (Enter to skip)${NC}"
    while true; do
        read -rp "  WAN 2 IP [skip]: " WAN_IP2
        [[ -z "$WAN_IP2" ]] && break
        validate_ip "$WAN_IP2" && break
        print_fail "Invalid IP"
    done
    echo -e "\n  ${WHITE}WAN 3 — Tertiary (Enter to skip)${NC}"
    while true; do
        read -rp "  WAN 3 IP [skip]: " WAN_IP3
        [[ -z "$WAN_IP3" ]] && break
        validate_ip "$WAN_IP3" && break
        print_fail "Invalid IP"
    done
    echo ""
    read -rp "  VPN Port [1194]: " VPN_PORT
    VPN_PORT="${VPN_PORT:-1194}"
    validate_port "$VPN_PORT" || { print_warn "Invalid port, using 1194"; VPN_PORT=1194; }
}

configure_auto() {
    print_section "Auto Configuration"
    collect_wan_ips
    VPN_PROTO="udp"
    local cert_name="vpnserver"
    _build_pki "$cert_name" || { press_enter; return; }
    _write_server_conf "$WAN_IP1" "$VPN_PORT" "$VPN_PROTO" "$cert_name" "8.8.8.8" "8.8.4.4" "AES-256-GCM"
    _save_meta "$WAN_IP1" "$WAN_IP2" "$WAN_IP3" "$VPN_PORT" "$VPN_PROTO" "AES-256-GCM"
    _enable_service
    echo -e "\n  ${GREEN}✔ Server configured successfully!${NC}"
    _print_wan_summary
    echo ""
    echo -e "  ${CYAN}Showing full configuration summary...${NC}"
    sleep 2
    show_config_summary
}

configure_manual() {
    print_section "Manual Configuration"
    collect_wan_ips
    echo -e "\n  Protocol:"
    echo -e "    ${WHITE}1)${NC} UDP (recommended)"
    echo -e "    ${WHITE}2)${NC} TCP"
    read -rp "  Choice [1]: " pc
    VPN_PROTO="udp"; [[ "$pc" == "2" ]] && VPN_PROTO="tcp"
    read -rp "  Server cert name [vpnserver]: " cert_name
    cert_name="${cert_name:-vpnserver}"
    read -rp "  DNS 1 [8.8.8.8]: " dns1; dns1="${dns1:-8.8.8.8}"
    read -rp "  DNS 2 [8.8.4.4]: " dns2; dns2="${dns2:-8.8.4.4}"
    echo -e "\n  Cipher:"
    echo -e "    ${WHITE}1)${NC} AES-256-GCM"
    echo -e "    ${WHITE}2)${NC} AES-128-GCM"
    read -rp "  Choice [1]: " cc
    local cipher="AES-256-GCM"; [[ "$cc" == "2" ]] && cipher="AES-128-GCM"
    _build_pki "$cert_name" || { press_enter; return; }
    _write_server_conf "$WAN_IP1" "$VPN_PORT" "$VPN_PROTO" "$cert_name" "$dns1" "$dns2" "$cipher"
    _save_meta "$WAN_IP1" "$WAN_IP2" "$WAN_IP3" "$VPN_PORT" "$VPN_PROTO" "$cipher"
    _enable_service
    echo -e "\n  ${GREEN}✔ Server configured!${NC}"
    _print_wan_summary
    sleep 2
    show_config_summary
}

_print_wan_summary() {
    echo ""
    echo -e "  ${BOLD}${CYAN}WAN Failover:${NC}"
    echo -e "  Primary   : ${WHITE}${WAN_IP1}:${VPN_PORT}/${VPN_PROTO}${NC}"
    [[ -n "$WAN_IP2" ]] && echo -e "  Secondary : ${WHITE}${WAN_IP2}:${VPN_PORT}/${VPN_PROTO}${NC}"
    [[ -n "$WAN_IP3" ]] && echo -e "  Tertiary  : ${WHITE}${WAN_IP3}:${VPN_PORT}/${VPN_PROTO}${NC}"
}

_save_meta() {
    cat > "$META_FILE" << EOF
SERVER_IP1=$1
SERVER_IP2=$2
SERVER_IP3=$3
SERVER_PORT=$4
SERVER_PROTO=$5
SERVER_CIPHER=$6
SERVER_ROUTING=internal-only
EOF
    print_ok "Server metadata saved"
}

# ── PKI builder ───────────────────────────────────────────────
_build_pki() {
    local cert_name="$1"
    print_section "Building PKI"
    [[ -d "$EASYRSA_DIR" ]] || { print_fail "Easy-RSA missing — run Install first"; return 1; }
    cd "$EASYRSA_DIR" || return 1
    if [[ ! -d pki ]]; then
        ./easyrsa --batch init-pki > /dev/null 2>&1
        print_ok "PKI initialised"
    else print_info "PKI exists"; fi
    if [[ ! -f pki/ca.crt ]]; then
        ./easyrsa --batch build-ca nopass > /dev/null 2>&1
        print_ok "CA built"
    else print_info "CA exists"; fi
    if [[ ! -f "pki/issued/${cert_name}.crt" ]]; then
        ./easyrsa --batch gen-req  "$cert_name" nopass > /dev/null 2>&1
        ./easyrsa --batch sign-req server "$cert_name" > /dev/null 2>&1
        print_ok "Server cert signed"
    else print_info "Server cert exists"; fi
    if [[ ! -f pki/dh.pem ]]; then
        print_info "Generating DH params (takes ~30s)..."
        ./easyrsa gen-dh > /dev/null 2>&1
        print_ok "DH params done"
    fi
    if [[ ! -f "$VPN_BASE_DIR/ta.key" ]]; then
        openvpn --genkey secret "$VPN_BASE_DIR/ta.key" 2>/dev/null
        print_ok "TLS key generated"
    fi
    cp pki/ca.crt                     "$VPN_BASE_DIR/"
    cp "pki/issued/${cert_name}.crt"  "$VPN_BASE_DIR/server.crt"
    cp "pki/private/${cert_name}.key" "$VPN_BASE_DIR/server.key"
    cp pki/dh.pem                     "$VPN_BASE_DIR/"
    chmod 600 "$VPN_BASE_DIR/server.key" "$VPN_BASE_DIR/ta.key"
    print_ok "Certs copied"
}

# ── server.conf — INTERNAL ONLY routing ──────────────────────
# KEY FIX: No redirect-gateway. Only push the VPN subnet route.
# Client internet goes through their own gateway unchanged.
_write_server_conf() {
    local pub_ip="$1" port="$2" proto="$3" cert="$4" \
          dns1="$5"  dns2="$6" cipher="$7"

    write_auth_script
    write_session_scripts

    cat > "$SERVER_CONF" << EOF
# ─────────────────────────────────────────────────────────────
#  OpenVPN Server — Internal-Only Routing
#  Generated by VPN Manager v${SCRIPT_VERSION}  |  $(date)
#  Routing: Internal VPN subnet only — internet NOT tunnelled
# ─────────────────────────────────────────────────────────────

port $port
proto $proto
dev tun

# IMPORTANT: topology subnet allows static IP users to
# communicate with each other (same as dynamic IP users)
topology subnet

ca   $VPN_BASE_DIR/ca.crt
cert $VPN_BASE_DIR/server.crt
key  $VPN_BASE_DIR/server.key
dh   $VPN_BASE_DIR/dh.pem
tls-auth $VPN_BASE_DIR/ta.key 0

# ── Network (Class B 172.16.0.0/16) ──────────────────────────
server $VPN_NETWORK $VPN_NETMASK
ifconfig-pool-persist /var/log/ipp.txt
client-config-dir $CCD_DIR

# Client-to-client communication
client-to-client

# ── INTERNAL-ONLY ROUTING ────────────────────────────────────
# IMPORTANT: NO redirect-gateway here.
# Only the VPN subnet is pushed — internet is NOT tunnelled.
# Clients reach the internet via their own local gateway.
push "route $VPN_NETWORK $VPN_NETMASK"

# ── DNS (optional — only used for internal resolution) ───────
# push "dhcp-option DNS $dns1"
# push "dhcp-option DNS $dns2"
# Uncomment above lines ONLY if you have an internal DNS server.

# ── Keepalive — Windows disconnect fix ───────────────────────
# 300s timeout handles Windows sleep/idle without dropping
keepalive 10 300
persist-key
persist-tun

# ── Windows stability fixes ───────────────────────────────────
# Disable TLS renegotiation (main cause of 10-15min Windows drops)
reneg-sec 0
# Keep ping timer active during client idle
ping-timer-rem
# Clean disconnect signal from Windows clients
explicit-exit-notify 3
# Extra time for Windows TLS handshake
tls-timeout 30
hand-window 30

# ── Encryption ───────────────────────────────────────────────
cipher $cipher
auth SHA256
tls-version-min 1.2

# ── Auth: username + password via-file (systemd safe) ────────
auth-user-pass-verify $AUTH_SCRIPT via-file
script-security 2
verify-client-cert none
username-as-common-name

# ── Session Tracking (connect/disconnect events) ──────────────
client-connect    $VPN_BASE_DIR/on-connect.sh
client-disconnect $VPN_BASE_DIR/on-disconnect.sh

# ── Logging ──────────────────────────────────────────────────
status  $STATUS_FILE 30
log-append $OVP_LOG
verb 3

# ── Misc ─────────────────────────────────────────────────────
max-clients 100
compress lz4-v2
push "compress lz4-v2"
EOF

    print_ok "server.conf written (internal-only routing)"

    # Open VPN port
    ufw allow "$port/$proto" > /dev/null 2>&1

    # NAT masquerade — still needed so VPN clients can
    # reach OTHER machines on the server's LAN
    local iface; iface=$(ip route | grep default | awk '{print $5}' | head -1)
    if [[ -n "$iface" ]]; then
        if ! grep -q "MASQUERADE" /etc/ufw/before.rules 2>/dev/null; then
            sed -i "/^# don't delete the 'COMMIT'/i # VPN NAT\n*nat\n:POSTROUTING ACCEPT [0:0]\n-A POSTROUTING -s ${VPN_NETWORK}/16 -o $iface -j MASQUERADE\nCOMMIT\n" \
                /etc/ufw/before.rules
        fi
        sed -i 's/DEFAULT_FORWARD_POLICY="DROP"/DEFAULT_FORWARD_POLICY="ACCEPT"/' \
            /etc/default/ufw 2>/dev/null || true
        ufw --force reload > /dev/null 2>&1
        print_ok "Firewall + NAT configured (iface: $iface)"
    fi
}

_enable_service() {
    systemctl enable openvpn@server > /dev/null 2>&1
    systemctl restart openvpn@server 2>/dev/null || \
        systemctl start openvpn@server 2>/dev/null || true
    sleep 2
    if systemctl is-active --quiet openvpn@server; then
        print_ok "OpenVPN service RUNNING ✔"
        log_success "OpenVPN started"
    else
        print_warn "Service may still be starting"
        print_info "Check: systemctl status openvpn@server"
    fi
}

# ════════════════════════════════════════════════════════════
#  MENU 3 — USER MANAGEMENT
# ════════════════════════════════════════════════════════════
menu_users() {
    print_header
    print_section "User Management"
    echo -e "  ${WHITE}1)${NC} Create User"
    echo -e "  ${WHITE}2)${NC} Revoke User  (block cert)"
    echo -e "  ${WHITE}3)${NC} Delete User  (full removal)"
    echo -e "  ${WHITE}4)${NC} List Users"
    echo -e "  ${WHITE}5)${NC} Reset Password"
    echo -e "  ${WHITE}6)${NC} Disconnect Active Session"
    echo -e "  ${WHITE}7)${NC} Show .ovpn File Path"
    echo -e "  ${WHITE}0)${NC} Back"
    echo ""
    read -rp "  Choice: " c
    case "$c" in
        1) create_user ;;
        2) revoke_user ;;
        3) delete_user ;;
        4) list_users ;;
        5) reset_password ;;
        6) disconnect_user ;;
        7) view_ovpn_path ;;
        0) return ;;
        *) print_fail "Invalid"; sleep 1; menu_users ;;
    esac
}

create_user() {
    print_section "Create New VPN User"

    read -rp "  Username: " username
    if ! validate_username "$username"; then
        print_fail "Invalid username (3-32 chars, a-z A-Z 0-9 _ -)"; press_enter; return
    fi
    if [[ -f "$CLIENT_DIR/${username}.ovpn" ]]; then
        print_fail "User '$username' already exists"; press_enter; return
    fi

    while true; do
        read -rsp "  Password: " pw;  echo
        read -rsp "  Confirm : " pw2; echo
        [[ "$pw" == "$pw2" ]] && break
        print_fail "Passwords do not match"
    done

    # ── IP assignment ─────────────────────────────────────────
    echo -e "\n  IP Assignment:"
    echo -e "    ${WHITE}1)${NC} Dynamic (auto from pool 172.16.x.x)"
    echo -e "    ${WHITE}2)${NC} Static  (you choose, must be in 172.16.0.0/16)"
    read -rp "  Choice [1]: " ip_choice

    local static_ip=""
    if [[ "$ip_choice" == "2" ]]; then
        echo -e "\n  ${YELLOW}ℹ${NC}  Tip: Use IPs like 172.16.10.5, 172.16.10.6, 172.16.10.7 ..."
        echo -e "  ${YELLOW}ℹ${NC}  Avoid .0, .1, .2, .3 and .255 in last octet"
        while true; do
            read -rp "  Static IP (e.g. 172.16.10.5): " static_ip
            validate_ip "$static_ip" || { print_fail "Invalid IP format"; continue; }
            # Must be in 172.16.x.x range
            [[ "$static_ip" == 172.16.* ]] || { print_fail "Must be in 172.16.0.0/16 range"; continue; }
            local last_oct; last_oct=$(echo "$static_ip" | cut -d. -f4)
            # Reserve .0, .1 (server), .2 (dhcp start), .255
            [[ "$last_oct" == "0" || "$last_oct" == "1" || "$last_oct" == "2" || "$last_oct" == "255" ]] && {
                print_fail "Reserved IP — use last octet 3-254"; continue
            }
            # Check not already assigned to another user
            if grep -r "ifconfig-push $static_ip " "$CCD_DIR/" 2>/dev/null | grep -v "$username" | grep -q .; then
                print_fail "IP $static_ip already assigned to another user"; continue
            fi
            print_ok "Static IP $static_ip accepted"
            break
        done
    fi

    # Generate cert
    print_info "Generating certificate..."
    cd "$EASYRSA_DIR" || { print_fail "Easy-RSA not found"; press_enter; return; }
    ./easyrsa --batch gen-req  "$username" nopass > /dev/null 2>&1
    ./easyrsa --batch sign-req client "$username"  > /dev/null 2>&1
    print_ok "Certificate signed"

    # Store hashed password
    mkdir -p "$AUTH_DIR"
    local hashed; hashed=$(openssl passwd -6 "$pw")
    sed -i "/^${username}:/d" "$AUTH_DB" 2>/dev/null || true
    echo "${username}:${hashed}" >> "$AUTH_DB"
    chmod 600 "$AUTH_DB"
    print_ok "Password stored (SHA-512 hash)"

    # CCD entry — topology subnet format: IP + netmask (NOT point-to-point pair)
    # This lets all clients reach each other via the shared 172.16.0.0/16 subnet
    if [[ -n "$static_ip" ]]; then
        echo "ifconfig-push $static_ip 255.255.0.0" > "$CCD_DIR/$username"
        print_ok "Static IP $static_ip assigned (subnet mode)"
    fi

    # Generate .ovpn (always internal-only)
    _generate_ovpn "$username"

    audit_log "USER_CREATED user=$username ip=${static_ip:-dynamic}"
    log_success "User '$username' created"

    # Instantly refresh profiles.txt for file server (no 5 min wait)
    ls "$CLIENT_DIR"/*.ovpn 2>/dev/null | xargs -I{} basename {}         > "$CLIENT_DIR/profiles.txt" 2>/dev/null || true

    echo -e "\n  ${GREEN}✔ User '$username' created!${NC}"
    echo -e "  ${WHITE}Profile :${NC} ${CYAN}${CLIENT_DIR}/${username}.ovpn${NC}"
    echo -e "  ${WHITE}IP Type :${NC} ${static_ip:-dynamic (auto-assigned)}"
    echo -e "  ${WHITE}Routing :${NC} Internal-only (internet unaffected)"
    echo -e "  ${CYAN}ℹ${NC}  profiles.txt refreshed instantly — client can connect now"
    press_enter
}

# ── .ovpn generator — internal-only, 3-WAN failover ──────────
_generate_ovpn() {
    local username="$1"
    local ip1="" ip2="" ip3="" port="1194" proto="udp" cipher="AES-256-GCM"
    if [[ -f "$META_FILE" ]]; then
        # shellcheck disable=SC1090
        source "$META_FILE"
        ip1="$SERVER_IP1"; ip2="$SERVER_IP2"; ip3="$SERVER_IP3"
        port="$SERVER_PORT"; proto="$SERVER_PROTO"; cipher="$SERVER_CIPHER"
    else
        ip1="YOUR_SERVER_IP"
    fi

    local ca cert key ta
    ca=$(cat  "$VPN_BASE_DIR/ca.crt"                        2>/dev/null || echo "# CA MISSING")
    cert=$(cat "${EASYRSA_DIR}/pki/issued/${username}.crt"  2>/dev/null || echo "# CERT MISSING")
    key=$(cat  "${EASYRSA_DIR}/pki/private/${username}.key" 2>/dev/null || echo "# KEY MISSING")
    ta=$(cat   "$VPN_BASE_DIR/ta.key"                       2>/dev/null || echo "# TA MISSING")

    {
        echo "# ────────────────────────────────────────────────────────"
        echo "# OpenVPN Client Profile — Internal-Only Routing"
        echo "# User      : $username"
        echo "# Generated : $(date)"
        echo "# VPN Manager v${SCRIPT_VERSION}"
        echo "# Routing   : Only 172.16.0.0/16 goes through VPN"
        echo "#             Internet uses your normal connection"
        echo "# ────────────────────────────────────────────────────────"
        echo ""
        echo "client"
        echo "dev tun"
        echo "proto $proto"
        echo ""
        echo "# ── 3-WAN Failover ─────────────────────────────────────"
        echo "remote $ip1 $port"
        [[ -n "$ip2" ]] && echo "remote $ip2 $port"
        [[ -n "$ip3" ]] && echo "remote $ip3 $port"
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
        echo "route $VPN_NETWORK $VPN_NETMASK"
        echo ""
        echo "# ── Auth ────────────────────────────────────────────────"
        echo "auth-user-pass"
        echo "auth-nocache"
        echo ""
        echo "# ── Encryption ──────────────────────────────────────────"
        echo "cipher $cipher"
        echo "auth SHA256"
        echo "tls-version-min 1.2"
        echo "key-direction 1"
        echo ""
        echo "# ── Reconnect ───────────────────────────────────────────"
        echo "compress lz4-v2"
        echo "verb 3"
        echo "mute 20"
        echo ""
        echo "# ── Embedded Certs ──────────────────────────────────────"
        echo "<ca>"
        echo "$ca"
        echo "</ca>"
        echo ""
        echo "<cert>"
        echo "$cert"
        echo "</cert>"
        echo ""
        echo "<key>"
        echo "$key"
        echo "</key>"
        echo ""
        echo "<tls-auth>"
        echo "$ta"
        echo "</tls-auth>"
    } > "$CLIENT_DIR/${username}.ovpn"

    chmod 600 "$CLIENT_DIR/${username}.ovpn"
    print_ok ".ovpn generated (internal-only + 3-WAN failover)"
}

revoke_user() {
    print_section "Revoke User"
    read -rp "  Username: " username
    [[ -z "$username" ]] && { press_enter; return; }
    cd "$EASYRSA_DIR" || return
    ./easyrsa --batch revoke "$username" > /dev/null 2>&1
    ./easyrsa gen-crl > /dev/null 2>&1
    cp pki/crl.pem "$VPN_BASE_DIR/"
    grep -q "crl-verify" "$SERVER_CONF" || \
        echo "crl-verify $VPN_BASE_DIR/crl.pem" >> "$SERVER_CONF"
    sed -i "/^${username}:/d" "$AUTH_DB" 2>/dev/null || true
    systemctl restart openvpn@server 2>/dev/null || true
    audit_log "USER_REVOKED user=$username"
    log_warn "User '$username' revoked"
    print_ok "User '$username' revoked"
    press_enter
}

delete_user() {
    print_section "Delete User"
    read -rp "  Username: " username
    [[ -z "$username" ]] && { press_enter; return; }
    rm -f "$CLIENT_DIR/${username}.ovpn" "$CCD_DIR/$username"
    sed -i "/^${username}:/d" "$AUTH_DB" 2>/dev/null || true
    cd "$EASYRSA_DIR" && \
        ./easyrsa --batch revoke "$username" > /dev/null 2>&1 && \
        ./easyrsa gen-crl > /dev/null 2>&1
    cp "$EASYRSA_DIR/pki/crl.pem" "$VPN_BASE_DIR/" 2>/dev/null || true
    audit_log "USER_DELETED user=$username"
    log_warn "User '$username' deleted"
    print_ok "User '$username' fully removed"
    press_enter
}

reset_password() {
    print_section "Reset Password"
    read -rp "  Username: " username
    [[ -z "$username" ]] && { press_enter; return; }
    grep -q "^${username}:" "$AUTH_DB" 2>/dev/null || { print_fail "User not found"; press_enter; return; }
    while true; do
        read -rsp "  New Password: " pw;  echo
        read -rsp "  Confirm     : " pw2; echo
        [[ "$pw" == "$pw2" ]] && break
        print_fail "Mismatch"
    done
    local hashed; hashed=$(openssl passwd -6 "$pw")
    sed -i "/^${username}:/d" "$AUTH_DB"
    echo "${username}:${hashed}" >> "$AUTH_DB"
    audit_log "PASSWORD_RESET user=$username"
    print_ok "Password updated for '$username'"
    press_enter
}

list_users() {
    print_section "Registered VPN Users"
    if [[ ! -s "$AUTH_DB" ]]; then
        print_info "No users registered yet"; press_enter; return
    fi
    printf "\n  %-22s %-10s %-18s %-12s\n" "USERNAME" "PROFILE" "ASSIGNED IP" "CERT STATUS"
    printf "  %-22s %-10s %-18s %-12s\n" "──────────────────────" "───────" "──────────────────" "───────────"
    while IFS=: read -r uname _; do
        local has_ovpn="✔ ready"; [[ ! -f "$CLIENT_DIR/${uname}.ovpn" ]] && has_ovpn="✘ missing"
        local sip="dynamic (auto)"
        [[ -f "$CCD_DIR/$uname" ]] && sip=$(awk '{print $2}' "$CCD_DIR/$uname")
        local cert_status="active"
        [[ -f "$EASYRSA_DIR/pki/revoked/certs_by_serial" ]] && \
            grep -q "$uname" "$EASYRSA_DIR/pki/index.txt" 2>/dev/null && \
            grep -q "^R.*${uname}" "$EASYRSA_DIR/pki/index.txt" 2>/dev/null && cert_status="revoked"
        printf "  %-22s %-10s %-18s %-12s\n" "$uname" "$has_ovpn" "$sip" "$cert_status"
    done < "$AUTH_DB"
    echo ""
    press_enter
}

disconnect_user() {
    print_section "Disconnect Session"
    read -rp "  Username: " username
    [[ -z "$username" ]] && { press_enter; return; }
    if [[ -S /var/run/openvpn/server.sock ]]; then
        echo "kill $username" | nc -U /var/run/openvpn/server.sock 2>/dev/null && \
            print_ok "Disconnect signal sent" || print_fail "Socket error"
    else
        print_warn "Socket unavailable — restarting service to drop all sessions"
        systemctl restart openvpn@server 2>/dev/null && print_ok "Service restarted"
    fi
    audit_log "ADMIN_DISCONNECT user=$username"
    press_enter
}

view_ovpn_path() {
    print_section ".ovpn Profile Locations"
    local found=0
    for f in "$CLIENT_DIR"/*.ovpn; do
        [[ -f "$f" ]] && { echo -e "  ${CYAN}$f${NC}"; found=1; }
    done
    [[ $found -eq 0 ]] && print_info "No profiles yet"
    echo ""
    print_info "Download command:"
    echo -e "  ${WHITE}scp root@SERVER_IP:${CLIENT_DIR}/USERNAME.ovpn ./${NC}"
    press_enter
}

# ════════════════════════════════════════════════════════════
#  MENU 4 — ROUTING
# ════════════════════════════════════════════════════════════
menu_routing() {
    print_header
    print_section "Routing Options"
    echo -e "  ${CYAN}Current mode: Internal-Only (recommended)${NC}"
    echo ""
    echo -e "  ${WHITE}1)${NC} Internal-Only  — VPN subnet only (internet unaffected) ${GREEN}← recommended${NC}"
    echo -e "  ${WHITE}2)${NC} Full Tunnel     — ALL traffic via VPN (internet goes through server)"
    echo -e "  ${WHITE}3)${NC} Enable  Client-to-Client"
    echo -e "  ${WHITE}4)${NC} Disable Client-to-Client"
    echo -e "  ${WHITE}5)${NC} Show Current Routing Config"
    echo -e "  ${WHITE}0)${NC} Back"
    echo ""
    read -rp "  Choice: " c
    case "$c" in
        1) _routing_internal ;;
        2) _routing_full ;;
        3) _c2c enable ;;
        4) _c2c disable ;;
        5) _show_routing ;;
        0) return ;;
        *) print_fail "Invalid"; sleep 1; menu_routing ;;
    esac
}

_routing_internal() {
    # Remove any redirect-gateway, set only VPN subnet push
    sed -i '/redirect-gateway/d'  "$SERVER_CONF" 2>/dev/null || true
    sed -i '/^push "route/d'      "$SERVER_CONF" 2>/dev/null || true
    grep -q "route-nopull" "$SERVER_CONF" || true  # handled in client .ovpn
    echo "push \"route $VPN_NETWORK $VPN_NETMASK\"" >> "$SERVER_CONF"
    # Update meta
    sed -i 's/SERVER_ROUTING=.*/SERVER_ROUTING=internal-only/' "$META_FILE" 2>/dev/null || true
    systemctl restart openvpn@server 2>/dev/null || true
    print_ok "Internal-only routing set — internet NOT tunnelled"
    print_info "Regenerate user .ovpn files (Menu 5 → Regen All) to apply to existing clients"
    press_enter
}

_routing_full() {
    print_warn "This will route ALL client internet traffic through your server!"
    read -rp "  Are you sure? [y/N]: " confirm
    [[ "${confirm,,}" != "y" ]] && { press_enter; return; }
    sed -i '/^push "route/d'       "$SERVER_CONF" 2>/dev/null || true
    sed -i '/redirect-gateway/d'   "$SERVER_CONF" 2>/dev/null || true
    echo "push \"redirect-gateway def1 bypass-dhcp\"" >> "$SERVER_CONF"
    sed -i 's/SERVER_ROUTING=.*/SERVER_ROUTING=full-tunnel/' "$META_FILE" 2>/dev/null || true
    systemctl restart openvpn@server 2>/dev/null || true
    print_ok "Full tunnel enabled"
    press_enter
}

_c2c() {
    if [[ "$1" == "enable" ]]; then
        grep -q '^client-to-client' "$SERVER_CONF" || \
            echo "client-to-client" >> "$SERVER_CONF"
        print_ok "Client-to-client ENABLED"
    else
        sed -i '/^client-to-client/d' "$SERVER_CONF"
        print_ok "Client-to-client DISABLED"
    fi
    systemctl restart openvpn@server 2>/dev/null || true
    press_enter
}

_show_routing() {
    print_section "Current Routing"
    grep -E 'redirect-gateway|^push|client-to-client|route-nopull' "$SERVER_CONF" 2>/dev/null | sed 's/^/    /'
    echo ""
    press_enter
}

# ════════════════════════════════════════════════════════════
#  MENU 5 — WAN MANAGEMENT
# ════════════════════════════════════════════════════════════
menu_wan() {
    print_header
    print_section "WAN / Failover Management"
    echo -e "  ${WHITE}1)${NC} Show Current WAN IPs"
    echo -e "  ${WHITE}2)${NC} Update WAN IPs"
    echo -e "  ${WHITE}3)${NC} Regenerate All .ovpn Files"
    echo -e "  ${WHITE}0)${NC} Back"
    echo ""
    read -rp "  Choice: " c
    case "$c" in
        1) _show_wan ;;
        2) _update_wan ;;
        3) _regen_all_ovpn ;;
        0) return ;;
        *) print_fail "Invalid"; sleep 1; menu_wan ;;
    esac
}

_show_wan() {
    print_section "WAN Configuration"
    [[ ! -f "$META_FILE" ]] && { print_warn "Server not configured"; press_enter; return; }
    # shellcheck disable=SC1090
    source "$META_FILE"
    echo -e "  ${YELLOW}WAN 1 (Primary)  :${NC} ${GREEN}${SERVER_IP1:-not set}${NC}"
    echo -e "  ${YELLOW}WAN 2 (Secondary):${NC} ${YELLOW}${SERVER_IP2:-not configured}${NC}"
    echo -e "  ${YELLOW}WAN 3 (Tertiary) :${NC} ${YELLOW}${SERVER_IP3:-not configured}${NC}"
    echo -e "  ${YELLOW}Port / Protocol  :${NC} ${SERVER_PORT} / ${SERVER_PROTO}"
    echo -e "  ${YELLOW}Routing Mode     :${NC} ${SERVER_ROUTING}"
    echo ""
    press_enter
}

_update_wan() {
    print_section "Update WAN IPs"
    [[ -f "$META_FILE" ]] && source "$META_FILE"
    echo -e "  Current: WAN1=${SERVER_IP1:-none}  WAN2=${SERVER_IP2:-none}  WAN3=${SERVER_IP3:-none}\n"
    local new1 new2 new3
    read -rp "  WAN 1 [${SERVER_IP1}]: " new1; new1="${new1:-$SERVER_IP1}"
    validate_ip "$new1" || { print_fail "Invalid WAN 1"; press_enter; return; }
    read -rp "  WAN 2 [${SERVER_IP2:-skip}]: " new2; new2="${new2:-$SERVER_IP2}"
    read -rp "  WAN 3 [${SERVER_IP3:-skip}]: " new3; new3="${new3:-$SERVER_IP3}"
    _save_meta "$new1" "$new2" "$new3" "$SERVER_PORT" "$SERVER_PROTO" "$SERVER_CIPHER"
    WAN_IP1="$new1"; WAN_IP2="$new2"; WAN_IP3="$new3"
    print_ok "WAN IPs updated"
    read -rp "  Regenerate all .ovpn files now? [y/N]: " regen
    [[ "${regen,,}" == "y" ]] && _regen_all_ovpn
    press_enter
}

_regen_all_ovpn() {
    print_section "Regenerating All .ovpn Files"
    [[ ! -f "$META_FILE" ]] && { print_fail "Server not configured"; press_enter; return; }
    local count=0
    [[ -s "$AUTH_DB" ]] && while IFS=: read -r uname _; do
        _generate_ovpn "$uname"
        print_ok "Regenerated: $uname"
        (( count++ ))
    done < "$AUTH_DB"
    [[ $count -eq 0 ]] && print_info "No users found"
    [[ $count -gt 0 ]] && echo -e "\n  ${GREEN}✔ $count profile(s) regenerated${NC}"
    press_enter
}

# ════════════════════════════════════════════════════════════
#  MENU 6 — MONITORING & LOGS
# ════════════════════════════════════════════════════════════
menu_monitoring() {
    print_header
    print_section "Monitoring & Logs"
    echo -e "  ${WHITE}1)${NC} Active Connections"
    echo -e "  ${WHITE}2)${NC} Session History  (connect/disconnect log)"
    echo -e "  ${WHITE}3)${NC} Audit Log        (auth success/fail + admin actions)"
    echo -e "  ${WHITE}4)${NC} Live OpenVPN Log"
    echo -e "  ${WHITE}5)${NC} Manager Log"
    echo -e "  ${WHITE}6)${NC} Service Status"
    echo -e "  ${WHITE}7)${NC} Network Interface"
    echo -e "  ${WHITE}8)${NC} Auth Test (debug)"
    echo -e "  ${WHITE}0)${NC} Back"
    echo ""
    read -rp "  Choice: " c
    case "$c" in
        1) show_active ;;
        2) show_sessions ;;
        3) show_audit ;;
        4) tail_log "$OVP_LOG" ;;
        5) tail_log "$MGR_LOG" ;;
        6) service_status ;;
        7) net_stats ;;
        8) auth_test ;;
        0) return ;;
        *) print_fail "Invalid"; sleep 1; menu_monitoring ;;
    esac
}

show_active() {
    print_section "Active Connections"
    if [[ -f "$STATUS_FILE" ]]; then
        echo -e "  ${BOLD}CONNECTED CLIENTS:${NC}\n"
        awk '/^CLIENT_LIST/{p=1} /^ROUTING_TABLE/{p=0} p && !/^CLIENT_LIST/' \
            "$STATUS_FILE" | column -t -s ',' | sed 's/^/  /' || true
    else
        print_info "Status file not found. Is OpenVPN running?"
    fi
    press_enter
}

show_sessions() {
    print_section "Session History (last 40 events)"
    if [[ -f "$SESSION_LOG" ]] && [[ -s "$SESSION_LOG" ]]; then
        echo ""
        tail -40 "$SESSION_LOG" | while IFS= read -r line; do
            if echo "$line" | grep -q "CONNECT "; then
                echo -e "  ${GREEN}$line${NC}"
            elif echo "$line" | grep -q "DISCONNECT"; then
                echo -e "  ${RED}$line${NC}"
            else
                echo "  $line"
            fi
        done
    else
        print_info "No session history yet"
        print_info "Sessions are logged when users connect/disconnect"
    fi
    press_enter
}

show_audit() {
    print_section "Audit Log (last 50 entries)"
    if [[ -f "$AUDIT_LOG" ]] && [[ -s "$AUDIT_LOG" ]]; then
        echo ""
        tail -50 "$AUDIT_LOG" | while IFS= read -r line; do
            if echo "$line" | grep -q "AUTH-OK\|CONNECT"; then
                echo -e "  ${GREEN}$line${NC}"
            elif echo "$line" | grep -q "AUTH-FAIL\|DISCONNECT\|REVOKED\|DELETED"; then
                echo -e "  ${RED}$line${NC}"
            elif echo "$line" | grep -q "RESET\|CREATED"; then
                echo -e "  ${YELLOW}$line${NC}"
            else
                echo "  $line"
            fi
        done
    else
        print_info "No audit entries yet"
    fi
    press_enter
}

tail_log() {
    echo -e "\n${YELLOW}  Last 30 lines — $1${NC}\n"
    [[ -f "$1" ]] && tail -30 "$1" | sed 's/^/  /' || print_info "Log not found"
    echo ""
    read -rp "  [L] Live tail  [Enter] Back: " ch
    [[ "${ch,,}" == "l" ]] && tail -f "$1"
}

service_status() {
    print_section "Service Status"
    systemctl status openvpn@server --no-pager 2>/dev/null || print_info "Not found"
    press_enter
}

net_stats() {
    print_section "Network Stats"
    echo -e "  ${BOLD}tun0:${NC}"
    ip addr show tun0 2>/dev/null | sed 's/^/  /' || print_info "tun0 not up"
    echo ""
    echo -e "  ${BOLD}VPN Routes:${NC}"
    ip route show | grep -E "172\.16|tun0" | sed 's/^/  /' || echo "  (none)"
    press_enter
}

auth_test() {
    print_section "Auth Debug Test"
    read -rp "  Username: " tu
    read -rsp "  Password: " tp; echo
    local tmpf; tmpf=$(mktemp)
    printf '%s\n%s\n' "$tu" "$tp" > "$tmpf"
    bash "$AUTH_SCRIPT" "$tmpf"
    local ec=$?
    rm -f "$tmpf"
    echo ""
    if [[ $ec -eq 0 ]]; then
        print_ok "Auth: SUCCESS — credentials accepted"
    else
        print_fail "Auth: FAILED — wrong username or password"
        print_info "Check: cat $AUTH_DB"
    fi
    press_enter
}

# ════════════════════════════════════════════════════════════
#  MAIN MENU
# ════════════════════════════════════════════════════════════
main_menu() {
    while true; do
        print_header
        local w1="not configured" w2="-" w3="-" routing="-"
        if [[ -f "$META_FILE" ]]; then
            # shellcheck disable=SC1090
            source "$META_FILE"
            w1="${SERVER_IP1:-?}"; w2="${SERVER_IP2:--}"; w3="${SERVER_IP3:--}"
            routing="${SERVER_ROUTING:-unknown}"
        fi
        local svc_status; svc_status=$(systemctl is-active openvpn@server 2>/dev/null || echo "inactive")
        local svc_color="${GREEN}"; [[ "$svc_status" != "active" ]] && svc_color="${RED}"
        local user_count=0
        if [[ -f "$AUTH_DB" ]] && [[ -s "$AUTH_DB" ]]; then
            user_count=$(grep -c ':' "$AUTH_DB" 2>/dev/null || true)
            user_count=$(echo "$user_count" | tr -d '[:space:]')
            [[ "$user_count" =~ ^[0-9]+$ ]] || user_count=0
        fi

        echo -e "  ${BOLD}${WHITE}MAIN MENU${NC}\n"
        echo -e "  ${WHITE}1)${NC} ${CYAN}Install / Upgrade OpenVPN${NC}"
        echo -e "  ${WHITE}2)${NC} ${CYAN}Configure VPN Server${NC}"
        echo -e "  ${WHITE}3)${NC} ${CYAN}User Management${NC}"
        echo -e "  ${WHITE}4)${NC} ${CYAN}Routing Options${NC}"
        echo -e "  ${WHITE}5)${NC} ${CYAN}WAN / Failover Management${NC}"
        echo -e "  ${WHITE}6)${NC} ${CYAN}Monitoring & Logs${NC}"
        echo -e "  ${WHITE}7)${NC} ${CYAN}Configuration Summary${NC}"
        echo -e "  ${WHITE}8)${NC} ${RED}Exit${NC}"
        echo ""
        echo -e "  ──────────────────────────────────────────────────"
        echo -e "  ${YELLOW}Host    :${NC} $(hostname) | $(hostname -I | awk '{print $1}')"
        echo -e "  ${YELLOW}WANs    :${NC} $w1  |  $w2  |  $w3"
        echo -e "  ${YELLOW}Routing :${NC} $routing"
        echo -e "  ${YELLOW}Service :${NC} ${svc_color}${svc_status}${NC}   ${YELLOW}Users:${NC} $user_count registered"
        echo -e "  ──────────────────────────────────────────────────"
        echo ""
        read -rp "  Choice: " mc
        case "$mc" in
            1) menu_install ;;
            2) menu_configure ;;
            3) menu_users ;;
            4) menu_routing ;;
            5) menu_wan ;;
            6) menu_monitoring ;;
            7) show_config_summary ;;
            8) echo -e "\n  ${GREEN}Goodbye!${NC}\n"; log_info "VPN Manager exited"; exit 0 ;;
            *) print_fail "Invalid choice"; sleep 1 ;;
        esac
    done
}

# ── Entrypoint ────────────────────────────────────────────────
check_root
mkdir -p "$(dirname "$MGR_LOG")"
touch "$MGR_LOG"
log_info "VPN Manager v${SCRIPT_VERSION} started"
main_menu
