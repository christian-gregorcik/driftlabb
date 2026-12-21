import json
import os
import sys
import threading
import urllib.error
import urllib.request

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "app"))
import server  # noqa: E402


@pytest.fixture()
def base(tmp_path, monkeypatch):
    monkeypatch.setattr(server, "DATA_DIR", str(tmp_path))
    server._metrics["requests"].clear()
    server._metrics["errors"] = 0
    srv = server.ThreadingHTTPServer(("127.0.0.1", 0), server.Handler)
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    yield f"http://127.0.0.1:{srv.server_address[1]}", tmp_path
    srv.shutdown()


def call(url, method="GET", body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    try:
        with urllib.request.urlopen(req) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw and r.headers["Content-Type"].startswith("application/json") else raw)
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"{}")


def test_health_and_ready(base):
    url, _ = base
    assert call(url + "/healthz") == (200, {"status": "ok"})
    assert call(url + "/readyz") == (200, {"ready": True})


def test_crud(base):
    url, _ = base
    assert call(url + "/api/notes/drift", "PUT", {"text": "byt disk"})[0] == 201
    assert call(url + "/api/notes/drift", "PUT", {"text": "bytt"})[0] == 200
    assert call(url + "/api/notes/drift") == (200, {"key": "drift", "text": "bytt"})
    assert call(url + "/api/notes") == (200, ["drift"])
    assert call(url + "/api/notes/drift", "DELETE")[0] == 204
    assert call(url + "/api/notes/drift")[0] == 404


def test_persists_atomically(base):
    url, path = base
    call(url + "/api/notes/a", "PUT", {"text": "å ä ö"})
    files = sorted(os.listdir(path))
    assert files == ["notes.json"]  # ingen kvarglömd .tmp
    assert json.load(open(path / "notes.json", encoding="utf-8")) == {"a": "å ä ö"}


@pytest.mark.parametrize("key", ["A", "-x", "a/b", "x" * 65, "..", ""])
def test_rejects_bad_keys(base, key):
    url, _ = base
    code, _ = call(url + "/api/notes/" + key, "PUT", {"text": "x"})
    assert code in (400, 404)


def test_rejects_bad_body(base):
    url, _ = base
    assert call(url + "/api/notes/a", "PUT", {"fel": 1})[0] == 400
    assert call(url + "/api/notes/a", "PUT", {"text": 5})[0] == 400


def test_body_limit(base, monkeypatch):
    url, _ = base
    monkeypatch.setattr(server, "MAX_BODY", 10)
    assert call(url + "/api/notes/a", "PUT", {"text": "x" * 50})[0] == 413


def test_metrics(base):
    url, _ = base
    call(url + "/api/notes/a", "PUT", {"text": "x"})
    code, raw = call(url + "/metrics")
    text = raw.decode()
    assert code == 200
    assert 'driftlabb_requests_total{method="PUT",code="201"} 1' in text
    assert "driftlabb_notes 1" in text


def test_not_ready_when_readonly(base, monkeypatch, tmp_path):
    url, _ = base
    ro = tmp_path / "ro"
    ro.mkdir()
    os.chmod(ro, 0o500)
    monkeypatch.setattr(server, "DATA_DIR", str(ro))
    if os.geteuid() == 0:
        pytest.skip("root kan skriva överallt")
    assert call(url + "/readyz") == (503, {"ready": False})
