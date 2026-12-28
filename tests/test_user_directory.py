"""User/contact directory backend (C++ Hub /api/users)."""

from __future__ import annotations

import pytest

from galaxy_test_servers import ServerFactory


@pytest.fixture(scope="module")
def factory():
    f = ServerFactory()
    try:
        yield f
    finally:
        f.close()


def _server(factory, name="user_dir"):
    return factory(name=name, env={"GALAXY_WEATHER_ENABLED": "0", "GALAXY_MEMORY_MAINTENANCE": "1",
                                   "GALAXY_CONTEXT_TIERS": "1", "GALAXY_MIND_STATE": "1"})


def test_empty_directory_has_owner_card(factory):
    srv = _server(factory, "ud_empty")
    c = srv.client
    r = c.get("/api/users")
    assert r["ok"] is True
    keys = [u["profile_key"] for u in r["items"]]
    assert "self:owner" in keys, r
    owner = [u for u in r["items"] if u["profile_key"] == "self:owner"][0]
    assert owner["platform"] == "self" and 0 <= owner["closeness"] <= 1
    assert isinstance(r["groups"], list) and isinstance(r["summary"], dict)


def test_qq_ingress_auto_discovery_and_filters(factory):
    srv = _server(factory, "ud_discovery")
    c = srv.client
    # Private QQ message and group QQ message (land on phone, not AI-triggered).
    r1 = c.post("/api/ingress/qq", {"user_id": "888001", "sender": "小林", "channel": "888001",
                                    "text": "晚上一起吃饭吗", "message_id": "m_priv_1",
                                    "meta": {"kind": "private"}})
    assert r1["ok"] is True
    r2 = c.post("/api/ingress/qq", {"user_id": "777001", "sender": "群友甲", "channel": "123456",
                                    "text": "群公告：周末爬山报名", "message_id": "m_grp_1",
                                    "meta": {"kind": "group", "group_id": "123456"}})
    assert r2["ok"] is True

    lst = c.get("/api/users")
    items = {u["profile_key"]: u for u in lst["items"]}
    assert "qq:private:888001" in items, items.keys()
    assert "qq:group:123456" in items, items.keys()
    assert items["qq:private:888001"]["display_name"] == "小林"
    assert items["qq:group:123456"]["unread"] >= 1 or items["qq:group:123456"]["message_count"] == 1
    assert items["qq:group:123456"]["message_count"] == 1

    qres = c.get("/api/users", params={"q": "小林"})
    assert len(qres["items"]) == 1 and qres["items"][0]["profile_key"] == "qq:private:888001"
    pres = c.get("/api/users", params={"platform": "self"})
    assert all(u["platform"] == "self" for u in pres["items"])


def test_manual_upsert_patch_admin_gate_and_tags(factory):
    srv = _server(factory, "ud_patch")
    c = srv.client
    # Non-admin write refused.
    resp = c.post_response("/api/users", {"display_name": "小林备注"})
    assert resp.status == 403

    bad = c.admin_post_response("/api/users", {"display_name": "   "})
    assert bad.status == 400

    up = c.admin_post("/api/users", {
        "profile_key": "qq:private:888001", "platform": "qq", "external_id": "888001",
        "display_name": "小林（密友）", "group_label": "密友", "tags": ["朋友", "游戏", "朋友"],
        "closeness": 0.9, "trust": 1.5, "priority": "high", "notes": "喜欢打游戏",
    })
    assert up["ok"] is True and up["created"] is True, up
    u = up["user"]
    assert u["display_name"] == "小林（密友）" and u["group_label"] == "密友"
    assert u["tags"] == ["朋友", "游戏"]
    assert u["trust"] <= 1.0

    # Upsert again by same profile_key must not create duplicate.
    up2 = c.admin_post("/api/users", {"profile_key": "qq:private:888001", "display_name": "小林（改）"})
    assert up2["ok"] is True and up2["created"] is False, up2
    assert up2["user"]["group_label"] == "密友"  # preserved

    # Partial patch via lazy materialization on an auto-discovered contact.
    p = c.admin_post(f"/api/users/{'qq:group:123456'}", {
        "add_tags": ["活动", "户外"], "remove_tags": [], "group": "同学群", "pinned": True,
    })
    assert p["ok"] is True, p
    assert p["user"]["group_label"] == "同学群" and p["user"]["pinned"] is True
    assert set(p["user"]["tags"]) == {"活动", "户外"}

    # Filter by group and tag.
    g = c.get("/api/users", params={"group": "同学群"})
    assert len(g["items"]) == 1 and g["items"][0]["profile_key"] == "qq:group:123456"
    tg = c.get("/api/users", params={"tag": "活动"})
    assert tg["items"] and tg["items"][0]["profile_key"] == "qq:group:123456"


def test_batch_drag_operations_and_order_sort(factory):
    srv = _server(factory, "ud_batch")
    c = srv.client
    for k, name in [("u1", "用户甲"), ("u2", "用户乙"), ("u3", "用户丙")]:
        c.admin_post("/api/users", {"profile_key": f"custom:{k}", "platform": "custom",
                                    "display_name": name, "order_index": 0})
    b = c.admin_post("/api/users/batch", {
        "action": "set_group", "keys": ["custom:u1", "custom:u2"], "group_label": "项目组",
    })
    assert b["ok"] is True and b["updated"] == 2, b
    assert all(u["group_label"] == "项目组" for u in b["users"])

    bt = c.admin_post("/api/users/batch", {
        "action": "tag", "keys": ["custom:u1", "custom:u2", "custom:u3"], "tag": "重点",
    })
    assert bt["updated"] == 3 and all("重点" in u["tags"] for u in bt["users"])

    # Lazy batch on auto-discovered QQ user without prior manual save.
    c.post("/api/ingress/qq", {"user_id": "555001", "sender": "阿黄", "channel": "555001",
                               "text": "在吗", "message_id": "m_lazy_1"})
    lazy = c.admin_post("/api/users/batch", {"action": "pin", "keys": ["qq:private:555001"]})
    assert lazy["updated"] == 1 and lazy["users"][0]["pinned"] is True

    reo = c.admin_post("/api/users/batch", {
        "action": "reorder", "keys": ["custom:u1", "custom:u2", "custom:u3"],
        "orders": [{"key": "custom:u1", "order_index": 30}, {"key": "custom:u2", "order_index": 10},
                   {"key": "custom:u3", "order_index": 20}],
    })
    assert reo["ok"] is True
    ordered = [u["profile_key"] for u in c.get("/api/users", params={"sort": "order"} )["items"]
               if u["profile_key"].startswith("custom:")]
    assert ordered[:3] == ["custom:u2", "custom:u3", "custom:u1"], ordered


def test_user_message_to_outbox_matches_qq_delivery_target(factory):
    srv = _server(factory, "ud_msg")
    c = srv.client
    c.admin_post("/api/users", {"profile_key": "qq:private:888001", "platform": "qq",
                                "external_id": "888001", "display_name": "小林"})
    c.admin_post("/api/users", {"profile_key": "qq:group:123456", "platform": "qq",
                                "external_id": "123456", "chat_key": "group:123456", "display_name": "爬山群"})
    r1 = c.admin_post("/api/users/qq:private:888001/message", {"content": "晚上好呀", "idempotency_key": "udmsg:1"})
    assert r1["ok"] is True, r1
    t1 = r1["outbox"]["target"]
    assert t1["channel"] == "qq" and t1["to"] == "888001" and t1["kind"] == "private" and t1["user_id"] == "888001", t1
    # Idempotent repeat
    r1b = c.admin_post("/api/users/qq:private:888001/message", {"content": "晚上好呀", "idempotency_key": "udmsg:1"})
    assert r1b["outbox"].get("idempotent_replay") is True

    r2 = c.admin_post("/api/users/qq:group:123456/message", {"content": "周末见！"})
    t2 = r2["outbox"]["target"]
    assert t2["channel"] == "qq" and t2["kind"] == "group" and t2["group_id"] == "123456", t2

    bad = c.admin_post_response("/api/users/qq:group:123456/message", {"content": "  "})
    assert bad.status == 400


def test_detail_memories_archive_and_reset_preservation(factory):
    srv = _server(factory, "ud_detail")
    c = srv.client
    up = c.admin_post("/api/users", {"profile_key": "qq:private:999001", "platform": "qq",
                                     "external_id": "999001", "display_name": "阿茶", "tags": ["茶友"]})
    assert up["ok"] is True
    # Memory tied to user QQ number
    c.post("/api/memory", {"gist": "阿茶（QQ 999001）喜欢喝龙井", "kind": "preference", "cues": ["龙井"]})

    det = c.get(f"/api/users/qq:private:999001")
    assert det["ok"] is True and det["user"]["display_name"] == "阿茶"
    assert isinstance(det["persona_relationship"], dict)
    assert any("龙井" in m.get("gist", "") for m in det["memories"]), det["memories"]

    # Archive then hidden unless include_archived
    c.admin_post("/api/users/qq:private:999001/archive", {"archived": True})
    visible = [u["profile_key"] for u in c.get("/api/users")["items"]]
    assert "qq:private:999001" not in visible
    with_arch = [u["profile_key"] for u in c.get("/api/users", params={"include_archived": "true"})["items"]]
    assert "qq:private:999001" in with_arch

    # reset-runtime preserves manual curation
    r = c.admin_post("/api/maintenance/reset-runtime", {})
    assert r["ok"] is True and r.get("user_profiles_kept") is True, r
    kept = c.get("/api/users", params={"include_archived": "true", "q": "阿茶"})
    assert any(u["display_name"] == "阿茶" for u in kept["items"]), kept
