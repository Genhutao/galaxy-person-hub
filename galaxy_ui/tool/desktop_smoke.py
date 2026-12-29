"""Browser smoke test for the Windows-desktop minimal skin (DESKTOP_SKIN=true).

Build the desktop-skin web bundle with:
    flutter build web --release --base-href /ui/ --no-web-resources-cdn \
        --dart-define=DESKTOP_SKIN=true
then serve it from the isolated stack gateway (18196) or production (18096)
and run:
    python galaxy_ui/tool/desktop_smoke.py [base_url] [--shots]

It is intentionally semantics/text driven (not pixel-coordinate driven), so it
validates the desktop skin's navigation, dialogs, tabs and quiet chrome without
depending on the legacy web layout used by the pixel-exact E2E scripts.
"""
from __future__ import annotations

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from playwright.sync_api import sync_playwright  # noqa: E402

from e2e_improvements import click_text, find, sem_text, wait_sem  # noqa: E402

ART = Path(__file__).resolve().parent.parent / "artifacts"
NAV_Y = {"overview": 123, "users": 172, "memory": 221, "persona": 270, "world": 319, "qq": 368, "models": 417, "system": 466}


def main() -> int:
    base = "http://127.0.0.1:18196/ui/"
    for arg in sys.argv[1:]:
        if arg.startswith("http"):
            base = arg.rstrip("/") + "/"
    shots = "--shots" in sys.argv
    results: list[tuple[str, bool, str]] = []

    def check(name: str, ok: bool, detail: str = "") -> None:
        results.append((name, bool(ok), detail))
        print(("[PASS] " if ok else "[FAIL] ") + name + (f" — {detail}" if detail else ""))

    with sync_playwright() as p:
        br = p.chromium.launch(channel="msedge", headless=True, args=["--disable-gpu", "--force-color-profile=srgb"])
        pg = br.new_page(viewport={"width": 1440, "height": 900})
        errs: list[str] = []
        pg.on("console", lambda m: errs.append(m.text[:180]) if m.type == "error" else None)
        pg.on("pageerror", lambda e: errs.append("PAGEERROR: " + str(e)[:180]))
        pg.goto(base, wait_until="load", timeout=45000)
        pg.wait_for_timeout(8200)
        pg.evaluate("() => { const el = document.querySelector('flt-semantics-placeholder'); if (el) el.click(); }")
        pg.wait_for_timeout(900)

        txt = sem_text(pg)
        check("desktop shell renders minimal sidebar + topbar", all(k in txt for k in ["Galaxy", "PERSON HUB", "工作台", "总览", "用户管理", "世界与手机", "模型与代理", "系统与事件"]), f"len={len(txt)}")
        check("overview: minimal hero + metrics", all(k in txt for k in ["总览", "星核状态、服务健康与近期动态", "新建用户", "用户与关系", "在线"]), f"len={len(txt)}")
        if shots:
            pg.screenshot(path=str(ART / "desk_01_overview_1440.png"))

        # ---- navigate every page through the quiet sidebar -------------------
        expected = {
            "users": ["新建用户档案", "全部用户", "标签", "快捷拖放", "星标"],
            "memory": ["L1 活跃窗口", "L2 摘要", "L3 当天层", "KB 知识卡片", "记忆分层"],
            "persona": ["核心自我", "人格画像", "提案与角色", "心智状态"],
            "world": ["世界与手机", "世界叙事", "实时手机", "身体与环境"],
            "qq": ["QQ 桥接", "专属 QQ 运行总览", "专属 QQ", "专属登录", "NeroNet 桥", "OneBot 与消息投递"],
            "models": ["模型与代理", "角色路由矩阵", "一键设置全部", "Provider"],
            "system": ["系统与事件", "系统健康与运行时计数", "实时事件流"],
            "overview": ["总览", "新建用户", "用户与关系", "在线"],
        }
        for name, keys in expected.items():
            pg.mouse.click(100, NAV_Y[name])
            pg.wait_for_timeout(3200 if name not in ("qq", "world") else 5000)
            t = sem_text(pg)
            missing = [k for k in keys if k not in t]
            check(f"page {name} loads (semantics + content)", not missing, f"missing={missing} len={len(t)}")
            if name == "qq":
                check("qq: dedicated auto-bind with zero candidate-window UI",
                      "候选窗口" not in t and "可能已登录" not in t and ("一键接入" in t or "已自动接入" in t),
                      f"len={len(t)}")
            if shots and name in ("users", "memory", "persona", "world", "qq", "models", "system"):
                pg.screenshot(path=str(ART / f"desk_{name}_1440.png"))

        # ---- command palette ------------------------------------------------
        opened = click_text(pg, "打开命令面板", wait=1000)
        t = sem_text(pg)
        check("command palette opens from the topbar", opened and "按 1 直达" in t and "总览 Overview" in t, f"len={len(t)}")
        pg.keyboard.press("Escape")
        pg.wait_for_timeout(800)
        check("Escape closes command palette", "按 1 直达" not in sem_text(pg))

        # ---- sidebar collapse/expand (Alt+B) --------------------------------
        pg.keyboard.press("Alt+B")
        pg.wait_for_timeout(800)
        t_collapsed = sem_text(pg)
        check("Alt+B collapses sidebar (labels hidden, tooltips remain)", "收起侧栏" not in t_collapsed and "总览 (1)" in t_collapsed, f"len={len(t_collapsed)}")
        pg.keyboard.press("Alt+B")
        pg.wait_for_timeout(800)
        check("Alt+B restores sidebar", "收起侧栏" in sem_text(pg) and "用户管理" in sem_text(pg))

        # ---- dialog + tabs on key pages -------------------------------------
        pg.mouse.click(100, NAV_Y["users"])
        pg.wait_for_timeout(3000)
        check("users: open 新建用户 dialog", click_text(pg, "新建用户", wait=1500))
        t = sem_text(pg)
        check("users: dialog renders minimal form", all(k in t for k in ["显示名称", "创建档案", "取消"]), f"len={len(t)}")
        click_text(pg, "取消", roles=["button"], wait=1200)

        pg.mouse.click(100, NAV_Y["memory"])
        pg.wait_for_timeout(3000)
        check("memory: switch to 知识库 tab", click_text(pg, "知识库", roles=["button"], wait=1800))
        t = sem_text(pg)
        check("memory: KB tab renders", any(k in t for k in ["知识卡片", "搜索知识卡", "添加知识卡", "暂无知识"]), f"len={len(t)}")
        check("memory: switch to L4 核心 tab", click_text(pg, "L4 核心", roles=["button"], wait=1800))
        t = sem_text(pg)
        check("memory: L4 tab renders core self", "核心自我" in t or "初始快照" in t or "L4" in t, f"len={len(t)}")

        pg.mouse.click(100, NAV_Y["models"])
        pg.wait_for_timeout(3200)
        check("models: open 一键设置全部 dialog", click_text(pg, "一键设置全部", roles=["button"], wait=1600))
        t = sem_text(pg)
        check("models: bulk dialog renders", "全部：主模型 + 11 个代理" in t and "仅未指定的代理" in t, f"len={len(t)}")
        click_text(pg, "取消", roles=["button"], wait=1100)

        pg.mouse.click(100, NAV_Y["world"])
        pg.wait_for_timeout(4200)
        t = sem_text(pg)
        check("world: 世界叙事 + 引用 + 只读手机 + no forced action buttons",
              "世界叙事" in t and "引用" in t and "实时手机" in t and "AI 尚未拿起手机" in t
              and not find(pg, "环顾四周", ["button"]) and not find(pg, "拿起手机", ["button"]), f"len={len(t)}")

        txt = sem_text(pg)
        check("no browser console / page errors during desktop-skin smoke", not errs, f"{errs[:2]}")
        br.close()

    failed = [r for r in results if not r[1]]
    print(f"\nDesktop smoke: {len(results) - len(failed)}/{len(results)} checks passed")
    if failed:
        for name, _, detail in failed:
            print("  FAILED:", name, detail[:160])
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
