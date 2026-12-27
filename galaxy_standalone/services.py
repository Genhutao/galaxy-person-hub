"""Service orchestration for the standalone backend.

Manages only processes this tool starts (Hub, Phone Runtime, QQ Bridge, Gateway).
Never touches QQ, NeroNet, DSH or unrelated node/python processes.  ``stop`` only
terminates PIDs recorded in ``<home>/run/state.json`` after verifying (command
line + executable + pid liveness) that they belong to the same home/service.

Startup order (``run``): Hub -> sync providers/assignments -> Phone Runtime ->
QQ Bridge -> sync -> Gateway.  Hub/Gateway failures are fatal; Phone/QQ failures
are warnings (the gateway remains usable and the maintenance layer truthfully
reports unavailable tools).
"""

from __future__ import annotations

import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import time
import traceback
from pathlib import Path
from typing import Any, Callable, Optional

from . import __version__
from .config import (
    ConfigStore,
    data_dirs,
    ensure_valid_config,
    hub_health,
    package_root,
    provider_child_env,
    provider_by_id,
    providers_list,
    resolve_provider_key,
    sync_to_hub,
    validate_config,
    write_secure_json,
)
from .errors import ConfigError, StandaloneError
from .net import NetError, probe_health, request_json

VERSION = __version__
SERVICE_NAME = "galaxy-standalone"
CREATE_NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)
CREATE_NEW_PROCESS_GROUP = getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0x00000200)
DETACHED_PROCESS = getattr(subprocess, "DETACHED_PROCESS", 0x00000008)

_STATE_VERSION = 1
_COMPARE_NORM = lambda s: str(s or "").replace("\\", "/").lower()  # noqa: E731

# ---------------------------------------------------------------------------
# Paths / discovery
# ---------------------------------------------------------------------------


def _expand_path(value: Any, base: Optional[Path] = None) -> Optional[Path]:
    raw = str(value or "").strip()
    if not raw:
        return None
    raw = os.path.expandvars(os.path.expanduser(raw))
    p = Path(raw)
    if not p.is_absolute():
        cand = (base or Path.cwd()) / p
        p = cand
    try:
        return p.resolve()
    except OSError:
        return p


def hub_exe_candidates(
    cfg: Optional[dict] = None, home: Optional[Path] = None, env: Optional[dict] = None
) -> list:
    """Ordered ``(label, Path)`` candidates for the C++ Hub executable."""
    env = os.environ if env is None else env
    cfg = cfg if isinstance(cfg, dict) else {}
    home = Path(home) if home is not None else None
    root = package_root()
    cands: list = []
    seen: set = set()

    def add(label: str, value: Any, base: Optional[Path] = None) -> None:
        raw = str(value or "").strip()
        if not raw:
            return
        if os.sep not in raw and "/" not in raw and ":" not in raw:
            found = shutil.which(raw)
            p = Path(found).resolve() if found else None
        else:
            p = _expand_path(raw, base)
        if p is None:
            return
        key = str(p).lower()
        if key in seen:
            return
        seen.add(key)
        cands.append((label, p))

    add("config hub.exe", (cfg.get("hub") or {}).get("exe") if isinstance(cfg.get("hub"), dict) else "")
    add("env GALAXY_HUB_EXE", env.get("GALAXY_HUB_EXE"))
    names = ["galaxy_person.exe", "galaxy_person"] if os.name == "nt" else ["galaxy_person", "galaxy_person.exe"]
    if home is not None:
        for name in names:
            add(f"home bin/{name}", home / "bin" / name)
    for name in names:
        add(f"bundle bin/{name}", root / "bin" / name)
    for name in names:
        add(f"repo galaxy_plugin/build/{name}", root / "galaxy_plugin" / "build" / name)
    for name in names:
        add(f"cwd bin/{name}", Path.cwd() / "bin" / name)
        add(f"cwd galaxy_plugin/build/{name}", Path.cwd() / "galaxy_plugin" / "build" / name)
    return cands


def resolve_hub_exe(
    cfg: Optional[dict] = None, home: Optional[Path] = None, env: Optional[dict] = None
) -> Optional[Path]:
    for _label, path in hub_exe_candidates(cfg, home, env):
        try:
            if path.is_file():
                return path
        except OSError:
            continue
    return None


def _is_phone_root(root: Path) -> bool:
    pkg = root / "galaxy_plugin" / "phone_runtime"
    try:
        return pkg.is_dir() and ((pkg / "__main__.py").is_file() or (pkg / "server.py").is_file())
    except OSError:
        return False


def _is_qq_root(root: Path) -> bool:
    pkg = root / "galaxy_qq_bridge"
    try:
        return pkg.is_dir() and (
            (pkg / "__main__.py").is_file() or (pkg / "__init__.py").is_file()
        )
    except OSError:
        return False


def resolve_phone_root(
    cfg: Optional[dict] = None, home: Optional[Path] = None, env: Optional[dict] = None
) -> Optional[Path]:
    env = os.environ if env is None else env
    cfg = cfg if isinstance(cfg, dict) else {}
    sec = cfg.get("phone_runtime") if isinstance(cfg.get("phone_runtime"), dict) else {}
    raw_candidates = [
        sec.get("package_root"),
        env.get("GALAXY_PHONE_RUNTIME_PKG"),
        env.get("GALAXY_PACKAGE_ROOT"),
        env.get("GALAXY_STANDALONE_ROOT"),
    ]
    roots: list = []
    for raw in raw_candidates:
        p = _expand_path(raw)
        if p is None:
            continue
        roots.append(p)
        if p.name == "galaxy_plugin":
            roots.append(p.parent)
    roots += [package_root(), Path.cwd()]
    seen: set = set()
    for root in roots:
        key = str(root).lower()
        if key in seen:
            continue
        seen.add(key)
        if _is_phone_root(root):
            return root
    return None


def resolve_qq_root(
    cfg: Optional[dict] = None, home: Optional[Path] = None, env: Optional[dict] = None
) -> Optional[Path]:
    env = os.environ if env is None else env
    cfg = cfg if isinstance(cfg, dict) else {}
    sec = cfg.get("qq_bridge") if isinstance(cfg.get("qq_bridge"), dict) else {}
    raw_candidates = [
        sec.get("package_root"),
        env.get("GALAXY_QQ_BRIDGE_PKG"),
        env.get("GALAXY_PACKAGE_ROOT"),
        env.get("GALAXY_STANDALONE_ROOT"),
    ]
    roots: list = []
    for raw in raw_candidates:
        p = _expand_path(raw)
        if p is None:
            continue
        roots.append(p)
        if p.name == "galaxy_qq_bridge":
            roots.append(p.parent)
    root = package_root()
    roots += [root, root / "galaxy_qq_bridge" if (root / "galaxy_qq_bridge").is_dir() else root, Path.cwd()]
    seen: set = set()
    for candidate in roots:
        key = str(candidate).lower()
        if key in seen:
            continue
        seen.add(key)
        if _is_qq_root(candidate):
            return candidate
    return None


def resolve_python(sec: Optional[dict] = None, env: Optional[dict] = None) -> Optional[str]:
    env = os.environ if env is None else env
    sec = sec if isinstance(sec, dict) else {}
    raw = str(sec.get("python") or env.get("GALAXY_STANDALONE_PYTHON") or "").strip()
    if raw:
        p = _expand_path(raw)
        if p is not None and p.is_file():
            return str(p)
        found = shutil.which(raw)
        if found:
            return found
        return None
    return sys.executable if sys.executable and Path(sys.executable).is_file() else (shutil.which("python") or "python")


def resolve_node(cfg: Optional[dict] = None, env: Optional[dict] = None) -> Optional[str]:
    env = os.environ if env is None else env
    qq = (cfg or {}).get("qq_bridge") if isinstance((cfg or {}).get("qq_bridge"), dict) else {}
    raw = str(qq.get("node_path") or env.get("QQ_BRIDGE_NODE_PATH") or "").strip()
    candidates = [raw] if raw else []
    candidates += [
        shutil.which("node") or "",
        "C:/Program Files/nodejs/node.exe",
        "C:/Program Files (x86)/nodejs/node.exe",
    ]
    for cand in candidates:
        if not cand:
            continue
        p = _expand_path(cand)
        if p is not None and p.is_file():
            return str(p)
    return None


def _phone_supports_qq_arg(root: Path) -> bool:
    """Detect whether the bundled Phone Runtime CLI accepts --qq-bridge-url."""
    main_py = root / "galaxy_plugin" / "phone_runtime" / "__main__.py"
    try:
        return "--qq-bridge-url" in main_py.read_text(encoding="utf-8", errors="ignore")
    except OSError:
        return False


# ---------------------------------------------------------------------------
# Ports / health
# ---------------------------------------------------------------------------


def _loopback_host(host: Any) -> str:
    h = str(host or "127.0.0.1").strip()
    if h in ("localhost", "::1", "0.0.0.0", ""):
        return "127.0.0.1"
    return h


def port_in_use(host: str, port: int, timeout: float = 0.3) -> bool:
    """True if something is listening/bound on ``host:port`` (connect + bind probe)."""
    h = _loopback_host(host)
    try:
        with socket.create_connection((h, int(port)), timeout=timeout):
            return True
    except OSError:
        pass
    except Exception:
        pass
    family = socket.AF_INET6 if ":" in h else socket.AF_INET
    sock = socket.socket(family, socket.SOCK_STREAM)
    try:
        if os.name != "nt":
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind((h, int(port)))
        return False
    except OSError:
        return True
    except Exception:
        return True
    finally:
        try:
            sock.close()
        except Exception:
            pass


def check_port(host: str, port: int, service: str, cfg_hint: str, *, timeout: float = 0.3) -> None:
    if port_in_use(host, port, timeout=timeout):
        raise StandaloneError(
            f"{service} 端口 {_loopback_host(host)}:{port} 已被占用；请修改 {cfg_hint} 或停止占用进程",
            code="port_in_use",
            status=500,
            detail={"service": service, "host": _loopback_host(host), "port": int(port), "config_hint": cfg_hint},
        )


def probe_service(
    url: str, expected_service: Optional[str] = None, *, timeout: float = 0.8
) -> tuple:
    """Return ``(healthy, data, error, reachable)`` for a sidecar /health endpoint."""
    base = str(url or "").rstrip("/")
    healthy, data, err = probe_health(base, "/health", timeout=timeout)
    # Only an HTTP response proves something is listening (timeouts are not "reachable").
    reachable = bool(healthy) or bool(err and err.startswith("HTTP "))
    if healthy and expected_service:
        svc = data.get("service") if isinstance(data, dict) else None
        if svc and str(svc) != expected_service:
            return False, data, f"端口上是其他服务（{svc}）", True
    return healthy, data, err, reachable


def probe_hub(cfg: dict, *, timeout: float = 0.8) -> tuple:
    """Return ``(healthy, data, error, reachable)``; healthy only for galaxy-person or anonymous ok."""
    url = str(cfg.get("hub", {}).get("url") or "").rstrip("/")
    healthy, data, err = probe_health(url, "/health", timeout=timeout)
    if healthy and isinstance(data, dict):
        name = data.get("name")
        if name and str(name) != "galaxy-person":
            return False, data, f"端口上是其他服务（{name}）", True
        if "name" not in data and data.get("service") not in (None, SERVICE_NAME):
            # Generic {ok:true} could be another service; require hub identity if name absent.
            if data.get("service") and data.get("service") != "galaxy-person":
                return False, data, "不是 Galaxy Hub", True
    return healthy, data, err, bool(healthy) or bool(err and err.startswith("HTTP "))


def _read_log_tail(path: Path, max_chars: int = 600) -> str:
    try:
        raw = path.read_bytes()[-max_chars * 2 :]
        text = raw.decode("utf-8", errors="replace")
        return "\n".join(text.strip().splitlines()[-8:])[-max_chars:]
    except OSError:
        return ""


# ---------------------------------------------------------------------------
# State file
# ---------------------------------------------------------------------------


def state_path(home: Any) -> Path:
    return Path(home) / "run" / "state.json"


def read_state(home: Any) -> dict:
    path = state_path(home)
    if not path.exists():
        return {"exists": False, "path": str(path)}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(data, dict):
            return {"exists": True, "path": str(path), "error": "state.json 不是对象"}
        out = dict(data)
        out["exists"] = True
        out["path"] = str(path)
        return out
    except (OSError, ValueError) as exc:
        return {"exists": True, "path": str(path), "error": str(exc)}


def write_state(home: Any, state: dict) -> Path:
    path = state_path(home)
    path.parent.mkdir(parents=True, exist_ok=True)
    write_secure_json(path, state)
    return path


def remove_state(home: Any) -> bool:
    path = state_path(home)
    try:
        if path.exists():
            path.unlink()
            return True
    except OSError:
        pass
    return False


def build_state(
    home: Any,
    *,
    gateway_pid: Optional[int],
    hub_pid: Optional[int],
    phone_pid: Optional[int],
    qq_pid: Optional[int],
    ports: dict,
) -> dict:
    return {
        "version": _STATE_VERSION,
        "home": str(Path(home).resolve()),
        "started_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "gateway_pid": gateway_pid,
        "hub_pid": hub_pid,
        "phone_pid": phone_pid,
        "qq_pid": qq_pid,
        "ports": {
            "hub": int(ports.get("hub", 0)),
            "phone": int(ports.get("phone", 0)),
            "qq": int(ports.get("qq", 0)),
            "gateway": int(ports.get("gateway", 0)),
        },
    }


# ---------------------------------------------------------------------------
# Process inspection / ownership verification (Windows ctypes + POSIX /proc)
# ---------------------------------------------------------------------------

if os.name == "nt":  # pragma: no cover - exercised on Windows by tests

    import ctypes
    from ctypes import wintypes

    _k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    _ntdll = ctypes.WinDLL("ntdll", use_last_error=True)
    _k32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    _k32.OpenProcess.restype = wintypes.HANDLE
    _k32.CloseHandle.argtypes = [wintypes.HANDLE]
    _k32.CloseHandle.restype = wintypes.BOOL
    _k32.GetExitCodeProcess.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.DWORD)]
    _k32.GetExitCodeProcess.restype = wintypes.BOOL
    _k32.QueryFullProcessImageNameW.argtypes = [
        wintypes.HANDLE,
        wintypes.DWORD,
        wintypes.LPWSTR,
        ctypes.POINTER(wintypes.DWORD),
    ]
    _k32.QueryFullProcessImageNameW.restype = wintypes.BOOL
    _k32.ReadProcessMemory.argtypes = [
        wintypes.HANDLE,
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_size_t,
        ctypes.POINTER(ctypes.c_size_t),
    ]
    _k32.ReadProcessMemory.restype = wintypes.BOOL
    _ntdll.NtQueryInformationProcess.argtypes = [
        wintypes.HANDLE,
        wintypes.ULONG,
        ctypes.c_void_p,
        wintypes.ULONG,
        ctypes.POINTER(wintypes.ULONG),
    ]
    _ntdll.NtQueryInformationProcess.restype = ctypes.c_long

    class _PROCESS_BASIC_INFORMATION(ctypes.Structure):
        _fields_ = [
            ("Reserved1", ctypes.c_void_p),
            ("PebBaseAddress", ctypes.c_void_p),
            ("Reserved2", ctypes.c_void_p * 2),
            ("UniqueProcessId", ctypes.c_void_p),
            ("Reserved3", ctypes.c_void_p),
        ]

    def _win_open(pid: int, access: int):
        try:
            h = _k32.OpenProcess(access, False, int(pid))
        except Exception:
            return None
        return h or None

    def _win_is_alive(pid: int) -> bool:
        h = _win_open(pid, 0x1000)  # PROCESS_QUERY_LIMITED_INFORMATION
        if not h:
            err = ctypes.get_last_error()
            # Access denied: the process exists but belongs to someone else.
            return err == 5
        try:
            code = wintypes.DWORD(0)
            if not _k32.GetExitCodeProcess(h, ctypes.byref(code)):
                return False
            return code.value == 259  # STILL_ACTIVE
        finally:
            _k32.CloseHandle(h)

    def _win_exe(pid: int) -> str:
        h = _win_open(pid, 0x1000)
        if not h:
            return ""
        try:
            size = wintypes.DWORD(1024)
            buf = ctypes.create_unicode_buffer(1024)
            if _k32.QueryFullProcessImageNameW(h, 0, buf, ctypes.byref(size)):
                return buf.value
            return ""
        finally:
            _k32.CloseHandle(h)

    def _win_read_mem(h, addr: int, size: int) -> bytes:
        if not addr or size <= 0:
            return b""
        buf = ctypes.create_string_buffer(size)
        read = ctypes.c_size_t(0)
        if not _k32.ReadProcessMemory(h, ctypes.c_void_p(addr), buf, size, ctypes.byref(read)):
            return b""
        return buf.raw[: read.value]

    def _win_read_ptr(h, addr: int) -> int:
        n = ctypes.sizeof(ctypes.c_void_p)
        raw = _win_read_mem(h, addr, n)
        if len(raw) < n:
            return 0
        return int.from_bytes(raw, "little")

    def _win_cmdline(pid: int) -> str:
        # PROCESS_QUERY_INFORMATION | PROCESS_VM_READ
        h = _win_open(pid, 0x0400 | 0x0010)
        if not h:
            return ""
        try:
            pbi = _PROCESS_BASIC_INFORMATION()
            status = _ntdll.NtQueryInformationProcess(h, 0, ctypes.byref(pbi), ctypes.sizeof(pbi), None)
            if status != 0:
                return ""
            peb = int(pbi.PebBaseAddress or 0)
            if not peb:
                return ""
            ptr_size = ctypes.sizeof(ctypes.c_void_p)
            params = _win_read_ptr(h, peb + (0x20 if ptr_size == 8 else 0x10))
            if not params:
                return ""
            cmd_off = 0x70 if ptr_size == 8 else 0x40
            header = _win_read_mem(h, params + cmd_off, 16)
            if len(header) < 8:
                return ""
            length = int.from_bytes(header[0:2], "little")
            if length <= 0 or length > 65536:
                return ""
            ptr_off = 8 if ptr_size == 8 else 4
            buf_ptr = int.from_bytes(header[ptr_off : ptr_off + ptr_size], "little")
            if not buf_ptr:
                return ""
            raw = _win_read_mem(h, buf_ptr, length)
            return raw.decode("utf-16-le", errors="replace")
        finally:
            _k32.CloseHandle(h)


def _posix_cmdline(pid: int) -> str:
    try:
        raw = Path(f"/proc/{int(pid)}/cmdline").read_bytes()
        return raw.replace(b"\x00", b" ").decode("utf-8", errors="replace").strip()
    except OSError:
        return ""


def _posix_exe(pid: int) -> str:
    try:
        return os.readlink(f"/proc/{int(pid)}/exe")
    except OSError:
        return ""


def _posix_alive(pid: int) -> bool:
    try:
        stat = Path(f"/proc/{int(pid)}/stat").read_text(encoding="utf-8", errors="ignore")
        # state is the field right after the parenthesised comm
        rparen = stat.rfind(")")
        if rparen >= 0 and len(stat) > rparen + 2 and stat[rparen + 2] == "Z":
            return False
    except OSError:
        pass
    try:
        os.kill(int(pid), 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def is_pid_alive(pid: Any) -> bool:
    try:
        n = int(pid)
    except (TypeError, ValueError):
        return False
    if n <= 0:
        return False
    try:
        if os.name == "nt":
            return _win_is_alive(n)
        return _posix_alive(n)
    except Exception:
        return False


def process_info(pid: Any) -> dict:
    """Return ``{pid, alive, exe, cmdline, name}`` (never raises)."""
    try:
        n = int(pid)
    except (TypeError, ValueError):
        return {"pid": pid, "alive": False, "exe": "", "cmdline": "", "name": ""}
    info = {"pid": n, "alive": False, "exe": "", "cmdline": "", "name": ""}
    try:
        if os.name == "nt":
            info["alive"] = _win_is_alive(n)
            if info["alive"]:
                info["exe"] = _win_exe(n)
                info["cmdline"] = _win_cmdline(n)
        else:
            info["alive"] = _posix_alive(n)
            if info["alive"]:
                info["exe"] = _posix_exe(n)
                info["cmdline"] = _posix_cmdline(n)
    except Exception:
        pass
    exe = info.get("exe") or ""
    info["name"] = os.path.basename(exe) if exe else ""
    return info


def _cmdline_has(cmd: str, needle: str) -> bool:
    return _COMPARE_NORM(needle) in _COMPARE_NORM(cmd)


def ownership_matches(
    pid: Any,
    home: Any,
    kind: str,
    *,
    cfg: Optional[dict] = None,
    env: Optional[dict] = None,
    proc: Optional[dict] = None,
) -> tuple:
    """Return ``(owned: bool, reason: str)`` verifying pid/exe/command line.

    Only processes demonstrably belonging to this home + service are owned.
    """
    proc = proc if proc is not None else process_info(pid)
    if not proc.get("alive"):
        return False, "not_alive"
    exe = str(proc.get("exe") or "")
    cmd = str(proc.get("cmdline") or "")
    exe_base = os.path.basename(exe).lower()
    home_path = str(Path(home).resolve())
    home_norm = _COMPARE_NORM(home_path)
    if not exe and not cmd:
        return False, "uninspectable"
    if kind == "hub":
        expected = "galaxy_person"
        hub_exe = resolve_hub_exe(cfg, Path(home), env) if cfg is not None else None
        if hub_exe is not None:
            expected = os.path.basename(str(hub_exe)).lower()
        exe_ok = bool(exe_base) and (
            exe_base == expected
            or exe_base.startswith("galaxy_person")
            or (hub_exe is not None and _COMPARE_NORM(exe) == _COMPARE_NORM(str(hub_exe)))
        )
        if not exe_ok:
            return False, "exe_mismatch"
        if not cmd:
            return False, "cmdline_unavailable"
        if not _cmdline_has(cmd, str(Path(home_path) / "data" / "hub")):
            return False, "home_mismatch"
        return True, ""
    if kind in ("phone", "qq", "gateway"):
        py_ok = (
            exe_base.startswith("python")
            or exe_base in ("py.exe", "pythonw.exe")
            or "python" in exe_base
            or not exe  # e.g. shim/wrapper; command line still checked
        )
        if not py_ok:
            return False, "exe_mismatch"
        if not cmd:
            return False, "cmdline_unavailable"
        if kind == "phone":
            if not (_cmdline_has(cmd, "galaxy_plugin.phone_runtime") or _cmdline_has(cmd, "galaxy_plugin/phone_runtime") or _cmdline_has(cmd, "galaxy_plugin\\phone_runtime")):
                return False, "module_mismatch"
            if not _cmdline_has(cmd, str(Path(home_path) / "data" / "phone-runtime")):
                return False, "home_mismatch"
            return True, ""
        if kind == "qq":
            if not _cmdline_has(cmd, "galaxy_qq_bridge"):
                return False, "module_mismatch"
            if not _cmdline_has(cmd, str(Path(home_path) / "data" / "qq-bridge")):
                return False, "home_mismatch"
            return True, ""
        # gateway: `python -m galaxy_standalone --home <home> ...` (serve/run)
        if not _cmdline_has(cmd, "galaxy_standalone"):
            return False, "module_mismatch"
        if not (_cmdline_has(cmd, home_path) or _cmdline_has(cmd, str(Path(home_path) / "config.json"))):
            return False, "home_mismatch"
        return True, ""
    return False, "unknown_kind"


def _kill_pid(pid: int, grace: float = 3.0) -> bool:
    """Send terminate to an already-verified PID and wait for exit."""
    if not is_pid_alive(pid):
        return True
    try:
        if os.name == "nt":
            # os.kill(pid, SIGTERM) => TerminateProcess on Windows (never use 0!).
            os.kill(pid, signal.SIGTERM)
        else:
            os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        return True
    except OSError:
        pass
    deadline = time.monotonic() + max(0.2, grace)
    while time.monotonic() < deadline:
        # Reap if it is our own child (POSIX); harmless otherwise.
        if os.name != "nt":
            try:
                os.waitpid(pid, os.WNOHANG)
            except (ChildProcessError, OSError):
                pass
        if not is_pid_alive(pid):
            return True
        time.sleep(0.1)
    if os.name != "nt":
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass
        try:
            os.waitpid(pid, os.WNOHANG)
        except (ChildProcessError, OSError):
            pass
        time.sleep(0.1)
        return not is_pid_alive(pid)
    # Windows: a second terminate attempt (should be rare).
    try:
        os.kill(pid, signal.SIGTERM)
    except OSError:
        pass
    time.sleep(0.15)
    return not is_pid_alive(pid)


def terminate_owned_pid(
    pid: Any,
    home: Any,
    kind: str,
    *,
    cfg: Optional[dict] = None,
    env: Optional[dict] = None,
    grace: float = 3.0,
) -> dict:
    """Verify ownership then terminate one recorded PID; never kills unrelated processes."""
    try:
        n = int(pid)
    except (TypeError, ValueError):
        return {"pid": pid, "kind": kind, "stopped": False, "skipped": True, "reason": "invalid_pid"}
    if n == os.getpid():
        return {"pid": n, "kind": kind, "stopped": False, "skipped": True, "reason": "self"}
    proc = process_info(n)
    if not proc["alive"]:
        return {"pid": n, "kind": kind, "stopped": False, "skipped": True, "reason": "not_alive"}
    owned, reason = ownership_matches(n, home, kind, cfg=cfg, env=env, proc=proc)
    if not owned:
        return {"pid": n, "kind": kind, "stopped": False, "skipped": True, "reason": reason}
    if kind == "qq" and cfg is not None:
        # Best-effort graceful stop of bridge-owned node processes before kill.
        qq_sec = cfg.get("qq_bridge") if isinstance(cfg.get("qq_bridge"), dict) else {}
        qq_url = str(qq_sec.get("url") or "").rstrip("/")
        if qq_url:
            headers = {"Accept": "application/json"}
            use_env = os.environ if env is None else env
            admin_env = str(qq_sec.get("admin_key_env") or "QQ_BRIDGE_ADMIN_KEY").strip()
            admin_val = use_env.get(admin_env) if admin_env else None
            if isinstance(admin_val, str) and admin_val.strip():
                headers["X-QQ-Bridge-Admin"] = admin_val.strip()
            try:
                request_json("POST", f"{qq_url}/qq/stop", body={}, headers=headers, timeout=1.5)
            except Exception:
                pass
    ok = _kill_pid(n, grace=grace)
    return {"pid": n, "kind": kind, "stopped": bool(ok), "skipped": False, "reason": "" if ok else "terminate_failed"}


# ---------------------------------------------------------------------------
# Spawning
# ---------------------------------------------------------------------------


def _spawn(
    args: list,
    *,
    cwd: Optional[Path],
    env: dict,
    log_path: Path,
    detach: bool = False,
) -> subprocess.Popen:
    log_path.parent.mkdir(parents=True, exist_ok=True)
    log_file = open(log_path, "ab", buffering=0)
    kwargs: dict = {
        "stdout": log_file,
        "stderr": subprocess.STDOUT,
        "stdin": subprocess.DEVNULL,
        "cwd": str(cwd) if cwd else None,
        "env": env,
        "close_fds": True,
    }
    if os.name == "nt":
        flags = CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP
        if detach:
            flags |= DETACHED_PROCESS
        kwargs["creationflags"] = flags
    else:
        kwargs["start_new_session"] = True
    try:
        proc = subprocess.Popen([str(a) for a in args], **kwargs)
    finally:
        try:
            log_file.close()
        except Exception:
            pass
    return proc


# Minimal env keys safe to pass to sidecars (plus proxy vars + GALAXY_* + hub_env).
_ENV_PASSTHROUGH = (
    "PATH",
    "PATHEXT",
    "SYSTEMROOT",
    "WINDIR",
    "COMSPEC",
    "TEMP",
    "TMP",
    "TMPDIR",
    "USERPROFILE",
    "HOMEDRIVE",
    "HOMEPATH",
    "APPDATA",
    "LOCALAPPDATA",
    "PROGRAMDATA",
    "PROGRAMFILES",
    "PROGRAMFILES(X86)",
    "COMMONPROGRAMFILES",
    "COMMONPROGRAMFILES(X86)",
    "NUMBER_OF_PROCESSORS",
    "PROCESSOR_ARCHITECTURE",
    "OS",
    "HOME",
    "USER",
    "LOGNAME",
    "LANG",
    "LC_ALL",
    "LC_CTYPE",
    "TZ",
    "HTTP_PROXY",
    "HTTPS_PROXY",
    "ALL_PROXY",
    "NO_PROXY",
    "http_proxy",
    "https_proxy",
    "all_proxy",
    "no_proxy",
)


def clean_child_env(
    parent_env: Optional[dict] = None,
    hub_env: Optional[dict] = None,
    extra: Optional[dict] = None,
    *,
    pythonpath: Optional[str] = None,
) -> dict:
    """Environment for sidecars: system essentials + proxies + GALAXY_* + hub_env + extra."""
    parent = os.environ if parent_env is None else parent_env
    os_env = os.environ
    env: dict = {}
    # System essentials always come from the real process environment (or the
    # explicit parent map when it provides them); without e.g. SystemRoot/PATH
    # Winsock initialisation fails in child Python processes on Windows.
    for key in _ENV_PASSTHROUGH:
        val = parent.get(key, os_env.get(key))
        if isinstance(val, str) and val:
            env[key] = val
    for key, val in parent.items():
        if str(key).startswith("GALAXY_") and isinstance(val, str):
            env[key] = val
    for key, val in (hub_env or {}).items():
        if val is not None and str(key):
            env[str(key)] = str(val)
    for key, val in (extra or {}).items():
        if val is not None and str(key):
            env[str(key)] = str(val)
    if pythonpath:
        old = env.get("PYTHONPATH") or parent.get("PYTHONPATH") or ""
        env["PYTHONPATH"] = pythonpath if not old else f"{pythonpath}{os.pathsep}{old}"
    return env


def _wait_health(
    probe: Callable[[], tuple],
    proc: Optional[subprocess.Popen],
    timeout: float,
    *,
    interval: float = 0.25,
) -> tuple:
    """Poll probe until healthy, process exit, or timeout.

    Returns ``(ok, data, error, exited)``.
    """
    deadline = time.monotonic() + timeout
    last_err = ""
    data = None
    while True:
        ok, data, err, _reachable = probe()
        if ok:
            return True, data, "", False
        last_err = err or ""
        if proc is not None and proc.poll() is not None:
            return False, data, last_err, True
        if time.monotonic() >= deadline:
            return False, data, last_err or f"等待超时（{timeout:g}s）", False
        time.sleep(interval)


def _pid_of(proc: Optional[subprocess.Popen]) -> Optional[int]:
    if proc is None:
        return None
    try:
        return int(proc.pid)
    except Exception:
        return None


def _kill_popen(proc: Optional[subprocess.Popen]) -> None:
    if proc is None:
        return
    try:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                try:
                    proc.wait(timeout=2)
                except Exception:
                    pass
    except Exception:
        pass


def _runtime_flags(cfg: dict, *, no_phone: bool, no_qq: bool) -> tuple:
    phone_on = bool((cfg.get("phone_runtime") or {}).get("enabled", True)) and not no_phone
    qq_on = bool((cfg.get("qq_bridge") or {}).get("enabled", True)) and not no_qq
    return phone_on, qq_on


# ---------------------------------------------------------------------------
# Individual service starters (each returns a status dict; Hub raises on failure)
# ---------------------------------------------------------------------------


def start_hub(
    store: ConfigStore,
    *,
    env: Optional[dict] = None,
    detach: bool = False,
    phone_enabled: Optional[bool] = None,
    qq_enabled: Optional[bool] = None,
    timeout: float = 30.0,
) -> dict:
    cfg = store.data
    env = store.env if env is None else env
    home = store.home
    dirs = data_dirs(home)
    hub_url = str((cfg.get("hub") or {}).get("url") or "").rstrip("/")
    port = int((cfg.get("hub") or {}).get("port") or 18093)
    healthy, data, err, _reach = probe_hub(cfg, timeout=0.8)
    if healthy:
        return {
            "enabled": True,
            "started": False,
            "reused": True,
            "healthy": True,
            "pid": None,
            "url": hub_url,
            "port": port,
            "warning": f"Hub 已在运行（{hub_url}），复用现有实例",
        }
    if _reach:
        raise StandaloneError(
            f"Hub 端口 {port} 上是其他服务（{err or '健康检查不匹配'}）；请修改 hub.port 或停止占用进程",
            code="port_in_use",
            status=500,
            detail={"service": "hub", "port": port},
        )
    if port_in_use("127.0.0.1", port):
        raise StandaloneError(
            f"Hub 端口 {port} 已被占用；请修改 hub.port（当前 {port}）或停止占用进程",
            code="port_in_use",
            status=500,
            detail={"service": "hub", "port": port},
        )
    exe = resolve_hub_exe(cfg, home, env)
    if exe is None:
        searched = [str(p) for _label, p in hub_exe_candidates(cfg, home, env)]
        raise StandaloneError(
            "找不到 galaxy_person.exe；请设置 hub.exe 或 GALAXY_HUB_EXE，或构建 galaxy_plugin/build/galaxy_person.exe（已查找：" + "；".join(searched[:5]) + "）",
            code="hub_exe_missing",
            status=500,
            detail={"searched": searched},
        )
    dirs["hub"].mkdir(parents=True, exist_ok=True)
    # Create the Hub's own data subdir ahead of launch: the C++ Hub creates
    # <home>/data itself, but in locked-down/sandboxed shells that native
    # CreateDirectory can fail even though the launcher can write; pre-creating
    # keeps --home isolated instead of letting the Hub fall back to a default dir.
    (dirs["hub"] / "data").mkdir(parents=True, exist_ok=True)
    dirs["logs"].mkdir(parents=True, exist_ok=True)
    phone_cfg = cfg.get("phone_runtime") if isinstance(cfg.get("phone_runtime"), dict) else {}
    qq_cfg = cfg.get("qq_bridge") if isinstance(cfg.get("qq_bridge"), dict) else {}
    if phone_enabled is None:
        phone_enabled = bool(phone_cfg.get("enabled", True))
    if qq_enabled is None:
        qq_enabled = bool(qq_cfg.get("enabled", True))
    child_env = dict(os.environ)
    for k, v in (cfg.get("hub_env") or {}).items():
        child_env[str(k)] = str(v)
    child_env.update(provider_child_env(cfg, env))
    phone_url = str(phone_cfg.get("url") or f"http://127.0.0.1:{phone_cfg.get('port', 18094)}").rstrip("/")
    qq_url = str(qq_cfg.get("url") or f"http://127.0.0.1:{qq_cfg.get('port', 18095)}").rstrip("/")
    child_env["GALAXY_HUB_URL"] = hub_url
    child_env["GALAXY_PHONE_RUNTIME_URL"] = phone_url if phone_enabled else ""
    child_env["GALAXY_QQ_BRIDGE_URL"] = qq_url if qq_enabled else ""
    log_path = dirs["logs"] / "hub.log"
    args = [str(exe), "--home", str(dirs["hub"]), "--port", str(port)]
    proc = _spawn(args, cwd=exe.parent, env=child_env, log_path=log_path, detach=detach)
    ok, hdata, herr, exited = _wait_health(lambda: probe_hub(cfg, timeout=0.6), proc, timeout)
    if ok:
        return {
            "enabled": True,
            "started": True,
            "reused": False,
            "healthy": True,
            "pid": _pid_of(proc),
            "url": hub_url,
            "port": port,
            "exe": str(exe),
            "log": str(log_path),
        }
    tail = _read_log_tail(log_path)
    _kill_popen(proc)
    raise StandaloneError(
        f"Hub 启动失败（{herr or '健康检查未通过'}）；日志：{log_path}" + (f"\n{tail}" if tail else ""),
        code="hub_start_failed",
        status=500,
        detail={"exit_code": proc.poll(), "log": str(log_path), "log_tail": tail},
    )


def start_phone(
    store: ConfigStore,
    *,
    env: Optional[dict] = None,
    detach: bool = False,
    hub_url: Optional[str] = None,
    qq_enabled: Optional[bool] = None,
    timeout: float = 25.0,
) -> dict:
    cfg = store.data
    env = store.env if env is None else env
    home = store.home
    dirs = data_dirs(home)
    sec = cfg.get("phone_runtime") if isinstance(cfg.get("phone_runtime"), dict) else {}
    url = str(sec.get("url") or "").rstrip("/")
    port = int(sec.get("port") or 18094)
    if not sec.get("enabled", True):
        return {"enabled": False, "started": False, "healthy": False, "pid": None, "url": url, "port": port, "skipped": True, "warning": ""}
    healthy, data, err, reach = probe_service(url, "galaxy-phone-runtime", timeout=0.7)
    if healthy:
        return {"enabled": True, "started": False, "reused": True, "healthy": True, "pid": None, "url": url, "port": port}
    if reach or port_in_use("127.0.0.1", port):
        return {
            "enabled": True,
            "started": False,
            "healthy": False,
            "pid": None,
            "url": url,
            "port": port,
            "skipped": True,
            "warning": f"Phone Runtime 端口 {port} 已被占用（{err or '其他服务'}），已跳过启动；手机工具将如实报告不可用",
        }
    root = resolve_phone_root(cfg, home, env)
    if root is None:
        return {
            "enabled": True,
            "started": False,
            "healthy": False,
            "pid": None,
            "url": url,
            "port": port,
            "skipped": True,
            "warning": "未找到 galaxy_plugin.phone_runtime 包（检查 phone_runtime.package_root 或包根）",
        }
    python = resolve_python(sec, env)
    if not python:
        return {
            "enabled": True,
            "started": False,
            "healthy": False,
            "pid": None,
            "url": url,
            "port": port,
            "skipped": True,
            "warning": f"配置的 phone_runtime.python 不存在：{sec.get('python')}",
        }
    qq_cfg = cfg.get("qq_bridge") if isinstance(cfg.get("qq_bridge"), dict) else {}
    if qq_enabled is None:
        qq_enabled = bool(qq_cfg.get("enabled", True))
    qq_url = str(qq_cfg.get("url") or f"http://127.0.0.1:{qq_cfg.get('port', 18095)}").rstrip("/")
    hub = hub_url or str((cfg.get("hub") or {}).get("url") or "").rstrip("/")
    data_dir = dirs["phone"]
    data_dir.mkdir(parents=True, exist_ok=True)
    whisper = str(sec.get("whisper_model") or "tiny")
    args = [
        python,
        "-m",
        "galaxy_plugin.phone_runtime",
        "--port",
        str(port),
        "--hub-url",
        hub,
        "--data-dir",
        str(data_dir),
        "--whisper-model",
        whisper,
    ]
    if qq_enabled and _phone_supports_qq_arg(root):
        args += ["--qq-bridge-url", qq_url]
    extra: dict = {"GALAXY_HUB_URL": hub}
    if qq_enabled:
        extra["GALAXY_QQ_BRIDGE_URL"] = qq_url
    child_env = clean_child_env(env, cfg.get("hub_env") or {}, extra, pythonpath=str(root))
    log_path = dirs["logs"] / "phone-runtime.log"
    proc = _spawn(args, cwd=root, env=child_env, log_path=log_path, detach=detach)
    ok, pdata, perr, exited = _wait_health(
        lambda: probe_service(url, "galaxy-phone-runtime", timeout=0.6), proc, timeout
    )
    if ok:
        return {
            "enabled": True,
            "started": True,
            "reused": False,
            "healthy": True,
            "pid": _pid_of(proc),
            "url": url,
            "port": port,
            "root": str(root),
            "log": str(log_path),
        }
    tail = _read_log_tail(log_path)
    _kill_popen(proc)
    warning = f"Phone Runtime 启动失败（{perr or '健康检查未通过'}），不影响聊天；手机工具将如实报告不可用。日志：{log_path}"
    return {
        "enabled": True,
        "started": False,
        "healthy": False,
        "pid": None,
        "url": url,
        "port": port,
        "skipped": True,
        "warning": warning,
        "log": str(log_path),
        "log_tail": tail,
    }


def _qq_args_primary(python: str, qq_home: Path, port: int, cfg_sec: dict, hub: str) -> list:
    args = [
        python,
        "-m",
        "galaxy_qq_bridge",
        "--home",
        str(qq_home),
        "serve",
        "--host",
        "127.0.0.1",
        "--port",
        str(port),
        "--ingest-url",
        str(cfg_sec.get("ingest_url") or ""),
        "--hub-url",
        hub,
        "--onebot-port",
        str(int(cfg_sec.get("onebot_port") or 13010)),
        "--webui-port",
        str(int(cfg_sec.get("webui_port") or 15099)),
    ]
    if str(cfg_sec.get("qq_path") or "").strip():
        args += ["--qq-path", str(cfg_sec.get("qq_path"))]
    if str(cfg_sec.get("node_path") or "").strip():
        args += ["--node-path", str(cfg_sec.get("node_path"))]
    return args


def start_qq_bridge(
    store: ConfigStore,
    *,
    env: Optional[dict] = None,
    detach: bool = False,
    hub_url: Optional[str] = None,
    timeout: float = 20.0,
) -> dict:
    cfg = store.data
    env = store.env if env is None else env
    home = store.home
    dirs = data_dirs(home)
    sec = cfg.get("qq_bridge") if isinstance(cfg.get("qq_bridge"), dict) else {}
    url = str(sec.get("url") or "").rstrip("/")
    port = int(sec.get("port") or 18095)
    if not sec.get("enabled", True):
        return {"enabled": False, "started": False, "healthy": False, "pid": None, "url": url, "port": port, "skipped": True, "warning": ""}
    healthy, data, err, reach = probe_service(url, "galaxy-qq-bridge", timeout=0.7)
    if healthy:
        return {
            "enabled": True,
            "started": False,
            "reused": True,
            "healthy": True,
            "pid": None,
            "url": url,
            "port": port,
            "auto_prepare": bool(sec.get("auto_prepare", False)),
        }
    if reach or port_in_use("127.0.0.1", port):
        return {
            "enabled": True,
            "started": False,
            "healthy": False,
            "pid": None,
            "url": url,
            "port": port,
            "skipped": True,
            "warning": f"QQ Bridge 端口 {port} 已被占用（{err or '其他服务'}），已跳过启动；可通过 galaxy_qq_bridge 单独运行",
        }
    root = resolve_qq_root(cfg, home, env)
    if root is None:
        return {
            "enabled": True,
            "started": False,
            "healthy": False,
            "pid": None,
            "url": url,
            "port": port,
            "skipped": True,
            "warning": "未找到 galaxy_qq_bridge 包（检查 qq_bridge.package_root 或包根）；QQ 桥可单独运行",
        }
    python = resolve_python(sec, env)
    if not python:
        return {
            "enabled": True,
            "started": False,
            "healthy": False,
            "pid": None,
            "url": url,
            "port": port,
            "skipped": True,
            "warning": f"配置的 python 不存在：{sec.get('python')}",
        }
    hub = hub_url or str((cfg.get("hub") or {}).get("url") or "").rstrip("/")
    qq_home = dirs["qq"]
    qq_home.mkdir(parents=True, exist_ok=True)
    ingest = str(sec.get("ingest_url") or "").strip()
    if not ingest:
        phone_cfg = cfg.get("phone_runtime") if isinstance(cfg.get("phone_runtime"), dict) else {}
        ingest = str(phone_cfg.get("url") or "http://127.0.0.1:18094").rstrip("/") + "/qq/onebot"
    sec_for_args = dict(sec)
    sec_for_args["ingest_url"] = ingest
    qq_extra = {"GALAXY_HUB_URL": hub, "GALAXY_QQ_BRIDGE_HOME": str(qq_home)}
    admin_env_name = str(sec.get("admin_key_env") or "QQ_BRIDGE_ADMIN_KEY").strip()
    if admin_env_name and isinstance(env.get(admin_env_name), str) and env.get(admin_env_name):
        qq_extra[admin_env_name] = str(env[admin_env_name])
    child_env = clean_child_env(
        env,
        cfg.get("hub_env") or {},
        qq_extra,
        pythonpath=str(root),
    )
    log_path = dirs["logs"] / "qq-bridge.log"
    cmd = _qq_args_primary(python, qq_home, port, sec_for_args, hub)
    proc = None
    ok = False
    last_err = ""
    exited = False
    for attempt in range(2):
        args = cmd if attempt == 0 else _qq_args_secondary(python, qq_home, port, sec_for_args, hub)
        proc = _spawn(args, cwd=root, env=child_env, log_path=log_path, detach=detach)
        ok, _qdata, last_err, exited = _wait_health(
            lambda: probe_service(url, "galaxy-qq-bridge", timeout=0.6), proc, timeout if attempt == 0 else 8.0
        )
        if ok:
            break
        if not exited:
            # Timed out while still running; don't spawn a duplicate for the alt form.
            break
    if ok:
        result = {
            "enabled": True,
            "started": True,
            "reused": False,
            "healthy": True,
            "pid": _pid_of(proc),
            "url": url,
            "port": port,
            "root": str(root),
            "log": str(log_path),
            "auto_prepare": bool(sec.get("auto_prepare", False)),
        }
        if bool(sec.get("auto_prepare", False)):
            # Only explicit opt-in; default false (never auto-download 300MB/install).
            try:
                st, data, _t = request_json("POST", f"{url}/ensure", body={}, timeout=30)
                result["prepare"] = {"ok": bool(st < 300 and isinstance(data, dict) and data.get("ok") is not False), "http_status": st}
                if not result["prepare"]["ok"]:
                    result["warning"] = "QQ Bridge 已启动，但 auto_prepare 的 /ensure 未成功；可稍后运行 `qq ensure`"
            except Exception as exc:  # noqa: BLE001
                result["prepare"] = {"ok": False, "error": str(exc)[:160]}
                result["warning"] = "QQ Bridge 已启动，但 auto_prepare 的 /ensure 未成功；可稍后运行 `qq ensure`"
        return result
    tail = _read_log_tail(log_path)
    _kill_popen(proc)
    return {
        "enabled": True,
        "started": False,
        "healthy": False,
        "pid": None,
        "url": url,
        "port": port,
        "skipped": True,
        "warning": f"QQ Bridge 启动失败（{last_err or '健康检查未通过'}）；仅警告，不影响聊天。日志：{log_path}",
        "log": str(log_path),
        "log_tail": tail,
    }


def _qq_args_secondary(python: str, qq_home: Path, port: int, cfg_sec: dict, hub: str) -> list:
    """Alternate CLI ordering (``serve --home DIR``) for compatibility."""
    args = _qq_args_primary(python, qq_home, port, cfg_sec, hub)
    # primary: [python, -m, pkg, --home, dir, serve, ...] -> alt: [python, -m, pkg, serve, --home, dir, ...]
    try:
        idx_home = args.index("--home")
        idx_serve = args.index("serve")
        home_pair = args[idx_home : idx_home + 2]
        rest = args[:idx_home] + args[idx_home + 2 :]
        idx_s = rest.index("serve")
        return rest[: idx_s + 1] + home_pair + rest[idx_s + 1 :]
    except ValueError:
        return args


# ---------------------------------------------------------------------------
# Stack runner (run / --detach / --no-gateway)
# ---------------------------------------------------------------------------


def _existing_instance(home: Any, env: Optional[dict], cfg: Optional[dict]) -> Optional[dict]:
    st = read_state(home)
    if st.get("exists") is False or st.get("error"):
        return None
    for kind, key in (("gateway", "gateway_pid"), ("hub", "hub_pid"), ("phone", "phone_pid"), ("qq", "qq_pid")):
        pid = st.get(key)
        if not pid:
            continue
        # Non-destructive ownership check only:
        proc = process_info(pid)
        if not proc.get("alive"):
            continue
        owned, _reason = ownership_matches(pid, home, kind, cfg=cfg, env=env, proc=proc)
        if owned:
            return {"kind": kind, "pid": int(pid)}
    return None


def _cleanup_own(entries: list, home: Any, cfg: Optional[dict], env: Optional[dict]) -> list:
    """Terminate processes we just spawned (direct; we own them)."""
    out = []
    for kind, proc in entries:
        if proc is None:
            continue
        if proc.poll() is None:
            _kill_popen(proc)
        out.append({"kind": kind, "pid": _pid_of(proc), "stopped": True})
    return out


def _print_ready_summary(info: dict) -> None:
    gw = info.get("gateway") or {}
    hub = info.get("hub") or {}
    phone = info.get("phone_runtime") or {}
    qq = info.get("qq_bridge") or {}
    lines = [
        f"[galaxy-standalone] home={info.get('home')}",
        f"  hub:   {'healthy' if hub.get('healthy') else 'unavailable'}  {hub.get('url', '')}  pid={hub.get('pid') or '-'}",
        f"  phone: {'healthy' if phone.get('healthy') else 'unavailable'}  {phone.get('url', '')}  pid={phone.get('pid') or '-'}",
        f"  qq:    {'healthy' if qq.get('healthy') else 'unavailable'}  {qq.get('url', '')}  pid={qq.get('pid') or '-'}",
    ]
    if gw.get("url"):
        lines.append(f"  gateway: {gw.get('url')}  pid={gw.get('pid') or '-'}")
    lines.append(f"  state: {info.get('state_file')}")
    for w in info.get("warnings") or []:
        lines.append(f"  warning: {w}")
    print("\n".join(lines), flush=True)


def run_stack(
    store: ConfigStore,
    *,
    detach: bool = False,
    no_phone: bool = False,
    no_qq: bool = False,
    no_gateway: bool = False,
    quiet: bool = False,
    on_ready: Optional[Callable[[dict], None]] = None,
    env: Optional[dict] = None,
) -> dict:
    """Start the whole standalone stack (Hub -> sync -> Phone -> QQ -> sync -> Gateway)."""
    cfg = store.data
    env = store.env if env is None else env
    home = store.home
    dirs = data_dirs(home)
    ensure_valid_config(cfg)
    for key in ("home", "data", "hub", "phone", "qq", "logs", "run"):
        dirs[key].mkdir(parents=True, exist_ok=True)
    gateway_cfg = cfg.get("gateway") if isinstance(cfg.get("gateway"), dict) else {}
    gw_host = str(gateway_cfg.get("host") or "127.0.0.1")
    gw_port = int(gateway_cfg.get("port") or 18096)
    hub_url = str((cfg.get("hub") or {}).get("url") or "").rstrip("/")
    phone_cfg = cfg.get("phone_runtime") if isinstance(cfg.get("phone_runtime"), dict) else {}
    qq_cfg = cfg.get("qq_bridge") if isinstance(cfg.get("qq_bridge"), dict) else {}
    phone_enabled, qq_enabled = _runtime_flags(cfg, no_phone=no_phone, no_qq=no_qq)
    warnings: list = []

    existing = _existing_instance(home, env, cfg)
    if existing:
        raise StandaloneError(
            f"已有本 home 的实例在运行（{existing['kind']} pid={existing['pid']}）；请先执行 `stop`",
            code="already_running",
            status=409,
            detail=existing,
        )
    # Clean a stale state file (only when no recorded owned pid is alive).
    if read_state(home).get("exists"):
        remove_state(home)

    if not no_gateway:
        if port_in_use(gw_host, gw_port):
            healthy, gdata, gerr, _r = probe_service(
                f"http://{_loopback_host(gw_host)}:{gw_port}", SERVICE_NAME, timeout=0.6
            )
            if healthy:
                raise StandaloneError(
                    f"Gateway 端口 {gw_host}:{gw_port} 已有 {SERVICE_NAME} 在运行；请先停止旧实例或修改 gateway.port",
                    code="already_running",
                    status=409,
                    detail={"host": gw_host, "port": gw_port},
                )
            raise StandaloneError(
                f"Gateway 端口 {gw_host}:{gw_port} 已被占用（{gerr or '其他进程'}）；请修改 gateway.port 或停止占用进程",
                code="port_in_use",
                status=500,
                detail={"service": "gateway", "host": gw_host, "port": gw_port},
            )

    hub_res = phone_res = qq_res = None
    gw_proc: Optional[subprocess.Popen] = None
    gw_pid: Optional[int] = None
    started_pids: dict = {"hub": None, "phone": None, "qq": None, "gateway": None}
    try:
        # 1) Hub
        hub_res = start_hub(
            store,
            env=env,
            detach=detach,
            phone_enabled=phone_enabled,
            qq_enabled=qq_enabled,
        )
        started_pids["hub"] = hub_res.get("pid") if hub_res.get("started") else None
        if hub_res.get("warning"):
            warnings.append(hub_res["warning"])
        # 2) sync providers/assignments (fatal on failure: direct routing requires catalog)
        sync_to_hub(cfg, env, timeout=10.0)
        # 3) Phone Runtime (failure is a warning)
        phone_res = start_phone(
            store,
            env=env,
            detach=detach,
            hub_url=hub_url,
            qq_enabled=qq_enabled,
        )
        started_pids["phone"] = phone_res.get("pid") if phone_res.get("started") else None
        if phone_res.get("warning"):
            warnings.append(phone_res["warning"])
        # 4) QQ Bridge (failure is a warning)
        qq_res = start_qq_bridge(store, env=env, detach=detach, hub_url=hub_url)
        started_pids["qq"] = qq_res.get("pid") if qq_res.get("started") else None
        if qq_res.get("warning"):
            warnings.append(qq_res["warning"])
        # 5) second sync (confirm; non-fatal after the first success)
        try:
            sync_to_hub(cfg, env, timeout=8.0)
        except StandaloneError as exc:
            warnings.append(f"second_sync_failed:{exc.code}:{exc.message[:160]}")
        # 6) Gateway
        hub_pid = hub_res.get("pid") if hub_res.get("started") else None
        phone_pid = phone_res.get("pid") if phone_res.get("started") else None
        qq_pid = qq_res.get("pid") if qq_res.get("started") else None
        ports = {
            "hub": int((cfg.get("hub") or {}).get("port") or 18093),
            "phone": int(phone_cfg.get("port") or 18094),
            "qq": int(qq_cfg.get("port") or 18095),
            "gateway": gw_port,
        }
        gw_url = f"http://{_loopback_host(gw_host)}:{gw_port}"
        base_info = {
            "ok": True,
            "home": str(home),
            "state_file": str(state_path(home)),
            "hub": {**(hub_res or {}), "url": hub_url},
            "phone_runtime": phone_res or {},
            "qq_bridge": qq_res or {},
            "warnings": list(warnings),
        }
        if no_gateway:
            state = build_state(
                home, gateway_pid=None, hub_pid=hub_pid, phone_pid=phone_pid, qq_pid=qq_pid, ports=ports
            )
            write_state(home, state)
            info = {**base_info, "mode": "no_gateway", "gateway": {}, "state": state}
            if on_ready:
                on_ready(info)
            return info

        if detach:
            py = resolve_python({"python": ""}, env) or sys.executable
            gw_env = dict(os.environ)
            gw_env["GALAXY_STANDALONE_HOME"] = str(home)
            # Gateway needs the gateway bearer key and the Hub API key (if set);
            # provider keys are resolved from config/env inside the gateway itself.
            for key_name in {
                str(gateway_cfg.get("api_key_env") or ""),
                str((cfg.get("hub") or {}).get("api_key_env") or ""),
            }:
                if key_name and env.get(key_name) is not None:
                    gw_env[key_name] = str(env[key_name])
            root = package_root()
            gw_args = [py, "-B", "-m", "galaxy_standalone", "--home", str(home), "serve"]
            gw_log = dirs["logs"] / "gateway.log"
            gw_proc = _spawn(gw_args, cwd=root, env=gw_env, log_path=gw_log, detach=True)
            ok, _gdata, gerr, exited = _wait_health(
                lambda: probe_service(gw_url, SERVICE_NAME, timeout=0.6), gw_proc, 15.0
            )
            if not ok:
                tail = _read_log_tail(gw_log)
                _kill_popen(gw_proc)
                _stop_recorded_pids(home, cfg, env, kinds=("hub", "phone", "qq"), pids={"hub": hub_pid, "phone": phone_pid, "qq": qq_pid})
                raise StandaloneError(
                    f"Gateway 启动失败（{gerr or '健康检查未通过'}）；日志：{gw_log}" + (f"\n{tail}" if tail else ""),
                    code="gateway_start_failed",
                    status=500,
                    detail={"log": str(gw_log), "log_tail": tail},
                )
            gw_pid = _pid_of(gw_proc)
            state = build_state(
                home, gateway_pid=gw_pid, hub_pid=hub_pid, phone_pid=phone_pid, qq_pid=qq_pid, ports=ports
            )
            write_state(home, state)
            info = {
                **base_info,
                "mode": "detach",
                "gateway": {"url": gw_url, "host": gw_host, "port": gw_port, "pid": gw_pid, "log": str(gw_log)},
                "state": state,
            }
            if on_ready:
                on_ready(info)
            return info

        # Foreground: bind gateway in this process, then serve.
        state = build_state(
            home,
            gateway_pid=os.getpid(),
            hub_pid=hub_pid,
            phone_pid=phone_pid,
            qq_pid=qq_pid,
            ports=ports,
        )
        write_state(home, state)
        from .server import create_gateway_server  # local import (avoid cycle)

        try:
            server = create_gateway_server(store, quiet=quiet)
        except StandaloneError:
            remove_state(home)
            raise
        actual = server.server_address
        gw_url_actual = f"http://{_loopback_host(str(actual[0]))}:{actual[1]}"
        info = {
            **base_info,
            "mode": "foreground",
            "gateway": {
                "url": gw_url_actual,
                "host": str(actual[0]),
                "port": int(actual[1]),
                "pid": os.getpid(),
                "log": str(dirs["logs"] / "gateway.log"),
            },
            "state": state,
        }
        if on_ready:
            on_ready(info)
        else:
            _print_ready_summary(info)
        try:
            server.serve_forever(poll_interval=0.25)
        except KeyboardInterrupt:
            pass
        finally:
            try:
                server.server_close()
            except Exception:
                pass
            cleanup = _stop_recorded_pids(
                home,
                cfg,
                env,
                kinds=("qq", "phone", "hub"),
                pids={"qq": qq_pid, "phone": phone_pid, "hub": hub_pid, "gateway": os.getpid()},
            )
            remove_state(home)
            info["stopped"] = cleanup.get("stopped", [])
            info["skipped"] = cleanup.get("skipped", [])
        return info
    except StandaloneError:
        _cleanup_after_failed_start(home, cfg, env, gw_proc, started_pids)
        raise
    except KeyboardInterrupt:
        _cleanup_after_failed_start(home, cfg, env, gw_proc, started_pids)
        raise
    except Exception:
        _cleanup_after_failed_start(home, cfg, env, gw_proc, started_pids)
        raise


def _stop_recorded_pids(
    home: Any,
    cfg: Optional[dict],
    env: Optional[dict],
    *,
    kinds: tuple,
    pids: dict,
) -> dict:
    stopped: list = []
    skipped: list = []
    for kind in kinds:
        pid = pids.get(kind)
        if not pid:
            continue
        res = terminate_owned_pid(pid, home, kind, cfg=cfg, env=env)
        if res.get("stopped"):
            stopped.append({"kind": kind, "pid": res["pid"]})
        elif res.get("reason") == "not_alive":
            continue  # recorded process already exited: nothing to report
        elif res.get("skipped"):
            skipped.append({"kind": kind, "pid": res["pid"], "reason": res.get("reason")})
        else:
            skipped.append({"kind": kind, "pid": res["pid"], "reason": res.get("reason") or "not_stopped"})
    return {"stopped": stopped, "skipped": skipped}


def _cleanup_after_failed_start(
    home: Any,
    cfg: Optional[dict],
    env: Optional[dict],
    gw_proc: Optional[subprocess.Popen],
    started_pids: Optional[dict] = None,
) -> None:
    try:
        pids = {k: (started_pids or {}).get(k) for k in ("hub", "phone", "qq")}
        st = read_state(home)
        if st.get("exists") and not st.get("error"):
            for key in ("hub_pid", "phone_pid", "qq_pid"):
                kind = key[:-4]
                if not pids.get(kind):
                    pids[kind] = st.get(key)
        if gw_proc is not None:
            _kill_popen(gw_proc)
        _stop_recorded_pids(home, cfg, env, kinds=("qq", "phone", "hub"), pids=pids)
        remove_state(home)
    except Exception:
        try:
            remove_state(home)
        except Exception:
            pass


# ---------------------------------------------------------------------------
# stop / status / doctor
# ---------------------------------------------------------------------------


def stop_home(
    home: Any,
    *,
    env: Optional[dict] = None,
    include_gateway: bool = True,
    cfg: Optional[dict] = None,
    reason: str = "cli",
    grace: float = 3.0,
) -> dict:
    """Stop only PIDs recorded in state.json that verify as this home's services."""
    env = os.environ if env is None else env
    home = Path(home)
    if cfg is None:
        try:
            cfg = ConfigStore(home=home, env=env).data
        except Exception:
            cfg = None
    st = read_state(home)
    if not st.get("exists") or st.get("error"):
        return {
            "ok": True,
            "home": str(home),
            "stopped": [],
            "skipped": [],
            "state_removed": False,
            "message": "未发现运行状态（state.json 不存在）",
        }
    order = [("qq", "qq_pid"), ("phone", "phone_pid"), ("hub", "hub_pid")]
    if include_gateway:
        order = [("gateway", "gateway_pid")] + order
    stopped: list = []
    skipped: list = []
    for kind, key in order:
        pid = st.get(key)
        if not pid:
            continue
        res = terminate_owned_pid(pid, home, kind, cfg=cfg, env=env, grace=grace)
        if res.get("stopped"):
            stopped.append({"kind": kind, "pid": res["pid"]})
        elif res.get("reason") == "not_alive":
            continue  # already exited; stale state entry
        else:
            skipped.append({"kind": kind, "pid": res["pid"], "reason": res.get("reason") or "not_owned"})
    removed = remove_state(home)
    return {
        "ok": True,
        "home": str(home),
        "stopped": stopped,
        "skipped": skipped,
        "state_removed": removed,
        "message": "已停止" if stopped else "没有可停止的自有服务",
    }


def status_home(
    home: Any,
    *,
    env: Optional[dict] = None,
    cfg: Optional[dict] = None,
    config_path: Optional[str] = None,
) -> dict:
    env = os.environ if env is None else env
    home = Path(home)
    store = ConfigStore(home=str(home), config_path=config_path, env=env)
    from .server import GatewayApp

    app = GatewayApp(store, quiet=True)
    # CLI/status_home is a one-shot process: do not report a cold-cache "down"
    # while the gateway's background health probe is still starting.
    try:
        app.refresh_hub_health(timeout=1.5)
    except Exception:
        pass
    payload = app.status_payload()
    st = read_state(home)
    running: list = []
    if st.get("exists"):
        for kind, key in (("gateway", "gateway_pid"), ("hub", "hub_pid"), ("phone", "phone_pid"), ("qq", "qq_pid")):
            pid = st.get(key)
            if not pid:
                continue
            proc = process_info(pid)
            owned = False
            if proc.get("alive"):
                owned, _r = ownership_matches(pid, home, kind, cfg=store.data, env=env, proc=proc)
            running.append({"kind": kind, "pid": int(pid), "alive": bool(proc.get("alive")), "owned": owned})
    payload["processes"] = running
    return payload


def doctor(
    home: Any,
    *,
    env: Optional[dict] = None,
    config_path: Optional[str] = None,
) -> dict:
    """Environment / config / service diagnostics with actionable hints."""
    env = os.environ if env is None else env
    home = Path(home)
    checks: list = []

    def add(name: str, status: str, detail: str, hint: str = "") -> None:
        item = {"name": name, "status": status, "detail": detail}
        if hint:
            item["hint"] = hint
        checks.append(item)

    # Python
    add("python", "ok", f"{sys.version.split()[0]} @ {sys.executable}", "需要 Python 3.10+")
    # Home / config
    try:
        store = ConfigStore(home=str(home), config_path=config_path, env=env)
    except Exception as exc:  # noqa: BLE001
        add("config", "error", str(exc), "修正或删除 config.json 后重新 init")
        return {"ok": False, "home": str(home), "checks": checks, "errors": [str(exc)], "warnings": []}
    cfg = store.data
    if store.exists:
        add("config", "ok", f"{store.path}（0600，密钥不回显）")
    else:
        add("config", "warn", f"配置不存在：{store.path}", "运行 `python -m galaxy_standalone init` 生成默认配置")
    errs = validate_config(cfg)
    if errs:
        add("config_valid", "error", "；".join(errs[:6]), "修正 config.json 或执行 `init --force`")
    else:
        add("config_valid", "ok", "配置结构有效")
    for key in ("data", "logs", "run"):
        path = data_dirs(home)[key]
        if path.exists():
            add(f"dir_{key}", "ok", str(path))
        else:
            add(f"dir_{key}", "warn", f"目录不存在：{path}", "运行 `init` 或 `run` 会自动创建")

    # Providers / keys (never print keys)
    main = cfg.get("main") if isinstance(cfg.get("main"), dict) else {}
    provs = providers_list(cfg)
    if not provs:
        add("providers", "error", "未配置任何 provider", "运行 `models set-provider` 或编辑 config.json")
    for p in provs:
        if not isinstance(p, dict):
            continue
        pid = str(p.get("id") or "")
        key, source = resolve_provider_key(cfg, p, env)
        local = False
        try:
            from urllib.parse import urlparse

            local = (urlparse(str(p.get("base_url") or "")).hostname or "") in ("127.0.0.1", "localhost", "::1")
        except Exception:
            pass
        if key:
            add(f"provider:{pid}", "ok", f"key 已配置（来源 {source}；已掩码）")
        elif local:
            add(f"provider:{pid}", "ok", "本机 loopback provider，免 key")
        else:
            env_hint = str(p.get("api_key_env") or "").strip()
            add(
                f"provider:{pid}",
                "warn" if pid != main.get("provider") else "error",
                f"未配置 API key（api_key_env={env_hint or '（空）'}）",
                f"设置环境变量 {env_hint}" if env_hint else "设置 provider.api_key_env 或 GALAXY_UPSTREAM_API_KEY",
            )
    if main.get("provider") and provider_by_id(cfg, main.get("provider")) is None:
        add("main", "error", f"main.provider={main.get('provider')} 未定义", "运行 `models set-main`")
    elif main.get("model"):
        add("main", "ok", f"{main.get('provider')}::{main.get('model')} effort={main.get('reasoning_effort') or '-'}")
    else:
        add("main", "error", "main 未配置", "运行 `models set-main`")

    # Hub
    exe_cands = hub_exe_candidates(cfg, home, env)
    exe = next((p for _l, p in exe_cands if p.is_file()), None)
    hub_ok, hub_data, hub_err, hub_reach = probe_hub(cfg, timeout=0.8)
    hub_url = str((cfg.get("hub") or {}).get("url") or "")
    if exe:
        add("hub_exe", "ok", str(exe))
    elif hub_ok:
        add("hub_exe", "warn", "未找到 galaxy_person.exe（Hub 正在运行，可能由外部启动）", "设置 hub.exe 或 GALAXY_HUB_EXE 便于自动启动")
    else:
        add(
            "hub_exe",
            "error",
            "找不到 galaxy_person.exe",
            "构建 galaxy_plugin/build/galaxy_person.exe，或设置 hub.exe / GALAXY_HUB_EXE；已查找：" + "；".join(str(p) for _l, p in exe_cands[:4]),
        )
    if hub_ok:
        add("hub_health", "ok", f"{hub_url}（版本 {hub_data.get('version', '?') if isinstance(hub_data, dict) else '?'}）")
    elif hub_reach:
        add("hub_health", "error", f"{hub_url} 上是其他服务或不健康（{hub_err}）", "修改 hub.port 或停止占用进程")
    else:
        add("hub_health", "warn", f"Hub 未运行（{hub_err or '不可达'}）", "运行 `run` 会自动启动；或先手动启动 galaxy_person.exe")
    hub_port = int((cfg.get("hub") or {}).get("port") or 18093)
    if not hub_ok and port_in_use("127.0.0.1", hub_port):
        add("hub_port", "error", f"端口 {hub_port} 已被占用", "修改 hub.port 或停止占用进程")
    elif hub_ok:
        add("hub_port", "ok", f"127.0.0.1:{hub_port} 由 Hub 使用")
    else:
        add("hub_port", "ok", f"127.0.0.1:{hub_port} 可用")

    # Phone Runtime
    phone_cfg = cfg.get("phone_runtime") if isinstance(cfg.get("phone_runtime"), dict) else {}
    if phone_cfg.get("enabled", True):
        p_root = resolve_phone_root(cfg, home, env)
        p_py = resolve_python(phone_cfg, env)
        p_healthy, p_data, p_err, p_reach = probe_service(str(phone_cfg.get("url") or ""), "galaxy-phone-runtime", timeout=0.7)
        if p_root:
            add("phone_package", "ok", str(p_root))
        else:
            add("phone_package", "warn", "未找到 galaxy_plugin.phone_runtime 包", "设置 phone_runtime.package_root 指向含 galaxy_plugin/phone_runtime 的根")
        add("phone_python", "ok" if p_py else "error", p_py or "未找到可用 Python", "设置 phone_runtime.python")
        if p_healthy:
            add("phone_health", "ok", f"{phone_cfg.get('url')}（held={p_data.get('phone_held') if isinstance(p_data, dict) else '?'}）")
        elif p_reach:
            add("phone_health", "warn", f"端口上是其他服务（{p_err}）", "修改 phone_runtime.port/url")
        else:
            add("phone_health", "warn", "Phone Runtime 未运行", "运行 `run` 会尝试启动；失败仅警告，手机工具不可用")
        if not p_healthy and p_reach:
            add("phone_port", "error", f"端口 {phone_cfg.get('port')} 被占用", "修改 phone_runtime.port")
    else:
        add("phone", "info", "Phone Runtime 已禁用（phone_runtime.enabled=false）")

    # QQ Bridge
    qq_cfg = cfg.get("qq_bridge") if isinstance(cfg.get("qq_bridge"), dict) else {}
    if qq_cfg.get("enabled", True):
        q_root = resolve_qq_root(cfg, home, env)
        q_healthy, _q_data, q_err, q_reach = probe_service(str(qq_cfg.get("url") or ""), "galaxy-qq-bridge", timeout=0.7)
        node = resolve_node(cfg, env)
        if q_root:
            add("qq_package", "ok", str(q_root))
        else:
            add("qq_package", "warn", "未找到 galaxy_qq_bridge 包", "设置 qq_bridge.package_root 或把 galaxy_qq_bridge/ 放在包根")
        if node:
            add("node", "ok", node)
        else:
            add("node", "warn", "未找到 Node（QQ 桥的 NeroNet 需要 Node 24）", "安装 Node 或设置 qq_bridge.node_path（不自动下载/打包）")
        if q_healthy:
            add("qq_health", "ok", str(qq_cfg.get("url")))
        elif q_reach:
            add("qq_health", "warn", f"端口上是其他服务（{q_err}）", "修改 qq_bridge.port/url")
        else:
            add("qq_health", "warn", "QQ Bridge 未运行", "运行 `run` 会尝试启动；或单独运行 `python -m galaxy_qq_bridge serve`；`qq ensure` 可准备 QQ/NeroNet")
        if not q_healthy and q_reach:
            add("qq_port", "error", f"端口 {qq_cfg.get('port')} 被占用", "修改 qq_bridge.port")
    else:
        add("qq", "info", "QQ Bridge 已禁用（qq_bridge.enabled=false）")

    # Gateway
    gw = cfg.get("gateway") if isinstance(cfg.get("gateway"), dict) else {}
    gw_host = str(gw.get("host") or "127.0.0.1")
    gw_port = int(gw.get("port") or 18096)
    gw_healthy, _g_data, _g_err, _g_reach = probe_service(
        f"http://{_loopback_host(gw_host)}:{gw_port}", SERVICE_NAME, timeout=0.6
    )
    gw_key_env = str(gw.get("api_key_env") or "").strip()
    gw_key_set = bool(gw_key_env and str(env.get(gw_key_env) or "").strip())
    if gw_key_set:
        add("gateway_auth", "ok", f"Bearer key 已启用（{gw_key_env}；值已掩码）")
    else:
        add("gateway_auth", "info", f"未设置 gateway key（{gw_key_env or '无'}）；仅回环访问，config POST 需 X-Galaxy-Admin 或 allow_local_admin", "需要远程/防误调用时设置该环境变量")
    if gw_healthy:
        add("gateway", "ok", f"http://{_loopback_host(gw_host)}:{gw_port} 正在运行")
    elif port_in_use(gw_host, gw_port):
        add("gateway_port", "error", f"端口 {gw_host}:{gw_port} 已被占用", "修改 gateway.port 或停止占用进程")
    else:
        add("gateway_port", "ok", f"{gw_host}:{gw_port} 可用")

    # State
    st = read_state(home)
    if st.get("exists") and not st.get("error"):
        alive = []
        for kind, key in (("gateway", "gateway_pid"), ("hub", "hub_pid"), ("phone", "phone_pid"), ("qq", "qq_pid")):
            pid = st.get(key)
            if pid and is_pid_alive(pid):
                owned, _r = ownership_matches(pid, home, kind, cfg=cfg, env=env)
                alive.append(f"{kind}:{pid}{'' if owned else '(非本服务?)'}")
        add("state", "ok" if alive else "info", f"{st.get('path')}（存活：{', '.join(alive) if alive else '无'}）")
    else:
        add("state", "info", "没有运行状态文件（未运行或已停止）")

    errors = [c for c in checks if c["status"] == "error"]
    warnings = [c for c in checks if c["status"] == "warn"]
    return {
        "ok": not errors,
        "home": str(home),
        "config_path": str(store.path),
        "gateway": {"host": gw_host, "port": gw_port, "auth_enabled": gw_key_set},
        "checks": checks,
        "errors": [c["detail"] for c in errors],
        "warnings": [c["detail"] for c in warnings],
        "checks_count": len(checks),
    }


__all__ = [
    "hub_exe_candidates",
    "resolve_hub_exe",
    "resolve_phone_root",
    "resolve_qq_root",
    "resolve_python",
    "resolve_node",
    "port_in_use",
    "check_port",
    "probe_service",
    "probe_hub",
    "read_state",
    "write_state",
    "remove_state",
    "state_path",
    "process_info",
    "is_pid_alive",
    "ownership_matches",
    "terminate_owned_pid",
    "clean_child_env",
    "start_hub",
    "start_phone",
    "start_qq_bridge",
    "run_stack",
    "stop_home",
    "status_home",
    "doctor",
]
