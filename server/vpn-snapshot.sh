#!/bin/bash
# ============================================================
#  VPN Server — Pre-Hardening Snapshot
#  Read-only diagnostic. Makes NO changes to the system.
#  Run:  sudo bash vpn-snapshot.sh
#  Output: stdout + /tmp/vpn-snapshot-<timestamp>.txt
# ============================================================

OUT=/tmp/vpn-snapshot-$(date +%F_%H%M%S).txt
exec > >(tee "$OUT")
exec 2>&1

H() { echo; echo "═══════════════════════════════════════════════════════════"
      echo "  $1"
      echo "═══════════════════════════════════════════════════════════"; }
KV() { printf "  %-32s %s\n" "$1" "$2"; }

# ── 0. Meta ─────────────────────────────────────────────────
H "0. META"
KV "Timestamp:"        "$(date)"
KV "Hostname:"         "$(hostname)"
KV "Uptime:"           "$(uptime -p)"
KV "Server public IP:" "$(curl -s --max-time 3 https://api.ipify.org 2>/dev/null)"

# ── 1. System ───────────────────────────────────────────────
H "1. SYSTEM HARDWARE"
KV "OS:"           "$(lsb_release -ds 2>/dev/null || grep PRETTY /etc/os-release | cut -d= -f2 | tr -d '\"')"
KV "Kernel:"       "$(uname -r)"
KV "Architecture:" "$(uname -m)"
KV "CPU model:"    "$(lscpu | awk -F: '/Model name/{gsub(/^[ \t]+/,"",$2);print $2;exit}')"
KV "CPU cores:"    "$(nproc)"
KV "RAM total:"    "$(free -h | awk '/^Mem:/{print $2}')"
KV "RAM used:"     "$(free -h | awk '/^Mem:/{print $3}')"
KV "RAM avail:"    "$(free -h | awk '/^Mem:/{print $7}')"
KV "Swap used:"    "$(free -h | awk '/^Swap:/{print $3}')"
KV "Disk /var:"    "$(df -h /var | tail -1 | awk '{print $3" used of "$2" ("$5" full)"}')"
KV "Load avg:"     "$(uptime | awk -F'load average:' '{print $2}' | sed 's/^ //')"
KV "Time sync:"    "$(timedatectl 2>/dev/null | awk -F: '/synchronized/{gsub(/^[ \t]+/,"",$2);print $2;exit}')"

# ── 2. OpenVPN ──────────────────────────────────────────────
H "2. OPENVPN STATE"
KV "Version:"          "$(openvpn --version 2>/dev/null | head -1)"
KV "Service:"          "$(systemctl is-active openvpn@server 2>/dev/null)"
KV "Service enabled:"  "$(systemctl is-enabled openvpn@server 2>/dev/null)"

PID=$(pgrep -f "openvpn.*server.conf" | head -1)
if [[ -n "$PID" ]]; then
    KV "PID:"           "$PID"
    KV "CPU %:"         "$(ps -p "$PID" -o %cpu= 2>/dev/null | tr -d ' ')"
    KV "RAM (MB):"      "$(ps -p "$PID" -o rss= 2>/dev/null | awk '{printf "%.1f", $1/1024}')"
    KV "FDs in use:"    "$(ls /proc/"$PID"/fd 2>/dev/null | wc -l)"
    KV "FD soft limit:" "$(grep 'Max open files' /proc/"$PID"/limits 2>/dev/null | awk '{print $4}')"
    KV "FD hard limit:" "$(grep 'Max open files' /proc/"$PID"/limits 2>/dev/null | awk '{print $5}')"
fi

KV "Status file size:" "$(stat -c%s /var/log/openvpn-status.log 2>/dev/null) bytes"
KV "Sessions now:"     "$(awk 'NF>=4 && $1!~/^(Common|ROUTING|Updated|OpenVPN|GLOBAL)/' /var/log/openvpn-status.log 2>/dev/null | wc -l)"

echo
echo "  Config (relevant lines from server.conf):"
grep -E "^(server |port |proto |dev |max-clients|keepalive|ping|ping-restart|ping-timer-rem|reneg-sec|auth-user-pass-verify|script-security|client-config-dir|client-to-client|topology|status |verb |cipher |auth |tls-auth|tls-crypt|management|push )" /etc/openvpn/server.conf 2>/dev/null | sed 's/^/    /'

# ── 3. Kernel sysctls ───────────────────────────────────────
H "3. KERNEL SYSCTLS (current values)"
for k in \
    net.core.rmem_max \
    net.core.wmem_max \
    net.core.rmem_default \
    net.core.wmem_default \
    net.ipv4.udp_mem \
    net.ipv4.ip_forward \
    net.netfilter.nf_conntrack_max \
    net.netfilter.nf_conntrack_count \
    net.netfilter.nf_conntrack_buckets \
    net.netfilter.nf_conntrack_udp_timeout \
    net.netfilter.nf_conntrack_udp_timeout_stream \
    fs.file-max \
    fs.file-nr ; do
    v=$(sysctl -n "$k" 2>/dev/null)
    KV "$k" "$v"
done

# ── 4. systemd drop-ins ─────────────────────────────────────
H "4. SYSTEMD UNIT OVERRIDES"
DROP=/etc/systemd/system/openvpn@.service.d
if [[ -d "$DROP" ]]; then
    KV "Drop-in dir:" "$DROP"
    echo "  Contents:"
    for f in "$DROP"/*.conf; do
        [[ -e "$f" ]] || continue
        echo "    --- $f ---"
        sed 's/^/    /' "$f"
    done
else
    KV "Drop-in dir:" "none (running with stock unit limits)"
fi

# ── 5. Auth ─────────────────────────────────────────────────
H "5. AUTH"
KV "checkpswd.sh:"  "$(ls -la /etc/openvpn/auth/checkpswd.sh 2>/dev/null | awk '{print $1" "$3":"$4" "$5"B"}' || echo missing)"
KV "users.db count:" "$(grep -c '^[^#[:space:]]' /etc/openvpn/auth/users.db 2>/dev/null)"
KV "openssl:"       "$(openssl version)"

# Time one auth attempt (will fail — measures script overhead)
if [[ -x /etc/openvpn/auth/checkpswd.sh ]]; then
    TMP=$(mktemp); printf 'testuser\nwrongpwd\n' > "$TMP"
    T1=$(date +%s%N)
    bash /etc/openvpn/auth/checkpswd.sh "$TMP" &>/dev/null
    T2=$(date +%s%N)
    rm -f "$TMP"
    KV "One auth call (ms):" "$(( (T2-T1)/1000000 ))"
fi

# ── 6. Network ──────────────────────────────────────────────
H "6. NETWORK"
echo "  Listening sockets (1194, 8080, 8765, 8766, 80):"
ss -ulnp 2>/dev/null | grep -E ':1194|:8080|:8765|:8766' | sed 's/^/    /'
ss -tlnp 2>/dev/null | grep -E ':80\s|:8080|:8765|:8766|:22\s' | sed 's/^/    /'
echo
echo "  Socket statistics:"
ss -s | head -5 | sed 's/^/    /'
echo
echo "  UFW status:"
ufw status numbered 2>/dev/null | head -25 | sed 's/^/    /'
echo
echo "  iptables NAT rules (POSTROUTING):"
iptables -t nat -L POSTROUTING -n -v 2>/dev/null | sed 's/^/    /'

# ── 7. Cron ─────────────────────────────────────────────────
H "7. SCHEDULED JOBS"
echo "  Root crontab:"
crontab -l 2>/dev/null | grep -v '^[[:space:]]*#' | sed 's/^/    /'
[[ -f /etc/cron.d/vpn-* ]] && echo "  /etc/cron.d/vpn-*:" && cat /etc/cron.d/vpn-* 2>/dev/null | sed 's/^/    /'

# ── 8. Other services ───────────────────────────────────────
H "8. RELATED SERVICES"
for svc in openvpn@server vpn-monitor vpn-agent-api vpn-fileserver nginx; do
    KV "$svc:" "$(systemctl is-active "$svc" 2>/dev/null)"
done

# ── 9. Agent API live status ────────────────────────────────
H "9. AGENT API SNAPSHOT (port 8766)"
TMP=$(mktemp)
if curl -s --max-time 3 http://127.0.0.1:8766/status > "$TMP" 2>/dev/null && [[ -s "$TMP" ]]; then
    python3 - "$TMP" << 'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    for k in ("total","online","ghost","offline","never_connected","total_registered","lastUpdated"):
        if k in d: print(f"  {k:25s} {d[k]}")
except Exception as e:
    print(f"  parse error: {e}")
PY
else
    echo "  Agent API not reachable on 127.0.0.1:8766"
fi
rm -f "$TMP"

# ── 10. Recent failures in log ──────────────────────────────
H "10. RECENT FAILURE LINES (last 30 matching)"
echo "  /var/log/openvpn.log:"
grep -iE 'max-clients|too many|auth.*fail|tls.*error|reject|Connection reset by peer|Auth Username|exiting due to|fatal' \
     /var/log/openvpn.log 2>/dev/null | tail -30 | sed 's/^/    /'

# ── 11. Reconnect rate (last 60 min) ────────────────────────
H "11. RECONNECT RATE (last 60 min, per minute)"
echo "  TLS handshakes initiated:"
SINCE=$(date -d '60 minutes ago' '+%Y-%m-%d %H:%M' 2>/dev/null)
awk -v s="$SINCE" '$0 >= s' /var/log/openvpn.log 2>/dev/null \
  | awk '/TLS: Initial packet from/{print substr($1,1,16)}' \
  | sort | uniq -c | tail -15 | sed 's/^/    /'

# ── Done ────────────────────────────────────────────────────
H "DONE"
echo "  Snapshot saved to:   $OUT"
echo "  Send this entire output to support for review."
echo "  No changes were made to the system."
