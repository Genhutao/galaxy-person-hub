"""CLI: python -m galaxy_qq_bridge [--home DIR] <command> ... (isolated QQ Bridge)."""
from __future__ import annotations

import argparse
import base64
import json
import re
import sys
from pathlib import Path
from typing import Any, Dict, Optional

from . import __version__
from .bridge import BridgeService, create_server
from .compat import BridgeError, redact_text
from .config import admin_key, is_loopback_host, load_config, mask_config, resolve_home

SAFE_ARCH = ("auto", "x64", "arm64", "x86")


def _home_parent() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(add_help=False)
    p.add_argument("--home", default=argparse.SUPPRESS, help="桥数据目录（默认 ~/.galaxy-qq-bridge 或 QQ_BRIDGE_HOME）")
    return p


def build_parser() -> argparse.ArgumentParser:
    hp = _home_parent()
    p = argparse.ArgumentParser(prog="galaxy_qq_bridge", description="Galaxy QQ Bridge 独立隔离包（127.0.0.1）")
    p.add_argument("--home", default=None, help="桥数据目录（默认 ~/.galaxy-qq-bridge 或 QQ_BRIDGE_HOME；放在子命令前后均可）")
    sub = p.add_subparsers(dest="cmd", required=True)

    s = sub.add_parser("serve", parents=[hp], help="启动本地 HTTP API（默认 127.0.0.1:18095）")
    s.add_argument("--host", default=None, help="仅允许 127.0.0.1/localhost")
    s.add_argument("--port", type=int, default=None, help="监听端口（默认 18095）")
    s.add_argument("--ingest-url", default=None, help="Phone Runtime 事件接收地址（默认 http://127.0.0.1:18094/qq/onebot）")
    s.add_argument("--hub-url", default=None, help="Hub 回退地址（默认 http://127.0.0.1:18093）")
    s.add_argument("--qq-path", default=None, help="自定义 QQ.exe 路径（只读检测）")
    s.add_argument("--node-path", default=None, help="Node.js >=20 可执行文件路径")
    s.add_argument("--neronet-dir", default=None, help="NeroNet 安装目录（默认 <home>/neronet）")
    s.add_argument("--admin-pid", type=int, default=None, help="默认待机排除的 QQ 主进程 PID")
    s.add_argument("--onebot-port", type=int, default=None, help="OneBot HTTP 端口（默认 13010）")
    s.add_argument("--onebot-ws-port", type=int, default=None, help="OneBot WS 端口（默认 onebot-port+1）")
    s.add_argument("--webui-port", type=int, default=None, help="NeroNet WebUI 端口（默认 15099）")

    sub.add_parser("status", parents=[hp], help="输出 QQ / NeroNet / OneBot 状态（不含 token/QR）")
    sub.add_parser("health", parents=[hp], help="轻量健康检查")

    s = sub.add_parser("ensure", parents=[hp], help="准备 QQ + NeroNet：下载/校验/（无 QQ 运行时）静默安装")
    s.add_argument("--download-only", action="store_true", help="只下载并校验，不安装/不升级")
    s.add_argument("--no-install", action="store_true", help="不执行安装（QQ 与 NeroNet 均不应用）")
    s.add_argument("--force", action="store_true", help="即使已是最新也重新下载 QQ")
    s.add_argument("--force-install", action="store_true", help="显式允许在 QQ 运行时仍尝试静默安装（仍不结束 QQ）")
    s.add_argument("--qq-only", action="store_true", help="只准备 QQ")
    s.add_argument("--neronet-only", action="store_true", help="只准备 NeroNet")
    s.add_argument("--arch", choices=SAFE_ARCH, default=None, help="QQ 架构偏好（默认 auto：x64 优先）")

    s = sub.add_parser("qr", parents=[hp], help="截取官方 QQ 登录窗口二维码（base64 PNG；不写日志）")
    s.add_argument("--out", default=None, help="把 PNG 保存到指定文件（stdout 不再输出 base64）")
    s.add_argument("--hwnd", type=int, default=None, help="指定窗口句柄（可选）")

    s = sub.add_parser("start", parents=[hp], help="启动 NeroNet 桥（默认安全待机 -AdminPid；-BotPid 需显式确认）")
    s.add_argument("--admin-pid", type=int, default=None, help="排除的 QQ 进程 PID（默认自动取 QQ 主窗口）")
    s.add_argument("--bot-pid", type=int, default=None, help="显式要接入的 QQ PID（必须同时 --confirm-inject）")
    s.add_argument("--confirm-inject", action="store_true", help="显式确认注入 bot_pid 指定的 QQ 进程")

    sub.add_parser("stop", parents=[hp], help="只停止本桥启动并校验通过的 node 进程（不杀 QQ/外部 NeroNet）")
    sub.add_parser("onebot-status", parents=[hp], help="探测 OneBot HTTP 在线状态")
    sub.add_parser("config", parents=[hp], help="输出生效配置（密钥/令牌掩码）")
    sub.add_parser("open-qq", parents=[hp], help="显式启动官方 QQ（不关闭已有进程）")

    s = sub.add_parser("download", parents=[hp], help="仅下载并计算 sha256 官方 QQ 安装包")
    s.add_argument("--force", action="store_true", help="忽略已下载缓存重新下载")
    s.add_argument("--arch", choices=SAFE_ARCH, default=None)
    s = sub.add_parser("install", parents=[hp], help="准备并尽可能静默安装最新官方 QQ")
    s.add_argument("--force", action="store_true")
    s.add_argument("--force-install", action="store_true", help="显式允许在 QQ 运行时仍尝试安装（仍不结束 QQ）")
    s.add_argument("--arch", choices=SAFE_ARCH, default=None)
    s = sub.add_parser("neronet-install", parents=[hp], help="仅下载/安装/更新 NeroNet（不处理 QQ；等价 POST /qq/neronet/install）")
    s.add_argument("--background", action="store_true", help="后台执行并立即返回 started")
    s.add_argument("--download-only", action="store_true", help="只下载并校验 SHA256，不解压/不升级")
    s = sub.add_parser("configure", parents=[hp], help="生成/更新 NeroNet OneBot 配置（需已绑定账号）")
    s.add_argument("--restart", action="store_true", default=None, help="配置后重启本桥自有 node")

    s = sub.add_parser("onebot-call", parents=[hp], help="代理调用 OneBot HTTP 动作（token 不出桥）")
    s.add_argument("action", help="OneBot 动作，如 get_status / send_private_msg")
    s.add_argument("--params", default="{}", help="动作参数 JSON 对象（默认 {}）")
    s.add_argument("--timeout", type=float, default=5.0, help="OneBot 超时秒（0.1..30）")

    s = sub.add_parser("onebot-event", parents=[hp], help="接收并转发一条 OneBot 事件（JSON 文件或 stdin）")
    s.add_argument("--file", default=None, help="事件 JSON 文件；默认读 stdin")
    s.add_argument("--token", default=None, help="可选：事件令牌（写入 Authorization: Bearer <token>）")

    sub.add_parser("isolated-status", parents=[hp], help="专属隔离 QQ 与自动桥接状态")
    s = sub.add_parser("isolated-prepare", parents=[hp], help="复制官方 QQ 到专属隔离目录（不触碰主 QQ）")
    s.add_argument("--force", action="store_true", help="即使已就绪也重新复制")
    s.add_argument("--source", default=None, help="源 QQ.exe（默认官方安装/qq_path）")
    s = sub.add_parser("isolated-launch", parents=[hp], help="启动专属 QQ 并弹出专属登录页（不自动登录主 QQ）")
    s.add_argument("--source", default=None, help="源 QQ.exe（未准备时先复制）")
    sub.add_parser("isolated-stop", parents=[hp], help="只停止专属 QQ 与本桥自有 NeroNet；不触碰主 QQ")
    s = sub.add_parser("isolated-update", parents=[hp], help="从源安装同步专属 QQ 副本（可自动重启）")
    s.add_argument("--force", action="store_true", help="强制重新同步")
    s.add_argument("--source", default=None, help="源 QQ.exe")
    s.add_argument("--relaunch", action="store_true", help="同步完成后重启专属 QQ")
    s = sub.add_parser("isolated-qr", parents=[hp], help="截取专属 QQ 登录窗口二维码（仅专属进程窗口）")
    s.add_argument("--out", default=None, help="把 PNG 保存到指定文件")
    sub.add_parser("isolated-bridge-restart", parents=[hp], help="重置并重新自动桥接专属 QQ")
    return p


def _resolve_path(home: Path, value: Any) -> str:
    p = Path(str(value).strip().strip('"'))
    if not p.is_absolute():
        p = home / p
    return str(p)


def _apply_serve_args(home: Path, cfg: Dict[str, Any], args: argparse.Namespace) -> None:
    if args.host is not None:
        cfg["host"] = args.host
    if args.port is not None:
        old_port = int(cfg["port"])
        if not cfg.get("onebot_post_url") or cfg.get("onebot_post_url") == f"http://127.0.0.1:{old_port}/onebot":
            cfg["onebot_post_url"] = f"http://127.0.0.1:{int(args.port)}/onebot"
        cfg["port"] = int(args.port)
        if args.ingest_url is None and cfg.get("ingest_url") == "http://127.0.0.1:18094/qq/onebot":
            pass
    for key, attr in (("ingest_url", "ingest_url"), ("hub_url", "hub_url")):
        val = getattr(args, attr, None)
        if val is not None:
            cfg[key] = val
    if args.qq_path is not None:
        cfg["qq_path"] = _resolve_path(home, args.qq_path) if args.qq_path.strip() else ""
    if args.node_path is not None:
        cfg["node_path"] = _resolve_path(home, args.node_path) if args.node_path.strip() else ""
    if args.neronet_dir is not None:
        cfg["neronet_dir"] = _resolve_path(home, args.neronet_dir)
    if args.admin_pid is not None:
        cfg["default_admin_pid"] = int(args.admin_pid)
    if args.onebot_port is not None:
        cfg["onebot_http_port"] = int(args.onebot_port)
        if args.onebot_ws_port is None:
            cfg["onebot_ws_port"] = int(args.onebot_port) + 1
    if args.onebot_ws_port is not None:
        cfg["onebot_ws_port"] = int(args.onebot_ws_port)
    if args.webui_port is not None:
        cfg["webui_port"] = int(args.webui_port)


def _build_service(home: Path, cfg: Dict[str, Any]) -> BridgeService:
    return BridgeService(home, cfg)


def _print(obj: Any) -> None:
    print(json.dumps(obj, ensure_ascii=False, indent=2))


def _run_serve(home: Path, cfg: Dict[str, Any]) -> int:
    host = str(cfg.get("host") or "127.0.0.1")
    if not is_loopback_host(host):
        _print({"ok": False, "code": "forbidden_host", "error": "QQ Bridge 只允许绑定 127.0.0.1/localhost"})
        return 2
    service = _build_service(home, cfg)
    try:
        httpd = create_server(host, int(cfg["port"]), service)
    except Exception as e:
        _print({"ok": False, "code": "bind_failed", "error": f"{type(e).__name__}: {redact_text(str(e), 140)}"})
        return 1
    actual_port = int(httpd.server_address[1])
    service.start_background()  # isolated-QQ auto-bridge supervisor (no-op when disabled)
    print(f"[galaxy-qq-bridge] listening on http://{host}:{actual_port} home={home} (loopback only)", flush=True)
    try:
        httpd.serve_forever(poll_interval=0.25)
    except KeyboardInterrupt:
        pass
    finally:
        try:
            httpd.server_close()
        except Exception:
            pass
        service.shutdown()  # only owned node; never QQ/external
    return 0


def _qr_save(out_path: str, res: Dict[str, Any]) -> Dict[str, Any]:
    data_url = res.get("qr_image_data_url") or res.get("image_data_url") or res.get("data_url") or ""
    if not isinstance(data_url, str) or not data_url.startswith("data:image/png;base64,"):
        return {"ok": False, "code": "qr_capture_failed", "error": "QR 结果缺少 base64 PNG 数据", "hwnd": res.get("hwnd")}
    try:
        raw = base64.b64decode(data_url.split(",", 1)[1], validate=True)
    except Exception as e:
        return {"ok": False, "code": "qr_capture_failed", "error": f"QR base64 解码失败：{type(e).__name__}", "hwnd": res.get("hwnd")}
    if not raw.startswith(b"\x89PNG\r\n\x1a\n"):
        return {"ok": False, "code": "qr_capture_failed", "error": "QR 数据不是 PNG", "hwnd": res.get("hwnd")}
    p = Path(out_path).expanduser()
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_bytes(raw)
    try:
        import os
        os.chmod(p, 0o600)
    except OSError:
        pass
    return {
        "ok": True,
        "code": res.get("code", ""),
        "mode": res.get("mode", ""),
        "hwnd": res.get("hwnd"),
        "width": res.get("width"),
        "height": res.get("height"),
        "title": res.get("title", ""),
        "likely_logged_in": res.get("likely_logged_in"),
        "saved": str(p.resolve()),
        "bytes": len(raw),
        "note": "QR 图像已写入文件（0600 尽力而为）；stdout 未输出 base64，避免日志泄露。",
    }


def _run_command(args: argparse.Namespace, service: BridgeService, home: Path) -> int:
    cmd = args.cmd
    if cmd == "status":
        res = service.status()
    elif cmd == "health":
        res = service.health()
    elif cmd == "ensure":
        body = {
            "download_only": bool(args.download_only), "no_install": bool(args.no_install),
            "force": bool(args.force), "force_install": bool(args.force_install),
            "qq_only": bool(args.qq_only), "neronet_only": bool(args.neronet_only),
        }
        if args.arch:
            body["arch"] = args.arch
        res = service.ensure(body)
    elif cmd == "qr":
        res = service.qr(hwnd=args.hwnd)
        if args.out:
            if res.get("ok"):
                res = _qr_save(args.out, res)
            else:
                res = {k: v for k, v in res.items() if "data_url" not in k}
    elif cmd == "start":
        body: Dict[str, Any] = {"confirm_inject": bool(args.confirm_inject)}
        if args.bot_pid is not None:
            body["bot_pid"] = int(args.bot_pid)
        if args.admin_pid is not None:
            body["admin_pid"] = int(args.admin_pid)
        res = service.start(body)
    elif cmd == "stop":
        res = service.stop({})
    elif cmd == "isolated-status":
        res = service.isolated_status()
    elif cmd == "isolated-prepare":
        res = service.isolated_prepare({"force": bool(args.force), "source": args.source})
    elif cmd == "isolated-launch":
        res = service.isolated_launch({"source": args.source})
    elif cmd == "isolated-stop":
        res = service.isolated_stop({})
    elif cmd == "isolated-update":
        res = service.isolated_update({"force": bool(args.force), "source": args.source,
                                       "relaunch": bool(args.relaunch) if args.relaunch else None})
    elif cmd == "isolated-qr":
        res = service.isolated_qr()
        if args.out and res.get("ok") and not res.get("no_qr"):
            res = service.isolated.qr_save(args.out)
    elif cmd == "isolated-bridge-restart":
        res = service.isolated_bridge_restart({})
    elif cmd == "onebot-status":
        res = service.onebot_status()
    elif cmd == "open-qq":
        res = service.open_qq()
    elif cmd == "download":
        body = {"force": bool(args.force)}
        if args.arch:
            body["arch"] = args.arch
        res = service.qq_download(body)
    elif cmd == "install":
        body = {"force": bool(args.force), "force_install": bool(args.force_install)}
        if args.arch:
            body["arch"] = args.arch
        res = service.qq_install(body)
    elif cmd == "neronet-install":
        res = service.neronet_install({"background": bool(args.background), "download_only": bool(args.download_only)})
    elif cmd == "configure":
        body = {"best_effort": True}
        if args.restart is True:
            body["restart"] = True
        res = service.configure(body)
    elif cmd == "onebot-call":
        try:
            params = json.loads(args.params) if args.params else {}
        except Exception:
            _print({"ok": False, "code": "invalid_params", "error": "--params 必须是 JSON 对象"})
            return 2
        if not isinstance(params, dict):
            _print({"ok": False, "code": "invalid_params", "error": "--params 必须是 JSON 对象"})
            return 2
        res = service.onebot_call({"action": args.action, "params": params, "timeout": float(args.timeout)})
    elif cmd == "onebot-event":
        if args.file:
            try:
                raw = Path(args.file).read_bytes()
            except Exception as e:
                _print({"ok": False, "code": "invalid_request", "error": f"无法读取事件文件：{type(e).__name__}"})
                return 2
        else:
            raw = sys.stdin.buffer.read()
        headers = {"Content-Type": "application/json"}
        if args.token:
            headers["Authorization"] = "Bearer " + str(args.token)
        res = service.onebot_ingest(raw, headers)
        res.pop("_http_status", None)
    else:
        _print({"ok": False, "code": "invalid_request", "error": f"未知命令 {cmd}"})
        return 2
    if not isinstance(res, dict):
        res = {"ok": False, "code": "cli_error", "error": "命令返回格式异常"}
    _print(res)
    return 0 if res.get("ok", True) else 1


def main(argv=None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    home = resolve_home(getattr(args, "home", None))
    try:
        if args.cmd == "config":
            cfg = load_config(home)
            _print({
                "ok": True,
                "service": "galaxy-qq-bridge",
                "version": __version__,
                "home": str(home),
                "config_file": str(home / "config.json"),
                "admin_key_configured": bool(admin_key(cfg)),
                "onebot_post_token_configured": bool(cfg.get("onebot_post_token")),
                "config": mask_config(cfg),
            })
            return 0
        cfg = load_config(home)
        if args.cmd == "serve":
            _apply_serve_args(home, cfg, args)
            if int(cfg.get("port", 0)) < 0 or int(cfg.get("port", 0)) > 65535:
                _print({"ok": False, "code": "config_invalid", "error": "port 超出范围"})
                return 2
            for k in ("onebot_http_port", "onebot_ws_port", "webui_port"):
                if not (1 <= int(cfg.get(k, 0)) <= 65535):
                    _print({"ok": False, "code": "config_invalid", "error": f"{k} 超出范围"})
                    return 2
            return _run_serve(home, cfg)
        service = _build_service(home, cfg)
        return _run_command(args, service, home)
    except BridgeError as e:
        _print({"ok": False, "code": e.code, "error": redact_text(str(e), 240)})
        return 2
    except Exception as e:
        _print({"ok": False, "code": "cli_error", "error": redact_text(f"{type(e).__name__}: {e}", 240)})
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
