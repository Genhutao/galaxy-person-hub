"""P5/G6: real-browser regression for the Web UI "维护层" panel.

Runs headless Chromium against the real Hub binary (P0–P4 flags on): L4 core /
approval audit + admin rollback, mind state + drink -> vision blur preview
toggle, daily tiers view, KB hybrid search, board `need`, agent/experience
observability, and no page errors. Skips cleanly when Playwright/Chromium is
unavailable.
"""

from __future__ import annotations

import pytest

from galaxy_test_servers import ServerFactory, write_mock_script

try:
    from playwright.sync_api import sync_playwright
except Exception:  # pragma: no cover
    sync_playwright = None


@pytest.fixture(scope="module")
def browser():
    if sync_playwright is None:
        pytest.skip("playwright is not installed")
    pw = None
    b = None
    try:
        pw = sync_playwright().start()
        b = pw.chromium.launch(headless=True)
    except Exception as exc:  # pragma: no cover
        if pw is not None:
            try:
                pw.stop()
            except Exception:
                pass
        pytest.skip(f"chromium unavailable: {exc}")
    try:
        yield b
    finally:
        try:
            b.close()
        finally:
            pw.stop()


@pytest.fixture(scope="module")
def factory():
    f = ServerFactory()
    try:
        yield f
    finally:
        f.close()


def _wait_text(page, selector: str, needle: str, timeout: int = 25000):
    page.wait_for_function(
        "([sel, text]) => { const el = document.querySelector(sel); return !!el && el.innerText.includes(text); }",
        arg=[selector, needle], timeout=timeout)


def test_ui_maintenance_panel_core_mind_vision_daily_kb_board(factory, browser, tmp_path):
    env = {
        "GALAXY_CLOCK_START": "2026-12-25 22:00",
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
        "GALAXY_MAINT_AGENTS": "1",
        "GALAXY_AGENT_AUTORUN": "0",
        "GALAXY_CORE_AUTO_APPROVAL": "1",
        "GALAXY_MIND_STATE": "1",
    }
    script = [{"speech": "好的，我记住了。"}]
    pth = write_mock_script(tmp_path / "ui_mm.json", script)
    srv = factory(name="ui_mm", env={**env, "GALAXY_MOCK_SCRIPT": str(pth)})
    c = srv.client

    # Seed a real maintenance state through the admin API: thread + chat (L1),
    # a manual admin L4 love, a KB card and a board need.
    tid = c.post("/api/threads", {"title": "UI 维护层"})["thread"]["id"]
    chat = c.post("/api/chat", {"text": "今晚聊核桃和合桃的谐音梗", "thread_id": tid, "cues": ["核桃", "合桃"], "provider": "mock"})
    assert chat["ok"] is True
    core = c.admin_post("/api/maintenance/core/manual", {
        "target_section": "loves", "target_key": "核桃",
        "rationale": "用户明确说喜欢核桃与合桃的谐音梗",
        "after": {"title": "核桃", "content": "用户喜欢核桃与合桃的谐音梗", "why": "明确偏好",
                  "intensity": 0.6, "cues": ["核桃", "合桃"]}})
    assert core["ok"] is True and core["applied"] is True
    kb = c.admin_post("/api/knowledge/cards", {
        "canonical": "核桃知识", "cues": ["核桃", "合桃"], "explanation": "核桃与合桃是谐音梗",
        "source": "ui_seed", "epistemic": "inferred"})
    assert kb["ok"] is True

    base = f"http://127.0.0.1:{srv.port}"
    page = browser.new_page(viewport={"width": 1380, "height": 980})
    errors: list[str] = []
    page.on("pageerror", lambda e: errors.append(str(e)))
    page.set_default_timeout(25000)
    try:
        page.goto(base + "/#/maintenance", wait_until="networkidle")
        # View + nav + title are mounted.
        page.wait_for_selector("#view-maintenance.active")
        assert "维护层" in page.inner_text("nav")
        assert page.inner_text("#view-title") == "维护层"
        _wait_text(page, "#mm-core-view", "核桃")
        _wait_text(page, "#mm-mind-state", "ENERGY")
        assert page.locator("#mm-mind-state .mm-kpi").count() == 5
        _wait_text(page, "#mm-mind-labels", "bandwidth")
        assert "视野清晰" in page.inner_text("#mm-vision-state")
        assert page.locator("#mm-vision-preview.on").count() == 0
        # L4 core shows manual source + admin rollback button + core version.
        coretxt = page.inner_text("#mm-core-view")
        assert "最喜欢的事与物" in coretxt and "用户喜欢核桃与合桃的谐音梗" in coretxt
        assert "manual_admin" in page.inner_text("#mm-core-requests") or "admin" in page.inner_text("#mm-core-requests")
        assert "v2" in page.inner_text("#mm-core-version")

        # Drink twice through the real maintenance action: irritability/clarity change,
        # vision blur request goes Mind -> Manager -> Executor, UI shows blur state.
        page.click("#mm-drink-btn")
        page.wait_for_function("() => { const el = document.querySelector('#mm-mind-state'); return el && el.innerText.includes('35'); }")
        page.click("#mm-drink-btn")
        _wait_text(page, "#mm-vision-state", "模糊")
        _wait_text(page, "#mm-mind-state", "70")
        assert page.locator("#mm-vision-preview.on").count() == 1
        assert "视野模糊中" in page.inner_text("#mm-vision-preview-text")
        labels = page.inner_text("#mm-mind-labels")
        assert "喝过酒" in labels and "模糊" in labels
        _wait_text(page, "#mm-mind-requests", "vision_blur")
        _wait_text(page, "#mm-mind-requests", "applied")
        # The blur preview can be disabled for accessibility; toggling off removes the mask.
        page.uncheck("#mm-blur-auto")
        page.wait_for_function("() => !document.querySelector('#mm-vision-preview').classList.contains('on')")
        page.check("#mm-blur-auto")
        page.wait_for_function("() => document.querySelector('#mm-vision-preview').classList.contains('on')")

        # Manual mind correction through the UI form (admin console writes history/audit).
        page.fill("#mm-m-energy", "30")
        page.fill("#mm-m-focus", "32")
        page.fill("#mm-m-irrit", "62")
        page.fill("#mm-m-clarity", "45")
        page.fill("#mm-m-intox", "0")
        page.click("#mm-mind-form button[type=submit]")
        _wait_text(page, "#mm-mind-labels", "有点累")
        _wait_text(page, "#mm-mind-labels", "有点烦")
        _wait_text(page, "#mm-mind-state", "30")
        # No user-confirmation dialog anywhere in the panel.
        assert "等待用户确认" not in page.inner_text("#view-maintenance")

        # Daily tiers: L1 raw turn retained + shown for the thread; query hits L1.
        page.fill("#mm-daily-thread", tid)
        page.fill("#mm-daily-query", "核桃")
        page.click("#mm-daily-form button[type=submit]")
        _wait_text(page, "#mm-daily-result", "今晚聊核桃和合桃的谐音梗")
        _wait_text(page, "#mm-daily-result", "L1 最近原文")
        assert "L1" in page.inner_text("#mm-tiers")

        # KB hybrid search: 核桃知识 hit with breakdown and core boost.
        page.fill("#mm-kb-query", "核桃")
        page.fill("#mm-kb-cues", "核桃, 合桃")
        page.click("#mm-kb-form button[type=submit]")
        _wait_text(page, "#mm-kb-results", "核桃知识")
        _wait_text(page, "#mm-kb-results", "core_boost")
        _wait_text(page, "#mm-kb-results", "matched=")

        # Board need: open item visible, no blocking user prompt.
        page.fill("#mm-need-subject", "UI 需要 LLM 关系抽取")
        page.click("#mm-need-form button[type=submit]")
        _wait_text(page, "#mm-board", "UI 需要 LLM 关系抽取")
        _wait_text(page, "#mm-board", "need")
        assert "不向用户确认" in page.inner_text("#mm-board-card")

        # Admin rollback from the audit list restores pre-manual core; status shown.
        page.click("#mm-core-requests [data-mm-rollback]")
        _wait_text(page, "#mm-core-requests", "rolled_back")
        page.wait_for_function("() => !document.querySelector('#mm-core-view').innerText.includes('用户喜欢核桃与合桃的谐音梗')")
        assert "用户喜欢核桃与合桃的谐音梗" not in page.inner_text("#mm-core-view")

        # Tick button runs due settlements/observation/hourly review without error.
        page.click("#mm-tick-btn")
        page.wait_for_timeout(600)
        assert not errors, errors
        # Other view still navigates (nav/regression smoke).
        page.click('a[data-view="memory"]')
        page.wait_for_selector("#view-memory.active")
        assert page.inner_text("#view-title") == "记忆"
    finally:
        page.close()
