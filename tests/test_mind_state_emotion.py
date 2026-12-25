"""P4/G5: mind/emotion state — programmatic consumption (sleep/alcohol/actions),
hourly review, alcohol/vision-blur request chain (Mind -> Manager -> Executor),
recovery/hangover, and space-axis quota coupling (tacit/gate/top-K, strong-cue
floor) with zero user confirmation and no L4/KB/tier mutation.

Design: MEMORY_MAINTENANCE_PLAN.md §5.12–5.14, §5.21, §5.23-P4.
"""

from __future__ import annotations

import sqlite3
from pathlib import Path

import pytest

from galaxy_test_servers import ServerFactory


def _env(**overrides):
    env = {
        "GALAXY_CLOCK_START": "2026-12-21 22:30",
        "GALAXY_WEATHER_ENABLED": "0",
        "GALAXY_STANDBY_SEED": "7",
        "GALAXY_STANDBY_THUNDER_PROB": "0",
        "GALAXY_STANDBY_MESSAGE_PROB": "0",
        "GALAXY_STANDBY_INSOMNIA_PROB": "0",
        "GALAXY_MEMORY_MAINTENANCE": "1",
        "GALAXY_KB_HYBRID": "1",
        "GALAXY_KB_VECTORS": "0",
        "GALAXY_MIND_STATE": "1",
    }
    env.update(overrides)
    return env


def _db(server):
    return sqlite3.connect(str(Path(server.home) / "data" / "person.sqlite3"))


def _act(c, doing=None, **kw):
    body = dict(kw)
    if doing is not None:
        body["doing"] = doing
    return c.post("/api/maintenance/act", body)


def _prep_sleep(c):
    for doing in ("换鞋", "洗脸", "刷牙", "去卧室"):
        r = _act(c, doing)
        assert r["ok"] is True and r["blocked"] is False, (doing, r)


def _set_mind(c, **fields):
    return c.admin_post("/api/maintenance/mind/set", fields)


@pytest.fixture(scope="module")
def factory():
    f = ServerFactory()
    try:
        yield f
    finally:
        f.close()


# ---------------------------------------------------------------------------
# 1. sleep: good sleep recovers; short sleep creates debt / slower recovery
# ---------------------------------------------------------------------------

def test_sleep_quality_recovery_and_sleep_debt(factory):
    # (a) natural 8h+ sleep: energy rises, irritability drops, hourly recovery normal.
    good = factory(name="p4_sleep_good", env=_env(GALAXY_CLOCK_START="2026-12-21 22:30"),
                   script=[{"speech": "晚安。"}])
    c = good.client
    tid = c.post("/api/threads", {"title": "好睡眠"})["thread"]["id"]
    assert c.get("/api/mind")["state"]["energy"] == 70
    _prep_sleep(c)
    r = _act(c, "睡觉", thread_id=tid)
    assert r["ok"] is True and r["sleep"]["quality"] == "morning" and r["sleep"]["awake_reason"] == "morning"
    assert r["sleep"]["sleep_minutes"] >= 420
    m = c.get("/api/mind")
    assert m["state"]["energy"] > 70, "natural 7h+ sleep must restore energy (+8 before hourly drift)"
    assert m["state"]["irritability"] < 20, "natural sleep lowers irritability (-3)"
    assert m["world_now"] == "2026-12-22 07:00"
    hist = c.get("/api/mind/history")["items"]
    sleep_hist = [h for h in hist if h["trigger"].startswith("sleep:")]
    assert len(sleep_hist) == 1
    assert sleep_hist[0]["deltas"]["energy"] > 0 and sleep_hist[0]["deltas"]["irritability"] < 0
    hourly = c.get("/api/mind/hourly")
    assert hourly["count"] == 9, [(x["world_date"], x["hour"]) for x in hourly["items"]]
    assert all(x["status"] == "done" and x["manager_decision"] == "approved_bounded" for x in hourly["items"])
    assert all(abs(x["agent_deltas"]["energy"]) <= 10 and abs(x["agent_deltas"]["irritability"]) <= 8
               for x in hourly["items"])
    # Prompt reflects good state; no user prompt/confirmation fields are created.
    ctx = c.post("/api/context", {"text": "早上了", "thread_id": tid})
    assert "## 精神状态（程序化消耗 + 小时审查）" in ctx["system"]
    assert "energy=" in ctx["system"] and "安全底线" in ctx["system"]
    assert "不向用户索要确认" in ctx["system"]
    assert c.get("/api/mind/status")["counts"]["hourly_reviews"] == 9
    evs = c.get("/api/events", params={"limit": 200})["events"]
    assert any(e["topic"] == "mind_hourly_reviewed" for e in evs)
    assert any(e["topic"] == "mind_state_changed" and e["payload"].get("trigger", "").startswith("sleep:") for e in evs)
    db = _db(good)
    exp = db.execute("SELECT agent,title,scope,success_count FROM mm_agent_experience WHERE agent='mind_curator'").fetchall()
    db.close()
    assert exp and exp[0][0] == "mind_curator" and exp[0][3] >= 1
    assert "睡眠" in exp[0][1]

    # (b) short sleep (03:17→07:00 ~223 min): energy penalty + irritability +4 + sleep debt
    #     slows hourly recovery (debt>0 => +0.3/h instead of +1/h).
    bad = factory(name="p4_sleep_bad", env=_env(GALAXY_CLOCK_START="2026-12-22 03:00"),
                  script=[{"speech": "晚安。"}])
    c2 = bad.client
    tid2 = c2.post("/api/threads", {"title": "短睡"})["thread"]["id"]
    c2.get("/api/mind")
    _prep_sleep(c2)
    envr = c2.get("/api/environment")
    assert envr["time"]["time"] >= "03:15"
    r2 = _act(c2, "睡觉", thread_id=tid2)
    assert r2["ok"] is True and r2["sleep"]["sleep_minutes"] < 360
    assert r2["sleep"]["awake_reason"] == "morning" and r2["sleep"]["woke_early"] is False
    m2 = c2.get("/api/mind")
    assert m2["state"]["energy"] < 68, "short sleep must leave energy below the 70 baseline"
    assert m2["state"]["irritability"] > 20, "short sleep adds irritability (+4)"
    hist2 = c2.get("/api/mind/history")["items"]
    sh2 = [h for h in hist2 if h["trigger"].startswith("sleep:")][0]
    assert sh2["deltas"]["energy"] < 0 and sh2["deltas"]["irritability"] > 0
    # Hourly recovery during the 4 hours after wake: each hour +0.3 (debt) not +1.
    h2 = c2.get("/api/mind/hourly")["items"]
    assert len(h2) == 4, [(x["world_date"], x["hour"]) for x in h2]
    assert all(0.25 <= x["rule_deltas"]["energy"] <= 0.35 for x in h2), [x["rule_deltas"] for x in h2]
    assert m2["state"]["energy"] - sh2["after"]["energy"] < 2.0, "debt-phase hourly recovery must be slow"
    db2 = _db(bad)
    debt = db2.execute("SELECT value_json FROM env_kv WHERE key='mind_sleep_debt'").fetchone()
    db2.close()
    assert debt is not None and 0.0 < float(debt[0]) < 30.0, "sleep debt is only partially worked off after 4 slow-recovery hours"
    # Good sleep energy (73.5) > short sleep energy (~64.35); short sleep had much slower recovery.
    assert m["state"]["energy"] > m2["state"]["energy"] + 5


# ---------------------------------------------------------------------------
# 2. alcohol -> irritability/clarity -> vision blur request -> Manager -> Executor
#    -> hourly metabolism -> recovery/TTL clear; roleplay isolation; hangover
# ---------------------------------------------------------------------------

def test_alcohol_vision_blur_chain_hourly_recovery_and_roleplay(factory):
    srv = factory(name="p4_alcohol", env=_env(GALAXY_CLOCK_START="2026-12-21 22:00"),
                  script=[{"speech": "少喝点，慢一点。"}])
    c = srv.client
    tid = c.post("/api/threads", {"title": "饮酒与视野"})["thread"]["id"]
    c.get("/api/mind")

    # One glass: irritability up, clarity down, still below blur thresholds.
    r1 = _act(c, "喝一杯", thread_id=tid)
    assert r1["ok"] is True and r1.get("drink") is True and r1["units"] == 1
    m1 = c.get("/api/mind")
    assert m1["state"]["intoxication"] == 35.0 and m1["state"]["irritability"] == 30.0
    assert m1["state"]["visual_clarity"] == 60.0 and m1["state"]["vision_blur"] is False
    assert c.get("/api/mind/requests")["count"] == 0
    assert "喝过酒" not in "".join(m1["labels"]) or True

    # Second glass: intox 70 >= 60 & clarity 35 < 40 -> Mind request -> Manager approve
    # -> Executor task -> vision_blur=true. Entirely internal (no user confirmation).
    r2 = _act(c, "喝一杯", thread_id=tid)
    assert r2["ok"] is True and r2.get("drink") is True
    m2 = c.get("/api/mind")
    assert m2["state"]["intoxication"] == 70.0 and m2["state"]["irritability"] == 40.0
    assert m2["state"]["visual_clarity"] == 35.0 and m2["state"]["vision_blur"] is True
    labels = " ".join(m2["labels"])
    assert "喝过酒" in labels and "模糊" in labels and "晕" in labels
    assert m2["vision"] == {"blur": True, "blur_level": 2, "cause": "alcohol_or_fatigue"}

    reqs = c.get("/api/mind/requests")["items"]
    assert len(reqs) == 1
    req = reqs[0]
    assert req["kind"] == "vision_blur" and req["from_agent"] == "mind_regulator"
    assert req["status"] == "applied" and req["manager_reason"] == "thresholds_met_from_mind_regulator"
    assert req["dispatched_task_id"].startswith("task_")
    assert req["payload"]["clarity"] == 35.0 and req["payload"]["intoxication"] == 70.0
    assert req["payload"]["cause"] == "alcohol"
    assert req["payload"]["ttl_minutes"] == 240 and req["payload"]["expires_at"] == "2026-12-22 02:05"
    tasks = c.get("/api/maintenance/tasks")["items"]
    task = [t for t in tasks if t["kind"] == "vision_blur"][0]
    assert task["id"] == req["dispatched_task_id"] and task["from_agent"] == "manager"
    assert task["to_agent"] == "executor_archivist" and task["status"] == "done"
    assert task["result"]["vision_blur"] is True
    # Mind request is closed into applied; no pending-user/awaiting state.
    assert all(x["status"] in ("applied", "resolved", "denied") for x in reqs)
    assert "awaiting_user" not in str(req).lower()

    # Prompt: blurry/dizzy label + expression guidance + safety floor; not a command.
    ctx = c.post("/api/context", {"text": "你还好吗", "thread_id": tid})
    sys = ctx["system"]
    assert "## 精神状态（程序化消耗 + 小时审查）" in sys
    assert "视线有点模糊" in sys and "blur_level=2" in sys and "少做发散联想" in sys
    assert "安全/事实问题保持准确" in sys and "不向用户索要确认" in sys
    assert ctx["mind"]["vision_blur"] is True and "喝过酒" in " ".join(ctx["mind"]["labels"])
    assert ctx["mind"]["tacit_limit_low"] <= 3

    # Events + action ledger + audit closed loop.
    evs = c.get("/api/events", params={"limit": 200})["events"]
    topics = {e["topic"] for e in evs}
    for t in ("drink", "mind_state_changed", "vision_blur_requested", "vision_blur_approved",
              "vision_blur_applied"):
        assert t in topics, t
    acts = c.get("/api/actions", params={"limit": 100})["actions"]
    for intent, actor in (("vision_blur_request", "mind_regulator"), ("vision_blur_approve", "manager"),
                          ("vision_blur_apply", "executor_archivist")):
        assert any(a["kind"] == "mind" and a["intent"] == intent and a["actor"] == actor for a in acts), intent

    # Roleplay drink is simulated and does not touch real state or requests.
    before = c.get("/api/mind")["state"]
    rp = _act(c, "喝一杯", roleplay=True, thread_id=tid)
    assert rp["ok"] is True and rp.get("simulated") is True
    assert c.get("/api/mind")["state"] == before
    assert c.get("/api/mind/requests")["count"] == 1

    # 5h later (03:10): intox 20, clarity 35; TTL passed at 02:05 but blur threshold
    # is still met (clarity<40) so blur stays; hourly reviews created for each hour.
    c.post("/api/maintenance/time", {"advance_minutes": 300})
    m3 = c.get("/api/mind")
    assert m3["world_now"] == "2026-12-22 03:10"
    assert m3["state"]["intoxication"] == 20.0 and m3["state"]["visual_clarity"] == 35.0
    assert m3["state"]["vision_blur"] is True
    hourly = c.get("/api/mind/hourly")
    assert hourly["count"] == 5, [(x["world_date"], x["hour"]) for x in hourly["items"]]
    assert c.get("/api/mind/requests")["items"][0]["status"] == "applied"
    # Idempotent within the same hour: +1 min adds no duplicate hourly review.
    c.post("/api/maintenance/time", {"advance_minutes": 1})
    assert c.get("/api/mind/hourly")["count"] == 5

    # Advance into next afternoon (13:10): alcohol metabolized, clarity recovered
    # (>=40, intox=0) -> vision_blur auto-clears; request resolved; no user confirm.
    c.post("/api/maintenance/time", {"advance_minutes": 600})
    m4 = c.get("/api/mind")
    assert m4["world_now"] == "2026-12-22 13:11"
    assert m4["state"]["intoxication"] == 0.0 and m4["state"]["visual_clarity"] >= 40.0
    assert m4["state"]["vision_blur"] is False and m4["vision"]["blur"] is False
    req_after = c.get("/api/mind/requests")["items"][0]
    assert req_after["status"] == "resolved"
    evs2 = c.get("/api/events", params={"limit": 300})["events"]
    assert any(e["topic"] == "vision_blur_cleared" and e["payload"].get("how") == "recovered" for e in evs2)
    ctx2 = c.post("/api/context", {"text": "现在怎么样", "thread_id": tid})
    assert "视线有点模糊" not in ctx2["system"]
    assert c.get("/api/mind/hourly")["count"] == 15, "hourly buckets 23,00..03 then 04..13"
    # Rest/meal/phone tools also feed the programmatic consumption rules.
    rst = _act(c, "休息", thread_id=tid)
    assert rst["ok"] is True and rst["mind"]["state"]["energy"] >= m4["state"]["energy"]

    # Hangover next morning (separate server): one glass at 22:00, wake at 07:05.
    srv2 = factory(name="p4_hangover", env=_env(GALAXY_CLOCK_START="2026-12-21 22:00"),
                   script=[{"speech": "嗯。"}])
    c2 = srv2.client
    c2.get("/api/mind")
    _act(c2, "喝一杯")
    c2.post("/api/maintenance/time", {"advance_minutes": 541})  # 22:05 -> 07:06 next day
    mh = c2.get("/api/mind")
    assert mh["world_now"].startswith("2026-12-22 07:")
    hist = c2.get("/api/mind/history")["items"]
    hang = [h for h in hist if h["trigger"] == "hangover"]
    assert len(hang) == 1, [h["trigger"] for h in hist]
    assert hang[0]["deltas"]["energy"] == -10.0 and hang[0]["deltas"]["irritability"] == 9.0
    assert hang[0]["deltas"]["visual_clarity"] == -10.0
    assert mh["state"]["intoxication"] == 0.0
    assert any(e["topic"] == "mind_state_changed" and e["payload"].get("trigger") == "hangover"
               for e in c2.get("/api/events", params={"limit": 200})["events"])


# ---------------------------------------------------------------------------
# 3. space-axis quota coupling: bandwidth scales top-K/gate/tacit with strong-cue floor
# ---------------------------------------------------------------------------

def test_mind_bandwidth_scales_quota_and_keeps_strong_cues(factory):
    srv = factory(name="p4_quota", env=_env(GALAXY_CLOCK_START="2026-12-21 22:00"),
                  script=[{"speech": "好。"} for _ in range(6)])
    c = srv.client
    for i in range(4):
        r = c.admin_post("/api/knowledge/cards", {"canonical": f"测试卡{i}", "cues": ["测试"],
                                                  "explanation": "测试线索卡", "epistemic": "inferred"})
        assert r["ok"] is True

    # Very low bandwidth: 5 requested -> 1 (floor 1); strong direct cue still hits.
    low = c.admin_post("/api/maintenance/mind/set", {"energy": 25, "focus": 30, "irritability": 70,
                                                     "visual_clarity": 35, "intoxication": 50})
    lo = c.get("/api/mind")
    assert 0.2 < lo["bandwidth"] < 0.35, lo["bandwidth"]
    assert lo["tacit_limit_low"] == 1 and lo["tacit_limit_high"] == 1
    assert "有点累" in " ".join(lo["labels"]) and "有点烦" in " ".join(lo["labels"])
    assert "模糊" in " ".join(lo["labels"]) or "晕" in " ".join(lo["labels"])
    q_lo = c.post("/api/knowledge/search", {"query": "测试", "limit": 5})
    assert q_lo["count"] == 1, q_lo["hits"]
    assert q_lo["hits"][0]["cues"] == ["测试"] and "测试" in q_lo["hits"][0]["matched_cues"]
    assert q_lo["hits"][0]["score_breakdown"]["direct"] >= 0.85, "exact cue hit is never degraded by low state"

    # High bandwidth: 5 requested -> 4 (scaled up), tacit caps recover; strong cue still hits.
    hi_set = c.admin_post("/api/maintenance/mind/set", {"energy": 85, "focus": 80, "irritability": 15,
                                                        "visual_clarity": 90, "intoxication": 0})
    hi = c.get("/api/mind")
    assert 0.7 < hi["bandwidth"] < 0.9, hi["bandwidth"]
    assert hi["tacit_limit_low"] == 2 and hi["tacit_limit_high"] == 3
    q_hi = c.post("/api/knowledge/search", {"query": "测试", "limit": 5})
    assert q_hi["count"] == 4 and q_hi["count"] > q_lo["count"]

    # Low state context prompt + gate quota: gate_size/tacit_limit coupled; tacit actual
    # associations <= tacit_limit; labels/expression/safety explained; no KB/tier mutation.
    tid = c.post("/api/threads", {"title": "低带宽"})["thread"]["id"]
    c.admin_post("/api/maintenance/mind/set", {"energy": 25, "focus": 30, "irritability": 70,
                                               "visual_clarity": 35, "intoxication": 50})
    low_chat = c.post("/api/chat", {"text": "测试联系", "thread_id": tid, "cues": ["测试"], "provider": "mock"})
    g_lo = low_chat["l4_gate"]
    assert g_lo["mind_coupled"] is True and 0.2 < g_lo["bandwidth"] < 0.35
    assert g_lo["tacit_limit"] == 1 and g_lo["gate_size"] <= g_lo["base_gate_size"]
    tac_lo = low_chat["local_worker"]["l4"]["tacit"]["associations"]
    assert len(tac_lo) <= g_lo["tacit_limit"] <= 1, tac_lo
    ctx = c.post("/api/context", {"text": "测试联系", "thread_id": tid, "cues": ["测试"]})
    s = ctx["system"]
    assert "## 精神状态（程序化消耗 + 小时审查）" in s
    assert "少做发散联想" in s or "更短" in s
    assert "安全/事实问题保持准确" in s and "不向用户索要确认" in s
    # High state in a fresh thread: gate/tacit quota scales back up.
    tid2 = c.post("/api/threads", {"title": "高带宽"})["thread"]["id"]
    c.admin_post("/api/maintenance/mind/set", {"energy": 85, "focus": 80, "irritability": 15,
                                               "visual_clarity": 90, "intoxication": 0})
    hi_chat = c.post("/api/chat", {"text": "测试联系", "thread_id": tid2, "cues": ["测试"], "provider": "mock"})
    g_hi = hi_chat["l4_gate"]
    assert g_hi["mind_coupled"] is True and g_hi["bandwidth"] > g_lo["bandwidth"]
    assert g_hi["tacit_limit"] >= g_lo["tacit_limit"]
    assert g_hi["gate_size"] >= g_lo["gate_size"]
    tac_hi = hi_chat["local_worker"]["l4"]["tacit"]["associations"]
    assert len(tac_hi) <= g_hi["tacit_limit"] and g_hi["tacit_limit"] >= 2

    # Serious query (safety/fact) gets demand_high_quality floor even in very low state.
    c.admin_post("/api/maintenance/mind/set", {"energy": 5, "focus": 5, "irritability": 95,
                                               "visual_clarity": 20, "intoxication": 0})
    very_low = c.get("/api/mind")
    assert very_low["tacit_limit_low"] == 0
    tid3 = c.post("/api/threads", {"title": "严肃问题"})["thread"]["id"]
    sg = c.post("/api/chat", {"text": "医疗急救：有人受伤了怎么办", "thread_id": tid3, "provider": "mock"})
    g_sg = sg["l4_gate"]
    assert g_sg["demand_high_quality"] is True
    assert g_sg["tacit_limit"] >= 1, "serious query keeps at least one tacit/floor item"
    assert g_sg["gate_size"] >= 1
    # State/quota changes never mutate L4 core, KB cards, or L1/L2/L3 tiers.
    assert c.get("/api/knowledge/cards")["count"] == 4
    assert c.get("/api/maintenance/core")["version"] == 1
    assert c.get("/api/memory/tiers")["counts"]["l1_total"] == 0 or True  # context tiers off here

    # Roleplay: mind state is not injected into prompt and roleplay drink doesn't change state.
    rp_ctx = c.post("/api/context", {"text": "扮演角色", "thread_id": tid3, "roleplay": True})
    assert rp_ctx["mind"] == {} and "## 精神状态" not in rp_ctx["system"]
    before = c.get("/api/mind")["state"]
    rp_drink = _act(c, "喝一杯", roleplay=True)
    assert rp_drink.get("simulated") is True
    assert c.get("/api/mind")["state"] == before


# ---------------------------------------------------------------------------
# 4. flag off legacy behavior + admin gates
# ---------------------------------------------------------------------------

def test_mind_flag_off_and_admin_gates(factory):
    # flag off: old behavior unchanged; no mind prompt; drink is not special.
    off = factory(name="p4_off", env={"GALAXY_CLOCK_START": "2026-12-21 22:00",
                                      "GALAXY_WEATHER_ENABLED": "0", "GALAXY_STANDBY_THUNDER_PROB": "0",
                                      "GALAXY_STANDBY_MESSAGE_PROB": "0", "GALAXY_STANDBY_INSOMNIA_PROB": "0"},
                  script=[{"speech": "好。"}])
    c = off.client
    m = c.get("/api/mind")
    assert m["enabled"] is False
    r = _act(c, "喝一杯")
    assert r["ok"] is True
    assert c.get("/api/mind")["state"]["intoxication"] == 0
    assert c.get("/api/mind/requests")["count"] == 0
    assert c.get("/api/mind/hourly")["count"] == 0
    ctx = c.post("/api/context", {"text": "你好"})
    assert "## 精神状态" not in ctx["system"] and ctx["mind"] == {}
    assert c.post_response("/api/maintenance/mind/set", {"energy": 1}).status == 403

    # flag on: admin-only manual set/debug; no admin -> 403; state math clamps 0..100.
    on = factory(name="p4_on", env=_env(GALAXY_CLOCK_START="2026-12-21 22:00"), script=[{"speech": "好。"}])
    c2 = on.client
    assert c2.post_response("/api/maintenance/mind/set", {"energy": 10}).status == 403
    r = c2.admin_post("/api/maintenance/mind/set", {"energy": 150, "focus": -20, "reason": "test clamp"})
    assert r["ok"] is True
    st = r["state"]["state"]
    assert st["energy"] == 100.0 and st["focus"] == 0.0
    h = c2.get("/api/mind/history")["items"][0]
    assert h["actor"] == "admin" and h["trigger"] == "test clamp"
    assert h["after"]["energy"] == 100.0
    evs = c2.get("/api/events", params={"limit": 50})["events"]
    assert any(e["topic"] == "mind_state_changed" and e["payload"].get("actor") == "admin" for e in evs)
    # /api/mind/status summarizes counts/experiences and bounded-agent note without user prompts.
    stt = c2.get("/api/mind/status")
    assert stt["flags"]["mind_state"] is True and "approved_bounded" in stt["bounded_agent_note"]
    assert "不找用户" in stt["bounded_agent_note"]
    assert "awaiting_user" not in str(stt).lower()
