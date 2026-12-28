#!/usr/bin/env python3
"""Build ``dist/galaxy-standalone-1.0.0.zip`` for the independent backend.

Contents (in a flat zip root):
  galaxy_standalone/            Python package (stdlib only)
  galaxy_plugin/phone_runtime/  Phone Runtime package (if present in the repo)
  galaxy_qq_bridge/             Isolated QQ/NeroNet bridge package (if present)
  bin/galaxy_person.exe         C++ Hub binary (if built; never NeroNet/QQ)
  run.cmd                       Windows launcher (``python -m galaxy_standalone run``)
  README.md                     package README
  config.example.json           default config (no real keys)
  ui/                           optional prebuilt Flutter Web bundle (only with --ui-dir)

Never included: config.json / literal keys, data/, logs/, run/, __pycache__,
*.pyc, NeroNet, QQ installer, yt-dlp, git metadata, tests.  Does not download
anything and does not modify git.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import zipfile
from pathlib import Path
from typing import Optional

ROOT = Path(__file__).resolve().parents[2]
DIST = ROOT / "dist"
PKG = ROOT / "galaxy_standalone"
PHONE = ROOT / "galaxy_plugin" / "phone_runtime"
QQ = ROOT / "galaxy_qq_bridge"
HUB_EXE = ROOT / "galaxy_plugin" / "build" / "galaxy_person.exe"

RUN_CMD = """@echo off
setlocal
cd /d "%~dp0"
if not "%GALAXY_STANDALONE_HOME%"=="" (
  set "HOME_ARG=--home "%GALAXY_STANDALONE_HOME%""
) else (
  set "HOME_ARG="
)
where python >nul 2>nul
if errorlevel 1 (
  py -3 -m galaxy_standalone %HOME_ARG% run %*
) else (
  python -m galaxy_standalone %HOME_ARG% run %*
)
endlocal
"""


def read_version() -> str:
    text = (PKG / "__init__.py").read_text(encoding="utf-8")
    m = re.search(r'__version__\s*=\s*["\']([^"\']+)["\']', text)
    return m.group(1) if m else "1.0.0"


def iter_py_files(base: Path, arc_prefix: str) -> list:
    out = []
    if not base.is_dir():
        return out
    for path in sorted(base.rglob("*.py")):
        if "__pycache__" in path.parts or path.name.endswith(".pyc"):
            continue
        rel = path.relative_to(base).as_posix()
        out.append((path, f"{arc_prefix}/{rel}"))
    # Optional README inside the component.
    readme = base / "README.md"
    if readme.is_file():
        out.append((readme, f"{arc_prefix}/README.md"))
    return out


def iter_ui_files(base: Path) -> list:
    """Yield ``(source, arcname)`` for a prebuilt Flutter Web directory under ``ui/``."""
    base = Path(base).expanduser().resolve()
    if not base.is_dir() or not (base / "index.html").is_file():
        raise ValueError(f"--ui-dir 必须指向包含 index.html 的构建目录：{base}")
    out = []
    root = base.resolve()
    for path in sorted(base.rglob("*")):
        if not path.is_file():
            continue
        if path.name in (".DS_Store", "Thumbs.db") or path.suffix == ".pyc" or "__pycache__" in path.parts:
            continue
        resolved = path.resolve()
        try:
            if not resolved.is_relative_to(root):
                continue
        except AttributeError:  # pragma: no cover
            if root not in resolved.parents and resolved != root:
                continue
        rel = path.relative_to(base).as_posix()
        out.append((path, f"ui/{rel}"))
    return out


def load_default_config() -> dict:
    sys.path.insert(0, str(ROOT))
    try:
        from galaxy_standalone.config import normalize_config  # type: ignore

        return normalize_config({})
    finally:
        try:
            sys.path.remove(str(ROOT))
        except ValueError:
            pass


def build_zip(out_path: Path, *, include_hub: bool = True, quiet: bool = False, ui_dir: Optional[Path] = None) -> dict:
    version = read_version()
    out_path = Path(out_path)
    out_path.parent.mkdir(parents=True, exist_ok=True)

    entries: list = []  # (source_path_or_None, arcname, data_or_None)
    entries += [(p, arc, None) for p, arc in iter_py_files(PKG, "galaxy_standalone")]
    entries += [(p, arc, None) for p, arc in iter_py_files(PHONE, "galaxy_plugin/phone_runtime")]
    if QQ.is_dir():
        entries += [(p, arc, None) for p, arc in iter_py_files(QQ, "galaxy_qq_bridge")]
    else:
        print(f"[package_standalone] warning: {QQ} not found; zip will not include galaxy_qq_bridge/", file=sys.stderr)

    if include_hub and HUB_EXE.is_file():
        entries.append((HUB_EXE, "bin/galaxy_person.exe", None))
    else:
        print(
            f"[package_standalone] warning: Hub binary not found at {HUB_EXE}; zip will not include bin/galaxy_person.exe",
            file=sys.stderr,
        )

    readme = PKG / "README.md"
    if readme.is_file():
        entries.append((readme, "README.md", None))
    else:
        entries.append((None, "README.md", b"# Galaxy Standalone\n"))

    entries.append((None, "run.cmd", RUN_CMD.encode("utf-8")))
    if ui_dir is not None:
        entries += [(p, arc, None) for p, arc in iter_ui_files(Path(ui_dir))]
    cfg = load_default_config()
    # Guarantee no secrets leak into the example config.
    for p in cfg.get("providers", []):
        if isinstance(p, dict):
            p.pop("api_key", None)
    entries.append((None, "config.example.json", (json.dumps(cfg, ensure_ascii=False, indent=2) + "\n").encode("utf-8")))

    written: list = []
    with zipfile.ZipFile(out_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for src, arc, data in entries:
            if data is not None:
                zf.writestr(arc, data)
                written.append({"name": arc, "size": len(data)})
            else:
                assert src is not None
                zf.write(src, arc)
                written.append({"name": arc, "size": src.stat().st_size})

    summary = {
        "ok": True,
        "zip": str(out_path),
        "version": version,
        "size_bytes": out_path.stat().st_size,
        "entries": len(written),
        "files": sorted(written, key=lambda x: x["name"]),
        "has_hub_exe": any(w["name"] == "bin/galaxy_person.exe" for w in written),
        "has_qq_bridge": any(w["name"].startswith("galaxy_qq_bridge/") for w in written),
        "has_phone_runtime": any(w["name"].startswith("galaxy_plugin/phone_runtime/") for w in written),
        "has_ui": any(w["name"] == "ui/index.html" for w in written),
    }
    if not quiet:
        print(f"[package_standalone] {out_path}  ({summary['size_bytes']} bytes, {summary['entries']} files)")
        print(
            "  hub_exe={hub}  phone_runtime={phone}  qq_bridge={qq}".format(
                hub=summary["has_hub_exe"], phone=summary["has_phone_runtime"], qq=summary["has_qq_bridge"]
            )
        )
        print("  excludes: config.json / keys / data / logs / run / __pycache__ / NeroNet / QQ installer / yt-dlp")
    return summary


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="Package galaxy-standalone zip (no secrets/binaries besides Hub exe)")
    parser.add_argument("--out", default=None, help="output zip path (default: dist/galaxy-standalone-<version>.zip)")
    parser.add_argument("--no-hub-exe", action="store_true", help="exclude bin/galaxy_person.exe even if present")
    parser.add_argument("--ui-dir", default=None, help="optional prebuilt Flutter Web directory to include as ui/ (default: not bundled)")
    parser.add_argument("--json", action="store_true", help="print machine-readable summary")
    args = parser.parse_args(argv)
    version = read_version()
    out = Path(args.out) if args.out else (DIST / f"galaxy-standalone-{version}.zip")
    try:
        ui_dir = Path(args.ui_dir).expanduser() if args.ui_dir else None
        summary = build_zip(out, include_hub=not args.no_hub_exe, quiet=args.json, ui_dir=ui_dir)
    except Exception as exc:  # noqa: BLE001
        print(f"[package_standalone] failed: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 1
    if args.json:
        print(json.dumps(summary, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
