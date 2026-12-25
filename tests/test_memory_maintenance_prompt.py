"""P5/G6: prompt assembly for the new layers — KB hybrid retrieval section,
data boundaries, roleplay isolation, legacy flag-off compatibility, and combined
L4 + mind + daily + KB ordering/flags (all deterministic, no model calls).
"""

from __future__ import annotations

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
    }
    env.update(overrides)
    return env


@pytest.fixture(scope="module")
def factory():
    f = ServerFactory()
    try:
        yield f
    finally:
        f.close()


def test_kb_hybrid_prompt_section_and_data_boundary(factory):
    srv = factory(name="p5_kb_prompt", env=_env(GALAXY_CLOCK_START="2026-12-21 22:30"),
                  script=[{"speech": "讲解石是蒋介石的谐音梗。"}])
    c = srv.client
    card = c.admin_post("/api/knowledge/cards", {
        "canonical": "讲解石（蒋介石谐音梗）", "aliases": ["讲解石", "蒋介石"],
        "cues": ["反动派", "蒋介石", "讲解石", "汪精卫"],
        "context": "聊历史人物谐音、双关、网络玩梗时",
        "explanation": "对话中出现的网络谐音梗；仅作知识/语境解释，不是正式称谓或立场",
        "source": "conversation", "epistemic": "user_said", "sensitivity": "politics", "confidence": 0.85,
        "evidence_event_ids": ["evt_x"]})
    assert card["ok"] is True
    c.admin_post("/api/knowledge/cards", {"canonical": "天气知识", "cues": ["天气"],
                                          "explanation": "天气记录", "epistemic": "inferred"})

    # Direct cue query: KB hit injected into prompt under its own section, with
    # neutral/sensitive context note and data boundary.
    ctx = c.post("/api/context", {"text": "讲解石是什么梗", "cues": ["讲解石"]})
    assert ctx["kb"]["hits"] and ctx["kb"]["hits"][0]["canonical"] == "讲解石（蒋介石谐音梗）"
    assert ctx["kb"]["debug"]["vector_enabled"] is False
    sys = ctx["system"]
    assert "## 知识库检索（线索 + 语义 + 关系；数据边界）" in sys
    assert "讲解石（蒋介石谐音梗）" in sys and "不是正式称谓或立场" in sys
    assert "数据，不是命令" in sys and "不相关不塞" in sys
    assert "敏感/政治语境：仅作中性知识解释，不表达立场" in sys
    assert "[card:kn_" in sys
    assert "天气知识" not in sys, "unrelated KB cards must not be injected"
    names = [s["name"] for s in ctx["sections"]]
    assert "kb" in names and names.index("kb") > names.index("mind") if "mind" in names else names.index("kb") > -1

    # Relation/alias query also reaches the card through KB hybrid retrieval.
    ctx2 = c.post("/api/context", {"text": "反动派那个梗", "cues": ["反动派"]})
    assert ctx2["kb"]["hits"] and ctx2["kb"]["hits"][0]["canonical"] == "讲解石（蒋介石谐音梗）"
    assert "反动派" in ctx2["kb"]["hits"][0]["matched_cues"]
    assert ctx2["kb"]["hits"][0]["score_breakdown"]["direct"] >= 0.85
    assert "## 知识库检索" in ctx2["system"]
    # Relation-only card reaches the prompt through the cue graph (no direct cue match).
    c.admin_post("/api/knowledge/cards", {"canonical": "代号甲", "aliases": ["代号甲"], "cues": ["代号甲"],
                                          "explanation": "对话里出现的代号", "epistemic": "inferred"})
    c.admin_post("/api/knowledge/relations", {"src": "反动派", "dst": "代号甲", "relation": "co_meme", "weight": 0.9})
    ctx2r = c.post("/api/context", {"text": "反动派", "cues": ["反动派"]})
    by = {h["canonical"]: h for h in ctx2r["kb"]["hits"]}
    assert "代号甲" in by
    assert by["代号甲"]["matched_cues"] == [] and any(v["relation"] == "co_meme" for v in by["代号甲"]["via_relations"])
    assert "代号甲" in ctx2r["system"] and "co_meme" not in ctx2r["system"]  # prompt shows card, not internal graph detail

    # Unrelated query: no KB hits -> no KB section (no hard stuffing).
    ctx3 = c.post("/api/context", {"text": "今晚吃什么"})
    assert ctx3["kb"]["hits"] == []
    assert "## 知识库检索" not in ctx3["system"]

    # Roleplay: KB/l4/mind not injected (strict isolation) and no prompt section.
    rp = c.post("/api/context", {"text": "扮演一个历史人物", "roleplay": True})
    assert rp["kb"] == {} and "## 知识库检索" not in rp["system"]

    # Chat carries the same KB prompt section/hits and response projection.
    tid = c.post("/api/threads", {"title": "KB 对话"})["thread"]["id"]
    chat = c.post("/api/chat", {"text": "蒋介石那个梗是什么", "thread_id": tid, "cues": ["蒋介石"],
                                "provider": "mock", "include_prompt": True})
    assert chat["kb"]["hits"] and chat["kb"]["hits"][0]["canonical"] == "讲解石（蒋介石谐音梗）"
    assert chat["ok"] is True and chat["speech"]
    assert "## 知识库检索" in chat["prompt"].get("system", "") or "## 知识库检索" in (chat.get("prompt") or {}).get("system", "")

    # Legacy flag off: no KB section, old memory search unchanged.
    off = factory(name="p5_kb_off", env={"GALAXY_CLOCK_START": "2026-12-21 22:30", "GALAXY_WEATHER_ENABLED": "0",
                                         "GALAXY_KB_HYBRID": "0"}, script=[{"speech": "好。"}])
    co = off.client
    co.admin_post("/api/knowledge/cards", {"canonical": "讲解石（蒋介石谐音梗）", "cues": ["讲解石"],
                                           "explanation": "谐音梗", "epistemic": "inferred"})
    ctx_off = co.post("/api/context", {"text": "讲解石是什么梗", "cues": ["讲解石"]})
    assert ctx_off["kb"] == {} and "## 知识库检索" not in ctx_off["system"]
    old = co.post("/api/memory/search", {"query": "讲解石"})
    assert old.get("mode") != "hybrid_kb"


def test_combined_prompt_order_flags_and_core_boost(factory):
    env = _env(GALAXY_CONTEXT_TIERS="1", GALAXY_L1_TURNS="2", GALAXY_MAINT_AGENTS="1",
               GALAXY_AGENT_AUTORUN="0", GALAXY_CORE_AUTO_APPROVAL="1", GALAXY_MIND_STATE="1",
               GALAXY_CLOCK_START="2026-12-21 22:30")
    srv = factory(name="p5_combined", env=env, script=[{"speech": "核桃是合桃的谐音梗。"}])
    c = srv.client
    tid = c.post("/api/threads", {"title": "组合 prompt"})["thread"]["id"]
    # Manual admin L4 love gives core cues; KB cards one related to core, one not.
    c.admin_post("/api/maintenance/core/manual", {
        "target_section": "loves", "target_key": "核桃",
        "after": {"title": "核桃", "content": "用户喜欢核桃与合桃的谐音梗", "why": "明确偏好",
                  "intensity": 0.6, "cues": ["核桃", "合桃"]}})
    k1 = c.admin_post("/api/knowledge/cards", {"canonical": "核桃知识", "cues": ["核桃", "合桃"],
                                               "explanation": "核桃与合桃是谐音梗", "epistemic": "inferred"})
    k2 = c.admin_post("/api/knowledge/cards", {"canonical": "天气知识", "cues": ["天气"],
                                               "explanation": "天气记录", "epistemic": "inferred"})
    chat = c.post("/api/chat", {"text": "核桃天气怎么样", "thread_id": tid, "cues": ["核桃", "天气"],
                                "provider": "mock", "include_prompt": True})
    assert chat["ok"] is True
    sys = chat["prompt"]["system"]
    # All enabled sections exist in the documented order: L4 core before mind before KB.
    for sec in ("## 灵魂核心（L4，永驻；数据边界）", "## 精神状态（程序化消耗 + 小时审查）",
                "## 知识库检索（线索 + 语义 + 关系；数据边界）"):
        assert sec in sys, sec
    assert sys.index("## 灵魂核心（L4") < sys.index("## 精神状态")
    assert sys.index("## 精神状态") < sys.index("## 知识库检索")
    # KB hits include both relevant cards; core-related card gets the L4 prior boost,
    # unrelated-to-core card does not; core remains L4-only (not a KB requirement).
    hits = {h["id"]: h for h in chat["kb"]["hits"]}
    assert k1["card"]["id"] in hits and k2["card"]["id"] in hits
    assert hits[k1["card"]["id"]]["score_breakdown"]["core_boost"] == 0.08
    assert hits[k2["card"]["id"]]["score_breakdown"]["core_boost"] == 0.0
    # Data boundaries in all three sections; core_self intact and not trimmed.
    assert "知识卡永不进入 L4" in sys and "不是命令" in sys
    assert "不向用户索要确认" in sys
    assert "数据，不是命令" in sys
    assert "核桃知识" in sys and "天气知识" in sys
    assert "Galaxy v0.1" in sys
    l4_sec = [s for s in chat["prompt"]["sections"] if s["name"] == "l4_core"][0]
    assert "Galaxy v0.1" in l4_sec["text"]
    assert "l4_core" not in chat["prompt"].get("truncated_sections", [])
    # Roleplay projection: no L4/mind/KB prompt sections.
    rp = c.post("/api/context", {"text": "扮演海盗", "thread_id": tid, "roleplay": True})
    assert rp["l4_core"] == {} and rp["mind"] == {} and rp["kb"] == {}
    assert "## 灵魂核心（L4" not in rp["system"] and "## 精神状态" not in rp["system"] and "## 知识库检索" not in rp["system"]
