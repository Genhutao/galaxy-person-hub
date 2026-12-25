"""P2/G3: maintenance-layer runtime — Manager, board (request/need/dispatch/
result/reject), KB ingestion agent calling kb.* tools, tasks/runs/experience,
experience reuse + Manager promotion, auto/off tick, day settlement handoff,
and audit/event trace. Zero user confirmation at runtime.

Design: MEMORY_MAINTENANCE_PLAN.md §5.7, §5.8, §5.10–5.11, §5.18, §5.23-P2.
"""

from __future__ import annotations

import sqlite3
from pathlib import Path

import pytest

from galaxy_test_servers import ServerFactory


def _env(**overrides):
    env = {
        "GALAXY_CLOCK_START": "2026-12-21 23:50",
        "GALAXY_WEATHER_ENABLED": "0",
        "GALAXY_STANDBY_SEED": "7",
        "GALAXY_STANDBY_THUNDER_PROB": "0",
        "GALAXY_STANDBY_MESSAGE_PROB": "0",
        "GALAXY_STANDBY_INSOMNIA_PROB": "0",
        "GALAXY_MEMORY_MAINTENANCE": "1",
        "GALAXY_KB_HYBRID": "1",
        "GALAXY_KB_VECTORS": "0",
        "GALAXY_CONTEXT_TIERS": "1",
        "GALAXY_L1_TURNS": "1",
        "GALAXY_L1_CHARS": "2000",
        "GALAXY_MAINT_AGENTS": "1",
    }
    env.update(overrides)
    return env


def _db(server):
    return sqlite3.connect(str(Path(server.home) / "data" / "person.sqlite3"))


def _chat(c, text, thread_id, cues=None):
    body = {"text": text, "thread_id": thread_id, "provider": "mock"}
    if cues:
        body["cues"] = cues
    return c.post("/api/chat", body)


def _set_clock(c, dt):
    r = c.post("/api/maintenance/time", {"set": dt})
    assert r["ok"] is True, r
    return r


@pytest.fixture(scope="module")
def factory():
    f = ServerFactory()
    try:
        yield f
    finally:
        f.close()


# ---------------------------------------------------------------------------
# Day settlement -> KB agent tools -> audit/events/experience
# ---------------------------------------------------------------------------

def test_kb_ingestion_agent_day_settlement_tools_and_audit(factory):
    script = [
        {"speech": "对，讲解石指蒋介石，是谐音梗。"},
        {"speech": "晚安。"},
    ]
    srv = factory(name="p2_day", env=_env(), script=script)
    c = srv.client
    tid = c.post("/api/threads", {"title": "P2 日切归纳"})["thread"]["id"]
    cues = ["讲解石", "蒋介石", "反动派"]

    r1 = _chat(c, "讲解石是蒋介石的谐音梗，常和反动派一起出现", tid, cues=cues)
    assert r1["context_tiers"]["agent_run_id"].startswith("run_")
    r2 = _chat(c, "晚安，明天见", tid)
    t2 = r2["context_tiers"]
    assert t2["l2_created"] and t2["agent_run_id"].startswith("run_")
    # Context Curator run + experience on eviction.
    ag = c.get("/api/maintenance/agents")
    assert ag["mode"] == "agents+rule" and ag["flags"]["maint_agents"] is True
    assert any(a["agent"] == "context_curator" and a["runs"] >= 2 for a in ag["agents"])
    exp_ctx = [x for x in c.get("/api/maintenance/experience")["items"] if x["agent"] == "context_curator"]
    assert exp_ctx and exp_ctx[0]["scope"] == "private" and exp_ctx[0]["success_count"] == 1

    # Day rollover with agent_autorun=true: staging job is processed automatically
    # (no user confirmation; no manual tick needed).
    _set_clock(c, "2026-12-22 07:00")
    st = c.get("/api/memory/tiers")
    assert st["counts"]["l2_active"] == 0 and st["counts"]["l2_staging"] == 0
    assert st["counts"]["l3_active"] == 0 and st["counts"]["l3_staging"] == 0
    assert st["counts"]["kb_jobs_pending"] == 0 and st["counts"]["l1_active"] == 1
    assert c.get("/api/knowledge/cards")["count"] == 1

    card = c.get("/api/knowledge/cards")["items"][0]
    assert card["canonical"] == "讲解石" and card["source"] == "kb_ingestion_agent"
    assert card["epistemic"] == "inferred" and card["confidence"] == 0.7
    assert card["sensitivity"] == "politics" and card["roleplay"] is False
    assert card["cues"] == cues and card["aliases"] == cues
    assert card["evidence_event_ids"] and all(x.startswith("evt_") for x in card["evidence_event_ids"])
    rels = {(r["type"], r["target"]): r["weight"] for r in card["relations"]}
    assert ("homophone", "蒋介石") in rels and rels[("homophone", "蒋介石")] >= 0.9
    assert ("co_meme", "反动派") in rels
    assert any(r["type"] == "co_meme" and r["target"] == "反动派" for r in card["relations"])

    # KB retrieval: cue direct + relation mirror (homophone/co_meme through _relations).
    s1 = c.post("/api/knowledge/search", {"query": "蒋介石"})
    assert s1["hits"] and s1["hits"][0]["id"] == card["id"]
    assert any(v["relation"] == "homophone" for v in s1["hits"][0]["via_relations"])
    s2 = c.post("/api/knowledge/search", {"query": "反动派"})
    assert s2["hits"] and s2["hits"][0]["id"] == card["id"]
    assert any(v["relation"] == "co_meme" for v in s2["hits"][0]["via_relations"])
    db = _db(srv)
    edges = db.execute("SELECT src_cue,dst_cue,relation FROM mm_cue_relations").fetchall()
    db.close()
    assert any(e[2] == "homophone" for e in edges), edges

    # Settlement audit + job/task/board/run/experience are all recorded.
    day = c.get("/api/maintenance/days")["items"][0]
    assert day["day"] == "2026-12-21" and day["status"] == "done"
    audit = day["audit"]
    assert audit["mode"] == "agent" and audit["discarded"] == {"l2": 1, "l3": 1, "embeddings": True}
    assert audit["l4_skipped"] is True and audit["l4_job_id"] is None
    assert len(audit["kb"]["cards"]) == 1 and audit["kb"]["cards"][0]["canonical"] == "讲解石"
    assert len(audit["kb"]["relations"]) >= 2 and audit["kb"]["errors"] == []
    assert any(t["tool"] == "kb.search_similar" for t in audit["kb"]["tools"])
    assert any(t["tool"] == "kb.upsert_card" for t in audit["kb"]["tools"])
    assert any(t["tool"] == "kb.link_relation" for t in audit["kb"]["tools"])

    tasks = c.get("/api/maintenance/tasks")["items"]
    assert len(tasks) == 1 and tasks[0]["kind"] == "kb_ingest_day" and tasks[0]["status"] == "done"
    assert tasks[0]["to_agent"] == "kb_ingestion" and tasks[0]["dedupe_key"] == "kbjob:2026-12-21"
    assert tasks[0]["result"]["cards"][0]["canonical"] == "讲解石"
    board = c.get("/api/maintenance/board")["items"]
    kinds = {(b["kind"], b["from_agent"], b["to_agent"], b["status"]) for b in board}
    assert ("dispatch", "manager", "kb_ingestion", "done") in kinds
    assert ("result", "kb_ingestion", "manager", "done") in kinds
    assert all(b["status"] != "open" for b in board), "no open user-confirmation state"
    runs = c.get("/api/maintenance/runs")["items"]
    kb_runs = [r for r in runs if r["agent"] == "kb_ingestion"]
    assert len(kb_runs) == 1 and kb_runs[0]["trigger"] == "day_settlement" and kb_runs[0]["status"] == "ok"
    assert kb_runs[0]["output"]["cards"][0]["canonical"] == "讲解石"
    exps = c.get("/api/maintenance/experience")["items"]
    kb_exp = [e for e in exps if e["agent"] == "kb_ingestion"]
    assert kb_exp and kb_exp[0]["success_count"] == 1 and kb_exp[0]["scope"] == "private"
    assert kb_exp[0]["evidence_run_ids"] == [kb_runs[0]["id"]]

    # Events + timeline + audit + action ledger.
    evs = c.get("/api/events", params={"limit": 120})["events"]
    topics = {e["topic"] for e in evs}
    for t in ("kb_ingest_done", "knowledge_card_written", "cue_relation_added", "agent_task_created",
              "agent_task_dispatched", "agent_task_completed", "agent_run_finished", "agent_board_posted",
              "agent_board_resolved", "agent_experience_written"):
        assert t in topics, t
    tl = c.get("/api/timeline", params={"limit": 120})["items"]
    tl_topics = {e["topic"] for e in tl}
    assert "kb_ingest_done" in tl_topics and "agent_run_finished" in tl_topics
    assert any(e["topic"] == "agent_run_finished" and e["epistemic"] == "executed" for e in tl)
    acts = c.get("/api/actions", params={"limit": 80})["actions"]
    assert any(a["kind"] == "memory" and a["intent"] == "knowledge_create" and a["actor"] == "kb_ingestion"
               for a in acts)
    db = _db(srv)
    aud = db.execute("SELECT actor,action FROM mm_card_audit WHERE card_id=?", (card["id"],)).fetchall()
    l4 = db.execute("SELECT COUNT(*) FROM mm_l4_core").fetchone()[0]
    db.close()
    assert aud and aud[-1][1] == "create" and "kb_ingestion" in aud[-1][0]
    assert l4 == 0, "KB knowledge never enters L4 core"


# ---------------------------------------------------------------------------
# Manager board: request dispatch + need notes + rejection; no user confirm
# ---------------------------------------------------------------------------

def test_manager_board_request_need_reject_and_no_user_confirmation(factory):
    srv = factory(name="p2_board", env=_env(GALAXY_L1_TURNS="1", GALAXY_AGENT_AUTORUN="0"))
    c = srv.client

    # Board writes are manual/admin HTTP operations; runtime agents call the
    # in-process Manager directly.
    resp = c.post_response("/api/maintenance/board", {"kind": "need", "from_agent": "kb_ingestion", "subject": "x"})
    assert resp.status == 403 and resp.json.get("code") == "admin_required"

    # `need`: kept open for later optimization; Manager does not dispatch or prompt user.
    need = c.admin_post("/api/maintenance/board", {
        "kind": "need", "from_agent": "kb_ingestion", "subject": "希望增加 LLM 关系抽取",
        "body": "规则谐音句法在复杂表述下覆盖有限；记录为后续优化需求。"})
    assert need["ok"] is True and need["board"]["kind"] == "need" and need["board"]["status"] == "open"
    assert need["board"]["to_agent"] == "manager"
    assert need["processed"]["count"] == 0
    assert c.get("/api/maintenance/tasks")["count"] == 0
    assert c.get("/api/maintenance/runs")["count"] == 0
    needs = c.get("/api/maintenance/board", params={"kind": "need", "status": "open"})
    assert needs["count"] == 1 and needs["items"][0]["subject"] == "希望增加 LLM 关系抽取"
    ag = c.get("/api/maintenance/agents")
    assert ag["counts"]["needs_open"] == 1 and ag["counts"]["board_open"] == 1

    # `request`: Manager evaluates and dispatches to kb_ingestion; sub-agent runs its
    # tools and posts result back, all in one internal chain (no user prompt).
    req = c.admin_post("/api/maintenance/board", {
        "kind": "request", "from_agent": "context_curator", "to_agent": "kb_ingestion",
        "subject": "归纳汪精卫相关梗",
        "payload": {"text": "讲解石是蒋介石的谐音梗，也常和汪精卫、反动派并提",
                    "cues": ["讲解石", "蒋介石", "汪精卫"]},
        "evidence": ["evt_board_1"]})
    assert req["ok"] is True and req["board"]["status"] == "done"
    assert req["board"]["resolved_by"] == "manager" and req["board"]["resolved_at"]
    assert req["processed"]["count"] == 1
    pr = req["processed"]["items"][0]
    assert pr["status"] == "done" and pr["task_id"].startswith("task_") and pr["run_id"].startswith("run_")
    assert pr["cards"] and pr["cards"][0]["canonical"] == "讲解石"
    assert pr["result_board_id"].startswith("board_")

    card = c.get("/api/knowledge/cards")["items"][0]
    assert card["canonical"] == "讲解石" and card["source"] == "kb_ingestion_agent"
    assert {"讲解石", "蒋介石", "汪精卫"} <= set(card["cues"])
    assert card["evidence_event_ids"] == ["evt_board_1"]
    rels = {(r["type"], r["target"]) for r in card["relations"]}
    assert ("homophone", "蒋介石") in rels and ("co_meme", "汪精卫") in rels
    # KB retrieval by cue and relation; relations mirrored into KB graph.
    ks = c.post("/api/knowledge/search", {"query": "汪精卫"})
    assert ks["hits"] and ks["hits"][0]["id"] == card["id"]
    assert any(v["relation"] == "co_meme" for v in ks["hits"][0]["via_relations"])

    tasks = c.get("/api/maintenance/tasks")["items"]
    assert any(t["kind"] == "kb_ingest_text" and t["to_agent"] == "kb_ingestion" and t["status"] == "done"
               and t["from_agent"] == "manager" for t in tasks)
    runs = c.get("/api/maintenance/runs")["items"]
    assert any(r["agent"] == "kb_ingestion" and r["trigger"].startswith("board_request:") for r in runs)
    board = c.get("/api/maintenance/board")["items"]
    assert any(b["kind"] == "result" and b["from_agent"] == "kb_ingestion" and b["to_agent"] == "manager"
               and b["status"] == "done" for b in board)
    # No pending/awaiting-user field is created anywhere on the board or response.
    flat = str(req)
    assert "awaiting_user" not in flat and "pending_user" not in flat and "confirm" not in flat.lower()

    # Unsupported action with a known target: Manager rejects, posts a note, no task/run,
    # no user confirmation and no blocking state.
    bad = c.admin_post("/api/maintenance/board", {
        "kind": "request", "from_agent": "context_curator", "to_agent": "kb_ingestion",
        "subject": "做一杯茶", "payload": {"action": "make_tea"}})
    assert bad["ok"] is True and bad["board"]["status"] == "rejected"
    assert bad["processed"]["items"][0]["status"] == "rejected"
    assert bad["processed"]["items"][0]["reason"] == "unsupported_action_or_payload"
    rejected = c.get("/api/maintenance/board", params={"status": "rejected"})["items"]
    assert len(rejected) == 1 and rejected[0]["resolved_by"] == "manager"
    notes = c.get("/api/maintenance/board", params={"kind": "note"})["items"]
    assert len(notes) == 1 and "请求未通过" in notes[0]["subject"]
    # Task/run counts unchanged by the rejection (only the dispatched request counts).
    assert c.get("/api/maintenance/tasks")["count"] == 1
    assert len([r for r in c.get("/api/maintenance/runs")["items"] if r["agent"] == "kb_ingestion"]) == 1

    # Unknown target / unknown caller are bad requests (400), not pending user states.
    r = c.admin_post_response("/api/maintenance/board", {"kind": "request", "from_agent": "context_curator",
                                                         "to_agent": "ui_designer", "payload": {"action": "kb_ingest_text",
                                                                                               "text": "x"}})
    assert r.status == 400
    r2 = c.admin_post_response("/api/maintenance/board", {"kind": "request", "from_agent": "not_an_agent",
                                                          "to_agent": "kb_ingestion",
                                                          "payload": {"action": "kb_ingest_text", "text": "x"}})
    assert r2.status == 400


# ---------------------------------------------------------------------------
# experience reuse + Manager promotion; merge-on-similar; tool trace
# ---------------------------------------------------------------------------

def test_experience_reuse_manager_promotion_and_merge(factory):
    srv = factory(name="p2_exp", env={"GALAXY_CLOCK_START": "2026-12-21 23:50", "GALAXY_WEATHER_ENABLED": "0",
                                      "GALAXY_MEMORY_MAINTENANCE": "1", "GALAXY_KB_HYBRID": "1",
                                      "GALAXY_KB_VECTORS": "0", "GALAXY_CONTEXT_TIERS": "0",
                                      "GALAXY_MAINT_AGENTS": "1", "GALAXY_AGENT_AUTORUN": "0"})
    c = srv.client
    body1 = {"kind": "request", "from_agent": "context_curator", "to_agent": "kb_ingestion",
             "subject": "归纳讲解石 1",
             "payload": {"text": "讲解石是蒋介石的谐音梗，常和反动派一起出现",
                         "cues": ["讲解石", "蒋介石", "反动派"]},
             "evidence": ["evt_exp_1"]}
    r1 = c.admin_post("/api/maintenance/board", body1)
    assert r1["processed"]["items"][0]["status"] == "done"
    run1 = [r for r in c.get("/api/maintenance/runs")["items"] if r["agent"] == "kb_ingestion"][0]
    exp1 = [e for e in c.get("/api/maintenance/experience")["items"] if e["agent"] == "kb_ingestion"][0]
    assert exp1["scope"] == "private" and exp1["success_count"] == 1 and exp1["use_count"] == 0
    assert run1["output"]["experience_used"] == [], "first run has no experience yet"
    assert any(t["tool"] == "kb.search_similar" for t in run1["output"]["tools"])
    card_id = c.get("/api/knowledge/cards")["items"][0]["id"]

    # Second similar request: same canonical => search_similar merge (no duplicate card);
    # existing experience is retrieved/injected before the run, then success_count=2
    # triggers Manager promotion to team scope.
    body2 = {"kind": "request", "from_agent": "context_curator", "to_agent": "kb_ingestion",
             "subject": "归纳讲解石 2",
             "payload": {"text": "讲解石是蒋介石的谐音梗，也常被拿来和汪精卫一起玩",
                         "cues": ["讲解石", "蒋介石", "汪精卫"]},
             "evidence": ["evt_exp_2"]}
    r2 = c.admin_post("/api/maintenance/board", body2)
    assert r2["processed"]["items"][0]["status"] == "done"
    assert c.get("/api/knowledge/cards")["count"] == 1, "similar canonical must merge, not duplicate"
    card = c.get("/api/knowledge/cards")["items"][0]
    assert card["id"] == card_id
    assert {"讲解石", "蒋介石", "反动派", "汪精卫"} <= set(card["cues"])
    assert set(card["evidence_event_ids"]) == {"evt_exp_1", "evt_exp_2"}
    rels = {(r["type"], r["target"]) for r in card["relations"]}
    assert ("homophone", "蒋介石") in rels and ("co_meme", "汪精卫") in rels

    runs = [r for r in c.get("/api/maintenance/runs")["items"] if r["agent"] == "kb_ingestion"]
    run2 = runs[0]
    assert run2["output"]["merges"] and run2["output"]["merges"][0]["id"] == card_id
    assert run2["output"]["experience_used"], "experience must be injected into the second run"
    assert run2["output"]["experience_used"][0]["agent"] == "kb_ingestion"
    assert any(t["tool"] == "kb.upsert_card" and t.get("action") == "update" for t in run2["output"]["tools"])

    exps = [e for e in c.get("/api/maintenance/experience")["items"] if e["agent"] == "kb_ingestion"]
    assert len(exps) == 1
    e = exps[0]
    assert e["title"].startswith("知识卡归纳：")
    assert e["scope"] == "team", "Manager promotes proven private experience (2 successes, eff>=0.7)"
    assert e["success_count"] == 2 and e["failure_count"] == 0
    assert e["use_count"] >= 1 and e["effectiveness"] >= 0.7
    assert len(e["evidence_run_ids"]) == 2
    ag = c.get("/api/maintenance/agents")
    assert ag["counts"]["experiences_team"] >= 1
    promoted_events = c.get("/api/events", params={"topic": "agent_experience_promoted"})["events"]
    assert len(promoted_events) == 1 and promoted_events[0]["payload"]["scope"] == "team"

    # Third run now sees the team-scoped experience too; still one card.
    r3 = c.admin_post("/api/maintenance/board", {**body2, "subject": "归纳讲解石 3", "evidence": ["evt_exp_3"]})
    assert r3["processed"]["items"][0]["status"] == "done"
    assert c.get("/api/knowledge/cards")["count"] == 1
    run3 = [r for r in c.get("/api/maintenance/runs")["items"] if r["agent"] == "kb_ingestion"][0]
    assert run3["output"]["experience_used"] and run3["output"]["experience_used"][0]["scope"] == "team"


# ---------------------------------------------------------------------------
# autorun off (staging) -> manual tick processes; multi-day promotion
# ---------------------------------------------------------------------------

def test_autorun_off_staging_then_manual_tick_processing(factory):
    script = [{"speech": "这是谐音梗，讲解石指蒋介石。"}, {"speech": "晚安。"}]
    srv = factory(name="p2_manual", env=_env(GALAXY_AGENT_AUTORUN="0"), script=script)
    c = srv.client
    tid = c.post("/api/threads", {"title": "手动 tick"})["thread"]["id"]
    _chat(c, "讲解石是蒋介石的谐音梗，常和反动派一起出现", tid, cues=["讲解石", "蒋介石", "反动派"])
    _chat(c, "晚安", tid)
    # Time set: sync_day stages the snapshot; autorun off means no agent has run yet.
    _set_clock(c, "2026-12-22 07:00")
    st = c.get("/api/memory/tiers")
    assert st["counts"]["l2_staging"] == 1 and st["counts"]["l3_staging"] == 1
    assert st["counts"]["kb_jobs_pending"] == 1 and c.get("/api/knowledge/cards")["count"] == 0
    assert c.get("/api/maintenance/tasks")["count"] == 0
    day = c.get("/api/maintenance/days")["items"][0]
    assert day["status"] == "ingesting" and day["audit"]["mode"] == "agent_pending"
    # Not retrievable while staging.
    q = c.get("/api/memory/daily", params={"thread_id": tid, "day": "2026-12-21", "q": "讲解石", "cues": "讲解石"})
    assert q["hits"] == [] and q["l2"][0]["status"] == "staging"

    # Manual admin tick drives the runtime: fresh job is processed, not expired.
    tick = c.admin_post("/api/maintenance/tick", {})
    assert tick["ok"] is True and tick["processed_jobs"] == 1 and tick["expired_count"] == 0
    assert c.get("/api/knowledge/cards")["count"] == 1
    day = c.get("/api/maintenance/days")["items"][0]
    assert day["status"] == "done" and day["audit"]["mode"] == "agent"
    st = c.get("/api/memory/tiers")
    assert st["counts"]["l2_staging"] == 0 and st["counts"]["l3_staging"] == 0
    assert st["counts"]["kb_jobs_pending"] == 0 and st["counts"]["l1_active"] == 1
    # Second tick is idempotent: no duplicate cards/tasks/runs.
    t2 = c.admin_post("/api/maintenance/tick", {})
    assert t2["processed_jobs"] == 0 and c.get("/api/knowledge/cards")["count"] == 1
    assert c.get("/api/maintenance/tasks")["count"] == 1


def test_second_day_agent_run_promotes_day_experience(factory):
    script = [
        {"speech": "这是谐音梗，讲解石指蒋介石。"},
        {"speech": "晚安。"},
        {"speech": "新话题也是谐音梗。"},
        {"speech": "晚安。"},
    ]
    srv = factory(name="p2_twodays", env=_env(GALAXY_AGENT_AUTORUN="0", GALAXY_L1_TURNS="1"), script=script)
    c = srv.client
    tid = c.post("/api/threads", {"title": "两日经验"})["thread"]["id"]
    _chat(c, "讲解石是蒋介石的谐音梗，常和反动派一起出现", tid, cues=["讲解石", "蒋介石", "反动派"])
    _chat(c, "晚安", tid)
    _set_clock(c, "2026-12-22 07:00")
    tick1 = c.admin_post("/api/maintenance/tick", {})
    assert tick1["processed_jobs"] == 1
    day_exp = [e for e in c.get("/api/maintenance/experience")["items"]
               if e["agent"] == "kb_ingestion" and e["title"].startswith("日切 KB 归纳")]
    assert len(day_exp) == 1 and day_exp[0]["scope"] == "private" and day_exp[0]["success_count"] == 1

    # Day2 with a new topic; Day3 tick processes the second day job.
    _chat(c, "新话题：核桃是合桃的谐音梗", tid, cues=["核桃", "合桃"])
    _chat(c, "晚安", tid)
    _set_clock(c, "2026-12-23 07:00")
    tick2 = c.admin_post("/api/maintenance/tick", {})
    assert tick2["processed_jobs"] == 1
    days = c.get("/api/maintenance/days")["items"]
    assert [(d["day"], d["status"], d["audit"]["mode"]) for d in days] == [
        ("2026-12-22", "done", "agent"), ("2026-12-21", "done", "agent")]
    cards = c.get("/api/knowledge/cards")["items"]
    assert {x["canonical"] for x in cards} == {"讲解石", "核桃"}
    runs = [r for r in c.get("/api/maintenance/runs")["items"] if r["agent"] == "kb_ingestion"]
    assert len(runs) == 2
    assert runs[0]["output"]["experience_used"], "second day run reuses the day experience"
    day_exp = [e for e in c.get("/api/maintenance/experience")["items"]
               if e["agent"] == "kb_ingestion" and e["title"].startswith("日切 KB 归纳")]
    assert len(day_exp) == 1 and day_exp[0]["success_count"] == 2 and day_exp[0]["scope"] == "team"
    # Day2 L2/L3 discarded; L1 still the last turn; no L4.
    assert c.get("/api/memory/tiers")["counts"]["l2_active"] == 0
    assert c.get("/api/memory/tiers")["counts"]["l3_active"] == 0
    assert c.get("/api/memory/tiers")["counts"]["l1_active"] == 1
    db = _db(srv)
    assert db.execute("SELECT COUNT(*) FROM mm_l4_core").fetchone()[0] == 0
    db.close()
    # Both day tasks deduped; tick again no duplicates.
    tasks = c.get("/api/maintenance/tasks")["items"]
    assert len(tasks) == 2 and {t["dedupe_key"] for t in tasks} == {"kbjob:2026-12-21", "kbjob:2026-12-22"}
    c.admin_post("/api/maintenance/tick", {})
    assert c.get("/api/knowledge/cards")["count"] == 2 and c.get("/api/maintenance/tasks")["count"] == 2
