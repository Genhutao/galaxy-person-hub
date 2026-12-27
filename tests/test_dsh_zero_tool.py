"""Zero-tool DSH main AI contract: Hub-side `/api/dsh/turn`, turn-end hooks and
prompt section completion.

The main AI no longer owns tools; it emits only natural-language intent
(`thought`/`doing`/`speech`, optional `memory_writes`/`citations`). This file
covers the C++ Hub side of that contract:

1. `POST /api/dsh/prepare` fills and returns `daily` / `l4_core` / `mind` / `kb`
   (matching `/api/chat`), `last_maintenance`, and echoes `zero_tool`; sections
   `l4_core` / `mind` / `kb` / `daily` appear when their flags/data are on;
   old fields stay intact and replay is idempotent.
2. `POST /api/dsh/turn`:
   - pure chat (empty `doing`): `no_action:true`, no `mind_thought` /
     `maintenance_result` / `assistant_message` events, environment/phone still
     returned;
   - `doing` present (rule planner fallback): `mind_thought` + maintenance
     translation/execution (`take_phone`), normalized `tools`, phone held,
     environment updated, no `assistant_message`;
   - blocked continuity (`睡觉` while at the door with shoes on): blocked scene
     description becomes `speech`, `missing` filled, environment unchanged, no
     sleep / standby event;
   - `memory_writes`: stored through the guarded memory path with
     `origin=dsh_model`; empty items filtered, sensitive items skipped, roleplay
     memories isolated from real search; `citations` validated;
   - LLM planner: `user_text` (or the thread's latest `user_message` fallback)
     reaches the planner prompt and phone actions are surfaced as `phone.*`.
3. `POST /api/dsh/observe` turn-end hooks (first write only):
   `on_turn_end` records L1/L2/L3, `mind.apply_time()` creates the hourly review
   across the hour boundary, fallbacks read the latest `user_message` /
   `maintenance_result`, and idempotent replay re-runs nothing.

All servers use the isolated `ServerFactory` (random ports, temp homes, mock
providers); no real model or Phone Runtime sidecar is contacted.
"""

from __future__ import annotations

import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

from galaxy_test_servers import ServerFactory, find_free_port


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def _base_env(**overrides):
    """Feature flags for the zero-tool DSH chain (deterministic world clock)."""
    env = {
        "GALAXY_CLOCK_START": "2026-12-21 22:30",
        "GALAXY_WEATHER_ENABLED": "0",
        "GALAXY_STANDBY_SEED": "7",
        "GALAXY_STANDBY_THUNDER_PROB": "0",
        "GALAXY_STANDBY_MESSAGE_PROB": "0",
        "GALAXY_STANDBY_INSOMNIA_PROB": "0",
        "GALAXY_MEMORY_MAINTENANCE": "1",
        "GALAXY_CONTEXT_TIERS": "1",
        "GALAXY_CORE_AUTO_APPROVAL": "1",
        "GALAXY_MIND_STATE": "1",
        "GALAXY_KB_HYBRID": "1",
        "GALAXY_KB_VECTORS": "0",
        "GALAXY_EMBED_PROVIDER": "hash",
        "GALAXY_MAINT_AGENTS": "1",
        "GALAXY_AGENT_AUTORUN": "0",
        "GALAXY_L1_TURNS": "1",
        "GALAXY_L1_CHARS": "3000",
    }
    env.update(overrides)
    return env


def _events(c, thread_id: str, **params):
    p = {"thread_id": thread_id, "limit": 200, **params}
    return c.get("/api/events", params=p)["events"]


def _topics(events):
    return [e["topic"] for e in events]


def _add_kb_card(c):
    return c.admin_post("/api/knowledge/cards", {
        "canonical": "核桃（合桃谐音梗）",
        "kind": "knowledge",
        "aliases": ["核桃", "合桃"],
        "cues": ["核桃", "合桃", "谐音梗"],
        "related_cues": ["坚果", "谐音"],
        "context": "聊坚果、谐音梗、核桃时",
        "explanation": "核桃与合桃是谐音；用户喜欢核桃相关的谐音梗。",
        "examples": ["核桃和合桃怎么谐音"],
        "source": "conversation",
        "epistemic": "user_said",
        "confidence": 0.9,
        "sensitivity": "normal",
        "importance": 0.85,
    })


class _BridgeMock:
    """Minimal OpenAI-compatible mock for the DSH Host bridge (planner LLM)."""

    def __init__(self):
        self.calls: list[dict] = []
        self.responses: list = []
        outer = self

        class H(BaseHTTPRequestHandler):
            def do_POST(self):  # noqa: N802
                n = int(self.headers.get("Content-Length", "0") or 0)
                body = json.loads(self.rfile.read(n) or b"{}")
                msgs = body.get("messages") or []
                sys_text = next((str(m.get("content", "")) for m in msgs if m.get("role") == "system"), "")
                usr_text = "\n".join(str(m.get("content", "")) for m in msgs if m.get("role") == "user")
                outer.calls.append({"model": body.get("model"), "system": sys_text, "user": usr_text,
                                    "max_tokens": body.get("max_tokens"), "effort": body.get("reasoning_effort")})
                item = outer.responses.pop(0) if outer.responses else {"tool_calls": [], "done": True, "reply": ""}
                if isinstance(item, (dict, list)):
                    content = json.dumps(item, ensure_ascii=False)
                else:
                    content = str(item)
                payload = json.dumps({
                    "id": "cmpl_zero_mock", "object": "chat.completion", "model": body.get("model", "plan-m"),
                    "choices": [{"index": 0, "message": {"role": "assistant", "content": content},
                                 "finish_reason": "stop"}],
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
    def v1_url(self) -> str:
        return f"http://127.0.0.1:{self.port}/v1"

    def queue(self, *items) -> None:
        self.responses.extend(items)

    def close(self) -> None:
        try:
            self.httpd.shutdown()
            self.httpd.server_close()
        except Exception:
            pass


class _PhoneRuntimeMock:
    """Minimal Phone Runtime sidecar (`POST /act`) recording every action."""

    def __init__(self):
        self.calls: list[dict] = []
        self.responses: dict[str, dict] = {}
        outer = self

        class H(BaseHTTPRequestHandler):
            def do_POST(self):  # noqa: N802
                n = int(self.headers.get("Content-Length", "0") or 0)
                body = json.loads(self.rfile.read(n) or b"{}")
                action = str(body.get("action") or "")
                outer.calls.append(body)
                resp = outer.responses.get(action) or {"ok": True, "lines": [f"{action} ok"]}
                payload = json.dumps(resp, ensure_ascii=False).encode("utf-8")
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
    def url(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    def set(self, action: str, response: dict) -> None:
        self.responses[action] = response

    def actions(self) -> list[str]:
        return [str(c.get("action")) for c in self.calls]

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


# ---------------------------------------------------------------------------
# 1. dsh_prepare: daily / l4_core / mind / kb + last_maintenance + zero_tool
# ---------------------------------------------------------------------------

def test_dsh_prepare_returns_daily_l4_core_mind_kb_last_maintenance_and_zero_tool(factory):
    script = [
        {"speech": "核桃是合桃的谐音梗，我记住了。"},
        {"speech": "合桃和核桃读音很像，确实很好玩。"},
    ]
    srv = factory(name="zero_prepare", env=_base_env(), script=script)
    c = srv.client
    tid = c.post("/api/threads", {"title": "DSH zero prepare"})["thread"]["id"]

    # Two chat turns with L1_TURNS=1: the second turn evicts the first into L2
    # and refreshes today's L3, giving `daily` real content.
    r1 = c.post("/api/chat", {"text": "今天聊核桃：核桃是合桃的谐音梗，我喜欢核桃。", "thread_id": tid,
                              "cues": ["核桃", "合桃"], "provider": "mock"})
    r2 = c.post("/api/chat", {"text": "再聊聊核桃和合桃的谐音梗，真的很好玩。", "thread_id": tid,
                              "cues": ["核桃", "合桃"], "provider": "mock"})
    assert r1["ok"] is True and r2["ok"] is True, (r1, r2)

    # Knowledge card available for KB hybrid cue retrieval.
    created = _add_kb_card(c)
    assert created["ok"] is True and created["action"] == "create", created
    ks = c.post("/api/knowledge/search", {"query": "核桃是合桃的谐音梗", "cues": ["核桃", "合桃"],
                                          "limit": 5, "use_vectors": False})
    assert ks["hits"], f"KB sanity search should hit the new card: {ks}"

    # Previous maintenance-layer result (for last_maintenance).
    act = c.post("/api/maintenance/act", {"doing": "回答用户", "thread_id": tid})
    assert act["ok"] is True and act["world_update"], act
    expected_world = act["world_update"]

    body = {
        "thread_id": tid,
        "text": "再问一句：核桃是合桃的谐音梗吗？",
        "cues": ["核桃", "合桃"],
        "idempotency_key": "dsh-zero-prep-1",
        "zero_tool": True,
        "layered": True,
        "session_id": "s-zero",
    }
    prep = c.post("/api/dsh/prepare", body)
    assert prep["ok"] is True and prep["thread_id"] == tid and prep["reused"] is False
    assert prep["zero_tool"] is True and prep["layered"] is True

    # Old prepare fields remain (only additive fields were introduced).
    for key in ("user_event_id", "prompt_event_id", "prompt_id", "roleplay", "role",
                "cues", "ignored_cues", "sections", "system", "messages", "hash", "chars",
                "estimated_tokens", "l4_gate", "l4", "environment", "phone", "memory_search",
                "memory_writes", "memory_skipped", "self_state", "warnings", "event_ids",
                "local_worker"):
        assert key in prep, f"old dsh_prepare field missing: {key}"
    assert prep["user_event_id"].startswith("evt_") and prep["prompt_event_id"].startswith("evt_")

    # New prompt projections: L1/L2/L3, soul core, mind, KB.
    daily = prep["daily"]
    assert isinstance(daily, dict) and daily, prep
    assert daily.get("l2") and daily.get("l3"), f"daily should carry L2/L3: {daily}"
    assert any("核桃" in json.dumps(x, ensure_ascii=False) for x in daily["l2"])
    l4c = prep["l4_core"]
    assert isinstance(l4c, dict) and l4c.get("enabled") is True, l4c
    assert {r["key"] for r in l4c["core_self"]} == {"identity", "values", "boundaries", "narrative"}
    mind = prep["mind"]
    assert isinstance(mind, dict) and mind.get("enabled") is True and "energy" in mind, mind
    kb = prep["kb"]
    assert isinstance(kb, dict) and kb.get("hits"), kb
    assert any("核桃" in h.get("canonical", "") for h in kb["hits"]), kb["hits"]

    # Previous maintenance-layer result summary.
    lm = prep["last_maintenance"]
    assert isinstance(lm, dict), lm
    assert lm["world_update"] == expected_world
    assert lm["doing"] == "回答用户"
    assert lm["blocked"] is False
    assert lm["occurred_at"]

    # compile_prompt emits the four new sections and renders them in `system`.
    names = [s["name"] for s in prep["sections"]]
    for expected in ("l4_core", "mind", "kb", "daily"):
        assert expected in names, f"section {expected} missing from {names}"
    sys_text = prep["system"]
    for title in ("灵魂核心", "精神状态", "知识库检索", "当日上下文"):
        assert title in sys_text, f"system prompt missing {title}"
    assert "核桃" in sys_text

    # Environment is complete; phone is not held and must not leak screen content.
    env = prep["environment"]
    for key in ("position", "time", "weather", "sleep", "today", "phone"):
        assert key in env, key
    phone = prep["phone"]
    assert phone["held"] is False
    assert not phone.get("screen_title") and not phone.get("screen_lines")

    # Replay keeps the additive read-only fields and stays idempotent.
    replay = c.post("/api/dsh/prepare", body)
    assert replay["ok"] is True and replay["reused"] is True
    assert replay["zero_tool"] is True
    assert replay["user_event_id"] == prep["user_event_id"]
    assert isinstance(replay["last_maintenance"], dict) and replay["last_maintenance"]["world_update"] == expected_world
    assert replay["daily"].get("l2") and replay["kb"].get("hits")
    assert {"l4_core", "mind", "kb", "daily"} <= {s["name"] for s in replay["sections"]}
    assert replay["l4_core"].get("enabled") is True and replay["mind"].get("enabled") is True

    # Roleplay prepare never exposes real soul-core / mind / KB projections.
    rp = c.post("/api/dsh/prepare", {
        "thread_id": tid, "text": "角色扮演：假装我们在星桥项目里", "roleplay": True,
        "idempotency_key": "dsh-zero-prep-rp", "zero_tool": True,
    })
    assert rp["ok"] is True and rp["roleplay"] is True
    assert rp["l4_core"] == {} and rp["mind"] == {} and rp["kb"] == {}, (rp["l4_core"], rp["mind"], rp["kb"])
    rp_names = [s["name"] for s in rp["sections"]]
    assert "l4_core" not in rp_names and "mind" not in rp_names and "kb" not in rp_names, rp_names


# ---------------------------------------------------------------------------
# 2. dsh_turn: pure chat + doing (rule planner) + phone screen + validation
# ---------------------------------------------------------------------------

def test_dsh_turn_pure_chat_and_doing_take_phone(factory):
    srv = factory(name="zero_turn_chat", env=_base_env())
    c = srv.client

    # thread_id is required.
    bad = c.post_response("/api/dsh/turn", {"user_text": "你好", "speech": "在的"})
    assert bad.status == 400 and bad.json.get("code") == "bad_request", bad.json

    # ---- pure chat (doing empty, no memory_writes): no events at all ----
    tid = c.post("/api/threads", {"title": "纯聊天"})["thread"]["id"]
    ev_before = _events(c, tid)
    turn = c.post("/api/dsh/turn", {
        "thread_id": tid, "user_text": "你好", "thought": "只是打个招呼",
        "doing": "", "speech": "你好呀，我在。", "session_id": "s-zero",
    })
    assert turn["ok"] is True and turn["thread_id"] == tid
    assert turn["no_action"] is True
    assert turn["blocked"] is False and turn["unhandled"] is False
    assert turn["missing"] == [] and turn["tools"] == []
    assert turn["world_update"] == "" and turn["scene_description"] == ""
    assert turn["speech"] == "你好呀，我在。" and turn["consciousness_speech"] == "你好呀，我在。"
    assert turn["thought"] == "只是打个招呼" and turn["doing"] == ""
    assert turn["memory_writes"] == [] and turn["memory_ids"] == []
    assert turn["event_ids"] == []
    m = turn["maintenance"]
    assert m["ok"] is True and m["blocked"] is False and m["unhandled"] is False
    assert m["tools"] == [] and m["world_update"] == "" and m["scene_description"] == ""
    assert isinstance(turn["environment"], dict) and "time" in turn["environment"] and "position" in turn["environment"]
    assert turn["phone"]["held"] is False
    assert _events(c, tid) == ev_before, "pure chat must not append mind_thought/maintenance_result/assistant_message"

    # Whitespace-only doing is also pure chat.
    ws = c.post("/api/dsh/turn", {"thread_id": tid, "doing": "   \t ", "speech": "嗯。"})
    assert ws["ok"] is True and ws["no_action"] is True and ws["event_ids"] == []
    assert ws["speech"] == "嗯。"
    assert _events(c, tid) == ev_before

    # ---- doing present: rule planner translates 拿起手机 -> take_phone ----
    tid2 = "thr_zero_take_phone"  # not created by /api/dsh/prepare
    turn = c.post("/api/dsh/turn", {
        "thread_id": tid2, "user_text": "我想看看手机", "thought": "想看看手机",
        "doing": "拿起手机", "speech": "我看看", "session_id": "s-zero",
    })
    assert turn["ok"] is True and turn["thread_id"] == tid2
    assert turn["no_action"] is False
    assert turn["thought"] == "想看看手机" and turn["doing"] == "拿起手机"
    assert turn["consciousness_speech"] == "我看看" and turn["speech"] == "我看看"
    assert turn["blocked"] is False and turn["unhandled"] is False and turn["missing"] == []
    assert "拿到了手机" in turn["world_update"], turn["world_update"]
    assert turn["scene_description"]
    assert turn["phone"]["held"] is True, turn["phone"]
    assert turn["environment"]["phone"]["held"] is True
    assert turn["environment"]["dynamic"]["phone"]["held"] is True
    assert turn["maintenance"]["ok"] is True
    assert turn["maintenance"]["planner"]["mode"] == "rule"
    assert turn["planner"]["mode"] == "rule"

    # Normalized tools: tool/ok/observation/params (+ raw maintenance tools/trace).
    assert [t["tool"] for t in turn["tools"]] == ["take_phone"], turn["tools"]
    t0 = turn["tools"][0]
    assert t0["ok"] is True and t0["observation"] and isinstance(t0["params"], dict)
    assert turn["maintenance"]["tools"][0]["tool"] == "take_phone"
    assert turn["maintenance"]["trace"][0]["tool"] == "take_phone"
    assert turn["maintenance"]["trace"][0]["ok"] is True

    evs = _events(c, tid2)
    topics = _topics(evs)
    assert "thread_created" in topics, f"direct /api/dsh/turn must create the thread: {topics}"
    assert "mind_thought" in topics and "maintenance_result" in topics
    assert "world_action" in topics or "maintenance_action" in topics
    assert "assistant_message" not in topics and "user_message" not in topics
    mt = next(e for e in evs if e["topic"] == "mind_thought")
    assert mt["producer"] == "consciousness" and mt["roleplay"] is False
    assert mt["payload"]["thought"] == "想看看手机"
    assert mt["payload"]["doing"] == "拿起手机"
    assert mt["payload"]["speech"] == "我看看"
    mr = next(e for e in evs if e["topic"] == "maintenance_result")
    assert mr["payload"]["blocked"] is False and "拿到了手机" in mr["payload"]["world_update"]
    assert sum(1 for e in evs if e["topic"] == "maintenance_result") == 1, "maintenance_result must not be duplicated"
    assert mt["id"] in turn["event_ids"] and mr["id"] in turn["event_ids"]
    assert len(turn["event_ids"]) == len(set(turn["event_ids"]))

    # ---- held phone screen: dsh/turn and dsh/prepare both expose title/lines ----
    st = c.post("/api/phone/state", {
        "screen": "app", "app": "browser", "screen_title": "搜索：核桃",
        "screen_lines": ["1. 核桃的营养价值", "2. 合桃的谐音梗"],
    })
    assert st["ok"] is True
    tid3 = "thr_zero_phone_screen"
    t3 = c.post("/api/dsh/turn", {"thread_id": tid3, "user_text": "手机屏幕上有什么",
                                  "thought": "看看屏幕", "doing": "", "speech": "我看看屏幕"})
    assert t3["ok"] is True and t3["no_action"] is True
    ph = t3["phone"]
    assert ph["held"] is True
    assert ph["screen"] == "app" and ph["app"] == "browser"
    assert ph["screen_title"] == "搜索：核桃"
    assert ph["screen_lines"] == ["1. 核桃的营养价值", "2. 合桃的谐音梗"]
    assert t3["environment"]["phone"]["held"] is True

    prep = c.post("/api/dsh/prepare", {"thread_id": tid2, "text": "手机上有什么",
                                       "idempotency_key": "zero-prep-phone-screen"})
    assert prep["ok"] is True
    assert prep["phone"]["held"] is True
    assert prep["phone"]["screen_title"] == "搜索：核桃"
    assert prep["phone"]["screen_lines"] == ["1. 核桃的营养价值", "2. 合桃的谐音梗"]


# ---------------------------------------------------------------------------
# 3. dsh_turn: blocked continuity (sleep at the door, shoes on, unwashed)
# ---------------------------------------------------------------------------

def test_dsh_turn_blocked_sleep_continuity(factory):
    srv = factory(name="zero_turn_blocked", env=_base_env())
    c = srv.client
    tid = c.post("/api/threads", {"title": "门口拦截"})["thread"]["id"]

    # Prepare a physically inconsistent sleep state: at the door, shoes on,
    # face/teeth not washed, not in the bedroom.
    a1 = c.post("/api/maintenance/act", {"doing": "去门口", "thread_id": tid})
    a2 = c.post("/api/maintenance/act", {"doing": "穿鞋", "thread_id": tid})
    assert a1["ok"] is True and a2["ok"] is True, (a1, a2)
    env_before = c.get("/api/environment")
    assert env_before["position"]["scene"] == "home"
    assert env_before["position"]["location"] == "door"
    assert env_before["dynamic"]["body"]["shoes_on"] is True

    turn = c.post("/api/dsh/turn", {
        "thread_id": tid, "user_text": "我困了，晚安", "thought": "该睡了",
        "doing": "睡觉", "speech": "晚安，我睡了",
    })
    assert turn["ok"] is True
    assert turn["blocked"] is True and turn["unhandled"] is False
    assert isinstance(turn["missing"], list) and turn["missing"], turn["missing"]
    assert any(k in turn["missing"] for k in ("换鞋", "洗脸", "刷牙", "走到卧室床边")), turn["missing"]
    desc = turn["scene_description"]
    assert desc and "不能直接" in desc and "玄关" in desc, desc
    assert turn["speech"] == desc, "blocked visible speech must be the scene description"
    assert turn["world_update"] == desc
    assert turn["consciousness_speech"] == "晚安，我睡了"
    assert turn["tools"] == []
    assert turn["maintenance"]["blocked"] is True and turn["maintenance"]["ok"] is False
    assert turn["maintenance"]["tools"] == [] and turn["maintenance"]["trace"] == []
    assert "睡觉" not in [t.get("tool") for t in turn["tools"]]

    # Environment did not change; no sleep/standby occurred.
    env_after = c.get("/api/environment")
    assert env_after["position"]["scene"] == "home" and env_after["position"]["location"] == "door"
    assert env_after["dynamic"]["body"]["shoes_on"] is True
    assert env_after["dynamic"]["body"]["in_bed"] is False
    assert env_after["dynamic"]["body"]["asleep"] is False
    assert env_after["sleep"]["asleep"] is False and env_after["sleep"]["in_bed"] is False
    assert env_after["standby"] is None, "blocked sleep must not run the standby loop"

    evs = _events(c, tid)
    topics = _topics(evs)
    assert "mind_thought" in topics and "maintenance_result" in topics
    assert "standby_loop" not in topics and "assistant_message" not in topics
    mr = next(e for e in evs if e["topic"] == "maintenance_result")
    assert mr["payload"]["blocked"] is True and mr["payload"]["doing"] == "睡觉"
    assert mr["payload"]["missing"]
    acts = c.get("/api/actions", params={"thread_id": tid, "limit": 100})["actions"]
    assert not any(a.get("intent") == "sleep" or a.get("tool") == "sleep" for a in acts)


# ---------------------------------------------------------------------------
# 4. dsh_turn: memory_writes (guarded store), sensitive skip, citations, roleplay
# ---------------------------------------------------------------------------

def test_dsh_turn_memory_writes_sensitive_and_roleplay(factory):
    srv = factory(name="zero_turn_mem", env=_base_env())
    c = srv.client

    # ---- doing empty + memory_writes: stored, empty filtered, sensitive skipped ----
    tid = c.post("/api/threads", {"title": "记忆写入"})["thread"]["id"]
    turn = c.post("/api/dsh/turn", {
        "thread_id": tid, "user_text": "我喜欢核桃，记住哦", "thought": "记一下用户的喜好",
        "doing": "", "speech": "记下了，你喜欢核桃。",
        "memory_writes": [
            {"kind": "preference", "gist": "用户喜欢核桃",
             "detail": "用户说喜欢核桃，觉得合桃的谐音梗很好玩", "cues": ["核桃", "合桃"]},
            {"kind": "episode", "gist": "   ", "detail": "空项应被过滤"},
            {"kind": "claim", "gist": "用户的银行卡密码是 123456", "detail": "敏感项不应写入"},
        ],
    })
    assert turn["ok"] is True and turn["no_action"] is True
    assert turn["blocked"] is False and turn["tools"] == [] and turn["world_update"] == ""
    assert turn["speech"] == "记下了，你喜欢核桃。"
    writes = turn["memory_writes"]
    assert len(writes) == 1, writes
    w = writes[0]
    assert w["gist"] == "用户喜欢核桃" and w["status"] == "stored"
    assert w["origin"] == "dsh_model" and w["roleplay"] is False
    assert turn["memory_ids"] == [w["id"]]
    assert len(turn["memory_skipped"]) == 1 and turn["memory_skipped"][0]["reason"] == "sensitive"
    assert "memory_skipped:sensitive" in turn["warnings"]
    assert w["event_id"] in turn["event_ids"]

    evs = _events(c, tid)
    topics = _topics(evs)
    assert "memory_written" in topics
    assert "mind_thought" not in topics and "maintenance_result" not in topics and "assistant_message" not in topics
    mw_ev = next(e for e in evs if e["topic"] == "memory_written")
    assert mw_ev["payload"]["origin"] == "dsh_model" and mw_ev["payload"]["source"] == "model"
    assert mw_ev["producer"] == "provider"
    assert mw_ev["payload"]["memory_id"] == w["id"]

    # Searchable through legacy memory search; sensitive entry is nowhere.
    hits = c.get("/api/memory/search", params={"q": "核桃", "thread_id": tid, "limit": 10})
    assert hits["ok"] is True and hits["items"], hits
    assert any(h["id"] == w["id"] and "核桃" in h["gist"] for h in hits["items"]), hits["items"]
    all_mem = c.get("/api/memory", params={"thread_id": tid, "limit": 100})
    assert not any("密码" in m.get("gist", "") or "123456" in m.get("detail", "") for m in all_mem["items"])
    stored_row = next(m for m in all_mem["items"] if m["id"] == w["id"])
    assert stored_row["gist"] == "用户喜欢核桃"
    assert stored_row["source"] == "model"
    assert stored_row["metadata"]["origin"] == "dsh_model"
    assert stored_row["roleplay"] is False

    # Citations: valid ids pass through, unknown ids are reported + warned.
    t2 = c.post("/api/dsh/turn", {
        "thread_id": tid, "doing": "", "speech": "引用刚才记下的。",
        "citations": [w["id"], "mem_does_not_exist"],
    })
    assert t2["ok"] is True and t2["no_action"] is True
    assert t2["citations"] == [w["id"]], t2["citations"]
    assert t2["citation_details"][0]["valid"] is True
    assert t2["unknown_citations"] == ["mem_does_not_exist"]
    assert any("unknown_citation:mem_does_not_exist" in x for x in t2["warnings"])

    # ---- doing + memory_writes together: both execute in one turn ----
    tid_both = c.post("/api/threads", {"title": "记忆与动作"})["thread"]["id"]
    both = c.post("/api/dsh/turn", {
        "thread_id": tid_both, "user_text": "我喜欢喝茶，顺手看看周围", "thought": "记一下，再看看周围",
        "doing": "环顾四周", "speech": "好，我记下了，也看看周围。",
        "memory_writes": [{"gist": "用户喜欢喝茶", "detail": "用户说喜欢喝茶"}],
    })
    assert both["ok"] is True and both["no_action"] is False and both["blocked"] is False
    assert len(both["memory_writes"]) == 1 and both["memory_ids"] == [both["memory_writes"][0]["id"]]
    assert both["tools"] and both["tools"][0]["tool"] == "look"
    both_topics = _topics(_events(c, tid_both))
    assert "memory_written" in both_topics
    assert "mind_thought" in both_topics and "maintenance_result" in both_topics
    assert "assistant_message" not in both_topics

    # ---- roleplay memory_writes: stored but isolated from real (non-roleplay) paths ----
    tid_rp = c.post("/api/threads", {"title": "角色记忆"})["thread"]["id"]
    rp = c.post("/api/dsh/turn", {
        "thread_id": tid_rp, "doing": "", "roleplay": True, "user_text": "角色剧情",
        "speech": "（角色）星辉宝剑记下了。",
        "memory_writes": [{"gist": "角色剧情：骑士的剑叫星辉", "detail": "仅角色扮演内记忆"}],
    })
    assert rp["ok"] is True and rp["roleplay"] is True and rp["no_action"] is True
    rw = rp["memory_writes"]
    assert len(rw) == 1 and rw[0]["roleplay"] is True
    rp_id = rw[0]["id"]
    real_search = c.get("/api/memory/search", params={"q": "星辉", "thread_id": tid_rp, "limit": 10})
    assert not any(h["id"] == rp_id for h in real_search["items"]), "roleplay memory must not surface in real search"
    rp_search = c.get("/api/memory/search", params={"q": "星辉", "thread_id": tid_rp, "limit": 10,
                                                     "allow_roleplay": "true"})
    assert any(h["id"] == rp_id for h in rp_search["items"]), rp_search
    rp_evs = _events(c, tid_rp)
    assert any(e["topic"] == "memory_written" and e["roleplay"] is True for e in rp_evs)
    assert not any(e["topic"] in ("mind_thought", "maintenance_result", "assistant_message") for e in rp_evs)


# ---------------------------------------------------------------------------
# 5. dsh_turn: LLM planner integration (user_text pass-through + fallback)
# ---------------------------------------------------------------------------

def test_dsh_turn_llm_planner_user_text_passthrough(factory):
    bridge = _BridgeMock()
    phone = _PhoneRuntimeMock()
    try:
        env = _base_env(GALAXY_DSH_BRIDGE_URL=bridge.v1_url, GALAXY_PHONE_RUNTIME_URL=phone.url)
        srv = factory(name="zero_turn_planner", env=env)
        c = srv.client
        saved = c.admin_post("/api/model-assignments", {
            "bridge": {"base_url": bridge.v1_url, "enabled": True},
            "agents": {"planner": {"provider": "lab-p", "model": "plan-m", "reasoning_effort": "high"}},
        })
        assert saved["assignments"]["agents"]["planner"]["model"] == "plan-m"

        tid = c.post("/api/threads", {"title": "planner 轮次"})["thread"]["id"]
        phone.set("open_app", {"ok": True, "app": "browser", "screen_title": "手机浏览器",
                               "lines": ["输入关键词开始搜索"]})
        phone.set("browser.search", {
            "ok": True,
            "observation": "已搜索「Python 3.12 新特性」：共 10 条结果。",
            "query": "Python 3.12 新特性",
            "screen_title": "搜索：Python 3.12 新特性",
            "results": [{"title": "Python 3.12 新特性一览"}],
            "lines": ["1. Python 3.12 新特性一览"],
            "screen_index": 0,
            "screen_count": 1,
        })
        bridge.queue({"tool_calls": [
            {"tool": "take_phone"},
            {"tool": "open_app", "params": {"app": "browser"}},
            {"tool": "browser.search", "params": {"query": "Python 3.12 新特性"}},
        ], "done": True})

        user_text = "帮我在手机浏览器搜一下 Python 3.12 新特性"
        turn = c.post("/api/dsh/turn", {
            "thread_id": tid, "user_text": user_text, "thought": "想帮用户搜索",
            "doing": "用手机浏览器搜索 Python 3.12 新特性", "speech": "我搜一下",
        })
        assert turn["ok"] is True and turn["blocked"] is False and turn["unhandled"] is False
        # The planner prompt received the user's original text + the doing intent.
        assert len(bridge.calls) == 1, bridge.calls
        call = bridge.calls[0]
        assert call["model"] == "lab-p::plan-m" and call["effort"] == "high"
        assert "维护层" in call["system"]
        assert user_text in call["user"], f"user_text must be passed through to the planner: {call['user']}"
        assert "用手机浏览器搜索 Python 3.12 新特性" in call["user"]

        # Phone Runtime sidecar got only the app actions (take_phone is a maintenance tool).
        assert phone.actions() == ["open_app", "browser.search"], phone.calls
        assert all(x["actor"] == "maintenance" and x["thread_id"] == tid for x in phone.calls)
        assert phone.calls[0]["params"] == {"app": "browser"}
        assert phone.calls[1]["params"] == {"query": "Python 3.12 新特性"}

        # Tools are normalized for the plugin; phone steps surface dotted names.
        tools = turn["tools"]
        assert [t["tool"] for t in tools] == ["take_phone", "phone.open_app", "phone.browser.search"], tools
        assert all(t["ok"] is True for t in tools), tools
        assert tools[0]["observation"]
        assert tools[1]["action"] == "open_app" and tools[1]["params"] == {"app": "browser"}
        assert tools[2]["action"] == "browser.search" and tools[2]["params"] == {"query": "Python 3.12 新特性"}
        assert "已搜索" in tools[2]["observation"], tools[2]
        assert turn["planner"]["mode"] == "llm" and turn["planner"]["model"] == "lab-p/plan-m"
        assert turn["maintenance"]["planner"]["mode"] == "llm"
        assert "已搜索" in turn["world_update"] and "Python 3.12" in turn["world_update"]
        assert turn["phone"]["held"] is True
        # Non-blocked: the main AI's draft speech stays visible; observations are in world_update/tools.
        assert turn["speech"] == "我搜一下" and turn["consciousness_speech"] == "我搜一下"

        # Fallback user_text: when body.user_text is omitted, the planner gets the
        # thread's latest user_message (written by /api/dsh/prepare).
        tid2 = c.post("/api/threads", {"title": "planner 兜底"})["thread"]["id"]
        prep = c.post("/api/dsh/prepare", {"thread_id": tid2, "text": "把手机放下吧，先不看了",
                                           "idempotency_key": "zero-planner-prep-2"})
        assert prep["ok"] is True and prep["reused"] is False
        bridge.queue({"tool_calls": [{"tool": "put_phone"}], "done": True})
        t2 = c.post("/api/dsh/turn", {"thread_id": tid2, "doing": "放下手机",
                                      "thought": "先把手机放下", "speech": "好，放下手机"})
        assert t2["ok"] is True and t2["blocked"] is False
        assert len(bridge.calls) == 2, bridge.calls
        assert "把手机放下吧，先不看了" in bridge.calls[1]["user"], bridge.calls[1]["user"]
        assert [t["tool"] for t in t2["tools"]] == ["put_phone"], t2["tools"]
        assert t2["tools"][0]["ok"] is True
        assert t2["planner"]["mode"] == "llm"
        assert t2["phone"]["held"] is False
    finally:
        bridge.close()
        phone.close()


# ---------------------------------------------------------------------------
# 6. dsh_observe: turn-end hooks (on_turn_end, mind.apply_time) + idempotency
# ---------------------------------------------------------------------------

def test_dsh_observe_turn_end_hooks_idempotent(factory):
    # Start at 22:58: a 2-minute `look` via /api/dsh/turn crosses into 23:00
    # without applying mind time, so the next observe's apply_time() creates the
    # 23:00 hourly review (proof the hook ran).
    srv = factory(name="zero_observe", env=_base_env(GALAXY_CLOCK_START="2026-12-21 22:58"))
    c = srv.client
    tid = c.post("/api/threads", {"title": "DSH observe hooks"})["thread"]["id"]

    tiers0 = c.get("/api/memory/tiers")
    assert tiers0["counts"]["l1_total"] == 0 and tiers0["counts"]["l2_active"] == 0
    assert c.get("/api/mind/hourly")["count"] == 0

    prep = c.post("/api/dsh/prepare", {"thread_id": tid, "text": "今天我喜欢核桃",
                                       "idempotency_key": "zero-obs-prep-1"})
    assert prep["ok"] is True and prep["reused"] is False
    user_event_id = prep["user_event_id"]

    # ---- first observe: turn-end hooks run (non-reused path) ----
    obs = c.post("/api/dsh/observe", {
        "thread_id": tid, "text": "我也喜欢核桃，合桃的谐音梗很好玩。",
        "model": "dsh-model", "provider": "dsh", "session_id": "s-obs",
        "idempotency_key": "zero-obs-1",
        "maintenance_line": "世界变化：你拿起手机看了看。",
        "user_text": "今天我喜欢核桃",
    })
    assert obs["ok"] is True and obs["thread_id"] == tid and obs["reused"] is False
    assert obs["event_id"].startswith("evt_") and obs["action_id"].startswith("act_")
    for key in ("ok", "thread_id", "event_id", "action_id", "self_state", "event_ids", "tier", "mind"):
        assert key in obs, f"dsh_observe additive/old field missing: {key}"
    tier = obs["tier"]
    assert tier.get("ok") is True and tier.get("l1_active") == 1, tier
    assert tier.get("day") == "2026-12-21"
    assert tier.get("agent_run_id"), tier
    assert "agent_tick" not in tier, "agent_autorun=0 must not trigger runtime tick"
    mind = obs["mind"]
    assert isinstance(mind, dict) and mind.get("ok") is True and "state" in mind, mind

    tiers1 = c.get("/api/memory/tiers")["counts"]
    assert tiers1["l1_total"] == 1 and tiers1["l1_active"] == 1, tiers1
    assert c.get("/api/mind/hourly")["count"] == 0, "same-hour apply_time must not create an hourly review"

    # L1 row recorded user_text / assistant_text / maintenance_line / event ids.
    daily1 = c.get("/api/memory/daily", params={"thread_id": tid})
    l1 = daily1["l1"]
    assert len(l1) == 1, l1
    assert l1[0]["user_text"] == "今天我喜欢核桃"
    assert l1[0]["assistant_text"].startswith("我也喜欢核桃")
    assert l1[0]["maintenance_line"] == "世界变化：你拿起手机看了看。"
    assert obs["event_id"] in l1[0]["event_ids"] and user_event_id in l1[0]["event_ids"]

    evs = _events(c, tid)
    assert sum(1 for e in evs if e["topic"] == "assistant_message") == 1
    assert sum(1 for e in evs if e["topic"] == "dsh_observe") == 1
    ob_ev = next(e for e in evs if e["topic"] == "dsh_observe")
    assert ob_ev["payload"]["assistant_event_id"] == obs["event_id"]
    # With context tiers on, response event_ids merges the observed turn's events
    # (assistant, dsh_observe, user_message; maintenance_result when present).
    assert set(obs["event_ids"]) == {obs["event_id"], ob_ev["id"], user_event_id}, obs["event_ids"]

    # ---- idempotent replay: reused, no hooks, no duplicate L1/events/actions ----
    tiers_before = c.get("/api/memory/tiers")["counts"]
    hourly_before = c.get("/api/mind/hourly")["count"]
    acts_before = c.get("/api/actions", params={"thread_id": tid, "limit": 100})["count"]
    ev_total_before = c.get("/api/events", params={"limit": 1})["total"]
    replay = c.post("/api/dsh/observe", {
        "thread_id": tid, "text": "我也喜欢核桃，合桃的谐音梗很好玩。", "idempotency_key": "zero-obs-1",
    })
    assert replay["ok"] is True and replay["reused"] is True
    assert replay["event_id"] == obs["event_id"] and replay["action_id"] == obs["action_id"]
    assert c.get("/api/memory/tiers")["counts"] == tiers_before, "reused observe must not record another L1 turn"
    assert c.get("/api/mind/hourly")["count"] == hourly_before
    assert c.get("/api/actions", params={"thread_id": tid, "limit": 100})["count"] == acts_before
    assert c.get("/api/events", params={"limit": 1})["total"] == ev_total_before
    assert sum(1 for e in _events(c, tid) if e["topic"] == "assistant_message") == 1

    # ---- cross an hour via a doing turn (no mind apply_time inside dsh_turn) ----
    look = c.post("/api/dsh/turn", {"thread_id": tid, "user_text": "环顾一下",
                                    "thought": "看看周围", "doing": "环顾四周", "speech": "我看看"})
    assert look["ok"] is True and look["blocked"] is False and look["tools"], look
    look_world = look["world_update"]
    assert look_world
    assert c.get("/api/mind/hourly")["count"] == 0, "dsh_turn itself must not apply mind time"
    clock = c.get("/api/environment")["time"]
    assert clock["now"].startswith("2026-12-21 23:00"), clock

    # ---- second observe: fallbacks + L1 eviction -> L2/L3 + apply_time hourly ----
    obs2 = c.post("/api/dsh/observe", {
        "thread_id": tid, "text": "第二轮：核桃真的很好吃。", "idempotency_key": "zero-obs-2",
    })
    assert obs2["ok"] is True and obs2["reused"] is False
    tier2 = obs2["tier"]
    assert tier2.get("ok") is True and tier2.get("l1_active") == 1, tier2
    assert len(tier2.get("evicted", [])) == 1, f"L1_TURNS=1 should evict the oldest turn: {tier2}"
    assert len(tier2.get("l2_created", [])) >= 1, f"eviction should create an L2 summary: {tier2}"
    assert "agent_tick" not in tier2

    tiers2 = c.get("/api/memory/tiers")["counts"]
    assert tiers2["l1_total"] == 2 and tiers2["l1_active"] == 1, tiers2
    assert tiers2["l2_active"] >= 1 and tiers2["l3_active"] >= 1, tiers2
    daily2 = c.get("/api/memory/daily", params={"thread_id": tid})
    assert len(daily2["l1"]) == 1, daily2["l1"]
    # body user_text omitted -> fallback to the thread's latest user_message
    assert daily2["l1"][0]["user_text"] == "今天我喜欢核桃", daily2["l1"][0]
    assert daily2["l1"][0]["assistant_text"] == "第二轮：核桃真的很好吃。"
    # body maintenance_line omitted -> fallback to latest maintenance_result.world_update
    assert daily2["l1"][0]["maintenance_line"].startswith(look_world[:60]) or look_world[:60] in daily2["l1"][0]["maintenance_line"], (
        daily2["l1"][0]["maintenance_line"], look_world)
    assert daily2["l2"] and daily2["l3"], daily2

    # mind.apply_time crossed 22 -> 23 and created the 23:00 hourly review.
    hourly = c.get("/api/mind/hourly")
    assert hourly["count"] >= 1, hourly
    assert any(item["world_date"] == "2026-12-21" and int(item["hour"]) == 23 for item in hourly["items"]), hourly

    evs2 = _events(c, tid)
    assert sum(1 for e in evs2 if e["topic"] == "assistant_message") == 2
    assert sum(1 for e in evs2 if e["topic"] == "dsh_observe") == 2
    obs2_ev = next(e for e in evs2 if e["topic"] == "assistant_message" and e["id"] == obs2["event_id"])
    ob2_ev = next(e for e in evs2 if e["topic"] == "dsh_observe" and e["payload"]["assistant_event_id"] == obs2["event_id"])
    look_mr = next(e for e in evs2 if e["topic"] == "maintenance_result" and e["payload"]["doing"] == "环顾四周")
    assert set(obs2["event_ids"]) == {obs2_ev["id"], ob2_ev["id"], user_event_id, look_mr["id"]}, obs2["event_ids"]


# ---------------------------------------------------------------------------
# P0 regression guards (found during real DSH/sidecar integration)
# ---------------------------------------------------------------------------

def test_phone_action_releases_hub_lock_for_sidecar_callback_gate(factory):
    """The real sidecar enforces the phone-held gate by calling Hub /api/phone
    (and syncs /api/phone/state) *during* POST /act. maintenance_execute_locked
    must release the Hub mutex across that HTTP call; otherwise the callback
    blocks on the same recursive mutex and times out as phone_not_held."""
    import urllib.request

    calls: list[dict] = []
    hub_holder: dict[str, str] = {"url": ""}

    class CallbackPhone(BaseHTTPRequestHandler):
        def do_POST(self):  # noqa: N802
            n = int(self.headers.get("Content-Length", "0") or 0)
            body = json.loads(self.rfile.read(n) or b"{}")
            action = str(body.get("action") or "")
            calls.append({"action": action})
            if action in ("open_app", "browser.search"):
                # Call back into Hub like the real sidecar gate does (timeout 2s).
                try:
                    with urllib.request.urlopen(hub_holder["url"] + "/api/phone", timeout=2.0) as r:
                        info = json.loads(r.read().decode("utf-8"))
                    held = bool(info.get("held"))
                except Exception as exc:  # timeout or lock contention
                    held = False
                    calls[-1]["error"] = f"{type(exc).__name__}: {exc}"
                resp = ({"ok": True, "observation": "已打开浏览器", "lines": ["浏览器"]}
                        if held and action == "open_app" else
                        {"ok": True, "observation": "已搜索：10 条结果", "lines": ["1. 结果一"], "screen_title": "搜索结果"}
                        if held else
                        {"ok": False, "code": "phone_not_held", "error": "手机不在手上"})
            else:
                resp = {"ok": True, "lines": [f"{action} ok"]}
            payload = json.dumps(resp, ensure_ascii=False).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def log_message(self, *_args):
            pass

    port = find_free_port()
    phone = ThreadingHTTPServer(("127.0.0.1", port), CallbackPhone)
    threading.Thread(target=phone.serve_forever, daemon=True).start()
    bridge = _BridgeMock()
    try:
        env = _base_env(GALAXY_DSH_BRIDGE_URL=bridge.v1_url,
                        GALAXY_PHONE_RUNTIME_URL=f"http://127.0.0.1:{port}")
        srv = factory(name="zero_phone_lock", env=env)
        c = srv.client
        hub_holder["url"] = c.base_url
        c.admin_post("/api/model-assignments", {
            "bridge": {"base_url": bridge.v1_url, "enabled": True},
            "agents": {"planner": {"provider": "lab-p", "model": "plan-m", "reasoning_effort": "high"}},
        })
        bridge.queue({"tool_calls": [
            {"tool": "take_phone"},
            {"tool": "open_app", "params": {"app": "browser"}},
            {"tool": "browser.search", "params": {"query": "Python 3.12"}},
        ], "done": True})
        tid = c.post("/api/threads", {"title": "phone lock"})["thread"]["id"]
        turn = c.post("/api/dsh/turn", {
            "thread_id": tid, "user_text": "帮我用手机浏览器搜一下 Python 3.12",
            "thought": "搜一下", "doing": "用手机浏览器搜索 Python 3.12", "speech": "我搜一下",
        })
        tools = turn["tools"]
        assert [t["tool"] for t in tools] == ["take_phone", "phone.open_app", "phone.browser.search"], tools
        assert tools[1]["ok"] is True, f"sidecar callback should see held=true after take_phone; tools={tools}"
        assert tools[2]["ok"] is True, f"sidecar callback should see held=true; tools={tools}"
        assert [x["action"] for x in calls] == ["open_app", "browser.search"], calls
        assert "error" not in calls[0] and "error" not in calls[1], calls
    finally:
        try:
            phone.shutdown()
            phone.server_close()
        except Exception:
            pass
        bridge.close()


def test_env_and_runtime_reset_preserve_model_assignments(factory):
    """Resetting the layered environment (maintenance/act reset) or runtime data
    must not wipe the user's main/planner model assignments."""
    srv = factory(name="zero_reset_assignments", env=_base_env())
    c = srv.client
    saved = c.admin_post("/api/model-assignments", {
        "main": {"mode": "model", "provider": "deepseek-official", "model": "deepseek-flash",
                 "reasoning_effort": "low"},
        "agents": {"planner": {"provider": "deepseek-official", "model": "deepseek-flash",
                               "reasoning_effort": "low"}},
    })
    assert saved["assignments"]["main"]["model"] == "deepseek-flash"

    c.post("/api/maintenance/act", {"reset": True})
    after_env = c.get("/api/model-assignments")["assignments"]
    assert after_env["main"]["model"] == "deepseek-flash" and after_env["main"]["mode"] == "model"
    assert after_env["agents"]["planner"]["model"] == "deepseek-flash"

    c.admin_post("/api/maintenance/reset-runtime", {})
    after_rt = c.get("/api/model-assignments")["assignments"]
    assert after_rt["main"]["model"] == "deepseek-flash"
    assert after_rt["agents"]["planner"]["model"] == "deepseek-flash"
