#!/usr/bin/env python3
"""Build dist/galaxy-qq-bridge-<version>.zip (source-only isolated QQ Bridge).

Never downloads anything and never bundles NeroNet/QQ binaries, tokens or data.
Zip layout::

    galaxy-qq-bridge-1.0.0/
      run.cmd
      README.md
      config.example.json
      galaxy_qq_bridge/*.py
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "galaxy_qq_bridge"
DIST = ROOT / "dist"

REQUIRED_ROOT_FILES = ("run.cmd", "README.md", "config.example.json")
FORBIDDEN_SUFFIXES = {".exe", ".dll", ".zip", ".msi", ".pyd", ".so", ".dylib", ".node", ".bin",
                      ".db", ".sqlite", ".jsonl", ".pyc", ".pyo", ".part", ".minisig", ".sys", ".cab"}
FORBIDDEN_NAMES = {"token", "local-token", "galaxy-onebot-token", "onebot-post-token", "state.json",
                   "runtime.json", "qq_download.json", "qq_install.json", "neronet_update.json"}
SAFE_PY_RE = re.compile(r"^[A-Za-z0-9_]+\.py$")
IMPORT_RE = re.compile(r"^\s*(?:from\s+galaxy_plugin\b|import\s+galaxy_plugin\b)", re.MULTILINE)


def read_version() -> str:
    text = (PKG / "__init__.py").read_text(encoding="utf-8")
    m = re.search(r'__version__\s*=\s*"([0-9]+\.[0-9]+\.[0-9]+)"', text)
    if not m:
        raise RuntimeError("无法从 galaxy_qq_bridge/__init__.py 读取 __version__")
    return m.group(1)


def collect_entries(version: str):
    """Return [(arcname, source_path, transform)] in deterministic order."""
    prefix = f"galaxy-qq-bridge-{version}"
    entries = []
    for name in REQUIRED_ROOT_FILES:
        src = PKG / name
        if not src.is_file():
            raise RuntimeError(f"缺少打包必需文件：{src}")
        entries.append((f"{prefix}/{name}", src, name == "run.cmd"))
    py_files = sorted(p for p in PKG.glob("*.py") if p.is_file())
    if not py_files:
        raise RuntimeError("galaxy_qq_bridge 下没有 Python 源文件")
    for p in py_files:
        if not SAFE_PY_RE.match(p.name):
            raise RuntimeError(f"包内存在非法文件名：{p.name}")
        entries.append((f"{prefix}/galaxy_qq_bridge/{p.name}", p, False))
    return entries


def _validate_text_sources(entries) -> None:
    for arc, src, _is_cmd in entries:
        if not arc.endswith(".py"):
            continue
        text = src.read_text(encoding="utf-8")
        if IMPORT_RE.search(text):
            raise RuntimeError(f"{src.name} 不得 import galaxy_plugin（独立隔离包）")
        if "taskkill" in text.lower():
            raise RuntimeError(f"{src.name} 含 taskkill，违反不杀 QQ/外部进程安全边界")


def build_zip(tmp_path: Path, entries) -> None:
    with zipfile.ZipFile(tmp_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for arc, src, is_cmd in entries:
            data = src.read_bytes()
            if is_cmd:
                data = data.replace(b"\r\n", b"\n").replace(b"\n", b"\r\n")
            zi = zipfile.ZipInfo(arc, date_time=(2026, 12, 27, 0, 0, 0))
            zi.compress_type = zipfile.ZIP_DEFLATED
            zi.external_attr = 0o644 << 16
            zf.writestr(zi, data)


def validate_zip(zip_path: Path, version: str, source_entries) -> dict:
    prefix = f"galaxy-qq-bridge-{version}"
    expected_py = {arc for arc, _src, _c in source_entries if arc.endswith(".py")}
    allowed_root = {f"{prefix}/{n}" for n in REQUIRED_ROOT_FILES}
    required = allowed_root | {f"{prefix}/galaxy_qq_bridge/__init__.py", f"{prefix}/galaxy_qq_bridge/__main__.py"}
    with zipfile.ZipFile(zip_path) as zf:
        bad = zf.testzip()
        if bad:
            raise RuntimeError(f"zip 损坏：{bad}")
        infos = zf.infolist()
        names = [i.filename for i in infos]
        if len(names) != len(set(names)):
            raise RuntimeError("zip 存在重复条目")
        if not required.issubset(set(names)):
            raise RuntimeError(f"zip 缺少必需条目：{sorted(required - set(names))}")
        total = 0
        for info in infos:
            name = info.filename
            total += int(info.file_size)
            if name.endswith("/"):
                raise RuntimeError(f"zip 不应包含目录条目：{name}")
            if ".." in name or name.startswith("/") or "\\" in name:
                raise RuntimeError(f"zip 条目路径非法：{name}")
            allowed = name in allowed_root or name in expected_py
            if not allowed:
                raise RuntimeError(f"zip 含未授权条目：{name}")
            base = name.rsplit("/", 1)[-1]
            suffix = Path(base).suffix.lower()
            if suffix in FORBIDDEN_SUFFIXES or base.lower() in FORBIDDEN_NAMES:
                raise RuntimeError(f"zip 含禁止的二进制/token/数据文件：{name}")
            if "__pycache__" in name or base.startswith("."):
                raise RuntimeError(f"zip 含缓存/隐藏文件：{name}")
            if "/" in name and name.count("/") == 2 and not name.endswith(".py"):
                raise RuntimeError(f"包内非源码文件：{name}")
        if total > 4 * 1024 * 1024:
            raise RuntimeError(f"zip 解压体积异常：{total} bytes")
        # Verify source content matches (no binaries slipped in).
        for info in infos:
            data = zf.read(info.filename)
            if info.filename.endswith(".py"):
                text = data.decode("utf-8")
                if IMPORT_RE.search(text):
                    raise RuntimeError(f"{info.filename} import galaxy_plugin")
                if "taskkill" in text.lower():
                    raise RuntimeError(f"{info.filename} 含 taskkill")
            if info.filename.endswith("run.cmd") and b"serve" not in data.lower():
                raise RuntimeError("run.cmd 必须启动 serve")
    return {"files": names, "entries": len(names), "uncompressed_bytes": total}


def main() -> int:
    try:
        version = read_version()
        entries = collect_entries(version)
        _validate_text_sources(entries)
        DIST.mkdir(parents=True, exist_ok=True)
        final_zip = DIST / f"galaxy-qq-bridge-{version}.zip"
        tmp_zip = DIST / f".galaxy-qq-bridge-{version}.{os.getpid()}.tmp.zip"
        build_zip(tmp_zip, entries)
        info = validate_zip(tmp_zip, version, entries)
        os.replace(tmp_zip, final_zip)
        info = validate_zip(final_zip, version, entries)
        raw = final_zip.read_bytes()
        summary = {
            "ok": True,
            "path": str(final_zip),
            "version": version,
            "bytes": len(raw),
            "sha256": hashlib.sha256(raw).hexdigest(),
            "entries": info["entries"],
            "files": info["files"],
            "note": "仅源码 + README + run.cmd + config 示例；不含 NeroNet/QQ 二进制、token 或用户数据。",
        }
        print(json.dumps(summary, ensure_ascii=False, indent=2))
        return 0
    except Exception as e:
        try:
            if "tmp_zip" in locals() and Path(tmp_zip).exists():
                Path(tmp_zip).unlink()
        except Exception:
            pass
        print(json.dumps({"ok": False, "code": "package_failed", "error": f"{type(e).__name__}: {e}"}, ensure_ascii=False, indent=2))
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
