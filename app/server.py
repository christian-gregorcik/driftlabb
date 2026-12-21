"""Driftlabb: en liten anteckningstjänst byggd för att övas på i drift.

Endast standardbiblioteket. Data sparas som JSON i DATA_DIR och skrivs
atomiskt (temporär fil + rename), så en krasch mitt i en skrivning
lämnar aldrig en halv fil efter sig.
"""
import json
import os
import re
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DATA_DIR = os.environ.get("DATA_DIR", "/data")
MAX_BODY = int(os.environ.get("MAX_BODY", "16384"))
KEY_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,63}$")

_lock = threading.Lock()
_metrics = {"requests": {}, "errors": 0, "started": time.time()}
_ready = {"ok": False}


def _path():
    return os.path.join(DATA_DIR, "notes.json")


def load():
    try:
        with open(_path(), encoding="utf-8") as f:
            return json.load(f)
    except FileNotFoundError:
        return {}


def save(notes):
    tmp = _path() + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(notes, f, ensure_ascii=False, sort_keys=True)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, _path())


def check_ready():
    """Redo först när datakatalogen går att skriva till."""
    try:
        os.makedirs(DATA_DIR, exist_ok=True)
        probe = os.path.join(DATA_DIR, ".probe")
        with open(probe, "w") as f:
            f.write("ok")
        os.remove(probe)
        _ready["ok"] = True
    except OSError:
        _ready["ok"] = False
    return _ready["ok"]


def count(method, code):
    key = (method, code)
    _metrics["requests"][key] = _metrics["requests"].get(key, 0) + 1
    if code >= 500:
        _metrics["errors"] += 1


def render_metrics():
    lines = [
        "# HELP driftlabb_requests_total Antal HTTP-anrop.",
        "# TYPE driftlabb_requests_total counter",
    ]
    for (m, c), n in sorted(_metrics["requests"].items()):
        lines.append(f'driftlabb_requests_total{{method="{m}",code="{c}"}} {n}')
    lines += [
        "# HELP driftlabb_errors_total Antal svar med 5xx.",
        "# TYPE driftlabb_errors_total counter",
        f"driftlabb_errors_total {_metrics['errors']}",
        "# HELP driftlabb_notes Antal sparade anteckningar.",
        "# TYPE driftlabb_notes gauge",
        f"driftlabb_notes {len(load())}",
        "# HELP driftlabb_uptime_seconds Sekunder sedan start.",
        "# TYPE driftlabb_uptime_seconds gauge",
        f"driftlabb_uptime_seconds {time.time() - _metrics['started']:.0f}",
    ]
    return "\n".join(lines) + "\n"


class Handler(BaseHTTPRequestHandler):
    server_version = "driftlabb"
    sys_version = ""

    def log_message(self, fmt, *args):  # en rad JSON per anrop
        print(json.dumps({"t": int(time.time()), "ip": self.client_address[0], "msg": fmt % args}), flush=True)

    def _send(self, code, body, ctype="application/json"):
        data = body if isinstance(body, bytes) else json.dumps(body, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        self.wfile.write(data)
        count(self.command, code)

    def _key(self):
        parts = self.path.split("?")[0].split("/")
        if len(parts) == 4 and parts[1] == "api" and parts[2] == "notes" and KEY_RE.match(parts[3]):
            return parts[3]
        return None

    def do_GET(self):
        p = self.path.split("?")[0]
        if p == "/healthz":
            return self._send(200, {"status": "ok"})
        if p == "/readyz":
            ok = check_ready()
            return self._send(200 if ok else 503, {"ready": ok})
        if p == "/metrics":
            return self._send(200, render_metrics().encode(), "text/plain; version=0.0.4")
        if p == "/api/notes":
            with _lock:
                return self._send(200, sorted(load().keys()))
        key = self._key()
        if key:
            with _lock:
                notes = load()
            if key in notes:
                return self._send(200, {"key": key, "text": notes[key]})
            return self._send(404, {"error": "finns inte"})
        return self._send(404, {"error": "okänd sökväg"})

    def do_PUT(self):
        key = self._key()
        if not key:
            return self._send(400, {"error": "ogiltig nyckel"})
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            return self._send(400, {"error": "ogiltig längd"})
        if length > MAX_BODY:
            return self._send(413, {"error": "för stor"})
        try:
            body = json.loads(self.rfile.read(length) or b"{}")
            text = body["text"]
            if not isinstance(text, str):
                raise TypeError
        except (ValueError, KeyError, TypeError):
            return self._send(400, {"error": "skicka {\"text\": \"...\"}"})
        with _lock:
            notes = load()
            created = key not in notes
            notes[key] = text
            try:
                save(notes)
            except OSError:
                return self._send(500, {"error": "kunde inte spara"})
        return self._send(201 if created else 200, {"key": key})

    def do_DELETE(self):
        key = self._key()
        if not key:
            return self._send(400, {"error": "ogiltig nyckel"})
        with _lock:
            notes = load()
            if key not in notes:
                return self._send(404, {"error": "finns inte"})
            del notes[key]
            save(notes)
        return self._send(204, b"")


def main():
    port = int(os.environ.get("PORT", "8080"))
    check_ready()
    srv = ThreadingHTTPServer(("0.0.0.0", port), Handler)
    print(json.dumps({"msg": "startar", "port": port, "data": DATA_DIR}), flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
