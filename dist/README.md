# Galaxy Person Hub · 分发包（1.0.0 · 2026-12-28 更新）

| 文件 | 用途 | 大小 |
|---|---|---|
| `galaxy-standalone-1.0.0.zip` | **独立主程序包（首选）**：`galaxy_standalone`（编排+网关+同源 `/ui/` 托管与 `/gateway/*` 代理+原生零工具主循环）+ 更新后的 `galaxy_qq_bridge`（含 `/qq/installers` 与缓存包安装）+ Phone Runtime + `bin/galaxy_person.exe`（含用户目录、实时世界时钟、L4 初始身份、Provider 直接 Key/扫描、一键路由）+ **Flutter Web UI（`ui/`，2026-12-28 新构建）** + README/config 示例 | 16.3 MiB |
| `galaxy-ui-windows-x64-1.0.0.zip` | **Flutter Windows 桌面端**（2026-12-28 重建）：`galaxy_ui.exe`（窗口标题 Galaxy Person Hub）+ `flutter_windows.dll` + `data/`；默认连接 `http://127.0.0.1:18096`（需先启动独立后端） | 12.3 MiB |
| `galaxy-person-plugin-1.0.0.zip` | **完整包**：独立 C++ Hub（exe+源码）+ DSH 插件 + 独立后端/QQ 桥 + **Flutter UI 源码/测试/E2E 工具/截图（`galaxy_ui/`）** + 全部 pytest（含 6 项改进后端测试与 QQ 安装包测试）+ DSH mock + 文档 | 19.4 MiB |
| `dsh-galaxy-person-1.0.0.zip` | **DSH 插件包（可选适配器）**：`dsh-galaxy-person/`（默认零工具；旧 24/12 工具兼容+面板+随包后端）+ `API.md` + DSH mock 测试 + INSTALL | 2.7 MiB |
| `galaxy-person-hub-1.0.0-win64.zip` | **独立运行包（Windows x64，无 Python 网关）**：`galaxy_person.exe`（含 `/api/users`、实时时钟、L4 1000 字与初始身份、Provider 直接 Key/扫描）+ 旧 Web 控制台 + API/文档 | 2.7 MiB |
| `galaxy-qq-bridge-1.0.0.zip` | **QQ 桥接独立隔离包**：官方 QQ 解析/下载校验/安全安装 + NeroNet 自动更新 + 安全待机/显式注入 + OneBot/QR/HTTP API + **安装包列表与缓存包选择安装**（不含 NeroNet/QQ 二进制） | 0.07 MiB |

- 校验：`SHA256SUMS.txt`（本文件同目录）。
- 解压后先读包内 `README.md` / `INSTALL.md`。
- 包内不含真实 API key、用户数据、`.galaxy-person`、构建中间产物或日志。
- **Flutter UI**：源码、文档与效果截图在 `galaxy_ui/`（见 [`galaxy_ui/README.md`](../galaxy_ui/README.md) 与 `galaxy_ui/docs/screenshots/`）；`galaxy-standalone` 包内 `ui/` 即构建产物，解压后启动 `run` 即可访问 `http://127.0.0.1:18096/ui/`；Windows 桌面端为 `galaxy-ui-windows-x64-1.0.0.zip`。
- **2026-12-28 本轮增强**：QQ 页面去除冗余安全文案并新增安装包列表/逐包安装；L4 核心自我上限 200→1000 字并新增「写入初始身份」；世界时钟默认跟随真实时间 + 「同步现实时间」；模型页「一键设置全部 + 思考强度」；Provider 编辑直接填写/覆盖 API Key（可写不可读、脱敏显示）并支持扫描模型。
- 重新打包：`python galaxy_plugin/scripts/package_zip.py`，随后 `python galaxy_plugin/scripts/package_standalone.py --ui-dir galaxy_ui/build/web`；桌面端 `cd galaxy_ui && flutter build windows --release` 后打包 `build/windows/x64/runner/Release`。
- 本轮验证：Galaxy pytest **347 passed, 1 skipped**、C++ `--selftest` ALL PASSED、DSH mock 51 passed、Flutter widget 56 passed、Playwright 真实浏览器 E2E **22/22 + 50/50**、`dart analyze` 0 error/0 warning；详见 `STANDALONE_ACCEPTANCE.md §8/§9`。
