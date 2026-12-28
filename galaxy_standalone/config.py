"""Configuration, provider catalog, key resolution and Hub sync.

Security notes
--------------
* ``config.json`` is written with mode 0600 (POSIX) and best-effort ACL tightening
  on Windows.  Literal ``api_key`` values may be stored there, but are **never**
  returned by GET endpoints, logged, or placed in sync payloads to the Hub.
* Key resolution priority: literal config ``api_key`` > env ``api_key_env`` >
  optional ``GALAXY_UPSTREAM_API_KEY`` fallback.
* Child processes receive ``GALAXY_PROVIDER_<ID>_KEY`` (id uppercased, any
  non-alphanumeric character -> ``_``) and ``GALAXY_UPSTREAM_*`` for the main
  provider/model.  The Hub catalog stores only ``api_key_env`` (never a literal
  key); for literal keys we submit ``GALAXY_PROVIDER_<ID>_KEY`` as the env name.
"""

from __future__ import annotations

import copy
import getpass
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import urllib.error
from pathlib import Path
from typing import Any, Iterable, Optional

from . import __version__
from .errors import ConfigError, StandaloneError
from .net import NetError, request_json

VERSION = __version__

PROVIDER_ID_RE = re.compile(r"^[A-Za-z0-9_.-]{1,40}$")
ENV_NAME_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
SECRET_KEY_RE = re.compile(r"(^|_)(KEY|TOKEN|SECRET|PASSWORD|PASSWD)$", re.IGNORECASE)

DEFAULT_HUB_ENV = {
    "GALAXY_MEMORY_MAINTENANCE": "1",
    "GALAXY_KB_HYBRID": "1",
    "GALAXY_KB_VECTORS": "0",
    "GALAXY_EMBED_PROVIDER": "hash",
    "GALAXY_CONTEXT_TIERS": "1",
    "GALAXY_CORE_AUTO_APPROVAL": "1",
    "GALAXY_MIND_STATE": "1",
    "GALAXY_MAINT_AGENTS": "1",
    "GALAXY_AGENT_AUTORUN": "1",
    "GALAXY_WEATHER_ENABLED": "1",
}

DEFAULT_PROVIDERS = [
    {
        "id": "deepseek",
        "display_name": "DeepSeek",
        "base_url": "https://api.deepseek.com/v1",
        "api_key_env": "DEEPSEEK_API_KEY",
        "models": [
            {"id": "deepseek-flash", "reasoning_efforts": ["off", "low", "high", "max"]},
            {"id": "deepseek-chat"},
        ],
    }
]

DEFAULT_CONFIG: dict = {
    "hub": {
        "url": "http://127.0.0.1:18093",
        "port": 18093,
        "exe": "",
        "api_key_env": "GALAXY_PLUGIN_API_KEY",
    },
    "phone_runtime": {
        "enabled": True,
        "url": "http://127.0.0.1:18094",
        "port": 18094,
        "package_root": "",
        "python": "",
        "whisper_model": "tiny",
    },
    "qq_bridge": {
        "enabled": True,
        "url": "http://127.0.0.1:18095",
        "port": 18095,
        "package_root": "",
        "auto_prepare": False,
        "ingest_url": "http://127.0.0.1:18094/qq/onebot",
        "onebot_port": 13010,
        "webui_port": 15099,
        "qq_path": "",
        "node_path": "",
    },
    "gateway": {
        "host": "127.0.0.1",
        "port": 18096,
        "api_key_env": "GALAXY_STANDALONE_GATEWAY_KEY",
        "allow_local_admin": True,
    },
    "ui": {
        "enabled": True,
        "dir": "",
    },
    "providers": DEFAULT_PROVIDERS,
    "main": {
        "provider": "deepseek",
        "model": "deepseek-flash",
        "reasoning_effort": "low",
        "fallbacks": [],
    },
    "agents": {
        "planner": {"provider": "deepseek", "model": "deepseek-flash", "reasoning_effort": "low"},
    },
    "max_rounds": 4,
    "maintenance_turn_timeout_sec": 120,
    "history_turns": 6,
    "hub_env": DEFAULT_HUB_ENV,
    # Additive tuning knobs (not required by the contract; safe defaults).
    "llm": {
        "timeout_sec": 90,
        "retries": 2,
        "retry_backoff_sec": 0.5,
        "stream": False,
    },
    "prepare_timeout_sec": 30,
    "observe_timeout_sec": 5,
}

CONFIG_KEYS = tuple(DEFAULT_CONFIG.keys())

# Non-secret meta keys that masked configs add back; stripped when applying patches.
_MASK_META_KEYS = ("api_key_configured", "key_source", "local_no_key")


# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------


def package_root() -> Path:
    """Directory that contains the ``galaxy_standalone`` package.

    In a source checkout this is the repository root; in the extracted zip it is
    the zip root (which also contains ``bin/``, ``galaxy_plugin/`` etc.).
    """
    return Path(__file__).resolve().parent.parent


def default_home(env: Optional[dict] = None) -> Path:
    env = os.environ if env is None else env
    raw = str(env.get("GALAXY_STANDALONE_HOME") or "").strip()
    if raw:
        return Path(raw).expanduser().resolve()
    if os.name == "nt":
        base = str(env.get("LOCALAPPDATA") or "").strip()
        if not base:
            base = str(Path.home() / "AppData" / "Local")
        return (Path(base) / "GalaxyPerson" / "standalone").resolve()
    base = str(env.get("XDG_DATA_HOME") or "").strip() or str(Path.home() / ".local" / "share")
    return (Path(base) / "galaxy-person" / "standalone").resolve()


def get_home(explicit: Optional[str] = None, env: Optional[dict] = None) -> Path:
    if explicit:
        return Path(str(explicit)).expanduser().resolve()
    return default_home(env)


def data_dirs(home: Path) -> dict:
    home = Path(home)
    return {
        "home": home,
        "config": home / "config.json",
        "data": home / "data",
        "hub": home / "data" / "hub",
        "phone": home / "data" / "phone-runtime",
        "qq": home / "data" / "qq-bridge",
        "logs": home / "logs",
        "run": home / "run",
        "state": home / "run" / "state.json",
        "bin": home / "bin",
    }


# ---------------------------------------------------------------------------
# File helpers (0600)
# ---------------------------------------------------------------------------


def _harden_file(path: Path) -> None:
    """Best-effort owner-only permissions for secrets/config files."""
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass
    if os.name == "nt":
        # Windows chmod only toggles the read-only bit; tighten the DACL with
        # icacls when available.  Failure is non-fatal (user profile ACL still applies).
        try:
            user = os.environ.get("USERNAME") or getpass.getuser()
            if not user:
                return
            creation = getattr(subprocess, "CREATE_NO_WINDOW", 0)
            subprocess.run(
                ["icacls", str(path), "/inheritance:r", "/grant:r", f"{user}:F"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=5,
                check=False,
                creationflags=creation,
            )
        except Exception:
            pass


def write_secure_json(path: Path, data: Any) -> None:
    """Atomically write UTF-8 JSON with 0600 permissions (tmp file + replace)."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    payload = json.dumps(data, ensure_ascii=False, indent=2) + "\n"
    try:
        flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC
        if hasattr(os, "O_BINARY"):
            flags |= os.O_BINARY
        fd = os.open(str(tmp), flags, 0o600)
        try:
            os.write(fd, payload.encode("utf-8"))
            try:
                os.fsync(fd)
            except OSError:
                pass
        finally:
            os.close(fd)
        _harden_file(tmp)
        os.replace(str(tmp), str(path))
        _harden_file(path)
    finally:
        try:
            if tmp.exists():
                tmp.unlink()
        except OSError:
            pass


# ---------------------------------------------------------------------------
# Normalization / validation
# ---------------------------------------------------------------------------


def deep_merge(base: Any, patch: Any) -> Any:
    """Recursively merge dicts; lists and scalars are replaced by a copy."""
    if isinstance(base, dict) and isinstance(patch, dict):
        # Deep-copy base so callers never share nested objects with DEFAULT_CONFIG.
        out = {key: copy.deepcopy(value) for key, value in base.items()}
        for key, value in patch.items():
            if key in out and isinstance(out[key], dict) and isinstance(value, dict):
                out[key] = deep_merge(out[key], value)
            else:
                out[key] = copy.deepcopy(value)
        return out
    return copy.deepcopy(patch)


def normalize_models(models: Any) -> list:
    out: list = []
    if not isinstance(models, list):
        return out
    for item in models:
        if isinstance(item, str):
            mid = item.strip()
            if mid:
                out.append({"id": mid})
        elif isinstance(item, dict):
            mid = str(item.get("id") or item.get("model") or "").strip()
            if not mid:
                continue
            entry: dict = {"id": mid}
            efforts = item.get("reasoning_efforts")
            if isinstance(efforts, list):
                clean = [str(x).strip() for x in efforts if str(x).strip()]
                if clean:
                    entry["reasoning_efforts"] = clean
            default_effort = str(item.get("default_effort") or "").strip()
            if default_effort and "reasoning_efforts" in entry:
                if default_effort not in entry["reasoning_efforts"]:
                    entry["reasoning_efforts"].append(default_effort)
                entry["default_effort"] = default_effort
            out.append(entry)
    return out


def normalize_provider(raw: Any) -> Optional[dict]:
    if not isinstance(raw, dict):
        return None
    pid = str(raw.get("id") or "").strip()
    if not pid:
        return None
    entry: dict = {"id": pid}
    entry["display_name"] = str(raw.get("display_name") or pid).strip() or pid
    entry["base_url"] = str(raw.get("base_url") or "").strip()
    entry["api_key_env"] = str(raw.get("api_key_env") or "").strip()
    literal = raw.get("api_key")
    if isinstance(literal, str) and literal.strip() and literal.strip() != "***":
        entry["api_key"] = literal.strip()
    entry["models"] = normalize_models(raw.get("models"))
    return entry


def normalize_config(raw: Any, *, base: Optional[dict] = None) -> dict:
    """Merge raw config over defaults and normalize provider/model shapes."""
    if not isinstance(raw, dict):
        raise ConfigError("配置文件必须是 JSON 对象")
    cfg = deep_merge(base if isinstance(base, dict) else DEFAULT_CONFIG, raw)
    # Providers are a list: normalize; only fall back to defaults when absent.
    if "providers" in raw:
        provs = []
        for item in raw.get("providers") or []:
            p = normalize_provider(item)
            if p is not None:
                provs.append(p)
        cfg["providers"] = provs
    else:
        cfg["providers"] = [normalize_provider(p) for p in DEFAULT_PROVIDERS if normalize_provider(p)]
    # Agents: an explicit agents object replaces the defaults (so `{}` clears
    # assignments); drop null/empty entries, keep shape.
    if "agents" in raw:
        agents = raw.get("agents") or {}
    else:
        agents = cfg.get("agents")
    if not isinstance(agents, dict):
        agents = {}
    clean_agents: dict = {}
    for name, entry in agents.items():
        if entry is None:
            continue
        name_s = str(name).strip()
        if not name_s or not isinstance(entry, dict):
            continue
        clean_agents[name_s] = {
            "provider": str(entry.get("provider") or "").strip(),
            "model": str(entry.get("model") or "").strip(),
            "reasoning_effort": str(entry.get("reasoning_effort") or "").strip(),
        }
    cfg["agents"] = clean_agents
    # Main fallbacks normalize.
    main = cfg.get("main")
    if not isinstance(main, dict):
        main = copy.deepcopy(DEFAULT_CONFIG["main"])
        cfg["main"] = main
    main["provider"] = str(main.get("provider") or "").strip()
    main["model"] = str(main.get("model") or "").strip()
    main["reasoning_effort"] = str(main.get("reasoning_effort") or "").strip()
    fallbacks = []
    for fb in main.get("fallbacks") or []:
        if isinstance(fb, dict):
            prov = str(fb.get("provider") or "").strip()
            model = str(fb.get("model") or "").strip()
            if not prov or not model:
                continue
            entry = {"provider": prov, "model": model}
            eff = str(fb.get("reasoning_effort") or "").strip()
            if eff:
                entry["reasoning_effort"] = eff
            fallbacks.append(entry)
    main["fallbacks"] = fallbacks
    # Sections that must be dicts.
    for section in ("hub", "phone_runtime", "qq_bridge", "gateway", "ui", "hub_env", "llm"):
        if not isinstance(cfg.get(section), dict):
            cfg[section] = copy.deepcopy(DEFAULT_CONFIG.get(section, {}))
    # hub_env values are strings.
    if isinstance(cfg.get("hub_env"), dict):
        cfg["hub_env"] = {
            str(k): ("" if v is None else str(v)) for k, v in cfg["hub_env"].items()
        }
    return cfg


def _is_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def validate_config(cfg: dict) -> list:
    """Return a list of human-readable validation errors (empty = valid)."""
    errors: list = []
    if not isinstance(cfg, dict):
        return ["配置必须是 JSON 对象"]

    def port_check(section: str, key: str = "port") -> None:
        sec = cfg.get(section, {})
        val = sec.get(key) if isinstance(sec, dict) else None
        if not _is_int(val) or not (1 <= val <= 65535):
            errors.append(f"{section}.{key} 必须是 1..65535 的整数")

    for section in ("hub", "phone_runtime", "qq_bridge", "gateway", "ui"):
        if section not in cfg:
            continue
        sec = cfg.get(section)
        if not isinstance(sec, dict):
            errors.append(f"{section} 必须是对象")
    if errors:
        return errors

    for section in ("hub", "phone_runtime", "qq_bridge"):
        url = str(cfg[section].get("url") or "").strip()
        if not re.match(r"^https?://[^\s/]+", url):
            errors.append(f"{section}.url 必须是 http(s) URL")
    for section in ("hub", "phone_runtime", "qq_bridge", "gateway"):
        port_check(section)

    host = str(cfg["gateway"].get("host") or "").strip().lower()
    if host not in ("127.0.0.1", "localhost", "::1"):
        errors.append("gateway.host 只允许回环地址（127.0.0.1 / localhost / ::1）")

    gw_key_env = str(cfg["gateway"].get("api_key_env") or "").strip()
    if gw_key_env and not ENV_NAME_RE.match(gw_key_env):
        errors.append("gateway.api_key_env 必须是合法的环境变量名")
    ui_sec = cfg.get("ui")
    if ui_sec is not None and isinstance(ui_sec, dict):
        if "enabled" in ui_sec and not isinstance(ui_sec.get("enabled"), bool):
            errors.append("ui.enabled 必须是布尔值")
        if "dir" in ui_sec and not isinstance(ui_sec.get("dir"), str):
            errors.append("ui.dir 必须是字符串")
    hub_key_env = str(cfg["hub"].get("api_key_env") or "").strip()
    if hub_key_env and not ENV_NAME_RE.match(hub_key_env):
        errors.append("hub.api_key_env 必须是合法的环境变量名")

    providers = cfg.get("providers")
    if not isinstance(providers, list):
        errors.append("providers 必须是数组")
        providers = []
    seen: set = set()
    for idx, p in enumerate(providers):
        if not isinstance(p, dict):
            errors.append(f"providers[{idx}] 必须是对象")
            continue
        pid = str(p.get("id") or "")
        if not PROVIDER_ID_RE.match(pid):
            errors.append(f"providers[{idx}].id 非法（需匹配 [A-Za-z0-9_.-]{{1,40}}）")
        if pid in seen:
            errors.append(f"providers 中 id 重复：{pid}")
        seen.add(pid)
        base_url = str(p.get("base_url") or "")
        if not re.match(r"^https?://[^\s]+$", base_url):
            errors.append(f"provider {pid or idx} 的 base_url 必须以 http:// 或 https:// 开头")
        env_name = str(p.get("api_key_env") or "").strip()
        if env_name and not ENV_NAME_RE.match(env_name):
            errors.append(f"provider {pid or idx} 的 api_key_env 不是合法环境变量名")
        literal = p.get("api_key")
        if literal is not None and literal != "" and not isinstance(literal, str):
            errors.append(f"provider {pid or idx} 的 api_key 必须是字符串")
        models = p.get("models")
        if not isinstance(models, list):
            errors.append(f"provider {pid or idx} 的 models 必须是数组")
        else:
            mseen: set = set()
            for m in models:
                mid = str(m.get("id") or "") if isinstance(m, dict) else ""
                if not mid:
                    errors.append(f"provider {pid or idx} 的 models 含有空 id")
                elif mid in mseen:
                    errors.append(f"provider {pid or idx} 的 models 中 id 重复：{mid}")
                mseen.add(mid)

    main = cfg.get("main", {})
    if not isinstance(main, dict):
        errors.append("main 必须是对象")
        main = {}
    mp = str(main.get("provider") or "")
    mm = str(main.get("model") or "")
    if not mp:
        errors.append("main.provider 不能为空")
    elif mp not in seen:
        errors.append(f"main.provider={mp} 未在 providers 中定义")
    if not mm:
        errors.append("main.model 不能为空")
    for i, fb in enumerate(main.get("fallbacks") or []):
        if not isinstance(fb, dict):
            errors.append(f"main.fallbacks[{i}] 必须是对象")
            continue
        fbp = str(fb.get("provider") or "")
        fbm = str(fb.get("model") or "")
        if not fbp or not fbm:
            errors.append(f"main.fallbacks[{i}] 需要 provider 与 model")
        elif fbp not in seen:
            errors.append(f"main.fallbacks[{i}].provider={fbp} 未在 providers 中定义")

    agents = cfg.get("agents", {})
    if not isinstance(agents, dict):
        errors.append("agents 必须是对象")
    else:
        for name, entry in agents.items():
            if not isinstance(entry, dict):
                errors.append(f"agents.{name} 必须是对象")
                continue
            ap = str(entry.get("provider") or "")
            am = str(entry.get("model") or "")
            if (ap and not am) or (am and not ap):
                errors.append(f"agents.{name} 的 provider 与 model 必须同时提供或同时为空")
            if ap and ap not in seen:
                errors.append(f"agents.{name}.provider={ap} 未在 providers 中定义")

    max_rounds = cfg.get("max_rounds")
    if not _is_int(max_rounds) or not (1 <= max_rounds <= 8):
        errors.append("max_rounds 必须是 1..8 的整数")

    def num_check(key: str, lo: float, hi: float) -> None:
        val = cfg.get(key)
        if isinstance(val, bool) or not isinstance(val, (int, float)) or not (lo <= val <= hi):
            errors.append(f"{key} 必须在 {lo}..{hi} 之间")

    num_check("maintenance_turn_timeout_sec", 1, 600)
    num_check("prepare_timeout_sec", 1, 120)
    num_check("observe_timeout_sec", 0.2, 30)
    history_turns = cfg.get("history_turns")
    if not _is_int(history_turns) or not (0 <= history_turns <= 100):
        errors.append("history_turns 必须是 0..100 的整数")

    llm = cfg.get("llm", {})
    if not isinstance(llm, dict):
        errors.append("llm 必须是对象")
    else:
        timeout = llm.get("timeout_sec")
        if isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or not (1 <= timeout <= 600):
            errors.append("llm.timeout_sec 必须在 1..600 之间")
        retries = llm.get("retries")
        if not _is_int(retries) or not (0 <= retries <= 2):
            errors.append("llm.retries 必须是 0..2 的整数（最多重试 2 次）")
        backoff = llm.get("retry_backoff_sec")
        if isinstance(backoff, bool) or not isinstance(backoff, (int, float)) or not (0 <= backoff <= 10):
            errors.append("llm.retry_backoff_sec 必须在 0..10 之间")
        if "stream" in llm and not isinstance(llm.get("stream"), bool):
            errors.append("llm.stream 必须是布尔值")

    hub_env = cfg.get("hub_env", {})
    if not isinstance(hub_env, dict):
        errors.append("hub_env 必须是对象")
    else:
        for k, v in hub_env.items():
            if not ENV_NAME_RE.match(str(k)):
                errors.append(f"hub_env 键名非法：{k}")
            if not isinstance(v, (str, int, float, bool)) and v is not None:
                errors.append(f"hub_env.{k} 的值必须是字符串/数字/布尔")
    return errors


def ensure_valid_config(cfg: dict) -> None:
    errors = validate_config(cfg)
    if errors:
        raise ConfigError("配置无效：" + "；".join(errors[:6]), detail=errors)


# ---------------------------------------------------------------------------
# Config store
# ---------------------------------------------------------------------------


class ConfigStore:
    """Loads/saves ``<home>/config.json`` and exposes masked configuration."""

    def __init__(
        self,
        home: Optional[str] = None,
        config_path: Optional[str] = None,
        env: Optional[dict] = None,
    ) -> None:
        self.env = os.environ if env is None else env
        self.home = get_home(home, self.env)
        self.path = (
            Path(str(config_path)).expanduser().resolve()
            if config_path
            else (self.home / "config.json")
        )
        self.data: dict = normalize_config({})
        self.exists = False
        self.load(create=False)

    # -- load/save ---------------------------------------------------------
    def load(self, create: bool = False) -> dict:
        if self.path.exists():
            try:
                raw = json.loads(self.path.read_text(encoding="utf-8"))
            except (OSError, ValueError) as exc:
                raise ConfigError(f"无法读取配置 {self.path}：{exc}", code="config_read_failed") from exc
            if not isinstance(raw, dict):
                raise ConfigError(f"配置文件 {self.path} 必须是 JSON 对象")
            self.data = normalize_config(raw)
            self.exists = True
        elif create:
            self.init()
        else:
            self.data = normalize_config({})
            self.exists = False
        return self.data

    def reload(self) -> dict:
        self.load(create=False)
        return self.data

    def init(self, force: bool = False) -> bool:
        """Create home directories and a default config if missing (or force)."""
        dirs = data_dirs(self.home)
        for key in ("home", "data", "hub", "phone", "qq", "logs", "run"):
            Path(dirs[key]).mkdir(parents=True, exist_ok=True)
        created = False
        if force or not self.path.exists():
            self.data = normalize_config({})
            write_secure_json(self.path, self.data)
            self.exists = True
            created = True
        else:
            self.load(create=False)
        return created

    def save(self, data: Optional[dict] = None) -> None:
        # Normalize into a fresh dict, validate, then update in place so existing
        # references (orchestrator/llm/gateway) always see the latest config.
        normalized = normalize_config(self.data if data is None else data)
        ensure_valid_config(normalized)
        write_secure_json(self.path, normalized)
        self.data.clear()
        self.data.update(normalized)
        self.exists = True

    def replace_data(self, new_data: dict) -> None:
        """Update in place so existing references (orchestrator/llm) see changes."""
        normalized = normalize_config(new_data)
        self.data.clear()
        self.data.update(normalized)
        self.exists = True

    # -- views -------------------------------------------------------------
    def masked(self) -> dict:
        return masked_config(self.data, self.env)

    def apply_patch(self, patch: Any) -> dict:
        """Validate and apply a partial config patch, persist, return new data."""
        if not isinstance(patch, dict):
            raise ConfigError("配置更新必须是 JSON 对象")
        if isinstance(patch.get("config"), dict):
            patch = patch["config"]
        unknown = [k for k in patch.keys() if k not in CONFIG_KEYS]
        if unknown:
            raise ConfigError(
                f"未知配置项：{', '.join(sorted(unknown))}；允许项：{', '.join(CONFIG_KEYS)}",
                code="unknown_config_key",
            )
        merged = _apply_patch_to_config(self.data, patch)
        ensure_valid_config(merged)
        self.data.clear()
        self.data.update(merged)
        self.save()
        return self.data


def _apply_patch_to_config(current: dict, patch: dict) -> dict:
    """Merge ``patch`` into ``current`` preserving literal keys and masked values."""
    base = copy.deepcopy(current)
    out = copy.deepcopy(current)
    for key, value in patch.items():
        if key == "providers":
            if not isinstance(value, list):
                raise ConfigError("providers 必须是数组")
            out["providers"] = _merge_providers(base.get("providers") or [], value)
        elif key == "agents":
            if not isinstance(value, dict):
                raise ConfigError("agents 必须是对象")
            agents = copy.deepcopy(out.get("agents") or {})
            for name, entry in value.items():
                if entry is None:
                    agents.pop(str(name), None)
                elif isinstance(entry, dict):
                    prev = agents.get(str(name)) if isinstance(agents.get(str(name)), dict) else {}
                    merged = deep_merge(prev, entry)
                    agents[str(name)] = merged
                else:
                    raise ConfigError(f"agents.{name} 必须是对象或 null")
            out["agents"] = agents
        elif key in ("hub", "phone_runtime", "qq_bridge", "gateway", "ui", "main", "llm"):
            if not isinstance(value, dict):
                raise ConfigError(f"{key} 必须是对象")
            out[key] = deep_merge(out.get(key) or {}, value)
        elif key == "hub_env":
            if not isinstance(value, dict):
                raise ConfigError("hub_env 必须是对象")
            env = copy.deepcopy(out.get("hub_env") or {})
            prev_env = base.get("hub_env") or {}
            for k, v in value.items():
                if v is None:
                    env.pop(str(k), None)
                elif str(v) == "***" and prev_env.get(str(k)) not in (None, "", "***"):
                    env[str(k)] = prev_env[str(k)]  # preserve masked secret
                else:
                    env[str(k)] = "" if v is None else str(v)
            out["hub_env"] = env
        else:
            out[key] = copy.deepcopy(value)
    # Drop None agents that came via deep merge and strip mask meta from main? none.
    return normalize_config(out, base=None)


def _merge_providers(existing: list, patch_list: list) -> list:
    by_id: dict = {}
    for item in existing:
        if isinstance(item, dict) and item.get("id"):
            by_id[str(item["id"])] = item
    result: list = []
    for item in patch_list:
        if not isinstance(item, dict):
            raise ConfigError("providers 元素必须是对象")
        pid = str(item.get("id") or "").strip()
        if not pid:
            raise ConfigError("provider 缺少 id")
        prev = by_id.get(pid, {})
        new_item = {k: copy.deepcopy(v) for k, v in item.items() if k not in _MASK_META_KEYS}
        if "models" in new_item:
            new_item["models"] = normalize_models(new_item.get("models"))
        # Literal key handling: absent/"***"/"" preserve; null clears.
        if "api_key" in new_item:
            raw_key = new_item.get("api_key")
            if raw_key is None:
                new_item.pop("api_key", None)
            elif isinstance(raw_key, str) and raw_key.strip() not in ("", "***"):
                new_item["api_key"] = raw_key.strip()
            else:
                prev_key = prev.get("api_key") if isinstance(prev, dict) else None
                if isinstance(prev_key, str) and prev_key.strip() and prev_key.strip() != "***":
                    new_item["api_key"] = prev_key
                else:
                    new_item.pop("api_key", None)
        elif isinstance(prev, dict) and prev.get("api_key"):
            new_item["api_key"] = prev["api_key"]
        # Carry forward fields the update omitted (partial provider update).
        if isinstance(prev, dict):
            for carry in ("display_name", "base_url", "api_key_env", "models"):
                if carry not in new_item and carry in prev:
                    new_item[carry] = copy.deepcopy(prev[carry])
        result.append(new_item)
    return result


# ---------------------------------------------------------------------------
# Providers / keys
# ---------------------------------------------------------------------------


def providers_list(cfg: dict) -> list:
    provs = cfg.get("providers")
    return provs if isinstance(provs, list) else []


def provider_by_id(cfg: dict, provider_id: Any) -> Optional[dict]:
    pid = str(provider_id or "").strip()
    for p in providers_list(cfg):
        if isinstance(p, dict) and str(p.get("id") or "") == pid:
            return p
    return None


def provider_env_name(provider_id: str) -> str:
    safe = re.sub(r"[^A-Za-z0-9]", "_", str(provider_id or "")).upper()
    return f"GALAXY_PROVIDER_{safe}_KEY"


def resolve_provider_key(cfg: dict, provider: Any, env: Optional[dict] = None) -> tuple:
    """Return ``(key, source)``; source is literal/env/upstream/''.  Never logs."""
    env = os.environ if env is None else env
    if isinstance(provider, str):
        provider = provider_by_id(cfg, provider) or {}
    if not isinstance(provider, dict):
        return "", ""
    literal = provider.get("api_key")
    if isinstance(literal, str) and literal.strip() and literal.strip() != "***":
        return literal.strip(), "literal"
    env_name = str(provider.get("api_key_env") or "").strip()
    if env_name:
        val = env.get(env_name)
        if isinstance(val, str) and val.strip():
            return val.strip(), "env"
    upstream = env.get("GALAXY_UPSTREAM_API_KEY")
    if isinstance(upstream, str) and upstream.strip():
        return upstream.strip(), "upstream"
    return "", ""


def provider_key_configured(cfg: dict, provider: Any, env: Optional[dict] = None) -> bool:
    key, _src = resolve_provider_key(cfg, provider, env)
    if key:
        return True
    # Local loopback providers need no key (Hub treats them the same way).
    if isinstance(provider, dict):
        base = str(provider.get("base_url") or "")
        try:
            from urllib.parse import urlparse

            host = (urlparse(base).hostname or "").lower()
            if host in ("127.0.0.1", "localhost", "::1"):
                return True
        except Exception:
            pass
    return False


def provider_catalog_env_name(cfg: dict, provider: dict, env: Optional[dict] = None) -> str:
    """Env var name submitted to the Hub catalog (never a literal key)."""
    _key, source = resolve_provider_key(cfg, provider, env)
    if source == "literal":
        return provider_env_name(provider.get("id", ""))
    configured = str(provider.get("api_key_env") or "").strip()
    if configured:
        return configured
    return provider_env_name(provider.get("id", ""))


def provider_child_env(cfg: dict, env: Optional[dict] = None) -> dict:
    """Env vars injected into Hub/child processes (keys + upstream defaults)."""
    env = os.environ if env is None else env
    out: dict = {}
    for p in providers_list(cfg):
        if not isinstance(p, dict):
            continue
        pid = str(p.get("id") or "").strip()
        if not pid:
            continue
        key, source = resolve_provider_key(cfg, p, env)
        if not key:
            continue
        pe = provider_env_name(pid)
        out[pe] = key
        configured = str(p.get("api_key_env") or "").strip()
        if configured and configured != pe and source != "literal":
            # Env-referenced and upstream-fallback keys are also available under
            # the configured name so the Hub catalog's api_key_env resolves.
            out[configured] = key
    main = cfg.get("main") if isinstance(cfg.get("main"), dict) else {}
    mp = provider_by_id(cfg, main.get("provider", "")) if main else None
    if mp:
        key, _source = resolve_provider_key(cfg, mp, env)
        if key:
            out["GALAXY_UPSTREAM_API_KEY"] = key
        base_url = str(mp.get("base_url") or "").strip()
        if base_url:
            out["GALAXY_UPSTREAM_BASE_URL"] = base_url
        model = str(main.get("model") or "").strip()
        if model:
            out["GALAXY_UPSTREAM_MODEL"] = model
    return out


def provider_public(cfg: dict, provider: dict, env: Optional[dict] = None) -> dict:
    """Masked provider view (safe to return over HTTP / print)."""
    env = os.environ if env is None else env
    key, source = resolve_provider_key(cfg, provider, env)
    configured = provider_key_configured(cfg, provider, env)
    item = {
        "id": str(provider.get("id") or ""),
        "display_name": str(provider.get("display_name") or provider.get("id") or ""),
        "base_url": str(provider.get("base_url") or ""),
        "api_key_env": str(provider.get("api_key_env") or ""),
        "api_key": "***" if configured else "",
        "api_key_configured": bool(configured),
        "key_source": source,
        "models": normalize_models(provider.get("models")),
    }
    return item


def masked_config(cfg: dict, env: Optional[dict] = None) -> dict:
    """Return a deep copy safe for GET / CLI output: literal keys are masked."""
    env = os.environ if env is None else env
    out = copy.deepcopy(cfg)
    masked_provs = []
    for p in providers_list(cfg):
        if isinstance(p, dict):
            masked_provs.append(provider_public(cfg, p, env))
    out["providers"] = masked_provs
    # hub_env may contain user-provided secrets; mask values that look secret.
    hub_env = out.get("hub_env")
    if isinstance(hub_env, dict):
        for k, v in list(hub_env.items()):
            if SECRET_KEY_RE.search(str(k)) and str(v):
                hub_env[k] = "***"
    return out


def provider_routes(cfg: dict) -> list:
    """Return all configured route descriptors ``{provider, model, ...}``."""
    routes: list = []
    for p in providers_list(cfg):
        if not isinstance(p, dict):
            continue
        pid = str(p.get("id") or "")
        for m in normalize_models(p.get("models")):
            routes.append({"provider": pid, "model": m["id"], "meta": m})
    return routes


def all_model_entries(cfg: dict, env: Optional[dict] = None) -> list:
    """OpenAI-style model list entries with main/agents markers."""
    env = os.environ if env is None else env
    main = cfg.get("main") if isinstance(cfg.get("main"), dict) else {}
    agents = cfg.get("agents") if isinstance(cfg.get("agents"), dict) else {}
    entries: list = []
    for p in providers_list(cfg):
        if not isinstance(p, dict):
            continue
        pid = str(p.get("id") or "")
        for m in normalize_models(p.get("models")):
            mid = m["id"]
            roles: list = []
            if main.get("provider") == pid and main.get("model") == mid:
                roles.append("main")
            for name, a in agents.items():
                if isinstance(a, dict) and a.get("provider") == pid and a.get("model") == mid:
                    roles.append(f"agent:{name}")
            entry: dict = {
                "id": f"{pid}::{mid}",
                "object": "model",
                "owned_by": pid,
                "provider": pid,
                "model": mid,
                "galaxy_main": bool(main.get("provider") == pid and main.get("model") == mid),
                "galaxy_roles": roles,
            }
            if m.get("reasoning_efforts"):
                entry["reasoning_efforts"] = list(m["reasoning_efforts"])
                if m.get("default_effort"):
                    entry["default_effort"] = m["default_effort"]
            entries.append(entry)
    return entries


def resolve_model_ref(cfg: dict, ref: Any, *, default_to_main: bool = True) -> Optional[dict]:
    """Resolve ``provider::model`` / bare model id / dict to ``{provider, model, reasoning_effort}``.

    Returns ``None`` when no ref was supplied and ``default_to_main`` is true
    (caller should use ``cfg["main"]`` and its fallbacks).  Raises
    :class:`ConfigError` (400) for unknown explicit refs.
    """
    main = cfg.get("main") if isinstance(cfg.get("main"), dict) else {}
    if ref is None or ref == "":
        return None
    if isinstance(ref, dict):
        provider = str(ref.get("provider") or "").strip()
        model = str(ref.get("model") or "").strip()
        effort = str(ref.get("reasoning_effort") or "").strip()
        if not provider and not model:
            return None
        if not provider:
            base = resolve_model_ref(cfg, model, default_to_main=False)
            if base is None:
                raise ConfigError(
                    f"未知模型：{model}；可用模型：{', '.join(_known_model_ids(cfg))}",
                    code="unknown_model",
                )
            provider, model = base["provider"], base["model"]
            if not effort:
                effort = base.get("reasoning_effort", "")
        if not model:
            raise ConfigError("model 不能为空", code="unknown_model")
        if provider_by_id(cfg, provider) is None:
            raise ConfigError(
                f"未知 provider：{provider}；可用 provider：{', '.join(p['id'] for p in providers_list(cfg) if isinstance(p, dict))}",
                code="unknown_model",
            )
        return {"provider": provider, "model": model, "reasoning_effort": effort}

    text = str(ref).strip()
    if not text:
        return None
    lowered = text.lower()
    if lowered in ("galaxy", "default", "auto", "standalone"):
        return None
    if "::" in text:
        pid, mid = text.split("::", 1)
        pid = pid.strip()
        mid = mid.strip()
        if not pid or not mid:
            raise ConfigError(f"模型格式无效：{text}（应为 provider::model）", code="unknown_model")
        provider = provider_by_id(cfg, pid)
        if provider is None:
            raise ConfigError(
                f"未知 provider：{pid}；可用 provider：{', '.join(p['id'] for p in providers_list(cfg) if isinstance(p, dict))}",
                code="unknown_model",
            )
        return {"provider": pid, "model": mid, "reasoning_effort": ""}

    # Bare model id: search configured providers, preferring the main provider.
    matches: list = []
    for p in providers_list(cfg):
        if not isinstance(p, dict):
            continue
        pid = str(p.get("id") or "")
        for m in normalize_models(p.get("models")):
            if m["id"] == text:
                matches.append((p, m))
                break
    if not matches:
        # If it equals the main model even though not listed, accept it.
        if main.get("model") == text and provider_by_id(cfg, main.get("provider", "")):
            return {
                "provider": str(main.get("provider")),
                "model": text,
                "reasoning_effort": str(main.get("reasoning_effort") or ""),
            }
        raise ConfigError(
            f"未知模型：{text}；可用模型：{', '.join(_known_model_ids(cfg))}",
            code="unknown_model",
        )
    chosen = matches[0]
    for p, m in matches:
        if p.get("id") == main.get("provider"):
            chosen = (p, m)
            break
    p, m = chosen
    pid = str(p.get("id") or "")
    effort = ""
    if pid == main.get("provider") and m["id"] == main.get("model"):
        effort = str(main.get("reasoning_effort") or "")
    else:
        effort = str(m.get("default_effort") or "")
        if m.get("reasoning_efforts"):
            if effort and effort not in m["reasoning_efforts"]:
                effort = m["reasoning_efforts"][0]
            elif not effort:
                effort = ""
    return {"provider": pid, "model": m["id"], "reasoning_effort": effort}


def _known_model_ids(cfg: dict) -> list:
    ids = [f"{r['provider']}::{r['model']}" for r in provider_routes(cfg)]
    return ids or ["(未配置)"]


def resolve_override(cfg: dict, ref: Any) -> Optional[dict]:
    """Resolve ``model_override`` for orchestrator; empty -> None."""
    resolved = resolve_model_ref(cfg, ref, default_to_main=True)
    if resolved is None:
        return None
    main = cfg.get("main") if isinstance(cfg.get("main"), dict) else {}
    # If the resolved route is exactly main and no effort override, let the
    # normal main+fallbacks path handle it (keeps fallbacks and default effort).
    same_as_main = (
        resolved["provider"] == main.get("provider") and resolved["model"] == main.get("model")
    )
    if same_as_main and (not resolved.get("reasoning_effort") or resolved["reasoning_effort"] == main.get("reasoning_effort")):
        return None
    if not resolved.get("reasoning_effort"):
        # Use model's default_effort, else the main effort only when same provider.
        p = provider_by_id(cfg, resolved["provider"]) or {}
        for m in normalize_models(p.get("models")):
            if m["id"] == resolved["model"]:
                eff = str(m.get("default_effort") or "").strip()
                if eff:
                    resolved["reasoning_effort"] = eff
                break
    return resolved


# ---------------------------------------------------------------------------
# Hub sync
# ---------------------------------------------------------------------------


def provider_catalog_payload(cfg: dict, env: Optional[dict] = None) -> dict:
    env = os.environ if env is None else env
    providers: dict = {}
    for p in providers_list(cfg):
        if not isinstance(p, dict):
            continue
        pid = str(p.get("id") or "").strip()
        if not pid:
            continue
        models = []
        for m in normalize_models(p.get("models")):
            mo: dict = {"id": m["id"]}
            if m.get("reasoning_efforts"):
                mo["reasoning_efforts"] = list(m["reasoning_efforts"])
            if m.get("default_effort"):
                mo["default_effort"] = m["default_effort"]
            models.append(mo)
        providers[pid] = {
            "display_name": str(p.get("display_name") or pid),
            "base_url": str(p.get("base_url") or "").rstrip("/"),
            "api_key_env": provider_catalog_env_name(cfg, p, env),
            "models": models,
        }
    return {"providers": providers, "replace": True}


def assignments_payload(cfg: dict) -> dict:
    main = cfg.get("main") if isinstance(cfg.get("main"), dict) else {}
    agents: dict = {}
    for name, entry in (cfg.get("agents") or {}).items():
        if not isinstance(entry, dict):
            continue
        # Empty provider/model entries are sent too so a locally cleared agent is
        # cleared on the Hub (the Hub treats an empty model as "no model assigned").
        item: dict = {
            "provider": str(entry.get("provider") or ""),
            "model": str(entry.get("model") or ""),
        }
        effort = str(entry.get("reasoning_effort") or "").strip()
        if effort:
            item["reasoning_effort"] = effort
        agents[str(name)] = item
    return {
        "bridge": {"enabled": False, "base_url": ""},
        "main": {
            "mode": "model",
            "provider": main.get("provider", ""),
            "model": main.get("model", ""),
            "reasoning_effort": main.get("reasoning_effort", "") or "",
        },
        "agents": agents,
    }


def _hub_headers(cfg: dict, env: dict, admin: bool = True) -> dict:
    headers = {"Accept": "application/json"}
    if admin:
        headers["X-Galaxy-Admin"] = "1"
    key_env = str(cfg.get("hub", {}).get("api_key_env") or "").strip()
    if key_env:
        key = env.get(key_env)
        if isinstance(key, str) and key.strip():
            headers["X-Galaxy-Key"] = key.strip()
    return headers


def _hub_error_text(status: int, data: Any, text: str) -> str:
    if isinstance(data, dict):
        msg = data.get("error") or data.get("message") or data.get("code")
        if msg:
            return f"HTTP {status}：{str(msg)[:300]}"
    return f"HTTP {status}：{(text or '')[:200]}"


def sync_to_hub(
    cfg: dict,
    env: Optional[dict] = None,
    *,
    hub_url: Optional[str] = None,
    timeout: float = 10.0,
) -> dict:
    """Push provider catalog + model assignments to the Hub (admin).

    Never sends literal API keys.  Raises :class:`StandaloneError` on failure.
    """
    env = os.environ if env is None else env
    ensure_valid_config(cfg)
    base = str(hub_url or cfg.get("hub", {}).get("url") or "").rstrip("/")
    if not base:
        raise StandaloneError("Hub URL 未配置", code="config_invalid", status=400)
    headers = _hub_headers(cfg, env, admin=True)

    prov_payload = provider_catalog_payload(cfg, env)
    status, data, text = _safe_request_json(
        "POST", f"{base}/api/model-providers", prov_payload, headers, timeout
    )
    if status < 200 or status >= 300:
        raise StandaloneError(
            "同步模型目录到 Hub 失败：" + _hub_error_text(status, data, text),
            code="hub_sync_failed",
            status=502 if status >= 500 or status == 0 else status,
            detail={"step": "model-providers", "http_status": status},
        )
    if isinstance(data, dict) and data.get("ok") is False:
        raise StandaloneError(
            "同步模型目录到 Hub 失败：" + str(data.get("error") or data.get("code") or "ok=false"),
            code=str(data.get("code") or "hub_sync_failed"),
            status=502,
            detail={"step": "model-providers"},
        )

    assign_payload = assignments_payload(cfg)
    status2, data2, text2 = _safe_request_json(
        "POST", f"{base}/api/model-assignments", assign_payload, headers, timeout
    )
    if status2 < 200 or status2 >= 300:
        raise StandaloneError(
            "同步模型分配（main/agents/bridge）到 Hub 失败：" + _hub_error_text(status2, data2, text2),
            code="hub_sync_failed",
            status=502 if status2 >= 500 or status2 == 0 else status2,
            detail={"step": "model-assignments", "http_status": status2},
        )
    if isinstance(data2, dict) and data2.get("ok") is False:
        raise StandaloneError(
            "同步模型分配（main/agents/bridge）到 Hub 失败："
            + str(data2.get("error") or data2.get("code") or "ok=false"),
            code=str(data2.get("code") or "hub_sync_failed"),
            status=502,
            detail={"step": "model-assignments"},
        )

    providers_resp = data if isinstance(data, dict) else {}
    assign_resp = data2 if isinstance(data2, dict) else {}
    prov_count = len(prov_payload["providers"])
    assignments = assign_resp.get("assignments") if isinstance(assign_resp.get("assignments"), dict) else {}
    main_resp = assignments.get("main") if isinstance(assignments.get("main"), dict) else {}
    bridge_resp = assignments.get("bridge") if isinstance(assignments.get("bridge"), dict) else {}
    return {
        "ok": True,
        "providers": {
            "ok": True,
            "count": prov_count,
            "ids": sorted(prov_payload["providers"].keys()),
            "updated": providers_resp.get("updated"),
        },
        "assignments": {
            "ok": True,
            "main": {
                "mode": main_resp.get("mode", assign_payload["main"]["mode"]),
                "provider": main_resp.get("provider", assign_payload["main"]["provider"]),
                "model": main_resp.get("model", assign_payload["main"]["model"]),
                "reasoning_effort": main_resp.get(
                    "reasoning_effort", assign_payload["main"]["reasoning_effort"]
                ),
            },
            "bridge": {
                "enabled": bool(bridge_resp.get("enabled", False)),
                "base_url": bridge_resp.get("base_url", ""),
            },
            "agents": sorted(assign_payload["agents"].keys()),
        },
        "sent": {"providers": prov_payload["providers"], "assignments": assign_payload},
    }


def _safe_request_json(method: str, url: str, body: Any, headers: dict, timeout: float):
    """Like net.request_json, but turns transport failures into status 0."""
    try:
        return request_json(method, url, body=body, headers=headers, timeout=timeout)
    except NetError as exc:
        return 0, None, f"无法连接 Hub（{exc.message}）"


def try_sync_to_hub(
    cfg: dict, env: Optional[dict] = None, *, hub_url: Optional[str] = None, timeout: float = 10.0
) -> dict:
    """Non-raising wrapper used by gateway config POST / status."""
    try:
        result = sync_to_hub(cfg, env, hub_url=hub_url, timeout=timeout)
        # Do not echo full provider payloads in HTTP responses.
        result.pop("sent", None)
        return result
    except StandaloneError as exc:
        return {"ok": False, "code": exc.code, "error": exc.message, "detail": exc.detail}
    except Exception as exc:  # pragma: no cover - defensive
        return {"ok": False, "code": "hub_sync_failed", "error": str(exc)}


def hub_health(cfg: dict, timeout: float = 0.7) -> dict:
    base = str(cfg.get("hub", {}).get("url") or "").rstrip("/")
    from .net import probe_health

    healthy, data, err = probe_health(base, "/health", timeout=timeout)
    out = {"url": base, "healthy": bool(healthy)}
    if isinstance(data, dict):
        for key in ("name", "version", "upstream", "threads", "events"):
            if key in data:
                out[key] = data[key]
    if err:
        out["error"] = err
    return out


__all__ = [
    "VERSION",
    "DEFAULT_CONFIG",
    "DEFAULT_HUB_ENV",
    "CONFIG_KEYS",
    "package_root",
    "default_home",
    "get_home",
    "data_dirs",
    "write_secure_json",
    "deep_merge",
    "normalize_config",
    "validate_config",
    "ensure_valid_config",
    "ConfigStore",
    "providers_list",
    "provider_by_id",
    "provider_env_name",
    "resolve_provider_key",
    "provider_key_configured",
    "provider_catalog_env_name",
    "provider_child_env",
    "provider_public",
    "masked_config",
    "provider_routes",
    "all_model_entries",
    "resolve_model_ref",
    "resolve_override",
    "provider_catalog_payload",
    "assignments_payload",
    "sync_to_hub",
    "try_sync_to_hub",
    "hub_health",
]
