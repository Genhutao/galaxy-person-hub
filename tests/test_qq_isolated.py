"""Offline tests for the dedicated isolated QQ instance + auto OneBot/NeroNet bridge.

No real QQ process, real profile, real installer or real NeroNet is touched: all
process/window/copy/NeroNet interactions are injected fakes. The only file copies
are small synthetic directories under pytest's tmp_path.
"""
from __future__ import annotations

import base64
import json
import sys
from pathlib import Path
from types import SimpleNamespace
from typing import Any, Dict, List, Optional, Tuple

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from galaxy_qq_bridge import isolated as iso_mod  # noqa: E402
from galaxy_qq_bridge.bridge import BridgeService  # noqa: E402
from galaxy_qq_bridge.isolated import (  # noqa: E402
    IsolatedQQManager,
    IsolatedSupervisor,
    _copy_tree,
    active_qq_version,
    is_default_profile_dir,
    parse_binding_uin,
    read_profile_uins,
)
from galaxy_qq_bridge.neronet_manager import NeroNetManager  # noqa: E402

PNG_DATA_URL = "data:image/png;base64," + base64.b64encode(b"\x89PNG\r\n\x1a\n" + b"fake").decode()


# --------------------------------------------------------------------- fakes

class FakeWinProc:
    def __init__(self, paths: Optional[Dict[int, str]] = None, alive: Optional[set] = None):
        self.paths = dict(paths or {})
        self.alive = set(alive or [])
        self.terminated: List[int] = []

    def process_image_path(self, pid: int) -> str:
        return self.paths.get(int(pid), "")

    def pid_alive(self, pid: int) -> bool:
        return int(pid) in self.alive

    def terminate_pid(self, pid: int) -> bool:
        self.terminated.append(int(pid))
        self.alive.discard(int(pid))
        return True


class FakeWinQR:
    def __init__(self) -> None:
        self.procs: List[Dict[str, Any]] = []
        self.windows: List[Dict[str, Any]] = []
        self.qr_ok = True
        self.captured: List[int] = []

    def qq_process_details(self) -> List[Dict[str, Any]]:
        return [dict(p) for p in self.procs]

    def list_windows(self) -> List[Dict[str, Any]]:
        return [dict(w) for w in self.windows]

    def capture_window_png(self, hwnd: int) -> str:
        self.captured.append(int(hwnd))
        if not self.qr_ok:
            raise RuntimeError("capture failed")
        return PNG_DATA_URL

    def find_qq_executable(self, extra_candidates: Any = None) -> Dict[str, Any]:
        return {"found": False, "path": "", "candidates_checked": []}


class FakeNeroNet:
    def __init__(self, data_dir: Path, config_dir: Optional[Path] = None):
        self.data_dir = Path(data_dir)
        self.config_dir = Path(config_dir) if config_dir else (self.data_dir / "config")
        self.config_dir.mkdir(parents=True, exist_ok=True)
        self.install_dir = self.data_dir.parent / "neronet"
        self.owned: List[Dict[str, Any]] = []
        self.calls: List[Tuple[str, Any]] = []
        self.probe: Dict[str, Any] = {"reachable": True, "online": True, "self_id": "123456789"}
        self.start_result: Dict[str, Any] = {}

    def owned_summary(self) -> List[Dict[str, Any]]:
        return [dict(x, alive=bool(x.get("alive")), verified=bool(x.get("verified"))) for x in self.owned]

    def configure_onebot(self, best_effort: bool = True, restart: Optional[bool] = None,
                         uin: Optional[str] = None) -> Dict[str, Any]:
        self.calls.append(("configure", {"uin": uin, "restart": restart}))
        if not uin:
            return {"ok": False, "code": "account_not_bound"}
        (self.config_dir / f"onebot_{uin}.json").write_text("{}", encoding="utf-8")
        return {"ok": True, "uin_present": True}

    def start_bridge(self, **kw: Any) -> Dict[str, Any]:
        self.calls.append(("start", dict(kw)))
        if self.start_result:
            return dict(self.start_result)
        self.owned = [{"pid": 9001, "alive": True, "verified": True,
                       "bot_pid": kw.get("bot_pid"), "admin_pid": kw.get("admin_pid")}]
        return {"ok": True, "pid": 9001, "mode": "isolated_bot_pid",
                "bot_pid_injected": kw.get("bot_pid"), "admin_pid": kw.get("admin_pid")}

    def stop_bridge(self) -> Dict[str, Any]:
        n = len(self.owned)
        self.owned = []
        self.calls.append(("stop", n))
        return {"ok": True, "stopped": [9001] if n else [], "failed": []}

    def onebot_probe(self) -> Dict[str, Any]:
        return dict(self.probe)


def _source_tree(root: Path, version: str = "9.9.38-55539") -> Path:
    src = root / "official-qq"
    (src / "versions" / version).mkdir(parents=True, exist_ok=True)
    (src / "QQ.exe").write_bytes(b"MZ launcher")
    (src / "versions" / "config.json").write_text(json.dumps({"curVersion": version}), encoding="utf-8")
    (src / "versions" / version / "QQNT.dll").write_bytes(b"dll")
    return src


def _fast_copy(src: Path, dst: Path, timeout: float) -> Dict[str, Any]:
    import shutil
    try:
        shutil.copytree(src, dst, dirs_exist_ok=True)
        return {"ok": True, "code": "", "error": "", "tool": "test"}
    except Exception as e:  # noqa: BLE001
        return {"ok": False, "code": "copy_failed", "error": str(e)}


def _make_manager(tmp_path: Path, *, auto_bridge: bool = True, launch_wait: float = 0.0,
                  extra_cfg: Optional[Dict[str, Any]] = None) -> Tuple[IsolatedQQManager, FakeWinQR, FakeWinProc, Path]:
    src = _source_tree(tmp_path)
    home = tmp_path / "home"
    home.mkdir(exist_ok=True)
    wq = FakeWinQR()
    wp = FakeWinProc()
    cfg: Dict[str, Any] = {
        "qq_path": str(src / "QQ.exe"),
        "neronet_dir": str(home / "neronet"),
        "isolated_qq": {"source_qq_path": str(src / "QQ.exe"), "auto_bridge": auto_bridge},
    }
    if extra_cfg:
        cfg["isolated_qq"].update(extra_cfg)
    mgr = IsolatedQQManager(home, cfg, win_qr_module=wq, winproc_module=wp,
                            copy_fn=_fast_copy, launch_wait_sec=launch_wait)
    return mgr, wq, wp, src


def _wait_ready(mgr: IsolatedQQManager, timeout: float = 5.0) -> Dict[str, Any]:
    import time
    deadline = time.time() + timeout
    st = mgr.status()
    while time.time() < deadline:
        st = mgr.status()
        if not st["preparing"]:
            return st
        time.sleep(0.02)
    return st


def _logged_in(mgr: IsolatedQQManager, wq: FakeWinQR, wp: FakeWinProc, uin: str = "123456789",
               personal_pid: int = 5001) -> None:
    """Simulate the dedicated copy running + logged in, while personal QQ runs."""
    iso_exe = str(mgr.qq_exe)
    personal_exe = r"E:\QQ\QQ.exe"
    wq.procs = [
        {"pid": 4242, "path": iso_exe, "command_line": f'"{iso_exe}" --user-data-dir=x --from-multiple-login {uin} ""', "main": True},
        {"pid": 4243, "path": iso_exe, "command_line": f'"{iso_exe}" --type=gpu-process --user-data-dir=x', "main": False},
        {"pid": personal_pid, "path": personal_exe,
         "command_line": f'{personal_exe} E:\\QQ\\background.js --from-multiple-login 3423343950 ""', "main": True},
    ]
    wq.windows = [
        {"hwnd": 222, "pid": 4242, "title": "QQ", "w": 1280, "h": 760, "visible": True},
        {"hwnd": 333, "pid": personal_pid, "title": "QQ", "w": 900, "h": 700, "visible": True},
    ]
    wp.paths = {4242: iso_exe, 4243: iso_exe, personal_pid: personal_exe}
    wp.alive = {4242, 4243, personal_pid}


# --------------------------------------------------------------------- version/source/copy

def test_active_version_and_source_copy(tmp_path: Path):
    src = _source_tree(tmp_path)
    assert active_qq_version(src) == "9.9.38-55539"
    dst = tmp_path / "dedicated" / "QQ"
    res = _copy_tree(src, dst)
    assert res["ok"] is True
    assert (dst / "QQ.exe").is_file()
    assert active_qq_version(dst) == "9.9.38-55539"
    # same source/target is rejected (never copy onto itself)
    assert _copy_tree(dst, dst)["ok"] is False


def test_prepare_copies_source_and_reports_idle_until_done(tmp_path: Path):
    mgr, wq, wp, src = _make_manager(tmp_path)
    assert mgr.status()["prepared"] is False
    r = mgr.prepare()
    assert r["ok"] is True and r["started"] is True
    st = _wait_ready(mgr)
    assert st["prepared"] is True and st["preparing"] is False
    assert st["prepare_state"]["state"] == "ready" and st["prepare_state"]["progress"] == 100
    assert st["dedicated_version"] == "9.9.38-55539"
    assert st["source_version"] == "9.9.38-55539"
    assert st["update_available"] is False
    assert mgr.qq_exe.is_file()
    # idempotent when already prepared
    r2 = mgr.prepare()
    assert r2["ok"] is True and r2["started"] is False and r2["prepared"] is True


def test_prepare_without_source_is_a_clear_error(tmp_path: Path):
    home = tmp_path / "home"
    home.mkdir()
    wq = FakeWinQR()
    mgr = IsolatedQQManager(home, {"qq_path": str(tmp_path / "missing" / "QQ.exe"),
                                   "isolated_qq": {"source_qq_path": str(tmp_path / "missing" / "QQ.exe")}},
                            win_qr_module=wq, winproc_module=FakeWinProc(), copy_fn=_fast_copy)
    r = mgr.prepare()
    assert r["ok"] is False and r["code"] == "source_qq_not_found"
    st = mgr.status()
    assert st["prepared"] is False and st["prepare_state"]["state"] == "error"
    assert "官方 QQ" in st["last_error"]


def test_update_detects_newer_source_and_relaunches(tmp_path: Path):
    mgr, wq, wp, src = _make_manager(tmp_path)
    mgr.prepare()
    _wait_ready(mgr)
    # Source gets a newer version; copy is old.
    (src / "versions" / "9.9.39-56063").mkdir(parents=True)
    (src / "versions" / "config.json").write_text(json.dumps({"curVersion": "9.9.39-56063"}), encoding="utf-8")
    st = mgr.status()
    assert st["update_available"] is True and st["source_version"] == "9.9.39-56063"
    # Up-to-date path when source matches dedicated.
    _logged_in(mgr, wq, wp)
    r = mgr.update()  # force=False, source newer -> starts update + relaunch (was running)
    assert r["ok"] is True and r["started"] is True and r["relaunch"] is True
    # Source newer -> update copies then relaunches. Replace launch with a spy.
    launches: List[str] = []
    mgr.launch = lambda source=None: launches.append("launched") or {"ok": True}  # type: ignore[method-assign]
    st = _wait_ready(mgr)
    assert st["dedicated_version"] == "9.9.39-56063"
    assert launches == ["launched"]
    # Now same version -> up_to_date without copying.
    r2 = mgr.update()
    assert r2["ok"] is True and r2["started"] is False and r2["up_to_date"] is True
    # force re-sync always copies.
    r3 = mgr.update(force=True)
    assert r3["ok"] is True and r3["started"] is True
    _wait_ready(mgr)


# --------------------------------------------------------------------- launch/env/status/account

def test_launch_redirects_profile_and_user_data_dir(tmp_path: Path):
    mgr, wq, wp, src = _make_manager(tmp_path)
    mgr.prepare()
    _wait_ready(mgr)
    seen: Dict[str, Any] = {}

    class FakeProc:
        pid = 4242

    def popen(args, **kw):
        seen["args"] = list(args)
        seen["env"] = dict(kw.get("env") or {})
        seen["cwd"] = kw.get("cwd")
        seen["close_fds"] = kw.get("close_fds")
        wq.procs = [
            {"pid": 4242, "path": str(mgr.qq_exe), "command_line": " ".join(args), "main": True},
            {"pid": 5001, "path": r"E:\QQ\QQ.exe", "command_line": r"E:\QQ\QQ.exe x background.js", "main": True},
        ]
        wq.windows = [
            {"hwnd": 111, "pid": 4242, "title": "QQ", "w": 320, "h": 460, "visible": True},
            {"hwnd": 444, "pid": 5001, "title": "QQ", "w": 320, "h": 460, "visible": True},
        ]
        return FakeProc()

    mgr.popen_fn = popen
    res = mgr.launch()
    assert res["ok"] is True and res["launched"] is True
    assert res["login_window"]["hwnd"] == 111  # only the dedicated window
    assert seen["args"][0] == str(mgr.qq_exe)
    assert seen["args"][1].startswith("--user-data-dir=")
    assert str(mgr.profile_dir) in seen["args"][1]
    env = seen["env"]
    assert env["USERPROFILE"] == str(mgr.profile_dir)
    assert env["APPDATA"] == str(mgr.profile_dir / "AppData" / "Roaming")
    assert env["LOCALAPPDATA"] == str(mgr.profile_dir / "AppData" / "Local")
    import os as _os
    _drive, _rest = _os.path.splitdrive(str(mgr.profile_dir))
    assert env["HOMEDRIVE"] == _drive and env["HOMEPATH"].replace("/", "\\").lower() == _rest.replace("/", "\\").lower()
    assert env["TEMP"] == str(mgr.profile_dir / "Temp")
    assert seen["cwd"] == str(mgr.qq_dir) and seen["close_fds"] is True
    # Already running: do not spawn a second copy.
    again = mgr.launch()
    assert again["ok"] is True and again["already_running"] is True
    st = mgr.status()
    assert st["running"] is True and st["pids"] == [4242]
    assert st["main_pids"] == [4242] and st["personal_count"] == 1
    assert st["login_window"] == {"hwnd": 111, "title": "QQ", "w": 320, "h": 460}
    assert st["logged_in"] is False


def test_launch_when_unprepared_prepares_then_launches(tmp_path: Path):
    mgr, wq, wp, src = _make_manager(tmp_path)
    launches: List[str] = []
    orig_launch = mgr.launch
    mgr.launch = lambda source=None: launches.append("launched") or {"ok": True}  # type: ignore[method-assign]
    # Not prepared yet -> prepare runs in background and launch is requested afterwards.
    r = orig_launch()
    assert r["ok"] is True and r["preparing"] is True and r["launch_pending"] is True
    st = _wait_ready(mgr)
    assert st["prepared"] is True
    assert launches == ["launched"]


def test_account_capture_from_profile_dir_and_login_window_cleared(tmp_path: Path):
    mgr, wq, wp, src = _make_manager(tmp_path)
    mgr.prepare()
    _wait_ready(mgr)
    # Not running -> no login window, not logged in.
    assert mgr.status()["login_window"] is None
    _logged_in(mgr, wq, wp)
    # Before login: dedicated login window visible, personal window ignored.
    wq.procs = [
        {"pid": 4242, "path": str(mgr.qq_exe), "command_line": "x", "main": True},
        {"pid": 5001, "path": r"E:\QQ\QQ.exe", "command_line": "x --from-multiple-login 3423343950", "main": True},
    ]
    wq.windows = [
        {"hwnd": 111, "pid": 4242, "title": "QQ", "w": 320, "h": 460, "visible": True},
        {"hwnd": 444, "pid": 5001, "title": "QQ", "w": 320, "h": 460, "visible": True},
    ]
    st = mgr.status()
    assert st["logged_in"] is False and st["account_uin"] == ""
    assert st["login_window"]["hwnd"] == 111
    assert st["personal_count"] == 1
    # Login completes in profile only (numeric uin dir under dedicated profile).
    tf = mgr.profile_dir / "Documents" / "Tencent Files"
    (tf / "123456789").mkdir(parents=True)
    (tf / "nt_qq").mkdir(exist_ok=True)
    wq.procs = [
        {"pid": 4242, "path": str(mgr.qq_exe), "command_line": "x", "main": True},
        {"pid": 5001, "path": r"E:\QQ\QQ.exe", "command_line": "x --from-multiple-login 3423343950", "main": True},
    ]
    wq.windows = [
        {"hwnd": 222, "pid": 4242, "title": "QQ", "w": 1280, "h": 760, "visible": True},
        {"hwnd": 444, "pid": 5001, "title": "QQ", "w": 320, "h": 460, "visible": True},
    ]
    st = mgr.status()
    assert st["logged_in"] is True and st["account_uin"] == "123456789"
    assert st["account_source"] == "profile_dir"
    assert st["login_window"] is None

    def _noop() -> None:
        return None
    assert mgr.prepare()["started"] is False  # already prepared
    assert read_profile_uins(mgr.profile_dir) == ["123456789"]
    assert parse_binding_uin({"uin": "987654321"}) == "987654321"
    assert parse_binding_uin({"data": {"bot": {"account": 123456789}}}) == "123456789"
    assert parse_binding_uin({"other": "x"}) == ""
    assert is_default_profile_dir(mgr.profile_dir) is True
    # Real user profile guard: the real Documents/Tencent Files must never be treated as isolated.
    assert is_default_profile_dir(Path.home()) is False
    assert is_default_profile_dir(Path.home() / "Documents" / "Tencent Files") is False


def test_cmdline_uin_takes_priority_over_profile_and_binding(tmp_path: Path):
    mgr, wq, wp, src = _make_manager(tmp_path)
    mgr.prepare()
    _wait_ready(mgr)
    _logged_in(mgr, wq, wp, uin="123456789")
    # A stale numeric dir from an older account must not override the cmdline uin.
    (mgr.profile_dir / "Documents" / "Tencent Files" / "555555555").mkdir(parents=True)
    st = mgr.status()
    assert st["logged_in"] is True and st["account_uin"] == "123456789"
    assert st["account_source"] == "cmdline"


def test_qr_only_captures_dedicated_login_window(tmp_path: Path):
    mgr, wq, wp, src = _make_manager(tmp_path)
    mgr.prepare()
    _wait_ready(mgr)
    assert mgr.qr()["code"] == "isolated_not_running"
    wq.procs = [
        {"pid": 4242, "path": str(mgr.qq_exe), "command_line": "x", "main": True},
        {"pid": 5001, "path": r"E:\QQ\QQ.exe", "command_line": "x", "main": True},
    ]
    wq.windows = [
        {"hwnd": 111, "pid": 4242, "title": "QQ", "w": 320, "h": 460, "visible": True},
        {"hwnd": 444, "pid": 5001, "title": "QQ", "w": 320, "h": 460, "visible": True},
    ]
    res = mgr.qr()
    assert res["ok"] is True and res["logged_in"] is False
    assert res["hwnd"] == 111 and res["width"] == 320 and res["height"] == 460
    assert res["qr_image_data_url"] == PNG_DATA_URL
    assert wq.captured == [111]  # never the personal 444
    # Logged in -> no QR capture.
    wq.procs = [{"pid": 4242, "path": str(mgr.qq_exe), "command_line": "x --from-multiple-login 123456789", "main": True}]
    wq.windows = [{"hwnd": 222, "pid": 4242, "title": "QQ", "w": 1280, "h": 760, "visible": True}]
    wq.captured.clear()
    r2 = mgr.qr()
    assert r2["ok"] is True and r2["logged_in"] is True and r2.get("no_qr") is True
    assert wq.captured == []
    # Capture failure is reported cleanly.
    wq.procs = [{"pid": 4242, "path": str(mgr.qq_exe), "command_line": "x", "main": True}]
    wq.windows = [{"hwnd": 111, "pid": 4242, "title": "QQ", "w": 320, "h": 460, "visible": True}]
    wq.qr_ok = False
    r3 = mgr.qr()
    assert r3["ok"] is False and r3["code"] == "capture_failed"
    # Save to file (no base64 in response).
    wq.qr_ok = True
    out = tmp_path / "qr" / "login.png"
    saved = mgr.qr_save(str(out))
    assert saved["ok"] is True and out.is_file() and out.read_bytes().startswith(b"\x89PNG")


def test_stop_only_terminates_verified_dedicated_processes(tmp_path: Path):
    mgr, wq, wp, src = _make_manager(tmp_path)
    mgr.prepare()
    _wait_ready(mgr)
    _logged_in(mgr, wq, wp)
    wp.paths = {4242: str(mgr.qq_exe), 4243: str(mgr.qq_exe), 5001: r"E:\QQ\QQ.exe"}
    wp.alive = {4242, 4243, 5001}
    r = mgr.stop_qq()
    assert r["ok"] is True and r["personal_untouched"] is True
    assert sorted(r["stopped"]) == [4242, 4243]
    assert 5001 not in wp.terminated
    assert 5001 in wp.alive
    # Image-path verification immediately before kill: spoofed path is refused.
    wp2 = FakeWinProc(paths={}, alive={777})
    wq.procs = [{"pid": 777, "path": str(mgr.qq_exe), "command_line": "x", "main": True}]
    mgr.winproc = wp2  # live path check now returns "" -> ownership unverified
    r2 = mgr.stop_qq()
    assert r2["ok"] is False and r2["failed"] and r2["failed"][0]["code"] == "ownership_unverified"
    assert wp2.terminated == []


# --------------------------------------------------------------------- supervisor/auto bridge

def test_supervisor_starts_bridge_only_after_dedicated_login(tmp_path: Path):
    mgr, wq, wp, src = _make_manager(tmp_path)
    mgr.prepare()
    _wait_ready(mgr)
    fake = FakeNeroNet(mgr.neronet_data_dir)
    mgr.neronet = fake
    sup = IsolatedSupervisor(mgr, fake, {"onebot_http_port": 13010, "onebot_ws_port": 13011, "webui_port": 15099},
                             ready_probe=lambda: fake.probe, retry_sec=0.1)
    # No dedicated QQ -> no bridge start.
    r = sup.tick()
    assert r["state"] == "stopped" and r["ready"] is False
    assert not any(c[0] == "start" for c in fake.calls)
    # Login window only (not logged in) -> still waiting, no bridge start.
    wq.procs = [{"pid": 4242, "path": str(mgr.qq_exe), "command_line": "x", "main": True},
                {"pid": 5001, "path": r"E:\QQ\QQ.exe", "command_line": "x --from-multiple-login 3423343950", "main": True}]
    wq.windows = [{"hwnd": 111, "pid": 4242, "title": "QQ", "w": 320, "h": 460, "visible": True}]
    r = sup.tick()
    assert r["state"] == "stopped" and not any(c[0] == "start" for c in fake.calls)
    # Login completes on dedicated process/profile -> auto configure + start.
    _logged_in(mgr, wq, wp)
    r = sup.tick()
    assert r["state"] == "starting" and r["uin"] == "123456789"
    starts = [c for c in fake.calls if c[0] == "start"]
    assert len(starts) == 1
    kw = starts[0][1]
    assert kw["bot_pid"] == 4242 and kw["admin_pid"] is None  # no -AdminPid: personal QQ exits must not wedge us
    assert kw["trusted_exe"] == str(mgr.qq_exe)
    assert kw["confirm_inject"] is False and kw["_skip_configure"] is True
    assert (fake.config_dir / "onebot_123456789.json").is_file()
    binding = json.loads((mgr.neronet_data_dir / "account-binding.json").read_text(encoding="utf-8"))
    assert binding["uin"] == "123456789" and binding["enrolledPid"] == 4242
    assert mgr.deployment_profile_path.is_file()
    dep = json.loads(mgr.deployment_profile_path.read_text(encoding="utf-8"))
    assert dep["qqExecutable"] == str(mgr.qq_exe)
    assert dep["mode"] == "portable" and dep["schema"] == 1
    assert set(dep["managementHosts"]) == {"127.0.0.1", "::1", "localhost"}
    # Next tick: OneBot online -> ready.
    r = sup.tick()
    assert r["state"] == "ready" and r["ready"] is True and r["onebot_http_ok"] is True and r["uin"] == "123456789"
    # QQ logged out / closed -> stops owned bridge only.
    wq.procs = [{"pid": 5001, "path": r"E:\QQ\QQ.exe", "command_line": "x --from-multiple-login 3423343950", "main": True}]
    wq.windows = []
    r = sup.tick()
    assert r["state"] == "stopped" and fake.owned == []
    assert any(c[0] == "stop" for c in fake.calls)


def test_supervisor_marks_error_when_start_fails_and_retries(tmp_path: Path):
    mgr, wq, wp, src = _make_manager(tmp_path)
    mgr.prepare()
    _wait_ready(mgr)
    fake = FakeNeroNet(mgr.neronet_data_dir)
    fake.start_result = {"ok": False, "code": "port_in_use", "error": "端口已被占用"}
    mgr.neronet = fake
    _logged_in(mgr, wq, wp)
    sup = IsolatedSupervisor(mgr, fake, {"onebot_http_port": 13010}, ready_probe=lambda: fake.probe, retry_sec=60)
    r = sup.tick()
    assert r["state"] == "error" and r["code"] == "port_in_use"
    # Retry backoff prevents hammering while waiting.
    r2 = sup.tick()
    assert r2["state"] == "error"


def test_supervisor_refuses_account_mismatch_and_auto_off(tmp_path: Path):
    mgr, wq, wp, src = _make_manager(tmp_path, auto_bridge=False)
    mgr.prepare()
    _wait_ready(mgr)
    fake = FakeNeroNet(mgr.neronet_data_dir)
    mgr.neronet = fake
    _logged_in(mgr, wq, wp)
    sup = IsolatedSupervisor(mgr, fake, {"onebot_http_port": 13010}, ready_probe=lambda: fake.probe)
    r = sup.tick()
    assert r["state"] == "stopped" and "自动桥接已关闭" in r["message"]
    assert not any(c[0] == "start" for c in fake.calls)
    # Auto on but NeroNet remembers another account -> error, never attach.
    mgr.auto_bridge = True
    mgr.bound_uin = lambda: "999888777"  # type: ignore[method-assign]
    r2 = sup.tick()
    assert r2["state"] == "error" and r2["code"] == "account_mismatch"
    assert not any(c[0] == "start" for c in fake.calls)


def test_supervisor_restart_bridge_resets_and_rebridges(tmp_path: Path):
    mgr, wq, wp, src = _make_manager(tmp_path)
    mgr.prepare()
    _wait_ready(mgr)
    fake = FakeNeroNet(mgr.neronet_data_dir)
    mgr.neronet = fake
    _logged_in(mgr, wq, wp)
    sup = IsolatedSupervisor(mgr, fake, {"onebot_http_port": 13010}, ready_probe=lambda: fake.probe, retry_sec=60)
    sup.tick()
    assert len(fake.owned) == 1
    res = sup.restart_bridge()
    assert res["ok"] is True
    # restart stops old owned node and immediately re-starts through tick
    assert res["stopped"] == [9001]
    assert any(c[0] == "stop" for c in fake.calls)
    assert len([c for c in fake.calls if c[0] == "start"]) == 2
    assert res["bridge"]["state"] in ("starting", "ready")


# --------------------------------------------------------------------- NeroNet trust gate / deployment

def test_neronet_trusted_gate_only_allows_verified_isolated_exe(tmp_path: Path):
    home = tmp_path / "home"
    home.mkdir()
    neronet = home / "neronet"
    (neronet / "app").mkdir(parents=True)
    (neronet / "app" / "index.mjs").write_text("// fake", encoding="utf-8")
    node = tmp_path / "node.exe"
    node.write_bytes(b"MZ")
    isolated_exe = str(tmp_path / "isolated" / "QQ" / "QQ.exe")
    personal_exe = r"E:\QQ\QQ.exe"
    paths = {4242: isolated_exe, 5001: personal_exe}
    spawned: List[Dict[str, Any]] = []

    class Proc:
        pid = 7001

    def spawn(args, env):
        spawned.append({"args": list(args), "env": dict(env)})
        return Proc()

    def fake_pid_alive(pid: int) -> bool:
        return pid in (7001, 4242, 5001)

    mgr = NeroNetManager(home, {
        "node_path": str(node), "onebot_http_port": 19310, "onebot_ws_port": 19311, "webui_port": 19399,
        "allow_port_conflict": True,
    }, install_dir=neronet, data_dir=home / "iso-data", deployment_profile=home / "iso" / "deploy.json",
        state_dir=home / "iso-state", spawn_fn=spawn, pid_alive_fn=fake_pid_alive,
        process_image_path_fn=lambda pid: paths.get(int(pid), ""),
        terminate_pid_fn=lambda pid: True, port_in_use_fn=lambda port: False,
        node_resolver=lambda: {"ok": True, "path": str(node), "version": "24.0.0"},
        qq_processes_fn=lambda: [], qq_pids_fn=lambda: [])
    (home / "iso").mkdir(parents=True, exist_ok=True)
    (home / "iso" / "deploy.json").write_text("{}", encoding="utf-8")
    # Personal PID without explicit confirm -> rejected even with trusted_exe.
    r = mgr.start_bridge(bot_pid=5001, confirm_inject=False, trusted_exe=isolated_exe, _skip_configure=True)
    assert r["ok"] is False and r["code"] == "inject_confirm_required"
    assert spawned == []
    # Dedicated PID verified by image path -> allowed without confirm_inject; deployment args present.
    r2 = mgr.start_bridge(bot_pid=4242, admin_pid=5001, confirm_inject=False, trusted_exe=isolated_exe, _skip_configure=True)
    assert r2["ok"] is True and r2["mode"] == "isolated_bot_pid"
    args = spawned[-1]["args"]
    assert "-BotPid" in args and args[args.index("-BotPid") + 1] == "4242"
    assert "-AdminPid" in args and args[args.index("-AdminPid") + 1] == "5001"
    assert "-DeploymentProfile" in args and str(home / "iso" / "deploy.json") in args
    assert "-HomeDirectory" in args and str(home / "iso-data") in args
    assert spawned[-1]["env"]["NERONET_ONEBOT_HTTP_PORT"] == "19310"
    # Explicit confirm still works for legacy compatibility.
    r3 = mgr.start_bridge(bot_pid=5001, confirm_inject=True, _skip_configure=True)
    assert r3["ok"] is True and r3["mode"] == "confirmed_bot_pid"


def test_configure_onebot_for_captured_uin_writes_to_isolated_data_dir(tmp_path: Path):
    home = tmp_path / "home"
    home.mkdir()
    neronet = home / "neronet"
    (neronet / "app").mkdir(parents=True)
    (neronet / "app" / "index.mjs").write_text("// fake", encoding="utf-8")
    node = tmp_path / "node.exe"
    node.write_bytes(b"MZ")
    mgr = NeroNetManager(home, {
        "node_path": str(node), "onebot_http_port": 19310, "onebot_ws_port": 19311, "webui_port": 19399,
        "allow_port_conflict": True,
    }, install_dir=neronet, data_dir=home / "iso-data", deployment_profile=home / "iso" / "deploy.json",
        state_dir=home / "iso-state", spawn_fn=lambda a, e: SimpleNamespace(pid=7002),
        pid_alive_fn=lambda pid: False, process_image_path_fn=lambda pid: "",
        terminate_pid_fn=lambda pid: True, port_in_use_fn=lambda port: False,
        node_resolver=lambda: {"ok": True, "path": str(node), "version": "24.0.0"},
        qq_processes_fn=lambda: [], qq_pids_fn=lambda: [])
    # No binding yet -> configure without uin fails, with captured uin succeeds.
    assert mgr.configure_onebot(restart=False)["ok"] is False
    r = mgr.configure_onebot(restart=False, uin="123456789")
    assert r["ok"] is True
    cfg_path = home / "iso-data" / "config" / "onebot_123456789.json"
    assert cfg_path.is_file()
    cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
    srv = cfg["networks"]["httpServers"][0]
    assert srv["host"] == "127.0.0.1" and srv["port"] == 19310
    assert srv["accessToken"]  # token written privately, never returned
    assert "accessToken" not in r and "token" not in json.dumps(r).lower()
    # Legacy <neronet>/data is untouched.
    assert not (neronet / "data" / "config").exists()
    assert mgr.configure_onebot(restart=False, uin="bad")["ok"] is False


def test_bridge_service_isolated_status_and_actions(tmp_path: Path):
    src = _source_tree(tmp_path)
    home = tmp_path / "home"
    home.mkdir()
    wq = FakeWinQR()
    wp = FakeWinProc()
    mgr = IsolatedQQManager(home, {"qq_path": str(src / "QQ.exe"),
                                   "isolated_qq": {"source_qq_path": str(src / "QQ.exe"), "auto_bridge": True}},
                            win_qr_module=wq, winproc_module=wp, copy_fn=_fast_copy, launch_wait_sec=0.0,
                            neronet_install_dir=home / "neronet")
    fake = FakeNeroNet(mgr.neronet_data_dir)
    sup = IsolatedSupervisor(mgr, fake, {"onebot_http_port": 19310, "onebot_ws_port": 19311, "webui_port": 19399},
                             ready_probe=lambda: fake.probe, retry_sec=60)
    svc = BridgeService(home, {"port": 19195, "qq_path": str(src / "QQ.exe")},
                        isolated_manager=mgr, isolated_neronet_manager=fake, isolated_supervisor=sup)
    # status/compat_status carry the isolated summary (backward-compatible additive key).
    s = svc.status()
    assert s["isolated"]["enabled"] is True and s["isolated"]["prepared"] is False
    assert svc.compat_status()["isolated"]["bridge"]["state"] == "stopped"
    assert svc.isolated_status()["ok"] is True
    r = svc.isolated_prepare({})
    assert r["ok"] is True and r["started"] is True
    _wait_ready(mgr)
    st = svc.isolated_status()
    assert st["isolated"]["prepared"] is True
    # QR before running -> graceful error.
    assert svc.isolated_qr()["code"] == "isolated_not_running"
    # Simulate dedicated login window; qr service returns capture.
    wq.procs = [{"pid": 4242, "path": str(mgr.qq_exe), "command_line": "x", "main": True},
                {"pid": 5001, "path": r"E:\QQ\QQ.exe", "command_line": "x", "main": True}]
    wq.windows = [{"hwnd": 111, "pid": 4242, "title": "QQ", "w": 320, "h": 460, "visible": True},
                  {"hwnd": 444, "pid": 5001, "title": "QQ", "w": 320, "h": 460, "visible": True}]
    q = svc.isolated_qr()
    assert q["ok"] is True and q["hwnd"] == 111 and wq.captured == [111]
    wp.paths = {4242: str(mgr.qq_exe), 5001: r"E:\QQ\QQ.exe"}
    wp.alive = {4242, 5001}
    # Launch via manager fake popen is not needed here: stop returns cleanly.
    stop = svc.isolated_stop({})
    assert stop["ok"] is True and stop["personal_untouched"] is True
    assert "bridge" in stop and stop["bridge"]["state"] in ("stopped", "starting", "ready", "error")
    br = svc.isolated_bridge_restart({})
    assert br["ok"] is True and "bridge" in br
    # Legacy /qq/open-qq path still exists (compat only) and is not used by the isolated flow.
    assert hasattr(svc, "open_qq")


# --------------------------------------------------------------------- one-click connect / no candidate windows

class FakeOneBotNeroNet(FakeNeroNet):
    def __init__(self, data_dir: Path, config_dir: Optional[Path] = None):
        super().__init__(data_dir, config_dir)
        self.onebot_calls: List[Tuple[str, Any]] = []
        self.onebot_configured = False

    def onebot_call(self, action: str, params: Optional[Dict[str, Any]] = None, timeout: float = 5.0) -> Dict[str, Any]:
        self.onebot_calls.append((action, params or {}))
        return {"ok": True, "status": "ok", "retcode": 0, "data": {"action": action}}

    def status(self) -> Dict[str, Any]:
        return {"bridge_running": bool(self.owned), "owned_processes": self.owned_summary(),
                "onebot_configured": True, "onebot_http": self.onebot_probe(),
                "onebot_http_port": 19310, "onebot_ws_port": 19311}


def test_stale_profile_and_binding_do_not_fake_login_on_qr_screen(tmp_path: Path):
    mgr, wq, wp, src = _make_manager(tmp_path)
    mgr.prepare()
    _wait_ready(mgr)
    tf = mgr.profile_dir / "Documents" / "Tencent Files"
    (tf / "123456789").mkdir(parents=True, exist_ok=True)
    # Stale binding file for the same account.
    mgr.ensure_binding("123456789", 4242)
    # Relaunched dedicated QQ shows its 320x460 QR login window again (no main window).
    wq.procs = [{"pid": 4242, "path": str(mgr.qq_exe), "command_line": "x", "main": True}]
    wq.windows = [{"hwnd": 111, "pid": 4242, "title": "QQ", "w": 320, "h": 460, "visible": True}]
    st = mgr.status()
    assert st["logged_in"] is False and st["account_uin"] == ""
    assert st["login_window"] and st["login_window"]["hwnd"] == 111
    # QR capture still serves the dedicated login window (never claims no_qr).
    q = mgr.qr()
    assert q["ok"] is True and q["logged_in"] is False and q.get("hwnd") == 111
    # Only the binding file on disk (no cmdline/profile account) is also not a login proof.
    (tf / "123456789").rmdir()
    wq.windows = []
    st2 = mgr.status()
    assert st2["logged_in"] is False


def test_bridge_qr_suppresses_candidate_windows_in_isolated_mode(tmp_path: Path):
    mgr, wq, wp, src = _make_manager(tmp_path)
    fake = FakeOneBotNeroNet(mgr.neronet_data_dir)
    mgr.neronet = fake

    class LegacyQR(FakeWinQR):
        def get_qq_qr(self, hwnd=None):
            return {"ok": False, "code": "qq_window_not_found", "likely_logged_in": True,
                    "message": "检测到较大的 QQ 窗口，可能已登录主界面",
                    "candidate_windows": [{"hwnd": 6820344, "title": "QQ", "w": 960, "h": 640}]}

    lqr = LegacyQR()
    svc = BridgeService(tmp_path / "bhome", {"port": 19196, "isolated_qq": {"enabled": True}},
                        win_qr_module=lqr, isolated_manager=mgr, isolated_neronet_manager=fake)
    # Dedicated not running -> legacy result returned without candidate_windows or misleading hint.
    r = svc.qr()
    assert "candidate_windows" not in r and "likely_logged_in" not in r
    assert "一键接入" in r["message"]
    # Dedicated running with a 320x460 login window + 960x640 main window of personal QQ ->
    # /qq/qr routes directly to the dedicated login window capture.
    mgr.qq_exe.parent.mkdir(parents=True, exist_ok=True)
    mgr.qq_exe.write_bytes(b"MZ")
    lqr.procs = [
        {"pid": 4242, "path": str(mgr.qq_exe), "command_line": "x", "main": True},
        {"pid": 5001, "path": r"E:\QQ\QQ.exe", "command_line": "x", "main": True},
    ]
    lqr.windows = [
        {"hwnd": 111, "pid": 4242, "title": "QQ", "w": 320, "h": 460, "visible": True},
        {"hwnd": 6820344, "pid": 5001, "title": "QQ", "w": 960, "h": 640, "visible": True},
    ]
    wq.procs = list(lqr.procs)
    wq.windows = list(lqr.windows)
    r2 = svc.qr()
    assert r2["ok"] is True and r2["hwnd"] == 111 and r2.get("via") == "isolated_only"
    assert "candidate_windows" not in r2
    assert wq.captured == [111] and 6820344 not in wq.captured


class FakeInstallableNeroNet(FakeOneBotNeroNet):
    def __init__(self, data_dir: Path):
        super().__init__(data_dir)
        self.index_mjs = data_dir.parent / "neronet" / "app" / "index.mjs"
        self._update_thread = None
        self.node_ok = True
        self.install_calls = 0

    def resolve_node(self) -> Dict[str, Any]:
        return {"ok": self.node_ok, "code": "ok" if self.node_ok else "node_missing",
                "path": "node.exe" if self.node_ok else "", "error": "" if self.node_ok else "未找到 Node.js"}

    def install_or_update(self, background: bool = True, download_only: bool = False) -> Dict[str, Any]:
        self.install_calls += 1
        return {"ok": True, "started": True, "update": {"state": "downloading"}}


def test_supervisor_auto_installs_missing_neronet_then_bridges(tmp_path: Path):
    mgr, wq, wp, src = _make_manager(tmp_path)
    mgr.prepare()
    _wait_ready(mgr)
    fake = FakeInstallableNeroNet(mgr.neronet_data_dir)
    mgr.neronet = fake
    _logged_in(mgr, wq, wp)
    sup = IsolatedSupervisor(mgr, fake, {"onebot_http_port": 19310}, ready_probe=lambda: fake.probe, retry_sec=30)
    r = sup.tick()
    assert r["state"] == "starting" and r["code"] == "installing_neronet" and r["ready"] is False
    assert fake.install_calls == 1
    assert not any(c[0] == "start" for c in fake.calls)  # bridge not started before NeroNet installed
    # Simulate install completing -> next tick bridges immediately (ignores install cooldown).
    fake.index_mjs.parent.mkdir(parents=True, exist_ok=True)
    fake.index_mjs.write_text("// neronet", encoding="utf-8")
    r2 = sup.tick()
    assert r2["state"] == "starting" and r2["code"] != "installing_neronet"
    assert any(c[0] == "start" for c in fake.calls)
    assert (fake.config_dir / "onebot_123456789.json").is_file()


def test_supervisor_reports_node_missing_for_neronet_install(tmp_path: Path):
    mgr, wq, wp, src = _make_manager(tmp_path)
    mgr.prepare()
    _wait_ready(mgr)
    fake = FakeInstallableNeroNet(mgr.neronet_data_dir)
    fake.node_ok = False
    mgr.neronet = fake
    _logged_in(mgr, wq, wp)
    sup = IsolatedSupervisor(mgr, fake, {"onebot_http_port": 19310}, ready_probe=lambda: fake.probe)
    r = sup.tick()
    assert r["state"] == "error" and r["code"] == "node_missing"
    assert fake.install_calls == 0


def _make_connect_service(tmp_path: Path):
    src = _source_tree(tmp_path)
    home = tmp_path / "home"
    home.mkdir()
    wq = FakeWinQR()
    wp = FakeWinProc()
    mgr = IsolatedQQManager(home, {"qq_path": str(src / "QQ.exe"),
                                   "isolated_qq": {"source_qq_path": str(src / "QQ.exe"), "auto_bridge": True}},
                            win_qr_module=wq, winproc_module=wp, copy_fn=_fast_copy, launch_wait_sec=0.0,
                            neronet_install_dir=home / "neronet")
    mgr.qq_exe.parent.mkdir(parents=True, exist_ok=True)
    mgr.qq_exe.write_bytes(b"MZ dedicated")
    fake = FakeInstallableNeroNet(mgr.neronet_data_dir)
    fake.index_mjs.parent.mkdir(parents=True, exist_ok=True)
    fake.index_mjs.write_text("// neronet", encoding="utf-8")
    mgr.neronet = fake
    sup = IsolatedSupervisor(mgr, fake, {"onebot_http_port": 19310, "onebot_ws_port": 19311, "webui_port": 19399},
                             ready_probe=lambda: fake.probe, retry_sec=60)
    svc = BridgeService(home, {"port": 19197, "qq_path": str(src / "QQ.exe"),
                               "isolated_qq": {"source_qq_path": str(src / "QQ.exe"), "auto_bridge": True}},
                        isolated_manager=mgr, isolated_neronet_manager=fake, isolated_supervisor=sup)
    return svc, mgr, fake, sup, wq, wp


def test_isolated_connect_one_click_full_flow_and_onebot_routing(tmp_path: Path):
    svc, mgr, fake, sup, wq, wp = _make_connect_service(tmp_path)
    # Pre-install missing NeroNet while launching the dedicated QQ.
    fake.index_mjs.unlink()

    def fake_launch(source=None):
        fake_launch.calls += 1
        wq.procs = [{"pid": 4242, "path": str(mgr.qq_exe), "command_line": "x", "main": True}]
        wq.windows = [{"hwnd": 111, "pid": 4242, "title": "QQ", "w": 320, "h": 460, "visible": True}]
        wp.paths[4242] = str(mgr.qq_exe)
        wp.alive.add(4242)
        return {"ok": True, "launched": True, "login_window": {"hwnd": 111}}

    fake_launch.calls = 0
    mgr.launch = fake_launch  # type: ignore[method-assign]
    r1 = svc.isolated_connect({})
    assert r1["ok"] is True and r1["action"] == "awaiting_login"
    assert r1["login_window"]["hwnd"] == 111
    assert fake.install_calls == 1  # NeroNet auto-install kicked off before user scans

    # Running, still on QR page -> awaiting_login, no bridge attached, no candidate windows.
    r2 = svc.isolated_connect({})
    assert r2["ok"] is True and r2["action"] == "awaiting_login"
    assert not any(c[0] == "start" for c in fake.calls)

    # User scans on phone -> dedicated account captured; one-click connect bridges immediately.
    wq.procs[0]["command_line"] = f'"x" --from-multiple-login 123456789 ""'
    wq.windows = [{"hwnd": 222, "pid": 4242, "title": "QQ", "w": 960, "h": 640, "visible": True}]
    fake.index_mjs.write_text("// neronet", encoding="utf-8")
    r3 = svc.isolated_connect({})
    assert r3["ok"] is True and r3["action"] == "bridging"
    assert r3["bridge"]["uin"] == "123456789"
    assert (fake.data_dir / "account-binding.json").is_file()

    # Supervisor finishes -> OneBot online; next connect is idempotent ready (no restart).
    r4 = svc.isolated_connect({})
    assert r4["ok"] is True and r4["action"] == "ready"
    start_count = len([c for c in fake.calls if c[0] == "start"])
    r5 = svc.isolated_connect({})
    assert r5["action"] == "ready"
    assert len([c for c in fake.calls if c[0] == "start"]) == start_count

    # OneBot calls / status / configure route to the isolated NeroNet, not legacy.
    ob = svc.onebot_status()
    assert ob["via"] == "isolated_auto" and ob["online"] is True and ob["self_id"] == "123456789"
    call = svc.onebot_call({"action": "get_status", "params": {}})
    assert call["ok"] is True and fake.onebot_calls[-1][0] == "get_status"
    assert svc.status()["onebot"]["configured"] is True


def test_isolated_connect_reports_account_mismatch_clearly(tmp_path: Path):
    svc, mgr, fake, sup, wq, wp = _make_connect_service(tmp_path)
    _logged_in(mgr, wq, wp, uin="123456789")
    mgr.ensure_binding("999999999", 5001)
    r = svc.isolated_connect({})
    assert r["ok"] is False and r["action"] == "bridge_error" and r["code"] == "account_mismatch"
    assert r["error"]
