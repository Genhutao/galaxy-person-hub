"""HTTP gateway (stdlib ThreadingHTTPServer, loopback only, default 127.0.0.1:18096).

Routes
------
GET  /health
GET  /v1/models
POST /v1/chat/completions          OpenAI-compatible (non-stream / SSE; tools ignored)
GET  /api/standalone/status
GET  /api/standalone/config        (masked; never returns literal API keys)
POST /api/standalone/config        (admin / bearer; partial patch + Hub sync)
POST /api/standalone/chat          (native JSON or SSE)
GET  /api/standalone/models        (configured + Hub providers, merged, no keys)
POST /api/standalone/reload
POST /api/standalone/stop
GET  /ui, /ui/<path>               Flutter Web static hosting (SPA fallback)
GET  /main.dart.js, /assets/...    root --base-href / Flutter asset fallback
ANY  /gateway/{hub,phone,qq}/...   same-origin loopback-only reverse proxy
GET  /api/ui/layouts               persisted dashboard layouts
POST /api/ui/layouts

Security defaults
-----------------
* Binds loopback only.
* JSON body limit 4 MiB.
* Optional ``gateway.api_key_env``:
    - ``/v1/*`` and ``/api/standalone/*`` require ``Authorization: Bearer <key>``
      (except ``/health``);
    - ``POST /api/standalone/config`` accepts ``X-Galaxy-Admin: 1`` or the bearer
      key; without a gateway key, a loopback client is allowed when
      ``gateway.allow_local_admin`` is true (default);
    - never logs request bodies, message text or keys.
"""

from __future__ import annotations

import copy
import hmac
import http.client
import json
import os
import re
import sys
import threading
import time
import traceback
import uuid
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Optional
from urllib.parse import unquote, urlsplit

from . import __version__
from .config import (
    ConfigStore,
    all_model_entries,
    ensure_valid_config,
    hub_health,
    masked_config,
    normalize_models,
    provider_by_id,
    provider_public,
    providers_list,
    resolve_override,
    resolve_provider_key,
    try_sync_to_hub,
    validate_config,
)
from .errors import ConfigError, InvalidRequest, StandaloneError
from .llm import chunk_text, estimate_tokens
from .net import probe_health, request_json
from .ui_host import (
    LOOPBACK_HOSTNAMES,
    MAX_LAYOUT_DATA_BYTES,
    MAX_PROXY_RESPONSE_BYTES,
    LAYOUT_ID_RE,
    cache_control_for,
    is_flutter_root_asset,
    layout_data_size,
    load_layouts,
    mime_for,
    missing_ui_html,
    resolve_ui_dir,
    safe_relative_path,
    save_layouts,
    ui_enabled,
)
from .orchestrator import (
    EMPTY_REPLY_FALLBACK,
    Orchestrator,
    normalize_external_history,
    text_from_content,
)

MAX_BODY_BYTES = 4 * 1024 * 1024
VERSION = __version__
SERVICE_NAME = "galaxy-standalone"
_LOOPBACK = {"127.0.0.1", "::1", "::ffff:127.0.0.1", "localhost"}
_ADMIN_TRUE = {"1", "true", "yes"}
_PROXY_TARGETS = {"hub": "hub", "phone": "phone_runtime", "qq": "qq_bridge"}
_PROXY_TIMEOUTS = {"phone": 180.0, "qq": 150.0}
_HOP_BY_HOP_HEADERS = frozenset(
    {
        "host",
        "connection",
        "keep-alive",
        "proxy-connection",
        "proxy-authenticate",
        "proxy-authorization",
        "transfer-encoding",
        "content-length",
        "upgrade",
        "te",
        "trailer",
        "trailers",
    }
)


def iso_now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def _safe_int(value: Any, default: int = 0) -> int:
    try:
        return int(value)
    except (TypeError, ValueError):
        return default


def _read_state(home) -> dict:
    path = home / "run" / "state.json"
    if not path.exists():
        return {"exists": False, "path": str(path)}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(data, dict):
            out = {"exists": True, "path": str(path)}
            out.update(data)
            return out
        return {"exists": True, "path": str(path), "error": "state.json 不是对象"}
    except (OSError, ValueError) as exc:
        return {"exists": True, "path": str(path), "error": str(exc)}


def _cues_from(value: Any) -> list:
    if isinstance(value, str) and value.strip():
        return [value.strip()]
    if isinstance(value, list):
        return [str(x).strip() for x in value if str(x).strip()][:24]
    return []


def _validate_opt_number(value: Any, name: str, lo: float, hi: float, integer: bool = False):
    if value is None:
        return None
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise InvalidRequest(f"{name} 必须是数字")
    if integer and int(value) != value:
        raise InvalidRequest(f"{name} 必须是整数")
    if not (lo <= value <= hi):
        raise InvalidRequest(f"{name} 必须在 {lo}..{hi} 之间")
    return int(value) if integer else float(value)


def build_galaxy_meta(result: dict) -> dict:
    """OpenAI ``galaxy`` extension: structured native result (never keys)."""
    keys = (
        "thread_id",
        "provider",
        "model",
        "speech",
        "thought",
        "doing",
        "world_update",
        "scene_description",
        "blocked",
        "unhandled",
        "tools",
        "observations",
        "environment",
        "phone",
        "warnings",
        "rounds",
        "maintenance_rounds",
        "usage",
        "usage_source",
        "roleplay",
        "session_id",
        "memory_writes",
        "observe",
        "llm",
    )
    out = {k: result.get(k) for k in keys if k in result}
    out["service"] = SERVICE_NAME
    out["version"] = VERSION
    return out


def ensure_usage(result: dict, user_text: str = "") -> dict:
    usage = result.get("usage") if isinstance(result.get("usage"), dict) else {}
    prompt = _safe_int(usage.get("prompt_tokens"), 0)
    completion = _safe_int(usage.get("completion_tokens"), 0)
    total = _safe_int(usage.get("total_tokens"), 0)
    speech = str(result.get("speech") or "")
    if total <= 0:
        prompt = prompt or estimate_tokens(user_text or "")
        completion = completion or (estimate_tokens(speech) if speech else 0)
        total = prompt + completion
    return {"prompt_tokens": prompt, "completion_tokens": completion, "total_tokens": total}


class GatewayApp:
    """Routing/business logic shared by HTTP handlers (testable without sockets)."""

    def __init__(
        self,
        store: ConfigStore,
        orchestrator: Optional[Orchestrator] = None,
        *,
        quiet: bool = False,
        logger=None,
    ) -> None:
        self.store = store
        self.quiet = quiet
        self.logger = logger
        self.orchestrator = orchestrator if orchestrator is not None else Orchestrator(store)
        self._server = None
        self.started_at = iso_now()
        self._lock = threading.Lock()
        # Non-blocking cached Hub health for /health and /status: never make a
        # gateway probe wait on a slow/unreachable Hub.
        self._hub_cache = {"at": 0.0, "data": None}
        self._hub_refreshing = False

    # -- config / env ------------------------------------------------------
    @property
    def cfg(self) -> dict:
        return self.store.data

    def gateway_key(self) -> str:
        env_name = str(self.cfg.get("gateway", {}).get("api_key_env") or "").strip()
        if not env_name:
            return ""
        val = self.store.env.get(env_name)
        return val.strip() if isinstance(val, str) else ""

    # -- logging (never includes bodies or keys) ---------------------------
    def log(self, level: str, message: str) -> None:
        if self.quiet:
            return
        text = f"[galaxy-standalone] {message}"
        try:
            if self.logger is not None:
                self.logger(level, message)
                return
            fn = {"warn": sys.stderr.write, "error": sys.stderr.write}.get(level, sys.stdout.write)
            fn(text + "\n")
            try:
                sys.stdout.flush()
                sys.stderr.flush()
            except Exception:
                pass
        except Exception:
            pass

    # -- auth --------------------------------------------------------------
    @staticmethod
    def is_local(address: Any) -> bool:
        try:
            host = str(address[0] if isinstance(address, (tuple, list)) else address)
        except Exception:
            return False
        return host in _LOOPBACK

    @staticmethod
    def admin_header(headers) -> bool:
        try:
            return str(headers.get("X-Galaxy-Admin") or "").strip().lower() in _ADMIN_TRUE
        except Exception:
            return False

    def bearer_ok(self, headers) -> bool:
        key = self.gateway_key()
        if not key:
            return False
        auth = ""
        try:
            auth = str(headers.get("Authorization") or "").strip()
        except Exception:
            auth = ""
        if not auth.lower().startswith("bearer "):
            return False
        token = auth[7:].strip()
        if not token:
            return False
        return hmac.compare_digest(token, key)

    def authorize(self, client_address: Any, headers, scope: str) -> Optional[tuple]:
        """Return ``None`` when allowed, else ``(status, code, message)``."""
        if scope == "open":
            return None
        key = self.gateway_key()
        local = self.is_local(client_address)
        bearer = self.bearer_ok(headers)
        admin = self.admin_header(headers)
        gateway = self.cfg.get("gateway", {}) if isinstance(self.cfg.get("gateway"), dict) else {}
        allow_local_admin = bool(gateway.get("allow_local_admin", True))
        if scope == "api":
            if key:
                if bearer:
                    return None
                return (401, "unauthorized", "需要 Authorization: Bearer <gateway key>")
            if local:
                return None
            return (401, "unauthorized", "需要 Authorization: Bearer <gateway key>")
        if scope == "config_post":
            if admin:
                return None
            if bearer:
                return None
            if not key and local and allow_local_admin:
                return None
            if key and local and allow_local_admin and False:
                return None
            return (403, "admin_required", "需要 X-Galaxy-Admin: 1 或 Bearer gateway key")
        if scope == "admin":
            if admin or bearer:
                return None
            return (403, "admin_required", "需要 X-Galaxy-Admin: 1 或 Bearer gateway key")
        return (403, "forbidden", "未授权")

    def check_auth(self, client_address: Any, headers, scope: str) -> Optional[tuple]:
        return self.authorize(client_address, headers, scope)

    # -- cached hub health (never blocks the gateway) ----------------------
    def refresh_hub_health(self, timeout: float = 0.35) -> dict:
        try:
            hub = hub_health(self.cfg, timeout=timeout)
        except Exception as exc:  # noqa: BLE001
            hub = {"url": str((self.cfg.get("hub") or {}).get("url") or ""), "healthy": False, "error": str(exc)[:120]}
        with self._lock:
            self._hub_cache = {"at": time.monotonic(), "data": hub}
            self._hub_refreshing = False
        return hub

    def _hub_health_cached(self) -> dict:
        now = time.monotonic()
        with self._lock:
            data = self._hub_cache.get("data")
            age = now - float(self._hub_cache.get("at") or 0.0)
            start_bg = (data is None or age > 5.0) and not self._hub_refreshing
            if start_bg:
                self._hub_refreshing = True
        if start_bg:
            threading.Thread(
                target=lambda: self.refresh_hub_health(timeout=0.35),
                name="galaxy-hub-health",
                daemon=True,
            ).start()
        if data is None:
            url = str((self.cfg.get("hub") or {}).get("url") or "")
            return {"url": url, "healthy": False, "checking": True}
        return copy.deepcopy(data)

    # -- payloads ----------------------------------------------------------
    def health_payload(self) -> dict:
        cfg = self.cfg
        hub = self._hub_health_cached()
        try:
            errors = validate_config(cfg)
        except Exception:
            errors = ["config check failed"]
        main = cfg.get("main") if isinstance(cfg.get("main"), dict) else {}
        return {
            "ok": True,
            "service": SERVICE_NAME,
            "version": VERSION,
            "home": str(self.store.home),
            "time": iso_now(),
            "pid": os.getpid(),
            "started_at": self.started_at,
            "config_ok": not errors,
            "hub": {"url": hub.get("url"), "healthy": bool(hub.get("healthy"))},
            "models": {
                "main": {
                    "provider": main.get("provider", ""),
                    "model": main.get("model", ""),
                    "reasoning_effort": main.get("reasoning_effort", ""),
                },
                "providers": len(providers_list(cfg)),
            },
            "gateway": {
                "auth_enabled": bool(self.gateway_key()),
                "allow_local_admin": bool((cfg.get("gateway") or {}).get("allow_local_admin", True)),
            },
        }

    def models_payload(self) -> dict:
        cfg = self.cfg
        return {"object": "list", "data": all_model_entries(cfg, self.store.env)}

    def standalone_models_payload(self) -> dict:
        cfg = self.cfg
        providers = [provider_public(cfg, p, self.store.env) for p in providers_list(cfg) if isinstance(p, dict)]
        hub_url = str(cfg.get("hub", {}).get("url") or "").rstrip("/")
        hub_providers: list = []
        hub_info: dict = {"url": hub_url, "reachable": False, "providers": []}
        if hub_url:
            try:
                status, data, _text = request_json("GET", f"{hub_url}/api/model-providers", timeout=1.2)
                if status >= 200 and status < 300 and isinstance(data, dict):
                    hp = data.get("providers")
                    if isinstance(hp, list):
                        hub_providers = hp
                    hub_info = {"url": hub_url, "reachable": True, "providers": len(hub_providers)}
                else:
                    hub_info = {"url": hub_url, "reachable": False, "error": f"HTTP {status}"}
            except Exception as exc:  # noqa: BLE001 - Hub probe never blocks models
                hub_info = {"url": hub_url, "reachable": False, "error": str(exc)[:160]}
        configured_ids = {f"{p['provider']}::{p['model']}" for p in all_model_entries(cfg, self.store.env)}
        merged = [f"{p['provider']}::{p['model']}" for p in all_model_entries(cfg, self.store.env)]
        for hp in hub_providers:
            if not isinstance(hp, dict):
                continue
            pid = str(hp.get("id") or "")
            for m in hp.get("models") or []:
                mid = m.get("id") if isinstance(m, dict) else str(m)
                if pid and mid and f"{pid}::{mid}" not in configured_ids:
                    configured_ids.add(f"{pid}::{mid}")
                    merged.append(f"{pid}::{mid}")
        main = cfg.get("main") if isinstance(cfg.get("main"), dict) else {}
        return {
            "ok": True,
            "providers": providers,
            "hub_providers": hub_providers,
            "hub": hub_info,
            "models": all_model_entries(cfg, self.store.env),
            "merged_models": merged,
            "main": {
                "provider": main.get("provider", ""),
                "model": main.get("model", ""),
                "reasoning_effort": main.get("reasoning_effort", ""),
                "fallbacks": main.get("fallbacks", []),
            },
            "agents": cfg.get("agents", {}),
        }

    def status_payload(self) -> dict:
        cfg = self.cfg
        hub = self._hub_health_cached()
        phone_cfg = cfg.get("phone_runtime", {}) if isinstance(cfg.get("phone_runtime"), dict) else {}
        qq_cfg = cfg.get("qq_bridge", {}) if isinstance(cfg.get("qq_bridge"), dict) else {}

        def _side(cfg_section: dict, expected_services: tuple) -> dict:
            url = str(cfg_section.get("url") or "").rstrip("/")
            enabled = bool(cfg_section.get("enabled", True))
            out: dict = {"enabled": enabled, "url": url, "healthy": False}
            if not enabled:
                out["skipped"] = True
                return out
            healthy, data, err = probe_health(url, "/health", timeout=0.7)
            out["healthy"] = bool(healthy) and (
                not expected_services
                or not isinstance(data, dict)
                or not data.get("service")
                or str(data.get("service")) in expected_services
            )
            if isinstance(data, dict):
                for key in ("service", "version", "phone_held", "ok"):
                    if key in data and key != "ok":
                        out[key] = data[key]
            if err:
                out["error"] = err
            return out

        phone = _side(phone_cfg, ("galaxy-phone-runtime",))
        qq = _side(qq_cfg, ("galaxy-qq-bridge",))
        state = _read_state(self.store.home)
        gateway_cfg = cfg.get("gateway", {}) if isinstance(cfg.get("gateway"), dict) else {}
        gateway = {
            "host": gateway_cfg.get("host", "127.0.0.1"),
            "port": gateway_cfg.get("port", 18096),
            "pid": os.getpid(),
            "auth_enabled": bool(self.gateway_key()),
            "allow_local_admin": bool(gateway_cfg.get("allow_local_admin", True)),
            "api_key_env": gateway_cfg.get("api_key_env", ""),
        }
        main = cfg.get("main") if isinstance(cfg.get("main"), dict) else {}
        return {
            "ok": True,
            "service": SERVICE_NAME,
            "version": VERSION,
            "home": str(self.store.home),
            "config_path": str(self.store.path),
            "time": iso_now(),
            "hub": hub,
            "phone_runtime": phone,
            "qq_bridge": qq,
            "gateway": gateway,
            "state_file": str(self.store.home / "run" / "state.json"),
            "state": state,
            "models": {
                "main": {
                    "provider": main.get("provider", ""),
                    "model": main.get("model", ""),
                    "reasoning_effort": main.get("reasoning_effort", ""),
                },
                "agents": cfg.get("agents", {}),
                "providers": [
                    provider_public(cfg, p, self.store.env)
                    for p in providers_list(cfg)
                    if isinstance(p, dict)
                ],
            },
            "config": masked_config(cfg, self.store.env),
        }

    # -- request parsing ---------------------------------------------------
    def _model_override_or_raise(self, cfg: dict, model_ref: Any) -> Optional[dict]:
        if model_ref is None or model_ref == "":
            return None
        if not isinstance(model_ref, (str, dict)):
            raise InvalidRequest("model 必须是字符串")
        return resolve_override(cfg, model_ref)

    def parse_openai_request(self, body: Any) -> dict:
        cfg = self.cfg
        if not isinstance(body, dict):
            raise InvalidRequest("请求体必须是 JSON 对象")
        messages = body.get("messages")
        if not isinstance(messages, list) or not messages:
            raise InvalidRequest("messages 必须是非空数组")
        galaxy = body.get("galaxy") if isinstance(body.get("galaxy"), dict) else {}
        system_parts: list = []
        convo: list = []
        for item in messages:
            if not isinstance(item, dict):
                continue
            role = str(item.get("role") or "").strip().lower()
            content = text_from_content(item.get("content"))
            if role in ("system", "developer"):
                if content.strip():
                    system_parts.append(content.strip())
                continue
            if role in ("user", "assistant"):
                convo.append({"role": role, "content": content})
            # tools/function/other roles are ignored; tools are never forwarded.
        last_user = None
        for i in range(len(convo) - 1, -1, -1):
            if convo[i]["role"] == "user" and convo[i]["content"].strip():
                last_user = i
                break
        if last_user is None:
            raise InvalidRequest("messages 中需要至少一条非空 user 消息")
        text = convo[last_user]["content"].strip()
        prior_history = convo[:last_user]

        # thread strategy: explicit thread -> Hub thread history + last user only;
        # otherwise one-shot thr_openai_<uuid> with client history as external_history.
        raw_tid = galaxy.get("thread_id")
        thread_id = ""
        history: Optional[list] = None
        if raw_tid is not None and str(raw_tid).strip():
            if not isinstance(raw_tid, str):
                raise InvalidRequest("galaxy.thread_id 必须是字符串")
            thread_id = raw_tid.strip()
            history = None  # Hub thread already owns the earlier history
        else:
            thread_id = f"thr_openai_{uuid.uuid4().hex}"
            history = prior_history if prior_history else None

        # model resolution: provider::model or bare model id; unknown -> 400.
        model_ref = body.get("model")
        if (model_ref is None or model_ref == "") and galaxy.get("model") is not None:
            model_ref = galaxy.get("model")
        override = self._model_override_or_raise(cfg, model_ref)

        roleplay = None
        if "roleplay" in galaxy:
            roleplay = bool(galaxy.get("roleplay"))
        cues = _cues_from(galaxy.get("cues"))
        extra_parts = list(system_parts)
        g_extra = galaxy.get("extra_system")
        if isinstance(g_extra, str) and g_extra.strip():
            extra_parts.append(g_extra.strip())
        extra_system = "\n\n".join(extra_parts) if extra_parts else None
        sid = galaxy.get("session_id")
        session_id = str(sid).strip() if sid not in (None, "") else None

        max_rounds = None
        if galaxy.get("max_rounds") is not None:
            mr = _validate_opt_number(galaxy.get("max_rounds"), "galaxy.max_rounds", 1, 8, integer=True)
            max_rounds = int(mr)
        max_tokens = _validate_opt_number(body.get("max_tokens"), "max_tokens", 1, 131072, integer=True)
        temperature = _validate_opt_number(body.get("temperature"), "temperature", 0.0, 2.0)

        return {
            "kind": "openai",
            "thread_id": thread_id,
            "history": history,
            "text": text,
            "extra_system": extra_system,
            "roleplay": roleplay,
            "cues": cues,
            "model_override": override,
            "model_ref": model_ref,
            "requested_model": str(model_ref) if model_ref not in (None, "") else "",
            "stream": bool(body.get("stream")),
            "max_rounds": max_rounds,
            "max_tokens": max_tokens,
            "temperature": temperature,
            "session_id": session_id,
            "thread_id_given": bool(raw_tid),
        }

    def parse_native_request(self, body: Any) -> dict:
        cfg = self.cfg
        if not isinstance(body, dict):
            raise InvalidRequest("请求体必须是 JSON 对象")
        text = body.get("text")
        if not isinstance(text, str) or not text.strip():
            raise InvalidRequest("text 必须是非空字符串")
        raw_tid = body.get("thread_id")
        thread_id = None
        if raw_tid is not None and str(raw_tid).strip():
            if not isinstance(raw_tid, str):
                raise InvalidRequest("thread_id 必须是字符串")
            thread_id = raw_tid.strip()

        history_in = body.get("history")
        history: Optional[list] = None
        history_system_parts: list = []
        clean_history: list = []
        if isinstance(history_in, list):
            for item in history_in:
                if not isinstance(item, dict):
                    continue
                role = str(item.get("role") or "").strip().lower()
                content = text_from_content(item.get("content"))
                if role in ("system", "developer"):
                    if content.strip():
                        history_system_parts.append(content.strip())
                elif role in ("user", "assistant"):
                    if content.strip():
                        clean_history.append({"role": role, "content": content})
        # With an explicit thread_id the Hub thread owns history (avoid duplicates);
        # for a new thread the supplied history is the complete prior history.
        if not (isinstance(raw_tid, str) and raw_tid.strip()):
            history = normalize_external_history(clean_history, text.strip()) or None

        extra_parts: list = []
        sys_in = body.get("extra_system")
        if isinstance(sys_in, str) and sys_in.strip():
            extra_parts.append(sys_in.strip())
        for part in history_system_parts:
            if part not in extra_parts:
                extra_parts.append(part)
        extra_system = "\n\n".join(extra_parts) if extra_parts else None

        roleplay = None
        if "roleplay" in body and body.get("roleplay") is not None:
            roleplay = bool(body.get("roleplay"))
        cues = _cues_from(body.get("cues"))

        model_ref = body.get("model")
        provider = body.get("provider")
        if isinstance(provider, str):
            provider = provider.strip()
        if provider:
            if provider_by_id(cfg, provider) is None:
                raise ConfigError(
                    f"未知 provider：{provider}；可用 provider：{', '.join(str(p.get('id')) for p in providers_list(cfg) if isinstance(p, dict))}",
                    code="unknown_model",
                )
            if isinstance(model_ref, str) and "::" in model_ref:
                override = self._model_override_or_raise(cfg, model_ref)
            else:
                model_name = str(model_ref or "").strip()
                if not model_name:
                    main = cfg.get("main") if isinstance(cfg.get("main"), dict) else {}
                    if provider == main.get("provider"):
                        model_name = str(main.get("model") or "")
                    else:
                        prov = provider_by_id(cfg, provider) or {}
                        ms = normalize_models(prov.get("models"))
                        model_name = ms[0]["id"] if ms else ""
                if not model_name:
                    raise ConfigError(f"provider {provider} 没有可用模型", code="unknown_model")
                override = self._model_override_or_raise(cfg, {"provider": provider, "model": model_name})
        else:
            override = self._model_override_or_raise(cfg, model_ref)

        max_rounds = None
        if body.get("max_rounds") is not None:
            mr = _validate_opt_number(body.get("max_rounds"), "max_rounds", 1, 8, integer=True)
            max_rounds = int(mr)
        max_tokens = _validate_opt_number(body.get("max_tokens"), "max_tokens", 1, 131072, integer=True)
        temperature = _validate_opt_number(body.get("temperature"), "temperature", 0.0, 2.0)
        sid = body.get("session_id")
        session_id = str(sid).strip() if sid not in (None, "") else None
        title = body.get("title")
        title = str(title).strip() if isinstance(title, str) and title.strip() else None
        persist = bool(body.get("persist", True))

        return {
            "kind": "native",
            "thread_id": thread_id,
            "history": history,
            "text": text.strip(),
            "extra_system": extra_system,
            "roleplay": roleplay,
            "cues": cues,
            "model_override": override,
            "requested_model": str(model_ref or ""),
            "stream": bool(body.get("stream")),
            "max_rounds": max_rounds,
            "max_tokens": max_tokens,
            "temperature": temperature,
            "session_id": session_id,
            "title": title,
            "persist": persist,
        }

    # -- execution ---------------------------------------------------------
    def run_plan(self, plan: dict) -> tuple:
        progress_events: list = []

        def cb(event: dict) -> None:
            progress_events.append(event)

        kwargs = dict(
            thread_id=plan.get("thread_id"),
            history=plan.get("history"),
            extra_system=plan.get("extra_system"),
            roleplay=plan.get("roleplay"),
            cues=plan.get("cues"),
            model_override=plan.get("model_override"),
            max_rounds=plan.get("max_rounds"),
            persist=bool(plan.get("persist", True)),
            progress_cb=cb,
            max_tokens=plan.get("max_tokens"),
            temperature=plan.get("temperature"),
        )
        if plan.get("session_id"):
            kwargs["session_id"] = plan.get("session_id")
        if plan.get("title"):
            kwargs["title"] = plan.get("title")
        result = self.orchestrator.run_turn(plan["text"], **kwargs)
        return result, progress_events

    def openai_completion_payload(self, result: dict, plan: dict) -> dict:
        created = int(time.time())
        usage = ensure_usage(result, plan.get("text", ""))
        model = str(result.get("model") or plan.get("requested_model") or "galaxy")
        return {
            "id": f"chatcmpl-{uuid.uuid4().hex}",
            "object": "chat.completion",
            "created": created,
            "model": model,
            "choices": [
                {
                    "index": 0,
                    "message": {"role": "assistant", "content": str(result.get("speech") or EMPTY_REPLY_FALLBACK)},
                    "finish_reason": "stop",
                }
            ],
            "usage": usage,
            "galaxy": build_galaxy_meta(result),
        }

    def do_config_patch(self, body: Any) -> dict:
        if not isinstance(body, dict):
            raise InvalidRequest("配置更新必须是 JSON 对象")
        old_gateway = dict(self.cfg.get("gateway") or {}) if isinstance(self.cfg.get("gateway"), dict) else {}
        self.store.apply_patch(body)
        new_gateway = self.cfg.get("gateway") if isinstance(self.cfg.get("gateway"), dict) else {}
        restart_required = (
            old_gateway.get("host") != new_gateway.get("host")
            or old_gateway.get("port") != new_gateway.get("port")
        )
        sync = try_sync_to_hub(self.cfg, self.store.env, timeout=6.0)
        with self._lock:
            self._hub_cache["at"] = 0.0  # refresh hub health lazily on next probe
        self.log("info", f"config updated; sync ok={bool(sync.get('ok'))}")
        out = {
            "ok": True,
            "saved": True,
            "path": str(self.store.path),
            "config": self.store.masked(),
            "sync": sync,
        }
        if restart_required:
            out["restart_required"] = True
            out["warning"] = "gateway.host/port 已修改，重启网关后生效"
        return out

    def do_reload(self) -> dict:
        self.store.reload()
        ensure_valid_config(self.cfg)
        with self._lock:
            self._hub_cache["at"] = 0.0
        self.log("info", "config reloaded")
        return {"ok": True, "reloaded": True, "path": str(self.store.path), "config": self.store.masked()}

    def do_stop(self, server) -> dict:
        """Stop own services (verified PIDs) and shut down this gateway."""
        home = self.store.home
        env = self.store.env
        stopped: list = []
        skipped: list = []
        try:
            from . import services as svc

            stop_res = svc.stop_home(
                home,
                env=env,
                include_gateway=False,
                reason="gateway_stop",
            )
            stopped = stop_res.get("stopped", [])
            skipped = stop_res.get("skipped", [])
            state = svc.read_state(home)
            gw_pid = state.get("gateway_pid") if isinstance(state, dict) else None
            gw_pid = int(gw_pid) if isinstance(gw_pid, (int, float)) and int(gw_pid) > 0 else None
            me = os.getpid()

            def _delayed_shutdown() -> None:
                time.sleep(0.35)
                if gw_pid and gw_pid != me:
                    try:
                        svc.terminate_owned_pid(gw_pid, home, "gateway", env=env)
                    except Exception:
                        pass
                else:
                    try:
                        if server is not None:
                            server.shutdown()
                    except Exception:
                        pass

            threading.Thread(target=_delayed_shutdown, name="galaxy-stop-gateway", daemon=True).start()
            return {
                "ok": True,
                "stopping": True,
                "stopped": stopped,
                "skipped": skipped,
                "gateway_pid": gw_pid or me,
                "self_gateway": gw_pid in (None, me),
            }
        except Exception as exc:  # noqa: BLE001
            self.log("warn", f"stop failed: {type(exc).__name__}")
            return {"ok": False, "code": "stop_failed", "error": str(exc)[:200], "stopped": stopped, "skipped": skipped}


# ---------------------------------------------------------------------------
# HTTP handler
# ---------------------------------------------------------------------------


class GatewayHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "GalaxyStandalone/1.0"
    sys_version = ""

    # -- logging: method/path/status only, no queries/bodies/keys ----------
    def log_request(self, code: Any = "-", size: Any = "-") -> None:  # noqa: D401
        app = getattr(self.server, "app", None)
        if app is None:
            return
        path = urlsplit(getattr(self, "path", "") or "").path or "/"
        try:
            app.log("info", f"{getattr(self, 'command', '-')} {path} {code}")
        except Exception:
            pass

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        # Suppress stdlib stderr logging (it could echo query strings); we use
        # log_request above.  Errors are handled explicitly by the gateway.
        return

    def log_error(self, format: str, *args: Any) -> None:  # noqa: A002
        app = getattr(self.server, "app", None)
        if app is not None:
            try:
                path = urlsplit(getattr(self, "path", "") or "").path or "/"
                app.log("warn", f"{getattr(self, 'command', '-')} {path} handler error")
            except Exception:
                pass
        return

    # -- helpers -----------------------------------------------------------
    def _app(self) -> GatewayApp:
        return self.server.app  # type: ignore[attr-defined]

    def _send_bytes(self, status: int, body: bytes, content_type: str, extra_headers: Any = None) -> None:
        extra = list(extra_headers.items()) if isinstance(extra_headers, dict) else list(extra_headers or [])
        extra_keys = {str(k).lower() for k, _ in extra}
        try:
            self.send_response(int(status))
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            if "cache-control" not in extra_keys:
                self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            for k, v in extra:
                lk = str(k).lower()
                if lk in ("content-type", "content-length") or lk in _HOP_BY_HOP_HEADERS:
                    continue
                clean_v = str(v).replace("\r", "").replace("\n", "")
                self.send_header(str(k), clean_v)
            self.end_headers()
            if body and getattr(self, "command", "") != "HEAD":
                self.wfile.write(body)
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, OSError):
            self.close_connection = True

    def _send_json(self, status: int, payload: Any, extra_headers: Optional[dict] = None) -> None:
        try:
            raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        except (TypeError, ValueError):
            raw = json.dumps({"ok": False, "code": "internal_error", "error": "响应序列化失败"}).encode("utf-8")
            status = 500
        self._send_bytes(status, raw, "application/json; charset=utf-8", extra_headers)

    def _send_error(self, status: int, code: str, message: str, extra: Optional[dict] = None) -> None:
        payload: dict = {"ok": False, "code": str(code), "error": str(message)}
        if extra:
            payload.update(extra)
        headers = {}
        if status == 401:
            headers["WWW-Authenticate"] = "Bearer"
        self._send_json(status, payload, headers)

    def _send_auth_failure(self, result: tuple) -> None:
        status, code, message = result
        self._send_error(status, code, message)

    def _read_body(self) -> bytes:
        te = str(self.headers.get("Transfer-Encoding") or "").strip().lower()
        if "chunked" in te:
            raise StandaloneError("不支持 Transfer-Encoding: chunked，请提供 Content-Length", code="length_required", status=411)
        raw_len = self.headers.get("Content-Length")
        if raw_len is None:
            length = 0
        else:
            try:
                length = int(str(raw_len).strip())
            except (TypeError, ValueError):
                raise StandaloneError("Content-Length 无效", code="bad_request", status=400)
        if length < 0:
            raise StandaloneError("Content-Length 无效", code="bad_request", status=400)
        if length > MAX_BODY_BYTES:
            self.close_connection = True
            raise StandaloneError(
                f"请求体超过上限（{MAX_BODY_BYTES // (1024 * 1024)} MiB）",
                code="payload_too_large",
                status=413,
            )
        data = b""
        remaining = length
        try:
            while remaining > 0:
                chunk = self.rfile.read(remaining)
                if not chunk:
                    break
                data += chunk
                remaining -= len(chunk)
        except (OSError, ValueError):
            raise StandaloneError("读取请求体失败", code="bad_request", status=400)
        if len(data) != length:
            raise StandaloneError("请求体不完整", code="bad_request", status=400)
        return data

    def _parse_json(self, raw: bytes, *, allow_empty: bool = False) -> Any:
        if not raw:
            if allow_empty:
                return {}
            raise StandaloneError("请求体不能为空（需要 JSON 对象）", code="bad_request", status=400)
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError:
            raise StandaloneError("请求体必须是 UTF-8 编码", code="bad_request", status=400)
        try:
            return json.loads(text)
        except ValueError as exc:
            raise StandaloneError("请求体不是合法 JSON", code="invalid_json", status=400, detail=str(exc)[:120])

    # -- UI static hosting, same-origin proxy and layouts -------------------
    def _origin_allowed(self) -> bool:
        origin = self.headers.get("Origin")
        if origin is None or not str(origin).strip():
            return True
        host_header = str(self.headers.get("Host") or "").strip()
        if not host_header:
            return False
        try:
            o = urlsplit(str(origin).strip())
            h = urlsplit("//" + host_header)
            if (o.scheme or "").lower() not in ("http", "https") or not o.hostname or not h.hostname:
                return False
            o_port = o.port if o.port is not None else (443 if o.scheme.lower() == "https" else 80)
            h_port = h.port if h.port is not None else (443 if o.scheme.lower() == "https" else 80)
            return (o.hostname.lower(), o_port) == (h.hostname.lower(), h_port)
        except ValueError:
            return False

    def _ui_api_auth_ok(self, app: GatewayApp) -> bool:
        key = app.gateway_key()
        if key:
            if app.bearer_ok(self.headers) or app.admin_header(self.headers):
                return True
            self._send_auth_failure((401, "unauthorized", "需要 Authorization: Bearer <gateway key> 或 X-Galaxy-Admin"))
            return False
        if app.is_local(self.client_address):
            return True
        self._send_auth_failure((401, "unauthorized", "需要 Authorization: Bearer <gateway key>"))
        return False

    def _send_static_file(self, path: Path) -> None:
        try:
            data = path.read_bytes()
        except OSError:
            self._send_error(404, "not_found", "资源不存在")
            return
        self._send_bytes(
            200,
            data,
            mime_for(path),
            {
                "Cache-Control": cache_control_for(path),
                "Service-Worker-Allowed": "/ui/",
            },
        )

    def _send_ui_missing_page(self, app: GatewayApp, ui_dir: Path) -> None:
        self._send_bytes(
            200,
            missing_ui_html(Path(app.store.home), ui_dir),
            "text/html; charset=utf-8",
            {"Cache-Control": "no-cache", "Service-Worker-Allowed": "/ui/"},
        )

    def _handle_ui_static(self, app: GatewayApp, raw_path: str) -> None:
        if raw_path == "/ui":
            self._send_bytes(
                302,
                b"",
                "text/plain; charset=utf-8",
                {"Location": "/ui/", "Service-Worker-Allowed": "/ui/"},
            )
            return
        decoded = unquote(raw_path)
        rel = decoded[len("/ui/") :] if decoded.startswith("/ui/") else ""
        ui_dir = resolve_ui_dir(app.store)
        index_path = safe_relative_path(ui_dir, "index.html")
        index_ok = bool(index_path is not None and index_path.is_file())

        # Traversal / backslash attempts are always rejected (never SPA fallback).
        raw_segments = rel.split("/")
        if ".." in raw_segments or "\\" in rel or "\x00" in rel:
            self._send_error(404, "not_found", "资源不存在")
            return
        if not ui_enabled(app.cfg):
            self._send_error(404, "ui_disabled", "Web 用户界面已在配置中禁用")
            return
        if rel in ("", "index.html"):
            if index_ok and index_path is not None:
                self._send_static_file(index_path)
            else:
                self._send_ui_missing_page(app, ui_dir)
            return
        target = safe_relative_path(ui_dir, rel)
        if target is None or target.name.lower().endswith(".symbols"):
            self._send_error(404, "not_found", "资源不存在")
            return
        if target.is_file():
            self._send_static_file(target)
            return
        last_seg = rel.rstrip("/").rsplit("/", 1)[-1]
        if last_seg and "." not in last_seg:
            if index_ok and index_path is not None:
                self._send_static_file(index_path)
            else:
                self._send_ui_missing_page(app, ui_dir)
            return
        self._send_error(404, "not_found", "资源不存在")

    def _try_ui_root_asset(self, app: GatewayApp, raw_path: str) -> bool:
        decoded = unquote(raw_path)
        if not is_flutter_root_asset(decoded) or not ui_enabled(app.cfg):
            return False
        rel = decoded.lstrip("/")
        if not rel or ".." in rel.split("/") or "\\" in rel or rel.lower().endswith(".symbols"):
            return False
        ui_dir = resolve_ui_dir(app.store)
        target = safe_relative_path(ui_dir, rel)
        if target is not None and target.is_file():
            self._send_static_file(target)
            return True
        return False

    def _handle_layouts(self, app: GatewayApp, method: str, body_bytes: bytes) -> None:
        if not self._origin_allowed():
            self._send_json(403, {"ok": False, "code": "ORIGIN_FORBIDDEN", "error": "跨源请求被拒绝"})
            return
        if not self._ui_api_auth_ok(app):
            return
        if method == "GET":
            with app._lock:
                layouts = load_layouts(app.store.home)
            self._send_json(200, {"ok": True, "layouts": layouts})
            return
        payload = self._parse_json(body_bytes)
        if not isinstance(payload, dict):
            raise InvalidRequest("请求体必须是 JSON 对象")
        lid = payload.get("id")
        if not isinstance(lid, str) or not LAYOUT_ID_RE.match(lid):
            raise StandaloneError("布局 id 非法（需匹配 ^[A-Za-z0-9_-]{1,64}$）", code="invalid_layout_id", status=400)
        if "data" not in payload:
            raise InvalidRequest("缺少 data 字段")
        data = payload["data"]
        try:
            size = layout_data_size(data)
        except (TypeError, ValueError):
            raise InvalidRequest("data 必须是可序列化的 JSON")
        if size > MAX_LAYOUT_DATA_BYTES:
            raise StandaloneError("布局 data 超过 256KB 上限", code="layout_too_large", status=413)
        with app._lock:
            layouts = load_layouts(app.store.home)
            layouts[lid] = data
            save_layouts(app.store.home, layouts)
        self._send_json(200, {"ok": True, "id": lid})

    def _proxy_forward_headers(self, app: GatewayApp, target: str) -> dict:
        hop = set(_HOP_BY_HOP_HEADERS)
        for token in str(self.headers.get("Connection") or "").split(","):
            if token.strip():
                hop.add(token.strip().lower())
        fwd: dict = {}
        for k, v in self.headers.items():
            lk = k.lower()
            if lk in hop or lk.startswith("proxy-"):
                continue
            if lk in ("origin", "referer", "accept-encoding", "x-galaxy-admin", "x-qq-bridge-admin", "authorization"):
                continue
            fwd[str(k)] = str(v)
        fwd["Accept"] = self.headers.get("Accept") or "*/*"
        fwd["Accept-Encoding"] = "identity"
        fwd["Connection"] = "close"

        env = app.store.env if app.store is not None else {}
        if target in ("hub", "phone"):
            hub_cfg = app.cfg.get("hub") if isinstance(app.cfg.get("hub"), dict) else {}
            hub_env_name = str(hub_cfg.get("api_key_env") or "GALAXY_PLUGIN_API_KEY").strip()
            has_client_key = any(k.lower() == "x-galaxy-key" for k in fwd)
            if not has_client_key:
                hub_key = (env.get(hub_env_name) if env else None) or (env.get("GALAXY_PLUGIN_API_KEY") if env else None)
                hub_key = hub_key or os.environ.get(hub_env_name) or os.environ.get("GALAXY_PLUGIN_API_KEY")
                if hub_key:
                    fwd["X-Galaxy-Key"] = str(hub_key)
            fwd["X-Galaxy-Admin"] = "1"
        else:
            qq_cfg = app.cfg.get("qq_bridge") if isinstance(app.cfg.get("qq_bridge"), dict) else {}
            admin_env = str(qq_cfg.get("admin_key_env") or "QQ_BRIDGE_ADMIN_KEY").strip()
            admin_key = (env.get(admin_env) if env else None) or os.environ.get(admin_env)
            if admin_key:
                fwd["X-QQ-Bridge-Admin"] = str(admin_key)
        return fwd

    def _handle_gateway_proxy(self, app: GatewayApp, method: str, raw_path: str, query: str, body_bytes: Optional[bytes]) -> None:
        if not self._origin_allowed():
            self._send_json(403, {"ok": False, "code": "ORIGIN_FORBIDDEN", "error": "跨源请求被拒绝"})
            return
        if raw_path in ("/gateway", "/gateway/"):
            self._send_error(404, "unknown_proxy_target", "未知的代理目标（支持 hub / phone / qq）")
            return
        remainder = raw_path[len("/gateway/") :]
        target, _sep, tail = remainder.partition("/")
        if target not in _PROXY_TARGETS:
            self._send_error(404, "unknown_proxy_target", f"未知的代理目标：{target}")
            return

        decoded_tail = unquote(tail)
        rest = tail.lstrip("/")
        if (
            tail.startswith("//")
            or decoded_tail.startswith("//")
            or unquote(rest).lstrip("/").lower().startswith(("http://", "https://"))
            or "\\" in decoded_tail
            or any(ord(ch) < 32 for ch in decoded_tail)
        ):
            self._send_error(400, "invalid_proxy_path", "非法的代理路径")
            return

        if method == "OPTIONS":
            self._send_bytes(204, b"", "text/plain; charset=utf-8", {"Allow": "GET, POST, PUT, DELETE, PATCH, OPTIONS"})
            return
        if method not in ("GET", "POST", "PUT", "DELETE", "PATCH", "HEAD"):
            self._send_error(405, "method_not_allowed", f"代理不支持的方法：{method}")
            return
        if not self._ui_api_auth_ok(app):
            return

        section_key = _PROXY_TARGETS[target]
        sec = app.cfg.get(section_key) if isinstance(app.cfg.get(section_key), dict) else {}
        base_url = str(sec.get("url") or "").strip()
        try:
            base_split = urlsplit(base_url)
            scheme = (base_split.scheme or "").lower()
            hostname = (base_split.hostname or "").lower()
            port = base_split.port or (443 if scheme == "https" else 80)
        except ValueError:
            self._send_error(502, "gateway_upstream_unreachable", "上游 URL 配置无效")
            return
        if scheme not in ("http", "https") or hostname not in LOOPBACK_HOSTNAMES:
            self._send_json(403, {"ok": False, "code": "proxy_non_loopback_forbidden", "error": "代理目标必须是本机回环地址"})
            return

        base_path = (base_split.path or "").rstrip("/")
        up_path = (base_path + "/" + rest) if rest else (base_path + "/")
        if query:
            up_path = f"{up_path}?{query}"

        if body_bytes is None:
            body_bytes = self._read_body() if method in ("POST", "PUT", "PATCH", "DELETE") else b""

        if target == "hub":
            timeout = 180.0 if "/api/turn" in raw_path else 90.0
        else:
            timeout = _PROXY_TIMEOUTS.get(target, 90.0)

        fwd_headers = self._proxy_forward_headers(app, target)
        conn: Any = None
        try:
            if scheme == "https":
                conn = http.client.HTTPSConnection(hostname, port, timeout=timeout)
            else:
                conn = http.client.HTTPConnection(hostname, port, timeout=timeout)
            conn.request(method, up_path, body=(body_bytes if (body_bytes or method in ("POST", "PUT", "PATCH", "DELETE")) else None), headers=fwd_headers)
            resp = conn.getresponse()
            content_type = resp.getheader("Content-Type") or "application/octet-stream"

            if content_type.lower().startswith("text/event-stream"):
                try:
                    self.send_response(int(resp.status))
                    self.send_header("Content-Type", content_type)
                    self.send_header("Cache-Control", "no-cache")
                    self.send_header("Connection", "close")
                    self.send_header("X-Accel-Buffering", "no")
                    self.end_headers()
                    self.close_connection = True
                    self.wfile.flush()
                    while True:
                        chunk = resp.read1(65536)
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                        self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, OSError):
                    self.close_connection = True
                finally:
                    try:
                        conn.close()
                    except Exception:
                        pass
                return

            raw = resp.read(MAX_PROXY_RESPONSE_BYTES + 1)
            status = int(resp.status)
            out_headers = []
            for k, v in resp.getheaders():
                lk = k.lower()
                if lk in _HOP_BY_HOP_HEADERS or lk.startswith("proxy-") or lk in ("content-type", "server", "date"):
                    continue
                out_headers.append((k, v))
            conn.close()
            if len(raw) > MAX_PROXY_RESPONSE_BYTES:
                self._send_error(502, "proxy_response_too_large", "上游响应超过 64MB 上限")
                return
            self._send_bytes(status, raw, content_type, out_headers)
        except Exception as exc:  # noqa: BLE001 - upstream failures become structured 502
            try:
                if conn is not None:
                    conn.close()
            except Exception:
                pass
            message = f"{type(exc).__name__}: {exc}"[:240]
            secrets = []
            env = app.store.env if app.store is not None else {}
            for s in (
                app.gateway_key(),
                (env or {}).get("GALAXY_PLUGIN_API_KEY"),
                os.environ.get("GALAXY_PLUGIN_API_KEY"),
                (env or {}).get("QQ_BRIDGE_ADMIN_KEY"),
                os.environ.get("QQ_BRIDGE_ADMIN_KEY"),
            ):
                if s and isinstance(s, str):
                    secrets.append(s)
            for s in secrets:
                message = message.replace(s, "***")
            self._send_json(
                502,
                {
                    "ok": False,
                    "code": "gateway_upstream_unreachable",
                    "target": target,
                    "error": message,
                },
            )

    # -- SSE ---------------------------------------------------------------
    def _start_sse(self) -> bool:
        try:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-cache, no-transform")
            self.send_header("Connection", "close")
            self.send_header("X-Accel-Buffering", "no")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.end_headers()
            self.close_connection = True
            self.wfile.flush()
            return True
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, OSError):
            self.close_connection = True
            return False

    def _sse_write(self, text: str) -> bool:
        try:
            self.wfile.write(text.encode("utf-8"))
            self.wfile.flush()
            return True
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, OSError):
            self.close_connection = True
            return False

    def _sse_data(self, payload: str) -> bool:
        return self._sse_write(f"data: {payload}\n\n")

    def _sse_event(self, event: str, payload: str) -> bool:
        # Multi-line payloads are emitted as multiple data lines (SSE joins them).
        lines = payload.split("\n")
        body = "".join(f"data: {line}\n" for line in lines)
        return self._sse_write(f"event: {event}\n{body}\n")

    @staticmethod
    def _plain_sse_text(text: str) -> str:
        """Emit raw text as SSE ``data:`` line(s) without breaking framing."""
        lines = str(text).replace("\r\n", "\n").replace("\r", "\n").split("\n")
        return "".join(f"data: {line}\n" for line in lines) + "\n"

    def _stream_openai(self, result: dict, plan: dict) -> None:
        created = int(time.time())
        cid = f"chatcmpl-{uuid.uuid4().hex}"
        model = str(result.get("model") or plan.get("requested_model") or "galaxy")
        galaxy = build_galaxy_meta(result)
        base = {"id": cid, "object": "chat.completion.chunk", "created": created, "model": model}

        def chunk(delta: dict, finish: Any = None, galaxy_meta: Optional[dict] = None) -> str:
            obj = dict(base)
            obj["choices"] = [{"index": 0, "delta": delta, "finish_reason": finish}]
            if galaxy_meta is not None:
                obj["galaxy"] = galaxy_meta
            return json.dumps(obj, ensure_ascii=False)

        if not self._start_sse():
            return
        if not self._sse_data(chunk({"role": "assistant"})):
            return
        speech = str(result.get("speech") or EMPTY_REPLY_FALLBACK)
        for piece in chunk_text(speech, 24):
            if not self._sse_data(chunk({"content": piece})):
                return
        if not self._sse_data(chunk({}, "stop", galaxy)):
            return
        self._sse_data("[DONE]")

    def _stream_native(self, result: dict, plan: dict, progress_events: list) -> None:
        galaxy = build_galaxy_meta(result)
        if not self._start_sse():
            return
        meta = {
            "type": "meta",
            "ok": True,
            "service": SERVICE_NAME,
            "version": VERSION,
            "thread_id": result.get("thread_id"),
            "model": result.get("model"),
            "provider": result.get("provider"),
            "role": "assistant",
        }
        if not self._sse_event("galaxy", json.dumps(meta, ensure_ascii=False)):
            return
        for event in progress_events:
            ev = dict(event)
            ev.setdefault("type", "galaxy_status")
            if not self._sse_event("galaxy", json.dumps(ev, ensure_ascii=False)):
                return
        speech = str(result.get("speech") or EMPTY_REPLY_FALLBACK)
        for piece in chunk_text(speech, 24):
            if not self._sse_write(f"event: content\n{self._plain_sse_text(piece)}"):
                return
        done = {
            "type": "done",
            "ok": True,
            "thread_id": result.get("thread_id"),
            "model": result.get("model"),
            "provider": result.get("provider"),
            "speech": speech,
            "galaxy": galaxy,
        }
        if not self._sse_event("galaxy", json.dumps(done, ensure_ascii=False)):
            return
        self._sse_data("[DONE]")

    # -- dispatch ----------------------------------------------------------
    def _handle(self, method: str, raw_body: Optional[bytes]) -> None:
        app = self._app()
        try:
            self._dispatch(app, method, raw_body)
        except StandaloneError as exc:
            status = exc.status if exc.status is not None else 500
            if status < 400 or status > 599:
                status = 400
            if status >= 500:
                app.log("warn", f"{method} {urlsplit(self.path).path} -> {status} {exc.code}")
            self._send_error(status, exc.code, exc.message, {"detail": exc.detail} if exc.detail not in (None, "", {}, []) else None)
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            self.close_connection = True
        except Exception as exc:  # noqa: BLE001
            app.log("error", f"{method} {urlsplit(self.path).path} internal error: {type(exc).__name__}")
            try:
                app.log("error", traceback.format_exc().strip().splitlines()[-1][:300])
            except Exception:
                pass
            self._send_error(500, "internal_error", "服务器内部错误（细节已记录日志，未回显请求内容）")

    def _dispatch(self, app: GatewayApp, method: str, raw_body: Optional[bytes]) -> None:
        parsed_url = urlsplit(self.path)
        raw_path = parsed_url.path or "/"
        path = raw_path
        if len(path) > 1 and path.endswith("/"):
            path = path.rstrip("/")

        if raw_path == "/gateway" or raw_path.startswith("/gateway/"):
            self._handle_gateway_proxy(app, method, raw_path, parsed_url.query, raw_body)
            return

        if path == "/api/ui/layouts" and method in ("GET", "POST"):
            self._handle_layouts(app, method, raw_body if raw_body is not None else b"")
            return

        if method in ("GET", "HEAD"):
            if raw_path == "/ui" or raw_path.startswith("/ui/"):
                self._handle_ui_static(app, raw_path)
                return
            if path == "/health":
                self._send_json(200, app.health_payload())
                return
            if path == "/v1/models":
                fail = app.check_auth(self.client_address, self.headers, "api")
                if fail:
                    self._send_auth_failure(fail)
                    return
                self._send_json(200, app.models_payload())
                return
            if path == "/api/standalone/status":
                fail = app.check_auth(self.client_address, self.headers, "api")
                if fail:
                    self._send_auth_failure(fail)
                    return
                self._send_json(200, app.status_payload())
                return
            if path == "/api/standalone/config":
                fail = app.check_auth(self.client_address, self.headers, "api")
                if fail:
                    self._send_auth_failure(fail)
                    return
                self._send_json(
                    200,
                    {
                        "ok": True,
                        "home": str(app.store.home),
                        "path": str(app.store.path),
                        "config": app.store.masked(),
                    },
                )
                return
            if path == "/api/standalone/models":
                fail = app.check_auth(self.client_address, self.headers, "api")
                if fail:
                    self._send_auth_failure(fail)
                    return
                self._send_json(200, app.standalone_models_payload())
                return
            if self._try_ui_root_asset(app, raw_path):
                return
            self._send_error(404, "not_found", f"未知路径：GET {path}")
            return

        if method != "POST":
            self._send_error(405, "method_not_allowed", f"不支持的 HTTP 方法：{method}")
            return

        # Read body first (bounded; 4 MiB) so auth failures do not corrupt keep-alive.
        body_bytes = raw_body if raw_body is not None else b""
        if path == "/v1/chat/completions":
            fail = app.check_auth(self.client_address, self.headers, "api")
            if fail:
                self._send_auth_failure(fail)
                return
            payload = self._parse_json(body_bytes)
            plan = app.parse_openai_request(payload)
            result, progress = app.run_plan(plan)
            if plan.get("stream"):
                self._stream_openai(result, plan)
            else:
                self._send_json(200, app.openai_completion_payload(result, plan))
            return

        if path == "/api/standalone/chat":
            fail = app.check_auth(self.client_address, self.headers, "api")
            if fail:
                self._send_auth_failure(fail)
                return
            payload = self._parse_json(body_bytes)
            plan = app.parse_native_request(payload)
            result, progress = app.run_plan(plan)
            if plan.get("stream"):
                self._stream_native(result, plan, progress)
            else:
                self._send_json(200, result)
            return

        if path == "/api/standalone/config":
            fail = app.check_auth(self.client_address, self.headers, "config_post")
            if fail:
                self._send_auth_failure(fail)
                return
            payload = self._parse_json(body_bytes)
            out = app.do_config_patch(payload)
            self._send_json(200, out)
            return

        if path == "/api/standalone/reload":
            fail = app.check_auth(self.client_address, self.headers, "admin")
            if fail:
                self._send_auth_failure(fail)
                return
            raw = self._parse_json(body_bytes, allow_empty=True) if body_bytes else {}
            if not isinstance(raw, dict):
                raise InvalidRequest("请求体必须是 JSON 对象")
            out = app.do_reload()
            self._send_json(200, out)
            return

        if path == "/api/standalone/stop":
            fail = app.check_auth(self.client_address, self.headers, "admin")
            if fail:
                self._send_auth_failure(fail)
                return
            if body_bytes:
                raw = self._parse_json(body_bytes, allow_empty=True)
                if not isinstance(raw, dict):
                    raise InvalidRequest("请求体必须是 JSON 对象")
            out = app.do_stop(self.server)
            self._send_json(200, out)
            return

        self._send_error(404, "not_found", f"未知路径：POST {path}")

    # -- HTTP verbs --------------------------------------------------------
    def do_GET(self) -> None:  # noqa: N802
        self._handle("GET", b"")

    def do_POST(self) -> None:  # noqa: N802
        try:
            raw = self._read_body()
        except StandaloneError as exc:
            status = exc.status if exc.status is not None else 400
            if status == 413:
                app = self._app()
                app.log("warn", f"POST {urlsplit(self.path).path} -> 413 payload_too_large")
            self._send_error(status, exc.code, exc.message)
            return
        except Exception as exc:  # noqa: BLE001
            self._app().log("error", f"POST body read error: {type(exc).__name__}")
            self._send_error(400, "bad_request", "读取请求体失败")
            return
        self._handle("POST", raw)

    def do_PUT(self) -> None:  # noqa: N802
        self._handle("PUT", None)

    def do_DELETE(self) -> None:  # noqa: N802
        self._handle("DELETE", None)

    def do_PATCH(self) -> None:  # noqa: N802
        self._handle("PATCH", None)

    def do_HEAD(self) -> None:  # noqa: N802
        self._handle("HEAD", b"")

    def do_OPTIONS(self) -> None:  # noqa: N802
        raw_path = urlsplit(self.path).path or "/"
        if raw_path == "/gateway" or raw_path.startswith("/gateway/"):
            self._handle("OPTIONS", b"")
            return
        self._send_bytes(
            204,
            b"",
            "text/plain; charset=utf-8",
            {"Allow": "GET, POST, OPTIONS", "Access-Control-Allow-Origin": "http://127.0.0.1"},
        )


class GatewayHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 64

    def __init__(self, server_address, app: GatewayApp) -> None:
        self.app = app
        super().__init__(server_address, GatewayHandler)

    def handle_error(self, request, client_address) -> None:  # noqa: D401
        # Suppress default traceback to stderr; log only the exception class.
        try:
            self.app.log("warn", f"connection error from {client_address[0] if client_address else '?'}")
        except Exception:
            pass


def create_gateway_server(
    store: ConfigStore,
    *,
    host: Optional[str] = None,
    port: Optional[int] = None,
    orchestrator: Optional[Orchestrator] = None,
    quiet: bool = False,
    logger=None,
) -> GatewayHTTPServer:
    """Bind and return a :class:`GatewayHTTPServer` (does not serve yet)."""
    cfg = store.data
    gw = cfg.get("gateway") if isinstance(cfg.get("gateway"), dict) else {}
    bind_host = str(host if host is not None else gw.get("host") or "127.0.0.1").strip()
    if bind_host.lower() not in ("127.0.0.1", "localhost", "::1"):
        raise StandaloneError(
            "gateway 只允许绑定回环地址（127.0.0.1 / localhost / ::1）",
            code="config_invalid",
            status=400,
        )
    if host is None and port is None:
        errors = validate_config(cfg)
        if errors:
            raise ConfigError("配置无效：" + "；".join(errors[:6]), detail=errors)
    bind_port = int(port if port is not None else gw.get("port", 18096))
    app = GatewayApp(store, orchestrator, quiet=quiet, logger=logger)
    try:
        server = GatewayHTTPServer((bind_host, bind_port), app)
    except OSError as exc:
        raise StandaloneError(
            f"无法绑定网关端口 {bind_host}:{bind_port}（{exc}）；请修改 gateway.port 或停止占用进程",
            code="port_in_use",
            status=500,
            detail={"host": bind_host, "port": bind_port, "errno": getattr(exc, "errno", None)},
        ) from exc
    app._server = server
    # Warm the Hub health cache once (bounded) so /health never blocks on a probe.
    try:
        app.refresh_hub_health(timeout=0.35)
    except Exception:
        pass
    return server


def serve_gateway(
    store: ConfigStore,
    *,
    host: Optional[str] = None,
    port: Optional[int] = None,
    quiet: bool = False,
    logger=None,
) -> int:
    """Run the gateway in the current process until interrupted."""
    server = create_gateway_server(store, host=host, port=port, quiet=quiet, logger=logger)
    actual_host, actual_port = server.server_address[0], server.server_address[1]
    app = server.app
    app.log("info", f"gateway listening on http://{actual_host}:{actual_port} home={store.home}")
    if quiet is False:
        print(
            f"[galaxy-standalone] gateway listening on http://{actual_host}:{actual_port} "
            f"home={store.home} (Ctrl+C to stop)",
            flush=True,
        )
    try:
        server.serve_forever(poll_interval=0.25)
    except KeyboardInterrupt:
        pass
    finally:
        try:
            server.server_close()
        except Exception:
            pass
    return 0


__all__ = [
    "MAX_BODY_BYTES",
    "SERVICE_NAME",
    "VERSION",
    "GatewayApp",
    "GatewayHandler",
    "GatewayHTTPServer",
    "create_gateway_server",
    "serve_gateway",
    "build_galaxy_meta",
    "ensure_usage",
    "resolve_ui_dir",
]
