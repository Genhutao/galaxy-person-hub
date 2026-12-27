"""Small stdlib-only helpers shared by the isolated Galaxy QQ Bridge package.

No third-party dependencies, no imports from ``galaxy_plugin``.
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Dict, Optional

NO_WINDOW = 0x08000000 if os.name == "nt" else 0  # subprocess.CREATE_NO_WINDOW
UA = "galaxy-qq-bridge/1.0"

_BEARER_RE = re.compile(r"(?i)Bearer\s+[A-Za-z0-9._~+/=-]+")
_SECRET_RE = re.compile(r"(?i)\b(token|password|secret|access_token|admin_key|authorization)\b\s*[:=]\s*\S+")
_COOKIE_RE = re.compile(r"(?i)(cookie|set-cookie)\s*:\s*[^\r\n]+")


class DownloadInterruptedError(RuntimeError):
    """Raised when a binary download stalls, times out or fails size verification."""


class BridgeError(RuntimeError):
    """Structured bridge error carrying a stable machine code."""

    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = str(code)


def redact_text(text: Any, max_chars: int = 400) -> str:
    s = str(text if text is not None else "")
    s = _BEARER_RE.sub("Bearer ***", s)
    s = _SECRET_RE.sub(lambda m: m.group(1) + "=***", s)
    s = _COOKIE_RE.sub(lambda m: m.group(1) + ": ***", s)
    return s[:max_chars]


def clip(text: Any, max_chars: int = 240) -> str:
    s = re.sub(r"\s+", " ", str(text if text is not None else "")).strip()
    return s[:max_chars]


def private_write_text(path: os.PathLike | str, text: str) -> None:
    """Write UTF-8 text to a private (0600 best-effort) file atomically."""
    p = Path(path)
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_name(p.name + f".tmp.{os.getpid()}.{threading.get_ident()}")
    tmp.write_text(text, encoding="utf-8")
    try:
        os.chmod(tmp, 0o600)
    except OSError:
        pass
    os.replace(tmp, p)
    try:
        os.chmod(p, 0o600)
    except OSError:
        pass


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


def sha256_file(path: os.PathLike | str) -> str:
    h = hashlib.sha256()
    with Path(path).open("rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest().lower()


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
    """Resilient binary download for large installers / bridges.

    - read1(64KB) chunks; per-read socket timeout; hard wall-clock total budget;
    - up to ``retries`` retries on transient failures (HTTP 4xx other than 408/429
      is not retried);
    - Content-Length and min_bytes verified; the ``.part`` file is removed on any
      failure and is never promoted to ``dest`` (only a fully valid download is
      atomically renamed into place).
    """
    dest_p = Path(dest)
    dest_p.parent.mkdir(parents=True, exist_ok=True)
    part = dest_p.with_name(dest_p.name + f".part.{os.getpid()}.{threading.get_ident()}")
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
            req = urllib.request.Request(url, headers=headers or {"User-Agent": UA})
            resp = urllib.request.urlopen(req, timeout=float(socket_timeout))
            hdr_len = resp.headers.get("Content-Length") if getattr(resp, "headers", None) is not None else None
            if hdr_len:
                try:
                    expected = int(hdr_len)
                except (TypeError, ValueError):
                    expected = None
            reader = getattr(resp, "read1", None) or resp.read
            with part.open("wb") as f:
                while True:
                    if time.monotonic() - started > float(total_timeout):
                        raise DownloadInterruptedError(f"单文件下载超过总时限 {float(total_timeout):.0f}s（已下载 {done} 字节）")
                    chunk = reader(int(chunk_size))
                    if not chunk:
                        break
                    f.write(chunk)
                    done += len(chunk)
                    if progress_cb:
                        try:
                            progress_cb(done, expected or 0)
                        except Exception:
                            pass
                f.flush()
            if time.monotonic() - started > float(total_timeout):
                raise DownloadInterruptedError(f"单文件下载超过总时限 {float(total_timeout):.0f}s")
            if expected is not None and done != expected:
                raise DownloadInterruptedError(f"Content-Length 校验不一致：期望 {expected} 实收 {done} 字节（疑似部分下载）")
            if done < int(min_bytes):
                raise DownloadInterruptedError(f"下载文件体积异常：{done} 字节 < 最小要求 {int(min_bytes)} 字节")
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
                break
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
    detail = f"{type(last_err).__name__}: {last_err}" if last_err is not None else "unknown error"
    raise DownloadInterruptedError(f"下载超时/中断（尝试 {tried} 次）：{redact_text(detail, 180)}") from last_err


def http_json(
    url: str,
    method: str = "GET",
    body: Optional[Any] = None,
    headers: Optional[Dict[str, str]] = None,
    timeout: float = 5.0,
    max_bytes: int = 512 * 1024,
) -> Dict[str, Any]:
    """Loopback HTTP JSON helper. Returns ``{"_http": status, ...}``; never raises."""
    data = None
    hdrs: Dict[str, str] = {"Accept": "application/json", "User-Agent": UA}
    if headers:
        hdrs.update({str(k): str(v) for k, v in headers.items()})
    if body is not None:
        if isinstance(body, (bytes, bytearray)):
            data = bytes(body)
        elif isinstance(body, str):
            data = body.encode("utf-8")
        else:
            data = json.dumps(body, ensure_ascii=False).encode("utf-8")
            hdrs.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(req, timeout=float(timeout)) as r:
            raw = r.read(max_bytes)
            parsed = json.loads(raw.decode("utf-8", errors="replace")) if raw else {}
            if isinstance(parsed, dict):
                return {"_http": r.status, **parsed}
            return {"_http": r.status, "data": parsed}
    except urllib.error.HTTPError as e:
        try:
            raw = e.read(min(max_bytes, 256 * 1024))
            parsed = json.loads(raw.decode("utf-8", errors="replace")) if raw else {}
            if isinstance(parsed, dict):
                return {"_http": e.code, **parsed}
        except Exception:
            pass
        return {"_http": e.code}
    except Exception as e:
        return {"_http": 0, "_error": f"{type(e).__name__}: {redact_text(str(e), 120)}"}


def post_raw(
    url: str,
    raw: bytes,
    headers: Optional[Dict[str, str]] = None,
    timeout: float = 5.0,
    max_bytes: int = 1024 * 1024,
) -> Dict[str, Any]:
    """POST raw bytes preserving exact body; returns status/body/error without raising."""
    hdrs = {"User-Agent": UA, "Content-Type": "application/json"}
    if headers:
        hdrs.update({str(k): str(v) for k, v in headers.items()})
    req = urllib.request.Request(url, data=raw, headers=hdrs, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=float(timeout)) as r:
            body = r.read(max_bytes)
            return {"ok": True, "status": r.status, "body": body}
    except urllib.error.HTTPError as e:
        try:
            body = e.read(min(max_bytes, 256 * 1024))
        except Exception:
            body = b""
        return {"ok": False, "status": e.code, "body": body, "error": f"HTTP {e.code}"}
    except Exception as e:
        return {"ok": False, "status": 0, "body": b"", "error": f"{type(e).__name__}: {redact_text(str(e), 120)}"}
