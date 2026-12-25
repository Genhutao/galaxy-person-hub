"""P0/G1: knowledge base, cue graph, hybrid cue+vector retrieval, admin CRUD,
events/audit, legacy backfill, embeddings (local/hash/none/failure), and the
space-axis/old-debt fixes for the existing L4 gate.

Design reference: galaxy_plugin/docs/MEMORY_MAINTENANCE_PLAN.md §5.4, §5.19,
§5.23-P0, §2.3–2.8. Legacy `/api/memory*` behavior must stay unchanged unless
`hybrid=true` is explicitly requested.
"""

from __future__ import annotations

import json
import sqlite3
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

from galaxy_test_servers import ServerFactory, find_free_port


# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

class EmbedMock:
    """Deterministic OpenAI-compatible /v1/embeddings mock.

    Keyword groups map to fixed vectors so tests can exercise the vector path
    independently from cue/alias matches:
      - 讲解石/蒋介石/汪精卫/反动派/光头/历史人物/谐音/梗 -> e0-like
      - 鱼 -> e1; 天气 -> e2; unknown -> e3
    """

    def __init__(self, mode: str = "ok"):
        self.mode = mode
        self.requests: list[dict] = []
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):  # noqa: N802
                n = int(self.headers.get("Content-Length", "0") or 0)
                raw = self.rfile.read(n) if n else b"{}"
                try:
                    body = json.loads(raw or b"{}")
                except Exception:
                    body = {}
                txt = str(body.get("input", ""))
                outer.requests.append({"path": self.path, "auth": self.headers.get("Authorization", ""),
                                       "input": txt, "model": body.get("model", "")})
                if outer.mode == "fail":
                    out = b'{"error":"embedding down"}'
                    self.send_response(500)
                else:
                    out = json.dumps({"object": "list", "model": "test-embed",
                                      "data": [{"object": "embedding", "index": 0, "embedding": outer.vector_for(txt)}]},
                                     ensure_ascii=False).encode("utf-8")
                    self.send_response(200)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

            def log_message(self, *_args):
                pass

        self.port = find_free_port()
        self.url = f"http://127.0.0.1:{self.port}/v1"
        self.httpd = ThreadingHTTPServer(("127.0.0.1", self.port), Handler)
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    @staticmethod
    def vector_for(text: str):
        if any(k in text for k in ("讲解石", "蒋介石", "汪精卫", "反动派", "光头", "历史人物", "谐音", "梗")):
            return [1.0, 0.2, 0.0, 0.0]
        if "鱼" in text:
            return [0.0, 1.0, 0.0, 0.0]
        if "天气" in text:
            return [0.0, 0.0, 1.0, 0.0]
        return [0.0, 0.0, 0.0, 1.0]

    def close(self):
        try:
            self.httpd.shutdown()
            self.httpd.server_close()
        except Exception:
            pass


def _env(embed: EmbedMock | None = None, **overrides):
    env = {
        "GALAXY_CLOCK_START": "2026-12-21 22:30",
        "GALAXY_WEATHER_ENABLED": "0",
        "GALAXY_STANDBY_SEED": "7",
        "GALAXY_STANDBY_THUNDER_PROB": "0",
        "GALAXY_STANDBY_MESSAGE_PROB": "0",
        "GALAXY_STANDBY_INSOMNIA_PROB": "0",
        "GALAXY_MEMORY_MAINTENANCE": "1",
        "GALAXY_KB_HYBRID": "1",
        "GALAXY_KB_VECTORS": "1",
    }
    if embed is not None:
        env.update({
            "GALAXY_EMBED_PROVIDER": "local_openai",
            "GALAXY_EMBED_BASE_URL": embed.url,
            "GALAXY_EMBED_MODEL": "test-embed",
            "GALAXY_EMBED_TIMEOUT": "3",
        })
    else:
        env.setdefault("GALAXY_EMBED_PROVIDER", "none")
    env.update(overrides)
    return env


def _db(server):
    return sqlite3.connect(str(Path(server.home) / "data" / "person.sqlite3"))


def _card(**over):
    base = {
        "canonical": "讲解石（蒋介石谐音梗）",
        "kind": "knowledge",
        "aliases": ["讲解石", "蒋介石"],
        "cues": ["反动派", "蒋介石", "讲解石", "汪精卫"],
        "related_cues": ["汪精卫", "反动派"],
        "relations": [
            {"type": "homophone", "target": "蒋介石", "weight": 0.95, "note": "讲解石≈蒋介石的谐音+凑含义玩法"},
            {"type": "co_meme", "target": "汪精卫/反动派", "weight": 0.8, "note": "常并提的同类历史人物梗"},
        ],
        "context": "聊历史人物谐音、双关、网络玩梗时",
        "explanation": "对话中出现的网络谐音梗；仅作知识/语境解释，不是正式称谓或立场",
        "examples": ["讲解石是谁"],
        "source": "conversation",
        "epistemic": "user_said",
        "confidence": 0.85,
        "sensitivity": "politics",
        "importance": 0.8,
        "evidence_event_ids": ["evt_evidence_1"],
    }
    base.update(over)
    return base


def _search(c, query, **kw):
    body = {"query": query, "limit": 5, **kw}
    return c.post("/api/knowledge/search", body)


def _ids(res):
    return [h["id"] for h in res["hits"]]


@pytest.fixture(scope="module")
def factory():
    f = ServerFactory()
    try:
        yield f
    finally:
        f.close()


@pytest.fixture
def mocks():
    created: list[EmbedMock] = []

    def make(mode: str = "ok"):
        m = EmbedMock(mode)
        created.append(m)
        return m

    try:
        yield make
    finally:
        for m in created:
            m.close()


# ---------------------------------------------------------------------------
# status/config/admin + CRUD + events/audit
# ---------------------------------------------------------------------------

def test_kb_status_config_admin_gate_crud_and_audit(factory, mocks):
    emb = mocks("ok")
    srv = factory(name="kb_crud", env=_env(emb, GALAXY_EMBED_API_KEY="secret-embed-key"))
    c = srv.client

    st = c.get("/api/knowledge/status")
    assert st["ok"] is True
    assert st["flags"]["memory_maintenance"] is True and st["flags"]["kb_hybrid"] is True
    assert st["flags"]["kb_vectors"] is True and st["flags"]["embed_provider"] == "local_openai"
    assert st["embedding"]["enabled"] is True and st["embedding"]["model"] == "test-embed"
    assert st["counts"]["cards_active"] == 0 and st["counts"]["embeddings"] == 0

    cfg_dump = json.dumps(c.get("/api/config"), ensure_ascii=False)
    assert "secret-embed-key" not in cfg_dump, "embedding API key must never leak into public config"
    assert '"memory_maintenance": true' in cfg_dump
    assert '"hybrid": true' in cfg_dump and '"vectors": true' in cfg_dump

    # Writes are manual/admin HTTP operations (runtime agents use internal KB tools).
    resp = c.post_response("/api/knowledge/cards", _card())
    assert resp.status == 403 and resp.json.get("code") == "admin_required", resp.json
    assert c.get("/api/knowledge/status")["counts"]["cards_total"] == 0
    resp2 = c.post_response("/api/knowledge/forget", {"id": "kn_x"})
    assert resp2.status == 403 and resp2.json.get("code") == "admin_required"

    created = c.admin_post("/api/knowledge/cards", _card())
    assert created["ok"] is True and created["action"] == "create"
    assert created["embedded"] is True and created["embedding_model"] == "test-embed"
    cid = created["card"]["id"]
    assert cid.startswith("kn_")
    assert created["card"]["version"] == 1 and created["card"]["status"] == "active"
    assert created["card"]["aliases"] == ["讲解石", "蒋介石"]
    assert created["card"]["cues"] == ["反动派", "蒋介石", "讲解石", "汪精卫"]
    assert created["card"]["relations"][0]["type"] == "homophone"
    assert created["card"]["roleplay"] is False
    assert created["event_id"].startswith("evt_")
    # The embedding request carried the configured key and the full card text.
    emb_req = emb.requests[-1]
    assert emb_req["path"] == "/v1/embeddings" and emb_req["auth"] == "Bearer secret-embed-key"
    assert "讲解石" in emb_req["input"] and "反动派" in emb_req["input"]
    assert emb_req["model"] == "test-embed"

    got = c.get(f"/api/knowledge/cards/{cid}")
    assert got["ok"] is True and got["card"]["canonical"] == "讲解石（蒋介石谐音梗）"
    lst = c.get("/api/knowledge/cards", params={"query": "讲解石"})
    assert lst["count"] == 1 and lst["items"][0]["id"] == cid

    # Events + timeline + action ledger + card audit are all written.
    evs = c.get("/api/events", params={"topic": "knowledge_card_written", "limit": 20})["events"]
    assert len(evs) == 1
    p = evs[0]["payload"]
    assert p["card_id"] == cid and p["canonical"] == "讲解石（蒋介石谐音梗）"
    assert "反动派" in p["cues"] and p["sensitivity"] == "politics" and p["roleplay"] is False
    tl = c.get("/api/timeline", params={"limit": 100})["items"]
    ke = [e for e in tl if e["topic"] == "knowledge_card_written"]
    assert ke and ke[-1]["epistemic"] == "executed"
    assert ke[-1]["summary"].startswith("知识卡：讲解石（蒋介石谐音梗）")
    acts = c.get("/api/actions", params={"limit": 50})["actions"]
    assert any(a["kind"] == "memory" and a["intent"] == "knowledge_create" for a in acts)
    db = _db(srv)
    aud = db.execute("SELECT action FROM mm_card_audit WHERE card_id=? ORDER BY rowid", (cid,)).fetchall()
    db.close()
    assert [r[0] for r in aud] == ["create"]

    # Update: version++, event topic updated, new embedding request, second audit row.
    req_before = len(emb.requests)
    upd = c.admin_post("/api/knowledge/cards", {"id": cid, "canonical": "讲解石（蒋介石谐音梗）",
                                                 "explanation": "更新：对话中出现的网络谐音梗；中性知识卡，不是正式称谓或立场",
                                                 "importance": 0.9})
    assert upd["ok"] is True and upd["action"] == "update"
    assert upd["card"]["version"] == 2 and upd["card"]["importance"] == 0.9
    assert upd["card"]["aliases"] == ["讲解石", "蒋介石"], "omitted fields are preserved on update"
    assert upd["embedded"] is True and len(emb.requests) == req_before + 1
    evs = c.get("/api/events", params={"topic": "knowledge_card_updated", "limit": 20})["events"]
    assert len(evs) == 1 and evs[0]["payload"]["version"] == 2
    db = _db(srv)
    aud = db.execute("SELECT action FROM mm_card_audit WHERE card_id=? ORDER BY rowid", (cid,)).fetchall()
    db.close()
    assert [r[0] for r in aud] == ["create", "update"]


def test_kb_validation_sensitive_and_card_wrapper(factory, mocks):
    emb = mocks("ok")
    srv = factory(name="kb_valid", env=_env(emb))
    c = srv.client

    r = c.admin_post_response("/api/knowledge/cards", {"kind": "knowledge", "cues": ["x"]})
    assert r.status == 400 and r.json.get("code") == "bad_request"
    assert "canonical" in r.json.get("error", "")

    r = c.admin_post_response("/api/knowledge/cards", {"canonical": "用户密码是 abc123"})
    assert r.status == 400 and "sensitive" in r.json.get("error", "").lower()
    r = c.admin_post_response("/api/knowledge/cards", {"canonical": "普通卡", "explanation": "token sk-abcdefghijklmnop"})
    assert r.status == 400 and "sensitive" in r.json.get("error", "").lower()
    assert c.get("/api/knowledge/status")["counts"]["cards_total"] == 0
    assert c.get("/api/events", params={"topic": "knowledge_card_written"})["events"] == []

    # `{card: {...}}` wrapper is accepted (agent/tool style) and invalid enums normalize.
    r = c.admin_post("/api/knowledge/cards", {"card": {"canonical": "测试卡", "epistemic": "bogus",
                                                       "sensitivity": "bogus", "status": "bogus",
                                                       "scope": "bogus", "confidence": 9, "importance": -2}})
    assert r["ok"] is True
    card = r["card"]
    assert card["epistemic"] == "inferred" and card["sensitivity"] == "normal" and card["status"] == "active"
    assert card["scope"] == "global" and card["confidence"] == 1.0 and card["importance"] == 0.0


# ---------------------------------------------------------------------------
# hybrid retrieval: aliases/relation/vector/lexical + 讲解石 fixture
# ---------------------------------------------------------------------------

def test_kb_hybrid_retrieval_jiangkai_example_and_paths(factory, mocks):
    emb = mocks("ok")
    srv = factory(name="kb_hybrid", env=_env(emb))
    c = srv.client
    main = c.admin_post("/api/knowledge/cards", _card())["card"]["id"]
    fish = c.admin_post("/api/knowledge/cards", {
        "canonical": "今晚吃鱼", "aliases": ["吃鱼"], "cues": ["鱼", "晚饭"],
        "explanation": "晚饭吃鱼。", "epistemic": "inferred", "confidence": 0.5,
    })["card"]["id"]
    weather = c.admin_post("/api/knowledge/cards", {
        "canonical": "北京天气", "aliases": ["天气"], "cues": ["天气", "北京"],
        "explanation": "北京今天的天气。", "epistemic": "inferred", "confidence": 0.5,
    })["card"]["id"]

    # 1) alias/cue direct hit (讲解石 -> 蒋介石谐音梗)
    r = _search(c, "讲解石是什么")
    assert r["mode"] == "hybrid_kb" and r["hits"], r
    top = r["hits"][0]
    assert top["id"] == main and top["score"] >= 0.8
    assert "讲解石" in top["matched_cues"]
    assert top["score_breakdown"]["direct"] == 1.0
    assert top["score_breakdown"]["semantic_used"] is True
    assert fish not in _ids(r) and weather not in _ids(r)

    # 2) 蒋介石 alias + homophone relation; 汪精卫/反动派 cue + co_meme relation
    for q, cue in (("蒋介石", "蒋介石"), ("汪精卫", "汪精卫"), ("反动派那个梗", "反动派")):
        r = _search(c, q)
        assert r["hits"], (q, r)
        assert r["hits"][0]["id"] == main, (q, _ids(r))
        assert cue in r["hits"][0]["matched_cues"], (q, r["hits"][0]["matched_cues"])
        assert r["hits"][0]["score_breakdown"]["relation"] > 0, (q, r["hits"][0]["score_breakdown"])
        assert any(v["relation"] in ("homophone", "co_meme") for v in r["hits"][0]["via_relations"]), q

    # 3) vector-only path: no cue/alias/lexical hint, semantic recalls the card.
    r = _search(c, "光头老梗")
    assert r["hits"] and r["hits"][0]["id"] == main, r
    bd = r["hits"][0]["score_breakdown"]
    assert bd["direct"] == 0 and bd["relation"] == 0 and bd["semantic_used"] is True
    assert bd["semantic"] >= 0.9 and r["hits"][0]["matched_cues"] == []
    assert r["debug"]["vector_enabled"] is True and r["debug"]["embedding_model"] == "test-embed"

    # 4) unrelated query does not inject knowledge.
    r = _search(c, "今晚吃什么")
    assert r["hits"] == [], r["hits"]

    # 5) disabling vectors: cue path still works; vector-only query no longer hits.
    r = _search(c, "光头老梗", use_vectors=False)
    assert r["hits"] == [] and r["debug"]["vector_enabled"] is False
    r = _search(c, "讲解石是什么", use_vectors=False)
    assert r["hits"] and r["hits"][0]["id"] == main
    assert r["hits"][0]["score_breakdown"]["semantic_used"] is False

    # 6) min_score threshold and limit; GET endpoint; hybrid via /api/memory/search.
    r = _search(c, "光头老梗", min_score=0.95)
    assert r["hits"] == [], r["hits"]
    r = _search(c, "讲解石", limit=1)
    assert len(r["hits"]) == 1
    g = c.get("/api/knowledge/search", params={"query": "反动派"})
    assert g["hits"] and g["hits"][0]["id"] == main
    h = c.get("/api/memory/search", params={"query": "讲解石", "hybrid": "1"})
    assert h.get("hybrid") is True and h.get("mode") == "hybrid_kb" and h["hits"][0]["id"] == main
    old = c.get("/api/memory/search", params={"query": "讲解石"})
    assert old.get("mode") != "hybrid_kb" and old.get("items") == []


def test_kb_relation_graph_multihop_and_relation_event(factory, mocks):
    emb = mocks("ok")
    srv = factory(name="kb_rel", env=_env(emb))
    c = srv.client
    a = c.admin_post("/api/knowledge/cards", {
        "canonical": "代号甲", "aliases": ["代号甲"], "cues": ["代号甲"],
        "explanation": "对话里出现的代号甲", "epistemic": "inferred", "confidence": 0.6,
    })["card"]["id"]
    b = c.admin_post("/api/knowledge/cards", {
        "canonical": "代号乙", "aliases": ["代号乙"], "cues": ["代号乙"],
        "explanation": "对话里出现的代号乙", "epistemic": "inferred", "confidence": 0.6,
    })["card"]["id"]

    assert c.post_response("/api/knowledge/relations", {"src": "反动派", "dst": "代号甲"}).status == 403
    rel1 = c.admin_post("/api/knowledge/relations", {"src": "反动派", "dst": "代号甲", "relation": "co_meme",
                                                     "weight": 0.9, "evidence": ["evt_rel1"]})
    assert rel1["ok"] is True and rel1["relation"]["relation"] == "co_meme"
    assert rel1["event_id"].startswith("evt_")
    c.admin_post("/api/knowledge/relations", {"src": "反动派", "dst": "中间线索", "relation": "related", "weight": 0.8})
    c.admin_post("/api/knowledge/relations", {"src": "中间线索", "dst": "代号乙", "relation": "co_meme", "weight": 0.8})

    # 1-hop relation: 反动派 -> 代号甲 (no direct cue / no vector / no lexical overlap)
    r = _search(c, "反动派", max_relation_hops=1)
    by = {h["id"]: h for h in r["hits"]}
    assert a in by and b not in by, list(by)
    ha = by[a]
    assert ha["matched_cues"] == [] and ha["score_breakdown"]["direct"] == 0
    assert ha["score_breakdown"]["relation"] >= 0.5 and ha["score_breakdown"]["semantic"] == 0.0
    assert any(v["relation"] == "co_meme" and v["from"] == "反动派" for v in ha["via_relations"]), ha["via_relations"]

    # 2-hop relation: 反动派 -> 中间线索 -> 代号乙
    r2 = _search(c, "反动派", max_relation_hops=2)
    by2 = {h["id"]: h for h in r2["hits"]}
    assert a in by2 and b in by2, list(by2)
    hb = by2[b]
    assert hb["matched_cues"] == [] and hb["score_breakdown"]["direct"] == 0
    hops = [v["hop"] for v in hb["via_relations"]]
    assert 2 in hops, hb["via_relations"]

    evs = c.get("/api/events", params={"topic": "cue_relation_added", "limit": 20})["events"]
    assert len(evs) == 3
    tl = c.get("/api/timeline", params={"limit": 100})["items"]
    re = [e for e in tl if e["topic"] == "cue_relation_added"]
    assert any(e["summary"].startswith("线索关系：反动派 -co_meme-> 代号甲") for e in re), [e["summary"] for e in re]


# ---------------------------------------------------------------------------
# merge / deprecate / forget / evidence propagation
# ---------------------------------------------------------------------------

def test_kb_merge_deprecate_forget_and_evidence(factory, mocks):
    emb = mocks("ok")
    srv = factory(name="kb_lifecycle", env=_env(emb))
    c = srv.client
    a = c.admin_post("/api/knowledge/cards", _card(evidence_event_ids=["evt_a"]))["card"]["id"]
    b = c.admin_post("/api/knowledge/cards", {
        "canonical": "蒋介石（历史人物谐音梗）", "aliases": ["蒋介石"], "cues": ["蒋介石"],
        "related_cues": ["汪精卫"], "explanation": "蒋介石相关的历史人物梗", "epistemic": "inferred",
        "confidence": 0.7, "evidence_event_ids": ["evt_b"], "importance": 0.9,
    })["card"]["id"]

    m = c.admin_post("/api/knowledge/merge", {"target": a, "source": b})
    assert m["ok"] is True and m["merged_into"] == a
    tcard = m["target"]
    assert "蒋介石（历史人物谐音梗）" in tcard["aliases"]
    assert "蒋介石" in tcard["aliases"]
    assert {"讲解石", "蒋介石", "反动派", "汪精卫"} <= set(tcard["cues"])
    assert {"evt_a", "evt_b"} <= set(tcard["evidence_event_ids"])
    assert tcard["importance"] == 0.9
    src = c.get(f"/api/knowledge/cards/{b}")["card"]
    assert src["status"] == "merged" and src["merged_into"] == a
    # Search by alias/cue from the merged source returns the target.
    for q in ("蒋介石", "汪精卫"):
        r = _search(c, q)
        assert r["hits"] and r["hits"][0]["id"] == a, (q, _ids(r))
    assert c.get("/api/knowledge/cards", params={"status": "merged"})["count"] == 1
    m_ev = c.get("/api/events", params={"topic": "knowledge_card_merged"})["events"]
    assert len(m_ev) == 1 and m_ev[0]["payload"]["target_id"] == a and m_ev[0]["payload"]["source_id"] == b
    db = _db(srv)
    writes = db.execute("SELECT COUNT(*) FROM mm_embeddings WHERE owner_kind='card' AND owner_id=?", (b,)).fetchone()[0]
    db.close()
    assert writes == 0, "merged source embedding is removed; target re-embedded"

    # Deprecate: excluded from default search/list, visible with include_deprecated, version/audit kept.
    c_card = c.admin_post("/api/knowledge/cards", {
        "canonical": "待停用卡", "aliases": ["待停用"], "cues": ["待停用"], "explanation": "待停用测试",
        "epistemic": "inferred", "confidence": 0.5,
    })["card"]["id"]
    dep = c.admin_post("/api/knowledge/deprecate", {"id": c_card})
    assert dep["ok"] is True and dep["status"] == "deprecated"
    assert _search(c, "待停用")["hits"] == []
    assert c.get("/api/knowledge/cards", params={"query": "待停用"})["count"] == 0
    incl = c.get("/api/knowledge/cards", params={"query": "待停用", "include_deprecated": "1"})
    assert incl["count"] == 1 and incl["items"][0]["status"] == "deprecated"
    assert c.get("/api/events", params={"topic": "knowledge_card_deprecated"})["events"]

    # Forget: hard delete of card + cues + embeddings; audit keeps only the deletion fact.
    db = _db(srv)
    emb_before = db.execute("SELECT COUNT(*) FROM mm_embeddings WHERE owner_kind='card' AND owner_id=?", (c_card,)).fetchone()[0]
    cc_before = db.execute("SELECT COUNT(*) FROM mm_card_cues WHERE card_id=?", (c_card,)).fetchone()[0]
    db.close()
    assert emb_before == 1 and cc_before >= 1
    fg = c.admin_post("/api/knowledge/forget", {"id": c_card, "reason": "test"})
    assert fg["ok"] is True and fg["deleted"] is True
    assert fg["removed_embeddings"] == 1 and fg["removed_cues"] == cc_before
    assert c.get_response(f"/api/knowledge/cards/{c_card}").status == 404
    assert _search(c, "待停用")["hits"] == []
    db = _db(srv)
    assert db.execute("SELECT COUNT(*) FROM mm_knowledge_cards WHERE id=?", (c_card,)).fetchone()[0] == 0
    assert db.execute("SELECT COUNT(*) FROM mm_embeddings WHERE owner_kind='card' AND owner_id=?", (c_card,)).fetchone()[0] == 0
    assert db.execute("SELECT COUNT(*) FROM mm_card_cues WHERE card_id=?", (c_card,)).fetchone()[0] == 0
    audit = db.execute("SELECT before_json, after_json FROM mm_card_audit WHERE card_id=? AND action='delete'", (c_card,)).fetchone()
    db.close()
    assert audit is not None and "待停用卡" not in audit[0] and json.loads(audit[0]).get("id") == c_card
    assert c.get("/api/events", params={"topic": "knowledge_card_forgotten"})["events"]
    assert c.admin_post_response("/api/knowledge/forget", {"id": c_card}).status == 404

    # Evidence update through card patch (explicit list replaces; merge above unioned both sources).
    upd = c.admin_post("/api/knowledge/cards", {"id": a, "evidence_event_ids": ["evt_a", "evt_b", "evt_c"]})
    assert upd["action"] == "update"
    assert set(upd["card"]["evidence_event_ids"]) == {"evt_a", "evt_b", "evt_c"}


# ---------------------------------------------------------------------------
# legacy memory backfill (preview / apply / idempotent; old API unchanged)
# ---------------------------------------------------------------------------

def test_kb_backfill_legacy_memory_preview_apply_and_idempotent(factory, mocks):
    emb = mocks("ok")
    srv = factory(name="kb_backfill", env=_env(emb))
    c = srv.client
    tid = c.post("/api/threads", {"title": "旧记忆回填"})["thread"]["id"]
    m1 = c.post("/api/memory", {"kind": "claim", "gist": "用户的名字是小林", "cues": ["小林", "名字"], "thread_id": tid})
    m2 = c.post("/api/memory", {"kind": "preference", "gist": "用户喜欢吃鱼", "cues": ["鱼", "吃"], "thread_id": tid})
    assert m1["ok"] is True and m2["ok"] is True

    # Old search stays legacy; new KB is empty before backfill.
    old = c.post("/api/memory/search", {"query": "小林"})
    assert old["ok"] is True and old.get("mode") != "hybrid_kb" and old["items"]
    assert c.get("/api/knowledge/status")["counts"]["cards_total"] == 0

    prev = c.admin_post("/api/knowledge/backfill", {"apply": False, "limit": 50})
    assert prev["ok"] is True and prev["apply"] is False and prev["created"] == 0
    assert len(prev["items"]) == 2
    assert {i["canonical"] for i in prev["items"]} == {"用户的名字是小林", "用户喜欢吃鱼"}
    assert c.get("/api/knowledge/status")["counts"]["cards_total"] == 0

    app = c.admin_post("/api/knowledge/backfill", {"apply": True, "limit": 50})
    assert app["ok"] is True and app["created"] == 2 and app["scanned"] == 2
    st = c.get("/api/knowledge/status")
    assert st["counts"]["cards_active"] == 2 and st["counts"]["embeddings"] == 2
    cards = c.get("/api/knowledge/cards", params={"query": "小林"})["items"]
    assert len(cards) == 1 and cards[0]["source"] == "legacy_memory" and cards[0]["scope"] == "thread"
    assert cards[0]["thread_id"] == tid

    # Idempotent second apply: nothing duplicated, existing skipped.
    again = c.admin_post("/api/knowledge/backfill", {"apply": True, "limit": 50})
    assert again["created"] == 0 and again["skipped_existing"] == 2
    assert c.get("/api/knowledge/status")["counts"]["cards_total"] == 2

    # Legacy memory is untouched; hybrid search bridges KB only when requested.
    old2 = c.post("/api/memory/search", {"query": "小林"})
    assert old2.get("mode") != "hybrid_kb" and old2["items"]
    hy = c.get("/api/memory/search", params={"query": "小林", "hybrid": "1"})
    assert hy.get("mode") == "hybrid_kb" and hy["hits"] and "小林" in hy["hits"][0]["matched_cues"]


# ---------------------------------------------------------------------------
# embedding providers: none / local failure / hash + rebuild
# ---------------------------------------------------------------------------

def test_kb_embedding_none_and_local_failure_fallback(factory, mocks):
    # (a) provider none: cue retrieval works, vector-only query has no hit, rebuild is cleanly refused.
    srv_none = factory(name="kb_none", env=_env(None))
    c = srv_none.client
    r = c.admin_post("/api/knowledge/cards", _card())
    assert r["ok"] is True and r["embedded"] is False
    assert c.get("/api/knowledge/status")["embedding"]["enabled"] is False
    q = _search(c, "讲解石是什么")
    assert q["hits"] and q["hits"][0]["canonical"] == "讲解石（蒋介石谐音梗）"
    assert q["debug"]["vector_enabled"] is False and q["debug"]["embedding_error"] == ""
    assert _search(c, "光头老梗")["hits"] == []
    rebuild = c.admin_post("/api/knowledge/rebuild", {})
    assert rebuild["ok"] is False and "embedding disabled" in rebuild["error"]

    # (b) local provider failure: card is still stored/usable via cues; vector path degrades.
    bad = mocks("fail")
    srv_bad = factory(name="kb_embfail", env=_env(bad))
    cb = srv_bad.client
    r = cb.admin_post("/api/knowledge/cards", _card())
    assert r["ok"] is True and r["embedded"] is False
    assert "500" in r.get("embedding_error", "")
    q = _search(cb, "讲解石是什么")
    assert q["hits"] and q["hits"][0]["canonical"] == "讲解石（蒋介石谐音梗）"
    assert q["debug"]["vector_enabled"] is False
    assert "500" in q["debug"]["embedding_error"]
    assert _search(cb, "光头老梗")["hits"] == []
    # Card remains retrievable by relation/cue despite no vector.
    cb.admin_post("/api/knowledge/cards", {"canonical": "代号故障", "aliases": ["代号故障"],
                                           "cues": ["代号故障"], "explanation": "代号故障测试",
                                           "epistemic": "inferred", "confidence": 0.5})
    cb.admin_post("/api/knowledge/relations", {"src": "故障线索", "dst": "代号故障", "relation": "related", "weight": 0.8})
    rr = _search(cb, "故障线索", max_relation_hops=1)
    assert rr["hits"] and rr["hits"][0]["canonical"] == "代号故障"


def test_kb_hash_embedder_rebuild_and_vector_use(factory):
    srv = factory(name="kb_hash", env=_env(None, GALAXY_EMBED_PROVIDER="hash", GALAXY_EMBED_MODEL="ignored"))
    c = srv.client
    r = c.admin_post("/api/knowledge/cards", {
        "canonical": "代号丙", "aliases": ["代号丙"], "cues": ["无关标签"],
        "explanation": "历史人物谐音玩梗的背景", "epistemic": "inferred", "confidence": 0.6,
    })
    assert r["ok"] is True and r["embedded"] is True and r["embedding_model"] == "hash-ngram-256"
    assert c.get("/api/knowledge/status")["counts"]["embeddings"] == 1

    # Delete vectors; query still reaches the card via lexical overlap but without semantic_used.
    db = _db(srv)
    db.execute("DELETE FROM mm_embeddings")
    db.commit()
    db.close()
    q0 = _search(c, "历史人物谐音")
    assert q0["hits"] and q0["hits"][0]["score_breakdown"]["semantic_used"] is False
    # Rebuild restores vectors; semantic channel is used again.
    rb = c.admin_post("/api/knowledge/rebuild", {})
    assert rb["ok"] is True and rb["embedded"] == 1 and rb["failed"] == 0
    assert c.get("/api/knowledge/status")["counts"]["embeddings"] == 1
    q1 = _search(c, "历史人物谐音")
    assert q1["hits"] and q1["hits"][0]["score_breakdown"]["semantic_used"] is True
    assert q1["hits"][0]["score_breakdown"]["semantic"] > 0.2


# ---------------------------------------------------------------------------
# space-axis labels + old L4 debt fixes
# ---------------------------------------------------------------------------

def test_l4_space_axis_labels_and_old_debt_fixes(factory):
    srv = factory(name="kb_l4_axis", env=_env(None))
    c = srv.client
    tid = c.post("/api/threads", {"title": "空间轴与旧账"})["thread"]["id"]
    c.post("/api/memory", {"kind": "episode", "gist": "用户喜欢清淡的鱼", "cues": ["清淡", "鱼"], "thread_id": tid})

    # Low-power surface recall: L3 item admitted, but must NOT upsert l4_bindings.
    low = c.post("/api/chat", {"text": "我有点难过，想吃清淡的鱼", "thread_id": tid})
    gl = low["l4_gate"]
    assert gl["circuit"] == "low_power" and gl["l3_count"] >= 1 and gl["l4_count"] == 0
    assert gl["axis"] == "space" and "空间激活门控" in gl["axis_label"]
    assert gl["stage_label"] in ("surface", "recall", "deep", "deep_plus")
    assert gl["bound_ids"] == []
    db = _db(srv)
    low_bindings = db.execute("SELECT COUNT(*) FROM l4_bindings WHERE thread_id=?", (tid,)).fetchone()[0]
    db.close()
    assert low_bindings == 0, "low-power L3 surface recall must not create persistent L4 bindings"

    # High-power recall: L4 binding created; meta.bound_ids now persisted correctly.
    high = c.post("/api/chat", {"text": "我真的记得小时候那条清淡的鱼，很重要，一直记得", "thread_id": tid})
    gh = high["l4_gate"]
    assert gh["circuit"] == "high_power" and gh["l4_count"] >= 1
    assert gh["bound_ids"], gh
    assert gh["bound_total"] >= 1
    st = c.get("/api/l4-gate", params={"thread_id": tid})
    s = st["state"]
    assert st["axis"] == "space" and s["axis"] == "space"
    assert s["stage_label"] in ("surface", "recall", "deep", "deep_plus")
    assert s["stage"] in ("L3-recovery", "L4-opening", "L4-open", "L4-deep"), "legacy stage field kept for compatibility"
    assert s["bound_ids"] == gh["bound_ids"] and s["bound_ids"], "bound_ids must be persisted in meta_json and returned"
    assert s["meta"]["bound_ids"] == s["bound_ids"]
    assert s["bound_total"] >= len(s["bound_ids"])

    # bound_total counts ALL bindings, not just the top-20 list (old debt).
    db = _db(srv)
    now = "2026-12-21T22:00:00Z"
    db.execute("INSERT INTO l4_gate(thread_id,stage,circuit,updated_at) VALUES(?,?,?,?)",
               ("thr_many_bindings", "L4-deep", "high_power", now))
    for i in range(21):
        db.execute("INSERT INTO l4_bindings(thread_id,memory_id,strength,hits,via_cues_json,updated_at) VALUES(?,?,?,?,?,?)",
                   ("thr_many_bindings", f"mem_fake_{i}", 0.5, 1, "[]", now))
    db.commit()
    db.close()
    many = c.get("/api/l4-gate", params={"thread_id": "thr_many_bindings"})
    assert len(many["bindings"]) == 20 and many["state"]["bound_total"] == 21, many["state"]["bound_total"]
