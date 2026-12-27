"""Maintenance-layer LLM action-translation planner (C++ maintenance layer).

The main AI (consciousness layer) has zero tools: it only emits a natural
language `doing` intent. When a `planner` model is assigned in
`/api/model-assignments`, `maintenance_execute_locked` asks that model to
translate `doing` into a linear tool plan (28 maintenance tools + Phone Runtime
actions) and executes it; the keyword rule planner remains the fallback (and
the only path for roleplay).

These tests are self-contained: a local OpenAI-compatible HTTP server stands in
for the DSH Host bridge (planner LLM) and a local HTTP server stands in for the
Phone Runtime sidecar (`POST /act`). No real model or phone sidecar is used.

Covers:
1. phone browser flow: take_phone → open_app → browser.search → open_result,
   observation/world_update, phone_action tool/trace/ledger/events metadata;
2. maintenance tools chosen by the planner (use_phone) + send_message → Outbox;
3. phone_not_held failure (no later tools executed, no fake success) and retry
   with take_phone first;
4. pacing_budget observation propagation (no bypass / no fake success);
5. sleep continuity blocked for LLM plans (same scene description/missing as the
   rule planner, no state change) and success after real prep;
6. fallback to the rule planner (unconfigured / non-JSON / HTTP error) with
   `planner_fallback` warning;
7. roleplay never calls the planner model / Phone Runtime and rolls back state;
8. planner_max_tools truncation, empty plan (reply/no-op), invalid tools fail
   safe, config defaults/clamps/env overrides, wildcard model assignment.
"""

from __future__ import annotations

import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

from galaxy_test_servers import ServerFactory, find_free_port


# ---------------------------------------------------------------------------
# Mocks
# ---------------------------------------------------------------------------

class PlannerBridgeMock:
    """OpenAI-compatible mock for the DSH Host bridge (`/v1/chat/completions`)."""

    def __init__(self):
        self.calls: list[dict] = []
        self.responses: list = []  # queued content (str/dict/list) or None → HTTP 500
        self.default = json.dumps({"tool_calls": [], "done": True, "reply": ""}, ensure_ascii=False)
        outer = self

        class H(BaseHTTPRequestHandler):
            def do_POST(self):  # noqa: N802
                n = int(self.headers.get("Content-Length", "0") or 0)
                body = json.loads(self.rfile.read(n) or b"{}")
                msgs = body.get("messages") or []
                sys_text = next((str(m.get("content", "")) for m in msgs if m.get("role") == "system"), "")
                usr_text = "\n".join(str(m.get("content", "")) for m in msgs if m.get("role") == "user")
                outer.calls.append({
                    "model": body.get("model"),
                    "system": sys_text,
                    "user": usr_text,
                    "max_tokens": body.get("max_tokens"),
                    "effort": body.get("reasoning_effort"),
                    "response_format": body.get("response_format"),
                })
                item = outer.responses.pop(0) if outer.responses else outer.default
                if item is None:
                    payload = b'{"error":{"message":"forced planner outage"}}'
                    self.send_response(500)
                else:
                    if isinstance(item, (dict, list)):
                        content = json.dumps(item, ensure_ascii=False)
                    else:
                        content = str(item)
                    payload = json.dumps({
                        "id": "cmpl_planner_mock", "object": "chat.completion",
                        "model": body.get("model", "plan-m"),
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


class PhoneRuntimeMock:
    """Mock Phone Runtime sidecar (`POST /act`); records every call."""

    def __init__(self):
        self.calls: list[dict] = []
        self.responses: dict[str, object] = {}  # action → dict | callable | list
        self.held: bool | None = None            # optional gate emulation (None = no gate)
        outer = self

        class H(BaseHTTPRequestHandler):
            def do_POST(self):  # noqa: N802
                n = int(self.headers.get("Content-Length", "0") or 0)
                body = json.loads(self.rfile.read(n) or b"{}")
                action = str(body.get("action") or "")
                outer.calls.append(body)
                if outer.held is False and body.get("actor") in ("ai", "maintenance"):
                    resp = {"ok": False, "code": "phone_not_held",
                            "error": "手机不在手上：AI 需先 take phone 后才能操作手机应用", "action": action}
                else:
                    spec = outer.responses.get(action)
                    if callable(spec):
                        resp = spec(body)
                    elif isinstance(spec, list):
                        resp = spec.pop(0) if spec else {"ok": True, "lines": [f"{action} ok"]}
                    elif isinstance(spec, dict):
                        resp = dict(spec)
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

        self.port = find_free_port()
        self.httpd = ThreadingHTTPServer(("127.0.0.1", self.port), H)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    @property
    def url(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    def set(self, action: str, response) -> None:
        self.responses[action] = response

    def actions(self) -> list[str]:
        return [str(c.get("action")) for c in self.calls]

    def close(self) -> None:
        try:
            self.httpd.shutdown()
            self.httpd.server_close()
        except Exception:
            pass


# ---------------------------------------------------------------------------
# Helpers / fixtures
# ---------------------------------------------------------------------------

@pytest.fixture(scope="module")
def factory():
    f = ServerFactory()
    try:
        yield f
    finally:
        f.close()


@pytest.fixture()
def mocks():
    bridge = PlannerBridgeMock()
    phone = PhoneRuntimeMock()
    try:
        yield bridge, phone
    finally:
        bridge.close()
        phone.close()


def _env(bridge: PlannerBridgeMock, phone: PhoneRuntimeMock, **overrides) -> dict:
    env = {
        "GALAXY_CLOCK_START": "2026-12-21 22:30",
        "GALAXY_WEATHER_ENABLED": "0",
        "GALAXY_STANDBY_SEED": "7",
        "GALAXY_STANDBY_THUNDER_PROB": "0",
        "GALAXY_STANDBY_MESSAGE_PROB": "0",
        "GALAXY_STANDBY_INSOMNIA_PROB": "0",
        "GALAXY_DSH_BRIDGE_URL": bridge.v1_url,
        "GALAXY_PHONE_RUNTIME_URL": phone.url,
    }
    env.update(overrides)
    return env


def _enable_planner(c, bridge: PlannerBridgeMock, effort: str = "high"):
    saved = c.admin_post("/api/model-assignments", {
        "bridge": {"base_url": bridge.v1_url, "enabled": True},
        "agents": {"planner": {"provider": "lab-p", "model": "plan-m", "reasoning_effort": effort}},
    })
    assert saved["assignments"]["agents"]["planner"]["model"] == "plan-m"
    assert saved["assignments"]["agents"]["planner"]["key"] == "lab-p::plan-m"
    return saved


def _disable_planner(c):
    c.admin_post("/api/model-assignments", {"agents": {"planner": {"provider": "", "model": ""}}})


def _act(c, doing: str, thread_id: str | None = None, **extra):
    body = {"doing": doing, **extra}
    if thread_id:
        body["thread_id"] = thread_id
    return c.post("/api/maintenance/act", body)


def _events(c, thread_id: str):
    return c.get("/api/events", params={"thread_id": thread_id, "limit": 200})["events"]


def _plan(*calls, reply: str = ""):
    return {"tool_calls": list(calls), "done": True, "reply": reply}


# ---------------------------------------------------------------------------
# 1. Phone browser flow: take_phone → open_app → browser.search → open_result
# ---------------------------------------------------------------------------

def test_planner_phone_browser_flow(factory, mocks):
    bridge, phone = mocks
    srv = factory(name="planner_browser", env=_env(bridge, phone))
    c = srv.client
    tid = c.post("/api/threads", {"title": "planner 浏览器"})["thread"]["id"]
    _enable_planner(c, bridge, effort="high")

    phone.set("open_app", {"ok": True, "app": "browser", "title": "手机浏览器",
                           "lines": ["输入关键词开始搜索", "搜索结果每次只显示 10 条标题"]})
    phone.set("browser.search", {
        "ok": True,
        "observation": "已搜索「Python 3.12 新特性」：共 10 条结果。",
        "query": "Python 3.12 新特性",
        "screen_title": "搜索：Python 3.12 新特性",
        "results": [{"title": "Python 3.12 新特性一览"}, {"title": "Python 3.12 发布说明"}],
        "lines": ["1. Python 3.12 新特性一览", "2. Python 3.12 发布说明"],
        "screen_index": 0,
        "screen_count": 1,
    })
    phone.set("browser.open_result", {
        "ok": True,
        "observation": "已打开第 1 条结果：Python 3.12 新特性一览。",
        "title": "Python 3.12 新特性一览",
        "screen_index": 0,
        "screen_count": 3,
        "lines": ["Python 3.12 新特性一览", "正文第一屏：更灵活的 f-string……"],
    })
    bridge.queue(_plan(
        {"tool": "take_phone"},
        {"tool": "open_app", "params": {"app": "browser"}},
        {"tool": "browser.search", "params": {"query": "Python 3.12 新特性"}},
        {"tool": "browser.open_result", "params": {"index": 1}},
    ))

    user_text = "帮我在手机浏览器搜一下 Python 3.12 新特性"
    r = _act(c, "用手机浏览器搜索 Python 3.12 新特性，并点开第 1 条结果", thread_id=tid,
             user_text=user_text)
    assert r["ok"] is True and r["blocked"] is False and r["unhandled"] is False

    # Planner call: model + reasoning effort + prompts.
    assert len(bridge.calls) == 1
    call = bridge.calls[0]
    assert call["model"] == "lab-p::plan-m" and call["effort"] == "high"
    assert call["max_tokens"] == 900
    assert "维护层" in call["system"] and "tool_calls" in call["system"] and "phone_not_held" in call["system"]
    assert "用手机浏览器搜索 Python 3.12 新特性" in call["user"]
    assert user_text in call["user"], "user_text must be passed through to the planner prompt"
    assert "take_phone" in call["user"] and "browser.open_result" in call["user"]
    assert "手机位置=desk（不在手上）" in call["user"]

    # take_phone is a maintenance tool (not a Phone Runtime call); the three app
    # operations go to the sidecar in order with actor=maintenance.
    assert phone.actions() == ["open_app", "browser.search", "browser.open_result"]
    assert all(x["actor"] == "maintenance" and x["thread_id"] == tid for x in phone.calls)
    assert phone.calls[0]["params"] == {"app": "browser"}
    assert phone.calls[1]["params"] == {"query": "Python 3.12 新特性"}
    assert phone.calls[2]["params"] == {"index": 1}

    # tools / trace exposure.
    tools = r["maintenance"]["tools"]
    assert [t["tool"] for t in tools] == ["take_phone", "phone_action", "phone_action", "phone_action"]
    phone_steps = [t for t in tools if t["tool"] == "phone_action"]
    assert [t["action"] for t in phone_steps] == ["open_app", "browser.search", "browser.open_result"]
    assert phone_steps[1]["phone_tool"] == "phone.browser.search"
    trace = r["maintenance"]["trace"]
    assert [t["tool"] for t in trace] == ["take_phone", "phone.open_app", "phone.browser.search", "phone.browser.open_result"]
    assert all(t["ok"] is True for t in trace)
    assert trace[2]["kind"] == "phone_action" and trace[2]["action"] == "browser.search"

    # Planner audit metadata.
    pm = r["maintenance"]["planner"]
    assert pm["mode"] == "llm" and pm["model"] == "lab-p/plan-m"
    assert pm["steps"] == 4 and pm["fallback"] is False and pm["ms"] >= 0

    # world_update carries the actual Phone Runtime observations / titles.
    wu = r["world_update"]
    assert "Python 3.12 新特性" in wu
    assert "已搜索" in wu and "已打开第 1 条结果" in wu
    assert "第 1/3 屏" in wu

    # The phone is now held; the environment reflects it.
    env = c.get("/api/environment")
    assert env["dynamic"]["phone"]["held"] is True

    # Action ledger + events.
    actions = c.get("/api/actions", params={"thread_id": tid, "limit": 50})["actions"]
    assert any(a["kind"] == "maintenance" and a["intent"] == "phone_action"
               and a["target"] == "browser.search" and a["status"] == "executed" for a in actions)
    assert any(a["kind"] == "world" and a["intent"] == "take" and a["target"] == "phone" for a in actions)
    evts = _events(c, tid)
    ma = [e for e in evts if e["topic"] == "maintenance_action"
          and e["payload"].get("tool") == "phone_action"]
    # /api/events is newest-first; execution order is the reverse.
    assert [e["payload"]["target"] for e in reversed(ma)] == ["open_app", "browser.search", "browser.open_result"]
    assert all(e["payload"]["ok"] is True for e in ma)
    mr = [e for e in evts if e["topic"] == "maintenance_result"]
    assert mr and mr[-1]["payload"]["planner"]["mode"] == "llm"
    assert mr[-1]["payload"]["tools"][2]["action"] == "browser.search"


# ---------------------------------------------------------------------------
# 2. Planner-chosen maintenance tools: use_phone + send_message → Outbox
# ---------------------------------------------------------------------------

def test_planner_maintenance_tools_use_phone_and_send_message(factory, mocks):
    bridge, phone = mocks
    srv = factory(name="planner_maint_tools", env=_env(bridge, phone))
    c = srv.client
    tid = c.post("/api/threads", {"title": "planner 维护工具"})["thread"]["id"]
    _enable_planner(c, bridge)

    # 看手机 → planner chooses maintenance tool `use_phone` (takes the phone and
    # updates the screen itself; no Phone Runtime call needed).
    bridge.queue(_plan({"tool": "use_phone"}))
    r1 = _act(c, "看手机", thread_id=tid)
    assert r1["ok"] is True and r1["blocked"] is False and r1["unhandled"] is False
    assert [t["tool"] for t in r1["tools"]] == ["use_phone"]
    assert r1["maintenance"]["planner"]["mode"] == "llm"
    assert "手机屏幕：主屏" in r1["world_update"] and "没有新消息" in r1["world_update"]
    assert phone.calls == []  # use_phone is handled inside the maintenance layer
    env = c.get("/api/environment")
    assert env["dynamic"]["phone"]["held"] is True
    assert env["dynamic"]["phone"]["screen"] == "home"

    # 发消息 → planner chooses maintenance tool `send_message` → Outbox enqueue.
    bridge.queue(_plan({"tool": "send_message",
                        "params": {"channel": "qq", "content": "我晚点到", "to": "小林"}}))
    r2 = _act(c, "给我发消息到qq给小林：我晚点到", thread_id=tid)
    assert r2["ok"] is True and r2["unhandled"] is False
    assert [t["tool"] for t in r2["tools"]] == ["send_message"]
    assert r2["outbox"], r2["outbox"]
    items = c.get("/api/outbox", params={"limit": 20})["items"]
    assert any(i["target"].get("channel") == "qq" and i["target"].get("to") == "小林"
               and i["content"] == "我晚点到" for i in items), items
    evts = _events(c, tid)
    assert any(e["topic"] == "outbox_enqueued" for e in evts)
    assert any(e["topic"] == "maintenance_action" and e["payload"]["tool"] == "send_message"
               and e["payload"]["ok"] is True for e in evts)
    assert len(bridge.calls) == 2
    assert all(call["model"] == "lab-p::plan-m" for call in bridge.calls)


# ---------------------------------------------------------------------------
# 3. phone_not_held: fail, do not execute later tools, then take_phone retry
# ---------------------------------------------------------------------------

def test_planner_phone_not_held_and_take_phone_retry(factory, mocks):
    bridge, phone = mocks
    srv = factory(name="planner_not_held", env=_env(bridge, phone))
    c = srv.client
    tid = c.post("/api/threads", {"title": "planner 手机门控"})["thread"]["id"]
    _enable_planner(c, bridge)

    phone.set("browser.search", {
        "ok": False, "code": "phone_not_held",
        "error": "手机不在手上：AI 需先 take phone 后才能操作手机应用",
    })
    # Missing take_phone: the sidecar rejects; the later open_app must not run.
    bridge.queue(_plan(
        {"tool": "browser.search", "params": {"query": "x"}},
        {"tool": "open_app", "params": {"app": "browser"}},
    ))
    r1 = _act(c, "在手机浏览器搜索 x", thread_id=tid)
    assert r1["ok"] is False and r1["blocked"] is False and r1["unhandled"] is False
    assert r1["maintenance"]["ok"] is False
    assert phone.actions() == ["browser.search"], "tools after a failed tool must not execute"
    ar = r1["action_results"]
    assert len(ar) == 1 and ar[0]["tool"] == "phone_action" and ar[0]["target"] == "browser.search"
    assert ar[0]["ok"] is False and ar[0]["error"].startswith("phone_not_held")
    assert "手机不在手上" in ar[0]["observation"] and "phone_not_held" in ar[0]["observation"]
    assert "take_phone" in ar[0]["observation"]
    wu = r1["world_update"]
    assert "手机不在手上" in wu and "take_phone" in wu
    trace = r1["maintenance"]["trace"]
    assert trace[-1]["tool"] == "phone.browser.search" and trace[-1]["ok"] is False
    assert trace[-1]["code"] == "phone_not_held"
    # Environment unchanged: phone is still on the desk.
    env1 = c.get("/api/environment")
    assert env1["dynamic"]["phone"]["held"] is False
    assert env1["position"]["scene"] == "home" and env1["position"]["location"] == "room"

    # Retry with take_phone first in the same plan → phone held → search succeeds.
    phone.set("browser.search", {
        "ok": True,
        "observation": "搜索完成：x 的结果",
        "lines": ["1. X 结果一", "2. X 结果二"],
        "results": [{"title": "X 结果一"}, {"title": "X 结果二"}],
    })
    bridge.queue(_plan(
        {"tool": "take_phone"},
        {"tool": "browser.search", "params": {"query": "x"}},
    ))
    r2 = _act(c, "拿起手机，在手机浏览器搜索 x", thread_id=tid)
    assert r2["ok"] is True and r2["blocked"] is False
    assert phone.actions() == ["browser.search", "browser.search"]
    assert r2["maintenance"]["trace"][0]["tool"] == "take_phone"
    assert r2["maintenance"]["trace"][1]["tool"] == "phone.browser.search"
    assert r2["maintenance"]["trace"][1]["ok"] is True
    assert "搜索完成：x 的结果" in r2["world_update"] and "X 结果一" in r2["world_update"]
    env2 = c.get("/api/environment")
    assert env2["dynamic"]["phone"]["held"] is True
    assert r2["maintenance"]["planner"]["steps"] == 2


def test_planner_phone_runtime_unreachable_fails_cleanly(factory, mocks):
    """A dead Phone Runtime sidecar fails the phone_action cleanly (no crash)."""
    bridge, phone = mocks
    dead_port = find_free_port()  # nothing listens here
    srv = factory(name="planner_phone_down", env=_env(
        bridge, phone,
        GALAXY_PHONE_RUNTIME_URL=f"http://127.0.0.1:{dead_port}",
        GALAXY_PHONE_ACTION_TIMEOUT_SEC="10",
    ))
    c = srv.client
    tid = c.post("/api/threads", {"title": "planner 手机 sidecar 离线"})["thread"]["id"]
    _enable_planner(c, bridge)
    bridge.queue(_plan(
        {"tool": "take_phone"},
        {"tool": "browser.search", "params": {"query": "x"}},
    ))
    r = _act(c, "拿起手机在浏览器搜一下 x", thread_id=tid)
    assert r["ok"] is False and r["blocked"] is False and r["unhandled"] is False
    assert phone.calls == []
    ar = r["action_results"][-1]
    assert ar["tool"] == "phone_action" and ar["target"] == "browser.search" and ar["ok"] is False
    assert "phone_runtime_unavailable" in ar["observation"]
    assert "手机运行时不可用" in ar["observation"] and "手机运行时不可用" in r["world_update"]
    assert r["maintenance"]["trace"][-1]["tool"] == "phone.browser.search"
    assert r["maintenance"]["trace"][-1]["code"] == "phone_runtime_unavailable"
    # take_phone ran before the unreachable search, so the phone is held.
    assert c.get("/api/environment")["dynamic"]["phone"]["held"] is True


# ---------------------------------------------------------------------------
# 4. pacing_budget: observation propagated, no retry, no fake success
# ---------------------------------------------------------------------------

def test_planner_pacing_budget_not_retried_or_faked(factory, mocks):
    bridge, phone = mocks
    srv = factory(name="planner_pacing", env=_env(bridge, phone))
    c = srv.client
    tid = c.post("/api/threads", {"title": "planner 观看预算"})["thread"]["id"]
    _enable_planner(c, bridge)

    phone.set("open_app", {"ok": True, "app": "bilibili", "title": "哔哩哔哩", "lines": ["推荐：测试视频"]})
    phone.set("bili.open_video", {"ok": True, "bvid": "BV1test", "title": "测试视频", "position_sec": 0,
                                  "duration_sec": 120,
                                  "lines": ["▶ 测试视频 00:00/02:00"]})
    phone.set("bili.watch_step", {
        "ok": False, "code": "pacing_budget",
        "error": "防秒看限制：按 1.0x 速度还需现实等待约 12 秒才能继续观看（维护层严格按时长推进）",
        "required_wait_sec": 12, "position_sec": 10, "duration_sec": 120, "budget_sec": 0,
        "lines": ["⏸ 00:10/02:00 播放预算已用完", "防秒看：还需现实等待约 12 秒"],
    })
    phone.set("bili.feed_next", {"ok": True, "title": "下一个视频", "lines": ["推荐：下一个视频"]})
    bridge.queue(_plan(
        {"tool": "take_phone"},
        {"tool": "open_app", "params": {"app": "bilibili"}},
        {"tool": "bili.open_video", "params": {"bvid": "BV1test"}},
        {"tool": "bili.watch_step", "params": {"seconds": 10}},
        {"tool": "bili.feed_next"},
    ))

    r = _act(c, "打开 B 站刷视频看 10 秒", thread_id=tid)
    assert r["ok"] is False and r["blocked"] is False
    # watch_step failed → the trailing feed_next must not execute.
    assert phone.actions() == ["open_app", "bili.open_video", "bili.watch_step"]
    assert phone.calls[2]["params"] == {"seconds": 10}
    ar = r["action_results"]
    assert len(ar) == 4, "only the four executed steps are recorded"
    last = ar[-1]
    assert last["tool"] == "phone_action" and last["target"] == "bili.watch_step" and last["ok"] is False
    assert "pacing_budget" in last["error"]
    obs = last["observation"]
    assert "观看预算不足" in obs and "不能秒看" in obs and "12" in obs and "pacing_budget" in obs
    wu = r["world_update"]
    assert "观看预算不足" in wu and "不能秒看" in wu and "12" in wu
    assert "已看完" not in wu and "播放完成" not in wu
    trace = r["maintenance"]["trace"]
    assert trace[-1]["tool"] == "phone.bili.watch_step" and trace[-1]["ok"] is False
    assert trace[-1]["code"] == "pacing_budget"
    assert r["maintenance"]["planner"]["steps"] == 5


# ---------------------------------------------------------------------------
# 5. Sleep continuity: LLM-planned sleep is blocked at the door, succeeds after prep
# ---------------------------------------------------------------------------

def test_planner_sleep_continuity_blocked_and_then_succeeds(factory, mocks):
    bridge, phone = mocks
    srv = factory(name="planner_sleep", env=_env(bridge, phone))
    c = srv.client
    tid = c.post("/api/threads", {"title": "planner 睡觉连续性"})["thread"]["id"]

    # Prep via the rule planner BEFORE enabling the planner: wear shoes at the door.
    prep = _act(c, "穿鞋", thread_id=tid)
    assert prep["ok"] is True and [t["tool"] for t in prep["tools"]] == ["move_to", "put_on_shoes"]
    assert bridge.calls == [], "planner must not be called when no planner model is assigned"
    env0 = c.get("/api/environment")
    assert env0["position"]["location"] == "door" and env0["dynamic"]["body"]["shoes_on"] is True
    time_before = env0["time"]["now"]
    pos_before = env0["position"]
    body_before = env0["dynamic"]["body"]

    # Enable the planner and let it emit sleep directly at the door.
    _enable_planner(c, bridge)
    bridge.queue(_plan({"tool": "sleep"}))
    r1 = _act(c, "睡觉", thread_id=tid)
    assert r1["ok"] is False and r1["blocked"] is True and r1["unhandled"] is False
    assert r1["missing"] == ["换鞋", "洗脸", "刷牙", "走到卧室床边"], r1["missing"]
    desc = r1["scene_description"]
    assert "还没换鞋、洗脸刷牙、走进卧室" in desc
    assert "玄关/门口" in desc
    assert "不能直接躺下睡觉" in desc
    assert r1["world_update"] == desc
    assert r1["tools"] == [] and r1["actions"] == []
    assert len(r1["action_results"]) == 1 and r1["action_results"][0]["status"] == "blocked"
    assert "maintenance_blocked" in r1["warnings"]
    pm = r1["maintenance"]["planner"]
    assert pm["mode"] == "llm" and pm["fallback"] is False and pm["steps"] == 1
    assert len(bridge.calls) == 1 and phone.calls == []

    # Nothing changed: same position/time/body, still not in bed, no sleep action.
    env1 = c.get("/api/environment")
    assert env1["position"] == pos_before
    assert env1["time"]["now"] == time_before
    assert env1["dynamic"]["body"] == body_before
    assert env1["dynamic"]["body"]["in_bed"] is False and env1["dynamic"]["body"]["asleep"] is False
    evts = _events(c, tid)
    blocked_mrs = [e for e in evts if e["topic"] == "maintenance_result" and e["payload"].get("blocked") is True]
    assert blocked_mrs, "a blocked maintenance_result event must be written"
    assert blocked_mrs[0]["payload"]["missing"] == r1["missing"]
    assert blocked_mrs[0]["payload"]["planner"]["mode"] == "llm"
    assert blocked_mrs[0]["payload"]["planner"]["fallback"] is False
    assert not any(e["topic"] == "maintenance_action" and e["payload"].get("tool") == "sleep" for e in evts)
    tl = c.get("/api/timeline", params={"thread_id": tid, "limit": 100})["items"]
    assert any(e["topic"] == "maintenance_result" and e["epistemic"] == "pending" for e in tl)

    # Complete the real prep via the rule planner (disable planner first).
    _disable_planner(c)
    for doing in ("换鞋", "洗脸", "刷牙", "去卧室"):
        res = _act(c, doing, thread_id=tid)
        assert res["ok"] is True and res["blocked"] is False, (doing, res)
    env2 = c.get("/api/environment")
    b = env2["dynamic"]["body"]
    assert env2["position"]["location"] == "bedroom"
    assert b["shoes_on"] is False and b["face_washed"] is True and b["teeth_brushed"] is True
    assert b["door_open"] is False and b["in_bed"] is False
    assert env2["time"]["now"] == "2026-12-21 22:50"

    # Re-enable the planner: now [sleep] passes the same precheck and runs standby.
    _enable_planner(c, bridge)
    bridge.queue(_plan({"tool": "sleep"}, reply="晚安"))
    r2 = _act(c, "睡觉", thread_id=tid)
    assert r2["ok"] is True and r2["blocked"] is False and r2["unhandled"] is False
    assert [t["tool"] for t in r2["tools"]] == ["sleep"]
    assert r2["maintenance"]["planner"]["mode"] == "llm"
    assert r2["sleep"]["ran"] is True and r2["sleep"]["quality"] == "morning"
    assert r2["sleep"]["from"] == "2026-12-21 22:50"
    assert r2["sleep"]["sleep_minutes"] == 490
    env3 = c.get("/api/environment")
    assert env3["time"]["now"].endswith("07:00")
    assert env3["sleep"]["last"]["awake_reason"] == "morning"
    assert env3["dynamic"]["body"]["in_bed"] is False and env3["dynamic"]["body"]["asleep"] is False
    assert len(bridge.calls) == 2 and phone.calls == []
    evts3 = _events(c, tid)
    assert any(e["topic"] == "maintenance_action" and e["payload"].get("tool") == "sleep"
               and e["payload"]["ok"] is True for e in evts3)


# ---------------------------------------------------------------------------
# 6. Fallback to the rule planner (unconfigured / non-JSON / HTTP failure)
# ---------------------------------------------------------------------------

def test_planner_fallback_to_rule_planner(factory, mocks):
    bridge, phone = mocks
    srv = factory(name="planner_fallback", env=_env(bridge, phone))
    c = srv.client
    tid = c.post("/api/threads", {"title": "planner 回退"})["thread"]["id"]

    # No planner model assigned → 100% old rule planner; bridge never called.
    r0 = _act(c, "看手机", thread_id=tid)
    assert r0["ok"] is True and [t["tool"] for t in r0["tools"]] == ["use_phone"]
    assert r0["maintenance"]["planner"] == {"mode": "rule", "model": "", "ms": 0.0, "steps": 1, "fallback": False}
    assert bridge.calls == [] and phone.calls == []
    assert c.get("/api/environment")["dynamic"]["phone"]["held"] is True

    _enable_planner(c, bridge)

    # Non-JSON planner output → warning + full rule-planner fallback (take_phone).
    bridge.queue("definitely not json")
    r1 = _act(c, "拿起手机", thread_id=tid)
    assert r1["ok"] is True and "planner_fallback" in r1["warnings"], r1["warnings"]
    assert [t["tool"] for t in r1["tools"]] == ["take_phone"]
    pm1 = r1["maintenance"]["planner"]
    assert pm1["mode"] == "rule" and pm1["fallback"] is True and pm1["model"] == "lab-p/plan-m"
    assert pm1["error"] and pm1["steps"] == 1
    assert len(bridge.calls) == 1
    assert c.get("/api/environment")["dynamic"]["phone"]["held"] is True

    # HTTP 500 from the planner bridge → warning + rule fallback (put_phone).
    bridge.queue(None)
    r2 = _act(c, "放下手机", thread_id=tid)
    assert r2["ok"] is True and "planner_fallback" in r2["warnings"], r2["warnings"]
    assert [t["tool"] for t in r2["tools"]] == ["put_phone"]
    assert r2["maintenance"]["planner"]["fallback"] is True
    assert len(bridge.calls) == 2
    assert c.get("/api/environment")["dynamic"]["phone"]["held"] is False

    # Malformed tool_calls (not a list) → fallback + rule look.
    bridge.queue({"tool_calls": "not-a-list", "done": True})
    r3 = _act(c, "环顾四周", thread_id=tid)
    assert r3["ok"] is True and "planner_fallback" in r3["warnings"], r3["warnings"]
    assert [t["tool"] for t in r3["tools"]] == ["look"]
    assert r3["maintenance"]["planner"]["fallback"] is True
    assert len(bridge.calls) == 3
    # Fallback events still carry the planner audit block (mode rule / fallback).
    evts = _events(c, tid)
    mrs = [e for e in evts if e["topic"] == "maintenance_result"]
    assert any(e["payload"].get("planner", {}).get("fallback") is True for e in mrs)


# ---------------------------------------------------------------------------
# 7. Roleplay never calls the planner model / Phone Runtime
# ---------------------------------------------------------------------------

def test_roleplay_skips_planner_and_rolls_back_environment(factory, mocks):
    bridge, phone = mocks
    srv = factory(name="planner_roleplay", env=_env(bridge, phone))
    c = srv.client
    tid = c.post("/api/threads", {"title": "planner 角色扮演"})["thread"]["id"]
    _enable_planner(c, bridge)
    # Queue a plan that would call the Phone Runtime if the LLM planner ran.
    bridge.queue(_plan(
        {"tool": "take_phone"},
        {"tool": "open_app", "params": {"app": "browser"}},
        {"tool": "browser.search", "params": {"query": "x"}},
    ))

    before = c.get("/api/environment")
    r = _act(c, "拿起手机", thread_id=tid, roleplay=True)
    assert r["blocked"] is False and r["ok"] is True
    assert r["maintenance"]["simulated"] is True
    assert [t["tool"] for t in r["tools"]] == ["take_phone"]
    assert all(a.get("simulated") is True for a in r["actions"])
    assert r["maintenance"]["planner"]["mode"] == "rule"
    assert bridge.calls == [], "roleplay must not call the planner LLM"
    assert len(bridge.responses) == 1, "queued planner response must stay untouched"
    assert phone.calls == [], "roleplay must not touch the real Phone Runtime"

    after = c.get("/api/environment")
    assert after["position"] == before["position"]
    assert after["time"]["now"] == before["time"]["now"]
    assert after["dynamic"]["body"] == before["dynamic"]["body"]
    assert after["dynamic"]["phone"]["held"] is False
    assert after["dynamic"]["phone"]["screen"] == before["dynamic"]["phone"]["screen"]
    assert after["sleep"] == before["sleep"]
    assert c.get("/api/outbox", params={"limit": 20})["items"] == []


# ---------------------------------------------------------------------------
# 8. planner_max_tools, empty plan, invalid tools, config & model assignment
# ---------------------------------------------------------------------------

def test_planner_max_tools_truncation_and_env_override(factory, mocks):
    bridge, phone = mocks
    # Default max = 8: 12 planned looks → only the first 8 execute (+ warning).
    srv = factory(name="planner_max_default", env=_env(bridge, phone))
    c = srv.client
    _enable_planner(c, bridge)
    bridge.queue(_plan(*[{"tool": "look"} for _ in range(12)]))
    r = _act(c, "环顾四周")
    assert r["ok"] is True and r["unhandled"] is False
    assert len(r["tools"]) == 8 and [t["tool"] for t in r["tools"]] == ["look"] * 8
    assert len(r["actions"]) == 8
    assert "planner_truncated" in r["warnings"]
    assert r["maintenance"]["planner"]["steps"] == 8
    # 8 × look (2 min each) = 16 min → 22:30 + 16 = 22:46.
    assert c.get("/api/environment")["time"]["now"] == "2026-12-21 22:46"

    # Env override max = 2: 3 planned looks → only 2 execute.
    bridge2, phone2 = PlannerBridgeMock(), PhoneRuntimeMock()
    try:
        srv2 = factory(name="planner_max_2", env=_env(bridge2, phone2, GALAXY_PLANNER_MAX_TOOLS="2"))
        c2 = srv2.client
        _enable_planner(c2, bridge2)
        bridge2.queue(_plan({"tool": "look"}, {"tool": "look"}, {"tool": "look"}))
        r2 = _act(c2, "环顾四周")
        assert len(r2["tools"]) == 2 and len(r2["actions"]) == 2
        assert "planner_truncated" in r2["warnings"]
        assert c2.get("/api/environment")["time"]["now"] == "2026-12-21 22:34"
    finally:
        bridge2.close()
        phone2.close()


def test_planner_empty_plan_and_invalid_tools_fail_safe(factory, mocks):
    bridge, phone = mocks
    srv = factory(name="planner_empty_invalid", env=_env(bridge, phone))
    c = srv.client
    tid = c.post("/api/threads", {"title": "planner 空计划/非法工具"})["thread"]["id"]
    _enable_planner(c, bridge)
    before = c.get("/api/environment")

    # Valid JSON with an empty tool_calls list → no tool, no state change, reply used.
    bridge.queue(_plan(reply="只是回答，不需要动"))
    r1 = _act(c, "回答用户的问题", thread_id=tid)
    assert r1["ok"] is True and r1["blocked"] is False and r1["unhandled"] is False
    assert r1["tools"] == [] and r1["actions"] == []
    assert r1["world_update"] == "只是回答，不需要动"
    assert r1["maintenance"]["planner"]["mode"] == "llm" and r1["maintenance"]["planner"]["steps"] == 0
    assert r1["maintenance"]["trace"] == []
    after1 = c.get("/api/environment")
    assert after1["position"] == before["position"] and after1["time"]["now"] == before["time"]["now"]
    # maintenance_result is still written for an empty plan (unhandled=false, tools=[]).
    mr1 = [e for e in _events(c, tid) if e["topic"] == "maintenance_result"][0]
    assert mr1["payload"]["unhandled"] is False and mr1["payload"]["blocked"] is False
    assert mr1["payload"]["tools"] == [] and mr1["payload"]["planner"]["steps"] == 0
    assert mr1["payload"]["world_update"] == "只是回答，不需要动"

    # Empty plan without reply → neutral note, still success.
    bridge.queue(_plan(reply=""))
    r2 = _act(c, "发呆", thread_id=tid)
    assert r2["ok"] is True and r2["tools"] == [] and r2["actions"] == []
    assert r2["world_update"] == "没有需要执行的动作，环境保持不变。"
    assert c.get("/api/environment")["time"]["now"] == before["time"]["now"]

    # Only out-of-whitelist tools → fail safe: unhandled, nothing executed.
    bridge.queue(_plan(
        {"tool": "rm_rf", "params": {"path": "/"}},
        {"tool": "tool.exec", "params": {"cmd": "echo hi"}},
    ))
    r3 = _act(c, "把书变成蝴蝶", thread_id=tid)
    assert r3["ok"] is False and r3["unhandled"] is True and r3["blocked"] is False
    assert r3["tools"] == [] and r3["actions"] == []
    assert "planner_invalid_tools" in r3["warnings"]
    assert "planner_invalid_tool:rm_rf" in r3["warnings"]
    assert "planner_invalid_tool:tool.exec" in r3["warnings"]
    assert "维护层 planner 没有给出可执行的合法工具" in r3["world_update"]
    assert "环境保持不变" in r3["world_update"]
    assert "维护层没有匹配到" not in r3["world_update"], "LLM path must not fall through to the rule planner"
    assert r3["maintenance"]["planner"]["mode"] == "llm" and r3["maintenance"]["planner"]["steps"] == 0
    assert phone.calls == []
    after3 = c.get("/api/environment")
    assert after3["position"] == before["position"] and after3["time"]["now"] == before["time"]["now"]

    # Mixed invalid + valid + malformed params: valid call executes; invalid skipped.
    bridge.queue(_plan(
        {"tool": "bogus_tool", "params": {}},
        {"tool": "take_phone", "params": "not-an-object"},
        {"tool": "look", "params": {}},
    ))
    r4 = _act(c, "环顾四周", thread_id=tid)
    assert r4["ok"] is True
    assert [t["tool"] for t in r4["tools"]] == ["look"]
    assert "planner_invalid_tool:bogus_tool" in r4["warnings"]
    assert "planner_invalid_tool:take_phone" in r4["warnings"]
    assert r4["maintenance"]["planner"]["steps"] == 1
    # take_phone was rejected (malformed params), so the phone is still on the desk.
    assert c.get("/api/environment")["dynamic"]["phone"]["held"] is False


def test_planner_config_defaults_clamps_env_and_model_assignment(factory, mocks):
    bridge, phone = mocks
    # Defaults (planner unconfigured, standard sidecar URL / limits). No
    # GALAXY_PHONE_RUNTIME_URL override here so the built-in default is visible.
    srv = factory(name="planner_cfg_defaults", env={"GALAXY_WEATHER_ENABLED": "0"})
    c = srv.client
    cfg = c.get("/api/config")
    assert cfg["planner"] == {"max_tools": 8, "timeout_sec": 40.0}
    assert cfg["phone_runtime"] == {"url": "http://127.0.0.1:18094", "action_timeout_sec": 120.0}
    ma = c.get("/api/model-assignments")["assignments"]
    assert ma["agents"]["planner"] == {"provider": "", "model": "", "key": "", "reasoning_effort": ""}
    # Standalone/direct-provider default: the legacy DSH Host bridge is disabled
    # unless explicitly enabled via /api/model-assignments/bridge (DSH deployments
    # auto-register it). Direct provider catalogs are configured via /api/model-providers.
    assert ma["bridge"]["enabled"] is False

    # Wildcard "*" reaches the new planner role; per-agent assignment overrides it.
    saved = c.admin_post("/api/model-assignments", {
        "agents": {"*": {"provider": "wild-p", "model": "wild-m", "reasoning_effort": "low"}},
    })
    assert saved["assignments"]["agents"]["planner"]["model"] == "wild-m"
    assert saved["assignments"]["agents"]["planner"]["reasoning_effort"] == "low"
    saved = c.admin_post("/api/model-assignments", {
        "agents": {"planner": {"provider": "lab-p", "model": "plan-m", "reasoning_effort": "high"}},
    })
    assert saved["assignments"]["agents"]["planner"]["key"] == "lab-p::plan-m"
    assert saved["assignments"]["agents"]["planner"]["reasoning_effort"] == "high"
    assert saved["assignments"]["agents"]["manager"]["model"] == "wild-m"

    # Env overrides + clamps: max_tools 99→16, planner timeout 1→5,
    # phone timeout 999→300, trailing slash stripped from the sidecar URL.
    bridge2, phone2 = PlannerBridgeMock(), PhoneRuntimeMock()
    try:
        srv2 = factory(name="planner_cfg_clamps", env=_env(
            bridge2, phone2,
            GALAXY_PLANNER_MAX_TOOLS="99",
            GALAXY_PLANNER_TIMEOUT_SEC="1",
            GALAXY_PHONE_ACTION_TIMEOUT_SEC="999",
            GALAXY_PHONE_RUNTIME_URL="http://127.0.0.1:19999/",
        ))
        c2 = srv2.client
        cfg2 = c2.get("/api/config")
        assert cfg2["planner"] == {"max_tools": 16, "timeout_sec": 5.0}
        assert cfg2["phone_runtime"] == {"url": "http://127.0.0.1:19999", "action_timeout_sec": 300.0}
    finally:
        bridge2.close()
        phone2.close()

    # Low clamp: max_tools 0→1, planner timeout 999→120, phone timeout 1→10.
    bridge3, phone3 = PlannerBridgeMock(), PhoneRuntimeMock()
    try:
        srv3 = factory(name="planner_cfg_low_clamps", env=_env(
            bridge3, phone3,
            GALAXY_PLANNER_MAX_TOOLS="0",
            GALAXY_PLANNER_TIMEOUT_SEC="999",
            GALAXY_PHONE_ACTION_TIMEOUT_SEC="1",
        ))
        cfg3 = srv3.client.get("/api/config")
        assert cfg3["planner"] == {"max_tools": 1, "timeout_sec": 120.0}
        assert cfg3["phone_runtime"]["action_timeout_sec"] == 10.0
    finally:
        bridge3.close()
        phone3.close()
