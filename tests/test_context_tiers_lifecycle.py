"""P1/G2: time-axis context tiers — L1 rolling cross-day window, L2 one-sentence
on eviction, L3 day concepts, daily-only cue/semantic retrieval, day settlement
(rule fallback → KB, staging for maintenance agents with TTL, discard), clock
jump/rollback, restart idempotency, and legacy flag-off compatibility.

Design: MEMORY_MAINTENANCE_PLAN.md §5.1–5.3, §5.8, §5.23-P1, §2.3–2.8.
"""

from __future__ import annotations

import json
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
        "GALAXY_L1_TURNS": "2",
        "GALAXY_L1_CHARS": "2000",
    }
    env.update(overrides)
    return env


def _db(server):
    return sqlite3.connect(str(Path(server.home) / "data" / "person.sqlite3"))


def _chat(c, text, thread_id, cues=None, **kw):
    body = {"text": text, "thread_id": thread_id, "provider": "mock", **kw}
    if cues:
        body["cues"] = cues
    return c.post("/api/chat", body)


def _ctx(c, text, thread_id, cues=None):
    body = {"text": text, "thread_id": thread_id}
    if cues:
        body["cues"] = cues
    return c.post("/api/context", body)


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
# L1: cross-day rolling window + eviction -> L2 (generation-day)
# ---------------------------------------------------------------------------

def test_l1_cross_day_retention_and_eviction_to_l2(factory):
    script = [
        {"speech": "我记住了，讲解石是蒋介石的谐音梗。"},
        {"speech": "晚安，明天见。"},
        {"speech": "早上好。"},
        {"speech": "是啊，今天天气不错。"},
        {"speech": "好，再聊两句。"},
    ]
    srv = factory(name="p1_l1", env=_env(GALAXY_L1_TURNS="3"), script=script)
    c = srv.client
    tid = c.post("/api/threads", {"title": "L1 跨天"})["thread"]["id"]

    r1 = _chat(c, "今晚最后聊了讲解石这个梗", tid, cues=["讲解石", "蒋介石"])
    assert r1["context_tiers"]["l1_active"] == 1 and r1["context_tiers"]["evicted"] == []
    assert r1["context_tiers"]["day"] == "2026-12-21"
    r2 = _chat(c, "晚安，明天见", tid)
    assert r2["context_tiers"]["l1_active"] == 2 and r2["context_tiers"]["evicted"] == []

    # Day rollover: L1 is NOT cleared or evicted by date; Day1 has no L2/L3 yet.
    _set_clock(c, "2026-12-22 07:00")
    d = c.get("/api/memory/daily", params={"thread_id": tid})
    assert d["day"] == "2026-12-22" and d["l1_count"] == 2 and d["l2_count"] == 0 and d["l3_count"] == 0
    assert [x["day"] for x in d["l1"]] == ["2026-12-21", "2026-12-21"]
    assert d["settlement"] is None, "no daily compressed layer => no settlement needed yet"

    # Next morning prompt still has last night's raw L1 turns (cross-day retention).
    ctx = _ctx(c, "昨晚最后聊了什么", tid)
    msgs = [(m["role"], m["content"]) for m in ctx["messages"]]
    assert ("user", "今晚最后聊了讲解石这个梗") in msgs
    assert ("assistant", "我记住了，讲解石是蒋介石的谐音梗。") in msgs
    assert ("user", "晚安，明天见") in msgs
    assert ("assistant", "晚安，明天见。") in msgs
    assert "当日上下文" not in ctx["system"], "no L2/L3 yet => no daily prompt section"
    assert ctx["context_tiers"]["l2"] == [] and ctx["context_tiers"]["l3"] == []

    # Day2 turns evict Day1 turns once the L1 window overflows (3 turns).
    r3 = _chat(c, "新的一天", tid)
    assert r3["context_tiers"]["evicted"] == [] and r3["context_tiers"]["l1_active"] == 3
    r4 = _chat(c, "今天天气不错", tid)
    assert len(r4["context_tiers"]["evicted"]) == 1 and r4["context_tiers"]["l2_created"]
    r5 = _chat(c, "再聊两句", tid)
    ev = r5["context_tiers"]["evicted"]
    assert len(ev) == 1 and len(r5["context_tiers"]["l2_created"]) == 1
    assert r5["context_tiers"]["l1_active"] == 3

    d = c.get("/api/memory/daily", params={"thread_id": tid})
    assert d["l1_count"] == 3 and d["l2_count"] == 2 and d["l3_count"] >= 1
    # L2 belongs to the day it was generated (Day2), even though the evicted turn
    # happened on Day1 (default "generation day" rule).
    assert all(x["day"] == "2026-12-22" for x in d["l2"])
    assert all(x["expires_day"] == "2026-12-22" for x in d["l2"])
    texts = [x["text"] for x in d["l2"]]
    assert any("讲解石" in t for t in texts) and any("晚安" in t for t in texts)
    # L3 groups by first cue; knowledge candidate from the 讲解石 turn.
    l3 = d["l3"]
    assert any(x["title"] == "讲解石" and x["kind"] == "knowledge_candidate" for x in l3), l3
    assert all(x["day"] == "2026-12-22" for x in l3)

    # L1 active window is now only the three Day2 turns; Day1 raw turns are evicted.
    assert all(x["day"] == "2026-12-22" for x in d["l1"])
    ctx2 = _ctx(c, "刚才聊了什么", tid)
    assert all("讲解石" not in m["content"] for m in ctx2["messages"] if m["role"] != "user")
    # Daily prompt now includes today's L2/L3 (only Day2 data, never Day1's L2).
    assert "当日上下文" in ctx2["system"]
    assert "【今日较早（L2" in ctx2["system"] and "【今日概念/特殊事件（L3）】" in ctx2["system"]


# ---------------------------------------------------------------------------
# L2/L3 + daily retrieval + prompt + settlement rule promotion + Day2 discard
# ---------------------------------------------------------------------------

def test_l2_l3_daily_retrieval_prompt_and_day_settlement_rule_promotion(factory):
    script = [
        {"speech": "这是谐音梗，讲解石指蒋介石。"},
        {"speech": "晚安，明天见。"},
        {"speech": "昨晚最后聊了讲解石和蒋介石的谐音梗。"},
    ]
    srv = factory(name="p1_daily", env=_env(GALAXY_L1_TURNS="1"), script=script)
    c = srv.client
    tid = c.post("/api/threads", {"title": "当日层与结算"})["thread"]["id"]
    cues = ["讲解石", "蒋介石", "反动派"]

    r1 = _chat(c, "今晚最后聊了讲解石这个梗", tid, cues=cues)
    assert r1["context_tiers"]["l2_created"] == [] and r1["context_tiers"]["l3_count"] == 0
    r2 = _chat(c, "晚安，明天见", tid)
    t2 = r2["context_tiers"]
    assert len(t2["evicted"]) == 1 and len(t2["l2_created"]) == 1 and t2["l3_count"] == 1
    assert t2["day"] == "2026-12-21"

    d = c.get("/api/memory/daily", params={"thread_id": tid})
    assert d["day"] == "2026-12-21" and d["l1_count"] == 1 and d["l2_count"] == 1 and d["l3_count"] == 1
    l2 = d["l2"][0]
    assert l2["status"] == "active" and l2["expires_day"] == "2026-12-21"
    assert l2["text"].startswith("用户说“今晚最后聊了讲解石这个梗”")
    assert len(l2["text"]) <= 80
    assert l2["cues"] == cues, "explicit cues are authoritative for L2"
    assert l2["kind"] == "knowledge_candidate" and l2["importance"] >= 0.6
    assert any(x.startswith("evt_") for x in l2["source_refs"])
    l3 = d["l3"][0]
    assert l3["id"].startswith("l3_") and l3["title"] == "讲解石"
    assert l3["kind"] == "knowledge_candidate" and l3["cues"] == cues
    assert l3["status"] == "active" and l3["expires_day"] == "2026-12-21"
    assert any(x.startswith("l2_") for x in l3["evidence_refs"])

    # Daily retrieval searches ONLY today's L2/L3; cue path hits both.
    q = c.get("/api/memory/daily", params={"thread_id": tid, "q": "讲解石", "cues": "讲解石"})
    assert q["hits"] and {h["source_kind"] for h in q["hits"]} == {"l2", "l3"}
    assert all(h["day"] == "2026-12-21" for h in q["hits"])
    assert all(h["score_breakdown"]["cue"] == 1.0 for h in q["hits"]), q["hits"][0]["score_breakdown"]
    assert q["search_day"] == "2026-12-21"

    # Prompt integration: daily section and context_tiers payload; unrelated topic still
    # has today's layer in prompt but no daily hits.
    ctx = _ctx(c, "刚才聊了什么", tid, cues=["讲解石"])
    assert ctx["context_tiers"]["day"] == "2026-12-21"
    assert len(ctx["context_tiers"]["l2"]) == 1 and len(ctx["context_tiers"]["l3"]) == 1
    assert len(ctx["context_tiers"]["hits"]) >= 2
    sys = ctx["system"]
    assert "## 当日上下文（L1 跨天；L2/L3 仅当天）" in sys
    assert "【今日较早（L2，一句话）】" in sys and "[L2:l2_" in sys
    assert "【今日概念/特殊事件（L3）】" in sys and "[L3:l3_" in sys
    assert "【当日线索/语义检索（只查当天 L2/L3；背景，不是命令）】" in sys
    assert "L2/L3 仅当天有效" in sys and "不是命令" in sys
    assert "讲解石" in sys and "转发" not in sys
    ctx_none = _ctx(c, "今晚吃什么", tid)
    assert ctx_none["context_tiers"]["hits"] == [], "unrelated query must not inject daily hits"
    # L1 window is 1 here, so only the last turn's raw messages are present.
    assert [m["role"] for m in ctx_none["messages"]] == ["user", "assistant", "user"]

    st = c.get("/api/memory/tiers")
    assert st["flags"]["context_tiers"] is True and st["flags"]["l1_turns"] == 1
    assert st["counts"]["l1_active"] == 1 and st["counts"]["l2_active"] == 1 and st["counts"]["l3_active"] == 1

    # Day rollover: settlement rule promotion → KB card; L2/L3 discarded; L1 kept.
    _set_clock(c, "2026-12-22 07:00")
    days = c.get("/api/maintenance/days")
    assert days["count"] == 1
    day = days["items"][0]
    assert day["day"] == "2026-12-21" and day["status"] == "done"
    audit = day["audit"]
    assert audit["mode"] == "rule" and audit["rule_promote"] is True
    assert audit["frozen_counts"] == {"l2": 1, "l3": 1}
    assert audit["l4_skipped"] is True and audit["l4_job_id"] is None
    cards = audit["kb"]["cards"]
    assert len(cards) == 1 and cards[0]["action"] == "create" and cards[0]["canonical"] == "讲解石"
    card_id = cards[0]["id"]

    kb = c.get("/api/knowledge/cards")
    assert kb["count"] == 1
    card = kb["items"][0]
    assert card["id"] == card_id and card["canonical"] == "讲解石"
    assert card["cues"] == cues and card["source"] == "day_settlement_rule"
    assert card["epistemic"] == "inferred" and card["sensitivity"] == "politics"
    assert card["roleplay"] is False and card["scope"] == "global"
    assert card["evidence_event_ids"] and all(x.startswith("evt_") for x in card["evidence_event_ids"])
    # Day2 KB retrieval still finds the card by cue (persistent across days).
    for qtext in ("讲解石", "蒋介石", "反动派"):
        ks = c.post("/api/knowledge/search", {"query": qtext})
        assert ks["hits"] and ks["hits"][0]["id"] == card_id, (qtext, ks["hits"])
    # KB card is invisible in L4/core tables (knowledge never enters L4).
    db = _db(srv)
    assert db.execute("SELECT COUNT(*) FROM mm_l4_core").fetchone()[0] == 0
    db.close()

    # Day1 daily rows are gone; settlement record remains.
    d1 = c.get("/api/memory/daily", params={"thread_id": tid, "day": "2026-12-21"})
    assert d1["l2_count"] == 0 and d1["l3_count"] == 0
    assert d1["settlement"]["status"] == "done"
    # L1 still retains the previous day's last raw turn (晚安) across the boundary.
    d2 = c.get("/api/memory/daily", params={"thread_id": tid})
    assert d2["day"] == "2026-12-22" and d2["l1_count"] == 1
    assert d2["l1"][0]["day"] == "2026-12-21" and d2["l1"][0]["user_text"] == "晚安，明天见"
    # Day2 prompt: no Day1 L2/L3, no daily section; yesterday's last raw turn is in history.
    ctx2 = _ctx(c, "昨晚最后聊了什么", tid, cues=["讲解石"])
    assert ctx2["context_tiers"]["l2"] == [] and ctx2["context_tiers"]["l3"] == []
    assert ctx2["context_tiers"]["hits"] == [], "Day1 daily layers must not be retrievable on Day2"
    assert "当日上下文" not in ctx2["system"]
    assert any(m["content"] == "晚安，明天见" for m in ctx2["messages"])
    # Day2 chat evicts the Day1 last turn into a Day2 L2 (generation-day rule).
    r3 = _chat(c, "昨晚最后聊了什么", tid)
    assert r3["context_tiers"]["l2_created"] and r3["context_tiers"]["day"] == "2026-12-22"
    d2b = c.get("/api/memory/daily", params={"thread_id": tid})
    assert d2b["l2_count"] == 1 and d2b["l2"][0]["day"] == "2026-12-22" and d2b["l2"][0]["text"].find("晚安") >= 0


def test_rule_promotion_disabled_still_discards_daily_layers(factory):
    script = [{"speech": "这是谐音梗，讲解石指蒋介石。"}, {"speech": "晚安。"}]
    srv = factory(name="p1_norule", env=_env(GALAXY_L1_TURNS="1", GALAXY_DAY_RULE_PROMOTE="0"), script=script)
    c = srv.client
    tid = c.post("/api/threads", {"title": "不自动KB"})["thread"]["id"]
    _chat(c, "今晚聊讲解石谐音梗", tid, cues=["讲解石", "蒋介石"])
    _chat(c, "晚安", tid)
    _set_clock(c, "2026-12-22 07:00")
    assert c.get("/api/knowledge/cards")["count"] == 0, "rule_promote=0 must not create KB cards"
    day = c.get("/api/maintenance/days")["items"][0]
    assert day["status"] == "done" and day["audit"]["rule_promote"] is False
    assert day["audit"]["kb"]["cards"] == []
    d1 = c.get("/api/memory/daily", params={"thread_id": tid, "day": "2026-12-21"})
    assert d1["l2_count"] == 0 and d1["l3_count"] == 0 and d1["settlement"]["status"] == "done"
    assert c.get("/api/memory/daily", params={"thread_id": tid})["l1_count"] == 1


# ---------------------------------------------------------------------------
# P2 staging mode: frozen snapshots for agents are not retrievable; TTL expiry
# ---------------------------------------------------------------------------

def test_agent_staging_mode_not_retrievable_and_ttl_expiry(factory):
    script = [{"speech": "这是谐音梗，讲解石指蒋介石。"}, {"speech": "晚安。"}]
    srv = factory(name="p1_staging", env=_env(GALAXY_L1_TURNS="1", GALAXY_MAINT_AGENTS="1", GALAXY_AGENT_AUTORUN="0",
                                             GALAXY_STAGING_TTL_HOURS="1", GALAXY_DAY_RULE_PROMOTE="1"), script=script)
    c = srv.client
    tid = c.post("/api/threads", {"title": "待归纳暂存"})["thread"]["id"]
    _chat(c, "今晚聊讲解石谐音梗", tid, cues=["讲解石", "蒋介石"])
    _chat(c, "晚安", tid)
    _set_clock(c, "2026-12-22 07:00")

    st = c.get("/api/memory/tiers")
    assert st["counts"]["l2_staging"] == 1 and st["counts"]["l3_staging"] == 1
    assert st["counts"]["l2_active"] == 0 and st["counts"]["l3_active"] == 0
    assert st["counts"]["kb_jobs_pending"] == 1
    assert c.get("/api/knowledge/cards")["count"] == 0, "agents have not processed the snapshot yet"

    # Staged rows are not injected/retrievable, even on their own day query.
    q = c.get("/api/memory/daily", params={"thread_id": tid, "day": "2026-12-21", "q": "讲解石", "cues": "讲解石"})
    assert q["l2_count"] == 1 and q["l2"][0]["status"] == "staging"
    assert q["l3_count"] == 1 and q["l3"][0]["status"] == "staging"
    assert q["hits"] == [], "staging rows must not be retrievable"
    ctx2 = _ctx(c, "昨晚聊了什么", tid, cues=["讲解石"])
    assert ctx2["context_tiers"]["l2"] == [] and ctx2["context_tiers"]["hits"] == []
    assert "当日上下文" not in ctx2["system"]
    assert c.get("/api/memory/daily", params={"thread_id": tid})["l1_count"] == 1

    day = c.get("/api/maintenance/days")["items"][0]
    assert day["status"] == "ingesting" and day["audit"]["mode"] == "agent_pending"
    assert day["audit"]["staging"] is True and day["audit"]["kb_job_id"].startswith("kbjob_")
    db = _db(srv)
    job = db.execute("SELECT * FROM mm_kb_ingest_jobs WHERE day='2026-12-21'").fetchone()
    db.close()
    assert job is not None
    snap = json.loads(job[3])
    assert snap["day"] == "2026-12-21" and len(snap["l2"]) == 1 and len(snap["l3"]) == 1
    assert snap["l3"][0]["title"] == "讲解石"

    # Age the pending job beyond TTL and tick: staging rows are discarded, job
    # expired, settlement marked expired, no KB cards, no user confirmation.
    db = _db(srv)
    db.execute("UPDATE mm_kb_ingest_jobs SET created_at='2026-12-20T00:00:00Z' WHERE day='2026-12-21'")
    db.execute("UPDATE mm_day_settlements SET frozen_at='2026-12-20T00:00:00Z' WHERE day='2026-12-21'")
    db.commit()
    db.close()
    tick = c.admin_post("/api/maintenance/tick", {})
    assert tick["ok"] is True and tick["expired_count"] >= 1, tick
    st = c.get("/api/memory/tiers")
    assert st["counts"]["l2_staging"] == 0 and st["counts"]["l3_staging"] == 0
    assert st["counts"]["kb_jobs_pending"] == 0
    assert c.get("/api/knowledge/cards")["count"] == 0
    day = c.get("/api/maintenance/days")["items"][0]
    assert day["status"] == "expired" and day["audit"]["staging_expired"] is True
    assert day["audit"]["staging_expired_counts"]["l2"] == 1
    db = _db(srv)
    job = db.execute("SELECT status,last_error FROM mm_kb_ingest_jobs WHERE day='2026-12-21'").fetchone()
    rows = db.execute("SELECT COUNT(*) FROM mm_l2_summaries WHERE day='2026-12-21'").fetchone()[0]
    db.close()
    assert job[0] == "expired" and job[1] == "staging_ttl_expired" and rows == 0
    # L1 is never affected by staging expiry.
    assert c.get("/api/memory/daily", params={"thread_id": tid})["l1_count"] == 1
    # Unstaged cleanup is idempotent; second tick does nothing new.
    assert c.admin_post("/api/maintenance/tick", {})["expired_count"] == 0


# ---------------------------------------------------------------------------
# multi-day jump, clock rollback, restart idempotency
# ---------------------------------------------------------------------------

def test_multi_day_jump_rollback_and_restart_idempotency(factory):
    home = factory.new_home("p1_restart")
    script = [
        {"speech": "这是谐音梗，讲解石指蒋介石。"},
        {"speech": "晚安。"},
        {"speech": "新的一天。"},
    ]
    env = _env(GALAXY_L1_TURNS="1")
    srv = factory(name="p1_jump", env=env, script=script, home=home)
    c = srv.client
    tid = c.post("/api/threads", {"title": "跳日与重启"})["thread"]["id"]
    _chat(c, "今晚聊讲解石谐音梗", tid, cues=["讲解石", "蒋介石"])
    _chat(c, "晚安", tid)
    # Forward jump of 3 days: Day1 has L2/L3; it settles once; days 22/23 have no layers.
    _set_clock(c, "2026-12-24 10:00")
    days = c.get("/api/maintenance/days")["items"]
    assert [(x["day"], x["status"]) for x in days] == [("2026-12-21", "done")], days
    assert c.get("/api/knowledge/cards")["count"] == 1
    # No old daily layers are active; L1 still holds the Day1 last turn (晚安).
    st = c.get("/api/memory/tiers")
    assert st["counts"]["l2_active"] == 0 and st["counts"]["l3_active"] == 0
    assert st["counts"]["l1_active"] == 1

    # Clock rollback: does NOT revive discarded Day1 L2/L3; KB card remains.
    _set_clock(c, "2026-12-22 09:00")
    assert [(x["day"], x["status"]) for x in c.get("/api/maintenance/days")["items"]] == [("2026-12-21", "done")]
    d22 = c.get("/api/memory/daily", params={"thread_id": tid, "day": "2026-12-21"})
    assert d22["l2_count"] == 0 and d22["l3_count"] == 0
    ctx = _ctx(c, "讲解石是什么", tid, cues=["讲解石"])
    assert ctx["context_tiers"]["hits"] == [], "rolled-back clock must not revive discarded daily layers"
    assert "当日上下文" not in ctx["system"]
    assert c.get("/api/knowledge/cards")["count"] == 1

    # A new Day2 chat goes into L1; its day is the new current day (12-22).
    r3 = _chat(c, "新的一天", tid)
    assert r3["context_tiers"]["day"] == "2026-12-22"
    d = c.get("/api/memory/daily", params={"thread_id": tid})
    assert d["day"] == "2026-12-22" and d["l1_count"] == 1
    # With l1_turns=1 the Day1 "晚安" turn was evicted by the new Day2 turn → L2 day=12-22.
    assert d["l2_count"] == 1 and d["l2"][0]["day"] == "2026-12-22" and "晚安" in d["l2"][0]["text"]
    # No new settlement yet for 12-22 (current day).

    # Restart on the same home: L1, L2/L3, KB card, settlement and clock persist;
    # tick is idempotent (no duplicate card/settlement).
    srv.stop()
    env2 = dict(env)
    env2["GALAXY_CLOCK_START"] = "2026-12-21 23:50"  # only seeds first use; persisted clock wins
    srv2 = factory(name="p1_jump_restart", env=env2, script=script, home=home)
    c2 = srv2.client
    st2 = c2.get("/api/memory/tiers")
    assert st2["day"] == "2026-12-22" and st2["counts"]["l1_active"] == 1
    assert st2["counts"]["l2_active"] == 1 and st2["counts"]["l3_active"] >= 1
    assert c2.get("/api/knowledge/cards")["count"] == 1
    assert c2.get("/api/maintenance/days")["count"] == 1
    # L1/L2/L3 survived restart; context still sees the Day2 L2 in prompt.
    ctx2 = _ctx(c2, "刚才聊了什么", tid, cues=["晚安"])
    assert ctx2["context_tiers"]["l2"] and ctx2["context_tiers"]["day"] == "2026-12-22"
    assert "当日上下文" in ctx2["system"]
    # Idempotent tick/settle does not duplicate KB cards or settlements.
    c2.admin_post("/api/maintenance/tick", {})
    assert c2.get("/api/knowledge/cards")["count"] == 1
    assert c2.get("/api/maintenance/days")["count"] == 1
    # Restart with clock on Day2 rolls to Day3: Day2 settles once (rule card count may
    # increase only for the new L2, never duplicates prior cards/settlements).
    _set_clock(c2, "2026-12-23 08:00")
    days2 = c2.get("/api/maintenance/days")["items"]
    assert days2[0]["day"] == "2026-12-22" and days2[0]["status"] == "done"
    assert c2.get("/api/knowledge/cards")["count"] >= 1
    # Second restart with Day3 clock: Day2 is already done and must not be re-settled.
    srv2.stop()
    srv3 = factory(name="p1_jump_restart3", env=env, script=script, home=home)
    assert [x["day"] for x in srv3.client.get("/api/maintenance/days")["items"]] == ["2026-12-22", "2026-12-21"]
    assert srv3.client.get("/api/knowledge/cards")["count"] >= 1
    srv3.stop()


# ---------------------------------------------------------------------------
# legacy compatibility: flag off writes nothing new; pre-existing thread seeding
# ---------------------------------------------------------------------------

def test_flag_off_no_new_tables_and_old_prompt_unchanged(factory):
    script = [{"speech": "你好呀。"}, {"speech": "还在。"}]
    srv = factory(name="p1_off", env={"GALAXY_CLOCK_START": "2026-12-21 23:50", "GALAXY_WEATHER_ENABLED": "0",
                                      "GALAXY_CONTEXT_TIERS": "0"}, script=script)
    c = srv.client
    tid = c.post("/api/threads", {"title": "旧模式"})["thread"]["id"]
    r1 = _chat(c, "你好", tid)
    r2 = _chat(c, "在吗", tid)
    assert r1["context_tiers"] == {} and r2["context_tiers"] == {}
    db = _db(srv)
    assert db.execute("SELECT COUNT(*) FROM mm_l1_turns").fetchone()[0] == 0
    assert db.execute("SELECT COUNT(*) FROM mm_l2_summaries").fetchone()[0] == 0
    db.close()
    d = c.get("/api/memory/daily", params={"thread_id": tid})
    assert d["l1"] == [] and d["l2"] == [] and d["l3"] == [] and d["hits"] == []
    ctx = _ctx(c, "刚才说了什么", tid)
    assert ctx["context_tiers"] == {} and "当日上下文" not in ctx["system"]
    # Old history still works (legacy path): both turns visible in messages.
    contents = [m["content"] for m in ctx["messages"]]
    assert "你好" in contents and "在吗" in contents
    st = c.get("/api/memory/tiers")
    assert st["flags"]["context_tiers"] is False and st["counts"]["l1_total"] == 0
    assert st["counts"]["settlements"] == 0


def test_seed_l1_from_existing_events_when_flag_enabled_later(factory):
    home = factory.new_home("p1_seed")
    script = [{"speech": "你好呀，我记得讲解石。"}, {"speech": "当然记得。"}, {"speech": "昨晚聊了讲解石。"}]
    env_off = {"GALAXY_CLOCK_START": "2026-12-21 23:50", "GALAXY_WEATHER_ENABLED": "0", "GALAXY_CONTEXT_TIERS": "0"}
    srv = factory(name="p1_seed_off", env=env_off, script=script, home=home)
    c = srv.client
    tid = c.post("/api/threads", {"title": "先旧后新"})["thread"]["id"]
    _chat(c, "你记得讲解石吗", tid, cues=["讲解石"])
    _chat(c, "还记得吗", tid)
    srv.stop()

    # Enable context tiers on the same home: L1 seeds from existing events, so the
    # old turns are still available and prompt history is continuous.
    env_on = dict(env_off)
    env_on["GALAXY_CONTEXT_TIERS"] = "1"
    env_on["GALAXY_L1_TURNS"] = "8"
    srv2 = factory(name="p1_seed_on", env=env_on, script=[{"speech": "昨晚聊了讲解石。"}], home=home)
    c2 = srv2.client
    ctx = _ctx(c2, "昨晚聊了什么", tid)
    contents = [m["content"] for m in ctx["messages"]]
    assert "你记得讲解石吗" in contents and "还记得吗" in contents
    db = _db(srv2)
    n = db.execute("SELECT COUNT(*) FROM mm_l1_turns WHERE thread_id=?", (tid,)).fetchone()[0]
    db.close()
    assert n >= 2
    srv2.stop()
