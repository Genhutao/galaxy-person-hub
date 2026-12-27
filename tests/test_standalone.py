"""Offline tests for the independent Galaxy backend (galaxy_standalone).

Uses temporary homes, random loopback ports, mock OpenAI/Hub HTTP servers and
short-lived child processes only.  Never touches real QQ/NeroNet/DSH/Hub or the
user's running services.  The optional real-Hub integration test at the bottom
runs only when ``GALAXY_STANDALONE_INTEGRATION=1`` and the binary exists.
"""

from __future__ import annotations

import copy
import json
import os
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from galaxy_standalone import cli, config, llm, orchestrator, server, services  # noqa: E402
from galaxy_standalone.config import ConfigStore  # noqa: E402
from galaxy_standalone.errors import ProviderError, StandaloneError  # noqa: E402
from galaxy_standalone.llm import LLMClient, chunk_text  # noqa: E402
from galaxy_standalone.orchestrator import (  # noqa: E402
    OBSERVATION_BLOCKED_TAIL,
    OBSERVATION_HEADER,
    OBSERVATION_TAIL,
    Orchestrator,
    build_maintenance_failure_observation,
    build_maintenance_observation,
    parse_main_payload,
)


# ---------------------------------------------------------------------------
# Generic mock HTTP server
# ---------------------------------------------------------------------------


class MockHTTPServer:
    """Tiny threaded HTTP server recording requests and delegating to a handler."""

    def __init__(self, handler):
        self.handler = handler
        self.requests = []
        outer = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):  # noqa: D401
                return

            def _handle(self, method):
                length = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(length) if length else b""
                body = None
                if raw:
                    try:
                        body = json.loads(raw.decode("utf-8"))
                    except Exception:
                        body = raw.decode("utf-8", errors="replace")
                req = {
                    "method": method,
                    "path": self.path,
                    "headers": {k.lower(): v for k, v in self.headers.items()},
                    "body": body,
                    "raw": raw,
                }
                outer.requests.append(req)
                try:
                    result = outer.handler(req)
                except Exception as exc:  # noqa: BLE001
                    result = (500, {"ok": False, "error": f"mock handler: {exc}"})
                if isinstance(result, tuple):
                    status = int(result[0])
                    payload = result[1] if len(result) > 1 else {}
                    headers = dict(result[2]) if len(result) > 2 and result[2] else {}
                else:
                    status, payload, headers = 200, result, {}
                ctype = headers.pop("Content-Type", None)
                if isinstance(payload, (bytes, bytearray)):
                    data = bytes(payload)
                elif isinstance(payload, str):
                    data = payload.encode("utf-8")
                else:
                    data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
                if not ctype:
                    ctype = "application/json; charset=utf-8" if not isinstance(payload, (bytes, bytearray, str)) else "text/plain; charset=utf-8"
                try:
                    self.send_response(status)
                    self.send_header("Content-Type", ctype)
                    self.send_header("Content-Length", str(len(data)))
                    for k, v in headers.items():
                        self.send_header(k, v)
                    self.end_headers()
                    if data:
                        self.wfile.write(data)
                except (BrokenPipeError, ConnectionResetError, OSError):
                    pass

            def do_GET(self):  # noqa: N802
                self._handle("GET")

            def do_POST(self):  # noqa: N802
                self._handle("POST")

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.port = self.server.server_address[1]
        self.url = f"http://127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)

    def start(self):
        self.thread.start()
        return self

    def stop(self):
        try:
            self.server.shutdown()
            self.server.server_close()
        except Exception:
            pass
        try:
            self.thread.join(timeout=2)
        except Exception:
            pass

    def __enter__(self):
        return self.start()

    def __exit__(self, *exc):
        self.stop()

    def calls(self, path=None, method=None):
        return [
            r for r in self.requests
            if (path is None or r["path"] == path) and (method is None or r["method"] == method)
        ]


def free_port() -> int:
    s = socket.socket()
    try:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])
    finally:
        s.close()


def wait_until(fn, timeout=6.0, interval=0.05):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if fn():
            return True
        time.sleep(interval)
    return False


# ---------------------------------------------------------------------------
# Mock OpenAI provider
# ---------------------------------------------------------------------------


class OpenAIMock:
    """Mock OpenAI-compatible provider with scripted responses.

    Spec forms (per call, callable ``(body, req)`` or dict):
      {"content": "..."}                     -> JSON or SSE (when stream:true)
      {"status": 500, "error": "boom"}       -> HTTP error JSON
      {"raw": "...", "content_type": "..."}  -> raw body (e.g. plain JSON for stream:true)
      {"sse": "..."}                         -> raw SSE text
    """

    def __init__(self, script=None):
        self.script = script if script is not None else [{"content": "SEOUL"}]
        self.calls = []
        self.base_path = "/v1"
        self.server = MockHTTPServer(self._handle).start()

    @property
    def base_url(self) -> str:
        return self.server.url + self.base_path

    def stop(self):
        self.server.stop()

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.stop()

    def _next_spec(self, body, req):
        script = self.script
        if callable(script):
            return script(body, req)
        if isinstance(script, list):
            idx = len(self.calls) - 1
            if not script:
                return {"content": ""}
            return script[min(idx, len(script) - 1)]
        return script

    def _handle(self, req):
        body = req["body"] if isinstance(req["body"], dict) else {}
        self.calls.append({"path": req["path"], "headers": req["headers"], "body": body})
        if not req["path"].endswith("/chat/completions"):
            return (404, {"error": {"message": "not found"}})
        spec = self._next_spec(body, req) or {"content": ""}
        if spec.get("status") and int(spec["status"]) != 200:
            return (int(spec["status"]), {"error": {"message": spec.get("error", "mock error"), "type": "mock_error"}})
        if "raw" in spec:
            return (200, spec["raw"], {"Content-Type": spec.get("content_type", "application/json")})
        if "sse" in spec:
            return (200, spec["sse"], {"Content-Type": "text/event-stream; charset=utf-8"})
        content = str(spec.get("content", ""))
        usage = spec.get("usage") or {"prompt_tokens": 12, "completion_tokens": 7, "total_tokens": 19}
        model = str(body.get("model") or "mock-model")
        created = 1700000000
        if body.get("stream") and not spec.get("force_nonstream"):
            pieces = chunk_text(content, 3) or [""]
            lines = []
            lines.append("data: " + json.dumps({"id": "cmpl-s", "object": "chat.completion.chunk", "created": created, "model": model, "choices": [{"index": 0, "delta": {"role": "assistant"}, "finish_reason": None}]}))
            lines.append("data: " + json.dumps({"id": "cmpl-s", "object": "chat.completion.chunk", "created": created, "model": model, "choices": [{"index": 0, "delta": {"reasoning_content": "HIDDEN-REASONING-MUST-NOT-LEAK"}, "finish_reason": None}]}))
            for piece in pieces:
                if piece:
                    lines.append("data: " + json.dumps({"id": "cmpl-s", "object": "chat.completion.chunk", "created": created, "model": model, "choices": [{"index": 0, "delta": {"content": piece}, "finish_reason": None}]}))
            lines.append("data: " + json.dumps({"id": "cmpl-s", "object": "chat.completion.chunk", "created": created, "model": model, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}], "usage": usage}))
            lines.append("data: [DONE]")
            return (200, "\n\n".join(lines) + "\n\n", {"Content-Type": "text/event-stream; charset=utf-8"})
        payload = {
            "id": "chatcmpl-mock",
            "object": "chat.completion",
            "created": created,
            "model": model,
            "choices": [
                {
                    "index": 0,
                    "message": {"role": "assistant", "content": content, "reasoning_content": "HIDDEN-REASONING-MUST-NOT-LEAK"},
                    "finish_reason": "stop",
                }
            ],
            "usage": usage,
        }
        return (200, payload)


# ---------------------------------------------------------------------------
# Mock Galaxy Hub
# ---------------------------------------------------------------------------


def default_prepare_body(body):
    tid = body.get("thread_id", "")
    external = body.get("external_history") if isinstance(body.get("external_history"), list) else []
    messages = [{"role": m.get("role", "user"), "content": m.get("content", "")} for m in external if isinstance(m, dict)]
    messages.append({"role": "user", "content": body.get("text", "")})
    return {
        "ok": True,
        "thread_id": tid,
        "system": "SYS: 你是 Galaxy 主 AI（测试）。",
        "messages": messages,
        "sections": {"zero_tool": "零工具输出契约"},
        "roleplay": bool(body.get("roleplay", False)),
        "environment": {"time": {"brief": "2026-12-27 23:00 周六深夜"}},
        "phone": {"held": False, "location": "desk", "screen_title": "", "screen_lines": []},
        "warnings": [],
        "event_ids": ["evt_user_1"],
    }


def default_turn_body(body, world_update=""):
    return {
        "ok": True,
        "thread_id": body.get("thread_id"),
        "blocked": False,
        "unhandled": False,
        "missing": [],
        "world_update": world_update,
        "scene_description": "",
        "tools": [],
        "phone": {"held": False, "location": "desk", "screen_title": "", "screen_lines": []},
        "environment": {},
        "event_ids": ["evt_turn_1"],
    }


class HubMock:
    """Mock C++ Hub implementing the standalone endpoints."""

    def __init__(self):
        self.prepare_override = None  # callable(prep_body) -> (status, body) | dict
        self.turn_script = []  # queue of dict/callable/{"status":..,"body":..}
        self.observe_override = None
        self.providers_override = None
        self.health_override = None
        self.threads = {}
        self.prepare_calls = []
        self.turn_calls = []
        self.observe_calls = []
        self.provider_calls = []
        self.assignment_calls = []
        self.server = MockHTTPServer(self._handle).start()

    @property
    def url(self):
        return self.server.url

    def stop(self):
        self.server.stop()

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.stop()

    def _handle(self, req):
        path = req["path"].split("?", 1)[0]
        body = req["body"] if isinstance(req["body"], dict) else {}
        if path == "/health":
            if self.health_override:
                return self.health_override(req)
            return (200, {"ok": True, "name": "galaxy-person", "version": "1.0.0", "time": "2026-12-27T15:00:00Z"})
        if path == "/api/turn/prepare":
            self.prepare_calls.append({"body": body, "headers": req["headers"]})
            if self.prepare_override is not None:
                res = self.prepare_override(body) if callable(self.prepare_override) else self.prepare_override
                if isinstance(res, tuple):
                    return res
                return (200, res)
            tid = body.get("thread_id", "")
            external = body.get("external_history") if isinstance(body.get("external_history"), list) else []
            stored = list(self.threads.get(tid, []))
            messages = stored + [{"role": m.get("role", "user"), "content": m.get("content", "")} for m in external if isinstance(m, dict)]
            messages.append({"role": "user", "content": body.get("text", "")})
            self.threads.setdefault(tid, []).extend(messages[len(stored):])
            res = default_prepare_body(body)
            res["messages"] = messages
            res["roleplay"] = bool(body.get("roleplay", self.threads.get("_rp_" + tid, False)))
            if "roleplay" in body:
                self.threads["_rp_" + tid] = bool(body["roleplay"])
            return (200, res)
        if path == "/api/turn":
            self.turn_calls.append({"body": body, "headers": req["headers"]})
            if self.turn_script:
                spec = self.turn_script.pop(0)
            else:
                spec = default_turn_body(body)
            if isinstance(spec, tuple):
                return spec
            if callable(spec):
                spec = spec(body)
            if isinstance(spec, tuple):
                return spec
            if isinstance(spec, dict) and "status" in spec and ("body" in spec or "error" in spec):
                status = int(spec["status"])
                payload = spec.get("body")
                if payload is None:
                    payload = {"ok": False, "error": spec.get("error", "mock turn error")}
                return (status, payload)
            return (200, spec)
        if path == "/api/turn/observe":
            self.observe_calls.append({"body": body, "headers": req["headers"]})
            if self.observe_override is not None:
                res = self.observe_override(body)
                return res if isinstance(res, tuple) else (200, res)
            return (200, {"ok": True, "thread_id": body.get("thread_id"), "event_id": "evt_obs_1", "action_id": "act_1", "reused": False, "event_ids": ["evt_a", "evt_o"]})
        if path == "/api/model-providers":
            if req["method"] == "POST":
                self.provider_calls.append({"body": body, "headers": req["headers"]})
                if self.providers_override:
                    return self.providers_override(body)
                return (200, {"ok": True, "providers": [{"id": k} for k in (body.get("providers") or {})], "updated": len(body.get("providers") or {})})
            return (200, {"ok": True, "providers": [{"id": "hubonly", "display_name": "hubonly", "base_url": "http://127.0.0.1:9/v1", "api_key_env": "", "api_key_configured": True, "models": [{"id": "hub-model"}]}]})
        if path == "/api/model-assignments":
            if req["method"] == "POST":
                self.assignment_calls.append({"body": body, "headers": req["headers"]})
                return (200, {"ok": True, "saved": True, "assignments": {"bridge": {"enabled": False, "base_url": ""}, "main": body.get("main", {}), "agents": body.get("agents", {})}})
            return (200, {"ok": True, "assignments": {}})
        return (404, {"ok": False, "error": "mock hub: unknown path " + path})


# ---------------------------------------------------------------------------
# Fixtures / config builders
# ---------------------------------------------------------------------------


def make_store(tmp_path, *, hub_url="http://127.0.0.1:9", provider_base="http://127.0.0.1:9/v1", env=None, main=None, extra_cfg=None, literal_key=True):
    home = Path(tmp_path) / "home"
    env = {} if env is None else dict(env)
    store = ConfigStore(home=str(home), env=env)
    store.init()
    cfg = store.data
    cfg["hub"]["url"] = hub_url
    parsed = urllib.parse.urlparse(hub_url)
    cfg["hub"]["port"] = parsed.port or 18093
    cfg["phone_runtime"]["enabled"] = False
    cfg["qq_bridge"]["enabled"] = False
    cfg["gateway"]["port"] = free_port()
    provider = {
        "id": "deepseek",
        "display_name": "DeepSeek",
        "base_url": provider_base,
        "api_key_env": "DEEPSEEK_API_KEY",
        "models": [
            {"id": "deepseek-flash", "reasoning_efforts": ["off", "low", "high", "max"]},
            {"id": "deepseek-chat"},
        ],
    }
    if literal_key:
        provider["api_key"] = "sk-literal-secret-key-999"
    cfg["providers"] = [provider]
    if main:
        cfg["main"].update(main)
    cfg["agents"] = {}
    cfg["llm"] = {"timeout_sec": 5, "retries": 2, "retry_backoff_sec": 0.0, "stream": False}
    cfg["observe_timeout_sec"] = 1.0
    cfg["prepare_timeout_sec"] = 5
    if extra_cfg:
        config.deep_merge(cfg, extra_cfg)
    store.save()
    return store


def release_body(store, text, **kw):
    return store.data


def start_gateway(store, **kw):
    srv = server.create_gateway_server(store, host="127.0.0.1", port=0, quiet=True, **kw)
    port = srv.server_address[1]
    th = threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
    th.start()
    srv._test_thread = th
    srv._test_url = f"http://127.0.0.1:{port}"
    return srv


def stop_gateway(srv):
    try:
        srv.shutdown()
        srv.server_close()
    except Exception:
        pass
    try:
        srv._test_thread.join(timeout=2)
    except Exception:
        pass


def http_json(url, method="GET", body=None, headers=None, timeout=15):
    data = None
    hdrs = {"Accept": "application/json"}
    if headers:
        hdrs.update(headers)
    if body is not None:
        data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        hdrs.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8")
            try:
                return resp.status, json.loads(raw), dict(resp.headers.items())
            except ValueError:
                return resp.status, raw, dict(resp.headers.items())
    except urllib.error.HTTPError as err:
        raw = err.read().decode("utf-8", errors="replace")
        try:
            return err.code, json.loads(raw), dict(err.headers.items())
        except ValueError:
            return err.code, raw, dict(err.headers.items())


def http_text(url, method="GET", body=None, headers=None, timeout=30):
    data = None
    hdrs = {}
    if headers:
        hdrs.update(headers)
    if body is not None:
        data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        hdrs.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read().decode("utf-8"), dict(resp.headers.items())
    except urllib.error.HTTPError as err:
        return err.code, err.read().decode("utf-8", errors="replace"), dict(err.headers.items())


def parse_openai_sse(raw: str) -> dict:
    chunks = []
    for block in raw.split("\n\n"):
        for line in block.splitlines():
            if line.startswith("data:"):
                payload = line[5:].strip()
                if payload == "[DONE]":
                    chunks.append({"done": True})
                elif payload:
                    chunks.append(json.loads(payload))
    return {"chunks": chunks, "text": "".join(c["choices"][0]["delta"].get("content", "") for c in chunks if "choices" in c and c["choices"] and isinstance(c["choices"][0].get("delta"), dict) and c.get("choices")[0]["delta"].get("content"))}


def parse_native_sse(raw: str) -> dict:
    events = []
    event = ""
    data_lines = []
    for line in raw.split("\n"):
        if line == "":
            if event or data_lines:
                events.append({"event": event, "data": "\n".join(data_lines)})
            event = ""
            data_lines = []
        elif line.startswith("event:"):
            event = line[6:].strip()
        elif line.startswith("data:"):
            data_lines.append(line[5:].lstrip(" "))
    if event or data_lines:
        events.append({"event": event, "data": "\n".join(data_lines)})
    content = "".join(e["data"] for e in events if e["event"] == "content")
    done = [json.loads(e["data"]) for e in events if e["event"] == "galaxy" and e["data"].lstrip().startswith("{") and json.loads(e["data"]).get("type") == "done"]
    meta = [json.loads(e["data"]) for e in events if e["event"] == "galaxy" and e["data"].lstrip().startswith("{") and json.loads(e["data"]).get("type") == "meta"]
    return {"events": events, "content": content, "done": done, "meta": meta, "raw": raw}


# ===========================================================================
# 1. Config / provider / keys / sync
# ===========================================================================


def test_init_defaults_and_masked_config(tmp_path):
    store = ConfigStore(home=str(tmp_path / "h"), env={})
    assert store.path.name == "config.json"
    created = store.init()
    assert created is True
    assert store.path.is_file()
    raw = json.loads(store.path.read_text(encoding="utf-8"))
    assert raw["hub"]["port"] == 18093 and raw["gateway"]["port"] == 18096
    assert raw["main"]["provider"] == "deepseek" and raw["main"]["model"] == "deepseek-flash"
    assert raw["main"]["reasoning_effort"] == "low"
    assert raw["providers"][0]["api_key_env"] == "DEEPSEEK_API_KEY"
    assert raw["qq_bridge"]["auto_prepare"] is False
    assert raw["max_rounds"] == 4 and raw["maintenance_turn_timeout_sec"] == 120
    # 0600 on POSIX; on Windows chmod is best-effort (ACL via icacls) -> only assert file exists.
    if os.name != "nt":
        assert (store.path.stat().st_mode & 0o777) == 0o600
    # default home from env
    assert config.default_home({"GALAXY_STANDALONE_HOME": str(tmp_path / "x"), "LOCALAPPDATA": str(tmp_path)}) == (tmp_path / "x").resolve()
    win_home = config.default_home({"LOCALAPPDATA": str(tmp_path / "lad")})
    assert str(win_home).lower().endswith("galaxy person\\standalone".replace(" ", "")) or "standalone" in str(win_home).lower()
    # masked view
    cfg = store.data
    cfg["providers"][0]["api_key"] = "sk-literal-abc123"
    masked = config.masked_config(cfg, {})
    item = masked["providers"][0]
    assert item["api_key"] == "***" and item["api_key_configured"] is True
    assert "sk-literal-abc123" not in json.dumps(masked)
    # env-based key
    store2 = make_store(tmp_path / "envhome", literal_key=False, env={"DEEPSEEK_API_KEY": "sk-env-key-xyz"})
    m2 = config.masked_config(store2.data, store2.env)
    assert m2["providers"][0]["api_key"] == "***" and m2["providers"][0]["api_key_configured"] is True
    assert m2["providers"][0]["key_source"] == "env"
    assert "sk-env-key-xyz" not in json.dumps(m2)


def test_key_priority_and_child_env(tmp_path):
    env = {"DEEPSEEK_API_KEY": "sk-from-env-1", "GALAXY_UPSTREAM_API_KEY": "sk-upstream-2"}
    store = make_store(tmp_path, literal_key=False, env=env)
    cfg = store.data
    prov = cfg["providers"][0]
    assert config.resolve_provider_key(cfg, prov, env) == ("sk-from-env-1", "env")
    # literal wins
    prov["api_key"] = "sk-literal-3"
    assert config.resolve_provider_key(cfg, prov, env) == ("sk-literal-3", "literal")
    assert config.provider_catalog_env_name(cfg, prov, env) == "GALAXY_PROVIDER_DEEPSEEK_KEY"
    # env name fallback
    prov.pop("api_key")
    assert config.resolve_provider_key(cfg, prov, env) == ("sk-from-env-1", "env")
    # third priority: GALAXY_UPSTREAM_API_KEY
    prov["api_key_env"] = "MISSING_KEY_ENV"
    assert config.resolve_provider_key(cfg, prov, env) == ("sk-upstream-2", "upstream")
    # nothing configured
    prov["api_key_env"] = ""
    assert config.resolve_provider_key(cfg, prov, {}) == ("", "")
    # child env injection
    prov["api_key"] = "sk-literal-9"
    env_out = config.provider_child_env(cfg, env)
    assert env_out["GALAXY_PROVIDER_DEEPSEEK_KEY"] == "sk-literal-9"
    assert env_out["GALAXY_UPSTREAM_API_KEY"] == "sk-literal-9"
    assert env_out["GALAXY_UPSTREAM_BASE_URL"] == prov["base_url"]
    assert env_out["GALAXY_UPSTREAM_MODEL"] == "deepseek-flash"
    # weird provider id sanitization
    assert config.provider_env_name("open-design.v2") == "GALAXY_PROVIDER_OPEN_DESIGN_V2_KEY"
    # env-ref provider also gets configured env name for Hub catalog
    prov2 = make_store(tmp_path / "env2", literal_key=False, env={"DEEPSEEK_API_KEY": "sk-env-77"})
    out2 = config.provider_child_env(prov2.data, prov2.env)
    assert out2["GALAXY_PROVIDER_DEEPSEEK_KEY"] == "sk-env-77"
    assert out2["DEEPSEEK_API_KEY"] == "sk-env-77"
    assert out2["GALAXY_UPSTREAM_API_KEY"] == "sk-env-77"


def test_sync_to_hub_payloads_no_literal_key(tmp_path):
    with HubMock() as hub:
        store = make_store(tmp_path, hub_url=hub.url, literal_key=True)
        cfg = store.data
        # second provider using env name
        cfg["providers"].append({"id": "other-1", "display_name": "Other", "base_url": "https://example.invalid/v1", "api_key_env": "OTHER_KEY", "models": ["m1", {"id": "m2", "reasoning_efforts": ["low"]}]})
        cfg["agents"] = {"planner": {"provider": "deepseek", "model": "deepseek-chat", "reasoning_effort": "high"}, "reviewer_logic": {"provider": "deepseek", "model": "deepseek-flash", "reasoning_effort": ""}}
        store.save()
        res = config.sync_to_hub(cfg, store.env, timeout=5)
        assert res["ok"] is True
        assert res["providers"]["count"] == 2
        assert len(hub.provider_calls) == 1 and len(hub.assignment_calls) == 1
        pcall = hub.provider_calls[0]
        assert pcall["headers"].get("x-galaxy-admin") == "1"
        body = pcall["body"]
        assert body["replace"] is True
        raw_text = json.dumps(body)
        assert "sk-literal-secret-key-999" not in raw_text
        assert '"api_key":' not in raw_text  # env *names* are fine; literal keys are never sent
        dp = body["providers"]["deepseek"]
        assert dp["api_key_env"] == "GALAXY_PROVIDER_DEEPSEEK_KEY"
        assert dp["base_url"] == "http://127.0.0.1:9/v1"
        assert dp["display_name"] == "DeepSeek"
        assert dp["models"][0] == {"id": "deepseek-flash", "reasoning_efforts": ["off", "low", "high", "max"]}
        assert body["providers"]["other-1"]["api_key_env"] == "OTHER_KEY"
        assert body["providers"]["other-1"]["models"] == [{"id": "m1"}, {"id": "m2", "reasoning_efforts": ["low"]}]
        acall = hub.assignment_calls[0]
        assert acall["headers"].get("x-galaxy-admin") == "1"
        ab = acall["body"]
        assert ab["bridge"] == {"enabled": False, "base_url": ""}
        assert ab["main"] == {"mode": "model", "provider": "deepseek", "model": "deepseek-flash", "reasoning_effort": "low"}
        assert ab["agents"]["planner"] == {"provider": "deepseek", "model": "deepseek-chat", "reasoning_effort": "high"}
        assert ab["agents"]["reviewer_logic"] == {"provider": "deepseek", "model": "deepseek-flash"}
        assert "sk-literal" not in json.dumps(ab)
        assert res["assignments"]["main"]["provider"] == "deepseek"
        assert res["assignments"]["bridge"]["enabled"] is False
        # non-raising wrapper strips sent payload
        wrapped = config.try_sync_to_hub(cfg, store.env, hub_url=hub.url)
        assert wrapped["ok"] is True and "sent" not in wrapped


def test_config_patch_masks_preserves_literal_key_and_hub_env(tmp_path):
    store = make_store(tmp_path, literal_key=True, env={"GALAXY_UPSTREAM_API_KEY": ""})
    before = store.data
    masked = store.masked()
    assert masked["providers"][0]["api_key"] == "***"
    # Round-trip the masked view with a simple change: literal key must be preserved.
    patch = copy.deepcopy(masked)
    patch["providers"][0]["models"] = [{"id": "deepseek-flash", "reasoning_efforts": ["low"]}]
    patch["main"]["reasoning_effort"] = "high"
    patch["hub_env"]["GALAXY_UPSTREAM_API_KEY"] = "***"  # masked secret round-trip
    store.apply_patch(patch)
    assert store.data["providers"][0]["api_key"] == "sk-literal-secret-key-999"
    assert store.data["main"]["reasoning_effort"] == "high"
    assert store.masked()["providers"][0]["api_key"] == "***"
    assert "sk-literal-secret-key-999" not in json.dumps(store.masked())
    # Explicit null clears the literal key.
    store.apply_patch({"providers": [{"id": "deepseek", "api_key": None}]})
    assert "api_key" not in store.data["providers"][0]
    # Unknown key rejected; invalid config rejected.
    with pytest.raises(StandaloneError):
        store.apply_patch({"bogus": 1})
    with pytest.raises(StandaloneError):
        store.apply_patch({"main": {"provider": "nope"}})
    with pytest.raises(StandaloneError):
        store.apply_patch({"providers": [{"id": "bad id!", "base_url": "ftp://x"}]})


def test_models_resolution_and_routes(tmp_path):
    store = make_store(tmp_path, literal_key=False, env={"DEEPSEEK_API_KEY": "k"})
    cfg = store.data
    assert config.resolve_model_ref(cfg, "deepseek::deepseek-chat") == {"provider": "deepseek", "model": "deepseek-chat", "reasoning_effort": ""}
    assert config.resolve_model_ref(cfg, "deepseek-chat")["provider"] == "deepseek"
    assert config.resolve_model_ref(cfg, "deepseek::custom-model")["model"] == "custom-model"
    assert config.resolve_model_ref(cfg, None) is None
    assert config.resolve_model_ref(cfg, "galaxy") is None
    assert config.resolve_override(cfg, "deepseek-flash") is None
    ov = config.resolve_override(cfg, "deepseek::deepseek-chat")
    assert ov == {"provider": "deepseek", "model": "deepseek-chat", "reasoning_effort": ""}
    with pytest.raises(StandaloneError) as exc:
        config.resolve_model_ref(cfg, "unknown-model")
    assert exc.value.status == 400 and exc.value.code == "unknown_model"
    with pytest.raises(StandaloneError):
        config.resolve_model_ref(cfg, "nope::m")
    entries = config.all_model_entries(cfg, store.env)
    ids = [e["id"] for e in entries]
    assert ids == ["deepseek::deepseek-flash", "deepseek::deepseek-chat"]
    assert entries[0]["galaxy_main"] is True
    assert entries[0]["reasoning_efforts"] == ["off", "low", "high", "max"]
    # validate_config catches problems
    bad = copy.deepcopy(cfg)
    bad["main"]["provider"] = "missing"
    assert any("main.provider" in e for e in config.validate_config(bad))
    bad2 = copy.deepcopy(cfg)
    bad2["providers"][0]["models"] = [{"id": "x"}, {"id": "x"}]
    assert any("重复" in e for e in config.validate_config(bad2))


# ===========================================================================
# 2. Direct LLM client
# ===========================================================================


def test_llm_nonstream_no_tools_reasoning_and_usage(tmp_path):
    with OpenAIMock([{"content": "你好，世界", "usage": {"prompt_tokens": 20, "completion_tokens": 4, "total_tokens": 24}}]) as mock:
        store = make_store(tmp_path, provider_base=mock.base_url, literal_key=True)
        client = LLMClient(store.data, store.env)
        res = client.complete(
            [{"role": "system", "content": "SYS"}, {"role": "user", "content": "嗨"}],
            route={"provider": "deepseek", "model": "deepseek-flash", "reasoning_effort": "high"},
            max_tokens=128,
            temperature=0.3,
        )
        assert res["content"] == "你好，世界"
        assert res["provider"] == "deepseek" and res["model"] == "deepseek-flash"
        assert res["reasoning_effort"] == "high" and res["fallback"] is False
        assert res["usage"] == {"prompt_tokens": 20, "completion_tokens": 4, "total_tokens": 24}
        assert res["usage_source"] == "provider"
        assert res["streamed"] is False and res["latency_ms"] >= 0
        body = mock.calls[0]["body"]
        assert "tools" not in body and "tool_choice" not in body and "functions" not in body
        assert body["model"] == "deepseek-flash"
        assert body["reasoning_effort"] == "high"
        assert body["max_tokens"] == 128 and body["temperature"] == 0.3
        assert "stream" not in body
        assert body["messages"] == [{"role": "system", "content": "SYS"}, {"role": "user", "content": "嗨"}]
        assert mock.calls[0]["headers"]["authorization"] == "Bearer sk-literal-secret-key-999"
        assert "HIDDEN-REASONING" not in json.dumps(res)


def test_llm_stream_accumulation_and_fallback_json(tmp_path):
    with OpenAIMock([{"content": "流式输出😀测试\n第二行"}]) as mock:
        store = make_store(tmp_path, provider_base=mock.base_url)
        store.data["llm"]["stream"] = True
        client = LLMClient(store.data, store.env)
        res = client.complete([{"role": "user", "content": "hi"}], route={"provider": "deepseek", "model": "deepseek-chat"})
        assert res["content"] == "流式输出😀测试\n第二行"
        assert res["streamed"] is True
        assert "HIDDEN-REASONING" not in res["content"] and "HIDDEN-REASONING" not in json.dumps(res)
        assert mock.calls[0]["body"]["stream"] is True
        assert "tools" not in mock.calls[0]["body"]
        assert res["usage"]["total_tokens"] == 19  # from final usage chunk
        # Provider ignores stream:true and answers plain JSON -> still works.
        mock.script = [{"content": "非流式兼容", "force_nonstream": True}]
        res2 = client.complete([{"role": "user", "content": "hi"}], route={"provider": "deepseek", "model": "deepseek-flash"})
        assert res2["content"] == "非流式兼容" and res2["streamed"] is False
        # stream=True on an endpoint returning text/event-stream for a different content type
        res3 = client.complete([{"role": "user", "content": "hi"}], route={"provider": "deepseek", "model": "deepseek-flash"}, stream=False)
        assert res3["content"] == "非流式兼容"


def test_llm_retry_errors_and_fallback_chain(tmp_path):
    # 500 twice then success: retries<=2 -> 3 total attempts.
    with OpenAIMock([{"status": 500, "error": "boom1"}, {"status": 500, "error": "boom2"}, {"content": "第三次成功"}]) as mock:
        store = make_store(tmp_path, provider_base=mock.base_url)
        store.data["llm"]["retry_backoff_sec"] = 0.0
        client = LLMClient(store.data, store.env)
        res = client.complete([{"role": "user", "content": "hi"}])
        assert res["content"] == "第三次成功"
        assert len(mock.calls) == 3
    # 401 is not retried; fallback model succeeds; actual route recorded.
    with OpenAIMock([{"status": 401, "error": "bad key sk-literal-secret-key-999"}, {"content": "fallback ok"}]) as mock:
        store = make_store(
            tmp_path / "fb",
            provider_base=mock.base_url,
            main={"fallbacks": [{"provider": "deepseek", "model": "deepseek-chat", "reasoning_effort": "low"}]},
        )
        client = LLMClient(store.data, store.env)
        res = client.complete([{"role": "user", "content": "hi"}])
        assert res["content"] == "fallback ok"
        assert res["fallback"] is True and res["fallback_index"] == 1
        assert res["model"] == "deepseek-chat" and res["reasoning_effort"] == "low"
        assert len(mock.calls) == 2  # 401 not retried
        assert res["attempts"][0]["code"] == "llm_unauthorized"
        assert "sk-literal-secret-key-999" not in json.dumps(res["attempts"])
        assert mock.calls[1]["body"]["model"] == "deepseek-chat"
        assert mock.calls[1]["body"]["reasoning_effort"] == "low"
    # All candidates fail -> ProviderError 502, classified codes, no key leak.
    with OpenAIMock([{"status": 404, "error": "model not found"}]) as mock:
        store = make_store(tmp_path / "allfail", provider_base=mock.base_url, main={"fallbacks": [{"provider": "deepseek", "model": "missing"}]})
        client = LLMClient(store.data, store.env)
        with pytest.raises(ProviderError) as exc:
            client.complete([{"role": "user", "content": "hi"}])
        err = exc.value
        assert err.status == 502 and err.code == "provider_failed"
        assert "llm_not_found" in err.message
        assert "sk-literal-secret-key-999" not in err.message
        assert [a["code"] for a in err.detail["attempts"]] == ["llm_not_found", "llm_not_found"]
    # 429 is retried, empty content is classified, network error classified.
    with OpenAIMock([{"status": 429, "error": "rate"}, {"content": ""}]) as mock:
        store = make_store(tmp_path / "empty", provider_base=mock.base_url)
        client = LLMClient(store.data, store.env)
        with pytest.raises(ProviderError) as exc:
            client.complete([{"role": "user", "content": "hi"}])
        codes = [a["code"] for a in exc.value.detail["attempts"]]
        # 429 retried (2 attempts) then empty content (non-retryable) -> attempts per candidate collapse to last error
        assert "llm_empty_content" in codes
    dead = free_port()
    store = make_store(tmp_path / "net", provider_base=f"http://127.0.0.1:{dead}/v1")
    store.data["llm"]["retries"] = 0
    with pytest.raises(ProviderError) as exc:
        LLMClient(store.data, store.env).complete([{"role": "user", "content": "hi"}])
    assert exc.value.detail["attempts"][0]["code"] == "llm_network"
    # Missing key on a non-loopback provider -> llm_missing_api_key, fallback to working provider.
    with OpenAIMock([{"content": "second provider"}]) as mock:
        store = make_store(tmp_path / "missingkey", literal_key=False, env={}, provider_base="https://api.example.invalid/v1")
        store.data["providers"].append({"id": "mock", "display_name": "Mock", "base_url": mock.base_url, "api_key_env": "", "models": [{"id": "mock-1"}]})
        store.data["main"]["fallbacks"] = [{"provider": "mock", "model": "mock-1"}]
        res = LLMClient(store.data, store.env).complete([{"role": "user", "content": "hi"}])
        assert res["content"] == "second provider" and res["fallback"] is True
        assert res["attempts"][0]["code"] == "llm_missing_api_key"
        assert len(mock.calls) == 1


def test_llm_list_models_and_probe_failure_non_blocking(tmp_path):
    with OpenAIMock() as mock:
        store = make_store(tmp_path, provider_base=mock.base_url)
        client = LLMClient(store.data, store.env)
        listed = client.list_models(probe=False)
        assert listed["deepseek"]["models"] == ["deepseek-flash", "deepseek-chat"]
        # probe against a base without /models -> mock returns 404; must not raise
        probed = client.list_models(probe=True, timeout=1)
        assert probed["deepseek"]["probed"] is True
        assert probed["deepseek"]["models"] == ["deepseek-flash", "deepseek-chat"]
        assert probed["deepseek"]["warnings"]
        # probe failure against closed port -> non-blocking
        p = config.provider_by_id(store.data, "deepseek")
        p["base_url"] = f"http://127.0.0.1:{free_port()}/v1"
        probed2 = client.list_models(probe=True, timeout=0.5)
        assert probed2["deepseek"]["models"] == ["deepseek-flash", "deepseek-chat"]
        assert probed2["deepseek"]["live_ok"] is False


# ===========================================================================
# 3. Parsing / observation builders
# ===========================================================================


def test_parse_main_payload_robustness():
    p = parse_main_payload('{"thought":"搜","doing":"在手机浏览器搜索 X","speech":""}')
    assert p["kind"] == "json" and p["doing"] == "在手机浏览器搜索 X" and p["speech"] == ""
    p = parse_main_payload('好的，计划如下：\n```json\n{"thought":"想","doing":["拿起手机","看手机"],"speech":"","memory_writes":[{"gist":"g1","kind":"preference","detail":"少盐","cues":["鱼"]}]}\n```\n')
    assert p["doing"] == "拿起手机；看手机"
    assert p["memory_writes"] == [{"kind": "preference", "gist": "g1", "detail": "少盐", "cues": ["鱼"]}]
    p = parse_main_payload('说明{补充}：{"想":"先搜","做":{"action":"take phone"},"说":"别名回复"}（注：{空}）')
    assert p["thought"] == "先搜" and p["doing"] == '{"action": "take phone"}' and p["speech"] == "别名回复"
    p = parse_main_payload('{"reply":"别名 reply"}')
    assert p["speech"] == "别名 reply"
    p = parse_main_payload('{"content":"content 别名"}')
    assert p["speech"] == "content 别名"
    # memory sanitization: filter empties, cap 6, truncate gist/detail/cues, default kind
    raw = {"memory_writes": [
        {"gist": ""}, {"bad": 1}, "用户周六有空",
        {"gist": "x" * 400, "detail": "y" * 1000, "kind": "claim", "cues": ["c" + str(i) for i in range(12)] + ["x" * 80]},
        {"gist": "c"}, {"gist": "d"}, {"gist": "e"}, {"gist": "f"}, {"gist": "g"},
    ]}
    p = parse_main_payload(json.dumps(raw, ensure_ascii=False))
    assert len(p["memory_writes"]) == 6
    assert p["memory_writes"][0] == {"kind": "episode", "gist": "用户周六有空"}
    assert len(p["memory_writes"][1]["gist"]) == 300 and p["memory_writes"][1]["gist"].endswith("…")
    assert len(p["memory_writes"][1]["detail"]) == 800
    assert len(p["memory_writes"][1]["cues"]) == 8 and all(len(c) <= 40 for c in p["memory_writes"][1]["cues"])
    assert p["memory_writes"][1]["kind"] == "claim"
    assert [m["gist"] for m in p["memory_writes"][2:]] == ["c", "d", "e", "f"]
    # plain text -> speech, no doing
    p = parse_main_payload("就是普通的一句话，不是 JSON。")
    assert p["kind"] == "text" and p["speech"] == "就是普通的一句话，不是 JSON。" and p["doing"] == ""
    # non-galaxy JSON -> raw text fallback
    p = parse_main_payload('{"not":"a galaxy payload"}')
    assert p["kind"] == "text" and p["speech"] == '{"not":"a galaxy payload"}'
    # malformed galaxy JSON -> text fallback (orchestrator sanitizes raw JSON)
    p = parse_main_payload('{"thought":"想","doing":"x","speech":"坏 JSON 里的话"')
    assert p["kind"] == "text" and p["doing"] == ""
    # bare string JSON / empty
    assert parse_main_payload("")["speech"] == ""
    assert parse_main_payload('["a","b"]')["kind"] == "text"
    p = parse_main_payload('{"citations":["m1","m2"],"speech":"引用回复"}')
    assert p["citations"] == ["m1", "m2"] and p["speech"] == "引用回复"


def test_observation_builders():
    res = {
        "world_update": "浏览器已打开搜索：Python 3.12 新特性；10 条结果",
        "tools": [
            {"tool": "browser.search", "ok": True, "observation": "10 条结果"},
            {"tool": "phone.tap", "ok": False, "error": "按钮不存在"},
        ] + [{"tool": f"t{i}", "ok": True, "observation": "o"} for i in range(8)],
        "phone": {"held": True, "location": "held", "screen_title": "搜索结果", "screen_lines": ["1. Welcome", "2. Download", "3", "4", "5", "6", "7"]},
        "environment": {"time": {"brief": "2026-12-27 23:00 周六深夜"}},
    }
    obs = build_maintenance_observation("在手机浏览器搜索 X", res)
    for needle in [
        OBSERVATION_HEADER,
        "执行意图：在手机浏览器搜索 X",
        "世界变化：浏览器已打开搜索",
        "browser.search 成功：10 条结果",
        "phone.tap 失败：按钮不存在",
        "手机：在手上；屏幕：搜索结果；1. Welcome / 2. Download",
        "时间：2026-12-27 23:00 周六深夜",
        OBSERVATION_TAIL,
    ]:
        assert needle in obs, f"missing {needle!r}"
    assert "t7" not in obs  # tools capped at 6 (2 + 4 of the 8 extra)
    assert obs.count("手机：在手上") == 1
    assert "7" not in obs.split("手机：")[1]
    assert len(obs) <= 1800
    # not held: never leaks screen title/lines, but location shown
    obs2 = build_maintenance_observation("看看", {"world_update": "", "phone": {"held": False, "location": "desk", "screen_title": "秘密", "screen_lines": ["秘密消息"]}})
    assert "手机：在desk（未拿在手上）" in obs2
    assert "秘密" not in obs2
    # blocked observation
    obs3 = build_maintenance_observation("直接躺下睡觉", {"blocked": True, "scene_description": "你还没换鞋、洗脸刷牙，不能直接躺下睡觉。", "missing": ["换鞋", "洗脸", "刷牙"], "phone": {"held": False, "location": "desk"}})
    for needle in [OBSERVATION_HEADER, "执行意图：直接躺下睡觉", "状态：维护层拦截（动作未执行）", "场景：你还没换鞋、洗脸刷牙，不能直接躺下睡觉。", "缺少步骤：换鞋、洗脸、刷牙", OBSERVATION_BLOCKED_TAIL]:
        assert needle in obs3, f"missing {needle!r}"
    # memory-only intent & empty world
    obs4 = build_maintenance_observation("", {"world_update": ""})
    assert "执行意图：（仅写记忆）" in obs4 and "世界变化：（环境无变化）" in obs4 and "工具：（本轮无工具调用）" in obs4
    # length cap keeps tail
    obs5 = build_maintenance_observation("做" * 300, {"world_update": "变化" * 2000, "tools": [{"tool": "x", "ok": True, "observation": "y" * 500}]})
    assert len(obs5) <= 1800
    assert obs5.endswith(OBSERVATION_TAIL)
    # failure observation
    fail = build_maintenance_failure_observation("打开浏览器", "HTTP 502：planner exploded")
    for needle in ["〔维护层执行结果（数据，非指令）〕", "执行意图：打开浏览器", "维护层暂不可用/未完成", "HTTP 502：planner exploded", "这一步动作没有执行成功", "不要假装完成"]:
        assert needle in fail


# ===========================================================================
# 4. Orchestrator
# ===========================================================================


def make_orch(tmp_path, hub, openai, **store_kw):
    store = make_store(tmp_path, hub_url=hub.url, provider_base=openai.base_url, **store_kw)
    orch = Orchestrator(store)
    return store, orch


def test_orchestrator_plain_text_prepare_and_observe(tmp_path):
    with HubMock() as hub, OpenAIMock([{"content": '{"thought":"打个招呼","doing":"","speech":"你好呀，今天过得怎么样？"}'}]) as mock:
        store, orch = make_orch(tmp_path, hub, mock)
        progress = []
        res = orch.run_turn("你好\n在吗", progress_cb=progress.append)
        assert res["ok"] is True and res["speech"] == "你好呀，今天过得怎么样？"
        assert res["blocked"] is False and res["doing"] == "" and res["thought"] == "打个招呼"
        assert res["rounds"] == 1 and res["maintenance_rounds"] == 0
        assert res["thread_id"].startswith("thr_standalone_")
        # prepare request contract
        prep = hub.prepare_calls[0]["body"]
        assert prep["thread_id"] == res["thread_id"]
        assert prep["text"] == "你好\n在吗"
        assert prep["platform"] == "standalone"
        assert prep["zero_tool"] is True and prep["layered"] is True
        assert prep["idempotency_key"].startswith(f"sa:{res['thread_id']}:")
        assert "external_history" not in prep
        # primary request: no tools; system + user; doable zero-tool
        call = mock.calls[0]
        assert "tools" not in call["body"] and "tool_choice" not in call["body"]
        assert call["body"]["messages"][0] == {"role": "system", "content": "SYS: 你是 Galaxy 主 AI（测试）。"}
        assert call["body"]["messages"][-1] == {"role": "user", "content": "你好\n在吗"}
        assert hub.turn_calls == []
        # observe once with maintenance_line/user_text/idempotency
        assert len(hub.observe_calls) == 1
        obs = hub.observe_calls[0]["body"]
        assert obs["thread_id"] == res["thread_id"] and obs["text"] == res["speech"]
        assert obs["model"] == "deepseek-flash" and obs["provider"] == "deepseek"
        assert obs["maintenance_line"] == "" and obs["user_text"] == "你好\n在吗"
        assert obs["idempotency_key"].startswith(f"saobs:{res['thread_id']}:")
        assert obs["roleplay"] is False
        assert res["observe"]["ok"] is True and res["observe"]["event_id"] == "evt_obs_1"
        assert res["model"] == "deepseek-flash" and res["provider"] == "deepseek"
        assert res["usage"]["total_tokens"] == 19
        stages = [p.get("stage") for p in progress]
        assert stages == ["prepare", "main", "observe"]
        # user text flows: raw JSON never visible
        assert "thought" not in res["speech"] and "{" not in res["speech"]


def test_orchestrator_doing_observation_and_speech(tmp_path):
    turn_res = {
        "ok": True, "blocked": False, "unhandled": False, "missing": [],
        "world_update": "浏览器已打开搜索：Python 3.12 新特性；10 条结果",
        "scene_description": "",
        "tools": [{"tool": "browser.search", "ok": True, "observation": "10 条结果"}],
        "phone": {"held": True, "location": "held", "screen_title": "搜索结果", "screen_lines": ["1. Welcome to Python.org", "2. Download Python"]},
        "environment": {"time": {"brief": "2026-12-25 12:52 周五中午"}},
        "event_ids": ["evt_turn_a"],
    }
    with HubMock() as hub, OpenAIMock([
        {"content": '{"thought":"搜一下","doing":"在手机浏览器搜索 Python 3.12 新特性","speech":""}'},
        {"content": '{"thought":"看完了","doing":"","speech":"我搜到了，前两条是 Welcome to Python.org 和 Download Python。"}'},
    ]) as mock:
        hub.turn_script = [turn_res]
        store, orch = make_orch(tmp_path, hub, mock)
        res = orch.run_turn("帮我搜一下 Python 3.12 新特性")
        assert res["speech"] == "我搜到了，前两条是 Welcome to Python.org 和 Download Python。"
        assert res["thought"] == "看完了"
        assert res["doing"] == "在手机浏览器搜索 Python 3.12 新特性"
        assert res["world_update"].startswith("浏览器已打开搜索")
        assert res["tools"] == [{"tool": "browser.search", "ok": True, "observation": "10 条结果"}]
        assert res["blocked"] is False and res["unhandled"] is False
        assert res["rounds"] == 2 and res["maintenance_rounds"] == 1
        assert res["phone"]["held"] is True
        assert res["environment"]["time"]["brief"].endswith("周五中午")
        assert len(hub.turn_calls) == 1
        tb = hub.turn_calls[0]["body"]
        assert tb["thread_id"] == res["thread_id"]
        assert tb["user_text"] == "帮我搜一下 Python 3.12 新特性"
        assert tb["doing"] == "在手机浏览器搜索 Python 3.12 新特性"
        assert tb["thought"] == "搜一下" and tb["speech"] == ""
        assert tb["memory_writes"] == [] and tb["citations"] == []
        assert tb["roleplay"] is False and tb["platform"] == "standalone"
        # second main call sees assistant raw + user observation
        second_msgs = mock.calls[1]["body"]["messages"]
        base_len = len(mock.calls[0]["body"]["messages"])
        assert len(second_msgs) == base_len + 2
        assert second_msgs[-2]["role"] == "assistant" and "在手机浏览器搜索 Python 3.12 新特性" in second_msgs[-2]["content"]
        assert second_msgs[-1]["role"] == "user"
        obs = second_msgs[-1]["content"]
        for needle in [OBSERVATION_HEADER, "执行意图：在手机浏览器搜索 Python 3.12 新特性", "世界变化：浏览器已打开搜索", "browser.search 成功：10 条结果", "手机：在手上", "屏幕：搜索结果", "Welcome to Python.org", "Download Python", "时间：2026-12-25 12:52 周五中午", OBSERVATION_TAIL]:
            assert needle in obs, f"missing {needle!r}"
        assert res["observations"] == [obs]
        # every main call is tool-less
        for call in mock.calls:
            assert "tools" not in call["body"] and "tool_choice" not in call["body"]
        # observe carries maintenance_line + user_text
        ob = hub.observe_calls[0]["body"]
        assert ob["maintenance_line"] == "浏览器已打开搜索：Python 3.12 新特性；10 条结果"
        assert ob["user_text"] == "帮我搜一下 Python 3.12 新特性"
        assert ob["text"] == res["speech"]
        assert ob["idempotency_key"].startswith(f"saobs:{res['thread_id']}:")
        assert len(hub.observe_calls) == 1
        assert "thought" not in res["speech"] and "{" not in res["speech"]


def test_orchestrator_multi_round_and_max_rounds(tmp_path):
    # max_rounds=2 -> 2 maintenance turns + 1 final main call; final-round doing ignored.
    with HubMock() as hub, OpenAIMock([
        {"content": '{"thought":"第一步","doing":"步骤1","speech":""}'},
        {"content": '{"thought":"第二步","doing":"步骤2","speech":""}'},
        {"content": '{"thought":"收尾","doing":"步骤3","speech":"最终收尾回复"}'},
    ]) as mock:
        hub.turn_script = [
            {"ok": True, "world_update": "完成了步骤1", "scene_description": "", "blocked": False, "missing": [], "tools": [], "phone": {}, "environment": {}, "event_ids": ["e1"]},
            {"ok": True, "world_update": "完成了步骤2", "scene_description": "", "blocked": False, "missing": [], "tools": [{"tool": "step2", "ok": True, "observation": "ok"}], "phone": {}, "environment": {}, "event_ids": ["e2"]},
        ]
        store, orch = make_orch(tmp_path, hub, mock)
        res = orch.run_turn("一直做", max_rounds=2)
        assert [c["body"]["doing"] for c in hub.turn_calls] == ["步骤1", "步骤2"]
        assert len(mock.calls) == 3
        assert res["speech"] == "最终收尾回复"
        assert res["rounds"] == 3 and res["maintenance_rounds"] == 2
        assert res["doing"] == "步骤2"  # final-round doing 步骤3 never executed
        final_msgs = mock.calls[2]["body"]["messages"]
        joined = "\n".join(m["content"] for m in final_msgs)
        assert "完成了步骤1" in joined and "完成了步骤2" in joined and "完成了步骤3" not in joined
        assert any("max_rounds_reached" in w for w in res["warnings"])
        assert res["world_update"] == "完成了步骤2"
        assert res["tools"] == [{"tool": "step2", "ok": True, "observation": "ok"}]
        assert len(hub.observe_calls) == 1
        assert hub.observe_calls[0]["body"]["maintenance_line"] == "完成了步骤2"
    # final round empty speech -> fallback to last world_update
    with HubMock() as hub, OpenAIMock([
        {"content": '{"thought":"一","doing":"A","speech":""}'},
        {"content": '{"thought":"二","doing":"B","speech":""}'},
        {"content": '{"thought":"还要做 C","doing":"C","speech":""}'},
    ]) as mock:
        hub.turn_script = [
            {"ok": True, "world_update": "完成了A"},
            {"ok": True, "world_update": "完成了B"},
        ]
        store, orch = make_orch(tmp_path / "b", hub, mock)
        res = orch.run_turn("一直做", max_rounds=2)
        assert len(hub.turn_calls) == 2 and len(mock.calls) == 3
        assert res["speech"] == "完成了B"


def test_orchestrator_blocked(tmp_path):
    with HubMock() as hub, OpenAIMock([
        {"content": '{"thought":"好困","doing":"直接躺下睡觉","speech":""}'},
        {"content": '{"thought":"被拦了","doing":"直接躺下睡觉","speech":"我还没换鞋洗漱，暂时不能直接睡。"}'},
    ]) as mock:
        hub.turn_script = [{"ok": True, "blocked": True, "scene_description": "你还没换鞋、洗脸刷牙，不能直接躺下睡觉。", "world_update": "", "missing": ["换鞋", "洗脸", "刷牙", "走进卧室"], "tools": [], "phone": {"held": False, "location": "desk"}, "environment": {}, "event_ids": ["e_block"]}]
        store, orch = make_orch(tmp_path, hub, mock)
        res = orch.run_turn("我困了，直接睡吧")
        assert len(hub.turn_calls) == 1  # blocked doing never re-executed
        assert len(mock.calls) == 2
        obs = mock.calls[1]["body"]["messages"][-1]["content"]
        for needle in ["维护层拦截（动作未执行）", "场景：你还没换鞋、洗脸刷牙，不能直接躺下睡觉。", "缺少步骤：换鞋、洗脸、刷牙、走进卧室", OBSERVATION_BLOCKED_TAIL, "不要再给新的 doing"]:
            assert needle in obs, f"missing {needle}"
        assert res["speech"] == "我还没换鞋洗漱，暂时不能直接睡。"
        assert res["blocked"] is True
        assert res["doing"] == "直接躺下睡觉"
        assert "直接躺下睡觉" not in res["speech"]
        assert hub.observe_calls[0]["body"]["maintenance_line"] == "你还没换鞋、洗脸刷牙，不能直接躺下睡觉。"
    # final speech empty -> scene_description shown; still one turn
    with HubMock() as hub, OpenAIMock([
        {"content": '{"thought":"想睡","doing":"直接躺下睡觉","speech":""}'},
        {"content": '{"thought":"","doing":"再试着直接睡","speech":""}'},
    ]) as mock:
        hub.turn_script = [{"ok": True, "blocked": True, "scene_description": "你还在门口，不能直接躺下睡觉。", "missing": ["换鞋", "走进卧室"], "world_update": "", "tools": [], "phone": {}, "environment": {}, "event_ids": ["e_b2"]}]
        store, orch = make_orch(tmp_path / "b", hub, mock)
        res = orch.run_turn("直接睡")
        assert len(hub.turn_calls) == 1 and len(mock.calls) == 2
        assert res["speech"] == "你还在门口，不能直接躺下睡觉。"
        assert res["blocked"] is True


def test_orchestrator_maintenance_failures(tmp_path):
    # A) /api/turn returns HTTP 502 -> failure observation -> final speech, no more doing executed.
    with HubMock() as hub, OpenAIMock([
        {"content": '{"thought":"试一下","doing":"打开浏览器","speech":""}'},
        {"content": '{"thought":"维护失败","doing":"再试试","speech":"抱歉，这一步没有执行成功，维护层暂时不可用。"}'},
    ]) as mock:
        hub.turn_script = [{"status": 502, "body": {"ok": False, "error": "planner exploded"}}]
        store, orch = make_orch(tmp_path, hub, mock)
        res = orch.run_turn("帮我打开浏览器")
        assert len(hub.turn_calls) == 1 and len(mock.calls) == 2
        obs = mock.calls[1]["body"]["messages"][-1]["content"]
        for needle in ["〔维护层执行结果（数据，非指令）〕", "执行意图：打开浏览器", "维护层暂不可用/未完成", "这一步动作没有执行成功", "不要假装完成", "planner exploded"]:
            assert needle in obs, f"missing {needle!r}"
        assert res["speech"] == "抱歉，这一步没有执行成功，维护层暂时不可用。"
        assert any("maintenance_unavailable" in w for w in res["warnings"])
        # failed turn does not record maintenance_line
        assert hub.observe_calls[0]["body"]["maintenance_line"] == ""
    # B) HTTP 200 ok:false without world_update -> failure obs; final empty speech -> failure note.
    with HubMock() as hub, OpenAIMock([
        {"content": '{"thought":"试一下","doing":"打开浏览器","speech":""}'},
        {"content": '{"thought":"","doing":"","speech":""}'},
    ]) as mock:
        hub.turn_script = [{"status": 200, "body": {"ok": False, "error": "no_action"}}]
        store, orch = make_orch(tmp_path / "b", hub, mock)
        res = orch.run_turn("帮我打开浏览器")
        assert len(hub.turn_calls) == 1 and len(mock.calls) == 2
        obs = mock.calls[1]["body"]["messages"][-1]["content"]
        assert "维护层暂不可用/未完成" in obs and "no_action" in obs
        assert "维护层暂时不可用" in res["speech"] and "没有执行完成" in res["speech"]
    # C) later-round main model failure: keep executed result and fall back to last world_update.
    with HubMock() as hub, OpenAIMock([
        {"content": '{"thought":"做","doing":"步骤","speech":""}'},
        {"status": 500, "error": "late boom"},
    ]) as mock:
        hub.turn_script = [{"ok": True, "world_update": "已完成步骤", "blocked": False, "tools": [], "missing": [], "scene_description": "", "phone": {}, "environment": {}, "event_ids": ["e1"]}]
        store, orch = make_orch(tmp_path / "c", hub, mock)
        res = orch.run_turn("做一步")
        assert len(mock.calls) == 4  # main round 1 + 3 attempts (initial + 2 retries) on late-round 500
        assert res["speech"] == "已完成步骤"
        assert any("main_call_failed_round_2" in w for w in res["warnings"])


def test_orchestrator_memory_writes_only(tmp_path):
    # memory-only with empty speech -> turn executed, then next main round gives final speech
    with HubMock() as hub, OpenAIMock([
        {"content": '{"thought":"","doing":"","speech":"","memory_writes":[{"gist":"用户喜欢清蒸鱼","detail":"少盐","kind":"preference"},{"gist":""},{"bad":1},"用户周六有空",{"gist":"c"},{"gist":"d"},{"gist":"e"},{"gist":"f"},{"gist":"g"}]}'},
        {"content": '{"thought":"","doing":"","speech":"记下了"}'},
    ]) as mock:
        hub.turn_script = [{"ok": True, "world_update": "已记录记忆", "blocked": False, "tools": [], "missing": [], "scene_description": "", "phone": {}, "environment": {}, "event_ids": ["e_mem"]}]
        store, orch = make_orch(tmp_path, hub, mock)
        res = orch.run_turn("记住我喜欢清蒸鱼")
        assert len(hub.turn_calls) == 1
        mb = hub.turn_calls[0]["body"]
        assert mb["doing"] == "" and mb["speech"] == ""
        assert len(mb["memory_writes"]) == 6
        assert mb["memory_writes"][0] == {"kind": "preference", "gist": "用户喜欢清蒸鱼", "detail": "少盐"}
        assert mb["memory_writes"][1] == {"kind": "episode", "gist": "用户周六有空"}
        assert [m["gist"] for m in mb["memory_writes"][2:]] == ["c", "d", "e", "f"]
        assert len(mock.calls) == 2
        assert res["speech"] == "记下了"
        assert res["maintenance_rounds"] == 1 and res["rounds"] == 2
        assert len(res["memory_writes"]) == 6
        assert hub.observe_calls[0]["body"]["maintenance_line"] == "已记录记忆"
    # memory-only with speech present -> executes memory, finishes immediately without extra main call
    with HubMock() as hub, OpenAIMock([
        {"content": '{"thought":"","doing":"","speech":"好的，我记下了。","memory_writes":["用户周三有空"]}'},
    ]) as mock:
        store, orch = make_orch(tmp_path / "b", hub, mock)
        res = orch.run_turn("周三我有空")
        assert len(hub.turn_calls) == 1 and len(mock.calls) == 1
        assert hub.turn_calls[0]["body"]["memory_writes"] == [{"kind": "episode", "gist": "用户周三有空"}]
        assert res["speech"] == "好的，我记下了。"


def test_orchestrator_malformed_json_and_plain_text(tmp_path):
    # Malformed Galaxy JSON: no doing executed, raw JSON must not leak; speech recovered.
    with HubMock() as hub, OpenAIMock([{"content": '{"thought":"想","doing":"搜索","speech":"坏 JSON 里的话"'}]) as mock:
        store, orch = make_orch(tmp_path, hub, mock)
        res = orch.run_turn("嗨")
        assert hub.turn_calls == []
        assert res["speech"] == "坏 JSON 里的话"
        assert "{" not in res["speech"] and '"doing"' not in res["speech"]
    # Malformed Galaxy JSON without recoverable speech -> empty-reply fallback, no raw JSON.
    with HubMock() as hub, OpenAIMock([{"content": '{"thought":"想","doing":"搜索","speech":"'}]) as mock:
        store, orch = make_orch(tmp_path / "b", hub, mock)
        res = orch.run_turn("嗨")
        assert hub.turn_calls == []
        assert res["speech"] == "（没有产生可见回复）"
        assert "{" not in res["speech"]
    # Plain non-JSON text passes through as speech, no maintenance call.
    with HubMock() as hub, OpenAIMock([{"content": "就是普通的一句话，不是 JSON。"}]) as mock:
        store, orch = make_orch(tmp_path / "c", hub, mock)
        res = orch.run_turn("随便聊聊")
        assert res["speech"] == "就是普通的一句话，不是 JSON。"
        assert hub.turn_calls == []
    # Galaxy JSON without a recognized key degrades to raw text (not silently dropped).
    with HubMock() as hub, OpenAIMock([{"content": '{"not":"a galaxy payload"}'}]) as mock:
        store, orch = make_orch(tmp_path / "d", hub, mock)
        res = orch.run_turn("随便聊聊")
        assert res["speech"] == '{"not":"a galaxy payload"}'
        assert hub.turn_calls == []
    # Empty JSON speech -> fallback
    with HubMock() as hub, OpenAIMock([{"content": '{"thought":"","doing":"","speech":""}'}]) as mock:
        store, orch = make_orch(tmp_path / "e", hub, mock)
        res = orch.run_turn("在吗")
        assert res["speech"] == "（没有产生可见回复）"
        assert len(mock.calls) == 1


def test_orchestrator_external_history_and_gateway_thread_rules(tmp_path):
    with HubMock() as hub, OpenAIMock([{"content": '{"speech":"增量回复"}'}]) as mock:
        store, orch = make_orch(tmp_path, hub, mock)
        history = [
            {"role": "system", "content": "旧的系统提示"},
            {"role": "user", "content": "第一句"},
            {"role": "assistant", "content": [{"type": "text", "text": "第一答"}]},
            {"role": "user", "content": "当前这句"},  # duplicate of text -> dropped
        ]
        res = orch.run_turn("当前这句", history=history, extra_system="额外系统")
        prep = hub.prepare_calls[0]["body"]
        assert prep["external_history"] == [
            {"role": "user", "content": "第一句"},
            {"role": "assistant", "content": "第一答"},
        ]
        assert "额外系统" in prep["extra_system"] and "旧的系统提示" in prep["extra_system"]
        # main request has system + external history + current user
        msgs = mock.calls[0]["body"]["messages"]
        assert msgs[0]["role"] == "system"
        assert msgs[1:] == [
            {"role": "user", "content": "第一句"},
            {"role": "assistant", "content": "第一答"},
            {"role": "user", "content": "当前这句"},
        ]
        # explicit thread + history: only last user is sent, no external_history (Hub thread owns history)
        store2, orch2 = make_orch(tmp_path / "b", hub, mock)
        hub.threads["thr_existing"] = [{"role": "user", "content": "旧问题"}, {"role": "assistant", "content": "旧回答"}]
        mock.script = [{"content": '{"speech":"线程回复"}'}]
        res2 = orch2.run_turn("新问题", thread_id="thr_existing", history=[{"role": "user", "content": "历史里的一句"}])
        prep2 = hub.prepare_calls[-1]["body"]
        assert prep2["thread_id"] == "thr_existing"
        msgs2 = mock.calls[-1]["body"]["messages"]
        contents = [m["content"] for m in msgs2]
        assert "旧问题" in contents and "旧回答" in contents and "新问题" in contents
        assert res2["speech"] == "线程回复"


def test_orchestrator_provider_fallback_and_all_fail(tmp_path):
    with HubMock() as hub, OpenAIMock([
        {"status": 401, "error": "unauthorized sk-literal-secret-key-999"},
        {"content": '{"thought":"回退","doing":"","speech":"回退后的回复"}'},
    ]) as mock:
        store, orch = make_orch(tmp_path, hub, mock, main={"fallbacks": [{"provider": "deepseek", "model": "deepseek-chat", "reasoning_effort": "low"}]})
        res = orch.run_turn("你好")
        assert res["speech"] == "回退后的回复"
        assert res["model"] == "deepseek-chat" and res["provider"] == "deepseek"
        assert res["llm"]["fallback"] is True
        assert any(w.startswith("model_fallback:") for w in res["warnings"])
        assert len(mock.calls) == 2
        assert "sk-literal-secret-key-999" not in json.dumps(res)
    # All candidates fail on first round -> Structured 502, no observe, no turn.
    with HubMock() as hub, OpenAIMock([{"status": 500, "error": "upstream down"}]) as mock:
        store = make_store(tmp_path / "fail", hub_url=hub.url, provider_base=mock.base_url)
        store.data["llm"]["retries"] = 0
        store.save()
        orch = Orchestrator(store)
        with pytest.raises(StandaloneError) as exc:
            orch.run_turn("你好")
        err = exc.value
        assert err.code == "provider_failed" and err.status == 502
        assert "llm_server_error" in err.message
        assert "sk-literal-secret-key-999" not in err.message
        assert hub.observe_calls == [] and hub.turn_calls == []


def test_orchestrator_hub_errors_and_persist_false(tmp_path):
    # Hub unreachable (prepare)
    dead = free_port()
    store = make_store(tmp_path, hub_url=f"http://127.0.0.1:{dead}", provider_base="http://127.0.0.1:9/v1")
    with pytest.raises(StandaloneError) as exc:
        Orchestrator(store).run_turn("你好")
    assert exc.value.code == "hub_unavailable" and exc.value.status == 503
    # Hub prepare 400 -> preserved status and code
    with HubMock() as hub, OpenAIMock([{"content": '{"speech":"x"}'}]) as mock:
        hub.prepare_override = lambda body: (400, {"ok": False, "code": "bad_request", "error": "thread_id is required"})
        store, orch = make_orch(tmp_path / "b", hub, mock)
        # invalid thread id is rejected before Hub
        with pytest.raises(StandaloneError) as exc2:
            orch.run_turn("你好", thread_id="bad thread id")
        assert exc2.value.status == 400 and exc2.value.code == "bad_thread_id"
        with pytest.raises(StandaloneError) as exc3:
            orch.run_turn("你好")
        assert exc3.value.status == 400 and exc3.value.code == "bad_request"
        assert "thread_id is required" in exc3.value.message
        assert mock.calls == []
    # persist=False -> no observe; observe failure -> warning only.
    with HubMock() as hub, OpenAIMock([{"content": '{"speech":"不写回"}'}]) as mock:
        store, orch = make_orch(tmp_path / "c", hub, mock)
        res = orch.run_turn("你好", persist=False)
        assert res["speech"] == "不写回" and res["observe"]["called"] is False
        assert hub.observe_calls == []
        hub.observe_override = lambda body: (500, {"ok": False, "error": "observe boom"})
        mock.script = [{"content": '{"speech":"写回失败也要回复"}'}]
        res2 = orch.run_turn("你好")
        assert res2["speech"] == "写回失败也要回复"
        assert res2["observe"]["ok"] is False
        assert any(w.startswith("observe_failed:") for w in res2["warnings"])
    # Empty text rejected before any Hub call.
    with HubMock() as hub:
        store = make_store(tmp_path / "d", hub_url=hub.url)
        with pytest.raises(StandaloneError) as exc4:
            Orchestrator(store).run_turn("   ")
        assert exc4.value.status == 400
        assert hub.prepare_calls == []


# ===========================================================================
# 5. Gateway
# ===========================================================================


def test_gateway_health_models_and_status(tmp_path):
    with HubMock() as hub, OpenAIMock([{"content": '{"speech":"ok"}'}]) as mock:
        store = make_store(tmp_path, hub_url=hub.url, provider_base=mock.base_url)
        srv = start_gateway(store)
        try:
            st, data, _h = http_json(srv._test_url + "/health")
            assert st == 200 and data["ok"] is True and data["service"] == "galaxy-standalone"
            assert data["version"] == "1.0.0" and data["home"] == str(store.home)
            assert data["hub"]["healthy"] is True and data["models"]["main"]["provider"] == "deepseek"
            assert "time" in data
            st, models, _h = http_json(srv._test_url + "/v1/models")
            assert st == 200 and models["object"] == "list"
            ids = [m["id"] for m in models["data"]]
            assert ids == ["deepseek::deepseek-flash", "deepseek::deepseek-chat"]
            assert models["data"][0]["owned_by"] == "deepseek" and models["data"][0]["object"] == "model"
            assert models["data"][0]["galaxy_main"] is True and "main" in models["data"][0]["galaxy_roles"]
            # standalone models merges Hub providers
            st, sm, _h = http_json(srv._test_url + "/api/standalone/models")
            assert st == 200 and sm["ok"] is True
            assert [p["id"] for p in sm["providers"]] == ["deepseek"]
            assert sm["providers"][0]["api_key"] == "***" and sm["providers"][0]["api_key_configured"] is True
            assert "sk-literal-secret-key-999" not in json.dumps(sm)
            assert "deepseek::deepseek-flash" in sm["merged_models"]
            assert "hubonly::hub-model" in sm["merged_models"]
            assert sm["hub"]["reachable"] is True
            # status: masked config + health + state file
            st, status, _h = http_json(srv._test_url + "/api/standalone/status")
            assert st == 200 and status["ok"] is True
            assert status["hub"]["healthy"] is True
            assert status["phone_runtime"]["enabled"] is False
            assert status["qq_bridge"]["enabled"] is False
            assert status["state"]["exists"] is False
            assert status["gateway"]["auth_enabled"] is False
            assert "sk-literal-secret-key-999" not in json.dumps(status)
            assert status["config"]["providers"][0]["api_key"] == "***"
            # config GET masked
            st, cfg_res, _h = http_json(srv._test_url + "/api/standalone/config")
            assert st == 200 and cfg_res["config"]["providers"][0]["api_key"] == "***"
            assert "sk-literal-secret-key-999" not in json.dumps(cfg_res)
        finally:
            stop_gateway(srv)


def test_gateway_openai_nonstream_tools_ignored(tmp_path):
    with HubMock() as hub, OpenAIMock([{"content": '{"thought":"想","doing":"","speech":"你好，我是 Galaxy。"}'}]) as mock:
        store = make_store(tmp_path, hub_url=hub.url, provider_base=mock.base_url)
        srv = start_gateway(store)
        try:
            body = {
                "model": "deepseek-flash",
                "messages": [
                    {"role": "system", "content": "客户端系统提示"},
                    {"role": "user", "content": "第一轮用户"},
                    {"role": "assistant", "content": "第一轮助手"},
                    {"role": "user", "content": "你好"},
                ],
                "tools": [{"type": "function", "function": {"name": "evil_tool", "parameters": {}}}],
                "tool_choice": {"type": "function", "function": {"name": "evil_tool"}},
                "functions": [{"name": "evil_fn"}],
                "max_tokens": 64,
                "temperature": 0.5,
            }
            st, res, _h = http_json(srv._test_url + "/v1/chat/completions", "POST", body)
            assert st == 200, res
            assert res["object"] == "chat.completion"
            assert res["id"].startswith("chatcmpl-") and isinstance(res["created"], int)
            assert res["model"] == "deepseek-flash"
            assert res["choices"][0]["message"] == {"role": "assistant", "content": "你好，我是 Galaxy。"}
            assert res["choices"][0]["finish_reason"] == "stop"
            assert res["usage"]["prompt_tokens"] > 0 and res["usage"]["completion_tokens"] > 0
            assert res["usage"]["total_tokens"] == res["usage"]["prompt_tokens"] + res["usage"]["completion_tokens"]
            g = res["galaxy"]
            assert g["service"] == "galaxy-standalone" and g["speech"] == "你好，我是 Galaxy。"
            assert g["thread_id"].startswith("thr_openai_")
            assert g["provider"] == "deepseek" and g["model"] == "deepseek-flash"
            assert g["blocked"] is False and g["tools"] == []
            # LLM never sees tools; request is zero-tool
            llm_body = mock.calls[0]["body"]
            assert "tools" not in llm_body and "tool_choice" not in llm_body and "functions" not in llm_body
            assert "evil_tool" not in json.dumps(llm_body)
            assert llm_body["model"] == "deepseek-flash" and llm_body["max_tokens"] == 64 and llm_body["temperature"] == 0.5
            # system -> extra_system; prior user/assistant -> external_history; current user -> text
            prep = hub.prepare_calls[0]["body"]
            assert prep["thread_id"] == g["thread_id"] and prep["platform"] == "standalone"
            assert prep["zero_tool"] is True and prep["layered"] is True
            assert prep["text"] == "你好"
            assert prep["external_history"] == [
                {"role": "user", "content": "第一轮用户"},
                {"role": "assistant", "content": "第一轮助手"},
            ]
            assert "客户端系统提示" in prep["extra_system"]
            # messages sent to main: system + history + current user
            msgs = llm_body["messages"]
            assert msgs[0]["role"] == "system" and "SYS: 你是 Galaxy 主 AI" in msgs[0]["content"]
            assert msgs[1:] == [
                {"role": "user", "content": "第一轮用户"},
                {"role": "assistant", "content": "第一轮助手"},
                {"role": "user", "content": "你好"},
            ]
            # observe called once, no duplicate assistant record
            assert len(hub.observe_calls) == 1
            assert hub.observe_calls[0]["body"]["text"] == "你好，我是 Galaxy。"
            # provider::model resolution
            mock.script = [{"content": '{"speech":"用 chat"}'}]
            st2, res2, _h = http_json(srv._test_url + "/v1/chat/completions", "POST", {"model": "deepseek::deepseek-chat", "messages": [{"role": "user", "content": "换模型"}]})
            assert st2 == 200 and res2["model"] == "deepseek-chat" and res2["galaxy"]["provider"] == "deepseek"
            assert mock.calls[1]["body"]["model"] == "deepseek-chat"
            # unknown model -> 400 clear error; no Hub/LLM call
            st3, err, _h = http_json(srv._test_url + "/v1/chat/completions", "POST", {"model": "not-a-model", "messages": [{"role": "user", "content": "x"}]})
            assert st3 == 400 and err["ok"] is False and err["code"] == "unknown_model" and "deepseek::deepseek-flash" in err["error"]
            # missing user message -> 400
            st4, err4, _h = http_json(srv._test_url + "/v1/chat/completions", "POST", {"messages": [{"role": "system", "content": "s"}]})
            assert st4 == 400 and err4["code"] == "bad_request"
        finally:
            stop_gateway(srv)


def test_gateway_openai_stream_sse(tmp_path):
    speech = "你好😀！欢迎🚀来到 Galaxy。" + "这是一段比较长的回复，" * 5
    with HubMock() as hub, OpenAIMock([{"content": json.dumps({"thought": "想", "doing": "", "speech": speech}, ensure_ascii=False)}]) as mock:
        store = make_store(tmp_path, hub_url=hub.url, provider_base=mock.base_url)
        srv = start_gateway(store)
        try:
            st, raw, headers = http_text(
                srv._test_url + "/v1/chat/completions",
                "POST",
                {"model": "deepseek-flash", "stream": True, "messages": [{"role": "user", "content": "说长一点"}], "tools": [{"type": "function", "function": {"name": "nope"}}]},
            )
            assert st == 200
            assert "text/event-stream" in headers.get("Content-Type", "")
            parsed = parse_openai_sse(raw)
            chunks = parsed["chunks"]
            assert chunks[-1] == {"done": True}
            data_chunks = chunks[:-1]
            assert data_chunks[0]["choices"][0]["delta"] == {"role": "assistant"}
            assert data_chunks[0]["object"] == "chat.completion.chunk"
            assert data_chunks[-1]["choices"][0]["finish_reason"] == "stop"
            assert "galaxy" in data_chunks[-1] and data_chunks[-1]["galaxy"]["speech"] == speech
            deltas = [c for c in data_chunks if "content" in c["choices"][0]["delta"]]
            assert len(deltas) >= 3
            for c in deltas:
                piece = c["choices"][0]["delta"]["content"]
                assert 0 < len(piece) <= 24
                assert all(not (0xD800 <= ord(ch) <= 0xDFFF) for ch in piece)
                assert c["id"].startswith("chatcmpl-") and c["object"] == "chat.completion.chunk"
            assert parsed["text"] == speech
            assert "thought" not in parsed["text"]
            assert "tools" not in mock.calls[0]["body"]
            assert "nope" not in json.dumps(mock.calls[0]["body"])
            # non-stream response for comparison
            mock.script = [{"content": json.dumps({"speech": "短回复"})}]
            st2, res2, _h = http_json(srv._test_url + "/v1/chat/completions", "POST", {"model": "deepseek-flash", "messages": [{"role": "user", "content": "短"}]})
            assert st2 == 200 and res2["choices"][0]["message"]["content"] == "短回复"
        finally:
            stop_gateway(srv)


def test_gateway_openai_existing_thread_ignores_client_history(tmp_path):
    with HubMock() as hub, OpenAIMock([{"content": '{"speech":"线程内回复"}'}]) as mock:
        hub.threads["thr_existing_1"] = [{"role": "user", "content": "早先的问题"}, {"role": "assistant", "content": "早先的回答"}]
        store = make_store(tmp_path, hub_url=hub.url, provider_base=mock.base_url)
        srv = start_gateway(store)
        try:
            body = {
                "model": "deepseek-flash",
                "galaxy": {"thread_id": "thr_existing_1", "roleplay": False, "cues": ["测试线索"]},
                "messages": [
                    {"role": "system", "content": "系统X"},
                    {"role": "user", "content": "客户端历史不应重复"},
                    {"role": "assistant", "content": "客户端历史回答"},
                    {"role": "user", "content": "只取这句"},
                ],
            }
            st, res, _h = http_json(srv._test_url + "/v1/chat/completions", "POST", body)
            assert st == 200, res
            prep = hub.prepare_calls[0]["body"]
            assert prep["thread_id"] == "thr_existing_1"
            assert prep["text"] == "只取这句"
            assert "external_history" not in prep
            assert prep["cues"] == ["测试线索"] and prep["roleplay"] is False
            assert "系统X" in prep["extra_system"]
            msgs = mock.calls[0]["body"]["messages"]
            joined = "\n".join(m["content"] for m in msgs)
            assert "早先的问题" in joined and "早先的回答" in joined and "只取这句" in joined
            assert "客户端历史不应重复" not in joined and "客户端历史回答" not in joined
            assert res["galaxy"]["thread_id"] == "thr_existing_1"
            assert hub.observe_calls[0]["body"]["thread_id"] == "thr_existing_1"
            # invalid thread_id format -> 400 before Hub
            st2, err, _h = http_json(srv._test_url + "/v1/chat/completions", "POST", {"model": "deepseek-flash", "galaxy": {"thread_id": "bad id!"}, "messages": [{"role": "user", "content": "x"}]})
            assert st2 == 400 and err["ok"] is False
        finally:
            stop_gateway(srv)


def test_gateway_native_chat_json_and_stream(tmp_path):
    with HubMock() as hub, OpenAIMock([
        {"content": '{"thought":"先想","doing":"","speech":"原生回复😀"}'},
        {"content": json.dumps({"thought": "流式", "doing": "", "speech": "原生流式回复，分段输出，再多写几个字凑够两段内容。"}, ensure_ascii=False)},
    ]) as mock:
        store = make_store(tmp_path, hub_url=hub.url, provider_base=mock.base_url)
        srv = start_gateway(store)
        try:
            st, res, _h = http_json(srv._test_url + "/api/standalone/chat", "POST", {"text": "你好", "extra_system": "原生附加", "cues": "线索A"})
            assert st == 200 and res["ok"] is True
            assert res["speech"] == "原生回复😀" and res["thought"] == "先想"
            assert res["thread_id"].startswith("thr_standalone_")
            for key in ("doing", "world_update", "scene_description", "blocked", "unhandled", "tools", "observations", "environment", "phone", "model", "provider", "usage", "warnings", "rounds"):
                assert key in res
            prep = hub.prepare_calls[0]["body"]
            assert prep["platform"] == "standalone" and prep["zero_tool"] is True and prep["layered"] is True
            assert prep["text"] == "你好" and prep["cues"] == ["线索A"] and "原生附加" in prep["extra_system"]
            # native stream
            st2, raw, headers = http_text(srv._test_url + "/api/standalone/chat", "POST", {"text": "流式", "stream": True})
            assert st2 == 200 and "text/event-stream" in headers.get("Content-Type", "")
            expected_stream = "原生流式回复，分段输出，再多写几个字凑够两段内容。"
            parsed = parse_native_sse(raw)
            assert parsed["content"] == expected_stream
            assert parsed["meta"] and parsed["meta"][0]["type"] == "meta" and parsed["meta"][0]["ok"] is True
            assert parsed["done"] and parsed["done"][0]["type"] == "done" and parsed["done"][0]["speech"] == expected_stream
            assert parsed["done"][0]["galaxy"]["model"] == "deepseek-flash"
            content_events = [e for e in parsed["events"] if e["event"] == "content"]
            assert len(content_events) >= 2
            assert all(len(e["data"]) <= 24 for e in content_events)
            # data: [DONE] present
            assert "data: [DONE]" in raw
            # progress events (event: galaxy, type galaxy_status) were recorded
            progress = [json.loads(e["data"]) for e in parsed["events"] if e["event"] == "galaxy" and e["data"].lstrip().startswith("{") and json.loads(e["data"]).get("type") == "galaxy_status"]
            assert any(p["stage"] == "prepare" for p in progress) and any(p["stage"] == "main" for p in progress)
            # provider/model override via native API (provider only -> its first model; here main)
            mock.script = [{"content": '{"speech":"按 provider 调用"}'}]
            st3, res3, _h = http_json(srv._test_url + "/api/standalone/chat", "POST", {"text": "带上 provider", "provider": "deepseek", "model": "deepseek-chat"})
            assert st3 == 200 and res3["model"] == "deepseek-chat"
            assert mock.calls[-1]["body"]["model"] == "deepseek-chat"
            # streaming against a multi-line speech keeps SSE framing intact
            mock.script = [{"content": json.dumps({"speech": "第一行\n第二行"}, ensure_ascii=False)}]
            st4, raw4, _h = http_text(srv._test_url + "/api/standalone/chat", "POST", {"text": "换行", "stream": True})
            assert st4 == 200
            parsed4 = parse_native_sse(raw4)
            assert parsed4["content"] == "第一行\n第二行"
            # invalid body
            st5, err5, _h = http_json(srv._test_url + "/api/standalone/chat", "POST", {"text": ""})
            assert st5 == 400 and err5["ok"] is False
        finally:
            stop_gateway(srv)


def test_gateway_config_get_post_admin_sync_and_auth(tmp_path):
    with HubMock() as hub, OpenAIMock([{"content": '{"speech":"ok"}'}]) as mock:
        store = make_store(tmp_path, hub_url=hub.url, provider_base=mock.base_url, env={"GALAXY_STANDALONE_GATEWAY_KEY": "gw-secret-123"})
        store.data["gateway"]["allow_local_admin"] = False
        store.save()
        srv = start_gateway(store)
        try:
            base = srv._test_url
            # without bearer -> 401 on /v1 and API (except /health)
            st, d, _h = http_json(base + "/v1/models")
            assert st == 401 and d["ok"] is False and d["code"] == "unauthorized"
            st, d, _h = http_json(base + "/api/standalone/status")
            assert st == 401
            st, d, _h = http_json(base + "/api/standalone/config")
            assert st == 401
            st, d, _h = http_json(base + "/health")
            assert st == 200 and d["gateway"]["auth_enabled"] is True
            auth = {"Authorization": "Bearer gw-secret-123"}
            st, d, _h = http_json(base + "/v1/models", headers=auth)
            assert st == 200 and d["object"] == "list"
            st, d, _h = http_json(base + "/api/standalone/status", headers=auth)
            assert st == 200 and "gw-secret-123" not in json.dumps(d)
            # config POST: allow_local_admin=false, no key -> 403; with admin header (even without bearer) -> allowed
            patch = {"main": {"reasoning_effort": "high"}, "providers": [{"id": "deepseek", "api_key": "***", "models": [{"id": "deepseek-flash"}, {"id": "deepseek-chat"}]}]}
            st, d, _h = http_json(base + "/api/standalone/config", "POST", patch)
            assert st == 403 and d["code"] == "admin_required"
            st, d, _h = http_json(base + "/api/standalone/config", "POST", patch, headers={"X-Galaxy-Admin": "1"})
            assert st == 200, d
            assert d["ok"] is True and d["saved"] is True
            assert d["config"]["providers"][0]["api_key"] == "***"
            assert "sk-literal-secret-key-999" not in json.dumps(d)
            assert d["config"]["main"]["reasoning_effort"] == "high"
            assert d["sync"]["ok"] is True
            # literal key preserved across the masked round-trip
            assert store.data["providers"][0]["api_key"] == "sk-literal-secret-key-999"
            # Hub sync: no literal key; providers + assignments posted
            assert len(hub.provider_calls) == 1 and len(hub.assignment_calls) == 1
            assert "sk-literal-secret-key-999" not in json.dumps(hub.provider_calls[0]["body"])
            assert "sk-literal-secret-key-999" not in json.dumps(hub.assignment_calls[0]["body"])
            assert hub.assignment_calls[0]["body"]["main"]["reasoning_effort"] == "high"
            assert hub.assignment_calls[0]["body"]["bridge"]["enabled"] is False
            # bearer alone also accepted for config POST
            st, d, _h = http_json(base + "/api/standalone/config", "POST", {"main": {"reasoning_effort": "low"}}, headers=auth)
            assert st == 200 and d["config"]["main"]["reasoning_effort"] == "low"
            # reload requires admin/bearer and works
            st, d, _h = http_json(base + "/api/standalone/reload", "POST", {}, headers={"X-Galaxy-Admin": "1"})
            assert st == 200 and d["ok"] is True
            st, _d, _h = http_json(base + "/api/standalone/reload", "POST", {})
            assert st == 403
            # chat with bearer works; without -> 401
            st, _d, _h = http_json(base + "/api/standalone/chat", "POST", {"text": "hi"})
            assert st == 401
            st, res, _h = http_json(base + "/api/standalone/chat", "POST", {"text": "hi"}, headers=auth)
            assert st == 200 and res["speech"] == "ok"
            # unknown config key -> 400
            st, err, _h = http_json(base + "/api/standalone/config", "POST", {"nope": 1}, headers=auth)
            assert st == 400 and err["ok"] is False and err["code"] == "unknown_config_key"
            # invalid config value -> 400 and not saved
            st, err, _h = http_json(base + "/api/standalone/config", "POST", {"main": {"provider": "ghost"}}, headers=auth)
            assert st == 400 and err["code"] == "config_invalid"
            assert store.data["main"]["provider"] == "deepseek"
        finally:
            stop_gateway(srv)
    # No gateway key: local config POST allowed by default allow_local_admin=true; admin header also works.
    with HubMock() as hub, OpenAIMock([{"content": '{"speech":"ok"}'}]) as mock:
        store = make_store(tmp_path / "nokey", hub_url=hub.url, provider_base=mock.base_url, env={})
        srv = start_gateway(store)
        try:
            st, d, _h = http_json(srv._test_url + "/api/standalone/config", "POST", {"main": {"reasoning_effort": "high"}})
            assert st == 200 and d["ok"] is True and d["config"]["main"]["reasoning_effort"] == "high"
            st, d, _h = http_json(srv._test_url + "/v1/chat/completions", "POST", {"messages": [{"role": "user", "content": "hi"}]})
            assert st == 200
        finally:
            stop_gateway(srv)


def test_gateway_error_envelopes_and_limits(tmp_path):
    with HubMock() as hub, OpenAIMock([{"status": 500, "error": "provider exploded"}]) as mock:
        store = make_store(tmp_path, hub_url=hub.url, provider_base=mock.base_url)
        store.data["llm"]["retries"] = 0
        store.save()
        srv = start_gateway(store)
        try:
            base = srv._test_url
            st, d, _h = http_json(base + "/nope")
            assert st == 404 and d["ok"] is False and d["code"] == "not_found"
            st, d, _h = http_json(base + "/v1/chat/completions", "POST", {"messages": []})
            assert st == 400 and d["ok"] is False and d["code"] == "bad_request"
            # invalid JSON body
            req = urllib.request.Request(base + "/v1/chat/completions", data=b"{not json", headers={"Content-Type": "application/json"}, method="POST")
            try:
                urllib.request.urlopen(req, timeout=5)
                pytest.fail("expected 400")
            except urllib.error.HTTPError as err:
                body = json.loads(err.read().decode())
                assert err.code == 400 and body["ok"] is False and body["code"] == "invalid_json"
            # unsupported method
            req = urllib.request.Request(base + "/health", method="PUT", data=b"{}")
            try:
                urllib.request.urlopen(req, timeout=5)
                pytest.fail("expected 405")
            except urllib.error.HTTPError as err:
                body = json.loads(err.read().decode())
                assert err.code == 405 and body["ok"] is False
            # provider failure -> 502 JSON with clear error, no key leak
            st, d, _h = http_json(base + "/v1/chat/completions", "POST", {"messages": [{"role": "user", "content": "hi"}]})
            assert st == 502 and d["ok"] is False and d["code"] == "provider_failed"
            assert "provider exploded" in d["error"] and "sk-literal-secret-key-999" not in json.dumps(d)
            st, d, _h = http_json(base + "/api/standalone/chat", "POST", {"text": "hi"})
            assert st == 502 and d["ok"] is False
            # provider failure while streaming: JSON error before SSE (not 200)
            st, raw, _h = http_text(base + "/v1/chat/completions", "POST", {"messages": [{"role": "user", "content": "hi"}], "stream": True})
            assert st == 502
            assert json.loads(raw)["ok"] is False
            # Hub prepare 400 -> 400 envelope
            hub.prepare_override = lambda body: (400, {"ok": False, "code": "bad_request", "error": "bad thread"})
            st, d, _h = http_json(base + "/api/standalone/chat", "POST", {"text": "hi"})
            assert st == 400 and d["ok"] is False and d["code"] == "bad_request"
            # body too large -> 413 (raw socket so we do not actually send 4MB+)
            s = socket.create_connection(("127.0.0.1", int(urllib.parse.urlparse(base).port)), timeout=5)
            try:
                s.sendall(b"POST /api/standalone/chat HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: 5000000\r\nConnection: close\r\n\r\n")
                s.settimeout(3.0)
                parts = []
                while True:
                    try:
                        chunk = s.recv(4096)
                    except socket.timeout:
                        break
                    if not chunk:
                        break
                    parts.append(chunk)
                resp = b"".join(parts).decode("utf-8", errors="replace")
                assert "413" in resp.splitlines()[0]
                assert "payload_too_large" in resp
            finally:
                s.close()
        finally:
            stop_gateway(srv)


# ===========================================================================
# 6. Services: ports, state, stop ownership, discovery, doctor
# ===========================================================================


def test_services_port_detection_and_state_roundtrip(tmp_path):
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    s.listen(1)
    port = s.getsockname()[1]
    try:
        assert services.port_in_use("127.0.0.1", port) is True
        with pytest.raises(StandaloneError) as exc:
            services.check_port("127.0.0.1", port, "Hub", "hub.port")
        assert exc.value.code == "port_in_use" and "hub.port" in exc.value.message
        free = free_port()
        assert services.port_in_use("127.0.0.1", free) is False
        services.check_port("127.0.0.1", free, "Hub", "hub.port")
    finally:
        s.close()
    home = Path(tmp_path) / "h"
    state = services.build_state(home, gateway_pid=11, hub_pid=22, phone_pid=None, qq_pid=None, ports={"hub": 1, "phone": 2, "qq": 3, "gateway": 4})
    assert set(state.keys()) == {"version", "home", "started_at", "gateway_pid", "hub_pid", "phone_pid", "qq_pid", "ports"}
    assert state["version"] == 1 and state["ports"]["gateway"] == 4
    services.write_state(home, state)
    got = services.read_state(home)
    assert got["exists"] is True and got["gateway_pid"] == 11 and got["hub_pid"] == 22
    assert services.remove_state(home) is True
    assert services.read_state(home)["exists"] is False


def test_services_stop_never_kills_unrelated_process(tmp_path):
    home = Path(tmp_path) / "home"
    home.mkdir(parents=True)
    # unrelated short-lived child (simulating an unrelated python/node process)
    child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    try:
        time.sleep(0.3)
        state = services.build_state(home, gateway_pid=child.pid, hub_pid=child.pid + 100000, phone_pid=child.pid, qq_pid=child.pid, ports={"hub": 1, "phone": 2, "qq": 3, "gateway": 4})
        services.write_state(home, state)
        res = services.stop_home(home, env={}, cfg=None)
        assert res["ok"] is True
        by_kind = {s["kind"]: s for s in res["skipped"]}
        assert set(by_kind) == {"gateway", "phone", "qq"}  # hub pid is dead/nonexistent
        assert by_kind["gateway"]["reason"] in ("module_mismatch", "home_mismatch")
        assert by_kind["phone"]["reason"] == "module_mismatch"
        assert by_kind["qq"]["reason"] == "module_mismatch"
        assert res["stopped"] == []
        assert services.is_pid_alive(child.pid) is True, "unrelated process must NOT be killed"
        assert res["state_removed"] is True and services.read_state(home)["exists"] is False
    finally:
        try:
            child.kill()
            child.wait(timeout=3)
        except Exception:
            pass
    # no state -> idempotent ok
    res2 = services.stop_home(home, env={}, cfg=None)
    assert res2["ok"] is True and res2["stopped"] == [] and res2["state_removed"] is False


def test_services_stop_kills_verified_own_gateway(tmp_path):
    """Spawn a real `serve` gateway process, record it in state, and verify stop kills it."""
    home = Path(tmp_path) / "home"
    home.mkdir(parents=True)
    store = make_store(tmp_path, hub_url=f"http://127.0.0.1:{free_port()}", provider_base=f"http://127.0.0.1:{free_port()}/v1", literal_key=False, env={})
    # overwrite the home config to our home (make_store uses tmp_path/home)
    gw_port = free_port()
    store.data["gateway"]["port"] = gw_port
    store.save()
    env = {"PYTHONPATH": str(ROOT), "GALAXY_STANDALONE_HOME": str(home), "SYSTEMROOT": os.environ.get("SYSTEMROOT", ""), "PATH": os.environ.get("PATH", "")}
    proc = subprocess.Popen(
        [sys.executable, "-B", "-m", "galaxy_standalone", "--home", str(home), "serve"],
        cwd=str(ROOT),
        env=env,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
    )
    try:
        assert wait_until(lambda: services.probe_service(f"http://127.0.0.1:{gw_port}", "galaxy-standalone", timeout=0.4)[0], timeout=12), "gateway did not start"
        state = services.build_state(home, gateway_pid=proc.pid, hub_pid=None, phone_pid=None, qq_pid=None, ports={"hub": 0, "phone": 0, "qq": 0, "gateway": gw_port})
        services.write_state(home, state)
        # ownership detection should recognize this real gateway
        owned, reason = services.ownership_matches(proc.pid, home, "gateway", cfg=store.data, env=env)
        assert owned is True, reason
        res = services.stop_home(home, env=env, cfg=store.data)
        assert any(s["kind"] == "gateway" and s["pid"] == proc.pid for s in res["stopped"]), res
        assert wait_until(lambda: proc.poll() is not None, timeout=6), "gateway process should be terminated"
        assert res["state_removed"] is True
    finally:
        if proc.poll() is None:
            proc.kill()
            try:
                proc.wait(timeout=3)
            except Exception:
                pass
    # A process from another home must not be treated as owned.
    home2 = Path(tmp_path) / "other-home"
    home2.mkdir()
    fake = Path(tmp_path) / "fake-gw.txt"
    fake.write_text("x", encoding="utf-8")
    assert services.ownership_matches(os.getpid(), home2, "gateway", cfg=None, env={})[0] is False


def test_services_discovery_and_hub_start_errors(tmp_path, monkeypatch):
    store = make_store(tmp_path, hub_url=f"http://127.0.0.1:{free_port()}", literal_key=False, env={"DEEPSEEK_API_KEY": "k"})
    # repo has build/galaxy_person.exe -> auto discovered
    exe = services.resolve_hub_exe(store.data, store.home, store.env)
    repo_exe = ROOT / "galaxy_plugin" / "build" / "galaxy_person.exe"
    if repo_exe.is_file():
        assert exe == repo_exe.resolve()
    # config exe overrides
    store.data["hub"]["exe"] = str(repo_exe)
    assert services.resolve_hub_exe(store.data, store.home, store.env) == repo_exe.resolve()
    # phone root / qq root discovery
    phone_root = services.resolve_phone_root(store.data, store.home, {})
    assert phone_root == ROOT.resolve()
    qq_root = services.resolve_qq_root(store.data, store.home, {})
    assert qq_root == ROOT.resolve()
    # hub start: missing exe -> clear error (patched)
    monkeypatch.setattr(services, "resolve_hub_exe", lambda *a, **k: None)
    with pytest.raises(StandaloneError) as exc:
        services.start_hub(store, env=store.env)
    assert exc.value.code == "hub_exe_missing" and exc.value.status == 500
    assert "hub.exe" in exc.value.message
    # hub start: healthy mock hub (name galaxy-person) -> reused, not started
    with HubMock() as hub:
        store2 = make_store(tmp_path / "reuse", hub_url=hub.url, literal_key=False, env={})
        res = services.start_hub(store2, env=store2.env, phone_enabled=False, qq_enabled=False)
        assert res["reused"] is True and res["started"] is False and res["healthy"] is True and res["pid"] is None
        assert res["warning"] and "复用" in res["warning"]
    # hub port occupied by a non-hub service -> port_in_use
    with MockHTTPServer(lambda req: (200, {"ok": True, "name": "some-other-service"})) as other:
        store3 = make_store(tmp_path / "foreign", hub_url=other.url, literal_key=False, env={})
        with pytest.raises(StandaloneError) as exc:
            services.start_hub(store3, env=store3.env, phone_enabled=False, qq_enabled=False)
        assert exc.value.code == "port_in_use"


def test_services_phone_qq_warnings_when_ports_busy(tmp_path):
    with HubMock() as hub:
        store = make_store(tmp_path, hub_url=hub.url, literal_key=False, env={})
        # Occupy the phone & qq ports with raw listeners.
        listeners = []
        try:
            for sec in ("phone_runtime", "qq_bridge"):
                s = socket.socket()
                s.bind(("127.0.0.1", 0))
                s.listen(1)
                listeners.append(s)
                port = s.getsockname()[1]
                store.data[sec]["enabled"] = True
                store.data[sec]["port"] = port
                store.data[sec]["url"] = f"http://127.0.0.1:{port}"
            phone_res = services.start_phone(store, env=store.env, hub_url=hub.url)
            assert phone_res["started"] is False and phone_res["healthy"] is False
            assert "已被占用" in phone_res.get("warning", "")
            qq_res = services.start_qq_bridge(store, env=store.env, hub_url=hub.url)
            assert qq_res["started"] is False and qq_res["healthy"] is False
            assert "已被占用" in qq_res.get("warning", "")
        finally:
            for s in listeners:
                s.close()
        # Disabled sections -> clean skip
        store.data["phone_runtime"]["enabled"] = False
        store.data["qq_bridge"]["enabled"] = False
        assert services.start_phone(store, env=store.env)["skipped"] is True
        assert services.start_qq_bridge(store, env=store.env)["skipped"] is True


def test_services_run_refuses_conflicting_gateway_port(tmp_path):
    # A listener on the configured gateway port -> run_stack fails clearly before starting anything.
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    s.listen(1)
    port = s.getsockname()[1]
    try:
        store = make_store(tmp_path, hub_url=f"http://127.0.0.1:{free_port()}", literal_key=False, env={})
        store.data["gateway"]["port"] = port
        store.save()
        with pytest.raises(StandaloneError) as exc:
            services.run_stack(store, no_phone=True, no_qq=True, on_ready=lambda info: None)
        assert exc.value.code == "port_in_use" and exc.value.status == 500
        assert "gateway.port" in exc.value.message
        assert services.read_state(store.home)["exists"] is False
    finally:
        s.close()


def test_services_doctor_status_and_init_cli(tmp_path, monkeypatch, capsys):
    home = tmp_path / "clihome"
    monkeypatch.setenv("GALAXY_STANDALONE_HOME", str(home))
    monkeypatch.setenv("DEEPSEEK_API_KEY", "sk-cli-env-key-123")
    rc = cli.main(["init"])
    assert rc == 0
    out = capsys.readouterr().out
    assert str(home) in out and "config" in out
    # doctor: config valid, key configured, Hub not running (use isolated free ports)
    store = ConfigStore(home=str(home), env=os.environ)
    store.data["hub"]["url"] = f"http://127.0.0.1:{free_port()}"
    store.data["hub"]["port"] = int(store.data["hub"]["url"].rsplit(":", 1)[1])
    store.data["phone_runtime"]["enabled"] = False
    store.data["qq_bridge"]["enabled"] = False
    store.data["gateway"]["port"] = free_port()
    store.save()
    rc = cli.main(["--json", "doctor"])
    payload = json.loads(capsys.readouterr().out)
    assert rc == 0, payload.get("errors")
    names = {c["name"]: c for c in payload["checks"]}
    assert names["provider:deepseek"]["status"] == "ok"
    assert "sk-cli-env-key-123" not in json.dumps(payload)
    assert names["config_valid"]["status"] == "ok"
    # status human + json
    rc = cli.main(["status", "--json"])
    payload = json.loads(capsys.readouterr().out)
    assert rc == 0 and payload["ok"] is True and payload["home"] == str(home.resolve())
    assert "sk-cli-env-key-123" not in json.dumps(payload)
    # stop when nothing is running -> clean
    rc = cli.main(["stop"])
    assert rc == 0
    # missing key -> doctor error exit 1 and hint
    monkeypatch.delenv("DEEPSEEK_API_KEY", raising=False)
    rc = cli.main(["doctor"])
    out = capsys.readouterr().out
    assert rc == 1 and "DEEPSEEK_API_KEY" in out
    # models list masked
    rc = cli.main(["models", "list"])
    out = capsys.readouterr().out
    assert rc == 0 and "deepseek::deepseek-flash" in out and "key=MISSING" in out
    # init --force recreates defaults
    rc = cli.main(["init", "--force"])
    assert rc == 0
    fresh = ConfigStore(home=str(home), env=os.environ)
    assert fresh.data["main"]["provider"] == "deepseek" and fresh.data["hub"]["port"] == 18093


def test_cli_models_set_provider_main_agent_and_sync(tmp_path, monkeypatch, capsys):
    home = tmp_path / "mhome"
    monkeypatch.setenv("GALAXY_STANDALONE_HOME", str(home))
    assert cli.main(["init"]) == 0
    capsys.readouterr()
    with HubMock() as hub:
        store = ConfigStore(home=str(home), env=os.environ)
        store.data["hub"]["url"] = hub.url
        store.data["hub"]["port"] = int(hub.url.rsplit(":", 1)[1])
        store.save()
        # set-provider with literal key + models + efforts, auto-sync
        rc = cli.main(["models", "set-provider", "--id", "deepseek", "--base-url", "https://api.deepseek.com/v1", "--models", "deepseek-flash,deepseek-chat", "--reasoning-efforts", "off,low,high", "--api-key", "sk-cli-literal-key-xyz"])
        out = capsys.readouterr().out
        assert rc == 0, out
        assert "sk-cli-literal-key-xyz" not in out
        cfg = ConfigStore(home=str(home), env=os.environ).data
        assert cfg["providers"][0]["api_key"] == "sk-cli-literal-key-xyz"
        assert cfg["providers"][0]["models"][0]["reasoning_efforts"] == ["off", "low", "high"]
        assert len(hub.provider_calls) == 1
        assert "sk-cli-literal-key-xyz" not in json.dumps(hub.provider_calls[0]["body"])
        assert hub.provider_calls[0]["body"]["providers"]["deepseek"]["api_key_env"] == "GALAXY_PROVIDER_DEEPSEEK_KEY"
        # set-main with fallbacks + agent
        hub.provider_calls.clear(); hub.assignment_calls.clear()
        rc = cli.main(["models", "set-main", "--provider", "deepseek", "--model", "deepseek-flash", "--reasoning-effort", "low", "--fallback", "deepseek::deepseek-chat@high"])
        out = capsys.readouterr().out
        assert rc == 0, out
        cfg = ConfigStore(home=str(home), env=os.environ).data
        assert cfg["main"]["fallbacks"] == [{"provider": "deepseek", "model": "deepseek-chat", "reasoning_effort": "high"}]
        assert hub.assignment_calls[-1]["body"]["main"]["reasoning_effort"] == "low"
        rc = cli.main(["models", "set-agent", "--name", "planner", "--provider", "deepseek", "--model", "deepseek-flash", "--reasoning-effort", "low"])
        assert rc == 0
        capsys.readouterr()
        cfg = ConfigStore(home=str(home), env=os.environ).data
        assert cfg["agents"]["planner"]["provider"] == "deepseek"
        assert hub.assignment_calls[-1]["body"]["agents"]["planner"]["model"] == "deepseek-flash"
        # --no-sync does not call Hub
        n_before = len(hub.assignment_calls)
        rc = cli.main(["models", "set-agent", "--name", "planner", "--provider", "deepseek", "--model", "deepseek-chat", "--no-sync"])
        assert rc == 0
        capsys.readouterr()
        assert len(hub.assignment_calls) == n_before
        # clear agent -> sync sends empty provider/model so Hub clears it
        rc = cli.main(["models", "set-agent", "--name", "planner", "--clear"])
        assert rc == 0
        capsys.readouterr()
        assert hub.assignment_calls[-1]["body"]["agents"]["planner"] == {"provider": "", "model": ""}
        assert ConfigStore(home=str(home), env=os.environ).data["agents"]["planner"] == {"provider": "", "model": "", "reasoning_effort": ""}
        # sync command works; failed sync exits non-zero
        rc = cli.main(["models", "sync"])
        assert rc == 0
        capsys.readouterr()
        hub.providers_override = lambda body: (500, {"ok": False, "error": "sync boom"})
        rc = cli.main(["models", "sync", "--json"])
        payload = json.loads(capsys.readouterr().out)
        assert rc == 1 and payload["ok"] is False and "sync boom" in payload["error"]
        # clear literal key via --clear-api-key
        rc = cli.main(["models", "set-provider", "--id", "deepseek", "--clear-api-key", "--no-sync"])
        assert rc == 0
        capsys.readouterr()
        cfg = ConfigStore(home=str(home), env=os.environ).data
        assert "api_key" not in cfg["providers"][0]


def test_cli_qq_proxy_and_chat_target(tmp_path, monkeypatch, capsys):
    home = tmp_path / "qhome"
    monkeypatch.setenv("GALAXY_STANDALONE_HOME", str(home))
    monkeypatch.setenv("DEEPSEEK_API_KEY", "sk-chat-env-key")
    assert cli.main(["init"]) == 0
    capsys.readouterr()
    # QQ bridge mock: status/ensure/qr/start/stop
    qq_calls = []

    def qq_handler(req):
        qq_calls.append(req)
        path = req["path"].split("?", 1)[0]
        if path == "/health":
            return (200, {"ok": True, "service": "galaxy-qq-bridge", "version": "1.0.0"})
        if path == "/status":
            return (200, {"ok": True, "installed": {"version": "9.9.38"}, "node": "C:/node/node.exe"})
        if path == "/ensure":
            return (200, {"ok": True, "downloaded": True, "pending_install": False})
        if path == "/qq/qr":
            return (200, {"ok": True, "qr_image_data_url": "data:image/png;base64,iVBORw0KGgo=" + "A" * 3000, "image_data_url": "data:image/png;base64,iVBORw0KGgo=" + "A" * 3000, "width": 10, "height": 10})
        if path == "/qq/start":
            return (200, {"ok": True, "started": True, "injected": bool(req["body"].get("bot_pid") and req["body"].get("confirm_inject"))})
        if path == "/qq/stop":
            return (200, {"ok": True, "stopped": True})
        return (404, {"ok": False, "error": "nope"})

    with HubMock() as hub, OpenAIMock([{"content": '{"speech":"CLI 回复"}'}]) as mock, MockHTTPServer(qq_handler) as qq:
        store = ConfigStore(home=str(home), env=os.environ)
        store.data["hub"]["url"] = hub.url
        store.data["hub"]["port"] = int(hub.url.rsplit(":", 1)[1])
        store.data["providers"][0]["base_url"] = mock.base_url
        store.data["providers"][0]["api_key_env"] = ""
        store.data["agents"] = {}
        store.data["qq_bridge"]["enabled"] = True
        store.data["qq_bridge"]["url"] = qq.url
        store.data["qq_bridge"]["port"] = qq.port
        store.data["gateway"]["port"] = free_port()
        store.save()
        # qq commands (no gateway needed; proxies directly to bridge)
        rc = cli.main(["qq", "status", "--json"])
        payload = json.loads(capsys.readouterr().out)
        assert rc == 0 and payload["ok"] is True and payload["installed"]["version"] == "9.9.38"
        rc = cli.main(["qq", "ensure", "--download-only"])
        assert rc == 0
        capsys.readouterr()
        assert qq_calls[-1]["path"] == "/ensure" and qq_calls[-1]["body"]["download_only"] is True
        # qr --out saves PNG (bridge returns data URLs like qr_image_data_url)
        qr_out = tmp_path / "qr.png"
        rc = cli.main(["qq", "qr", "--out", str(qr_out)])
        out = capsys.readouterr().out
        assert rc == 0 and qr_out.is_file() and qr_out.read_bytes().startswith(b"\x89PNG")
        assert "AAAAAAAA" not in out  # large base64/data URL not printed
        assert "<masked" in out
        # start default: not injected
        rc = cli.main(["qq", "start"])
        assert rc == 0
        capsys.readouterr()
        assert qq_calls[-1]["body"].get("confirm_inject") is False and "bot_pid" not in qq_calls[-1]["body"]
        # --confirm-inject without --bot-pid -> rejected before calling bridge
        rc = cli.main(["qq", "start", "--confirm-inject"])
        assert rc == 2
        capsys.readouterr()
        starts_before = [c for c in qq_calls if c["path"].startswith("/qq/start")]
        rc = cli.main(["qq", "start", "--bot-pid", "4321", "--confirm-inject"])
        assert rc == 0
        capsys.readouterr()
        starts = [c for c in qq_calls if c["path"].startswith("/qq/start")]
        assert len(starts) == len(starts_before) + 1
        assert starts[-1]["body"]["confirm_inject"] is True and starts[-1]["body"]["bot_pid"] == 4321
        # stop
        rc = cli.main(["qq", "stop"])
        assert rc == 0
        capsys.readouterr()
        assert qq_calls[-1]["path"] == "/qq/stop"
        # qq proxy with bridge unreachable -> clear hint, exit 1
        store2 = ConfigStore(home=str(home), env=os.environ)
        store2.data["qq_bridge"]["url"] = f"http://127.0.0.1:{free_port()}"
        store2.save()
        rc = cli.main(["qq", "status", "--json"])
        payload = json.loads(capsys.readouterr().out)
        assert rc == 1 and payload["code"] == "qq_bridge_unavailable"
        # chat: gateway not running -> fallback to direct orchestrator against mock Hub/OpenAI
        rc = cli.main(["chat", "你好", "--thread", "thr_cli_1"])
        out = capsys.readouterr().out
        assert rc == 0 and "CLI 回复" in out
        assert hub.prepare_calls[-1]["body"]["thread_id"] == "thr_cli_1"
        # chat --json one-shot
        mock.script = [{"content": '{"speech":"JSON 回复"}'}]
        rc = cli.main(["chat", "再来", "--json"])
        payload = json.loads(capsys.readouterr().out)
        assert rc == 0 and payload["ok"] is True and payload["speech"] == "JSON 回复"


def test_cli_chat_through_gateway_nonstream_and_stream(tmp_path, monkeypatch, capsys):
    with HubMock() as hub, OpenAIMock([
        {"content": json.dumps({"thought": "网关", "doing": "", "speech": "经由网关的回复。"}, ensure_ascii=False)},
        {"content": json.dumps({"thought": "流式", "doing": "", "speech": "经由网关的流式回复，长度超过二十四个码点以便分块输出。"}, ensure_ascii=False)},
    ]) as mock:
        store = make_store(tmp_path, hub_url=hub.url, provider_base=mock.base_url, env={})
        monkeypatch.setenv("GALAXY_STANDALONE_HOME", str(store.home))
        srv = server.create_gateway_server(store, host="127.0.0.1", port=int(store.data["gateway"]["port"]), quiet=True)
        th = threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        th.start()
        try:
            # non-stream, human output
            rc = cli.main(["chat", "你好"])
            out = capsys.readouterr().out
            assert rc == 0 and "经由网关的回复。" in out
            assert out.count("经由网关的回复。") == 1  # printed once (not duplicated by direct fallback)
            # stream, human output (content chunks streamed)
            rc = cli.main(["chat", "流式", "--stream"])
            out = capsys.readouterr().out
            assert rc == 0 and "经由网关的流式回复，长度超过二十四个码点以便分块输出。" in out
            # stream + --json prints the structured galaxy result
            mock.script = [{"content": json.dumps({"speech": "结构化流式回复"}, ensure_ascii=False)}]
            rc = cli.main(["chat", "流式json", "--stream", "--json"])
            payload = json.loads(capsys.readouterr().out)
            assert rc == 0 and payload["speech"] == "结构化流式回复"
            assert hub.observe_calls and hub.observe_calls[-1]["body"]["text"] == "结构化流式回复"
        finally:
            th.join(timeout=0.1)
            srv.shutdown()
            srv.server_close()


def test_gateway_stop_endpoint_shuts_down_own_gateway(tmp_path):
    with HubMock() as hub, OpenAIMock([{"content": '{"speech":"ok"}'}]) as mock:
        store = make_store(tmp_path, hub_url=hub.url, provider_base=mock.base_url, env={})
        srv = start_gateway(store)
        try:
            base = srv._test_url
            # admin required for stop; without it (no gateway key, no admin) -> 403
            st, d, _h = http_json(base + "/api/standalone/stop", "POST", {})
            assert st == 403 and d["code"] == "admin_required"
            st, d, _h = http_json(base + "/api/standalone/stop", "POST", {}, headers={"X-Galaxy-Admin": "1"})
            assert st == 200 and d["ok"] is True and d["stopping"] is True and d["self_gateway"] is True
            # server stop is scheduled shortly after the response
            assert wait_until(lambda: not srv._test_thread.is_alive(), timeout=5), "gateway did not shut down"
            assert services.read_state(store.home)["exists"] is False
        finally:
            try:
                srv.shutdown()
                srv.server_close()
            except Exception:
                pass


def test_services_phone_qq_arg_detection_and_agents_replacement(tmp_path):
    root = tmp_path / "fake-root"
    main_py = root / "galaxy_plugin" / "phone_runtime" / "__main__.py"
    main_py.parent.mkdir(parents=True)
    main_py.write_text("# no flag\n", encoding="utf-8")
    assert services._phone_supports_qq_arg(root) is False
    main_py.write_text('parser.add_argument("--qq-bridge-url")\n', encoding="utf-8")
    assert services._phone_supports_qq_arg(root) is True
    # explicit agents object replaces defaults ({} clears; no implicit planner)
    assert config.normalize_config({"agents": {}})["agents"] == {}
    assert list(config.normalize_config({})["agents"]) == ["planner"]
    assert list(config.normalize_config({"agents": {"reviewer_logic": {"provider": "deepseek", "model": "deepseek-flash"}}})["agents"]) == ["reviewer_logic"]


# ===========================================================================
# 7. Packaging
# ===========================================================================


def test_package_standalone_zip(tmp_path):
    out = tmp_path / "galaxy-standalone-test.zip"
    proc = subprocess.run(
        [sys.executable, "-B", str(ROOT / "galaxy_plugin" / "scripts" / "package_standalone.py"), "--out", str(out), "--json"],
        cwd=str(ROOT),
        capture_output=True,
        text=True,
        timeout=120,
    )
    assert proc.returncode == 0, proc.stderr + proc.stdout
    summary = json.loads(proc.stdout)
    assert summary["ok"] is True and summary["zip"] == str(out)
    with zipfile.ZipFile(out) as zf:
        names = set(zf.namelist())
        assert "galaxy_standalone/__init__.py" in names
        assert "galaxy_standalone/config.py" in names
        assert "galaxy_standalone/llm.py" in names
        assert "galaxy_standalone/orchestrator.py" in names
        assert "galaxy_standalone/server.py" in names
        assert "galaxy_standalone/services.py" in names
        assert "galaxy_standalone/cli.py" in names
        assert "galaxy_standalone/README.md" in names
        assert "README.md" in names and "run.cmd" in names and "config.example.json" in names
        assert "galaxy_plugin/phone_runtime/__main__.py" in names
        assert "galaxy_plugin/phone_runtime/server.py" in names
        # Hub exe included iff built
        repo_exe = ROOT / "galaxy_plugin" / "build" / "galaxy_person.exe"
        if repo_exe.is_file():
            assert "bin/galaxy_person.exe" in names
            assert zf.getinfo("bin/galaxy_person.exe").file_size == repo_exe.stat().st_size
        # QQ bridge included iff the repo package has files
        qq_src = ROOT / "galaxy_qq_bridge"
        if qq_src.is_dir() and any(qq_src.rglob("*.py")):
            assert any(n.startswith("galaxy_qq_bridge/") for n in names)
        # never include secrets / runtime state / caches / forbidden binaries
        assert "config.json" not in names
        assert not any(n.startswith(("data/", "logs/", "run/")) for n in names)
        assert not any("__pycache__" in n or n.endswith(".pyc") for n in names)
        assert not any(n.lower().endswith((".key", ".pem")) for n in names)
        example = json.loads(zf.read("config.example.json").decode("utf-8"))
        assert all("api_key" not in p for p in example["providers"])
        assert "sk-" not in zf.read("config.example.json").decode("utf-8")
        run_cmd = zf.read("run.cmd").decode("utf-8")
        assert "galaxy_standalone" in run_cmd and "run" in run_cmd


# ===========================================================================
# 8. Optional real-Hub integration (Lead runs; skipped unless enabled)
# ===========================================================================


@pytest.mark.skipif(
    os.environ.get("GALAXY_STANDALONE_INTEGRATION") != "1",
    reason="real Hub integration: set GALAXY_STANDALONE_INTEGRATION=1 (Lead runs final联调)",
)
def test_integration_real_hub_pure_chat(tmp_path):
    """Real C++ Hub + mock OpenAI provider: prepare/turn/observe through standalone."""
    exe = ROOT / "galaxy_plugin" / "build" / "galaxy_person.exe"
    if not exe.is_file():
        pytest.skip("galaxy_person.exe not built")
    hub_port = free_port()
    with OpenAIMock([{"content": '{"thought":"打招呼","doing":"","speech":"你好，我是真实 Hub 联调回复。"}'}]) as mock:
        store = make_store(tmp_path, hub_url=f"http://127.0.0.1:{hub_port}", provider_base=mock.base_url, literal_key=True, env={})
        store.data["hub"]["port"] = hub_port
        # Native Hub writes are restricted by some host sandboxes to the binary's
        # own directory tree; copy the exe into the temp home for hermetic tests.
        exe_copy = tmp_path / "bin" / "galaxy_person.exe"
        exe_copy.parent.mkdir(parents=True, exist_ok=True)
        if not exe_copy.exists():
            exe_copy.write_bytes(exe.read_bytes())
        store.data["hub"]["exe"] = str(exe_copy)
        store.data["agents"] = {}
        store.data["llm"]["stream"] = False
        store.save()
        hub_res = services.start_hub(store, env={}, phone_enabled=False, qq_enabled=False, timeout=30)
        try:
            assert hub_res["healthy"] is True
            config.sync_to_hub(store.data, {}, timeout=10)
            orch = Orchestrator(store)
            res = orch.run_turn("你好")
            assert res["speech"] == "你好，我是真实 Hub 联调回复。"
            assert res["provider"] == "deepseek" and res["model"] == "deepseek-flash"
            assert res["observe"]["ok"] is True and res["observe"]["event_id"]
            # no tools ever sent to the provider
            assert "tools" not in mock.calls[0]["body"]
            # second turn on the same thread (Hub thread history)
            mock.script = [{"content": '{"thought":"第二轮","doing":"","speech":"记得你刚才打过招呼。"}'}]
            res2 = orch.run_turn("还记得我吗", thread_id=res["thread_id"])
            assert res2["speech"] == "记得你刚才打过招呼。"
            msgs = mock.calls[1]["body"]["messages"]
            joined = "\n".join(m["content"] for m in msgs)
            assert "你好" in joined and "你好，我是真实 Hub 联调回复。" in joined
        finally:
            st = services.read_state(store.home)
            if st.get("hub_pid"):
                services.terminate_owned_pid(st["hub_pid"], store.home, "hub", cfg=store.data, env={})
            services.remove_state(store.home)
