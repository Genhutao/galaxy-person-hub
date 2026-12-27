"""Semantic-ish version helpers for QQ 3/4-part versions and NeroNet tags."""
from __future__ import annotations

import re
from typing import List, Tuple


def version_parts(value: str) -> Tuple[int, ...]:
    s = str(value or "").strip().lstrip("vV")
    m = re.findall(r"\d+", s)
    if not m:
        return ()
    parts = [int(x) for x in m[:4]]
    return tuple(parts)


def normalize_version(value: str) -> str:
    parts = version_parts(value)
    return ".".join(str(x) for x in parts) if parts else ""


def main_version(value: str) -> str:
    """QQ FileVersion 9.9.38.12345 -> 9.9.38 (major version used for comparison)."""
    parts = version_parts(value)
    if not parts:
        return ""
    if len(parts) >= 3:
        return ".".join(str(x) for x in parts[:3])
    return ".".join(str(x) for x in parts)


def compare_versions(a: str, b: str) -> int:
    """Compare versions padded to 4 numeric segments. Returns -1/0/1; empty sorts lowest."""
    pa = version_parts(a)
    pb = version_parts(b)
    if not pa and not pb:
        return 0
    if not pa:
        return -1
    if not pb:
        return 1
    width = max(4, len(pa), len(pb))
    ta = list(pa) + [0] * (width - len(pa))
    tb = list(pb) + [0] * (width - len(pb))
    if ta < tb:
        return -1
    if ta > tb:
        return 1
    return 0


def version_ge(a: str, b: str) -> bool:
    return compare_versions(a, b) >= 0


def version_gt(a: str, b: str) -> bool:
    return compare_versions(a, b) > 0
