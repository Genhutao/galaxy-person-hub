# Galaxy Person Hub · 分发包（1.0.0）

| 文件 | 用途 | 大小 |
|---|---|---|
| `galaxy-person-plugin-1.0.0.zip` | **完整包**：独立 C++ Hub（exe+源码+Web）+ DSH 插件 + 独立后端/QQ桥 + 306 项 pytest + 51 项 DSH mock + 文档 | 22.3 MiB |
| `dsh-galaxy-person-1.0.0.zip` | **DSH 插件包（可选适配器）**：`dsh-galaxy-person/`（默认零工具；旧 24/12 工具兼容+面板+随包后端）+ `API.md` + DSH mock 测试 + INSTALL | 2.7 MiB |
| `galaxy-person-hub-1.0.0-win64.zip` | **独立运行包（Windows x64）**：`galaxy_person.exe` + Web UI + API/文档，无需源码/测试 | 2.8 MiB |
| `galaxy-standalone-1.0.0.zip` | **独立后端包（首选主程序）**：`galaxy_standalone`（编排+网关+原生零工具主循环）+ `galaxy_qq_bridge` + Phone Runtime + `bin/galaxy_person.exe` + README/config 示例 | 2.7 MiB |
| `galaxy-qq-bridge-1.0.0.zip` | **QQ 桥接独立隔离包**：官方 QQ 最新版解析/下载校验/安全安装 + NeroNet 自动更新 + 安全待机/显式注入 + OneBot/QR/HTTP API（不含 NeroNet/QQ 二进制） | 0.1 MiB |

- 校验：`SHA256SUMS.txt`（本文件同目录）与各 zip 内 `SHA256SUMS.txt`。
- 解压后先读包内 `README.md` / `INSTALL.md`。
- 包内不含 API key、用户数据、`.galaxy-person`、构建中间产物或日志。
- 重新打包：`python galaxy_plugin/scripts/package_zip.py`（在仓库根目录执行）。
