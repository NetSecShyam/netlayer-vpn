#!/bin/bash
# ============================================================
#  vpn-user.sh — VPN user management CLI
#
#  Subcommands:
#      add    <username>           create a new VPN user
#      del    <username>           delete and revoke a user
#      list                        list all users with status
#      show   <username>           show details for one user
#      reset  <username>           reset a user's password
#
#  Installed as /usr/local/bin/vpn-user with symlinks:
#      vpn-user-add, vpn-user-del, vpn-user-list,
#      vpn-user-show, vpn-user-reset
# ============================================================

set -e

EASYRSA_DIR=/etc/openvpn/easy-rsa
USERS_DB=/etc/openvpn/auth/users.db
CLIENTS_DIR=/etc/openvpn/clients
CCD_DIR=/etc/openvpn/ccd
MGMT_SOCK=/var/run/openvpn/server.sock

R='\033[0;31m'; G='\033[0;32m'; Y='\033[1;33m'; C='\033[0;36m'; W='\033[1;37m'; N='\033[0m'
OK()   { echo -e "  ${G}✔${N}  $1"; }
ERR()  { echo -e "  ${R}✘${N}  $1" >&2; }
INFO() { echo -e "  ${Y}ℹ${N}  $1"; }

[[ $EUID -ne 0 ]] && { ERR "Run as root: sudo $0 $*"; exit 1; }
[[ ! -d "$EASYRSA_DIR/pki" ]] && { ERR "PKI not found at $EASYRSA_DIR/pki — is the server installed?"; exit 1; }
[[ ! -f "$USERS_DB" ]] && { ERR "$USERS_DB not found"; exit 1; }

# ── helpers ─────────────────────────────────────────────────
valid_username() {
    local u="$1"
    [[ "$u" =~ ^[a-zA-Z0-9_.-]{2,32}$ ]] || return 1
    return 0
}

user_exists_db() { grep -q "^${1}:" "$USERS_DB"; }
user_has_cert()  { [[ -f "$EASYRSA_DIR/pki/issued/${1}.crt" ]]; }

server_public_ip() {
    # Pull from any existing .ovpn so new ones match
    local ip
    ip=$(grep -h '^remote ' "$CLIENTS_DIR"/*.ovpn 2>/dev/null | head -1 | awk '{print $2}')
    [[ -z "$ip" ]] && ip=$(curl -s --max-time 3 https://api.ipify.org 2>/dev/null)
    echo "$ip"
}

write_ovpn() {
    local user="$1"
    local pubip="$2"
    local ca cert key ta
    ca=$(cat /etc/openvpn/ca.crt)
    cert=$(awk '/BEGIN CERTIFICATE/,/END CERTIFICATE/' "$EASYRSA_DIR/pki/issued/${user}.crt")
    key=$(cat "$EASYRSA_DIR/pki/private/${user}.key")
    ta=$(cat /etc/openvpn/ta.key)

    cat > "$CLIENTS_DIR/${user}.ovpn" << EOF
client
dev tun
proto udp
remote $pubip 1194
resolv-retry infinite
nobind
persist-key
persist-tun
remote-cert-tls server
cipher AES-256-GCM
auth SHA256
auth-user-pass
key-direction 1
keepalive 10 86400
reneg-sec 0
tls-timeout 30
hand-window 30
explicit-exit-notify 3
connect-retry 5 10
connect-retry-max unlimited
verb 3

<ca>
$ca
</ca>
<cert>
$cert
</cert>
<key>
$key
</key>
<tls-auth>
$ta
</tls-auth>
EOF
    chmod 600 "$CLIENTS_DIR/${user}.ovpn"
}

refresh_profiles() {
    ls "$CLIENTS_DIR"/*.ovpn 2>/dev/null | xargs -I{} basename {} \
        > "$CLIENTS_DIR/profiles.txt" 2>/dev/null || true
}

prompt_password() {
    # Prints the chosen password on stdout (8+ chars, double-confirmed)
    local p1 p2
    while true; do
        read -r -s -p "  Password (min 8 chars): " p1; echo >&2
        read -r -s -p "  Confirm:               " p2; echo >&2
        [[ "$p1" == "$p2" && ${#p1} -ge 8 ]] && { echo "$p1"; return 0; }
        echo "  Mismatch or too short — try again." >&2
    done
}

mgmt_kill() {
    local user="$1"
    [[ ! -S "$MGMT_SOCK" ]] && return 0
    {
        echo "kill $user"
        sleep 0.2
        echo "exit"
    } | socat - UNIX-CONNECT:"$MGMT_SOCK" >/dev/null 2>&1 || {
        # Fallback: raw nc/python if socat not available
        python3 - "$MGMT_SOCK" "$user" 2>/dev/null << 'PY'
import socket, sys, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    s.settimeout(3)
    s.connect(sys.argv[1])
    s.recv(256)
    s.sendall(f"kill {sys.argv[2]}\n".encode())
    time.sleep(0.2)
    s.close()
except Exception:
    pass
PY
    }
    return 0
}

# ── subcommand: add ─────────────────────────────────────────
do_add() {
    local user="$1"
    [[ -z "$user" ]] && { ERR "usage: vpn-user add <username>"; exit 1; }
    valid_username "$user" || { ERR "username must be 2–32 chars, letters/digits/.-_ only"; exit 1; }
    user_exists_db "$user" && { ERR "user '$user' already exists. Use 'vpn-user reset' to change password."; exit 1; }

    echo
    echo -e "${C}Creating VPN user: ${W}$user${N}"
    echo
    local pass; pass=$(prompt_password)

    INFO "Generating client certificate..."
    cd "$EASYRSA_DIR"
    if user_has_cert "$user"; then
        INFO "Certificate already exists, reusing it"
    else
        EASYRSA_BATCH=1 ./easyrsa gen-req  "$user" nopass >/dev/null 2>&1
        EASYRSA_BATCH=1 ./easyrsa sign-req client "$user" >/dev/null 2>&1
    fi

    INFO "Adding credentials..."
    local hash; hash=$(openssl passwd -6 "$pass")
    # Remove any orphan entry, then add fresh
    sed -i "/^${user}:/d" "$USERS_DB"
    echo "${user}:${hash}" >> "$USERS_DB"
    chmod 600 "$USERS_DB"

    INFO "Writing .ovpn profile..."
    local pubip; pubip=$(server_public_ip)
    [[ -z "$pubip" ]] && { ERR "could not determine server public IP — set it manually in the .ovpn"; }
    write_ovpn "$user" "$pubip"
    refresh_profiles

    echo
    OK "User '$user' created"
    echo "    .ovpn file : $CLIENTS_DIR/${user}.ovpn"
    echo "    Hand off   : download via WinSCP and import into OpenVPN Connect"
    echo "    Linux client (with file server running):"
    echo "      wget -qO /tmp/s.sh http://${pubip}:8080/vpn-setup.sh && sudo bash /tmp/s.sh"
}

# ── subcommand: del ─────────────────────────────────────────
do_del() {
    local user="$1"
    [[ -z "$user" ]] && { ERR "usage: vpn-user del <username>"; exit 1; }
    user_exists_db "$user" || ! user_has_cert "$user" && {
        ! user_exists_db "$user" && [[ ! -f "$CLIENTS_DIR/${user}.ovpn" ]] \
            && { ERR "user '$user' not found"; exit 1; }
    }

    echo
    echo -e "${Y}This will:${N}"
    echo "  - Disconnect $user if currently connected"
    echo "  - Revoke their certificate (added to CRL)"
    echo "  - Remove their password from $USERS_DB"
    echo "  - Delete $CLIENTS_DIR/${user}.ovpn"
    echo "  - Delete $CCD_DIR/${user} (if exists)"
    echo
    read -r -p "  Type the username to confirm: " confirm
    [[ "$confirm" != "$user" ]] && { INFO "Aborted"; exit 0; }

    INFO "Disconnecting active session (if any)..."
    mgmt_kill "$user"

    if user_has_cert "$user"; then
        INFO "Revoking certificate..."
        cd "$EASYRSA_DIR"
        EASYRSA_BATCH=1 ./easyrsa revoke "$user" >/dev/null 2>&1 || true
        EASYRSA_BATCH=1 ./easyrsa gen-crl >/dev/null 2>&1 || true
        cp -f pki/crl.pem /etc/openvpn/crl.pem 2>/dev/null || true
        chmod 644 /etc/openvpn/crl.pem 2>/dev/null || true
    fi

    INFO "Removing credentials and files..."
    sed -i "/^${user}:/d" "$USERS_DB"
    rm -f "$CLIENTS_DIR/${user}.ovpn"
    rm -f "$CCD_DIR/${user}"
    refresh_profiles

    OK "User '$user' removed"
}

# ── subcommand: list ────────────────────────────────────────
do_list() {
    local filter="${1:-all}"        # all | online | offline
    local online_users=""
    if [[ -f /var/log/openvpn-status.log ]]; then
        online_users=$(awk 'NF>=4 && $1!~/^(Common|ROUTING|Updated|OpenVPN|GLOBAL)/{print $1}' \
                       /var/log/openvpn-status.log 2>/dev/null)
    fi

    printf "%-24s %-9s %s\n" "USERNAME" "STATUS" "OVPN FILE"
    printf "%-24s %-9s %s\n" "────────" "──────" "─────────"

    local total=0 on=0 off=0
    while IFS=: read -r u _; do
        [[ -z "$u" || "$u" =~ ^# ]] && continue
        total=$((total+1))
        if grep -qxF "$u" <<<"$online_users"; then
            status="${G}online${N}"; on=$((on+1))
        else
            status="${N}offline"; off=$((off+1))
        fi

        [[ "$filter" == "online"  && $status != *online* ]] && continue
        [[ "$filter" == "offline" && $status == *online* ]] && continue

        local ovpn="–"
        [[ -f "$CLIENTS_DIR/${u}.ovpn" ]] && ovpn="${u}.ovpn"
        printf "%-24s %-18b %s\n" "$u" "$status" "$ovpn"
    done < "$USERS_DB"

    echo
    echo -e "  Total: $total · ${G}online: $on${N} · offline: $off"
}

# ── subcommand: show ────────────────────────────────────────
do_show() {
    local user="$1"
    [[ -z "$user" ]] && { ERR "usage: vpn-user show <username>"; exit 1; }
    user_exists_db "$user" || { ERR "user '$user' not found in $USERS_DB"; exit 1; }

    local online="offline"
    awk 'NF>=4 && $1!~/^(Common|ROUTING|Updated|OpenVPN|GLOBAL)/{print $1}' \
        /var/log/openvpn-status.log 2>/dev/null | grep -qxF "$user" && online="online"

    echo
    echo -e "  ${W}User${N}        : $user"
    echo -e "  ${W}Status${N}      : $online"
    echo -e "  ${W}Cert${N}        : $(user_has_cert "$user" && echo present || echo MISSING)"
    echo -e "  ${W}.ovpn file${N}  : $(ls -la "$CLIENTS_DIR/${user}.ovpn" 2>/dev/null | awk '{print $1,$3,$5"B"}' || echo missing)"
    echo -e "  ${W}CCD entry${N}   : $([[ -f "$CCD_DIR/${user}" ]] && cat "$CCD_DIR/${user}" || echo "(dynamic IP)")"
    echo

    if [[ "$online" == "online" ]]; then
        echo -e "  ${W}Current session${N}:"
        awk -v u="$user" '$1==u {
            print "    VPN IP    : " $2
            print "    Real IP   : " $3
        }' /var/log/openvpn-status.log 2>/dev/null
    else
        local last; last=$(grep "^${user}\b" /var/log/vpn-sessions.log 2>/dev/null | tail -1)
        [[ -n "$last" ]] && echo "  Last seen   : $last"
    fi
    echo
}

# ── subcommand: reset ───────────────────────────────────────
do_reset() {
    local user="$1"
    [[ -z "$user" ]] && { ERR "usage: vpn-user reset <username>"; exit 1; }
    user_exists_db "$user" || { ERR "user '$user' not found"; exit 1; }

    echo
    echo -e "${C}Resetting password for: ${W}$user${N}"
    echo
    local pass; pass=$(prompt_password)

    local hash; hash=$(openssl passwd -6 "$pass")
    sed -i "/^${user}:/d" "$USERS_DB"
    echo "${user}:${hash}" >> "$USERS_DB"
    chmod 600 "$USERS_DB"

    OK "Password updated for '$user'"
    INFO "Existing sessions stay live; new connections will need the new password."
    INFO "To force re-auth now: sudo vpn-user del-session $user  (not implemented; manually kill via dashboard)"
}

# ── dispatch ────────────────────────────────────────────────
# Allow being called as vpn-user-add / vpn-user-del / etc.
CMD=$(basename "$0")
case "$CMD" in
    vpn-user-add)   exec "$0" add   "$@" ;;
    vpn-user-del)   exec "$0" del   "$@" ;;
    vpn-user-list)  exec "$0" list  "$@" ;;
    vpn-user-show)  exec "$0" show  "$@" ;;
    vpn-user-reset) exec "$0" reset "$@" ;;
esac

case "$1" in
    add|create)    shift; do_add   "$@" ;;
    del|delete|rm) shift; do_del   "$@" ;;
    list|ls)       shift; do_list  "$@" ;;
    show|info)     shift; do_show  "$@" ;;
    reset|passwd)  shift; do_reset "$@" ;;
    ""|-h|--help|help)
        cat << 'HLP'
vpn-user — VPN user management CLI

  vpn-user add    <username>     create a new VPN user (interactive password)
  vpn-user del    <username>     delete and revoke a user (with confirmation)
  vpn-user list   [online|offline|all]    list users
  vpn-user show   <username>     show details for one user
  vpn-user reset  <username>     reset a user's password

Shortcut commands (same behavior):
  vpn-user-add, vpn-user-del, vpn-user-list, vpn-user-show, vpn-user-reset

Examples:
  sudo vpn-user-add alice
  sudo vpn-user-list online
  sudo vpn-user-show bob
  sudo vpn-user-del alice
HLP
        ;;
    *) ERR "unknown subcommand: $1 — run 'vpn-user help'"; exit 1 ;;
esac
