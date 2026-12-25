"""Simulated phone screen state sync (POST /api/phone/state) and prompt/look gating."""

import pytest

from galaxy_test_servers import ServerFactory


@pytest.fixture(scope="module")
def factory():
    f = ServerFactory()
    try:
        yield f
    finally:
        f.close()


def test_phone_screen_sync_gated_when_unheld_and_visible_when_held(factory):
    srv = factory(name="phone_screen_sync", env={"GALAXY_MEMORY_MAINTENANCE": "1"})
    c = srv.client

    secret_line = "星露谷物语通关秘籍第一条"
    long_lines = ["L%02d-%s" % (i, "x" * 200) for i in range(20)]
    payload = {
        "screen": "app",
        "app": "bilibili",
        "screen_title": secret_line,
        "screen_lines": [secret_line, *long_lines],
        "app_badges": {"qq": 3, "bilibili": 1},
        "popups": [{"id": "pp1", "app": "qq", "type": "at_me", "title": "有人@我", "body": "秘密群消息提醒"}],
    }
    r = c.post("/api/phone/state", payload)
    assert r["ok"] is True

    # While phone is on desk (unheld): AI context must NOT leak screen lines or title.
    ctx = c.post("/api/context", {"text": "屏幕上有啥？"})
    sys_text = ctx["system"]
    assert secret_line not in sys_text
    assert "x" * 60 not in sys_text
    assert "[未拿在手上]" in sys_text

    # AI timeline view must not include phone_screen_changed topic.
    tl = c.get("/api/timeline", params={"view": "ai", "limit": 100})
    topics = [it.get("topic", "") for it in tl.get("items", [])]
    assert "phone_screen_changed" not in topics

    # Take phone -> now screen lines appear in phone_look and context.
    take = c.post("/api/world/act", {"intent": "take", "target": "phone"})
    assert take["ok"] is True

    look = c.post("/api/world/act", {"intent": "phone_look", "target": "phone"})
    assert look["ok"] is True
    assert secret_line in look.get("observation", ""), look.get("observation")
    slines = look.get("screen_lines") or []
    assert slines and slines[0] == secret_line
    assert all(len(x) <= 80 for x in slines)
    assert len(slines) <= 8
    # screen preserved as 'app' during phone_look
    w = c.get("/api/world")
    ph = next(o for o in w["objects"] if o["id"] == "phone")
    assert ph["state"]["screen"] == "app"
    assert len(ph["state"]["screen_lines"]) <= 12
    assert all(len(x) <= 80 for x in ph["state"]["screen_lines"])

    ctx2 = c.post("/api/context", {"text": "手机屏幕上显示什么？"})
    assert secret_line in ctx2["system"]

    # Reset runtime restores clean phone state and clears phone inbox.
    q = c.post("/api/ingress/qq", {"text": "测试未读消息", "user_id": "u1", "sender": "小甲"})
    assert q.get("message_id")
    c.admin_post("/api/maintenance/reset-runtime", {})
    after = c.get("/api/phone")
    assert after["total"] == 0
    ph2 = next(o for o in c.get("/api/world")["objects"] if o["id"] == "phone")
    assert ph2["location"] == "desk"
    assert secret_line not in str(ph2["state"])
