"""Galaxy Phone Runtime compatibility layer primitives.

Contains hard screen limits, app manifests, notification models, Hub HTTP client,
and maintenance tool-run auditing.  All secrets are kept out of logs and JSONL.
"""
from __future__ import annotations

import collections
import dataclasses
import json
import os
import re
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Deque, Dict, Iterable, List, Optional

MAX_SCREEN_LINES = 12
MAX_LINE_CHARS = 80
MAX_PAGE_TEXT_CHARS = 1100
MAX_RESULTS_PER_PUSH = 10
MAX_PAGE_SCREEN_LINES = 10
EXECUTED_BY = "maintenance.phone_runtime"

LIMITS = {
    "max_screen_lines": MAX_SCREEN_LINES,
    "max_line_chars": MAX_LINE_CHARS,
    "max_page_text_chars": MAX_PAGE_TEXT_CHARS,
    "results_per_push": MAX_RESULTS_PER_PUSH,
    "max_page_screen_lines": MAX_PAGE_SCREEN_LINES,
    "max_video_step_sec": 20,
    "pacing": "real_time_budget",
}

_SECRET_RE = re.compile(
    r"(?i)(SESSDATA|bili_jct|access_token|accessToken|token|password|cookie)\s*[:=]\s*[^\s,;&]+"
)
_BEARER_RE = re.compile(r"(?i)Bearer\s+[A-Za-z0-9._~+/=-]+")


class DownloadInterruptedError(RuntimeError):
    """Raised when a binary download stalls/times out or fails size verification."""


def stream_download(
    url: str,
    dest: os.PathLike | str,
    headers: Optional[Dict[str, str]] = None,
    progress_cb: Optional[Any] = None,
    chunk_size: int = 65536,
    socket_timeout: float = 20.0,
    total_timeout: float = 120.0,
    retries: int = 2,
    min_bytes: int = 1,
) -> Dict[str, Any]:
    """Resilient binary download for unreliable local HTTP proxies.

    - read1(64KB) per socket read (does not aggregate small trickles forever)
    - per-socket timeout `socket_timeout`, hard wall-clock budget `total_timeout`
    - up to `retries` retries after transient failures (never retries HTTP 4xx other than 408/429)
    - Content-Length (if provided) and min_bytes verified; partial .part always removed;
      `dest` is only atomically replaced after a complete download.
    """
    dest_p = Path(dest)
    dest_p.parent.mkdir(parents=True, exist_ok=True)
    part = dest_p.with_name(dest_p.name + f".part.{os.getpid()}")
    last_err: Optional[BaseException] = None
    attempts = max(1, int(retries) + 1)
    tried = 0

    for attempt in range(attempts):
        tried = attempt + 1
        started = time.monotonic()
        done = 0
        expected: Optional[int] = None
        resp = None
        try:
            req = urllib.request.Request(url, headers=headers or {"User-Agent": "galaxy-phone-runtime/1.0"})
            resp = urllib.request.urlopen(req, timeout=socket_timeout)
            hdr_len = resp.headers.get("Content-Length") if getattr(resp, "headers", None) is not None else None
            if hdr_len:
                try:
                    expected = int(hdr_len)
                except (TypeError, ValueError):
                    expected = None
            reader = getattr(resp, "read1", None) or resp.read
            with part.open("wb") as f:
                while True:
                    elapsed = time.monotonic() - started
                    if elapsed > total_timeout:
                        raise DownloadInterruptedError(f"单文件下载超过总时限 {total_timeout:.0f}s（已下载 {done} 字节）")
                    chunk = reader(chunk_size)
                    if not chunk:
                        break
                    f.write(chunk)
                    done += len(chunk)
                    if progress_cb:
                        progress_cb(done, expected or 0)
                f.flush()
            # Check post-loop wall time as well (in case last read consumed remaining budget)
            if time.monotonic() - started > total_timeout:
                raise DownloadInterruptedError(f"单文件下载超过总时限 {total_timeout:.0f}s")
            if expected is not None and done != expected:
                raise DownloadInterruptedError(f"Content-Length 校验不一致：期望 {expected} 实收 {done} 字节（疑似部分下载）")
            if done < min_bytes:
                raise DownloadInterruptedError(f"下载文件体积异常：{done} 字节 < 最小要求 {min_bytes} 字节")
            try:
                resp.close()
            except Exception:
                pass
            os.replace(part, dest_p)
            return {"path": str(dest_p), "bytes": done, "attempts": attempt + 1, "expected_bytes": expected}
        except urllib.error.HTTPError as e:
            last_err = e
            try:
                if resp is not None:
                    resp.close()
            except Exception:
                pass
            try:
                part.unlink(missing_ok=True)
            except OSError:
                pass
            if 400 <= e.code < 500 and e.code not in (408, 429):
                break  # client/auth errors are not helped by blind retries
            continue
        except Exception as e:
            last_err = e
            try:
                if resp is not None:
                    resp.close()
            except Exception:
                pass
            try:
                part.unlink(missing_ok=True)
            except OSError:
                pass
            # Retry transient timeouts/connection resets/size mismatches until attempts exhausted.

    detail = f"{type(last_err).__name__}: {last_err}" if last_err else "unknown error"
    raise DownloadInterruptedError(f"网络代理下载超时/中断（尝试 {tried} 次）：{redact_text(detail, 180)}") from last_err


def redact_text(text: Any, max_chars: int = 400) -> str:
    s = str(text if text is not None else "")
    s = _BEARER_RE.sub("Bearer ***", s)
    s = _SECRET_RE.sub(lambda m: m.group(1) + "=***", s)
    s = re.sub(r"(?i)(cookie|set-cookie)\s*:\s*[^\r\n]+", r"\1: ***", s)
    return s[:max_chars]


def brief_params(params: Optional[Dict[str, Any]], max_chars: int = 400) -> str:
    safe: Dict[str, Any] = {}
    for k, v in (params or {}).items():
        if re.search(r"(?i)(token|cookie|sessdata|password|secret|authorization)", str(k)):
            safe[str(k)] = "***"
        elif isinstance(v, str):
            safe[str(k)] = redact_text(v, 120)
        elif isinstance(v, (int, float, bool)) or v is None:
            safe[str(k)] = v
        else:
            safe[str(k)] = redact_text(json.dumps(v, ensure_ascii=False, default=str), 120)
    return redact_text(json.dumps(safe, ensure_ascii=False, default=str), max_chars)


def atomic_write_json(path: os.PathLike | str, obj: Any, private: bool = False) -> None:
    p = Path(path)
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_name(p.name + f".tmp.{os.getpid()}.{threading.get_ident()}")
    tmp.write_text(json.dumps(obj, ensure_ascii=False, indent=2), encoding="utf-8")
    if private:
        try:
            os.chmod(tmp, 0o600)
        except OSError:
            pass
    os.replace(tmp, p)
    if private:
        try:
            os.chmod(p, 0o600)
        except OSError:
            pass


def read_json(path: os.PathLike | str, default: Any = None) -> Any:
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except Exception:
        return default


def clip(text: Any, max_chars: int = MAX_LINE_CHARS) -> str:
    s = re.sub(r"\s+", " ", str(text if text is not None else "")).strip()
    if len(s) <= max_chars:
        return s
    if max_chars <= 1:
        return s[:max_chars]
    return s[: max_chars - 1] + "…"


def fit_screen_lines(
    lines: Iterable[Any],
    max_lines: int = MAX_SCREEN_LINES,
    max_chars: int = MAX_LINE_CHARS,
    max_total_chars: Optional[int] = None,
) -> List[str]:
    out: List[str] = []
    used = 0
    budget = max_total_chars if max_total_chars is not None else MAX_PAGE_TEXT_CHARS
    for item in lines:
        if len(out) >= max_lines:
            break
        s = clip(item, max_chars)
        if not s:
            continue
        if used + len(s) > budget:
            remain = budget - used
            if remain >= 8 and len(out) < max_lines:
                out.append(clip(s, remain))
            break
        out.append(s)
        used += len(s)
    return out


@dataclasses.dataclass
class AppManifest:
    id: str
    name: str
    version: str
    updatable: bool = False
    update_kind: str = ""
    capabilities: List[str] = dataclasses.field(default_factory=list)
    external: bool = False
    description: str = ""

    def to_dict(self) -> Dict[str, Any]:
        return dataclasses.asdict(self)


class BadgeBook:
    """Unified notification badge model for all installed apps."""

    def __init__(self, app_ids: Iterable[str]):
        self._lock = threading.RLock()
        self._badges: Dict[str, Dict[str, Any]] = {}
        for app_id in app_ids:
            self._ensure(app_id)

    def _ensure(self, app_id: str) -> Dict[str, Any]:
        if app_id not in self._badges:
            self._badges[app_id] = {
                "unread": 0,
                "at_me": 0,
                "badge_text": "",
                "highlight": False,
                "updated_at": time.time(),
            }
        return self._badges[app_id]

    def set(self, app_id: str, unread: int = 0, at_me: int = 0, highlight: bool = False) -> Dict[str, Any]:
        with self._lock:
            b = self._ensure(app_id)
            b["unread"] = max(0, int(unread))
            b["at_me"] = max(0, int(at_me))
            b["badge_text"] = str(b["unread"]) if b["unread"] > 0 else ("!" if highlight else "")
            b["highlight"] = bool(highlight or b["unread"] or b["at_me"])
            b["updated_at"] = time.time()
            return dict(b)

    def clear(self, app_id: str) -> None:
        self.set(app_id, 0, 0, False)

    def get(self, app_id: str) -> Dict[str, Any]:
        with self._lock:
            return dict(self._ensure(app_id))

    def snapshot(self) -> Dict[str, Dict[str, Any]]:
        with self._lock:
            out = {}
            for k, v in self._badges.items():
                d = dict(v)
                d["has_new"] = bool(d["unread"] or d["highlight"])
                out[k] = d
            return out


class PopupQueue:
    def __init__(self, max_items: int = 50):
        self._lock = threading.RLock()
        self._items: List[Dict[str, Any]] = []
        self.max_items = max_items
        self._seq = 0

    def push(
        self,
        app: str,
        type_: str,
        title: str,
        body: str,
        priority: int = 1,
        merge_key: Optional[str] = None,
        extra: Optional[Dict[str, Any]] = None,
    ) -> Dict[str, Any]:
        with self._lock:
            now = time.time()
            if merge_key:
                for p in self._items:
                    if p.get("merge_key") == merge_key and p.get("type") == type_:
                        p["title"] = clip(title, 60)
                        p["body"] = clip(body, 120)
                        p["created_at"] = now
                        p["count"] = int(p.get("count", 1)) + 1
                        if extra:
                            p.update(extra)
                        self._items.sort(key=lambda x: (-int(x.get("priority", 1)), -float(x.get("created_at", 0))))
                        return dict(p)
            self._seq += 1
            item: Dict[str, Any] = {
                "id": f"pop_{int(now * 1000)}_{self._seq}",
                "app": app,
                "type": type_,
                "title": clip(title, 60),
                "body": clip(body, 120),
                "created_at": now,
                "priority": int(priority),
                "merge_key": merge_key or "",
                "count": 1,
            }
            if extra:
                item.update(extra)
            self._items.insert(0, item)
            self._items = self._items[: self.max_items]
            return dict(item)

    def dismiss(self, popup_id: str) -> bool:
        with self._lock:
            before = len(self._items)
            self._items = [p for p in self._items if p.get("id") != popup_id]
            return len(self._items) != before

    def list(self, limit: int = 5) -> List[Dict[str, Any]]:
        with self._lock:
            items = sorted(self._items, key=lambda x: (-int(x.get("priority", 1)), -float(x.get("created_at", 0))))
            return [dict(x) for x in items[:limit]]

    def by_type(self, app: Optional[str] = None, type_: Optional[str] = None) -> List[Dict[str, Any]]:
        with self._lock:
            return [
                dict(x)
                for x in self._items
                if (app is None or x.get("app") == app) and (type_ is None or x.get("type") == type_)
            ]


class AuditLog:
    def __init__(self, path: Path, maxlen: int = 200):
        self.path = Path(path)
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self._items: Deque[Dict[str, Any]] = collections.deque(maxlen=maxlen)
        self._lock = threading.RLock()

    def record(
        self,
        actor: str,
        tool: str,
        action: str,
        params: Optional[Dict[str, Any]],
        ok: bool,
        ms: float,
        policy_note: str = "",
    ) -> Dict[str, Any]:
        entry = {
            "id": f"tr_{int(time.time() * 1000)}_{threading.get_ident()}_{self._items.__len__()}",
            "ts": time.time(),
            "actor": str(actor or "ai"),
            "tool": str(tool or action.split(".")[0]),
            "action": str(action),
            "params_brief": brief_params(params),
            "ok": bool(ok),
            "ms": round(float(ms), 2),
            "policy_note": clip(policy_note, 160),
        }
        with self._lock:
            self._items.append(entry)
            try:
                with self.path.open("a", encoding="utf-8") as f:
                    f.write(json.dumps(entry, ensure_ascii=False) + "\n")
            except OSError:
                pass
        return dict(entry)

    def recent(self, limit: int = 50) -> List[Dict[str, Any]]:
        with self._lock:
            return list(self._items)[-limit:][::-1]


class HubClient:
    def __init__(self, base_url: str = "http://127.0.0.1:18093", api_key: str = ""):
        self.base_url = base_url.rstrip("/")
        self.api_key = api_key
        self.last_error = ""

    def _request(self, method: str, path: str, body: Optional[Dict[str, Any]] = None, timeout: float = 1.5) -> Dict[str, Any]:
        url = self.base_url + path
        data = json.dumps(body, ensure_ascii=False).encode("utf-8") if body is not None else None
        headers = {"Accept": "application/json"}
        if data is not None:
            headers["Content-Type"] = "application/json"
        if self.api_key:
            headers["Authorization"] = f"Bearer {self.api_key}"
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                raw = resp.read(2 * 1024 * 1024)
                if not raw:
                    return {}
                parsed = json.loads(raw.decode("utf-8", errors="replace"))
                return parsed if isinstance(parsed, dict) else {"data": parsed}
        except urllib.error.HTTPError as e:
            self.last_error = f"HTTP {e.code}"
            raise
        except Exception as e:
            self.last_error = f"{type(e).__name__}: {e}"
            raise

    def get_phone(self, timeout: float = 0.5) -> Dict[str, Any]:
        try:
            d = self._request("GET", "/api/phone", timeout=timeout)
            if isinstance(d, dict) and ("held" in d or "location" in d or "phone" in d):
                p = d.get("phone") if isinstance(d.get("phone"), dict) else d
                held = bool(p.get("held")) or p.get("location") == "held"
                return {"held": held, "location": p.get("location", "held" if held else "desk"), "reachable": True}
        except Exception:
            pass
        try:
            d = self._request("GET", "/api/world", timeout=timeout)
            phone = d.get("phone") if isinstance(d.get("phone"), dict) else None
            if phone is None and isinstance(d.get("objects"), list):
                phone = next((o for o in d["objects"] if o.get("id") == "phone"), None)
            phone = phone or {}
            held = bool(phone.get("held")) or phone.get("location") == "held"
            return {"held": held, "location": phone.get("location", "desk"), "reachable": True}
        except Exception:
            return {"held": False, "location": "unknown", "reachable": False, "error": self.last_error}

    def post_phone_state(self, payload: Dict[str, Any]) -> bool:
        try:
            self._request("POST", "/api/phone/state", payload, timeout=0.8)
            return True
        except Exception:
            return False

    def post_outbox(
        self,
        target: Dict[str, Any],
        content: str,
        kind: str = "reply",
        thread_id: Optional[str] = None,
        idempotency_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        body: Dict[str, Any] = {"target": target, "content": content, "kind": kind}
        if thread_id:
            body["thread_id"] = thread_id
        if idempotency_key:
            body["idempotency_key"] = idempotency_key
        return self._request("POST", "/api/outbox", body, timeout=3.0)

    def get_outbox(self, status: str = "pending", limit: int = 20) -> List[Dict[str, Any]]:
        d = self._request("GET", f"/api/outbox?status={status}&limit={int(limit)}", timeout=2.0)
        return d.get("items", []) if isinstance(d.get("items"), list) else []

    def deliver_outbox(self, outbox_id: str, success: bool, receipt: Optional[Dict[str, Any]] = None, error: str = "") -> bool:
        body: Dict[str, Any] = {"success": bool(success)}
        if success:
            body["receipt"] = receipt or {}
        else:
            body["error"] = redact_text(error, 150)
        try:
            from urllib.parse import quote
            self._request("POST", f"/api/outbox/{quote(str(outbox_id), safe='')}/deliver", body, timeout=2.0)
            return True
        except Exception:
            return False

    def ingress_qq(self, payload: Dict[str, Any]) -> bool:
        try:
            self._request("POST", "/api/ingress/qq", payload, timeout=1.5)
            return True
        except Exception:
            return False
