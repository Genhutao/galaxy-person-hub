"""Pure-ctypes Win32 helpers for locating QQ windows and capturing QR login windows.

Packaged copy for the isolated Galaxy QQ Bridge (no PIL, no third-party modules).
We NEVER read chat text or UI automation content from QQ windows. Only window
metadata is inspected and, for a matching small login window (or an explicitly
supplied hwnd), a bitmap is rendered with PrintWindow. QR bitmaps are never
written to logs.
"""
from __future__ import annotations

import base64
import ctypes
import os
import shutil
import struct
import subprocess
import sys
import zlib
from pathlib import Path
from typing import Any, Dict, List, Optional

IS_WINDOWS = sys.platform.startswith("win")

COMMON_QQ_PATHS = [
    r"E:\QQ\QQ.exe",
    r"E:\QQNT\QQ.exe",
    r"D:\QQ\QQ.exe",
    r"C:\Program Files\Tencent\QQNT\QQ.exe",
    r"D:\Program Files\Tencent\QQNT\QQ.exe",
    r"C:\Program Files (x86)\Tencent\QQ\Bin\QQ.exe",
    r"C:\Program Files\Tencent\QQ\Bin\QQ.exe",
    r"C:\Program Files\Tencent\QQ\QQ.exe",
]


# ------------------------------------------------------------------ PNG (stdlib)

def _png_chunk(kind: bytes, data: bytes) -> bytes:
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)


def encode_png_rgb(width: int, height: int, rgb: bytes) -> bytes:
    """Encode packed RGB24 pixels into a valid PNG using only the stdlib."""
    if width <= 0 or height <= 0:
        raise ValueError("invalid PNG dimensions")
    stride = width * 3
    if len(rgb) != stride * height:
        raise ValueError("RGB buffer size mismatch")
    raw = bytearray()
    for y in range(height):
        raw.append(0)  # filter type None
        raw.extend(rgb[y * stride:(y + 1) * stride])
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + _png_chunk(b"IHDR", ihdr)
        + _png_chunk(b"IDAT", zlib.compress(bytes(raw), 6))
        + _png_chunk(b"IEND", b"")
    )


def _bgra_to_rgb(buf: Any, width: int, height: int) -> bytes:
    out = bytearray(width * height * 3)
    for y in range(height):
        src_row = y * width * 4
        dst_row = y * width * 3
        for x in range(width):
            i = src_row + x * 4
            j = dst_row + x * 3
            out[j] = buf[i + 2]
            out[j + 1] = buf[i + 1]
            out[j + 2] = buf[i]
    return bytes(out)


# ----------------------------------------------------------- QQ detection (read-only)

def _reg_qq_candidates() -> List[str]:
    """Read-only registry probing for installed QQ locations (never writes/launches)."""
    if not IS_WINDOWS:
        return []
    out: List[str] = []
    try:
        import winreg
    except Exception:
        return out
    subkeys = (
        r"Software\Tencent\QQ",
        r"Software\WOW6432Node\Tencent\QQ",
        r"Software\Tencent\QQNT",
        r"Software\WOW6432Node\Tencent\QQNT",
        r"Software\Microsoft\Windows\CurrentVersion\App Paths\QQ.exe",
    )
    for root in (winreg.HKEY_CURRENT_USER, winreg.HKEY_LOCAL_MACHINE):
        for sub in subkeys:
            try:
                with winreg.OpenKey(root, sub) as k:
                    i = 0
                    while True:
                        try:
                            _name, val, _typ = winreg.EnumValue(k, i)
                        except OSError:
                            break
                        i += 1
                        if not isinstance(val, str):
                            continue
                        v = val.strip().strip('"')
                        if not v:
                            continue
                        if v.lower().endswith("qq.exe"):
                            out.append(v)
                        elif v.lower().endswith("tencent\\qq") or v.lower().endswith("tencent\\qqnt"):
                            out.append(str(Path(v) / "QQ.exe"))
            except OSError:
                continue
    return out


def find_qq_executable(extra_candidates: Optional[List[str]] = None) -> Dict[str, Any]:
    candidates: List[str] = []
    for c in extra_candidates or []:
        if c:
            candidates.append(str(c).strip().strip('"'))
    candidates.extend(_reg_qq_candidates())
    candidates.extend(COMMON_QQ_PATHS)
    for w in ("QQ.exe", "qq.exe"):
        try:
            p = shutil.which(w)
        except Exception:
            p = None
        if p:
            candidates.append(p)
    seen = set()
    checked: List[str] = []
    for c in candidates:
        c = c.strip().strip('"')
        if not c:
            continue
        c = os.path.normpath(c)
        if c.lower() in seen:
            continue
        seen.add(c.lower())
        checked.append(c)
        try:
            if os.path.isdir(c):
                c2 = os.path.join(c, "QQ.exe")
                if os.path.isfile(c2):
                    return {"found": True, "path": c2, "candidates_checked": checked}
            elif os.path.isfile(c):
                return {"found": True, "path": c, "candidates_checked": checked}
        except OSError:
            continue
    return {"found": False, "path": "", "candidates_checked": checked}


# ------------------------------------------------------------- process snapshot

def _qq_pids_snapshot() -> List[int]:
    """Pure Win32 Toolhelp32 process snapshot: spawns ZERO external processes."""
    if not IS_WINDOWS:
        return []
    kernel32 = ctypes.windll.kernel32
    TH32CS_SNAPPROCESS = 0x00000002

    class PROCESSENTRY32W(ctypes.Structure):
        _fields_ = [
            ("dwSize", ctypes.c_ulong),
            ("cntUsage", ctypes.c_ulong),
            ("th32ProcessID", ctypes.c_ulong),
            ("th32DefaultHeapID", ctypes.POINTER(ctypes.c_ulong)),
            ("th32ModuleID", ctypes.c_ulong),
            ("cntThreads", ctypes.c_ulong),
            ("th32ParentProcessID", ctypes.c_ulong),
            ("pcPriClassBase", ctypes.c_long),
            ("dwFlags", ctypes.c_ulong),
            ("szExeFile", ctypes.c_wchar * 260),
        ]

    snap = kernel32.CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)
    invalid = ctypes.c_void_p(-1).value
    if snap in (0, invalid):
        raise OSError("CreateToolhelp32Snapshot failed")
    try:
        entry = PROCESSENTRY32W()
        entry.dwSize = ctypes.sizeof(PROCESSENTRY32W)
        pids = set()
        ok = kernel32.Process32FirstW(snap, ctypes.byref(entry))
        while ok:
            if entry.szExeFile and entry.szExeFile.lower() == "qq.exe":
                pids.add(int(entry.th32ProcessID))
            ok = kernel32.Process32NextW(snap, ctypes.byref(entry))
        return sorted(pids)
    finally:
        kernel32.CloseHandle(snap)


def qq_pids() -> List[int]:
    """Read-only snapshot of running QQ.exe PIDs; pure ctypes, no console flash."""
    if not IS_WINDOWS:
        return []
    try:
        return _qq_pids_snapshot()
    except Exception:
        return []


def list_windows() -> List[Dict[str, Any]]:
    if not IS_WINDOWS:
        return []
    user32 = ctypes.windll.user32
    out: List[Dict[str, Any]] = []

    class RECT(ctypes.Structure):
        _fields_ = [("left", ctypes.c_long), ("top", ctypes.c_long), ("right", ctypes.c_long), ("bottom", ctypes.c_long)]

    EnumWindowsProc = ctypes.WINFUNCTYPE(ctypes.c_bool, ctypes.c_void_p, ctypes.c_void_p)

    def cb(hwnd, lparam):
        try:
            visible = bool(user32.IsWindowVisible(hwnd))
            n = user32.GetWindowTextLengthW(hwnd)
            buf = ctypes.create_unicode_buffer(max(n + 2, 256))
            user32.GetWindowTextW(hwnd, buf, len(buf))
            title = buf.value
            cbuf = ctypes.create_unicode_buffer(256)
            user32.GetClassNameW(hwnd, cbuf, 256)
            r = RECT()
            user32.GetWindowRect(hwnd, ctypes.byref(r))
            pid = ctypes.c_ulong(0)
            user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
            out.append({
                "hwnd": int(hwnd),
                "pid": int(pid.value),
                "title": title,
                "w": int(r.right - r.left),
                "h": int(r.bottom - r.top),
                "visible": visible,
                "class_name": cbuf.value,
            })
        except Exception:
            pass
        return True

    user32.EnumWindows(EnumWindowsProc(cb), 0)
    return out


def capture_window_png(hwnd: int) -> str:
    """Render a window bitmap with PrintWindow and return a PNG base64 data URL (stdlib only)."""
    if not IS_WINDOWS:
        raise RuntimeError("窗口截图仅在 Windows 可用")

    user32 = ctypes.windll.user32
    gdi32 = ctypes.windll.gdi32

    class RECT(ctypes.Structure):
        _fields_ = [("left", ctypes.c_long), ("top", ctypes.c_long), ("right", ctypes.c_long), ("bottom", ctypes.c_long)]

    class BITMAPINFOHEADER(ctypes.Structure):
        _fields_ = [
            ("biSize", ctypes.c_uint32),
            ("biWidth", ctypes.c_long),
            ("biHeight", ctypes.c_long),
            ("biPlanes", ctypes.c_uint16),
            ("biBitCount", ctypes.c_uint16),
            ("biCompression", ctypes.c_uint32),
            ("biSizeImage", ctypes.c_uint32),
            ("biXPelsPerMeter", ctypes.c_long),
            ("biYPelsPerMeter", ctypes.c_long),
            ("biClrUsed", ctypes.c_uint32),
            ("biClrImportant", ctypes.c_uint32),
        ]

    class BITMAPINFO(ctypes.Structure):
        _fields_ = [("bmiHeader", BITMAPINFOHEADER), ("bmiColors", ctypes.c_uint32 * 3)]

    hwnd = int(hwnd)
    r = RECT()
    if not user32.GetWindowRect(hwnd, ctypes.byref(r)):
        raise RuntimeError(f"窗口 {hwnd} 不存在或无法读取位置")
    w, h = int(r.right - r.left), int(r.bottom - r.top)
    if w < 16 or h < 16:
        raise RuntimeError(f"窗口尺寸无效 ({w}x{h})")
    # Bring a minimized window back so PrintWindow has content
    try:
        user32.ShowWindow(hwnd, 9)  # SW_RESTORE
        user32.UpdateWindow(hwnd)
    except Exception:
        pass

    hdc = user32.GetDC(hwnd)
    mem_dc = gdi32.CreateCompatibleDC(hdc)
    hbm = gdi32.CreateCompatibleBitmap(hdc, w, h)
    old_obj = gdi32.SelectObject(mem_dc, hbm)
    rendered = False
    try:
        for flags in (2, 0):  # PW_RENDERFULLCONTENT then legacy
            try:
                res = user32.PrintWindow(hwnd, mem_dc, flags)
                if res:
                    rendered = True
                    break
            except Exception:
                continue
        if not rendered:
            raise RuntimeError("PrintWindow 返回失败")

        bmi = BITMAPINFO()
        bmi.bmiHeader.biSize = ctypes.sizeof(BITMAPINFOHEADER)
        bmi.bmiHeader.biWidth = w
        bmi.bmiHeader.biHeight = -h  # top-down
        bmi.bmiHeader.biPlanes = 1
        bmi.bmiHeader.biBitCount = 32
        bmi.bmiHeader.biCompression = 0
        buf = (ctypes.c_ubyte * (w * h * 4))()
        got = gdi32.GetDIBits(mem_dc, hbm, 0, h, ctypes.byref(buf), ctypes.byref(bmi), 0)
        if not got:
            raise RuntimeError("GetDIBits 读取位图失败")
        rgb = _bgra_to_rgb(bytes(buf), w, h)
        png = encode_png_rgb(w, h, rgb)
        return "data:image/png;base64," + base64.b64encode(png).decode("ascii")
    finally:
        try:
            gdi32.SelectObject(mem_dc, old_obj)
            gdi32.DeleteObject(hbm)
            gdi32.DeleteDC(mem_dc)
            user32.ReleaseDC(hwnd, hdc)
        except Exception:
            pass


def get_qq_qr(hwnd: Optional[int] = None, extra_candidates: Optional[List[str]] = None) -> Dict[str, Any]:
    """Capture the official QQ login window bitmap (never reads chat content)."""
    wins = list_windows()
    qq_main_pids = set(qq_pids())
    qq_wins = [w for w in wins if w["visible"] and (w["title"] == "QQ" or w["pid"] in qq_main_pids)]
    large = [w for w in qq_wins if w["title"] == "QQ" and w["w"] >= 950 and w["h"] >= 600]
    likely_logged_in = bool(large)
    candidates = [
        w for w in qq_wins
        if w["title"] == "QQ" and 260 <= w["w"] <= 560 and 480 <= w["h"] <= 760
    ]

    target: Optional[Dict[str, Any]] = None
    explicit = hwnd is not None
    if hwnd is not None:
        target = next((w for w in wins if w["hwnd"] == int(hwnd)), {"hwnd": int(hwnd), "pid": 0, "title": "", "w": 0, "h": 0})
    elif candidates:
        target = candidates[0]

    if target is not None:
        try:
            data_url = capture_window_png(int(target["hwnd"]))
            return {
                "ok": True,
                "mode": "qq_window_capture",
                "hwnd": target["hwnd"],
                "width": target.get("w"),
                "height": target.get("h"),
                "title": target.get("title", ""),
                "explicit_hwnd": explicit,
                "likely_logged_in": likely_logged_in,
                "heuristic": True,
                "qr_image_data_url": data_url,
                "image_data_url": data_url,
                "data_url": data_url,
                "note": "仅截取窗口像素位图；扫码登录由用户在 QQ 手机端确认",
            }
        except Exception as e:
            return {
                "ok": False,
                "mode": "capture_failed",
                "code": "capture_failed",
                "hwnd": target.get("hwnd"),
                "error": f"{type(e).__name__}: {e}",
                "likely_logged_in": likely_logged_in,
            }

    qq_path = find_qq_executable(extra_candidates)
    return {
        "ok": False,
        "mode": "no_login_window",
        "code": "qq_window_not_found",
        "likely_logged_in": likely_logged_in,
        "heuristic": True,
        "qq_executable": qq_path["path"],
        "qq_installed": qq_path["found"],
        "qq_pids": sorted(qq_main_pids),
        "candidate_windows": [{"hwnd": w["hwnd"], "title": w["title"], "w": w["w"], "h": w["h"]} for w in qq_wins[:12]],
        "message": (
            "检测到较大的 QQ 窗口，可能已登录主界面；登录窗未匹配（260..560 × 480..760 且标题为 QQ）。"
            if likely_logged_in
            else "未检测到 QQ 登录窗口。请先打开官方 QQ 登录界面后重试；Windows 官方 QQ 为图形进程，需用户自行扫码。"
        ),
    }


def open_official_qq(extra_candidates: Optional[List[str]] = None) -> Dict[str, Any]:
    """Explicitly launch official QQ when the user asks via /qq/open-qq. Never closes anything."""
    info = find_qq_executable(extra_candidates)
    if not info.get("found"):
        return {"ok": False, "code": "qq_not_found", "error": "未在配置、注册表或常见路径检测到 QQ.exe", "candidates_checked": info["candidates_checked"]}
    try:
        p = subprocess.Popen([info["path"]], close_fds=True)
        return {"ok": True, "launched": True, "pid": p.pid, "path": info["path"], "note": "只启动新实例/唤起已有官方 QQ，不关闭已有进程"}
    except Exception as e:
        return {"ok": False, "code": "launch_failed", "error": f"{type(e).__name__}: {e}"}


def qq_processes(extra_candidates: Optional[List[str]] = None) -> List[Dict[str, Any]]:
    """List running official QQ processes with window metadata only (never reads content)."""
    try:
        pids = sorted(qq_pids())
    except Exception:
        pids = []
    info = find_qq_executable(extra_candidates)
    exe_path = info.get("path") or ""
    wins: List[Dict[str, Any]] = []
    try:
        wins = list_windows()
    except Exception:
        wins = []
    out = []
    for pid in pids:
        pw = [w for w in wins if int(w.get("pid", -1)) == int(pid) and int(w.get("w") or 0) > 50]
        pw.sort(key=lambda w: int(w.get("w") or 0) * int(w.get("h") or 0), reverse=True)
        best = pw[0] if pw else {}
        out.append({
            "pid": int(pid),
            "path": exe_path,
            "main_window_title": best.get("title", "") or "",
            "w": int(best.get("w") or 0),
            "h": int(best.get("h") or 0),
            "visible": bool(best.get("visible")),
        })
    return out

def qq_process_details() -> List[Dict[str, Any]]:
    """Read-only snapshot of QQ.exe processes: pid, full image path, command line, main flag.

    Pure ctypes (Toolhelp + QueryFullProcessImageNameW + PEB command-line read). Used to
    separate the dedicated isolated QQ copy (full image path) from personal QQ without
    ever acting on the latter. No chat/UI content is read.
    """
    from . import winproc
    out: List[Dict[str, Any]] = []
    for pid in qq_pids():
        try:
            path = winproc.process_image_path(pid) or ""
        except Exception:
            path = ""
        try:
            cmd = winproc.process_command_line(pid) or ""
        except Exception:
            cmd = ""
        main = bool(path) and ("--type=" not in cmd)
        out.append({"pid": int(pid), "path": path, "command_line": cmd, "main": main})
    return out

