"""Pure-ctypes Win32 helpers for locating QQ windows and capturing QR login windows.

We NEVER read chat text or UI automation content from user QQ windows.  Only window
metadata (title == 'QQ', dimensions) is inspected and, for a matching small login
window (or an explicitly supplied hwnd), a bitmap is rendered with PrintWindow.
"""
from __future__ import annotations

import base64
import csv
import ctypes
import io
import os
import shutil
import subprocess
import sys
from typing import Any, Dict, List, Optional

IS_WINDOWS = sys.platform.startswith("win")


def find_qq_executable() -> Dict[str, Any]:
    candidates = [
        r"E:\QQ\QQ.exe",
        r"E:\QQNT\QQ.exe",
        r"D:\QQ\QQ.exe",
        r"C:\Program Files\Tencent\QQNT\QQ.exe",
        r"C:\Program Files (x86)\Tencent\QQ\Bin\QQ.exe",
        r"C:\Program Files\Tencent\QQ\Bin\QQ.exe",
    ]
    if IS_WINDOWS:
        try:
            import winreg

            for root in (winreg.HKEY_CURRENT_USER, winreg.HKEY_LOCAL_MACHINE):
                try:
                    with winreg.OpenKey(root, r"Software\Microsoft\Windows\CurrentVersion\App Paths\QQ.exe") as k:
                        val, _ = winreg.QueryValueEx(k, "")
                        if val:
                            candidates.insert(0, val)
                except OSError:
                    pass
        except Exception:
            pass
    for w in ("QQ.exe", "qq.exe"):
        p = shutil.which(w)
        if p:
            candidates.append(p)
    seen = set()
    for c in candidates:
        c = os.path.normpath(str(c).strip('"'))
        if c.lower() in seen:
            continue
        seen.add(c.lower())
        if os.path.isfile(c):
            return {"found": True, "path": c, "candidates_checked": sorted(seen)}
    return {"found": False, "path": "", "candidates_checked": sorted(seen)}


def _qq_pids_snapshot() -> List[int]:
    """Pure Win32 Toolhelp32 process snapshot: spawns ZERO external processes (no console flash)."""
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
    if not IS_WINDOWS:
        return []
    try:
        return _qq_pids_snapshot()
    except Exception:
        pass
    # Fallback (still CREATE_NO_WINDOW so no console window can ever pop up)
    pids = set()
    try:
        r = subprocess.run(
            ["tasklist", "/FI", "IMAGENAME eq QQ.exe", "/FO", "CSV", "/NH"],
            capture_output=True, text=True, timeout=5, check=False,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
        for row in csv.reader((r.stdout or "").splitlines()):
            if len(row) >= 2 and row[0].lower() == "qq.exe":
                try:
                    pids.add(int(row[1]))
                except ValueError:
                    pass
    except Exception:
        pass
    return sorted(pids)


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
    """Render a window bitmap with PrintWindow and return a PNG base64 data URL."""
    if not IS_WINDOWS:
        raise RuntimeError("窗口截图仅在 Windows 可用")
    from PIL import Image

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
        img = Image.frombuffer("RGBA", (w, h), bytes(buf), "raw", "BGRA", 0, 1).convert("RGB")
        bio = io.BytesIO()
        img.save(bio, format="PNG")
        return "data:image/png;base64," + base64.b64encode(bio.getvalue()).decode("ascii")
    finally:
        try:
            gdi32.SelectObject(mem_dc, old_obj)
            gdi32.DeleteObject(hbm)
            gdi32.DeleteDC(mem_dc)
            user32.ReleaseDC(hwnd, hdc)
        except Exception:
            pass


def get_qq_qr(hwnd: Optional[int] = None) -> Dict[str, Any]:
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
            mode = "qq_window_capture"
            return {
                "ok": True,
                "mode": mode,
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

    qq_path = find_qq_executable()
    return {
        "ok": False,
        "mode": "no_login_window",
        "code": "no_login_window",
        "likely_logged_in": likely_logged_in,
        "heuristic": True,
        "qq_executable": qq_path["path"],
        "qq_installed": qq_path["found"],
        "qq_pids": sorted(qq_main_pids),
        "candidate_windows": [{"hwnd": w["hwnd"], "title": w["title"], "w": w["w"], "h": w["h"]} for w in qq_wins[:12]],
        "message": (
            "检测到较大的 QQ 窗口，可能已登录主界面；原生登录窗未匹配（260..560 × 480..760 且标题为 QQ）。"
            if likely_logged_in
            else "未检测到 QQ 登录窗口。可点击打开官方 QQ 后扫码；Windows 官方 QQ 为图形进程，原生 login-qr 仅支持 Linux X11。"
        ),
    }


def open_official_qq() -> Dict[str, Any]:
    info = find_qq_executable()
    if not info.get("found"):
        return {"ok": False, "code": "qq_not_found", "error": "未在常见路径或注册表检测到 QQ.exe", "candidates_checked": info["candidates_checked"]}
    try:
        p = subprocess.Popen([info["path"]], close_fds=True)
        return {"ok": True, "launched": True, "pid": p.pid, "path": info["path"], "note": "只启动新实例/唤起已有官方 QQ，不关闭已有进程"}
    except Exception as e:
        return {"ok": False, "code": "launch_failed", "error": f"{type(e).__name__}: {e}"}


def qq_processes() -> list:
    """List running official QQ processes with window metadata only (never read content)."""
    try:
        pids = sorted(qq_pids())
    except Exception:
        pids = []
    path_info = find_qq_executable()
    exe_path = path_info.get("path") or path_info.get("exe") or ""
    wins = []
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
