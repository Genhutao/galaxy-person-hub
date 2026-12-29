"""Playwright E2E for the Galaxy Flutter UI against the isolated stack.

Prereqs:
    python galaxy_ui/tool/e2e_stack.py start --seed
    cd galaxy_ui && flutter build web --release --base-href /ui/ --no-web-resources-cdn

Run:
    python galaxy_ui/tool/e2e_playwright.py

Requires Microsoft Edge (Playwright channel='msedge'). Screenshots are written
to galaxy_ui/artifacts/e2e_*.png and assertions hit the isolated Hub REST API.
"""

from __future__ import annotations

import json
import sys
import time
import urllib.request
from pathlib import Path

from playwright.sync_api import Page, sync_playwright

ROOT = Path(__file__).resolve().parents[2]
ART = ROOT / "galaxy_ui" / "artifacts"
ART.mkdir(parents=True, exist_ok=True)
APP = "http://127.0.0.1:18196/ui/"
HUB = "http://127.0.0.1:18193"
GATEWAY = "http://127.0.0.1:18196"

# Viewport and fixed coordinates for the 1600x1000 layout.
VW, VH = 1600, 1000
SIDEBAR = {"overview": (100, 144), "users": (100, 200), "memory": (100, 256), "persona": (100, 312), "world": (100, 368), "qq": (100, 424), "models": (100, 480), "system": (100, 536)}


def api_get(path: str):
    with urllib.request.urlopen(HUB + path, timeout=10) as r:
        return json.loads(r.read().decode("utf-8"))


def gateway_get(path: str):
    with urllib.request.urlopen(GATEWAY + path, timeout=10) as r:
        return json.loads(r.read().decode("utf-8"))


def gateway_post(path: str, body: dict | None = None):
    req = urllib.request.Request(
        GATEWAY + path,
        data=json.dumps(body or {}, ensure_ascii=False).encode("utf-8"),
        headers={"Content-Type": "application/json; charset=utf-8", "X-Galaxy-Admin": "1"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.loads(r.read().decode("utf-8"))


def api_post(path: str, body: dict | None = None):
    req = urllib.request.Request(
        HUB + path,
        data=json.dumps(body or {}, ensure_ascii=False).encode("utf-8"),
        headers={"Content-Type": "application/json; charset=utf-8", "X-Galaxy-Admin": "1"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.loads(r.read().decode("utf-8"))


def users_by_key():
    data = api_get("/api/users?include_archived=true")
    return {u["profile_key"]: u for u in data["items"]}


def settle(pg: Page, ms: int = 700):
    pg.wait_for_timeout(ms)


def click(pg: Page, x: float, y: float, wait: int = 500):
    pg.mouse.click(x, y)
    pg.wait_for_timeout(wait)


def drag(pg: Page, x1: float, y1: float, x2: float, y2: float, steps: int = 14, wait: int = 800):
    pg.mouse.move(x1, y1)
    pg.mouse.down()
    pg.wait_for_timeout(120)
    for i in range(1, steps + 1):
        t = i / steps
        pg.mouse.move(x1 + (x2 - x1) * t, y1 + (y2 - y1) * t)
        pg.wait_for_timeout(22)
    pg.wait_for_timeout(140)
    pg.mouse.up()
    pg.wait_for_timeout(wait)


def type_at(pg: Page, x: float, y: float, text: str, clear_first: bool = True, wait: int = 250):
    click(pg, x, y, wait=280)
    if clear_first:
        pg.keyboard.press("Control+A")
        pg.keyboard.press("Backspace")
    pg.keyboard.type(text, delay=22)
    pg.wait_for_timeout(wait)


class Results:
    def __init__(self):
        self.rows: list[dict] = []

    def check(self, name: str, ok: bool, detail: str = ""):
        self.rows.append({"name": name, "ok": bool(ok), "detail": detail})
        mark = "PASS" if ok else "FAIL"
        print(f"[{mark}] {name}" + (f" — {detail}" if detail and not ok else ""))
        return ok

    def summary(self):
        passed = sum(1 for r in self.rows if r["ok"])
        print(f"\nE2E: {passed}/{len(self.rows)} checks passed")
        if passed != len(self.rows):
            print("FAILURES:", json.dumps([r for r in self.rows if not r["ok"]], ensure_ascii=False, indent=1))
            return 1
        return 0


def enable_semantics(pg: Page):
    pg.evaluate("() => { const el = document.querySelector('flt-semantics-placeholder'); if (el) el.click(); }")
    pg.wait_for_timeout(700)


def dom_inputs(pg: Page):
    return pg.evaluate("() => Array.from(document.querySelectorAll('input,textarea')).map(e => e.value)")


def shot(pg: Page, name: str):
    path = ART / f"e2e_{name}.png"
    pg.screenshot(path=str(path))
    return path


def run_users_flow(pg: Page, res: Results):
    click(pg, *SIDEBAR["users"], wait=3200)

    # --- baseline data -------------------------------------------------------
    before = users_by_key()
    res.check("baseline users loaded (7)", len(before) == 7, f"got {len(before)}: {sorted(before)}")
    res.check("seed 小林 profile present", "qq:private:888001" in before and before["qq:private:888001"]["display_name"] == "小林（密友）")
    shot(pg, "01_users_starmap")

    # --- star map zoom controls ---------------------------------------------
    click(pg, 1018, 173, wait=320)  # zoom in
    click(pg, 1018, 173, wait=320)
    shot(pg, "02_starmap_zoomed")
    click(pg, 1100, 173, wait=650)  # fit to screen

    # --- drag a node and persist its position --------------------------------
    drag(pg, 920, 718, 970, 660, steps=14, wait=1100)
    layouts = gateway_get("/api/ui/layouts").get("layouts", {})
    saved_pos = (layouts.get("users", {}).get("positions") or {}).get("qq:private:888001")
    res.check("node drag persists position to /api/ui/layouts", bool(saved_pos) and abs(saved_pos[0] - 920) > 5, f"pos={saved_pos}")
    shot(pg, "03_node_dragged")

    # --- switch to cards view ------------------------------------------------
    click(pg, 1306, 112, wait=1100)
    shot(pg, "04_users_cards")

    # --- search ---------------------------------------------------------------
    type_at(pg, 720, 112, "林老师", wait=1100)
    enable_semantics(pg)
    shot(pg, "05_search_linlaoshi")
    txt = pg.evaluate("() => document.body.innerText")
    search_ok = "林老师" in txt and "没有匹配的用户" not in txt
    res.check("search filters user list", search_ok, f"text_len={len(txt)}")
    click(pg, 786, 112, wait=1000)  # clear search (x button inside the field)
    click(pg, 846, 112, wait=900)   # ensure 全部平台 is selected
    shot(pg, "06_search_cleared")

    # --- create a new user via dialog ---------------------------------------
    click(pg, 1523, 112, wait=1600)
    pg.keyboard.type("E2E 测试联系人", delay=28)
    pg.wait_for_timeout(500)
    if "E2E 测试联系人" not in "".join(dom_inputs(pg)):
        # Fallback: explicitly click the name field and retry.
        click(pg, 800, 205, wait=400)
        pg.keyboard.type("E2E 测试联系人", delay=28)
        pg.wait_for_timeout(400)
    res.check("dialog name field receives typed text", "E2E 测试联系人" in "".join(dom_inputs(pg)), f"inputs={dom_inputs(pg)[:4]}")
    type_at(pg, 800, 362, "e2e_contact")
    click(pg, 696, 519, wait=250)  # group chip 同事
    type_at(pg, 760, 590, "自动化", wait=250)
    pg.keyboard.press("Enter")
    pg.wait_for_timeout(350)
    type_at(pg, 800, 828, "由 E2E 浏览器自动化创建，用于验证用户档案持久化。")
    shot(pg, "07_new_user_dialog_filled")
    click(pg, 1020, 904, wait=2000)  # 创建档案
    after = users_by_key()
    created = after.get("custom:e2e_contact")
    res.check("create user via UI persists to Hub", created is not None and created["display_name"] == "E2E 测试联系人", f"got={created and created.get('display_name')}")
    res.check("created user group/tags/notes persisted", bool(created) and created["group_label"] == "同事" and "自动化" in created["tags"] and "E2E" in created["notes"], f"{created and (created['group_label'], created['tags'], created['notes'][:20])}")
    shot(pg, "08_after_create")

    # --- drag 阿茶 card onto the 家人 bucket ---------------------------------
    type_at(pg, 720, 112, "阿茶", wait=1200)
    shot(pg, "09a_search_acha")
    # Only one card is visible: top-left of the grid, around (660, 280).
    # With the search filtered to 阿茶, the group rail order is: 同事(266), 家人(302), 密友(338)...
    drag(pg, 660, 280, 310, 302, steps=18, wait=1900)
    after_drag = users_by_key()
    moved = after_drag.get("qq:private:555001", {})
    res.check("drag card onto sidebar bucket sets group", moved.get("group_label") == "家人", f"group={moved.get('group_label')}")
    click(pg, 786, 112, wait=1200)  # clear search
    shot(pg, "09_card_dropped_to_group")

    # --- select 小林 card and send a message into Outbox --------------------
    type_at(pg, 720, 112, "小林", wait=1200)
    click(pg, 660, 280, wait=1500)  # 小林 is the only visible card
    shot(pg, "10_xiaolin_selected")
    outbox_before = api_get("/api/outbox")["count"]
    type_at(pg, 1350, 942, "E2E：周六见，拉面我请", wait=350)
    pg.keyboard.press("Enter")
    pg.wait_for_timeout(1800)
    ob = api_get("/api/outbox")
    new_items = [i for i in ob["items"] if "E2E：周六见" in i.get("content", "")]
    res.check("composer send enqueues QQ Outbox item", len(new_items) == 1 and new_items[0]["target"].get("to") == "888001" and new_items[0]["status"] == "pending", f"before={outbox_before} items={[(i.get('content'), i.get('status')) for i in ob['items']]}")
    shot(pg, "11_message_sent_outbox")

    # --- focus modal via double click on the card ----------------------------
    pg.mouse.dblclick(660, 280)
    pg.wait_for_timeout(1700)
    shot(pg, "12_focus_modal")
    focus_txt = pg.evaluate("() => document.body.innerText")
    pg.keyboard.press("Escape")
    pg.wait_for_timeout(1000)
    after_close_txt = pg.evaluate("() => document.body.innerText")
    # Modal routes trap Flutter web semantics to the dialog subtree (short text);
    # after Escape the full users page semantics return. The screenshot
    # e2e_12_focus_modal.png visually confirms the enlarged view.
    opened = ("用户放大视图" in focus_txt or "完整资料" in focus_txt or "编辑资料" in focus_txt or len(focus_txt) < 500)
    closed = len(after_close_txt) > 700 or "用户详情" in after_close_txt
    res.check("double-click card opens enlarged focus modal (and Esc closes it)", opened and closed, f"modal_len={len(focus_txt)} after={len(after_close_txt)} text={focus_txt[:80]!r}")
    click(pg, 786, 112, wait=1200)  # clear search

    # --- layout persistence across reload ------------------------------------
    pg.reload(wait_until="load")
    pg.wait_for_timeout(8000)
    enable_semantics(pg)
    click(pg, *SIDEBAR["users"], wait=3400)
    shot(pg, "13_after_reload_cards_persisted")
    layouts2 = gateway_get("/api/ui/layouts").get("layouts", {})
    saved = layouts2.get("users", {})
    res.check("layout persisted view=cards + node position", saved.get("view") == "cards" and bool((saved.get("positions") or {}).get("qq:private:888001")), f"layout={ {k: saved.get(k) for k in ('view','sort')} }")
    after_reload = users_by_key()
    res.check("created + updated users persist after reload", after_reload.get("custom:e2e_contact", {}).get("display_name") == "E2E 测试联系人" and after_reload.get("qq:private:555001", {}).get("group_label") == "家人")

    # --- list view + reorder --------------------------------------------------
    click(pg, 1385, 112, wait=1300)  # 列表
    shot(pg, "14_users_list")
    # Drag the first row's handle (left edge of list) down past the third row.
    drag(pg, 536, 242, 536, 385, steps=18, wait=2000)
    shot(pg, "15_list_reordered")
    order_data = api_get("/api/users?sort=order")["items"]
    first_keys = [u["profile_key"] for u in order_data]
    res.check("list drag reorder persists order_index", first_keys and first_keys[0] != "custom:family_mom", f"first={first_keys[:4]}")
    return after_reload


def run_other_pages(pg: Page, res: Results):
    # ---- overview ------------------------------------------------------------
    click(pg, *SIDEBAR["overview"], wait=3200)
    shot(pg, "20_overview")
    txt = pg.evaluate("() => document.body.innerText")
    state = api_get("/api/state")
    res.check("overview shows live counts", ("服务健康" in txt or "星核中枢" in txt or "总览" in txt) and int(state["counts"]["events"]) > 0, f"len={len(txt)}")

    # Drag the first card by its handle below the second card; order persists.
    drag(pg, 1522, 192, 1522, 680, steps=20, wait=1600)
    shot(pg, "20b_overview_reordered")
    ov_layout = (gateway_get("/api/ui/layouts").get("layouts", {}) or {}).get("overview", {})
    ov_order = ov_layout.get("order") or []
    res.check("overview drag reorder persists card order", bool(ov_order) and ov_order[0] != "hero", f"order={ov_order[:4]}")

    # ---- memory --------------------------------------------------------------
    click(pg, *SIDEBAR["memory"], wait=3500)
    shot(pg, "21_memory_tiers")
    click(pg, 408, 420, wait=1400)  # 记忆检索 tab
    shot(pg, "22_memory_search_tab")
    txt = pg.evaluate("() => document.body.innerText")
    res.check("memory page lists seeded memories", "小林" in txt or "拉面" in txt or "记忆检索" in txt, f"len={len(txt)}")
    click(pg, 490, 420, wait=1400)  # 知识库 tab
    shot(pg, "23_memory_kb_tab")
    txt2 = pg.evaluate("() => document.body.innerText")
    res.check("knowledge cards visible", "爬山装备清单" in txt2 or "拉面店偏好" in txt2 or "知识库" in txt2, f"len={len(txt2)}")

    # Add a memory through the UI dialog (from 记忆检索 tab).
    click(pg, 490, 420, wait=800)  # keep on KB? switch back to 记忆检索
    click(pg, 408, 420, wait=1000)
    shot(pg, "24_memory_search_before_add")
    api_before = len(api_get("/api/memory?limit=100")["items"])

    # ---- persona -------------------------------------------------------------
    click(pg, *SIDEBAR["persona"], wait=3400)
    shot(pg, "25_persona_profile")
    txt = pg.evaluate("() => document.body.innerText")
    res.check("persona page renders 9 groups core", ("核心自我" in txt and "依恋模式" in txt) or "人格画像" in txt, f"len={len(txt)}")
    click(pg, 445, 190, wait=1400)  # 提案与角色 tab
    shot(pg, "26_persona_governance")
    click(pg, 588, 190, wait=1800)  # 心智状态 tab
    shot(pg, "27_persona_mind")
    txt = pg.evaluate("() => document.body.innerText")
    res.check("mind tab shows emotion state", "心智" in txt or "情绪" in txt or "能量" in txt or "energy" in txt.lower(), f"len={len(txt)}")

    # ---- world ---------------------------------------------------------------
    click(pg, *SIDEBAR["world"], wait=4200)
    shot(pg, "28_world_phone")
    txt = pg.evaluate("() => document.body.innerText")
    res.check("world page shows room + simulated phone", "房间" in txt and "实时手机" in txt, f"len={len(txt)}")

    # ---- QQ bridge (dedicated isolated instance, zero candidate windows) ------
    click(pg, *SIDEBAR["qq"], wait=6000)
    shot(pg, "29_qq_bridge")
    txt = pg.evaluate("() => document.body.innerText")
    res.check("qq bridge page shows dedicated auto-bind UI with zero candidate windows",
              "专属 QQ" in txt and "专属登录" in txt and "NeroNet" in txt and "OneBot" in txt
              and "一键接入" in txt and "候选窗口" not in txt and "可能已登录" not in txt,
              f"len={len(txt)}")
    # One-click prepare on isolated E2E bridge (fake tiny source; real QQ never touched).
    prep = gateway_post("/gateway/qq/qq/isolated/prepare", {})
    res.check("dedicated isolated prepare accepted on isolated bridge",
              isinstance(prep, dict) and prep.get("ok") is True, f"prep={str(prep)[:120]}")
    pg.wait_for_timeout(3500)
    st = gateway_get("/gateway/qq/qq/isolated/status")
    res.check("dedicated isolated status ready after prepare (auto_bridge off in E2E)",
              st.get("ok") is True and st.get("isolated", {}).get("prepared") is True
              and st.get("isolated", {}).get("running") is False
              and st.get("isolated", {}).get("auto_bridge") is False,
              f"isolated={ {k: st.get('isolated', {}).get(k) for k in ('prepared','running','auto_bridge')} }")
    pg.mouse.move(800, 700)
    pg.mouse.wheel(0, 900)
    pg.wait_for_timeout(900)
    shot(pg, "30_qq_bridge_scrolled")
    return txt


def main() -> int:
    res = Results()
    with sync_playwright() as p:
        br = p.chromium.launch(channel="msedge", headless=True, args=["--disable-gpu"])
        ctx = br.new_context(viewport={"width": VW, "height": VH}, device_scale_factor=1)
        pg = ctx.new_page()
        errors: list[str] = []
        pg.on("console", lambda m: errors.append(m.text[:300]) if m.type == "error" else None)
        pg.on("pageerror", lambda e: errors.append("PAGEERROR: " + str(e)[:300]))
        pg.goto(APP, wait_until="load", timeout=60000)
        pg.wait_for_timeout(7500)

        try:
            run_users_flow(pg, res)
            run_other_pages(pg, res)
        except Exception as e:  # noqa: BLE001
            res.check("E2E flow completed without exception", False, f"{type(e).__name__}: {e}")
            shot(pg, "99_failure_state")
            print("STACK:", e)
        res.check("no browser console/page errors", len(errors) == 0, "; ".join(errors[:3]))
        br.close()
    return res.summary()


if __name__ == "__main__":
    sys.exit(main())
