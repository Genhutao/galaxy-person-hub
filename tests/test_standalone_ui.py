"""Tests for standalone Flutter Web hosting, /gateway proxy and UI layouts."""

from __future__ import annotations

import http.client
import json
import os
import socket
import subprocess
import sys
import threading
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from galaxy_standalone import config as cfg_mod  # noqa: E402
from galaxy_standalone import server as server_mod  # noqa: E402
from galaxy_standalone import ui_host  # noqa: E402

INDEX_HTML = b'<!DOCTYPE html><html><head><base href="/ui/"></head><body>galaxy-ui</body></html>'
JS_BYTES = b"console.log('fake main.dart.js');"
WASM_BYTES = b"\x00asm\x01\x00\x00\x00fake-wasm"
PNG_BYTES = (
    b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01"
    b"\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\nIDATx\x9cc\x00\x01\x00\x00\x05\x00\x01"
    b"\r\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82"
)


class DownstreamMock:
    """Recording loopback HTTP upstream for Hub / Phone / QQ Bridge."""

    def __init__(self, name: str) -> None:
        self.name = name
        self.records: list = []
        mock = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):  # noqa: D401
                return

            def _handle(self):
                length = int(self.headers.get("Content-Length") or 0)
                body = self.rfile.read(length) if length > 0 else b""
                rec = {
                    "method": self.command,
                    "raw_path": self.path,
                    "path": self.path.split("?", 1)[0],
                    "query": self.path.split("?", 1)[1] if "?" in self.path else "",
                    "headers": {k.lower(): v for k, v in self.headers.items()},
                    "body": body,
                }
                mock.records.append(rec)
                path = rec["path"]
                if path == "/api/image":
                    self.send_response(200)
                    self.send_header("Content-Type", "image/png")
                    self.send_header("Content-Length", str(len(PNG_BYTES)))
                    self.send_header("Cache-Control", "public, max-age=60")
                    self.end_headers()
                    self.wfile.write(PNG_BYTES)
                    return
                if path == "/api/events":
                    payload = b"event: tick\ndata: one\n\nevent: tick\ndata: two\n\n"
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream; charset=utf-8")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                    self.wfile.flush()
                    return
                payload = json.dumps(
                    {
                        "ok": True,
                        "upstream": mock.name,
                        "method": self.command,
                        "path": path,
                        "query": rec["query"],
                        "received": body.decode("utf-8", errors="replace") if body else None,
                    },
                    ensure_ascii=False,
                ).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            do_GET = _handle
            do_POST = _handle
            do_PUT = _handle
            do_DELETE = _handle
            do_PATCH = _handle

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.port = self.server.server_address[1]
        self.url = f"http://127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *exc):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)


def make_store(tmp_path: Path, *, env: dict | None = None, hub_url: str = "http://127.0.0.1:9") -> cfg_mod.ConfigStore:
    store = cfg_mod.ConfigStore(home=str(tmp_path / "home"), env={} if env is None else dict(env))
    store.data["hub"]["url"] = hub_url
    store.data["ui"] = {"enabled": True, "dir": ""}
    return store


def start_gw(store):
    srv = server_mod.create_gateway_server(store, host="127.0.0.1", port=0, quiet=True)
    thread = threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
    thread.start()
    port = srv.server_address[1]
    return srv, thread, f"127.0.0.1:{port}"


def stop_gw(srv, thread):
    srv.shutdown()
    srv.server_close()
    thread.join(timeout=3)


def req(authority: str, method: str, path: str, body=None, headers: dict | None = None, timeout: float = 8.0):
    """Direct http.client request (never follows redirects, never uses env proxies)."""
    hdrs = {"Host": authority}
    if headers:
        hdrs.update(headers)
    data = None
    if body is not None:
        if isinstance(body, bytes):
            data = body
        else:
            data = json.dumps(body, ensure_ascii=False).encode("utf-8")
            hdrs.setdefault("Content-Type", "application/json")
    conn = http.client.HTTPConnection("127.0.0.1", int(authority.rsplit(":", 1)[1]), timeout=timeout)
    try:
        conn.request(method, path, body=data, headers=hdrs)
        resp = conn.getresponse()
        raw = resp.read()
        out_headers = {k.lower(): v for k, v in resp.getheaders()}
        return resp.status, out_headers, raw
    finally:
        conn.close()


def make_fake_ui(base: Path) -> Path:
    ui = base / "fake_ui"
    (ui / "assets").mkdir(parents=True, exist_ok=True)
    (ui / "canvaskit").mkdir(parents=True, exist_ok=True)
    (ui / "icons").mkdir(parents=True, exist_ok=True)
    (ui / "index.html").write_bytes(INDEX_HTML)
    (ui / "main.dart.js").write_bytes(JS_BYTES)
    (ui / "flutter_bootstrap.js").write_bytes(b"// bootstrap")
    (ui / "version.json").write_bytes(b'{"version":"1.0.0"}')
    (ui / "assets" / "AssetManifest.json").write_bytes(b'{"assets/icon.png":["assets/icon.png"]}')
    (ui / "assets" / "FontManifest.json").write_bytes(b"[]")
    (ui / "canvaskit" / "canvaskit.wasm").write_bytes(WASM_BYTES)
    (ui / "icons" / "Icon-192.png").write_bytes(PNG_BYTES)
    (ui / "main.dart.js.symbols").write_bytes(b"symbols")
    (ui / ".DS_Store").write_bytes(b"junk")
    return ui


# ---------------------------------------------------------------------------
# 1. Config + directory resolution
# ---------------------------------------------------------------------------


def test_ui_config_defaults_and_validation(tmp_path):
    assert cfg_mod.DEFAULT_CONFIG["ui"] == {"enabled": True, "dir": ""}
    assert "ui" in cfg_mod.CONFIG_KEYS
    norm = cfg_mod.normalize_config({})
    assert norm["ui"] == {"enabled": True, "dir": ""}
    assert cfg_mod.validate_config(norm) == []

    bad_enabled = cfg_mod.normalize_config({"ui": {"enabled": "yes"}})
    assert any("ui.enabled" in e for e in cfg_mod.validate_config(bad_enabled))
    bad_dir = cfg_mod.normalize_config({"ui": {"dir": 123}})
    assert any("ui.dir" in e for e in cfg_mod.validate_config(bad_dir))

    store = make_store(tmp_path)
    store.apply_patch({"ui": {"dir": "custom-ui"}})
    assert store.data["ui"]["dir"] == "custom-ui"
    assert store.data["ui"]["enabled"] is True


def test_resolve_ui_dir_order(tmp_path, monkeypatch):
    store = make_store(tmp_path)
    cwd_dir = tmp_path / "cwd"
    cwd_dir.mkdir()
    monkeypatch.chdir(cwd_dir)

    # Relative ui.dir: store.home first, then cwd.
    rel = Path("rel_ui")
    (store.home / rel).mkdir(parents=True)
    (cwd_dir / rel).mkdir(parents=True)
    store.data["ui"]["dir"] = str(rel)
    assert server_mod.resolve_ui_dir(store) == (store.home / rel).resolve()
    (store.home / rel).rmdir()
    assert server_mod.resolve_ui_dir(store) == (cwd_dir / rel).resolve()

    # Absolute ui.dir.
    abs_dir = tmp_path / "abs_ui"
    abs_dir.mkdir()
    store.data["ui"]["dir"] = str(abs_dir)
    assert server_mod.resolve_ui_dir(store) == abs_dir.resolve()

    # Auto discovery: home/ui (only with index.html) > package_root/ui > galaxy_ui/build/web.
    fake_root = tmp_path / "pkg_root"
    (fake_root / "ui").mkdir(parents=True)
    (fake_root / "galaxy_ui" / "build" / "web").mkdir(parents=True)
    (fake_root / "galaxy_ui" / "build" / "web" / "index.html").write_bytes(INDEX_HTML)
    monkeypatch.setattr(ui_host, "package_root", lambda: fake_root)
    store.data["ui"]["dir"] = ""

    home_ui = store.home / "ui"
    home_ui.mkdir(parents=True)
    # home/ui exists but lacks index.html -> skip to next candidate.
    assert server_mod.resolve_ui_dir(store) == (fake_root / "galaxy_ui" / "build" / "web").resolve()

    (fake_root / "ui" / "index.html").write_bytes(INDEX_HTML)
    assert server_mod.resolve_ui_dir(store) == (fake_root / "ui").resolve()

    (home_ui / "index.html").write_bytes(INDEX_HTML)
    assert server_mod.resolve_ui_dir(store) == home_ui.resolve()


# ---------------------------------------------------------------------------
# 2. Static Flutter hosting + fallback
# ---------------------------------------------------------------------------


def test_ui_static_mime_cache_spa_and_traversal(tmp_path):
    ui = make_fake_ui(tmp_path)
    secret = tmp_path / "secret.txt"
    secret.write_bytes(b"TOP_SECRET_OUTSIDE_UI")
    store = make_store(tmp_path)
    store.data["ui"]["dir"] = str(ui)
    srv, th, auth = start_gw(store)
    try:
        st, hd, _ = req(auth, "GET", "/ui")
        assert st == 302 and hd.get("location") == "/ui/"

        st, hd, body = req(auth, "GET", "/ui/")
        assert st == 200 and "text/html" in hd["content-type"] and body == INDEX_HTML
        assert hd.get("cache-control") == "no-cache"
        assert hd.get("service-worker-allowed") == "/ui/"

        st, hd, body = req(auth, "GET", "/ui/main.dart.js")
        assert st == 200 and hd["content-type"] == "application/javascript; charset=utf-8"
        assert hd["cache-control"] == "public, max-age=3600" and body == JS_BYTES

        st, hd, body = req(auth, "GET", "/ui/canvaskit/canvaskit.wasm")
        assert st == 200 and hd["content-type"] == "application/wasm" and body == WASM_BYTES

        for path in ("/ui/assets/AssetManifest.json", "/ui/assets/FontManifest.json"):
            st, hd, _ = req(auth, "GET", path)
            assert st == 200 and hd["content-type"] == "application/json"

        st, hd, body = req(auth, "GET", "/ui/icons/Icon-192.png")
        assert st == 200 and hd["content-type"] == "image/png" and body == PNG_BYTES

        st, hd, body = req(auth, "GET", "/ui/users/123")
        assert st == 200 and body == INDEX_HTML

        st, _, body = req(auth, "GET", "/ui/not-found.js")
        assert st == 404 and b"TOP_SECRET" not in body
        st, _, _ = req(auth, "GET", "/ui/main.dart.js.symbols")
        assert st == 404

        for bad in (
            "/ui/../../secret.txt",
            "/ui/%2e%2e/%2e%2e/secret.txt",
            "/ui/%2e%2e/secret",
            "/ui/..%5c..%5csecret.txt",
        ):
            st, _, body = req(auth, "GET", bad)
            assert st in (400, 404), (bad, st, body)
            assert b"TOP_SECRET_OUTSIDE_UI" not in body and b"galaxy-ui" not in body

        # HEAD works without body and keeps Content-Length.
        st, hd, body = req(auth, "HEAD", "/ui/main.dart.js")
        assert st == 200 and body == b"" and int(hd["content-length"]) == len(JS_BYTES)
    finally:
        stop_gw(srv, th)


def test_ui_root_asset_fallback_never_steals_health(tmp_path):
    ui = make_fake_ui(tmp_path)
    store = make_store(tmp_path)
    store.data["ui"]["dir"] = str(ui)
    srv, th, auth = start_gw(store)
    try:
        st, hd, body = req(auth, "GET", "/main.dart.js")
        assert st == 200 and hd["content-type"] == "application/javascript; charset=utf-8" and body == JS_BYTES
        st, _, body = req(auth, "GET", "/assets/AssetManifest.json")
        assert st == 200 and json.loads(body) == {"assets/icon.png": ["assets/icon.png"]}
        st, _, body = req(auth, "GET", "/canvaskit/canvaskit.wasm")
        assert st == 200 and body == WASM_BYTES
        st, _, body = req(auth, "GET", "/icons/Icon-192.png")
        assert st == 200 and body == PNG_BYTES

        st, hd, body = req(auth, "GET", "/health")
        assert st == 200 and hd["content-type"].startswith("application/json") and json.loads(body)["service"] == "galaxy-standalone"
        st, _, _ = req(auth, "GET", "/assets/does-not-exist.js")
        assert st == 404
        st, _, _ = req(auth, "GET", "/gateway-not-a-prefix/main.dart.js")
        assert st == 404
    finally:
        stop_gw(srv, th)


def test_ui_missing_friendly_page_and_disabled(tmp_path):
    store = make_store(tmp_path)  # home/ui does not exist
    # Pin ui.dir to a missing directory so repo-level auto-discovery
    # (galaxy_ui/build/web) cannot mask the "UI not deployed" placeholder page.
    store.data["ui"]["dir"] = str(tmp_path / "missing-ui-dir")
    srv, th, auth = start_gw(store)
    try:
        st, hd, body = req(auth, "GET", "/ui/")
        text = body.decode("utf-8")
        assert st == 200 and "text/html" in hd["content-type"]
        assert "flutter build web --release --base-href /ui/ --no-web-resources-cdn" in text
        assert "ui.dir" in text
        assert '<script src="http' not in text and '<link rel="stylesheet" href="http' not in text
        st, _, body = req(auth, "GET", "/ui/users")
        assert st == 200 and b"flutter build web" in body

        store.data["ui"]["enabled"] = False
        st, _, _ = req(auth, "GET", "/ui/")
        assert st == 404
    finally:
        stop_gw(srv, th)


# ---------------------------------------------------------------------------
# 3. Same-origin /gateway proxy
# ---------------------------------------------------------------------------


def test_proxy_hub_get_query_headers_and_key_injection(tmp_path, monkeypatch):
    monkeypatch.delenv("QQ_BRIDGE_ADMIN_KEY", raising=False)
    with DownstreamMock("hub") as hub:
        store = make_store(tmp_path, env={"GALAXY_PLUGIN_API_KEY": "hub-env-secret"}, hub_url=hub.url)
        store.data["phone_runtime"]["url"] = hub.url
        srv, th, auth = start_gw(store)
        try:
            st, hd, body = req(auth, "GET", "/gateway/hub/api/state?foo=1&bar=a%20b", headers={"Accept": "application/json"})
            assert st == 200 and json.loads(body)["ok"] is True and json.loads(body)["upstream"] == "hub"
            assert "application/json" in hd["content-type"]
            rec = hub.records[-1]
            assert rec["method"] == "GET" and rec["path"] == "/api/state" and rec["query"] == "foo=1&bar=a%20b"
            assert rec["headers"].get("x-galaxy-admin") == "1"
            assert rec["headers"].get("x-galaxy-key") == "hub-env-secret"
            assert rec["headers"].get("accept") == "application/json"
            assert b"hub-env-secret" not in body

            # Client-supplied X-Galaxy-Key is preserved, not overwritten.
            req(auth, "GET", "/gateway/hub/api/state", headers={"X-Galaxy-Key": "client-key"})
            assert hub.records[-1]["headers"].get("x-galaxy-key") == "client-key"

            # No trailing slash -> upstream '/'.
            req(auth, "GET", "/gateway/hub")
            assert hub.records[-1]["path"] == "/"
        finally:
            stop_gw(srv, th)


def test_proxy_post_put_patch_delete_options_and_targets(tmp_path):
    with DownstreamMock("hub") as hub, DownstreamMock("phone") as phone, DownstreamMock("qq") as qq:
        store = make_store(tmp_path, hub_url=hub.url)
        store.data["phone_runtime"]["url"] = phone.url
        store.data["qq_bridge"]["url"] = qq.url
        srv, th, auth = start_gw(store)
        try:
            payload = {"name": "用户A", "age": 3}
            st, _, body = req(auth, "POST", "/gateway/hub/api/users?notify=1", body=payload)
            assert st == 200 and json.loads(body)["received"]
            rec = hub.records[-1]
            assert rec["method"] == "POST" and rec["path"] == "/api/users" and rec["query"] == "notify=1"
            assert json.loads(rec["body"].decode("utf-8")) == payload
            assert rec["headers"].get("content-type") == "application/json"
            assert int(rec["headers"]["content-length"]) == len(rec["body"])
            assert rec["headers"].get("x-galaxy-admin") == "1"

            st, _, _ = req(auth, "PUT", "/gateway/phone/bili/status", body={"state": "pause"})
            assert st == 200 and phone.records[-1]["method"] == "PUT"
            assert json.loads(phone.records[-1]["body"])["state"] == "pause"

            st, _, _ = req(auth, "PATCH", "/gateway/phone/api/settings", body={"x": 1})
            assert st == 200 and phone.records[-1]["method"] == "PATCH"

            st, _, _ = req(auth, "DELETE", "/gateway/qq/messages/42")
            assert st == 200 and qq.records[-1]["method"] == "DELETE"

            before = len(qq.records)
            st, _, _ = req(auth, "OPTIONS", "/gateway/qq/status")
            assert st == 204 and len(qq.records) == before
        finally:
            stop_gw(srv, th)


def test_proxy_qq_admin_key_not_leaked(tmp_path, monkeypatch):
    with DownstreamMock("qq") as qq:
        secret = "qq-bridge-super-secret-admin-key"
        monkeypatch.setenv("QQ_BRIDGE_ADMIN_KEY", secret)
        store = make_store(tmp_path, env={"QQ_BRIDGE_ADMIN_KEY": secret})
        store.data["qq_bridge"]["url"] = qq.url
        srv, th, auth = start_gw(store)
        try:
            st, hd, body = req(auth, "GET", "/gateway/qq/status")
            assert st == 200 and b"status" in body
            assert qq.records[-1]["headers"].get("x-qq-bridge-admin") == secret
            assert secret.encode() not in body
            assert all(secret not in v for v in hd.values())

            # Custom admin_key_env name is honored too.
            monkeypatch.setenv("MY_CUSTOM_QQ_KEY", "custom-qq-secret")
            store.data["qq_bridge"]["admin_key_env"] = "MY_CUSTOM_QQ_KEY"
            req(auth, "GET", "/gateway/qq/status")
            assert qq.records[-1]["headers"].get("x-qq-bridge-admin") == "custom-qq-secret"
        finally:
            stop_gw(srv, th)


def test_proxy_binary_png_and_sse_passthrough(tmp_path):
    with DownstreamMock("hub") as hub:
        store = make_store(tmp_path, hub_url=hub.url)
        srv, th, auth = start_gw(store)
        try:
            st, hd, body = req(auth, "GET", "/gateway/hub/api/image")
            assert st == 200 and hd["content-type"] == "image/png" and body == PNG_BYTES
            st, hd, body = req(auth, "GET", "/gateway/hub/api/events")
            assert st == 200 and hd["content-type"].startswith("text/event-stream")
            assert b"data: one" in body and b"data: two" in body
        finally:
            stop_gw(srv, th)


def test_proxy_security_guards_non_loopback_bad_path_and_origin(tmp_path):
    with DownstreamMock("hub") as hub:
        store = make_store(tmp_path, hub_url=hub.url)
        srv, th, auth = start_gw(store)
        try:
            # Cross-origin Origin header -> 403 ORIGIN_FORBIDDEN.
            st, _, body = req(auth, "GET", "/gateway/hub/api/state", headers={"Origin": "http://evil.example"})
            assert st == 403 and json.loads(body)["code"] == "ORIGIN_FORBIDDEN"
            # Same-origin Origin succeeds.
            st, _, _ = req(auth, "GET", "/gateway/hub/api/state", headers={"Origin": f"http://{auth}"})
            assert st == 200

            # Host header cannot redirect upstream host; absolute URL in path is rejected.
            for bad_path in ("/gateway/hub/http://evil.com/api", "/gateway/hub/http%3A%2F%2Fevil.com", "/gateway/hub/https://evil.com"):
                st, _, body = req(auth, "GET", bad_path)
                assert st == 400 and json.loads(body)["code"] == "invalid_proxy_path"
            st, _, _ = req(auth, "GET", "/gateway/unknown/x")
            assert st == 404

            # Non-loopback upstream base URL -> 403 proxy_non_loopback_forbidden.
            store.data["hub"]["url"] = "http://10.255.255.1:18093"
            st, _, body = req(auth, "GET", "/gateway/hub/api/state")
            assert st == 403 and json.loads(body)["code"] == "proxy_non_loopback_forbidden"
        finally:
            stop_gw(srv, th)


def test_proxy_upstream_unreachable_502_redacts_secrets(tmp_path):
    # Find a port that is not listening.
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        dead_port = s.getsockname()[1]
    secret = "super-secret-hub-key-never-leak"
    store = make_store(
        tmp_path,
        env={"GALAXY_PLUGIN_API_KEY": secret},
        hub_url=f"http://127.0.0.1:{dead_port}",
    )
    srv, th, auth = start_gw(store)
    try:
        st, hd, body = req(auth, "GET", "/gateway/hub/api/state", timeout=6)
        data = json.loads(body)
        assert st == 502 and data["ok"] is False and data["code"] == "gateway_upstream_unreachable"
        assert data["target"] == "hub" and isinstance(data["error"], str) and data["error"]
        assert secret.encode() not in body and "application/json" in hd["content-type"]
    finally:
        stop_gw(srv, th)


def test_proxy_and_layout_auth_with_gateway_key(tmp_path):
    with DownstreamMock("hub") as hub:
        store = make_store(tmp_path, hub_url=hub.url, env={"MY_GW_KEY": "gw-bearer-token"})
        store.data["gateway"]["api_key_env"] = "MY_GW_KEY"
        srv, th, auth = start_gw(store)
        try:
            for path, method in (("/gateway/hub/api/state", "GET"), ("/api/ui/layouts", "GET"), ("/api/ui/layouts", "POST")):
                st, _, _ = req(auth, method, path, body={} if method == "POST" else None)
                assert st in (401, 403)
            st, _, _ = req(auth, "GET", "/gateway/hub/api/state", headers={"Authorization": "Bearer wrong"})
            assert st in (401, 403)
            st, _, _ = req(
                auth,
                "GET",
                "/gateway/hub/api/state",
                headers={"Authorization": "Bearer gw-bearer-token"},
            )
            assert st == 200
            st, _, _ = req(auth, "GET", "/gateway/hub/api/state", headers={"X-Galaxy-Admin": "1"})
            assert st == 200
            st, _, _ = req(
                auth,
                "GET",
                "/api/ui/layouts",
                headers={"Authorization": "Bearer gw-bearer-token"},
            )
            assert st == 200
        finally:
            stop_gw(srv, th)


# ---------------------------------------------------------------------------
# 4. Layout persistence
# ---------------------------------------------------------------------------


def test_layouts_get_post_persist_and_limits(tmp_path):
    store = make_store(tmp_path)
    srv, th, auth = start_gw(store)
    try:
        st, _, body = req(auth, "GET", "/api/ui/layouts")
        assert st == 200 and json.loads(body) == {"ok": True, "layouts": {}}

        st, _, body = req(auth, "POST", "/api/ui/layouts", body={"id": "desk_main", "data": {"cols": [1, 2], "name": "布局"}})
        assert st == 200 and json.loads(body) == {"ok": True, "id": "desk_main"}
        st, _, _ = req(auth, "POST", "/api/ui/layouts", body={"id": "second-layout", "data": {"x": 9}})
        assert st == 200

        st, _, body = req(auth, "GET", "/api/ui/layouts")
        data = json.loads(body)["layouts"]
        assert data["desk_main"] == {"cols": [1, 2], "name": "布局"}
        assert data["second-layout"] == {"x": 9}
        saved_file = Path(store.home) / "ui_layouts.json"
        assert saved_file.is_file() and json.loads(saved_file.read_text(encoding="utf-8"))

        for bad_id in ("", "../x", "has space", "中文", "a" * 65, 123):
            st, _, _ = req(auth, "POST", "/api/ui/layouts", body={"id": bad_id, "data": {}})
            assert st == 400, bad_id

        st, _, _ = req(auth, "POST", "/api/ui/layouts", body={"id": "huge", "data": {"blob": "x" * (260 * 1024)}})
        assert st in (400, 413)
        st, _, _ = req(
            auth,
            "POST",
            "/api/ui/layouts",
            body=b"not-json",
            headers={"Content-Type": "application/json"},
        )
        assert st == 400
        st, _, body = req(auth, "GET", "/api/ui/layouts", headers={"Origin": "https://evil.example"})
        assert st == 403 and json.loads(body)["code"] == "ORIGIN_FORBIDDEN"
    finally:
        stop_gw(srv, th)


# ---------------------------------------------------------------------------
# 5. Optional --ui-dir packaging
# ---------------------------------------------------------------------------


def test_package_standalone_ui_dir_option(tmp_path):
    ui = make_fake_ui(tmp_path)
    script = ROOT / "galaxy_plugin" / "scripts" / "package_standalone.py"

    with_ui = tmp_path / "with-ui.zip"
    proc = subprocess.run(
        [
            sys.executable,
            "-B",
            str(script),
            "--out",
            str(with_ui),
            "--ui-dir",
            str(ui),
            "--no-hub-exe",
            "--json",
        ],
        cwd=str(ROOT),
        capture_output=True,
        text=True,
        timeout=120,
    )
    assert proc.returncode == 0, proc.stderr + proc.stdout
    summary = json.loads(proc.stdout)
    assert summary["ok"] is True and summary["has_ui"] is True
    with zipfile.ZipFile(with_ui) as zf:
        names = set(zf.namelist())
        assert {"ui/index.html", "ui/main.dart.js", "ui/assets/AssetManifest.json", "ui/canvaskit/canvaskit.wasm"} <= names
        assert not any(".DS_Store" in n for n in names)
        assert zf.read("ui/main.dart.js") == JS_BYTES

    default_zip = tmp_path / "default.zip"
    proc2 = subprocess.run(
        [sys.executable, "-B", str(script), "--out", str(default_zip), "--no-hub-exe", "--json"],
        cwd=str(ROOT),
        capture_output=True,
        text=True,
        timeout=120,
    )
    assert proc2.returncode == 0, proc2.stderr + proc2.stdout
    summary2 = json.loads(proc2.stdout)
    assert summary2["has_ui"] is False
    with zipfile.ZipFile(default_zip) as zf:
        assert not any(n.startswith("ui/") for n in zf.namelist())
