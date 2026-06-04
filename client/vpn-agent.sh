#!/bin/bash
# ============================================================
#  VPN Client Agent v2.1
#
#  Fixes vs v2.0:
#   1. Heredoc uses single-quoted terminator ('RUNEOF') so all
#      ${VAR} references inside the runner expand at RUN time,
#      not at INSTALL time. v2.0 silently baked the installer
#      shell's $USERNAME / $HOSTNAME into every client, which
#      collapsed all heartbeats into a single overwriting key
#      and made real clients appear as "ghost" on the dashboard.
#   2. Agent now reads the heartbeat HTTP response. If the
#      server returns {"action":"reconnect"} the agent restarts
#      the OpenVPN client service. This makes the dashboard's
#      Disconnect button actually trigger a reconnect, even with
#      keepalive 10 86400 on the client config.
#   3. Detects the OpenVPN client service name automatically
#      (openvpn-client@client / openvpn@client / openvpn).
#
#  Deploy on client:
#    wget -qO /tmp/agent.sh http://SERVER:8080/vpn-agent.sh
#    sudo bash /tmp/agent.sh
# ============================================================

SERVER_IP="YOUR_SERVER_IP"
SERVER_VPN_IP="172.16.0.1"
AGENT_PORT="8766"
INTERVAL=25

install_agent() {
    echo "Installing VPN Client Agent v2.1..."

    # Single-quoted RUNEOF — nothing in the body is expanded by the
    # installer. Template values (SERVER_IP, INTERVAL, …) are
    # substituted by sed after the file is written.
    cat > /usr/local/bin/vpn-agent-runner.sh << 'RUNEOF'
#!/bin/bash
# vpn-agent-runner — written by vpn-agent.sh
SERVER_PUBLIC_IP="__SERVER_IP__"
SERVER_VPN_IP="__SERVER_VPN_IP__"
AGENT_PORT="__AGENT_PORT__"
INTERVAL=__INTERVAL__

# Detect which OpenVPN client unit is actually active on this
# machine. Probes by `is-active` (the only reliable check —
# `list-unit-files` returns 0 even for non-matching patterns,
# which used to pick the wrong unit).
detect_vpn_unit() {
    local u name cfg
    # 1. Try the canonical names first
    for u in "openvpn-client@client" \
             "openvpn@client" \
             "openvpn"; do
        if systemctl is-active --quiet "${u}.service" 2>/dev/null; then
            echo "$u"
            return 0
        fi
    done
    # 2. Try every .conf in /etc/openvpn/client/ as openvpn-client@<name>
    for cfg in /etc/openvpn/client/*.conf; do
        [[ -e "$cfg" ]] || continue
        name=$(basename "$cfg" .conf)
        u="openvpn-client@${name}"
        if systemctl is-active --quiet "${u}.service" 2>/dev/null; then
            echo "$u"
            return 0
        fi
    done
    # 3. Try every .conf in /etc/openvpn/ as openvpn@<name>
    for cfg in /etc/openvpn/*.conf; do
        [[ -e "$cfg" ]] || continue
        name=$(basename "$cfg" .conf)
        u="openvpn@${name}"
        if systemctl is-active --quiet "${u}.service" 2>/dev/null; then
            echo "$u"
            return 0
        fi
    done
    # 4. Last resort — assume the modern Ubuntu default
    echo "openvpn-client@client"
}
VPN_UNIT=$(detect_vpn_unit)
logger -t vpn-agent "Agent started — detected VPN unit: ${VPN_UNIT}.service"

get_agent_url() {
    if ip addr show tun0 &>/dev/null; then
        echo "http://${SERVER_VPN_IP}:${AGENT_PORT}/heartbeat"
    else
        echo "http://${SERVER_PUBLIC_IP}:${AGENT_PORT}/heartbeat"
    fi
}

handle_action() {
    local resp="$1"

    # On-demand speedtest: dashboard clicked "Test Speed".
    # Create a flag file so the NEXT heartbeat (within ~25s) runs the
    # 512KB download and reports the result. No bandwidth wasted on
    # heartbeats where nobody asked for a test.
    if echo "$resp" | grep -q '"action"[[:space:]]*:[[:space:]]*"speedtest"'; then
        mkdir -p /var/lib/vpn-agent
        touch /var/lib/vpn-agent/pending_speed.flag
        logger -t vpn-agent "Speedtest requested — will run on next heartbeat"
        return 0
    fi

    # Reconnect: stop OpenVPN for hold_sec, then start.
    echo "$resp" | grep -q '"action"[[:space:]]*:[[:space:]]*"reconnect"' || return 0

    local hold
    hold=$(echo "$resp" | grep -oE '"hold_sec"[[:space:]]*:[[:space:]]*[0-9]+' \
                        | grep -oE '[0-9]+' | head -1)
    [[ -z "$hold" ]] && hold=15
    [[ "$hold" -lt 1   ]] && hold=1
    [[ "$hold" -gt 120 ]] && hold=120

    logger -t vpn-agent "Reconnect received — stopping ${VPN_UNIT}.service for ${hold}s"
    systemctl stop "$VPN_UNIT" 2>/dev/null || true

    # Verify tun0 actually went down. If not, we picked the wrong unit
    # earlier — bring tun0 down manually so the disconnect is observable.
    local i
    for i in 1 2 3 4 5; do
        ip addr show tun0 &>/dev/null || break
        sleep 1
    done
    if ip addr show tun0 &>/dev/null; then
        logger -t vpn-agent "WARNING: tun0 still up after stopping ${VPN_UNIT} — forcing link down"
        ip link set tun0 down 2>/dev/null || true
        # And kill any leftover openvpn process so the hold is real
        pkill -TERM -x openvpn 2>/dev/null || true
    fi

    sleep "$hold"

    systemctl start "$VPN_UNIT" 2>/dev/null || true
    # Give OpenVPN up to 10s to bring tun0 back; if it doesn't, try
    # the other common units as a fallback.
    for i in 1 2 3 4 5 6 7 8 9 10; do
        ip addr show tun0 &>/dev/null && break
        sleep 1
    done
    if ! ip addr show tun0 &>/dev/null; then
        logger -t vpn-agent "WARNING: tun0 didn't come back via ${VPN_UNIT}; trying fallbacks"
        systemctl start openvpn-client@client.service 2>/dev/null || true
        systemctl start openvpn@client.service        2>/dev/null || true
        systemctl start openvpn.service               2>/dev/null || true
    fi
    logger -t vpn-agent "Restarted ${VPN_UNIT}.service after ${hold}s hold"
}

while true; do
    if ! ip addr show tun0 &>/dev/null; then
        sleep 10
        continue
    fi

    VPN_IP=$(ip addr show tun0 | awk '/inet /{print $2}' | cut -d/ -f1)
    USERNAME=$(head -1 /etc/openvpn/client/auth.txt 2>/dev/null | tr -d '[:space:]')
    [[ -z "$USERNAME" ]] && USERNAME="unknown"
    HOSTNAME=$(hostname)
    AGENT_URL=$(get_agent_url)

    # Ping the server's VPN-side IP through the tunnel
    PING_OUT=$(ping -c 2 -W 3 "${SERVER_VPN_IP}" 2>/dev/null)
    PING_MS=$(echo "$PING_OUT" | awk -F'/' '/rtt|round-trip/{print $5}' | cut -d. -f1)
    if [[ -n "$PING_MS" ]]; then
        REACHABLE="true"
    else
        REACHABLE="false"
        PING_MS=0
    fi

    # RX/TX rate (2s sample)
    RX1=$(cat /sys/class/net/tun0/statistics/rx_bytes 2>/dev/null || echo 0)
    TX1=$(cat /sys/class/net/tun0/statistics/tx_bytes 2>/dev/null || echo 0)
    sleep 2
    RX2=$(cat /sys/class/net/tun0/statistics/rx_bytes 2>/dev/null || echo 0)
    TX2=$(cat /sys/class/net/tun0/statistics/tx_bytes 2>/dev/null || echo 0)
    RX_RATE=$(( (RX2 - RX1) / 2 ))
    TX_RATE=$(( (TX2 - TX1) / 2 ))
    RX_TOTAL=$RX2
    TX_TOTAL=$TX2

    # Download speed test — ON DEMAND ONLY.
    # The agent does NOT run a speedtest every heartbeat (that would
    # burn ~1.7 GB/client/day on a 25s interval). Instead it watches
    # for /var/lib/vpn-agent/pending_speed.flag, which handle_action
    # creates when the dashboard's "Test Speed" button is clicked.
    # Result goes into THIS heartbeat, then the flag is cleared.
    DL_SPEED_KBPS=0
    SPEED_FLAG=/var/lib/vpn-agent/pending_speed.flag
    if [[ -f "$SPEED_FLAG" ]] && command -v curl &>/dev/null; then
        START=$(date +%s%3N)
        BYTES=$(curl -s -m 6 -o /dev/null -w "%{size_download}" \
            "http://${SERVER_VPN_IP}:${AGENT_PORT}/speedtest" 2>/dev/null || echo 0)
        END=$(date +%s%3N)
        ELAPSED_MS=$(( END - START ))
        if [[ "$ELAPSED_MS" -gt 100 && "$BYTES" -gt 0 ]]; then
            DL_SPEED_KBPS=$(( (BYTES * 8) / ELAPSED_MS ))
        fi
        rm -f "$SPEED_FLAG"
        logger -t vpn-agent "Speedtest ran on demand: ${DL_SPEED_KBPS} kbps"
    fi

    CPU_PCT=$(top -bn1 2>/dev/null | awk '/Cpu\(s\)/{print int($2)}' | head -1)
    [[ -z "$CPU_PCT" ]] && CPU_PCT=0
    MEM_PCT=$(free 2>/dev/null | awk '/Mem:/{printf "%.0f", $3/$2*100}')
    [[ -z "$MEM_PCT" ]] && MEM_PCT=0
    UPTIME_SEC=$(awk '{print int($1)}' /proc/uptime 2>/dev/null || echo 0)
    TS_MS=$(date +%s)000

    PAYLOAD=$(printf '{"username":"%s","hostname":"%s","vpn_ip":"%s","reachable":%s,"ping_ms":%s,"dl_speed_kbps":%s,"rx_rate_bps":%s,"tx_rate_bps":%s,"rx_total":%s,"tx_total":%s,"cpu_pct":%s,"mem_pct":%s,"uptime_sec":%s,"timestamp":%s}' \
        "$USERNAME" "$HOSTNAME" "$VPN_IP" "$REACHABLE" "$PING_MS" \
        "$DL_SPEED_KBPS" "$RX_RATE" "$TX_RATE" "$RX_TOTAL" "$TX_TOTAL" \
        "$CPU_PCT" "$MEM_PCT" "$UPTIME_SEC" "$TS_MS")

    RESP=$(curl -s -m 8 -X POST "${AGENT_URL}" \
        -H "Content-Type: application/json" \
        -d "${PAYLOAD}" 2>/dev/null || echo "")

    handle_action "$RESP"

    sleep $(( INTERVAL - 3 ))
done
RUNEOF

    # Substitute install-time constants
    sed -i \
        -e "s|__SERVER_IP__|${SERVER_IP}|g" \
        -e "s|__SERVER_VPN_IP__|${SERVER_VPN_IP}|g" \
        -e "s|__AGENT_PORT__|${AGENT_PORT}|g" \
        -e "s|__INTERVAL__|${INTERVAL}|g" \
        /usr/local/bin/vpn-agent-runner.sh

    chmod +x /usr/local/bin/vpn-agent-runner.sh

    cat > /etc/systemd/system/vpn-agent.service << 'SVCEOF'
[Unit]
Description=VPN Client Agent
After=network.target

[Service]
ExecStart=/usr/local/bin/vpn-agent-runner.sh
Restart=always
RestartSec=5
User=root
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
SVCEOF

    # ── Auto-recovery override for OpenVPN client units ──────
    # Ubuntu's default openvpn-client@.service has
    # StartLimitBurst=5/StartLimitIntervalSec=10s. After enough
    # consecutive failures (laptop suspended, network down,
    # server reboot) systemd permanently STOPS retrying. That
    # leaves clients stuck offline even when conditions return.
    # The drop-in below disables the burst limit and forces
    # unconditional restart, so any failure mode self-recovers.
    install_openvpn_override() {
        local unit="$1"
        local dir="/etc/systemd/system/${unit}.service.d"
        mkdir -p "$dir"
        cat > "$dir/auto-retry.conf" << 'OVREOF'
[Unit]
StartLimitIntervalSec=0
StartLimitBurst=0

[Service]
Restart=always
RestartSec=10
OVREOF
    }
    install_openvpn_override "openvpn-client@client"
    install_openvpn_override "openvpn@client"

    systemctl daemon-reload
    systemctl enable vpn-agent
    systemctl restart vpn-agent
    sleep 3

    if systemctl is-active --quiet vpn-agent; then
        echo ""
        echo "  VPN Agent v2.1 installed and running"
        echo "  Heartbeat target : ${SERVER_VPN_IP}:${AGENT_PORT} (via VPN tunnel)"
        echo ""
        echo "  Status : systemctl status vpn-agent"
        echo "  Logs   : journalctl -u vpn-agent -f"
    else
        echo "Agent failed to start. Recent logs:"
        journalctl -u vpn-agent --no-pager -n 20
        exit 1
    fi
}

[[ $EUID -ne 0 ]] && { echo "Run as root: sudo bash $0"; exit 1; }
install_agent
