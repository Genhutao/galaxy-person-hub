"""Sync the Galaxy Flutter UI + backend changes to Genhutao/galaxy-person-hub.

Uses the GitHub Git Data API (blobs -> tree with base_tree -> commit -> ref PATCH)
so only changed/new files are uploaded and remote files absent locally are kept.
The token is read from `git credential fill` in memory and never printed.

Usage:
    python galaxy_ui/tool/sync_github.py --dry-run
    python galaxy_ui/tool/sync_github.py --message "feat(ui): ..."
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
REPO = "Genhutao/galaxy-person-hub"
BRANCH = "main"
API = "https://api.github.com"

# Local-only build/artifact pieces that must never be pushed.
EXCLUDE_SEGMENTS = {
    "build", ".dart_tool", "artifacts", "__pycache__", ".pytest_cache", ".idea", ".vscode",
    "ephemeral", "node_modules", ".gradle", ".dart_tool", "tmp", ".git",
}
EXCLUDE_SUFFIXES = (".pyc", ".pyo", ".log", ".tmp", ".part", ".bak", ".iml")
EXCLUDE_NAMES = {".DS_Store", ".flutter-plugins", ".flutter-plugins-dependencies"}

# Extra new local files allowed under existing tracked directories.
NEW_ALLOW = {
    "tests/test_user_directory.py",
    "tests/test_standalone_ui.py",
    "tests/test_ui_improvements_backend.py",
    "galaxy_plugin/src/user_directory.cpp",
    "galaxy_standalone/ui_host.py",
    "docs/maintenance-layer-mindmap.html",
    "docs/maintenance-layer-mindmap.png",
    "docs/maintenance-layer-mindmap.jpg",
    "docs/ideal-single-loop-mindmap.html",
    "docs/ideal-single-loop-mindmap.png",
    "docs/ideal-single-loop-mindmap.jpg",
    "galaxy_ui/tool/desktop_smoke.py",
    "tests/test_qq_isolated.py",
}
# Directories whose new local files are auto-included (still filtered by EXCLUDE_*).
NEW_DIRS = ("galaxy_ui/", "galaxy_standalone/", "galaxy_qq_bridge/", "galaxy_plugin/src/", "galaxy_plugin/scripts/", "galaxy_plugin/phone_runtime/", "dist/")


def token() -> str:
    out = subprocess.run(["git", "credential", "fill"], input="protocol=https\nhost=github.com\n\n", capture_output=True, text=True, cwd=str(ROOT)).stdout
    creds = dict(line.split("=", 1) for line in out.splitlines() if "=" in line)
    tok = creds.get("password") or creds.get("username")
    if not tok:
        raise SystemExit("no github credential available")
    return tok


def api(method: str, path: str, tok: str, body: dict | None = None, timeout: float = 300.0):
    data = json.dumps(body).encode("utf-8") if body is not None else None
    last = None
    for attempt in range(5):
        req = urllib.request.Request(API + path, data=data, method=method, headers={
            "Authorization": f"Bearer {tok}",
            "Accept": "application/vnd.github+json",
            "User-Agent": "galaxy-ui-sync",
            "Content-Type": "application/json",
        })
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                raw = r.read()
                return json.loads(raw) if raw else {}
        except urllib.error.HTTPError as e:
            detail = e.read().decode("utf-8", "replace")[:300]
            last = f"HTTP {e.code}: {detail}"
            # 401 can be a transient token/rotation blip on long uploads:
            # refresh the in-memory credential from git/gh and retry a few times.
            if e.code == 401 and attempt < 4:
                time.sleep(5 + attempt * 7)
                try:
                    tok = token()
                except SystemExit:
                    pass
                continue
            if e.code in (401, 403, 404):
                break
            time.sleep(2 + attempt * 3)
        except Exception as e:  # noqa: BLE001
            last = f"{type(e).__name__}: {e}"
            time.sleep(2 + attempt * 3)
    raise SystemExit(f"GitHub API failed {method} {path}: {last}")


def git_blob_sha(data: bytes) -> str:
    return hashlib.sha1(b"blob " + str(len(data)).encode() + b"\0" + data).hexdigest()


def excluded(rel: str) -> bool:
    parts = rel.split("/")
    if any(p in EXCLUDE_SEGMENTS for p in parts):
        return True
    name = parts[-1]
    if name in EXCLUDE_NAMES or name.endswith(EXCLUDE_SUFFIXES):
        return True
    if rel.startswith("galaxy_ui/windows/flutter/generated_") or rel.startswith("galaxy_ui/test/fixtures/"):
        return False
    if rel.startswith("galaxy_ui/windows/flutter/ephemeral"):
        return True
    return False


UI_README_APPEND = """

## Flutter 用户管理界面（`galaxy_ui`）

> 深空极光风格的用户管理与星核控制台：Dart + Flutter 3.50.4，Web + Windows 双端，全部对接真实后端。

- 源码 / 文档 / 截图：[`galaxy_ui/README.md`](galaxy_ui/README.md) · 效果截图：[`galaxy_ui/docs/screenshots/`](galaxy_ui/docs/screenshots/)
- 8 个视图：**用户管理**（星图/卡片/列表三视图、节点与卡片拖拽分组/标签、滚轮/滑杆缩放、适应屏幕、双击放大、新建/编辑档案、亲密度/信任度、批量操作+撤销、发消息入 Outbox、会话角色分配、布局持久化）、总览（可拖拽重排卡片）、记忆与知识（**L4 核心自我 1000 字 + 「写入初始身份」引导弹窗**、长文折叠展开）、人格与心智、世界与手机（**实时世界时钟 + 「同步现实时间」；无强制 AI 动作按钮，实时手机只读观察；**世界叙事**=world_narrator 描绘的模拟环境 + 程序状态 + 工具/程序引用（手机/网页/B站/QQ；gate=phone），未拿手机引用整段消失；手机感知门控与 take→look→reply→put 严格连续校验**）、QQ 桥接（**精简安全文案、安装包列表与逐包安装** + 安全待命/三步确认受控注入）、模型与代理（**一键设置全部模型 + 思考强度**；Provider **直接填写/覆盖 API Key，可写不可读、脱敏显示，支持扫描模型**）、系统与事件。
- 新增后端：`/api/users`（用户目录聚合 + 建档/更新/批量/发消息）、`/api/ui/layouts`（布局持久化）、`/ui/*` 静态托管与 `/gateway/{hub,phone,qq}/*` 同源回环反代；`/api/maintenance/core/initial-identity`（初始身份批量写入）、`/api/model-providers/discover`（模型扫描）、Provider 字面量 Key 独立存储与脱敏、实时世界时钟迁移、`/qq/installers` 与缓存包安装。
- 启动后访问：`http://127.0.0.1:18096/ui/`；桌面端：`dist/galaxy-ui-windows-x64-1.0.0.zip`（默认连接 18096）；`dist/galaxy-standalone-1.0.0.zip` 已内置 `ui/`。
- **Windows 桌面端 · 极简皮肤（2026-12-29）**：`--dart-define=DESKTOP_SKIN=true` 构建桌面专属皮肤——暖石墨 + 单一玉色、去星空/网格/花纹的柔光漂移背景、平卡细边柔影、极简侧栏/顶栏/页头、总览/用户星图/世界/模型/QQ/记忆/心智等全面降噪；柔和动效（页面淡入位移、导航错峰/指示条、卡片轻抬、按钮按压、呼吸点、数字缓动、叙事淡入等）；Win11 深色标题栏 + 最小窗口 + 新极简图标 + 启动器。Web 保持原深空主题。桌面端 zip：`dist/galaxy-ui-windows-x64-1.0.0.zip`；截图 `galaxy_ui/docs/screenshots/20..27_desktop_*.jpg`。
- 验收（2026-12-29 最终）：Flutter widget/交互测试 **56 项**、`dart analyze` 0 error/0 warning、桌面皮肤浏览器冒烟 **24/24**（`desktop_smoke.py`）+ 真机启动验证、Playwright 真实浏览器 E2E（原深空 Web）**22/22 + 67/67**、Galaxy pytest 全量 **349 passed, 1 skipped**、C++ `--selftest` ALL PASSED、DSH mock 51 项。详见 `STANDALONE_ACCEPTANCE.md` §8–§12 与 `galaxy_ui/README.md`。
"""


def remote_readme_with_ui(tok: str, remote: dict) -> bytes:
    r = remote.get("README.md")
    txt = ""
    if r:
        import base64 as _b64
        blob = api("GET", f"/repos/{REPO}/git/blobs/{r['sha']}", tok)
        txt = _b64.b64decode(blob["content"]).decode("utf-8")
    if "## Flutter 用户管理界面" not in txt:
        txt = txt.rstrip() + UI_README_APPEND
    return txt.encode("utf-8")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--message", default="feat(ui): Flutter Galaxy user management console + user directory API + gateway UI hosting")
    args = ap.parse_args()

    tok = token()
    ref = api("GET", f"/repos/{REPO}/git/ref/heads/{BRANCH}", tok)
    parent_sha = ref["object"]["sha"]
    commit = api("GET", f"/repos/{REPO}/git/commits/{parent_sha}", tok)
    base_tree = commit["tree"]["sha"]
    tree = api("GET", f"/repos/{REPO}/git/trees/{base_tree}?recursive=1", tok)
    if tree.get("truncated"):
        raise SystemExit("remote tree truncated")
    remote = {x["path"]: x for x in tree["tree"] if x["type"] == "blob"}

    candidates: dict[str, Path] = {}
    # Root README/.gitignore are galaxy-specific on the remote; never overwrite
    # them with the local Natlife-repo versions (README is appended via OVERRIDE).
    PROTECTED = {"README.md", ".gitignore"}
    # 1) existing remote paths that also exist locally
    for rel in remote:
        if rel in PROTECTED:
            continue
        p = ROOT / rel
        if p.is_file() and not excluded(rel):
            candidates[rel] = p
    # 2) new local files in allowed locations
    for rel in list(NEW_ALLOW):
        p = ROOT / rel
        if p.is_file() and rel not in candidates:
            candidates[rel] = p
    for d in NEW_DIRS:
        base = ROOT / d.rstrip("/")
        if not base.exists():
            continue
        for p in base.rglob("*"):
            if not p.is_file():
                continue
            rel = p.relative_to(ROOT).as_posix()
            if rel in candidates or excluded(rel):
                continue
            if rel.startswith("galaxy_ui/windows/flutter/generated_"):
                continue
            candidates[rel] = p

    # 3) compute changed/new; README.md gets a UI section appended on top of remote text.
    overrides: dict[str, bytes] = {}
    overrides["README.md"] = remote_readme_with_ui(tok, remote)
    all_items: dict[str, Path | None] = {**candidates, **{k: None for k in overrides}}
    uploads: list[tuple[str, Path, bytes]] = []
    changed, added = [], []
    for rel in sorted(all_items):
        data = overrides[rel] if rel in overrides else all_items[rel].read_bytes()
        sha = git_blob_sha(data)
        r = remote.get(rel)
        if r is None:
            added.append(rel)
            uploads.append((rel, all_items[rel], data))
        elif r.get("sha") != sha:
            changed.append(rel)
            uploads.append((rel, all_items[rel], data))

    missing = sorted(set(remote) - set(candidates))
    print(f"remote files={len(remote)} candidates={len(all_items)} changed={len(changed)} added={len(added)} unchanged={len(all_items) - len(uploads)}")
    print("CHANGED:")
    for x in changed:
        print("  M", x)
    print("ADDED:")
    for x in added:
        print("  A", x)
    print("REMOTE-ONLY (kept, not present locally):", missing[:10], "..." if len(missing) > 10 else "")
    total = sum(len(d) for _, _, d in uploads)
    print(f"upload bytes: {total/1048576:.2f} MB across {len(uploads)} files")
    if args.dry_run:
        return 0
    if not uploads:
        print("nothing to push")
        return 0

    # 4) upload blobs
    entries = []
    for i, (rel, p, data) in enumerate(uploads, 1):
        res = api("POST", f"/repos/{REPO}/git/blobs", tok, {"content": base64.b64encode(data).decode("ascii"), "encoding": "base64"})
        mode = remote.get(rel, {}).get("mode", "100644")
        entries.append({"path": rel, "mode": mode, "type": "blob", "sha": res["sha"]})
        print(f"  blob {i}/{len(uploads)} {rel} ({len(data)/1024:.0f} KB)")

    # 5) tree + commit + ref
    new_tree = api("POST", f"/repos/{REPO}/git/trees", tok, {"base_tree": base_tree, "tree": entries})
    new_commit = api("POST", f"/repos/{REPO}/git/commits", tok, {"message": args.message, "tree": new_tree["sha"], "parents": [parent_sha]})
    api("PATCH", f"/repos/{REPO}/git/refs/heads/{BRANCH}", tok, {"sha": new_commit["sha"], "force": False})
    print("PUSHED", new_commit["sha"], f"https://github.com/{REPO}/commit/{new_commit['sha']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
