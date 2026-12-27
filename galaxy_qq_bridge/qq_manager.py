"""Official QQ detection, verified download, Authenticode check and safe silent install.

Safety: never kill/close/terminate QQ; only install when no QQ runs unless the
caller explicitly passes force_install=True (still never stops QQ); refuse install
when Authenticode is invalid/unavailable unless allow_unverified_install=true.
"""
from __future__ import annotations

import ctypes
import json
import os
import re
import subprocess
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional

from . import win_qr
from .compat import NO_WINDOW, UA, atomic_write_json, clip, read_json, redact_text, sha256_file, stream_download
from .versioning import main_version, version_ge, version_parts

PC_CONFIG_URLS = (
    "https://im.qq.com/proxy/domain/cdn-go.cn/qq-web/im.qq.com_new/latest/rainbow/pcConfig.json",
    "https://cdn-go.cn/qq-web/im.qq.com_new/latest/rainbow/pcConfig.json",
)
# Real pcConfig.json keys: Windows.version, updateDate, ntDownloadX64Url,
# ntDownloadARMUrl, ntDownloadUrl (x86), downloadUrl (legacy PC QQ).
_ARCH_KEYS: Dict[str, tuple] = {
    "x64": ("ntDownloadX64Url", "x64DownloadUrl"),
    "arm64": ("ntDownloadARMUrl", "ntDownloadArm64Url", "ntDownloadArmUrl"),
    "x86": ("ntDownloadUrl", "ntDownloadX86Url", "x86DownloadUrl", "downloadUrl"),
}
_ARCH_ORDER = ("x64", "arm64", "x86")
_SAFE_VERSION_RE = re.compile(r"[^0-9A-Za-z._-]+")

# Official qqdl.gtimg.cn can answer 403/404 in some networks/proxies. Fall back to
# the community-maintained GitHub mirror Rodert/qq-versions latest release and
# still require its SHA256SUMS.txt + Authenticode before install.
QQ_MIRROR_RELEASE_URL = "https://api.github.com/repos/Rodert/qq-versions/releases/latest"
_MIRROR_ASSET_RE = re.compile(r"^QQ_(\d+(?:\.\d+){1,3})_(?:\d+)_(x64|arm64|x86)_(?:\d+)\.exe$", re.IGNORECASE)


def parse_pc_config(data: Any) -> Dict[str, Any]:
    if not isinstance(data, dict):
        return {"ok": False, "code": "pc_config_invalid", "error": "pcConfig 不是 JSON 对象"}
    win = data.get("Windows")
    if not isinstance(win, dict):
        return {"ok": False, "code": "pc_config_invalid", "error": "pcConfig 缺少 Windows 段"}
    version = str(win.get("version") or "").strip().lstrip("vV")
    if not version or not re.search(r"\d", version):
        return {"ok": False, "code": "pc_config_invalid", "error": "pcConfig.Windows.version 缺失"}
    urls: Dict[str, str] = {}
    for arch, keys in _ARCH_KEYS.items():
        for k in keys:
            v = win.get(k)
            if isinstance(v, str) and v.strip():
                urls[arch] = v.strip()
                break
    update_date = str(win.get("updateDate") or win.get("update_date") or "")
    return {"ok": True, "version": version, "update_date": update_date, "urls": urls, "source": "Windows"}


def choose_download(parsed: Dict[str, Any], preferred: str = "auto") -> Optional[Dict[str, str]]:
    """x64 preferred; arm64 / x86 fallback. Returns {'arch','url'} or None."""
    urls = parsed.get("urls") if isinstance(parsed, dict) else None
    if not isinstance(urls, dict):
        return None
    pref = str(preferred or "auto").lower()
    order = list(_ARCH_ORDER)
    if pref in _ARCH_ORDER:
        order = [pref] + [a for a in _ARCH_ORDER if a != pref]
    for arch in order:
        u = urls.get(arch)
        if isinstance(u, str) and u.strip():
            return {"arch": arch, "url": u.strip()}
    return None


def fetch_pc_config(urls: Optional[List[str]] = None, timeout: float = 10.0) -> Dict[str, Any]:
    attempts: List[Dict[str, str]] = []
    for url in tuple(urls or PC_CONFIG_URLS):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "application/json"})
            with urllib.request.urlopen(req, timeout=float(timeout)) as r:
                raw = r.read(2 * 1024 * 1024)
            parsed = parse_pc_config(json.loads(raw.decode("utf-8", errors="replace")))
            if parsed.get("ok"):
                parsed["source_url"] = url
                parsed["fetched_at"] = time.time()
                return parsed
            attempts.append({"url": url, "error": parsed.get("error", "invalid")})
        except Exception as e:
            attempts.append({"url": url, "error": f"{type(e).__name__}: {redact_text(str(e), 100)}"})
    detail = "; ".join(f"{a['url']}: {a['error']}" for a in attempts)[:300]
    return {"ok": False, "code": "qq_config_unavailable", "error": f"无法获取官方 QQ 版本配置：{detail or 'unknown'}", "attempts": attempts}


def read_qq_version(path: os.PathLike | str) -> Dict[str, Any]:
    """Read FileVersion of QQ.exe using the Win32 version API (ctypes, no console)."""
    p = str(path)
    if os.name == "nt":
        try:
            ver = ctypes.windll.version
            size = ver.GetFileVersionInfoSizeW(p, None)
            if size:
                buf = ctypes.create_string_buffer(int(size))
                if ver.GetFileVersionInfoW(p, 0, int(size), buf):
                    class VS_FIXEDFILEINFO(ctypes.Structure):
                        _fields_ = [
                            ("dwSignature", ctypes.c_ulong), ("dwStrucVersion", ctypes.c_ulong),
                            ("dwFileVersionMS", ctypes.c_ulong), ("dwFileVersionLS", ctypes.c_ulong),
                            ("dwProductVersionMS", ctypes.c_ulong), ("dwProductVersionLS", ctypes.c_ulong),
                            ("dwFileFlagsMask", ctypes.c_ulong), ("dwFileFlags", ctypes.c_ulong),
                            ("dwFileOS", ctypes.c_ulong), ("dwFileType", ctypes.c_ulong),
                            ("dwFileSubtype", ctypes.c_ulong), ("dwFileDateMS", ctypes.c_ulong),
                            ("dwFileDateLS", ctypes.c_ulong),
                        ]

                    ptr = ctypes.c_void_p()
                    ln = ctypes.c_ulong(0)
                    if ver.VerQueryValueW(buf, "\\", ctypes.byref(ptr), ctypes.byref(ln)) and ptr.value:
                        ffi = ctypes.cast(ptr, ctypes.POINTER(VS_FIXEDFILEINFO)).contents
                        if (int(ffi.dwSignature) & 0xFFFFFFFF) == 0xFEEF04BD:
                            ms = int(ffi.dwFileVersionMS)
                            ls = int(ffi.dwFileVersionLS)
                            raw = f"{ms >> 16}.{ms & 0xFFFF}.{ls >> 16}.{ls & 0xFFFF}"
                            return {"ok": True, "raw": raw, "version": main_version(raw), "source": "win32-version-api"}
        except Exception:
            pass
    if os.name == "nt":
        try:
            esc = p.replace("'", "''")
            cmd = f"(Get-Item -LiteralPath '{esc}').VersionInfo.FileVersion"
            r = subprocess.run(["powershell", "-NoProfile", "-NonInteractive", "-Command", cmd],
                               capture_output=True, text=True, timeout=10, check=False, creationflags=NO_WINDOW)
            m = re.search(r"\d+(?:\.\d+){1,3}", (r.stdout or "").strip())
            if m:
                return {"ok": True, "raw": m.group(0), "version": main_version(m.group(0)), "source": "powershell-fileversion"}
        except Exception:
            pass
    return {"ok": False, "raw": "", "version": "", "error": "无法读取 QQ.exe FileVersion"}


def parse_mirror_assets(release: Any) -> List[Dict[str, Any]]:
    """Parse Windows QQ installer assets from a Rodert/qq-versions release payload."""
    assets = release.get("assets") if isinstance(release, dict) else None
    out: List[Dict[str, Any]] = []
    if not isinstance(assets, list):
        return out
    for a in assets:
        if not isinstance(a, dict):
            continue
        name = str(a.get("name") or "")
        url = a.get("browser_download_url")
        if not isinstance(url, str) or not url.startswith(("http://", "https://")):
            continue
        m = _MIRROR_ASSET_RE.match(name)
        if not m:
            continue
        out.append({"version": m.group(1), "arch": m.group(2).lower(), "name": name, "url": url, "size": a.get("size")})
    return out


def select_mirror_asset(release: Any, official_version: str = "", preferred: str = "auto") -> Dict[str, Any]:
    """Pick official version if present in mirror, else the highest mirror version.

    x64 is preferred; arm64/x86 are fallbacks. Returns {'ok','chosen','sums','matches_official',...}.
    """
    assets = release.get("assets") if isinstance(release, dict) else None
    if not isinstance(assets, list):
        assets = []
    cands = parse_mirror_assets({"assets": assets})
    sums_asset = next((a for a in assets if isinstance(a, dict) and a.get("name") == "SHA256SUMS.txt"
                       and isinstance(a.get("browser_download_url"), str) and a["browser_download_url"].startswith(("http://", "https://"))), None)
    sums = {"name": "SHA256SUMS.txt", "url": sums_asset["browser_download_url"]} if sums_asset else None
    tag = str((release or {}).get("tag_name") or "").lstrip("vV") if isinstance(release, dict) else ""
    if not cands:
        return {"ok": False, "code": "qq_mirror_asset_missing", "error": "镜像 release 不含 Windows QQ 安装包资产", "sums": sums, "mirror_tag": tag}
    pref = str(preferred or "auto").lower()
    order = list(_ARCH_ORDER)
    if pref in _ARCH_ORDER:
        order = [pref] + [a for a in _ARCH_ORDER if a != pref]
    chosen: Optional[Dict[str, Any]] = None
    matches_official = False
    off = str(official_version or "").strip()
    for arch in order:
        arch_c = [c for c in cands if c["arch"] == arch]
        if not arch_c:
            continue
        if off:
            same = [c for c in arch_c if c["version"] == off]
            if same:
                chosen = same[0]
                matches_official = True
                break
        chosen = max(arch_c, key=lambda c: version_parts(c["version"]))
        break
    if chosen is None:
        return {"ok": False, "code": "qq_mirror_asset_missing", "error": "镜像 release 无可用架构资产", "sums": sums, "mirror_tag": tag}
    return {"ok": True, "chosen": chosen, "sums": sums, "matches_official": matches_official,
            "mirror_tag": tag, "available_versions": sorted({c["version"] for c in cands}, key=lambda v: version_parts(v)),
            "asset_count": len(cands), "highest": not matches_official}


def verify_sums_text(file_path: os.PathLike | str, sums_text: str, expected_filename: str) -> str:
    """Strict SHA256SUMS.txt verification for a mirror asset; delete file on mismatch."""
    p = Path(file_path)
    target = Path(expected_filename).name
    expected = ""
    for line in (sums_text or "").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        m = re.match(r"^([0-9a-fA-F]{64})\s+\*?(.+?)\s*$", line)
        if m and (m.group(2) == expected_filename or Path(m.group(2)).name == target):
            expected = m.group(1).lower()
            break
    if not expected:
        raise ValueError(f"SHA256SUMS.txt 中找不到 {target} 条目")
    actual = sha256_file(p)
    if actual != expected:
        try:
            p.unlink(missing_ok=True)
        except OSError:
            pass
        raise ValueError(f"SHA256 校验失败：期望 {expected[:12]}… 实得 {actual[:12]}…（已删除下载文件）")
    return actual


def _candidate_paths(config_path: str = "", extra_candidates: Optional[List[str]] = None) -> List[tuple]:
    out: List[tuple] = []
    seen = set()

    def add(p: Any, source: str) -> None:
        if not p:
            return
        raw = str(p).strip().strip('"')
        if not raw:
            return
        norm = os.path.normpath(raw)
        key = norm.lower()
        if key in seen:
            return
        seen.add(key)
        out.append((norm, source))

    add(config_path, "config")
    for p in extra_candidates or []:
        add(p, "extra")
    for p in win_qr._reg_qq_candidates():
        add(p, "registry")
    for p in win_qr.COMMON_QQ_PATHS:
        add(p, "common")
    return out


def detect_installed_qq(
    config_path: str = "",
    extra_candidates: Optional[List[str]] = None,
    file_version_fn: Optional[Callable[[str], Dict[str, Any]]] = None,
    search_paths: Optional[List[str]] = None,
) -> Dict[str, Any]:
    """Read-only detection of installed official QQ and its main version.

    ``search_paths`` (optional) restricts detection to config + those paths only;
    tests use it for determinism (never touches real registry/common installs).
    """
    ver_fn = file_version_fn or read_qq_version
    checked: List[str] = []
    if search_paths is not None:
        pairs: List[tuple] = []
        for p in [config_path] + list(search_paths):
            if p:
                pairs.append((os.path.normpath(str(p).strip().strip('"')), "config" if str(p) == str(config_path) else "search"))
        candidates_iter = pairs
    else:
        candidates_iter = _candidate_paths(config_path, extra_candidates)
    for cand, source in candidates_iter:
        checked.append(cand)
        p = cand
        try:
            if os.path.isdir(p):
                p = os.path.join(p, "QQ.exe")
            if not os.path.isfile(p):
                continue
        except OSError:
            continue
        ver: Dict[str, Any] = {}
        try:
            ver = ver_fn(p) or {}
        except Exception as e:
            ver = {"ok": False, "error": f"{type(e).__name__}: {clip(e, 100)}"}
        raw = str(ver.get("raw") or "").strip()
        main = str(ver.get("version") or "").strip() or main_version(raw)
        return {
            "found": True, "path": os.path.normpath(p), "source": source, "version": main,
            "raw_version": raw, "version_ok": bool(main),
            "version_error": "" if main else str(ver.get("error") or "无法解析 QQ 版本"),
            "candidates_checked": checked,
        }
    return {"found": False, "path": "", "source": "", "version": "", "raw_version": "", "version_ok": False,
            "version_error": "", "candidates_checked": checked}


def evaluate_authenticode(payload: Dict[str, Any]) -> Dict[str, Any]:
    """Pure validation of Get-AuthenticodeSignature output: Valid + Tencent subject."""
    status = str((payload or {}).get("Status") or (payload or {}).get("status") or "").strip()
    subject = str((payload or {}).get("Subject") or (payload or {}).get("subject") or "").strip()
    thumbprint = str((payload or {}).get("Thumbprint") or (payload or {}).get("thumbprint") or "").strip()
    status_message = str((payload or {}).get("StatusMessage") or (payload or {}).get("status_message") or "").strip()
    base = {"status": status, "subject": subject, "thumbprint": thumbprint, "status_message": status_message}
    if status.lower() != "valid":
        return {**base, "ok": False, "verified": False, "code": "qq_signature_invalid", "reason": "status_not_valid",
                "error": f"Authenticode 状态不是 Valid（{status or 'unknown'}）：{status_message or '无签名或签名无效'}"}
    if "tencent" not in subject.lower():
        return {**base, "ok": False, "verified": False, "code": "qq_signature_invalid", "reason": "signer_not_tencent",
                "error": f"签名者证书主题不含 Tencent：{subject or '（空）'}"}
    return {**base, "ok": True, "verified": True, "code": "", "reason": "", "error": ""}


def verify_authenticode(path: os.PathLike | str, powershell: str = "powershell", timeout: float = 60.0) -> Dict[str, Any]:
    """Run PowerShell Get-AuthenticodeSignature and require Valid + Tencent subject."""
    if os.name != "nt":
        return {"ok": False, "verified": False, "code": "authenticode_unavailable", "status": "", "subject": "",
                "error": "Authenticode 校验仅 Windows 可用"}
    esc = str(path).replace("'", "''")
    ps = (
        f"$s = Get-AuthenticodeSignature -LiteralPath '{esc}'; "
        "[pscustomobject]@{Status=[string]$s.Status; Subject=[string]$s.SignerCertificate.Subject; "
        "Thumbprint=[string]$s.SignerCertificate.Thumbprint; StatusMessage=[string]$s.StatusMessage} | ConvertTo-Json -Compress"
    )
    try:
        r = subprocess.run([powershell, "-NoProfile", "-NonInteractive", "-Command", ps],
                           capture_output=True, text=True, timeout=float(timeout), check=False, creationflags=NO_WINDOW)
    except Exception as e:
        return {"ok": False, "verified": False, "code": "authenticode_unavailable", "status": "", "subject": "",
                "error": f"Authenticode 校验不可用：{type(e).__name__}: {clip(e, 120)}"}
    out = (r.stdout or "").strip().lstrip("\ufeff")
    if r.returncode != 0 or not out:
        err = (r.stderr or "").strip()
        return {"ok": False, "verified": False, "code": "authenticode_unavailable", "status": "", "subject": "",
                "error": f"Authenticode 校验不可用：PowerShell 返回码 {r.returncode} {clip(err, 120)}".strip()}
    try:
        start = out.find("{")
        end = out.rfind("}")
        payload = json.loads(out[start:end + 1]) if start >= 0 and end > start else {}
    except Exception as e:
        return {"ok": False, "verified": False, "code": "authenticode_unavailable", "status": "", "subject": "",
                "error": f"Authenticode 输出无法解析：{type(e).__name__}"}
    if not isinstance(payload, dict):
        return {"ok": False, "verified": False, "code": "authenticode_unavailable", "status": "", "subject": "",
                "error": "Authenticode 输出不是对象"}
    return evaluate_authenticode(payload)


def run_silent_installer(exe_path: os.PathLike | str, timeout: float = 900.0) -> Dict[str, Any]:
    """Silently run ``QQ_xxx.exe /S`` (CREATE_NO_WINDOW). Never kills anything."""
    started = time.time()
    try:
        r = subprocess.run([str(exe_path), "/S"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=float(timeout), check=False, creationflags=NO_WINDOW)
        return {"exit_code": int(r.returncode), "timed_out": False, "started_at": started,
                "finished_at": time.time(), "error": "" if r.returncode == 0 else f"安装器返回码 {r.returncode}"}
    except subprocess.TimeoutExpired:
        return {"exit_code": None, "timed_out": True, "started_at": started, "finished_at": time.time(),
                "error": f"安装器超过 {int(timeout)}s 未结束；已放弃等待（不会强制结束 QQ）"}
    except Exception as e:
        return {"exit_code": None, "timed_out": False, "started_at": started, "finished_at": time.time(),
                "error": f"{type(e).__name__}: {clip(e, 140)}"}


def _download_summary(state: Dict[str, Any]) -> Dict[str, Any]:
    if not isinstance(state, dict):
        return {}
    keep = ("ok", "version", "arch", "filename", "file", "sha256", "bytes", "downloaded_at", "authenticode", "error", "code",
            "source", "download_source", "selected_version", "official_version", "official_download_unavailable",
            "official_error", "mirror_tag", "asset_name", "url", "reused", "warning")
    return {k: state[k] for k in keep if k in state}


def _auth_summary(auth: Dict[str, Any]) -> Dict[str, Any]:
    keep = ("ok", "verified", "status", "subject", "thumbprint", "status_message", "code", "reason", "error")
    return {k: auth[k] for k in keep if k in auth}


class QQManager:
    def __init__(
        self,
        home: Path,
        config: Dict[str, Any],
        *,
        pc_config_urls: Optional[List[str]] = None,
        downloader: Optional[Callable[..., Dict[str, Any]]] = None,
        authenticode_fn: Optional[Callable[[str], Dict[str, Any]]] = None,
        file_version_fn: Optional[Callable[[str], Dict[str, Any]]] = None,
        qq_pids_fn: Optional[Callable[[], List[int]]] = None,
        qq_processes_fn: Optional[Callable[[], List[Dict[str, Any]]]] = None,
        qq_search_paths: Optional[List[str]] = None,
        installer_runner: Optional[Callable[..., Dict[str, Any]]] = None,
        sha256_fn: Optional[Callable[[str], str]] = None,
        mirror_downloader: Optional[Callable[..., Dict[str, Any]]] = None,
        latest_ttl: float = 600.0,
    ):
        self.home = Path(home)
        self.config = config
        self.downloads_dir = self.home / "downloads"
        self.state_dir = self.home / "state"
        cfg_urls = config.get("pc_config_urls")
        self.pc_config_urls = tuple(pc_config_urls or cfg_urls or PC_CONFIG_URLS)
        self.downloader = downloader or stream_download
        self.authenticode_fn = authenticode_fn or verify_authenticode
        self.file_version_fn = file_version_fn or read_qq_version
        self.qq_pids_fn = qq_pids_fn or win_qr.qq_pids
        self.qq_processes_fn = qq_processes_fn or win_qr.qq_processes
        self.qq_search_paths = qq_search_paths
        self.installer_runner = installer_runner or run_silent_installer
        self.sha256_fn = sha256_fn or sha256_file
        self.mirror_downloader = mirror_downloader or stream_download
        self.latest_ttl = float(latest_ttl)
        self._mirror_cache: tuple = (0.0, "", {})
        self._mirror_error = ""
        self._latest_cache: Optional[Dict[str, Any]] = None
        self._latest_ts = 0.0
        self._latest_error = ""
        self._download_state_path = self.state_dir / "qq_download.json"
        self._install_state_path = self.state_dir / "qq_install.json"
        d = read_json(self._install_state_path, {})
        self._last_install: Dict[str, Any] = d if isinstance(d, dict) else {}

    def latest(self, force: bool = False) -> Dict[str, Any]:
        now = time.time()
        if not force and self._latest_cache and (now - self._latest_ts) < self.latest_ttl:
            return self._latest_cache
        res = fetch_pc_config(list(self.pc_config_urls), timeout=float(self.config.get("pc_config_timeout", 10.0)))
        if res.get("ok"):
            self._latest_cache = res
            self._latest_ts = now
            self._latest_error = ""
            return res
        self._latest_error = res.get("error", "")
        if self._latest_cache:
            out = dict(self._latest_cache)
            out["stale"] = True
            out["fetch_error"] = self._latest_error
            return out
        return res

    def latest_version(self, force: bool = False) -> str:
        res = self.latest(force=force)
        return str(res.get("version") or "") if res.get("ok") else ""

    def _pids(self) -> List[int]:
        try:
            return sorted(int(x) for x in (self.qq_pids_fn() or []))
        except Exception:
            return []

    def _detect(self) -> Dict[str, Any]:
        return detect_installed_qq(str(self.config.get("qq_path") or ""), file_version_fn=self.file_version_fn,
                                   search_paths=self.qq_search_paths)

    def _read_download_state(self) -> Dict[str, Any]:
        d = read_json(self._download_state_path, {})
        return d if isinstance(d, dict) else {}

    def _write_download_state(self, state: Dict[str, Any]) -> None:
        atomic_write_json(self._download_state_path, state, private=True)

    def _update_download_state(self, updates: Dict[str, Any]) -> Dict[str, Any]:
        state = self._read_download_state()
        state.update(updates)
        self._write_download_state(state)
        return state

    def _write_install_state(self, state: Dict[str, Any]) -> None:
        self._last_install = dict(state)
        atomic_write_json(self._install_state_path, state, private=True)

    def status(self) -> Dict[str, Any]:
        installed = self._detect()
        try:
            latest = self.latest(force=False)
        except Exception as e:
            latest = {"ok": False, "code": "qq_config_unavailable", "error": f"{type(e).__name__}: {clip(e, 120)}"}
        pids = self._pids()
        latest_ok = bool(latest.get("ok"))
        latest_version = str(latest.get("version") or "") if latest_ok else ""
        if latest_ok and installed["found"] and installed["version"]:
            update_available = not version_ge(installed["version"], latest_version)
        elif latest_ok and not installed["found"]:
            update_available = True
        else:
            update_available = False
        inst_state = self._last_install if isinstance(self._last_install, dict) else {}
        dl_state = self._read_download_state()
        dl_ok = bool(dl_state.get("ok"))
        download_source = str(dl_state.get("source") or dl_state.get("download_source") or "")
        selected_version = str(dl_state.get("selected_version") or dl_state.get("version") or "") if dl_ok else ""
        return {
            "ok": True,
            "installed": bool(installed["found"]),
            "path": installed["path"],
            "source": installed["source"],
            "version": installed["version"],
            "installed_version": installed["version"],
            "raw_version": installed["raw_version"],
            "version_error": installed["version_error"],
            "latest_version": latest_version,
            "latest_update_date": latest.get("update_date", "") if latest_ok else "",
            "latest": {"version": latest_version, "update_date": latest.get("update_date", ""), "urls": dict(latest.get("urls") or {})} if latest_ok else None,
            "latest_error": "" if latest_ok else str(latest.get("error") or ""),
            "latest_stale": bool(latest.get("stale")),
            "download_source": download_source,
            "selected_version": selected_version,
            "official_download_unavailable": bool(dl_state.get("official_download_unavailable")),
            "update_available": bool(update_available),
            "running": bool(pids),
            "qq_pids": pids,
            "download": _download_summary(dl_state),
            "last_install": {k: inst_state.get(k) for k in ("ok", "exit_code", "timed_out", "detected_installed", "detected_version", "exe_filename", "finished_at", "error", "code") if k in inst_state},
            "note": "本桥只读检测 QQ，不会启动/关闭/注入任何 QQ 进程；安装仅在无 QQ 运行时自动进行。",
        }

    # ------------------------------------------------------------ mirror fallback
    def _fetch_mirror_release(self, force: bool = False) -> Dict[str, Any]:
        url = str(self.config.get("mirror_release_url") or QQ_MIRROR_RELEASE_URL)
        now = time.time()
        ts, cached_url, cached = self._mirror_cache
        if not force and cached and cached_url == url and (now - ts) < self.latest_ttl:
            return cached
        try:
            req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "application/vnd.github+json"})
            with urllib.request.urlopen(req, timeout=float(self.config.get("mirror_timeout", 8.0))) as r:
                meta = json.loads(r.read(8 * 1024 * 1024).decode("utf-8", errors="replace"))
            if not isinstance(meta, dict) or not isinstance(meta.get("assets"), list):
                raise ValueError("release JSON 缺少 assets")
            out = {"ok": True, "tag": str(meta.get("tag_name") or ""), "assets": meta.get("assets"), "source_url": url}
            self._mirror_cache = (now, url, out)
            self._mirror_error = ""
            return out
        except Exception as e:
            self._mirror_error = f"GitHub 镜像 release 获取失败：{type(e).__name__}: {redact_text(str(e), 120)}"
            return {"ok": False, "code": "qq_mirror_unavailable", "error": self._mirror_error, "source_url": url}

    def _download_from_mirror(
        self,
        *,
        official_version: str,
        preferred: str,
        force: bool,
        progress_cb: Optional[Callable[[int, int], None]],
        official_error: str,
    ) -> Dict[str, Any]:
        """Fallback to Rodert/qq-versions latest release: select official version if present
        else highest mirror version; verify SHA256SUMS strictly; record source/version/file/url/sha256."""
        base = {"ok": False, "official_download_unavailable": True, "official_error": clip(official_error, 200),
                "official_version": official_version, "source": "mirror", "download_source": "mirror"}
        if not bool(self.config.get("mirror_fallback", True)):
            return {**base, "code": "official_download_unavailable", "source": "none", "download_source": "none",
                    "error": f"官方下载不可用且镜像回退已禁用（mirror_fallback=false）：{clip(official_error, 140)}"}
        rel = self._fetch_mirror_release()
        if not rel.get("ok"):
            return {**base, "code": "qq_mirror_unavailable", "source": "none", "download_source": "none",
                    "mirror_error": rel.get("error", ""),
                    "error": f"官方下载不可用（{clip(official_error, 120)}），且镜像不可用：{rel.get('error', '')}"}
        sel = select_mirror_asset(rel, official_version, preferred)
        if not sel.get("ok"):
            return {**base, "code": str(sel.get("code") or "qq_mirror_asset_missing"), "mirror_error": str(sel.get("error") or ""),
                    "error": f"官方下载不可用，且镜像无可用资产：{sel.get('error', '')}"}
        chosen = sel["chosen"]
        sums = sel.get("sums")
        tag = str(sel.get("mirror_tag") or "")
        if not sums:
            return {**base, "code": "qq_mirror_sums_missing", "mirror_error": "镜像 release 缺少 SHA256SUMS.txt",
                    "error": "官方下载不可用，且镜像缺少 SHA256SUMS.txt（拒绝未校验的安装包）", "mirror_tag": tag}
        mirror_dir = self.downloads_dir / "mirror"
        mirror_dir.mkdir(parents=True, exist_ok=True)
        sums_path = mirror_dir / "SHA256SUMS.txt"
        try:
            self.mirror_downloader(str(sums["url"]), str(sums_path), headers={"User-Agent": UA, "Accept": "application/octet-stream"},
                                   chunk_size=65536, socket_timeout=float(self.config.get("qq_socket_timeout", 30.0)),
                                   total_timeout=60.0, retries=1, min_bytes=1)
        except Exception as e:
            return {**base, "code": "qq_mirror_sums_missing", "mirror_error": redact_text(f"{type(e).__name__}: {e}", 160),
                    "error": f"官方下载不可用，且镜像 SHA256SUMS.txt 下载失败：{redact_text(str(e), 120)}", "mirror_tag": tag}
        sums_text = sums_path.read_text(encoding="utf-8", errors="replace")
        selected = str(chosen["version"])
        selected_arch = str(chosen["arch"])
        safe_ver = _SAFE_VERSION_RE.sub("_", selected)[:40] or "unknown"
        filename = f"QQ_{safe_ver}_win-{selected_arch}.exe"
        dest = self.downloads_dir / filename
        reused = False
        if not force and dest.is_file():
            try:
                verify_sums_text(dest, sums_text, str(chosen["name"]))
                reused = True
            except Exception:
                reused = False
        if not reused:
            try:
                info = self.mirror_downloader(str(chosen["url"]), str(dest),
                                              headers={"User-Agent": UA, "Accept": "application/octet-stream"},
                                              progress_cb=progress_cb, chunk_size=65536,
                                              socket_timeout=float(self.config.get("qq_socket_timeout", 30.0)),
                                              total_timeout=float(self.config.get("qq_download_timeout", 900.0)),
                                              retries=int(self.config.get("qq_retries", 2)),
                                              min_bytes=int(self.config.get("qq_min_bytes", 1024 * 1024)))
            except Exception as e:
                msg = redact_text(f"{type(e).__name__}: {e}", 200)
                return {**base, "code": "qq_mirror_download_failed", "mirror_error": msg, "mirror_tag": tag,
                        "selected_version": selected, "arch": selected_arch,
                        "error": f"官方下载不可用，镜像 {chosen['name']} 下载也失败：{msg}"}
        try:
            sha = verify_sums_text(dest, sums_text, str(chosen["name"]))
        except ValueError as e:
            return {**base, "code": "qq_mirror_checksum_failed", "mirror_error": str(e), "mirror_tag": tag,
                    "selected_version": selected, "arch": selected_arch,
                    "error": f"官方下载不可用；镜像 {chosen['name']} SHA256 校验失败（已删除文件）：{e}"}
        warning = (f"官方下载不可用（{clip(official_error, 120)}）；已回退 GitHub 镜像 {tag}，"
                   f"选择 {chosen['name']}（version={selected}"
                   + ("，与官方最新一致" if sel.get("matches_official") else f"，低于官方最新 {official_version or '未知'}") + "）。仍将执行 Authenticode 校验。")
        state = {
            "ok": True, "source": "mirror", "download_source": "mirror",
            "version": selected, "selected_version": selected, "official_version": official_version,
            "official_download_unavailable": True, "official_error": clip(official_error, 200),
            "mirror_tag": tag, "asset_name": str(chosen["name"]), "file": filename, "filename": filename,
            "arch": selected_arch, "url": str(chosen["url"]), "path": str(dest),
            "bytes": int((info or {}).get("bytes") or dest.stat().st_size) if not reused else int(dest.stat().st_size),
            "attempts": 1 if reused else int((info or {}).get("attempts") or 1),
            "sha256": sha, "downloaded_at": time.time(), "sums_url": str(sums["url"]), "warning": warning,
        }
        self._write_download_state(state)
        return {**state, "reused": reused, "latest_version": official_version, "state_file": str(self._download_state_path)}

    def download_qq(
        self,
        latest: Optional[Dict[str, Any]] = None,
        arch: Optional[str] = None,
        force: bool = False,
        progress_cb: Optional[Callable[[int, int], None]] = None,
    ) -> Dict[str, Any]:
        latest = latest if latest is not None else self.latest(force=force)
        if not latest.get("ok"):
            return {"ok": False, "code": str(latest.get("code") or "qq_config_unavailable"), "error": str(latest.get("error") or "无法获取官方 QQ 版本配置")}
        version = str(latest.get("version") or "")
        if not version:
            return {"ok": False, "code": "pc_config_invalid", "error": "官方配置缺少版本号"}
        preferred = str(arch or self.config.get("qq_arch") or "auto").lower()
        picked = choose_download(latest, preferred)
        if not picked:
            mirror = self._download_from_mirror(official_version=version, preferred=preferred, force=force, progress_cb=progress_cb,
                                                official_error=f"官方配置无可用下载地址（arch={preferred}）")
            if mirror.get("ok"):
                return mirror
            return {"ok": False, "code": "qq_download_url_missing", "official_download_unavailable": True,
                    "error": f"官方配置无可用下载地址（arch={preferred}）；镜像回退失败：{mirror.get('error', '')}",
                    "mirror_error": mirror.get("error", "")}
        chosen_arch, url = picked["arch"], picked["url"]
        safe_ver = _SAFE_VERSION_RE.sub("_", version)[:40] or "unknown"
        filename = f"QQ_{safe_ver}_win-{chosen_arch}.exe"
        self.downloads_dir.mkdir(parents=True, exist_ok=True)
        dest = self.downloads_dir / filename
        prior = self._read_download_state()
        if not force and dest.is_file() and prior.get("ok") and prior.get("version") == version and prior.get("arch") == chosen_arch and prior.get("url") == url and prior.get("sha256"):
            try:
                if self.sha256_fn(str(dest)) == prior["sha256"]:
                    src = str(prior.get("source") or "official")
                    return {**prior, "ok": True, "reused": True, "path": str(dest), "filename": filename, "file": filename,
                            "version": version, "selected_version": version, "official_version": version,
                            "latest_version": version, "arch": chosen_arch, "source": src, "download_source": src,
                            "official_download_unavailable": False, "state_file": str(self._download_state_path)}
            except Exception:
                pass
        try:
            info = self.downloader(
                url, str(dest),
                headers={"User-Agent": UA, "Accept": "application/octet-stream"},
                progress_cb=progress_cb, chunk_size=65536,
                socket_timeout=float(self.config.get("qq_socket_timeout", 30.0)),
                total_timeout=float(self.config.get("qq_download_timeout", 900.0)),
                retries=int(self.config.get("qq_retries", 2)),
                min_bytes=int(self.config.get("qq_min_bytes", 1024 * 1024)),
            )
        except Exception as e:
            official_err = redact_text(f"{type(e).__name__}: {e}", 200)
            mirror = self._download_from_mirror(official_version=version, preferred=preferred, force=force,
                                                progress_cb=progress_cb, official_error=official_err)
            if mirror.get("ok"):
                return mirror
            mirror_code = str(mirror.get("code") or "")
            fail_code = mirror_code if mirror_code and mirror_code != "official_download_unavailable" else "qq_download_failed"
            self._write_download_state({
                "ok": False, "code": fail_code,
                "error": f"官方下载失败（{official_err}），镜像回退失败（{mirror.get('error', '')}）",
                "version": version, "official_version": version, "source": "none", "download_source": "none",
                "official_download_unavailable": True, "official_error": official_err,
                "mirror_error": mirror.get("error", ""), "mirror_code": mirror_code,
                "arch": chosen_arch, "url": url, "failed_at": time.time(),
            })
            return {"ok": False, "code": fail_code,
                    "error": f"下载官方 QQ 安装包失败（{official_err}），GitHub 镜像回退也失败（{mirror.get('error', '')}）",
                    "version": version, "latest_version": version, "arch": chosen_arch,
                    "official_download_unavailable": True, "official_error": official_err,
                    "mirror_error": mirror.get("error", ""), "mirror_code": mirror_code,
                    "downloaded": False, "partial_discarded": True}
        try:
            sha = self.sha256_fn(str(dest))
        except Exception as e:
            return {"ok": False, "code": "qq_download_failed", "error": f"计算 sha256 失败：{type(e).__name__}", "version": version, "arch": chosen_arch}
        state = {
            "ok": True, "source": "official", "download_source": "official",
            "version": version, "selected_version": version, "official_version": version,
            "official_download_unavailable": False, "official_error": "",
            "arch": chosen_arch, "url": url, "filename": filename, "file": filename,
            "path": str(dest), "bytes": int((info or {}).get("bytes") or dest.stat().st_size),
            "attempts": int((info or {}).get("attempts") or 1), "sha256": sha,
            "downloaded_at": time.time(), "source_url": str(latest.get("source_url") or ""),
        }
        self._write_download_state(state)
        return {**state, "reused": False, "latest_version": version, "state_file": str(self._download_state_path)}

    def verify_qq_signature(self, path: os.PathLike | str) -> Dict[str, Any]:
        try:
            res = self.authenticode_fn(str(path))
        except Exception as e:
            res = {"ok": False, "verified": False, "code": "authenticode_unavailable", "status": "", "subject": "", "error": f"Authenticode 校验不可用：{type(e).__name__}: {clip(e, 120)}"}
        if not isinstance(res, dict):
            res = {"ok": False, "verified": False, "code": "authenticode_unavailable", "status": "", "subject": "", "error": "校验结果格式异常"}
        ok = bool(res.get("ok") is True and res.get("verified", True))
        out = dict(res)
        out["ok"] = ok
        out["verified"] = ok
        if not ok:
            out["code"] = "authenticode_unavailable" if str(res.get("code") or "") == "authenticode_unavailable" else "qq_signature_invalid"
            out.setdefault("error", "Authenticode 校验失败")
        else:
            out["code"] = ""
            out["error"] = ""
        return out

    def _install_and_verify(self, exe_path: Path, latest_version: str, timeout: Optional[float] = None) -> Dict[str, Any]:
        t = float(timeout if timeout is not None else self.config.get("qq_install_timeout", 900.0))
        res = self.installer_runner(str(exe_path), timeout=t)
        if not isinstance(res, dict):
            res = {"exit_code": None, "timed_out": False, "error": "安装器结果格式异常"}
        exit_code = res.get("exit_code")
        timed_out = bool(res.get("timed_out"))
        if timed_out:
            code, err = "qq_install_timeout", str(res.get("error") or f"安装器超过 {int(t)}s 未结束")
        elif exit_code != 0:
            code, err = "qq_install_failed", str(res.get("error") or f"安装器返回码 {exit_code}")
        else:
            code, err = "", ""
        state: Dict[str, Any] = {
            "ok": False, "exit_code": exit_code, "timed_out": timed_out, "exe_filename": exe_path.name,
            "latest_version": latest_version, "started_at": res.get("started_at") or time.time(),
            "finished_at": res.get("finished_at") or time.time(), "error": clip(err, 200), "code": code,
        }
        self._write_install_state(state)
        if code:
            return {"ok": False, "code": code, "error": err, "exit_code": exit_code, "timed_out": timed_out,
                    "installed": False, "installed_version": "", "path": "", "finished_at": state["finished_at"]}
        after = self._detect()
        not_effective = bool(after["found"] and after["version"] and latest_version and not version_ge(after["version"], latest_version))
        ok = bool(after["found"]) and not not_effective
        if ok:
            code, err = "", ""
        elif not_effective:
            code = "qq_install_not_effective"
            err = f"安装器返回 0，但重检测到 QQ 仍为 {after['version']}（目标 {latest_version}），安装可能未生效"
        else:
            code = "qq_install_not_detected"
            err = "安装器返回 0 但未在配置/注册表/常见路径检测到 QQ.exe；请手动打开 QQ 确认安装位置"
        state.update({
            "ok": ok, "detected_installed": bool(after["found"]),
            "detected_version": after["version"], "detected_path": after["path"],
            "code": code, "error": err, "finished_at": time.time(),
        })
        self._write_install_state(state)
        if not ok:
            return {"ok": False, "code": code, "error": err, "exit_code": exit_code,
                    "timed_out": False, "installed": bool(after["found"]), "installed_version": after["version"],
                    "path": after["path"], "finished_at": state["finished_at"]}
        return {"ok": True, "code": "", "error": "", "exit_code": exit_code, "timed_out": False,
                "installed": True, "installed_version": after["version"], "path": after["path"], "finished_at": state["finished_at"]}

    def ensure_qq(
        self,
        *,
        force: bool = False,
        download_only: bool = False,
        no_install: bool = False,
        force_install: bool = False,
        arch: Optional[str] = None,
        allow_unverified: Optional[bool] = None,
        latest: Optional[Dict[str, Any]] = None,
        progress_cb: Optional[Callable[[int, int], None]] = None,
    ) -> Dict[str, Any]:
        installed = self._detect()
        pids = self._pids()
        running = bool(pids)
        latest = latest if latest is not None else self.latest(force=force)
        base = {
            "installed": bool(installed["found"]), "installed_version": installed["version"],
            "installed_path": installed["path"], "source": installed["source"],
            "qq_running": running, "qq_pids": pids,
        }
        if not latest.get("ok"):
            return {**base, "ok": False, "code": str(latest.get("code") or "qq_config_unavailable"),
                    "error": str(latest.get("error") or "无法获取官方 QQ 最新版本配置"),
                    "action": "latest_unavailable", "downloaded": False, "pending_install": False}
        latest_version = str(latest.get("version") or "")
        needs = force or (not installed["found"]) or (not installed["version"]) or (not version_ge(installed["version"], latest_version))
        if not needs:
            return {**base, "ok": True, "action": "up_to_date", "latest_version": latest_version,
                    "downloaded": False, "download_needed": False, "pending_install": False,
                    "message": f"已安装 QQ {installed['version']} >= 最新 {latest_version}，不下载。"}

        dl = self.download_qq(latest=latest, arch=arch, force=force, progress_cb=progress_cb)
        dl_summary = _download_summary(dl)
        if not dl.get("ok"):
            return {**base, "ok": False, "code": str(dl.get("code") or "qq_download_failed"),
                    "error": str(dl.get("error") or "下载失败"), "action": "download_failed",
                    "latest_version": latest_version, "downloaded": False, "download": dl_summary,
                    "official_download_unavailable": bool(dl.get("official_download_unavailable")),
                    "official_error": str(dl.get("official_error") or ""),
                    "mirror_error": str(dl.get("mirror_error") or ""),
                    "mirror_code": str(dl.get("mirror_code") or ""), "pending_install": False}
        source = str(dl.get("source") or dl.get("download_source") or "official")
        selected_version = str(dl.get("selected_version") or dl.get("version") or latest_version)
        official_unavailable = bool(dl.get("official_download_unavailable"))
        exe_path = Path(dl["path"])
        auth = self.verify_qq_signature(exe_path)
        auth_sum = _auth_summary(auth)
        self._update_download_state({"authenticode": auth_sum})
        allow = bool(self.config.get("allow_unverified_install", False)) if allow_unverified is None else bool(allow_unverified)
        mirror_warning = str(dl.get("warning") or "") if (source == "mirror" and official_unavailable) else ""
        common = {
            **base, "latest_version": latest_version, "selected_version": selected_version,
            "download_source": source, "official_download_unavailable": official_unavailable,
            "official_error": str(dl.get("official_error") or "") if official_unavailable else "",
            "downloaded": True, "downloaded_path": str(exe_path),
            "download": {**_download_summary({**self._read_download_state(), **dl}), "authenticode": auth_sum},
            "authenticode": auth_sum, "pending_install": False, "warning": mirror_warning,
        }
        if not auth["ok"] and not allow:
            return {**common, "ok": False, "code": "qq_signature_invalid",
                    "reason": auth.get("reason") or auth.get("code") or "authenticode_failed",
                    "error": f"拒绝自动安装：{auth.get('error') or 'Authenticode 校验失败/不可用'}（已保留下载文件）",
                    "action": "signature_rejected",
                    "hint": "已保留下载文件但不自动安装。请确认来源；仅在你明确承担风险时设置 allow_unverified_install=true（不推荐）。"}
        unverified = (not auth["ok"]) and allow
        if download_only or no_install:
            return {**common, "ok": True, "action": "downloaded", "install_skipped": True,
                    "reason": "download_only" if download_only else "no_install",
                    "unverified_download": unverified,
                    "message": f"仅下载并完成校验（目标 {selected_version}，来源 {source}），未执行安装（--download-only/--no-install）。"}
        # Never silently install a mirror build that is not newer than what is already installed.
        if (not force) and installed["found"] and installed["version"] and version_ge(installed["version"], selected_version):
            msg = (f"官方最新 {latest_version} 下载不可用；镜像选择 {selected_version} 不高于已安装 {installed['version']}，未执行安装。"
                   if source == "mirror" and official_unavailable
                   else f"已安装 {installed['version']} >= 目标 {selected_version}，未执行安装。")
            return {**common, "ok": True, "action": "up_to_date", "install_skipped": True,
                    "reason": "selected_not_newer", "pending_install": False, "message": msg}
        if running and not force_install:
            return {**common, "ok": True, "action": "pending_install", "pending_install": True,
                    "reason": "qq_running", "unverified_download": unverified,
                    "hint": "检测到 QQ 正在运行：已下载并校验安装包，但不会自动安装/关闭/结束 QQ。请先自行退出 QQ，再运行 ensure 或 install（或显式传 --force-install 尝试静默覆盖安装）。",
                    "message": f"QQ 正在运行，安装已暂缓（pending_install；目标 {selected_version}）。"}
        inst = self._install_and_verify(exe_path, selected_version)
        warn_parts = []
        if mirror_warning:
            warn_parts.append(mirror_warning)
        if running and force_install:
            warn_parts.append("检测到 QQ 运行中仍按显式 --force-install 尝试静默安装；未结束/关闭任何 QQ 进程")
        out = {
            **common, "ok": bool(inst.get("ok")), "action": "installed",
            "installed": bool(inst.get("installed")), "installed_version": inst.get("installed_version", ""),
            "installed_path": inst.get("path", ""), "install_exit_code": inst.get("exit_code"),
            "install": {k: inst.get(k) for k in ("ok", "exit_code", "timed_out", "installed", "installed_version", "path", "code", "error", "finished_at")},
            "unverified_install": unverified,
            "force_install_while_running": bool(running and force_install),
            "warning": "；".join(warn_parts),
            "pending_install": False,
        }
        if not out["ok"]:
            out["code"] = str(inst.get("code") or "qq_install_failed")
            out["error"] = str(inst.get("error") or "QQ 安装失败")
            out["hint"] = "安装失败、未检测到新版本或重检测版本未变化；可查看状态与 logs，不会关闭/结束 QQ。"
        else:
            out["message"] = f"已静默安装 QQ {out.get('installed_version') or selected_version}（仅当无 QQ 运行时自动执行；来源 {source}）。"
        return out
