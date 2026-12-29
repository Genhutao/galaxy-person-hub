"""Dedicated isolated QQ instance + automatic OneBot/NeroNet bridge.

The main program owns a private copy of QQ (``<home>/isolated/QQ``) and a private
profile directory (``<home>/isolated/profile``). Launching the copy with
redirected USERPROFILE/APPDATA/LOCALAPPDATA/TEMP and ``--user-data-dir`` produces
a clean login window that is fully isolated from personal QQ: no personal
account is auto-logged-in, no personal data directory is touched, and the
personal QQ processes are never terminated, injected or restarted.

Only processes whose full image path equals the dedicated ``QQ.exe`` are
considered "owned". The bridge auto-detects the dedicated account after login
and starts NeroNet with a deployment profile whose ``qqExecutable`` points at
the dedicated copy, so personal QQ can never be attached.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

from . import win_qr, winproc
from .compat import atomic_write_json, clip, private_write_text, read_json

DEFAULT_COPY_TIMEOUT = 900.0
UIN_RE = re.compile(r"\d{5,12}")
_MAIN_FLAG_RE = re.compile(r"--from-multiple-login\s+(\d{5,12})|(?:^|\s)-login\s+(\d{5,12})|--uin[=\s]+(\d{5,12})")
_VER_RE = re.compile(r"(\d+)\.(\d+)\.(\d+)(?:-(\d+))?")


def _norm(p: Any) -> str:
    return os.path.normcase(os.path.normpath(str(p or "")))


def _same_path(a: Any, b: Any) -> bool:
    return bool(a) and bool(b) and _norm(a) == _norm(b)


def active_qq_version(qq_dir: os.PathLike | str) -> str:
    """Read the active QQ version (versions/config.json curVersion, else newest dir)."""
    base = Path(qq_dir)
    try:
        cfg = read_json(base / "versions" / "config.json", {})
        cur = str(cfg.get("curVersion") or "").strip() if isinstance(cfg, dict) else ""
        if _VER_RE.search(cur):
            return cur
    except Exception:
        pass
    best = ""
    try:
        for d in (base / "versions").iterdir():
            name = d.name
            if not d.is_dir() or not _VER_RE.search(name):
                continue
            if not best or _ver_key(name) > _ver_key(best):
                best = name
    except Exception:
        pass
    if best:
        return best
    try:
        from .qq_manager import read_qq_version
        info = read_qq_version(base / "QQ.exe")
        return str(info.get("raw") or info.get("version") or "") if isinstance(info, dict) else ""
    except Exception:
        return ""


def _ver_key(ver: str) -> Tuple[int, ...]:
    m = _VER_RE.search(str(ver or ""))
    if not m:
        return (0, 0, 0, 0)
    return tuple(int(x or 0) for x in m.groups())


def read_profile_uins(profile_dir: os.PathLike | str) -> List[str]:
    """Account uins present in the dedicated profile's Documents/Tencent Files."""
    base = Path(profile_dir) / "Documents" / "Tencent Files"
    found: List[Tuple[float, str]] = []
    try:
        for d in base.iterdir():
            if not d.is_dir() or not UIN_RE.fullmatch(d.name):
                continue
            try:
                mt = max((d.stat().st_mtime, d.parent.stat().st_mtime))
            except OSError:
                mt = 0.0
            found.append((float(mt), d.name))
    except OSError:
        return []
    found.sort(key=lambda x: x[0], reverse=True)
    return [n for _, n in found]


def real_documents_tencent_files() -> Path:
    return Path.home() / "Documents" / "Tencent Files"


def read_real_documents_uins() -> List[str]:
    """Names only (read-only): numeric account dirs under the real Documents/Tencent Files.

    Used solely as a differential fallback when QQ refuses the redirected
    Documents folder and saves the dedicated account under My Documents.
    """
    base = real_documents_tencent_files()
    out: List[str] = []
    try:
        for d in base.iterdir():
            if d.is_dir() and UIN_RE.fullmatch(d.name):
                out.append(d.name)
    except OSError:
        return []
    return sorted(out)


def is_default_profile_dir(profile_dir: os.PathLike | str) -> bool:
    """Guard: never read account dirs if the profile maps onto the real user's Documents/Tencent Files."""
    try:
        prof = Path(profile_dir).resolve()
        real_user = Path.home().resolve()
    except Exception:
        return False
    try:
        if prof == real_user:
            return False
        target = (prof / "Documents" / "Tencent Files").resolve()
        real_target = (real_user / "Documents" / "Tencent Files").resolve()
        if target == real_target:
            return False
        if target in real_target.parents or real_target in target.parents:
            return False
    except Exception:
        pass
    return True


def _copy_tree(src: Path, dst: Path, timeout: float = DEFAULT_COPY_TIMEOUT) -> Dict[str, Any]:
    """Copy the official QQ install into the dedicated directory (read-only source).

    robocopy is used on Windows (multithreaded, tolerant of files opened by the
    running personal QQ); a shutil fallback covers other platforms/tests.
    """
    src, dst = Path(src), Path(dst)
    if not src.is_dir():
        return {"ok": False, "code": "source_dir_missing", "error": f"源目录不存在：{src}"}
    if _same_path(src, dst) or _same_path(dst, src):
        return {"ok": False, "code": "source_is_target", "error": "源目录与专属目录相同，拒绝复制"}
    dst.mkdir(parents=True, exist_ok=True)
    if sys.platform.startswith("win") and shutil.which("robocopy"):
        cmd = ["robocopy", str(src), str(dst), "/E", "/MT:16", "/NFL", "/NDL", "/NJH", "/NJS", "/NP", "/R:1", "/W:1"]
        try:
            r = subprocess.run(cmd, capture_output=True, timeout=timeout)
            rc = int(r.returncode or 0)
            ok = rc <= 7  # robocopy: 0..7 are success codes
            err = ""
            if not ok:
                tail = (r.stdout or b"")[-400:].decode("mbcs", "replace") if isinstance(r.stdout, bytes) else str(r.stdout or "")[-400:]
                err = f"robocopy 退出码 {rc}：{clip(tail, 180)}"
            return {"ok": ok, "code": "" if ok else "copy_failed", "error": err, "exit_code": rc, "tool": "robocopy"}
        except subprocess.TimeoutExpired:
            return {"ok": False, "code": "copy_timeout", "error": f"复制超时（>{int(timeout)}s）", "tool": "robocopy"}
        except Exception as e:
            return {"ok": False, "code": "copy_failed", "error": f"{type(e).__name__}: {clip(str(e), 160)}", "tool": "robocopy"}
    try:
        shutil.copytree(src, dst, dirs_exist_ok=True)
        return {"ok": True, "code": "", "error": "", "exit_code": 0, "tool": "copytree"}
    except Exception as e:
        return {"ok": False, "code": "copy_failed", "error": f"{type(e).__name__}: {clip(str(e), 160)}", "tool": "copytree"}


def parse_binding_uin(binding: Any) -> str:
    def pick(obj: Any) -> str:
        if isinstance(obj, dict):
            for k in ("uin", "account", "qq", "user_id", "self_id", "bot_uin", "account_uin"):
                v = obj.get(k)
                if isinstance(v, (str, int)) and UIN_RE.fullmatch(str(v).strip()):
                    return str(v).strip()
            for v in obj.values():
                got = pick(v)
                if got:
                    return got
        elif isinstance(obj, list):
            for v in obj:
                got = pick(v)
                if got:
                    return got
        return ""
    return pick(binding)


class IsolatedQQManager:
    """Owns the dedicated QQ copy/profile and its launch/stop/update/account state."""

    def __init__(
        self,
        home: os.PathLike | str,
        config: Dict[str, Any],
        *,
        win_qr_module: Any = None,
        winproc_module: Any = None,
        neronet_manager: Any = None,
        neronet_install_dir: Optional[os.PathLike | str] = None,
        popen_fn: Optional[Callable[..., Any]] = None,
        copy_fn: Optional[Callable[[Path, Path, float], Dict[str, Any]]] = None,
        process_fn: Optional[Callable[[], List[Dict[str, Any]]]] = None,
        windows_fn: Optional[Callable[[], List[Dict[str, Any]]]] = None,
        pid_alive_fn: Optional[Callable[[int], bool]] = None,
        terminate_pid_fn: Optional[Callable[[int], bool]] = None,
        sleep_fn: Optional[Callable[[float], None]] = None,
        launch_wait_sec: float = 2.4,
    ):
        self.home = Path(home)
        self.config = config
        self.win_qr = win_qr_module or win_qr
        self.winproc = winproc_module or winproc
        self.neronet = neronet_manager
        self.popen_fn = popen_fn or subprocess.Popen
        self.copy_fn = copy_fn or _copy_tree
        self.process_fn = process_fn or getattr(self.win_qr, "qq_process_details", None) or win_qr.qq_process_details
        self.windows_fn = windows_fn or getattr(self.win_qr, "list_windows", None) or win_qr.list_windows
        self.pid_alive_fn = pid_alive_fn or self.winproc.pid_alive
        self.terminate_pid_fn = terminate_pid_fn or self.winproc.terminate_pid
        self.sleep_fn = sleep_fn or time.sleep
        self.launch_wait_sec = float(launch_wait_sec)

        cfg = config.get("isolated_qq") if isinstance(config.get("isolated_qq"), dict) else {}
        if cfg.get("launch_wait_sec") is not None:
            try:
                self.launch_wait_sec = max(0.0, float(cfg.get("launch_wait_sec")))
            except (TypeError, ValueError):
                pass
        self.enabled = bool(cfg.get("enabled", True))
        self.auto_bridge = bool(cfg.get("auto_bridge", True))
        iso_dir = Path(str(cfg.get("dir") or (self.home / "isolated")))
        if not iso_dir.is_absolute():
            iso_dir = self.home / iso_dir
        self.dir = iso_dir
        self.qq_dir = Path(str(cfg.get("qq_dir") or (self.dir / "QQ")))
        if not self.qq_dir.is_absolute():
            self.qq_dir = self.dir / self.qq_dir
        self.qq_exe = Path(str(cfg.get("qq_exe") or (self.qq_dir / "QQ.exe")))
        if not self.qq_exe.is_absolute():
            self.qq_exe = self.qq_dir / self.qq_exe
        self.profile_dir = Path(str(cfg.get("profile_dir") or (self.dir / "profile")))
        if not self.profile_dir.is_absolute():
            self.profile_dir = self.dir / self.profile_dir
        self.neronet_data_dir = Path(str(cfg.get("neronet_data_dir") or (self.dir / "neronet-data")))
        if not self.neronet_data_dir.is_absolute():
            self.neronet_data_dir = self.dir / self.neronet_data_dir
        self.neronet_state_dir = self.dir / "neronet-state"
        self.deployment_profile_path = Path(str(cfg.get("neronet_deployment") or (self.dir / "neronet-deployment.json")))
        if not self.deployment_profile_path.is_absolute():
            self.deployment_profile_path = self.dir / self.deployment_profile_path
        self.source_override = str(cfg.get("source_qq_path") or "").strip()
        self.copy_timeout = float(cfg.get("copy_timeout_sec") or DEFAULT_COPY_TIMEOUT)
        self.state_path = self.dir / "state.json"
        self.prepare_path = self.dir / "prepare.json"
        self._lock = threading.RLock()
        self._worker: Optional[threading.Thread] = None
        self._launch_after_prepare = False
        self._relaunch_after_prepare = False
        if neronet_install_dir is not None:
            self.neronet_install_dir = Path(neronet_install_dir)
        else:
            self.neronet_install_dir = Path(str(config.get("neronet_dir") or (self.home / "neronet")))

    # ------------------------------------------------------------------ paths/config
    def _ensure_dirs(self) -> None:
        self.dir.mkdir(parents=True, exist_ok=True)
        self.qq_dir.mkdir(parents=True, exist_ok=True)

    def ensure_profile_dirs(self) -> None:
        # Pre-seeding Tencent Files\nt_qq\global makes QQ accept the redirected
        # Documents folder on the very first launch (otherwise it shows a
        # "cannot access personal folder -> My Documents" warning dialog even
        # though the folder is writable; empirically verified 2026-12-29).
        for sub in ("AppData/Roaming", "AppData/Local", "Documents", "Desktop", "Temp",
                    "Documents/Tencent Files/nt_qq/global", "Documents/Tencent Files/nt_qq/global/nt_data"):
            (self.profile_dir / sub).mkdir(parents=True, exist_ok=True)

    def resolve_source(self, explicit: Optional[str] = None) -> Tuple[Optional[Path], str]:
        """Resolve the official QQ install to copy/update from. Never the dedicated copy."""
        candidates: List[str] = []
        if explicit:
            candidates.append(str(explicit).strip().strip('"'))
        if self.source_override:
            candidates.append(self.source_override.strip('"'))
        qq_path_cfg = str(self.config.get("qq_path") or "").strip().strip('"')
        if qq_path_cfg:
            candidates.append(qq_path_cfg)
        for raw in candidates:
            p = Path(raw)
            if not p.is_absolute():
                p = self.home / p
            if p.name.lower() != "qq.exe" and p.is_dir():
                p = p / "QQ.exe"
            if p.is_file() and not _same_path(p, self.qq_exe):
                return p, ""
        # Auto-detect via registry/common paths as a last resort.
        try:
            info = self.win_qr.find_qq_executable([str(Path(c).parent) for c in candidates if c])
            detected = str(info.get("path") or "") if isinstance(info, dict) else ""
            if detected and Path(detected).is_file() and not _same_path(detected, self.qq_exe):
                return Path(detected), ""
        except Exception:
            pass
        return None, "未找到官方 QQ 安装（可用 source_qq_path / qq_path 指定源 QQ.exe，或先安装官方 QQ）"

    def _read_state(self) -> Dict[str, Any]:
        d = read_json(self.state_path, {})
        return d if isinstance(d, dict) else {}

    def _write_state(self, d: Dict[str, Any]) -> None:
        self._ensure_dirs()
        atomic_write_json(self.state_path, d, private=True)

    def _read_prepare(self) -> Dict[str, Any]:
        d = read_json(self.prepare_path, {})
        if not isinstance(d, dict):
            d = {}
        d.setdefault("state", "idle")
        d.setdefault("progress", 0)
        d.setdefault("message", "")
        d.setdefault("error", "")
        return d

    def _write_prepare(self, d: Dict[str, Any]) -> None:
        self._ensure_dirs()
        atomic_write_json(self.prepare_path, d, private=True)

    # ------------------------------------------------------------------ process helpers
    def _all_qq_processes(self) -> List[Dict[str, Any]]:
        try:
            rows = self.process_fn() or []
        except Exception:
            rows = []
        out: List[Dict[str, Any]] = []
        for r in rows:
            if not isinstance(r, dict):
                continue
            try:
                pid = int(r.get("pid") or 0)
            except (TypeError, ValueError):
                pid = 0
            if pid <= 0:
                continue
            out.append({"pid": pid, "path": str(r.get("path") or ""), "command_line": str(r.get("command_line") or ""),
                        "main": bool(r.get("main", False))})
        return out

    def iso_processes(self) -> List[Dict[str, Any]]:
        exe = _norm(self.qq_exe)
        return [p for p in self._all_qq_processes() if p["path"] and _norm(p["path"]) == exe]

    def personal_processes(self) -> List[Dict[str, Any]]:
        exe = _norm(self.qq_exe)
        return [p for p in self._all_qq_processes() if not (p["path"] and _norm(p["path"]) == exe)]

    def personal_count(self) -> int:
        return len(self.personal_processes())

    def personal_main_pid(self) -> Optional[int]:
        """Read-only pick of a personal QQ main PID (only used as -AdminPid exclusion)."""
        pers = [p for p in self.personal_processes() if p.get("main")]
        if not pers:
            return None
        try:
            wins = self.windows_fn() or []
        except Exception:
            wins = []
        by_pid: Dict[int, int] = {}
        for w in wins:
            try:
                pid = int(w.get("pid") or 0)
                area = int(w.get("w") or 0) * int(w.get("h") or 0)
            except (TypeError, ValueError):
                continue
            if pid and area > by_pid.get(pid, 0):
                by_pid[pid] = area
        best = max(pers, key=lambda p: by_pid.get(p["pid"], 0))
        return int(best["pid"])

    def _windows_for(self, pids: List[int]) -> List[Dict[str, Any]]:
        try:
            wins = self.windows_fn() or []
        except Exception:
            wins = []
        ids = {int(p) for p in pids}
        out = []
        for w in wins:
            try:
                if int(w.get("pid") or 0) not in ids:
                    continue
                if not w.get("visible"):
                    continue
                if int(w.get("w") or 0) < 80 or int(w.get("h") or 0) < 60:
                    continue
            except (TypeError, ValueError):
                continue
            out.append(w)
        return out

    def _pick_windows(self, wins: List[Dict[str, Any]]) -> Tuple[Optional[Dict[str, Any]], Optional[Dict[str, Any]]]:
        login: Optional[Dict[str, Any]] = None
        main: Optional[Dict[str, Any]] = None
        for w in wins:
            title = str(w.get("title") or "").strip()
            try:
                ww, hh = int(w.get("w") or 0), int(w.get("h") or 0)
            except (TypeError, ValueError):
                continue
            # Dedicated QQ login window: small/medium window titled "QQ"
            # (measured 320x460 at 100%; DPI-scaled variants up to ~700x900).
            if title.lower() == "qq" and 200 <= ww <= 760 and 320 <= hh <= 980:
                if login is None or ww * hh < int(login.get("w") or 0) * int(login.get("h") or 0):
                    login = w
            elif title and "qqkit" not in title.lower() and ww >= 640 and hh >= 420 and ww * hh >= 400000:
                if main is None or ww * hh > int(main.get("w") or 0) * int(main.get("h") or 0):
                    main = w
        if main is None:
            for w in wins:
                title = str(w.get("title") or "").strip()
                if title.lower() == "qq" and int(w.get("w") or 0) * int(w.get("h") or 0) > 560 * 700:
                    main = w
        return login, main

    def _account_from_processes(self, procs: List[Dict[str, Any]]) -> Tuple[str, str]:
        for p in procs:
            m = _MAIN_FLAG_RE.search(p.get("command_line") or "")
            if m:
                for g in m.groups():
                    if g and UIN_RE.fullmatch(g):
                        return str(g), "cmdline"
        return "", ""

    def bound_uin(self) -> str:
        if self.neronet is None:
            return ""
        try:
            data_dir = getattr(self.neronet, "data_dir", None)
            if data_dir is None:
                return ""
            return parse_binding_uin(read_json(Path(data_dir) / "account-binding.json", {}))
        except Exception:
            return ""

    def ensure_binding(self, uin: str, pid: int = 0) -> Dict[str, Any]:
        """Pre-write NeroNet's immutable account binding for the dedicated account.

        Safe per NeroNet 2.3.3: the binding only selects which account to attach;
        NativeClient validates the actual logged-in account against expectedUin.
        Existing binding for another uin is never overwritten (returns mismatch).
        """
        uin = str(uin or "").strip()
        if not UIN_RE.fullmatch(uin):
            return {"ok": False, "code": "invalid_uin", "error": "uin 非法"}
        if self.neronet is None:
            return {"ok": False, "code": "neronet_unavailable", "error": "NeroNet 管理器未就绪"}
        try:
            data_dir = Path(getattr(self.neronet, "data_dir"))
            path = data_dir / "account-binding.json"
            existing = parse_binding_uin(read_json(path, {}))
            if existing == uin:
                return {"ok": True, "existing": True, "uin": uin, "path": str(path)}
            if existing:
                return {"ok": False, "code": "account_mismatch", "existing": existing, "uin": uin,
                        "error": f"NeroNet 已绑定账号 {existing}，与当前专属账号 {uin} 不一致"}
            data_dir.mkdir(parents=True, exist_ok=True)
            atomic_write_json(path, {"uin": uin, "enrolledPid": int(pid or 0) or None}, private=True)
            return {"ok": True, "existing": False, "uin": uin, "path": str(path)}
        except Exception as e:
            return {"ok": False, "code": "binding_write_failed", "error": f"{type(e).__name__}: {clip(str(e), 140)}"}

    def _new_real_document_uins(self, state: Dict[str, Any]) -> List[str]:
        baseline = state.get("baseline_real_uins") if isinstance(state, dict) else None
        if not isinstance(baseline, list):
            return []
        base = set(str(x) for x in baseline if str(x))
        launched_at = float(state.get("launched_at") or 0.0)
        out: List[Tuple[float, str]] = []
        root = real_documents_tencent_files()
        try:
            for d in root.iterdir():
                if not d.is_dir() or not UIN_RE.fullmatch(d.name) or d.name in base:
                    continue
                mt = float(d.stat().st_mtime)
                if launched_at and mt < launched_at - 180.0:
                    continue
                out.append((mt, d.name))
        except OSError:
            return []
        out.sort(key=lambda x: x[0], reverse=True)
        return [n for _, n in out]

    def _login_info(self, procs: List[Dict[str, Any]], wins: List[Dict[str, Any]],
                    state: Optional[Dict[str, Any]] = None) -> Tuple[bool, str, str, Optional[Dict[str, Any]]]:
        """Return (logged_in, account_uin, source, login_window)."""
        cmd_uin, cmd_src = self._account_from_processes(procs)
        prof_uins = read_profile_uins(self.profile_dir) if is_default_profile_dir(self.profile_dir) else []
        login_win, main_win = self._pick_windows(wins)
        new_real = self._new_real_document_uins(state or {}) if (not cmd_uin and not prof_uins) else []
        # A visible dedicated login QR window with no main window means QQ is on the
        # login screen -- even if profile dirs or account-binding.json from an earlier
        # session still exist on disk. Never auto-bind/bridge while on the QR page.
        on_login_screen = login_win is not None and main_win is None
        if on_login_screen:
            return False, "", (cmd_src or "login_window"), login_win
        if cmd_uin:
            uin, src = cmd_uin, cmd_src
        elif prof_uins:
            uin, src = prof_uins[0], "profile_dir"
        elif new_real:
            uin, src = new_real[0], "documents_new"
        else:
            # Persisted account-binding.json alone is not proof of an active QQ
            # session (e.g. QQ still initializing or sitting at a hidden prompt).
            uin, src = "", "none"
        logged_in = bool(uin)
        shown_login = None if logged_in else login_win
        if not logged_in and main_win is not None:
            # A main window with no readable account yet: treat as not-yet-captured
            # (do not claim logged in, keep polling; never auto-bridge without uin).
            shown_login = None
        return logged_in, (uin if logged_in else ""), src, shown_login

    # ------------------------------------------------------------------ status
    def deployment_profile(self) -> Dict[str, Any]:
        return {
            "schema": 1,
            "mode": "portable",
            "allowedComputerName": None,
            "qqExecutable": str(self.qq_exe),
            "installRoot": str(self.neronet_install_dir.parent),
            "homeRoot": str(self.neronet_data_dir.parent),
            "managementHosts": ["127.0.0.1", "::1", "localhost"],
        }

    def write_deployment_profile(self) -> Dict[str, Any]:
        """Write NeroNet deployment profile pinning it to the dedicated QQ exe."""
        if not self.qq_exe.is_file():
            return {"ok": False, "code": "isolated_not_prepared", "error": "专属 QQ 尚未准备"}
        prof = self.deployment_profile()
        try:
            self._ensure_dirs()
            atomic_write_json(self.deployment_profile_path, prof, private=True)
            return {"ok": True, "path": str(self.deployment_profile_path), "qq_executable": str(self.qq_exe)}
        except Exception as e:
            return {"ok": False, "code": "deployment_profile_failed", "error": f"{type(e).__name__}: {clip(str(e), 160)}"}

    def status(self, *, scan: bool = True) -> Dict[str, Any]:
        state = self._read_state()
        prep = self._read_prepare()
        prepared = self.qq_exe.is_file()
        procs = self.iso_processes() if scan else []
        all_procs = self._all_qq_processes() if scan else []
        personal = [p for p in all_procs if not _same_path(p.get("path"), self.qq_exe)]
        pids = sorted(p["pid"] for p in procs)
        main_pids = sorted(p["pid"] for p in procs if p.get("main"))
        if not main_pids and pids:
            main_pids = pids[:1]
        wins = self._windows_for(pids) if scan and pids else []
        logged_in, uin, src, login_win = self._login_info(procs, wins, state)
        bound = self.bound_uin() if scan else ""
        if logged_in and not uin and bound and pids:
            uin, src = bound, "binding"
        src_path, _src_err = self.resolve_source()
        src_ver = active_qq_version(src_path.parent) if src_path else ""
        own_ver = active_qq_version(self.qq_dir) if prepared else ""
        update_available = bool(prepared and src_path and src_ver and own_ver and _ver_key(src_ver) > _ver_key(own_ver))
        last_error = str(prep.get("error") or "") if prep.get("state") == "error" else ""
        return {
            "enabled": self.enabled,
            "dir": str(self.dir),
            "prepared": prepared,
            "preparing": prep.get("state") == "copying",
            "prepare_state": {
                "state": prep.get("state", "idle"),
                "progress": int(prep.get("progress") or 0),
                "message": str(prep.get("message") or ""),
                "error": str(prep.get("error") or ""),
                "mode": str(prep.get("mode") or ""),
                "started_at": float(prep.get("started_at") or 0.0),
                "updated_at": float(prep.get("updated_at") or 0.0),
            },
            "qq_exe": str(self.qq_exe),
            "qq_dir": str(self.qq_dir),
            "profile_dir": str(self.profile_dir),
            "dedicated_version": own_ver,
            "source_path": str(src_path) if src_path else "",
            "source_version": src_ver,
            "update_available": update_available,
            "running": bool(pids),
            "pids": pids,
            "main_pids": main_pids,
            "personal_count": len(personal),
            "login_window": ({"hwnd": int(login_win.get("hwnd") or 0), "title": str(login_win.get("title") or ""),
                              "w": int(login_win.get("w") or 0), "h": int(login_win.get("h") or 0)} if login_win else None),
            "logged_in": bool(logged_in),
            "account_uin": uin,
            "account_source": src,
            "bound_uin": bound,
            "auto_bridge": self.auto_bridge,
            "folder_fallback": bool(state.get("folder_fallback_ack")),
            "launched_at": float(state.get("launched_at") or 0.0),
            "last_error": last_error,
            "processes": [{"pid": p["pid"], "main": bool(p.get("main"))} for p in procs],
        }

    # ------------------------------------------------------------------ prepare/update
    def _set_prepare(self, **kw: Any) -> None:
        cur = self._read_prepare()
        cur.update(kw)
        cur["updated_at"] = time.time()
        self._write_prepare(cur)

    def prepare(self, force: bool = False, source: Optional[str] = None, launch_after: bool = False) -> Dict[str, Any]:
        if not self.enabled:
            return {"ok": False, "code": "isolated_disabled", "error": "专属隔离 QQ 已禁用（isolated_qq.enabled=false）"}
        with self._lock:
            prep = self._read_prepare()
            if prep.get("state") == "copying" and isinstance(self._worker, threading.Thread) and self._worker.is_alive():
                if launch_after:
                    self._launch_after_prepare = True
                return {"ok": True, "started": True, "preparing": True, "state": "copying",
                        "message": str(prep.get("message") or "正在准备专属 QQ…")}
            src, err = self.resolve_source(source)
            if src is None:
                self._set_prepare(state="error", progress=0, message=err, error=err)
                return {"ok": False, "code": "source_qq_not_found", "error": err}
            if self.qq_exe.is_file() and not force:
                return {"ok": True, "started": False, "prepared": True, "message": "专属 QQ 已就绪，无需复制"}
            self._launch_after_prepare = bool(launch_after)
            self._relaunch_after_prepare = False
            self._start_worker(mode="prepare", source=src, launch_after=self._launch_after_prepare, relaunch=False)
            return {"ok": True, "started": True, "preparing": True, "state": "copying",
                    "source": str(src), "target": str(self.qq_dir),
                    "message": "开始准备专属 QQ（复制官方安装到隔离目录）"}

    def update(self, force: bool = False, source: Optional[str] = None, relaunch: Optional[bool] = None) -> Dict[str, Any]:
        if not self.enabled:
            return {"ok": False, "code": "isolated_disabled", "error": "专属隔离 QQ 已禁用（isolated_qq.enabled=false）"}
        with self._lock:
            prep = self._read_prepare()
            if prep.get("state") == "copying" and isinstance(self._worker, threading.Thread) and self._worker.is_alive():
                return {"ok": True, "started": True, "preparing": True, "state": "copying",
                        "message": str(prep.get("message") or "正在同步专属 QQ…")}
            src, err = self.resolve_source(source)
            if src is None:
                self._set_prepare(state="error", progress=0, message=err, error=err)
                return {"ok": False, "code": "source_qq_not_found", "error": err}
            if not self.qq_exe.is_file():
                was_running = False
                r = self.prepare(force=True, source=str(src), launch_after=bool(relaunch))
                if r.get("ok") and r.get("started"):
                    self._relaunch_after_prepare = bool(relaunch)
                return r
            own_ver = active_qq_version(self.qq_dir)
            src_ver = active_qq_version(src.parent)
            if not force and src_ver and own_ver and _ver_key(src_ver) <= _ver_key(own_ver):
                return {"ok": True, "started": False, "up_to_date": True, "dedicated_version": own_ver,
                        "source_version": src_ver, "message": f"专属 QQ 已是最新（{own_ver}）；如需强制重同步请传 force=true"}
            was_running = bool(self.iso_processes())
            do_relaunch = was_running if relaunch is None else bool(relaunch)
            self._launch_after_prepare = False
            self._relaunch_after_prepare = do_relaunch
            self._start_worker(mode="update", source=src, launch_after=False, relaunch=do_relaunch)
            return {"ok": True, "started": True, "preparing": True, "state": "copying",
                    "relaunch": do_relaunch, "source": str(src), "target": str(self.qq_dir),
                    "message": "开始同步/更新专属 QQ（仅操作专属副本，不影响主 QQ）"}

    def _start_worker(self, *, mode: str, source: Path, launch_after: bool, relaunch: bool) -> None:
        self._set_prepare(state="copying", progress=2, message="正在准备专属 QQ 隔离目录…", error="",
                          source=str(source), target=str(self.qq_dir), mode=mode, started_at=time.time())
        t = threading.Thread(target=self._worker_run, args=(mode, source, launch_after, relaunch), daemon=True, name="iso-qq-copy")
        self._worker = t
        t.start()

    def _worker_run(self, mode: str, source: Path, launch_after: bool, relaunch: bool) -> None:
        try:
            was_running = bool(self.iso_processes())
            if was_running and (mode == "update" or self.qq_exe.is_file()):
                self._set_prepare(progress=6, message="正在停止专属 QQ（仅专属进程）以同步新版本…")
                self.stop_qq()
            self._ensure_dirs()
            self._set_prepare(progress=10, message=("正在同步官方 QQ 到专属目录…" if mode == "update" else "正在复制官方 QQ 到专属目录…"))
            t0 = time.time()
            res = self.copy_fn(source.parent, self.qq_dir, self.copy_timeout)
            if not isinstance(res, dict) or not res.get("ok"):
                err = str((res or {}).get("error") or "复制失败")
                self._set_prepare(state="error", progress=0, message="专属 QQ 准备失败", error=err)
                return
            self._set_prepare(progress=88, message="复制完成，校验专属版本…")
            if not self.qq_exe.is_file():
                err = f"复制完成但未找到 {self.qq_exe}"
                self._set_prepare(state="error", progress=0, message="专属 QQ 校验失败", error=err)
                return
            self.ensure_profile_dirs()
            ver = active_qq_version(self.qq_dir)
            self._set_prepare(state="ready", progress=100, error="",
                              message=f"专属 QQ 已就绪（{ver or '版本未知'}，用时 {int(max(1, time.time() - t0))}s）",
                              finished_at=time.time())
            self._launch_after_prepare = False
            relaunch_now = bool(relaunch) or bool(self._read_state().get("relaunch_pending"))
            if launch_after or relaunch_now:
                self.launch()
        except Exception as e:  # noqa: BLE001
            self._set_prepare(state="error", progress=0, message="专属 QQ 准备异常", error=f"{type(e).__name__}: {clip(str(e), 180)}")
        finally:
            with self._lock:
                self._launch_after_prepare = False
                self._relaunch_after_prepare = False

    # ------------------------------------------------------------------ launch/stop
    # ------------------------------------------------------------------ QQ "personal folder" fallback dialog
    def _iter_child_buttons(self, hwnd: int) -> List[Tuple[int, str, str]]:
        try:
            import ctypes
            user32 = ctypes.windll.user32
            out: List[Tuple[int, str, str]] = []
            EnumProc = ctypes.WINFUNCTYPE(ctypes.c_bool, ctypes.c_void_p, ctypes.c_void_p)

            def cb(h: Any, _l: Any) -> bool:
                n = user32.GetWindowTextLengthW(h)
                buf = ctypes.create_unicode_buffer(max(n + 2, 8))
                user32.GetWindowTextW(h, buf, len(buf))
                cbuf = ctypes.create_unicode_buffer(64)
                user32.GetClassNameW(h, cbuf, 64)
                out.append((int(h), cbuf.value, buf.value))
                return True

            user32.EnumChildWindows(int(hwnd), EnumProc(cb), 0)
            return out
        except Exception:
            return []

    def ack_personal_folder_dialog(self) -> bool:
        """Auto-confirm QQ's 'cannot access personal folder' fallback dialog on OUR dedicated instance.

        QQ's NT client insists on the Windows Known Folder for Documents; with a
        redirected profile it warns and offers to save under "My Documents".
        Confirming keeps the login window moving (still a clean QR page, no
        personal accounts); Cancel exits QQ. Only a visible #32770 dialog owned by
        a verified dedicated QQ PID is touched, and only its 确认 button clicked.
        """
        procs = self.iso_processes()
        if not procs:
            return False
        pids = {p["pid"] for p in procs}
        wins = self._windows_for(list(pids))
        for w in wins:
            title = str(w.get("title") or "").strip()
            try:
                ww, hh = int(w.get("w") or 0), int(w.get("h") or 0)
                hwnd = int(w.get("hwnd") or 0)
            except (TypeError, ValueError):
                continue
            if not hwnd or title != "QQ":
                continue
            if not (280 <= ww <= 760 and 130 <= hh <= 330):
                continue
            btn = None
            for h, cls, txt in self._iter_child_buttons(hwnd):
                if cls == "Button" and txt.strip() == "确认":
                    btn = h
                    break
            if btn is None:
                continue
            try:
                import ctypes
                ctypes.windll.user32.PostMessageW(int(btn), 0x00F5, 0, 0)
            except Exception:
                continue
            self._ensure_dirs()
            st = self._read_state()
            st["folder_fallback_ack"] = True
            st["folder_fallback_ack_at"] = time.time()
            self._write_state(st)
            return True
        return False

    def launch(self, source: Optional[str] = None) -> Dict[str, Any]:
        if not self.enabled:
            return {"ok": False, "code": "isolated_disabled", "error": "专属隔离 QQ 已禁用（isolated_qq.enabled=false）"}
        procs = self.iso_processes()
        if procs:
            st = self.status()
            return {"ok": True, "already_running": True, "pids": st["pids"], "main_pids": st["main_pids"],
                    "qq_exe": str(self.qq_exe), "profile_dir": str(self.profile_dir),
                    "login_window": st["login_window"], "logged_in": st["logged_in"], "account_uin": st["account_uin"],
                    "message": "专属 QQ 已在运行，未重复启动"}
        if not self.qq_exe.is_file():
            prep = self.prepare(force=False, source=source, launch_after=True)
            if prep.get("ok") and prep.get("started"):
                return {"ok": True, "preparing": True, "launch_pending": True, "state": "copying",
                        "message": "正在准备专属 QQ（复制安装），完成后自动弹出专属登录页"}
            if not prep.get("ok"):
                return prep
        self.ensure_profile_dirs()
        profile_roaming = self.profile_dir / "AppData" / "Roaming"
        env = dict(os.environ)
        drive, rest = os.path.splitdrive(str(self.profile_dir))
        env.update({
            "USERPROFILE": str(self.profile_dir),
            "APPDATA": str(profile_roaming),
            "LOCALAPPDATA": str(self.profile_dir / "AppData" / "Local"),
            "HOMEDRIVE": drive or "C:",
            "HOMEPATH": rest or "\\",
            "TEMP": str(self.profile_dir / "Temp"),
            "TMP": str(self.profile_dir / "Temp"),
        })
        args = [str(self.qq_exe), f"--user-data-dir={profile_roaming / 'QQ'}"]
        try:
            proc = self.popen_fn(args, cwd=str(self.qq_dir), env=env, close_fds=True, stdin=subprocess.DEVNULL)
        except Exception as e:
            return {"ok": False, "code": "isolated_launch_failed", "error": f"{type(e).__name__}: {clip(str(e), 160)}"}
        launcher_pid = int(getattr(proc, "pid", 0) or 0)
        self._ensure_dirs()
        launched_at = time.time()
        self._write_state({"launched_at": launched_at, "launcher_pid": launcher_pid,
                           "qq_exe": str(self.qq_exe), "profile_dir": str(self.profile_dir),
                           "baseline_real_uins": read_real_documents_uins(),
                           "folder_fallback_ack": False})
        # Wait briefly for the login window; auto-ack QQ's personal-folder fallback
        # dialog on our dedicated PID so the login page is reached directly.
        deadline = time.time() + max(0.0, self.launch_wait_sec)
        while time.time() < deadline:
            self.ack_personal_folder_dialog()
            procs = self.iso_processes()
            if procs:
                wins = self._windows_for([p["pid"] for p in procs])
                has_dialog = any(str(w.get("title") or "").strip() == "QQ" and 130 <= int(w.get("h") or 0) <= 330 for w in wins)
                _login, _main = self._pick_windows(wins)
                if _login is not None and not has_dialog:
                    break
            self.sleep_fn(0.2)
        st = self.status()
        return {"ok": True, "launched": True, "pid": launcher_pid, "pids": st["pids"],
                "running": st["running"], "login_window": st["login_window"], "logged_in": st["logged_in"],
                "account_uin": st["account_uin"], "qq_exe": str(self.qq_exe), "profile_dir": str(self.profile_dir),
                "message": ("专属 QQ 登录页已弹出（隔离 profile，不自动登录主 QQ 账号）" if st["login_window"] else
                            ("专属 QQ 已启动" if st["running"] else "已请求启动专属 QQ，暂未检测到专属进程（可能仍在初始化，请稍候刷新）"))}

    def stop_qq(self) -> Dict[str, Any]:
        """Terminate ONLY processes whose image path == dedicated QQ.exe. Never personal QQ."""
        procs = self.iso_processes()
        stopped: List[int] = []
        failed: List[Dict[str, Any]] = []
        for p in procs:
            pid = int(p["pid"])
            # Re-verify image path immediately before terminating (no stale fallback:
            # a vanished/PID-reused process must fail closed and never be killed).
            try:
                live_path = self.winproc.process_image_path(pid) or ""
            except Exception:
                live_path = ""
            if not _same_path(live_path, self.qq_exe):
                failed.append({"pid": pid, "code": "ownership_unverified", "error": "镜像路径不是专属 QQ，拒绝结束"})
                continue
            try:
                ok = bool(self.terminate_pid_fn(pid))
            except Exception:
                ok = False
            if ok:
                stopped.append(pid)
            else:
                failed.append({"pid": pid, "code": "terminate_failed", "error": "无法结束专属 QQ 进程"})
        deadline = time.time() + 4.0
        remaining: List[int] = []
        while time.time() < deadline:
            remaining = [int(p["pid"]) for p in self.iso_processes()]
            if not remaining:
                break
            self.sleep_fn(0.2)
        if not remaining:
            remaining = [int(p["pid"]) for p in self.iso_processes()]
        return {"ok": not failed, "stopped": stopped, "failed": failed, "remaining": remaining,
                "personal_untouched": True, "personal_count": self.personal_count(),
                "message": ("已结束专属 QQ 进程，主 QQ 未受影响" if stopped else "专属 QQ 未运行；主 QQ 未受影响")}

    # ------------------------------------------------------------------ QR
    def qr(self) -> Dict[str, Any]:
        if not self.enabled:
            return {"ok": False, "code": "isolated_disabled", "error": "专属隔离 QQ 已禁用"}
        procs = self.iso_processes()
        if not procs:
            return {"ok": False, "code": "isolated_not_running", "logged_in": False,
                    "message": "专属 QQ 未运行。请先点「一键接入」弹出专属 QQ 登录窗口。"}
        self.ack_personal_folder_dialog()
        procs = self.iso_processes() or procs
        pids = [p["pid"] for p in procs]
        wins = self._windows_for(pids)
        logged_in, uin, _src, login_win = self._login_info(procs, wins, self._read_state())
        win, _main = self._pick_windows(wins)
        if logged_in:
            return {"ok": True, "logged_in": True, "no_qr": True, "account_uin": uin,
                    "message": f"专属 QQ 已登录（{uin}），无需扫码"}
        if win is None:
            return {"ok": False, "code": "qq_window_not_found", "logged_in": False,
                    "pids": pids, "message": "未检测到专属 QQ 登录窗口（可能仍在校验/初始化，或已登录但账号尚未捕捉）；请稍候刷新"}
        hwnd = int(win.get("hwnd") or 0)
        try:
            data_url = self.win_qr.capture_window_png(hwnd)
        except Exception as e:
            return {"ok": False, "code": "capture_failed", "logged_in": False, "hwnd": hwnd,
                    "error": f"{type(e).__name__}: {clip(str(e), 120)}", "message": "专属登录窗口截图失败"}
        if not isinstance(data_url, str) or not data_url.startswith("data:image/png;base64,"):
            return {"ok": False, "code": "capture_failed", "logged_in": False, "hwnd": hwnd, "message": "登录窗口截图格式异常"}
        return {"ok": True, "logged_in": False, "hwnd": hwnd, "title": str(win.get("title") or ""),
                "width": int(win.get("w") or 0), "height": int(win.get("h") or 0),
                "qr_image_data_url": data_url, "image_data_url": data_url,
                "captured_at": time.time(), "pids": pids,
                "note": "仅截取专属 QQ 登录窗口位图；扫码由用户在手机 QQ 确认，不读取聊天内容"}

    def qr_save(self, out_path: str) -> Dict[str, Any]:
        res = self.qr()
        if not res.get("ok") or res.get("no_qr"):
            return res
        import base64
        data_url = str(res.get("qr_image_data_url") or "")
        try:
            raw = base64.b64decode(data_url.split(",", 1)[1], validate=True)
        except Exception as e:
            return {"ok": False, "code": "qr_capture_failed", "error": f"base64 解码失败：{type(e).__name__}"}
        p = Path(out_path).expanduser()
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(raw)
        try:
            os.chmod(p, 0o600)
        except OSError:
            pass
        return {"ok": True, "saved": str(p.resolve()), "bytes": len(raw), "hwnd": res.get("hwnd"),
                "width": res.get("width"), "height": res.get("height"),
                "note": "二维码仅写入指定文件，未写入日志/未在 stdout 输出 base64"}


class IsolatedSupervisor:
    """Auto-bridge supervisor: dedicated QQ login -> OneBot config -> NeroNet attach.

    Only ever starts/stops the bridge-owned NeroNet node; never touches QQ itself
    (the dedicated QQ lifecycle is controlled by IsolatedQQManager).
    """

    def __init__(
        self,
        isolated: IsolatedQQManager,
        neronet: Any,
        config: Dict[str, Any],
        *,
        ready_probe: Optional[Callable[[], Dict[str, Any]]] = None,
        interval: float = 2.0,
        retry_sec: float = 8.0,
        wrong_account_retry_sec: float = 30.0,
        sleep_fn: Optional[Callable[[float], None]] = None,
    ):
        self.isolated = isolated
        self.neronet = neronet
        self.config = config
        self.ready_probe = ready_probe or (lambda: neronet.onebot_probe())
        self.interval = float(interval)
        self.retry_sec = float(retry_sec)
        self.wrong_account_retry_sec = float(wrong_account_retry_sec)
        self.sleep_fn = sleep_fn or time.sleep
        self._lock = threading.RLock()
        self._stop = threading.Event()
        self._thread: Optional[threading.Thread] = None
        self._next_retry = 0.0
        self._installing_neronet = False
        self._bound_pid = 0
        self._state: Dict[str, Any] = {
            "state": "stopped", "ready": False, "uin": "", "pid": 0, "bot_pid": 0, "admin_pid": 0,
            "mode": "isolated_auto", "onebot_http_ok": False,
            "onebot_http_port": int(config.get("onebot_http_port", 13010)),
            "onebot_ws_port": int(config.get("onebot_ws_port", 13011)),
            "webui_port": int(config.get("webui_port", 15099)),
            "message": "", "error": "", "last_action": "", "code": "", "updated_at": 0.0,
        }

    # ------------------------------------------------------------------ lifecycle
    def start(self) -> None:
        if self._thread is not None and self._thread.is_alive():
            return
        self._stop.clear()
        self._thread = threading.Thread(target=self._loop, daemon=True, name="iso-qq-supervisor")
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        t = self._thread
        if t is not None and t.is_alive():
            t.join(timeout=2.0)
        self._thread = None

    def _loop(self) -> None:
        while not self._stop.is_set():
            try:
                self.tick()
            except Exception:
                pass
            self._stop.wait(self.interval)

    # ------------------------------------------------------------------ state helpers
    def _set(self, **kw: Any) -> None:
        with self._lock:
            self._state.update(kw)
            self._state["updated_at"] = time.time()

    def summary(self) -> Dict[str, Any]:
        with self._lock:
            return dict(self._state)

    def _owned_alive(self) -> List[Dict[str, Any]]:
        try:
            return [x for x in (self.neronet.owned_summary() or []) if x.get("alive") and x.get("verified")]
        except Exception:
            return []

    def _read_binding(self) -> str:
        return self.isolated.bound_uin()

    def _config_has_uin(self, uin: str) -> bool:
        try:
            return bool(list(self.neronet.config_dir.glob(f"onebot_{uin}.json")))
        except Exception:
            return False

    def _ensure_onebot_config(self, uin: str) -> Dict[str, Any]:
        if not uin:
            return {"ok": False, "code": "no_uin"}
        if self._config_has_uin(uin):
            return {"ok": True, "already": True}
        try:
            return self.neronet.configure_onebot(best_effort=True, restart=False, uin=uin)
        except Exception as e:
            return {"ok": False, "error": f"{type(e).__name__}: {clip(str(e), 120)}"}

    def ensure_neronet_component(self) -> Dict[str, Any]:
        """Ensure NeroNet program files exist; auto-install in background if missing.

        One-click access must also bring up NeroNet itself, not just launch its
        node entry. Downloads/install run on NeroNetManager's own worker thread
        so neither the HTTP request nor the supervisor loop ever blocks on IO.
        Returns {ok, installed, installing, ...}.
        """
        index_mjs = getattr(self.neronet, "index_mjs", None)
        if index_mjs is None or Path(index_mjs).exists():
            if self._installing_neronet:
                # Install just finished: clear backoff immediately so bridging starts now.
                self._installing_neronet = False
                self._next_retry = 0.0
            return {"ok": True, "installed": True, "installing": False}
        install_fn = getattr(self.neronet, "install_or_update", None)
        if not callable(install_fn):
            return {"ok": False, "installed": False, "installing": False,
                    "code": "neronet_not_installed", "error": "NeroNet 尚未安装（缺少 index.mjs）"}
        resolve_node = getattr(self.neronet, "resolve_node", None)
        if callable(resolve_node):
            try:
                node = resolve_node() or {}
            except Exception as e:  # noqa: BLE001
                node = {"ok": False, "error": f"{type(e).__name__}: {clip(str(e), 120)}"}
            if not node.get("ok"):
                msg = str(node.get("error") or "Node.js 运行时不可用，无法自动安装 NeroNet")
                code = str(node.get("code") or "node_missing")
                self._set(state="error", ready=False, pid=0, bot_pid=0, admin_pid=0,
                          onebot_http_ok=False, message=msg, error=msg, code=code,
                          last_action="node_missing")
                return {"ok": False, "installed": False, "installing": False, "code": code, "error": msg}
        self._installing_neronet = True
        now = time.time()
        upd_thread = getattr(self.neronet, "_update_thread", None)
        running_install = False
        try:
            running_install = bool(upd_thread is not None and upd_thread.is_alive())
        except Exception:
            running_install = False
        started = False
        if not running_install:
            if now < self._next_retry and self._state.get("code") == "installing_neronet":
                # Install already kicked off recently (worker between restarts); keep polling.
                return {"ok": True, "installed": False, "installing": True, "code": "installing_neronet"}
            if now < self._next_retry:
                # Cooldown after a failed install attempt; do not hammer GitHub.
                return {"ok": True, "installed": False, "installing": False, "code": "installing_neronet"}
            try:
                res = install_fn(background=True) or {}
            except Exception as e:  # noqa: BLE001
                res = {"ok": False, "error": f"{type(e).__name__}: {clip(str(e), 120)}"}
            if not res.get("ok"):
                self._next_retry = now + self.retry_sec
                err = str(res.get("error") or "NeroNet 自动安装启动失败")
                code = str(res.get("code") or "neronet_install_failed")
                self._set(state="error", ready=False, pid=0, bot_pid=0, admin_pid=0,
                          onebot_http_ok=False, message=f"自动安装 NeroNet 失败，将自动重试：{err}",
                          error=err, code=code, last_action="install_neronet_failed")
                return {"ok": False, "installed": False, "installing": False, "code": code, "error": err}
            started = bool(res.get("started", True))
            self._next_retry = now + max(self.retry_sec, 30.0)
        self._set(state="starting", ready=False, pid=0, onebot_http_ok=False,
                  message="正在自动安装 NeroNet 桥组件（后台下载/校验/解压），完成后自动配置 OneBot 并接入专属 QQ…",
                  error="", code="installing_neronet",
                  last_action=("install_neronet_started" if started else "install_neronet_running"))
        return {"ok": True, "installed": False, "installing": True, "started": started, "code": "installing_neronet"}

    def retry_now(self) -> Dict[str, Any]:
        """Non-destructive immediate retry: clear backoff and run a normal tick.

        Unlike restart_bridge(), this never kills an already-running owned bridge
        that is simply still attaching to QQ; it only starts/bridges what is missing.
        """
        with self._lock:
            self._next_retry = 0.0
        return self.tick()

    def restart_bridge(self) -> Dict[str, Any]:
        try:
            stopped = self.neronet.stop_bridge()
        except Exception as e:
            stopped = {"ok": False, "error": f"{type(e).__name__}: {clip(str(e), 120)}"}
        self._next_retry = 0.0
        self._bound_pid = 0
        self._set(state="stopped", ready=False, pid=0, bot_pid=0, admin_pid=0,
                  onebot_http_ok=False, message="桥接已重置，下一次检测将自动重新桥接专属 QQ",
                  error="", code="", last_action="restart_bridge")
        try:
            self.tick()
        except Exception:
            pass
        return {"ok": True, "stopped": stopped.get("stopped", []), "bridge": self.summary(),
                "message": "已重启专属自动桥接（仅操作本桥自有 NeroNet，主 QQ 不受影响）"}

    # ------------------------------------------------------------------ core tick
    def tick(self) -> Dict[str, Any]:
        now = time.time()
        iso = self.isolated.status()
        enabled = bool(iso.get("enabled", True))
        auto = bool(iso.get("auto_bridge", True))
        if not enabled or not auto:
            owned = self._owned_alive()
            if owned:
                self.neronet.stop_bridge()
            self._set(state="stopped", ready=False, pid=0, bot_pid=0, admin_pid=0, onebot_http_ok=False,
                      uin="", message=("专属隔离 QQ 已禁用" if not enabled else "自动桥接已关闭"), error="", code="",
                      last_action="disabled")
            return self.summary()

        owned = self._owned_alive()
        running = bool(iso.get("running"))
        logged_in = bool(iso.get("logged_in"))
        account = str(iso.get("account_uin") or "")
        bound = str(iso.get("bound_uin") or "")
        if running and not logged_in:
            # QQ shows a one-time "cannot access personal folder -> My Documents"
            # fallback dialog; auto-confirm it on our dedicated PID so the login
            # QR page is directly usable without a manual prompt.
            try:
                if self.isolated.ack_personal_folder_dialog():
                    iso = self.isolated.status()
                    logged_in = bool(iso.get("logged_in"))
                    account = str(iso.get("account_uin") or "")
                    bound = str(iso.get("bound_uin") or "")
                    running = bool(iso.get("running"))
            except Exception:
                pass

        if not running or not logged_in or not account:
            if owned:
                try:
                    self.neronet.stop_bridge()
                except Exception:
                    pass
            self._bound_pid = 0
            msg = ("等待专属 QQ 启动" if not running else
                   ("等待专属 QQ 扫码登录并捕捉账号" if not logged_in else "等待专属账号信息"))
            self._set(state="stopped", ready=False, pid=0, bot_pid=0, admin_pid=0, onebot_http_ok=False,
                      uin="", message=msg, error="", code="",
                      last_action=("stopped_bridge_qq_gone" if owned else "waiting"))
            return self.summary()

        # A NeroNet data dir remembers one bot account; a different account needs a fresh data dir.
        if bound and account and bound != account:
            if owned:
                try:
                    self.neronet.stop_bridge()
                except Exception:
                    pass
            if now >= self._next_retry:
                self._next_retry = now + self.wrong_account_retry_sec
            self._set(state="error", ready=False, pid=0, bot_pid=0, admin_pid=0, onebot_http_ok=False,
                      uin=account, message=f"NeroNet 已绑定账号 {bound}，当前专属账号为 {account}，不自动接入以免串号",
                      error=f"专属账号 {account} 与 NeroNet 绑定账号 {bound} 不一致；换号请清空 {self.isolated.neronet_data_dir} 后重试",
                      code="account_mismatch", last_action="account_mismatch")
            return self.summary()

        # One-click means NeroNet itself is also auto-installed when missing.
        comp = self.ensure_neronet_component()
        if not comp.get("installed"):
            return self.summary()

        main_pids = [int(x) for x in (iso.get("main_pids") or []) if int(x or 0) > 0]
        pids = [int(x) for x in (iso.get("pids") or []) if int(x or 0) > 0]
        bot_pid = main_pids[0] if main_pids else (pids[0] if pids else 0)
        # Deliberately DO NOT pass -AdminPid: qqExecutable already filters out all
        # personal QQ processes, and a stale/exited -AdminPid permanently wedges
        # NeroNet's supervisor (administrator-generation-changed). Personal QQ
        # logging out/restarting must never affect our dedicated bridge.
        admin_pid: Optional[int] = None

        if owned:
            # Ensure config exists for the captured account; keep deployment profile fresh.
            self.isolated.write_deployment_profile()
            self._ensure_onebot_config(account)
            probe: Dict[str, Any] = {}
            try:
                probe = self.ready_probe() or {}
            except Exception as e:
                probe = {"error": f"{type(e).__name__}: {clip(str(e), 100)}"}
            self_id = str(probe.get("self_id") or "")
            online = bool(probe.get("online")) or bool(probe.get("reachable") and self_id)
            ready = bool(online and (not self_id or self_id == account))
            first = owned[0]
            self._bound_pid = int(first.get("pid") or 0)
            self._set(
                state=("ready" if ready else "starting"),
                ready=ready, uin=account, pid=int(first.get("pid") or 0),
                bot_pid=int(first.get("bot_pid") or bot_pid or 0),
                admin_pid=int(first.get("admin_pid") or 0),
                onebot_http_ok=ready, error="",
                code="" if ready else "starting",
                message=("OneBot + NeroNet 已就绪，专属账号 " + account if ready else
                         "NeroNet 已启动，等待专属 QQ 登录态接入/OneBot 就绪…"),
                last_action=("healthy" if ready else "waiting_attach"),
            )
            self._next_retry = 0.0
            return self.summary()

        if now < self._next_retry:
            return self.summary()

        # Pre-write OneBot config for the captured uin, then start NeroNet pinned to the dedicated exe.
        dep = self.isolated.write_deployment_profile()
        if not dep.get("ok"):
            self._next_retry = now + self.retry_sec
            self._set(state="error", ready=False, uin=account, message="写入 NeroNet 隔离部署配置失败",
                      error=str(dep.get("error") or ""), code=str(dep.get("code") or "deployment_profile_failed"),
                      last_action="deployment_profile_failed")
            return self.summary()
        self._ensure_onebot_config(account)
        binding = self.isolated.ensure_binding(account, bot_pid)
        if not binding.get("ok"):
            self._next_retry = now + self.wrong_account_retry_sec
            self._set(state="error", ready=False, uin=account, pid=0, bot_pid=bot_pid, admin_pid=0,
                      onebot_http_ok=False, message="写入 NeroNet 账号绑定失败",
                      error=str(binding.get("error") or ""), code=str(binding.get("code") or "binding_write_failed"),
                      last_action="binding_failed")
            return self.summary()
        trusted_exe = str(self.isolated.qq_exe)
        res = self.neronet.start_bridge(bot_pid=bot_pid, admin_pid=None, confirm_inject=False,
                                       trusted_exe=trusted_exe, _skip_configure=True)
        if not res.get("ok"):
            self._next_retry = now + self.retry_sec
            self._set(state="error", ready=False, uin=account, pid=0, bot_pid=bot_pid, admin_pid=admin_pid or 0,
                      onebot_http_ok=False, message="自动启动 NeroNet 失败", error=str(res.get("error") or ""),
                      code=str(res.get("code") or "bridge_start_failed"), last_action="start_failed")
            return self.summary()
        self._next_retry = 0.0
        self._bound_pid = int(res.get("pid") or 0)
        self._set(state="starting", ready=False, uin=account, pid=int(res.get("pid") or 0),
                  bot_pid=int(res.get("bot_pid_injected") or bot_pid or 0),
                  admin_pid=0,
                  onebot_http_ok=False, error="", code="starting",
                  message=f"已为专属 QQ（{account}）自动启动 NeroNet（-BotPid {bot_pid}），等待 OneBot 就绪…",
                  last_action="started_bridge")
        return self.summary()
