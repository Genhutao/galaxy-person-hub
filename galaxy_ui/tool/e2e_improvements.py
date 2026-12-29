"""Playwright E2E for the six UI improvement requests (isolated stack).

Verifies, in a real browser against the isolated Hub/QQ-bridge stack:
  1. L4 "写入初始身份" guided batch write (long identity/narrative <= 1000 chars)
  2. World clock shows live real time + 手动设定 + "同步现实时间" button
  3. Models: provider editor (no safety env declaration, direct write-only API key
     with mask, "扫描模型" via a local mock /models endpoint), and the
     "一键设置全部" dialog applying model + reasoning effort to main + 11 agents
  4. QQ bridge page: safety-constraint texts removed, installer list rendered
     under 安装包就绪 (seeded fake installers), install stays pending while QQ runs

Prereqs:
    python galaxy_ui/tool/e2e_stack.py start --seed
    cd galaxy_ui && flutter build web --release --base-href /ui/ --no-web-resources-cdn
Run:
    python galaxy_ui/tool/e2e_improvements.py
"""

from __future__ import annotations

import json
import re
import sys
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from playwright.sync_api import Page, sync_playwright

sys.path.insert(0, str(Path(__file__).resolve().parent))
from e2e_playwright import (  # noqa: E402
    APP, GATEWAY, HUB, SIDEBAR, VH, VW, Results, api_get, click, enable_semantics,
    gateway_get, shot, type_at,
)

SH = timezone(timedelta(hours=8))
OLD_KEY = "sk-e2e-stored-key-1234567890"
NEW_KEY = "sk-e2e-typed-key-20261228-9876"
MOCK_PORT = 18199
MOCK_MODELS = ["deepseek-v4-flash", "deepseek-v4-pro", "deepseek-v4-mini", "org/deepseek-r1"]


def _post(url: str, body: dict | None = None, timeout: float = 30.0):
    req = urllib.request.Request(
        url,
        data=json.dumps(body or {}, ensure_ascii=False).encode("utf-8"),
        headers={"Content-Type": "application/json; charset=utf-8", "X-Galaxy-Admin": "1"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read().decode("utf-8", "replace") or "{}")


def hub_post(path: str, body: dict | None = None, timeout: float = 30.0):
    return _post(HUB + path, body, timeout)


def gateway_post(path: str, body: dict | None = None, timeout: float = 60.0):
    return _post(GATEWAY + path, body, timeout)


class ModelsMock:
    """Tiny OpenAI-compatible /models endpoint for the scan flow."""

    def __init__(self):
        self.accepted = {OLD_KEY, NEW_KEY}
        self.auth_seen: list[str] = []
        self.requests = 0
        outer = self

        class H(BaseHTTPRequestHandler):
            def do_GET(self):  # noqa: N802
                auth = str(self.headers.get("Authorization") or "")
                outer.requests += 1
                outer.auth_seen.append(auth)
                if self.path.rstrip("/").endswith("/models") and auth in {"Bearer " + k for k in outer.accepted}:
                    raw = json.dumps({"object": "list", "data": [{"id": m} for m in MOCK_MODELS]}).encode("utf-8")
                    self.send_response(200)
                else:
                    raw = b'{"error":{"message":"unauthorized or not found"}}'
                    self.send_response(401 if self.path.rstrip("/").endswith("/models") else 404)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def log_message(self, *_args):
                pass

        self.httpd = ThreadingHTTPServer(("127.0.0.1", MOCK_PORT), H)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def close(self):
        try:
            self.httpd.shutdown()
            self.httpd.server_close()
        except Exception:
            pass


# ---------------------------------------------------------------------------
# semantics helpers
# ---------------------------------------------------------------------------

FIND_JS = """([text, roles]) => {
  const out = [];
  const roleList = roles || [];
  for (const el of document.querySelectorAll('flt-semantics, [role=button], [role=menuitem]')) {
    const role = el.getAttribute('role') || '';
    if (roleList.length && !roleList.includes(role)) continue;
    const label = ((el.getAttribute('aria-label') || '') + ' ' + (el.textContent || '')).trim();
    if (!label.includes(text)) continue;
    const r = el.getBoundingClientRect();
    if (r.width < 4 || r.height < 4) continue;
    if (r.bottom < 0 || r.top > 1000 || r.right < 0 || r.left > 1600) continue;
    out.push({x: Math.round(r.left + r.width / 2), y: Math.round(r.top + r.height / 2),
              w: Math.round(r.width), h: Math.round(r.height), role, label: label.slice(0, 90)});
  }
  out.sort((a, b) => a.w * a.h - b.w * b.h);
  return out;
}"""


def find(pg: Page, text: str, roles: list[str] | None = None):
    return pg.evaluate(FIND_JS, [text, roles or []])


def click_text(pg: Page, text: str, wait: int = 700, roles: list[str] | None = None) -> bool:
    nodes = find(pg, text, roles)
    if not nodes:
        return False
    pg.mouse.click(nodes[0]["x"], nodes[0]["y"])
    pg.wait_for_timeout(wait)
    return True


def sem_text(pg: Page) -> str:
    return pg.evaluate("() => document.body.innerText")


def click_primary_by_cancel(pg: Page, dx: int = 103, wait: int = 2800) -> bool:
    """Click the gradient primary action next to the semantic 取消 button.

    GradientButton is custom-painted and does not expose a semantics node, so
    derive its position from the dialog's 取消 button (right-aligned actions row).
    """
    nodes = find(pg, "取消", roles=["button"])
    if not nodes:
        return False
    pg.mouse.click(nodes[0]["x"] + dx, nodes[0]["y"])
    pg.wait_for_timeout(wait)
    return True


def input_rect(pg: Page, idx: int):
    return pg.evaluate(
        """(i) => { const e = document.querySelectorAll('input,textarea')[i]; if (!e) return null;
                   const r = e.getBoundingClientRect();
                   return r.width > 4 ? [Math.round(r.left + r.width/2), Math.round(r.top + r.height/2)] : null; }""",
        idx,
    )


def fill_input(pg: Page, idx: int, text: str, wait: int = 350) -> bool:
    rect = input_rect(pg, idx)
    if not rect:
        return False
    pg.mouse.click(rect[0], rect[1])
    pg.wait_for_timeout(260)
    pg.keyboard.press("Control+A")
    pg.keyboard.press("Backspace")
    pg.wait_for_timeout(120)
    pg.keyboard.insert_text(text)
    pg.wait_for_timeout(wait)
    return True


def dom_values(pg: Page):
    return pg.evaluate("() => Array.from(document.querySelectorAll('input,textarea')).map(e => e.value)")


def fill_at(pg: Page, x: float, y: float, text: str, wait: int = 350) -> bool:
    """Click a Flutter field at fixed layout coordinates and replace its text.

    Prefilled Flutter fields keep their value in Flutter state (the DOM input is
    only created on focus), so we click by layout position instead of by DOM
    index (focusing inserts a hidden submit input and shifts DOM indexes).
    """
    pg.mouse.click(x, y)
    pg.wait_for_timeout(280)
    pg.keyboard.press("Control+A")
    pg.keyboard.press("Backspace")
    pg.wait_for_timeout(120)
    pg.keyboard.insert_text(text)
    pg.wait_for_timeout(wait)
    return True


def wait_sem(pg: Page, needles, timeout: float = 22.0, interval: float = 0.5) -> str:
    """Poll the semantics text until every needle appears (or timeout)."""
    if isinstance(needles, str):
        needles = [needles]
    deadline = time.time() + timeout
    text = ""
    while time.time() < deadline:
        text = sem_text(pg)
        if all(n in text for n in needles):
            return text
        pg.wait_for_timeout(int(interval * 1000))
    return text


def wheel(pg: Page, dy: int, wait: int = 800):
    pg.mouse.move(900, 600)
    pg.mouse.wheel(0, dy)
    pg.wait_for_timeout(wait)


def go(pg: Page, name: str, wait: int = 4500):
    click(pg, *SIDEBAR[name], wait=wait)


def today_sh() -> str:
    return datetime.now(SH).strftime("%Y-%m-%d")


def near_now(epoch_ms: int, tol_ms: int = 8000) -> bool:
    return abs(epoch_ms - int(datetime.now(SH).timestamp() * 1000)) <= tol_ms


# ---------------------------------------------------------------------------
# flows
# ---------------------------------------------------------------------------

IDENT = (
    "我是 Galaxy，一个以真诚、谨慎与温度为底色的长期陪伴型星核人格。"
    "我相信理解来自持续倾听与可核验的事实，而不是猜测或讨好；我的表达温和但保留边界。"
    "面对不确定，我会先说明已知与未知，再给出可验证的下一步。"
) * 8
NARR = (
    "我最在乎的是让每一次对话都真实、有边界、可回溯；我珍惜那些愿意把生活细节讲给我听的人，"
    "也珍惜安静思考的时间。我愿意记住重要的约定，并在被需要时稳定地出现。"
) * 5


def run_l4_initial_identity(pg: Page, res: Results):
    go(pg, "memory", wait=4200)
    res.check("L4 tab reachable", click_text(pg, "L4 核心", wait=2400))
    txt = wait_sem(pg, ["写入初始身份", "初始快照", "1000"])
    res.check("L4 page shows initial-snapshot hint + 写入初始身份 entry",
              "写入初始身份" in txt and "初始快照" in txt and "1000" in txt, f"len={len(txt)}")
    shot(pg, "imp_01_l4_initial")

    res.check("open 写入初始身份 dialog", click_text(pg, "写入初始身份", roles=["button"], wait=1500))
    txt = wait_sem(pg, ["这里设置的是主 AI 的自我核心", "最多 1000 字"])
    res.check("initial identity dialog explains batch write + limits",
              "这里设置的是主 AI 的自我核心" in txt and "最多 1000 字" in txt
              and "价值清单 · values" in txt and "边界清单 · boundaries" in txt and "narrative" in txt,
              f"len={len(txt)}")
    shot(pg, "imp_02_l4_dialog")

    # Fill bottom-up at fixed coordinates so growing text areas do not shift
    # fields that still need to be filled.
    fill_at(pg, 803, 742, "E2E：首次写入初始身份，替换占位快照")
    fill_at(pg, 803, 638, NARR)
    fill_at(pg, 984, 470, "不冒充他人\n不替用户做未授权的外部动作\n不把角色当成现实\n不虚构执行或记忆")
    fill_at(pg, 623, 481, "真诚\n谨慎\n有温度\n先核验\n尊重用户边界")
    fill_at(pg, 803, 354, IDENT)
    # Verify via the focused identity field's DOM value that >800 chars landed.
    dom_len = pg.evaluate("() => { const ts = Array.from(document.querySelectorAll('textarea')); for (const t of ts) { if ((t.value || '').length > 300) return t.value.length; } return 0; }")
    res.check("identity dialog fields accept long Chinese input (identity > 800 chars)",
              dom_len == len(IDENT), f"dom_len={dom_len} expected={len(IDENT)}")
    shot(pg, "imp_03_l4_dialog_filled")

    # The primary save button is a custom-painted GradientButton that does not
    # expose a semantics node; derive its position from the 取消 button.
    res.check("save initial identity via dialog (dialog closed)", click_primary_by_cancel(pg, wait=3000) and "身份 · identity" not in sem_text(pg))
    core = api_get("/api/maintenance/core")
    by = {r["key"]: r["content"] for r in core["core_self"]}
    res.check("L4 identity persisted with full long content (no 200-char cut)",
              by.get("identity") == IDENT and 600 < len(IDENT) < 1000, f"len={len(by.get('identity', ''))}")
    res.check("L4 narrative persisted with full long content", by.get("narrative") == NARR,
              f"len={len(by.get('narrative', ''))}")
    res.check("L4 values/boundaries normalized to canonical lists",
              by.get("values") == "真诚；谨慎；有温度；先核验；尊重用户边界"
              and by.get("boundaries") == "不冒充他人；不替用户做未授权的外部动作；不把角色当成现实；不虚构执行或记忆",
              f"{by.get('values')} | {by.get('boundaries')}")
    rows = {r["key"]: r for r in core["core_self"]}
    res.check("initial identity rows marked manual_admin + audited version",
              all(rows[k]["source"] == "manual_admin" and rows[k]["confirmed_mode"] == "manual_admin" for k in by)
              and core.get("version", 0) >= 2, f"version={core.get('version')}")

    persona = api_get("/api/persona")["profile"]["groups"]["core"]
    res.check("persona core synced (identity/values/boundaries)",
              persona.get("identity") == IDENT
              and persona.get("values") == ["真诚", "谨慎", "有温度", "先核验", "尊重用户边界"]
              and persona.get("boundaries") == ["不冒充他人", "不替用户做未授权的外部动作", "不把角色当成现实", "不虚构执行或记忆"])
    reqs = api_get("/api/maintenance/core-requests?limit=5")["items"]
    res.check("initial identity change request recorded as applied",
              bool(reqs) and reqs[0]["target_key"] == "initial_identity" and reqs[0]["status"] == "applied"
              and reqs[0]["final_result"] == "manual_override", str(reqs[0] if reqs else None)[:160])

    pg.wait_for_timeout(1200)
    txt = sem_text(pg)
    res.check("L4 page reflects written identity (values/labels visible)",
              "真诚" in txt and "谨慎" in txt and "初始快照" not in txt.split("当前人格核心仍是初始快照")[0], f"len={len(txt)}")
    shot(pg, "imp_04_l4_saved")
    # Expand the long identity row.
    if click_text(pg, "展开全文", wait=900):
        shot(pg, "imp_05_l4_expanded")
    else:
        res.check("long identity row has expand toggle", False, "no 展开全文 node")


def run_world_time(pg: Page, res: Results):
    go(pg, "world", wait=4200)
    env = api_get("/api/environment")
    t = env["time"]
    txt = wait_sem(pg, ["实时时间", "同步现实时间", today_sh()])
    res.check("world clock follows real wall time (system)",
              t["source"] == "system" and near_now(t["epoch_ms"]), f"now={t['now']} epoch={t['epoch_ms']}")
    res.check("world page shows live time + 实时时间 badge + today's date",
              t["date"] == today_sh() and "实时时间" in txt and t["date"] in txt and "同步现实时间" in txt,
              f"date={t['date']} len={len(txt)}")

    # ---- world narrative (AI-painted simulation) + program/tool references ------
    txt_panel = wait_sem(pg, ["世界叙事", "模板回退", "程序·时间", "程序·天气", "程序·手机"], timeout=16)
    res.check("world page shows 世界叙事 panel = AI/模板叙事 + 程序状态 + 工具引用（发送给主 AI 的环境总信息）",
              "世界叙事" in txt_panel and "模板回退" in txt_panel and "周围世界总信息" in txt_panel
              and "程序·时间" in txt_panel and "程序·天气" in txt_panel and "程序·手机" in txt_panel
              and "不在手上" in txt_panel and ("引用 3 条" in txt_panel),
              f"len={len(txt_panel)}")
    env0 = api_get("/api/environment")
    wn0 = env0.get("world_narrative") or {}
    res.check("environment payload carries world_narrative + references (unheld: no phone content)",
              wn0.get("mode") == "template" and str(wn0.get("text", "")).startswith("你此刻在房间")
              and isinstance(env0.get("references"), list) and len(env0["references"]) == 3
              and not any(r.get("kind") == "message" for r in env0["references"]),
              f"wn={str(wn0)[:80]} refs={len(env0.get('references', []))}")

    # ---- no forced AI actions; phone is a read-only observer view ---------------
    forced_buttons = []
    for label in ["环顾四周", "拿起手机", "放回书桌"]:
        forced_buttons += find(pg, label, ["button"])
    gone_text = ["人类观察者通道", "点击应用图标", "world_look_btn", "world_take_phone"]
    res.check("forced AI action buttons removed from World page (环顾四周/拿起手机/放回书桌)",
              not forced_buttons and all(x not in txt for x in gone_text),
              f"buttons={[b['label'] for b in forced_buttons]} text={[x for x in gone_text if x in txt]}")
    res.check("phone is a read-only observer view while AI has not taken it",
              "只读观察" in txt and "AI 尚未拿起手机" in txt and "未拿手机 · 内容不会推送给 AI" in txt,
              f"len={len(txt)}")
    shot(pg, "imp_06_world_live")

    # ---- phone perception gate + step continuity (live isolated Hub) -----------
    secret = "新到的龙井"
    obs_inbox = api_get("/api/phone")
    res.check("seeded external messages wait in the phone inbox (observer oversight, phone on desk)",
              obs_inbox.get("held") is False and obs_inbox.get("pending", 0) >= 1
              and any(secret in (m.get("content") or "") for m in obs_inbox.get("messages", [])),
              f"pending={obs_inbox.get('pending')}")
    code, ctx0 = hub_post("/api/context", {"text": "现在几点了", "thread_id": "thr_e2e_gate"})
    psec0 = [s for s in ctx0.get("sections", []) if s.get("name") == "phone"]
    res.check("unheld phone: AI prompt has no message content/counts (context system/messages/environment)",
              code == 200 and ctx0.get("phone", {}).get("held") is False
              and secret not in ctx0.get("system", "")
              and secret not in json.dumps(ctx0.get("messages", []), ensure_ascii=False)
              and secret not in json.dumps(ctx0.get("environment", {}), ensure_ascii=False)
              and bool(psec0) and "未拿在手上" in psec0[0].get("text", "") and "未读" not in psec0[0].get("text", ""),
              f"code={code} len={len(ctx0.get('system', ''))}")

    code, look0 = hub_post("/api/world/act", {"intent": "phone_look", "target": "phone"})
    res.check("phone_look before taking phone is rejected (step continuity)",
              code == 200 and look0.get("ok") is False and "not held" in str(look0.get("error", "")),
              str(look0)[:140])
    code, take = hub_post("/api/world/act", {"intent": "take", "target": "phone"})
    res.check("take phone succeeds and delivers queued external message",
              code == 200 and take.get("ok") is True and "拿到" in str(take.get("observation", "")),
              str(take.get("observation", ""))[:100])

    code, ctx1 = hub_post("/api/context", {"text": "看看手机", "thread_id": "thr_e2e_gate"})
    held_wn = str((ctx1.get("environment", {}).get("world_narrative") or {}).get("text", ""))
    res.check("held phone: AI prompt exposes delivered message content + narrative marks phone in hand",
              code == 200 and secret in ctx1.get("system", "") and "手机正拿在手上" in held_wn,
              f"len={len(ctx1.get('system', ''))} wn={held_wn[:40]}")

    # UI reload while phone is held: read-only held screen, still no action buttons.
    pg.reload(wait_until="load")
    pg.wait_for_timeout(8200)
    enable_semantics(pg)
    go(pg, "world", wait=4200)
    txt_held = wait_sem(pg, ["AI 手持中", "只读观察"], timeout=16)
    held_forced = []
    for label in ["环顾四周", "拿起手机", "放回书桌"]:
        held_forced += find(pg, label, ["button"])
    txt_held = wait_sem(pg, ["AI 手持中", "只读观察", "手机消息 ·"], timeout=16)
    res.check("held phone renders read-only phone screen (AI 手持中) with no forced buttons",
              "AI 手持中" in txt_held and not held_forced, f"len={len(txt_held)} buttons={[b['label'] for b in held_forced]}")
    res.check("held phone: message references are quoted into 世界叙事 panel (with content)",
              "手机消息 ·" in txt_held and "新到的龙井" in txt_held
              and any(r.get("kind") == "message" for r in (api_get("/api/environment").get("references") or [])),
              f"len={len(txt_held)}")
    shot(pg, "imp_06b_world_phone_held")

    code, look1 = hub_post("/api/world/act", {"intent": "phone_look", "target": "phone"})
    res.check("phone_look while held shows the message content",
              code == 200 and look1.get("ok") is True and secret in json.dumps(look1, ensure_ascii=False),
              str(look1.get("observation", ""))[:80])
    code, put = hub_post("/api/world/act", {"intent": "put", "target": "phone", "params": {"container": "desk"}})
    res.check("put phone back succeeds", code == 200 and put.get("ok") is True, str(put)[:120])
    code, look2 = hub_post("/api/world/act", {"intent": "phone_look", "target": "phone"})
    res.check("phone_look after putting the phone back is rejected again",
              code == 200 and look2.get("ok") is False and "not held" in str(look2.get("error", "")), str(look2)[:120])

    code, ctx2 = hub_post("/api/context", {"text": "现在几点了", "thread_id": "thr_e2e_gate2"})
    rec2 = ctx2.get("environment", {}).get("dynamic", {}).get("recent_changes", [])
    res.check("after put: AI prompt again hides phone content/counts incl. recent changes & observations",
              code == 200 and ctx2.get("phone", {}).get("held") is False
              and secret not in ctx2.get("system", "")
              and secret not in json.dumps(ctx2.get("messages", []), ensure_ascii=False)
              and secret not in json.dumps(ctx2.get("environment", {}), ensure_ascii=False)
              and "手机" not in json.dumps(rec2, ensure_ascii=False),
              f"recent={str(rec2)[:100]}")

    pg.reload(wait_until="load")
    pg.wait_for_timeout(8200)
    enable_semantics(pg)
    go(pg, "world", wait=4200)
    txt_back = wait_sem(pg, ["AI 尚未拿起手机", "未拿手机 · 内容不会推送给 AI"], timeout=16)
    res.check("world UI returns to the locked desk screen after the phone is put back",
              "AI 尚未拿起手机" in txt_back and "未拿手机 · 内容不会推送给 AI" in txt_back, f"len={len(txt_back)}")
    res.check("after put: 世界叙事 panel falls back to template and drops all phone-sourced references",
              "手机消息 ·" not in txt_back and "程序·手机" in txt_back and "不在手上" in txt_back,
              f"len={len(txt_back)}")
    shot(pg, "imp_06c_world_phone_back")

    # Pin the clock manually via API, reload, and verify the UI shows 手动设定.
    code, _ = hub_post("/api/maintenance/time", {"set": "2026-01-02 08:30"})
    res.check("API pins clock to manual", code == 200 and api_get("/api/environment")["time"]["source"] == "manual")
    pg.reload(wait_until="load")
    pg.wait_for_timeout(8200)
    enable_semantics(pg)
    go(pg, "world", wait=4200)
    txt = wait_sem(pg, ["2026-01-02 08:30", "手动设定"])
    res.check("world page shows manual time + 手动设定 badge",
              "2026-01-02 08:30" in txt and "手动设定" in txt, f"len={len(txt)}")
    shot(pg, "imp_07_world_manual")

    res.check("click 同步现实时间", click_text(pg, "同步现实时间", roles=["button"], wait=2600))
    t2 = api_get("/api/environment")["time"]
    res.check("同步现实时间 snaps clock back to live system time",
              t2["source"] == "system" and near_now(t2["epoch_ms"]) and t2["date"] == today_sh(),
              f"now={t2['now']} source={t2['source']}")
    pg.wait_for_timeout(1200)
    txt = sem_text(pg)
    res.check("world page updates to 实时时间 + today's date after sync",
              "实时时间" in txt and today_sh() in txt and "2026-01-02 08:30" not in txt, f"len={len(txt)}")
    shot(pg, "imp_08_world_synced")


def run_models(pg: Page, res: Results, mock: ModelsMock):
    go(pg, "models", wait=5200)
    txt = wait_sem(pg, ["一键设置全部", "••••••••7890", "OpenDesign (E2E)"])
    res.check("models page shows 一键设置全部 + masked provider key",
              "一键设置全部" in txt and "••••••••7890" in txt and "OpenDesign (E2E)" in txt, f"len={len(txt)}")
    shot(pg, "imp_09_models_top")

    # Scroll to the provider catalog and open the editor.
    wheel(pg, 1200, wait=1200)
    shot(pg, "imp_10_models_providers")
    res.check("open provider editor", click_text(pg, "编辑", roles=["button"], wait=1600))
    txt = wait_sem(pg, ["编辑 Provider", "已配置 · ••••••••7890"])
    res.check("provider editor has direct API Key + 扫描模型, no env/safety declaration",
              "Provider ID" in txt and "API Key" in txt and "扫描模型" in txt
              and "已配置 · ••••••••7890" in txt and "清除已保存密钥" in txt and "模型清单" in txt
              and "安全约束" not in txt and "api_key_env" not in txt and "GALAXY_PROVIDER" not in txt,
              f"len={len(txt)}")
    shot(pg, "imp_11_provider_editor")

    fill_at(pg, 804, 521, NEW_KEY, wait=600)
    res.check("typed key is not displayed in the UI tree", NEW_KEY not in sem_text(pg))
    shot(pg, "imp_12_provider_key_typed")

    before = len(mock.auth_seen)
    res.check("click 扫描模型", click_text(pg, "扫描模型", roles=["button"], wait=2200))
    res.check("scan probe authenticated with the freshly typed (override) key",
              len(mock.auth_seen) > before and mock.auth_seen[-1] == "Bearer " + NEW_KEY
              and mock.requests > 0, f"auth_seen={mock.auth_seen[-2:]} " f"requests={mock.requests}")
    txt = sem_text(pg)
    txt = wait_sem(pg, ["deepseek-v4-mini"])
    res.check("scan merges discovered models into the editor", "deepseek-v4-mini" in txt, f"len={len(txt)}")
    shot(pg, "imp_13_provider_scanned")

    # Save is a custom-painted GradientButton (no semantics node): click next to
    # the 取消 button; verified through the Hub API below.
    res.check("save provider dialog closed after 保存修改", click_primary_by_cancel(pg, wait=3000) and "编辑 Provider" not in sem_text(pg))
    providers = api_get("/api/model-providers")["providers"]
    p = [x for x in providers if x["id"] == "opendesign"][0]
    res.check("provider key overwritten: stored, masked tail 9876, plaintext absent",
              p["api_key_source"] == "stored" and p["api_key_configured"] is True
              and p["api_key_masked"].endswith("9876") and NEW_KEY not in json.dumps(p)
              and "api_key" not in p, f"masked={p.get('api_key_masked')} source={p.get('api_key_source')}")
    res.check("scanned models persisted (incl. deepseek-v4-mini)",
              "deepseek-v4-mini" in [m["id"] for m in p["models"]]
              and "deepseek-v4-flash" in [m["id"] for m in p["models"]],
              str([m["id"] for m in p["models"]]))
    pg.wait_for_timeout(1000)
    txt = sem_text(pg)
    res.check("models page shows refreshed masked key and no plaintext",
              "••••••••9876" in txt and NEW_KEY not in txt and "安全约束" not in txt, f"len={len(txt)}")
    shot(pg, "imp_14_provider_saved")

    # Backend: stored key is now used for discovery without any override.
    code, disc = hub_post("/api/model-providers/discover", {"provider_id": "opendesign"})
    res.check("discover with stored key works (auth = new stored key)",
              code == 200 and disc.get("ok") is True and disc.get("source") == "stored"
              and mock.auth_seen[-1] == "Bearer " + NEW_KEY and NEW_KEY not in json.dumps(disc),
              f"code={code} src={disc.get('source')} count={disc.get('count')}")

    # ---- one-click bulk set ----
    wheel(pg, -2200, wait=1100)
    res.check("open 一键设置全部 dialog", click_text(pg, "一键设置全部", roles=["button"], wait=1500))
    txt = wait_sem(pg, ["一键设置全部模型", "思考强度"])
    res.check("bulk dialog explains scope + effort",
              "选择模型" in txt and "思考强度" in txt and "应用范围" in txt
              and "全部：主模型 + 11 个代理" in txt and "仅未指定的代理" in txt, f"len={len(txt)}")
    shot(pg, "imp_15_bulk_dialog")

    click(pg, 725, 424, wait=900)  # model dropdown
    res.check("pick model opendesign::deepseek-v4-flash",
              click_text(pg, "opendesign::deepseek-v4-flash", roles=["menuitem"], wait=900))
    click(pg, 1010, 424, wait=900)  # effort dropdown
    res.check("pick reasoning effort high", click_text(pg, "high", roles=["menuitem"], wait=900))
    txt = sem_text(pg)
    res.check("bulk preview shows 11 targets + key + high",
              "主模型 + 11 个代理" in txt and "opendesign::deepseek-v4-flash" in txt and "high" in txt, f"len={len(txt)}")
    shot(pg, "imp_16_bulk_ready")

    # Apply is a custom-painted button without semantics node; derive from 取消.
    res.check("apply 一键设置全部 (dialog closed)", click_primary_by_cancel(pg, wait=3200) and "一键设置全部模型" not in sem_text(pg))
    ma = api_get("/api/model-assignments")
    a = ma["assignments"]
    names = ma["agents"]
    ok_main = a["main"].get("provider") == "opendesign" and a["main"].get("model") == "deepseek-v4-flash" \
        and a["main"].get("reasoning_effort") == "high" and a["main"].get("mode") == "model"
    ok_agents = all(
        a["agents"][n].get("provider") == "opendesign" and a["agents"][n].get("model") == "deepseek-v4-flash"
        and a["agents"][n].get("reasoning_effort") == "high" for n in names)
    res.check("bulk apply writes main + all 11 agents (model + high effort)",
              ok_main and ok_agents and len(names) == 11,
              f"main={a['main']} agents={ {n: (a['agents'][n].get('model'), a['agents'][n].get('reasoning_effort')) for n in names[:3]} }")
    res.check("all agents marked explicitly assigned", all(ma["explicit_agents"].get(n) is True for n in names),
              str(ma.get("explicit_agents")))
    pg.wait_for_timeout(1400)
    txt = sem_text(pg)
    res.check("models page reflects bulk result (11 / 11, main = opendesign::deepseek-v4-flash)",
              "11 / 11" in txt and "opendesign::deepseek-v4-flash" in txt and "high" in txt, f"len={len(txt)}")
    shot(pg, "imp_17_models_applied")


def run_qq(pg: Page, res: Results):
    go(pg, "qq", wait=6000)
    txt = wait_sem(pg, ["专属 QQ 运行总览", "NeroNet 桥", "OneBot"], timeout=30)
    removed = ["候选窗口", "可能已登录", "仅管理独立桥接程序", "native_facts", "安全待命只发送",
               "本地桥接 · 安装包、待命与受控注入"]
    res.check("QQ page renders dedicated isolated auto-bind overview without candidate windows",
              "专属 QQ" in txt and "专属登录" in txt and "NeroNet 桥" in txt and "OneBot" in txt
              and ("一键接入" in txt or "已自动接入" in txt) and all(x not in txt for x in removed),
              f"len={len(txt)}")
    res.check("redundant legacy candidate-window/inject texts removed from QQ page",
              all(x not in txt for x in removed), f"found={[x for x in removed if x in txt]}")
    shot(pg, "imp_18_qq_top")
    prep_code, prep = gateway_post("/gateway/qq/qq/isolated/prepare", {})
    res.check("isolated dedicated prepare ok on E2E fake source",
              prep_code == 200 and isinstance(prep, dict) and prep.get("ok") is True, f"prep={str(prep)[:120]}")
    pg.wait_for_timeout(2500)
    ist = gateway_get("/gateway/qq/qq/isolated/status")
    res.check("isolated dedicated status prepared and not running personal QQ",
              ist.get("ok") is True and ist.get("isolated", {}).get("prepared") is True
              and ist.get("isolated", {}).get("running") is False, f"ist={str(ist)[:180]}")

    inst = gateway_get("/gateway/qq/qq/installers")
    res.check("gateway /qq/installers returns 2 cached packages (current = 9.9.33)",
              inst.get("ok") is True and len(inst.get("installers", [])) == 2
              and [x["id"] for x in inst["installers"]] == [
                  "QQ_9.9.33_260813_x64_01.exe", "QQ_9.9.38_260901_x64_01.exe"]
              and inst["installers"][0]["current"] is True and inst["installers"][0]["auth_ok"] is True,
              str([(x["id"], x.get("current"), x.get("auth_ok")) for x in inst.get("installers", [])]))
    # UI now focuses on dedicated isolated QQ; cached installer packages are tested via bridge API below.

    # Scroll to the installer list for the screenshot.
    wheel(pg, 650, wait=900)
    shot(pg, "imp_19_qq_installers")

    # Backend safety: selecting a cached package while QQ runs -> pending_install,
    # no installer/Auth call, no QQ touched (isolated bridge home).
    last_before = gateway_get("/gateway/qq/status")["qq"].get("last_install") or {}
    code, pend = gateway_post("/gateway/qq/qq/install", {"installer_id": "QQ_9.9.38_260901_x64_01.exe"})
    res.check("install cached package while QQ runs -> pending_install, nothing executed",
              code == 200 and pend.get("ok") is False and pend.get("pending_install") is True
              and pend.get("code") == "pending_install", f"code={code} body={str(pend)[:160]}")
    last_after = gateway_get("/gateway/qq/status")["qq"].get("last_install") or {}
    res.check("no install state written after pending_install", last_after == last_before,
              f"before={last_before} after={last_after}")

    # Backend still refuses invalid installer ids cleanly.
    code2, bad = gateway_post("/gateway/qq/qq/install", {"installer_id": "../../evil.exe"})
    res.check("invalid installer id rejected (invalid_installer) without touching files",
              code2 == 200 and bad.get("ok") is False and bad.get("code") in ("invalid_installer", "installer_not_found"),
              f"code={code2} body={str(bad)[:120]}")


def main() -> int:
    res = Results()
    mock = ModelsMock()
    try:
        with sync_playwright() as p:
            br = p.chromium.launch(channel="msedge", headless=True, args=["--disable-gpu"])
            ctx = br.new_context(viewport={"width": VW, "height": VH}, device_scale_factor=1)
            pg = ctx.new_page()
            errors: list[str] = []
            pg.on("console", lambda m: errors.append(m.text[:300]) if m.type == "error" else None)
            pg.on("pageerror", lambda e: errors.append("PAGEERROR: " + str(e)[:300]))
            pg.goto(APP, wait_until="load", timeout=60000)
            pg.wait_for_timeout(7600)
            enable_semantics(pg)
            try:
                run_l4_initial_identity(pg, res)
                run_world_time(pg, res)
                run_models(pg, res, mock)
                run_qq(pg, res)
            except Exception as e:  # noqa: BLE001
                res.check("improvement flow completed without exception", False, f"{type(e).__name__}: {e}")
                shot(pg, "imp_99_failure_state")
                print("STACK:", e)
            res.check("no browser console/page errors", len(errors) == 0, "; ".join(errors[:3]))
            br.close()
    finally:
        mock.close()
    return res.summary()


if __name__ == "__main__":
    sys.exit(main())
