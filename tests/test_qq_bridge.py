"""Offline tests for the isolated galaxy_qq_bridge package + Phone Runtime delegation.

Never touches the user's real QQ/NeroNet processes (no PID 5576), never downloads
real installers, never injects, never runs git. All HTTP is local mock servers;
Node/installer/win_qr/QQ version probes are injected fakes.
"""
from __future__ import annotations

import base64
import contextlib
import hashlib
import http.client
import http.server
import io
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path
from types import SimpleNamespace
from typing import Any, Dict, List, Optional, Tuple

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from galaxy_qq_bridge import __main__ as cli  # noqa: E402
from galaxy_qq_bridge import bridge as bridge_mod  # noqa: E402
from galaxy_qq_bridge import config as config_mod  # noqa: E402
from galaxy_qq_bridge import neronet_manager as ner_mod  # noqa: E402
from galaxy_qq_bridge import qq_manager as qq_mod  # noqa: E402
from galaxy_qq_bridge import win_qr as bridge_win_qr  # noqa: E402
from galaxy_qq_bridge.bridge import BridgeService, create_server  # noqa: E402
from galaxy_qq_bridge.neronet_manager import NeroNetManager  # noqa: E402
from galaxy_qq_bridge.qq_manager import QQManager  # noqa: E402
from galaxy_qq_bridge.versioning import compare_versions, main_version, version_ge  # noqa: E402
from galaxy_plugin.phone_runtime import server as phone_server_mod  # noqa: E402
from galaxy_plugin.phone_runtime.neronet import NeroNetManager as PhoneNeroNetManager  # noqa: E402
from galaxy_plugin.phone_runtime.qq_bridge_client import QQBridgeClient  # noqa: E402
from galaxy_plugin.phone_runtime.server import PhoneRuntime, create_server as create_phone_server  # noqa: E402

PC_CONFIG = "https://im.qq.com/proxy/domain/cdn-go.cn/qq-web/im.qq.com_new/latest/rainbow/pcConfig.json"
FALLBACK_PC_CONFIG = "https://cdn-go.cn/qq-web/im.qq.com_new/latest/rainbow/pcConfig.json"
GOOD_SUBJECT = "CN=Tencent Technology (Shenzhen) Company Limited, O=Tencent Technology (Shenzhen) Company Limited, L=Shenzhen, S=Guangdong Province, C=CN"


# --------------------------------------------------------------------- helpers


class MockServer:
    """Tiny local HTTP server with per-path handlers and request recording."""

    def __init__(self) -> None:
        self.routes: Dict[str, Any] = {}
        self.requests: List[Dict[str, Any]] = []
        self.lock = threading.RLock()
        self.srv: Optional[http.server.ThreadingHTTPServer] = None
        self.base = ""

    def route(self, path: str, fn: Any) -> None:
        self.routes[path] = fn

    def respond(self, path: str, payload: Any, status: int = 200) -> None:
        if isinstance(payload, (dict, list)):
            data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            ctype = "application/json"
        elif isinstance(payload, str):
            data = payload.encode("utf-8")
            ctype = "text/plain"
        elif isinstance(payload, (bytes, bytearray)):
            data = bytes(payload)
            ctype = "application/octet-stream"
        else:
            data = str(payload).encode("utf-8")
            ctype = "text/plain"
        self.routes[path] = lambda method, body, headers, query, _d=data, _s=status, _c=ctype: (_s, _d, _c)

    def hits(self, path: Optional[str] = None) -> List[Dict[str, Any]]:
        with self.lock:
            if path is None:
                return list(self.requests)
            return [r for r in self.requests if r["path"] == path]


@contextlib.contextmanager
def run_mock_server():
    ms = MockServer()

    class H(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *a: Any) -> None:
            pass

        def _handle(self, method: str) -> None:
            parsed = urllib.parse.urlsplit(self.path)
            path = parsed.path
            query = urllib.parse.parse_qs(parsed.query)
            cl = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(cl) if cl else b""
            hdrs = {str(k).lower(): str(v) for k, v in self.headers.items()}
            with ms.lock:
                ms.requests.append({"method": method, "path": path, "query": query, "headers": hdrs, "body": body})
                fn = ms.routes.get(path)
            if fn is None:
                status, data, ctype = 404, b'{"ok":false,"error":"not found"}', "application/json"
            else:
                out = fn(method, body, hdrs, query)
                if len(out) == 2:
                    status, data = out
                    ctype = "application/json" if isinstance(data, (dict, list)) else "text/plain"
                else:
                    status, data, ctype = out
                if isinstance(data, (dict, list)):
                    data = json.dumps(data, ensure_ascii=False).encode("utf-8")
                elif isinstance(data, str):
                    data = data.encode("utf-8")
                else:
                    data = bytes(data)
            self.send_response(int(status))
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data)
            except Exception:
                pass

        def do_GET(self) -> None:
            self._handle("GET")

        def do_POST(self) -> None:
            self._handle("POST")

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
    srv.daemon_threads = True
    srv.ms = ms  # type: ignore[attr-defined]
    th = threading.Thread(target=srv.serve_forever, daemon=True)
    th.start()
    ms.srv = srv
    ms.base = f"http://127.0.0.1:{srv.server_address[1]}"
    try:
        yield ms
    finally:
        srv.shutdown()
        srv.server_close()


def make_home(tmp_path: Path, name: str = "home") -> Path:
    h = tmp_path / name
    h.mkdir(parents=True, exist_ok=True)
    return h


def make_cfg(home: Path, **overrides: Any) -> Dict[str, Any]:
    base: Dict[str, Any] = {"mirror_fallback": False, "allow_port_conflict": True,
                            "onebot_http_port": 13010, "webui_port": 15099}
    base.update(overrides)
    return config_mod.load_config(home, base)


def pc_config_payload(base: str, version: str = "9.9.38", **urls: Any) -> Dict[str, Any]:
    win: Dict[str, Any] = {
        "version": version,
        "updateDate": "2026-12-16",
        "ntDownloadX64Url": f"{base}/official-x64.exe",
        "ntDownloadARMUrl": f"{base}/official-arm64.exe",
        "ntDownloadUrl": f"{base}/official-x86.exe",
    }
    win.update(urls)
    return {"Windows": win}


def fake_qr_b64() -> str:
    # Minimal valid PNG payload bytes (not necessarily decodable image; tests only check bytes/base64).
    raw = b"\x89PNG\r\n\x1a\n" + b"FAKEPNGQRDATA"
    return base64.b64encode(raw).decode("ascii")


def fake_png_data_url() -> str:
    return "data:image/png;base64," + fake_qr_b64()


def write_fake_pe(path: Path, payload: bytes = b"MZ-fake-qq-installer") -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(payload)
    return path


def valid_auth(_path: str) -> Dict[str, Any]:
    return {"ok": True, "verified": True, "status": "Valid", "subject": GOOD_SUBJECT, "thumbprint": "ABC",
            "status_message": "Signature verified.", "code": "", "reason": "", "error": ""}


def invalid_auth(_path: str) -> Dict[str, Any]:
    return {"ok": False, "verified": False, "status": "NotSigned", "subject": "", "thumbprint": "",
            "status_message": "No signature", "code": "qq_signature_invalid", "reason": "status_not_valid",
            "error": "Authenticode 状态不是 Valid（NotSigned）"}


def unavailable_auth(_path: str) -> Dict[str, Any]:
    return {"ok": False, "verified": False, "status": "", "subject": "", "thumbprint": "",
            "code": "authenticode_unavailable", "error": "Authenticode 校验不可用：PowerShell 不可用"}


class FakeQQEnv:
    """Controllable fake QQ installation + installer + process snapshot."""

    def __init__(self, tmp_path: Path, version: Optional[str] = "9.9.20", running_pids: Optional[List[int]] = None):
        self.path = tmp_path / "fake_qq" / "QQ.exe"
        self.version = version
        if version:
            write_fake_pe(self.path, b"MZ-fake-qq-9")
        self.running_pids = list(running_pids or [])
        self.installer_calls: List[Tuple[str, float]] = []
        self.installer_return: Optional[Dict[str, Any]] = None
        self.terminate_calls: List[int] = []
        self.after_install_version: Optional[str] = None

    def file_version(self, path: str) -> Dict[str, Any]:
        if not self.version:
            return {"ok": False, "raw": "", "version": "", "error": "not a PE"}
        raw = f"{self.version}.12345"
        return {"ok": True, "raw": raw, "version": main_version(raw), "source": "fake"}

    def pids(self) -> List[int]:
        return list(self.running_pids)

    def installer(self, exe: str, timeout: float = 900.0) -> Dict[str, Any]:
        self.installer_calls.append((exe, float(timeout)))
        if self.installer_return is not None:
            return dict(self.installer_return)
        if self.version is None:
            # Silent install creates QQ at the configured fake path.
            write_fake_pe(self.path, b"MZ-fake-qq-installed")
            self.version = self.after_install_version or "9.9.38"
        elif self.after_install_version:
            self.version = self.after_install_version
        return {"exit_code": 0, "timed_out": False, "started_at": time.time(), "finished_at": time.time(), "error": ""}


def qq_manager_for(home: Path, cfg: Dict[str, Any], fake: FakeQQEnv, *, auth: Any = valid_auth, **kw: Any) -> QQManager:
    # Restrict detection to config qq_path only (never real registry/common QQ installs).
    cfg["qq_path"] = str(fake.path)
    return QQManager(
        home, cfg,
        authenticode_fn=auth,
        file_version_fn=fake.file_version,
        qq_pids_fn=fake.pids,
        installer_runner=fake.installer,
        qq_search_paths=[],
        **kw,
    )


# ---------------------------------------------------------------- QQ: pcConfig / versions


def test_pc_config_parse_and_download_url_choice() -> None:
    parsed = qq_mod.parse_pc_config({
        "Windows": {"version": "9.9.38", "updateDate": "2026-12-16",
                    "ntDownloadX64Url": "https://qqdl.gtimg.cn/x64.exe",
                    "ntDownloadARMUrl": "https://qqdl.gtimg.cn/arm64.exe",
                    "ntDownloadUrl": "https://qqdl.gtimg.cn/x86.exe"},
    })
    assert parsed["ok"] is True and parsed["version"] == "9.9.38" and parsed["update_date"] == "2026-12-16"
    assert parsed["urls"] == {"x64": "https://qqdl.gtimg.cn/x64.exe", "arm64": "https://qqdl.gtimg.cn/arm64.exe", "x86": "https://qqdl.gtimg.cn/x86.exe"}
    assert qq_mod.choose_download(parsed) == {"arch": "x64", "url": "https://qqdl.gtimg.cn/x64.exe"}
    assert qq_mod.choose_download(parsed, "arm64")["arch"] == "arm64"
    assert qq_mod.choose_download(parsed, "x86")["arch"] == "x86"
    no_x64 = {"version": "9.9.38", "urls": {"arm64": "https://a/arm64.exe", "x86": "https://a/x86.exe"}}
    assert qq_mod.choose_download(no_x64) == {"arch": "arm64", "url": "https://a/arm64.exe"}
    only_x86 = {"version": "9.9.38", "urls": {"x86": "https://a/x86.exe"}}
    assert qq_mod.choose_download(only_x86) == {"arch": "x86", "url": "https://a/x86.exe"}
    assert qq_mod.choose_download({"version": "1", "urls": {}}) is None
    assert qq_mod.parse_pc_config({})["ok"] is False
    assert qq_mod.parse_pc_config({"Windows": {"version": ""}})["code"] == "pc_config_invalid"


def test_version_normalization_and_comparison() -> None:
    assert main_version("9.9.38.12345") == "9.9.38"
    assert main_version("9.9.38") == "9.9.38"
    assert main_version("v9.9.38.1") == "9.9.38"
    assert compare_versions("9.9.38", "9.9.38") == 0
    assert compare_versions("9.9.38.1", "9.9.38") == 1
    assert compare_versions("9.9.38", "9.9.38.1") == -1
    assert compare_versions("9.9.39", "9.9.38") == 1
    assert compare_versions("9.9.37.999", "9.9.38") == -1
    assert compare_versions("9.10.0", "9.9.99") == 1
    assert version_ge("9.9.38.12345", "9.9.38") is True
    assert version_ge("9.9.38", "9.9.38.12345") is False
    assert version_ge("9.9.20", "9.9.38") is False
    assert compare_versions("", "1.0.0") == -1


def test_official_download_retries_part_and_sha256_state(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        ms.respond("/pcConfig.json", pc_config_payload(ms.base))
        calls = {"n": 0}
        payload = b"FAKE-QQ-EXE-" * 200

        def flaky(method, body, headers, query):
            calls["n"] += 1
            if calls["n"] <= 2:
                return 503, b""
            return 200, payload, "application/octet-stream"

        ms.route("/official-x64.exe", flaky)
        home = make_home(tmp_path)
        cfg = make_cfg(home, qq_min_bytes=16, qq_retries=2, qq_socket_timeout=2.0, qq_download_timeout=10.0)
        mgr = QQManager(home, cfg, pc_config_urls=[ms.base + "/pcConfig.json"])
        res = mgr.download_qq()
        assert res["ok"] is True and res["source"] == "official" and res["download_source"] == "official"
        assert res["version"] == "9.9.38" and res["selected_version"] == "9.9.38" and res["official_version"] == "9.9.38"
        assert res["file"] == "QQ_9.9.38_win-x64.exe" and res["sha256"] == hashlib.sha256(payload).hexdigest()
        assert calls["n"] == 3 and res["attempts"] >= 1
        dest = home / "downloads" / "QQ_9.9.38_win-x64.exe"
        assert dest.read_bytes() == payload
        assert not list((home / "downloads").glob("*.part*"))
        state = json.loads((home / "state" / "qq_download.json").read_text(encoding="utf-8"))
        assert state["ok"] is True and state["sha256"] == hashlib.sha256(payload).hexdigest() and state["source"] == "official"
        # cached download is reused unless force=True
        res2 = mgr.download_qq()
        assert res2["ok"] is True and res2["reused"] is True and calls["n"] == 3
        res3 = mgr.download_qq(force=True)
        assert res3["ok"] is True and res3["reused"] is False and calls["n"] == 4


def test_official_download_partial_failure_never_promotes_part(tmp_path: Path) -> None:
    class ShortHandler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a: Any) -> None:
            pass

        def do_GET(self) -> None:
            self.send_response(200)
            self.send_header("Content-Length", "100000")
            self.end_headers()
            try:
                self.wfile.write(b"x" * 32)
                self.wfile.flush()
            except Exception:
                pass

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), ShortHandler)
    srv.daemon_threads = True
    th = threading.Thread(target=srv.serve_forever, daemon=True)
    th.start()
    try:
        base = f"http://127.0.0.1:{srv.server_address[1]}"
        home = make_home(tmp_path)
        cfg = make_cfg(home, qq_min_bytes=16, qq_retries=2, qq_socket_timeout=2.0, qq_download_timeout=10.0)
        mgr = QQManager(home, cfg, file_version_fn=lambda p: {"ok": False, "version": ""}, qq_search_paths=[])
        latest = {"ok": True, "version": "9.9.38", "urls": {"x64": base + "/bad.exe"}, "source_url": base}
        res = mgr.download_qq(latest=latest)
        assert res["ok"] is False and res["code"] == "qq_download_failed"
        assert res["official_download_unavailable"] is True and res["partial_discarded"] is True
        assert not (home / "downloads" / "QQ_9.9.38_win-x64.exe").exists()
        assert not list((home / "downloads").glob("*.part*"))
        state = json.loads((home / "state" / "qq_download.json").read_text(encoding="utf-8"))
        assert state["ok"] is False and state["official_download_unavailable"] is True
    finally:
        srv.shutdown()
        srv.server_close()


# ---------------------------------------------------------------- QQ: Authenticode gate


@pytest.mark.parametrize("auth,bad_code", [(invalid_auth, "qq_signature_invalid"), (unavailable_auth, "qq_signature_invalid")])
def test_authenticode_failure_rejects_auto_install_and_keeps_file(tmp_path: Path, auth: Any, bad_code: str) -> None:
    with run_mock_server() as ms:
        ms.respond("/pcConfig.json", pc_config_payload(ms.base))
        payload = b"MZ-FAKE-UNSIGNED-QQ-" * 100
        ms.respond("/official-x64.exe", payload)
        home = make_home(tmp_path)
        cfg = make_cfg(home, qq_min_bytes=16)
        fake = FakeQQEnv(tmp_path, version=None)
        mgr = qq_manager_for(home, cfg, fake, auth=auth, pc_config_urls=[ms.base + "/pcConfig.json"])
        res = mgr.ensure_qq()
        assert res["ok"] is False and res["code"] == bad_code
        assert res["downloaded"] is True and res["action"] == "signature_rejected"
        assert fake.installer_calls == []  # never runs installer
        saved = home / "downloads" / "QQ_9.9.38_win-x64.exe"
        assert saved.is_file() and saved.read_bytes() == payload  # download preserved
        assert res["authenticode"]["ok"] is False
        state = json.loads((home / "state" / "qq_download.json").read_text(encoding="utf-8"))
        assert state["authenticode"]["ok"] is False


def test_authenticode_failure_allowed_only_with_explicit_config(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        ms.respond("/pcConfig.json", pc_config_payload(ms.base))
        ms.respond("/official-x64.exe", b"MZ-FAKE-UNSIGNED-QQ-" * 100)
        home = make_home(tmp_path)
        cfg = make_cfg(home, qq_min_bytes=16, allow_unverified_install=True)
        fake = FakeQQEnv(tmp_path, version=None)
        fake.after_install_version = "9.9.38"
        mgr = qq_manager_for(home, cfg, fake, auth=invalid_auth, pc_config_urls=[ms.base + "/pcConfig.json"])
        res = mgr.ensure_qq()
        assert res["ok"] is True and res["installed"] is True
        assert res["unverified_install"] is True
        assert len(fake.installer_calls) == 1


def test_authenticode_evaluation_rules() -> None:
    good = qq_mod.evaluate_authenticode({"Status": "Valid", "Subject": GOOD_SUBJECT})
    assert good["ok"] is True and good["code"] == ""
    wrong = qq_mod.evaluate_authenticode({"Status": "Valid", "Subject": "CN=Evil Corp"})
    assert wrong["ok"] is False and wrong["reason"] == "signer_not_tencent" and wrong["code"] == "qq_signature_invalid"
    bad = qq_mod.evaluate_authenticode({"Status": "HashMismatch", "Subject": GOOD_SUBJECT})
    assert bad["ok"] is False and bad["reason"] == "status_not_valid"
    # verify_authenticode command shape (mocked subprocess, no real PowerShell)
    captured = {}

    def fake_run(cmd, **kw):
        captured["cmd"] = cmd
        captured["kw"] = kw
        return SimpleNamespace(returncode=0, stdout=json.dumps({"Status": "Valid", "Subject": GOOD_SUBJECT, "Thumbprint": "T", "StatusMessage": "ok"}), stderr="")

    mp = pytest.MonkeyPatch()
    try:
        mp.setattr(qq_mod.subprocess, "run", fake_run)
        res = qq_mod.verify_authenticode(r"C:\tmp\QQ_9.9.38_win-x64.exe")
        assert res["ok"] is True
        cmd = captured["cmd"]
        assert cmd[0] == "powershell" and "-NoProfile" in cmd and "-Command" in cmd
        assert "Get-AuthenticodeSignature" in cmd[-1] and "QQ_9.9.38_win-x64.exe" in cmd[-1]
        assert captured["kw"].get("creationflags") == qq_mod.NO_WINDOW
    finally:
        mp.undo()


# ---------------------------------------------------------------- QQ: ensure / install


def test_ensure_up_to_date_skips_download_and_force_redownloads(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        ms.respond("/pcConfig.json", pc_config_payload(ms.base))
        ms.respond("/official-x64.exe", b"MZ-FAKE-QQ-9.9.38-" * 100)
        home = make_home(tmp_path)
        cfg = make_cfg(home, qq_min_bytes=16)
        fake = FakeQQEnv(tmp_path, version="9.9.39", running_pids=[])
        mgr = qq_manager_for(home, cfg, fake, pc_config_urls=[ms.base + "/pcConfig.json"])
        res = mgr.ensure_qq()
        assert res["ok"] is True and res["action"] == "up_to_date" and res["download_needed"] is False
        assert ms.hits("/official-x64.exe") == [] and fake.installer_calls == []
        # force => re-download and reinstall (no QQ running)
        forced = mgr.ensure_qq(force=True)
        assert forced["ok"] is True and forced["action"] == "installed" and forced["downloaded"] is True
        assert len(ms.hits("/official-x64.exe")) == 1 and len(fake.installer_calls) == 1


def test_ensure_download_only_and_no_install_never_run_installer(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        ms.respond("/pcConfig.json", pc_config_payload(ms.base))
        ms.respond("/official-x64.exe", b"MZ-FAKE-QQ-" * 200)
        home = make_home(tmp_path)
        cfg = make_cfg(home, qq_min_bytes=16)
        fake = FakeQQEnv(tmp_path, version=None)
        mgr = qq_manager_for(home, cfg, fake, pc_config_urls=[ms.base + "/pcConfig.json"])
        dl = mgr.ensure_qq(download_only=True)
        assert dl["ok"] is True and dl["action"] == "downloaded" and dl["install_skipped"] is True
        assert dl["reason"] == "download_only" and dl["pending_install"] is False
        assert fake.installer_calls == [] and dl["downloaded"] is True
        ni = mgr.ensure_qq(no_install=True)
        assert ni["ok"] is True and ni["action"] == "downloaded" and ni["reason"] == "no_install"
        assert fake.installer_calls == []
        # finally default ensure installs (fake installer creates QQ 9.9.38)
        fake.after_install_version = "9.9.38"
        done = mgr.ensure_qq()
        assert done["ok"] is True and done["action"] == "installed" and done["installed"] is True
        assert done["installed_version"] == "9.9.38" and len(fake.installer_calls) == 1
        assert done["install_exit_code"] == 0


def test_running_qq_pending_install_and_force_install_never_kills(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        ms.respond("/pcConfig.json", pc_config_payload(ms.base))
        ms.respond("/official-x64.exe", b"MZ-FAKE-QQ-" * 200)
        home = make_home(tmp_path)
        cfg = make_cfg(home, qq_min_bytes=16)
        fake = FakeQQEnv(tmp_path, version="9.9.20", running_pids=[5576, 9352])
        mgr = qq_manager_for(home, cfg, fake, pc_config_urls=[ms.base + "/pcConfig.json"])
        pending = mgr.ensure_qq()
        assert pending["ok"] is True and pending["action"] == "pending_install"
        assert pending["pending_install"] is True and pending["reason"] == "qq_running"
        assert pending["qq_running"] is True and pending["qq_pids"] == [5576, 9352]
        assert "不会自动安装" in pending["hint"] and "自行退出 QQ" in pending["hint"]
        assert fake.installer_calls == []
        assert (home / "downloads" / "QQ_9.9.38_win-x64.exe").is_file()
        # Explicit --force-install attempts silent install while QQ runs, still no kill.
        fake.after_install_version = "9.9.38"
        forced = mgr.ensure_qq(force_install=True)
        assert forced["ok"] is True and forced["action"] == "installed"
        assert forced["force_install_while_running"] is True and forced["qq_running"] is True
        assert len(fake.installer_calls) == 1 and fake.installer_calls[0][1] == 900.0
        assert fake.terminate_calls == []  # no terminate/kill calls ever
        # pending result again with no --force-install (fresh old QQ state, same download reused)
        fake.version = "9.9.20"
        pending2 = mgr.ensure_qq()
        assert pending2["pending_install"] is True and len(fake.installer_calls) == 1
        assert len(ms.hits("/official-x64.exe")) == 1  # downloaded file reused


def test_install_not_effective_is_reported(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        ms.respond("/pcConfig.json", pc_config_payload(ms.base))
        ms.respond("/official-x64.exe", b"MZ-FAKE-QQ-" * 200)
        home = make_home(tmp_path)
        cfg = make_cfg(home, qq_min_bytes=16)
        fake = FakeQQEnv(tmp_path, version="9.9.20", running_pids=[])
        mgr = qq_manager_for(home, cfg, fake, pc_config_urls=[ms.base + "/pcConfig.json"])
        res = mgr.ensure_qq()  # fake installer returns 0 but QQ stays 9.9.20
        assert res["ok"] is False and res["code"] == "qq_install_not_effective"
        state = json.loads((home / "state" / "qq_install.json").read_text(encoding="utf-8"))
        assert state["code"] == "qq_install_not_effective" and state["exit_code"] == 0


def test_silent_installer_uses_S_900s_and_no_window(monkeypatch) -> None:
    captured: Dict[str, Any] = {}

    def fake_run(args, **kw):
        captured["args"] = args
        captured["kw"] = kw
        return SimpleNamespace(returncode=0)

    monkeypatch.setattr(qq_mod.subprocess, "run", fake_run)
    res = qq_mod.run_silent_installer(r"C:\tmp\QQ_9.9.38_win-x64.exe", timeout=900.0)
    assert res["exit_code"] == 0 and res["timed_out"] is False
    assert captured["args"] == [r"C:\tmp\QQ_9.9.38_win-x64.exe", "/S"]
    assert captured["kw"]["timeout"] == 900.0
    assert captured["kw"]["creationflags"] == qq_mod.NO_WINDOW
    assert captured["kw"]["stdin"] == subprocess.DEVNULL


def test_qq_pid_snapshot_is_pure_win32_no_subprocess(monkeypatch) -> None:
    if not sys.platform.startswith("win"):
        pytest.skip("Win32 only")
    def forbidden(*a: Any, **k: Any):
        raise AssertionError("qq_pids must not spawn tasklist/subprocess")
    monkeypatch.setattr(bridge_win_qr.subprocess, "run", forbidden)
    pids = bridge_win_qr.qq_pids()
    assert isinstance(pids, list)
    assert bridge_win_qr._qq_pids_snapshot() == pids
    procs = bridge_win_qr.qq_processes()
    assert isinstance(procs, list)


# ---------------------------------------------------------------- QQ: GitHub mirror fallback


def configure_mirror(ms: MockServer, entries: List[Tuple[str, bytes, str, str]], *, sums_override: Optional[Dict[str, str]] = None,
                     tag: str = "qq-packages-20260813-1d08f1d4") -> Dict[str, Any]:
    """entries: [(asset_name, bytes, version, arch)] -> release JSON + mock routes."""
    assets: List[Dict[str, Any]] = []
    lines: List[str] = []
    for name, data, version, arch in entries:
        ms.respond(f"/mirror/{name}", data)
        sha = sums_override.get(name, hashlib.sha256(data).hexdigest()) if sums_override else hashlib.sha256(data).hexdigest()
        lines.append(f"{sha}  {name}")
        assets.append({"name": name, "browser_download_url": f"{ms.base}/mirror/{name}", "size": len(data)})
    sums_text = "\n".join(lines) + "\n"
    ms.respond("/mirror/SHA256SUMS.txt", sums_text)
    assets.append({"name": "SHA256SUMS.txt", "browser_download_url": f"{ms.base}/mirror/SHA256SUMS.txt", "size": len(sums_text)})
    assets.append({"name": "SHA256SUMS.txt.minisig", "browser_download_url": f"{ms.base}/mirror/SHA256SUMS.txt.minisig", "size": 0})
    ms.respond("/mirror/SHA256SUMS.txt.minisig", b"fake-minisig")
    release = {"tag_name": tag, "assets": assets}
    ms.respond("/mirror-release", release)
    return release


def test_mirror_asset_selection_prefers_official_then_highest() -> None:
    release = {"tag_name": "qq-packages-test", "assets": [
        {"name": "QQ_9.9.20_260101_x64_01.exe", "browser_download_url": "https://example.invalid/20.exe"},
        {"name": "QQ_9.9.33_260813_x64_01.exe", "browser_download_url": "https://example.invalid/33.exe"},
        {"name": "QQ_9.9.33_260813_arm64_01.exe", "browser_download_url": "https://example.invalid/arm.exe"},
        {"name": "QQ_9.9.33_260813_x86_01.exe", "browser_download_url": "https://example.invalid/x86.exe"},
        {"name": "SHA256SUMS.txt", "browser_download_url": "https://example.invalid/SHA256SUMS.txt"},
        {"name": "README.md", "browser_download_url": "https://example.invalid/README.md"},
    ]}
    parsed = qq_mod.parse_mirror_assets(release)
    assert len(parsed) == 4 and all("README" not in p["name"] for p in parsed)
    sel = qq_mod.select_mirror_asset(release, official_version="9.9.38", preferred="auto")
    assert sel["ok"] is True and sel["chosen"]["version"] == "9.9.33" and sel["chosen"]["arch"] == "x64"
    assert sel["matches_official"] is False and sel["highest"] is True
    assert sel["sums"]["url"] == "https://example.invalid/SHA256SUMS.txt"
    # If the mirror carries the official latest version, prefer it over lower builds.
    release2 = {"tag_name": "t", "assets": release["assets"] + [
        {"name": "QQ_9.9.38_261216_x64_01.exe", "browser_download_url": "https://example.invalid/38.exe"},
    ]}
    sel2 = qq_mod.select_mirror_asset(release2, official_version="9.9.38", preferred="auto")
    assert sel2["chosen"]["version"] == "9.9.38" and sel2["matches_official"] is True
    # arm64 preference and fallback when x64 is absent
    assert qq_mod.select_mirror_asset(release, "9.9.38", "arm64")["chosen"]["arch"] == "arm64"
    no_x64 = {"assets": [a for a in release["assets"] if "x64" not in a["name"]]}
    assert qq_mod.select_mirror_asset(no_x64, "", "auto")["chosen"]["arch"] == "arm64"
    # Highest x64 when preferred is x64 and upper versions exist only for other arch
    rel3 = {"assets": [
        {"name": "QQ_9.9.33_1_x64_01.exe", "browser_download_url": "https://e/33x64.exe"},
        {"name": "QQ_9.9.40_1_arm64_01.exe", "browser_download_url": "https://e/40arm.exe"},
    ]}
    assert qq_mod.select_mirror_asset(rel3, "9.9.38", "auto")["chosen"]["version"] == "9.9.33"


def test_official_403_falls_back_to_mirror_highest_x64_with_authenticode_and_install(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        ms.respond("/pcConfig.json", pc_config_payload(ms.base))
        ms.respond("/official-x64.exe", b"", status=403)
        old_x64 = b"MZ-FAKE-MIRROR-9.9.20-" * 80
        new_x64 = b"MZ-FAKE-MIRROR-9.9.33-" * 160
        arm = b"MZ-FAKE-MIRROR-ARM-" * 80
        x86 = b"MZ-FAKE-MIRROR-X86-" * 80
        configure_mirror(ms, [
            ("QQ_9.9.20_260101_x64_01.exe", old_x64, "9.9.20", "x64"),
            ("QQ_9.9.33_260813_x64_01.exe", new_x64, "9.9.33", "x64"),
            ("QQ_9.9.33_260813_arm64_01.exe", arm, "9.9.33", "arm64"),
            ("QQ_9.9.33_260813_x86_01.exe", x86, "9.9.33", "x86"),
        ])
        home = make_home(tmp_path)
        cfg = make_cfg(home, qq_min_bytes=16, mirror_fallback=True, mirror_release_url=ms.base + "/mirror-release")
        fake = FakeQQEnv(tmp_path, version="9.9.20", running_pids=[])
        fake.after_install_version = "9.9.33"
        auth_calls: List[str] = []

        def auth(path: str) -> Dict[str, Any]:
            auth_calls.append(path)
            return valid_auth(path)

        mgr = qq_manager_for(home, cfg, fake, auth=auth, pc_config_urls=[ms.base + "/pcConfig.json"])
        res = mgr.ensure_qq()
        assert res["ok"] is True and res["action"] == "installed" and res["installed"] is True
        assert res["installed_version"] == "9.9.33"
        assert res["latest_version"] == "9.9.38" and res["selected_version"] == "9.9.33"
        assert res["download_source"] == "mirror" and res["official_download_unavailable"] is True
        assert "403" in res["official_error"] and "镜像" in res["warning"]
        assert res["download"]["file"] == "QQ_9.9.33_win-x64.exe"
        assert res["download"]["asset_name"] == "QQ_9.9.33_260813_x64_01.exe"
        assert res["download"]["sha256"] == hashlib.sha256(new_x64).hexdigest()
        assert res["download"]["source"] == "mirror" and res["download"]["url"] == ms.base + "/mirror/QQ_9.9.33_260813_x64_01.exe"
        assert len(auth_calls) == 1 and auth_calls[0].endswith("QQ_9.9.33_win-x64.exe")
        assert len(fake.installer_calls) == 1
        assert ms.hits("/mirror/QQ_9.9.20_260101_x64_01.exe") == [] and ms.hits("/mirror/QQ_9.9.33_260813_arm64_01.exe") == []
        assert len(ms.hits("/mirror/SHA256SUMS.txt")) == 1
        # Status records official latest vs selected mirror version and download source.
        st = mgr.status()
        assert st["latest_version"] == "9.9.38" and st["selected_version"] == "9.9.33"
        assert st["download_source"] == "mirror" and st["official_download_unavailable"] is True
        assert st["update_available"] is True and st["installed_version"] == "9.9.33"
        assert st["download"]["file"] == "QQ_9.9.33_win-x64.exe" and st["download"]["sha256"] == hashlib.sha256(new_x64).hexdigest()
        # Second ensure: official still 403; mirror pick equals installed => no reinstall, reuse file/checksum.
        res2 = mgr.ensure_qq()
        assert res2["ok"] is True and res2["action"] == "up_to_date" and res2["reason"] == "selected_not_newer"
        assert res2["download_source"] == "mirror" and res2["official_download_unavailable"] is True and res2["install_skipped"] is True
        assert res2["download"]["reused"] is True
        assert len(fake.installer_calls) == 1 and len(ms.hits("/mirror/QQ_9.9.33_260813_x64_01.exe")) == 1  # no 300MB redownload
        assert ms.hits("/mirror/QQ_9.9.20_260101_x64_01.exe") == []


def test_mirror_checksum_mismatch_rejects_and_deletes_download(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        ms.respond("/pcConfig.json", pc_config_payload(ms.base))
        ms.respond("/official-x64.exe", b"", status=403)
        good = b"MZ-FAKE-MIRROR-9.9.33-" * 160
        configure_mirror(ms, [("QQ_9.9.33_260813_x64_01.exe", good, "9.9.33", "x64")],
                         sums_override={"QQ_9.9.33_260813_x64_01.exe": "0" * 64})
        home = make_home(tmp_path)
        cfg = make_cfg(home, qq_min_bytes=16, mirror_fallback=True, mirror_release_url=ms.base + "/mirror-release")
        fake = FakeQQEnv(tmp_path, version="9.9.20", running_pids=[])
        mgr = qq_manager_for(home, cfg, fake, pc_config_urls=[ms.base + "/pcConfig.json"])
        res = mgr.ensure_qq()
        assert res["ok"] is False
        assert res["mirror_code"] == "qq_mirror_checksum_failed" and res["code"] == "qq_mirror_checksum_failed"
        assert res["official_download_unavailable"] is True
        assert fake.installer_calls == [] and fake.terminate_calls == []
        assert not (home / "downloads" / "QQ_9.9.33_win-x64.exe").exists()
        assert not list((home / "downloads").glob("*.part*"))
        assert not list((home / "downloads").glob("QQ_*.exe"))


def test_mirror_sums_missing_rejects(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        ms.respond("/pcConfig.json", pc_config_payload(ms.base))
        ms.respond("/official-x64.exe", b"", status=403)
        good = b"MZ-FAKE-MIRROR-9.9.33-" * 80
        ms.respond("/mirror/QQ_9.9.33_260813_x64_01.exe", good)
        release = {"tag_name": "qq-packages-x", "assets": [
            {"name": "QQ_9.9.33_260813_x64_01.exe", "browser_download_url": ms.base + "/mirror/QQ_9.9.33_260813_x64_01.exe"},
        ]}
        ms.respond("/mirror-release", release)
        home = make_home(tmp_path)
        cfg = make_cfg(home, qq_min_bytes=16, mirror_fallback=True, mirror_release_url=ms.base + "/mirror-release")
        fake = FakeQQEnv(tmp_path, version=None, running_pids=[])
        mgr = qq_manager_for(home, cfg, fake, pc_config_urls=[ms.base + "/pcConfig.json"])
        res = mgr.ensure_qq()
        assert res["ok"] is False and res["mirror_code"] == "qq_mirror_sums_missing"
        assert fake.installer_calls == [] and ms.hits("/mirror/QQ_9.9.33_260813_x64_01.exe") == []
        assert not (home / "downloads" / "QQ_9.9.33_win-x64.exe").exists()


def test_mirror_fallback_disabled_keeps_official_failure(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        ms.respond("/pcConfig.json", pc_config_payload(ms.base))
        ms.respond("/official-x64.exe", b"", status=403)
        home = make_home(tmp_path)
        cfg = make_cfg(home, qq_min_bytes=16, mirror_fallback=False)
        fake = FakeQQEnv(tmp_path, version="9.9.20")
        mgr = qq_manager_for(home, cfg, fake, pc_config_urls=[ms.base + "/pcConfig.json"])
        res = mgr.ensure_qq()
        assert res["ok"] is False and res["code"] == "qq_download_failed"
        assert res["official_download_unavailable"] is True and res["mirror_error"]
        assert ms.hits("/mirror-release") == [] and fake.installer_calls == []


# ---------------------------------------------------------------- NeroNet: helpers


def zip_bytes(entries: Dict[str, Any]) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zf:
        for name, data in entries.items():
            zf.writestr(name, data if isinstance(data, (bytes, bytearray)) else str(data).encode("utf-8"))
    return buf.getvalue()


def good_neronet_zip(version: str = "2.3.3", old: str = "// fresh app") -> bytes:
    return zip_bytes({
        "app/index.mjs": f"{old} {version}\n",
        "native/manifest.json": '{"abi":9}\n',
        "deployment.json": json.dumps({"version": version}),
        "data/SHOULD_NOT_COPY.txt": "never copy data from a fresh archive",
        "downloads/SHOULD_NOT_COPY.bin": b"nope",
    })


def configure_github(ms: MockServer, zip_data: bytes, *, tag: str = "2.3.3", sums_text: Optional[str] = None,
                     zip_name: Optional[str] = None) -> Dict[str, Any]:
    zip_name = zip_name or f"NeroNet-{tag}-win-x64.zip"
    ms.respond(f"/assets/{zip_name}", zip_data)
    sums = sums_text if sums_text is not None else f"{hashlib.sha256(zip_data).hexdigest()}  {zip_name}\n"
    ms.respond("/assets/SHA256SUMS.txt", sums)
    ms.respond("/assets/SHA256SUMS.txt.minisig", "fake-minisig")
    release = {"tag_name": f"v{tag}", "assets": [
        {"name": zip_name, "browser_download_url": f"{ms.base}/assets/{zip_name}"},
        {"name": "SHA256SUMS.txt", "browser_download_url": f"{ms.base}/assets/SHA256SUMS.txt"},
        {"name": "SHA256SUMS.txt.minisig", "browser_download_url": f"{ms.base}/assets/SHA256SUMS.txt.minisig"},
    ]}
    ms.respond("/github-release", release)
    return release


def ok_node(path: Path) -> Any:
    return lambda: {"ok": True, "path": str(path), "version": "v22.11.0", "major": 22}


def fake_node_file(tmp_path: Path) -> Path:
    p = tmp_path / "fake_node.exe"
    p.write_bytes(b"MZ-fake-node")
    return p


# ---------------------------------------------------------------- NeroNet: node detect


def test_node_detection_prefers_config_env_candidates_and_checks_version(tmp_path: Path) -> None:
    node_a = tmp_path / "node_a.exe"
    node_b = tmp_path / "node_b.exe"
    node_a.write_bytes(b"a")
    node_b.write_bytes(b"b")
    calls: List[str] = []

    def fake_probe(path: str) -> Dict[str, Any]:
        calls.append(path)
        return {"ok": True, "path": path, "version": "v22.11.0", "major": 22}

    # explicit/env/config/builtin candidates; PATH fallback
    r = ner_mod.resolve_node(explicit=str(node_a), config_path=str(node_b), env={}, home=tmp_path / "home", package_root=tmp_path, which=lambda n: None, probe=fake_probe)
    assert r["ok"] is True and r["path"] == str(node_a) and calls[-1] == str(node_a)
    r2 = ner_mod.find_node_path(config_path=str(node_b), env={"GALAXY_QQ_BRIDGE_NODE": str(node_a)}, home=tmp_path, package_root=tmp_path, which=lambda n: None)
    assert r2 == str(node_a)
    r3 = ner_mod.find_node_path(config_path=str(node_b), env={}, home=tmp_path, package_root=tmp_path, which=lambda n: None)
    assert r3 == str(node_b)
    builtin = tmp_path / "runtime" / "node" / "node.exe"
    builtin.parent.mkdir(parents=True)
    builtin.write_bytes(b"n")
    assert ner_mod.find_node_path(env={}, home=tmp_path, package_root=tmp_path, which=lambda n: None) == str(builtin)
    # PATH fallback
    path_node = tmp_path / "path_node.exe"
    path_node.write_bytes(b"p")
    assert ner_mod.find_node_path(env={}, home=tmp_path / "none", package_root=tmp_path / "none", which=lambda n: str(path_node) if n == "node" else None) == str(path_node)
    # missing / too old / ok (probe results are injected; no real node needed)
    missing = ner_mod.resolve_node(env={}, home=tmp_path / "none", package_root=tmp_path / "none", which=lambda n: None)
    assert missing["ok"] is False and missing["code"] == "node_missing" and "Node" in missing["error"]
    old = ner_mod.resolve_node(explicit=str(node_a), probe=lambda p: {"ok": False, "code": "node_too_old", "path": p, "version": "v18.19.0", "major": 18, "error": "lower than 20"})
    assert old["ok"] is False and old["code"] == "node_too_old"
    # real probe parses `--version` by running an executable; use python itself? only inject to stay deterministic
    okr = ner_mod.resolve_node(explicit=str(node_a), probe=fake_probe)
    assert okr["ok"] is True and okr["major"] == 22


# ---------------------------------------------------------------- NeroNet: checksum / zip-slip


def test_neronet_sha256_mismatch_rejected(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        good_zip = good_neronet_zip()
        configure_github(ms, good_zip, sums_text=f"{'0' * 64}  NeroNet-2.3.3-win-x64.zip\n")
        home = make_home(tmp_path)
        cfg = make_cfg(home)
        node = fake_node_file(tmp_path)
        mgr = NeroNetManager(home, cfg, node_resolver=ok_node(node), github_api_url=ms.base + "/github-release")
        res = mgr.ensure_neronet()
        assert res["ok"] is False and res["code"] == "neronet_checksum_failed"
        assert not (home / "neronet" / "app" / "index.mjs").exists()
        assert not (home / "downloads" / "neronet" / "NeroNet-2.3.3-win-x64.zip").exists()  # deleted on mismatch
        assert not list((home / "downloads" / "neronet").glob("*.part*"))
        st = mgr.status()
        assert st["installed"] is False and st["update_state"]["state"] == "error"
        assert "SHA256" in st["update_state"]["message"] or "校验" in st["update_state"]["message"]


def test_neronet_zip_slip_rejected_and_first_install_safe(tmp_path: Path) -> None:
    unique = "qq_bridge_zip_slip_escape_9f3a.txt"
    evil_entries = {
        "app/index.mjs": "// evil",
        f"../{unique}": "escaped",
        f"/{unique}": "absolute escaped",
    }
    dest = tmp_path / "extract_dest"
    with pytest.raises(Exception) as ei:
        ner_mod._safe_extract_zip(io.BytesIO(zip_bytes(evil_entries)), dest)
    assert getattr(ei.value, "code", "") == "zip_slip_rejected"
    assert not (tmp_path / unique).exists() and not (Path(tempfile.gettempdir()) / unique).exists()
    # End-to-end: malicious release zip rejected, install dir untouched.
    with run_mock_server() as ms:
        configure_github(ms, zip_bytes(evil_entries))
        home = make_home(tmp_path)
        cfg = make_cfg(home)
        node = fake_node_file(tmp_path)
        mgr = NeroNetManager(home, cfg, node_resolver=ok_node(node), github_api_url=ms.base + "/github-release")
        res = mgr.ensure_neronet()
        assert res["ok"] is False and res["code"] == "zip_slip_rejected"
        assert not (home / "neronet" / "app" / "index.mjs").exists()
        assert not (home / unique).exists() and not (tmp_path / unique).exists()
        assert not (Path(tempfile.gettempdir()) / unique).exists()
        st = mgr.status()
        assert st["update_state"]["state"] == "error" and "zip" in st["update_state"]["message"].lower()
    # Good zip first install: extracts app, ignores data/downloads, records done.
    with run_mock_server() as ms:
        good = good_neronet_zip("2.3.3")
        configure_github(ms, good)
        home = make_home(tmp_path, "home2")
        cfg = make_cfg(home)
        node = fake_node_file(tmp_path)
        mgr = NeroNetManager(home, cfg, node_resolver=ok_node(node), github_api_url=ms.base + "/github-release")
        res = mgr.ensure_neronet()
        assert res["ok"] is True and res["action"] == "installed" and res["installed"] is True
        assert res["installed_version"] == "2.3.3" and res["latest_version"] == "2.3.3"
        assert (home / "neronet" / "app" / "index.mjs").is_file()
        assert (home / "neronet" / "deployment.json").is_file()
        assert not (home / "neronet" / "data" / "SHOULD_NOT_COPY.txt").exists()
        assert not (home / "neronet" / "downloads").exists()
        assert (home / "downloads" / "neronet" / "SHA256SUMS.txt").is_file()
        assert res["download"]["minisig_present"] is True
        st = mgr.status()
        assert st["installed"] is True and st["update_state"]["state"] == "done" and st["update_state"]["progress"] == 100


# ---------------------------------------------------------------- NeroNet: upgrade / node / gate


def test_neronet_existing_install_uses_upgrade_and_preserves_on_failure(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        configure_github(ms, good_neronet_zip("2.3.3"))
        home = make_home(tmp_path)
        install = home / "neronet"
        (install / "app").mkdir(parents=True)
        (install / "app" / "index.mjs").write_text("// old app 2.3.2", encoding="utf-8")
        (install / "data" / "config").mkdir(parents=True)
        (install / "data" / "config" / "local-token").write_text("secret-token-keepme-123", encoding="utf-8")
        (install / "data" / "deployment.json").write_text(json.dumps({"version": "2.3.2"}), encoding="utf-8")
        cfg = make_cfg(home)
        node = fake_node_file(tmp_path)
        calls: List[Tuple[List[str], Dict[str, str]]] = []

        def upgrade_ok(args: List[str], env: Dict[str, str]):
            calls.append((list(args), dict(env)))
            (install / "app" / "index.mjs").write_text("// upgraded 2.3.3", encoding="utf-8")
            (install / "data" / "deployment.json").write_text(json.dumps({"version": "2.3.3"}), encoding="utf-8")
            return SimpleNamespace(returncode=0, stdout="upgrade ok", stderr="")

        mgr = NeroNetManager(home, cfg, node_resolver=ok_node(node), upgrade_runner=upgrade_ok, github_api_url=ms.base + "/github-release")
        res = mgr.ensure_neronet()
        assert res["ok"] is True and res["action"] == "upgraded" and res["installed_version"] == "2.3.3"
        assert len(calls) == 1
        args, env = calls[0]
        assert args == [str(node), "app/index.mjs", "upgrade", str(home / "downloads" / "neronet" / "NeroNet-2.3.3-win-x64.zip")]
        assert env["NERONET_NODE"] == str(node) and env["NERONET_ONEBOT_HTTP_PORT"] == "13010"
        assert (install / "data" / "config" / "local-token").read_text(encoding="utf-8") == "secret-token-keepme-123"  # data preserved
        assert (install / "app" / "index.mjs").read_text(encoding="utf-8") == "// upgraded 2.3.3"
        st = mgr.status()
        assert st["installed"] is True and st["installed_version"] == "2.3.3" and st["update_available"] is False
        assert st["update_state"]["state"] == "done" and st["update_state"]["progress"] == 100
        # Second ensure: up_to_date and no upgrade call.
        res2 = mgr.ensure_neronet()
        assert res2["ok"] is True and res2["action"] == "up_to_date" and len(calls) == 1

    # Upgrade failure keeps the old install and data intact (no destructive fallback).
    with run_mock_server() as ms:
        configure_github(ms, good_neronet_zip("2.3.3"))
        home = make_home(tmp_path, "home_fail")
        install = home / "neronet"
        (install / "app").mkdir(parents=True)
        (install / "app" / "index.mjs").write_text("// old app 2.3.2", encoding="utf-8")
        (install / "data" / "config").mkdir(parents=True)
        (install / "data" / "config" / "local-token").write_text("secret-token-keepme-123", encoding="utf-8")
        (install / "data" / "deployment.json").write_text(json.dumps({"version": "2.3.2"}), encoding="utf-8")
        cfg = make_cfg(home)
        node = fake_node_file(tmp_path)
        fail_calls = {"n": 0}

        def upgrade_fail(args: List[str], env: Dict[str, str]):
            fail_calls["n"] += 1
            return SimpleNamespace(returncode=1, stdout="", stderr="upgrade rejected")

        mgr = NeroNetManager(home, cfg, node_resolver=ok_node(node), upgrade_runner=upgrade_fail, github_api_url=ms.base + "/github-release")
        res = mgr.ensure_neronet()
        assert res["ok"] is False and res["code"] == "neronet_upgrade_failed" and fail_calls["n"] == 1
        assert (install / "app" / "index.mjs").read_text(encoding="utf-8") == "// old app 2.3.2"  # old app retained
        assert (install / "data" / "config" / "local-token").read_text(encoding="utf-8") == "secret-token-keepme-123"
        st = mgr.status()
        assert st["installed_version"] == "2.3.2" and st["update_state"]["state"] == "error"
        assert "保留" in st["update_state"]["message"] or "回退" in st["update_state"]["message"]


def test_neronet_node_missing_blocks_ensure_and_start(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        home = make_home(tmp_path)
        cfg = make_cfg(home)
        def missing() -> Dict[str, Any]:
            return {"ok": False, "code": "node_missing", "error": "未找到 Node.js (>=20)。请安装 Node.js 20+ 或设置 node_path / GALAXY_QQ_BRIDGE_NODE；本程序不打包也不下载 Node。"}
        mgr = NeroNetManager(home, cfg, node_resolver=missing, github_api_url=ms.base + "/github-release")
        res = mgr.ensure_neronet()
        assert res["ok"] is False and res["code"] == "node_missing" and "Node" in res["error"]
        assert res["action"] == "node_unavailable" and ms.hits() == []  # no network attempted without Node
        assert (home / "neronet" / "app" / "index.mjs").exists() is False
        # start also refuses cleanly when Node is missing (even with installed tree)
        (home / "neronet" / "app").mkdir(parents=True)
        (home / "neronet" / "app" / "index.mjs").write_text("// app", encoding="utf-8")
        st = mgr.start_bridge()
        assert st["ok"] is False and st["code"] == "node_missing"


def test_injection_gate_default_standby_and_confirm_only(tmp_path: Path, monkeypatch) -> None:
    home = make_home(tmp_path)
    (home / "neronet" / "app").mkdir(parents=True)
    (home / "neronet" / "app" / "index.mjs").write_text("// app", encoding="utf-8")
    (home / "neronet" / "deployment.json").write_text(json.dumps({"version": "2.3.3"}), encoding="utf-8")
    cfg = make_cfg(home, allow_port_conflict=True)
    node = fake_node_file(tmp_path)
    monkeypatch.setenv("QQ_BRIDGE_ADMIN_KEY", "bridge-admin-secret-xyz")
    spawns: List[Tuple[List[str], Dict[str, str]]] = []

    def spawn(args: List[str], env: Dict[str, str]):
        spawns.append((list(args), dict(env)))
        return SimpleNamespace(pid=4000 + len(spawns))

    mgr = NeroNetManager(
        home, cfg, node_resolver=ok_node(node), spawn_fn=spawn,
        pid_alive_fn=lambda pid: False, port_in_use_fn=lambda port: False,
        qq_processes_fn=lambda: [{"pid": 111, "w": 300, "h": 400}, {"pid": 222, "w": 1000, "h": 700}],
        qq_pids_fn=lambda: [111, 222],
    )
    # default: standby with -AdminPid of the main QQ (largest window), NO -BotPid
    r1 = mgr.start_bridge()
    assert r1["ok"] is True and r1["mode"] == "standby_admin_excluded"
    assert r1["admin_pid"] == 222 and r1["bot_pid_injected"] is None
    args1, env1 = spawns[0]
    assert "-AdminPid" in args1 and args1[args1.index("-AdminPid") + 1] == "222"
    assert "-BotPid" not in args1
    assert r1["onebot"]["code"] == "account_not_bound"
    assert "QQ_BRIDGE_ADMIN_KEY" not in env1  # bridge admin key never passed to child node
    assert env1["NERONET_NODE"] == str(node) and env1["NERONET_ONEBOT_HTTP_PORT"] == "13010"
    # explicit admin pid only, still standby
    r2 = mgr.start_bridge(admin_pid=111)
    assert r2["ok"] is True and r2["admin_pid"] == 111 and "-BotPid" not in r2["args"]
    # bot_pid without explicit confirm is rejected and never spawns
    before = len(spawns)
    for bad in (mgr.start_bridge(bot_pid=333), mgr.start_bridge(bot_pid=333, confirm_inject=False)):
        assert bad["ok"] is False and bad["code"] == "inject_confirm_required"
        assert "-BotPid" not in " ".join(bad.get("args") or [])
    assert len(spawns) == before
    # confirm true + bot_pid => -BotPid
    r3 = mgr.start_bridge(bot_pid=333, confirm_inject=True)
    assert r3["ok"] is True and r3["mode"] == "confirmed_bot_pid" and r3["bot_pid_injected"] == 333
    args3 = r3["args"]
    assert args3[args3.index("-BotPid") + 1] == "333"
    assert "-AdminPid" not in args3
    # confirm true + bot_pid + admin_pid => both
    r4 = mgr.start_bridge(bot_pid=333, admin_pid=111, confirm_inject=True)
    assert r4["args"][r4["args"].index("-BotPid") + 1] == "333" and r4["args"][r4["args"].index("-AdminPid") + 1] == "111"
    # confirm true without bot_pid remains standby without -BotPid
    r5 = mgr.start_bridge(confirm_inject=True)
    assert "-BotPid" not in r5["args"] and r5["mode"] in ("standby", "standby_admin_excluded")
    # invalid pid rejected
    assert mgr.start_bridge(admin_pid=0)["code"] == "invalid_pid"
    assert mgr.start_bridge(bot_pid=-1, confirm_inject=True)["code"] == "invalid_pid"
    # no QQ => standby without -AdminPid/-BotPid
    mgr2 = NeroNetManager(home, cfg, node_resolver=ok_node(node), spawn_fn=lambda a, e: SimpleNamespace(pid=5001),
                          pid_alive_fn=lambda pid: False, port_in_use_fn=lambda port: False,
                          qq_processes_fn=lambda: [], qq_pids_fn=lambda: [])
    r6 = mgr2.start_bridge()
    assert r6["ok"] is True and r6["mode"] == "standby" and "-AdminPid" not in r6["args"] and "-BotPid" not in r6["args"]


def test_start_port_conflict_refuses_and_owned_already_running(tmp_path: Path) -> None:
    home = make_home(tmp_path)
    (home / "neronet" / "app").mkdir(parents=True)
    (home / "neronet" / "app" / "index.mjs").write_text("// app", encoding="utf-8")
    node = fake_node_file(tmp_path)
    spawns: List[List[str]] = []
    term: List[int] = []

    def spawn(args, env):
        spawns.append(list(args))
        return SimpleNamespace(pid=4242)

    # conflict => refuse before spawn/configure; existing occupant untouched
    cfg = make_cfg(home, allow_port_conflict=False)
    mgr = NeroNetManager(home, cfg, node_resolver=ok_node(node), spawn_fn=spawn,
                         pid_alive_fn=lambda pid: False, terminate_pid_fn=lambda pid: term.append(pid) or True,
                         port_in_use_fn=lambda port: port == 13010,
                         qq_processes_fn=lambda: [{"pid": 5576, "w": 900, "h": 600}], qq_pids_fn=lambda: [5576])
    r = mgr.start_bridge()
    assert r["ok"] is False and r["code"] == "port_in_use"
    assert r["conflicts"] == [{"name": "onebot_http_port", "port": 13010}]
    assert "不会结束现有进程" in r["error"] and "5576" in r["hint"]
    assert spawns == [] and term == []
    # WS port conflict is detected too (default onebot_ws_port=13011)
    mgr_ws = NeroNetManager(home, cfg, node_resolver=ok_node(node), spawn_fn=spawn,
                            pid_alive_fn=lambda pid: False, terminate_pid_fn=lambda pid: term.append(pid) or True,
                            port_in_use_fn=lambda port: port == 13011,
                            qq_processes_fn=lambda: [], qq_pids_fn=lambda: [])
    r_ws = mgr_ws.start_bridge()
    assert r_ws["ok"] is False and r_ws["code"] == "port_in_use"
    assert r_ws["conflicts"] == [{"name": "onebot_ws_port", "port": 13011}]
    assert spawns == [] and term == []
    # allow_port_conflict => proceeds
    cfg2 = make_cfg(home, allow_port_conflict=True)
    mgr2 = NeroNetManager(home, cfg2, node_resolver=ok_node(node), spawn_fn=spawn,
                          pid_alive_fn=lambda pid: False, terminate_pid_fn=lambda pid: term.append(pid) or True,
                          port_in_use_fn=lambda port: True,
                          qq_processes_fn=lambda: [{"pid": 5576, "w": 900, "h": 600}], qq_pids_fn=lambda: [5576])
    r2 = mgr2.start_bridge()
    assert r2["ok"] is True and r2["pid"] == 4242 and len(spawns) == 1 and term == []
    # owned process alive and verified => already_running, no duplicate spawn
    spawns2: List[List[str]] = []
    mgr3 = NeroNetManager(home, cfg2, node_resolver=ok_node(node),
                          spawn_fn=lambda a, e: spawns2.append(a) or SimpleNamespace(pid=9999),
                          pid_alive_fn=lambda pid: pid == 4242, process_image_path_fn=lambda pid: str(node) if pid == 4242 else "",
                          port_in_use_fn=lambda port: True)
    r3 = mgr3.start_bridge()
    assert r3["ok"] is True and r3.get("already_running") is True and r3["pid"] == 4242 and spawns2 == []


def test_stop_only_owned_and_verifies_ownership(tmp_path: Path) -> None:
    home = make_home(tmp_path)
    install = home / "neronet"
    (install / "app").mkdir(parents=True)
    (install / "app" / "index.mjs").write_text("// app", encoding="utf-8")
    node = fake_node_file(tmp_path)
    cfg = make_cfg(home, allow_port_conflict=True)
    (home / "state").mkdir(parents=True)
    runtime = {
        "owned": [
            {"pid": 4242, "node_path": str(node), "args": [str(node), "app/index.mjs", "start", "-AdminPid", "222"], "cwd": str(install), "mode": "standby_admin_excluded", "started_at": time.time()},
            {"pid": 5577, "node_path": str(node), "args": [str(node), "app/index.mjs", "start"], "cwd": str(install), "mode": "standby", "started_at": time.time()},
        ],
        "last_start": {"bot_pid": None, "admin_pid": 222, "mode": "standby_admin_excluded", "confirm_inject": False},
        "args": [str(node), "app/index.mjs", "start", "-AdminPid", "222"],
    }
    (home / "state" / "runtime.json").write_text(json.dumps(runtime), encoding="utf-8")
    terminated: List[int] = []
    alive = {4242: True, 5577: True, 5576: True, 4999: False}
    images = {4242: str(node), 5577: "C:/QQ/QQ.exe", 5576: "C:/OtherNeroNet/node.exe"}
    mgr = NeroNetManager(home, cfg, node_resolver=ok_node(node),
                         pid_alive_fn=lambda pid: bool(alive.get(pid, False)),
                         process_image_path_fn=lambda pid: images.get(pid, ""),
                         terminate_pid_fn=lambda pid: terminated.append(pid) or True)
    res = mgr.stop_bridge()
    assert res["ok"] is False and res["stopped"] == [4242] and terminated == [4242]
    assert any(f["pid"] == 5577 and f["code"] == "ownership_unverified" for f in res["failed"])
    assert 5576 not in terminated and 5576 not in [x["pid"] for x in res["checked"]]  # external never touched
    assert res["remaining"] == [5577]
    st = json.loads((home / "state" / "runtime.json").read_text(encoding="utf-8"))
    assert [e["pid"] for e in st["owned"]] == [5577]
    # dead owned pid is cleared without any terminate call
    rt2 = {"owned": [{"pid": 4999, "node_path": str(node), "args": [str(node), "app/index.mjs", "start"]}]}
    (home / "state" / "runtime.json").write_text(json.dumps(rt2), encoding="utf-8")
    terminated2: List[int] = []
    mgr2 = NeroNetManager(home, cfg, node_resolver=ok_node(node), pid_alive_fn=lambda pid: bool(alive.get(pid, False)),
                          process_image_path_fn=lambda pid: images.get(pid, ""), terminate_pid_fn=lambda pid: terminated2.append(pid) or True)
    res2 = mgr2.stop_bridge()
    assert res2["ok"] is True and res2["stopped"] == [] and terminated2 == []
    # nothing owned => safe no-op
    mgr3 = NeroNetManager(home, cfg, node_resolver=ok_node(node), terminate_pid_fn=lambda pid: terminated2.append(pid) or True)
    res3 = mgr3.stop_bridge()
    assert res3["ok"] is True and res3["stopped"] == [] and terminated2 == []


# ---------------------------------------------------------------- OneBot tokens / call / probe


def test_configure_onebot_writes_private_config_without_leaking_tokens(tmp_path: Path, monkeypatch) -> None:
    home = make_home(tmp_path)
    install = home / "neronet"
    (install / "data").mkdir(parents=True)
    (install / "data" / "account-binding.json").write_text(json.dumps({"uin": "12345678"}), encoding="utf-8")
    # Existing NeroNet config with a ws-default node: configure must move it to 13011/loopback.
    (install / "data" / "config").mkdir(parents=True)
    (install / "data" / "config" / "onebot_12345678.json").write_text(json.dumps({
        "networks": {"httpServers": [], "wsServers": [{"name": "ws-default", "host": "0.0.0.0", "port": 3000}],
                     "httpClients": [], "wsClients": []},
        "statusCommand": {}, "messageFormat": "array",
    }), encoding="utf-8")
    cfg = make_cfg(home)
    mgr = NeroNetManager(home, cfg, github_api_url="http://127.0.0.1:1/unused")
    chmods: List[Tuple[str, int]] = []
    real_chmod = os.chmod

    def recording_chmod(p: Any, mode: int) -> None:
        chmods.append((str(p), int(mode)))
        real_chmod(p, mode)

    monkeypatch.setattr(os, "chmod", recording_chmod)
    res = mgr.configure_onebot(restart=False)
    assert res["ok"] is True and res["onebot_configured"] is True and res["uin_present"] is True
    assert res["http_port"] == 13010 and res["ws_port"] == 13011 and res["post_url"] == "http://127.0.0.1:18095/onebot"
    assert res["restart"]["attempted"] is False and "config_file" not in res
    cfg_dir = install / "data" / "config"
    galaxy = (cfg_dir / "galaxy-onebot-token").read_text(encoding="utf-8").strip()
    local = (cfg_dir / "local-token").read_text(encoding="utf-8").strip()
    assert len(galaxy) >= 32 and len(local) >= 32 and galaxy != local
    dumped = json.dumps(res, ensure_ascii=False)
    assert galaxy not in dumped and local not in dumped and "accessToken" not in dumped
    onebot_cfg = json.loads((cfg_dir / "onebot_12345678.json").read_text(encoding="utf-8"))
    srv = onebot_cfg["networks"]["httpServers"][0]
    assert srv["name"] == "http-default" and srv["host"] == "127.0.0.1" and srv["port"] == 13010 and srv["accessToken"] == galaxy
    ws = onebot_cfg["networks"]["wsServers"][0]
    assert ws["name"] == "ws-default" and ws["port"] == 13011 and ws["host"] == "127.0.0.1"
    client = next(c for c in onebot_cfg["networks"]["httpClients"] if c["name"] == "galaxy-phone")
    assert client["url"] == "http://127.0.0.1:18095/onebot" and "accessToken" not in client
    assert any(m == 0o600 and "galaxy-onebot-token" in p for p, m in chmods)
    assert any(m == 0o600 and "local-token" in p for p, m in chmods)
    assert any(m == 0o600 and "onebot_12345678.json" in p for p, m in chmods)
    # account not bound -> no tokens/config written for a second home
    home2 = make_home(tmp_path, "home2")
    mgr2 = NeroNetManager(home2, make_cfg(home2))
    nb = mgr2.configure_onebot(restart=False)
    assert nb["ok"] is False and nb["code"] == "account_not_bound"


def test_onebot_call_and_probe_use_private_tokens_without_leaking(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        port = ms.srv.server_address[1]
        galaxy = "galaxy-token-abcdef1234567890"
        local = "local-token-abcdef1234567890"
        seen: List[Dict[str, Any]] = []

        def status_fn(method, body, headers, query):
            seen.append(headers)
            if headers.get("authorization") != f"Bearer {galaxy}":
                return 401, {"status": "failed", "retcode": 1403}
            return 200, {"status": "ok", "retcode": 0, "data": {"online": True}}

        def login_fn(method, body, headers, query):
            if headers.get("authorization") != f"Bearer {galaxy}":
                return 401, {"status": "failed", "retcode": 1403}
            return 200, {"status": "ok", "retcode": 0, "data": {"user_id": 10001, "nickname": "bridge-bot"}}

        def send_fn(method, body, headers, query):
            if headers.get("authorization") != f"Bearer {galaxy}":
                return 401, {"status": "failed", "retcode": 1403}
            payload = json.loads(body.decode("utf-8"))
            assert payload["user_id"] == 123 and payload["message"][0]["type"] == "text"
            return 200, {"status": "ok", "retcode": 0, "data": {"message_id": 42}}

        ms.route("/get_status", status_fn)
        ms.route("/get_login_info", login_fn)
        ms.route("/send_private_msg", send_fn)

        home = make_home(tmp_path)
        cfg = make_cfg(home, onebot_http_port=port)
        cfg_dir = home / "neronet" / "data" / "config"
        cfg_dir.mkdir(parents=True)
        (cfg_dir / "galaxy-onebot-token").write_text(galaxy, encoding="utf-8")
        (cfg_dir / "local-token").write_text(local, encoding="utf-8")
        mgr = NeroNetManager(home, cfg)
        res = mgr.onebot_call("send_private_msg", {"user_id": 123, "message": [{"type": "text", "data": {"text": "你好"}}]})
        assert res["ok"] is True and res["status"] == "ok" and res["data"]["message_id"] == 42
        dumped = json.dumps(res, ensure_ascii=False)
        assert galaxy not in dumped and local not in dumped
        probe = mgr.onebot_probe()
        assert probe["reachable"] is True and probe["online"] is True and probe["self_id"] == "10001" and probe["authenticated"] is True
        assert galaxy not in json.dumps(probe) and local not in json.dumps(probe)
        assert seen and all(h.get("authorization") == f"Bearer {galaxy}" for h in seen)
        assert ms.hits("/send_private_msg")[0]["headers"]["authorization"] == f"Bearer {galaxy}"
        # invalid action never hits network
        bad = mgr.onebot_call("../get_status", {})
        assert bad["ok"] is False and bad["code"] == "invalid_action"

    # All tokens wrong -> auth failed after trying both tokens, still no token leak.
    with run_mock_server() as ms:
        port = ms.srv.server_address[1]
        ms.route("/get_status", lambda m, b, h, q: (401, {"status": "failed", "retcode": 1403}))
        home = make_home(tmp_path, "home_wrong")
        cfg = make_cfg(home, onebot_http_port=port)
        cfg_dir = home / "neronet" / "data" / "config"
        cfg_dir.mkdir(parents=True)
        (cfg_dir / "galaxy-onebot-token").write_text("wrong-token-galaxy-123456", encoding="utf-8")
        (cfg_dir / "local-token").write_text("wrong-token-local-1234567", encoding="utf-8")
        mgr = NeroNetManager(home, cfg)
        res = mgr.onebot_call("get_status", {})
        assert res["ok"] is False and res["status"] == "failed" and res["code"] == "onebot_auth_failed" and res["retcode"] == 1403
        assert len(ms.hits("/get_status")) == 2
        assert "wrong-token" not in json.dumps(res)
        probe = mgr.onebot_probe()
        assert probe["reachable"] is False and probe["authenticated"] is False and probe["code"] == "onebot_auth_failed"
        assert "wrong-token" not in json.dumps(probe)

    # Missing tokens -> explicit error, no network call.
    with run_mock_server() as ms:
        port = ms.srv.server_address[1]
        home = make_home(tmp_path, "home_none")
        cfg = make_cfg(home, onebot_http_port=port)
        mgr = NeroNetManager(home, cfg)
        res = mgr.onebot_call("get_status", {})
        assert res["ok"] is False and res["code"] == "onebot_token_missing" and res["status"] == "failed"
        assert ms.hits() == []
        probe = mgr.onebot_probe()
        assert probe["reachable"] is False and probe["code"] == "onebot_token_missing"


# ---------------------------------------------------------------- Bridge HTTP helpers / stubs


def free_port() -> int:
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])
    finally:
        s.close()


@contextlib.contextmanager
def serve_bridge(service: BridgeService):
    httpd = create_server("127.0.0.1", 0, service)
    port = int(httpd.server_address[1])
    th = threading.Thread(target=httpd.serve_forever, daemon=True)
    th.start()
    try:
        yield f"http://127.0.0.1:{port}", port
    finally:
        httpd.shutdown()
        httpd.server_close()


def api(base: str, method: str, path: str, body: Any = None, headers: Optional[Dict[str, str]] = None, timeout: float = 15.0) -> Tuple[int, Any, str]:
    data = None
    hdrs = {"Accept": "application/json"}
    if body is not None:
        if isinstance(body, (bytes, bytearray)):
            data = bytes(body)
            hdrs.setdefault("Content-Type", "application/json")
        elif isinstance(body, str):
            data = body.encode("utf-8")
            hdrs.setdefault("Content-Type", "application/json")
        else:
            data = json.dumps(body, ensure_ascii=False).encode("utf-8")
            hdrs.setdefault("Content-Type", "application/json")
    if headers:
        hdrs.update(headers)
    req = urllib.request.Request(base + path, data=data, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read()
            try:
                parsed = json.loads(raw.decode("utf-8")) if raw else {}
            except Exception:
                parsed = raw
            return r.status, parsed, raw.decode("utf-8", errors="replace")
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            parsed = json.loads(raw.decode("utf-8")) if raw else {}
        except Exception:
            parsed = raw
        return e.code, parsed, raw.decode("utf-8", errors="replace")


class StubQQ:
    def __init__(self, ensure_result: Optional[Dict[str, Any]] = None) -> None:
        self.calls: List[Tuple[str, Dict[str, Any]]] = []
        self.ensure_result = ensure_result or {
            "ok": True, "action": "up_to_date", "pending_install": False, "latest_version": "9.9.38",
            "selected_version": "9.9.33", "download_source": "mirror", "official_download_unavailable": True,
            "warning": "mirror warning", "installed": True, "installed_version": "9.9.33",
        }

    def status(self) -> Dict[str, Any]:
        return {"ok": True, "installed": True, "installed_version": "9.9.33", "latest_version": "9.9.38",
                "version": "9.9.33", "path": "X:/QQ/QQ.exe", "running": False, "qq_pids": [],
                "download_source": "mirror", "selected_version": "9.9.33", "official_download_unavailable": True,
                "download": {"ok": True, "source": "mirror", "selected_version": "9.9.33", "file": "QQ_9.9.33_win-x64.exe"},
                "update_available": True}

    def ensure_qq(self, **kw: Any) -> Dict[str, Any]:
        self.calls.append(("ensure_qq", kw))
        return dict(self.ensure_result)

    def download_qq(self, **kw: Any) -> Dict[str, Any]:
        self.calls.append(("download_qq", kw))
        return {"ok": True, "source": "official", "version": "9.9.38", "arch": kw.get("arch") or "x64", "reused": False}

    def _emit(self, **kw: Any) -> Dict[str, Any]:
        self.calls.append(("start_bridge", kw))
        return {"ok": True, "mode": "standby_admin_excluded" if kw.get("bot_pid") is None else "confirmed_bot_pid",
                "pid": 9001, "admin_pid": kw.get("admin_pid"), "bot_pid_injected": kw.get("bot_pid"),
                "args": ["node.exe", "app/index.mjs", "start"] + (["-BotPid", str(kw["bot_pid"])] if kw.get("bot_pid") is not None else [])}

    start_bridge = _emit


class StubNer:
    onebot_http_port = 13010
    onebot_ws_port = 13011
    webui_port = 15099
    onebot_post_url = "http://127.0.0.1:18095/onebot"
    onebot_configured = True

    def __init__(self) -> None:
        self.calls: List[Tuple[str, Any]] = []

    def status(self) -> Dict[str, Any]:
        return {"installed": True, "install_dir": "H:/neronet", "installed_version": "2.3.3", "latest_version": "2.3.3",
                "latest_error": "", "update_available": False, "update_state": {"state": "done", "progress": 100, "message": "ok", "log_tail": []},
                "bridge_running": False, "owned_processes": [], "webui_port": 15099, "webui_url": "", "webui_reachable": False,
                "readiness": {}, "onebot_http": {"reachable": False, "online": False, "authenticated": False},
                "onebot_configured": True, "onebot_http_port": 13010, "onebot_ws_port": 13011,
                "onebot_post_url": "http://127.0.0.1:18095/onebot", "node": {"ok": True, "version": "v22.11.0"}, "node_path": "H:/node/node.exe",
                "node_ok": True, "node_error": "", "download": {}, "paths": {}, "native_facts": {"a": "b"}}

    def ensure_neronet(self, download_only: bool = False) -> Dict[str, Any]:
        self.calls.append(("ensure_neronet", {"download_only": download_only}))
        return {"ok": True, "action": "up_to_date", "installed": True, "installed_version": "2.3.3", "latest_version": "2.3.3"}

    def install_or_update(self, background: bool = True, download_only: bool = False) -> Dict[str, Any]:
        self.calls.append(("install_or_update", {"background": background, "download_only": download_only}))
        return {"ok": True, "started": True, "update": {"state": "downloading", "progress": 0, "message": "started", "log_tail": []}}

    def start_bridge(self, bot_pid=None, admin_pid=None, confirm_inject=False, _skip_configure=False) -> Dict[str, Any]:
        self.calls.append(("start_bridge", {"bot_pid": bot_pid, "admin_pid": admin_pid, "confirm_inject": confirm_inject}))
        return {"ok": True, "mode": "standby_admin_excluded" if bot_pid is None else "confirmed_bot_pid", "pid": 9001, "admin_pid": admin_pid, "bot_pid_injected": bot_pid, "args": []}

    def stop_bridge(self) -> Dict[str, Any]:
        self.calls.append(("stop_bridge", {}))
        return {"ok": True, "stopped": [], "failed": [], "checked": [], "remaining": [], "message": "no owned"}

    def configure_onebot(self, best_effort=True, restart=None) -> Dict[str, Any]:
        self.calls.append(("configure_onebot", {"best_effort": best_effort, "restart": restart}))
        return {"ok": True, "onebot_configured": True, "uin_present": True, "http_port": 13010, "post_url": self.onebot_post_url}

    def onebot_call(self, action: str, params=None, timeout: float = 5.0) -> Dict[str, Any]:
        self.calls.append(("onebot_call", {"action": action, "params": params, "timeout": timeout}))
        return {"ok": True, "status": "ok", "retcode": 0, "data": {"message_id": 77}}

    def onebot_probe(self) -> Dict[str, Any]:
        self.calls.append(("onebot_probe", {}))
        return {"reachable": True, "online": True, "authenticated": True, "self_id": "10001", "code": "", "configured": True}


class StubWinQR:
    def __init__(self, qr_result: Optional[Dict[str, Any]] = None) -> None:
        self.qr_calls: List[Any] = []
        self.open_calls = 0
        self.qr_result = qr_result if qr_result is not None else {"ok": True, "mode": "qq_window_capture", "hwnd": 777, "width": 380, "height": 620, "title": "QQ", "qr_image_data_url": fake_png_data_url(), "likely_logged_in": False}

    def get_qq_qr(self, hwnd=None) -> Dict[str, Any]:
        self.qr_calls.append(hwnd)
        return dict(self.qr_result)

    def open_official_qq(self) -> Dict[str, Any]:
        self.open_calls += 1
        return {"ok": True, "launched": True, "pid": 4321, "path": "X:/QQ/QQ.exe"}


def stub_service(tmp_path: Path, **cfg_kw: Any):
    home = make_home(tmp_path)
    qq = StubQQ()
    ner = StubNer()
    qr = StubWinQR()
    cfg = make_cfg(home, **cfg_kw)
    service = BridgeService(home, cfg, qq_manager=qq, neronet_manager=ner, win_qr_module=qr)
    return service, qq, ner, qr, home, cfg


# ---------------------------------------------------------------- Bridge HTTP API


def test_bridge_http_routes_and_flag_mapping(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        ms.respond("/ingest", {"ok": True})
        service, qq, ner, qr, home, cfg = stub_service(tmp_path, default_admin_pid=222, ingest_url=ms.base + "/ingest", hub_url=ms.base)
        with serve_bridge(service) as (base, _port):
            code, d, _ = api(base, "GET", "/health")
            assert code == 200 and d["ok"] is True and d["service"] == "galaxy-qq-bridge" and d["version"] == "1.0.0"
            assert "home" not in d and "token" not in json.dumps(d).lower()
            code, st, _ = api(base, "GET", "/status")
            assert code == 200 and st["ok"] is True and st["qq"]["download_source"] == "mirror"
            code, cst, _ = api(base, "GET", "/qq/status")
            assert code == 200 and cst["ok"] is True and cst["installed_version"] == "2.3.3" and cst["bridge"]["qq"]["selected_version"] == "9.9.33"
            code, obs, _ = api(base, "GET", "/onebot/status")
            assert code == 200 and obs["ok"] is True and obs["online"] is True and obs["self_id"] == "10001" and obs["http_port"] == 13010
            # QR route passes hwnd and returns image data
            code, q, _ = api(base, "GET", "/qq/qr?hwnd=123")
            assert code == 200 and q["ok"] is True and q["qr_image_data_url"].startswith("data:image/png;base64,") and qr.qr_calls == [123]
            # ensure maps flags and surfaces top-level source/pending fields
            code, en, _ = api(base, "POST", "/ensure", {"download_only": True, "no_install": False, "force": True, "force_install": True, "arch": "arm64"})
            assert code == 200 and en["ok"] is True
            assert qq.calls[-1] == ("ensure_qq", {"force": True, "download_only": True, "no_install": False, "force_install": True, "arch": "arm64"})
            assert ner.calls[-1] == ("ensure_neronet", {"download_only": True})
            assert en["latest_version"] == "9.9.38" and en["selected_version"] == "9.9.33" and en["download_source"] == "mirror"
            assert en["official_download_unavailable"] is True and en["pending_install"] is False and en["warning"] == "mirror warning"
            # /qq/download, /qq/install
            code, dl, _ = api(base, "POST", "/qq/download", {"force": True, "arch": "arm64"})
            assert code == 200 and dl["ok"] is True and qq.calls[-1] == ("download_qq", {"force": True, "arch": "arm64"})
            code, qi, _ = api(base, "POST", "/qq/install", {"force_install": True})
            assert code == 200 and qi["ok"] is True and qq.calls[-1][0] == "ensure_qq" and qq.calls[-1][1]["force_install"] is True
            # start: default admin from serve --admin-pid; confirm strict true only
            code, s0, _ = api(base, "POST", "/qq/start", {})
            assert code == 200 and s0["ok"] is True and ner.calls[-1] == ("start_bridge", {"bot_pid": None, "admin_pid": 222, "confirm_inject": False})
            code, s1, _ = api(base, "POST", "/qq/start", {"bot_pid": 333, "admin_pid": 111, "confirm_inject": True})
            assert ner.calls[-1] == ("start_bridge", {"bot_pid": 333, "admin_pid": 111, "confirm_inject": True})
            code, s2, _ = api(base, "POST", "/qq/start", {"bot_pid": 333, "confirm_inject": "true"})
            assert ner.calls[-1] == ("start_bridge", {"bot_pid": 333, "admin_pid": None, "confirm_inject": False})
            code, s2b, _ = api(base, "POST", "/qq/start", {"bot_pid": 333, "confirm_inject": True})
            assert ner.calls[-1] == ("start_bridge", {"bot_pid": 333, "admin_pid": None, "confirm_inject": True})
            code, s3, _ = api(base, "POST", "/qq/start", {"bot_pid": 333, "confirm_inject": 1})
            assert ner.calls[-1][1]["confirm_inject"] is False
            n_before = len(ner.calls)
            code, bad, _ = api(base, "POST", "/qq/start", {"bot_pid": "333"})
            assert code == 200 and bad["ok"] is False and bad["code"] == "invalid_pid" and len(ner.calls) == n_before
            # aliases and stop/configure/open-qq
            code, a1, _ = api(base, "POST", "/qq/neronet/start", {"admin_pid": 111})
            assert a1["ok"] is True and ner.calls[-1] == ("start_bridge", {"bot_pid": None, "admin_pid": 111, "confirm_inject": False})
            code, sp, _ = api(base, "POST", "/qq/stop", {})
            assert sp["ok"] is True and ner.calls[-1] == ("stop_bridge", {})
            code, cf, _ = api(base, "POST", "/qq/configure", {"restart": True, "best_effort": False})
            assert cf["ok"] is True and ner.calls[-1] == ("configure_onebot", {"best_effort": False, "restart": True})
            code, cf_bad, _ = api(base, "POST", "/qq/configure", {"restart": "yes"})
            assert code == 200 and cf_bad["ok"] is False and cf_bad["code"] == "invalid_request"
            code, oq, _ = api(base, "POST", "/qq/open-qq", {})
            assert oq["ok"] is True and qr.open_calls == 1
            code, ni, _ = api(base, "POST", "/qq/neronet/install", {"background": True})
            assert ni["ok"] is True and ner.calls[-1] == ("install_or_update", {"background": True, "download_only": False})
            code, nu, _ = api(base, "POST", "/qq/neronet/update", {"download_only": True})
            assert nu["ok"] is True and ner.calls[-1] == ("ensure_neronet", {"download_only": True})
            code, oc, _ = api(base, "POST", "/onebot/call", {"action": "send_private_msg", "params": {"user_id": 1}, "timeout": 2})
            assert oc["ok"] is True and ner.calls[-1] == ("onebot_call", {"action": "send_private_msg", "params": {"user_id": 1}, "timeout": 2.0})
            # error shapes / content-type / method limits
            code, nf, _ = api(base, "GET", "/nope")
            assert code == 404 and nf["ok"] is False and nf["code"] == "not_found"
            code, nf2, _ = api(base, "POST", "/nope", {})
            assert code == 404 and nf2["ok"] is False and nf2["code"] == "not_found"
            code, mna, _ = api(base, "PUT", "/ensure", {})
            assert code == 405 and mna["ok"] is False and mna["code"] == "method_not_allowed"
            code, badj, _ = api(base, "POST", "/ensure", b"{bad json")
            assert code == 400 and badj["ok"] is False and badj["code"] == "invalid_json"
            code, arr, _ = api(base, "POST", "/ensure", b"[]")
            assert code == 400 and arr["ok"] is False and arr["code"] == "invalid_json"
            code, bad_hwnd, _ = api(base, "GET", "/qq/qr?hwnd=abc")
            assert code == 400 and bad_hwnd["ok"] is False and bad_hwnd["code"] == "invalid_hwnd"


def test_bridge_onebot_ingest_forward_retry_fallback_and_header_strip(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        st = {"ingest": "ok", "hub": "ok"}
        ing_hits: List[Dict[str, Any]] = []
        hub_hits: List[Dict[str, Any]] = []

        def ingest(method, body, headers, query):
            ing_hits.append({"body": body, "headers": headers})
            if st["ingest"] == "always_fail":
                return 500, {"ok": False, "code": "ingest_down"}
            if st["ingest"] == "fail_once" and len(ing_hits) == 1:
                return 500, {"ok": False, "code": "ingest_flaky"}
            return 200, {"ok": True, "received": True, "queued": False}

        def hub(method, body, headers, query):
            hub_hits.append({"body": body, "headers": headers})
            if st["hub"] == "always_fail":
                return 500, {"ok": False, "code": "hub_down"}
            return 200, {"ok": True, "queued": True, "triggered": False}

        ms.route("/ingest", ingest)
        ms.route("/api/ingress/qq", hub)
        service, qq, ner, qr, home, cfg = stub_service(tmp_path, ingest_url=ms.base + "/ingest", hub_url=ms.base,
                                                       forward_retries=1, forward_timeout=2.0)
        event = {"post_type": "message", "message_type": "group", "self_id": 10001, "group_id": 123,
                 "user_id": 555, "message": "very-private-message-body", "raw_message": "hello"}
        raw = json.dumps(event, ensure_ascii=False).encode("utf-8")
        send_headers = {"X-Self-ID": "10001", "X-Signature": "sha1=deadbeef", "X-Custom": "v1",
                        "Cookie": "secret=1", "X-QQ-Bridge-Admin": "should-not-forward"}
        with serve_bridge(service) as (base, _port):
            # 1) direct ingest success: exact raw body + original event headers forwarded; bridge-only headers stripped
            code, d, _ = api(base, "POST", "/onebot", raw, headers=send_headers)
            assert code == 200 and d["ok"] is True and d["forwarded"] is True and d["via"] == "ingest" and d["upstream_http"] == 200
            assert d["upstream"]["received"] is True and hub_hits == []
            assert len(ing_hits) == 1 and ing_hits[0]["body"] == raw
            uh = ing_hits[0]["headers"]
            assert uh.get("x-self-id") == "10001" and uh.get("x-signature") == "sha1=deadbeef" and uh.get("x-custom") == "v1"
            assert uh.get("content-type", "").startswith("application/json")
            assert "x-qq-bridge-admin" not in uh and "cookie" not in uh and "authorization" not in uh
            # 2) transient ingest failure is retried (retries=1) before hub fallback
            ing_hits.clear(); hub_hits.clear(); st["ingest"] = "fail_once"; st["hub"] = "ok"
            code, d, _ = api(base, "POST", "/onebot", raw, headers=send_headers)
            assert code == 200 and d["via"] == "ingest" and len(hub_hits) == 0
            assert len(ing_hits) == 2 and [a["http"] for a in d["attempts"]] == [500, 200]
            # 3) ingest down => hub fallback with same raw body/headers
            ing_hits.clear(); hub_hits.clear(); st["ingest"] = "always_fail"; st["hub"] = "ok"
            code, d, _ = api(base, "POST", "/onebot", raw, headers=send_headers)
            assert code == 200 and d["ok"] is True and d["via"] == "hub" and d["upstream_http"] == 200
            assert d["upstream"]["queued"] is True and len(ing_hits) == 2 and len(hub_hits) == 1
            assert hub_hits[0]["body"] == raw and hub_hits[0]["headers"].get("x-self-id") == "10001"
            assert "x-qq-bridge-admin" not in hub_hits[0]["headers"]
            # 4) both down => structured 502 + attempts
            ing_hits.clear(); hub_hits.clear(); st["ingest"] = "always_fail"; st["hub"] = "always_fail"
            code, d, _ = api(base, "POST", "/onebot", raw, headers=send_headers)
            assert code == 502 and d["ok"] is False and d["code"] == "forward_failed"
            assert len(ing_hits) == 2 and len(hub_hits) == 2 and len(d["attempts"]) == 4
            # 5) invalid JSON event -> 400 before forwarding
            code, bad, _ = api(base, "POST", "/onebot", b"not-json", headers=send_headers)
            assert code == 400 and bad["ok"] is False and bad["code"] == "invalid_json"
        # 6) non-loopback ingest target is rejected (no external request); hub fallback still works
        ing_hits.clear(); hub_hits.clear(); st["ingest"] = "ok"; st["hub"] = "ok"
        service2, *_ = stub_service(tmp_path / "nb1", ingest_url="http://example.com/ingest", hub_url=ms.base, forward_retries=0)
        with serve_bridge(service2) as (base2, _p):
            code, d, _ = api(base2, "POST", "/onebot", raw, headers=send_headers)
            assert code == 200 and d["via"] == "hub" and len(ing_hits) == 0 and len(hub_hits) == 1
            assert "回环" in d["attempts"][0]["error"]
        # 7) both non-loopback => rejected without any network call
        hub_hits.clear()
        service3, *_ = stub_service(tmp_path / "nb2", ingest_url="http://example.com/ingest", hub_url="http://example.com", forward_retries=0)
        with serve_bridge(service3) as (base3, _p):
            code, d, _ = api(base3, "POST", "/onebot", raw, headers=send_headers)
            assert code == 502 and d["ok"] is False and d["code"] == "forward_failed" and len(hub_hits) == 0
            assert all("回环" in a["error"] for a in d["attempts"])


def test_bridge_admin_key_and_onebot_post_token_and_log_redaction(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        ms.respond("/ingest", {"ok": True, "received": True})
        admin_secret = "ADMIN-SECRET-9f3a7c"
        post_secret = "POST-SECRET-8b2c4d"
        service, qq, ner, qr, home, cfg = stub_service(
            tmp_path, admin_key=admin_secret, onebot_post_token=post_secret,
            ingest_url=ms.base + "/ingest", hub_url=ms.base, forward_retries=0,
        )
        admin_hdr = {"X-QQ-Bridge-Admin": admin_secret}
        event = {"post_type": "message", "self_id": 10001, "message": "very-private-message-body"}
        raw = json.dumps(event, ensure_ascii=False).encode("utf-8")
        with serve_bridge(service) as (base, _port):
            # /health exempt from admin, no secrets
            code, h, _ = api(base, "GET", "/health")
            assert code == 200 and h["ok"] is True
            # admin key required on management/QR endpoints
            for path in ("/status", "/qq/status", "/onebot/status", "/qq/qr"):
                code, d, _ = api(base, "GET", path)
                assert code == 401 and d["ok"] is False and d["code"] == "unauthorized", path
            code, d, _ = api(base, "GET", "/status", headers={"X-QQ-Bridge-Admin": "wrong"})
            assert code == 401 and d["code"] == "unauthorized"
            assert qr.qr_calls == []
            code, st, _ = api(base, "GET", "/status", headers=admin_hdr)
            assert code == 200 and st["ok"] is True and st["admin_key_required"] is True and st["post_token_required"] is True
            assert admin_secret not in json.dumps(st) and post_secret not in json.dumps(st)
            code, q, _ = api(base, "GET", "/qq/qr", headers=admin_hdr)
            assert code == 200 and q["ok"] is True and q["qr_image_data_url"].startswith("data:image/png;base64,")
            # /onebot: needs post token, admin key does NOT bypass it
            code, d, _ = api(base, "POST", "/onebot", raw)
            assert code == 401 and d["code"] == "unauthorized"
            code, d, _ = api(base, "POST", "/onebot", raw, headers=admin_hdr)
            assert code == 401 and d["code"] == "unauthorized"
            code, d, _ = api(base, "POST", "/onebot", raw, headers={"Authorization": "Bearer wrong-token"})
            assert code == 401 and d["code"] == "unauthorized"
            assert ms.hits("/ingest") == []
            code, d, _ = api(base, "POST", "/onebot", raw, headers={"Authorization": "Bearer " + post_secret, "X-Self-ID": "10001"})
            assert code == 200 and d["ok"] is True and d["via"] == "ingest"
            code, d, _ = api(base, "POST", "/onebot", raw, headers={"X-OneBot-Token": post_secret})
            assert code == 200 and d["ok"] is True and d["via"] == "ingest"
            assert len(ms.hits("/ingest")) == 2
            for hit in ms.hits("/ingest"):
                assert "authorization" not in hit["headers"] and "x-onebot-token" not in hit["headers"]
                assert post_secret not in json.dumps(hit["headers"]) and admin_secret not in json.dumps(hit["headers"])
            # /onebot/call requires admin and returns stub result
            code, d, _ = api(base, "POST", "/onebot/call", {"action": "get_status"})
            assert code == 401
            code, d, _ = api(base, "POST", "/onebot/call", {"action": "get_status"}, headers=admin_hdr)
            assert code == 200 and d["ok"] is True and d["data"]["message_id"] == 77
        log_text = (home / "logs" / "bridge.log").read_text(encoding="utf-8")
        for secret in (admin_secret, post_secret, "very-private-message-body", fake_qr_b64(), "data:image"):
            assert secret not in log_text
        # log still records event-level audit info
        assert '"event": "qr"' in log_text and '"event": "onebot_call"' in log_text


def test_bridge_real_managers_status_no_token_leak(tmp_path: Path, monkeypatch) -> None:
    with run_mock_server() as ms:
        ms.respond("/pcConfig.json", pc_config_payload(ms.base))
        configure_github(ms, good_neronet_zip("2.3.3"))
        home = make_home(tmp_path)
        galaxy = "galaxy-status-token-1234567890"
        local = "local-status-token-1234567890"
        cfg_dir = home / "neronet" / "data" / "config"
        cfg_dir.mkdir(parents=True)
        (cfg_dir / "galaxy-onebot-token").write_text(galaxy, encoding="utf-8")
        (cfg_dir / "local-token").write_text(local, encoding="utf-8")
        (cfg_dir / "onebot_12345678.json").write_text("{}", encoding="utf-8")
        (home / "neronet" / "data" / "account-binding.json").write_text(json.dumps({"uin": "12345678"}), encoding="utf-8")
        fake = FakeQQEnv(tmp_path, version="9.9.20", running_pids=[])
        node = fake_node_file(tmp_path)
        admin = "ADMIN-STATUS-SECRET-77"
        cfg = make_cfg(
            home, admin_key=admin, qq_path=str(fake.path), pc_config_urls=[ms.base + "/pcConfig.json"],
            github_api_url=ms.base + "/github-release", readiness_url=f"http://127.0.0.1:{free_port()}/",
            onebot_http_port=free_port(), onebot_ws_port=free_port(), webui_port=free_port(), mirror_fallback=False,
        )
        monkeypatch.setattr(qq_mod, "read_qq_version", fake.file_version)
        monkeypatch.setattr(qq_mod.win_qr, "qq_pids", lambda: [])
        monkeypatch.setattr(ner_mod, "resolve_node", lambda **kw: {"ok": True, "path": str(node), "version": "v22.11.0", "major": 22})
        qr = StubWinQR()
        service = BridgeService(home, cfg, win_qr_module=qr)
        hdr = {"X-QQ-Bridge-Admin": admin}
        with serve_bridge(service) as (base, _port):
            code, st, raw = api(base, "GET", "/status", headers=hdr)
            assert code == 200 and st["ok"] is True and st["service"] == "galaxy-qq-bridge"
            assert st["qq"]["installed"] is True and st["qq"]["installed_version"] == "9.9.20"
            assert st["qq"]["latest_version"] == "9.9.38" and st["qq"]["update_available"] is True
            assert st["qq"]["download_source"] == "" and st["qq"]["selected_version"] == ""
            assert st["neronet"]["installed"] is False and st["neronet"]["latest_version"] == "2.3.3"
            assert st["neronet"]["bridge_running"] is False and st["neronet"]["onebot_configured"] is True
            assert st["admin_key_required"] is True and st["onebot"]["configured"] is True
            for tok in (galaxy, local, admin):
                assert tok not in raw and tok not in json.dumps(st, ensure_ascii=False)
            assert "qr_image" not in raw and "data:image" not in raw
            code, cst, raw2 = api(base, "GET", "/qq/status", headers=hdr)
            assert code == 200 and cst["ok"] is True and cst["installed"] is False
            assert cst["bridge"]["qq"]["installed_version"] == "9.9.20" and cst["bridge"]["qq"]["download_source"] == ""
            for tok in (galaxy, local, admin):
                assert tok not in raw2
            assert fake_qr_b64() not in raw2 and "data:image" not in raw2
            code, q, rawq = api(base, "GET", "/qq/qr", headers=hdr)
            assert code == 200 and q["ok"] is True and fake_qr_b64() in rawq
        log_text = (home / "logs" / "bridge.log").read_text(encoding="utf-8")
        for tok in (galaxy, local, admin, fake_qr_b64(), "data:image", "FAKEPNGQRDATA"):
            assert tok not in log_text


def test_http_host_origin_body_limits_and_errors(tmp_path: Path) -> None:
    service, qq, ner, qr, home, cfg = stub_service(tmp_path)
    with serve_bridge(service) as (base, port):
        def raw_request(method: str, path: str, headers: Dict[str, str], body: bytes = b"", send_body: bool = True):
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=8)
            try:
                conn.putrequest(method, path, skip_host=True, skip_accept_encoding=True)
                for k, v in headers.items():
                    conn.putheader(k, v)
                conn.endheaders()
                if send_body and body:
                    conn.send(body)
                r = conn.getresponse()
                raw = r.read()
                try:
                    parsed = json.loads(raw.decode("utf-8")) if raw else {}
                except Exception:
                    parsed = raw
                return r.status, parsed
            finally:
                conn.close()
        # bad/missing Host rejected
        code, d = raw_request("GET", "/health", {"Host": "evil.example"})
        assert code == 403 and d["ok"] is False and d["code"] == "forbidden_host"
        code, d = raw_request("GET", "/health", {})
        assert code == 403 and d["code"] == "forbidden_host"
        # cross-origin rejected; same-origin loopback allowed
        code, d = raw_request("GET", "/health", {"Host": f"127.0.0.1:{port}", "Origin": "http://evil.example"})
        assert code == 403 and d["code"] == "forbidden_origin"
        code, d = raw_request("GET", "/health", {"Host": f"127.0.0.1:{port}", "Origin": f"http://127.0.0.1:{port}"})
        assert code == 200 and d["ok"] is True
        code, d = raw_request("GET", "/health", {"Host": f"localhost:{port}"})
        assert code == 200
        # Content-Length limit => 413 before reading an oversized body (body not sent)
        code, d = raw_request("POST", "/ensure", {"Host": f"127.0.0.1:{port}", "Content-Length": str(bridge_mod.MAX_BODY + 1), "Connection": "close"}, send_body=False)
        assert code == 413 and d["ok"] is False and d["code"] == "payload_too_large"
        # Transfer-Encoding rejected
        code, d = raw_request("POST", "/onebot", {"Host": f"127.0.0.1:{port}", "Transfer-Encoding": "chunked", "Connection": "close"}, send_body=False)
        assert code == 400 and d["ok"] is False and d["code"] == "unsupported_transfer_encoding"
        # HEAD/unsupported method => 405 JSON
        code, d = raw_request("PUT", "/ensure", {"Host": f"127.0.0.1:{port}", "Content-Length": "0", "Connection": "close"}, send_body=False)
        assert code == 405 and d["ok"] is False and d["code"] == "method_not_allowed"
        # non-loopback bind refused by create_server
        with pytest.raises(ValueError):
            create_server("0.0.0.0", 0, service)
    # serve CLI non-loopback refused
    rc = cli.main(["--home", str(home), "serve", "--host", "0.0.0.0", "--port", "0"])
    assert rc == 2


def test_bridge_onebot_call_status_proxy_real_manager(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        port = ms.srv.server_address[1]
        galaxy = "galaxy-proxy-token-1234567890"
        local = "local-proxy-token-1234567890"

        def status_fn(method, body, headers, query):
            if headers.get("authorization") != f"Bearer {galaxy}":
                return 401, {"status": "failed", "retcode": 1403}
            return 200, {"status": "ok", "retcode": 0, "data": {"online": True}}

        def login_fn(method, body, headers, query):
            if headers.get("authorization") != f"Bearer {galaxy}":
                return 401, {"status": "failed", "retcode": 1403}
            return 200, {"status": "ok", "retcode": 0, "data": {"user_id": 10001}}

        ms.route("/get_status", status_fn)
        ms.route("/get_login_info", login_fn)
        home = make_home(tmp_path)
        cfg = make_cfg(home, onebot_http_port=port, onebot_ws_port=port + 1, webui_port=free_port(), readiness_url=f"http://127.0.0.1:{free_port()}/", mirror_fallback=False)
        cfg_dir = home / "neronet" / "data" / "config"
        cfg_dir.mkdir(parents=True)
        (cfg_dir / "galaxy-onebot-token").write_text(galaxy, encoding="utf-8")
        (cfg_dir / "local-token").write_text(local, encoding="utf-8")
        ner = NeroNetManager(home, cfg)
        service = BridgeService(home, cfg, qq_manager=StubQQ(), neronet_manager=ner, win_qr_module=StubWinQR())
        with serve_bridge(service) as (base, _p):
            code, d, raw = api(base, "POST", "/onebot/call", {"action": "get_status", "params": {}, "timeout": 2})
            assert code == 200 and d["ok"] is True and d["status"] == "ok" and d["data"]["online"] is True
            assert galaxy not in raw and local not in raw
            code, st, raw2 = api(base, "GET", "/onebot/status")
            assert code == 200 and st["ok"] is True and st["reachable"] is True and st["online"] is True
            assert st["self_id"] == "10001" and st["http_port"] == port and "configured" in st
            assert galaxy not in raw2 and local not in raw2 and "token" not in json.dumps(st).lower()
            code, bad, _ = api(base, "POST", "/onebot/call", {"action": "../get_status"})
            assert code == 200 and bad["ok"] is False and bad["code"] == "invalid_action"
            hits_before = len(ms.hits())
            api(base, "POST", "/onebot/call", {"action": "../get_status"})
            assert len(ms.hits()) == hits_before  # invalid action never reaches OneBot HTTP
        # no Token word in status/log
        log_text = (home / "logs" / "bridge.log").read_text(encoding="utf-8")
        assert galaxy not in log_text and local not in log_text


# ---------------------------------------------------------------- CLI


class FakeService:
    def __init__(self) -> None:
        self.calls: List[Tuple[str, Dict[str, Any]]] = []
        self.outputs: Dict[str, Dict[str, Any]] = {}

    def _rec(self, name: str, **kw: Any) -> Dict[str, Any]:
        self.calls.append((name, kw))
        return dict(self.outputs.get(name, {"ok": True, "name": name}))

    def ensure(self, body): return self._rec("ensure", body=body)
    def qr(self, hwnd=None): return self._rec("qr", hwnd=hwnd)
    def start(self, body): return self._rec("start", body=body)
    def stop(self, body): return self._rec("stop", body=body)
    def onebot_ingest(self, raw, headers): return self._rec("onebot_ingest", raw=raw, headers=headers)
    def onebot_call(self, body): return self._rec("onebot_call", body=body)
    def status(self): return self._rec("status")
    def health(self): return self._rec("health")
    def qq_download(self, body): return self._rec("qq_download", body=body)
    def qq_install(self, body): return self._rec("qq_install", body=body)
    def configure(self, body): return self._rec("configure", body=body)
    def onebot_status(self): return self._rec("onebot_status")
    def open_qq(self): return self._rec("open_qq")
    def neronet_install(self, body): return self._rec("neronet_install", body=body)


def test_cli_parser_home_both_positions_and_serve_overrides(tmp_path: Path) -> None:
    p = cli.build_parser()
    a = p.parse_args(["--home", str(tmp_path), "serve", "--port", "18111", "--onebot-port", "14010", "--webui-port", "15111",
                      "--qq-path", "E:/QQ/QQ.exe", "--node-path", "C:/node/node.exe", "--neronet-dir", "nn", "--admin-pid", "222",
                      "--ingest-url", "http://127.0.0.1:19999/qq/onebot", "--hub-url", "http://127.0.0.1:19998"])
    assert a.cmd == "serve" and a.home == str(tmp_path) and a.port == 18111 and a.onebot_port == 14010 and a.webui_port == 15111
    a2 = p.parse_args(["serve", "--home", str(tmp_path), "--port", "18112"])
    assert a2.cmd == "serve" and a2.home == str(tmp_path) and a2.port == 18112
    cfg = config_mod.load_config(tmp_path)
    cli._apply_serve_args(tmp_path, cfg, a)
    assert cfg["port"] == 18111 and cfg["onebot_http_port"] == 14010 and cfg["onebot_ws_port"] == 14011 and cfg["webui_port"] == 15111
    assert cfg["onebot_post_url"] == "http://127.0.0.1:18111/onebot"
    assert cfg["ingest_url"] == "http://127.0.0.1:19999/qq/onebot" and cfg["hub_url"] == "http://127.0.0.1:19998"
    assert Path(cfg["qq_path"]) == Path("E:/QQ/QQ.exe") and Path(cfg["node_path"]) == Path("C:/node/node.exe")
    assert cfg["neronet_dir"] == str(tmp_path / "nn") and cfg["default_admin_pid"] == 222
    a3 = p.parse_args(["ensure", "--download-only", "--no-install", "--force", "--force-install", "--qq-only", "--arch", "arm64"])
    assert a3.download_only and a3.no_install and a3.force and a3.force_install and a3.qq_only and a3.arch == "arm64"
    a4 = p.parse_args(["start", "--bot-pid", "333", "--confirm-inject", "--admin-pid", "111"])
    assert a4.bot_pid == 333 and a4.confirm_inject is True and a4.admin_pid == 111
    a5 = p.parse_args(["qr", "--out", "q.png", "--hwnd", "123"])
    assert a5.out == "q.png" and a5.hwnd == 123
    a6 = p.parse_args(["onebot-call", "get_status", "--params", '{"a":1}', "--timeout", "2"])
    assert a6.action == "get_status" and a6.params == '{"a":1}' and a6.timeout == 2.0
    a7 = p.parse_args(["onebot-event", "--file", "ev.json", "--token", "t"])
    assert a7.file == "ev.json" and a7.token == "t"
    with pytest.raises(SystemExit):
        p.parse_args(["nope"])


def test_cli_dispatch_flags_qr_out_and_events(tmp_path: Path, monkeypatch, capsys) -> None:
    home = make_home(tmp_path)
    fake = FakeService()
    monkeypatch.setattr(cli, "_build_service", lambda h, c: fake)
    # ensure maps flags
    rc = cli.main(["--home", str(home), "ensure", "--download-only", "--force", "--arch", "arm64"])
    out = json.loads(capsys.readouterr().out)
    assert rc == 0 and out["ok"] is True
    assert fake.calls[-1] == ("ensure", {"body": {"download_only": True, "no_install": False, "force": True, "force_install": False, "qq_only": False, "neronet_only": False, "arch": "arm64"}})
    # qr --out writes PNG, never prints base64
    fake.outputs["qr"] = {"ok": True, "mode": "qq_window_capture", "hwnd": 777, "width": 380, "height": 620,
                          "title": "QQ", "qr_image_data_url": fake_png_data_url(), "likely_logged_in": False}
    outpath = tmp_path / "qr.png"
    rc = cli.main(["--home", str(home), "qr", "--out", str(outpath), "--hwnd", "777"])
    captured = capsys.readouterr().out
    out = json.loads(captured)
    assert rc == 0 and out["ok"] is True and out["saved"] == str(outpath.resolve()) and out["bytes"] > 0
    assert fake_qr_b64() not in captured and "data:image" not in captured
    assert outpath.read_bytes().startswith(b"\x89PNG\r\n\x1a\n")
    assert fake.calls[-1] == ("qr", {"hwnd": 777})
    # qr failure -> exit 1 with structured code
    fake.outputs["qr"] = {"ok": False, "code": "qq_window_not_found", "error": "未检测到 QQ 登录窗口"}
    rc = cli.main(["--home", str(home), "qr"])
    out = json.loads(capsys.readouterr().out)
    assert rc == 1 and out["ok"] is False and out["code"] == "qq_window_not_found"
    # start gates: flags forwarded verbatim (engine enforces confirm)
    fake.outputs["start"] = {"ok": False, "code": "inject_confirm_required", "error": "gate"}
    rc = cli.main(["--home", str(home), "start", "--bot-pid", "333"])
    out = json.loads(capsys.readouterr().out)
    assert rc == 1 and out["code"] == "inject_confirm_required"
    assert fake.calls[-1] == ("start", {"body": {"confirm_inject": False, "bot_pid": 333}})
    rc = cli.main(["--home", str(home), "start", "--bot-pid", "333", "--confirm-inject", "--admin-pid", "111"])
    capsys.readouterr()
    assert fake.calls[-1] == ("start", {"body": {"confirm_inject": True, "bot_pid": 333, "admin_pid": 111}})
    # onebot-event reads file bytes and sets optional bearer token
    evfile = tmp_path / "event.json"
    evfile.write_text(json.dumps({"post_type": "meta_event", "meta_event_type": "heartbeat"}), encoding="utf-8")
    fake.outputs["onebot_ingest"] = {"ok": True, "forwarded": True, "via": "hub"}
    rc = cli.main(["--home", str(home), "onebot-event", "--file", str(evfile), "--token", "tok-123"])
    out = json.loads(capsys.readouterr().out)
    assert rc == 0 and out["ok"] is True
    name, kw = fake.calls[-1]
    assert name == "onebot_ingest" and kw["raw"] == evfile.read_bytes() and kw["headers"]["Authorization"] == "Bearer tok-123"
    # onebot-call parses params JSON
    fake.outputs["onebot_call"] = {"ok": True, "status": "ok", "retcode": 0, "data": {"online": True}}
    rc = cli.main(["--home", str(home), "onebot-call", "get_status", "--params", '{"x":1}', "--timeout", "2"])
    out = json.loads(capsys.readouterr().out)
    assert rc == 0 and fake.calls[-1] == ("onebot_call", {"body": {"action": "get_status", "params": {"x": 1}, "timeout": 2.0}})
    rc = cli.main(["--home", str(home), "onebot-call", "get_status", "--params", "notjson"])
    capsys.readouterr()
    assert rc == 2
    # stop/status/health/download/install/configure/open-qq/onebot-status dispatch
    for argv, expected in [
        (["stop"], ("stop", {"body": {}})),
        (["status"], ("status", {})),
        (["health"], ("health", {})),
        (["download", "--force", "--arch", "x86"], ("qq_download", {"body": {"force": True, "arch": "x86"}})),
        (["install", "--force-install"], ("qq_install", {"body": {"force": False, "force_install": True}})),
        (["configure", "--restart"], ("configure", {"body": {"best_effort": True, "restart": True}})),
        (["neronet-install", "--background", "--download-only"], ("neronet_install", {"body": {"background": True, "download_only": True}})),
        (["open-qq"], ("open_qq", {})),
        (["onebot-status"], ("onebot_status", {})),
    ]:
        rc = cli.main(["--home", str(home)] + argv)
        capsys.readouterr()
        assert rc == 0 and fake.calls[-1] == expected, argv
    # config command never builds a service and masks secrets
    cfg_dir = home
    (cfg_dir / "config.json").write_text(json.dumps({"admin_key": "CLI-ADMIN-SECRET-XYZ", "onebot_post_token": "CLI-POST-SECRET-XYZ", "port": 18095}), encoding="utf-8")
    monkeypatch.setattr(cli, "_build_service", lambda h, c: (_ for _ in ()).throw(AssertionError("config must not build service")))
    rc = cli.main(["--home", str(home), "config"])
    captured = capsys.readouterr().out
    out = json.loads(captured)
    assert rc == 0 and out["ok"] is True and out["admin_key_configured"] is True and out["onebot_post_token_configured"] is True
    assert "CLI-ADMIN-SECRET-XYZ" not in captured and "CLI-POST-SECRET-XYZ" not in captured
    assert out["config"]["admin_key"] == "***" and out["config"]["onebot_post_token"] == "***"


# ---------------------------------------------------------------- packaging / static security


def test_package_zip_source_only_and_extracted_package_runnable(tmp_path: Path) -> None:
    script = REPO_ROOT / "galaxy_plugin" / "scripts" / "package_qq_bridge.py"
    proc = subprocess.run([sys.executable, "-B", str(script)], cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=90)
    assert proc.returncode == 0, proc.stderr
    summary = json.loads(proc.stdout)
    assert summary["ok"] is True and summary["version"] == "1.0.0"
    zpath = Path(summary["path"])
    assert zpath == REPO_ROOT / "dist" / "galaxy-qq-bridge-1.0.0.zip" and zpath.is_file()
    prefix = "galaxy-qq-bridge-1.0.0/"
    allowed_root = {prefix + "run.cmd", prefix + "README.md", prefix + "config.example.json"}
    src_py = {p.name for p in (REPO_ROOT / "galaxy_qq_bridge").glob("*.py")}
    with zipfile.ZipFile(zpath) as zf:
        assert zf.testzip() is None
        names = zf.namelist()
        assert len(names) == len(set(names))
        for n in names:
            assert n.startswith(prefix), n
            rel = n[len(prefix):]
            if rel in ("run.cmd", "README.md", "config.example.json"):
                continue
            assert rel.startswith("galaxy_qq_bridge/") and rel.endswith(".py") and rel.count("/") == 1, n
            assert rel.split("/")[-1] in src_py, n
            assert "__pycache__" not in n and not n.endswith((".pyc", ".pyo"))
        required = {prefix + n for n in ("run.cmd", "README.md", "config.example.json")} | {prefix + "galaxy_qq_bridge/" + n for n in src_py}
        assert required == set(names), sorted(set(names) ^ required)[:10]
        names_lower = " ".join(names).lower()
        for bad in (".exe", ".dll", ".zip", ".msi", "token", "data/", "neronet-2", "qq_9.9"):
            assert bad not in names_lower, bad
        # No entry is a binary: every payload decodes as UTF-8 text source/docs/config.
        for n in names:
            data = zf.read(n)
            assert not data.startswith(b"MZ"), n
            data.decode("utf-8")
            if n.endswith(".py"):
                text = data.decode("utf-8")
                assert not re_search_import(text)
                assert "taskkill" not in text.lower()
        run_cmd = zf.read(prefix + "run.cmd")
        assert b"\r\n" in run_cmd and b"serve" in run_cmd.lower() and b"galaxy_qq_bridge" in run_cmd
        cfg_example = json.loads(zf.read(prefix + "config.example.json").decode("utf-8"))
        assert cfg_example["host"] == "127.0.0.1" and cfg_example["port"] == 18095 and cfg_example["allow_unverified_install"] is False
        readme = zf.read(prefix + "README.md").decode("utf-8")
        for kw in ("安全边界", "NeroNet", "许可", "不包含", "GALAXY_QQ_BRIDGE_URL", "allow_unverified_install"):
            assert kw in readme
    # Extract and run the packaged program standalone (offline config command + --help).
    extract = tmp_path / "extract"
    with zipfile.ZipFile(zpath) as zf:
        zf.extractall(extract)
    root = extract / "galaxy-qq-bridge-1.0.0"
    env = {k: v for k, v in os.environ.items() if k not in ("QQ_BRIDGE_HOME", "GALAXY_QQ_BRIDGE_URL", "GALAXY_QQ_BRIDGE_NODE")}
    r = subprocess.run([sys.executable, "-B", "-m", "galaxy_qq_bridge", "--home", str(tmp_path / "pkg_home"), "config"],
                       cwd=str(root), env=env, capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    cfg_out = json.loads(r.stdout)
    assert cfg_out["ok"] is True and cfg_out["version"] == "1.0.0" and cfg_out["config"]["port"] == 18095
    r2 = subprocess.run([sys.executable, "-B", "-m", "galaxy_qq_bridge", "--help"], cwd=str(root), env=env, capture_output=True, text=True, timeout=30)
    assert r2.returncode == 0 and "serve" in r2.stdout and "ensure" in r2.stdout and "onebot-call" in r2.stdout
    # Importing the extracted package must not import galaxy_plugin.
    r3 = subprocess.run([sys.executable, "-B", "-c", "import galaxy_qq_bridge, sys; print(galaxy_qq_bridge.__version__); print('galaxy_plugin' in sys.modules)"],
                        cwd=str(root), env={**env, "PYTHONPATH": str(root)}, capture_output=True, text=True, timeout=30)
    assert r3.returncode == 0 and r3.stdout.splitlines() == ["1.0.0", "False"]


def re_search_import(text: str) -> bool:
    import re
    return bool(re.search(r"^\s*(?:from\s+galaxy_plugin\b|import\s+galaxy_plugin\b)", text, re.MULTILINE))


def test_source_static_safety_boundaries() -> None:
    pkg = REPO_ROOT / "galaxy_qq_bridge"
    for p in sorted(pkg.glob("*.py")):
        text = p.read_text(encoding="utf-8")
        assert "taskkill" not in text.lower(), p.name
        assert not re_search_import(text), p.name
        assert "import PIL" not in text and "from PIL" not in text, p.name
    qm = (pkg / "qq_manager.py").read_text(encoding="utf-8")
    assert "TerminateProcess" not in qm and "os.kill" not in qm and "Popen" not in qm
    # QQ process enumeration is pure Toolhelp snapshot, no subprocess/tasklist fallback.
    import inspect
    assert "subprocess" not in inspect.getsource(bridge_win_qr.qq_pids)
    assert "subprocess" not in inspect.getsource(bridge_win_qr._qq_pids_snapshot)
    # Only owned stop uses terminate helper; it is not called from start/ensure/QQ install code.
    nm = (pkg / "neronet_manager.py").read_text(encoding="utf-8")
    assert "terminate_pid_fn" in nm and "TerminateProcess" not in nm
    # winproc terminate is the only place allowed to call Win32 TerminateProcess.
    wp = (pkg / "winproc.py").read_text(encoding="utf-8")
    assert "TerminateProcess" in wp


# ---------------------------------------------------------------- QQ: cached installer list / install


def _write_download_state(home: Path, state: Dict[str, Any]) -> None:
    p = home / "state" / "qq_download.json"
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(state, ensure_ascii=False, indent=2), encoding="utf-8")


def test_list_installers_empty_missing_dir_and_no_network(tmp_path: Path) -> None:
    home = make_home(tmp_path)
    fake = FakeQQEnv(tmp_path, version="9.9.20", running_pids=[])
    mgr = qq_manager_for(home, make_cfg(home, qq_min_bytes=16), fake)
    # Missing downloads dir -> empty list; no pcConfig/network call is needed for this.
    res = mgr.list_installers()
    assert res["ok"] is True and res["installers"] == []
    assert res["downloads_dir"] == str(home / "downloads")
    assert res["current_installer_id"] == ""
    assert res["installed_version"] == "9.9.20"
    assert res["running"] is False and res["qq_pids"] == []
    assert res["latest_version"] == ""
    # Explicit latest input is surfaced without any network access.
    res2 = mgr.list_installers(latest={"ok": True, "version": "9.9.38"})
    assert res2["latest_version"] == "9.9.38" and res2["installers"] == []
    # Existing empty downloads dir behaves the same.
    (home / "downloads").mkdir()
    assert mgr.list_installers(latest={"ok": True, "version": "9.9.38"})["installers"] == []


def test_list_installers_sorted_metadata_current_and_sha_caching(tmp_path: Path) -> None:
    home = make_home(tmp_path)
    downloads = home / "downloads"
    downloads.mkdir()
    old_payload = b"MZ-OLD-MIRROR-" + b"a" * 160
    new_payload = b"MZ-NEW-OFFICIAL-" + b"b" * 160
    old = write_fake_pe(downloads / "QQ_9.9.33_260813_x64_01.exe", old_payload)
    new = write_fake_pe(downloads / "QQ_9.9.38_win-x64.exe", new_payload)
    os.utime(old, (1000, 1000))
    os.utime(new, (2000, 2000))
    # Noise that must never be listed: non-exe, nested exe, spaces, non-regular .exe, symlink.
    (downloads / "notes.txt").write_text("not an installer", encoding="utf-8")
    write_fake_pe(downloads / "nested" / "QQ_9.9.38_nested.exe", b"MZ-nested" * 20)
    write_fake_pe(downloads / "QQ 9.9.40 bad name.exe", b"MZ-bad-name" * 20)
    (downloads / "dir.exe").mkdir()
    outside = write_fake_pe(tmp_path / "outside.exe", b"MZ-outside" * 20)
    symlink_created = False
    try:
        (downloads / "link.exe").symlink_to(outside)
        symlink_created = True
    except (OSError, NotImplementedError):
        pass

    # Current ready state = the *older* mirror file; state sha/auth/downloaded_at win.
    _write_download_state(home, {
        "ok": True, "filename": old.name, "file": old.name, "version": "9.9.33",
        "selected_version": "9.9.33", "source": "mirror", "download_source": "mirror",
        "bytes": len(old_payload), "sha256": "a" * 64, "downloaded_at": 1500,
        "authenticode": {"ok": True, "verified": True, "status": "Valid", "subject": GOOD_SUBJECT},
    })

    sha_calls: List[str] = []
    auth_calls: List[str] = []

    def counting_sha(path: str) -> str:
        sha_calls.append(str(path))
        return hashlib.sha256(Path(path).read_bytes()).hexdigest()

    def counting_auth(path: str) -> Dict[str, Any]:
        auth_calls.append(str(path))
        return valid_auth(path)

    fake = FakeQQEnv(tmp_path, version="9.9.20", running_pids=[])
    seen_version_paths: List[str] = []
    orig_file_version = fake.file_version

    def counted_file_version(path: str) -> Dict[str, Any]:
        seen_version_paths.append(str(path))
        return orig_file_version(path)

    fake.file_version = counted_file_version  # type: ignore[method-assign]
    mgr = qq_manager_for(home, make_cfg(home, qq_min_bytes=16), fake,
                         auth=counting_auth, sha256_fn=counting_sha)
    res = mgr.list_installers(latest={"ok": True, "version": "9.9.38"})
    assert res["ok"] is True
    ids = [r["id"] for r in res["installers"]]
    # Newest first by file mtime (new mtime 2000 despite current state downloaded_at 1500).
    assert ids == [new.name, old.name], ids
    assert res["current_installer_id"] == old.name
    assert res["installed_version"] == "9.9.20" and res["latest_version"] == "9.9.38"
    assert res["running"] is False and res["qq_pids"] == []
    by_id = {r["id"]: r for r in res["installers"]}

    new_row = by_id[new.name]
    assert new_row["filename"] == new.name and new_row["version"] == "9.9.38"
    assert new_row["bytes"] == len(new_payload)
    assert new_row["downloaded_at"] == 2000.0  # no state for this file -> file mtime
    assert new_row["source"] == "official"
    assert new_row["sha256"] == hashlib.sha256(new_payload).hexdigest()
    assert new_row["auth_ok"] is None and new_row["auth_status"] == ""
    assert new_row["current"] is False and new_row["reused"] is False and new_row["ready"] is True

    old_row = by_id[old.name]
    assert old_row["version"] == "9.9.33" and old_row["bytes"] == len(old_payload)
    assert old_row["downloaded_at"] == 1500  # state value wins for current file
    assert old_row["source"] == "github_mirror"
    assert old_row["sha256"] == "a" * 64  # reused state sha; not re-hashed
    assert old_row["auth_ok"] is True and old_row["auth_status"] == "Valid"
    assert old_row["current"] is True and old_row["reused"] is False and old_row["ready"] is True

    # Listing never runs PowerShell/Authenticode and never reads PE versions for named files.
    assert auth_calls == []
    assert all("downloads" not in p for p in seen_version_paths), seen_version_paths
    # Only the non-current new file was hashed; second list is served from cache.
    assert [Path(p).name for p in sha_calls] == [new.name]
    res_again = mgr.list_installers(latest={"ok": True, "version": "9.9.38"})
    assert [r["id"] for r in res_again["installers"]] == [new.name, old.name]
    assert [Path(p).name for p in sha_calls] == [new.name]  # cache hit, no re-hash

    # Changing content/mtime invalidates the (path, size, mtime) cache for that file only.
    new_payload2 = b"MZ-NEWER-" + b"c" * 180
    new.write_bytes(new_payload2)
    os.utime(new, (3000, 3000))
    res3 = mgr.list_installers(latest={"ok": True, "version": "9.9.38"})
    by_id3 = {r["id"]: r for r in res3["installers"]}
    assert by_id3[new.name]["sha256"] == hashlib.sha256(new_payload2).hexdigest()
    assert by_id3[new.name]["bytes"] == len(new_payload2)
    assert [Path(p).name for p in sha_calls] == [new.name, new.name]
    assert by_id3[old.name]["sha256"] == "a" * 64
    assert symlink_created is False or "link.exe" not in [r["id"] for r in res3["installers"]]


def test_list_installers_version_fallbacks_and_cached_auth(tmp_path: Path) -> None:
    home = make_home(tmp_path)
    downloads = home / "downloads"
    downloads.mkdir()
    by_name = write_fake_pe(downloads / "QQ_9.9.35_win-x64.exe", b"MZ-NAME-" + b"a" * 80)
    by_pe = write_fake_pe(downloads / "pe_only.exe", b"MZ-PE-" + b"b" * 80)
    by_state = write_fake_pe(downloads / "custom_pkg.exe", b"MZ-STATE-" + b"c" * 80)
    os.utime(by_name, (100, 100))
    os.utime(by_pe, (200, 200))
    os.utime(by_state, (300, 300))
    _write_download_state(home, {
        "ok": True, "filename": by_state.name, "version": "9.9.33", "source": "official",
        "bytes": by_state.stat().st_size, "sha256": "c" * 64, "downloaded_at": 400,
        "authenticode": {"ok": False, "verified": False, "status": "NotSigned", "error": "无签名"},
    })
    fake = FakeQQEnv(tmp_path, version="9.9.20", running_pids=[])
    orig_file_version = fake.file_version

    def custom_version(path: str) -> Dict[str, Any]:
        p = str(path)
        if p.endswith("pe_only.exe"):
            return {"ok": True, "raw": "9.9.21.123", "version": "9.9.21", "source": "fake-pe"}
        if p.endswith("QQ.exe"):
            return orig_file_version(p)
        return {"ok": False, "raw": "", "version": "", "error": "no version info"}

    fake.file_version = custom_version  # type: ignore[method-assign]
    mgr = qq_manager_for(home, make_cfg(home, qq_min_bytes=16), fake)
    res = mgr.list_installers(latest={"ok": True, "version": "9.9.38"})
    rows = {r["id"]: r for r in res["installers"]}
    assert [r["id"] for r in res["installers"]] == [by_state.name, by_pe.name, by_name.name]
    assert rows[by_name.name]["version"] == "9.9.35"  # filename pattern first
    assert rows[by_pe.name]["version"] == "9.9.21"  # PE FileVersion fallback
    assert rows[by_state.name]["version"] == "9.9.33"  # current state fallback
    assert rows[by_state.name]["current"] is True
    assert rows[by_state.name]["auth_ok"] is False
    assert rows[by_state.name]["auth_status"] == "NotSigned"
    assert rows[by_state.name]["sha256"] == "c" * 64
    assert rows[by_pe.name]["auth_ok"] is None and rows[by_pe.name]["auth_status"] == ""
    assert res["installed_version"] == "9.9.20"


def test_list_installers_with_mock_pc_config_sets_latest(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        ms.respond("/pcConfig.json", pc_config_payload(ms.base, version="9.9.39"))
        home = make_home(tmp_path)
        (home / "downloads").mkdir()
        write_fake_pe(home / "downloads" / "QQ_9.9.33_win-x64.exe", b"MZ-OLD-" + b"x" * 120)
        fake = FakeQQEnv(tmp_path, version="9.9.20", running_pids=[])
        mgr = qq_manager_for(home, make_cfg(home, qq_min_bytes=16), fake,
                             pc_config_urls=[ms.base + "/pcConfig.json"])
        res = mgr.list_installers()
        assert res["ok"] is True and res["latest_version"] == "9.9.39"
        assert res["installed_version"] == "9.9.20"
        assert [r["id"] for r in res["installers"]] == ["QQ_9.9.33_win-x64.exe"]


def test_install_qq_by_installer_id_runs_selected_exe_and_remembers_auth(tmp_path: Path) -> None:
    home = make_home(tmp_path)
    downloads = home / "downloads"
    downloads.mkdir()
    target_payload = b"MZ-SELECTED-9.9.33-" + b"t" * 200
    target = write_fake_pe(downloads / "QQ_9.9.33_260813_x64_01.exe", target_payload)
    other = write_fake_pe(downloads / "QQ_9.9.38_win-x64.exe", b"MZ-OTHER-9.9.38-" + b"o" * 200)
    os.utime(target, (1000, 1000))
    os.utime(other, (2000, 2000))
    fake = FakeQQEnv(tmp_path, version="9.9.20", running_pids=[])
    fake.after_install_version = "9.9.33"
    auth_calls: List[str] = []

    def counting_auth(path: str) -> Dict[str, Any]:
        auth_calls.append(str(path))
        return valid_auth(path)

    mgr = qq_manager_for(home, make_cfg(home, qq_min_bytes=16), fake, auth=counting_auth)
    res = mgr.install_qq(installer_id=target.name)
    assert res["ok"] is True and res["action"] == "installed"
    assert res["installer_id"] == target.name and res["filename"] == target.name
    assert res["used_cached"] is True
    assert res["selected_version"] == "9.9.33" and res["installed_version"] == "9.9.33"
    assert res["installed"] is True and res["install_exit_code"] == 0
    assert res["authenticode"]["ok"] is True
    assert res["pending_install"] is False
    assert len(fake.installer_calls) == 1
    assert Path(fake.installer_calls[0][0]) == target.resolve()
    assert fake.installer_calls[0][1] == 900.0
    assert [Path(p) for p in auth_calls] == [target.resolve()]
    assert fake.terminate_calls == []

    # _last_install / qq_install.json record the selected cached installer.
    state = json.loads((home / "state" / "qq_install.json").read_text(encoding="utf-8"))
    assert state["ok"] is True and state["installer_id"] == target.name
    assert state["exe_filename"] == target.name and state["used_cached"] is True
    assert state["detected_version"] == "9.9.33" and state["code"] == ""
    assert mgr._last_install["installer_id"] == target.name
    assert state.get("authenticode", {}).get("ok") is True

    # Cached auth now surfaces in the list for the installed file (no new PowerShell run).
    before = len(auth_calls)
    listed = {r["id"]: r for r in mgr.list_installers(latest={"ok": True, "version": "9.9.38"})["installers"]}
    assert listed[target.name]["auth_ok"] is True
    assert listed[target.name]["auth_status"] == "Valid"
    assert listed[other.name]["auth_ok"] is None
    assert len(auth_calls) == before

    # Explicit path selection also installs exactly that cached exe.
    fake.installer_calls.clear()
    fake.after_install_version = "9.9.38"
    res2 = mgr.install_qq(path=str(other))
    assert res2["ok"] is True and res2["installer_id"] == other.name and res2["used_cached"] is True
    assert res2["selected_version"] == "9.9.38"
    assert len(fake.installer_calls) == 1 and Path(fake.installer_calls[0][0]) == other.resolve()
    # Relative path inside downloads_dir is accepted too.
    fake.installer_calls.clear()
    res3 = mgr.install_qq(path=other.name)
    assert res3["ok"] is True and len(fake.installer_calls) == 1
    assert Path(fake.installer_calls[0][0]) == other.resolve()


def test_install_cached_with_qq_running_pending_without_runner_or_auth(tmp_path: Path) -> None:
    home = make_home(tmp_path)
    target = write_fake_pe(home / "downloads" / "QQ_9.9.33_260813_x64_01.exe", b"MZ-RUNNING-" + b"r" * 200)
    fake = FakeQQEnv(tmp_path, version="9.9.20", running_pids=[9352, 14656])
    auth_calls: List[str] = []

    def counting_auth(path: str) -> Dict[str, Any]:
        auth_calls.append(str(path))
        return valid_auth(path)

    mgr = qq_manager_for(home, make_cfg(home, qq_min_bytes=16), fake, auth=counting_auth)
    res = mgr.install_qq(installer_id=target.name)
    assert res["ok"] is False and res["code"] == "pending_install"
    assert res["pending_install"] is True and res["reason"] == "qq_running"
    assert res["action"] == "pending_install"
    assert res["installer_id"] == target.name and res["used_cached"] is True
    assert res["qq_running"] is True and res["qq_pids"] == [9352, 14656]
    assert res["message"] and "请先退出 QQ" in res["message"]
    assert fake.installer_calls == [] and auth_calls == []
    assert fake.terminate_calls == []
    # Even an explicit force_install must not install over a running QQ for a cached pick.
    res_force = mgr.install_qq(installer_id=target.name, force_install=True)
    assert res_force["ok"] is False and res_force["code"] == "pending_install"
    assert fake.installer_calls == [] and auth_calls == []


def test_install_cached_validation_rejects_invalid_traversal_and_missing(tmp_path: Path) -> None:
    home = make_home(tmp_path)
    downloads = home / "downloads"
    downloads.mkdir()
    target = write_fake_pe(downloads / "QQ_9.9.33_win-x64.exe", b"MZ-OK-" + b"t" * 200)
    outside = write_fake_pe(tmp_path / "outside.exe", b"MZ-OUTSIDE-" + b"o" * 200)
    write_fake_pe(downloads / "QQ 9.9.33 bad.exe", b"MZ-BADNAME-" + b"b" * 200)
    (downloads / "notes.txt").write_text("not an exe", encoding="utf-8")
    (downloads / "dir.exe").mkdir()
    small = write_fake_pe(downloads / "QQ_9.9.10_small.exe", b"MZ")
    other = write_fake_pe(downloads / "QQ_9.9.36_win-x64.exe", b"MZ-OTHER-" + b"x" * 200)
    fake = FakeQQEnv(tmp_path, version="9.9.20", running_pids=[])
    auth_calls: List[str] = []

    def counting_auth(path: str) -> Dict[str, Any]:
        auth_calls.append(str(path))
        return valid_auth(path)

    mgr = qq_manager_for(home, make_cfg(home, qq_min_bytes=16), fake, auth=counting_auth)

    def assert_invalid(res: Dict[str, Any], label: str) -> None:
        assert res["ok"] is False and res["code"] == "invalid_installer", f"{label}: {res}"
        assert res.get("error"), label

    def assert_missing(res: Dict[str, Any], label: str) -> None:
        assert res["ok"] is False and res["code"] == "installer_not_found", f"{label}: {res}"
        assert res.get("error"), label

    # Invalid ids: traversal, separators, absolute paths, empty/non-string, non-exe/too small.
    for bad_id, label in [
        ("../outside.exe", "dotdot"),
        ("..\\outside.exe", "backslash-dotdot"),
        ("sub/QQ_9.9.33_win-x64.exe", "subpath"),
        ("sub\\QQ_9.9.33_win-x64.exe", "backslash-subpath"),
        (str(outside), "abs-outside"),
        ("C:\\Windows\\System32\\QQ.exe", "abs-windows"),
        ("", "empty"),
        ("   ", "blank"),
        (123, "non-str"),
        ("QQ_9.9.33_win-x64.exe/../../outside.exe", "embedded-traversal"),
        ("notes.txt", "non-exe"),
        ("dir.exe", "directory"),
        ("QQ 9.9.33 bad.exe", "bad-name"),
        (small.name, "too-small"),
    ]:
        res = mgr.install_qq(installer_id=bad_id)
        assert_invalid(res, f"id:{label}")

    # Invalid paths: outside downloads, traversal, symlink, wrong type/suffix/size.
    link_created = False
    try:
        (downloads / "link.exe").symlink_to(outside)
        link_created = True
    except (OSError, NotImplementedError):
        pass
    for bad_path, label in [
        (str(outside), "abs-outside"),
        ("../outside.exe", "relative-outside"),
        (str(downloads / ".." / "outside.exe"), "dotdot-inside-prefix"),
        (str(downloads / "sub" / ".." / ".." / "outside.exe"), "nested-dotdot"),
        (str(downloads / "notes.txt"), "non-exe"),
        (str(downloads / "dir.exe"), "directory"),
        (str(small), "too-small"),
        ("", "empty"),
        (456, "non-str"),
        (str(downloads), "downloads-dir-itself"),
        (str(downloads / "missing_inside.exe"), "missing-inside"),
    ]:
        res = mgr.install_qq(path=bad_path)
        if label == "missing-inside":
            assert_missing(res, f"path:{label}")
        else:
            assert_invalid(res, f"path:{label}")
    if link_created:
        assert_invalid(mgr.install_qq(path=str(downloads / "link.exe")), "path:symlink")
        assert_invalid(mgr.install_qq(installer_id="link.exe"), "id:symlink")

    # Missing clean id -> installer_not_found.
    assert_missing(mgr.install_qq(installer_id="QQ_9.9.99_missing.exe"), "missing-id")
    assert_missing(mgr.install_qq(path=str(downloads / "QQ_9.9.99_missing.exe")), "missing-path")
    # Both selection forms must agree.
    assert_invalid(mgr.install_qq(installer_id=target.name, path=str(other)), "id-path-mismatch")

    assert fake.installer_calls == [] and auth_calls == []
    # Sanity: a valid id + matching path still installs the selected package.
    fake.after_install_version = "9.9.33"
    ok_res = mgr.install_qq(installer_id=target.name, path=str(target))
    assert ok_res["ok"] is True and ok_res["installer_id"] == target.name
    assert len(fake.installer_calls) == 1 and Path(fake.installer_calls[0][0]) == target.resolve()


@pytest.mark.parametrize("auth", [invalid_auth, unavailable_auth])
def test_install_cached_signature_gate_rejects_and_allow_unverified_is_explicit(tmp_path: Path, auth: Any) -> None:
    home = make_home(tmp_path)
    target = write_fake_pe(home / "downloads" / "QQ_9.9.33_260813_x64_01.exe", b"MZ-SIG-" + b"s" * 200)
    fake = FakeQQEnv(tmp_path, version="9.9.20", running_pids=[])
    fake.after_install_version = "9.9.33"
    mgr = qq_manager_for(home, make_cfg(home, qq_min_bytes=16), fake, auth=auth)
    res = mgr.install_qq(installer_id=target.name)
    assert res["ok"] is False and res["code"] == "qq_signature_invalid"
    assert res["action"] == "signature_rejected"
    assert res["installer_id"] == target.name and res["used_cached"] is True
    assert res["installer_id"] and "拒绝安装" in res["error"]
    assert fake.installer_calls == []
    assert res["authenticode"]["ok"] is False
    # Cached invalid auth is exposed by the list (and never re-runs PowerShell).
    listed = {r["id"]: r for r in mgr.list_installers(latest={"ok": True, "version": "9.9.38"})["installers"]}
    assert listed[target.name]["auth_ok"] is False
    assert listed[target.name]["ready"] is False

    # Explicit allow_unverified_install=true preserves the existing opt-in escape hatch.
    fake2 = FakeQQEnv(tmp_path, version="9.9.20", running_pids=[])
    fake2.after_install_version = "9.9.33"
    mgr2 = qq_manager_for(home, make_cfg(home, qq_min_bytes=16, allow_unverified_install=True), fake2, auth=auth)
    res2 = mgr2.install_qq(installer_id=target.name)
    assert res2["ok"] is True and res2["unverified_install"] is True
    assert len(fake2.installer_calls) == 1


def test_install_qq_without_selection_keeps_legacy_ensure_behavior(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        ms.respond("/pcConfig.json", pc_config_payload(ms.base))
        ms.respond("/official-x64.exe", b"MZ-FAKE-QQ-" * 200)
        home = make_home(tmp_path)
        fake = FakeQQEnv(tmp_path, version="9.9.20", running_pids=[])
        fake.after_install_version = "9.9.38"
        mgr = qq_manager_for(home, make_cfg(home, qq_min_bytes=16), fake,
                             pc_config_urls=[ms.base + "/pcConfig.json"])
        res = mgr.install_qq()
        assert res["ok"] is True and res["action"] == "installed"
        assert res["installed_version"] == "9.9.38"
        assert (home / "downloads" / "QQ_9.9.38_win-x64.exe").is_file()
        assert len(fake.installer_calls) == 1
        assert not res.get("installer_id") and not res.get("used_cached")
        # ensure_qq(installer_id=...) routes to the selected cached installer as well.
        other = write_fake_pe(home / "downloads" / "QQ_9.9.40_win-x64.exe", b"MZ-OTHER-" + b"z" * 200)
        fake.installer_calls.clear()
        fake.after_install_version = "9.9.40"
        routed = mgr.ensure_qq(installer_id=other.name)
        assert routed["ok"] is True and routed["installer_id"] == other.name and routed["used_cached"] is True
        assert len(fake.installer_calls) == 1 and Path(fake.installer_calls[0][0]) == other.resolve()


def test_bridge_installers_route_with_stub_manager(tmp_path: Path) -> None:
    service, qq, ner, qr, home, cfg = stub_service(tmp_path)
    with serve_bridge(service) as (base, _port):
        code, res, _ = api(base, "GET", "/qq/installers")
        assert code == 200 and res["ok"] is True
        assert res["installers"] == [] and res["current_installer_id"] == ""
        assert res["installed_version"] == "9.9.33" and res["latest_version"] == "9.9.38"
        assert res["running"] is False and res["qq_pids"] == []
        assert res["downloads_dir"] == ""


def test_bridge_installers_warms_latest_when_list_omits_it(tmp_path: Path) -> None:
    service, qq, ner, qr, home, cfg = stub_service(tmp_path)
    qq.list_installers = lambda: {  # type: ignore[attr-defined]
        "ok": True, "downloads_dir": "", "running": False, "qq_pids": [],
        "current_installer_id": "", "installed_version": "9.9.33",
        "latest_version": "", "installers": [],
    }
    qq.latest = lambda force=False: {"ok": True, "version": "9.9.38"}  # type: ignore[attr-defined]
    with serve_bridge(service) as (base, _port):
        code, res, _ = api(base, "GET", "/qq/installers")
        assert code == 200 and res["ok"] is True and res["latest_version"] == "9.9.38"
        assert res["installers"] == []


def test_bridge_installers_route_and_cached_install_http_flow(tmp_path: Path) -> None:
    home = make_home(tmp_path)
    downloads = home / "downloads"
    downloads.mkdir()
    payload = b"MZ-BRIDGE-CACHED-" + b"q" * 200
    target = write_fake_pe(downloads / "QQ_9.9.33_260813_x64_01.exe", payload)
    outside = write_fake_pe(tmp_path / "outside.exe", b"MZ-OUTSIDE-" + b"o" * 200)
    _write_download_state(home, {
        "ok": True, "filename": target.name, "version": "9.9.33", "source": "mirror",
        "bytes": len(payload), "sha256": "d" * 64, "downloaded_at": 1700000000,
        "authenticode": {"ok": True, "verified": True, "status": "Valid"},
    })
    fake = FakeQQEnv(tmp_path, version="9.9.20", running_pids=[])
    fake.after_install_version = "9.9.33"
    auth_calls: List[str] = []

    def counting_auth(path: str) -> Dict[str, Any]:
        auth_calls.append(str(path))
        return valid_auth(path)

    mgr = qq_manager_for(home, make_cfg(home, qq_min_bytes=16), fake, auth=counting_auth)
    mgr._latest_cache = {"ok": True, "version": "9.9.38"}
    mgr._latest_ts = time.time()
    service = BridgeService(home, make_cfg(home, qq_min_bytes=16, qq_path=str(fake.path)),
                            qq_manager=mgr, neronet_manager=StubNer(), win_qr_module=StubWinQR())
    with serve_bridge(service) as (base, _port):
        code, ins, _ = api(base, "GET", "/qq/installers")
        assert code == 200 and ins["ok"] is True
        assert ins["current_installer_id"] == target.name
        assert ins["installed_version"] == "9.9.20" and ins["latest_version"] == "9.9.38"
        assert ins["running"] is False and ins["qq_pids"] == []
        assert len(ins["installers"]) == 1
        row = ins["installers"][0]
        assert row["id"] == target.name and row["filename"] == target.name
        assert row["version"] == "9.9.33" and row["bytes"] == len(payload)
        assert row["source"] == "github_mirror" and row["current"] is True
        assert row["sha256"] == "d" * 64 and row["auth_ok"] is True
        assert row["reused"] is False and row["ready"] is True
        assert auth_calls == []  # state auth used; no PowerShell on list

        # Install the selected cache entry through the HTTP route.
        code, inst, _ = api(base, "POST", "/qq/install", {"installer_id": target.name, "update": True})
        assert code == 200 and inst["ok"] is True and inst["action"] == "installed"
        assert inst["installer_id"] == target.name and inst["used_cached"] is True
        assert inst["installed_version"] == "9.9.33"
        assert len(fake.installer_calls) == 1
        assert Path(fake.installer_calls[0][0]) == target.resolve()
        # Auth is re-verified on install (state was only a cached hint).
        assert [Path(p) for p in auth_calls] == [target.resolve()]

        # QQ running -> pending_install through HTTP, no runner call, no QQ kill.
        fake.running_pids = [9352, 14656]
        fake.installer_calls.clear()
        before_auth = len(auth_calls)
        code, pend, _ = api(base, "POST", "/qq/install", {"installer_id": target.name})
        assert code == 200 and pend["ok"] is False and pend["code"] == "pending_install"
        assert pend["pending_install"] is True and pend["installer_id"] == target.name
        assert fake.installer_calls == [] and len(auth_calls) == before_auth
        assert fake.terminate_calls == []

        # Missing/traversal selections are rejected as JSON (HTTP 200 with ok:false).
        fake.running_pids = []
        code, missing, _ = api(base, "POST", "/qq/install", {"installer_id": "QQ_9.9.99_missing.exe"})
        assert code == 200 and missing["ok"] is False and missing["code"] == "installer_not_found"
        code, bad_id, _ = api(base, "POST", "/qq/install", {"installer_id": "../outside.exe"})
        assert code == 200 and bad_id["ok"] is False and bad_id["code"] == "invalid_installer"
        code, bad_path, _ = api(base, "POST", "/qq/install", {"path": str(outside)})
        assert code == 200 and bad_path["ok"] is False and bad_path["code"] == "invalid_installer"
        assert fake.installer_calls == []

        # After the successful install, status.last_install + list auth reflect it.
        code, st, _ = api(base, "GET", "/status")
        assert code == 200 and st["qq"]["last_install"]["ok"] is True
        assert st["qq"]["last_install"]["exe_filename"] == target.name
        assert st["qq"]["last_install"]["installer_id"] == target.name
        assert st["qq"]["last_install"]["used_cached"] is True
        code, ins2, _ = api(base, "GET", "/qq/installers")
        assert code == 200 and ins2["installers"][0]["auth_ok"] is True
        assert ins2["installers"][0]["current"] is True


# ---------------------------------------------------------------- Phone Runtime delegation


@contextlib.contextmanager
def run_phone_runtime(tmp_path: Path, hub_url: str, bridge_url: Optional[str] = None, **kw: Any):
    rt = PhoneRuntime(
        hub_url=hub_url,
        data_dir=tmp_path / "rt_data",
        neronet_dir=kw.pop("neronet_dir", tmp_path / "nn"),
        port=18094,
        start_workers=False,
        qq_bridge_url=bridge_url,
        webui_port=kw.pop("webui_port", free_port()),
        onebot_http_port=kw.pop("onebot_http_port", free_port()),
        **kw,
    )
    httpd = create_phone_server(port=0, runtime=rt)
    port = int(httpd.server_address[1])
    rt.port = port
    th = threading.Thread(target=httpd.serve_forever, daemon=True)
    th.start()
    try:
        yield f"http://127.0.0.1:{port}", rt
    finally:
        httpd.shutdown()
        httpd.server_close()
        rt.close()
        rt.browser.close_browser()
        rt.bilibili._pw_executor.shutdown(wait=False)


def test_phone_runtime_delegates_qq_management_to_bridge(tmp_path: Path, monkeypatch) -> None:
    with run_mock_server() as bridge_ms, run_mock_server() as hub_ms:
        bridge_status = {
            "ok": True, "service": "galaxy-qq-bridge", "version": "1.0.0", "installed": True,
            "install_dir": "H:/neronet", "installed_version": "2.3.3", "latest_version": "2.3.3",
            "update_available": False, "update_state": {"state": "done", "progress": 100, "message": "ok", "log_tail": []},
            "bridge_running": True, "owned_processes": [{"pid": 9001, "alive": True, "verified": True}],
            "webui_port": 15099, "webui_url": "", "webui_reachable": False, "readiness": {},
            "onebot_http": {"reachable": True, "online": True, "authenticated": True, "self_id": "10001"},
            "onebot_configured": True, "onebot_http_port": 13010, "onebot_ws_port": 13011,
            "onebot_post_url": "http://127.0.0.1:18095/onebot", "node_path": "H:/node/node.exe",
            "native_facts": {"a": "b"},
            "bridge": {"url": bridge_ms.base, "version": "1.0.0", "mode": "standalone",
                       "qq": {"installed": True, "installed_version": "9.9.33", "latest_version": "9.9.38",
                              "running": False, "download_source": "mirror", "selected_version": "9.9.33"},
                       "running": {"qq": False, "bridge": True}},
        }
        calls: List[Dict[str, Any]] = []

        def qq_status(m, b, h, q):
            return 200, bridge_status

        def qq_qr(m, b, h, q):
            hw = (q.get("hwnd") or [None])[0]
            return 200, {"ok": True, "mode": "qq_window_capture", "hwnd": int(hw) if hw else 777,
                         "width": 380, "height": 620, "title": "QQ", "qr_image_data_url": fake_png_data_url()}

        def qq_start(m, b, h, q):
            payload = json.loads(b.decode("utf-8") or "{}")
            calls.append({"path": "/qq/start", "body": payload, "headers": h})
            return 200, {"ok": True, "mode": "standby_admin_excluded" if payload.get("bot_pid") is None else "confirmed_bot_pid",
                         "pid": 9001, "admin_pid": payload.get("admin_pid"), "bot_pid_injected": payload.get("bot_pid"), "args": []}

        def onebot_call(m, b, h, q):
            payload = json.loads(b.decode("utf-8") or "{}")
            calls.append({"path": "/onebot/call", "body": payload, "headers": h})
            act = payload.get("action")
            if act == "get_status":
                return 200, {"ok": True, "status": "ok", "retcode": 0, "data": {"online": True}}
            if act == "get_login_info":
                return 200, {"ok": True, "status": "ok", "retcode": 0, "data": {"user_id": 10001}}
            if act in ("send_group_msg", "send_private_msg"):
                return 200, {"ok": True, "status": "ok", "retcode": 0, "data": {"message_id": 555}}
            return 200, {"ok": False, "status": "failed", "retcode": 1404, "code": "onebot_failed", "error": "unsupported"}

        for path, fn in (
            ("/qq/status", qq_status), ("/qq/qr", qq_qr), ("/qq/start", qq_start),
            ("/qq/stop", lambda m, b, h, q: (200, {"ok": True, "stopped": [9001], "failed": []})),
            ("/qq/configure", lambda m, b, h, q: (200, {"ok": True, "onebot_configured": True, "uin_present": True})),
            ("/qq/open-qq", lambda m, b, h, q: (200, {"ok": True, "launched": True, "pid": 4321})),
            ("/qq/neronet/install", lambda m, b, h, q: (200, {"ok": True, "started": True, "update": {"state": "downloading", "progress": 0, "message": "started", "log_tail": []}})),
            ("/onebot/call", onebot_call),
            ("/onebot/status", lambda m, b, h, q: (200, {"ok": True, "reachable": True, "online": True, "authenticated": True, "self_id": "10001"})),
        ):
            bridge_ms.route(path, fn)

        item = {"id": "ob_1", "target": {"channel": "qq", "kind": "group", "group_id": 123, "to": "123"},
                "content": "hello from outbox", "status": "pending"}
        hub_state = {"delivered": False, "deliver_body": None, "ingress": []}

        def hub_outbox(m, b, h, q):
            return 200, {"items": [] if hub_state["delivered"] else [item]}

        def hub_deliver(m, b, h, q):
            body = json.loads(b.decode("utf-8") or "{}")
            hub_state["delivered"] = True
            hub_state["deliver_body"] = body
            return 200, {"ok": True}

        def hub_ingress(m, b, h, q):
            hub_state["ingress"].append(json.loads(b.decode("utf-8") or "{}"))
            return 200, {"ok": True, "queued": True, "triggered": False}

        hub_ms.route("/api/outbox", hub_outbox)
        hub_ms.route("/api/outbox/ob_1/deliver", hub_deliver)
        hub_ms.route("/api/ingress/qq", hub_ingress)
        hub_ms.route("/api/phone/state", lambda m, b, h, q: (200, {"ok": True}))

        admin_key = "bridge-admin-123"
        monkeypatch.setenv("GALAXY_QQ_BRIDGE_URL", bridge_ms.base)
        monkeypatch.setenv("GALAXY_QQ_BRIDGE_ADMIN_KEY", admin_key)
        monkeypatch.setattr(phone_server_mod.win_qr, "qq_processes", lambda: [])
        with run_phone_runtime(tmp_path, hub_ms.base) as (base, rt):
            assert isinstance(rt.neronet, QQBridgeClient) and rt.neronet.is_bridge_proxy is True
            assert rt.neronet.url == bridge_ms.base and rt.qq.neronet is rt.neronet
            assert rt.qq_bridge_url == bridge_ms.base
            assert admin_key not in repr(rt.neronet)
            # /qq/status merges delegated bridge status (no admin secret leak)
            code, st, raw = api(base, "GET", "/qq/status")
            assert code == 200 and st["ok"] is True
            assert st["qq_bridge"] == {"enabled": True, "url": bridge_ms.base, "mode": "delegated"}
            assert st["bridge"]["qq"]["installed_version"] == "9.9.33" and st["bridge"]["qq"]["download_source"] == "mirror"
            assert st["neronet"]["installed_version"] == "2.3.3" and st["neronet"]["bridge_running"] is True
            assert st["qq_processes"] == [] and st["admin_pid_suggestion"] is None
            assert admin_key not in raw
            # /qq/qr and /qq/open-qq forward to bridge
            code, q, _ = api(base, "GET", "/qq/qr?hwnd=321")
            assert code == 200 and q["ok"] is True and q["hwnd"] == 321 and q["qr_image_data_url"].startswith("data:image/png;base64,")
            qr_req = [r for r in bridge_ms.requests if r["path"] == "/qq/qr"][-1]
            assert qr_req["query"].get("hwnd") == ["321"] and qr_req["headers"].get("x-qq-bridge-admin") == admin_key
            code, q2, _ = api(base, "GET", "/qq/qr")
            assert q2["hwnd"] == 777 and "hwnd" not in [r for r in bridge_ms.requests if r["path"] == "/qq/qr"][-1]["query"]
            code, oq, _ = api(base, "POST", "/qq/open-qq", {})
            assert code == 200 and oq["ok"] is True and oq["pid"] == 4321
            # /qq/neronet/* forwarded
            code, inst, _ = api(base, "POST", "/qq/neronet/install", {})
            assert code == 200 and inst["ok"] is True and inst["started"] is True
            inst_req = [r for r in bridge_ms.requests if r["path"] == "/qq/neronet/install"][-1]
            assert json.loads(inst_req["body"]) == {"background": True} and inst_req["headers"].get("x-qq-bridge-admin") == admin_key
            code, s1, _ = api(base, "POST", "/qq/neronet/start", {"bot_pid": 333, "admin_pid": 111})
            assert code == 200 and s1["ok"] is True and calls[-1]["body"] == {"confirm_inject": False, "bot_pid": 333, "admin_pid": 111}
            code, s2, _ = api(base, "POST", "/qq/neronet/start", {"bot_pid": 333, "confirm_inject": True})
            assert s2["ok"] is True and calls[-1]["body"] == {"confirm_inject": True, "bot_pid": 333}
            code, s3, _ = api(base, "POST", "/qq/neronet/stop", {})
            assert code == 200 and s3["ok"] is True
            code, c1, _ = api(base, "POST", "/qq/neronet/configure", {})
            assert code == 200 and c1["ok"] is True
            cfg_req = [r for r in bridge_ms.requests if r["path"] == "/qq/configure"][-1]
            assert json.loads(cfg_req["body"]) == {"best_effort": True}
            # Outbox send via delegated onebot_call
            tick = rt.qq.outbox_tick_once(force=True)
            assert tick["onebot_online"] is True and tick["sent"] == 1
            actions = [c["body"]["action"] for c in calls if c["path"] == "/onebot/call"]
            assert actions[:3] == ["get_status", "get_login_info", "send_group_msg"]
            send_call = next(c for c in calls if c["path"] == "/onebot/call" and c["body"]["action"] == "send_group_msg")
            assert send_call["body"]["params"]["group_id"] == 123
            assert send_call["headers"].get("x-qq-bridge-admin") == admin_key
            assert hub_state["deliver_body"]["success"] is True
            assert hub_state["deliver_body"]["receipt"] == {"message_id": 555, "via": "neronet-onebot"}
            # /qq/onebot stays local: bridge-forwarded event is handled by QQApp (no X-Signature needed in delegated mode)
            ev = {"post_type": "message", "message_type": "group", "self_id": 10001, "group_id": 123,
                  "user_id": 555, "message": "bridge forwarded event", "raw_message": "bridge forwarded event",
                  "sender": {"nickname": "tester"}, "message_id": 9001}
            code, ev_res, _ = api(base, "POST", "/qq/onebot", ev, headers={"X-Self-ID": "10001"})
            assert code == 200 and ev_res.get("retcode") == 0 and ev_res.get("chat_key") == "group:123"
            assert rt.qq.stats["received_messages"] >= 1
            chat = rt.qq.chats.get("group:123")
            assert chat is not None and any(m["message_id"] == "9001" for m in chat["messages"])
            deadline = time.time() + 3.0
            while time.time() < deadline and not hub_state["ingress"]:
                time.sleep(0.05)
            assert hub_state["ingress"] and hub_state["ingress"][0]["message_id"] == "9001"
            # every bridge management/onebot HTTP call carried the admin key; phone runtime responses never echo it
            for r in bridge_ms.requests:
                if r["path"] in ("/qq/status", "/qq/qr", "/qq/open-qq", "/qq/neronet/install", "/qq/start", "/qq/stop", "/qq/configure", "/onebot/call"):
                    assert r["headers"].get("x-qq-bridge-admin") == admin_key, r["path"]
            assert admin_key not in raw


def test_phone_runtime_bridge_unreachable_degrades_gracefully(tmp_path: Path, monkeypatch) -> None:
    dead = f"http://127.0.0.1:{free_port()}"
    monkeypatch.setenv("GALAXY_QQ_BRIDGE_URL", dead)
    monkeypatch.delenv("GALAXY_QQ_BRIDGE_ADMIN_KEY", raising=False)
    monkeypatch.setattr(phone_server_mod.win_qr, "qq_processes", lambda: [])
    with run_phone_runtime(tmp_path, f"http://127.0.0.1:{free_port()}") as (base, rt):
        assert isinstance(rt.neronet, QQBridgeClient)
        code, st, raw = api(base, "GET", "/qq/status")
        assert code == 200 and st["ok"] is True and st["qq_bridge"]["enabled"] is True
        assert st["neronet"]["ok"] is False and st["neronet"]["code"] == "bridge_unreachable"
        assert st["neronet"]["onebot_http"]["reachable"] is False and st["bridge"]["reachable"] is False
        code, sr, _ = api(base, "POST", "/qq/neronet/stop", {})
        assert code == 200 and sr["ok"] is False and sr["code"] == "bridge_unreachable"
        code, si, _ = api(base, "POST", "/qq/neronet/install", {})
        assert code == 200 and si["ok"] is False and si["code"] == "bridge_unreachable" and si["started"] is False
        code, qr, _ = api(base, "GET", "/qq/qr")
        assert code == 200 and qr["ok"] is False and qr["code"] == "bridge_unreachable"
        code, oq, _ = api(base, "POST", "/qq/open-qq", {})
        assert code == 200 and oq["ok"] is False and oq["code"] == "bridge_unreachable"
        tick = rt.qq.outbox_tick_once(force=True)
        assert tick["onebot_online"] is False and tick["sent"] == 0 and tick["pending_untouched"] is True


def test_phone_runtime_without_bridge_env_keeps_embedded_manager(tmp_path: Path, monkeypatch) -> None:
    monkeypatch.delenv("GALAXY_QQ_BRIDGE_URL", raising=False)
    monkeypatch.delenv("GALAXY_QQ_BRIDGE_ADMIN_KEY", raising=False)
    monkeypatch.setattr(phone_server_mod.win_qr, "qq_processes", lambda: [])
    with run_phone_runtime(tmp_path, f"http://127.0.0.1:{free_port()}") as (base, rt):
        assert isinstance(rt.neronet, PhoneNeroNetManager) and not isinstance(rt.neronet, QQBridgeClient)
        assert rt.qq.neronet is rt.neronet and rt.qq_bridge_url == ""
        assert not getattr(rt.neronet, "is_bridge_proxy", False)


# ---------------------------------------------------------------- extra edge coverage


def test_bridge_qr_unavailable_maps_to_qq_window_not_found(tmp_path: Path) -> None:
    service, qq, ner, qr, home, cfg = stub_service(tmp_path)
    qr.qr_result = {"ok": False, "mode": "no_login_window", "likely_logged_in": False,
                    "message": "未检测到 QQ 登录窗口", "qq_installed": True, "qq_pids": []}
    res = service.qr()
    assert res["ok"] is False and res["code"] == "qq_window_not_found"
    with serve_bridge(service) as (base, _p):
        code, q, _ = api(base, "GET", "/qq/qr")
        assert code == 200 and q["ok"] is False and q["code"] == "qq_window_not_found"
        assert "data:image" not in json.dumps(q)
        code, h, _ = api(base, "GET", "/health")
        assert code == 200 and "data:image" not in json.dumps(h)
    log_text = (home / "logs" / "bridge.log").read_text(encoding="utf-8")
    assert "data:image" not in log_text and fake_qr_b64() not in log_text


def test_neronet_download_only_verifies_without_installing(tmp_path: Path) -> None:
    with run_mock_server() as ms:
        configure_github(ms, good_neronet_zip("2.3.3"))
        home = make_home(tmp_path)
        cfg = make_cfg(home)
        node = fake_node_file(tmp_path)
        upgrade_calls: List[List[str]] = []
        mgr = NeroNetManager(home, cfg, node_resolver=ok_node(node),
                             upgrade_runner=lambda a, e: upgrade_calls.append(a) or SimpleNamespace(returncode=0, stdout="", stderr=""),
                             github_api_url=ms.base + "/github-release")
        res = mgr.ensure_neronet(download_only=True)
        assert res["ok"] is True and res["action"] == "downloaded" and res["downloaded"] is True
        assert res["installed"] is False and res["update_available"] is True
        assert (home / "downloads" / "neronet" / "NeroNet-2.3.3-win-x64.zip").is_file()
        assert (home / "downloads" / "neronet" / "SHA256SUMS.txt").is_file()
        assert not (home / "neronet" / "app" / "index.mjs").exists() and upgrade_calls == []
        st = mgr.status()
        assert st["installed"] is False and st["update_state"]["state"] == "done"
        # Then a normal ensure installs from the freshly downloaded archive (first install path).
        res2 = mgr.ensure_neronet()
        assert res2["ok"] is True and res2["action"] == "installed" and res2["installed_version"] == "2.3.3"
        assert upgrade_calls == []  # first install never calls upgrade
