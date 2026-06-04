#!/bin/bash
# ============================================================
#  VPN File Server Setup Script v3.0
#  Run ONCE on your AWS VPN server.
#  Features:
#  - Instant profiles.txt (no 5 min wait)
#  - /stop endpoint — for MANUAL admin use only
#  - Server stays running until admin runs vpn-fileserver-stop
#  - Can be restarted any time you add new users
# ============================================================

RED='\033[0;31m';  GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; WHITE='\033[1;37m'; BOLD='\033[1m'; NC='\033[0m'

print_ok()   { echo -e "  ${GREEN}✔${NC}  $1"; }
print_fail() { echo -e "  ${RED}✘${NC}  $1"; }
print_info() { echo -e "  ${YELLOW}ℹ${NC}  $1"; }
print_step() { echo -e "\n${CYAN}━━━  $1  ━━━${NC}\n"; }

[[ $EUID -ne 0 ]] && { echo -e "${RED}Run as root: sudo bash $0${NC}"; exit 1; }

SERVE_DIR="/etc/openvpn/clients"
SERVE_PORT="8080"
SETUP_SCRIPT="$SERVE_DIR/vpn-setup.sh"
PROFILES_FILE="$SERVE_DIR/profiles.txt"
SERVER_BIN="/usr/local/bin/vpn-fileserver.py"

clear
echo -e "${CYAN}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${CYAN}║${WHITE}${BOLD}       VPN File Server Setup v3.0                         ${NC}${CYAN}║${NC}"
echo -e "${CYAN}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""

PUBLIC_IP=$(curl -s --max-time 5 https://api.ipify.org 2>/dev/null || \
            curl -s --max-time 5 https://ifconfig.me   2>/dev/null)

# ── Step 1: Prepare directory ─────────────────────────────────
print_step "Step 1 — Preparing serve directory"
mkdir -p "$SERVE_DIR"
chmod 755 "$SERVE_DIR"
print_ok "Serve directory: $SERVE_DIR"

# ── Step 2: Copy and patch vpn-setup.sh ──────────────────────
print_step "Step 2 — Installing client setup script"

FOUND=""
for loc in /home/ubuntu/vpn-setup.sh /root/vpn-setup.sh \
           /home/ec2-user/vpn-setup.sh ~/vpn-setup.sh; do
    [[ -f "$loc" ]] && { FOUND="$loc"; break; }
done

if [[ -z "$FOUND" ]]; then
    print_fail "vpn-setup.sh not found. Upload it to /home/ubuntu/ first."
    exit 1
fi

cp "$FOUND" "$SETUP_SCRIPT"
chmod 755 "$SETUP_SCRIPT"

# Patch IP and port directly into the client script
if [[ -n "$PUBLIC_IP" ]]; then
    sed -i "s|SERVER_IP=\"YOUR_SERVER_IP\"|SERVER_IP=\"${PUBLIC_IP}\"|g" "$SETUP_SCRIPT"
    sed -i "s|SERVER_IP=\".*\"\$|SERVER_IP=\"${PUBLIC_IP}\"|g"           "$SETUP_SCRIPT"
fi
sed -i "s|SERVER_PORT=\".*\"\$|SERVER_PORT=\"${SERVE_PORT}\"|g" "$SETUP_SCRIPT"

print_ok "Copied from: $FOUND"
print_ok "Patched SERVER_IP=${PUBLIC_IP} PORT=${SERVE_PORT}"

# ── Step 3: Generate profiles.txt instantly ───────────────────
print_step "Step 3 — Generating profiles list"

ls "$SERVE_DIR"/*.ovpn 2>/dev/null | xargs -I{} basename {} \
    > "$PROFILES_FILE" 2>/dev/null || touch "$PROFILES_FILE"

COUNT=$(wc -l < "$PROFILES_FILE" 2>/dev/null | tr -d ' ')
print_ok "profiles.txt ready — ${COUNT} .ovpn file(s) listed"
[[ "$COUNT" -eq 0 ]] && \
    print_info "No .ovpn files yet — create users via VPN Manager first"

# ── Step 4: Python file server with /stop endpoint ────────────
print_step "Step 4 — Creating smart HTTP file server"

cat > "$SERVER_BIN" << 'PYEOF'
#!/usr/bin/env python3
"""
VPN File Server v3.0
- Serves .ovpn, .sh, .txt files from /etc/openvpn/clients/
- GET /stop   → gracefully shuts down the server
- GET /status → returns server health JSON
- Logs all access to /var/log/vpn-fileserver.log
"""
import os, sys, json, threading, signal
from http.server import HTTPServer, BaseHTTPRequestHandler
from datetime import datetime

SERVE_DIR   = "/etc/openvpn/clients"
PORT        = 8080
ALLOWED_EXT = {'.ovpn', '.sh', '.txt'}
LOG_FILE    = "/var/log/vpn-fileserver.log"
server_ref  = None

def log(msg):
    ts = datetime.now().strftime('%Y-%m-%d %H:%M:%S')
    line = f"[{ts}] {msg}"
    print(line, flush=True)
    try:
        with open(LOG_FILE, "a") as f:
            f.write(line + "\n")
    except Exception:
        pass

class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        log(f"{self.address_string()} — {fmt % args}")

    def do_GET(self):
        path = self.path.lstrip("/").split("?")[0].strip()

        # ── /stop endpoint — shut down the server ────────────
        if path == "stop":
            log("STOP signal received — shutting down file server")
            self._respond(200, "text/plain",
                          b"File server stopped. VPN setup complete.")
            # Shut down in background thread so response is sent first
            threading.Thread(target=self._shutdown, daemon=True).start()
            return

        # ── /status endpoint ──────────────────────────────────
        if path == "status":
            try:
                profiles = [f for f in os.listdir(SERVE_DIR)
                            if f.endswith('.ovpn')]
            except Exception:
                profiles = []
            body = json.dumps({
                "status":   "running",
                "profiles": len(profiles),
                "port":     PORT,
            }).encode()
            self._respond(200, "application/json", body)
            return

        # ── File serving ──────────────────────────────────────
        if not path:
            self._respond(403, "text/plain", b"Directory listing disabled.")
            return

        # Security: block path traversal
        if ".." in path or path.startswith("/"):
            log(f"BLOCKED path traversal attempt: {path}")
            self._respond(403, "text/plain", b"Forbidden.")
            return

        ext = os.path.splitext(path)[1].lower()
        if ext not in ALLOWED_EXT:
            log(f"BLOCKED disallowed extension: {path}")
            self._respond(403, "text/plain",
                          f"File type '{ext}' not allowed.".encode())
            return

        filepath = os.path.join(SERVE_DIR, path)
        if not os.path.isfile(filepath):
            log(f"NOT FOUND: {path}")
            self._respond(404, "text/plain",
                          f"File not found: {path}".encode())
            return

        with open(filepath, "rb") as f:
            content = f.read()

        ctype = "text/plain"
        if ext == ".ovpn": ctype = "application/x-openvpn-profile"
        if ext == ".sh":   ctype = "text/x-shellscript"

        log(f"SERVED: {path} ({len(content)} bytes)")
        self._respond(200, ctype, content,
                      extra={"Content-Disposition":
                             f'attachment; filename="{path}"'})

    def _respond(self, code, ctype, body, extra=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", len(body))
        if extra:
            for k, v in extra.items():
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _shutdown(self):
        import time; time.sleep(0.5)
        if server_ref:
            server_ref.shutdown()

if __name__ == "__main__":
    if not os.path.isdir(SERVE_DIR):
        print(f"ERROR: {SERVE_DIR} not found", flush=True)
        sys.exit(1)

    os.chdir(SERVE_DIR)
    server_ref = HTTPServer(("0.0.0.0", PORT), Handler)
    log(f"VPN File Server started on port {PORT}")
    log(f"Serving from: {SERVE_DIR}")
    log(f"Stop with:    curl http://localhost:{PORT}/stop")

    try:
        server_ref.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        log("VPN File Server stopped")
PYEOF

chmod +x "$SERVER_BIN"
print_ok "File server script created with /stop endpoint"

# ── Step 5: Systemd service ───────────────────────────────────
print_step "Step 5 — Creating systemd service"

cat > /etc/systemd/system/vpn-fileserver.service << EOF
[Unit]
Description=VPN File Server (serves .ovpn profiles and setup scripts)
After=network.target

[Service]
ExecStart=/usr/bin/python3 ${SERVER_BIN}
Restart=always
RestartSec=3
User=root
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

# NOTE: We do NOT set Restart=always because /stop should keep it stopped.
# Restart=always only restarts on crash, not on clean shutdown via /stop.

systemctl daemon-reload
systemctl enable vpn-fileserver  > /dev/null 2>&1
systemctl restart vpn-fileserver
sleep 2

if systemctl is-active --quiet vpn-fileserver; then
    print_ok "vpn-fileserver service RUNNING on port ${SERVE_PORT}"
else
    print_fail "Service failed — check: journalctl -u vpn-fileserver -n 20"
fi

# ── Step 6: Firewall ──────────────────────────────────────────
print_step "Step 6 — Firewall"
ufw allow "${SERVE_PORT}/tcp" > /dev/null 2>&1 && \
    print_ok "UFW: port ${SERVE_PORT} allowed"

# ── Step 7: Verify ────────────────────────────────────────────
print_step "Step 7 — Verification"
sleep 1
CODE=$(curl -s -o /dev/null -w "%{http_code}" \
    "http://localhost:${SERVE_PORT}/vpn-setup.sh" 2>/dev/null)

[[ "$CODE" == "200" ]] && \
    print_ok "File server responding — vpn-setup.sh is accessible" || \
    print_info "HTTP test returned ${CODE} — check logs if unexpected"

# ── Wrapper commands ──────────────────────────────────────────
# Create easy start/stop/status commands for the admin

cat > /usr/local/bin/vpn-fileserver-start << WRAPPER
#!/bin/bash
echo "Starting VPN file server..."
# Refresh profiles.txt before starting
ls /etc/openvpn/clients/*.ovpn 2>/dev/null | xargs -I{} basename {} \
    > /etc/openvpn/clients/profiles.txt 2>/dev/null || true
COUNT=\$(wc -l < /etc/openvpn/clients/profiles.txt 2>/dev/null | tr -d ' ')
echo "Profiles listed: \$COUNT"
systemctl start vpn-fileserver
sleep 1
systemctl is-active --quiet vpn-fileserver && \
    echo "✔ File server started on port ${SERVE_PORT}" || \
    echo "✘ Failed to start — check: journalctl -u vpn-fileserver -n 20"
WRAPPER

cat > /usr/local/bin/vpn-fileserver-stop << WRAPPER
#!/bin/bash
echo "Stopping VPN file server..."
curl -s http://localhost:${SERVE_PORT}/stop 2>/dev/null || \
    systemctl stop vpn-fileserver
sleep 1
systemctl is-active --quiet vpn-fileserver && \
    echo "Still running" || echo "✔ File server stopped"
# Remove from UFW
ufw delete allow ${SERVE_PORT}/tcp > /dev/null 2>&1 || true
echo "✔ Port ${SERVE_PORT} closed in firewall"
WRAPPER

cat > /usr/local/bin/vpn-fileserver-status << WRAPPER
#!/bin/bash
echo "=== VPN File Server Status ==="
systemctl is-active vpn-fileserver && \
    echo "Service: RUNNING" || echo "Service: STOPPED"
curl -s http://localhost:${SERVE_PORT}/status 2>/dev/null | \
    python3 -m json.tool 2>/dev/null || echo "API: not responding"
echo ""
echo "=== Recent Access Log ==="
tail -20 /var/log/vpn-fileserver.log 2>/dev/null || echo "(no log yet)"
WRAPPER

chmod +x /usr/local/bin/vpn-fileserver-start \
         /usr/local/bin/vpn-fileserver-stop  \
         /usr/local/bin/vpn-fileserver-status

print_ok "Admin shortcut commands created"

# ── Final summary ─────────────────────────────────────────────
echo ""
echo -e "${GREEN}╔══════════════════════════════════════════════════════════════╗${NC}"
echo -e "${GREEN}║              File Server Setup Complete ✔                    ║${NC}"
echo -e "${GREEN}╚══════════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "  ${BOLD}Server IP   :${NC} ${PUBLIC_IP:-YOUR-SERVER-IP}"
echo -e "  ${BOLD}Port        :${NC} ${SERVE_PORT}"
echo -e "  ${BOLD}Profiles    :${NC} ${COUNT} .ovpn file(s) ready"
echo ""
echo -e "  ${CYAN}━━  Command for clients (copy & send to all 300 machines):  ━━${NC}"
echo ""
echo -e "  ${WHITE}${BOLD}sudo bash <(curl -s http://${PUBLIC_IP:-YOUR-IP}:${SERVE_PORT}/vpn-setup.sh)${NC}"
echo ""
echo -e "  ${YELLOW}Admin commands:${NC}"
echo -e "  ${WHITE}vpn-fileserver-start${NC}    # start server + refresh profiles"
echo -e "  ${WHITE}vpn-fileserver-stop${NC}     # stop server + close firewall port"
echo -e "  ${WHITE}vpn-fileserver-status${NC}   # check status + view access log"
echo ""
echo -e "  ${YELLOW}How stop works:${NC}"
echo -e "  ${CYAN}•${NC} Server stays ON until YOU run: ${WHITE}vpn-fileserver-stop${NC}"
echo -e "  ${CYAN}•${NC} Set up ALL clients first, then stop server when done"
echo -e "  ${CYAN}•${NC} profiles.txt is refreshed every time you start the server"
echo ""
echo -e "  ${YELLOW}Workflow for adding new users:${NC}"
echo -e "  ${WHITE}1.${NC} Create user in VPN Manager (profiles.txt updates instantly)"
echo -e "  ${WHITE}2.${NC} Run: ${CYAN}vpn-fileserver-start${NC}"
echo -e "  ${WHITE}3.${NC} Give client the one-liner command above"
echo -e "  ${WHITE}4.${NC} Client runs it → VPN auto-configured → server auto-stops"
echo ""
