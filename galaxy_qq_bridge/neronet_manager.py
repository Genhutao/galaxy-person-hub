"""NeroNet (injector) verified download/update, node detection and safe start/stop.

Packaged copy for Galaxy QQ Bridge: no galaxy_plugin imports. Downloads the
official release assets from GitHub on demand; never bundles NeroNet binaries.
Safety: default start is standby (``-AdminPid`` only); ``-BotPid`` is added ONLY
when confirm_inject is exactly True and bot_pid is given; stop only terminates
node processes spawned by this bridge after verifying ownership; QQ is never
touched.
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
import zipfile
from pathlib import Path, PurePosixPath
from typing import Any, Callable, Dict, List, Optional

from . import win_qr, winproc
from .compat import NO_WINDOW, UA, BridgeError, atomic_write_json, clip, http_json, read_json, redact_text, sha256_file, stream_download
from .versioning import version_ge

GITHUB_RELEASE_URL = "https://api.github.com/repos/RinkaSK/NeroNet/releases/latest"
DEFAULT_ONEBOT_HTTP_PORT = 13010
DEFAULT_WEBUI_PORT = 15099

NATIVE_FACTS = {
    "bridge_headless": "NeroNet 桥（node app/index.mjs start）是无头后台 Node 进程，CREATE_NO_WINDOW 启动。",
    "windows_qq_gui_required": "Windows 官方 QQ 本体必须是图形界面进程（不能真正无头）；原生 login-qr 仅 Linux X11，本桥由用户自行扫码。",
    "admin_pid_protection": "未确认接入时以 -AdminPid 排除现有 QQ 进程，避免误接入个人 QQ。",
    "recommendation": "建议使用 QQ 小号而非主号；未显式 confirm_inject=true 且提供 bot_pid 绝不带 -BotPid 注入。",
    "no_kill": "本桥绝不 系统强杀/结束/关闭任何 QQ 或外部 NeroNet 进程。",
}


# ------------------------------------------------------------------- Node detect

def find_node_path(
    explicit: str = "",
    config_path: str = "",
    env: Optional[Dict[str, str]] = None,
    home: Optional[Path] = None,
    package_root: Optional[Path] = None,
    which: Optional[Callable[[str], Optional[str]]] = None,
) -> str:
    """Locate Node >= 20 candidate: CLI/config/env/bundled candidates/`node` in PATH."""
    env = env if env is not None else os.environ
    candidates: List[str] = []
    if explicit:
        candidates.append(str(explicit))
    if env.get("GALAXY_QQ_BRIDGE_NODE"):
        candidates.append(str(env["GALAXY_QQ_BRIDGE_NODE"]))
    if config_path:
        candidates.append(str(config_path))
    pkg_dirs: List[Path] = []
    if package_root is not None:
        pkg_dirs.append(Path(package_root))
    else:
        pkg_dirs.extend([Path(__file__).resolve().parent, Path(__file__).resolve().parent.parent])
    for d in pkg_dirs:
        candidates.append(str(d / "runtime" / "node" / "node.exe"))
    if home is not None:
        candidates.append(str(Path(home) / "runtime" / "node" / "node.exe"))
        candidates.append(str(Path(home) / "runtime" / "node.exe"))
    which_fn = which or shutil.which
    try:
        w = which_fn("node")
    except Exception:
        w = None
    if w:
        candidates.append(str(w))
    seen = set()
    for c in candidates:
        c = str(c).strip().strip('"')
        if not c:
            continue
        key = os.path.normcase(os.path.normpath(c))
        if key in seen:
            continue
        seen.add(key)
        try:
            if os.path.isfile(c):
                return os.path.normpath(c)
        except OSError:
            continue
    return ""


def probe_node_version(node_path: str, timeout: float = 5.0) -> Dict[str, Any]:
    p = str(node_path or "")
    if not p or not os.path.isfile(p):
        return {"ok": False, "code": "node_missing", "path": p,
                "error": "未找到 Node.js (>=20)。请安装 Node.js 20+ 或设置 node_path / GALAXY_QQ_BRIDGE_NODE；本程序不打包也不下载 Node。"}
    try:
        r = subprocess.run([p, "--version"], stdin=subprocess.DEVNULL, capture_output=True, text=True,
                           timeout=float(timeout), check=False, creationflags=NO_WINDOW,
                           env={**os.environ, "NERONET_NODE": p})
    except Exception as e:
        return {"ok": False, "code": "node_missing", "path": p,
                "error": f"无法运行 Node.js：{type(e).__name__}。请安装 Node.js 20+ 或设置 node_path / GALAXY_QQ_BRIDGE_NODE；本程序不打包也不下载 Node。"}
    out = ((r.stdout or "") + " " + (r.stderr or "")).strip()
    m = re.search(r"v?(\d+)\.(\d+)\.(\d+)", out)
    if r.returncode != 0 or not m:
        return {"ok": False, "code": "node_missing", "path": p,
                "error": f"无法读取 Node.js 版本（返回码 {r.returncode}）：{clip(out, 80)}。请安装 Node.js 20+ 或设置 node_path / GALAXY_QQ_BRIDGE_NODE。"}
    major = int(m.group(1))
    version = f"v{major}.{m.group(2)}.{m.group(3)}"
    if major < 20:
        return {"ok": False, "code": "node_too_old", "path": p, "version": version, "major": major,
                "error": f"Node.js 版本过低（{version}），需要 >= 20。请升级 Node.js 或设置 node_path / GALAXY_QQ_BRIDGE_NODE。"}
    return {"ok": True, "path": p, "version": version, "major": major}


def resolve_node(
    explicit: str = "",
    config_path: str = "",
    env: Optional[Dict[str, str]] = None,
    home: Optional[Path] = None,
    package_root: Optional[Path] = None,
    which: Optional[Callable[[str], Optional[str]]] = None,
    probe: Optional[Callable[[str], Dict[str, Any]]] = None,
) -> Dict[str, Any]:
    path = find_node_path(explicit, config_path, env=env, home=home, package_root=package_root, which=which)
    if not path:
        return {"ok": False, "code": "node_missing", "path": "",
                "error": "未找到 Node.js (>=20)。请安装 Node.js 20+ 或设置 node_path / GALAXY_QQ_BRIDGE_NODE；本程序不打包也不下载 Node。"}
    info = (probe or probe_node_version)(path)
    if not isinstance(info, dict):
        return {"ok": False, "code": "node_missing", "path": path, "error": "Node.js 探测失败；请安装 Node.js 20+ 或设置 node_path / GALAXY_QQ_BRIDGE_NODE。"}
    if not info.get("ok"):
        out = dict(info)
        out["path"] = out.get("path") or path
        if not out.get("code"):
            out["code"] = "node_missing"
        return out
    return info


# ----------------------------------------------------------------------- verify

def verify_sha256(file_path: os.PathLike | str, sha256_sums_text: str, expected_filename: Optional[str] = None) -> str:
    """Strictly verify a downloaded zip against SHA256SUMS.txt; raise on mismatch."""
    p = Path(file_path)
    target_name = expected_filename or p.name
    expected = ""
    for line in (sha256_sums_text or "").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        m = re.match(r"^([0-9a-fA-F]{64})\s+\*?(.+?)\s*$", line)
        if m and (m.group(2) == target_name or Path(m.group(2)).name == target_name):
            expected = m.group(1).lower()
            break
    if not expected:
        raise ValueError(f"SHA256SUMS.txt 中找不到 {target_name} 条目")
    actual = sha256_file(p)
    if actual != expected:
        try:
            p.unlink(missing_ok=True)
        except OSError:
            pass
        raise ValueError(f"SHA256 校验失败：期望 {expected[:12]}… 实得 {actual[:12]}…（已删除下载文件）")
    return actual


def download_asset(url: str, dest: os.PathLike | str, progress_cb: Optional[Callable[[int, int], None]] = None,
                   timeout: float = 20.0, total_timeout: float = 120.0, retries: int = 2) -> Path:
    info = stream_download(url, dest, headers={"User-Agent": UA, "Accept": "application/octet-stream"},
                           progress_cb=progress_cb, chunk_size=65536, socket_timeout=float(timeout),
                           total_timeout=float(total_timeout), retries=int(retries), min_bytes=1)
    return Path(info["path"])


def _safe_extract_zip(zip_path: os.PathLike | str, dest_dir: os.PathLike | str) -> None:
    """Extract a zip entry-by-entry rejecting zip-slip, absolute paths and symlinks."""
    dest_root = Path(dest_dir).resolve()
    dest_root.mkdir(parents=True, exist_ok=True)
    total = 0
    with zipfile.ZipFile(zip_path) as zf:
        infos = zf.infolist()
        if len(infos) > 5000:
            raise BridgeError("neronet_archive_invalid", "zip 条目数异常（>5000），拒绝解压")
        for info in infos:
            raw_name = info.filename
            if "\x00" in raw_name:
                raise BridgeError("zip_slip_rejected", "zip 条目名包含 NUL，拒绝解压")
            name = raw_name.replace("\\", "/")
            if not name:
                continue
            if name.startswith("/") or re.match(r"^[A-Za-z]:", name):
                raise BridgeError("zip_slip_rejected", f"zip 包含绝对路径条目，拒绝解压：{raw_name}")
            pp = PurePosixPath(name)
            if ".." in pp.parts:
                raise BridgeError("zip_slip_rejected", f"zip-slip：包含 .. 路径条目，拒绝解压：{raw_name}")
            mode = (int(info.external_attr or 0) >> 16) & 0o170000
            if stat.S_ISLNK(mode):
                raise BridgeError("zip_slip_rejected", f"zip 包含符号链接条目，拒绝解压：{raw_name}")
            target = (dest_root / Path(*pp.parts)).resolve()
            if target != dest_root and dest_root not in target.parents:
                raise BridgeError("zip_slip_rejected", f"zip 条目越界，拒绝解压：{raw_name}")
            total += int(info.file_size or 0)
            if total > 512 * 1024 * 1024:
                raise BridgeError("neronet_archive_invalid", "zip 解压体积异常（>512MB），拒绝解压")
            if info.is_dir() or name.endswith("/"):
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            with zf.open(info) as src, target.open("wb") as out:
                shutil.copyfileobj(src, out, 1024 * 1024)


def _download_summary(state: Dict[str, Any]) -> Dict[str, Any]:
    if not isinstance(state, dict):
        return {}
    keep = ("ok", "tag", "filename", "sha256", "minisig_present", "downloaded_at", "error", "code")
    return {k: state[k] for k in keep if k in state}


class NeroNetManager:
    def __init__(
        self,
        home: Path,
        config: Dict[str, Any],
        *,
        install_dir: Optional[os.PathLike | str] = None,
        node_path: str = "",
        webui_port: Optional[int] = None,
        onebot_http_port: Optional[int] = None,
        onebot_ws_port: Optional[int] = None,
        onebot_post_url: Optional[str] = None,
        github_api_url: Optional[str] = None,
        data_dir: Optional[os.PathLike | str] = None,
        deployment_profile: Optional[os.PathLike | str] = None,
        state_dir: Optional[os.PathLike | str] = None,
        download_dir: Optional[os.PathLike | str] = None,
        node_resolver: Optional[Callable[[], Dict[str, Any]]] = None,
        upgrade_runner: Optional[Callable[[List[str], Dict[str, str]], Any]] = None,
        spawn_fn: Optional[Callable[[List[str], Dict[str, str]], Any]] = None,
        pid_alive_fn: Optional[Callable[[int], bool]] = None,
        process_image_path_fn: Optional[Callable[[int], str]] = None,
        terminate_pid_fn: Optional[Callable[[int], bool]] = None,
        port_in_use_fn: Optional[Callable[[int], bool]] = None,
        qq_processes_fn: Optional[Callable[[], List[Dict[str, Any]]]] = None,
        qq_pids_fn: Optional[Callable[[], List[int]]] = None,
        latest_ttl: float = 600.0,
        supervisor_wait_sec: float = 6.0,
    ):
        self.home = Path(home)
        self.config = config
        self.install_dir = Path(install_dir or config.get("neronet_dir") or (self.home / "neronet"))
        # Isolated mode uses a separate data dir + deployment profile; legacy
        # defaults keep the historical <neronet>/data layout untouched.
        self.data_dir = Path(data_dir) if data_dir else (self.install_dir / "data")
        self.config_dir = self.data_dir / "config"
        self.deployment_profile = Path(deployment_profile) if deployment_profile else None
        self.state_dir = Path(state_dir) if state_dir else (self.home / "state")
        self.download_dir = Path(download_dir) if download_dir else (self.home / "downloads" / "neronet")
        self.node_path_override = str(node_path or config.get("node_path") or "")
        self.webui_port = int(webui_port if webui_port is not None else config.get("webui_port", DEFAULT_WEBUI_PORT))
        self.onebot_http_port = int(onebot_http_port if onebot_http_port is not None else config.get("onebot_http_port", DEFAULT_ONEBOT_HTTP_PORT))
        self.onebot_ws_port = int(onebot_ws_port if onebot_ws_port is not None else config.get("onebot_ws_port", self.onebot_http_port + 1))
        self.onebot_post_url = str(onebot_post_url or config.get("onebot_post_url") or f"http://127.0.0.1:{int(config.get('port', 18095))}/onebot")
        self.github_api_url = str(github_api_url or config.get("github_api_url") or GITHUB_RELEASE_URL)
        self.node_resolver = node_resolver
        self.upgrade_runner = upgrade_runner
        self.spawn_fn = spawn_fn
        self.pid_alive_fn = pid_alive_fn or winproc.pid_alive
        self.process_image_path_fn = process_image_path_fn or winproc.process_image_path
        self.terminate_pid_fn = terminate_pid_fn or winproc.terminate_pid
        self.port_in_use_fn = port_in_use_fn or winproc.port_in_use
        self.qq_processes_fn = qq_processes_fn or win_qr.qq_processes
        self.qq_pids_fn = qq_pids_fn or win_qr.qq_pids
        self.latest_ttl = float(latest_ttl)
        self.supervisor_wait_sec = float(supervisor_wait_sec)
        self.onebot_configured = False
        self._lock = threading.RLock()
        self._latest_cache: tuple = (0.0, {})
        self._latest_error = ""
        self._installed_ver_cache: tuple = (0.0, "")
        self._node_cache: tuple = (0.0, "")
        self._update_state: Dict[str, Any] = self._load_update_state()
        self._last_result: Dict[str, Any] = {}
        self._update_thread: Optional[threading.Thread] = None
        rt = read_json(self.state_dir / "runtime.json", {})
        rt = rt if isinstance(rt, dict) else {}
        self._owned: List[Dict[str, Any]] = [dict(x) for x in (rt.get("owned") or []) if isinstance(x, dict) and x.get("pid")]
        ls = rt.get("last_start") if isinstance(rt.get("last_start"), dict) else {}
        self._last_start: Dict[str, Any] = {"bot_pid": ls.get("bot_pid"), "admin_pid": ls.get("admin_pid"),
                                            "started_at": float(ls.get("started_at") or 0.0), "mode": ls.get("mode", ""),
                                            "trusted_exe": str(ls.get("trusted_exe") or "")}
        self.last_start_args: List[str] = list(rt.get("args") or [])

    # --------------------------------------------------------------- paths
    @property
    def index_mjs(self) -> Path:
        return self.install_dir / "app" / "index.mjs"

    def local_token_file(self) -> Path:
        return self.config_dir / "local-token"

    def galaxy_token_file(self) -> Path:
        return self.config_dir / "galaxy-onebot-token"

    def _read_token_file(self, path: Path) -> str:
        try:
            s = path.read_text(encoding="utf-8").strip()
            return s if len(s) >= 8 else ""
        except OSError:
            return ""

    def _ensure_local_token(self) -> str:
        t = self._read_token_file(self.local_token_file())
        if t:
            return t
        import secrets
        t = secrets.token_urlsafe(32)
        from .compat import private_write_text
        private_write_text(self.local_token_file(), t)
        return t

    def _ensure_galaxy_token(self) -> str:
        t = self._read_token_file(self.galaxy_token_file())
        if t:
            return t
        import secrets
        t = secrets.token_urlsafe(32)
        from .compat import private_write_text
        private_write_text(self.galaxy_token_file(), t)
        return t

    def _auth_tokens(self) -> List[str]:
        out: List[str] = []
        for p in (self.galaxy_token_file(), self.local_token_file()):
            t = self._read_token_file(p)
            if t and t not in out:
                out.append(t)
        return out

    def _has_onebot_config(self) -> bool:
        try:
            return bool(self.onebot_configured or list(self.config_dir.glob("onebot_*.json")))
        except OSError:
            return bool(self.onebot_configured)

    # ---------------------------------------------------------- node / update state
    def resolve_node(self) -> Dict[str, Any]:
        if self.node_resolver is not None:
            try:
                return self.node_resolver() or {"ok": False, "code": "node_missing", "error": "Node.js 不可用"}
            except Exception as e:
                return {"ok": False, "code": "node_missing", "error": f"Node.js 探测失败：{type(e).__name__}: {clip(e, 100)}"}
        return resolve_node(explicit=self.node_path_override, config_path=str(self.config.get("node_path") or ""),
                            home=self.home)

    def node_path(self) -> str:
        info = self.resolve_node()
        return str(info.get("path") or "") if info.get("ok") else ""

    def _load_update_state(self) -> Dict[str, Any]:
        d = read_json(self.state_dir / "neronet_update.json", {})
        base = {"state": "idle", "progress": 0, "message": "尚未安装或更新", "log_tail": []}
        if isinstance(d, dict):
            base.update({k: d[k] for k in ("state", "progress", "message", "log_tail", "updated_at", "started_at") if k in d})
            if not isinstance(base.get("log_tail"), list):
                base["log_tail"] = []
        return base

    def _set_update(self, state: str, progress: int, message: str, log_line: str = "") -> None:
        self._update_state.update({"state": state, "progress": int(progress), "message": clip(message, 160), "updated_at": time.time()})
        if log_line:
            tail = list(self._update_state.get("log_tail") or [])
            safe = re.sub(r"(?i)(token|password|secret|authorization)\s*[:=]\s*\S+", r"\1=***", str(log_line))
            tail.append(clip(safe, 160))
            self._update_state["log_tail"] = tail[-12:]
        try:
            atomic_write_json(self.state_dir / "neronet_update.json", self._update_state, private=True)
        except Exception:
            pass

    # ---------------------------------------------------------------- GitHub
    def _github_release(self, force: bool = False) -> Dict[str, Any]:
        now = time.time()
        if not force and self._latest_cache[1] and (now - self._latest_cache[0]) < self.latest_ttl:
            return self._latest_cache[1]
        req = urllib.request.Request(self.github_api_url, headers={"User-Agent": UA, "Accept": "application/vnd.github+json"})
        try:
            with urllib.request.urlopen(req, timeout=float(self.config.get("github_timeout", 6.0))) as r:
                meta = json.loads(r.read(8 * 1024 * 1024).decode("utf-8", errors="replace"))
        except Exception as e:
            self._latest_error = f"GitHub release 获取失败：{type(e).__name__}: {redact_text(str(e), 120)}"
            raise BridgeError("neronet_release_unavailable", self._latest_error)
        if not isinstance(meta, dict) or not str(meta.get("tag_name") or "").strip():
            self._latest_error = "GitHub release 缺少 tag_name"
            raise BridgeError("neronet_release_unavailable", self._latest_error)
        self._latest_cache = (now, meta)
        self._latest_error = ""
        return meta

    def latest_version(self, force: bool = False) -> str:
        try:
            return str(self._github_release(force=force).get("tag_name") or "").lstrip("vV")
        except Exception as e:
            self._latest_error = str(e)
            return ""

    def installed_version(self) -> str:
        now = time.time()
        if now - self._installed_ver_cache[0] < 600 and (self._installed_ver_cache[1] or not self.index_mjs.exists()):
            return self._installed_ver_cache[1]
        ver = ""
        for candidate in (self.data_dir / "deployment.json", self.install_dir / "deployment.json"):
            d = read_json(candidate, {})
            if isinstance(d, dict) and d.get("version"):
                ver = str(d["version"]).lstrip("vV")
                break
        if not ver and self.index_mjs.exists():
            node = self.node_path()
            if node:
                try:
                    r = subprocess.run([node, "app/index.mjs", "version"], cwd=str(self.install_dir),
                                       stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5,
                                       check=False, env={**os.environ, "NERONET_NODE": node}, creationflags=NO_WINDOW)
                    m = re.search(r"(\d+\.\d+\.\d+)", (r.stdout or "").strip())
                    if m:
                        ver = m.group(1)
                except Exception:
                    pass
        self._installed_ver_cache = (now, ver)
        return ver

    # --------------------------------------------------------- assets/download
    def download_and_verify_assets(self, release: Optional[Dict[str, Any]] = None,
                                   progress_cb: Optional[Callable[[int, int], None]] = None) -> Dict[str, Any]:
        release = release or self._github_release(force=True)
        tag = str(release.get("tag_name") or "").lstrip("vV")
        if not tag or not re.match(r"^[0-9A-Za-z._-]+$", tag):
            raise BridgeError("neronet_release_invalid", "GitHub release 缺少合法 tag_name")
        assets = release.get("assets") or []
        if not isinstance(assets, list):
            assets = []
        zip_name = f"NeroNet-{tag}-win-x64.zip"
        zip_asset = next((a for a in assets if isinstance(a, dict) and a.get("name") == zip_name), None)
        if zip_asset is None:
            zip_asset = next((a for a in assets if isinstance(a, dict) and str(a.get("name", "")).lower().endswith("win-x64.zip")), None)
        sums_asset = next((a for a in assets if isinstance(a, dict) and a.get("name") == "SHA256SUMS.txt"), None)
        mini_asset = next((a for a in assets if isinstance(a, dict) and a.get("name") == "SHA256SUMS.txt.minisig"), None)
        if not zip_asset or not sums_asset:
            raise BridgeError("neronet_release_invalid", "release assets 缺少 win-x64.zip 或 SHA256SUMS.txt")
        for a in (zip_asset, sums_asset):
            if not isinstance(a.get("browser_download_url"), str) or not a["browser_download_url"].startswith(("http://", "https://")):
                raise BridgeError("neronet_release_invalid", f"release asset {a.get('name')} 缺少合法下载地址")
        self.download_dir.mkdir(parents=True, exist_ok=True)
        zip_path = self.download_dir / str(zip_asset["name"])
        sums_path = self.download_dir / "SHA256SUMS.txt"
        mini_path = self.download_dir / "SHA256SUMS.txt.minisig"
        self._set_update("downloading", 3, f"下载 SHA256SUMS.txt ({tag})")
        try:
            download_asset(str(sums_asset["browser_download_url"]), sums_path, timeout=20, total_timeout=min(60.0, float(self.config.get("neronet_download_timeout", 180.0))))
        except Exception as e:
            raise BridgeError("neronet_download_failed", f"下载 SHA256SUMS.txt 失败：{redact_text(str(e), 160)}")
        minisig_present = False
        if mini_asset and isinstance(mini_asset.get("browser_download_url"), str):
            try:
                download_asset(str(mini_asset["browser_download_url"]), mini_path, timeout=20, total_timeout=60.0)
                minisig_present = mini_path.is_file() and mini_path.stat().st_size > 0
                if mini_path.is_file():
                    try:
                        os.chmod(mini_path, 0o600)
                    except OSError:
                        pass
            except Exception:
                minisig_present = False
        total_timeout = float(self.config.get("neronet_download_timeout", 180.0))

        def cb(done: int, total: int) -> None:
            pct = min(55, int(5 + 50 * (done / total if total else 0.2)))
            self._set_update("downloading", pct, f"下载 {zip_asset['name']}：{done / 1048576.0:.1f} MB")
            if progress_cb:
                try:
                    progress_cb(done, total)
                except Exception:
                    pass

        self._set_update("downloading", 5, f"下载 {zip_asset['name']} ({tag})")
        try:
            download_asset(str(zip_asset["browser_download_url"]), zip_path, progress_cb=cb, timeout=20, total_timeout=total_timeout)
        except Exception as e:
            raise BridgeError("neronet_download_failed", f"下载 {zip_asset['name']} 失败：{redact_text(str(e), 160)}")
        self._set_update("downloading", 60, "核对 SHA256 完整性")
        try:
            digest = verify_sha256(zip_path, sums_path.read_text(encoding="utf-8", errors="replace"), expected_filename=str(zip_asset["name"]))
        except ValueError as e:
            raise BridgeError("neronet_checksum_failed", str(e))
        result = {"ok": True, "tag": tag, "zip_name": str(zip_asset["name"]), "zip_path": str(zip_path),
                  "sha256": digest, "minisig_present": minisig_present, "sums_url": str(sums_asset["browser_download_url"])}
        self._write_neronet_download_state({**result, "downloaded_at": time.time()})
        return result

    def _write_neronet_download_state(self, state: Dict[str, Any]) -> None:
        try:
            atomic_write_json(self.state_dir / "neronet_download.json", state, private=True)
        except Exception:
            pass

    def _read_neronet_download_state(self) -> Dict[str, Any]:
        d = read_json(self.state_dir / "neronet_download.json", {})
        return d if isinstance(d, dict) else {}

    def _extract_first_install(self, zip_path: Path) -> None:
        tmp_dir = Path(tempfile.mkdtemp(prefix="qq_bridge_neronet_"))
        try:
            _safe_extract_zip(zip_path, tmp_dir)
            src_root: Optional[Path] = None
            if (tmp_dir / "app" / "index.mjs").is_file():
                src_root = tmp_dir
            else:
                for idx in sorted(tmp_dir.rglob("index.mjs"), key=lambda p: len(p.parts)):
                    if idx.parent.name == "app" and (idx.parent / "index.mjs").is_file():
                        src_root = idx.parent.parent
                        break
            if src_root is None:
                raise BridgeError("neronet_archive_invalid", "zip 内未找到 app/index.mjs")
            src_resolved = src_root.resolve()
            if src_resolved != tmp_dir.resolve() and tmp_dir.resolve() not in src_resolved.parents:
                raise BridgeError("zip_slip_rejected", "zip 根目录越界，拒绝安装")
            self.install_dir.mkdir(parents=True, exist_ok=True)
            shutil.copytree(src_root, self.install_dir, dirs_exist_ok=True, ignore=shutil.ignore_patterns("data", "downloads"))
            if not self.index_mjs.is_file():
                raise BridgeError("neronet_archive_invalid", "解压后仍缺少 app/index.mjs")
        finally:
            shutil.rmtree(tmp_dir, ignore_errors=True)

    # ------------------------------------------------------------- install/update
    def _run_upgrade(self, args: List[str], env: Dict[str, str]) -> Any:
        return subprocess.run(args, cwd=str(self.install_dir), env=env, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=180, check=False, creationflags=NO_WINDOW)

    def _install_worker(self, download_only: bool = False) -> None:
        self._last_result = {}
        try:
            node = self.resolve_node()
            if not node.get("ok"):
                raise BridgeError(str(node.get("code") or "node_missing"), str(node.get("error") or "Node.js 不可用"))
            node_path = str(node["path"])
            self._set_update("downloading", 1, "获取 GitHub 最新版本信息")
            release = self._github_release(force=True)
            tag = str(release.get("tag_name") or "").lstrip("vV")
            verified = self.download_and_verify_assets(release)
            zip_path = Path(verified["zip_path"])
            if download_only:
                self._set_update("done", 100, f"已下载并校验 NeroNet {tag}（未安装/未升级）", f"downloaded {tag} sha256={verified['sha256'][:12]}")
                self._last_result = {"ok": True, "code": "", "action": "downloaded", "tag": tag, "download": _download_summary({**verified, "downloaded_at": time.time()}), "zip_path": str(zip_path)}
                return
            self._set_update("updating", 70, "解压/执行官方升级中")
            if not self.index_mjs.exists():
                self._extract_first_install(zip_path)
                self._set_update("done", 100, f"首次安装完成 NeroNet {tag}", f"installed {tag} sha256={verified['sha256'][:12]}")
                self._last_result = {"ok": True, "code": "", "action": "installed", "tag": tag, "download": _download_summary({**verified, "downloaded_at": time.time()})}
            else:
                env = self._bridge_env(node_path=node_path)
                runner = self.upgrade_runner or self._run_upgrade
                try:
                    r = runner([node_path, "app/index.mjs", "upgrade", str(zip_path)], env)
                except subprocess.TimeoutExpired:
                    raise BridgeError("neronet_upgrade_failed", "官方 upgrade 超过 180s 超时；已保留原安装与 data/")
                rc = int(getattr(r, "returncode", 1) if r is not None else 1)
                out = ((getattr(r, "stdout", "") or "") + "\n" + (getattr(r, "stderr", "") or "")).strip()
                for line in out.splitlines()[-5:]:
                    self._set_update("updating", 85, "官方 upgrade 输出", line)
                if rc != 0:
                    raise BridgeError("neronet_upgrade_failed", f"官方 upgrade 返回码 {rc}；已保留原安装与 data/（失败回退，不做破坏性覆盖）")
                self._set_update("done", 100, f"已原地升级至 NeroNet {tag}（保留 data/）", f"upgraded {tag} sha256={verified['sha256'][:12]}")
                self._last_result = {"ok": True, "code": "", "action": "upgraded", "tag": tag, "download": _download_summary({**verified, "downloaded_at": time.time()})}
            self._installed_ver_cache = (0.0, "")
        except Exception as e:
            code = getattr(e, "code", "") or "neronet_install_failed"
            msg = f"{type(e).__name__}: {e}"
            self._set_update("error", 100, f"安装/更新失败：{clip(msg, 150)}", clip(msg, 160))
            self._last_result = {"ok": False, "code": str(code), "error": redact_text(msg, 240)}

    def install_or_update(self, background: bool = True, download_only: bool = False) -> Dict[str, Any]:
        with self._lock:
            if self._update_thread and self._update_thread.is_alive():
                return {"ok": True, "started": False, "update": dict(self._update_state)}
            self._update_state.update({"state": "downloading", "progress": 0, "message": "开始安装/更新 NeroNet", "log_tail": [], "started_at": time.time()})
            self._last_result = {}
            if not background:
                self._install_worker(download_only=download_only)
                res = dict(self._last_result)
                out: Dict[str, Any] = {"ok": bool(res.get("ok")), "started": True, "update": dict(self._update_state)}
                for k in ("code", "error", "action", "tag", "download", "zip_path"):
                    if k in res:
                        out[k] = res[k]
                return out
            self._update_thread = threading.Thread(target=self._install_worker, args=(bool(download_only),), name="neronet-install-update", daemon=True)
            self._update_thread.start()
            return {"ok": True, "started": True, "update": dict(self._update_state)}

    def ensure_neronet(self, download_only: bool = False) -> Dict[str, Any]:
        node = self.resolve_node()
        node_summary = {k: node.get(k) for k in ("ok", "code", "path", "version", "major", "error") if k in node}
        if not node.get("ok"):
            return {"ok": False, "code": str(node.get("code") or "node_missing"), "error": str(node.get("error") or "Node.js 不可用"),
                    "action": "node_unavailable", "node": node_summary, "installed": self.index_mjs.exists(),
                    "installed_version": self.installed_version() if self.index_mjs.exists() else "", "latest_version": ""}
        try:
            release = self._github_release(force=True)
        except Exception as e:
            return {"ok": False, "code": getattr(e, "code", "neronet_release_unavailable"),
                    "error": str(getattr(e, "error", "") or e), "action": "release_unavailable", "node": node_summary,
                    "installed": self.index_mjs.exists(),
                    "installed_version": self.installed_version() if self.index_mjs.exists() else "", "latest_version": ""}
        tag = str(release.get("tag_name") or "").lstrip("vV")
        installed = self.index_mjs.exists()
        installed_ver = self.installed_version() if installed else ""
        base = {"ok": True, "installed": installed, "installed_version": installed_ver, "latest_version": tag, "node": node_summary}
        up_to_date = bool(installed and installed_ver and version_ge(installed_ver, tag))
        if up_to_date:
            return {**base, "action": "up_to_date", "update_available": False,
                    "download": _download_summary(self._read_neronet_download_state()),
                    "message": f"已安装 NeroNet {installed_ver} >= 最新 {tag}，不更新。"}
        res = self.install_or_update(background=False, download_only=bool(download_only))
        after = self.installed_version() if self.index_mjs.exists() else ""
        if not res.get("ok"):
            return {**base, "installed": self.index_mjs.exists(), "installed_version": after, "ok": False,
                    "action": "download_failed" if download_only else "install_failed",
                    "code": str(res.get("code") or "neronet_install_failed"),
                    "error": str(res.get("error") or "NeroNet 安装/更新失败"),
                    "update": res.get("update") or dict(self._update_state), "update_available": True}
        dl = res.get("download") or _download_summary(self._read_neronet_download_state())
        if download_only:
            return {**base, "action": "downloaded", "downloaded": True, "update_available": True,
                    "download": dl, "update": res.get("update") or dict(self._update_state),
                    "message": f"已下载并校验 NeroNet {tag}（download-only，未安装/未升级）。"}
        return {**base, "ok": True, "action": res.get("action") or ("upgraded" if installed else "installed"),
                "installed": self.index_mjs.exists(), "installed_version": after,
                "update_available": bool(after and not version_ge(after, tag)),
                "download": dl, "tag": res.get("tag") or tag, "update": res.get("update") or dict(self._update_state),
                "message": f"NeroNet {tag} 已就绪（保留 data/）。"}

    # ------------------------------------------------------------- owned/runtime
    def _persist_runtime(self) -> None:
        try:
            self.state_dir.mkdir(parents=True, exist_ok=True)
            atomic_write_json(self.state_dir / "runtime.json", {
                "owned": list(self._owned),
                "last_start": dict(self._last_start),
                "args": list(self.last_start_args),
            }, private=True)
        except Exception:
            pass

    def _remove_owned(self, pid: int) -> None:
        self._owned = [e for e in self._owned if int(e.get("pid") or 0) != int(pid)]

    def _read_active_supervisor(self) -> Dict[str, Any]:
        """NeroNet's launcher exits after ~2-4s; the long-lived node PID is recorded here."""
        try:
            d = read_json(self.data_dir / "active-supervisor.json", {})
            return d if isinstance(d, dict) else {}
        except Exception:
            return {}

    def _active_supervisor_pid(self) -> int:
        d = self._read_active_supervisor()
        try:
            pid = int(d.get("pid") or 0)
        except (TypeError, ValueError):
            pid = 0
        if pid <= 0:
            return 0
        home = str(d.get("home") or "")
        if home and os.path.normcase(os.path.normpath(home)) != os.path.normcase(os.path.normpath(str(self.data_dir))):
            return 0
        return pid

    def _pid_verified_node(self, pid: int, node_path: str) -> bool:
        if pid <= 0 or not node_path:
            return False
        try:
            if not self.pid_alive_fn(pid):
                return False
            image = self.process_image_path_fn(pid) or ""
        except Exception:
            return False
        if not image:
            return False
        return os.path.normcase(os.path.normpath(image)) == os.path.normcase(os.path.normpath(node_path))

    def _resolve_owned_entry(self, entry: Dict[str, Any]) -> Tuple[int, bool, bool]:
        """Resolve the live PID for an owned bridge entry.

        In deployment/isolated mode the CLI launcher exits and the long-lived
        supervisor PID is published in ``active-supervisor.json``; prefer and
        adopt that PID so status/stop track the real node process. Legacy
        (non-deployment) entries keep the historical launcher PID behaviour.
        """
        node_path = str(entry.get("node_path") or "")
        recorded = int(entry.get("pid") or 0)
        sup = self._active_supervisor_pid()
        if sup and self._pid_verified_node(sup, node_path):
            if sup != recorded:
                entry["pid"] = sup
                entry["adopted_supervisor"] = True
            return sup, True, True
        if self._pid_verified_node(recorded, node_path):
            return recorded, True, True
        alive = False
        try:
            alive = bool(self.pid_alive_fn(recorded)) if recorded > 0 else False
        except Exception:
            alive = False
        return recorded, alive, False

    def _verify_owned(self, entry: Dict[str, Any]) -> bool:
        _pid, alive, verified = self._resolve_owned_entry(entry)
        return bool(alive and verified)

    def owned_summary(self) -> List[Dict[str, Any]]:
        out: List[Dict[str, Any]] = []
        changed = False
        for e in list(self._owned):
            before = int(e.get("pid") or 0)
            pid, alive, verified = self._resolve_owned_entry(e)
            if int(e.get("pid") or 0) != before:
                changed = True
            out.append({
                "pid": pid, "alive": alive, "owned": True, "verified": verified,
                "mode": e.get("mode", ""), "admin_pid": e.get("admin_pid"), "bot_pid": e.get("bot_pid"),
                "started_at": e.get("started_at"), "node_path": e.get("node_path", ""),
                "args": [str(a) for a in (e.get("args") or [])],
            })
        if changed:
            self._persist_runtime()
        return out

    def _owned_alive_verified(self) -> List[Dict[str, Any]]:
        return [x for x in self.owned_summary() if x["alive"] and x["verified"]]

    def status(self) -> Dict[str, Any]:
        installed = self.index_mjs.exists()
        installed_ver = self.installed_version() if installed else ""
        latest = self.latest_version(force=False)
        latest_ok = bool(latest)
        latest_error = "" if latest_ok else self._latest_error
        if installed and latest_ok:
            update_available = bool(not installed_ver or not version_ge(installed_ver, latest))
        else:
            update_available = bool(latest_ok and not installed)
        node = self.resolve_node()
        node_summary = {k: node.get(k) for k in ("ok", "code", "path", "version", "major", "error") if k in node}
        webui_url = f"http://127.0.0.1:{self.webui_port}/"
        webui = http_json(webui_url, timeout=0.5)
        webui_ok = webui.get("_http", 0) in range(200, 500)
        readiness = http_json(str(self.config.get("readiness_url") or "http://127.0.0.1:5100/"), timeout=0.6)
        readiness.pop("_http", None)
        readiness.pop("_error", None)
        owned = self.owned_summary()
        owned_alive = [x for x in owned if x["alive"] and x["verified"]]
        upd = dict(self._update_state)
        upd["log_tail"] = list(upd.get("log_tail") or [])[-8:]
        return {
            "installed": installed,
            "install_dir": str(self.install_dir),
            "data_dir": str(self.data_dir),
            "deployment_profile": str(self.deployment_profile) if self.deployment_profile else "",
            "installed_version": installed_ver,
            "latest_version": latest,
            "latest_error": latest_error,
            "update_available": update_available,
            "update_state": upd,
            "bridge_running": bool(owned_alive),
            "owned_processes": owned,
            "webui_port": self.webui_port,
            "webui_url": webui_url if webui_ok else "",
            "webui_reachable": webui_ok,
            "readiness": readiness,
            "onebot_http": self.onebot_probe(),
            "onebot_configured": self._has_onebot_config(),
            "onebot_http_port": self.onebot_http_port,
            "onebot_ws_port": self.onebot_ws_port,
            "onebot_post_url": self.onebot_post_url,
            "node": node_summary,
            "node_path": str(node.get("path") or "") if node.get("ok") else "",
            "node_ok": bool(node.get("ok")),
            "node_error": "" if node.get("ok") else str(node.get("error") or ""),
            "download": _download_summary(self._read_neronet_download_state()),
            "paths": {"install_dir": str(self.install_dir), "downloads_dir": str(self.download_dir), "node_path": str(node.get("path") or "") if node.get("ok") else ""},
            "native_facts": dict(NATIVE_FACTS),
            "note": "仅检测/配置/启动 NeroNet；绝不结束 QQ。bridge_running 只统计本桥自有且路径校验通过的 node 进程。",
        }

    # --------------------------------------------------------------- bridge
    def _bridge_env(self, node_path: Optional[str] = None) -> Dict[str, str]:
        node = node_path or self.node_path()
        env = {k: v for k, v in os.environ.items() if k.upper() not in ("QQ_BRIDGE_ADMIN_KEY", "QQ_BRIDGE_ONEBOT_POST_TOKEN", "GALAXY_QQ_BRIDGE_ADMIN_KEY")}
        env.update({
            "NERONET_NODE": node,
            "NERONET_WEBUI_PORT": str(self.webui_port),
            "NERONET_ONEBOT_HTTP_PORT": str(self.onebot_http_port),
            "NERONET_ONEBOT_WS_PORT": str(self.onebot_ws_port),
        })
        return env

    def _write_webui_config(self) -> None:
        cfg = read_json(self.config_dir / "runtime.json", {})
        if not isinstance(cfg, dict):
            cfg = {}
        cfg["webuiPort"] = self.webui_port
        self.config_dir.mkdir(parents=True, exist_ok=True)
        atomic_write_json(self.config_dir / "runtime.json", cfg, private=True)

    def _spawn(self, args: List[str], env: Dict[str, str]) -> Any:
        self.data_dir.mkdir(parents=True, exist_ok=True)
        log_path = self.data_dir / "galaxy-bridge.log"
        logf = open(log_path, "ab", buffering=0)
        kwargs: Dict[str, Any] = {}
        if sys.platform.startswith("win"):
            # Headless: no console window; own process group so Ctrl-C in the
            # bridge shell does not hard-kill the child; stop is explicit/owned.
            kwargs["creationflags"] = NO_WINDOW | getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0x200)
        else:
            kwargs["start_new_session"] = True
        try:
            return subprocess.Popen(args, cwd=str(self.install_dir), env=env, stdin=subprocess.DEVNULL,
                                    stdout=logf, stderr=subprocess.STDOUT, **kwargs)
        finally:
            logf.close()

    def _suggest_admin_pid(self) -> Optional[int]:
        """Auto-detect the main QQ process (largest window) for standby -AdminPid exclusion."""
        try:
            procs = self.qq_processes_fn() or []
        except Exception:
            procs = []
        if procs:
            try:
                wins = [p for p in procs if int(p.get("w") or 0) > 50]
                big = [p for p in wins if int(p.get("w") or 0) >= 700]
                pick = max(big or wins or procs, key=lambda p: int(p.get("w") or 0) * int(p.get("h") or 0) + int(p.get("w") or 0))
                pid = int(pick.get("pid") or 0)
                if pid > 0:
                    return pid
            except Exception:
                pass
        try:
            pids = [int(x) for x in (self.qq_pids_fn() or []) if int(x) > 0]
        except Exception:
            pids = []
        return max(pids) if pids else None

    def start_bridge(
        self,
        bot_pid: Optional[int] = None,
        admin_pid: Optional[int] = None,
        confirm_inject: bool = False,
        trusted_exe: str = "",
        _skip_configure: bool = False,
    ) -> Dict[str, Any]:
        # Safety gate FIRST: never pass -BotPid unless confirm_inject is exactly
        # True, OR the PID is verified to be the dedicated isolated QQ executable
        # (main program owns that process; personal QQ can never pass this gate).
        trusted = False
        if bot_pid is not None and confirm_inject is not True:
            try:
                trusted_ok = bool(trusted_exe) and int(bot_pid) > 0 and os.path.normcase(os.path.normpath(self.process_image_path_fn(int(bot_pid)) or "")) == os.path.normcase(os.path.normpath(str(trusted_exe)))
            except Exception:
                trusted_ok = False
            if trusted_ok:
                trusted = True
            else:
                return {"ok": False, "code": "inject_confirm_required",
                        "error": "安全门控：指定 bot_pid 接入现有 QQ 必须显式传 confirm_inject=true；只有校验为专属隔离 QQ 的进程才允许自动桥接，否则进入排除现有 QQ 的待机模式"}
        try:
            bot_i = int(bot_pid) if bot_pid is not None else None
            admin_i = int(admin_pid) if admin_pid is not None else None
        except (TypeError, ValueError):
            return {"ok": False, "code": "invalid_pid", "error": "bot_pid / admin_pid 必须是正整数"}
        if (bot_i is not None and bot_i <= 0) or (admin_i is not None and admin_i <= 0):
            return {"ok": False, "code": "invalid_pid", "error": "bot_pid / admin_pid 必须是正整数"}
        if trusted and bot_i is None:
            trusted = False
        node = self.resolve_node()
        if not node.get("ok"):
            return {"ok": False, "code": str(node.get("code") or "node_missing"), "error": str(node.get("error") or "Node.js 不可用")}
        node_path = str(node["path"])
        if not self.index_mjs.exists():
            return {"ok": False, "code": "neronet_not_installed", "error": f"未安装 NeroNet（缺少 {self.index_mjs}）；请先运行 ensure"}
        running_owned = [x for x in self._owned_alive_verified()]
        if running_owned:
            first = running_owned[0]
            return {"ok": True, "already_running": True, "mode": first.get("mode") or "owned", "pid": first.get("pid"),
                    "bridge_pid": first.get("pid"), "owned": True, "args": first.get("args") or [],
                    "message": "本桥启动的 NeroNet 已在运行，未重复启动；未触碰任何外部进程"}
        if not bool(self.config.get("allow_port_conflict", False)):
            conflicts: List[Dict[str, Any]] = []
            for name, port in (("onebot_http_port", self.onebot_http_port), ("onebot_ws_port", self.onebot_ws_port), ("webui_port", self.webui_port)):
                try:
                    busy = bool(self.port_in_use_fn(port))
                except Exception:
                    busy = True
                if busy:
                    conflicts.append({"name": name, "port": port})
            if conflicts:
                desc = "、".join(f"{c['name']}={c['port']}" for c in conflicts)
                return {"ok": False, "code": "port_in_use", "conflicts": conflicts,
                        "error": f"端口已被占用：{desc}。本桥不会结束现有进程（包括已有 NeroNet/QQ）。请先自行关闭占用进程，或修改 onebot_http_port/onebot_ws_port/webui_port，或显式配置 allow_port_conflict=true。",
                        "hint": "现有 NeroNet（如 PID 5576）可能占用 13010/15099；可改用空闲端口后重试（WS 默认 onebot_port+1）。"}
        mode = "standby"
        chosen_admin: Optional[int] = admin_i
        args = [node_path, "app/index.mjs", "start"]
        if self.deployment_profile:
            # Deployment profile pins qqExecutable to the dedicated isolated
            # QQ copy and moves NeroNet's data into its own directory.
            args += ["-DeploymentProfile", str(self.deployment_profile), "-HomeDirectory", str(self.data_dir)]
        if bot_i is not None:
            args += ["-BotPid", str(bot_i)]
            if chosen_admin is not None:
                args += ["-AdminPid", str(chosen_admin)]
            mode = "isolated_bot_pid" if trusted else "confirmed_bot_pid"
        else:
            if chosen_admin is None:
                chosen_admin = self._suggest_admin_pid()
            if chosen_admin is not None:
                args += ["-AdminPid", str(chosen_admin)]
                mode = "standby_admin_excluded"
        configure_result: Dict[str, Any] = {}
        if not _skip_configure:
            try:
                configure_result = self.configure_onebot(best_effort=True, restart=False)
            except Exception as e:
                configure_result = {"ok": False, "error": f"{type(e).__name__}"}
        self._write_webui_config()
        env = self._bridge_env(node_path=node_path)
        self._last_start = {"bot_pid": bot_i, "admin_pid": chosen_admin, "started_at": time.time(),
                            "mode": mode, "confirm_inject": bool(confirm_inject is True and bot_i is not None),
                            "trusted_exe": str(trusted_exe or "") if trusted else ""}
        self.last_start_args = list(args)
        try:
            proc = (self.spawn_fn or self._spawn)(args, env)
        except Exception as e:
            return {"ok": False, "code": "bridge_spawn_failed", "error": f"{type(e).__name__}: {clip(str(e), 140)}", "args": args}
        launcher_pid = int(getattr(proc, "pid", 0) or 0)
        if launcher_pid <= 0:
            return {"ok": False, "code": "bridge_spawn_failed", "error": "子进程未返回有效 PID", "args": args}
        # Deployment/isolated mode: the launcher exits in ~2-4s and the real node
        # supervisor PID is published in <data_dir>/active-supervisor.json. Wait
        # briefly for it (bounded) so start/stop/status track the long-lived PID.
        sup_pid = 0
        if self.deployment_profile:
            deadline = time.time() + max(0.0, self.supervisor_wait_sec)
            while True:
                s_pid = self._active_supervisor_pid()
                if s_pid and self._pid_verified_node(s_pid, node_path):
                    sup_pid = s_pid
                    break
                if time.time() >= deadline:
                    break
                time.sleep(0.2)
        pid = sup_pid or launcher_pid
        entry = {"pid": pid, "launcher_pid": launcher_pid, "node_path": node_path, "args": list(args),
                 "cwd": str(self.install_dir), "mode": mode, "started_at": time.time(),
                 "admin_pid": chosen_admin, "bot_pid": bot_i,
                 "trusted_exe": str(trusted_exe or "") if trusted else ""}
        self._owned = [e for e in self._owned if int(e.get("pid") or 0) != pid] + [entry]
        self._persist_runtime()
        return {
            "ok": True, "mode": mode, "pid": pid, "bridge_pid": pid,
            "launcher_pid": launcher_pid, "supervisor_pid": sup_pid, "admin_pid": chosen_admin,
            "bot_pid_injected": bot_i, "trusted_exe": str(trusted_exe or "") if trusted else "", "args": args,
            "message": ("桥已在后台启动（安全待机/未注入个人 QQ）" if bot_i is None else
                        ("已为专属隔离 QQ 自动启动桥（-BotPid，仅专属 exe 校验通过）" if trusted else "已按显式确认参数启动桥（-BotPid）")),
            "onebot": configure_result,
            "native_note": "Windows 官方 QQ 仍需图形窗口扫码登录；桥本身为无头后台 Node 进程（CREATE_NO_WINDOW）。",
        }

    def stop_bridge(self) -> Dict[str, Any]:
        stopped: List[int] = []
        failed: List[Dict[str, Any]] = []
        checked: List[Dict[str, Any]] = []
        remaining: List[Dict[str, Any]] = []
        for entry in list(self._owned):
            recorded = int(entry.get("pid") or 0)
            pid, alive, verified = self._resolve_owned_entry(entry)
            if pid <= 0 or not alive:
                checked.append({"pid": recorded, "alive": False, "owned": True})
                self._remove_owned(recorded)
                continue
            checked.append({"pid": pid, "alive": True, "owned": verified})
            if not verified:
                failed.append({"pid": pid, "code": "ownership_unverified", "error": "进程可执行路径与本桥记录的 node 不一致，拒绝结束"})
                remaining.append(entry)
                continue
            ok = False
            try:
                ok = bool(self.terminate_pid_fn(pid))
            except Exception:
                ok = False
            if ok:
                stopped.append(pid)
                self._remove_owned(pid)
                if recorded != pid:
                    self._remove_owned(recorded)
            else:
                failed.append({"pid": pid, "code": "terminate_failed", "error": "无法结束自有 node 进程"})
                remaining.append(entry)
        self._owned = remaining
        self._persist_runtime()
        return {
            "ok": not failed,
            "stopped": stopped,
            "failed": failed,
            "checked": checked,
            "remaining": [int(e.get("pid") or 0) for e in remaining],
            "message": "仅结束本桥记录且 node 路径校验通过的自有进程；未触碰 QQ 或外部 NeroNet。" if stopped else "没有需要结束的自有 node 进程（未触碰 QQ 或外部 NeroNet）。",
            "note": "stop 从不调用系统强杀命令，也不会结束 QQ、外部 NeroNet 或其他非本桥进程。",
        }

    def _binding_uin(self) -> str:
        """Read the bound bot uin from NeroNet data without importing private fields."""
        try:
            binding = read_json(self.data_dir / "account-binding.json", {})
        except Exception:
            return ""
        def pick(obj: Any) -> str:
            if isinstance(obj, dict):
                for k in ("uin", "account", "qq", "user_id", "self_id", "bot_uin", "account_uin"):
                    v = obj.get(k)
                    if isinstance(v, (str, int)) and re.fullmatch(r"\d{5,12}", str(v).strip()):
                        return str(v).strip()
                for v in obj.values():
                    got = pick(v)
                    if got:
                        return got
            return ""
        return pick(binding)

    def configure_onebot(self, best_effort: bool = True, restart: Optional[bool] = None,
                         uin: Optional[str] = None) -> Dict[str, Any]:
        uin_s = str(uin or "").strip()
        if uin_s and not re.fullmatch(r"\d{5,12}", uin_s):
            return {"ok": False, "code": "invalid_uin", "error": "uin 必须是 5..12 位数字", "onebot_configured": False}
        uin = uin_s or self._binding_uin()
        if not uin:
            self.onebot_configured = False
            return {"ok": False, "code": "account_not_bound", "onebot_configured": False,
                    "message": "QQ 登录绑定账号后会自动生成 OneBot 配置；可先启动桥待机。"}
        local_token = self._ensure_local_token()
        galaxy_token = self._ensure_galaxy_token()
        cfg_path = self.config_dir / f"onebot_{uin}.json"
        cfg = read_json(cfg_path, {})
        if not isinstance(cfg, dict) or not isinstance(cfg.get("networks"), dict):
            cfg = {"networks": {"httpServers": [], "wsServers": [], "httpClients": [], "wsClients": []},
                   "statusCommand": {}, "messageFormat": "array"}
        networks = cfg["networks"]
        http_servers = networks.get("httpServers")
        if not isinstance(http_servers, list):
            http_servers = []
        # Single loopback HTTP server entry (http-default) so env ports and config agree.
        filtered_servers = [s for s in http_servers if isinstance(s, dict) and s.get("name") not in ("galaxy-http", "http-default")]
        default_srv = next((s for s in http_servers if isinstance(s, dict) and s.get("name") in ("http-default", "galaxy-http")), {})
        default_srv = dict(default_srv)
        default_srv.update({
            "name": "http-default", "host": "127.0.0.1", "port": self.onebot_http_port,
            "enableWebSocket": False, "enabled": True, "accessToken": galaxy_token,
        })
        networks["httpServers"] = [default_srv] + filtered_servers
        ws_servers = networks.get("wsServers")
        if isinstance(ws_servers, list):
            for s in ws_servers:
                if isinstance(s, dict) and s.get("name") == "ws-default":
                    s["port"] = self.onebot_ws_port
                    s["host"] = "127.0.0.1"
        else:
            networks["wsServers"] = []
        http_clients = networks.get("httpClients")
        if not isinstance(http_clients, list):
            http_clients = []
        client_entry = {"name": "galaxy-phone", "url": self.onebot_post_url, "enabled": True, "timeoutMs": 10000}
        found_client = False
        for i, c in enumerate(http_clients):
            if isinstance(c, dict) and c.get("name") == "galaxy-phone":
                # Unsigned loopback POST to the bridge /onebot; never embed an accessToken here.
                c.pop("accessToken", None)
                http_clients[i] = {**c, **client_entry}
                found_client = True
        if not found_client:
            http_clients.append(client_entry)
        networks["httpClients"] = http_clients
        cfg.setdefault("messageFormat", "array")
        cfg.setdefault("statusCommand", {})
        self.config_dir.mkdir(parents=True, exist_ok=True)
        atomic_write_json(cfg_path, cfg, private=True)
        self.onebot_configured = True
        should_restart = bool(restart) if restart is not None else bool(self._owned_alive_verified())
        restart_info: Dict[str, Any] = {"attempted": False}
        if should_restart:
            self.stop_bridge()
            ls = self._last_start
            sr = self.start_bridge(
                bot_pid=ls.get("bot_pid"), admin_pid=ls.get("admin_pid"),
                confirm_inject=bool(ls.get("confirm_inject")),
                trusted_exe=str(ls.get("trusted_exe") or ""), _skip_configure=True,
            )
            restart_info = {"attempted": True, "ok": sr.get("ok"), "mode": sr.get("mode"), "code": sr.get("code", "")}
        return {
            "ok": True, "onebot_configured": True, "uin_present": True,
            "http_port": self.onebot_http_port, "ws_port": self.onebot_ws_port,
            "post_url": self.onebot_post_url, "config_written": True,
            "restart": restart_info,
            "message": "OneBot HTTP 与事件 POST 节点已配置（令牌已写入私有文件，不在此返回）",
        }

    # ------------------------------------------------------------- OneBot calls
    def onebot_call(self, action: str, params: Optional[Dict[str, Any]] = None, timeout: float = 5.0) -> Dict[str, Any]:
        if not isinstance(action, str) or not re.match(r"^[A-Za-z0-9_]{1,64}$", action):
            return {"ok": False, "status": "failed", "retcode": 1400, "code": "invalid_action", "error": "OneBot action 名称非法", "wording": "invalid action"}
        body = params if isinstance(params, dict) else {}
        tokens = self._auth_tokens()
        if not tokens:
            return {"ok": False, "status": "failed", "retcode": 1403, "code": "onebot_token_missing", "error": "OneBot token 尚未配置；请先绑定账号并调用 /qq/configure", "wording": "onebot_token_missing"}
        url = f"http://127.0.0.1:{self.onebot_http_port}/{action}"
        last: Dict[str, Any] = {}
        for tok in tokens:
            last = http_json(url, method="POST", body=body, headers={"Authorization": f"Bearer {tok}"}, timeout=float(timeout))
            if last.get("_http") not in (401, 403):
                break
        http_status = int(last.pop("_http", 0) or 0)
        if http_status in (401, 403):
            return {"ok": False, "status": "failed", "retcode": 1403, "code": "onebot_auth_failed", "error": "OneBot HTTP 拒绝认证（token 不匹配）", "wording": "onebot_auth_failed"}
        if http_status == 0:
            err = redact_text(str(last.get("_error") or "OneBot HTTP 不可达"), 160)
            return {"ok": False, "status": "failed", "retcode": -1, "code": "onebot_unreachable", "error": f"OneBot HTTP 不可达：{err}", "wording": "onebot_unreachable"}
        out = dict(last)
        out.pop("_error", None)
        status_ok = out.get("status") == "ok" and int(out.get("retcode", 0) or 0) == 0
        out["ok"] = bool(status_ok)
        if not status_ok:
            out.setdefault("code", "onebot_failed")
            out.setdefault("error", str(out.get("wording") or out.get("message") or f"OneBot 返回失败（HTTP {http_status}）"))
        return out

    def onebot_probe(self) -> Dict[str, Any]:
        tokens = self._auth_tokens()
        base = {"configured": self._has_onebot_config(), "http_port": self.onebot_http_port}
        if not tokens:
            return {**base, "reachable": False, "online": False, "authenticated": False, "code": "onebot_token_missing"}
        url = f"http://127.0.0.1:{self.onebot_http_port}/get_status"
        for tok in tokens:
            st = http_json(url, method="POST", body={}, headers={"Authorization": f"Bearer {tok}"}, timeout=0.8)
            hs = int(st.pop("_http", 0) or 0)
            if hs in (401, 403):
                continue
            if hs == 0:
                return {**base, "reachable": False, "online": False, "authenticated": False, "code": "onebot_unreachable"}
            info: Dict[str, Any] = {"reachable": True, "online": False, "authenticated": True, "code": ""}
            if isinstance(st.get("data"), dict):
                info["online"] = bool(st["data"].get("online"))
            if st.get("status") == "ok":
                li = http_json(f"http://127.0.0.1:{self.onebot_http_port}/get_login_info", method="POST", body={},
                               headers={"Authorization": f"Bearer {tok}"}, timeout=0.8)
                if isinstance(li.get("data"), dict) and li["data"].get("user_id"):
                    info["self_id"] = str(li["data"]["user_id"])
            return {**base, **info}
        return {**base, "reachable": False, "online": False, "authenticated": False, "code": "onebot_auth_failed"}
