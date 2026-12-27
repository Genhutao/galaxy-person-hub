"""HTTP client delegating NeroNet/QQ management to the isolated galaxy_qq_bridge.

Used only when ``GALAXY_QQ_BRIDGE_URL`` (or ``--qq-bridge-url``) is configured.
It mirrors the subset of :class:`NeroNetManager` methods that ``QQApp`` and
``server.py`` rely on. Tokens never pass through this client: the bridge keeps
OneBot tokens private and only accepts an optional admin key header.
"""
from __future__ import annotations

import json
import os
import urllib.error
import urllib.parse
import urllib.request
from typing import Any, Dict, Optional

from .compat import redact_text

_UA = "galaxy-phone-runtime/1.0"

_DEFAULT_NATIVE_FACTS = {
    "bridge_delegated": "QQ 管理已委托给独立 galaxy_qq_bridge 进程；本进程只做 QQApp 事件/Outbox 处理。",
    "no_kill": "桥与 Phone Runtime 都不会关闭/结束用户 QQ 或外部 NeroNet 进程。",
    "qr": "二维码截取由桥的 Win32 实现完成；未显式请求 /qq/qr 时不会产生 QR 数据。",
    "injection": "仅在桥侧显式 confirm_inject=true 且提供 bot_pid 才会 -BotPid 注入；默认待机 -AdminPid。",
}


class QQBridgeClient:
    """Bridge proxy compatible with the NeroNetManager methods used by QQApp/server."""

    is_bridge_proxy = True

    def __init__(self, url: str, admin_key: Optional[str] = None, timeout: float = 5.0):
        self.url = str(url or "").strip().rstrip("/")
        if not self.url:
            raise ValueError("QQ Bridge URL 不能为空")
        self._admin_key = str(admin_key if admin_key is not None else os.environ.get("GALAXY_QQ_BRIDGE_ADMIN_KEY", "") or "")
        self.timeout = float(timeout)

    def __repr__(self) -> str:
        return f"QQBridgeClient(url={self.url!r})"

    # ------------------------------------------------------------- transport
    def _request(
        self,
        method: str,
        path: str,
        body: Optional[Dict[str, Any]] = None,
        timeout: Optional[float] = None,
    ) -> Dict[str, Any]:
        data = json.dumps(body, ensure_ascii=False).encode("utf-8") if body is not None else None
        headers = {"Accept": "application/json", "User-Agent": _UA}
        if data is not None:
            headers["Content-Type"] = "application/json"
        if self._admin_key:
            headers["X-QQ-Bridge-Admin"] = self._admin_key
        req = urllib.request.Request(self.url + path, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=float(timeout if timeout is not None else self.timeout)) as r:
                raw = r.read(4 * 1024 * 1024)
                parsed = json.loads(raw.decode("utf-8", errors="replace")) if raw else {}
                if isinstance(parsed, dict):
                    return {"_http": r.status, **parsed}
                return {"_http": r.status, "data": parsed}
        except urllib.error.HTTPError as e:
            try:
                raw = e.read(512 * 1024)
                parsed = json.loads(raw.decode("utf-8", errors="replace")) if raw else {}
                if isinstance(parsed, dict):
                    return {"_http": e.code, **parsed}
            except Exception:
                pass
            return {"_http": e.code, "ok": False, "code": "bridge_http_error", "error": f"QQ Bridge HTTP {e.code}"}
        except Exception as e:
            return {"_http": 0, "ok": False, "code": "bridge_unreachable", "error": f"QQ Bridge 不可达：{type(e).__name__}: {redact_text(str(e), 140)}"}

    def _error_result(self, res: Dict[str, Any], *, default_code: str = "bridge_unreachable") -> Dict[str, Any]:
        hs = int(res.get("_http", 0) or 0)
        code = str(res.get("code") or (default_code if hs == 0 else "bridge_http_error"))
        if hs in (401, 403) and code == "unauthorized":
            code = "bridge_unauthorized"
        msg = str(res.get("error") or (f"QQ Bridge HTTP {hs}" if hs else "QQ Bridge 不可达"))
        return {"ok": False, "code": code, "error": redact_text(msg, 180), "_http": hs}

    def _strip(self, res: Dict[str, Any]) -> Dict[str, Any]:
        out = dict(res)
        out.pop("_http", None)
        return out

    # ------------------------------------------------------------- status/health
    def health(self, timeout: float = 2.0) -> Dict[str, Any]:
        res = self._request("GET", "/health", timeout=timeout)
        if int(res.get("_http", 0) or 0) == 200 and res.get("ok") is True:
            return self._strip(res)
        return self._error_result(res)

    def status(self) -> Dict[str, Any]:
        res = self._request("GET", "/qq/status", timeout=6.0)
        hs = int(res.get("_http", 0) or 0)
        if hs == 200 and res.get("ok") is True:
            return self._strip(res)
        err = self._error_result(res, default_code="bridge_unreachable")
        return {
            "ok": False,
            "code": err["code"],
            "error": err["error"],
            "installed": False,
            "install_dir": "",
            "installed_version": "",
            "latest_version": "",
            "update_state": {"state": "error", "progress": 0, "message": err["error"], "log_tail": []},
            "bridge_running": False,
            "owned_processes": [],
            "webui_port": 0,
            "webui_url": "",
            "webui_reachable": False,
            "readiness": {},
            "onebot_http": {"reachable": False, "online": False, "authenticated": False},
            "onebot_configured": False,
            "node_path": "",
            "native_facts": dict(_DEFAULT_NATIVE_FACTS),
            "bridge": {"url": self.url, "mode": "delegated", "reachable": False, "error": err["error"]},
        }

    # ------------------------------------------------------------- bridge control
    def start_bridge(self, bot_pid: Optional[int] = None, admin_pid: Optional[int] = None,
                     confirm_inject: bool = False, _skip_configure: bool = False) -> Dict[str, Any]:
        body: Dict[str, Any] = {"confirm_inject": bool(confirm_inject is True)}
        if bot_pid is not None:
            body["bot_pid"] = int(bot_pid)
        if admin_pid is not None:
            body["admin_pid"] = int(admin_pid)
        res = self._request("POST", "/qq/start", body, timeout=90.0)
        hs = int(res.get("_http", 0) or 0)
        if hs == 0 or hs >= 400:
            err = self._error_result(res)
            return {"ok": False, "code": err["code"], "error": err["error"]}
        return self._strip(res)

    def stop_bridge(self) -> Dict[str, Any]:
        res = self._request("POST", "/qq/stop", {}, timeout=40.0)
        hs = int(res.get("_http", 0) or 0)
        if hs == 0 or hs >= 400:
            err = self._error_result(res)
            return {"ok": False, "code": err["code"], "error": err["error"]}
        return self._strip(res)

    def install_or_update(self, background: bool = True) -> Dict[str, Any]:
        # Phone Runtime endpoint historically installs/updates NeroNet only.
        res = self._request("POST", "/qq/neronet/install", {"background": bool(background)},
                            timeout=20.0 if background else 900.0)
        hs = int(res.get("_http", 0) or 0)
        if hs == 0 or hs >= 400:
            err = self._error_result(res)
            return {"ok": False, "code": err["code"], "error": err["error"], "started": False, "update": {}}
        return self._strip(res)

    def configure_onebot(self, best_effort: bool = True, restart: Optional[bool] = None) -> Dict[str, Any]:
        body: Dict[str, Any] = {"best_effort": bool(best_effort)}
        if restart is not None:
            body["restart"] = bool(restart)
        res = self._request("POST", "/qq/configure", body, timeout=45.0)
        hs = int(res.get("_http", 0) or 0)
        if hs == 0 or hs >= 400:
            err = self._error_result(res)
            return {"ok": False, "code": err["code"], "error": err["error"], "onebot_configured": False}
        return self._strip(res)

    # ------------------------------------------------------------- QR / QQ
    def get_qr(self, hwnd: Optional[int] = None) -> Dict[str, Any]:
        path = "/qq/qr" + (f"?hwnd={int(hwnd)}" if hwnd is not None else "")
        res = self._request("GET", path, timeout=20.0)
        hs = int(res.get("_http", 0) or 0)
        if hs == 0:
            err = self._error_result(res)
            return {"ok": False, "code": "bridge_unreachable", "error": err["error"]}
        if hs >= 400:
            err = self._error_result(res)
            return {"ok": False, "code": err["code"], "error": err["error"]}
        return self._strip(res)

    def open_qq(self) -> Dict[str, Any]:
        res = self._request("POST", "/qq/open-qq", {}, timeout=20.0)
        hs = int(res.get("_http", 0) or 0)
        if hs == 0 or hs >= 400:
            err = self._error_result(res)
            return {"ok": False, "code": err["code"], "error": err["error"]}
        return self._strip(res)

    # ------------------------------------------------------------- OneBot
    def onebot_call(self, action: str, params: Optional[Dict[str, Any]] = None, timeout: float = 5.0) -> Dict[str, Any]:
        body = {"action": str(action), "params": params if isinstance(params, dict) else {}, "timeout": float(timeout)}
        res = self._request("POST", "/onebot/call", body, timeout=max(5.0, float(timeout) + 6.0))
        hs = int(res.pop("_http", 0) or 0)
        if hs == 0:
            err = redact_text(str(res.get("error") or "QQ Bridge 不可达"), 160)
            return {"status": "failed", "retcode": -1, "ok": False, "code": "bridge_unreachable", "_error": err, "error": err, "wording": err}
        if hs >= 400:
            err = self._error_result(res)
            code = "bridge_unauthorized" if hs in (401, 403) else str(res.get("code") or "bridge_http_error")
            msg = str(res.get("error") or f"QQ Bridge HTTP {hs}")
            return {"status": "failed", "retcode": -1, "ok": False, "code": code, "_error": msg, "error": msg, "wording": msg}
        if "status" not in res:
            # Bridge-level structured error (e.g. onebot_token_missing / action invalid).
            msg = str(res.get("error") or "OneBot 调用失败")
            return {"status": "failed", "retcode": int(res.get("retcode", -1) or -1), "ok": False,
                    "code": str(res.get("code") or "onebot_failed"), "_error": msg, "error": msg, "wording": msg, "data": res.get("data")}
        out = dict(res)
        if not out.get("ok"):
            msg = str(out.get("wording") or out.get("error") or "OneBot 调用失败")
            out.setdefault("code", "onebot_failed")
            out["error"] = msg
            out.setdefault("wording", msg)
            out.setdefault("_error", msg)
        return out

    def onebot_status(self) -> Dict[str, Any]:
        res = self._request("GET", "/onebot/status", timeout=5.0)
        hs = int(res.get("_http", 0) or 0)
        if hs == 200 and res.get("ok") is True:
            return self._strip(res)
        err = self._error_result(res)
        return {"ok": False, "reachable": False, "online": False, "code": err["code"], "error": err["error"]}

    def close(self) -> None:
        return None
