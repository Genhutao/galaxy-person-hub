"""Tiny stdlib HTTP helpers (JSON requests + health probes).

No third-party dependency; never logs request/response bodies or headers.
"""

from __future__ import annotations

import json
import socket
import urllib.error
import urllib.request
from typing import Any, Optional, Tuple


class NetError(Exception):
    """Transport-level failure (timeout / connection / DNS)."""

    def __init__(self, kind: str, message: str, url: str = "") -> None:
        super().__init__(message)
        self.kind = kind  # "timeout" | "network"
        self.message = str(message)
        self.url = url


_LOOPBACK_HOSTS = {"127.0.0.1", "localhost", "::1", "0.0.0.0"}


def is_loopback_url(url: str) -> bool:
    try:
        from urllib.parse import urlparse

        host = (urlparse(url).hostname or "").lower()
        return host in _LOOPBACK_HOSTS
    except Exception:
        return False


def _classify(exc: BaseException, timeout: float) -> NetError:
    reason = getattr(exc, "reason", None)
    text = str(reason if reason is not None else exc)
    if isinstance(exc, (socket.timeout, TimeoutError)) or "timed out" in text.lower():
        return NetError("timeout", f"请求超时（{timeout:g}s）", "")
    return NetError("network", text or exc.__class__.__name__, "")


def request(
    method: str,
    url: str,
    *,
    body: Any = None,
    headers: Optional[dict] = None,
    timeout: float = 10.0,
    read_limit: int = 8 * 1024 * 1024,
) -> Tuple[int, dict, bytes]:
    """Perform an HTTP request and return ``(status, headers, raw_bytes)``.

    HTTP error statuses are returned normally (not raised).  Transport errors
    raise :class:`NetError`.
    """
    hdrs = {"Accept": "application/json", "User-Agent": "galaxy-standalone/1.0.0"}
    if headers:
        hdrs.update({str(k): str(v) for k, v in headers.items()})
    data = None
    if body is not None:
        if isinstance(body, (bytes, bytearray)):
            data = bytes(body)
        elif isinstance(body, str):
            data = body.encode("utf-8")
        else:
            data = json.dumps(body, ensure_ascii=False).encode("utf-8")
            hdrs.setdefault("Content-Type", "application/json; charset=utf-8")
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method.upper())
    try:
        with urllib.request.urlopen(req, timeout=max(0.05, float(timeout))) as resp:
            raw = resp.read(read_limit + 1)
            if len(raw) > read_limit:
                raw = raw[:read_limit]
            return int(getattr(resp, "status", 200) or 200), dict(resp.headers.items()), raw
    except urllib.error.HTTPError as err:
        try:
            raw = err.read(read_limit + 1)
        except Exception:
            raw = b""
        if len(raw) > read_limit:
            raw = raw[:read_limit]
        return int(err.code), dict(err.headers.items()) if err.headers else {}, raw
    except NetError:
        raise
    except BaseException as exc:  # noqa: BLE001 - urllib raises a zoo of errors
        if isinstance(exc, (KeyboardInterrupt, SystemExit)):
            raise
        ne = _classify(exc, timeout)
        ne.url = url
        raise ne from exc


def request_json(
    method: str,
    url: str,
    *,
    body: Any = None,
    headers: Optional[dict] = None,
    timeout: float = 10.0,
    read_limit: int = 8 * 1024 * 1024,
) -> Tuple[int, Optional[Any], str]:
    """Perform a request and best-effort parse a JSON response.

    Returns ``(status, parsed_or_None, raw_text)``.
    """
    status, _hdrs, raw = request(
        method, url, body=body, headers=headers, timeout=timeout, read_limit=read_limit
    )
    text = raw.decode("utf-8", errors="replace") if raw else ""
    parsed: Any = None
    if text.strip():
        try:
            parsed = json.loads(text)
        except (ValueError, TypeError):
            parsed = None
    return status, parsed, text


def probe_health(
    base_url: str, path: str = "/health", timeout: float = 0.8
) -> Tuple[bool, Optional[dict], str]:
    """Probe ``GET <base_url><path>``; returns ``(healthy, data, error)``."""
    url = str(base_url or "").rstrip("/") + path
    try:
        status, data, _text = request_json("GET", url, timeout=timeout)
    except NetError as exc:
        return False, None, exc.message
    if status < 200 or status >= 300:
        return False, data if isinstance(data, dict) else None, f"HTTP {status}"
    if isinstance(data, dict) and data.get("ok") is False:
        return False, data, str(data.get("error") or "ok=false")
    return True, data if isinstance(data, dict) else None, ""


def short_error_text(value: Any, max_chars: int = 240) -> str:
    """Collapse whitespace and codepoint-safely truncate an error string."""
    text = " ".join(str(value if value is not None else "").split())
    if len(text) <= max_chars:
        return text
    return text[: max(0, max_chars - 1)] + "…"
