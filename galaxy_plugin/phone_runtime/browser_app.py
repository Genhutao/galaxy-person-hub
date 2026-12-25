"""Simulated phone browser with strict search -> batch -> screen paging state machine."""
from __future__ import annotations

import base64

import concurrent.futures
import html
import ipaddress
import json
import re
import socket
import threading
import time
import urllib.parse
import urllib.request
from html.parser import HTMLParser
from typing import Any, Callable, Dict, List, Optional, Tuple

from .compat import (
    MAX_PAGE_SCREEN_LINES,
    MAX_PAGE_TEXT_CHARS,
    MAX_RESULTS_PER_PUSH,
    MAX_SCREEN_LINES,
    clip,
    fit_screen_lines,
)

UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)
PAGE_LINE_CHARS = 66
PAGE_CHAR_BUDGET = 920


class _BingParser(HTMLParser):
    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.b_depth = 0
        self.in_h2 = False
        self.in_a = False
        self.in_snip = False
        self.cur: Optional[Dict[str, str]] = None
        self.items: List[Dict[str, str]] = []

    def handle_starttag(self, tag: str, attrs: List[Tuple[str, Optional[str]]]) -> None:
        ad = dict(attrs)
        cls = (ad.get("class") or "").split()
        if tag == "li" and "b_algo" in cls and self.b_depth == 0:
            self.b_depth = 1
            self.cur = {"title": "", "url": "", "snippet": ""}
            self.in_h2 = self.in_a = self.in_snip = False
            return
        if not self.b_depth or self.cur is None:
            return
        if tag == "li":
            self.b_depth += 1
        if tag == "h2":
            self.in_h2 = True
        elif tag == "a" and self.in_h2:
            self.in_a = True
            if ad.get("href"):
                self.cur["url"] = ad["href"] or ""
        if tag == "p" or "b_caption" in cls:
            self.in_snip = True

    def handle_endtag(self, tag: str) -> None:
        if not self.b_depth:
            return
        if tag == "a":
            self.in_a = False
        if tag == "h2":
            self.in_h2 = False
        if tag == "p":
            self.in_snip = False
        if tag == "li":
            self.b_depth -= 1
            if self.b_depth == 0 and self.cur is not None:
                if self.cur.get("title") and self.cur.get("url"):
                    self.items.append(self.cur)
                self.cur = None

    def handle_data(self, data: str) -> None:
        if not self.b_depth or self.cur is None:
            return
        if self.in_a:
            self.cur["title"] += data
        elif self.in_snip and not self.in_h2:
            self.cur["snippet"] += " " + data


class _DDGParser(HTMLParser):
    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.mode = ""
        self.href = ""
        self.buf = ""
        self.items: List[Dict[str, str]] = []
        self._cur: Dict[str, str] = {}

    def handle_starttag(self, tag: str, attrs: List[Tuple[str, Optional[str]]]) -> None:
        ad = dict(attrs)
        cls = (ad.get("class") or "").split()
        if tag == "a" and "result__a" in cls:
            self.mode = "title"
            self.href = ad.get("href") or ""
            self.buf = ""
            self._cur = {"url": self.href, "title": "", "snippet": ""}
        elif "result__snippet" in cls:
            self.mode = "snippet"
            self.buf = ""

    def handle_data(self, data: str) -> None:
        if self.mode:
            self.buf += data

    def handle_endtag(self, tag: str) -> None:
        if self.mode == "title" and tag == "a":
            self._cur["title"] = self.buf.strip()
            self.items.append(self._cur)
            self.mode = ""
        elif self.mode == "snippet" and tag in ("a", "div", "td", "span"):
            if self.items and not self.items[-1].get("snippet"):
                self.items[-1]["snippet"] = self.buf.strip()
            self.mode = ""


def _ddg_unwrap(url: str) -> str:
    try:
        parsed = urllib.parse.urlsplit(url)
        if "duckduckgo.com" in (parsed.hostname or "") and parsed.path.startswith("/l/"):
            qs = urllib.parse.parse_qs(parsed.query)
            if qs.get("uddg"):
                return urllib.parse.unquote(qs["uddg"][0])
    except Exception:
        pass
    return url



def _bing_unwrap(url: str) -> str:
    try:
        p = urllib.parse.urlsplit(url)
        if p.hostname and p.hostname.lower().endswith("bing.com") and p.path.lower().startswith("/ck/"):
            qs = urllib.parse.parse_qs(p.query)
            u = (qs.get("u") or [None])[0]
            if u:
                t = u[2:] if u.startswith("a1") else u
                t += "=" * (-len(t) % 4)
                dec = base64.urlsafe_b64decode(t.encode("ascii")).decode("utf-8", errors="replace")
                if dec.startswith("http"):
                    return dec
    except Exception:
        pass
    return url

def normalize_result(item: Dict[str, Any]) -> Optional[Dict[str, str]]:
    url = str(item.get("url") or item.get("href") or "").strip()
    url = _bing_unwrap(_ddg_unwrap(url))
    title = clip(html.unescape(re.sub(r"<[^>]+>", " ", str(item.get("title") or ""))), 60)
    snippet = clip(html.unescape(re.sub(r"<[^>]+>", " ", str(item.get("snippet") or ""))), 70)
    if not title or not re.match(r"^https?://[^\s]+$", url):
        return None
    return {"title": title, "url": url, "snippet": snippet}


def domain_of(url: str) -> str:
    return (urllib.parse.urlsplit(url).hostname or "").removeprefix("www.")


def check_url_allowed(url: str, allow_local: bool = False) -> Tuple[bool, str]:
    try:
        p = urllib.parse.urlsplit(url)
        if p.scheme not in ("http", "https") or not p.hostname:
            return False, "仅允许 http/https URL"
        infos = socket.getaddrinfo(p.hostname, p.port or (443 if p.scheme == "https" else 80), type=socket.SOCK_STREAM)
        if not infos:
            return False, "域名无法解析"
        for info in infos:
            ip_str = info[4][0]
            ip = ipaddress.ip_address(ip_str)
            if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped:
                ip = ip.ipv4_mapped
            bad = (
                ip.is_private
                or ip.is_loopback
                or ip.is_link_local
                or ip.is_multicast
                or ip.is_reserved
                or ip.is_unspecified
            )
            if bad and not allow_local:
                return False, f"SSRF 防护：目标地址 {ip_str} 属于内网/本机/保留地址"
        return True, ""
    except Exception as e:
        return False, f"URL 安全校验失败: {type(e).__name__}"


def _strip_html_text(raw: str) -> Tuple[str, str]:
    raw = re.sub(r"(?is)<script.*?>.*?</script>", " ", raw)
    raw = re.sub(r"(?is)<style.*?>.*?</style>", " ", raw)
    raw = re.sub(r"(?is)<noscript.*?>.*?</noscript>", " ", raw)
    m = re.search(r"(?is)<title[^>]*>(.*?)</title>", raw)
    title = html.unescape(re.sub(r"\s+", " ", m.group(1))).strip() if m else ""
    text = re.sub(r"(?s)<[^>]+>", "\n", raw)
    text = html.unescape(text)
    paras = [re.sub(r"\s+", " ", p).strip() for p in text.splitlines()]
    text = "\n".join(p for p in paras if len(p) >= 2)
    return clip(title, 120), text


def build_screens(text: str, line_chars: int = PAGE_LINE_CHARS) -> List[List[str]]:
    lines: List[str] = []
    for para in re.split(r"[\r\n]+", text or ""):
        para = re.sub(r"\s+", " ", para).strip()
        if not para:
            continue
        while para:
            chunk = para[:line_chars]
            if len(para) > line_chars:
                # prefer breaking at punctuation or space
                cut = max(chunk.rfind("。"), chunk.rfind("，"), chunk.rfind(" "), chunk.rfind("；"))
                if cut >= line_chars // 2:
                    chunk = para[: cut + 1]
            lines.append(chunk.strip())
            para = para[len(chunk) :].strip()
    if not lines:
        lines = ["（页面正文为空或暂时无法提取文字）"]
    screens: List[List[str]] = []
    cur: List[str] = []
    used = 0
    for line in lines:
        if len(cur) >= MAX_PAGE_SCREEN_LINES or (cur and used + len(line) > PAGE_CHAR_BUDGET):
            screens.append(cur)
            cur = []
            used = 0
        cur.append(line)
        used += len(line)
    if cur:
        screens.append(cur)
    return screens


class BrowserApp:
    """Search results cache (max 50) and paged article reader."""

    def __init__(self, allow_local: bool = False):
        self.allow_local = bool(allow_local)
        self._lock = threading.RLock()
        self.query = ""
        self.results: List[Dict[str, str]] = []
        self.cursor_offset = 0
        self.cursor = 0  # alias
        self._pages_fetched = 1
        self._view = "home"
        self._screens: List[List[str]] = []
        self._page_meta: Dict[str, Any] = {}
        self._page_id_seq = 0
        self._pw_executor = concurrent.futures.ThreadPoolExecutor(max_workers=1, thread_name_prefix="phone-browser-pw")
        self._pw_state: Dict[str, Any] = {}

    def _pw_call(self, fn: Callable[[Any], Any], timeout: float = 30.0) -> Any:
        def runner() -> Any:
            from playwright.sync_api import sync_playwright

            st = self._pw_state
            if st.get("closed"):
                st.clear()
            if "pw" not in st:
                pw = sync_playwright().start()
                browser = pw.chromium.launch(headless=True, args=["--no-sandbox"])
                ctx = browser.new_context(user_agent=UA, viewport={"width": 900, "height": 800})
                st.update({"pw": pw, "browser": browser, "ctx": ctx, "closed": False})
            return fn(st)

        fut = self._pw_executor.submit(runner)
        return fut.result(timeout=timeout)

    def _fetch_search_engine(self, query: str, page: int = 1) -> List[Dict[str, str]]:
        found: List[Dict[str, str]] = []
        # 1) Bing HTML
        try:
            q = urllib.parse.quote_plus(query)
            url = f"https://www.bing.com/search?q={q}&count=30&setlang=zh-hans&first={(page - 1) * 30 + 1}"
            req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept-Language": "zh-CN,zh;q=0.9"})
            with urllib.request.urlopen(req, timeout=12) as resp:
                raw = resp.read(2 * 1024 * 1024).decode("utf-8", errors="ignore")
            parser = _BingParser()
            parser.feed(raw)
            for it in parser.items:
                n = normalize_result(it)
                if n:
                    found.append(n)
        except Exception:
            found = []
        # 2) DuckDuckGo fallback / supplement
        if len(found) < MAX_RESULTS_PER_PUSH:
            try:
                q = urllib.parse.quote_plus(query)
                url = f"https://html.duckduckgo.com/html/?q={q}"
                req = urllib.request.Request(url, headers={"User-Agent": UA})
                with urllib.request.urlopen(req, timeout=10) as resp:
                    raw = resp.read(1024 * 1024).decode("utf-8", errors="ignore")
                dp = _DDGParser()
                dp.feed(raw)
                for it in dp.items:
                    n = normalize_result(it)
                    if n:
                        found.append(n)
            except Exception:
                pass
        # 3) Playwright Bing fallback if network returned an anti-bot shell
        if len(found) < MAX_RESULTS_PER_PUSH:
            try:
                q = urllib.parse.quote_plus(query)
                url = f"https://www.bing.com/search?q={q}&count=30&setlang=zh-hans"

                def _grab(st: Dict[str, Any]) -> List[Dict[str, str]]:
                    page_obj = st["ctx"].new_page()
                    try:
                        page_obj.goto(url, wait_until="domcontentloaded", timeout=20000)
                        return page_obj.evaluate(
                            """() => Array.from(document.querySelectorAll('li.b_algo')).map(li => {
                                const a = li.querySelector('h2 a');
                                const p = li.querySelector('.b_caption p, p');
                                return a ? {title: a.innerText, url: a.href, snippet: p ? p.innerText : ''} : null;
                            }).filter(Boolean).slice(0, 30)"""
                        )
                    finally:
                        page_obj.close()

                items = self._pw_call(_grab, timeout=28)
                for it in items or []:
                    n = normalize_result(it)
                    if n:
                        found.append(n)
            except Exception:
                pass
        # deduplicate by URL and domain+title
        dedup: List[Dict[str, str]] = []
        seen = set()
        for it in found:
            key = it["url"].split("#")[0]
            if key in seen:
                continue
            seen.add(key)
            dedup.append(it)
        return dedup[:50]

    def inject_results(self, items: List[Dict[str, Any]], query: str = "injected", reset_cursor: bool = True) -> None:
        """Test / offline helper: inject candidate URLs without calling external search."""
        clean = [n for n in (normalize_result(x) for x in items) if n is not None][:50]
        with self._lock:
            self.query = query
            self.results = clean
            if reset_cursor:
                self.cursor_offset = 0
                self.cursor = 0
            self._pages_fetched = max(1, (len(clean) + 29) // 30)
            self._view = "results"

    def set_results(self, items: List[Dict[str, Any]], query: str = "injected") -> None:
        self.inject_results(items, query=query)

    def _current_batch(self) -> List[Dict[str, str]]:
        batch = self.results[self.cursor_offset : self.cursor_offset + MAX_RESULTS_PER_PUSH]
        return [
            {
                "rank": self.cursor_offset + i + 1,
                "title": clip(it["title"], 60),
                "domain": domain_of(it["url"]),
                "snippet": clip(it.get("snippet", ""), 50),
                "has_more_results": (self.cursor_offset + MAX_RESULTS_PER_PUSH) < len(self.results),
            }
            for i, it in enumerate(batch)
        ]

    def _results_payload(self, extra: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        batch = self._current_batch()
        lines = fit_screen_lines([f"{it['rank']}. {it['title']}" for it in batch], max_lines=MAX_RESULTS_PER_PUSH, max_chars=75)
        payload: Dict[str, Any] = {
            "ok": True,
            "query": clip(self.query, 80),
            "cursor_offset": self.cursor_offset,
            "batch_page": (self.cursor_offset // MAX_RESULTS_PER_PUSH) + 1,
            "page": (self.cursor_offset // MAX_RESULTS_PER_PUSH) + 1,
            "results": batch,
            "count": len(batch),
            "has_more_results": (self.cursor_offset + MAX_RESULTS_PER_PUSH) < len(self.results) and self.cursor_offset + MAX_RESULTS_PER_PUSH < 50,
            "at_end": (self.cursor_offset + MAX_RESULTS_PER_PUSH) >= min(len(self.results), 50),
            "lines": lines,
            "note": "每次只推送 10 条标题；可 browser.scroll_results 往下滑或 browser.open_result 点开第 N 条",
        }
        if extra:
            payload.update(extra)
        return payload

    def search(self, query: str, page: int = 1) -> Dict[str, Any]:
        query = str(query or "").strip()
        if not query:
            return {"ok": False, "code": "bad_query", "error": "query 不能为空"}
        page = max(1, min(int(page or 1), 5))
        offset = (page - 1) * MAX_RESULTS_PER_PUSH
        with self._lock:
            if not self.results or self.query != query:
                self.query = query
                self.results = self._fetch_search_engine(query, 1)[:50]
                self._pages_fetched = 1
            target_count = min(50, offset + MAX_RESULTS_PER_PUSH)
            while len(self.results) < target_count and self._pages_fetched < 3:
                next_page = self._pages_fetched + 1
                new_items = self._fetch_search_engine(query, next_page)
                self._pages_fetched = next_page
                seen = {x["url"] for x in self.results}
                added = 0
                for it in new_items:
                    if it["url"] not in seen and len(self.results) < 50:
                        self.results.append(it)
                        seen.add(it["url"])
                        added += 1
                if added == 0:
                    break
            self.cursor_offset = min(offset, max(0, (max(1, len(self.results)) - 1) // 10 * 10)) if self.results else 0
            self.cursor = self.cursor_offset
            self._view = "results"
            if not self.results:
                return {
                    "ok": False,
                    "code": "no_results",
                    "query": clip(query, 80),
                    "results": [],
                    "items": [],
                    "lines": ["未找到可用搜索结果", "换个更精确的关键词试试"],
                    "has_more_results": False,
                    "message": "未找到搜索结果，请换关键词重试",
                }
            extra = {}
            if self.cursor_offset >= 40:
                extra["notice"] = "最多缓存前 50 条候选；如需更多请换更精确关键词"
            return self._results_payload(extra)

    def scroll_results(self) -> Dict[str, Any]:
        with self._lock:
            if not self.results:
                return {"ok": False, "code": "no_results", "results": [], "lines": ["当前没有搜索结果，请先 browser.search"], "has_more_results": False}
            next_off = self.cursor_offset + MAX_RESULTS_PER_PUSH
            if next_off < len(self.results) and next_off < 50:
                self.cursor_offset = next_off
            elif next_off < 50 and len(self.results) < 50 and self._pages_fetched < 3:
                self._pages_fetched += 1
                more = self._fetch_search_engine(self.query, self._pages_fetched)
                seen = {x["url"] for x in self.results}
                for it in more:
                    if it["url"] not in seen and len(self.results) < 50:
                        self.results.append(it)
                        seen.add(it["url"])
                if next_off < len(self.results):
                    self.cursor_offset = next_off
                else:
                    return self._results_payload({"has_more_results": False, "note": "已经到底了（最多 50 条候选），换个更精确关键词试试"})
            else:
                return self._results_payload({"has_more_results": False, "note": "已经到底（最多 5 批 50 条），换个更精确关键词试试"})
            self.cursor = self.cursor_offset
            self._view = "results"
            return self._results_payload()

    def scroll_up_results(self) -> Dict[str, Any]:
        with self._lock:
            self.cursor_offset = max(0, self.cursor_offset - MAX_RESULTS_PER_PUSH)
            self.cursor = self.cursor_offset
            self._view = "results"
            return self._results_payload()

    def _fetch_page_content(self, url: str) -> Tuple[str, str, str]:
        title, text, method = "", "", "urllib"
        try:
            def _read(st: Dict[str, Any]) -> Dict[str, str]:
                page_obj = st["ctx"].new_page()
                try:
                    page_obj.goto(url, wait_until="domcontentloaded", timeout=20000)
                    body = page_obj.inner_text("body", timeout=5000)
                    ttl = page_obj.title()
                    # paragraphs give cleaner segmentation when available
                    paras = page_obj.evaluate(
                        "() => Array.from(document.querySelectorAll('article p, main p, .content p, p')).map(p => p.innerText.trim()).filter(s => s.length >= 12).slice(0, 300)"
                    )
                    return {"title": ttl or "", "text": "\n".join(paras) if paras and sum(map(len, paras)) > 500 else body}
                finally:
                    page_obj.close()

            d = self._pw_call(_read, timeout=28)
            title, text, method = d.get("title", ""), d.get("text", ""), "playwright"
        except Exception:
            title, text, method = "", "", "urllib"
        if len(text.strip()) < 80:
            try:
                req = urllib.request.Request(url, headers={"User-Agent": UA})
                with urllib.request.urlopen(req, timeout=15) as resp:
                    raw = resp.read(3 * 1024 * 1024).decode("utf-8", errors="ignore")
                t2, text2 = _strip_html_text(raw)
                if len(text2) > len(text):
                    text, method = text2, "urllib"
                if not title:
                    title = t2
            except Exception as e:
                if not text:
                    raise RuntimeError(f"网页读取失败: {type(e).__name__}") from e
        text = re.sub(r"\n{3,}", "\n\n", text or "").strip()[:120000]
        return clip(title or domain_of(url), 120), text, method

    def open_result(self, index: int = 1, allow_local: bool = False, actor: str = "human") -> Dict[str, Any]:
        with self._lock:
            batch = self.results[self.cursor_offset : self.cursor_offset + MAX_RESULTS_PER_PUSH]
            try:
                idx = int(index)
            except Exception:
                return {"ok": False, "code": "bad_index", "error": "index 必须是当前批次中的序号 1..10"}
            if idx < 1 or idx > len(batch):
                return {"ok": False, "code": "bad_index", "error": f"index 超出当前批次范围（1..{len(batch)}）"}
            chosen = batch[idx - 1]
            url = chosen["url"]
            permit_local = bool(allow_local) and actor == "human"
        ok, why = check_url_allowed(url, allow_local=permit_local)
        if not ok:
            return {"ok": False, "code": "ssrf_blocked", "error": why, "url": url}
        try:
            title, text, method = self._fetch_page_content(url)
        except Exception as e:
            return {"ok": False, "code": "open_failed", "error": str(e)[:160], "url": url}
        screens = build_screens(text)
        with self._lock:
            self._page_id_seq += 1
            page_id = f"page_{self._page_id_seq}"
            self._screens = screens
            self._page_meta = {"page_id": page_id, "url": url, "title": title, "method": method, "total_chars": len(text)}
            self._view = "page"
            return self._page_payload()

    def _page_payload(self) -> Dict[str, Any]:
        idx = int(self._page_meta.get("screen_index", 0))
        total = max(1, len(self._screens))
        lines = fit_screen_lines(self._screens[idx] if self._screens else [], max_lines=MAX_PAGE_SCREEN_LINES, max_chars=78, max_total_chars=PAGE_CHAR_BUDGET)
        has_more = idx + 1 < total
        note = (
            f"只显示第{idx + 1}/{total}屏内容（非全文），可 browser.scroll_page 往下滑"
            if has_more
            else f"已到最后一屏（第{total}/{total}屏），可 browser.back_to_results 返回列表"
        )
        return {
            "ok": True,
            "page_id": self._page_meta.get("page_id"),
            "url": self._page_meta.get("url"),
            "title": clip(self._page_meta.get("title"), 80),
            "screen_index": idx,
            "screen_count": total,
            "lines": lines,
            "has_more": has_more,
            "note": note,
            "truncated_to_screen": True,
        }

    def scroll_page(self) -> Dict[str, Any]:
        with self._lock:
            if not self._screens:
                return {"ok": False, "code": "no_open_page", "message": "请先 browser.open_result 打开搜索结果"}
            idx = int(self._page_meta.get("screen_index", 0))
            if idx + 1 < len(self._screens):
                self._page_meta["screen_index"] = idx + 1
            return self._page_payload()

    def back_to_results(self) -> Dict[str, Any]:
        with self._lock:
            self._screens = []
            self._page_meta = {}
            self._view = "results"
            return self._results_payload()

    def close(self) -> Dict[str, Any]:
        with self._lock:
            self._view = "home"
            self._screens = []
            self._page_meta = {}
        return {"ok": True, "closed": True, "view": "home"}

    def close_browser(self) -> None:
        def _close(st: Dict[str, Any]) -> None:
            try:
                st.get("ctx") and st["ctx"].close()
            except Exception:
                pass
            try:
                st.get("browser") and st["browser"].close()
            except Exception:
                pass
            try:
                st.get("pw") and st["pw"].stop()
            except Exception:
                pass
            st["closed"] = True

        try:
            self._pw_call(_close, timeout=10)
        except Exception:
            pass

    def screen_model(self) -> Dict[str, Any]:
        with self._lock:
            if self._view == "page" and self._screens:
                p = self._page_payload()
                return {"app": "browser", "view": "page", "title": p["title"], "lines": p["lines"], "data": {k: p[k] for k in ("page_id", "screen_index", "screen_count", "has_more")}}
            if self._view == "results" and self.results:
                r = self._results_payload()
                return {"app": "browser", "view": "results", "title": f"搜索：{clip(self.query, 20)}", "lines": r["lines"], "data": {"cursor_offset": self.cursor_offset, "count": r["count"], "has_more_results": r["has_more_results"]}}
            return {"app": "browser", "view": "home", "title": "手机浏览器", "lines": ["输入关键词开始搜索", "搜索结果每次只显示 10 条标题", "网页正文按屏分页，不会一次给全文"], "data": {}}

    def view_model(self) -> Dict[str, Any]:
        m = self.screen_model()
        out: Dict[str, Any] = {"view": m["view"], "title": m["title"], "lines": m["lines"]}
        out.update(m.get("data") or {})
        if m["view"] == "results":
            out["items"] = self._current_batch()
        return out
