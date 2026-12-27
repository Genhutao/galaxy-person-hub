"""HTTP sidecar and PhoneRuntime coordinator for the Galaxy simulated phone.

Listens on 127.0.0.1 (default 18094) via stdlib ThreadingHTTPServer.
"""
from __future__ import annotations

import concurrent.futures
import json
import os
import re
import threading
import time
import urllib.parse
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Dict, List, Optional

from . import win_qr
from .bilibili_app import BilibiliApp, cached_whisper_models
from .browser_app import BrowserApp
from .compat import (
    EXECUTED_BY,
    LIMITS,
    MAX_LINE_CHARS,
    MAX_PAGE_TEXT_CHARS,
    MAX_SCREEN_LINES,
    AppManifest,
    AuditLog,
    BadgeBook,
    HubClient,
    PopupQueue,
    atomic_write_json,
    clip,
    fit_screen_lines,
    read_json,
    redact_text,
)
from .neronet import DEFAULT_NERONET_DIR, NeroNetManager
from .qq_app import QQApp
from .qq_bridge_client import QQBridgeClient

VERSION = "1.0.0"
SAFE_MEDIA_RE = re.compile(r"^[A-Za-z0-9_.-]+$")
SAFE_APP_ID_RE = re.compile(r"^[a-zA-Z][a-zA-Z0-9_-]{1,31}$")


class PhoneRuntime:
    def __init__(
        self,
        hub_url: str = "http://127.0.0.1:18093",
        data_dir: os.PathLike | str = "data/phone_runtime",
        ffmpeg: str = "ffmpeg",
        whisper_model: str = "base",
        neronet_dir: os.PathLike | str = DEFAULT_NERONET_DIR,
        node_path: Optional[str] = None,
        port: int = 18094,
        tools_dir: Optional[os.PathLike | str] = None,
        allow_local: bool = False,
        clock: Optional[Any] = None,
        start_workers: bool = True,
        webui_port: int = 15099,
        onebot_http_port: int = 13010,
        qq_bridge_url: Optional[str] = None,
    ):
        self.version = VERSION
        self.hub_url = hub_url.rstrip("/")
        self.data_dir = Path(data_dir)
        self.data_dir.mkdir(parents=True, exist_ok=True)
        (self.data_dir / "media").mkdir(parents=True, exist_ok=True)
        self.port = int(port)
        self.hub = HubClient(self.hub_url)
        self.popups = PopupQueue()
        self.badges = BadgeBook(["qq", "bilibili", "browser"])
        self.audit = AuditLog(self.data_dir / "tool_runs.jsonl", maxlen=200)
        self.executor = concurrent.futures.ThreadPoolExecutor(max_workers=2, thread_name_prefix="phone-heavy")

        self.bilibili = BilibiliApp(self.data_dir, ffmpeg=ffmpeg, whisper_model=whisper_model, clock=clock, tools_dir=tools_dir)
        self.browser = BrowserApp(allow_local=allow_local)
        bridge_url = (qq_bridge_url if qq_bridge_url is not None else os.environ.get("GALAXY_QQ_BRIDGE_URL", "")).strip()
        self.qq_bridge_url = bridge_url
        if bridge_url:
            # Delegated mode: QQ/NeroNet management + QR live in the isolated galaxy_qq_bridge.
            self.neronet = QQBridgeClient(bridge_url)
        else:
            # Legacy embedded behavior when GALAXY_QQ_BRIDGE_URL is not configured.
            self.neronet = NeroNetManager(
                install_dir=neronet_dir,
                node_path=node_path,
                webui_port=webui_port,
                onebot_http_port=onebot_http_port,
                self_port=self.port,
            )
        self.qq = QQApp(self.data_dir, self.hub, self.neronet, popups=self.popups, badges=self.badges)

        self.manifests: Dict[str, AppManifest] = {
            "qq": AppManifest(
                id="qq",
                name="QQ",
                version="1.0.0",
                updatable=True,
                update_kind="neronet",
                capabilities=["chat_list", "chat_bubbles", "send_via_hub_outbox", "at_me_badge", "group_announcement", "onebot_events"],
            ),
            "bilibili": AppManifest(
                id="bilibili",
                name="哔哩哔哩",
                version="1.0.0",
                updatable=True,
                update_kind="yt-dlp",
                capabilities=["feed", "search_video", "realtime_paced_watch", "frame_sheet", "cc_subtitles", "whisper_fallback", "qr_login", "tool_self_update"],
            ),
            "browser": AppManifest(
                id="browser",
                name="手机浏览器",
                version="1.0.0",
                updatable=False,
                update_kind="",
                capabilities=["search_10_titles", "scroll_results_batches", "open_result_screen1", "scroll_page", "back_to_results"],
            ),
        }
        self._load_external_manifests()

        self._screen_lock = threading.RLock()
        self.active_app = ""
        self.screen = "home"
        self.last_title = "手机桌面"
        self.last_lines: List[str] = self._home_lines()
        self._held_cache = False
        self._held_cache_ts = 0.0
        self._dirty = True
        self._last_sync_ts = 0.0
        self._stop = threading.Event()
        self._sync_thread: Optional[threading.Thread] = None
        if start_workers:
            self.start_workers()

    def _load_external_manifests(self) -> None:
        raw = read_json(self.data_dir / "external_apps.json", [])
        if isinstance(raw, list):
            for m in raw:
                try:
                    mid = str(m["id"])
                    if SAFE_APP_ID_RE.match(mid) and mid not in ("qq", "bilibili", "browser"):
                        self.manifests[mid] = AppManifest(
                            id=mid,
                            name=clip(m.get("name") or mid, 30),
                            version=clip(m.get("version") or "1.0.0", 20),
                            updatable=bool(m.get("updatable", False)),
                            update_kind=clip(m.get("update_kind") or "", 30),
                            capabilities=[clip(c, 40) for c in (m.get("capabilities") or [])][:12],
                            external=True,
                            description=clip(m.get("description") or "", 100),
                        )
                except Exception:
                    continue

    def start_workers(self) -> None:
        if self._sync_thread and self._sync_thread.is_alive():
            return
        self.qq.start_background()
        self._sync_thread = threading.Thread(target=self._sync_loop, name="phone-hub-state-sync", daemon=True)
        self._sync_thread.start()

    def close(self) -> None:
        self._stop.set()
        self.qq.stop_background()
        try:
            self.executor.shutdown(wait=False)
        except Exception:
            pass

    # --------------------------------------------------------------- helpers
    def _home_lines(self) -> List[str]:
        names = "  ".join(m.name for m in self.manifests.values())
        return [
            f"{datetime.now().strftime('%H:%M')}  Galaxy 模拟手机",
            f"应用：{names}",
            "打开应用：open_app {app: qq|bilibili|browser}",
            "AI 操作手机前需先在 Hub take phone（held=True）",
        ]

    def _mark_dirty(self) -> None:
        self._dirty = True

    def _check_held(self) -> Dict[str, Any]:
        info = self.hub.get_phone(timeout=0.45)
        self._held_cache = bool(info.get("held"))
        self._held_cache_ts = time.time()
        return info

    def _set_screen(self, app: str, screen: str, title: str, lines: List[str]) -> None:
        with self._screen_lock:
            self.active_app = app
            self.screen = screen
            self.last_title = clip(title or (self.manifests[app].name if app in self.manifests else "手机"), 40)
            self.last_lines = fit_screen_lines(lines or [], max_lines=MAX_SCREEN_LINES, max_chars=MAX_LINE_CHARS, max_total_chars=MAX_PAGE_TEXT_CHARS)
            self._dirty = True

    def _adopt_lines(self, result: Dict[str, Any], default_title: Optional[str] = None) -> None:
        if isinstance(result.get("lines"), list):
            title = result.get("title") or result.get("name") or default_title or self.last_title
            screen_kind = "chat" if result.get("view") == "chat" else ("home" if self.active_app == "" else "app")
            self._set_screen(self.active_app, screen_kind, str(title), result["lines"])

    def register_app(self, manifest: Dict[str, Any]) -> Dict[str, Any]:
        mid = str(manifest.get("id") or "").strip()
        if not SAFE_APP_ID_RE.match(mid):
            return {"ok": False, "code": "bad_app_id", "error": "id 需匹配 [A-Za-z][A-Za-z0-9_-]{1,31}"}
        if mid in ("qq", "bilibili", "browser"):
            return {"ok": False, "code": "reserved_app_id", "error": "内置正式 App id 不可被覆盖"}
        m = AppManifest(
            id=mid,
            name=clip(manifest.get("name") or mid, 30),
            version=clip(manifest.get("version") or "1.0.0", 20),
            updatable=bool(manifest.get("updatable", False)),
            update_kind=clip(manifest.get("update_kind") or "external", 30),
            capabilities=[clip(c, 40) for c in (manifest.get("capabilities") or [])][:12],
            external=True,
            description=clip(manifest.get("description") or "", 100),
        )
        self.manifests[mid] = m
        all_ext = [mm.to_dict() for k, mm in self.manifests.items() if mm.external]
        atomic_write_json(self.data_dir / "external_apps.json", all_ext)
        self._mark_dirty()
        return {"ok": True, "manifest": m.to_dict(), "registered_count": len(all_ext)}

    # ----------------------------------------------------------- state sync
    def _phone_state_payload(self) -> Dict[str, Any]:
        snap = self.badges.snapshot()
        app_badges = {k: int(v.get("unread", 0)) for k, v in snap.items()}
        with self._screen_lock:
            lines = fit_screen_lines(self.last_lines, max_lines=MAX_SCREEN_LINES, max_chars=MAX_LINE_CHARS, max_total_chars=MAX_PAGE_TEXT_CHARS)
            return {
                "screen": self.screen,
                "app": self.active_app,
                "screen_title": clip(self.last_title, 60),
                "screen_lines": lines,
                "app_badges": app_badges,
                "popups": self.popups.list(5),
            }

    def _sync_loop(self) -> None:
        # Prime cached held state for lightweight /health checks without slowing startup.
        try:
            self._check_held()
        except Exception:
            pass
        while not self._stop.is_set():
            try:
                now = time.time()
                if self._dirty and now - self._last_sync_ts >= 1.2:
                    self._last_sync_ts = now
                    payload = self._phone_state_payload()
                    ok = self.hub.post_phone_state(payload)
                    if ok:
                        self._dirty = False
                if now - self._held_cache_ts > 3.0:
                    self._check_held()
            except Exception:
                pass
            self._stop.wait(0.35)

    # ------------------------------------------------------------ AI gate/screen
    def get_ai_screen(self) -> Dict[str, Any]:
        held = self._check_held()
        if not held.get("held"):
            return {
                "ok": True,
                "held": False,
                "phone_held": False,
                "code": "phone_not_held",
                "masked": True,
                "screen": "home",
                "app": "",
                "screen_title": "手机未拿起",
                "screen_lines": [],
                "lines": [],
                "message": "手机不在手上：AI 需先 take phone 后查看手机屏幕（未读数与应用内容已隐藏）",
                "limits": LIMITS,
            }
        with self._screen_lock:
            lines = fit_screen_lines(self.last_lines, max_lines=MAX_SCREEN_LINES, max_chars=MAX_LINE_CHARS, max_total_chars=MAX_PAGE_TEXT_CHARS)
            return {
                "ok": True,
                "held": True,
                "phone_held": True,
                "masked": False,
                "screen": self.screen,
                "app": self.active_app,
                "screen_title": self.last_title,
                "screen_lines": lines,
                "lines": lines,
                "app_badges": {k: v["unread"] for k, v in self.badges.snapshot().items()},
                "popups": self.popups.list(5),
                "limits": LIMITS,
            }

    def get_apps_snapshot(self) -> Dict[str, Any]:
        if self.active_app == "qq":
            vm = self.qq.view_model()
            view = vm["view"]
        elif self.active_app == "bilibili":
            vm = self.bilibili.view_model()
            view = vm.get("view", "feed")
        elif self.active_app == "browser":
            raw_vm = self.browser.view_model()
            bv = raw_vm.get("view", "home")
            ui_v = "article" if bv == "page" else ("results" if bv == "results" else "search_input")
            vm = dict(raw_vm)
            vm["view"] = ui_v
            if ui_v == "results":
                vm["results"] = list(raw_vm.get("items") or [])
                vm["page_batch"] = raw_vm.get("page") or ((int(raw_vm.get("cursor_offset") or 0) // 10) + 1)
            elif ui_v == "article":
                vm["page"] = {
                    "page_id": raw_vm.get("page_id"), "title": raw_vm.get("title"), "url": raw_vm.get("url"),
                    "screen_index": raw_vm.get("screen_index", 0), "screen_count": raw_vm.get("screen_count", 1),
                    "has_more": raw_vm.get("has_more", False),
                }
            vm["query"] = getattr(self.browser, "query", "") or ""
            view = ui_v
        elif self.active_app in self.manifests and self.manifests[self.active_app].external:
            m = self.manifests[self.active_app]
            vm = {"view": "external", "app": m.id, "name": m.name, "description": m.description, "capabilities": m.capabilities, "lines": [m.name, m.description or "外部扩展 App", "capabilities: " + ", ".join(m.capabilities[:5])]}
            view = "external"
        else:
            vm = {
                "view": "home",
                "apps": [{"id": m.id, "name": m.name, "badge": self.badges.get(m.id)["unread"]} for m in self.manifests.values()],
                "lines": self._home_lines(),
            }
            view = "home"
        with self._screen_lock:
            lines = fit_screen_lines(self.last_lines, max_lines=MAX_SCREEN_LINES, max_chars=MAX_LINE_CHARS, max_total_chars=MAX_PAGE_TEXT_CHARS)
            active_info = {"app": self.active_app, "view": view if self.active_app else "home", "title": self.last_title, "screen": self.screen, "screen_lines": lines}
        return {
            "ok": True,
            "generated_at": time.time(),
            "status_bar": {"time": datetime.now().strftime("%H:%M"), "battery": 78, "wifi": True},
            "phone_held": bool(self._held_cache),
            "badges": self.badges.snapshot(),
            "popups": self.popups.list(5),
            "apps": [m.to_dict() for m in self.manifests.values()],
            "active": self.active_app or "",
            "active_info": {"app": self.active_app, "view": view},
            "view_model": vm,
            "screen_model": active_info,
            "limits": LIMITS,
        }

    # --------------------------------------------------------------- /act
    def execute_tool(self, action: str, params: Optional[Dict[str, Any]] = None, actor: str = "ai", thread_id: Optional[str] = None) -> Dict[str, Any]:
        t0 = time.perf_counter()
        params = params if isinstance(params, dict) else {}
        actor = actor if actor in ("ai", "maintenance", "human") else "ai"
        action = str(action or "").strip()
        policy_note = "ok"
        if actor in ("ai", "maintenance"):
            policy_note = f"phone gate checked (actor={actor}); requires held=True"
            held_info = self._check_held()
            if not held_info.get("held"):
                ms = (time.perf_counter() - t0) * 1000
                self.audit.record(actor, action.split(".")[0] if action else "phone", action, params, False, ms, "blocked: phone_not_held; no side effects")
                return {
                    "ok": False,
                    "code": "phone_not_held",
                    "executed_by": EXECUTED_BY,
                    "actor": actor,
                    "action": action,
                    "error": "手机不在手上：AI 需先 take phone 后才能操作手机应用",
                    "policy_note": "phone_not_held: blocked before executing app tool; no content leaked",
                    "limits": LIMITS,
                }

        try:
            result = self._dispatch(action, params, actor, thread_id)
        except Exception as e:
            result = {"ok": False, "code": "action_exception", "error": f"{type(e).__name__}: {redact_text(str(e), 200)}"}
        result = dict(result) if isinstance(result, dict) else {"ok": bool(result), "result": result}
        result["executed_by"] = EXECUTED_BY
        result["actor"] = actor
        if actor == "human":
            result["human_observer"] = True
        result["limits"] = LIMITS
        ms = (time.perf_counter() - t0) * 1000
        self.audit.record(actor, action.split(".")[0] if action else "phone", action, params, bool(result.get("ok")), ms, policy_note)
        self._mark_dirty()
        # Push the fresh screen/state to Hub synchronously for app actions so the
        # maintenance turn response (and its phone.screen_lines) reflects this
        # action immediately instead of waiting for the 1.2s background sync.
        if action not in ("home", "back"):
            try:
                if self.hub.post_phone_state(self._phone_state_payload()):
                    self._dirty = False
                    self._last_sync_ts = time.time()
            except Exception:
                pass
        return result

    def _dispatch(self, action: str, params: Dict[str, Any], actor: str, thread_id: Optional[str]) -> Dict[str, Any]:
        if action == "home":
            self._set_screen("", "home", "手机桌面", self._home_lines())
            return {"ok": True, "view": "home", "screen": "home", "lines": list(self.last_lines)}

        if action == "open_app":
            app = str(params.get("app") or "").strip()
            if app not in self.manifests:
                return {"ok": False, "code": "unknown_app", "error": f"未注册应用：{app}", "available": list(self.manifests.keys())}
            if app == "qq":
                self.qq.close_chat()
                m = self.qq.screen_model()
            elif app == "bilibili":
                m = self.bilibili.screen_model()
            elif app == "browser":
                m = self.browser.screen_model()
            else:
                manifest = self.manifests[app]
                m = {"app": app, "view": "external", "title": manifest.name, "lines": [manifest.name, manifest.description or "外部扩展 App", "能力：" + ", ".join(manifest.capabilities[:5])]}
            self._set_screen(app, "app", m["title"], m["lines"])
            return {"ok": True, "app": app, "view": m["view"], "lines": list(m["lines"]), "title": m["title"]}

        if action == "back":
            if self.active_app == "qq" and self.qq.view_model().get("view") == "chat":
                r = self.qq.back()
                self._set_screen("qq", "app", "QQ", r["lines"])
                return r
            if self.active_app == "browser" and self.browser.view_model().get("view") == "page":
                r = self.browser.back_to_results()
                self._adopt_lines(r, "浏览器搜索结果")
                return r
            self._set_screen("", "home", "手机桌面", self._home_lines())
            return {"ok": True, "screen": "home", "lines": list(self.last_lines)}

        if action == "popup_dismiss":
            pid = str(params.get("id") or params.get("popup_id") or "")
            if not pid:
                return {"ok": False, "code": "missing_id", "error": "需要弹窗 id"}
            ok = self.popups.dismiss(pid)
            self._dirty = True
            return {"ok": ok, "dismissed": pid, "removed": ok}

        # ---- QQ
        if action in ("qq.list_chats", "qq.open_chat", "qq.close_chat", "qq.back", "qq.send_message"):
            if action == "qq.list_chats":
                r = self.qq.list_chats()
                self._set_screen("qq", "app", "QQ", r["lines"])
            elif action == "qq.open_chat":
                ck = str(params.get("chat_key") or params.get("key") or "")
                if not ck and params.get("index") is not None:
                    chats = self.qq.view_model().get("chats") or []
                    idx = int(params["index"]) - 1
                    if 0 <= idx < len(chats):
                        ck = chats[idx]["chat_key"]
                r = self.qq.open_chat(chat_key=ck)
                if r.get("ok"):
                    self._set_screen("qq", "chat", r.get("name", "QQ"), r["lines"])
            elif action in ("qq.close_chat", "qq.back"):
                r = self.qq.close_chat()
                self._set_screen("qq", "app", "QQ", r["lines"])
            else:
                r = self.qq.send_message(
                    content=str(params.get("content") or params.get("text") or ""),
                    chat_key=str(params.get("chat_key") or ""),
                    to=params.get("to"),
                    kind=params.get("kind"),
                    thread_id=thread_id,
                    idempotency_key=params.get("idempotency_key"),
                )
                vm = self.qq.view_model()
                if self.active_app == "qq":
                    self._set_screen("qq", "chat" if vm.get("view") == "chat" else "app", vm.get("name") or "QQ", vm.get("lines") or [])
            return r

        # ---- Bilibili
        bili_map = {
            "bili.feed_next": lambda: self.bilibili.feed_next(),
            "bili.next_feed": lambda: self.bilibili.feed_next(),
            "bili.next_video": lambda: self.bilibili.feed_next(),
            "bili.feed_refresh": lambda: self.bilibili.feed_refresh(keyword=str(params.get("keyword") or ""), pn=params.get("pn")),
            "bili.search_video": lambda: self.bilibili.search_video(str(params.get("keyword") or params.get("query") or "")),
            "bili.open_video": lambda: self.bilibili.open_video(bvid=params.get("bvid")),
            "bili.watch_step": lambda: self.bilibili.watch_step(seconds=params.get("seconds", 10)),
            "bili.advance": lambda: self.bilibili.advance(seconds=params.get("seconds", 10)),
            "bili.set_speed": lambda: self.bilibili.set_speed(speed=params.get("speed", 1.0)),
            "bili.pause": lambda: self.bilibili.pause(),
            "bili.resume": lambda: self.bilibili.resume(),
            "bili.status": lambda: self.bilibili.status(),
            "bili.update_tools": lambda: self.bilibili.update_tools(),
        }
        if action in bili_map:
            r = bili_map[action]()
            lines = r.get("lines") or self.bilibili.status()["lines"]
            if action == "bili.update_tools":
                st = self.bilibili.update_tools_status()
                lines = [f"yt-dlp 工具更新：{st['state']} ({st['progress']}%)", st["message"]]
            title = f"哔哩哔哩 · {r.get('title')}" if r.get("title") else "哔哩哔哩"
            self._set_screen("bilibili", "app", title, lines)
            if action in ("bili.feed_next", "bili.feed_refresh", "bili.next_feed"):
                self.badges.set("bilibili", unread=0, highlight=False)
            return r

        # ---- Browser
        browser_map = {
            "browser.search": lambda: self.browser.search(query=str(params.get("query") or params.get("keyword") or ""), page=int(params.get("page") or 1)),
            "browser.scroll_results": lambda: self.browser.scroll_results(),
            "browser.scroll_up_results": lambda: self.browser.scroll_up_results(),
            "browser.open_result": lambda: self.browser.open_result(index=params.get("index", 1), allow_local=bool(params.get("allow_local", False)), actor=actor),
            "browser.scroll_page": lambda: self.browser.scroll_page(),
            "browser.back_to_results": lambda: self.browser.back_to_results(),
            "browser.close": lambda: self.browser.close(),
        }
        if action in browser_map:
            r = browser_map[action]()
            title = r.get("title") if action in ("browser.open_result", "browser.scroll_page") and r.get("ok") else f"浏览器 · {r.get('query') or self.browser.query or '搜索'}"
            lines = r.get("lines") or self.browser.screen_model()["lines"]
            self._set_screen("browser", "app", str(title or "浏览器"), lines)
            return r

        # external app generic open/action demo
        parts = action.split(".", 1)
        if parts and parts[0] in self.manifests and self.manifests[parts[0]].external:
            m = self.manifests[parts[0]]
            lines = [f"{m.name} · 外部扩展", f"动作：{action}", "参数键：" + ", ".join(list(params.keys())[:6])]
            self._set_screen(m.id, "app", m.name, lines)
            return {"ok": True, "external_app": m.id, "action": action, "echo_params_keys": list(params.keys())[:8], "lines": lines}

        return {"ok": False, "code": "unknown_action", "error": f"不支持的动作：{action}"}

    # ------------------------------------------------------------ health/info
    def health(self) -> Dict[str, Any]:
        yt_ver = self.bilibili._version_cache[1]
        return {
            "ok": True,
            "service": "galaxy-phone-runtime",
            "version": self.version,
            "hub_url": self.hub_url,
            "tools": {
                "ffmpeg": self.bilibili.ffmpeg,
                "yt_dlp_version": yt_ver,
                "whisper_cached": cached_whisper_models(),
            },
            "phone_held": bool(self._held_cache),
            "limits": LIMITS,
        }


# ---------------------------------------------------------------- HTTP server

def make_handler(runtime: PhoneRuntime):
    class PhoneHandler(BaseHTTPRequestHandler):
        server_version = "GalaxyPhoneRuntime/1.0"
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt: str, *args: Any) -> None:
            # Never log query strings (could carry keys/cookies) or bodies/tokens.
            try:
                msg = (fmt % args).split("?")[0][:160]
                sys_stderr_safe(msg)
            except Exception:
                pass

        def _send_json(self, obj: Dict[str, Any], status: int = 200) -> None:
            body = json.dumps(obj, ensure_ascii=False, default=str).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Access-Control-Allow-Origin", "*")
            self.end_headers()
            try:
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def _read_json_body(self) -> Optional[Dict[str, Any]]:
            length_s = self.headers.get("Content-Length") or "0"
            try:
                length = int(length_s)
            except ValueError:
                return None
            if length < 0 or length > 4 * 1024 * 1024:
                return None
            raw = self.rfile.read(length) if length else b""
            self._raw_body = raw
            if not raw:
                return {}
            try:
                obj = json.loads(raw.decode("utf-8"))
                return obj if isinstance(obj, dict) else None
            except Exception:
                return None

        def do_OPTIONS(self) -> None:  # noqa: N802
            self.send_response(204)
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
            self.send_header("Access-Control-Allow-Headers", "Content-Type, Authorization")
            self.send_header("Content-Length", "0")
            self.end_headers()

        def do_GET(self) -> None:  # noqa: N802
            try:
                parsed = urllib.parse.urlsplit(self.path)
                path = parsed.path
                qs = urllib.parse.parse_qs(parsed.query)
                if path == "/health":
                    self._send_json(runtime.health())
                elif path == "/apps":
                    self._send_json(runtime.get_apps_snapshot())
                elif path == "/ai/screen":
                    self._send_json(runtime.get_ai_screen())
                elif path == "/trace":
                    items = runtime.audit.recent(50)
                    self._send_json({"ok": True, "count": len(items), "tool_runs": items, "items": items})
                elif path == "/qq/status":
                    nst = runtime.neronet.status()
                    qq_procs = []
                    admin_sug = None
                    try:
                        qq_procs = [x for x in win_qr.qq_processes() if int(x.get("w") or 0) > 0]
                        big = [x for x in qq_procs if x.get("w", 0) >= 700]
                        pick = big[0] if big else (qq_procs[0] if qq_procs else None)
                        if pick:
                            admin_sug = pick["pid"]
                    except Exception:
                        pass
                    nf = nst.get("native_facts")
                    nf_list = [str(v) for v in nf.values()] if isinstance(nf, dict) else (nf if isinstance(nf, list) else ([str(nf)] if nf else []))
                    merged = dict(nst)
                    merged.pop("native_facts", None)
                    payload = {
                        **merged,
                        "ok": True,
                        "qq": runtime.qq.status(),
                        "neronet": nst,
                        "native_facts": nf_list,
                        "qq_processes": qq_procs,
                        "admin_pid_suggestion": admin_sug,
                        "qr_native_note": "Windows 官方 QQ 图形窗口扫码；原生 login-qr 仅 Linux X11",
                    }
                    if getattr(runtime.neronet, "is_bridge_proxy", False):
                        payload["qq_bridge"] = {"enabled": True, "url": getattr(runtime.neronet, "url", ""), "mode": "delegated"}
                        if isinstance(nst.get("bridge"), dict):
                            payload["bridge"] = nst["bridge"]
                    self._send_json(payload)
                elif path == "/qq/qr":
                    hwnd_s = (qs.get("hwnd") or [""])[0]
                    try:
                        hwnd = int(hwnd_s) if hwnd_s else None
                    except ValueError:
                        hwnd = None
                    if getattr(runtime.neronet, "is_bridge_proxy", False):
                        self._send_json(runtime.neronet.get_qr(hwnd=hwnd))
                    else:
                        self._send_json(win_qr.get_qq_qr(hwnd=hwnd))
                elif path == "/bili/status":
                    st = runtime.bilibili.status()
                    st["qr"] = runtime.bilibili.auth_status()
                    t = dict(st.get("tools") or {})
                    t["yt_dlp"] = {"version": t.get("yt_dlp_version", ""), "installed": bool(t.get("yt_dlp_version")), "latest_version": t.get("latest_version", "")}
                    st["tools"] = t
                    st["login"] = st.get("auth") or {"logged_in": st.get("logged_in", False)}
                    st["update_state"] = t.get("update") or {}
                    st["feed_count"] = len(getattr(runtime.bilibili, "feed_queue", []) or [])
                    self._send_json(st)
                elif path == "/bili/qr":
                    try:
                        self._send_json(runtime.bilibili.generate_qr())
                    except Exception as e:
                        self._send_json({"ok": False, "error": f"{type(e).__name__}: {clip(str(e), 120)}"})
                elif path == "/bili/qr/status":
                    key = (qs.get("qrcode_key") or [None])[0]
                    try:
                        self._send_json(runtime.bilibili.qr_status(key))
                    except Exception as e:
                        self._send_json({"ok": False, "error": f"{type(e).__name__}: {clip(str(e), 120)}"})
                elif path.startswith("/media/"):
                    self._serve_media(path[len("/media/"):])
                else:
                    self._send_json({"ok": False, "error": "not_found", "path": path}, status=404)
            except Exception as e:
                self._send_json({"ok": False, "error": f"{type(e).__name__}: {redact_text(str(e), 160)}"}, status=500)

        def _serve_media(self, filename: str) -> None:
            if not SAFE_MEDIA_RE.match(filename) or ".." in filename:
                self._send_json({"ok": False, "error": "invalid filename"}, status=400)
                return
            ext = Path(filename).suffix.lower()
            if ext not in (".jpg", ".jpeg", ".png"):
                self._send_json({"ok": False, "error": "only jpg/png served"}, status=400)
                return
            media_root = (runtime.data_dir / "media").resolve()
            fp = (media_root / filename).resolve()
            if fp.parent != media_root or not fp.is_file():
                self._send_json({"ok": False, "error": "media not found"}, status=404)
                return
            data = fp.read_bytes()
            ctype = "image/png" if ext == ".png" else "image/jpeg"
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "private, max-age=60")
            self.end_headers()
            try:
                self.wfile.write(data)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def do_POST(self) -> None:  # noqa: N802
            try:
                path = urllib.parse.urlsplit(self.path).path
                # OneBot pushes can be handled without standard JSON dict body error shape
                if path == "/qq/onebot":
                    body = self._read_json_body()
                    if body is None:
                        self._send_json({"status": "failed", "retcode": 1400, "wording": "invalid JSON"}, status=400)
                        return
                    raw = getattr(self, "_raw_body", b"")
                    res = runtime.qq.handle_onebot_event(body, dict(self.headers.items()), raw)
                    if res.get("post_type") != "ignored" and body.get("post_type") == "message" and runtime.active_app == "":
                        vm = runtime.qq.view_model()
                        runtime._set_screen("qq", "app", "QQ", vm.get("lines") or [])
                    runtime._mark_dirty()
                    status = 200 if res.get("retcode", 0) == 0 else 200
                    self._send_json(res, status=status)
                    return

                body = self._read_json_body()
                if body is None:
                    self._send_json({"ok": False, "error": "请求体必须是 JSON 对象且 <=4MB"}, status=400)
                    return

                if path == "/act":
                    action = str(body.get("action") or "")
                    params = body.get("params") if isinstance(body.get("params"), dict) else {}
                    actor = str(body.get("actor") or "ai")
                    thread_id = body.get("thread_id")
                    self._send_json(runtime.execute_tool(action, params, actor=actor, thread_id=thread_id))
                elif path == "/apps/register":
                    self._send_json(runtime.register_app(body))
                elif path == "/qq/open-qq":
                    if getattr(runtime.neronet, "is_bridge_proxy", False):
                        res = runtime.neronet.open_qq()
                    else:
                        res = win_qr.open_official_qq()
                    runtime.audit.record("human", "qq", "open-qq", {}, bool(res.get("ok")), 0, "human endpoint")
                    self._send_json(res)
                elif path in ("/qq/neronet/install", "/qq/neronet/update"):
                    res = runtime.neronet.install_or_update(background=True)
                    runtime.audit.record("human", "neronet", path, {}, True, 0, "background verified download")
                    self._send_json(res)
                elif path == "/qq/neronet/start":
                    res = runtime.neronet.start_bridge(
                        bot_pid=body.get("bot_pid"),
                        admin_pid=body.get("admin_pid"),
                        confirm_inject=bool(body.get("confirm_inject", False)),
                    )
                    runtime.audit.record("human", "neronet", "start", {"bot_pid": body.get("bot_pid"), "confirm_inject": body.get("confirm_inject")}, bool(res.get("ok")), 0, "confirm_inject gate")
                    self._send_json(res)
                elif path == "/qq/neronet/stop":
                    self._send_json(runtime.neronet.stop_bridge())
                elif path == "/qq/neronet/configure":
                    self._send_json(runtime.neronet.configure_onebot(best_effort=True))
                elif path == "/bili/update":
                    res = runtime.bilibili.update_tools()
                    runtime.audit.record("human", "bilibili", "bili.update_tools", {}, True, 0, "background yt-dlp update")
                    self._send_json(res)
                elif path == "/bili/logout":
                    self._send_json(runtime.bilibili.logout())
                else:
                    self._send_json({"ok": False, "error": "not_found", "path": path}, status=404)
            except Exception as e:
                self._send_json({"ok": False, "error": f"{type(e).__name__}: {redact_text(str(e), 160)}"}, status=500)

    return PhoneHandler


def sys_stderr_safe(msg: str) -> None:
    import sys

    try:
        sys.stderr.write(f"[phone-runtime] {msg}\n")
    except Exception:
        pass


def create_server(
    host: str = "127.0.0.1",
    port: int = 18094,
    runtime: Optional[PhoneRuntime] = None,
    **runtime_kwargs: Any,
) -> ThreadingHTTPServer:
    rt = runtime or PhoneRuntime(port=port, **runtime_kwargs)
    class _SingleBindHTTPServer(ThreadingHTTPServer):
        # Windows SO_REUSEADDR would otherwise let two sidecars bind the same
        # loopback port simultaneously (split-brain on Outbox delivery). Refuse second bind.
        allow_reuse_address = False
        daemon_threads = True

    httpd = _SingleBindHTTPServer((host, int(port)), make_handler(rt))
    httpd.phone_runtime = rt  # type: ignore[attr-defined]
    return httpd
