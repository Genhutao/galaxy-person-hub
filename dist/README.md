# Galaxy Person Hub · 分发包（1.0.0 · 2026-12-29 更新）

| 文件 | 用途 | 大小 |
|---|---|---|
| `galaxy-ui-windows-x64-1.0.0.zip` | **Windows 桌面端（极简桌面版 · 首选桌面形态）**：`galaxy_ui.exe`（窗口标题 Galaxy Person Hub；Win11 深色标题栏/墨色 + 极简应用图标 + 新极简 UI 皮肤）+ `flutter_windows.dll` + `data/` + `Start Galaxy Person Hub.cmd` 启动器（自动确认/启动本机 18096 后端）+ README | 12.3 MiB |
| `galaxy-standalone-1.0.0.zip` | **独立主程序包（后端 + Web）**：`galaxy_standalone` + `galaxy_qq_bridge` + Phone Runtime + `bin/galaxy_person.exe`（world_narrator、L4 初始身份、Provider 直接 Key/扫描、手机门控）+ Flutter Web UI（`ui/`，原深空主题）+ README/config 示例 | 16.4 MiB |
| `galaxy-person-plugin-1.0.0.zip` | **完整包**：独立 C++ Hub（exe+源码）+ DSH 插件 + 独立后端/QQ 桥 + **Flutter UI 源码/测试/E2E/桌面皮肤/截图（`galaxy_ui/`）** + 全部 pytest + DSH mock + 文档 + 架构导图 | 20.8 MiB |
| `dsh-galaxy-person-1.0.0.zip` | **DSH 插件包（可选适配器）**：`dsh-galaxy-person/` + `API.md` + DSH mock 测试 + INSTALL | 2.7 MiB |
| `galaxy-person-hub-1.0.0-win64.zip` | **独立运行包（Windows x64，无 Python 网关）**：`galaxy_person.exe` + 旧 Web 控制台 + API/文档 | 2.8 MiB |
| `galaxy-qq-bridge-1.0.0.zip` | **QQ 桥接独立隔离包**：官方 QQ 解析/下载校验/安全安装 + NeroNet 自动更新 + 安全待机/显式注入 + OneBot/QR/HTTP API + 安装包列表与缓存包选择安装 | 0.07 MiB |

- 校验：`SHA256SUMS.txt`（本文件同目录）。解压后先读包内 `README.md` / `README.txt` / `INSTALL.md`。
- 包内不含真实 API key、用户数据、`.galaxy-person`、构建中间产物或日志。
- **Windows 桌面端（极简桌面版）**：解压 `galaxy-ui-windows-x64-1.0.0.zip`，双击 `Start Galaxy Person Hub.cmd`（本机已有 18096 后端时直接复用；未运行且 `I:\AI-myfish-2\standalone-app` 存在时自动 `run --detach`），或直接运行 `galaxy_ui.exe`（需 127.0.0.1:18096 在线）。桌面皮肤：暖石墨中性 + 单一玉色 jade、柔和漂移光场（无星空/网格/花纹）、细边平卡 + 柔影、页面淡入位移、侧栏错峰/指示条、卡片悬停轻抬、按钮按压、呼吸点、数字缓动、叙事淡入等柔和动效；Win11 深色标题栏 + 极简图标 + 最小 1120×700。Web 端保持原深空主题（同一代码库，`--dart-define=DESKTOP_SKIN=true` 编译桌面皮肤）。
- **Flutter UI**：源码、文档、截图在 `galaxy_ui/`（[`galaxy_ui/README.md`](../galaxy_ui/README.md)、`galaxy_ui/docs/screenshots/20..27_desktop_*.jpg`）；架构导图见 `docs/maintenance-layer-mindmap.png` 与 `docs/ideal-single-loop-mindmap.png`。
- **2026-12-28**：QQ 安装包列表/逐包安装；L4 1000 字 + 写入初始身份；实时世界时钟 + 同步现实时间；一键设置全部 + 思考强度；Provider 直填 Key/扫描；删强制 AI 动作按钮 + 只读手机 + 手机门控收紧；world_narrator（第 11 角色）AI 世界叙事 + 工具引用 + 环境总信息 + 11 agent；世界叙事面板。
- **2026-12-29 本轮**：Windows 桌面端极简皮肤（`DESKTOP_SKIN`）：新配色/柔光背景/平卡细边/柔和动效/极简侧栏顶栏/页头/总览/用户星图/世界/模型/QQ/记忆等；Win32 深色标题栏、最小窗口、深色背景、新图标；桌面启动器；`desktop_smoke.py` 24/24；桌面真机启动验证（窗口标题 `Galaxy Person Hub`、深色标题栏、真实 18096 数据与对话框可用）。
- 验证汇总：Galaxy pytest 全量 **349 passed, 1 skipped**、C++ `--selftest` ALL PASSED、DSH mock 51 passed、Flutter widget **56 passed**、`dart analyze` 0 error/0 warning、Playwright E2E（原深空 Web）**22/22 + 67/67**、桌面皮肤浏览器冒烟 **24/24**；详见 `STANDALONE_ACCEPTANCE.md §8–§12`。
