"""Static Flutter Web hosting helpers and UI layout storage for the gateway.

Only standard library modules are used.  Static paths are always resolved and
verified to stay inside the configured UI directory before any file is read.
"""

from __future__ import annotations

import html
import json
import re
from pathlib import Path
from typing import Any, Optional

from .config import package_root, write_secure_json

MIME_TYPES = {
    ".html": "text/html; charset=utf-8",
    ".htm": "text/html; charset=utf-8",
    ".js": "application/javascript; charset=utf-8",
    ".mjs": "application/javascript; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".json": "application/json",
    ".wasm": "application/wasm",
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".gif": "image/gif",
    ".webp": "image/webp",
    ".svg": "image/svg+xml",
    ".ico": "image/x-icon",
    ".woff": "font/woff",
    ".woff2": "font/woff2",
    ".ttf": "font/ttf",
    ".otf": "font/otf",
    ".txt": "text/plain; charset=utf-8",
    ".map": "application/json",
}

ROOT_FLUTTER_FILES = frozenset(
    {
        "/main.dart.js",
        "/flutter_bootstrap.js",
        "/flutter.js",
        "/flutter_service_worker.js",
        "/version.json",
        "/manifest.json",
    }
)
ROOT_FLUTTER_PREFIXES = ("/assets/", "/canvaskit/", "/icons/")

LAYOUT_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
MAX_LAYOUT_DATA_BYTES = 256 * 1024
MAX_PROXY_RESPONSE_BYTES = 64 * 1024 * 1024

LOOPBACK_HOSTNAMES = frozenset({"127.0.0.1", "localhost", "::1"})


def ui_enabled(cfg: dict) -> bool:
    ui_cfg = cfg.get("ui") if isinstance(cfg, dict) else None
    if isinstance(ui_cfg, dict) and ui_cfg.get("enabled", True) is False:
        return False
    return True


def _has_index(directory: Path) -> bool:
    try:
        return (directory / "index.html").is_file()
    except OSError:
        return False


def resolve_ui_dir(store: Any) -> Path:
    """Resolve the UI directory according to ``ui.dir`` or auto-discovery.

    Order when ``ui.dir`` is empty:
      1. ``<store.home>/ui`` (only when it contains ``index.html``);
      2. ``<package_root>/ui`` (next to the ``galaxy_standalone`` package);
      3. ``<repo>/galaxy_ui/build/web``.
    Falls back to ``<store.home>/ui`` when no built UI exists yet.

    A relative ``ui.dir`` is resolved against ``store.home`` first (when that
    directory exists), then against the process working directory.
    """
    cfg = getattr(store, "data", {}) or {}
    ui_cfg = cfg.get("ui") if isinstance(cfg.get("ui"), dict) else {}
    raw_dir = ui_cfg.get("dir", "")
    raw_text = str(raw_dir).strip() if isinstance(raw_dir, str) else ""
    home = Path(store.home).resolve()

    if raw_text:
        candidate = Path(raw_text).expanduser()
        if candidate.is_absolute():
            return candidate.resolve()
        home_candidate = (home / candidate).resolve()
        if home_candidate.exists():
            return home_candidate
        cwd_candidate = (Path.cwd() / candidate).resolve()
        if cwd_candidate.exists():
            return cwd_candidate
        return home_candidate

    home_ui = (home / "ui").resolve()
    if _has_index(home_ui):
        return home_ui
    pkg_ui = (package_root() / "ui").resolve()
    if _has_index(pkg_ui):
        return pkg_ui
    repo_ui = (package_root() / "galaxy_ui" / "build" / "web").resolve()
    if _has_index(repo_ui):
        return repo_ui
    return home_ui


def mime_for(path: Path) -> str:
    name = path.name.lower()
    if name in ("assetmanifest.json", "fontmanifest.json"):
        return "application/json"
    suffix = path.suffix.lower()
    return MIME_TYPES.get(suffix, "application/octet-stream")


def cache_control_for(path: Path) -> str:
    if path.suffix.lower() == ".html":
        return "no-cache"
    if path.suffix.lower() in (".js", ".mjs", ".css", ".wasm", ".json"):
        return "public, max-age=3600"
    return "public, max-age=3600"


def safe_relative_path(ui_dir: Path, rel_path: str) -> Optional[Path]:
    """Return resolved file path inside ``ui_dir`` or ``None`` when unsafe."""
    rel = str(rel_path or "").replace("\\", "/").lstrip("/")
    if "\x00" in rel:
        return None
    segments = [seg for seg in rel.split("/") if seg not in ("", ".")]
    if any(seg == ".." for seg in segments):
        return None
    root = ui_dir.resolve()
    candidate = (root / Path(*segments)).resolve() if segments else root
    try:
        inside = candidate.is_relative_to(root)
    except AttributeError:  # pragma: no cover - Python < 3.9 fallback
        try:
            candidate.relative_to(root)
            inside = True
        except ValueError:
            inside = False
    if not inside:
        return None
    return candidate


def is_flutter_root_asset(path: str) -> bool:
    return path in ROOT_FLUTTER_FILES or any(path.startswith(p) for p in ROOT_FLUTTER_PREFIXES)


def missing_ui_html(home: Path, ui_dir: Path) -> bytes:
    home_s = html.escape(str(home))
    dir_s = html.escape(str(ui_dir))
    doc = f"""<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Galaxy 用户管理界面 · 尚未部署</title>
<style>
  :root {{ color-scheme: dark; }}
  * {{ box-sizing: border-box; }}
  body {{
    margin: 0; min-height: 100vh; display: flex; align-items: center; justify-content: center;
    background: radial-gradient(circle at 20% 20%, #243b6b 0%, #121726 45%, #0b0e17 100%);
    color: #e8edf7; font-family: "Segoe UI", "Microsoft YaHei", system-ui, sans-serif; padding: 24px;
  }}
  .card {{
    max-width: 760px; width: 100%; padding: 32px 36px; border-radius: 20px;
    background: rgba(24, 31, 48, 0.88); border: 1px solid rgba(120, 160, 255, 0.25);
    box-shadow: 0 24px 60px rgba(0, 0, 0, 0.35);
  }}
  h1 {{ margin: 0 0 10px; font-size: 26px; letter-spacing: .5px; }}
  p {{ color: #b9c5dc; line-height: 1.7; margin: 10px 0; }}
  .badge {{
    display: inline-block; padding: 4px 10px; border-radius: 999px; font-size: 12px;
    background: rgba(99, 156, 255, 0.16); color: #8fb8ff; margin-bottom: 14px;
  }}
  pre {{
    background: #0d1220; border: 1px solid #2b3856; border-radius: 12px; padding: 16px;
    overflow-x: auto; color: #a8d3ff; font-size: 14px; margin: 16px 0;
  }}
  code {{ font-family: Consolas, "Cascadia Mono", monospace; }}
  .meta {{ font-size: 13px; color: #8e9bb5; word-break: break-all; }}
</style>
</head>
<body>
  <main class="card">
    <div class="badge">Galaxy Standalone Gateway</div>
    <h1>Galaxy 用户管理界面尚未部署</h1>
    <p>后端网关运行正常，但还没有找到 Flutter Web 构建产物（<code>index.html</code>）。完成构建后即可通过本地址 <code>/ui/</code> 访问。</p>
    <pre><code>cd galaxy_ui
flutter build web --release --base-href /ui/ --no-web-resources-cdn</code></pre>
    <p>构建完成后，可将 <code>galaxy_ui/build/web</code> 复制到 <code>&lt;home&gt;/ui</code>，或在配置文件的 <code>ui.dir</code> 中指定构建目录（空字符串为自动发现）。</p>
    <p class="meta">配置位置：{home_s} / config.json（ui.dir）<br>当前解析目录：{dir_s}</p>
  </main>
</body>
</html>
"""
    return doc.encode("utf-8")


def load_layouts(home: Path) -> dict:
    path = Path(home) / "ui_layouts.json"
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    if not isinstance(raw, dict):
        return {}
    if isinstance(raw.get("layouts"), dict):
        return raw["layouts"]
    return raw


def save_layouts(home: Path, layouts: dict) -> None:
    Path(home).mkdir(parents=True, exist_ok=True)
    write_secure_json(Path(home) / "ui_layouts.json", layouts)


def layout_data_size(data: Any) -> int:
    encoded = json.dumps(data, ensure_ascii=False).encode("utf-8")
    return len(encoded)


__all__ = [
    "MAX_LAYOUT_DATA_BYTES",
    "MAX_PROXY_RESPONSE_BYTES",
    "LAYOUT_ID_RE",
    "LOOPBACK_HOSTNAMES",
    "cache_control_for",
    "is_flutter_root_asset",
    "layout_data_size",
    "load_layouts",
    "mime_for",
    "missing_ui_html",
    "resolve_ui_dir",
    "safe_relative_path",
    "save_layouts",
    "ui_enabled",
]
