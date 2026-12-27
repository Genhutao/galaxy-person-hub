"""Direct OpenAI-compatible LLM client (no DSH, no tools, no third-party deps).

Key properties
--------------
* Direct HTTP to the provider's ``/chat/completions``; request bodies are built
  from a strict whitelist so ``tools`` / ``tool_choice`` / ``functions`` can
  never be forwarded (the main AI is zero-tool by construction).
* Supports non-streaming JSON and streaming SSE accumulation; providers that
  ignore ``stream:true`` and return plain JSON are handled transparently.
* ``reasoning_effort`` (when non-empty) is placed in the body.  Only
  ``choices[0].message.content`` (or streaming ``delta.content``) is returned;
  ``reasoning_content`` is ignored and never leaked.
* Timeouts / retries (at most 2 retries) / classified errors; a ``fallbacks``
  list is tried in order.  The result records the actual provider/model,
  fallback flag, latency and usage.
* API keys are resolved at call time with priority: literal config ``api_key``
  > env ``api_key_env`` > optional ``GALAXY_UPSTREAM_API_KEY``.  Keys are never
  logged, returned, or embedded in error messages.
"""

from __future__ import annotations

import json
import math
import os
import re
import socket
import time
import urllib.error
import urllib.request
from typing import Any, Callable, Optional

from .config import (
    normalize_models,
    provider_by_id,
    resolve_provider_key,
)
from .errors import ProviderError, StandaloneError
from .net import NetError, is_loopback_url, probe_health  # noqa: F401  (is_loopback_url re-exported)

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

_SECRET_PATTERNS = (
    re.compile(r"sk-[A-Za-z0-9_\-]{6,}"),
    re.compile(r"(?i)bearer\s+[A-Za-z0-9._\-]{4,}"),
)


def sanitize_error_text(text: Any, secrets: Optional[list] = None, max_chars: int = 300) -> str:
    """Remove API keys / bearer tokens from provider error text and truncate."""
    out = " ".join(str(text if text is not None else "").split())
    for secret in secrets or []:
        if isinstance(secret, str) and len(secret) >= 4:
            out = out.replace(secret, "***")
    for pattern in _SECRET_PATTERNS:
        out = pattern.sub("***", out)
    if len(out) > max_chars:
        out = out[: max(0, max_chars - 1)] + "…"
    return out


def estimate_tokens(value: Any) -> int:
    """Rough token estimate (CJK ~1/char, other ~0.25/char; min 1 for non-empty)."""
    text = str(value if value is not None else "")
    if not text:
        return 0
    units = 0.0
    for ch in text:
        code = ord(ch)
        if ch.isspace():
            continue
        if 0x2E80 <= code <= 0x9FFF or 0xAC00 <= code <= 0xD7AF or 0xF900 <= code <= 0xFAFF or 0x20000 <= code <= 0x2FA1F:
            units += 1.0
        elif 0x3000 <= code <= 0x303F or 0xFF00 <= code <= 0xFFEF:
            units += 1.0
        else:
            units += 0.25
    return max(1, int(math.ceil(units)))


def estimate_messages_tokens(messages: list) -> int:
    total = 3
    for msg in messages or []:
        if not isinstance(msg, dict):
            continue
        total += 4 + estimate_tokens(msg.get("content", ""))
    return total


def normalize_usage(usage: Any, prompt_text: str, completion_text: str) -> tuple:
    """Return ``(usage_dict, source)`` where source is ``provider`` or ``estimated``."""
    prompt_est = max(1, estimate_tokens(prompt_text))
    completion_est = max(1, estimate_tokens(completion_text)) if completion_text else 0
    if isinstance(usage, dict):
        pt = usage.get("prompt_tokens")
        ct = usage.get("completion_tokens")
        tt = usage.get("total_tokens")
        if isinstance(pt, (int, float)) and isinstance(ct, (int, float)):
            pt_i, ct_i = int(pt), int(ct)
            tt_i = int(tt) if isinstance(tt, (int, float)) else pt_i + ct_i
            return (
                {"prompt_tokens": max(0, pt_i), "completion_tokens": max(0, ct_i), "total_tokens": max(0, tt_i)},
                "provider",
            )
    return (
        {
            "prompt_tokens": prompt_est,
            "completion_tokens": completion_est,
            "total_tokens": prompt_est + completion_est,
        },
        "estimated",
    )


def extract_content(message: Any) -> str:
    """Extract visible text from an OpenAI message/delta (ignore reasoning fields)."""
    if isinstance(message, str):
        return message
    if not isinstance(message, dict):
        return ""
    content = message.get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts: list = []
        for item in content:
            if isinstance(item, str):
                parts.append(item)
            elif isinstance(item, dict):
                text = item.get("text")
                if isinstance(text, str):
                    parts.append(text)
                elif item.get("type") == "output_text" and isinstance(item.get("content"), str):
                    parts.append(item["content"])
        return "".join(parts)
    return ""


def normalize_messages(messages: Any) -> list:
    """Normalize messages to ``[{role, content:str}]``; only user/assistant/system kept."""
    out: list = []
    for msg in messages or []:
        if not isinstance(msg, dict):
            continue
        role = str(msg.get("role") or "user").strip().lower()
        if role == "developer":
            role = "system"
        if role not in ("system", "user", "assistant"):
            continue  # tool/function messages are not part of the zero-tool protocol
        content = extract_content({"content": msg.get("content")})
        out.append({"role": role, "content": content})
    return out


def chunk_text(text: Any, size: int = 24) -> list:
    """Split text into <= ``size`` code-point chunks (Python str never splits surrogates)."""
    full = str(text if text is not None else "")
    if not full:
        return []
    n = max(1, int(size))
    return [full[i : i + n] for i in range(0, len(full), n)]


def _chat_url(base_url: str) -> str:
    base = str(base_url or "").strip().rstrip("/")
    if base.endswith("/chat/completions"):
        return base
    return base + "/chat/completions"


def _models_url(base_url: str) -> str:
    base = str(base_url or "").strip().rstrip("/")
    if base.endswith("/models"):
        return base
    return base + "/models"


def _error_from_http(status: int, raw: bytes, secrets: list) -> "_AttemptError":
    text = raw.decode("utf-8", errors="replace") if raw else ""
    detail = ""
    parsed: Any = None
    if text.strip():
        try:
            parsed = json.loads(text)
        except ValueError:
            parsed = None
    if isinstance(parsed, dict):
        err = parsed.get("error")
        if isinstance(err, dict):
            detail = str(err.get("message") or err.get("msg") or err.get("code") or "")
        elif isinstance(err, str):
            detail = err
        if not detail:
            detail = str(parsed.get("message") or parsed.get("detail") or "")
    if not detail:
        detail = text[:200]
    detail = sanitize_error_text(detail, secrets)
    suffix = f"：{detail}" if detail else ""
    if status in (401, 403):
        return _AttemptError("llm_unauthorized", f"HTTP {status} 鉴权失败{suffix}", retryable=False, http_status=status)
    if status == 404:
        return _AttemptError("llm_not_found", f"HTTP 404 接口或模型不存在{suffix}", retryable=False, http_status=status)
    if status == 429:
        return _AttemptError("llm_rate_limited", f"HTTP 429 限流{suffix}", retryable=True, http_status=status)
    if status >= 500:
        return _AttemptError("llm_server_error", f"HTTP {status} 上游错误{suffix}", retryable=True, http_status=status)
    if status == 408:
        return _AttemptError("llm_timeout", f"HTTP 408 请求超时{suffix}", retryable=True, http_status=status)
    return _AttemptError("llm_bad_request", f"HTTP {status} 请求被拒绝{suffix}", retryable=False, http_status=status)


class _AttemptError(Exception):
    def __init__(self, code: str, message: str, *, retryable: bool = False, http_status: Optional[int] = None) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.retryable = retryable
        self.http_status = http_status


# ---------------------------------------------------------------------------
# Client
# ---------------------------------------------------------------------------


class LLMClient:
    """OpenAI-compatible direct client with retries, streaming and fallbacks."""

    def __init__(
        self,
        cfg: dict,
        env: Optional[dict] = None,
        *,
        sleep: Callable[[float], None] = time.sleep,
        logger=None,
    ) -> None:
        self.cfg = cfg
        self.env = os.environ if env is None else env
        self._sleep = sleep
        self._logger = logger

    # -- config helpers ----------------------------------------------------
    def _llm_cfg(self) -> dict:
        cfg = self.cfg.get("llm")
        return cfg if isinstance(cfg, dict) else {}

    def _main_route(self) -> dict:
        main = self.cfg.get("main") if isinstance(self.cfg.get("main"), dict) else {}
        provider = str(main.get("provider") or "").strip()
        model = str(main.get("model") or "").strip()
        effort = str(main.get("reasoning_effort") or "").strip()
        return {"provider": provider, "model": model, "reasoning_effort": effort}

    def _effort_for(self, provider: str, model: str, effort: str = "") -> str:
        eff = str(effort or "").strip()
        if eff:
            return eff
        main = self.cfg.get("main") if isinstance(self.cfg.get("main"), dict) else {}
        if provider == main.get("provider") and model == main.get("model"):
            return str(main.get("reasoning_effort") or "").strip()
        p = provider_by_id(self.cfg, provider)
        if p:
            for m in normalize_models(p.get("models")):
                if m["id"] == model and m.get("default_effort"):
                    return str(m["default_effort"])
        return ""

    def _normalize_candidate(self, entry: Any) -> Optional[dict]:
        if isinstance(entry, dict):
            provider = str(entry.get("provider") or "").strip()
            model = str(entry.get("model") or "").strip()
            effort = str(entry.get("reasoning_effort") or "").strip()
        elif isinstance(entry, str) and "::" in entry:
            provider, model = [x.strip() for x in entry.split("::", 1)]
            effort = ""
        else:
            return None
        if not provider or not model:
            return None
        if provider_by_id(self.cfg, provider) is None:
            return None
        return {"provider": provider, "model": model, "reasoning_effort": self._effort_for(provider, model, effort)}

    def _candidates(self, route: Any = None, fallbacks: Optional[list] = None) -> list:
        """Build ordered candidate list: primary then fallbacks (deduplicated)."""
        main = self._main_route()
        primary: Optional[dict] = None
        override_primary = False
        if route is None or route == "":
            primary = main
        elif isinstance(route, dict):
            provider = str(route.get("provider") or "").strip()
            model = str(route.get("model") or "").strip()
            effort = str(route.get("reasoning_effort") or "").strip()
            if not provider and not model:
                primary = main
            else:
                if not provider:
                    provider = main["provider"]
                if not model:
                    model = main["model"]
                primary = {
                    "provider": provider,
                    "model": model,
                    "reasoning_effort": self._effort_for(provider, model, effort),
                }
                override_primary = not (
                    primary["provider"] == main["provider"]
                    and primary["model"] == main["model"]
                    and primary["reasoning_effort"] == main["reasoning_effort"]
                )
        elif isinstance(route, str):
            if "::" in route:
                pid, mid = [x.strip() for x in route.split("::", 1)]
                primary = {"provider": pid, "model": mid, "reasoning_effort": self._effort_for(pid, mid, "")}
                override_primary = not (
                    primary["provider"] == main["provider"] and primary["model"] == main["model"]
                )
            else:
                primary = {"provider": main["provider"], "model": route, "reasoning_effort": self._effort_for(main["provider"], route, "")}
                override_primary = not (
                    primary["provider"] == main["provider"] and primary["model"] == main["model"]
                )
        else:
            primary = main

        if fallbacks is None:
            main_cfg = self.cfg.get("main") if isinstance(self.cfg.get("main"), dict) else {}
            fallbacks = main_cfg.get("fallbacks") if isinstance(main_cfg.get("fallbacks"), list) else []
        cands: list = [primary]
        seen = {(primary["provider"], primary["model"], primary["reasoning_effort"])}
        for fb in fallbacks or []:
            cand = self._normalize_candidate(fb)
            if cand is None:
                continue
            key = (cand["provider"], cand["model"], cand["reasoning_effort"])
            if key in seen:
                continue
            seen.add(key)
            cands.append(cand)
        if override_primary and main["provider"] and main["model"]:
            # An explicit model override that fails falls back to configured
            # fallbacks first, then to the normal main route as a last resort.
            key = (main["provider"], main["model"], main["reasoning_effort"])
            if key not in seen:
                cands.append(main)
        return cands

    def _timeout(self, override: Optional[float] = None) -> float:
        if override is not None:
            return max(0.2, float(override))
        val = self._llm_cfg().get("timeout_sec", 90)
        try:
            return max(0.2, float(val))
        except (TypeError, ValueError):
            return 90.0

    def _retries(self) -> int:
        val = self._llm_cfg().get("retries", 2)
        try:
            return max(0, min(2, int(val)))
        except (TypeError, ValueError):
            return 2

    def _backoff(self) -> float:
        val = self._llm_cfg().get("retry_backoff_sec", 0.5)
        try:
            return max(0.0, float(val))
        except (TypeError, ValueError):
            return 0.5

    # -- HTTP core ---------------------------------------------------------
    def _build_request(
        self,
        provider: dict,
        model: str,
        messages: list,
        *,
        reasoning_effort: str,
        stream: bool,
        timeout: float,
        max_tokens: Optional[int],
        temperature: Optional[float],
        extra_body: Optional[dict] = None,
        secret_holder: Optional[list] = None,
    ) -> urllib.request.Request:
        base_url = str(provider.get("base_url") or "").strip()
        if not base_url:
            raise _AttemptError("llm_config_error", f"provider {provider.get('id')} 缺少 base_url", retryable=False)
        key, _source = resolve_provider_key(self.cfg, provider, self.env)
        if not key and not is_loopback_url(base_url):
            pid = str(provider.get("id") or "")
            env_hint = str(provider.get("api_key_env") or "").strip()
            hint = f"环境变量 {env_hint}" if env_hint else "api_key/api_key_env 或 GALAXY_UPSTREAM_API_KEY"
            raise _AttemptError(
                "llm_missing_api_key",
                f"provider {pid} 未配置 API key（请设置 {hint}；未回显任何密钥）",
                retryable=False,
            )
        if secret_holder is not None and key:
            secret_holder.append(key)
        # Strict whitelist: tools / tool_choice / functions are never constructed.
        body: dict = {
            "model": model,
            "messages": normalize_messages(messages),
        }
        if stream:
            body["stream"] = True
        if reasoning_effort:
            body["reasoning_effort"] = str(reasoning_effort)
        if max_tokens is not None:
            body["max_tokens"] = int(max_tokens)
        if temperature is not None:
            body["temperature"] = float(temperature)
        if isinstance(extra_body, dict):
            for k, v in extra_body.items():
                if k in ("tools", "tool_choice", "functions", "function_call", "model", "messages", "stream"):
                    continue
                body[k] = v
        headers = {
            "Content-Type": "application/json; charset=utf-8",
            "Accept": "text/event-stream" if stream else "application/json",
            "User-Agent": "galaxy-standalone/1.0.0",
        }
        if key:
            headers["Authorization"] = f"Bearer {key}"
        data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        return urllib.request.Request(_chat_url(base_url), data=data, headers=headers, method="POST")

    def _parse_nonstream(self, raw: bytes, secrets: list, prompt_text: str) -> dict:
        text = raw.decode("utf-8", errors="replace") if raw else ""
        try:
            data = json.loads(text)
        except ValueError:
            raise _AttemptError("llm_bad_response", "上游返回了非 JSON 响应", retryable=False)
        if not isinstance(data, dict):
            raise _AttemptError("llm_bad_response", "上游返回的 JSON 不是对象", retryable=False)
        if data.get("error") is not None and not data.get("choices"):
            err = data.get("error")
            msg = ""
            if isinstance(err, dict):
                msg = str(err.get("message") or err.get("code") or "")
            elif isinstance(err, str):
                msg = err
            msg = sanitize_error_text(msg or "上游返回错误", secrets)
            raise _AttemptError("llm_bad_request", f"上游错误：{msg}", retryable=False)
        choices = data.get("choices")
        if not isinstance(choices, list) or not choices or not isinstance(choices[0], dict):
            raise _AttemptError("llm_bad_response", "上游响应缺少 choices[0]", retryable=False)
        message = choices[0].get("message")
        content = extract_content(message)
        if not content.strip():
            # tool_calls / reasoning_content only -> empty visible content
            raise _AttemptError("llm_empty_content", "上游返回了空 content", retryable=False)
        usage, source = normalize_usage(data.get("usage"), prompt_text, content)
        return {"content": content, "usage": usage, "usage_source": source, "streamed": False}

    def _parse_stream(self, resp, secrets: list, prompt_text: str) -> dict:
        """Accumulate an SSE stream.  ``resp`` is an open HTTPResponse."""
        parts: list = []
        usage_raw: Any = None
        finish_reason: Any = None
        other_lines: list = []
        saw_data = False
        ctype = ""
        try:
            ctype = str(resp.headers.get("Content-Type", "") or "").lower()
        except Exception:
            ctype = ""
        # Some providers ignore stream:true and answer with a plain JSON body.
        if "text/event-stream" not in ctype:
            raw = resp.read(8 * 1024 * 1024)
            text = raw.decode("utf-8", errors="replace") if raw else ""
            stripped = text.lstrip()
            if stripped.startswith("{"):
                return self._parse_nonstream(raw, secrets, prompt_text)
            # Otherwise treat the body as SSE lines.
            holder: dict = {}
            for line in text.splitlines():
                self._consume_sse_line(line, parts, holder, prompt_text, secrets)
                if holder.get("usage") is not None:
                    usage_raw = holder["usage"]
                if holder.get("done"):
                    break
            if not parts:
                raise _AttemptError("llm_empty_content", "上游流式响应为空", retryable=False)
            content = "".join(parts)
            usage, source = normalize_usage(usage_raw, prompt_text, content)
            return {"content": content, "usage": usage, "usage_source": source, "streamed": True}

        try:
            for raw_line in resp:
                line = raw_line.decode("utf-8", errors="replace") if isinstance(raw_line, (bytes, bytearray)) else str(raw_line)
                line = line.rstrip("\r\n")
                if not line:
                    continue
                if line.startswith(":") or line.startswith("event:") or line.startswith("id:") or line.startswith("retry:"):
                    continue
                if line.startswith("data:"):
                    saw_data = True
                    payload = line[5:].strip()
                    if payload == "[DONE]":
                        break
                    if not payload:
                        continue
                    try:
                        chunk = json.loads(payload)
                    except ValueError:
                        other_lines.append(payload)
                        continue
                    if not isinstance(chunk, dict):
                        continue
                    if chunk.get("error") is not None and not chunk.get("choices"):
                        err = chunk.get("error")
                        msg = ""
                        if isinstance(err, dict):
                            msg = str(err.get("message") or err.get("code") or "")
                        elif isinstance(err, str):
                            msg = err
                        msg = sanitize_error_text(msg or "流式错误", secrets)
                        if parts:
                            raise _AttemptError("llm_stream_error", f"流式传输中断：{msg}", retryable=False)
                        raise _AttemptError("llm_server_error", f"上游流式错误：{msg}", retryable=True)
                    if isinstance(chunk.get("usage"), dict):
                        usage_raw = chunk["usage"]
                    choices = chunk.get("choices")
                    if isinstance(choices, list) and choices and isinstance(choices[0], dict):
                        choice = choices[0]
                        if choice.get("finish_reason") is not None:
                            finish_reason = choice.get("finish_reason")
                        delta = choice.get("delta")
                        if not isinstance(delta, dict):
                            delta = choice.get("message") if isinstance(choice.get("message"), dict) else {}
                        text = extract_content(delta)
                        if text:
                            parts.append(text)
        except _AttemptError:
            raise
        except (socket.timeout, TimeoutError) as exc:
            raise _AttemptError("llm_timeout", f"读取流式响应超时：{exc}", retryable=True) from exc
        except urllib.error.URLError as exc:
            raise _AttemptError("llm_network", f"读取流式响应失败：{getattr(exc, 'reason', exc)}", retryable=True) from exc
        except OSError as exc:
            raise _AttemptError("llm_network", f"读取流式响应失败：{exc}", retryable=True) from exc

        if not saw_data and other_lines:
            joined = "".join(other_lines)
            try:
                data = json.loads(joined)
                if isinstance(data, dict):
                    return self._parse_nonstream(joined.encode("utf-8"), secrets, prompt_text)
            except ValueError:
                pass
        content = "".join(parts)
        if not content.strip():
            raise _AttemptError("llm_empty_content", "上游流式响应没有 content", retryable=False)
        usage, source = normalize_usage(usage_raw, prompt_text, content)
        return {
            "content": content,
            "usage": usage,
            "usage_source": source,
            "streamed": True,
            "finish_reason": finish_reason,
        }

    def _consume_sse_line(self, line: str, parts: list, holder: dict, prompt_text: str, secrets: list) -> None:
        line = line.rstrip("\r\n")
        if not line or line.startswith(":") or not line.startswith("data:"):
            return
        payload = line[5:].strip()
        if payload == "[DONE]":
            holder["done"] = True
            return
        try:
            chunk = json.loads(payload)
        except ValueError:
            return
        if not isinstance(chunk, dict):
            return
        if isinstance(chunk.get("usage"), dict):
            holder["usage"] = chunk["usage"]
        choices = chunk.get("choices")
        if isinstance(choices, list) and choices and isinstance(choices[0], dict):
            delta = choices[0].get("delta")
            if not isinstance(delta, dict):
                delta = choices[0].get("message") if isinstance(choices[0].get("message"), dict) else {}
            text = extract_content(delta)
            if text:
                parts.append(text)

    # -- single attempt with retries --------------------------------------
    def _call_candidate(
        self,
        cand: dict,
        messages: list,
        *,
        stream: bool,
        timeout: float,
        max_tokens: Optional[int],
        temperature: Optional[float],
        extra_body: Optional[dict] = None,
    ) -> dict:
        provider = provider_by_id(self.cfg, cand["provider"])
        if provider is None:
            raise _AttemptError("llm_unknown_provider", f"未知 provider：{cand['provider']}", retryable=False)
        model = cand["model"]
        effort = cand["reasoning_effort"]
        secrets: list = []
        prompt_text = "\n".join(str(m.get("content", "")) for m in messages if isinstance(m, dict))
        retries = self._retries()
        backoff = self._backoff()
        last_err: Optional[_AttemptError] = None
        started = time.monotonic()
        for attempt in range(retries + 1):
            try:
                req = self._build_request(
                    provider,
                    model,
                    messages,
                    reasoning_effort=effort,
                    stream=stream,
                    timeout=timeout,
                    max_tokens=max_tokens,
                    temperature=temperature,
                    extra_body=extra_body,
                    secret_holder=secrets,
                )
                t0 = time.monotonic()
                try:
                    resp = urllib.request.urlopen(req, timeout=timeout)
                except urllib.error.HTTPError as err:
                    try:
                        raw = err.read(64 * 1024)
                    except Exception:
                        raw = b""
                    raise _error_from_http(int(err.code), raw, secrets) from err
                except urllib.error.URLError as exc:
                    reason = getattr(exc, "reason", exc)
                    if isinstance(reason, (socket.timeout, TimeoutError)) or "timed out" in str(reason).lower():
                        raise _AttemptError("llm_timeout", f"请求超时（{timeout:g}s）", retryable=True) from exc
                    raise _AttemptError(
                        "llm_network",
                        f"网络错误：{sanitize_error_text(reason, secrets, 160)}",
                        retryable=True,
                    ) from exc
                except (socket.timeout, TimeoutError) as exc:
                    raise _AttemptError("llm_timeout", f"请求超时（{timeout:g}s）", retryable=True) from exc
                except OSError as exc:
                    raise _AttemptError(
                        "llm_network", f"网络错误：{sanitize_error_text(exc, secrets, 160)}", retryable=True
                    ) from exc
                try:
                    with resp:
                        if stream:
                            result = self._parse_stream(resp, secrets, prompt_text)
                        else:
                            raw = resp.read(8 * 1024 * 1024)
                            result = self._parse_nonstream(raw, secrets, prompt_text)
                except _AttemptError:
                    raise
                except (socket.timeout, TimeoutError) as exc:
                    raise _AttemptError("llm_timeout", f"读取响应超时（{timeout:g}s）", retryable=True) from exc
                except OSError as exc:
                    raise _AttemptError(
                        "llm_network", f"读取响应失败：{sanitize_error_text(exc, secrets, 160)}", retryable=True
                    ) from exc
                result["latency_ms"] = int(round((time.monotonic() - t0) * 1000))
                return result
            except _AttemptError as err:
                last_err = err
                if err.retryable and attempt < retries:
                    delay = min(5.0, backoff * (2 ** attempt))
                    if delay > 0:
                        self._sleep(delay)
                    continue
                break
        assert last_err is not None
        # Defensive: make sure secrets never leak through classified errors.
        last_err.message = sanitize_error_text(last_err.message, secrets)
        raise last_err

    # -- public API --------------------------------------------------------
    def complete(
        self,
        messages: list,
        *,
        route: Any = None,
        fallbacks: Optional[list] = None,
        stream: Optional[bool] = None,
        timeout: Optional[float] = None,
        max_tokens: Optional[int] = None,
        temperature: Optional[float] = None,
        extra_body: Optional[dict] = None,
    ) -> dict:
        """Call the main provider with fallbacks.

        Returns ``{content, provider, model, reasoning_effort, fallback,
        fallback_index, latency_ms, usage, usage_source, streamed, attempts}``.
        Raises :class:`ProviderError` (HTTP 502) when every candidate fails.
        """
        if stream is None:
            stream = bool(self._llm_cfg().get("stream", False))
        timeout_s = self._timeout(timeout)
        candidates = self._candidates(route, fallbacks)
        failures: list = []
        started = time.monotonic()
        total_ms = 0
        for index, cand in enumerate(candidates):
            try:
                result = self._call_candidate(
                    cand,
                    messages,
                    stream=bool(stream),
                    timeout=timeout_s,
                    max_tokens=max_tokens,
                    temperature=temperature,
                    extra_body=extra_body,
                )
            except _AttemptError as err:
                failures.append(
                    {
                        "provider": cand["provider"],
                        "model": cand["model"],
                        "reasoning_effort": cand["reasoning_effort"],
                        "code": err.code,
                        "message": err.message,
                        "http_status": err.http_status,
                    }
                )
                if self._logger:
                    try:
                        self._logger(
                            "warn",
                            f"主模型候选失败 provider={cand['provider']} model={cand['model']} code={err.code}: {err.message}",
                        )
                    except Exception:
                        pass
                continue
            total_ms = int(round((time.monotonic() - started) * 1000))
            return {
                "content": result["content"],
                "provider": cand["provider"],
                "model": cand["model"],
                "reasoning_effort": cand["reasoning_effort"],
                "fallback": index > 0,
                "fallback_index": index if index > 0 else None,
                "latency_ms": int(result.get("latency_ms", total_ms)),
                "total_latency_ms": total_ms,
                "usage": result["usage"],
                "usage_source": result["usage_source"],
                "streamed": bool(result.get("streamed", False)),
                "attempts": failures,
                "primary": {"provider": candidates[0]["provider"], "model": candidates[0]["model"]},
            }
        # All candidates failed.
        parts = []
        for fail in failures:
            parts.append(
                f"{fail['provider']}/{fail['model']}（{fail['code']}：{sanitize_error_text(fail['message'], [], 200)}）"
            )
        summary = "；".join(parts) if parts else "没有可用的模型候选"
        raise ProviderError(
            f"主模型调用失败：{summary}",
            detail={"attempts": failures, "candidates": len(candidates)},
            code="provider_failed",
        )

    # Backwards-friendly alias.
    chat_completion = complete

    def list_models(self, *, probe: bool = False, timeout: float = 4.0) -> dict:
        """Configured models per provider; optional live ``GET /models`` probe.

        Network failures never raise; they are reported per provider and the
        configured model list is kept.
        """
        out: dict = {}
        for p in self.cfg.get("providers") or []:
            if not isinstance(p, dict):
                continue
            pid = str(p.get("id") or "")
            if not pid:
                continue
            configured = [m["id"] for m in normalize_models(p.get("models"))]
            entry = {
                "provider": pid,
                "display_name": str(p.get("display_name") or pid),
                "base_url": str(p.get("base_url") or ""),
                "configured_models": configured,
                "models": configured,
                "probed": False,
                "warnings": [],
            }
            if probe:
                live = self.probe_provider_models(pid, timeout=timeout)
                entry["probed"] = True
                entry["live_ok"] = bool(live.get("ok"))
                if live.get("ok"):
                    live_models = live.get("models") or []
                    entry["models"] = live_models or configured
                else:
                    entry["warnings"].append(str(live.get("error") or "probe failed"))
            out[pid] = entry
        return out

    def probe_provider_models(self, provider_id: str, timeout: float = 4.0) -> dict:
        p = provider_by_id(self.cfg, provider_id)
        if p is None:
            return {"provider": provider_id, "ok": False, "models": [], "error": "unknown provider"}
        base = str(p.get("base_url") or "").rstrip("/")
        if not base:
            return {"provider": provider_id, "ok": False, "models": [], "error": "missing base_url"}
        key, _src = resolve_provider_key(self.cfg, p, self.env)
        headers = {"Accept": "application/json", "User-Agent": "galaxy-standalone/1.0.0"}
        if key:
            headers["Authorization"] = f"Bearer {key}"
        try:
            req = urllib.request.Request(_models_url(base), headers=headers, method="GET")
            with urllib.request.urlopen(req, timeout=max(0.2, float(timeout))) as resp:
                raw = resp.read(2 * 1024 * 1024)
            data = json.loads(raw.decode("utf-8", errors="replace"))
            items = data.get("data") if isinstance(data, dict) else None
            models = []
            if isinstance(items, list):
                for item in items:
                    if isinstance(item, dict) and item.get("id"):
                        models.append(str(item["id"]))
            return {"provider": provider_id, "ok": True, "models": models, "error": ""}
        except urllib.error.HTTPError as err:
            try:
                raw = err.read(8 * 1024)
            except Exception:
                raw = b""
            return {
                "provider": provider_id,
                "ok": False,
                "models": [],
                "error": _error_from_http(int(err.code), raw, [key] if key else []).message,
            }
        except Exception as exc:  # noqa: BLE001 - network/parse errors never block
            return {
                "provider": provider_id,
                "ok": False,
                "models": [],
                "error": sanitize_error_text(exc, [key] if key else [], 160),
            }


__all__ = [
    "LLMClient",
    "estimate_tokens",
    "estimate_messages_tokens",
    "normalize_usage",
    "extract_content",
    "normalize_messages",
    "chunk_text",
    "sanitize_error_text",
]
