"""Bridge business service + local HTTP API (127.0.0.1 only)."""
from __future__ import annotations

import hmac
import json
import os
import re
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from . import __version__, win_qr
from .compat import BridgeError, clip, post_raw, read_json, redact_text
from .config import admin_key, ensure_home_dirs, is_loopback_host, onebot_post_token
from .isolated import IsolatedQQManager, IsolatedSupervisor
from .neronet_manager import NeroNetManager
from .qq_manager import QQManager

SERVICE = "galaxy-qq-bridge"
MAX_BODY = 4 * 1024 * 1024
LOOPBACK_NAMES = {"127.0.0.1", "localhost", "::1"}


def _json_safe(obj: Any) -> Any:
    try:
        json.dumps(obj)
        return obj
    except Exception:
        return str(obj)


def _is_loopback_url(url: str) -> bool:
    try:
        u = urllib.parse.urlsplit(str(url or ""))
    except Exception:
        return False
    if u.scheme not in ("http", "https"):
        return False
    host = (u.hostname or "").lower()
    return host in LOOPBACK_NAMES


def _norm_headers(headers: Optional[Dict[str, Any]]) -> Dict[str, str]:
    return {str(k).lower(): str(v) for k, v in (headers or {}).items()}


def _bearer_token(headers: Dict[str, str]) -> str:
    auth = headers.get("authorization", "")
    if auth.lower().startswith("bearer "):
        return auth[7:].strip()
    return headers.get("x-onebot-token", "").strip()


_DROP_FORWARD_HEADERS = {
    "host", "content-length", "connection", "keep-alive", "transfer-encoding", "upgrade",
    "accept-encoding", "authorization", "x-qq-bridge-admin", "x-onebot-token", "cookie", "proxy-authorization",
}


def forward_headers(headers: Optional[Dict[str, Any]]) -> Dict[str, str]:
    """Forward original event headers, dropping bridge-local auth and hop-by-hop headers."""
    out: Dict[str, str] = {}
    for k, v in (headers or {}).items():
        lk = str(k).lower()
        if lk in _DROP_FORWARD_HEADERS:
            continue
        out[str(k)] = str(v)
    if not any(k.lower() == "content-type" for k in out):
        out["Content-Type"] = "application/json"
    return out


class BridgeService:
    def __init__(
        self,
        home: os.PathLike | str,
        config: Dict[str, Any],
        *,
        qq_manager: Optional[Any] = None,
        neronet_manager: Optional[Any] = None,
        win_qr_module: Optional[Any] = None,
        isolated_manager: Optional[Any] = None,
        isolated_neronet_manager: Optional[Any] = None,
        isolated_supervisor: Optional[Any] = None,
    ):
        self.home = Path(home)
        self.config = config
        ensure_home_dirs(self.home)
        self.win_qr = win_qr_module or win_qr
        self.qq = qq_manager or QQManager(self.home, config)
        self.neronet = neronet_manager or NeroNetManager(self.home, config)
        # Dedicated isolated QQ: own copy + profile; auto bridge uses a separate
        # NeroNet data dir + deployment profile pinned to the dedicated QQ exe.
        neronet_install = getattr(self.neronet, "install_dir", None) or (self.home / "neronet")
        self.isolated = isolated_manager or IsolatedQQManager(
            self.home, config, win_qr_module=self.win_qr, neronet_install_dir=neronet_install)
        if isolated_neronet_manager is not None:
            self.isolated_neronet = isolated_neronet_manager
        else:
            self.isolated_neronet = NeroNetManager(
                self.home, config, install_dir=neronet_install,
                data_dir=self.isolated.neronet_data_dir,
                deployment_profile=self.isolated.deployment_profile_path,
                state_dir=self.isolated.neronet_state_dir)
        try:
            self.isolated.neronet = self.isolated_neronet
        except Exception:
            pass
        self.isolated_supervisor = isolated_supervisor or IsolatedSupervisor(
            self.isolated, self.isolated_neronet, config)
        self.admin_key = admin_key(config)
        self.post_token = onebot_post_token(config)
        self.log_path = self.home / "logs" / "bridge.log"
        self._log_lock = threading.Lock()

    # ------------------------------------------------------------------ helpers
    def log_event(self, event: str, fields: Optional[Dict[str, Any]] = None) -> None:
        """Append a minimal redacted audit line; never logs bodies, headers, tokens or QR."""
        try:
            rec = {"ts": time.time(), "event": str(event)[:60]}
            for k, v in (fields or {}).items():
                if re.search(r"(?i)(token|key|secret|password|cookie|qr|image|data_url|signature)", str(k)):
                    continue
                if isinstance(v, (int, float, bool)) or v is None:
                    rec[str(k)] = v
                else:
                    rec[str(k)] = clip(redact_text(str(v), 160), 160)
            line = json.dumps(rec, ensure_ascii=False)
            with self._log_lock:
                self.log_path.parent.mkdir(parents=True, exist_ok=True)
                with self.log_path.open("a", encoding="utf-8") as f:
                    f.write(line + "\n")
                try:
                    os.chmod(self.log_path, 0o600)
                except OSError:
                    pass
        except Exception:
            pass

    def admin_ok(self, headers: Optional[Dict[str, Any]]) -> bool:
        if not self.admin_key:
            return True
        h = _norm_headers(headers)
        got = h.get("x-qq-bridge-admin", "")
        try:
            return bool(got) and hmac.compare_digest(got, self.admin_key)
        except Exception:
            return False

    def _post_token_ok(self, headers: Optional[Dict[str, Any]]) -> bool:
        if not self.post_token:
            return True
        got = _bearer_token(_norm_headers(headers))
        if not got:
            return False
        try:
            return hmac.compare_digest(got, self.post_token)
        except Exception:
            return False

    # ------------------------------------------------------------------ basics
    def health(self) -> Dict[str, Any]:
        return {"ok": True, "service": SERVICE, "version": __version__, "time": time.time()}

    def isolated_summary(self) -> Dict[str, Any]:
        try:
            iso = self.isolated.status()
        except Exception as e:
            iso = {"enabled": False, "prepared": False, "preparing": False, "running": False,
                   "logged_in": False, "account_uin": "", "auto_bridge": False,
                   "last_error": f"{type(e).__name__}: {clip(str(e), 120)}"}
        try:
            bridge = self.isolated_supervisor.summary()
        except Exception:
            bridge = {"state": "stopped", "ready": False, "uin": "", "error": ""}
        return {
            "enabled": bool(iso.get("enabled", False)),
            "prepared": bool(iso.get("prepared", False)),
            "preparing": bool(iso.get("preparing", False)),
            "running": bool(iso.get("running", False)),
            "logged_in": bool(iso.get("logged_in", False)),
            "account_uin": str(iso.get("account_uin") or ""),
            "auto_bridge": bool(iso.get("auto_bridge", False)),
            "bridge": bridge,
        }

    def _active_neronet(self) -> Any:
        """NeroNet instance currently serving OneBot: isolated auto bridge when active.

        The legacy manager keeps its own <neronet>/data; the isolated bridge uses
        isolated/neronet-data. Once the dedicated QQ is bound/ready, all OneBot
        status/calls/config must target that instance (phone outbox sends too).
        """
        try:
            if getattr(self.isolated, "enabled", False):
                sup = self.isolated_supervisor.summary()
                owned = self.isolated_neronet.owned_summary()
                binding = self.isolated_neronet.data_dir / "account-binding.json"
                if sup.get("ready") or any(x.get("alive") for x in owned) or binding.exists():
                    return self.isolated_neronet
        except Exception:
            pass
        return self.neronet

    def status(self) -> Dict[str, Any]:
        qq = self.qq.status()
        ner = self._active_neronet().status()
        return {
            "ok": True,
            "service": SERVICE,
            "version": __version__,
            "qq": qq,
            "neronet": ner,
            "running": {"qq": bool(qq.get("running")), "bridge": bool(ner.get("bridge_running"))},
            "onebot": {
                "configured": bool(ner.get("onebot_configured")),
                "http_port": ner.get("onebot_http_port"),
                "ws_port": ner.get("onebot_ws_port"),
                "probe": ner.get("onebot_http"),
            },
            "forward": {"ingest_url": self.config.get("ingest_url", ""), "hub_url": self.config.get("hub_url", "")},
            "isolated": self.isolated_summary(),
            "admin_key_required": bool(self.admin_key),
            "post_token_required": bool(self.post_token),
        }

    def compat_status(self) -> Dict[str, Any]:
        """Flat status for Phone Runtime /qq/status delegation (no tokens, no QR)."""
        nst = self._active_neronet().status()
        qst = self.qq.status()
        merged = dict(nst)
        merged["ok"] = True
        merged["service"] = SERVICE
        merged["version"] = __version__
        merged["bridge"] = {
            "url": f"http://127.0.0.1:{int(self.config.get('port', 18095))}",
            "version": __version__,
            "mode": "standalone",
            "qq": qst,
            "running": {"qq": bool(qst.get("running")), "bridge": bool(nst.get("bridge_running"))},
            "forward": {"ingest_url": self.config.get("ingest_url", ""), "hub_url": self.config.get("hub_url", "")},
        }
        merged["isolated"] = self.isolated_summary()
        return merged

    # ------------------------------------------------------------------ ensure
    def ensure(self, body: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        body = body or {}
        download_only = bool(body.get("download_only", False))
        no_install = bool(body.get("no_install", False))
        force = bool(body.get("force", False))
        force_install = body.get("force_install") is True
        qq_only = bool(body.get("qq_only", False))
        neronet_only = bool(body.get("neronet_only", False))
        arch = body.get("arch") if isinstance(body.get("arch"), str) else None
        if qq_only and neronet_only:
            return {"ok": False, "code": "invalid_request", "error": "qq_only 与 neronet_only 不能同时为 true"}
        qq_res: Optional[Dict[str, Any]] = None
        ner_res: Optional[Dict[str, Any]] = None
        if not neronet_only:
            qq_res = self.qq.ensure_qq(force=force, download_only=download_only, no_install=no_install,
                                      force_install=force_install, arch=arch)
        if not qq_only:
            ner_res = self.neronet.ensure_neronet(download_only=bool(download_only or no_install))
        parts = [r for r in (qq_res, ner_res) if r is not None]
        out: Dict[str, Any] = {"ok": all(bool(r.get("ok")) for r in parts), "qq": qq_res, "neronet": ner_res}
        first_fail = next((r for r in (qq_res, ner_res) if r is not None and not r.get("ok")), None)
        if first_fail is not None:
            out["code"] = str(first_fail.get("code") or "ensure_failed")
            out["error"] = str(first_fail.get("error") or "ensure 失败")
        if qq_res is not None:
            out["pending_install"] = bool(qq_res.get("pending_install"))
            if qq_res.get("pending_install"):
                out["reason"] = qq_res.get("reason", "")
                out["hint"] = qq_res.get("hint", "")
            for k in ("latest_version", "selected_version", "download_source", "official_download_unavailable"):
                if k in qq_res:
                    out[k] = qq_res[k]
            if qq_res.get("warning"):
                out["warning"] = qq_res.get("warning")
        self.log_event("ensure", {
            "ok": out["ok"], "code": out.get("code", ""), "qq_ok": None if qq_res is None else bool(qq_res.get("ok")),
            "qq_action": (qq_res or {}).get("action", ""), "qq_code": (qq_res or {}).get("code", ""),
            "pending_install": out.get("pending_install", False),
            "neronet_ok": None if ner_res is None else bool(ner_res.get("ok")),
            "neronet_action": (ner_res or {}).get("action", ""), "neronet_code": (ner_res or {}).get("code", ""),
        })
        return out

    def qq_download(self, body: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        body = body or {}
        force = bool(body.get("force", False))
        arch = body.get("arch") if isinstance(body.get("arch"), str) else None
        res = self.qq.download_qq(force=force, arch=arch)
        self.log_event("qq_download", {"ok": res.get("ok"), "code": res.get("code", ""), "version": res.get("version", ""),
                                       "arch": res.get("arch", ""), "source": res.get("source", ""), "reused": res.get("reused", False),
                                       "official_download_unavailable": res.get("official_download_unavailable", False)})
        return res

    def qq_installers(self) -> Dict[str, Any]:
        """List cached QQ installer packages (read-only; never downloads/installs)."""
        lister = getattr(self.qq, "list_installers", None)
        if callable(lister):
            res = lister()
        else:
            # Minimal fallback for stub/legacy managers: report status with an empty list.
            st = self.qq.status() if hasattr(self.qq, "status") else {}
            if not isinstance(st, dict):
                st = {}
            res = {
                "ok": True,
                "downloads_dir": str(getattr(self.qq, "downloads_dir", "")),
                "running": bool(st.get("running")),
                "qq_pids": list(st.get("qq_pids") or []),
                "current_installer_id": "",
                "installed_version": str(st.get("installed_version") or ""),
                "latest_version": str(st.get("latest_version") or ""),
                "installers": [],
            }
        if not isinstance(res, dict):
            res = {"ok": False, "code": "internal_error", "error": "installer list 响应格式异常"}
        # Keep the public response shape complete on a fresh bridge: if no latest version
        # is known yet (no /status cache, no download state), warm it once via pcConfig.
        # After a failed fetch `_latest_error` is set and this is not retried per poll.
        if (
            res.get("ok")
            and not str(res.get("latest_version") or "").strip()
            and not getattr(self.qq, "_latest_error", "")
            and callable(getattr(self.qq, "latest", None))
        ):
            try:
                latest = self.qq.latest(force=False)
            except Exception:
                latest = None
            if isinstance(latest, dict) and latest.get("ok") and latest.get("version"):
                res = {**res, "latest_version": str(latest.get("version"))}
        self.log_event("qq_installers", {"ok": res.get("ok"), "count": len(res.get("installers") or []),
                                         "current": res.get("current_installer_id", "")})
        return res

    def qq_install(self, body: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        body = body or {}
        force = bool(body.get("force", False))
        force_install = body.get("force_install") is True
        arch = body.get("arch") if isinstance(body.get("arch"), str) else None
        update = body.get("update") is True
        # `installer_id` / `path` select one cached installer in downloads_dir. An explicit
        # null/absent key keeps the legacy "download-if-needed then install latest/ready" path.
        selected = ("installer_id" in body and body.get("installer_id") is not None) or (
            "path" in body and body.get("path") is not None
        )
        if selected:
            res = self.qq.install_qq(
                installer_id=body.get("installer_id"), path=body.get("path"),
                force=force, force_install=force_install, arch=arch, update=update,
            )
        else:
            res = self.qq.ensure_qq(force=force, force_install=force_install, arch=arch)
        self.log_event("qq_install", {"ok": res.get("ok"), "code": res.get("code", ""), "action": res.get("action", ""),
                                      "pending_install": res.get("pending_install", False), "reason": res.get("reason", ""),
                                      "force_install_while_running": res.get("force_install_while_running", False),
                                      "installer_id": res.get("installer_id", ""), "used_cached": bool(res.get("used_cached")),
                                      "update": update})
        return res

    def qr(self, hwnd: Optional[int] = None) -> Dict[str, Any]:
        try:
            res = self.win_qr.get_qq_qr(hwnd=hwnd)
        except TypeError:
            res = self.win_qr.get_qq_qr(hwnd)
        except Exception as e:
            res = {"ok": False, "code": "qq_window_not_found", "error": f"{type(e).__name__}: {clip(str(e), 120)}"}
        if not isinstance(res, dict):
            res = {"ok": False, "code": "qq_window_not_found", "error": "QR 返回格式异常"}
        if not res.get("ok"):
            res["ok"] = False
            code = str(res.get("code") or "")
            if not code or code in ("no_login_window", "no_window"):
                res["code"] = "qq_window_not_found"
        # Dedicated isolated QQ owns login capture: legacy candidate-window lists
        # (which include the 960x640 dedicated main window or personal QQ windows)
        # are suppressed; when the dedicated instance is running, only its own
        # login window is ever captured.
        try:
            if getattr(self.isolated, "enabled", False):
                if hwnd is None and self.isolated.iso_processes():
                    iso_res = self.isolated_qr()
                    iso_res["via"] = "isolated_only"
                    return iso_res
                res.pop("candidate_windows", None)
                res.pop("likely_logged_in", None)
                if not res.get("ok"):
                    res["message"] = "专属 QQ 登录窗口未就绪：请点「一键接入」启动专属 QQ，弹出的专属二维码会自动显示"
        except Exception:
            pass
        self.log_event("qr", {"ok": bool(res.get("ok")), "code": res.get("code", ""), "hwnd": res.get("hwnd"), "width": res.get("width"), "height": res.get("height")})
        return res

    def open_qq(self) -> Dict[str, Any]:
        try:
            res = self.win_qr.open_official_qq()
        except Exception as e:
            res = {"ok": False, "code": "launch_failed", "error": f"{type(e).__name__}: {clip(str(e), 120)}"}
        if not isinstance(res, dict):
            res = {"ok": False, "code": "launch_failed", "error": "返回格式异常"}
        self.log_event("open_qq", {"ok": bool(res.get("ok")), "code": res.get("code", "")})
        return res

    def _opt_pid(self, value: Any) -> Tuple[Optional[int], bool]:
        if value is None:
            return None, True
        if isinstance(value, bool) or not isinstance(value, int):
            return None, False
        if value <= 0:
            return None, False
        return int(value), True

    def start(self, body: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        body = body or {}
        bot_pid, ok_b = self._opt_pid(body.get("bot_pid"))
        raw_admin = body.get("admin_pid")
        # `serve --admin-pid` is the standby exclusion default; confirmed -BotPid
        # mode only gets -AdminPid when explicitly supplied in the request.
        if raw_admin is None and body.get("bot_pid") is None and self.config.get("default_admin_pid") is not None:
            raw_admin = self.config.get("default_admin_pid")
        admin_pid, ok_a = self._opt_pid(raw_admin)
        if not ok_b or not ok_a:
            return {"ok": False, "code": "invalid_pid", "error": "bot_pid / admin_pid 必须是正整数或 null"}
        confirm = body.get("confirm_inject") is True
        res = self.neronet.start_bridge(bot_pid=bot_pid, admin_pid=admin_pid, confirm_inject=confirm)
        self.log_event("qq_start", {"ok": bool(res.get("ok")), "code": res.get("code", ""), "mode": res.get("mode", ""),
                                    "bot_pid_injected": res.get("bot_pid_injected"), "admin_pid": res.get("admin_pid"),
                                    "confirm_inject": confirm})
        return res

    def stop(self, body: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        res = self.neronet.stop_bridge()
        self.log_event("qq_stop", {"ok": bool(res.get("ok")), "stopped_count": len(res.get("stopped") or []), "failed_count": len(res.get("failed") or [])})
        return res

    def configure(self, body: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        body = body or {}
        restart = body.get("restart")
        if restart is not None and not isinstance(restart, bool):
            return {"ok": False, "code": "invalid_request", "error": "restart 必须是布尔值或省略"}
        best_effort = bool(body.get("best_effort", True))
        res = self._active_neronet().configure_onebot(best_effort=best_effort, restart=restart)
        self.log_event("qq_configure", {"ok": bool(res.get("ok")), "code": res.get("code", ""), "onebot_configured": bool(res.get("onebot_configured"))})
        return res

    def neronet_install(self, body: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        body = body or {}
        background = bool(body.get("background", False))
        download_only = bool(body.get("download_only", False))
        if background:
            res = self.neronet.install_or_update(background=True, download_only=download_only)
            self.log_event("neronet_install", {"ok": bool(res.get("ok")), "started": bool(res.get("started")), "background": True})
            return res
        res = self.neronet.ensure_neronet(download_only=download_only)
        self.log_event("neronet_install", {"ok": bool(res.get("ok")), "code": res.get("code", ""), "action": res.get("action", ""), "background": False})
        return res

    # ------------------------------------------------------------------ isolated dedicated QQ
    def start_background(self) -> None:
        """Start the auto-bridge supervisor (called by serve; no-op if already running)."""
        try:
            self.isolated_supervisor.start()
        except Exception:
            pass

    def isolated_status(self) -> Dict[str, Any]:
        iso = self.isolated.status()
        bridge = self.isolated_supervisor.summary()
        return {"ok": True, "isolated": iso, "bridge": bridge}

    def isolated_qr(self) -> Dict[str, Any]:
        res = self.isolated.qr()
        self.log_event("isolated_qr", {"ok": bool(res.get("ok")), "code": res.get("code", ""),
                                        "hwnd": res.get("hwnd"), "width": res.get("width"), "height": res.get("height"),
                                        "logged_in": bool(res.get("logged_in"))})
        return res

    def isolated_prepare(self, body: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        body = body or {}
        source = body.get("source") if isinstance(body.get("source"), str) else None
        res = self.isolated.prepare(force=body.get("force") is True, source=source)
        self.log_event("isolated_prepare", {"ok": bool(res.get("ok")), "code": res.get("code", ""),
                                            "started": bool(res.get("started")), "force": body.get("force") is True})
        return res

    def isolated_launch(self, body: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        body = body or {}
        source = body.get("source") if isinstance(body.get("source"), str) else None
        res = self.isolated.launch(source=source)
        self.log_event("isolated_launch", {"ok": bool(res.get("ok")), "code": res.get("code", ""),
                                           "launched": bool(res.get("launched")), "preparing": bool(res.get("preparing")),
                                           "pids": len(res.get("pids") or []) if isinstance(res.get("pids"), list) else 0})
        return res

    def isolated_stop(self, body: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        qq_res = self.isolated.stop_qq()
        try:
            bridge_res = self.isolated_neronet.stop_bridge()
        except Exception as e:
            bridge_res = {"ok": False, "stopped": [], "error": f"{type(e).__name__}: {clip(str(e), 120)}"}
        bridge = self.isolated_supervisor.summary()
        self.log_event("isolated_stop", {"ok": bool(qq_res.get("ok")), "stopped_pids": len(qq_res.get("stopped") or []),
                                         "bridge_stopped": len(bridge_res.get("stopped") or [])})
        return {
            "ok": bool(qq_res.get("ok")), "stopped_pids": qq_res.get("stopped", []),
            "failed_pids": qq_res.get("failed", []), "remaining_pids": qq_res.get("remaining", []),
            "bridge_stopped": bridge_res.get("stopped", []), "bridge_failed": bridge_res.get("failed", []),
            "personal_untouched": True, "personal_count": qq_res.get("personal_count"),
            "bridge": bridge,
            "message": "已停止专属 QQ 与本桥自有 NeroNet；主 QQ 未被触碰" if (qq_res.get("stopped") or bridge_res.get("stopped")) else "专属 QQ 未运行；主 QQ 未被触碰",
        }

    def isolated_update(self, body: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        body = body or {}
        source = body.get("source") if isinstance(body.get("source"), str) else None
        relaunch = body.get("relaunch") if isinstance(body.get("relaunch"), bool) else None
        res = self.isolated.update(force=body.get("force") is True, source=source, relaunch=relaunch)
        self.log_event("isolated_update", {"ok": bool(res.get("ok")), "code": res.get("code", ""),
                                           "started": bool(res.get("started")), "up_to_date": bool(res.get("up_to_date")),
                                           "relaunch": bool(res.get("relaunch"))})
        return res

    def isolated_connect(self, body: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        """One-click auto access: dedicated QQ + auto account binding + NeroNet + OneBot.

        - not running: launch dedicated copy (auto-prepare if needed) and show login page;
          also pre-install NeroNet in background while the user scans the QR code.
        - running, not logged in: ack folder dialog, keep dedicated QR page; pre-install NeroNet.
        - logged in: ensure account binding + OneBot config + NeroNet bridge are live;
          non-destructively retry/tick first and verify OneBot probe before reporting ready.
        Never touches personal QQ; never uses a candidate window picker.
        """
        body = body or {}
        source = body.get("source") if isinstance(body.get("source"), str) else None

        def _preinstall() -> Dict[str, Any]:
            fn = getattr(self.isolated_supervisor, "ensure_neronet_component", None)
            if callable(fn):
                try:
                    return fn() or {}
                except Exception as e:  # noqa: BLE001
                    return {"ok": False, "error": f"{type(e).__name__}: {clip(str(e), 120)}"}
            return {}

        iso = self.isolated.status()
        action = ""
        detail: Dict[str, Any] = {}
        ok = True
        extra_code = ""
        extra_error = ""
        if not iso.get("running"):
            detail = self.isolated.launch(source=source)
            if not detail.get("ok"):
                action = "launch_failed"
                self.log_event("isolated_connect", {"ok": False, "action": action, "code": detail.get("code", "")})
                return {"ok": False, "action": action, "code": detail.get("code", ""), "error": detail.get("error", ""),
                        "message": detail.get("error") or "启动专属 QQ 失败", "launch": detail,
                        "isolated": iso, "bridge": self.isolated_supervisor.summary()}
            comp = _preinstall()
            iso = self.isolated.status()
            if detail.get("preparing") or iso.get("preparing"):
                action = "preparing"
            elif iso.get("logged_in"):
                action = "bridging"
            elif iso.get("login_window") or detail.get("launched") or detail.get("already_running"):
                action = "awaiting_login"
            else:
                action = "launching"
            detail["neronet_component"] = comp
        elif not iso.get("logged_in"):
            try:
                self.isolated.ack_personal_folder_dialog()
            except Exception:
                pass
            comp = _preinstall()
            iso = self.isolated.status()
            detail = {"neronet_component": comp}
            action = "awaiting_login" if not iso.get("logged_in") else "bridging"
        else:
            action = "bridging"

        if action == "bridging" and iso.get("logged_in"):
            uin = str(iso.get("account_uin") or "")
            if hasattr(self.isolated_supervisor, "retry_now"):
                bridge_now = self.isolated_supervisor.retry_now()
            else:
                bridge_now = self.isolated_supervisor.tick()
            if not isinstance(bridge_now, dict) or "state" not in bridge_now:
                bridge_now = self.isolated_supervisor.summary()
            if bridge_now.get("state") == "error" and str(bridge_now.get("code") or "") in ("account_mismatch", "node_missing"):
                ok = False
                action = "bridge_error"
                extra_code = str(bridge_now.get("code") or "bridge_error")
                extra_error = str(bridge_now.get("message") or bridge_now.get("error") or "自动桥接异常")
            elif bridge_now.get("ready"):
                probe: Dict[str, Any] = {}
                try:
                    probe = self.isolated_neronet.onebot_probe() or {}
                except Exception:
                    probe = {}
                self_id = str(probe.get("self_id") or "")
                onebot_ok = bool(probe.get("online") or (probe.get("reachable") and self_id)) and (not self_id or not uin or self_id == uin)
                if onebot_ok:
                    action = "ready"
                    detail = {"bridge": bridge_now, "onebot": {"online": bool(probe.get("online")),
                                                                     "authenticated": bool(probe.get("authenticated")),
                                                                     "self_id": self_id}}
                else:
                    action = "bridging"
                    detail = {"bridge": bridge_now}
            else:
                action = "bridging"
                detail = {"bridge": bridge_now}
        iso = self.isolated.status()
        bridge = self.isolated_supervisor.summary()
        msg = {
            "preparing": "正在准备专属 QQ（复制安装），完成后自动弹出专属登录页；NeroNet 同步自动准备",
            "launching": "专属 QQ 已启动，请在弹出的专属登录页扫码；登录后自动绑定并接入 OneBot + NeroNet",
            "awaiting_login": "专属 QQ 登录页已打开，请扫码登录；登录后自动绑定账号并接入 OneBot + NeroNet",
            "bridging": "专属 QQ 已登录，正在自动绑定账号并接入 OneBot + NeroNet…",
            "ready": "专属 QQ 已自动绑定，OneBot + NeroNet 已就绪",
            "bridge_error": extra_error or "自动桥接异常",
            "launch_failed": "启动专属 QQ 失败",
        }.get(action, "")
        self.log_event("isolated_connect", {"ok": ok, "action": action, "logged_in": bool(iso.get("logged_in")),
                                            "uin": iso.get("account_uin", ""), "bridge_state": bridge.get("state", "")})
        return {"ok": ok, "action": action, "code": extra_code, "error": extra_error, "message": msg,
                "login_window": iso.get("login_window"), "logged_in": bool(iso.get("logged_in")),
                "account_uin": iso.get("account_uin", ""), "isolated": iso, "bridge": bridge, "detail": detail}

    def isolated_bridge_restart(self, body: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        res = self.isolated_supervisor.restart_bridge()
        self.log_event("isolated_bridge_restart", {"ok": bool(res.get("ok")), "state": str((res.get("bridge") or {}).get("state", ""))})
        return res

    # ------------------------------------------------------------------ OneBot
    def _forward_with_retries(self, target: str, url: str, raw: bytes, headers: Dict[str, str],
                              timeout: float, retries: int) -> Tuple[bool, int, bytes, List[Dict[str, Any]]]:
        attempts: List[Dict[str, Any]] = []
        last_status, last_body = 0, b""
        for attempt in range(max(1, retries + 1)):
            res = post_raw(url, raw, headers, timeout=timeout)
            status = int(res.get("status") or 0)
            last_status, last_body = status, res.get("body", b"") or b""
            attempts.append({"target": target, "attempt": attempt + 1, "http": status,
                             "error": redact_text(str(res.get("error") or ""), 120)})
            if res.get("ok") and 200 <= status < 300:
                return True, status, last_body, attempts
            retryable = status == 0 or status in (408, 429) or 500 <= status < 600
            if not retryable:
                break
        return False, last_status, last_body, attempts

    def onebot_ingest(self, raw: bytes, headers: Optional[Dict[str, Any]]) -> Dict[str, Any]:
        raw = bytes(raw or b"")
        hdrs = dict(headers or {})
        if not self._post_token_ok(hdrs):
            self.log_event("onebot_ingest", {"ok": False, "code": "unauthorized"})
            return {"ok": False, "code": "unauthorized", "error": "OneBot 事件令牌校验失败", "_http_status": 401}
        try:
            event = json.loads(raw.decode("utf-8")) if raw else None
        except Exception:
            return {"ok": False, "code": "invalid_json", "error": "OneBot 事件必须是合法 JSON 对象", "_http_status": 400}
        if not isinstance(event, dict):
            return {"ok": False, "code": "invalid_json", "error": "OneBot 事件必须是 JSON 对象", "_http_status": 400}
        fwd_headers = forward_headers(hdrs)
        timeout = float(self.config.get("forward_timeout", 5.0))
        retries = max(0, int(self.config.get("forward_retries", 1)))
        ingest_url = str(self.config.get("ingest_url") or "").strip()
        hub_base = str(self.config.get("hub_url") or "").strip().rstrip("/")
        hub_url = (hub_base + "/api/ingress/qq") if hub_base else ""
        attempts: List[Dict[str, Any]] = []
        targets: List[Tuple[str, str]] = []
        if not ingest_url or not _is_loopback_url(ingest_url):
            attempts.append({"target": "ingest", "attempt": 1, "http": 0, "error": "ingest_url 必须是回环 http(s) 地址，已拒绝转发"})
        else:
            targets.append(("ingest", ingest_url))
        if not hub_url or not _is_loopback_url(hub_url):
            attempts.append({"target": "hub", "attempt": 1, "http": 0, "error": "hub_url 必须是回环 http(s) 地址，已拒绝转发"})
        else:
            targets.append(("hub", hub_url))
        for target, url in targets:
            ok, status, body, at = self._forward_with_retries(target, url, raw, fwd_headers, timeout, retries)
            attempts.extend(at)
            if ok:
                try:
                    parsed = json.loads(body.decode("utf-8", errors="replace")) if body else {}
                except Exception:
                    parsed = {}
                if not isinstance(parsed, dict):
                    parsed = {"data": parsed}
                self.log_event("onebot_ingest", {"ok": True, "via": target, "http": status, "post_type": str(event.get("post_type") or "")[:40]})
                return {"ok": True, "forwarded": True, "via": target, "upstream_http": status, "upstream": parsed, "attempts": attempts}
        self.log_event("onebot_ingest", {"ok": False, "code": "forward_failed", "post_type": str(event.get("post_type") or "")[:40]})
        return {"ok": False, "code": "forward_failed", "error": "事件转发失败：ingest_url 与 hub_url 均不可用或返回错误", "attempts": attempts, "_http_status": 502}

    def onebot_call(self, body: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        body = body or {}
        action = body.get("action")
        if not isinstance(action, str) or not re.match(r"^[A-Za-z0-9_]{1,64}$", action):
            return {"ok": False, "code": "invalid_action", "error": "action 必须是合法的 OneBot 动作名", "status": "failed", "retcode": 1400}
        params = body.get("params")
        if params is None:
            params = {}
        if not isinstance(params, dict):
            return {"ok": False, "code": "invalid_params", "error": "params 必须是 JSON 对象", "status": "failed", "retcode": 1400}
        try:
            timeout = float(body.get("timeout", 5.0))
        except (TypeError, ValueError):
            timeout = 5.0
        timeout = max(0.1, min(30.0, timeout))
        res = self._active_neronet().onebot_call(action, params, timeout=timeout)
        if not isinstance(res, dict):
            res = {"ok": False, "status": "failed", "retcode": -1, "code": "onebot_failed", "error": "OneBot 返回格式异常"}
        res.setdefault("ok", bool(res.get("status") == "ok" and int(res.get("retcode", 0) or 0) == 0))
        if not res.get("ok"):
            res.setdefault("code", "onebot_failed")
            res.setdefault("error", str(res.get("wording") or "OneBot 调用失败"))
        self.log_event("onebot_call", {"ok": bool(res.get("ok")), "code": res.get("code", ""), "action": action})
        return res

    def onebot_status(self) -> Dict[str, Any]:
        nero = self._active_neronet()
        try:
            probe = nero.onebot_probe()
        except Exception as e:
            probe = {"reachable": False, "online": False, "authenticated": False, "code": "onebot_probe_failed",
                     "error": f"{type(e).__name__}: {clip(str(e), 120)}"}
        if not isinstance(probe, dict):
            probe = {"reachable": False, "online": False, "authenticated": False}
        out: Dict[str, Any] = {
            "ok": True, "reachable": bool(probe.get("reachable")), "online": bool(probe.get("online")),
            "authenticated": bool(probe.get("authenticated")),
            "http_port": getattr(nero, "onebot_http_port", self.config.get("onebot_http_port")),
            "ws_port": getattr(nero, "onebot_ws_port", self.config.get("onebot_ws_port")),
            "webui_port": getattr(nero, "webui_port", self.config.get("webui_port")),
            "configured": bool(probe.get("configured", getattr(nero, "onebot_configured", False))),
            "post_url": getattr(nero, "onebot_post_url", self.onebot_post_url_safe()),
            "via": "isolated_auto" if nero is self.isolated_neronet else "legacy",
        }
        if probe.get("self_id"):
            out["self_id"] = str(probe["self_id"])
        if probe.get("code"):
            out["code"] = probe["code"]
        if probe.get("error"):
            out["error"] = redact_text(str(probe["error"]), 160)
        return out

    def onebot_post_url_safe(self) -> str:
        return str(self.config.get("onebot_post_url") or f"http://127.0.0.1:{int(self.config.get('port', 18095))}/onebot")

    def shutdown(self) -> None:
        """Graceful server shutdown: stop ONLY owned node processes; never QQ/external.

        The dedicated QQ process is left running (login state survives bridge restart);
        it is stopped explicitly via POST /qq/isolated/stop or by the user.
        """
        try:
            self.isolated_supervisor.stop()
        except Exception:
            pass
        for label, mgr in (("legacy", self.neronet), ("isolated", self.isolated_neronet)):
            try:
                res = mgr.stop_bridge()
                self.log_event("shutdown", {"ok": bool(res.get("ok")), "stopped_count": len(res.get("stopped") or []), "kind": label})
            except Exception:
                pass


class _HttpError(Exception):
    def __init__(self, status: int, code: str, error: str):
        super().__init__(error)
        self.status = int(status)
        self.code = str(code)
        self.error = str(error)


def make_handler(service: BridgeService):
    class BridgeHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        server_version = "GalaxyQQBridge/1.0"
        sys_version = ""

        def log_message(self, fmt: str, *args: Any) -> None:  # quiet: no request-line/token/QR logs
            return

        def _send_json(self, obj: Any, status: int = 200) -> None:
            try:
                raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            except Exception:
                raw = b'{"ok":false,"code":"internal_error","error":"response not serializable"}'
            try:
                self.send_response(int(status))
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(raw)))
                self.send_header("Cache-Control", "no-store")
                self.send_header("X-Content-Type-Options", "nosniff")
                self.send_header("Referrer-Policy", "no-referrer")
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(raw)
            except Exception:
                pass
            self.close_connection = True

        def _check_host(self) -> None:
            raw_host = self.headers.get("Host", "")
            if not raw_host:
                raise _HttpError(403, "forbidden_host", "缺少 Host 头")
            try:
                h = (urllib.parse.urlsplit("//" + raw_host).hostname or "").lower()
            except Exception:
                h = ""
            if h not in LOOPBACK_NAMES:
                raise _HttpError(403, "forbidden_host", "仅允许 localhost/127.0.0.1 访问")
            origin = self.headers.get("Origin")
            if origin:
                try:
                    o = urllib.parse.urlsplit(origin)
                except Exception:
                    o = None
                if o is None or o.scheme not in ("http", "https") or (o.hostname or "").lower() not in LOOPBACK_NAMES:
                    raise _HttpError(403, "forbidden_origin", "跨源请求被拒绝（同源/localhost only）")

        def _require_admin(self) -> None:
            if not service.admin_ok(dict(self.headers.items())):
                raise _HttpError(401, "unauthorized", "需要有效的 X-QQ-Bridge-Admin")

        def _read_raw(self) -> bytes:
            if self.headers.get("Transfer-Encoding"):
                raise _HttpError(400, "unsupported_transfer_encoding", "不支持 Transfer-Encoding，请使用 Content-Length")
            cl_s = self.headers.get("Content-Length")
            if cl_s is None or cl_s == "":
                return b""
            try:
                cl = int(cl_s)
            except Exception:
                raise _HttpError(400, "invalid_content_length", "Content-Length 非法")
            if cl < 0:
                raise _HttpError(400, "invalid_content_length", "Content-Length 非法")
            if cl > MAX_BODY:
                raise _HttpError(413, "payload_too_large", f"请求体超过上限 {MAX_BODY} 字节")
            raw = self.rfile.read(cl) if cl else b""
            if len(raw) != cl:
                raise _HttpError(400, "incomplete_body", "请求体不完整")
            return raw

        def _parse_obj(self, raw: bytes) -> Dict[str, Any]:
            if not raw:
                return {}
            try:
                obj = json.loads(raw.decode("utf-8"))
            except Exception:
                raise _HttpError(400, "invalid_json", "请求体必须是合法 JSON 对象")
            if not isinstance(obj, dict):
                raise _HttpError(400, "invalid_json", "请求体必须是 JSON 对象")
            return obj

        def _dispatch(self, fn: Any) -> None:
            try:
                fn()
            except _HttpError as e:
                self._send_json({"ok": False, "code": e.code, "error": e.error}, status=e.status)
            except Exception as e:
                self._send_json({"ok": False, "code": "internal_error", "error": redact_text(f"{type(e).__name__}: {e}", 160)}, status=500)

        def do_GET(self) -> None:
            def run() -> None:
                self._check_host()
                path = urllib.parse.urlsplit(self.path).path
                if path == "/health":
                    self._send_json(service.health())
                    return
                self._require_admin()
                if path == "/status":
                    self._send_json(service.status())
                elif path == "/qq/status":
                    self._send_json(service.compat_status())
                elif path == "/qq/installers":
                    self._send_json(service.qq_installers())
                elif path == "/qq/isolated/status":
                    self._send_json(service.isolated_status())
                elif path == "/qq/isolated/qr":
                    self._send_json(service.isolated_qr())
                elif path == "/qq/qr":
                    qs = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
                    hw = (qs.get("hwnd") or [""])[0]
                    hwnd = None
                    if hw:
                        try:
                            hwnd = int(hw)
                        except ValueError:
                            raise _HttpError(400, "invalid_hwnd", "hwnd 必须是整数")
                    self._send_json(service.qr(hwnd=hwnd))
                elif path == "/onebot/status":
                    self._send_json(service.onebot_status())
                else:
                    raise _HttpError(404, "not_found", f"未知路径 {path}")
            self._dispatch(run)

        def do_POST(self) -> None:
            def run() -> None:
                self._check_host()
                path = urllib.parse.urlsplit(self.path).path
                if path == "/onebot":
                    raw = self._read_raw()
                    res = service.onebot_ingest(raw, dict(self.headers.items()))
                    st = int(res.pop("_http_status", 200) or 200)
                    self._send_json(res, status=st)
                    return
                self._require_admin()
                raw = self._read_raw()
                body = self._parse_obj(raw)
                if path == "/ensure":
                    res = service.ensure(body)
                elif path == "/qq/download":
                    res = service.qq_download(body)
                elif path == "/qq/install":
                    res = service.qq_install(body)
                elif path in ("/qq/start", "/qq/neronet/start"):
                    res = service.start(body)
                elif path in ("/qq/stop", "/qq/neronet/stop"):
                    res = service.stop(body)
                elif path in ("/qq/configure", "/qq/neronet/configure"):
                    res = service.configure(body)
                elif path in ("/qq/neronet/install", "/qq/neronet/update"):
                    res = service.neronet_install(body)
                elif path == "/qq/open-qq":
                    res = service.open_qq()
                elif path == "/qq/isolated/prepare":
                    res = service.isolated_prepare(body)
                elif path == "/qq/isolated/launch":
                    res = service.isolated_launch(body)
                elif path == "/qq/isolated/stop":
                    res = service.isolated_stop(body)
                elif path == "/qq/isolated/update":
                    res = service.isolated_update(body)
                elif path == "/qq/isolated/connect":
                    res = service.isolated_connect(body)
                elif path == "/qq/isolated/bridge/restart":
                    res = service.isolated_bridge_restart(body)
                elif path == "/onebot/call":
                    res = service.onebot_call(body)
                else:
                    raise _HttpError(404, "not_found", f"未知路径 {path}")
                self._send_json(res if isinstance(res, dict) else {"ok": False, "code": "internal_error", "error": "响应格式异常"})
            self._dispatch(run)

        def do_OPTIONS(self) -> None:  # no wildcard CORS: local same-origin only
            self._send_json({"ok": True}, status=204)

        def _method_not_allowed(self) -> None:
            def run() -> None:
                raise _HttpError(405, "method_not_allowed", "仅支持 GET/POST/OPTIONS")
            self._dispatch(run)

        do_PUT = _method_not_allowed
        do_DELETE = _method_not_allowed
        do_PATCH = _method_not_allowed

    return BridgeHandler


def create_server(host: str = "127.0.0.1", port: int = 18095, service: Optional[BridgeService] = None) -> ThreadingHTTPServer:
    if service is None:
        raise ValueError("service is required")
    if not is_loopback_host(host):
        raise ValueError("QQ Bridge 只允许绑定回环地址（127.0.0.1/localhost）")
    class _SingleBindHTTPServer(ThreadingHTTPServer):
        allow_reuse_address = False
        daemon_threads = True
    httpd = _SingleBindHTTPServer((host, int(port)), make_handler(service))
    httpd.service = service  # type: ignore[attr-defined]
    return httpd
