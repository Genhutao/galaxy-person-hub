"""Model assignment routing (main AI + maintenance agents via DSH Host bridge) and
clean-panel runtime reset.

Uses an OpenAI-compatible mock HTTP server in place of the DSH Host bridge
(`/v1/chat/completions`) and verifies Hub actually calls the per-role configured
models, records model names in runs/reviews, falls back / fails closed safely,
and that reset-runtime clears test data while preserving model settings.
"""

from __future__ import annotations

import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

from galaxy_test_servers import ServerFactory, find_free_port

DAYS = ["2026-12-21 23:50", "2026-12-22 23:50", "2026-12-23 23:50", "2026-12-24 23:50", "2026-12-25 23:50"]


class BridgeMock:
    def __init__(self):
        self.calls: list[dict] = []
        outer = self

        class H(BaseHTTPRequestHandler):
            def do_POST(self):  # noqa: N802
                n = int(self.headers.get("Content-Length", "0") or 0)
                body = json.loads(self.rfile.read(n) or b"{}")
                model = str(body.get("model", ""))
                msgs = body.get("messages") or []
                sys = next((m.get("content", "") for m in msgs if m.get("role") == "system"), "")
                eff = body.get("reasoning_effort")
                outer.calls.append({"model": model, "system": sys, "max_tokens": body.get("max_tokens"), "effort": eff})
                if model.endswith("fail-model"):
                    payload = b'{"error":{"message":"forced model outage"}}'
                    self.send_response(500)
                else:
                    if sys.startswith("你是上下文维护"):
                        content = "LLM总结：用户喜欢核桃与谐音梗"
                    elif sys.startswith("你是知识库归纳"):
                        content = json.dumps({"canonical": "LLM核桃卡", "cues": ["核桃"], "aliases": ["合桃"],
                                              "context": "测试语境", "explanation": "LLM 生成的核桃解释",
                                              "sensitivity": "normal", "importance": 0.85, "relations": []},
                                             ensure_ascii=False)
                    elif sys.startswith("你是独立核心评审 R1"):
                        content = '{"verdict":"approve","reasons":"R1 LLM 证据核实通过","concerns":[]}'
                    elif sys.startswith("你是独立核心评审 R2"):
                        content = '{"verdict":"approve","reasons":"R2 LLM 一致性通过","concerns":[]}'
                    elif sys.startswith("你是独立核心评审 R3"):
                        content = '{"verdict":"approve","reasons":"R3 LLM 安全通过","concerns":[]}'
                    elif sys.startswith("你是维护层 Manager"):
                        content = '{"decision":"dispatch","to_agent":"kb_ingestion","action":"kb_ingest_text","reason":"Manager LLM 判定归纳"}'
                    else:
                        content = json.dumps({"speech": f"主模型[{model}]回复：我记得核桃", "actions": [], "memory_writes": []},
                                             ensure_ascii=False)
                    payload = json.dumps({
                        "id": "cmpl_mock", "object": "chat.completion",
                        "model": model,
                        "galaxy_reasoning": {"requested": eff, "applied": eff, "note": None} if eff else None,
                        "choices": [{"index": 0, "message": {"role": "assistant", "content": content}, "finish_reason": "stop"}],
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
    def v1_url(self):
        return f"http://127.0.0.1:{self.port}/v1"

    def close(self):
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


def _build_evidence(c, tid):
    user_evts, asst_evts = [], []
    for i, dt in enumerate(DAYS):
        if i:
            c.post("/api/maintenance/time", {"set": dt})
        r = c.post("/api/chat", {"text": f"第{i+1}天我喜欢核桃，核桃谐音梗很好玩", "thread_id": tid,
                                 "cues": ["核桃", "合桃"], "provider": "mock"})
        user_evts.append(r["user_event_id"])
        asst_evts.append(r["event_id"])
    wa = c.post("/api/world/act", {"intent": "look", "target": "room"})
    daily = c.get("/api/memory/daily", params={"thread_id": tid})
    l3ids = [x["id"] for x in daily["l3"]]
    evidence = [*user_evts, wa["event_id"]] + ([{"l3_id": l3ids[0]}] if l3ids else [])
    return {"evidence": evidence, "assistant": asst_evts, "user": user_evts}


def test_model_assignment_main_and_agents_and_reset_clean_panel(factory):
    bm = BridgeMock()
    try:
        env = {
            "GALAXY_CLOCK_START": DAYS[0], "GALAXY_WEATHER_ENABLED": "0",
            "GALAXY_STANDBY_SEED": "7", "GALAXY_STANDBY_THUNDER_PROB": "0",
            "GALAXY_STANDBY_MESSAGE_PROB": "0", "GALAXY_STANDBY_INSOMNIA_PROB": "0",
            "GALAXY_MEMORY_MAINTENANCE": "1", "GALAXY_KB_HYBRID": "1", "GALAXY_KB_VECTORS": "0",
            "GALAXY_CONTEXT_TIERS": "1", "GALAXY_L1_TURNS": "1", "GALAXY_L1_CHARS": "3000",
            "GALAXY_MAINT_AGENTS": "1", "GALAXY_AGENT_AUTORUN": "0",
            "GALAXY_CORE_AUTO_APPROVAL": "1", "GALAXY_MIND_STATE": "1",
            "GALAXY_DSH_BRIDGE_URL": bm.v1_url,
            "GALAXY_UPSTREAM_MAX_TOKENS": "1200",
        }
        srv = factory(name="model_assign", env=env, script=[{"speech": "默认脚本回应"}])
        c = srv.client

        # Defaults: no model overrides, agents on rule engine.
        cur = c.get("/api/model-assignments")
        assert cur["ok"] is True and cur["assignments"]["main"]["mode"] == "auto"
        assert cur["assignments"]["agents"]["kb_ingestion"]["model"] == ""

        # Admin gate: without X-Galaxy-Admin model writes are refused.
        assert c.post_response("/api/model-assignments", {"main": {"mode": "model"}}).status == 403
        assert c.post_response("/api/maintenance/reset-runtime", {}).status == 403

        # Save main model + KB/context models.
        saved = c.admin_post("/api/model-assignments", {
            "bridge": {"base_url": bm.v1_url, "enabled": True},
            "main": {"mode": "model", "provider": "deepseek-official", "model": "main-x"},
            "agents": {
                "context_curator": {"provider": "lab-p", "model": "ctx-m"},
                "kb_ingestion": {"provider": "lab-p", "model": "kb-m"},
            },
        })
        assert saved["ok"] is True and saved["assignments"]["main"]["key"] == "deepseek-official::main-x"
        assert c.get("/api/model-assignments")["assignments"]["main"]["model"] == "main-x"

        # 1) Main AI uses assigned model via bridge when provider=auto.
        tid = c.post("/api/threads", {"title": "模型路由"})["thread"]["id"]
        r1 = c.post("/api/chat", {"text": "我喜欢核桃", "thread_id": tid, "cues": ["核桃"], "provider": "auto",
                                  "include_prompt": True})
        assert r1["ok"] is True
        assert r1["provider"]["mode"] == "dsh_bridge" and r1["provider"]["model"] == "deepseek-official::main-x", r1["provider"]
        assert any(call["model"] == "deepseek-official::main-x" for call in bm.calls)
        assert "主模型[deepseek-official::main-x]回复" in r1["speech"]

        # Explicit provider=mock still overrides main assignment (backward compatible).
        bm.calls.clear()
        r2 = c.post("/api/chat", {"text": "第二次聊核桃", "thread_id": tid, "provider": "mock"})
        assert r2["ok"] is True and r2["context_tiers"]["l2_created"]
        assert not [call for call in bm.calls if call["model"] == "deepseek-official::main-x"]
        # L2 was evicted in turn 2 -> context_curator assigned model used for L2 summary.
        assert any(call["model"] == "lab-p::ctx-m" for call in bm.calls), [c["model"] for c in bm.calls]
        daily = c.get("/api/memory/daily", params={"thread_id": tid})
        assert daily["l2"] and daily["l2"][0]["text"].startswith("LLM总结"), daily["l2"]
        assert len(daily["l2"][0]["text"]) <= 80

        # 2) KB ingestion agent uses assigned kb_ingestion model + records model in run.
        req = c.admin_post("/api/maintenance/board", {
            "kind": "request", "from_agent": "context_curator", "to_agent": "kb_ingestion",
            "subject": "归纳核桃", "payload": {"text": "核桃是合桃的谐音梗，用户喜欢", "cues": ["核桃"]},
            "evidence": ["evt_seed"]})
        assert req["board"]["status"] == "done"
        cards = c.get("/api/knowledge/cards")["items"]
        assert any(x["canonical"] == "LLM核桃卡" for x in cards), [x["canonical"] for x in cards]
        runs = c.get("/api/maintenance/runs")["items"]
        kb_runs = [x for x in runs if x["agent"] == "kb_ingestion"]
        assert kb_runs and kb_runs[0]["model"] == "lab-p/kb-m", [(x["agent"], x["model"]) for x in runs]

        # 3) Reviewer models via bridge: assign R1/R2/R3 models -> reviews carry those model names.
        for rid, mdl in (("reviewer_evidence", "rev-ev"), ("reviewer_logic", "rev-log"), ("reviewer_safety", "rev-saf")):
            c.admin_post("/api/model-assignments", {"agents": {rid: {"provider": "lab-p", "model": mdl}}})
        ev = _build_evidence(c, tid)
        res = c.admin_post("/api/maintenance/core/request", {
            "target_section": "loves", "target_key": "核桃", "rationale": "多日明确喜欢",
            "after": {"title": "核桃", "content": "用户喜欢核桃谐音梗", "why": "跨日证据", "intensity": 0.6, "cues": ["核桃"]},
            "evidence": ev["evidence"], "proposer_agent": "l4_curator"})
        assert res["applied"] is True, res.get("reasons")
        assert all(r["model"].startswith("lab-p/") for r in res["reviews"]), [(r["reviewer"], r["model"]) for r in res["reviews"]]
        assert all(r["evidence_check"].get("llm_verdict") == "approve" for r in res["reviews"])

        # 4) Fail-closed when an assigned reviewer model is down (next world day so cooldown passes).
        c.admin_post("/api/model-assignments", {"agents": {"reviewer_safety": {"provider": "lab-p", "model": "fail-model"}}})
        c.post("/api/maintenance/time", {"set": "2026-12-26 10:00"})
        res_bad = c.admin_post("/api/maintenance/core/request", {
            "target_section": "loves", "target_key": "栗子", "rationale": "测试评审失败关闭",
            "after": {"title": "栗子", "content": "用户喜欢栗子的另一句话", "why": "跨日证据", "intensity": 0.6, "cues": ["栗子"]},
            "evidence": ev["evidence"], "proposer_agent": "l4_curator"})
        # Hard gate daily/weekly allows another day (day 26 vs day 25).
        assert res_bad["applied"] is False, res_bad
        saf = [r for r in res_bad.get("reviews", []) if r["reviewer"] == "reviewer_safety"]
        if saf:
            assert saf[0]["verdict"] == "abstain" and saf[0]["evidence_check"].get("fail_closed") is True
            assert res_bad["status"] == "rejected"
        else:
            # If hard gate rejected first (e.g. cooldown), that is also non-applied.
            assert res_bad["status"] == "rejected"

        # 4b) Reasoning effort for main + agents (batch wildcard + per-agent override).
        saved_e = c.admin_post("/api/model-assignments", {
            "main": {"reasoning_effort": "high"},
            "agents": {"*": {"reasoning_effort": "medium"}, "kb_ingestion": {"reasoning_effort": "low"}},
        })
        ag = saved_e["assignments"]
        assert ag["main"]["reasoning_effort"] == "high"
        assert ag["agents"]["manager"]["reasoning_effort"] == "medium", ag["agents"]["manager"]
        assert ag["agents"]["kb_ingestion"]["reasoning_effort"] == "low"

        # Main bridge call receives reasoning_effort=high and surfaces applied effort.
        bm.calls.clear()
        r_eff = c.post("/api/chat", {"text": "思考一下核桃的意思", "thread_id": tid, "provider": "auto"})
        assert r_eff["provider"].get("reasoning_effort") == "high", (r_eff["provider"], r_eff.get("warnings"))
        main_calls = [x for x in bm.calls if x["model"] == "deepseek-official::main-x"]
        assert main_calls and main_calls[0]["effort"] == "high", main_calls

        # Manager uses rule model (no LLM call) while KB agent uses effort=low override (not wildcard medium).
        bm.calls.clear()
        req2 = c.admin_post("/api/maintenance/board", {
            "kind": "request", "from_agent": "context_curator", "to_agent": "kb_ingestion",
            "subject": "再归纳核桃", "payload": {"text": "核桃第二次归纳测试", "cues": ["核桃"]},
            "evidence": ["evt_seed2"]})
        assert req2["board"]["status"] == "done"
        assert not [x for x in bm.calls if x["model"].startswith("deepseek-official::main-x") or "manager" in x["system"].lower()[:30]]
        kb_calls = [x for x in bm.calls if x["model"] == "lab-p::kb-m"]
        assert kb_calls and kb_calls[-1]["effort"] == "low", kb_calls
        runs2 = [x for x in c.get("/api/maintenance/runs")["items"] if x["agent"] == "kb_ingestion"]
        assert runs2 and runs2[0]["output"].get("reasoning_effort") == "low", runs2[0]["output"].get("reasoning_effort")

        # 5) Clean panel reset clears events/cues/cards/runs but keeps model settings.
        assert c.get("/api/cues")["cues"], "expected cues to exist before reset"
        reset = c.admin_post("/api/maintenance/reset-runtime", {})
        assert reset["ok"] is True and reset["cleared"] is True and reset["model_assignments_kept"] is True
        assert c.get("/api/cues")["cues"] == [], "clean panel must have zero cues after reset"
        assert c.get("/api/knowledge/cards")["count"] == 0
        assert c.get("/api/memory/tiers")["counts"]["l1_total"] == 0
        assert c.get("/api/maintenance/runs")["count"] == 0
        evs = c.get("/api/events")["events"]
        assert len(evs) <= 2 and (not evs or evs[-1]["topic"] == "runtime_data_reset")
        kept = c.get("/api/model-assignments")["assignments"]
        assert kept["main"]["model"] == "main-x" and kept["agents"]["kb_ingestion"]["model"] == "kb-m"
        assert kept["main"]["reasoning_effort"] == "high" and kept["agents"]["kb_ingestion"]["reasoning_effort"] == "low"
    finally:
        bm.close()
