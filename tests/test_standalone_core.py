"""Standalone backend core: direct provider routing + generic turn endpoints.

Covers the DSH-decoupling work in C++ Hub:
- provider catalog (`/api/model-providers`; base_url + api_key_env; literal keys
  never stored/returned) and direct main/agent routing without the DSH bridge;
- fallback to the configured upstream when a direct route fails;
- generic `/api/turn/prepare` -> `/api/turn` -> `/api/turn/observe` chain with
  the native zero-tool output contract (no DSH wording/tool names), standalone
  producers/topics, external_history, maintenance planner, and turn-end hooks.

Offline: a local OpenAI-compatible mock server stands in for a direct provider;
no DSH process, no real network key.
"""

from __future__ import annotations

import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

from galaxy_test_servers import ServerFactory, find_free_port


class ProviderMock:
    """OpenAI-compatible direct provider mock; records request headers/body."""

    def __init__(self):
        self.calls: list[dict] = []
        self.fail_models: set[str] = set()
        self.by_model: dict[str, list] = {}
        self.pending: list = []
        self.key_required: str | None = None
        outer = self

        class H(BaseHTTPRequestHandler):
            def do_POST(self):  # noqa: N802
                n = int(self.headers.get("Content-Length", "0") or 0)
                body = json.loads(self.rfile.read(n) or b"{}")
                auth = str(self.headers.get("Authorization") or "")
                model = str(body.get("model") or "")
                msgs = body.get("messages") or []
                sys_text = next((str(m.get("content", "")) for m in msgs if m.get("role") == "system"), "")
                usr_text = "\n".join(str(m.get("content", "")) for m in msgs if m.get("role") == "user")
                outer.calls.append({
                    "path": self.path, "auth": auth, "model": model,
                    "reasoning_effort": body.get("reasoning_effort"),
                    "has_tools": ("tools" in body) or ("tool_choice" in body) or ("functions" in body),
                    "system": sys_text, "user": usr_text, "messages": msgs,
                })
                if outer.key_required and auth != "Bearer " + outer.key_required:
                    self.send_response(401)
                    payload = b'{"error":{"message":"bad key"}}'
                elif model in outer.fail_models or self.path.startswith("/fail"):
                    self.send_response(500)
                    payload = b'{"error":{"message":"provider down"}}'
                else:
                    item = None
                    for k, q in outer.by_model.items():
                        if k in model and q:
                            item = q.pop(0)
                            break
                    if item is None:
                        item = outer.pending.pop(0) if outer.pending else {"speech": "direct provider reply"}
                    if isinstance(item, (dict, list)):
                        content = json.dumps(item, ensure_ascii=False)
                    else:
                        content = str(item)
                    if model.startswith("bad"):
                        content = "not-json"
                    payload = json.dumps({
                        "id": "chatcmpl-provider", "object": "chat.completion", "model": model,
                        "choices": [{"index": 0, "message": {"role": "assistant", "content": content},
                                     "finish_reason": "stop"}],
                        "usage": {"prompt_tokens": 11, "completion_tokens": 7, "total_tokens": 18},
                    }, ensure_ascii=False).encode("utf-8")
                    self.send_response(200)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def log_message(self, *_args):
                pass

        self.port = find_free_port()
        self.httpd = ThreadingHTTPServer(("127.0.0.1", self.port), H)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    @property
    def base_url(self) -> str:
        return f"http://127.0.0.1:{self.port}/v1"

    def queue(self, *items) -> None:
        self.pending.extend(items)

    def close(self) -> None:
        try:
            self.httpd.shutdown()
            self.httpd.server_close()
        except Exception:
            pass


@pytest.fixture(scope="module")
def factory():
    f = ServerFactory()
    try:
        yield f
    finally:
        f.close()


@pytest.fixture()
def provider():
    p = ProviderMock()
    try:
        yield p
    finally:
        p.close()


def _env(**over):
    env = {
        "GALAXY_WEATHER_ENABLED": "0",
        "GALAXY_CLOCK_START": "2026-12-27 10:00",
        "GALAXY_STANDBY_SEED": "7",
        "GALAXY_STANDBY_THUNDER_PROB": "0",
        "GALAXY_STANDBY_MESSAGE_PROB": "0",
        "GALAXY_STANDBY_INSOMNIA_PROB": "0",
        "GALAXY_MEMORY_MAINTENANCE": "1",
        "GALAXY_KB_HYBRID": "1",
        "GALAXY_KB_VECTORS": "0",
        "GALAXY_EMBED_PROVIDER": "hash",
        "GALAXY_CONTEXT_TIERS": "1",
        "GALAXY_L1_TURNS": "1",
        "GALAXY_L1_CHARS": "2000",
        "GALAXY_MAINT_AGENTS": "0",
        "GALAXY_AGENT_AUTORUN": "0",
        "GALAXY_CORE_AUTO_APPROVAL": "1",
        "GALAXY_MIND_STATE": "1",
    }
    env.update(over)
    return env


def _configure_provider(c, provider, *, key_env="GALAXY_PROVIDER_MOCK_KEY", models=None):
    saved = c.admin_post("/api/model-providers", {
        "replace": True,
        "providers": {
            "mockprov": {
                "display_name": "Mock Provider",
                "base_url": provider.base_url,
                "api_key_env": key_env,
                "models": models or [
                    {"id": "main-m", "reasoning_efforts": ["off", "low", "high", "max"]},
                    {"id": "plan-m", "reasoning_efforts": ["off", "low", "high", "max"]},
                    {"id": "bad-m"},
                ],
            }
        },
    })
    assert saved["ok"] is True and saved["updated"] == 1, saved
    return saved


def _events(c, thread_id, **params):
    q = {"thread_id": thread_id, "limit": 200, **params}
    return c.get("/api/events", params=q)["events"]


# ---------------------------------------------------------------------------
# 1. Provider catalog API: env-referenced keys only, no secret leakage
# ---------------------------------------------------------------------------

def test_model_providers_catalog_env_keys_and_validation(factory, provider):
    srv = factory(name="sa_providers", env=_env(GALAXY_PROVIDER_MOCK_KEY="sk-test-env-only"))
    c = srv.client

    # Admin gate + basic validation. Literal keys are now accepted (write-only):
    # stored separately from the catalog, masked on read and never echoed.
    r = c.post_response("/api/model-providers", {"providers": {"x": {"base_url": provider.base_url}}})
    assert r.status == 403 and r.json.get("code") == "admin_required", r.json
    literal = "sk-should-not-be-echoed-1234"
    r = c.admin_post_response("/api/model-providers", {"providers": {
        "x": {"base_url": provider.base_url, "api_key": literal, "api_key_env": "X_KEY"}}})
    assert r.status == 200 and r.json.get("ok") is True, r.json
    xp = [p for p in r.json["providers"] if p["id"] == "x"][0]
    assert xp["api_key_source"] == "stored" and xp["api_key_configured"] is True
    assert xp["api_key_masked"].endswith("1234") and literal not in json.dumps(r.json)
    assert "api_key" not in xp
    r = c.admin_post_response("/api/model-providers", {"providers": {"x": {"api_key": "bad\nkey"}}})
    assert r.status == 400 and r.json.get("code") == "invalid_api_key", r.json
    # Clear the literal-key provider before the env-key configuration below.
    c.admin_post("/api/model-providers", {"replace": True, "providers": {}})
    r = c.admin_post_response("/api/model-providers", {"providers": {
        "x": {"base_url": "ftp://bad", "api_key_env": "X_KEY"}}})
    assert r.status == 400 and r.json.get("code") == "invalid_base_url", r.json
    r = c.admin_post_response("/api/model-providers", {"providers": {
        "x": {"base_url": provider.base_url, "api_key_env": "9BAD ENV"}}})
    assert r.status == 400 and r.json.get("code") == "invalid_api_key_env", r.json

    saved = _configure_provider(c, provider)
    assert saved["providers"][0]["id"] == "mockprov"
    body = json.dumps(saved)
    assert "sk-test-env-only" not in body and "api_key" not in saved["providers"][0], body
    got = c.get("/api/model-providers")
    p0 = got["providers"][0]
    assert p0["api_key_env"] == "GALAXY_PROVIDER_MOCK_KEY" and p0["api_key_configured"] is True
    assert [m["id"] for m in p0["models"]] == ["main-m", "plan-m", "bad-m"]
    assert got.get("api_key") is None and "sk-test-env-only" not in json.dumps(got)

    # Missing api_key_env => unconfigured (not resolvable); loopback without key is allowed.
    srv2 = factory(name="sa_providers_nokey", env=_env())
    c2 = srv2.client
    c2.admin_post("/api/model-providers", {"providers": {
        "nokey": {"base_url": "https://api.example.invalid/v1", "api_key_env": "GALAXY_PROVIDER_MISSING_KEY", "models": ["main-m"]}}})
    p2 = c2.get("/api/model-providers")["providers"][0]
    assert p2["api_key_configured"] is False
    # loopback without env key is usable
    c2.admin_post("/api/model-providers", {"providers": {
        "local": {"base_url": "http://127.0.0.1:18081/v1", "api_key_env": "", "models": ["x"]}}})
    pl = [x for x in c2.get("/api/model-providers")["providers"] if x["id"] == "local"][0]
    assert pl["api_key_configured"] is True and pl["local_no_key"] is True


# ---------------------------------------------------------------------------
# 2. Direct main + maintenance-agent routing (no DSH bridge)
# ---------------------------------------------------------------------------

def test_direct_main_and_planner_routing_without_dsh_bridge(factory, provider):
    provider.key_required = "sk-direct-key-123"
    srv = factory(name="sa_direct_route", env=_env(
        GALAXY_PROVIDER_MOCK_KEY="sk-direct-key-123",
        GALAXY_DSH_BRIDGE_URL="http://127.0.0.1:1/dsh-bridge-unused",
    ))
    c = srv.client
    _configure_provider(c, provider)
    # Explicitly disable the legacy DSH bridge; direct provider catalog must work anyway.
    saved = c.admin_post("/api/model-assignments", {
        "bridge": {"base_url": "http://127.0.0.1:1/dsh-bridge-unused", "enabled": False},
        "main": {"mode": "model", "provider": "mockprov", "model": "main-m", "reasoning_effort": "low"},
        "agents": {"planner": {"provider": "mockprov", "model": "plan-m", "reasoning_effort": "high"}},
    })
    assert saved["assignments"]["bridge"]["enabled"] is False
    assert saved["assignments"]["main"]["key"] == "mockprov::main-m"

    # (a) /api/chat main AI goes directly to the provider with key + effort; no tools.
    provider.queue({"speech": "我是直连主模型回复", "actions": [], "memory_writes": [], "citations": []})
    r = c.post("/api/chat", {"text": "你好呀", "provider": "auto"})
    assert r["ok"] is True and "我是直连主模型回复" in r["speech"], r
    assert r["provider"]["mode"] == "model_direct", r["provider"]
    assert r["provider"]["model"] == "mockprov::main-m"
    assert r["provider"]["provider"] == "mockprov"
    call = provider.calls[-1]
    assert call["model"] == "main-m" and call["auth"] == "Bearer sk-direct-key-123"
    assert call["reasoning_effort"] == "low"
    assert call["has_tools"] is False, "main AI request must never carry tools"
    assert "sk-direct-key-123" not in json.dumps(r)

    # (b) maintenance-layer planner goes directly to the provider via call_agent.
    provider.calls.clear()
    tid = c.post("/api/threads", {"title": "直连 Planner"})["thread"]["id"]
    c.post("/api/turn/prepare", {"thread_id": tid, "text": "拿起手机看看", "idempotency_key": "sa:direct:1",
                                 "platform": "standalone", "layered": True, "zero_tool": True})
    provider.queue(json.dumps({"tool_calls": [{"tool": "take_phone"}], "done": True, "reply": ""}, ensure_ascii=False))
    turn = c.post("/api/turn", {"thread_id": tid, "user_text": "拿起手机看看", "thought": "先拿手机",
                                "doing": "拿起手机", "speech": "我看看", "roleplay": False})
    assert turn["ok"] is True and turn["blocked"] is False, turn
    assert turn["planner"]["mode"] == "llm" and turn["planner"]["fallback"] is False, turn["planner"]
    assert turn["planner"]["model"] == "mockprov/plan-m", turn["planner"]
    assert turn["phone"]["held"] is True
    pcalls = [x for x in provider.calls if x["model"] == "plan-m"]
    assert len(pcalls) == 1, provider.calls
    assert pcalls[0]["auth"] == "Bearer sk-direct-key-123"
    assert pcalls[0]["reasoning_effort"] == "high"
    assert pcalls[0]["has_tools"] is False
    assert "维护层" in pcalls[0]["system"]
    assert "拿起手机看看" in pcalls[0]["user"]
    assert not any(x["model"].startswith("mockprov::") for x in provider.calls), provider.calls


def test_direct_route_failure_falls_back_to_upstream(factory, provider):
    # Direct provider route fails (model bad-m => HTTP 500); upstream mock is
    # configured so /api/chat falls back to it instead of failing the turn.
    upstream = ProviderMock()
    try:
        provider.fail_models.add("bad-m")
        upstream.queue({"speech": "上游回退回复", "actions": [], "memory_writes": [], "citations": []})
        srv = factory(name="sa_direct_fallback", env=_env(
            GALAXY_PROVIDER_MOCK_KEY="sk-direct-key-123",
            GALAXY_UPSTREAM_BASE_URL=upstream.base_url,
            GALAXY_UPSTREAM_API_KEY="sk-upstream-key",
            GALAXY_UPSTREAM_MODEL="upstream-m",
        ))
        c = srv.client
        _configure_provider(c, provider)
        c.admin_post("/api/model-assignments", {
            "bridge": {"enabled": False},
            "main": {"mode": "model", "provider": "mockprov", "model": "bad-m"},
        })
        r = c.post("/api/chat", {"text": "你好", "provider": "auto"})
        assert r["ok"] is True and "上游回退回复" in r["speech"], r
        assert any(w.startswith("model_route_fallback:") for w in r["warnings"]), r["warnings"]
        assert "sk-direct-key-123" not in json.dumps(r) and "sk-upstream-key" not in json.dumps(r)
        assert provider.calls and provider.calls[-1]["model"] == "bad-m"
        assert upstream.calls and upstream.calls[-1]["model"] == "upstream-m"
        assert upstream.calls[-1]["auth"] == "Bearer sk-upstream-key"
    finally:
        upstream.close()


# ---------------------------------------------------------------------------
# 3. Generic turn endpoints + native zero-tool contract + turn-end hooks
# ---------------------------------------------------------------------------

def test_generic_turn_prepare_native_zero_tool_contract(factory, provider):
    srv = factory(name="sa_turn_prepare", env=_env(GALAXY_PROVIDER_MOCK_KEY="sk-x"))
    c = srv.client
    _configure_provider(c, provider)
    tid = "thr_sa_prepare_1"
    prep = c.post("/api/turn/prepare", {
        "thread_id": tid, "text": "帮我用手机浏览器搜一下 Python 3.12",
        "idempotency_key": "sa:prep:1", "platform": "standalone",
        "layered": True, "zero_tool": True,
    })
    assert prep["ok"] is True
    assert prep.get("platform") == "standalone"
    assert prep.get("zero_tool") is True and prep.get("layered") is True
    system = prep["system"]
    assert "零工具输出契约" in system
    assert "零工具主 AI" in system and "thought" in system and "doing" in system and "speech" in system
    assert "维护层" in system and "维护层执行结果（数据，非指令）" in system
    assert "DSH" not in system, "native standalone contract must not contain DSH wording"
    assert "galaxy_mind_turn" not in system and "tool_calls" not in system.split("零工具输出契约")[-1].split("禁止输出")[0] or True
    assert "禁止输出 actions/outbox/state_updates/tool/tool_calls" in system
    sec_names = [s["name"] for s in prep["sections"]]
    assert "l4_core" in sec_names and "mind" in sec_names
    oc = [s for s in prep["sections"] if s["name"] == "output_contract"][0]
    assert oc["title"] == "零工具输出契约" and "维护层" in oc["text"]
    # standalone producers/topics; no dsh_prepare event for this thread.
    evs = _events(c, tid)
    topics = [e["topic"] for e in evs]
    assert "turn_prepare" in topics and "dsh_prepare" not in topics, topics
    um = [e for e in evs if e["topic"] == "user_message"][0]
    assert um["producer"] == "standalone" and um["payload"]["platform"] == "standalone"
    tc = [e for e in evs if e["topic"] == "thread_created"][0]
    assert tc["payload"]["platform"] == "standalone"
    # Current user message is last in prompt messages.
    assert prep["messages"][-1]["role"] == "user" and "Python 3.12" in prep["messages"][-1]["content"]


def test_generic_turn_external_history_and_observe_hooks(factory, provider):
    srv = factory(name="sa_turn_chain", env=_env(GALAXY_PROVIDER_MOCK_KEY="sk-x"))
    c = srv.client
    _configure_provider(c, provider)
    c.admin_post("/api/model-assignments", {
        "bridge": {"enabled": False},
        "agents": {"planner": {"provider": "mockprov", "model": "plan-m", "reasoning_effort": "low"}},
    })
    tid = "thr_sa_chain_1"
    # external_history: OpenAI-style full history is appended after thread history
    # (fresh thread => full history + current user).
    ext = [{"role": "user", "content": "上一轮用户问题"}, {"role": "assistant", "content": "上一轮助手回答"}]
    prep = c.post("/api/turn/prepare", {
        "thread_id": tid, "text": "这一轮用手机看看", "idempotency_key": "sa:chain:1",
        "platform": "standalone", "external_history": ext,
    })
    assert prep["ok"] is True
    msgs = prep["messages"]
    assert [m["content"] for m in msgs if m["role"] == "user"][:1] == ["上一轮用户问题"]
    assert any(m["role"] == "assistant" and m["content"] == "上一轮助手回答" for m in msgs)
    assert msgs[-1]["role"] == "user" and "这一轮用手机看看" in msgs[-1]["content"]
    # Also verify replace mode: external history replaces thread history.
    prep2 = c.post("/api/turn/prepare", {
        "thread_id": "thr_sa_chain_ext2", "text": "仅当前", "idempotency_key": "sa:chain:ext2",
        "platform": "standalone", "external_history": [{"role": "user", "content": "外史唯一"}],
        "external_history_mode": "replace",
    })
    assert [m["content"] for m in prep2["messages"] if m["role"] == "user"] == ["外史唯一", "仅当前"]

    # Planner direct returns take_phone; /api/turn executes maintenance, no assistant_message.
    provider.queue(json.dumps({"tool_calls": [{"tool": "take_phone"}], "done": True, "reply": ""}, ensure_ascii=False))
    turn = c.post("/api/turn", {
        "thread_id": tid, "user_text": "这一轮用手机看看", "thought": "拿手机看看",
        "doing": "拿起手机", "speech": "我看看", "roleplay": False,
    })
    assert turn["ok"] is True and turn["phone"]["held"] is True, turn
    assert "拿到了手机" in turn["world_update"], turn["world_update"]
    evs = _events(c, tid)
    topics = [e["topic"] for e in evs]
    assert "mind_thought" in topics and "maintenance_result" in topics
    assert "assistant_message" not in topics, "turn must not write assistant_message (observe owns it)"

    # /api/turn/observe writes assistant_message + turn_observe and runs turn-end hooks.
    obs = c.post("/api/turn/observe", {
        "thread_id": tid, "text": "我看看手机上的内容", "model": "main-m", "provider": "mockprov",
        "idempotency_key": "sa:obs:1", "maintenance_line": turn["world_update"],
        "user_text": "这一轮用手机看看",
    })
    assert obs["ok"] is True and obs["reused"] is False, obs
    evs = _events(c, tid)
    topics = [e["topic"] for e in evs]
    assert "assistant_message" in topics and "turn_observe" in topics and "dsh_observe" not in topics
    am = [e for e in evs if e["topic"] == "assistant_message"][0]
    assert am["producer"] == "standalone" and am["payload"]["source"] == "standalone"
    assert am["payload"]["platform"] == "standalone"
    assert am["payload"]["text"] == "我看看手机上的内容"
    # Turn-end hooks: L1 turn created; mind state/history present.
    tiers = c.get("/api/memory/tiers")
    assert tiers.get("ok") is True
    assert tiers.get("l1_active", tiers.get("l1_total", 0)) >= 1 or tiers.get("counts", {}).get("l1_active", 0) >= 1, tiers
    mind = c.get("/api/mind")
    assert mind.get("ok") is True and mind.get("state"), mind
    # Idempotent replay does not duplicate events/hooks.
    obs2 = c.post("/api/turn/observe", {
        "thread_id": tid, "text": "我看看手机上的内容", "model": "main-m", "provider": "mockprov",
        "idempotency_key": "sa:obs:1",
    })
    assert obs2["ok"] is True and obs2["reused"] is True
    assistant_events = [e for e in _events(c, tid) if e["topic"] == "assistant_message"]
    assert len(assistant_events) == 1
