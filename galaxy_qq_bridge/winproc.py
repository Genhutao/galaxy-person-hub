"""Read-only process / port helpers (pure ctypes; no external commands)."""
from __future__ import annotations

import ctypes
import os
import socket
import sys
from typing import Optional

IS_WINDOWS = sys.platform.startswith("win")
PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
PROCESS_TERMINATE = 0x0001
STILL_ACTIVE = 259


def pid_alive(pid: int) -> bool:
    pid = int(pid or 0)
    if pid <= 0:
        return False
    if IS_WINDOWS:
        try:
            k32 = ctypes.windll.kernel32
            h = k32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, pid)
            if not h:
                return False
            try:
                code = ctypes.c_ulong(0)
                if not k32.GetExitCodeProcess(h, ctypes.byref(code)):
                    return False
                return int(code.value) == STILL_ACTIVE
            finally:
                k32.CloseHandle(h)
        except Exception:
            return False
    try:
        os.kill(pid, 0)
        return True
    except Exception:
        return False


def process_image_path(pid: int) -> str:
    """Return the full executable path of a PID (read-only, no command line)."""
    pid = int(pid or 0)
    if pid <= 0:
        return ""
    if IS_WINDOWS:
        try:
            k32 = ctypes.windll.kernel32
            h = k32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, pid)
            if not h:
                return ""
            try:
                buf = ctypes.create_unicode_buffer(32768)
                size = ctypes.c_ulong(32768)
                if k32.QueryFullProcessImageNameW(h, 0, buf, ctypes.byref(size)):
                    return buf.value
                return ""
            finally:
                k32.CloseHandle(h)
        except Exception:
            return ""
    try:
        return os.path.realpath(f"/proc/{pid}/exe")
    except Exception:
        return ""


def terminate_pid(pid: int, exit_code: int = 1) -> bool:
    """Terminate a single PID. Callers MUST verify ownership before calling."""
    pid = int(pid or 0)
    if pid <= 0:
        return False
    if IS_WINDOWS:
        try:
            k32 = ctypes.windll.kernel32
            h = k32.OpenProcess(PROCESS_TERMINATE | PROCESS_QUERY_LIMITED_INFORMATION, False, pid)
            if not h:
                return False
            try:
                return bool(k32.TerminateProcess(h, int(exit_code)))
            finally:
                k32.CloseHandle(h)
        except Exception:
            return False
    try:
        os.kill(pid, 15)
        return True
    except Exception:
        return False


def port_in_use(port: int, host: str = "127.0.0.1", timeout: float = 0.25) -> bool:
    """Best-effort check whether a local TCP port is already occupied (never binds persistently)."""
    try:
        port = int(port)
    except (TypeError, ValueError):
        return True
    if port <= 0 or port > 65535:
        return True
    # A connect probe catches listeners even when they used SO_REUSEADDR.
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        pass
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        if IS_WINDOWS:
            try:
                s.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            except (AttributeError, OSError):
                pass
        s.bind((host, port))
        return False
    except OSError:
        return True
    finally:
        try:
            s.close()
        except Exception:
            pass

def process_command_line(pid: int) -> str:
    """Read a process's command line (read-only PEB read; x64). Returns "" on failure."""
    pid = int(pid or 0)
    if pid <= 0 or not IS_WINDOWS:
        return ""
    try:
        import struct
        k32 = ctypes.windll.kernel32
        ntdll = ctypes.windll.ntdll
        PROCESS_QUERY_INFORMATION = 0x0400
        PROCESS_VM_READ = 0x0010
        h = k32.OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, False, pid)
        if not h:
            return ""
        try:
            class PROCESS_BASIC_INFORMATION(ctypes.Structure):
                _fields_ = [
                    ("ExitStatus", ctypes.c_void_p),
                    ("PebBaseAddress", ctypes.c_void_p),
                    ("AffinityMask", ctypes.c_void_p),
                    ("BasePriority", ctypes.c_void_p),
                    ("UniqueProcessId", ctypes.c_void_p),
                    ("InheritedFromUniqueProcessId", ctypes.c_void_p),
                ]
            pbi = PROCESS_BASIC_INFORMATION()
            ret_len = ctypes.c_ulong(0)
            status = ntdll.NtQueryInformationProcess(h, 0, ctypes.byref(pbi), ctypes.sizeof(pbi), ctypes.byref(ret_len))
            if status != 0 or not pbi.PebBaseAddress:
                return ""
            peb = int(pbi.PebBaseAddress)
            def read(addr: int, size: int) -> bytes:
                buf = ctypes.create_string_buffer(size)
                got = ctypes.c_size_t(0)
                if not k32.ReadProcessMemory(h, ctypes.c_void_p(addr), buf, size, ctypes.byref(got)):
                    return b""
                return buf.raw[: got.value]
            pp_raw = read(peb + 0x20, 8)
            if len(pp_raw) < 8:
                return ""
            pp = struct.unpack("<Q", pp_raw)[0]
            if not pp:
                return ""
            cmd_raw = read(pp + 0x70, 16)
            if len(cmd_raw) < 16:
                return ""
            length, maxlen = struct.unpack("<HH", cmd_raw[:4])
            buf_ptr = struct.unpack("<Q", cmd_raw[8:16])[0]
            if not buf_ptr or length <= 0 or length > 32768:
                return ""
            raw = read(buf_ptr, length)
            return raw.decode("utf-16-le", "ignore").rstrip("\x00")
        finally:
            k32.CloseHandle(h)
    except Exception:
        return ""

