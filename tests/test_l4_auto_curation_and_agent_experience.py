"""P5+/G4-G6 follow-up: L4 Curator automatic day-settlement candidate extraction
(cross-day L1 user turns + L3 snapshots -> strict approval chain, no admin/user)
and every maintenance agent keeping its own work experience.

Covers the two gaps that remained after P0–P4: L4 auto curation and per-agent
experience for Manager / L4 Curator / 3 reviewers / Executor (Context/KB/Mind
already wrote experiences in P2/P4).
"""

from __future__ import annotations

import sqlite3
from pathlib import Path

import pytest

from galaxy_test_servers import ServerFactory

ALL_AGENTS = {
    "manager", "context_curator", "kb_ingestion", "l4_curator", "mind_curator",
    "reviewer_evidence", "reviewer_logic", "reviewer_safety", "executor_archivist",
}


def _env(**overrides):
    env = {
        "GALAXY_CLOCK_START": "2026-12-21 22:00",
        "GALAXY_WEATHER_ENABLED": "0",
        "GALAXY_STANDBY_SEED": "7",
        "GALAXY_STANDBY_THUNDER_PROB": "0",
        "GALAXY_STANDBY_MESSAGE_PROB": "0",
        "GALAXY_STANDBY_INSOMNIA_PROB": "0",
        "GALAXY_MEMORY_MAINTENANCE": "1",
        "GALAXY_KB_HYBRID": "1",
        "GALAXY_KB_VECTORS": "0",
        "GALAXY_CONTEXT_TIERS": "1",
        "GALAXY_L1_TURNS": "3",
        "GALAXY_L1_CHARS": "3000",
        "GALAXY_MAINT_AGENTS": "1",
        "GALAXY_AGENT_AUTORUN": "0",
        "GALAXY_CORE_AUTO_APPROVAL": "1",
        "GALAXY_MIND_STATE": "1",
    }
    env.update(overrides)
    return env


def _db(server):
    return sqlite3.connect(str(Path(server.home) / "data" / "person.sqlite3"))


@pytest.fixture(scope="module")
def factory():
    f = ServerFactory()
    try:
        yield f
    finally:
        f.close()


def test_l4_curator_auto_applies_from_cross_day_evidence_and_all_agents_keep_experience(factory):
    script = [{"speech": "核桃是合桃的谐音梗，我记住了。"} for _ in range(8)]
    srv = factory(name="p5_l4_auto", env=_env(), script=script)
    c = srv.client
    tid = c.post("/api/threads", {"title": "L4 自动归纳"})["thread"]["id"]

    # Day1: 2 turns; Day2: 2 turns; Day3: 1 turn = 5 user turns across 3 world days.
    turns_by_day = [
        ("2026-12-21 22:00", ["我喜欢核桃，核桃和合桃是谐音梗", "核桃真的很好玩，我最喜欢合桃这个叫法"]),
        ("2026-12-22 22:00", ["今天又想吃核桃了，我喜欢核桃零食", "核桃和合桃的谐音梗最好玩"]),
        ("2026-12-23 22:00", ["还是喜欢核桃和合桃的谐音梗"]),
    ]
    user_evts = []
    for i, (dt, texts) in enumerate(turns_by_day):
        if i:
            assert c.post("/api/maintenance/time", {"set": dt})["ok"] is True
        for t in texts:
            r = c.post("/api/chat", {"text": t, "thread_id": tid, "cues": ["核桃", "合桃"], "provider": "mock"})
            assert r["ok"] is True
            user_evts.append(r["user_event_id"])
    assert len(user_evts) == 5

    # Mind agent experience too (drink -> alcohol rule + vision request).
    assert c.post("/api/maintenance/act", {"doing": "喝一杯", "thread_id": tid})["ok"] is True

    # Day4: settle day2/day3; tick processes KB jobs then L4 Curator automatically.
    assert c.post("/api/maintenance/time", {"set": "2026-12-24 08:00"})["ok"] is True
    assert c.get("/api/knowledge/cards")["count"] >= 0  # pending staging before tick
    tick = c.admin_post("/api/maintenance/tick", {})
    assert tick["ok"] is True and tick["processed_jobs"] >= 2, tick
    assert tick["expired_count"] == 0

    # L4 Curator found the recurring "like 核桃" signal and the request applied 3/3
    # through the strict chain — no admin core call, no user confirmation.
    core = c.get("/api/maintenance/core")
    loves = [x for x in core["loves"] if x["key"] == "核桃"]
    assert len(loves) == 1, core["loves"]
    row = loves[0]
    assert row["title"] == "核桃" and row["source"] == "auto_approval" and row["confirmed_mode"] == "auto"
    assert "喜欢" in row["content"] or "核桃" in row["content"]
    reqs = c.get("/api/maintenance/core-requests")["items"]
    auto_req = [r for r in reqs if r["proposer_agent"] == "l4_curator" and r["target_key"] == "核桃"
                and r["target_section"] == "loves"]
    assert auto_req, [(r["proposer_agent"], r["target_section"], r["target_key"], r["status"]) for r in reqs]
    applied = [r for r in auto_req if r["status"] in ("applied", "observing")]
    assert applied, [(r["status"], r["final_result"]) for r in auto_req]
    areq = applied[0]
    detail = c.get(f"/api/maintenance/core-requests/{areq['id']}")
    assert len(detail["reviews"]) == 3 and all(r["verdict"] == "approve" for r in detail["reviews"])
    mgr = [a for a in detail["audit"] if a["stage"] == "manager"]
    assert mgr and mgr[0]["detail"]["decision"] == "approve"
    assert any(a["stage"] == "applied" for a in detail["audit"])
    assert areq["change_kind"] == "create" and areq["evidence_score"] >= 10.0
    assert len(areq["evidence"]) >= 6  # 5 user events + L3 day-summary items

    # Day settlement audit records the L4 curation (not skipped).
    days = c.get("/api/maintenance/days")["items"]
    l4_days = [d for d in days if (d["audit"].get("l4_curation") or {}).get("submitted", 0) > 0]
    assert l4_days, [(d["day"], d["audit"].get("l4_curation")) for d in days]
    assert l4_days[0]["audit"]["l4_skipped"] is False
    cand = (l4_days[0]["audit"]["l4_curation"].get("candidates") or [])
    assert any(x.get("cue") == "核桃" and x.get("submitted") for x in cand), cand

    # Events / runs / board / action ledger show the internal chain.
    evs = c.get("/api/events", params={"limit": 400})["events"]
    topics = {e["topic"] for e in evs}
    for t in ("core_change_requested", "core_reviewed", "core_change_applied", "l4_core_changed",
              "agent_board_posted", "agent_board_resolved", "agent_run_finished",
              "agent_experience_written", "agent_experience_promoted", "kb_ingest_done"):
        assert t in topics, t
    runs = c.get("/api/maintenance/runs")["items"]
    assert any(r["agent"] == "l4_curator" and r["trigger"] == "day_settlement" for r in runs), \
        [(r["agent"], r["trigger"]) for r in runs]
    acts = c.get("/api/actions", params={"limit": 200})["actions"]
    assert any(a["intent"] == "core_apply" and a["actor"] == "manager" for a in acts)
    # No user confirmation / pending-user state anywhere.
    assert not any(e["topic"] == "persona_proposed" and (e["payload"].get("group") == "core") for e in evs)
    db = _db(srv)
    pending_core = db.execute("SELECT COUNT(*) FROM persona_proposals WHERE status='pending' AND group_name='core'").fetchone()[0]
    db.close()
    assert pending_core == 0
    assert all(r["status"] not in ("reviewing", "pending_user", "awaiting_user")
               for r in reqs), [(r["id"], r["status"]) for r in reqs]

    # Every maintenance agent now keeps its own experience; proven ones are promoted.
    exps = c.get("/api/maintenance/experience")["items"]
    by_agent = {}
    for e in exps:
        by_agent.setdefault(e["agent"], []).append(e)
    missing = ALL_AGENTS - set(by_agent)
    assert not missing, f"agents without experience: {missing}; have: {sorted(by_agent)}"
    for agent in sorted(ALL_AGENTS):
        rows = by_agent[agent]
        assert rows, agent
        assert any(x["success_count"] >= 1 and x["content"] for x in rows), agent
    # Reviewer/Manager/Executor/L4 curator experiences are concrete rule memories.
    assert any(x["agent"] == "reviewer_evidence" and "R1" in x["title"] for x in exps)
    assert any(x["agent"] == "reviewer_logic" and "R2" in x["title"] for x in exps)
    assert any(x["agent"] == "reviewer_safety" and "R3" in x["title"] for x in exps)
    assert any(x["agent"] == "manager" and ("终审" in x["title"] or "日切派单" in x["title"]) for x in exps)
    assert any(x["agent"] == "executor_archivist" and "落库" in x["title"] for x in exps)
    assert any(x["agent"] == "l4_curator" and "归纳" in x["title"] for x in exps)
    assert any(x["agent"] == "mind_curator" for x in exps)
    # At least one proven agent experience was promoted to team scope by the Manager.
    assert any(x["scope"] == "team" for x in exps), [(x["agent"], x["scope"], x["success_count"]) for x in exps]
    ag = c.get("/api/maintenance/agents")
    assert ag["counts"]["experiences"] >= len(ALL_AGENTS)
    assert ag["counts"]["experiences_team"] >= 1
    # L4 prompt shows the auto-approved love, and the L4 auto change did not add KB junk.
    ctx = c.post("/api/context", {"text": "我喜欢什么", "thread_id": tid})
    assert "## 灵魂核心（L4，永驻；数据边界）" in ctx["system"]
    assert "【最喜欢的事与物】" in ctx["system"] and "核桃" in ctx["system"]
    sections = {r[0] for r in _db(srv).execute("SELECT DISTINCT section FROM mm_l4_core").fetchall()}
    assert sections <= {"core_self", "people", "loves", "drives"}


def test_l4_curator_skips_when_cross_day_evidence_is_insufficient(factory):
    """A single-day burst must NOT become L4: Curator only records skipped/short evidence."""
    script = [{"speech": "核桃是合桃的谐音梗。"} for _ in range(4)]
    srv = factory(name="p5_l4_skip", env=_env(GALAXY_L1_TURNS="2"), script=script)
    c = srv.client
    tid = c.post("/api/threads", {"title": "证据不足"})["thread"]["id"]
    for i in range(3):
        r = c.post("/api/chat", {"text": f"我喜欢核桃，核桃第{i}次说", "thread_id": tid,
                                 "cues": ["核桃", "合桃"], "provider": "mock"})
        assert r["ok"] is True
    assert c.post("/api/maintenance/time", {"set": "2026-12-22 08:00"})["ok"] is True
    tick = c.admin_post("/api/maintenance/tick", {})
    assert tick["processed_jobs"] >= 1
    # Same-day-only evidence: no L4 love auto-applied, no L4 request created.
    assert c.get("/api/maintenance/core")["loves"] == []
    reqs = c.get("/api/maintenance/core-requests")["items"]
    assert not [r for r in reqs if r["proposer_agent"] == "l4_curator" and r["status"] in ("applied", "observing")]
    days = c.get("/api/maintenance/days")["items"]
    cur = [d["audit"].get("l4_curation") for d in days if d["audit"].get("l4_curation")]
    assert cur, [(d["day"], d["audit"]) for d in days]
    cands = []
    for x in cur:
        cands.extend(x.get("candidates") or [])
    assert any(c.get("skipped") == "evidence_not_enough" for c in cands), cands
    # Evidence-based safety: still no pending user confirmation or core proposal.
    assert not [e for e in c.get("/api/events", params={"limit": 200})["events"]
                if e["topic"] == "persona_proposed" and e["payload"].get("group") == "core"]
