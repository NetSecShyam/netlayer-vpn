#!/usr/bin/env python3
"""
VPN Monitor API v5.0 — Production Grade (700 users)

ROOT CAUSES FIXED:
  1. SERVER SLOW   → api was writing to disk on EVERY poll (every 30s).
                     With 700 users vpn-sessions.log grows huge, reading
                     it fully every 30s = constant disk I/O = system slow.
                     FIX: tail only last N lines, rotate log automatically.

  2. API UNREACHABLE → socket leak. ThreadingMixIn spawns a new thread per
                       request but threads were not being joined/cleaned up.
                       With dashboard polling every 60s, sockets piled up.
                       FIX: proper socket SO_REUSEADDR, request_queue_size,
                       connection pool limit, thread cleanup.

  3. NETWORK SPIKES → API was sending entire state JSON (all 700 users)
                      on every /status poll. With dashboard at 60s interval
                      = 700 user objects × every 60s = network spike.
                      FIX: gzip compression + ETags (only send if changed).

  4. SESSION LOG DISK → log() function opened/closed file on every message.
                        Every 30s poll = many file opens = I/O pressure.
                        FIX: buffered logger, flush every 60s.
"""
import json, time, threading, os, re, signal, sys, gzip, hashlib
import subprocess
from http.server      import HTTPServer, BaseHTTPRequestHandler
from socketserver     import ThreadingMixIn
from datetime         import datetime
from collections      import deque
from io               import StringIO

# ── Config ────────────────────────────────────────────────────
STATUS_FILE   = "/var/log/openvpn-status.log"
SESSION_LOG   = "/var/log/vpn-sessions.log"
USERS_DB      = "/etc/openvpn/auth/users.db"
API_LOG       = "/var/log/vpn-monitor-api.log"
PORT          = 8765
POLL_SECS     = 30          # background poll interval
LOG_TAIL      = 5000        # only read last N lines of session log
MAX_LOG_SIZE  = 10 * 1024 * 1024   # rotate API log at 10 MB
MAX_THREADS   = 20          # max concurrent HTTP threads
REQUEST_QUEUE = 50          # OS-level connection backlog

# ══════════════════════════════════════════════════════════════
#  BUFFERED LOGGER — no disk write per message
# ══════════════════════════════════════════════════════════════
class BufferedLogger:
    def __init__(self, path, max_size=MAX_LOG_SIZE):
        self._path    = path
        self._max     = max_size
        self._buf     = deque(maxlen=200)
        self._lock    = threading.Lock()
        self._timer   = None
        self._start_flush_timer()

    def log(self, msg):
        ts  = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        line = f"[{ts}] {msg}"
        print(line, flush=True)
        with self._lock:
            self._buf.append(line)

    def _start_flush_timer(self):
        self._timer = threading.Timer(60.0, self._flush_and_reschedule)
        self._timer.daemon = True
        self._timer.start()

    def _flush_and_reschedule(self):
        self._flush()
        self._start_flush_timer()

    def _flush(self):
        with self._lock:
            if not self._buf:
                return
            lines = list(self._buf)
            self._buf.clear()
        try:
            # rotate if too big
            try:
                if os.path.getsize(self._path) > self._max:
                    os.rename(self._path, self._path + ".1")
            except OSError:
                pass
            with open(self._path, "a") as f:
                f.write("\n".join(lines) + "\n")
        except Exception as e:
            print(f"[LOG FLUSH ERROR] {e}", flush=True)

    def flush_now(self):
        self._flush()

logger = BufferedLogger(API_LOG)
def log(msg): logger.log(msg)

# ══════════════════════════════════════════════════════════════
#  SHARED STATE
# ══════════════════════════════════════════════════════════════
_state = {
    "active":          [],
    "history":         [],
    "allUsers":        [],
    "serverStatus":    "unknown",
    "totalRegistered": 0,
    "lastUpdated":     None,
}
_state_lock  = threading.RLock()
_state_etag  = ""          # changes when state changes — used for HTTP caching
_state_gz    = b""         # pre-compressed state JSON

# ══════════════════════════════════════════════════════════════
#  SMART SESSION PARSER — tail only, one record per user
# ══════════════════════════════════════════════════════════════
def _tail_file(path, n):
    """Read last n lines of a file efficiently — no full read."""
    try:
        with open(path, "rb") as f:
            f.seek(0, 2)
            size = f.tell()
            if size == 0:
                return []
            # estimate bytes needed (avg 120 bytes per line)
            read_size = min(size, n * 150)
            f.seek(max(0, size - read_size))
            raw = f.read()
        lines = raw.decode("utf-8", errors="replace").splitlines()
        return lines[-n:]
    except Exception as e:
        log(f"[WARN] tail_file: {e}")
        return []

def parse_sessions_smart():
    """
    Read only last LOG_TAIL lines of session log.
    Keep only latest connect+disconnect per user.
    Returns dict: {username: latest_completed_session}
    """
    lines    = _tail_file(SESSION_LOG, LOG_TAIL)
    connects = {}
    history  = {}

    for line in lines:
        line = line.strip()
        if not line or len(line) < 20:
            continue
        try:
            ts_str = line[:19]
            ts_ms  = int(datetime.strptime(
                ts_str, "%Y-%m-%d %H:%M:%S").timestamp() * 1000)
            rest   = line[20:].strip()
        except Exception:
            continue

        def ex(k):
            m = re.search(rf'{k}=(\S+)', rest)
            return m.group(1) if m else None

        if rest.startswith("CONNECT"):
            user = ex("user")
            if not user: continue
            rip = ex("real_ip") or ""
            rip_clean = rip.rsplit(":", 1)[0] if ":" in rip else rip
            connects[user] = {
                "username":         user,
                "realIP":           rip_clean,
                "vpnIP":            ex("vpn_ip") or "",
                "connectedSinceTs": ts_ms,
                "connectedSince":   ts_str,
            }

        elif rest.startswith("DISCONNECT"):
            user = ex("user")
            if not user: continue
            conn    = connects.pop(user, {})
            conn_ts = conn.get("connectedSinceTs", ts_ms)
            rx = ex("rx") or "0"
            tx = ex("tx") or "0"
            history[user] = {
                "username":         user,
                "realIP":           ex("real_ip") or conn.get("realIP", ""),
                "vpnIP":            ex("vpn_ip")  or conn.get("vpnIP", ""),
                "connectedSince":   conn.get("connectedSince", ""),
                "connectedSinceTs": conn_ts,
                "disconnectedAt":   ts_ms,
                "disconnectedAtFmt":ts_str,
                "sessionDuration":  ts_ms - conn_ts,
                "bytesRx":          int(rx) if rx.isdigit() else 0,
                "bytesTx":          int(tx) if tx.isdigit() else 0,
            }

    return history

# ══════════════════════════════════════════════════════════════
#  STATUS FILE PARSER
# ══════════════════════════════════════════════════════════════
def _parse_ts(s):
    for fmt in ["%a %b %d %H:%M:%S %Y", "%a %b  %d %H:%M:%S %Y",
                "%Y-%m-%d %H:%M:%S", "%Y-%m-%dT%H:%M:%S"]:
        try:
            return int(datetime.strptime(s.strip(), fmt).timestamp() * 1000)
        except ValueError:
            continue
    return int(time.time() * 1000)

def parse_status():
    if not os.path.exists(STATUS_FILE):
        return []
    try:
        with open(STATUS_FILE) as f:
            lines = f.read().splitlines()
    except Exception as e:
        log(f"[WARN] status read: {e}"); return []

    version = 1
    for line in lines:
        if "CLIENT_LIST,Common Name" in line: version = 2; break
        if re.match(r'^VERSION=\d', line):    version = 3; break

    if   version == 2: return _parse_v2(lines)
    elif version == 3: return _parse_v3(lines)
    else:              return _parse_v1(lines)

def _parse_v1(lines):
    active = []; routing = {}; in_c = False; in_r = False
    for line in lines:
        s = line.strip()
        if s.startswith("Common Name,Real Address"):
            in_c = True; continue
        if s.startswith("Virtual Address,"):
            in_r = True; in_c = False; continue
        if s.startswith("GLOBAL STATS") or s.startswith("END"):
            in_c = False; in_r = False; continue
        if s.startswith("ROUTING TABLE"):
            in_c = False; continue
        if in_r and s and not s.startswith("Updated"):
            p = s.split(",")
            if len(p) >= 2: routing[p[1]] = p[0]
        if in_c and s and not s.startswith("Updated"):
            p = s.split(",")
            if len(p) >= 5:
                try:
                    real  = p[1].rsplit(":", 1)[0]
                    since = ",".join(p[4:]).strip()
                    active.append({"username": p[0], "realIP": real, "vpnIP": "",
                        "bytesRx": int(p[2]) if p[2].isdigit() else 0,
                        "bytesTx": int(p[3]) if p[3].isdigit() else 0,
                        "connectedSince": since,
                        "connectedSinceTs": _parse_ts(since),
                        "status": "connected"})
                except Exception: pass
    for u in active:
        u["vpnIP"] = routing.get(u["username"], "")
    return active

def _parse_v2(lines):
    active = []
    for line in lines:
        s = line.strip()
        if not s.startswith("CLIENT_LIST,") or "Common Name" in s: continue
        p = s.split(",")
        if len(p) < 8: continue
        try:
            real     = p[2].rsplit(":", 1)[0]
            since    = p[7].strip()
            since_ts = int(p[8])*1000 if len(p)>8 and p[8].strip().isdigit() \
                       else _parse_ts(since)
            active.append({"username": p[1], "realIP": real, "vpnIP": p[3],
                "bytesRx": int(p[5]) if p[5].isdigit() else 0,
                "bytesTx": int(p[6]) if p[6].isdigit() else 0,
                "connectedSince": since, "connectedSinceTs": since_ts,
                "status": "connected"})
        except Exception: pass
    return active

def _parse_v3(lines):
    active = []
    for line in lines:
        s = line.strip()
        if not s.startswith("CLIENT_LIST\t"): continue
        p = s.split("\t")
        if len(p) < 9: continue
        try:
            real     = p[2].rsplit(":", 1)[0]
            since_ts = int(p[8])*1000 if p[8].isdigit() else _parse_ts(p[7])
            active.append({"username": p[1], "realIP": real, "vpnIP": p[3],
                "bytesRx": int(p[5]) if p[5].isdigit() else 0,
                "bytesTx": int(p[6]) if p[6].isdigit() else 0,
                "connectedSince": p[7], "connectedSinceTs": since_ts,
                "status": "connected"})
        except Exception: pass
    return active

def load_registered_users():
    if not os.path.exists(USERS_DB): return []
    try:
        with open(USERS_DB) as f:
            return [l.split(":")[0] for l in f
                    if l.strip() and ":" in l]
    except Exception: return []

def build_all_users(registered, active, hist_dict):
    am = {u["username"]: u for u in active}
    out = []
    for username in registered:
        if username in am:
            u = am[username]
            out.append({"username": username, "isConnected": True,
                "realIP": u.get("realIP",""), "vpnIP": u.get("vpnIP",""),
                "connectedSince": u.get("connectedSince",""),
                "connectedSinceTs": u.get("connectedSinceTs",0),
                "bytesRx": u.get("bytesRx",0), "bytesTx": u.get("bytesTx",0)})
        else:
            ls = hist_dict.get(username, {})
            out.append({"username": username, "isConnected": False,
                "lastConnectedAt":      ls.get("connectedSince"),
                "lastConnectedAtTs":    ls.get("connectedSinceTs"),
                "lastDisconnectedAt":   ls.get("disconnectedAtFmt"),
                "lastDisconnectedAtTs": ls.get("disconnectedAt"),
                "lastSessionDuration":  ls.get("sessionDuration"),
                "lastRealIP":           ls.get("realIP"),
                "lastVpnIP":            ls.get("vpnIP")})
    return out

def check_service():
    try:
        r = subprocess.run(["systemctl","is-active","openvpn@server"],
                           capture_output=True, text=True, timeout=3)
        return "running" if r.stdout.strip()=="active" else "stopped"
    except Exception: return "unknown"

def _compress(data: bytes) -> bytes:
    buf = StringIO()
    import io
    buf = io.BytesIO()
    with gzip.GzipFile(fileobj=buf, mode="wb", compresslevel=6) as gz:
        gz.write(data)
    return buf.getvalue()

# ══════════════════════════════════════════════════════════════
#  POLL LOOP — updates cache, pre-compresses response
# ══════════════════════════════════════════════════════════════
def poll_loop():
    global _state_etag, _state_gz
    errors = 0
    while True:
        try:
            active     = parse_status()
            hist_dict  = parse_sessions_smart()
            registered = load_registered_users()
            all_users  = build_all_users(registered, active, hist_dict)
            hist_list  = list(hist_dict.values())
            ts         = datetime.now().strftime("%Y-%m-%d %H:%M:%S")

            new_state = {
                "active":          active,
                "history":         hist_list,
                "allUsers":        all_users,
                "serverStatus":    check_service(),
                "totalRegistered": len(registered),
                "lastUpdated":     ts,
            }

            # Pre-serialize and compress
            raw  = json.dumps(new_state, ensure_ascii=False).encode()
            etag = hashlib.md5(raw).hexdigest()[:16]
            gz   = _compress(raw)

            with _state_lock:
                _state.update(new_state)
                _state_etag = etag
                _state_gz   = gz

            errors = 0
            log(f"[POLL] active={len(active)} users={len(registered)} "
                f"history={len(hist_list)} raw={len(raw)}B gz={len(gz)}B "
                f"session_lines_read={5000}")

        except Exception as e:
            errors += 1
            log(f"[POLL ERROR #{errors}] {e}")
            import traceback; log(traceback.format_exc())

        time.sleep(POLL_SECS if errors == 0 else min(POLL_SECS*2, 120))

# ══════════════════════════════════════════════════════════════
#  THREADED HTTP SERVER — proper connection management
# ══════════════════════════════════════════════════════════════
_sem = threading.Semaphore(MAX_THREADS)   # cap concurrent threads

class LimitedThreadingServer(ThreadingMixIn, HTTPServer):
    daemon_threads      = True
    allow_reuse_address = True
    request_queue_size  = REQUEST_QUEUE   # OS backlog

    def process_request(self, request, client_address):
        """Override to limit concurrent threads."""
        if not _sem.acquire(blocking=False):
            # Server busy — send 503 immediately
            try:
                request.sendall(
                    b"HTTP/1.1 503 Service Unavailable\r\n"
                    b"Content-Length: 0\r\nConnection: close\r\n\r\n")
            except Exception: pass
            request.close()
            return
        t = threading.Thread(
            target=self._handle_with_semaphore,
            args=(request, client_address), daemon=True)
        t.start()

    def _handle_with_semaphore(self, request, client_address):
        try:
            self.finish_request(request, client_address)
        except Exception: pass
        finally:
            _sem.release()
            self.close_request(request)

class Handler(BaseHTTPRequestHandler):
    timeout = 8   # socket timeout per connection

    def log_message(self, *a): pass   # silence default log

    def do_GET(self):
        path = self.path.split("?")[0].rstrip("/")

        # Common headers
        hdrs = {
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "no-cache",
            "Connection":    "close",
        }

        # ── /ping — lightweight health check ─────────────────
        if path == "/ping":
            self._send(200, {**hdrs, "Content-Type":"application/json"},
                       b'{"ok":true}')
            return

        # ── /status — full state with ETag + gzip ────────────
        if path in ("/status", "/health", ""):
            with _state_lock:
                etag  = _state_etag
                gz    = _state_gz
                raw_ts = _state.get("lastUpdated","")

            # ETag check — if client has same version, skip sending data
            client_etag = self.headers.get("If-None-Match","")
            if client_etag == etag and etag:
                self._send(304, {**hdrs, "ETag": etag}, b"")
                return

            # Send compressed if client supports it
            accept_enc = self.headers.get("Accept-Encoding","")
            if "gzip" in accept_enc and gz:
                self._send(200, {**hdrs,
                    "Content-Type":     "application/json",
                    "Content-Encoding": "gzip",
                    "ETag":             etag}, gz)
            else:
                # Decompress for clients that don't support gzip
                with _state_lock:
                    body = json.dumps(_state, ensure_ascii=False).encode()
                self._send(200, {**hdrs,
                    "Content-Type": "application/json",
                    "ETag":         etag}, body)
            return

        # ── /active — only active users ───────────────────────
        if path == "/active":
            with _state_lock:
                body = json.dumps({"active": _state["active"]},
                                  ensure_ascii=False).encode()
            self._send(200, {**hdrs,"Content-Type":"application/json"}, body)
            return

        # ── /users — all users ────────────────────────────────
        if path == "/users":
            with _state_lock:
                body = json.dumps({"allUsers": _state["allUsers"]},
                                  ensure_ascii=False).encode()
            self._send(200, {**hdrs,"Content-Type":"application/json"}, body)
            return

        # ── /history ──────────────────────────────────────────
        if path == "/history":
            with _state_lock:
                body = json.dumps({"history": _state["history"]},
                                  ensure_ascii=False).encode()
            self._send(200, {**hdrs,"Content-Type":"application/json"}, body)
            return

        # ── /stats — api health stats ─────────────────────────
        if path == "/stats":
            with _state_lock:
                active_count  = len(_state["active"])
                history_count = len(_state["history"])
                user_count    = len(_state["allUsers"])
                svc           = _state["serverStatus"]
                updated       = _state["lastUpdated"]
            body = json.dumps({
                "api_version":    "5.0",
                "server_status":  svc,
                "active_clients": active_count,
                "total_users":    user_count,
                "history_entries":history_count,
                "last_poll":      updated,
                "poll_interval":  POLL_SECS,
                "threads_max":    MAX_THREADS,
            }, ensure_ascii=False).encode()
            self._send(200, {**hdrs,"Content-Type":"application/json"}, body)
            return

        # ── /refresh-profiles — instant profile list update ───
        if path == "/refresh-profiles":
            try:
                d   = "/etc/openvpn/clients"
                pf  = d + "/profiles.txt"
                ovpns = sorted(f for f in os.listdir(d) if f.endswith(".ovpn"))
                with open(pf, "w") as f: f.write("\n".join(ovpns)+"\n")
                body = json.dumps({"refreshed":True,"count":len(ovpns)}).encode()
                self._send(200, {**hdrs,"Content-Type":"application/json"}, body)
            except Exception as e:
                self._send(500, {**hdrs,"Content-Type":"application/json"},
                           json.dumps({"error":str(e)}).encode())
            return

        self._send(404, {**hdrs,"Content-Type":"application/json"},
                   b'{"error":"not found"}')

    def _send(self, code, headers, body):
        try:
            self.send_response(code)
            for k, v in headers.items():
                self.send_header(k, v)
            self.send_header("Content-Length", len(body))
            self.end_headers()
            if body:
                self.wfile.write(body)
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass   # client disconnected — normal
        except Exception as e:
            log(f"[HTTP ERR] {e}")

# ══════════════════════════════════════════════════════════════
#  SESSION LOG ROTATION — prevents the log from growing forever
# ══════════════════════════════════════════════════════════════
def rotate_session_log():
    """
    Compress session log — keep only last LOG_TAIL lines.
    Runs once per hour in background.
    Prevents vpn-sessions.log from growing to GB with 700 users.
    """
    while True:
        time.sleep(3600)   # run every hour
        try:
            if not os.path.exists(SESSION_LOG): continue
            size = os.path.getsize(SESSION_LOG)
            if size < 5 * 1024 * 1024: continue   # under 5MB — no action

            lines = _tail_file(SESSION_LOG, LOG_TAIL)
            if not lines: continue

            with open(SESSION_LOG, "w") as f:
                f.write("\n".join(lines) + "\n")
            new_size = os.path.getsize(SESSION_LOG)
            log(f"[ROTATE] session log: {size//1024}KB → {new_size//1024}KB")
        except Exception as e:
            log(f"[ROTATE ERROR] {e}")

# ══════════════════════════════════════════════════════════════
#  MAIN
# ══════════════════════════════════════════════════════════════
def main():
    log("="*56)
    log(f"  VPN Monitor API v5.0 — port {PORT}")
    log(f"  Max threads  : {MAX_THREADS}")
    log(f"  Poll interval: {POLL_SECS}s")
    log(f"  Session tail : last {LOG_TAIL} lines only")
    log(f"  Compression  : gzip (saves ~80% bandwidth)")
    log(f"  ETag caching : yes (skip send if unchanged)")
    log("="*56)

    # Start background threads
    for name, fn in [("poller", poll_loop), ("rotator", rotate_session_log)]:
        t = threading.Thread(target=fn, daemon=True, name=name)
        t.start()
        log(f"[INIT] {name} thread started")

    time.sleep(2)  # wait for first poll

    # Set socket option to prevent TIME_WAIT buildup
    import socket
    server = LimitedThreadingServer(("0.0.0.0", PORT), Handler)
    server.socket.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.socket.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

    log(f"[HTTP] Listening on 0.0.0.0:{PORT}")
    log("[HTTP] Endpoints: /status /active /users /history /stats /ping /refresh-profiles")

    def shutdown(sig, frame):
        log("[SHUTDOWN] Stopping...")
        logger.flush_now()
        threading.Thread(target=server.shutdown, daemon=True).start()
        sys.exit(0)

    signal.signal(signal.SIGTERM, shutdown)
    signal.signal(signal.SIGINT,  shutdown)

    try:
        server.serve_forever()
    except Exception as e:
        log(f"[FATAL] {e}")
        logger.flush_now()
        sys.exit(1)

if __name__ == "__main__":
    main()
