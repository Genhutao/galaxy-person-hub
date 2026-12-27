"""CLI entry point: python -m galaxy_plugin.phone_runtime or direct __main__.py."""
from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path

# When executed as `python galaxy_plugin/phone_runtime/__main__.py`, package
# context is absent; put the repository root on sys.path first.
if __package__ in (None, ""):
    _root = str(Path(__file__).resolve().parents[2])
    if _root not in sys.path:
        sys.path.insert(0, _root)
    __package__ = "galaxy_plugin.phone_runtime"

from .neronet import DEFAULT_NERONET_DIR
from .server import PhoneRuntime, create_server


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Galaxy Phone Runtime sidecar (127.0.0.1)")
    p.add_argument("--host", default="127.0.0.1", help="仅监听回环地址（默认 127.0.0.1）")
    p.add_argument("--port", type=int, default=18094, help="HTTP 监听端口（默认 18094）")
    p.add_argument("--hub-url", default=os.environ.get("GALAXY_HUB_URL", "http://127.0.0.1:18093"), help="Galaxy C++ Hub 地址")
    p.add_argument("--data-dir", default="data/phone_runtime", help="状态/媒体/令牌数据目录")
    p.add_argument("--tools-dir", default=None, help="yt-dlp 工具目录（默认 <data-dir>/tools）")
    p.add_argument("--ffmpeg", default=os.environ.get("FFMPEG", "ffmpeg"), help="ffmpeg 可执行文件路径")
    p.add_argument("--whisper-model", default="tiny", help="无 CC 字幕时使用的本地 Whisper 模型（默认 tiny，CPU 数秒/步；可选 base）")
    p.add_argument("--neronet-dir", default=DEFAULT_NERONET_DIR, help="NeroNet 安装目录")
    p.add_argument("--node-path", default=None, help="Node 24 可执行文件路径（默认优先 I:/AI-myfish-2/runtime/node/node.exe）")
    p.add_argument("--webui-port", type=int, default=15099, help="NeroNet WebUI 端口（避免默认 5099 冲突）")
    p.add_argument("--onebot-http-port", type=int, default=13010, help="OneBot HTTP 服务端口（避免默认 3000 冲突）")
    p.add_argument("--qq-bridge-url", default=os.environ.get("GALAXY_QQ_BRIDGE_URL", ""), help="委托 QQ/NeroNet 管理的独立 galaxy_qq_bridge 地址（默认读取 GALAXY_QQ_BRIDGE_URL；未设置时保持旧内嵌行为）")
    p.add_argument("--allow-local", action="store_true", help="默认不开放内网 URL；即使开启也仅 human actor 显式 allow_local 可访问")
    p.add_argument("--no-workers", action="store_true", help="不启动后台 Outbox/Hub 同步线程（单测用）")
    return p


def main(argv=None) -> int:
    args = build_parser().parse_args(argv)
    if args.host not in ("127.0.0.1", "localhost"):
        print("[phone-runtime] 拒绝绑定非回环地址：手机兼容层只服务本机", file=sys.stderr)
        return 2
    rt = PhoneRuntime(
        hub_url=args.hub_url,
        data_dir=args.data_dir,
        ffmpeg=args.ffmpeg,
        whisper_model=args.whisper_model,
        neronet_dir=args.neronet_dir,
        node_path=args.node_path,
        port=args.port,
        tools_dir=args.tools_dir,
        allow_local=args.allow_local,
        start_workers=not args.no_workers,
        webui_port=args.webui_port,
        onebot_http_port=args.onebot_http_port,
        qq_bridge_url=(args.qq_bridge_url or "").strip() or None,
    )
    httpd = create_server(host=args.host, port=args.port, runtime=rt)
    actual_port = httpd.server_address[1]
    print(f"[phone-runtime] listening on http://{args.host}:{actual_port} hub={args.hub_url} data={Path(args.data_dir).resolve()}", flush=True)
    try:
        httpd.serve_forever(poll_interval=0.25)
    except KeyboardInterrupt:
        pass
    finally:
        httpd.server_close()
        rt.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
