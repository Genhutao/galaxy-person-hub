"""NeroNet lifecycle, verified updates, safe standby start, and OneBot v11 config.

Security rules:
  * never pass -BotPid unless confirm_inject=True was explicitly supplied;
  * never stop or kill user QQ processes;
  * tokens (local-token, galaxy-onebot-token) live only in memory and private files;
    they are never returned by status/config API responses or written to logs.
"""
from __future__ import annotations

import hashlib
import json
import os
_NO_WINDOW = 0x08000000 if os.name == "nt" else 0  # subprocess.CREATE_NO_WINDOW: never flash a console
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import zipfile
from pathlib import Path
from typing import Any, Dict, List, Optional

from . import win_qr
from .compat import atomic_write_json, clip, read_json, stream_download

UA = "galaxy-phone-runtime/1.0"
DEFAULT_NERONET_DIR = r"I:\AI-myfish-2\integrations\neronet"
DEFAULT_NODE24 = r"I:\AI-myfish-2\runtime\node\node.exe"


def default_node_path() -> str:
    if os.path.isfile(DEFAULT_NODE24):
        return DEFAULT_NODE24
    p = shutil.which("node")
    return p or "node"


def _private_write_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + f".tmp.{os.getpid()}")
    tmp.write_text(text, encoding="utf-8")
    try:
        os.chmod(tmp, 0o600)
    except OSError:
        pass
    os.replace(tmp, path)
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass


def _private_json(path: Path, obj: Any) -> None:
    atomic_write_json(path, obj, private=True)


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
    h = hashlib.sha256()
    with p.open("rb") as f:
        while True:
            b = f.read(1024 * 1024)
            if not b:
                break
            h.update(b)
    actual = h.hexdigest().lower()
    if actual != expected:
        try:
            p.unlink(missing_ok=True)
        except OSError:
            pass
        raise ValueError(f"SHA256 校验失败：期望 {expected[:12]}… 实得 {actual[:12]}…（已删除下载文件）")
    return actual


def download_asset(
    url: str,
    dest: os.PathLike | str,
    progress_cb: Optional[Any] = None,
    timeout: float = 20,
    total_timeout: float = 120.0,
    retries: int = 2,
) -> Path:
    """Download a release asset with 64KB read1 chunks, per-read 20s timeout, 120s total budget and <=2 retries.

    Partial `.part` files are never promoted; on stall/timeout/short-read raises an
    error whose message contains 「网络代理下载超时/中断」 so update_state reports it.
    """
    info = stream_download(
        url,
        dest,
        headers={"User-Agent": UA, "Accept": "application/octet-stream"},
        progress_cb=progress_cb,
        chunk_size=65536,
        socket_timeout=float(timeout),
        total_timeout=float(total_timeout),
        retries=int(retries),
        min_bytes=1,
    )
    return Path(info["path"])


class NeroNetManager:
    def __init__(
        self,
        install_dir: os.PathLike | str = DEFAULT_NERONET_DIR,
        node_path: Optional[str] = None,
        webui_port: int = 15099,
        onebot_http_port: int = 13010,
        self_port: int = 18094,
        onebot_post_url: Optional[str] = None,
        github_api_url: str = "https://api.github.com/repos/RinkaSK/NeroNet/releases/latest",
    ):
        self.install_dir = Path(install_dir)
        self.data_dir = self.install_dir / "data"
        self.config_dir = self.data_dir / "config"
        self.node_path = node_path or default_node_path()
        self.webui_port = int(webui_port)
        self.onebot_http_port = int(onebot_http_port)
        self.onebot_ws_port = int(onebot_http_port) + 1
        self.onebot_post_url = onebot_post_url or f"http://127.0.0.1:{int(self_port)}/qq/onebot"
        self.github_api_url = github_api_url
        self.onebot_configured = False
        self._lock = threading.RLock()
        self._latest_cache: tuple[float, str, Dict[str, Any]] = (0.0, "", {})
        self._installed_ver_cache: tuple[float, str] = (0.0, "")
        self._update_state: Dict[str, Any] = {
            "state": "idle",
            "progress": 0,
            "message": "尚未安装或更新",
            "log_tail": [],
        }
        self._update_thread: Optional[threading.Thread] = None
        self._last_start: Dict[str, Any] = {"bot_pid": None, "admin_pid": None, "started_at": 0.0}
        self.last_start_args: List[str] = []

    # ------------------------------------------------------------- paths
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
        t = secrets.token_urlsafe(32)
        _private_write_text(self.local_token_file(), t)
        return t

    def _ensure_galaxy_token(self) -> str:
        t = self._read_token_file(self.galaxy_token_file())
        if t:
            return t
        t = secrets.token_urlsafe(32)
        _private_write_text(self.galaxy_token_file(), t)
        return t

    def _auth_tokens(self) -> List[str]:
        out = []
        for p in (self.galaxy_token_file(), self.local_token_file()):
            t = self._read_token_file(p)
            if t and t not in out:
                out.append(t)
        return out

    # -------------------------------------------------------------- probes
    def _http_json(self, url: str, method: str = "GET", body: Optional[Dict[str, Any]] = None, token: str = "", timeout: float = 1.5) -> Dict[str, Any]:
        data = json.dumps(body).encode("utf-8") if body is not None else None
        headers = {"Accept": "application/json"}
        if data is not None:
            headers["Content-Type"] = "application/json"
        if token:
            headers["Authorization"] = f"Bearer {token}"
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                raw = r.read(512 * 1024)
                parsed = json.loads(raw.decode("utf-8", errors="replace")) if raw else {}
                return {"_http": r.status, **(parsed if isinstance(parsed, dict) else {"data": parsed})}
        except urllib.error.HTTPError as e:
            try:
                raw = e.read(256 * 1024)
                parsed = json.loads(raw.decode("utf-8", errors="replace")) if raw else {}
                if isinstance(parsed, dict):
                    return {"_http": e.code, **parsed}
            except Exception:
                pass
            return {"_http": e.code}
        except Exception as e:
            return {"_http": 0, "_error": f"{type(e).__name__}"}

    def installed_version(self) -> str:
        now = time.time()
        if now - self._installed_ver_cache[0] < 600 and (self._installed_ver_cache[1] or not self.index_mjs.exists()):
            return self._installed_ver_cache[1]
        ver = ""
        for candidate in (self.data_dir / "deployment.json", self.install_dir / "deployment.json"):
            d = read_json(candidate, {})
            if isinstance(d, dict) and d.get("version"):
                ver = str(d["version"]).lstrip("v")
                break
        if not ver and self.index_mjs.exists():
            try:
                r = subprocess.run(
                    [self.node_path, "app/index.mjs", "version"],
                    cwd=str(self.install_dir),
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    text=True,
                    timeout=5,
                    check=False,
                    env={**os.environ, "NERONET_NODE": self.node_path},
                    creationflags=_NO_WINDOW,
                )
                out = (r.stdout or "").strip()
                m = re.search(r"(\d+\.\d+\.\d+)", out)
                if m:
                    ver = m.group(1)
            except Exception:
                pass
        self._installed_ver_cache = (now, ver)
        return ver

    def _github_release(self) -> Dict[str, Any]:
        now = time.time()
        if self._latest_cache[1] and now - self._latest_cache[0] < 600:
            return self._latest_cache[2]
        req = urllib.request.Request(self.github_api_url, headers={"User-Agent": UA, "Accept": "application/vnd.github+json"})
        with urllib.request.urlopen(req, timeout=15) as r:
            meta = json.loads(r.read(8 * 1024 * 1024).decode("utf-8", errors="replace"))
        tag = str(meta.get("tag_name") or "").lstrip("v")
        self._latest_cache = (now, tag, meta)
        return meta

    def latest_version(self) -> str:
        try:
            return str(self._github_release().get("tag_name") or "").lstrip("v")
        except Exception:
            return self._latest_cache[1] or ""

    def onebot_call(self, action: str, params: Optional[Dict[str, Any]] = None, timeout: float = 5.0) -> Dict[str, Any]:
        tokens = self._auth_tokens()
        if not tokens:
            return {"status": "failed", "retcode": 1403, "_error": "no_local_token"}
        url = f"http://127.0.0.1:{self.onebot_http_port}/{action}"
        last: Dict[str, Any] = {}
        for tok in tokens:
            last = self._http_json(url, method="POST", body=params or {}, token=tok, timeout=timeout)
            if last.get("_http") not in (401, 403):
                break
        last.pop("_http", None)
        return last

    def _onebot_http_probe(self) -> Dict[str, Any]:
        for tok in self._auth_tokens():
            st = self._http_json(f"http://127.0.0.1:{self.onebot_http_port}/get_status", method="POST", body={}, token=tok, timeout=0.8)
            if st.get("_http") == 200 or st.get("status") == "ok":
                online = bool((st.get("data") or {}).get("online")) if isinstance(st.get("data"), dict) else False
                info: Dict[str, Any] = {"reachable": True, "online": online}
                li = self._http_json(f"http://127.0.0.1:{self.onebot_http_port}/get_login_info", method="POST", body={}, token=tok, timeout=0.8)
                if isinstance(li.get("data"), dict) and li["data"].get("user_id"):
                    info["self_id"] = str(li["data"]["user_id"])
                return info
        return {"reachable": False, "online": False}

    def status(self) -> Dict[str, Any]:
        installed = self.index_mjs.exists()
        webui_url = f"http://127.0.0.1:{self.webui_port}/"
        webui = self._http_json(webui_url, timeout=0.5)
        webui_ok = webui.get("_http", 0) in range(200, 500)
        active_file = self.data_dir / "active-supervisor.json"
        bridge_running = bool(webui_ok or (active_file.exists() and time.time() - active_file.stat().st_mtime < 300))
        readiness = self._http_json("http://127.0.0.1:5100/", timeout=1.2)
        readiness.pop("_http", None)
        upd = dict(self._update_state)
        upd["log_tail"] = list(upd.get("log_tail") or [])[-8:]
        return {
            "installed": installed,
            "install_dir": str(self.install_dir),
            "installed_version": self.installed_version() if installed else "",
            "latest_version": self.latest_version(),
            "update_state": upd,
            "bridge_running": bridge_running,
            "webui_port": self.webui_port,
            "webui_url": webui_url if webui_ok else "",
            "webui_reachable": webui_ok,
            "readiness": readiness,
            "onebot_http": self._onebot_http_probe(),
            "onebot_configured": self.onebot_configured,
            "node_path": self.node_path,
            "node_is_node24_preferred": os.path.normcase(os.path.normpath(self.node_path)) == os.path.normcase(os.path.normpath(DEFAULT_NODE24)),
            "native_facts": {
                "bridge_headless": "NeroNet 桥（node app/index.mjs start）是无头后台 Node 进程，关闭窗口仍在后台运行。",
                "windows_qq_gui_required": "Windows 官方 QQ 本体必须是图形界面进程（不能真正无头）；原生 login-qr 只用 xdotool/import/zbarimg/sh，仅支持 Linux X11，不强做无头 QQ 以免触发风控。",
                "admin_pid_protection": "未确认接入时以 -AdminPid 排除现有 QQ 进程，避免误接入个人 QQ。",
                "recommendation": "建议使用 QQ 小号而非主号；未传 confirm_inject=True 绝不带 -BotPid 注入现有进程。",
            },
        }

    # ---------------------------------------------------------- install/update
    def _set_update(self, state: str, progress: int, message: str, log_line: str = "") -> None:
        self._update_state.update({"state": state, "progress": int(progress), "message": clip(message, 160), "updated_at": time.time()})
        if log_line:
            tail = list(self._update_state.get("log_tail") or [])
            # redact anything resembling a token
            safe = re.sub(r"(?i)(token|password)\s*[:=]\s*\S+", r"\1=***", log_line)
            tail.append(clip(safe, 160))
            self._update_state["log_tail"] = tail[-12:]

    def download_and_verify_assets(self, release: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        release = release or self._github_release()
        tag = str(release.get("tag_name") or "").lstrip("v")
        if not tag:
            raise RuntimeError("GitHub release 缺少 tag_name")
        assets = release.get("assets") or []
        zip_name = f"NeroNet-{tag}-win-x64.zip"
        zip_asset = next((a for a in assets if a.get("name") == zip_name), None)
        if zip_asset is None:
            # tolerate zip assets with slightly different casing or v-prefix
            zip_asset = next((a for a in assets if str(a.get("name", "")).lower().endswith("win-x64.zip")), None)
        sums_asset = next((a for a in assets if a.get("name") == "SHA256SUMS.txt"), None)
        mini_asset = next((a for a in assets if a.get("name") == "SHA256SUMS.txt.minisig"), None)
        if not zip_asset or not sums_asset:
            raise RuntimeError("release assets 缺少 win-x64.zip 或 SHA256SUMS.txt")
        dl_dir = self.install_dir / "downloads"
        dl_dir.mkdir(parents=True, exist_ok=True)
        zip_path = dl_dir / str(zip_asset["name"])
        sums_path = dl_dir / "SHA256SUMS.txt"
        mini_path = dl_dir / "SHA256SUMS.txt.minisig"
        total_mb = 0.0

        def cb(done: int, total: int) -> None:
            nonlocal total_mb
            total_mb = done / 1048576.0
            pct = min(55, int(5 + 50 * (done / total if total else 0.2)))
            self._set_update("downloading", pct, f"下载 {zip_asset['name']}：{total_mb:.1f} MB")

        self._set_update("downloading", 3, f"下载 SHA256SUMS.txt ({tag})")
        download_asset(sums_asset["browser_download_url"], sums_path)
        if mini_asset:
            try:
                download_asset(mini_asset["browser_download_url"], mini_path)
            except Exception:
                pass
        download_asset(zip_asset["browser_download_url"], zip_path, progress_cb=cb)
        self._set_update("downloading", 60, "核对 SHA256 完整性")
        digest = verify_sha256(zip_path, sums_path.read_text(encoding="utf-8", errors="replace"), expected_filename=str(zip_asset["name"]))
        return {"tag": tag, "zip_path": zip_path, "sha256": digest}

    def _extract_first_install(self, zip_path: Path) -> None:
        tmp_dir = Path(tempfile.mkdtemp(prefix="neronet_extract_"))
        try:
            with zipfile.ZipFile(zip_path) as zf:
                zf.extractall(tmp_dir)
            src_root: Optional[Path] = None
            if (tmp_dir / "app" / "index.mjs").is_file():
                src_root = tmp_dir
            else:
                for idx in sorted(tmp_dir.rglob("index.mjs"), key=lambda p: len(p.parts)):
                    if idx.parent.name == "app" and (idx.parent / "index.mjs").is_file():
                        src_root = idx.parent.parent
                        break
            if src_root is None:
                raise RuntimeError("zip 内未找到 app/index.mjs")
            self.install_dir.mkdir(parents=True, exist_ok=True)
            shutil.copytree(
                src_root,
                self.install_dir,
                dirs_exist_ok=True,
                ignore=shutil.ignore_patterns("data", "downloads"),
            )
        finally:
            shutil.rmtree(tmp_dir, ignore_errors=True)

    def _install_worker(self) -> None:
        try:
            release = self._github_release()
            self._set_update("downloading", 1, "获取 GitHub 最新版本信息")
            verified = self.download_and_verify_assets(release)
            zip_path: Path = verified["zip_path"]
            self._set_update("updating", 70, "解压/执行官方升级中")
            if not self.index_mjs.exists():
                self._extract_first_install(zip_path)
                self._set_update("done", 100, f"首次安装完成 NeroNet {verified['tag']}", f"installed {verified['tag']} sha256={verified['sha256'][:12]}")
            else:
                env = {**os.environ, "NERONET_NODE": self.node_path, "NERONET_WEBUI_PORT": str(self.webui_port), "NERONET_ONEBOT_HTTP_PORT": str(self.onebot_http_port)}
                r = subprocess.run(
                    [self.node_path, "app/index.mjs", "upgrade", str(zip_path)],
                    cwd=str(self.install_dir),
                    env=env,
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    text=True,
                    timeout=180,
                    check=False,
                    creationflags=_NO_WINDOW,
                )
                out = ((r.stdout or "") + "\n" + (r.stderr or "")).strip()
                for line in out.splitlines()[-5:]:
                    self._set_update("updating", 85, "官方 upgrade 输出", line)
                if r.returncode != 0:
                    raise RuntimeError(f"官方 upgrade 返回码 {r.returncode}（已自动回滚或保留原版本）")
                self._set_update("done", 100, f"已原地升级至 NeroNet {verified['tag']}（保留 data/）")
            self._installed_ver_cache = (0.0, "")
        except Exception as e:
            self._set_update("error", 100, f"安装/更新失败：{type(e).__name__}: {e}", clip(str(e), 160))

    def install_or_update(self, background: bool = True) -> Dict[str, Any]:
        with self._lock:
            if self._update_thread and self._update_thread.is_alive():
                return {"ok": True, "started": False, "update": dict(self._update_state)}
            self._update_state.update({"state": "downloading", "progress": 0, "message": "开始安装/更新 NeroNet", "log_tail": [], "started_at": time.time()})
            if not background:
                self._install_worker()
                return {"ok": self._update_state["state"] == "done", "started": True, "update": dict(self._update_state)}
            self._update_thread = threading.Thread(target=self._install_worker, name="neronet-install-update", daemon=True)
            self._update_thread.start()
            return {"ok": True, "started": True, "update": dict(self._update_state)}

    # --------------------------------------------------------------- bridge
    def _bridge_env(self) -> Dict[str, str]:
        return {
            **os.environ,
            "NERONET_NODE": self.node_path,
            "NERONET_WEBUI_PORT": str(self.webui_port),
            "NERONET_ONEBOT_HTTP_PORT": str(self.onebot_http_port),
            "NERONET_ONEBOT_WS_PORT": str(self.onebot_ws_port),
        }

    def _write_webui_config(self) -> None:
        cfg = read_json(self.config_dir / "runtime.json", {})
        if not isinstance(cfg, dict):
            cfg = {}
        cfg["webuiPort"] = self.webui_port
        _private_json(self.config_dir / "runtime.json", cfg)

    def _spawn(self, args: List[str], env: Dict[str, str]) -> Any:
        self.data_dir.mkdir(parents=True, exist_ok=True)
        log_path = self.data_dir / "galaxy-bridge.log"
        logf = open(log_path, "ab", buffering=0)
        creationflags = 0
        if sys.platform.startswith("win"):
            creationflags = getattr(subprocess, "DETACHED_PROCESS", 0x8) | getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0x200)
        try:
            proc = subprocess.Popen(
                args,
                cwd=str(self.install_dir),
                env=env,
                stdin=subprocess.DEVNULL,
                stdout=logf,
                stderr=subprocess.STDOUT,
                creationflags=creationflags,
            )
        finally:
            logf.close()
        return proc

    def start_bridge(
        self,
        bot_pid: Optional[int] = None,
        admin_pid: Optional[int] = None,
        confirm_inject: bool = False,
        _skip_configure: bool = False,
    ) -> Dict[str, Any]:
        if bot_pid is not None and confirm_inject is not True:
            return {
                "ok": False,
                "code": "inject_confirm_required",
                "error": "安全门控：指定 bot_pid 接入现有 QQ 必须显式传 confirm_inject=True；否则进入排除现有 QQ 的待机模式",
            }
        if not self.index_mjs.exists():
            return {"ok": False, "code": "neronet_not_installed", "error": f"未安装 NeroNet（缺少 {self.index_mjs}）"}
        self._write_webui_config()
        args = [self.node_path, "app/index.mjs", "start"]
        chosen_admin: Optional[int] = int(admin_pid) if admin_pid else None
        mode = "confirmed_bot_pid" if bot_pid is not None else "standby"
        if bot_pid is not None:
            args += ["-BotPid", str(int(bot_pid))]
            if chosen_admin is not None:
                args += ["-AdminPid", str(chosen_admin)]
        else:
            # Standby safety: exclude an existing QQ so personal QQ is never injected.
            if chosen_admin is None:
                pids = win_qr.qq_pids()
                chosen_admin = max(pids) if pids else None
            if chosen_admin is not None:
                args += ["-AdminPid", str(chosen_admin)]
                mode = "standby_admin_excluded"
        self.last_start_args = list(args)
        self._last_start = {"bot_pid": int(bot_pid) if bot_pid is not None else None, "admin_pid": chosen_admin, "started_at": time.time()}
        proc = self._spawn(args, self._bridge_env())
        configure_result: Dict[str, Any] = {}
        if not _skip_configure:
            try:
                configure_result = self.configure_onebot(best_effort=True, restart=False)
            except Exception as e:
                configure_result = {"ok": False, "error": f"{type(e).__name__}"}
        return {
            "ok": True,
            "mode": mode,
            "pid": getattr(proc, "pid", None),
            "bridge_pid": getattr(proc, "pid", None),
            "admin_pid": chosen_admin,
            "bot_pid_injected": int(bot_pid) if bot_pid is not None else None,
            "args": args,
            "message": "桥已在后台启动（安全待机/未注入个人 QQ）" if bot_pid is None else "已按确认参数启动桥",
            "onebot": configure_result,
            "native_note": "Windows 官方 QQ 仍需图形窗口扫码登录；桥本身为无头后台 Node 进程",
        }

    def stop_bridge(self) -> Dict[str, Any]:
        if not self.index_mjs.exists():
            return {"ok": False, "code": "neronet_not_installed", "error": "NeroNet 未安装"}
        try:
            r = subprocess.run(
                [self.node_path, "app/index.mjs", "stop"],
                cwd=str(self.install_dir),
                env=self._bridge_env(),
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
                creationflags=_NO_WINDOW,
            )
            return {"ok": r.returncode == 0, "returncode": r.returncode, "message": "已请求 NeroNet 停止桥（不杀任何 QQ 进程）", "note": (r.stderr or "")[-200:] if r.returncode else ""}
        except subprocess.TimeoutExpired:
            return {"ok": True, "timeout": True, "message": "stop 命令超时返回；未强杀 QQ 或桥进程"}
        except Exception as e:
            return {"ok": False, "error": f"{type(e).__name__}: {e}"}

    def configure_onebot(self, best_effort: bool = True, restart: Optional[bool] = None) -> Dict[str, Any]:
        binding = read_json(self.data_dir / "account-binding.json", {})
        uin = str(binding.get("uin") or "").strip() if isinstance(binding, dict) else ""
        if not uin:
            self.onebot_configured = False
            return {
                "ok": False,
                "code": "account_not_bound",
                "onebot_configured": False,
                "message": "QQ 登录绑定账号后会自动生成 OneBot 配置；可先启动桥待机",
            }
        local_token = self._ensure_local_token()
        galaxy_token = self._ensure_galaxy_token()
        cfg_path = self.config_dir / f"onebot_{uin}.json"
        cfg = read_json(cfg_path, {})
        if not isinstance(cfg, dict) or not isinstance(cfg.get("networks"), dict):
            cfg = {
                "networks": {"httpServers": [], "wsServers": [], "httpClients": [], "wsClients": []},
                "statusCommand": {},
                "messageFormat": "array",
            }
        networks = cfg["networks"]
        http_servers = networks.get("httpServers")
        if not isinstance(http_servers, list):
            http_servers = []
        # Use a single loopback HTTP server entry (http-default) so NERONET_ONEBOT_HTTP_PORT
        # and the explicit config agree and never double-bind the same port.
        filtered_servers = [s for s in http_servers if isinstance(s, dict) and s.get("name") not in ("galaxy-http", "http-default")]
        default_srv = next((s for s in http_servers if isinstance(s, dict) and s.get("name") in ("http-default", "galaxy-http")), {})
        default_srv = dict(default_srv)
        default_srv.update({
            "name": "http-default",
            "host": "127.0.0.1",
            "port": self.onebot_http_port,
            "enableWebSocket": False,
            "enabled": True,
            "accessToken": galaxy_token,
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
                # do not set accessToken on httpClient -> unsigned POST to loopback sidecar
                c.pop("accessToken", None)
                http_clients[i] = {**c, **client_entry}
                found_client = True
        if not found_client:
            http_clients.append(client_entry)
        networks["httpClients"] = http_clients
        cfg.setdefault("messageFormat", "array")
        cfg.setdefault("statusCommand", {})
        _private_json(cfg_path, cfg)
        self._ensure_local_token() if local_token else None
        self.onebot_configured = True

        should_restart = bool(restart) if restart is not None else self._is_bridge_recently_running()
        restart_info: Dict[str, Any] = {"attempted": False}
        if should_restart:
            self.stop_bridge()
            ls = self._last_start
            sr = self.start_bridge(
                bot_pid=ls.get("bot_pid"),
                admin_pid=ls.get("admin_pid"),
                confirm_inject=bool(ls.get("bot_pid")) is True,
                _skip_configure=True,
            )
            restart_info = {"attempted": True, "ok": sr.get("ok"), "mode": sr.get("mode")}
        return {
            "ok": True,
            "onebot_configured": True,
            "uin_present": True,
            "http_port": self.onebot_http_port,
            "post_url": self.onebot_post_url,
            "config_file": str(cfg_path),
            "restart": restart_info,
            "message": "OneBot HTTP 与事件 POST 节点已配置（令牌已写入私有文件，不在此返回）",
        }

    def _is_bridge_recently_running(self) -> bool:
        r = self._http_json(f"http://127.0.0.1:{self.webui_port}/", timeout=0.4)
        return r.get("_http", 0) in range(200, 500)
