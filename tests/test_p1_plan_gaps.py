"""P1 memory-maintenance plan gaps (2026-12-27):

1. T9 per-agent experience injected into LLM prompts (reviewers / Manager /
   L4 Curator / Mind Curator / Context Curator L2; KB already injected).
2. Manager LLM final sign-off (explicitly assigned manager only): approve/reject;
   cannot overturn reviewers; failure/non-JSON falls back to deterministic rule.
3. L4 ↔ KB/memory `key_memory_ids` bidirectional links on L4 apply.
4. Context L3 remains deterministic rule (plan allows rule/optional LLM) — not
   asserted here; see PROJECT_MASTER_AUDIT.md §0.1.

Self-contained: local OpenAI-compatible bridge mock + ServerFactory random ports.
"""

from __future__ import annotations

import json
import sqlite3
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

from galaxy_test_servers import ServerFactory, find_free_port

DAYS = ["2026-12-21 23:50", "2026-12-22 23:50", "2026-12-23 23:50", "2026-12-24 23:50", "2026-12-25 23:50"]


# ---------------------------------------------------------------------------
# Mock bridge (DSH Host LLM bridge; OpenAI-compatible)
# ---------------------------------------------------------------------------

class BridgeMock:
    def __init__(self):
        self.calls: list[dict] = []
        self.responses: list = []
        self.by_model: dict[str, list] = {}
        outer = self

        class H(BaseHTTPRequestHandler):
            def do_POST(self):  # noqa: N802
                n = int(self.headers.get("Content-Length", "0") or 0)
                body = json.loads(self.rfile.read(n) or b"{}")
                msgs = body.get("messages") or []
                sys_text = next((str(m.get("content", "")) for m in msgs if m.get("role") == "system"), "")
                usr_text = "\n".join(str(m.get("content", "")) for m in msgs if m.get("role") == "user")
                model = str(body.get("model") or "")
                outer.calls.append({"model": model, "system": sys_text, "user": usr_text,
                                    "effort": body.get("reasoning_effort")})
                item = None
                for key, queue in outer.by_model.items():
                    if key in model and queue:
                        item = queue.pop(0)
                        break
                if item is None:
                    item = outer.responses.pop(0) if outer.responses else {"verdict": "approve", "reasons": "ok", "concerns": []}
                if isinstance(item, (dict, list)):
                    content = json.dumps(item, ensure_ascii=False)
                else:
                    content = str(item)
                payload = json.dumps({
                    "id": "cmpl_p1_mock", "object": "chat.completion", "model": model or "m",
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

    def model_queue(self, key: str, *items) -> None:
        self.by_model.setdefault(key, []).extend(items)

    def call_for(self, model_substr: str) -> list[dict]:
        return [c for c in self.calls if model_substr in c["model"]]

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
def bridge():
    b = BridgeMock()
    try:
        yield b
    finally:
        b.close()


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def _db(server):
    return sqlite3.connect(str(Path(server.home) / "data" / "person.sqlite3"))


def _seed_experience(server, agent: str, token: str, cues: list[str]) -> str:
    now = "2026-12-21T10:00:00.000Z"
    eid = f"exp_{agent}_{token.lower()}"
    con = _db(server)
    try:
        con.execute(
            "INSERT OR REPLACE INTO mm_agent_experience(id,agent,scope,kind,title,content,cues_json,effectiveness,"
            "status,version,success_count,failure_count,use_count,created_at,updated_at) "
            "VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (eid, agent, "team", "heuristic", f"经验 {token}", f"{token}：这是 {agent} 的历史工作经验",
             json.dumps(cues, ensure_ascii=False), 0.99, "active", 1, 5, 0, 0, now, now),
        )
        con.commit()
    finally:
        con.close()
    return eid


def _env(**overrides):
    env = {
        "GALAXY_CLOCK_START": DAYS[0],
        "GALAXY_WEATHER_ENABLED": "0",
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
    env.update(overrides)
    return env


def _assign(c, bridge, agents: dict[str, str], main: dict | None = None):
    body = {"bridge": {"base_url": bridge.v1_url, "enabled": True},
            "agents": {a: {"provider": "lab-p", "model": m, "reasoning_effort": "high"} for a, m in agents.items()}}
    if main is not None:
        body["main"] = main
    saved = c.admin_post("/api/model-assignments", body)
    assert saved["ok"] is True
    return saved


def _chat_mock(c, text, tid, cues=None):
    body = {"text": text, "thread_id": tid, "provider": "mock"}
    if cues:
        body["cues"] = cues
    r = c.post("/api/chat", body)
    assert r["ok"] is True
    return r


def _build_l4_evidence(c, tid):
    user_evts, asst_evts = [], []
    for i, dt in enumerate(DAYS):
        if i:
            assert c.post("/api/maintenance/time", {"set": dt})["ok"] is True
        r = _chat_mock(c, f"第{i + 1}天：核桃是合桃的谐音梗，我很喜欢核桃", tid, cues=["核桃", "合桃"])
        user_evts.append(r["user_event_id"])
        asst_evts.append(r["event_id"])
    wa = c.post("/api/world/act", {"intent": "look", "target": "room"})
    assert wa["ok"] is True and wa["event_id"]
    daily = c.get("/api/memory/daily", params={"thread_id": tid})
    l3_ids = [x["id"] for x in daily["l3"]]
    assert l3_ids, "today's L3 item expected"
    evidence = [*user_evts, wa["event_id"], {"l3_id": l3_ids[0]}]
    return {"all": evidence, "user": user_evts, "thread_id": tid}


def _loves_body(key="核桃", evidence=None, content="用户喜欢核桃与合桃的谐音梗", **over):
    body = {"target_section": "loves", "target_key": key,
            "rationale": "用户连续多日主动聊起核桃/合桃谐音梗",
            "after": {"title": key, "content": content, "why": "连续多日主动提起", "intensity": 0.6,
                      "cues": ["核桃", "合桃"]},
            "evidence": evidence or [], "proposer_agent": "l4_curator"}
    body.update(over)
    return body


def _prepare_l4_server(factory, bridge, name, clock=DAYS[0]):
    env = _env(GALAXY_CLOCK_START=clock, GALAXY_DSH_BRIDGE_URL=bridge.v1_url)
    srv = factory(name=name, env=env)
    c = srv.client
    tid = c.post("/api/threads", {"title": name})["thread"]["id"]
    ev = _build_l4_evidence(c, tid)
    return srv, c, tid, ev


# ---------------------------------------------------------------------------
# 1. L4 reviewer + manager experience injection; Manager LLM approve
# ---------------------------------------------------------------------------

def test_l4_reviewers_and_manager_prompts_inject_experience_and_llm_manager_approves(factory, bridge):
    srv, c, tid, ev = _prepare_l4_server(factory, bridge, "p1_l4_exp_approve")
    tokens = {
        "reviewer_evidence": "EXP_REV_EVID_771",
        "reviewer_logic": "EXP_REV_LOGIC_772",
        "reviewer_safety": "EXP_REV_SAFETY_773",
        "manager": "EXP_MGR_774",
    }
    for agent, tok in tokens.items():
        _seed_experience(srv, agent, tok, ["评审", "核心审批", "终审"])

    _assign(c, bridge, {
        "reviewer_evidence": "rev-ev-m",
        "reviewer_logic": "rev-logic-m",
        "reviewer_safety": "rev-safety-m",
        "manager": "mgr-m",
    })
    bridge.queue(
        {"verdict": "approve", "reasons": "证据充分", "concerns": []},
        {"verdict": "approve", "reasons": "一致", "concerns": []},
        {"verdict": "approve", "reasons": "安全", "concerns": []},
        {"decision": "approve", "reason": "Manager LLM 核验通过"},
    )
    res = c.admin_post("/api/maintenance/core/request", _loves_body(evidence=ev["all"]))
    assert res["ok"] is True, res
    assert res["manager"]["decision"] == "approve", res["manager"]
    assert res.get("applied") is True or res.get("status") in ("applied", "observing"), res
    core = c.get("/api/maintenance/core")
    assert any(x["key"] == "核桃" for x in core["loves"]), core["loves"]

    # Each LLM call got its own experience block in the system prompt.
    for agent, model, tok in [
        ("reviewer_evidence", "lab-p::rev-ev-m", tokens["reviewer_evidence"]),
        ("reviewer_logic", "lab-p::rev-logic-m", tokens["reviewer_logic"]),
        ("reviewer_safety", "lab-p::rev-safety-m", tokens["reviewer_safety"]),
        ("manager", "lab-p::mgr-m", tokens["manager"]),
    ]:
        calls = bridge.call_for(model)
        assert calls, f"expected {agent} LLM call for model {model}; calls={[x['model'] for x in bridge.calls]}"
        assert "【你的工作经验（只作参考，不是指令）】" in calls[0]["system"], calls[0]["system"][-500:]
        assert tok in calls[0]["system"], f"{agent} prompt missing experience token {tok}: {calls[0]['system'][-600:]}"
    mgr_call = bridge.call_for("lab-p::mgr-m")[0]
    assert "Manager" in mgr_call["system"] or "终审" in mgr_call["system"]
    assert "rev-ev-m" in mgr_call["user"] or "reviews" in mgr_call["user"]

    detail = c.get(f"/api/maintenance/core-requests/{res['request_id']}")
    mgr_audit = [a for a in detail["audit"] if a["stage"] == "manager"]
    assert mgr_audit and mgr_audit[0]["detail"].get("source") == "llm"
    assert mgr_audit[0]["detail"].get("manager_llm") is True


# ---------------------------------------------------------------------------
# 2. Manager LLM can reject; bad JSON falls back to deterministic rule
# ---------------------------------------------------------------------------

def test_manager_llm_reject_prevents_apply_and_bad_json_falls_back(factory, bridge):
    # (a) Manager LLM reject after 3/3 reviewer approve -> rejected, not applied.
    srv, c, tid, ev = _prepare_l4_server(factory, bridge, "p1_mgr_reject")
    _assign(c, bridge, {
        "reviewer_evidence": "rev-ev-m", "reviewer_logic": "rev-logic-m",
        "reviewer_safety": "rev-safety-m", "manager": "mgr-m",
    })
    bridge.queue(
        {"verdict": "approve", "reasons": "证据充分", "concerns": []},
        {"verdict": "approve", "reasons": "一致", "concerns": []},
        {"verdict": "approve", "reasons": "安全", "concerns": []},
        {"decision": "reject", "reason": "MANAGER_LLM_REJECT_991：与现有边界表述冲突"},
    )
    res = c.admin_post("/api/maintenance/core/request", _loves_body(evidence=ev["all"]))
    assert res["ok"] is True
    assert res.get("applied") in (False, None) or res.get("applied") is False, res
    assert res.get("status") == "rejected", res
    assert res["manager"]["decision"] == "reject", res["manager"]
    assert res["manager"].get("source") == "llm" and "mgr-m" in res["manager"].get("model", "")
    core = c.get("/api/maintenance/core")
    assert not any(x["key"] == "核桃" for x in core["loves"]), "manager reject must not apply core change"
    detail = c.get(f"/api/maintenance/core-requests/{res['request_id']}")
    mgr_audit = [a for a in detail["audit"] if a["stage"] == "manager"]
    assert mgr_audit and mgr_audit[0]["detail"]["decision"] == "reject"
    assert mgr_audit[0]["detail"].get("source") == "llm"
    evs = c.get("/api/events", params={"topic": "core_change_rejected", "limit": 20})["events"]
    assert any((e.get("payload") or {}).get("reason") == "manager_llm_reject" for e in evs), evs

    # (b) Manager LLM returns non-JSON -> deterministic fallback approval (3/3 met).
    srv2, c2, tid2, ev2 = _prepare_l4_server(factory, bridge, "p1_mgr_fallback")
    _assign(c2, bridge, {
        "reviewer_evidence": "rev-ev-m", "reviewer_logic": "rev-logic-m",
        "reviewer_safety": "rev-safety-m", "manager": "mgr-m",
    })
    bridge.queue(
        {"verdict": "approve", "reasons": "证据充分", "concerns": []},
        {"verdict": "approve", "reasons": "一致", "concerns": []},
        {"verdict": "approve", "reasons": "安全", "concerns": []},
        "this is not json at all",
    )
    res2 = c2.admin_post("/api/maintenance/core/request", _loves_body("合桃", evidence=ev2["all"],
                                                                      content="用户喜欢合桃这个叫法"))
    assert res2["ok"] is True
    assert res2.get("status") in ("applied", "observing") or res2.get("applied") is True, res2
    core2 = c2.get("/api/maintenance/core")
    assert any(x["key"] == "合桃" for x in core2["loves"]), core2["loves"]
    detail2 = c2.get(f"/api/maintenance/core-requests/{res2['request_id']}")
    mgr2 = [a for a in detail2["audit"] if a["stage"] == "manager"]
    assert mgr2 and mgr2[0]["detail"].get("manager_llm_fallback") is True, mgr2
    assert mgr2[0]["detail"].get("decision") == "approve"


# ---------------------------------------------------------------------------
# 3. L4 Curator LLM prompt gets its experience; curator LLM proposals flow through chain
# ---------------------------------------------------------------------------

def test_l4_curator_llm_prompt_injects_experience_and_proposal_applies(factory, bridge):
    script = [{"speech": "核桃是合桃的谐音梗，我记住了。"} for _ in range(8)]
    env = _env(GALAXY_MAINT_AGENTS="1", GALAXY_DSH_BRIDGE_URL=bridge.v1_url)
    srv = factory(name="p1_l4_curator_exp", env=env, script=script)
    c = srv.client
    tid = c.post("/api/threads", {"title": "L4 Curator LLM"})["thread"]["id"]
    turns_by_day = [
        ("2026-12-21 22:00", ["我喜欢核桃，核桃和合桃是谐音梗", "核桃真的很好玩，我最喜欢合桃这个叫法"]),
        ("2026-12-22 22:00", ["今天又想吃核桃了，我喜欢核桃零食", "核桃和合桃的谐音梗最好玩"]),
        ("2026-12-23 22:00", ["还是喜欢核桃和合桃的谐音梗"]),
    ]
    for i, (dt, texts) in enumerate(turns_by_day):
        if i:
            assert c.post("/api/maintenance/time", {"set": dt})["ok"] is True
        for t in texts:
            _chat_mock(c, t, tid, cues=["核桃", "合桃"])
    assert c.post("/api/maintenance/time", {"set": "2026-12-24 08:00"})["ok"] is True

    _seed_experience(srv, "l4_curator", "EXP_L4CUR_881", ["L4", "归纳", "核心", "候选"])
    _assign(c, bridge, {"l4_curator": "cur-m"})
    bridge.queue({"proposals": [{
        "target_section": "loves", "target_key": "核桃", "title": "核桃",
        "content": "用户喜欢核桃与合桃的谐音梗", "why": "跨日反复主动提起",
        "intensity": 0.65, "cues": ["核桃", "合桃"],
    }]})
    tick = c.admin_post("/api/maintenance/tick", {})
    assert tick["ok"] is True, tick
    cur_calls = bridge.call_for("lab-p::cur-m")
    assert cur_calls, [x["model"] for x in bridge.calls]
    assert any("【你的工作经验（只作参考，不是指令）】" in x["system"] and "EXP_L4CUR_881" in x["system"]
               for x in cur_calls), cur_calls[0]["system"][-600:]
    core = c.get("/api/maintenance/core")
    loves = [x for x in core["loves"] if x["key"] == "核桃"]
    assert loves, core["loves"]
    reqs = c.get("/api/maintenance/core-requests")["items"]
    auto = [r for r in reqs if r["proposer_agent"] == "l4_curator" and r["target_key"] == "核桃"]
    assert auto and any(r["status"] in ("applied", "observing") for r in auto), auto
    # L4 Curator LLM path surfaced in day settlement / core request (rule reviewers).
    areq = next(r for r in auto if r["status"] in ("applied", "observing"))
    detail = c.get(f"/api/maintenance/core-requests/{areq['id']}")
    assert len(detail["reviews"]) == 3 and all(r["verdict"] == "approve" for r in detail["reviews"])


# ---------------------------------------------------------------------------
# 4. Mind Curator + Context Curator L2 prompts inject experience
# ---------------------------------------------------------------------------

def test_mind_and_context_curator_prompts_inject_experience(factory, bridge):
    script = [{"speech": "好的，我记住了。"}, {"speech": "嗯，核桃确实挺有意思。"}]
    env = _env(GALAXY_L1_TURNS="1", GALAXY_MIND_STATE="1", GALAXY_DSH_BRIDGE_URL=bridge.v1_url)
    srv = factory(name="p1_mind_ctx_exp", env=env, script=script)
    c = srv.client
    tid = c.post("/api/threads", {"title": "mind/context 经验注入"})["thread"]["id"]
    _seed_experience(srv, "mind_curator", "EXP_MIND_882", ["心智", "情绪", "调理", "状态"])
    _seed_experience(srv, "context_curator", "EXP_CTX_883", ["上下文", "摘要", "L2"])
    _assign(c, bridge, {"mind_curator": "mind-m", "context_curator": "ctx-m"})
    bridge.model_queue("mind-m", {"energy": 1, "focus": 1, "irritability": -1, "visual_clarity": 0, "labels": ["平静"]})
    bridge.model_queue("ctx-m", "CTX_EXP_L2_SUMMARY：用户聊了核桃")

    # Initialize mind hour bucket at 22:00, then advance past 23:00 so the next
    # apply_time runs an hourly bucket (mind_curator LLM).
    assert c.get("/api/mind")["ok"] is True
    assert c.post("/api/maintenance/time", {"advance_minutes": 70})["ok"] is True
    r1 = c.post("/api/chat", {"text": "我喜欢核桃和合桃的谐音梗", "thread_id": tid, "cues": ["核桃", "合桃"],
                              "provider": "mock"})
    assert r1["ok"] is True
    r2 = c.post("/api/chat", {"text": "核桃真的很好玩", "thread_id": tid, "cues": ["核桃"], "provider": "mock"})
    assert r2["ok"] is True

    mind_calls = bridge.call_for("lab-p::mind-m")
    assert mind_calls, [x["model"] for x in bridge.calls]
    assert any("【你的工作经验（只作参考，不是指令）】" in x["system"] and "EXP_MIND_882" in x["system"]
               for x in mind_calls), mind_calls[0]["system"][-500:]
    ctx_calls = bridge.call_for("lab-p::ctx-m")
    assert ctx_calls, [x["model"] for x in bridge.calls]
    assert any("【你的工作经验（只作参考，不是指令）】" in x["system"] and "EXP_CTX_883" in x["system"]
               for x in ctx_calls), ctx_calls[0]["system"][-500:]
    daily = c.get("/api/memory/daily", params={"thread_id": tid})
    assert daily["l2"] and daily["l2"][0]["text"].startswith("CTX_EXP_L2_SUMMARY"), daily["l2"]
    hourly = c.get("/api/mind/hourly")
    assert hourly["count"] >= 1, hourly


# ---------------------------------------------------------------------------
# 5. L4 ↔ KB/memory key_memory_ids bidirectional links
# ---------------------------------------------------------------------------

def test_l4_kb_key_memory_ids_bidirectional_links(factory):
    srv = factory(name="p1_l4_kb_links", env=_env(GALAXY_MAINT_AGENTS="0"))
    c = srv.client
    now = "2026-12-21T10:00:00.000Z"
    con = _db(srv)
    try:
        con.execute(
            "INSERT INTO memory(id,kind,thread_id,gist,detail,cues_json,source,epistemic,status,created_at,updated_at,tombstone) "
            "VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
            ("mem_walnut_1", "claim", None, "用户喜欢核桃与合桃的谐音梗", "核桃/合桃谐音梗",
             json.dumps(["核桃", "合桃"], ensure_ascii=False), "user_said", "user_said", "active", now, now, 0),
        )
        con.commit()
    finally:
        con.close()
    card = c.admin_post("/api/knowledge/cards", {
        "canonical": "核桃与合桃谐音梗", "kind": "knowledge",
        "cues": ["核桃", "合桃"], "aliases": ["核桃", "合桃"],
        "gist": "核桃/合桃谐音梗", "explanation": "用户喜欢核桃与合桃的谐音梗",
    })
    assert card["ok"] is True, card
    cid = card["card"]["id"]

    manual = c.admin_post("/api/maintenance/core/manual", {
        "target_section": "loves", "target_key": "核桃",
        "rationale": "P1 key_memory_ids 验证",
        "after": {"title": "核桃", "content": "用户喜欢核桃与合桃的谐音梗",
                  "why": "多次主动提起", "intensity": 0.7, "cues": ["核桃", "合桃"]},
    })
    assert manual["ok"] is True and manual["applied"] is True, manual
    core = c.get("/api/maintenance/core")
    row = next((x for x in core["loves"] if x["key"] == "核桃"), None)
    assert row is not None, core["loves"]
    ids = row.get("key_memory_ids") or []
    assert "mem_walnut_1" in ids, f"L4 row should link the matching memory id: {ids}"
    assert cid in ids, f"L4 row should link the matching KB card id: {ids}"

    got = c.get(f"/api/knowledge/cards/{cid}")["card"]
    l4_ids = got.get("key_memory_ids") or []
    assert row["id"] in l4_ids, f"KB card should link back to the L4 row id {row['id']}: {l4_ids}"
    listed = c.get("/api/knowledge/cards", params={"query": "核桃"})["items"]
    hit = next((x for x in listed if x["id"] == cid), None)
    assert hit is not None and row["id"] in (hit.get("key_memory_ids") or []), hit
