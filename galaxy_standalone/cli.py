"""Command line interface: ``python -m galaxy_standalone [--home DIR] <cmd>``.

Commands: init, run, serve, stop, status, chat, models ..., qq ..., doctor.
Global ``--home`` / ``--config`` / ``--json`` are accepted before (and, for
convenience, after) the subcommand.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Optional
from urllib.parse import urlparse

from . import __version__
from .config import (
    ConfigStore,
    all_model_entries,
    default_home,
    get_home,
    masked_config,
    normalize_models,
    provider_by_id,
    resolve_provider_key,
    try_sync_to_hub,
)
from .errors import ConfigError, StandaloneError
from .llm import LLMClient
from .net import NetError, request_json

VERSION = __version__
SERVICE_NAME = "galaxy-standalone"


# ---------------------------------------------------------------------------
# Console / output helpers
# ---------------------------------------------------------------------------


def _configure_console() -> None:
    for stream in (sys.stdout, sys.stderr):
        try:
            if hasattr(stream, "reconfigure"):
                stream.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass


def _emit_json(data: Any) -> None:
    print(json.dumps(data, ensure_ascii=False, indent=2))


def _print_error(err: StandaloneError, *, as_json: bool = False) -> None:
    if as_json:
        _emit_json(err.to_dict())
    else:
        print(f"错误（{err.code}）：{err.message}", file=sys.stderr)
        if err.detail:
            try:
                detail = json.dumps(err.detail, ensure_ascii=False)[:600] if not isinstance(err.detail, str) else err.detail[:600]
                print(f"  详情：{detail}", file=sys.stderr)
            except Exception:
                pass


def _sym(status: str) -> str:
    return {"ok": "✓", "warn": "!", "error": "✗", "info": "·"}.get(status, "·")


# ---------------------------------------------------------------------------
# Gateway / bridge URL helpers
# ---------------------------------------------------------------------------


def _gateway_url(cfg: dict) -> str:
    gw = cfg.get("gateway") if isinstance(cfg.get("gateway"), dict) else {}
    host = str(gw.get("host") or "127.0.0.1")
    if host == "localhost":
        host = "127.0.0.1"
    if ":" in host and not host.startswith("["):
        host = f"[{host}]"
    return f"http://{host}:{int(gw.get('port') or 18096)}"


def _auth_headers(store: ConfigStore, *, admin: bool = False) -> dict:
    headers: dict = {}
    cfg = store.data
    gw = cfg.get("gateway") if isinstance(cfg.get("gateway"), dict) else {}
    key_env = str(gw.get("api_key_env") or "").strip()
    if key_env:
        key = store.env.get(key_env)
        if isinstance(key, str) and key.strip():
            headers["Authorization"] = f"Bearer {key.strip()}"
    if admin:
        headers["X-Galaxy-Admin"] = "1"
    return headers


def _qq_url(cfg: dict) -> str:
    qq = cfg.get("qq_bridge") if isinstance(cfg.get("qq_bridge"), dict) else {}
    return str(qq.get("url") or "http://127.0.0.1:18095").rstrip("/")


def _qq_headers(store: ConfigStore) -> dict:
    """Optional QQ Bridge admin header if the bridge has admin_key configured via env."""
    cfg = store.data
    qq = cfg.get("qq_bridge") if isinstance(cfg.get("qq_bridge"), dict) else {}
    env_name = str(qq.get("admin_key_env") or "QQ_BRIDGE_ADMIN_KEY").strip()
    headers: dict = {"Accept": "application/json"}
    if env_name:
        val = store.env.get(env_name)
        if isinstance(val, str) and val.strip():
            headers["X-QQ-Bridge-Admin"] = val.strip()
    return headers


def _hub_url(cfg: dict) -> str:
    return str((cfg.get("hub") or {}).get("url") or "http://127.0.0.1:18093").rstrip("/")


# ---------------------------------------------------------------------------
# Store construction
# ---------------------------------------------------------------------------


def _make_store(args: argparse.Namespace) -> ConfigStore:
    env = os.environ
    home = get_home(getattr(args, "home", None) or None, env)
    return ConfigStore(home=str(home), config_path=getattr(args, "config", None) or None, env=env)


# ---------------------------------------------------------------------------
# init / status / stop / serve / run
# ---------------------------------------------------------------------------


def cmd_init(args: argparse.Namespace) -> int:
    store = _make_store(args)
    created = store.init(force=bool(getattr(args, "force", False)))
    payload = {
        "ok": True,
        "home": str(store.home),
        "config": str(store.path),
        "created": bool(created),
        "config_view": masked_config(store.data, store.env),
    }
    if getattr(args, "json", False):
        _emit_json(payload)
    else:
        print(f"home:   {store.home}")
        print(f"config: {store.path}  ({'已创建默认配置' if created else '已存在，未覆盖；--force 可重置'})")
        print("下一步：设置 API key 环境变量（如 DEEPSEEK_API_KEY）或 `models set-provider --api-key ...`，然后 `run`。")
    return 0


def cmd_status(args: argparse.Namespace) -> int:
    from .services import status_home

    store = _make_store(args)
    payload = status_home(store.home, env=store.env, config_path=str(store.path) if getattr(args, "config", None) else None)
    if getattr(args, "json", False):
        _emit_json(payload)
        return 0
    hub = payload.get("hub") or {}
    phone = payload.get("phone_runtime") or {}
    qq = payload.get("qq_bridge") or {}
    gw = payload.get("gateway") or {}
    main = (payload.get("models") or {}).get("main") or {}
    print(f"Galaxy Standalone {payload.get('version')}  home={payload.get('home')}")
    print(f"  hub    : {'healthy' if hub.get('healthy') else 'down'}  {hub.get('url', '')}")
    print(f"  phone  : {'healthy' if phone.get('healthy') else ('disabled' if phone.get('enabled') is False else 'down')}  {phone.get('url', '')}")
    print(f"  qq     : {'healthy' if qq.get('healthy') else ('disabled' if qq.get('enabled') is False else 'down')}  {qq.get('url', '')}")
    print(f"  gateway: {gw.get('host')}:{gw.get('port')}  auth={'on' if gw.get('auth_enabled') else 'off'}")
    print(f"  main   : {main.get('provider')}::{main.get('model')} effort={main.get('reasoning_effort') or '-'}")
    procs = payload.get("processes") or []
    if procs:
        print("  state  : " + ", ".join(f"{p['kind']}:{p['pid']}={'alive' if p['alive'] else 'dead'}{'' if p['owned'] else '?'}" for p in procs))
    else:
        print("  state  : 无记录（未运行或已停止）")
    return 0


def cmd_stop(args: argparse.Namespace) -> int:
    from .services import stop_home

    store = _make_store(args)
    res = stop_home(store.home, env=store.env, include_gateway=True)
    if getattr(args, "json", False):
        _emit_json(res)
    else:
        if not res.get("stopped") and not res.get("skipped"):
            print(res.get("message") or "没有可停止的服务")
        else:
            for item in res.get("stopped") or []:
                print(f"已停止 {item['kind']} pid={item['pid']}")
            for item in res.get("skipped") or []:
                print(f"跳过 {item['kind']} pid={item['pid']}（{item.get('reason')}）")
        print("state.json 已清理" if res.get("state_removed") else "无 state.json 需要清理")
    return 0


def cmd_serve(args: argparse.Namespace) -> int:
    from .server import serve_gateway

    store = _make_store(args)
    if not store.exists:
        store.init()
    store.load(create=False)
    host = getattr(args, "host", None)
    port = getattr(args, "port", None)
    return serve_gateway(store, host=host, port=int(port) if port is not None else None)


def cmd_run(args: argparse.Namespace) -> int:
    from .services import _print_ready_summary, run_stack

    store = _make_store(args)
    if not store.exists:
        store.init()
        print(f"[galaxy-standalone] 已创建默认配置：{store.path}", flush=True)
    store.load(create=False)
    info: dict = {}

    def on_ready(ready: dict) -> None:
        nonlocal info
        info = ready
        if getattr(args, "json", False):
            _emit_json(ready)
        else:
            _print_ready_summary(ready)

    try:
        result = run_stack(
            store,
            detach=bool(getattr(args, "detach", False)),
            no_phone=bool(getattr(args, "no_phone", False)),
            no_qq=bool(getattr(args, "no_qq", False)),
            no_gateway=bool(getattr(args, "no_gateway", False)),
            on_ready=on_ready,
        )
    except KeyboardInterrupt:
        print("\n[galaxy-standalone] 已中断并清理自有子进程", flush=True)
        return 0
    if not getattr(args, "json", False):
        if result.get("mode") == "no_gateway":
            print("[galaxy-standalone] 服务已启动（未启动 Gateway）。停止请执行 `stop`。", flush=True)
        elif result.get("mode") == "detach":
            print("[galaxy-standalone] 已后台启动；停止请执行 `stop`，查看状态 `status`。", flush=True)
        elif result.get("mode") == "foreground":
            stopped = result.get("stopped") or []
            print(f"[galaxy-standalone] 已停止自有服务 {len(stopped)} 个，清理 state。", flush=True)
    return 0


# ---------------------------------------------------------------------------
# chat
# ---------------------------------------------------------------------------


def _chat_gateway(
    store: ConfigStore,
    text: str,
    *,
    thread_id: Optional[str],
    stream: bool,
    as_json: bool = False,
) -> dict:
    """Call gateway /api/standalone/chat; returns result dict."""
    url = _gateway_url(store.data) + "/api/standalone/chat"
    headers = {"Content-Type": "application/json; charset=utf-8", "Accept": "text/event-stream" if stream else "application/json"}
    headers.update(_auth_headers(store))
    body: dict = {"text": text, "stream": bool(stream)}
    if thread_id:
        body["thread_id"] = thread_id
    raw = json.dumps(body, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(url, data=raw, headers=headers, method="POST")
    try:
        resp = urllib.request.urlopen(req, timeout=None if stream else 300)
    except urllib.error.HTTPError as err:
        try:
            err_raw = err.read(1_000_000)
            data = json.loads(err_raw.decode("utf-8", errors="replace"))
        except Exception:
            data = {}
        code = data.get("code") if isinstance(data, dict) else "http_error"
        message = data.get("error") if isinstance(data, dict) else f"HTTP {err.code}"
        raise StandaloneError(str(message or f"HTTP {err.code}"), code=str(code or "gateway_error"), status=int(err.code))
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        reason = getattr(exc, "reason", exc)
        kind = "timeout" if "timed out" in str(reason).lower() or isinstance(reason, TimeoutError) else "network"
        raise NetError(kind, str(reason or exc), url) from exc
    with resp:
        if not stream:
            data = json.loads(resp.read().decode("utf-8"))
            if as_json:
                _emit_json(data)
            else:
                print(str(data.get("speech") or ""))
            return data if isinstance(data, dict) else {}
        # SSE: event: galaxy (meta/progress/done) + event: content (plain text) + data: [DONE]
        speech_parts: list = []
        done_payload: dict = {}
        event_name = ""
        current_data: list = []

        def flush_event() -> None:
            nonlocal event_name, current_data, done_payload
            if not current_data:
                event_name = ""
                return
            payload = "\n".join(current_data)
            current_data = []
            name = event_name
            event_name = ""
            if payload.strip() == "[DONE]":
                return
            if name == "content":
                speech_parts.append(payload)
                if not as_json:
                    sys.stdout.write(payload)
                    sys.stdout.flush()
                return
            if name == "galaxy":
                try:
                    obj = json.loads(payload)
                except ValueError:
                    return
                if isinstance(obj, dict) and obj.get("type") == "done":
                    done_payload = obj
                return
            # data-only lines (some simple servers omit event names)
            if payload and not payload.lstrip().startswith("{") and not payload.lstrip().startswith("["):
                speech_parts.append(payload)
                if not as_json:
                    sys.stdout.write(payload)
                    sys.stdout.flush()

        for raw_line in resp:
            line = raw_line.decode("utf-8", errors="replace")
            line = line.rstrip("\r\n")
            if line == "":
                flush_event()
                continue
            if line.startswith("event:"):
                event_name = line[6:].strip()
            elif line.startswith("data:"):
                current_data.append(line[5:].lstrip(" "))
            # ignore comments / id / retry
        flush_event()
    speech = "".join(speech_parts)
    result = dict(done_payload.get("galaxy") or {}) if isinstance(done_payload, dict) else {}
    if not result:
        result = {"ok": True, "speech": speech, "thread_id": done_payload.get("thread_id") or thread_id}
    result.setdefault("speech", speech or str(done_payload.get("speech") or ""))
    if not as_json:
        if speech or result.get("speech"):
            sys.stdout.write("\n")
        sys.stdout.flush()
    else:
        _emit_json(result)
    return result


def _chat_local(
    store: ConfigStore,
    text: str,
    *,
    thread_id: Optional[str],
    stream: bool,
    as_json: bool = False,
) -> dict:
    """Fallback: run the orchestrator in-process when the gateway is unreachable."""
    from .orchestrator import Orchestrator
    from .llm import chunk_text

    orch = Orchestrator(store)
    progress: list = []
    result = orch.run_turn(
        text,
        thread_id=thread_id,
        progress_cb=lambda ev: progress.append(ev),
    )
    if as_json:
        _emit_json(result)
    elif stream:
        for piece in chunk_text(result.get("speech") or "", 24):
            sys.stdout.write(piece)
            sys.stdout.flush()
        sys.stdout.write("\n")
    else:
        print(result.get("speech") or "")
    return result


def _chat_once(
    store: ConfigStore,
    text: str,
    *,
    thread_id: Optional[str],
    stream: bool,
    as_json: bool = False,
) -> dict:
    try:
        return _chat_gateway(store, text, thread_id=thread_id, stream=stream, as_json=as_json)
    except NetError as exc:
        if not as_json:
            print(f"[galaxy-standalone] Gateway 不可达（{exc.message}），改用直接编排（需要 Hub 已运行）。", file=sys.stderr)
        try:
            return _chat_local(store, text, thread_id=thread_id, stream=stream, as_json=as_json)
        except StandaloneError as err:
            _print_error(err, as_json=as_json)
            return {"ok": False, "code": err.code, "error": err.message}
    except StandaloneError as err:
        _print_error(err, as_json=as_json)
        return {"ok": False, "code": err.code, "error": err.message}


def cmd_chat(args: argparse.Namespace) -> int:
    store = _make_store(args)
    store.load(create=False)
    thread_id = getattr(args, "thread", None) or None
    words = list(getattr(args, "text", []) or [])
    stream = bool(getattr(args, "stream", False))
    as_json = bool(getattr(args, "json", False))
    if words:
        text = " ".join(words).strip()
        if not text:
            print("text 不能为空", file=sys.stderr)
            return 2
        result = _chat_once(store, text, thread_id=thread_id, stream=stream, as_json=as_json)
        return 0 if result.get("ok", True) else 1
    # Interactive loop
    if as_json:
        print("交互模式不支持 --json；请直接传 text 或去掉 --json。", file=sys.stderr)
        return 2
    print(f"Galaxy chat（home={store.home}，输入 /exit 退出，/new 新对话，/thread <id> 切换线程）", flush=True)
    current_thread = thread_id
    while True:
        try:
            line = input("你> ").strip()
        except (EOFError, KeyboardInterrupt):
            print("")
            break
        if not line:
            continue
        if line in ("/exit", "/quit", "exit", "quit"):
            break
        if line in ("/new", "/reset"):
            current_thread = None
            print("（已切换到新对话）", flush=True)
            continue
        if line.startswith("/thread "):
            current_thread = line[len("/thread ") :].strip() or None
            print(f"（线程：{current_thread or '新对话'}）", flush=True)
            continue
        result = _chat_once(store, line, thread_id=current_thread, stream=stream, as_json=False)
        if result.get("thread_id"):
            current_thread = str(result.get("thread_id"))
    return 0


# ---------------------------------------------------------------------------
# models
# ---------------------------------------------------------------------------


def _sync_after(store: ConfigStore, as_json: bool) -> int:
    res = try_sync_to_hub(store.data, store.env, timeout=10.0)
    if as_json:
        _emit_json(res)
    elif res.get("ok"):
        print(
            f"已同步到 Hub：providers={res.get('providers', {}).get('count')} "
            f"main={res.get('assignments', {}).get('main', {}).get('provider')}::"
            f"{res.get('assignments', {}).get('main', {}).get('model')} "
            f"agents={res.get('assignments', {}).get('agents')} bridge=disabled"
        )
    else:
        print(f"同步到 Hub 失败（{res.get('code')}）：{res.get('error')}", file=sys.stderr)
        print("  配置已保存；Hub 启动后运行 `models sync` 重试。", file=sys.stderr)
        return 1
    return 0


def cmd_models_list(args: argparse.Namespace) -> int:
    store = _make_store(args)
    store.load(create=False)
    cfg = store.data
    client = LLMClient(cfg, store.env)
    models = client.list_models(probe=bool(getattr(args, "probe", False)))
    hub_url = _hub_url(cfg)
    hub_providers: list = []
    hub_info: dict = {"url": hub_url, "reachable": False}
    try:
        st, data, _text = request_json("GET", f"{hub_url}/api/model-providers", timeout=1.0)
        if st < 300 and isinstance(data, dict):
            hub_providers = data.get("providers") if isinstance(data.get("providers"), list) else []
            hub_info = {"url": hub_url, "reachable": True, "count": len(hub_providers)}
    except Exception as exc:  # noqa: BLE001
        hub_info["error"] = str(exc)[:160]
    main = cfg.get("main") if isinstance(cfg.get("main"), dict) else {}
    payload = {
        "ok": True,
        "providers": [masked for masked in (masked_config(cfg, store.env).get("providers") or [])],
        "models": models,
        "all_models": all_model_entries(cfg, store.env),
        "main": main,
        "agents": cfg.get("agents", {}),
        "hub": hub_info,
        "hub_providers": hub_providers,
    }
    if getattr(args, "json", False):
        _emit_json(payload)
        return 0
    print(f"配置文件：{store.path}  （key 已掩码）")
    for p in payload["providers"]:
        key_state = f"configured({p.get('key_source')})" if p.get("api_key_configured") else "MISSING"
        print(f"- {p['id']}  [{p.get('display_name')}]  {p.get('base_url')}  key={key_state} env={p.get('api_key_env') or '-'}")
        for m in p.get("models") or []:
            eff = ",".join(m.get("reasoning_efforts") or []) or "-"
            print(f"    {p['id']}::{m['id']}  efforts={eff}")
    print(f"main: {main.get('provider')}::{main.get('model')} effort={main.get('reasoning_effort') or '-'} fallbacks={len(main.get('fallbacks') or [])}")
    if cfg.get("agents"):
        print("agents: " + ", ".join(f"{k}={v.get('provider')}::{v.get('model')}" for k, v in cfg["agents"].items()))
    if hub_info.get("reachable"):
        print(f"hub providers: {hub_info.get('count')}（{hub_url}）")
    else:
        print(f"hub providers: 不可达（{hub_url}）")
    if getattr(args, "probe", False):
        for pid, entry in models.items():
            if entry.get("warnings"):
                print(f"  probe {pid}: {'；'.join(entry['warnings'])}")
    return 0


def _split_models_arg(raw: Optional[str], existing: list) -> list:
    if not raw:
        return []
    existing_by_id = {m["id"]: m for m in normalize_models(existing)}
    out: list = []
    for token in str(raw).split(","):
        token = token.strip()
        if not token:
            continue
        mid = token
        entry: dict = {"id": mid}
        prev = existing_by_id.get(mid)
        if prev and prev.get("reasoning_efforts"):
            entry["reasoning_efforts"] = list(prev["reasoning_efforts"])
            if prev.get("default_effort"):
                entry["default_effort"] = prev["default_effort"]
        out.append(entry)
    return out


def cmd_models_set_provider(args: argparse.Namespace) -> int:
    store = _make_store(args)
    store.load(create=False)
    cfg = store.data
    pid = str(getattr(args, "id", "") or "").strip()
    if not pid:
        print("--id 必填", file=sys.stderr)
        return 2
    existing = provider_by_id(cfg, pid)
    providers = [dict(p) for p in (cfg.get("providers") or []) if isinstance(p, dict)]
    if existing is not None:
        item = dict(existing)
    else:
        item = {"id": pid, "display_name": pid, "base_url": "", "api_key_env": "", "models": []}
        base_url = str(getattr(args, "base_url", "") or "").strip()
        if not base_url:
            print("新建 provider 需要 --base-url", file=sys.stderr)
            return 2
    if getattr(args, "display_name", None):
        item["display_name"] = str(args.display_name).strip()
    if getattr(args, "base_url", None):
        item["base_url"] = str(args.base_url).strip()
    if getattr(args, "api_key_env", None) is not None:
        val = str(args.api_key_env).strip()
        if val.lower() in ("none", "-"):
            val = ""
        item["api_key_env"] = val
    if getattr(args, "models_json", None):
        try:
            parsed = json.loads(args.models_json)
        except ValueError as exc:
            print(f"--models-json 不是合法 JSON：{exc}", file=sys.stderr)
            return 2
        item["models"] = normalize_models(parsed)
    elif getattr(args, "models", None) is not None:
        item["models"] = _split_models_arg(args.models, item.get("models") or [])
    if getattr(args, "reasoning_efforts", None):
        efforts = [x.strip() for x in str(args.reasoning_efforts).split(",") if x.strip()]
        if efforts:
            models = normalize_models(item.get("models") or [])
            for m in models:
                m["reasoning_efforts"] = list(efforts)
            item["models"] = models
    if getattr(args, "api_key", None):
        item["api_key"] = str(args.api_key).strip()
    if getattr(args, "clear_api_key", False):
        item["api_key"] = None
    if existing is not None:
        providers = [item if p.get("id") == pid else p for p in providers]
    else:
        providers.append(item)
    try:
        store.apply_patch({"providers": providers})
    except StandaloneError as err:
        _print_error(err, as_json=bool(getattr(args, "json", False)))
        return 1
    masked = next((p for p in store.masked().get("providers", []) if p.get("id") == pid), None)
    if getattr(args, "no_sync", False):
        if getattr(args, "json", False):
            _emit_json({"ok": True, "provider": masked, "saved": True, "sync": None})
        else:
            print(f"已保存 provider {pid}（未同步；key 已掩码）")
            if masked:
                print(f"  key={'configured' if masked.get('api_key_configured') else 'MISSING'} env={masked.get('api_key_env') or '-'}")
        return 0
    if getattr(args, "json", False):
        sync = try_sync_to_hub(store.data, store.env, timeout=10.0)
        _emit_json({"ok": bool(sync.get("ok")), "saved": True, "provider": masked, "sync": sync})
        return 0 if sync.get("ok") else 1
    return _sync_after(store, False)


def _parse_fallback_token(token: str) -> Optional[dict]:
    text = str(token or "").strip()
    if not text:
        return None
    effort = ""
    if "@" in text:
        text, effort = text.rsplit("@", 1)
        text = text.strip()
        effort = effort.strip()
    if "::" not in text:
        return None
    prov, model = [x.strip() for x in text.split("::", 1)]
    if not prov or not model:
        return None
    entry: dict = {"provider": prov, "model": model}
    if effort:
        entry["reasoning_effort"] = effort
    return entry


def cmd_models_set_main(args: argparse.Namespace) -> int:
    store = _make_store(args)
    store.load(create=False)
    patch: dict = {"main": {}}
    if getattr(args, "provider", None):
        patch["main"]["provider"] = str(args.provider).strip()
    if getattr(args, "model", None):
        patch["main"]["model"] = str(args.model).strip()
    if getattr(args, "reasoning_effort", None) is not None:
        patch["main"]["reasoning_effort"] = str(args.reasoning_effort).strip()
    if getattr(args, "no_fallbacks", False):
        patch["main"]["fallbacks"] = []
    else:
        raw_fallbacks: list = list(getattr(args, "fallback", None) or [])
        if getattr(args, "fallbacks", None):
            raw_fallbacks += [x for x in str(args.fallbacks).split(",") if x.strip()]
        if raw_fallbacks:
            fbs = []
            for token in raw_fallbacks:
                parsed = _parse_fallback_token(token)
                if parsed is None:
                    print(f"fallback 格式无效：{token}（应为 provider::model 或 provider::model@effort）", file=sys.stderr)
                    return 2
                fbs.append(parsed)
            patch["main"]["fallbacks"] = fbs
    if not patch["main"]:
        print("至少提供 --provider/--model/--reasoning-effort 之一", file=sys.stderr)
        return 2
    try:
        store.apply_patch(patch)
    except StandaloneError as err:
        _print_error(err, as_json=bool(getattr(args, "json", False)))
        return 1
    main = store.data.get("main", {})
    if getattr(args, "no_sync", False):
        if getattr(args, "json", False):
            _emit_json({"ok": True, "saved": True, "main": main, "sync": None})
        else:
            print(f"已保存 main：{main.get('provider')}::{main.get('model')} effort={main.get('reasoning_effort') or '-'}")
        return 0
    if getattr(args, "json", False):
        sync = try_sync_to_hub(store.data, store.env, timeout=10.0)
        _emit_json({"ok": bool(sync.get("ok")), "saved": True, "main": main, "sync": sync})
        return 0 if sync.get("ok") else 1
    return _sync_after(store, False)


def cmd_models_set_agent(args: argparse.Namespace) -> int:
    store = _make_store(args)
    store.load(create=False)
    name = str(getattr(args, "name", "") or "").strip()
    if not name:
        print("--name 必填", file=sys.stderr)
        return 2
    if getattr(args, "clear", False):
        # Keep an explicit empty entry so the sync clears this agent on the Hub.
        patch = {"agents": {name: {"provider": "", "model": "", "reasoning_effort": ""}}}
    else:
        if not getattr(args, "provider", None) or not getattr(args, "model", None):
            print("需要 --provider 与 --model（或 --clear）", file=sys.stderr)
            return 2
        entry: dict = {"provider": str(args.provider).strip(), "model": str(args.model).strip()}
        if getattr(args, "reasoning_effort", None) is not None:
            entry["reasoning_effort"] = str(args.reasoning_effort).strip()
        patch = {"agents": {name: entry}}
    try:
        store.apply_patch(patch)
    except StandaloneError as err:
        _print_error(err, as_json=bool(getattr(args, "json", False)))
        return 1
    if getattr(args, "no_sync", False):
        if getattr(args, "json", False):
            _emit_json({"ok": True, "saved": True, "agents": store.data.get("agents", {}), "sync": None})
        else:
            print(f"已保存 agents（未同步）：{store.data.get('agents', {})}")
        return 0
    if getattr(args, "json", False):
        sync = try_sync_to_hub(store.data, store.env, timeout=10.0)
        _emit_json({"ok": bool(sync.get("ok")), "saved": True, "agents": store.data.get("agents", {}), "sync": sync})
        return 0 if sync.get("ok") else 1
    return _sync_after(store, False)


def cmd_models_sync(args: argparse.Namespace) -> int:
    store = _make_store(args)
    store.load(create=False)
    res = try_sync_to_hub(store.data, store.env, timeout=10.0)
    if getattr(args, "json", False):
        _emit_json(res)
    elif res.get("ok"):
        print(
            f"已同步到 Hub：providers={res.get('providers', {}).get('count')} "
            f"main={res.get('assignments', {}).get('main', {}).get('provider')}::"
            f"{res.get('assignments', {}).get('main', {}).get('model')} bridge=disabled"
        )
    else:
        print(f"同步失败（{res.get('code')}）：{res.get('error')}", file=sys.stderr)
    return 0 if res.get("ok") else 1


# ---------------------------------------------------------------------------
# qq proxy
# ---------------------------------------------------------------------------


def _qq_request(cfg: dict, method: str, path: str, body: Any = None, timeout: float = 30.0, headers: Optional[dict] = None) -> tuple:
    url = _qq_url(cfg) + path
    try:
        status, data, text = request_json(method, url, body=body, headers=headers, timeout=timeout)
        return status, data, text
    except NetError as exc:
        raise StandaloneError(
            f"QQ Bridge 不可达（{_qq_url(cfg)}）：{exc.message}。请先运行 `run`，或单独运行 `python -m galaxy_qq_bridge serve`。",
            code="qq_bridge_unavailable",
            status=503,
        ) from exc


def _qq_ready(cfg: dict, *, as_json: bool = False, headers: Optional[dict] = None) -> bool:
    try:
        status, data, text = request_json("GET", _qq_url(cfg) + "/health", headers=headers, timeout=1.0)
    except NetError as exc:
        _print_error(
            StandaloneError(
                f"QQ Bridge 未运行（{_qq_url(cfg)}）：{exc.message}。请先运行 `run`（会尝试启动桥）或单独运行 `python -m galaxy_qq_bridge serve`。",
                code="qq_bridge_unavailable",
                status=503,
            ),
            as_json=as_json,
        )
        return False
    if status < 200 or status >= 300 or not isinstance(data, dict) or data.get("ok") is False:
        _print_error(
            StandaloneError(
                f"QQ Bridge 健康检查失败（{_qq_url(cfg)}）：HTTP {status} {'' if data else text[:120]}",
                code="qq_bridge_unhealthy",
                status=503,
            ),
            as_json=as_json,
        )
        return False
    return True


def _strip_large_b64(data: Any) -> Any:
    """Mask large embedded base64/data-URL fields (QR images) before printing."""
    import re as _re

    if isinstance(data, dict):
        out = {}
        for k, v in data.items():
            if isinstance(v, str) and len(v) > 2000 and _re.search(r"(base64|b64|data_url|image|png|qr|screenshot)", str(k).lower()):
                out[k] = f"<masked {len(v)} chars>"
            else:
                out[k] = _strip_large_b64(v)
        return out
    if isinstance(data, list):
        return [_strip_large_b64(x) for x in data]
    return data


def cmd_qq(args: argparse.Namespace) -> int:
    store = _make_store(args)
    store.load(create=False)
    cfg = store.data
    action = str(getattr(args, "qq_cmd", "") or "")
    as_json = bool(getattr(args, "json", False))
    headers = _qq_headers(store)
    if not _qq_ready(cfg, as_json=as_json, headers=headers):
        return 1
    try:
        if action == "status":
            st, data, text = _qq_request(cfg, "GET", "/status", timeout=5.0, headers=headers)
        elif action == "ensure":
            body = {
                "download_only": bool(getattr(args, "download_only", False)),
                "no_install": bool(getattr(args, "no_install", False)),
                "force": bool(getattr(args, "force", False)),
            }
            st, data, text = _qq_request(cfg, "POST", "/ensure", body=body, timeout=float(getattr(args, "timeout", 900) or 900), headers=headers)
        elif action == "qr":
            st, data, text = _qq_request(cfg, "GET", "/qq/qr", timeout=10.0, headers=headers)
            # Optional: save base64 PNG when the bridge returns it.
            out_path = getattr(args, "out", None)
            if out_path and isinstance(data, dict) and data.get("ok") is not False:
                import base64

                b64 = None
                for key in (
                    "qr_image_data_url",
                    "image_data_url",
                    "png_base64",
                    "image_base64",
                    "qr_base64",
                    "base64",
                    "png",
                    "image",
                ):
                    val = data.get(key)
                    if isinstance(val, str) and len(val) > 100:
                        b64 = val
                        break
                if b64:
                    raw = b64.split(",", 1)[1] if b64.startswith("data:") else b64
                    try:
                        Path(out_path).parent.mkdir(parents=True, exist_ok=True)
                        Path(out_path).write_bytes(base64.b64decode(raw))
                        if isinstance(data, dict):
                            data = dict(data)
                            data["saved_to"] = str(Path(out_path).resolve())
                    except Exception as exc:  # noqa: BLE001
                        print(f"保存二维码失败：{exc}", file=sys.stderr)
                else:
                    print("桥响应中没有可保存的 base64 二维码数据", file=sys.stderr)
        elif action == "start":
            body = {"confirm_inject": bool(getattr(args, "confirm_inject", False))}
            if getattr(args, "admin_pid", None) is not None:
                body["admin_pid"] = int(args.admin_pid)
            if getattr(args, "bot_pid", None) is not None:
                body["bot_pid"] = int(args.bot_pid)
            if body["confirm_inject"] and not body.get("bot_pid"):
                _print_error(StandaloneError("--confirm-inject 需要同时提供 --bot-pid", code="bad_request", status=400), as_json=as_json)
                return 2
            st, data, text = _qq_request(cfg, "POST", "/qq/start", body=body, timeout=60.0, headers=headers)
        elif action == "stop":
            st, data, text = _qq_request(cfg, "POST", "/qq/stop", body={}, timeout=30.0, headers=headers)
        else:
            print(f"未知 qq 子命令：{action}", file=sys.stderr)
            return 2
    except StandaloneError as err:
        _print_error(err, as_json=as_json)
        return 1
    if isinstance(data, dict) and data.get("ok") is False:
        if as_json:
            _emit_json(data)
        else:
            print(f"QQ Bridge 返回失败（{data.get('code') or 'error'}）：{data.get('error') or data.get('message') or ''}", file=sys.stderr)
            if data.get("hint"):
                print(f"  提示：{data['hint']}", file=sys.stderr)
        return 1
    if st >= 400 or data is None:
        if as_json:
            _emit_json({"ok": False, "code": "qq_bridge_error", "http_status": st, "error": (text or "")[:300]})
        else:
            # May still carry a QR PNG on non-200; show JSON text stripped.
            print(f"QQ Bridge 返回 HTTP {st}：{(text or '')[:300]}", file=sys.stderr)
        return 1
    if as_json:
        _emit_json(_strip_large_b64(data))
    elif action == "qr":
        preview = _strip_large_b64(data)
        print(json.dumps(preview, ensure_ascii=False, indent=2))
        if getattr(args, "out", None):
            print(f"二维码已保存：{Path(args.out).resolve()}" if isinstance(data, dict) and data.get("saved_to") else "（未保存）")
    else:
        print(json.dumps(_strip_large_b64(data), ensure_ascii=False, indent=2))
    return 0


# ---------------------------------------------------------------------------
# doctor
# ---------------------------------------------------------------------------


def cmd_doctor(args: argparse.Namespace) -> int:
    from .services import doctor

    store = _make_store(args)
    payload = doctor(
        store.home,
        env=store.env,
        config_path=str(store.path) if getattr(args, "config", None) else None,
    )
    as_json = bool(getattr(args, "json", False))
    if as_json:
        _emit_json(payload)
    else:
        print(f"Galaxy Standalone doctor  home={payload.get('home')}  config={payload.get('config_path')}")
        for c in payload.get("checks") or []:
            line = f"  {_sym(c['status'])} {c['name']}: {c['detail']}"
            print(line)
            if c.get("hint") and c["status"] in ("warn", "error"):
                print(f"      建议：{c['hint']}")
        errors = payload.get("errors") or []
        warnings = payload.get("warnings") or []
        print(f"结果：{len(payload.get('checks') or [])} 项检查，{len(errors)} 个错误，{len(warnings)} 个警告")
        if errors and not as_json:
            print("请先修复错误项（见上方建议）。")
    strict = bool(getattr(args, "strict", False))
    if payload.get("errors"):
        return 1
    if strict and payload.get("warnings"):
        return 1
    return 0


# ---------------------------------------------------------------------------
# Parser
# ---------------------------------------------------------------------------


def _add_common(p: argparse.ArgumentParser) -> None:
    p.add_argument("--home", default=argparse.SUPPRESS, help="Standalone home 目录（默认 %%LOCALAPPDATA%%\\GalaxyPerson\\standalone 或 GALAXY_STANDALONE_HOME）")
    p.add_argument("--config", default=argparse.SUPPRESS, help="config.json 路径（默认 <home>/config.json）")
    p.add_argument("--json", action="store_true", default=argparse.SUPPRESS, help="输出 JSON")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="python -m galaxy_standalone",
        description="Galaxy Standalone 独立后端（原生零工具主循环 + OpenAI 兼容网关 + 服务编排）",
    )
    parser.add_argument("--version", action="version", version=f"galaxy-standalone {VERSION}")
    parser.add_argument("--home", default=None, help="Standalone home 目录")
    parser.add_argument("--config", default=None, help="config.json 路径")
    parser.add_argument("--json", action="store_true", default=False, help="输出 JSON")
    sub = parser.add_subparsers(dest="command", metavar="<command>")

    p_init = sub.add_parser("init", help="创建 home 目录与默认配置（0600）")
    p_init.add_argument("--force", action="store_true", help="覆盖已有配置（慎用）")
    _add_common(p_init)
    p_init.set_defaults(func=cmd_init)

    p_run = sub.add_parser("run", help="启动 Hub、Phone Runtime、QQ Bridge 与 Gateway")
    p_run.add_argument("--detach", action="store_true", help="后台运行（gateway 子进程 + run/state.json）")
    p_run.add_argument("--no-phone", action="store_true", help="不启动 Phone Runtime")
    p_run.add_argument("--no-qq", action="store_true", help="不启动 QQ Bridge")
    p_run.add_argument("--no-gateway", action="store_true", help="只启动 Hub/Phone/QQ，不跑 Gateway（退出后服务保持运行）")
    _add_common(p_run)
    p_run.set_defaults(func=cmd_run)

    p_serve = sub.add_parser("serve", help="只运行 Gateway（不拉起其他服务）")
    p_serve.add_argument("--host", default=None, help="监听地址（仅回环，默认取配置 gateway.host）")
    p_serve.add_argument("--port", type=int, default=None, help="监听端口（默认取配置 gateway.port）")
    _add_common(p_serve)
    p_serve.set_defaults(func=cmd_serve)

    p_stop = sub.add_parser("stop", help="停止 state.json 中验证属于本 home 的服务")
    _add_common(p_stop)
    p_stop.set_defaults(func=cmd_stop)

    p_status = sub.add_parser("status", help="查看配置（掩码）、健康状态与运行进程")
    _add_common(p_status)
    p_status.set_defaults(func=cmd_status)

    p_chat = sub.add_parser("chat", help="与 Galaxy 对话（优先走 Gateway；交互式无 text 时循环）")
    p_chat.add_argument("text", nargs="*", help="用户文本（省略则进入交互循环）")
    p_chat.add_argument("--thread", default=None, help="线程 ID（同一 thread 多轮复用）")
    p_chat.add_argument("--stream", action="store_true", help="流式输出（SSE）")
    _add_common(p_chat)
    p_chat.set_defaults(func=cmd_chat)

    # models
    p_models = sub.add_parser("models", help="模型/Provider 配置与 Hub 同步")
    _add_common(p_models)
    msub = p_models.add_subparsers(dest="models_cmd", metavar="<subcommand>")

    m_list = msub.add_parser("list", help="列出 providers/models（key 掩码）")
    m_list.add_argument("--probe", action="store_true", help="额外探测各 provider 的 GET /models（失败不阻塞）")
    _add_common(m_list)
    m_list.set_defaults(func=cmd_models_list)

    m_prov = msub.add_parser("set-provider", help="新增/更新 provider 并同步")
    m_prov.add_argument("--id", required=True, help="provider id（[A-Za-z0-9_.-]{1,40}）")
    m_prov.add_argument("--display-name", default=None)
    m_prov.add_argument("--base-url", default=None)
    m_prov.add_argument("--api-key-env", default=None, help="API key 环境变量名（不存储明文 key）")
    m_prov.add_argument("--api-key", default=None, help="字面 API key（0600 配置；绝不回显/日志/同步）")
    m_prov.add_argument("--clear-api-key", action="store_true", help="清除已保存的字面 key")
    m_prov.add_argument("--models", default=None, help="逗号分隔模型 id 列表（如 deepseek-flash,deepseek-chat）")
    m_prov.add_argument("--models-json", default=None, help="模型 JSON 数组（可含 reasoning_efforts/default_effort）")
    m_prov.add_argument("--reasoning-efforts", default=None, help="逗号分隔 reasoning_efforts（应用到该 provider 的模型）")
    m_prov.add_argument("--no-sync", action="store_true", help="只保存配置，不同步到 Hub")
    _add_common(m_prov)
    m_prov.set_defaults(func=cmd_models_set_provider)

    m_main = msub.add_parser("set-main", help="设置主模型/推理强度/回退链并同步")
    m_main.add_argument("--provider", default=None)
    m_main.add_argument("--model", default=None)
    m_main.add_argument("--reasoning-effort", default=None)
    m_main.add_argument("--fallback", action="append", default=None, help="回退项 provider::model 或 provider::model@effort（可重复）")
    m_main.add_argument("--fallbacks", default=None, help="逗号分隔回退链（覆盖现有 fallbacks）")
    m_main.add_argument("--no-fallbacks", action="store_true", help="清空 fallbacks")
    m_main.add_argument("--no-sync", action="store_true")
    _add_common(m_main)
    m_main.set_defaults(func=cmd_models_set_main)

    m_agent = msub.add_parser("set-agent", help="设置维护层 agent 模型并同步")
    m_agent.add_argument("--name", required=True, help="agent 名（如 planner）")
    m_agent.add_argument("--provider", default=None)
    m_agent.add_argument("--model", default=None)
    m_agent.add_argument("--reasoning-effort", default=None)
    m_agent.add_argument("--clear", action="store_true", help="移除该 agent 的模型分配")
    m_agent.add_argument("--no-sync", action="store_true")
    _add_common(m_agent)
    m_agent.set_defaults(func=cmd_models_set_agent)

    m_sync = msub.add_parser("sync", help="把当前配置同步到 Hub（providers + assignments）")
    _add_common(m_sync)
    m_sync.set_defaults(func=cmd_models_sync)

    # qq
    p_qq = sub.add_parser("qq", help="代理到 QQ Bridge（ensure/qr/start/stop/status）")
    _add_common(p_qq)
    qsub = p_qq.add_subparsers(dest="qq_cmd", metavar="<subcommand>")

    q_status = qsub.add_parser("status", help="QQ Bridge 状态")
    _add_common(q_status)
    q_status.set_defaults(func=cmd_qq)

    q_ensure = qsub.add_parser("ensure", help="准备 QQ/NeroNet（由 QQ Bridge 执行；可能下载数百 MB）")
    q_ensure.add_argument("--download-only", action="store_true")
    q_ensure.add_argument("--no-install", action="store_true")
    q_ensure.add_argument("--force", action="store_true")
    q_ensure.add_argument("--timeout", type=float, default=900.0, help="请求超时秒数（默认 900）")
    _add_common(q_ensure)
    q_ensure.set_defaults(func=cmd_qq)

    q_qr = qsub.add_parser("qr", help="截取 QQ 登录二维码")
    q_qr.add_argument("--out", default=None, help="保存 PNG 到路径（若桥返回 base64）")
    _add_common(q_qr)
    q_qr.set_defaults(func=cmd_qq)

    q_start = qsub.add_parser("start", help="启动 QQ 桥接（默认仅待机，不注入；显式 --confirm-inject 才注入）")
    q_start.add_argument("--admin-pid", type=int, default=None)
    q_start.add_argument("--bot-pid", type=int, default=None)
    q_start.add_argument("--confirm-inject", action="store_true", help="显式确认注入（需 --bot-pid）")
    _add_common(q_start)
    q_start.set_defaults(func=cmd_qq)

    q_stop = qsub.add_parser("stop", help="停止 QQ 桥自己管理的 node 桥接进程（不杀 QQ）")
    _add_common(q_stop)
    q_stop.set_defaults(func=cmd_qq)

    p_doc = sub.add_parser("doctor", help="诊断 exe/python/node/端口/keys/包根并提供修复建议")
    p_doc.add_argument("--strict", action="store_true", help="警告也返回非零退出码")
    _add_common(p_doc)
    p_doc.set_defaults(func=cmd_doctor)

    return parser


def main(argv: Optional[list] = None) -> int:
    _configure_console()
    parser = build_parser()
    args = parser.parse_args(argv)
    if not getattr(args, "command", None):
        parser.print_help()
        return 2
    as_json = bool(getattr(args, "json", False))
    try:
        return int(args.func(args) or 0)
    except StandaloneError as err:
        _print_error(err, as_json=as_json)
        return 1
    except KeyboardInterrupt:
        print("\n已中断", file=sys.stderr)
        return 130
    except Exception as exc:  # noqa: BLE001
        if as_json:
            _emit_json({"ok": False, "code": "internal_error", "error": str(exc)[:300]})
        else:
            print(f"内部错误：{type(exc).__name__}: {str(exc)[:300]}", file=sys.stderr)
        return 1


__all__ = ["main", "build_parser"]
