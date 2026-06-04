#!/usr/bin/env python3
"""
VPN Agent API v2.1

Fixes vs v2.0:
  1. Heartbeat state persisted to /var/lib/vpn-agent/state.json
     - Loaded on startup so a service / server restart does not
       wipe the dashboard. Entries older than 5 minutes are
       dropped on load (treated as stale).
     - Saved every 30 s by a background thread and immediately
       when a /disconnect is enqueued.
  2. Per-user pending-actions queue.
     POST /disconnect/<user> now (a) enqueues a "reconnect"
     action for that user, then (b) kills the OpenVPN session
     via the management socket as a backup. The next heartbeat
     from that user returns {"ok": true, "action": "reconnect"}
     and the agent restarts its OpenVPN client service. The
     action is then cleared. This works around the client-side
     keepalive 10 86400 that otherwise leaves clients waiting
     24 h before retrying.
  3. truly_online still = heartbeat received within 60 s. Ping
     remains informational.
"""
import json, time, threading, subprocess, os, signal, sys, socket
from http.server  import HTTPServer, BaseHTTPRequestHandler
from socketserver import ThreadingMixIn
from datetime     import datetime

PORT             = 8766
MGMT_SOCKET      = "/var/run/openvpn/server.sock"
STATUS_FILE      = "/var/log/openvpn-status.log"
USERS_DB         = "/etc/openvpn/auth/users.db"     # source of truth for registered users
ONLINE_THRESHOLD = 60                                # seconds
LOG_FILE         = "/var/log/vpn-agent-api.log"
STATE_DIR        = "/var/lib/vpn-agent"
STATE_FILE       = os.path.join(STATE_DIR, "state.json")
STATE_MAX_AGE    = 300                               # drop entries older than this on load
SAVE_INTERVAL    = 30                                # seconds between background saves
ACTION_TTL       = 300                               # pending actions expire after this

# How long the client agent holds the OpenVPN tunnel DOWN during a
# dashboard-triggered disconnect. Long enough that operators can
# verify the disconnect with a ping from another machine, short
# enough that real users aren't disrupted.
DISCONNECT_HOLD_SEC = 15

_clients         = {}                                # username -> heartbeat data
_pending_actions = {}                                # username -> {"action", "issued_at", "hold_sec"}
_lock            = threading.RLock()

SPEEDTEST_DATA = bytes(range(256)) * 2048            # 512 KB

# ── Logging ──────────────────────────────────────────────────
def log(msg):
    ts   = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    line = f"[{ts}] {msg}"
    print(line, flush=True)
    try:
        with open(LOG_FILE, "a") as f:
            f.write(line + "\n")
    except Exception:
        pass

# ── Persistence ──────────────────────────────────────────────
def save_state():
    """Atomic write of in-memory state to disk."""
    try:
        os.makedirs(STATE_DIR, exist_ok=True)
        with _lock:
            snap = {
                "clients":  dict(_clients),
                "pending":  dict(_pending_actions),
                "saved_at": time.time(),
            }
        tmp = STATE_FILE + ".tmp"
        with open(tmp, "w") as f:
            json.dump(snap, f)
        os.replace(tmp, STATE_FILE)
    except Exception as e:
        log(f"[STATE] save failed: {e}")

def load_state():
    """Load state on startup, dropping anything too old to be meaningful."""
    if not os.path.exists(STATE_FILE):
        log("[STATE] no prior state file — starting fresh")
        return
    try:
        with open(STATE_FILE) as f:
            snap = json.load(f)
    except Exception as e:
        log(f"[STATE] load failed: {e}")
        return

    now    = time.time()
    cutoff = now - STATE_MAX_AGE

    raw_clients = snap.get("clients", {})
    kept = {u: d for u, d in raw_clients.items()
            if d.get("timestamp_sec", 0) >= cutoff}

    raw_pending = snap.get("pending", {})
    kept_pending = {u: a for u, a in raw_pending.items()
                    if a.get("issued_at", 0) >= now - ACTION_TTL}

    with _lock:
        _clients.update(kept)
        _pending_actions.update(kept_pending)

    log(f"[STATE] loaded {len(kept)} clients "
        f"(dropped {len(raw_clients)-len(kept)} stale) + "
        f"{len(kept_pending)} pending actions")

def state_saver():
    while True:
        time.sleep(SAVE_INTERVAL)
        save_state()

# ── Registered users (source of truth: users.db) ─────────────
def get_registered_users():
    """
    Read /etc/openvpn/auth/users.db and return the set of
    registered usernames. Each line is 'username:passwordhash'.
    Adding or deleting a user via vpn-manager-v4-FINAL.sh edits
    this file, so the dashboard picks up changes automatically
    on the next /status call — no notification needed.
    """
    users = set()
    if not os.path.exists(USERS_DB):
        return users
    try:
        with open(USERS_DB) as f:
            for line in f:
                u = line.split(":", 1)[0].strip()
                if u and not u.startswith("#"):
                    users.add(u)
    except Exception as e:
        log(f"[USERS] read failed: {e}")
    return users

# ── OpenVPN status helpers ───────────────────────────────────
def get_openvpn_active():
    """Return set of usernames that OpenVPN considers connected."""
    active = set()
    if not os.path.exists(STATUS_FILE):
        return active
    try:
        with open(STATUS_FILE) as f:
            lines = f.read().splitlines()
    except Exception:
        return active

    for line in lines:
        if line and not line.startswith(("Common Name", "ROUTING TABLE",
                                         "Updated", "OpenVPN", "GLOBAL")):
            parts = line.split(",")
            if len(parts) >= 4 and ":" in parts[1]:
                active.add(parts[0])
        if line.startswith("CLIENT_LIST,") and "Common Name" not in line:
            parts = line.split(",")
            if len(parts) >= 8:
                active.add(parts[1])
    return active

# ── Force disconnect ─────────────────────────────────────────
def force_disconnect(username, hold_sec=DISCONNECT_HOLD_SEC):
    """
    Strategy:
      • If the user has a fresh heartbeat (live agent), only
        enqueue a 'reconnect' action with a hold time. The
        agent stops the OpenVPN client, sleeps hold_sec, then
        starts it — one clean cycle, observable from outside
        because the tunnel is actually down for hold_sec.
      • If there is no fresh heartbeat (true ghost session),
        kill the server-side OpenVPN session via the management
        socket so the stale entry clears immediately. The
        action stays queued in case the agent ever comes back.
    """
    now = time.time()
    try:
        hold_sec = max(1, int(hold_sec))
    except (TypeError, ValueError):
        hold_sec = DISCONNECT_HOLD_SEC
    log(f"[DISCONNECT] requested for: {username} (hold {hold_sec}s)")

    with _lock:
        _pending_actions[username] = {
            "action":    "reconnect",
            "issued_at": now,
            "hold_sec":  hold_sec,
        }
        client = _clients.get(username)
    save_state()

    has_live_agent = (
        client is not None and
        (now - client.get("timestamp_sec", 0)) < ONLINE_THRESHOLD
    )

    if has_live_agent:
        log(f"[DISCONNECT] {username}: live agent — action queued only "
            f"(no kill; avoids double-cycle)")
        return True, (
            f"Reconnect queued for {username}. The agent will hold the "
            f"tunnel down for {hold_sec}s on the next heartbeat "
            f"(within ~{ONLINE_THRESHOLD}s)."
        )

    # No live agent — kill the OpenVPN session to clear the ghost.
    socket_msg = "management socket not present"
    if os.path.exists(MGMT_SOCKET):
        try:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.settimeout(5)
            s.connect(MGMT_SOCKET)
            s.recv(256)                              # banner
            s.sendall(f"kill {username}\n".encode())
            socket_msg = s.recv(256).decode().strip()
            s.close()
            log(f"[DISCONNECT] kill {username} → {socket_msg}")
        except Exception as e:
            socket_msg = f"socket error: {e}"
            log(f"[DISCONNECT] {socket_msg}")

    return True, (
        f"No live agent for {username}; cleared OpenVPN session "
        f"({socket_msg}). Action will fire if the agent reconnects."
    )

# ── Queue a one-shot speedtest for a specific user ────────────
def force_speedtest(username):
    """
    Enqueue a 'speedtest' action. The agent stays idle on speed
    measurements normally (bandwidth-free); this tells it to run
    a single 512KB download next time it heartbeats, and report
    the result back on the heartbeat after that.
    """
    now = time.time()
    log(f"[SPEEDTEST] requested for: {username}")
    with _lock:
        _pending_actions[username] = {
            "action":    "speedtest",
            "issued_at": now,
        }
        client = _clients.get(username)
    save_state()

    has_live_agent = (
        client is not None and
        (now - client.get("timestamp_sec", 0)) < ONLINE_THRESHOLD
    )
    if not has_live_agent:
        return False, f"No live agent for {username} — cannot run speedtest"
    return True, (f"Speedtest queued for {username}. Result will appear "
                  f"within ~{ONLINE_THRESHOLD*2}s.")

# ── Build status snapshot for dashboard ──────────────────────
def build_status():
    now         = time.time()
    openvpn_on  = get_openvpn_active()
    registered  = get_registered_users()

    with _lock:
        clients_snap = dict(_clients)
        pending_snap = dict(_pending_actions)

    result            = []
    online = ghost    = offline = never = 0
    seen              = set()

    for username, data in clients_snap.items():
        seen.add(username)
        last_seen = data.get("timestamp_sec", 0)
        age_sec   = now - last_seen
        is_online = age_sec < ONLINE_THRESHOLD
        is_ghost  = (not is_online) and (username in openvpn_on)

        if is_online:
            status = "online"; online  += 1
        elif is_ghost:
            status = "ghost";  ghost   += 1
        else:
            status = "offline"; offline += 1

        online_since_ts  = data.get("online_since_ts",  0)
        online_since_fmt = data.get("online_since_fmt", "")
        online_age_sec   = int(now - online_since_ts) if online_since_ts > 0 else 0

        result.append({
            "username":          username,
            "hostname":          data.get("hostname", ""),
            "vpn_ip":            data.get("vpn_ip", ""),
            "status":            status,
            "is_online":         is_online,
            "is_ghost":          is_ghost,
            "ping_ms":           data.get("ping_ms", 0),
            "ping_ok":           data.get("reachable", False),
            "last_seen":         data.get("last_seen_fmt", "never"),
            "last_seen_ts":      int(last_seen * 1000),
            "age_sec":           int(age_sec),
            "online_since":      online_since_fmt,
            "online_since_ts":   int(online_since_ts * 1000) if online_since_ts else 0,
            "online_age_sec":    online_age_sec,
            "dl_speed_kbps":     data.get("last_dl_speed_kbps", 0),
            "dl_speed_at":       data.get("last_dl_speed_fmt",  ""),
            "dl_speed_age_sec":  int(now - data.get("last_dl_speed_at", 0))
                                 if data.get("last_dl_speed_at") else 0,
            "rx_rate_bps":       data.get("rx_rate_bps", 0),
            "tx_rate_bps":       data.get("tx_rate_bps", 0),
            "rx_total":          data.get("rx_total", 0),
            "tx_total":          data.get("tx_total", 0),
            "cpu_pct":           data.get("cpu_pct", 0),
            "mem_pct":           data.get("mem_pct", 0),
            "uptime_sec":        data.get("uptime_sec", 0),
            "in_openvpn":        username in openvpn_on,
            "pending":           pending_snap.get(username, {}).get("action", ""),
        })

    for username in openvpn_on:
        if username and username not in seen and username != "UNDEF":
            seen.add(username)
            ghost += 1
            result.append({
                "username":   username,
                "hostname":   "",
                "vpn_ip":     "",
                "status":     "ghost",
                "is_online":  False,
                "is_ghost":   True,
                "ping_ms":    0,
                "ping_ok":    False,
                "last_seen":  "no agent",
                "last_seen_ts": 0,
                "age_sec":    9999,
                "dl_speed_kbps": 0,
                "rx_rate_bps": 0, "tx_rate_bps": 0,
                "rx_total":   0,  "tx_total":   0,
                "cpu_pct":    0,  "mem_pct":    0,
                "uptime_sec": 0,
                "in_openvpn": True,
                "pending":    pending_snap.get(username, {}).get("action", ""),
            })

    # Registered users that have neither heartbeat nor an OpenVPN session.
    # "Created but never connected" or "currently offline, agent not running".
    for username in registered:
        if username in seen:
            continue
        never += 1
        result.append({
            "username":   username,
            "hostname":   "",
            "vpn_ip":     "",
            "status":     "never_connected",
            "is_online":  False,
            "is_ghost":   False,
            "ping_ms":    0,
            "ping_ok":    False,
            "last_seen":  "never",
            "last_seen_ts": 0,
            "age_sec":    0,
            "dl_speed_kbps": 0,
            "rx_rate_bps": 0, "tx_rate_bps": 0,
            "rx_total":   0,  "tx_total":   0,
            "cpu_pct":    0,  "mem_pct":    0,
            "uptime_sec": 0,
            "in_openvpn": False,
            "pending":    pending_snap.get(username, {}).get("action", ""),
        })

    order = {"online": 0, "ghost": 1, "offline": 2, "never_connected": 3}
    result.sort(key=lambda x: (order.get(x["status"], 4), x["username"]))

    return {
        "clients":          result,
        "total":            len(result),
        "online":           online,
        "ghost":            ghost,
        "offline":          offline,
        "never_connected":  never,
        "total_registered": len(registered),
        "lastUpdated":      datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
    }

# ── HTTP handler ─────────────────────────────────────────────
class Handler(BaseHTTPRequestHandler):
    timeout = 10
    def log_message(self, *a): pass

    def do_OPTIONS(self):
        self.send_response(204)
        self.send_header("Access-Control-Allow-Origin",  "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type")
        self.end_headers()

    def do_POST(self):
        path = self.path.rstrip("/")
        cors = {"Access-Control-Allow-Origin": "*",
                "Content-Type": "application/json", "Connection": "close"}

        if path == "/heartbeat":
            try:
                length   = int(self.headers.get("Content-Length", 0))
                body     = self.rfile.read(length)
                data     = json.loads(body.decode())
                username = str(data.get("username", "")).strip()
                if not username or username in ("unknown", ""):
                    self._send(400, cors, b'{"error":"no username"}')
                    return

                now_ts          = time.time()
                now_fmt         = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
                data["timestamp_sec"] = now_ts
                data["last_seen_fmt"] = now_fmt

                # Carry forward "online since" and "last speedtest"
                # from the previous heartbeat so they persist across
                # multiple heartbeats and don't reset every cycle.
                with _lock:
                    prev      = _clients.get(username, {})
                    prev_ts   = prev.get("timestamp_sec", 0)
                    was_online = (prev_ts > 0
                                  and (now_ts - prev_ts) < ONLINE_THRESHOLD)

                    if not was_online:
                        # Transition: offline → online (or first ever heartbeat)
                        data["online_since_ts"]  = now_ts
                        data["online_since_fmt"] = now_fmt
                    else:
                        data["online_since_ts"]  = prev.get("online_since_ts",  now_ts)
                        data["online_since_fmt"] = prev.get("online_since_fmt", now_fmt)

                    # Speedtest: if the agent reported a non-zero dl_speed
                    # in this heartbeat, treat it as a fresh test result.
                    # Otherwise carry forward the last known result so the
                    # dashboard keeps showing it until a newer test runs.
                    incoming_dl = int(data.get("dl_speed_kbps", 0) or 0)
                    if incoming_dl > 0:
                        data["last_dl_speed_kbps"] = incoming_dl
                        data["last_dl_speed_at"]   = now_ts
                        data["last_dl_speed_fmt"]  = now_fmt
                    else:
                        data["last_dl_speed_kbps"] = prev.get("last_dl_speed_kbps", 0)
                        data["last_dl_speed_at"]   = prev.get("last_dl_speed_at",   0)
                        data["last_dl_speed_fmt"]  = prev.get("last_dl_speed_fmt",  "")

                    _clients[username] = data
                    action = _pending_actions.pop(username, None)

                resp = {"ok": True}
                if action:
                    resp["action"] = action["action"]
                    if action["action"] == "reconnect":
                        resp["hold_sec"] = int(action.get("hold_sec", DISCONNECT_HOLD_SEC))
                        log(f"[ACTION] dispatched reconnect → {username} "
                            f"(hold {resp['hold_sec']}s)")
                    elif action["action"] == "speedtest":
                        log(f"[ACTION] dispatched speedtest → {username}")
                    else:
                        log(f"[ACTION] dispatched {action['action']} → {username}")
                    save_state()    # persist removal of the action

                self._send(200, cors, json.dumps(resp).encode())
            except Exception as e:
                self._send(400, cors, json.dumps({"error": str(e)}).encode())
            return

        if path.startswith("/speedtest/"):
            username = self.path.split("/speedtest/", 1)[-1] \
                                .rstrip("/").split("?")[0].strip()
            if not username:
                self._send(400, cors, b'{"error":"username required"}')
                return
            ok, msg = force_speedtest(username)
            self._send(200, cors, json.dumps(
                {"ok": ok, "username": username, "message": msg}).encode())
            return

        if path.startswith("/disconnect/"):
            # Path may carry an optional ?hold=N override.
            raw = self.path.split("/disconnect/", 1)[-1]
            username, _, qs = raw.partition("?")
            username = username.rstrip("/").strip()
            if not username:
                self._send(400, cors, b'{"error":"username required"}')
                return
            hold = DISCONNECT_HOLD_SEC
            if qs:
                for kv in qs.split("&"):
                    k, _, v = kv.partition("=")
                    if k == "hold" and v.isdigit():
                        hold = int(v)
            ok, msg = force_disconnect(username, hold_sec=hold)
            self._send(200, cors, json.dumps(
                {"ok": ok, "username": username, "hold_sec": hold,
                 "message": msg}).encode())
            return

        self._send(404, cors, b'{"error":"not found"}')

    def do_GET(self):
        path = self.path.rstrip("/").split("?")[0]
        cors = {"Access-Control-Allow-Origin": "*",
                "Content-Type": "application/json", "Connection": "close"}

        if path in ("", "/status", "/clients"):
            self._send(200, cors, json.dumps(build_status(),
                                             ensure_ascii=False).encode())
        elif path.startswith("/client/"):
            username = path.split("/client/", 1)[-1]
            with _lock:
                data = _clients.get(username)
            if data:
                self._send(200, cors, json.dumps(data).encode())
            else:
                self._send(404, cors, b'{"error":"not found"}')
        elif path == "/speedtest":
            self.send_response(200)
            self.send_header("Content-Type",   "application/octet-stream")
            self.send_header("Content-Length", len(SPEEDTEST_DATA))
            self.send_header("Connection",     "close")
            self.end_headers()
            self.wfile.write(SPEEDTEST_DATA)
        elif path == "/ping":
            self._send(200, cors, b'{"ok":true}')
        else:
            self._send(404, cors, b'{"error":"not found"}')

    def _send(self, code, headers, body):
        try:
            self.send_response(code)
            for k, v in headers.items():
                self.send_header(k, v)
            self.send_header("Content-Length", len(body))
            self.end_headers()
            self.wfile.write(body)
            self.wfile.flush()
        except Exception:
            pass

class Server(ThreadingMixIn, HTTPServer):
    daemon_threads      = True
    allow_reuse_address = True
    request_queue_size  = 100

def main():
    log("=" * 50)
    log(f"  VPN Agent API v2.1 — port {PORT}")
    log(f"  Online threshold : {ONLINE_THRESHOLD}s heartbeat")
    log(f"  State file       : {STATE_FILE}")
    log(f"  State max age    : {STATE_MAX_AGE}s on load")
    log("=" * 50)

    load_state()
    threading.Thread(target=state_saver, daemon=True).start()

    server = Server(("0.0.0.0", PORT), Handler)
    def stop(_sig, _frm):
        log("[SHUTDOWN] saving state and exiting")
        save_state()
        threading.Thread(target=server.shutdown, daemon=True).start()
        sys.exit(0)
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT,  stop)

    try:
        server.serve_forever()
    except Exception as e:
        log(f"[FATAL] {e}")
        save_state()
        sys.exit(1)

if __name__ == "__main__":
    main()
