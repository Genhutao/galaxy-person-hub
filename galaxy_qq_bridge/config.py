"""Bridge configuration, home resolution and private file helpers."""
from __future__ import annotations

import os
from pathlib import Path
from typing import Any, Dict, Optional

from .compat import BridgeError, atomic_write_json, read_json

DEFAULT_PORT = 18095
DEFAULT_HOST = "127.0.0.1"
DEFAULT_INGEST_URL = "http://127.0.0.1:18094/qq/onebot"
DEFAULT_HUB_URL = "http://127.0.0.1:18093"
DEFAULT_ONEBOT_HTTP_PORT = 13010
DEFAULT_ONEBOT_WS_PORT = 13011
DEFAULT_WEBUI_PORT = 15099
DEFAULT_QQ_ARCH = "auto"
DEFAULT_QQ_DOWNLOAD_TIMEOUT = 900.0
DEFAULT_NERONET_DOWNLOAD_TIMEOUT = 180.0

# Only loopback services are ever contacted by this bridge.
LOOPBACK_HOSTS = {"127.0.0.1", "localhost", "::1", "[::1]"}


def is_loopback_host(host: str) -> bool:
    h = str(host or "").strip().lower()
    return h in LOOPBACK_HOSTS


def resolve_home(cli_home: Optional[str] = None) -> Path:
    raw = cli_home or os.environ.get("QQ_BRIDGE_HOME") or ""
    if raw:
        return Path(raw).expanduser().resolve()
    return (Path.home() / ".galaxy-qq-bridge").resolve()


def default_config(home: Path) -> Dict[str, Any]:
    return {
        "host": DEFAULT_HOST,
        "port": DEFAULT_PORT,
        "admin_key": "",
        "qq_path": "",
        "qq_arch": DEFAULT_QQ_ARCH,
        "allow_unverified_install": False,
        "allow_port_conflict": False,
        "node_path": "",
        "neronet_dir": str(home / "neronet"),
        "ingest_url": DEFAULT_INGEST_URL,
        "hub_url": DEFAULT_HUB_URL,
        "onebot_http_port": DEFAULT_ONEBOT_HTTP_PORT,
        "onebot_ws_port": DEFAULT_ONEBOT_WS_PORT,
        "webui_port": DEFAULT_WEBUI_PORT,
        "onebot_post_url": "",
        "onebot_post_token": "",
        "default_admin_pid": None,
        "qq_download_timeout": DEFAULT_QQ_DOWNLOAD_TIMEOUT,
        "qq_socket_timeout": 30.0,
        "qq_retries": 2,
        "qq_min_bytes": 1024 * 1024,
        "mirror_fallback": True,
        "mirror_release_url": "https://api.github.com/repos/Rodert/qq-versions/releases/latest",
        "mirror_timeout": 8.0,
        "neronet_download_timeout": DEFAULT_NERONET_DOWNLOAD_TIMEOUT,
        "forward_timeout": 5.0,
        "forward_retries": 1,
        "github_timeout": 6.0,
    }


def _resolve_rel(home: Path, value: str) -> str:
    p = Path(str(value))
    if not p.is_absolute():
        p = home / p
    return str(p)


def load_config(home: Path, overrides: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
    cfg = default_config(home)
    p = home / "config.json"
    if p.exists():
        raw = read_json(p, None)
        if not isinstance(raw, dict):
            raise BridgeError("config_invalid", f"配置文件不是合法 JSON 对象：{p}")
        for k, v in raw.items():
            cfg[str(k)] = v
    if overrides:
        for k, v in overrides.items():
            if v is not None:
                cfg[str(k)] = v
    # normalize / validate
    cfg["port"] = int(cfg.get("port", DEFAULT_PORT))
    for k in ("onebot_http_port", "onebot_ws_port", "webui_port"):
        cfg[k] = int(cfg.get(k))
    if cfg["port"] < 0 or cfg["port"] > 65535:
        raise BridgeError("config_invalid", "port 超出范围")
    for k in ("onebot_http_port", "onebot_ws_port", "webui_port"):
        if not (1 <= cfg[k] <= 65535):
            raise BridgeError("config_invalid", f"{k} 超出范围")
    cfg["neronet_dir"] = _resolve_rel(home, str(cfg.get("neronet_dir") or (home / "neronet")))
    if str(cfg.get("qq_path") or "").strip():
        cfg["qq_path"] = _resolve_rel(home, str(cfg["qq_path"]).strip().strip('"'))
    else:
        cfg["qq_path"] = ""
    if str(cfg.get("node_path") or "").strip():
        cfg["node_path"] = _resolve_rel(home, str(cfg["node_path"]).strip().strip('"'))
    else:
        cfg["node_path"] = ""
    cfg["qq_arch"] = str(cfg.get("qq_arch") or "auto").lower()
    if not cfg.get("onebot_post_url"):
        cfg["onebot_post_url"] = f"http://127.0.0.1:{cfg['port']}/onebot"
    return cfg


def admin_key(cfg: Dict[str, Any]) -> str:
    return str(cfg.get("admin_key") or os.environ.get("QQ_BRIDGE_ADMIN_KEY") or "")


def onebot_post_token(cfg: Dict[str, Any]) -> str:
    return str(cfg.get("onebot_post_token") or os.environ.get("QQ_BRIDGE_ONEBOT_POST_TOKEN") or "")


def mask_config(cfg: Dict[str, Any]) -> Dict[str, Any]:
    out = dict(cfg)
    for secret in ("admin_key", "onebot_post_token"):
        val = str(out.get(secret) or "")
        out[secret] = "***" if val else ""
    return out


def ensure_home_dirs(home: Path) -> None:
    for sub in ("", "downloads", "state", "logs", "neronet"):
        d = home / sub if sub else home
        d.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(d, 0o700)
        except OSError:
            pass


def save_config(home: Path, cfg: Dict[str, Any]) -> None:
    """Persist config (used only by explicit tooling/tests; serve does not rewrite config)."""
    base = default_config(home)
    keep = {k: cfg[k] for k in base if k in cfg}
    for k in ("admin_key", "onebot_post_token", "qq_path", "node_path", "neronet_dir", "onebot_post_url"):
        if k in cfg:
            keep[k] = cfg[k]
    atomic_write_json(home / "config.json", keep, private=True)
