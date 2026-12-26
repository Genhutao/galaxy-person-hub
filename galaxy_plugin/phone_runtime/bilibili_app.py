"""Bilibili phone app: QR login, feed, real-time paced watching, frames and subtitles.

Hard pacing invariants:
  * a single watch_step advances at most 20 seconds;
  * a real-wall-clock budget bucket (initial 20s, cap 30s) refills at `speed` video
    seconds per real second, so hammering tools cannot skip a video instantly;
  * frames and subtitles are only produced for the already-watched window.
"""
from __future__ import annotations

import base64
import concurrent.futures
import http.cookiejar
import io
import json
import math
import os
_NO_WINDOW = 0x08000000 if os.name == "nt" else 0  # subprocess.CREATE_NO_WINDOW: never flash a console
import re
import subprocess
import threading
import time
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

from .compat import atomic_write_json, clip, fit_screen_lines, read_json, stream_download

UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)
MAX_VIDEO_STEP_SEC = 20.0
BUCKET_CAP = 30.0
INITIAL_BUDGET = 20.0

_WHISPER_CACHE: Dict[str, Any] = {}
_WHISPER_MODEL_LOCK = threading.Lock()
_WHISPER_RUN_LOCK = threading.Lock()
_WHISPER_EXECUTOR = concurrent.futures.ThreadPoolExecutor(max_workers=1, thread_name_prefix="phone-whisper")


def _get_whisper_model(name: str):
    with _WHISPER_MODEL_LOCK:
        if name not in _WHISPER_CACHE:
            import whisper

            _WHISPER_CACHE[name] = whisper.load_model(name)
        return _WHISPER_CACHE[name]


def cached_whisper_models() -> List[str]:
    out = []
    for m in ("base", "tiny", "small"):
        if m in _WHISPER_CACHE or (Path.home() / ".cache" / "whisper" / f"{m}.pt").exists():
            out.append(m)
    return out or ["base", "tiny"]


def fmt_time(sec: float) -> str:
    sec = max(0, int(sec))
    return f"{sec // 60:02d}:{sec % 60:02d}"


def mask_mid(mid: Any) -> str:
    s = str(mid or "")
    if not s:
        return ""
    if len(s) <= 4:
        return s[0] + "***"
    return s[:2] + "*" * min(6, len(s) - 4) + s[-2:]


class BilibiliApp:
    def __init__(
        self,
        data_dir: os.PathLike | str,
        ffmpeg: str = "ffmpeg",
        whisper_model: str = "base",
        clock: Optional[Callable[[], float]] = None,
        tools_dir: Optional[os.PathLike | str] = None,
    ):
        self.data_dir = Path(data_dir)
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self.media_dir = self.data_dir / "media"
        self.media_dir.mkdir(parents=True, exist_ok=True)
        self.tools_dir = Path(tools_dir) if tools_dir else (self.data_dir / "tools")
        self.tools_dir.mkdir(parents=True, exist_ok=True)
        self.ffmpeg = ffmpeg
        self.whisper_model = whisper_model
        self.clock = clock or time.time

        self.cookiejar = http.cookiejar.CookieJar()
        self.cookie_file = self.data_dir / "bili_cookies.json"
        self.opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(self.cookiejar))
        self._load_cookies()
        self._buvid3 = self._cookie_value("buvid3") or ""
        self.logged_in = bool(self._cookie_value("SESSDATA"))
        self.user_info: Dict[str, Any] = {}

        self._lock = threading.RLock()
        self._qr_key = ""
        self._qr_created_at = 0.0
        self._qr_image = ""

        self.feed_queue: List[Dict[str, Any]] = []
        self.feed_seen: List[str] = []
        self.current_card: Optional[Dict[str, Any]] = None
        self.feed_pn = 1
        self.feed_keyword = ""

        self.player: Optional[Dict[str, Any]] = None
        self._durl_url = ""
        self._durl_fetched_at = 0.0
        self._durl_cache_file = self.data_dir / "bili_durl_cache.json"
        self._cc_subs: List[Dict[str, Any]] = []
        self._whisper_cache: Dict[str, List[Dict[str, Any]]] = {}
        self._player_idx = 0

        self._yt_dlp_state: Dict[str, Any] = {
            "state": "idle",
            "progress": 0,
            "message": "尚未检查更新",
            "log_tail": [],
        }
        self._yt_dlp_thread: Optional[threading.Thread] = None
        self._version_cache: Tuple[float, str] = (0.0, "")
        self._latest_cache: Tuple[float, str] = (0.0, "")
        self._pw_executor = concurrent.futures.ThreadPoolExecutor(max_workers=1, thread_name_prefix="bili-pw")
        self._pw_state: Dict[str, Any] = {}

    # ------------------------------------------------------------------ HTTP
    def _headers(self, referer: str = "https://www.bilibili.com/", extra_cookie: bool = True) -> Dict[str, str]:
        h = {"User-Agent": UA, "Referer": referer, "Accept": "application/json, text/plain, */*"}
        ck = self.cookie_header() if extra_cookie else ""
        if ck:
            h["Cookie"] = ck
        return h

    def _cookie_value(self, name: str) -> str:
        for c in self.cookiejar:
            if c.name == name:
                return c.value or ""
        return ""

    def cookie_header(self) -> str:
        pairs = []
        seen = set()
        for c in self.cookiejar:
            if c.value and c.name not in seen:
                pairs.append(f"{c.name}={c.value}")
                seen.add(c.name)
        if self._buvid3 and "buvid3" not in seen:
            pairs.append(f"buvid3={self._buvid3}")
        return "; ".join(pairs)

    def _save_cookies(self) -> None:
        items = []
        for c in self.cookiejar:
            items.append({"name": c.name, "value": c.value, "domain": c.domain, "path": c.path or "/"})
        if self._buvid3 and not any(x["name"] == "buvid3" for x in items):
            items.append({"name": "buvid3", "value": self._buvid3, "domain": ".bilibili.com", "path": "/"})
        atomic_write_json(self.cookie_file, items, private=True)

    def _load_cookies(self) -> None:
        raw = read_json(self.cookie_file, [])
        if isinstance(raw, list):
            for it in raw:
                if not isinstance(it, dict) or not it.get("name") or it.get("value") is None:
                    continue
                ck = http.cookiejar.Cookie(
                    version=0,
                    name=str(it["name"]),
                    value=str(it["value"]),
                    port=None,
                    port_specified=False,
                    domain=str(it.get("domain") or ".bilibili.com"),
                    domain_specified=True,
                    domain_initial_dot=True,
                    path=str(it.get("path") or "/"),
                    path_specified=True,
                    secure=False,
                    expires=None,
                    discard=True,
                    comment=None,
                    comment_url=None,
                    rest={},
                    rfc2109=False,
                )
                self.cookiejar.set_cookie(ck)

    def _ensure_buvid(self) -> None:
        if self._buvid3 and self._cookie_value("buvid3"):
            return
        try:
            d = self._api_get("https://api.bilibili.com/x/frontend/finger/spi", timeout=6)
            b3 = ((d.get("data") or {}).get("b_3")) or ""
            if b3:
                self._buvid3 = str(b3)
                self._save_cookies()
        except Exception:
            pass

    def _api_get(self, url: str, timeout: float = 8.0, referer: str = "https://www.bilibili.com/") -> Dict[str, Any]:
        req = urllib.request.Request(url, headers=self._headers(referer=referer))
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read(4 * 1024 * 1024)
            cookies = http.cookiejar.CookieJar()
            for h in resp.headers.get_all("Set-Cookie") or []:
                # HTTPCookieProcessor isn't applied on direct urllib opener? self.opener handles it when used.
                pass
            d = json.loads(raw.decode("utf-8", errors="replace"))
        return d if isinstance(d, dict) else {}

    def _api_open(self, url: str, timeout: float = 8.0) -> Dict[str, Any]:
        req = urllib.request.Request(url, headers=self._headers())
        with self.opener.open(req, timeout=timeout) as resp:
            raw = resp.read(4 * 1024 * 1024)
        d = json.loads(raw.decode("utf-8", errors="replace"))
        return d if isinstance(d, dict) else {}

    def _pw_call(self, fn: Callable[[Any], Any], timeout: float = 35.0) -> Any:
        def runner() -> Any:
            from playwright.sync_api import sync_playwright

            st = self._pw_state
            if st.get("closed"):
                st.clear()
            if "pw" not in st:
                pw = sync_playwright().start()
                browser = pw.chromium.launch(headless=True, args=["--no-sandbox"])
                ctx = browser.new_context(user_agent=UA, viewport={"width": 1280, "height": 800})
                cookies = []
                for c in self.cookiejar:
                    cookies.append({"name": c.name, "value": c.value or "", "domain": c.domain, "path": c.path or "/"})
                if cookies:
                    try:
                        ctx.add_cookies(cookies)
                    except Exception:
                        pass
                st.update({"pw": pw, "browser": browser, "ctx": ctx, "closed": False})
            return fn(st)

        return self._pw_executor.submit(runner).result(timeout=timeout)

    # -------------------------------------------------------------- QR login
    def generate_qr(self) -> Dict[str, Any]:
        import qrcode

        now = time.time()
        if self._qr_key and self._qr_image and now - self._qr_created_at < 60:
            return {"ok": True, "qrcode_key": self._qr_key, "qr_image_data_url": self._qr_image, "expires_in": int(180 - (now - self._qr_created_at))}
        self._ensure_buvid()
        url = "https://passport.bilibili.com/x/passport-login/web/qrcode/generate"
        req = urllib.request.Request(url, headers=self._headers("https://passport.bilibili.com/login"))
        with self.opener.open(req, timeout=10) as resp:
            d = json.loads(resp.read().decode("utf-8", errors="replace"))
        if d.get("code") != 0 or not (d.get("data") or {}).get("url"):
            return {"ok": False, "code": d.get("code"), "error": "获取 B 站登录二维码失败"}
        login_url = d["data"]["url"]
        key = d["data"]["qrcode_key"]
        img = qrcode.make(login_url)
        buf = io.BytesIO()
        img.save(buf, format="PNG")
        data_url = "data:image/png;base64," + base64.b64encode(buf.getvalue()).decode("ascii")
        self._qr_key = key
        self._qr_created_at = now
        self._qr_image = data_url
        return {"ok": True, "qrcode_key": key, "qr_image_data_url": data_url, "expires_in": 180}

    def qr_status(self, qrcode_key: Optional[str] = None) -> Dict[str, Any]:
        key = qrcode_key or self._qr_key
        if not key:
            return {"ok": True, "logged_in": self.logged_in, "code": -1, "status": "no_qr", "message": "请先生成二维码"}
        url = "https://passport.bilibili.com/x/passport-login/web/qrcode/poll?qrcode_key=" + urllib.parse.quote(str(key))
        req = urllib.request.Request(url, headers=self._headers("https://passport.bilibili.com/login"))
        with self.opener.open(req, timeout=10) as resp:
            d = json.loads(resp.read().decode("utf-8", errors="replace"))
        data = d.get("data") or {}
        code = data.get("code", d.get("code"))
        if d.get("code") == 0 and code == 0:
            # Some cookies are also present in data.url query string
            q = urllib.parse.parse_qs(urllib.parse.urlsplit(str(data.get("url") or "")).query)
            for name in ("SESSDATA", "bili_jct", "DedeUserID"):
                if q.get(name):
                    val = q[name][0]
                    ck = http.cookiejar.Cookie(0, name, val, None, False, ".bilibili.com", True, True, "/", True, False, None, True, None, None, {}, False)
                    self.cookiejar.set_cookie(ck)
            self.logged_in = bool(self._cookie_value("SESSDATA")) or True
            self._save_cookies()
            info: Dict[str, Any] = {}
            try:
                nav = self._api_open("https://api.bilibili.com/x/web-interface/nav", timeout=6)
                if nav.get("code") == 0 and isinstance(nav.get("data"), dict):
                    info = nav["data"]
            except Exception:
                pass
            self.user_info = {"mid": info.get("mid") or data.get("DedeUserID") or "", "uname": clip(info.get("uname") or "B站用户", 30)}
            self._qr_key = ""
            self._qr_image = ""
            return {
                "ok": True,
                "logged_in": True,
                "code": 0,
                "status": "confirmed",
                "mid_masked": mask_mid(self.user_info.get("mid")),
                "uname": self.user_info.get("uname", "B站用户"),
            }
        status_map = {86090: "scanned", 86038: "expired", 86101: "waiting"}
        return {
            "ok": True,
            "logged_in": self.logged_in,
            "code": code,
            "status": status_map.get(code, "waiting" if code in (-1,) else "pending"),
            "message": data.get("message") or "等待扫码",
            "mid_masked": mask_mid((self.user_info or {}).get("mid")) if self.logged_in else "",
        }

    def auth_status(self) -> Dict[str, Any]:
        return {
            "logged_in": bool(self.logged_in),
            "mid_masked": mask_mid((self.user_info or {}).get("mid") or self._cookie_value("DedeUserID")) if self.logged_in else "",
            "uname": clip((self.user_info or {}).get("uname") or ("已登录" if self.logged_in else "未登录"), 30),
            "qr_pending": bool(self._qr_key),
        }

    def logout(self) -> Dict[str, Any]:
        self.cookiejar.clear()
        self.logged_in = False
        self.user_info = {}
        self._buvid3 = ""
        self._qr_key = ""
        self._qr_image = ""
        try:
            self.cookie_file.unlink(missing_ok=True)
        except OSError:
            pass
        return {"ok": True, "logged_in": False}

    # ----------------------------------------------------------------- feed
    def _card_from_view(self, v: Dict[str, Any]) -> Dict[str, Any]:
        bvid = str(v.get("bvid") or "")
        dur = float(v.get("duration") or 0)
        owner = v.get("owner") or {}
        return {
            "bvid": bvid,
            "title": clip(v.get("title") or "", 60),
            "up_name": clip(owner.get("name") or v.get("up_name") or "", 30),
            "duration_sec": int(dur) if dur else int(v.get("duration_sec") or 0),
            "pic": v.get("pic") or "",
            "cid": v.get("cid"),
            "aid": v.get("aid"),
        }

    def _popular_cards(self, pn: int = 1) -> List[Dict[str, Any]]:
        self._ensure_buvid()
        d = self._api_open(f"https://api.bilibili.com/x/web-interface/popular?ps=20&pn={int(pn)}", timeout=10)
        if d.get("code") != 0:
            raise RuntimeError(f"popular 接口返回 code={d.get('code')}")
        return [self._card_from_view(v) for v in (d.get("data") or {}).get("list", []) if v.get("bvid")]

    def _search_cards(self, keyword: str, page: int = 1) -> List[Dict[str, Any]]:
        def _search(st: Dict[str, Any]) -> Any:
            page_obj = st["ctx"].new_page()
            try:
                page_obj.goto("https://www.bilibili.com/", wait_until="domcontentloaded", timeout=20000)
                kw = json.dumps(keyword, ensure_ascii=False)
                return page_obj.evaluate(
                    f"""async () => {{
                        const r = await fetch('https://api.bilibili.com/x/web-interface/wbi/search/type?search_type=video&keyword=' + encodeURIComponent({kw}) + '&page={int(page)}', {{credentials: 'include'}});
                        return await r.json();
                    }}"""
                )
            finally:
                page_obj.close()

        result: List[Dict[str, Any]] = []
        try:
            d = self._pw_call(_search, timeout=35)
        except Exception:
            d = {}
        if not isinstance(d, dict) or d.get("code") != 0:
            url = "https://api.bilibili.com/x/web-interface/wbi/search/type?search_type=video&page=" + str(int(page)) + "&keyword=" + urllib.parse.quote_plus(keyword)
            try:
                d = self._api_open(url, timeout=10)
            except Exception:
                d = {}
        items = (((d or {}).get("data") or {}).get("result")) or []
        for it in items:
            if not isinstance(it, dict) or not it.get("bvid"):
                continue
            dur = it.get("duration")
            secs = 0
            if isinstance(dur, str) and ":" in dur:
                parts = [int(x) for x in dur.split(":") if x.isdigit()]
                secs = parts[-1] + parts[-2] * 60 if len(parts) == 2 else (parts[-1] + parts[-2] * 60 + parts[-3] * 3600 if len(parts) == 3 else 0)
            elif isinstance(dur, (int, float)):
                secs = int(dur)
            title = html_unescape(re.sub(r"<[^>]+>", "", str(it.get("title") or "")))
            result.append({
                "bvid": it["bvid"],
                "title": clip(title, 60),
                "up_name": clip(it.get("author") or it.get("upname") or "", 30),
                "duration_sec": secs,
                "pic": it.get("pic") if str(it.get("pic") or "").startswith("http") else ("https:" + str(it.get("pic"))) if it.get("pic") else "",
                "cid": None,
            })
        return result

    def _download_cover(self, card: Dict[str, Any]) -> str:
        pic = card.get("pic") or ""
        if not pic:
            return ""
        out = self.media_dir / f"cover_{card['bvid']}.jpg"
        if out.exists() and out.stat().st_size > 0:
            return str(out)
        try:
            url = pic if pic.startswith("http") else ("https:" + pic if pic.startswith("//") else pic)
            req = urllib.request.Request(url, headers={"User-Agent": UA, "Referer": "https://www.bilibili.com/"})
            with urllib.request.urlopen(req, timeout=10) as r:
                data = r.read(5 * 1024 * 1024)
            out.write_bytes(data)
            return str(out)
        except Exception:
            return ""

    def feed_refresh(self, keyword: str = "", pn: Optional[int] = None) -> Dict[str, Any]:
        with self._lock:
            try:
                if keyword:
                    self.feed_keyword = keyword
                    cards = self._search_cards(keyword, 1)
                    self.feed_pn = 1
                else:
                    self.feed_keyword = ""
                    self.feed_pn = int(pn or self.feed_pn or 1)
                    cards = self._popular_cards(self.feed_pn)
                    self.feed_pn += 1
                if not cards:
                    return {"ok": False, "code": "feed_empty", "message": "信息流为空，可稍后重试", "lines": ["信息流暂时为空", "可下拉刷新或稍后再试"]}
                self.feed_queue = cards
                self.current_card = self.feed_queue.pop(0)
                self._download_cover(self.current_card)
                return self._feed_payload("刷新热门/推荐成功" if not keyword else f"搜索「{keyword}」")
            except Exception as e:
                return {"ok": False, "code": "feed_error", "error": f"{type(e).__name__}: {e}", "message": "拉取 B 站信息流失败", "lines": ["B站信息流加载失败", "请稍后重试"]}

    def feed_next(self) -> Dict[str, Any]:
        with self._lock:
            try:
                if not self.feed_queue:
                    if self.feed_keyword:
                        self.feed_queue = self._search_cards(self.feed_keyword, 2)
                    if not self.feed_queue:
                        self.feed_queue = self._popular_cards(self.feed_pn)
                        self.feed_pn += 1
                if not self.feed_queue:
                    return {"ok": False, "code": "feed_empty", "message": "没有更多视频了"}
                self.current_card = self.feed_queue.pop(0)
                self._download_cover(self.current_card)
                return self._feed_payload("已切到下一个视频卡片（尚未播放）")
            except Exception as e:
                return {"ok": False, "code": "feed_error", "error": f"{type(e).__name__}: {e}", "message": "切换视频失败", "lines": ["切换视频失败", "请稍后重试"]}

    def search_video(self, keyword: str) -> Dict[str, Any]:
        keyword = str(keyword or "").strip()
        if not keyword:
            return {"ok": False, "code": "bad_query", "error": "keyword 不能为空"}
        with self._lock:
            try:
                cards = self._search_cards(keyword, 1)
            except Exception as e:
                return {"ok": False, "code": "search_error", "error": f"{type(e).__name__}: {e}"}
            self.feed_keyword = keyword
            self.feed_queue = cards[1:] if cards else []
            self.current_card = cards[0] if cards else None
            items = [
                {"bvid": c["bvid"], "title": c["title"], "up_name": c["up_name"], "duration_sec": c["duration_sec"]}
                for c in cards[:10]
            ]
            lines = [f"{i+1}. {c['title']} ({fmt_time(c['duration_sec'])})" for i, c in enumerate(items)]
            return {
                "ok": True,
                "keyword": clip(keyword, 50),
                "count": len(items),
                "items": items,
                "current": self.current_card,
                "lines": fit_screen_lines(lines or ["未搜到相关视频"], max_lines=10, max_chars=60),
                "note": "列表只给元数据；用 bili.open_video 打开后再按时长观看",
            }

    def _feed_payload(self, note: str) -> Dict[str, Any]:
        c = self.current_card or {}
        lines = [
            f"▶ {clip(c.get('title'), 26)}",
            f"UP: {clip(c.get('up_name'), 20)}",
            f"时长 {fmt_time(c.get('duration_sec', 0))}  ·  BV {c.get('bvid')}",
            "点播放后按真实时间推进（防秒看）",
        ]
        return {"ok": True, "video": dict(c or {}), "current": dict(c or {}), "lines": lines, "message": note}

    # ------------------------------------------------------------- video open
    def _resolve_stream(self, bvid: str) -> Tuple[Optional[int], int, str, str]:
        dur = int((self.current_card or {}).get("duration_sec") or 0)
        title = (self.current_card or {}).get("title") or bvid
        cid = (self.current_card or {}).get("cid")
        try:
            pl = self._api_open(f"https://api.bilibili.com/x/player/pagelist?bvid={urllib.parse.quote(bvid)}", timeout=10)
            arr = pl.get("data") or []
            if arr:
                cid = arr[0].get("cid")
                dur = int(arr[0].get("duration") or dur)
        except Exception:
            pass
        try:
            view = self._api_open(f"https://api.bilibili.com/x/web-interface/view?bvid={urllib.parse.quote(bvid)}", timeout=10)
            vd = view.get("data") or {}
            if vd:
                title = clip(vd.get("title") or title, 80)
                dur = int(vd.get("duration") or dur)
                if not cid:
                    pages = vd.get("pages") or []
                    if pages:
                        cid = pages[0].get("cid")
                owner = vd.get("owner") or {}
                if owner.get("name"):
                    self._view_up_name = owner["name"]
        except Exception:
            self._view_up_name = (self.current_card or {}).get("up_name", "")
        stream_url = ""
        if cid:
            pu = self._api_open(
                f"https://api.bilibili.com/x/player/playurl?bvid={urllib.parse.quote(bvid)}&cid={int(cid)}&qn=16&fnval=1",
                timeout=12,
            )
            durls = (pu.get("data") or {}).get("durl") or []
            if durls:
                stream_url = durls[0].get("url") or ""
        if not stream_url and self._durl_url and self.current_card and self.current_card.get("bvid") == bvid:
            stream_url = self._durl_url
        self._durl_url = stream_url
        self._durl_fetched_at = time.time()
        return (int(cid) if cid else None), dur, title, stream_url

    def _fetch_cc_subtitles(self, bvid: str, cid: Optional[int]) -> List[Dict[str, Any]]:
        if not cid:
            return []
        data: Dict[str, Any] = {}
        url = f"https://api.bilibili.com/x/player/v2?bvid={urllib.parse.quote(bvid)}&cid={int(cid)}"
        try:
            d = self._api_open(url, timeout=6)
            data = (d.get("data") or {}).get("subtitle") or {}
        except Exception:
            data = {}
        subs = data.get("subtitles") or []
        if not subs:
            # Try inside browser context (may carry web cookies / different anti-bot state)
            try:
                def _sub(st: Dict[str, Any]) -> Any:
                    page_obj = st["ctx"].new_page()
                    try:
                        page_obj.goto(f"https://www.bilibili.com/video/{bvid}", wait_until="domcontentloaded", timeout=20000)
                        return page_obj.evaluate(
                            f"""async () => {{
                                const r = await fetch('{url}', {{credentials: 'include'}});
                                return await r.json();
                            }}"""
                        )
                    finally:
                        page_obj.close()

                dd = self._pw_call(_sub, timeout=30)
                subs = (((dd or {}).get("data") or {}).get("subtitle") or {}).get("subtitles") or []
            except Exception:
                subs = []
        chosen = None
        for s in subs:
            lan = str(s.get("lan") or "")
            if lan.startswith("zh") or "中文" in str(s.get("lan_doc") or ""):
                chosen = s
                break
        if chosen is None and subs:
            chosen = subs[0]
        if not chosen:
            return []
        sub_url = str(chosen.get("subtitle_url") or "")
        if sub_url.startswith("//"):
            sub_url = "https:" + sub_url
        elif sub_url.startswith("http:"):
            sub_url = "https:" + sub_url[len("http:"):]
        try:
            req = urllib.request.Request(sub_url, headers={"User-Agent": UA, "Referer": "https://www.bilibili.com/"})
            with urllib.request.urlopen(req, timeout=10) as r:
                sj = json.loads(r.read(8 * 1024 * 1024).decode("utf-8", errors="replace"))
            out = []
            for row in sj.get("body") or []:
                try:
                    fr = float(row.get("from", 0))
                    to = float(row.get("to", fr))
                    txt = clip(row.get("content"), 100)
                    if txt:
                        out.append({"from": fr, "to": to, "text": txt, "content": txt})
                except Exception:
                    continue
            out.sort(key=lambda x: x["from"])
            return out
        except Exception:
            return []

    def set_subtitles(self, subs: List[Dict[str, Any]]) -> None:
        """Test hook: inject CC-style subtitle list; never returned in full."""
        cleaned = []
        for s in subs or []:
            fr = float(s.get("from", s.get("from_time", 0)))
            to = float(s.get("to", s.get("end", fr + 3)))
            txt = clip(s.get("text", s.get("content", "")), 100)
            cleaned.append({"from": fr, "to": to, "text": txt, "content": txt})
        self._cc_subs = sorted(cleaned, key=lambda x: x["from"])

    def open_video(self, bvid: Optional[str] = None) -> Dict[str, Any]:
        bvid = str(bvid or (self.current_card or {}).get("bvid") or "").strip()
        if not bvid and self.feed_queue:
            self.current_card = self.feed_queue.pop(0)
            bvid = self.current_card["bvid"]
        if not bvid:
            # auto pull one popular item if feed is empty
            r = self.feed_refresh()
            if not r.get("ok") or not self.current_card:
                return {"ok": False, "code": "no_video", "error": "没有可打开的视频"}
            bvid = self.current_card["bvid"]
        try:
            cid, dur, title, stream_url = self._resolve_stream(bvid)
            if dur <= 0:
                dur = int((self.current_card or {}).get("duration_sec") or 600)
            if not stream_url:
                return {"ok": False, "code": "no_stream", "error": "未能解析视频流地址（可能需要登录或视频受限）", "bvid": bvid}
            self._player_idx += 1
            now = float(self.clock())
            self.player = {
                "bvid": bvid,
                "cid": cid,
                "title": title,
                "duration_sec": float(dur),
                "position_sec": 0.0,
                "speed": 1.0,
                "durl_url": stream_url,
                "paused": False,
                "finished": False,
                "budget_sec": INITIAL_BUDGET,
                "last_budget_ts": now,
                "session_opened_wall_ts": now,
                "segments_done": [],
                "frame_count": 0,
            }
            if self.current_card and self.current_card.get("bvid") == bvid:
                self.current_card["cid"] = cid
                self.current_card["duration_sec"] = int(dur)
                self.current_card["title"] = title
                self._download_cover(self.current_card)
            self._cc_subs = self._fetch_cc_subtitles(bvid, cid)
            self._whisper_cache.clear()
            sub_mode = "bilibili_cc" if self._cc_subs else "whisper_on_demand"
            return {
                "ok": True,
                "bvid": bvid,
                "cid": cid,
                "title": title,
                "duration_sec": dur,
                "position_sec": 0.0,
                "speed": 1.0,
                "budget_sec": INITIAL_BUDGET,
                "subtitle_mode": sub_mode,
                "cc_subtitle_count": len(self._cc_subs),
                "lines": [
                    f"▶ {clip(title, 24)}",
                    f"00:00/{fmt_time(dur)} (1.0x) · 预算 {int(INITIAL_BUDGET)}s",
                    "已就绪：每步最多推进 20s，按现实时间回填预算",
                ],
                "note": "字幕只返回已看区间；用 bili.watch_step 推进观看",
            }
        except Exception as e:
            return {"ok": False, "code": "open_video_failed", "error": f"{type(e).__name__}: {e}", "bvid": bvid}

    def _refill_budget(self) -> float:
        p = self.player
        assert p is not None
        now = float(self.clock())
        dt = max(0.0, now - float(p.get("last_budget_ts", now)))
        p["last_budget_ts"] = now
        p["budget_sec"] = min(BUCKET_CAP, float(p.get("budget_sec", 0.0)) + dt * float(p.get("speed", 1.0)))
        return p["budget_sec"]

    def _extract_frames(self, bvid: str, stream_url: str, pos_before: float, pos_after: float) -> Dict[str, Any]:
        span = max(0.0, pos_after - pos_before)
        n = min(3, max(1, int(round(span / 4.0))))
        if span < 1.5:
            timestamps = [round(pos_after, 2)]
        else:
            timestamps = [round(pos_before + span * (i + 1) / (n + 1), 2) for i in range(n)]
        timestamps = [t for t in timestamps if pos_before - 0.01 <= t <= pos_after + 0.01][:3]
        frames: List[Dict[str, Any]] = []
        errs = 0
        for t in timestamps:
            fname = f"frame_{bvid}_{t:.2f}.jpg".replace("..", ".")
            out = self.media_dir / fname
            if not (out.exists() and out.stat().st_size > 0):
                cmd = [self.ffmpeg, "-hide_banner", "-loglevel", "error", "-y"]
                if stream_url.startswith("http"):
                    cmd += ["-headers", f"Referer: https://www.bilibili.com/video/{bvid}\r\nUser-Agent: {UA}\r\n"]
                cmd += ["-ss", f"{t:.2f}", "-i", stream_url, "-frames:v", "1", "-vf", "scale=480:-2", "-q:v", "3", str(out)]
                try:
                    subprocess.run(cmd, capture_output=True, timeout=40, check=False, creationflags=_NO_WINDOW)
                except Exception:
                    errs += 1
                    continue
            if out.exists() and out.stat().st_size > 0:
                frames.append({"t": t, "path": str(out.resolve()), "url": f"/media/{fname}"})
        sheet_url = ""
        sheet_path = ""
        if frames:
            try:
                from PIL import Image

                imgs = [Image.open(f["path"]).convert("RGB") for f in frames]
                thumb_h = 270
                resized = []
                for im in imgs:
                    w = max(1, int(im.width * thumb_h / max(1, im.height)))
                    resized.append(im.resize((w, thumb_h)))
                    im.close()
                cols = 1 if len(resized) == 1 else 2
                rows = math.ceil(len(resized) / cols)
                cell_w = max(im.width for im in resized) + 12
                canvas = Image.new("RGB", (min(960, cell_w * cols), (thumb_h + 12) * rows), (20, 20, 24))
                for i, im in enumerate(resized):
                    x = (i % cols) * cell_w + 6
                    y = (i // cols) * (thumb_h + 12) + 6
                    canvas.paste(im, (x, y))
                fname_sheet = f"sheet_{bvid}_{self._player_idx}_{int(pos_after)}.jpg"
                out_sheet = self.media_dir / fname_sheet
                canvas.save(out_sheet, format="JPEG", quality=85)
                sheet_path = str(out_sheet.resolve())
                sheet_url = f"/media/{fname_sheet}"
            except Exception:
                pass
        return {
            "frames": frames,
            "frame_paths": [f["path"] for f in frames],
            "frame_urls": [f["url"] for f in frames],
            "frame_count": len(frames),
            "frame_errors": errs,
            "sheet_path": sheet_path,
            "sheet_url": sheet_url,
        }

    def _whisper_window(self, stream_url: str, pos_before: float, pos_after: float, bvid: str) -> List[Dict[str, Any]]:
        key = f"{pos_before:.1f}-{pos_after:.1f}"
        if key in self._whisper_cache:
            return self._whisper_cache[key]
        tmp_wav = self.media_dir / f"seg_{bvid}_{abs(hash(key))}.wav"
        start = max(0.0, pos_before - 1.0)
        dur = max(2.0, pos_after - pos_before + 2.0)
        cmd = [self.ffmpeg, "-hide_banner", "-loglevel", "error", "-y"]
        if stream_url.startswith("http"):
            cmd += ["-headers", f"Referer: https://www.bilibili.com/video/{bvid}\r\nUser-Agent: {UA}\r\n"]
        cmd += ["-ss", f"{start:.2f}", "-t", f"{dur:.2f}", "-i", stream_url, "-vn", "-ac", "1", "-ar", "16000", str(tmp_wav)]
        try:
            subprocess.run(cmd, capture_output=True, timeout=60, check=False, creationflags=_NO_WINDOW)
            if not (tmp_wav.exists() and tmp_wav.stat().st_size > 100):
                return []

            def _do_transcribe() -> Any:
                with _WHISPER_RUN_LOCK:
                    model = _get_whisper_model(self.whisper_model)
                    return model.transcribe(str(tmp_wav), fp16=False, language="zh")

            result = _WHISPER_EXECUTOR.submit(_do_transcribe).result(timeout=180)
            rows: List[Dict[str, Any]] = []
            for seg in (result or {}).get("segments") or []:
                s0 = start + float(seg.get("start", 0))
                s1 = start + float(seg.get("end", s0))
                if s1 >= pos_before - 0.2 and s0 <= pos_after + 0.2:
                    txt = clip(seg.get("text"), 100)
                    if txt:
                        rows.append({"from": round(max(pos_before, s0), 2), "to": round(s1, 2), "text": txt})
            if not rows and result and str(result.get("text") or "").strip():
                rows.append({"from": round(pos_before, 2), "to": round(pos_after, 2), "text": clip(result["text"], 120)})
            self._whisper_cache[key] = rows
            return rows
        except Exception:
            return []
        finally:
            try:
                tmp_wav.unlink(missing_ok=True)
            except OSError:
                pass

    def _window_subtitles(self, stream_url: str, pos_before: float, pos_after: float, bvid: str) -> Tuple[List[Dict[str, Any]], str, str]:
        rows: List[Dict[str, Any]] = []
        mode = "none"
        if self._cc_subs:
            mode = "bilibili_cc"
            rows = [
                {"from": s["from"], "to": s["to"], "text": s["text"]}
                for s in self._cc_subs
                if pos_before <= float(s["from"]) <= pos_after + 0.5
            ][:8]
            eligible = [s for s in self._cc_subs if float(s["from"]) <= pos_after + 0.01]
            cur_rows = [s for s in eligible if float(s.get("to", s["from"] + 4)) >= pos_after - 0.05]
            current = (cur_rows[-1]["text"] if cur_rows else (eligible[-1]["text"] if eligible else ""))
        else:
            if pos_after - pos_before >= 2.0:
                rows = self._whisper_window(stream_url, pos_before, pos_after, bvid)
                mode = "whisper" if rows else "whisper_empty"
            current = rows[-1]["text"] if rows else ""
        return rows, current, mode

    def watch_step(self, seconds: float = 10) -> Dict[str, Any]:
        with self._lock:
            if not self.player:
                return {"ok": False, "code": "no_video_open", "error": "请先 bili.open_video 打开一个视频"}
            p = self.player
            self._refill_budget()
            if p.get("paused"):
                return {
                    "ok": False,
                    "code": "paused",
                    "position_sec": round(p["position_sec"], 2),
                    "budget_sec": round(p["budget_sec"], 2),
                    "message": "视频已暂停；先 bili.resume 再继续观看",
                }
            try:
                req = float(seconds)
            except Exception:
                req = 10.0
            requested = max(0.0, min(MAX_VIDEO_STEP_SEC, req))
            remaining = max(0.0, float(p["duration_sec"]) - float(p["position_sec"]))
            budget = float(p["budget_sec"])
            budget_step = math.floor(budget * 2 + 1e-9) / 2.0
            actual = min(requested, remaining, budget_step)
            speed = float(p.get("speed", 1.0))
            if actual < 1.0 and remaining >= 1.0:
                need = max(0.5, math.ceil(((1.0 - budget) / max(0.1, speed)) * 10) / 10.0)
                return {
                    "ok": False,
                    "code": "pacing_budget",
                    "required_wait_sec": round(need, 1),
                    "position_sec": round(p["position_sec"], 2),
                    "budget_sec": round(budget, 2),
                    "speed": speed,
                    "duration_sec": p["duration_sec"],
                    "message": f"防秒看限制：按 {speed:.1f}x 速度还需现实等待约 {need:.0f} 秒才能继续观看（维护层严格按时长推进）",
                    "lines": [f"⏸ {fmt_time(p['position_sec'])}/{fmt_time(p['duration_sec'])} 播放预算已用完", f"防秒看：还需现实等待约 {need:.0f} 秒"],
                }
            if actual <= 0 and remaining <= 0:
                p["finished"] = True
                return {
                    "ok": True,
                    "code": "finished",
                    "finished": True,
                    "position_sec": round(p["position_sec"], 2),
                    "duration_sec": p["duration_sec"],
                    "budget_sec": round(p["budget_sec"], 2),
                    "lines": [f"✓ 已看完 {clip(p['title'], 24)}", "可切下一个视频 bili.feed_next"],
                    "frames": [],
                    "subtitles": [],
                    "current_subtitle": "",
                    "has_more_video": False,
                }
            pos_before = float(p["position_sec"])
            pos_after = min(float(p["duration_sec"]), pos_before + actual)
            p["budget_sec"] = max(0.0, budget - actual)
            p["position_sec"] = round(pos_after, 3)
            p["segments_done"].append([round(pos_before, 2), round(pos_after, 2)])
            p["finished"] = pos_after >= float(p["duration_sec"]) - 1e-6
            stream_url = p.get("durl_url") or self._durl_url
            bvid = p["bvid"]
            title = p["title"]
            duration_sec = p["duration_sec"]
            finished = bool(p["finished"])
        # Heavy ffmpeg / Whisper work happens outside the state lock so status stays responsive.
        if time.time() - self._durl_fetched_at > 5400 and stream_url.startswith("http"):
            try:
                _, _, _, fresh = self._resolve_stream(bvid)
                stream_url = fresh or stream_url
            except Exception:
                pass
        fr = self._extract_frames(bvid, stream_url, pos_before, pos_after)
        subs, current_sub, sub_mode = self._window_subtitles(stream_url, pos_before, pos_after, bvid)
        with self._lock:
            if self.player is p:
                p["frame_count"] = int(p.get("frame_count", 0)) + int(fr["frame_count"])
                remaining_budget = round(float(p["budget_sec"]), 2)
            else:
                remaining_budget = 0.0
        lines = [
            f"▶ {clip(title, 18)}  {fmt_time(pos_after)}/{fmt_time(duration_sec)} ({speed:.1f}x)"
        ]
        lines.extend(s["text"] for s in subs[-4:])
        lines.append(f"已抽帧{fr['frame_count']}张(本区间 {pos_before:.0f}s-{pos_after:.0f}s) · 剩余预算 {remaining_budget:.1f}s")
        if fr["sheet_url"]:
            lines.append(f"本步拼图 {fr['sheet_url']}")
        result = {
            "ok": True,
            "bvid": bvid,
            "position_before": round(pos_before, 2),
            "position_sec": round(pos_after, 2),
            "duration_sec": duration_sec,
            "advanced_sec": round(pos_after - pos_before, 2),
            "requested_sec": requested,
            "speed": speed,
            "budget_sec": remaining_budget,
            "finished": finished,
            "has_more_video": not finished,
            "frames": fr["frames"],
            "frame_paths": fr["frame_paths"],
            "frame_urls": fr["frame_urls"],
            "frame_count": fr["frame_count"],
            "sheet_path": fr["sheet_path"],
            "sheet_url": fr["sheet_url"],
            "subtitles": subs,
            "subtitle_mode": sub_mode,
            "current_subtitle": clip(current_sub, 120),
            "lines": fit_screen_lines(lines, max_lines=10, max_chars=78),
        }
        if fr["sheet_url"]:
            p["last_sheet_url"] = fr["sheet_url"]
        p["current_subtitle"] = clip(current_sub, 120)
        if self.current_card and self.current_card.get("up_name"):
            p["up_name"] = self.current_card.get("up_name")
        return result

    # alias required by spec
    def advance(self, seconds: float = 10) -> Dict[str, Any]:
        return self.watch_step(seconds)

    def set_speed(self, speed: float = 1.0) -> Dict[str, Any]:
        with self._lock:
            if not self.player:
                return {"ok": False, "code": "no_video_open", "error": "尚未打开视频"}
            s = float(speed)
            if s not in (1.0, 1.5, 2.0):
                return {"ok": False, "code": "bad_speed", "error": "倍速仅支持 1.0 / 1.5 / 2.0"}
            self._refill_budget()
            self.player["speed"] = s
            return {"ok": True, "speed": s, "position_sec": round(self.player["position_sec"], 2)}

    def pause(self) -> Dict[str, Any]:
        with self._lock:
            if not self.player:
                return {"ok": False, "code": "no_video_open", "error": "尚未打开视频"}
            self._refill_budget()
            self.player["paused"] = True
            return {"ok": True, "paused": True, "position_sec": round(self.player["position_sec"], 2)}

    def resume(self) -> Dict[str, Any]:
        with self._lock:
            if not self.player:
                return {"ok": False, "code": "no_video_open", "error": "尚未打开视频"}
            self.player["last_budget_ts"] = float(self.clock())
            self.player["paused"] = False
            return {"ok": True, "paused": False, "position_sec": round(self.player["position_sec"], 2)}

    def status(self) -> Dict[str, Any]:
        p = dict(self.player) if self.player else None
        if p and not p.get("paused"):
            now = float(self.clock())
            last_ts = float(self.player.get("last_budget_ts", now)) if self.player else now
            dt = max(0.0, now - last_ts)
            p["budget_sec"] = min(BUCKET_CAP, float(p.get("budget_sec", 0.0)) + dt * float(p.get("speed", 1.0)))
        auth = self.auth_status()
        yt_ver = self.installed_yt_dlp_version()
        lines: List[str] = []
        if p:
            lines = [
                f"▶ {clip(p['title'], 22)}",
                f"{fmt_time(p['position_sec'])}/{fmt_time(p['duration_sec'])} ({p['speed']}x){' 已暂停' if p['paused'] else ''}",
                f"播放预算 {p['budget_sec']:.1f}s · {'已看完' if p['finished'] else '播放中'}",
                f"已抽帧 {p.get('frame_count', 0)} 张",
            ]
        elif self.current_card:
            lines = self._feed_payload("当前信息流卡片")["lines"]
        else:
            lines = ["哔哩哔哩", f"B站登录：{'已登录' if auth['logged_in'] else '未登录（匿名可刷热门）'}", "可用 bili.feed_next 刷视频"]
        return {
                "ok": True,
                "auth": auth,
                "logged_in": auth["logged_in"],
                "feed_card": self.current_card,
                "feed_remaining": len(self.feed_queue),
                "player": p,
                "subtitle_cached_count": len(self._cc_subs),
                "tools": {
                    "yt_dlp_version": yt_ver,
                    "installed_version": yt_ver,
                    "latest_version": self.latest_yt_dlp_version(),
                    "yt_dlp_installed": bool(yt_ver),
                    "update": self.update_tools_status(),
                },
                "lines": lines,
            }

    def screen_model(self) -> Dict[str, Any]:
        st = self.status()
        return {
            "app": "bilibili",
            "view": "player" if st.get("player") else "feed",
            "title": "哔哩哔哩 · 播放器" if st.get("player") else "哔哩哔哩",
            "lines": st["lines"][:10],
            "data": {"player": st.get("player"), "video": st.get("feed_card"), "logged_in": st.get("logged_in")},
        }

    def view_model(self) -> Dict[str, Any]:
        st = self.status()
        p = st.get("player") or {}
        bvid = p.get("bvid") or (st.get("feed_card") or {}).get("bvid") or ""
        cover_name = f"cover_{bvid}.jpg" if bvid else ""
        cover_url = f"/media/{cover_name}" if cover_name and (self.media_dir / cover_name).exists() else ""
        video_info = None
        if p:
            video_info = {"bvid": p.get("bvid"), "title": p.get("title"), "up_name": p.get("up_name") or "", "duration_sec": p.get("duration_sec")}
        else:
            video_info = st.get("feed_card")
        return {
            "view": "player" if p else "feed",
            "player": {
                "bvid": p.get("bvid"),
                "title": p.get("title"),
                "position_sec": p.get("position_sec"),
                "duration_sec": p.get("duration_sec"),
                "speed": p.get("speed"),
                "paused": p.get("paused"),
                "finished": p.get("finished"),
                "budget_sec": round(float(p.get("budget_sec") or 0), 1),
                "current_subtitle": p.get("current_subtitle") or "",
            } if p else None,
            "position_sec": p.get("position_sec", 0.0),
            "duration_sec": p.get("duration_sec", 0.0) or (video_info or {}).get("duration_sec", 0.0),
            "speed": p.get("speed", 1.0),
            "paused": bool(p.get("paused")) if p else False,
            "finished": bool(p.get("finished")) if p else False,
            "current_subtitle": p.get("current_subtitle") or "",
            "sheet_url": p.get("last_sheet_url") or "",
            "cover_url": cover_url,
            "up_name": p.get("up_name") or (video_info or {}).get("up_name") or "",
            "video": video_info,
            "auth": st.get("auth"),
            "note": "初始有 20 秒观看预算；之后按真实时间与倍速回填，不能秒看完",
            "lines": st["lines"][:10],
        }

    # -------------------------------------------------------------- yt-dlp
    def yt_dlp_path(self) -> Path:
        return self.tools_dir / ("yt-dlp.exe" if os.name == "nt" else "yt-dlp")

    def installed_yt_dlp_version(self) -> str:
        exe = self.yt_dlp_path()
        if not exe.exists():
            return ""
        now = time.time()
        if self._version_cache[1] and now - self._version_cache[0] < 3600:
            return self._version_cache[1]
        try:
            r = subprocess.run([str(exe), "--version"], capture_output=True, text=True, timeout=5, check=False, creationflags=_NO_WINDOW)
            ver = (r.stdout or "").strip().splitlines()[0].strip() if r.stdout else ""
            self._version_cache = (now, ver)
            return ver
        except Exception:
            return self._version_cache[1] or ""

    def latest_yt_dlp_version(self) -> str:
        now = time.time()
        if self._latest_cache[0] and now - self._latest_cache[0] < (600 if self._latest_cache[1] else 60):
            return self._latest_cache[1]
        try:
            req = urllib.request.Request("https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest", headers={"User-Agent": UA, "Accept": "application/vnd.github+json"})
            with urllib.request.urlopen(req, timeout=3) as r:
                d = json.loads(r.read(2 * 1024 * 1024).decode("utf-8", errors="replace"))
            tag = str(d.get("tag_name") or "")
            self._latest_cache = (now, tag)
            return tag
        except Exception:
            self._latest_cache = (now, self._latest_cache[1] or "")
            return self._latest_cache[1] or ""

    def update_tools_status(self) -> Dict[str, Any]:
        st = dict(self._yt_dlp_state)
        st["log_tail"] = list(st.get("log_tail", []))[-6:]
        return st

    def _set_update_state(self, state: str, progress: int, message: str, log_line: Optional[str] = None) -> None:
        st = self._yt_dlp_state
        st.update({"state": state, "progress": int(progress), "message": message, "updated_at": time.time()})
        if log_line:
            tail = list(st.get("log_tail") or [])
            tail.append(clip(log_line, 140))
            st["log_tail"] = tail[-10:]

    def _download_yt_dlp(self, dest: Path, progress_base: int = 10, progress_span: int = 80) -> None:
        api = "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest"
        req = urllib.request.Request(api, headers={"User-Agent": UA, "Accept": "application/vnd.github+json"})
        with urllib.request.urlopen(req, timeout=20) as r:
            meta = json.loads(r.read(4 * 1024 * 1024).decode("utf-8", errors="replace"))
        asset = next((a for a in meta.get("assets") or [] if a.get("name") == "yt-dlp.exe"), None)
        if not asset:
            raise RuntimeError("GitHub latest release 中未找到 yt-dlp.exe")
        dl_url = asset["browser_download_url"]

        def cb(done: int, total: int) -> None:
            pct = progress_base + int(progress_span * min(1.0, done / total)) if total > 0 else progress_base
            self._set_update_state("downloading", min(90, pct), f"下载 yt-dlp 中 {done / 1048576:.2f}MB")

        stream_download(
            dl_url,
            dest,
            headers={"User-Agent": UA},
            progress_cb=cb,
            chunk_size=65536,
            socket_timeout=20.0,
            total_timeout=120.0,
            retries=2,
            min_bytes=1024 * 1024,
        )

    def _update_worker(self) -> None:
        exe = self.yt_dlp_path()
        try:
            if not exe.exists():
                self._set_update_state("downloading", 5, "未检测到 yt-dlp，开始下载最新版")
                self._download_yt_dlp(exe)
            else:
                self._set_update_state("updating", 10, "运行 yt-dlp -U 自更新")
                r = subprocess.run([str(exe), "-U"], capture_output=True, text=True, timeout=240, check=False, creationflags=_NO_WINDOW)
                out = ((r.stdout or "") + "\n" + (r.stderr or "")).strip()
                for line in out.splitlines()[-4:]:
                    self._set_update_state("updating", 60, "yt-dlp -U 输出", line)
                if r.returncode != 0:
                    self._set_update_state("downloading", 25, "自更新返回非零，回退重新下载最新 yt-dlp.exe")
                    self._download_yt_dlp(exe, 25, 65)
            self._version_cache = (0.0, "")
            ver = self.installed_yt_dlp_version()
            self._set_update_state("done", 100, f"yt-dlp 就绪 {ver or '已安装'}")
        except Exception as e:
            self._set_update_state("error", 100, f"更新失败：{type(e).__name__}: {clip(str(e), 120)}", clip(str(e), 140))

    def update_tools(self) -> Dict[str, Any]:
        with self._lock:
            if self._yt_dlp_thread and self._yt_dlp_thread.is_alive():
                return {"ok": True, "started": False, "update": self.update_tools_status()}
            self._yt_dlp_state.update({"state": "downloading", "progress": 1, "message": "准备更新 yt-dlp", "log_tail": []})
            self._yt_dlp_thread = threading.Thread(target=self._update_worker, name="bili-ytdlp-update", daemon=True)
            self._yt_dlp_thread.start()
            return {"ok": True, "started": True, "update": self.update_tools_status()}


def html_unescape(s: str) -> str:
    import html as _html

    return _html.unescape(s)
