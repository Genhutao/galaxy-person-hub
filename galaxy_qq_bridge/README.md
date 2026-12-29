# galaxy_qq_bridge — Galaxy QQ 登录桥接独立隔离包

> 版本 1.0.0。默认只监听 `127.0.0.1:18095`，纯 Python 标准库 + Windows ctypes/Win32，
> **不依赖 DSH、不依赖 Galaxy Hub、不 import `galaxy_plugin`**；可单独运行，也可被
> Phone Runtime 通过 `GALAXY_QQ_BRIDGE_URL` 委托、被 `galaxy_standalone` 拉起。

## 0. 推荐用法：专属隔离 QQ 一键自动接入（无候选窗口）

默认推荐主程序使用**专属 QQ 独立副本 + 独立 profile + 独立 NeroNet 数据目录**模式（完整设计见 [`ISOLATED_QQ.md`](ISOLATED_QQ.md)）：

- 一键接口：`POST /qq/isolated/connect`（或点界面「一键接入」）→ 自动准备/启动专属 QQ 登录页 → 用户手机扫码 → 自动捕捉专属进程账号并写入 NeroNet 绑定与 OneBot 配置 → 自动桥接就绪（NeroNet 程序本体缺失时也会后台自动安装）。
- 全程**无候选窗口选择**、不注入/结束主 QQ；旧 `GET /qq/qr` 在专属模式下也只截专属登录窗并剥离 `candidate_windows`。
- 桥接就绪后，`/status`、`/onebot/status`、`/onebot/call`、`/qq/configure` 自动路由到隔离 NeroNet 实例（OneBot token 自动配置，无需手动 `/qq/configure`）。

## 1. 能力

- **官方 QQ 自动准备**：从官方 `pcConfig.json` 解析最新 Windows 版本（实测 `9.9.38`）与
  `ntDownloadX64Url`（arm64/x86 备选），下载到 `<home>/downloads/QQ_<version>_win-<arch>.exe`，
  记录 sha256（`state/qq_download.json`，0600 尽力而为）；`Get-AuthenticodeSignature`
  要求 `Status=Valid` 且证书主题含 `Tencent`，否则拒绝自动安装并保留下载文件
  （`code:"qq_signature_invalid"`）。仅当已安装版本低于最新且**当前没有 QQ 进程**时，
  静默执行 `QQ_xxx.exe /S`（`CREATE_NO_WINDOW`，900s 超时），随后只读重检测。
- **官方下载不可用时的 GitHub 镜像回退**：部分网络/代理对 `qqdl.gtimg.cn` 返回 403/404/
  超时（实测 403）时，自动回退 `Rodert/qq-versions` 最新 release（`mirror_fallback:true`
  默认开启）：优先选与官方最新版本一致的镜像资产，否则选镜像中最高 `x64` 版本（按所请求
  架构回退 arm64/x86）；必须用镜像 `SHA256SUMS.txt` 严格校验（不匹配删除文件并拒绝），
  记录 `source:"mirror"`、`version/selected_version`、`asset_name`、`file`、`url`、`sha256`，
  并在结果/状态中明确 `official_download_unavailable:true`、`official_error`、
  `download_source:"mirror"`、`latest_version`（官方最新）与 `selected_version`（实际镜像
  版本）；镜像版本不高于已安装版本时不会静默降级安装；下载的 exe 仍走 Authenticode 校验
  后才允许安装。设置 `mirror_fallback:false` 可禁用回退。
- **适配注入器 NeroNet 自动准备**：从 GitHub `RinkaSK/NeroNet` latest release 解析
  `NeroNet-<ver>-win-x64.zip`、`SHA256SUMS.txt`（严格校验；`.minisig` 尽力下载并记录），
  首次安装逐条安全解压（防 zip-slip/绝对路径/符号链接），已有安装优先执行官方
  `node app/index.mjs upgrade <zip>`（保留 `data/`，失败保留原版本并报
  `neronet_upgrade_failed`）。**不打包/不下载 NeroNet 二进制、不打包/不下载 Node**。
- **登录二维码截取**：复用纯 Win32 `PrintWindow` 逻辑截取官方 QQ 登录窗口（默认 QQ 登录窗
  260..560 × 480..760、标题 `QQ`），返回 base64 PNG + 窗口元数据；无窗口时
  `code:"qq_window_not_found"`；**不写日志、不读聊天内容**。
- **安全启停/注入门控**：`start` 默认只待机：`node app/index.mjs start -AdminPid <QQ主进程>`，
  **只有显式 `confirm_inject:true` 且给出 `bot_pid` 才追加 `-BotPid`**；端口被占用时默认
  `code:"port_in_use"` 拒绝启动（不会结束占用者）；`stop` 仅结束**本桥启动且 node 路径
  校验通过**的自有进程，绝不 `taskkill` QQ 或外部 NeroNet。
- **OneBot v11 中转**：`POST /onebot` 接收事件（可选 `onebot_post_token` 校验）→ 原 body/
  原 headers 转发 `ingest_url`（成功优先）→ 失败回退 `hub_url + /api/ingress/qq`，带超时/
  重试；`POST /onebot/call` 代理 OneBot HTTP 动作（`Authorization: Bearer` 由桥内部读取
  私有 token 注入，token 不出现在响应/日志）；`GET /onebot/status` 探测在线。

## 2. 安全边界（必读）

1. **绝不关闭/结束/注入用户个人 QQ**：全包没有系统强杀命令（taskkill 等）；QQ 检测/版本读取/进程枚举均为
   只读（Win32 Toolhelp32 快照、`winreg` 只读、注册表/常见路径；版本经 Win32 版本 API）。
   只有显式 `start` 且 `confirm_inject:true` + `bot_pid` 才会带 `-BotPid`。
2. **QQ 运行时不自动安装**：检测到 `QQ.exe` 在运行 → 只下载/校验，返回
   `pending_install:true, reason:"qq_running"`；用户自行退出 QQ 后再 `ensure`/`install`。
   `--force-install` 仅显式传时才允许在 QQ 运行时仍尝试静默安装（仍不关闭 QQ）。
3. **Authenticode 强制门**：默认要求 `Status=Valid` 且签名者证书主题含 `Tencent`；校验
   失败或 PowerShell 不可用 → 拒绝自动安装、保留下载文件、返回 `qq_signature_invalid`。
   仅当你在 `config.json` 显式设置 `"allow_unverified_install": true`（不推荐）才放行，
   响应会标记 `unverified_install:true`。
4. **完整性**：NeroNet 严格校验 `SHA256SUMS.txt`（不匹配删除下载文件并拒绝）；
   `.minisig` 仅下载保存，不替代 sha256；zip-slip/绝对路径/符号链接条目直接拒绝；升级失败
   保留原安装与 `data/`。QQ 镜像下载同样严格校验镜像 `SHA256SUMS.txt`，且安装前仍做
   Authenticode 校验。
5. **端口冲突不抢占**：启动前探测 `onebot_http_port`、`onebot_ws_port` 与 `webui_port`；
   占用则报错 `port_in_use`（现有 NeroNet 如 PID 5576 占用 13010/15099 时，请自行选空闲
   端口，或显式设置 `allow_port_conflict:true` 自行承担冲突风险）。测试与默认运行从不
   终止占用者。
6. **Token/QR 不泄露**：NeroNet `local-token` / `galaxy-onebot-token`、`onebot_<uin>.json`
   只写入 `<neronet_dir>/data/config/`（0600 尽力而为），`/status`、`/health`、`/onebot/status`、
   `/onebot/call` 响应与日志都不包含 token/明文 QR；`GET /qq/qr` 是唯一返回 QR 位图的端点
   （`Cache-Control: no-store`，日志只记 hwnd/尺寸/成功与否）。
7. **仅本机/同源**：HTTP 只绑定 `127.0.0.1`/`localhost`；`Host` 非回环或跨源 `Origin`
   返回 403；`ingest_url`/`hub_url` 仅允许回环 http(s) 目标，避免事件外泄/SSRF；
   请求体上限 4MB（`Content-Length` 超限 413）；可选 `admin_key` → `X-QQ-Bridge-Admin`
   （`/health` 与 `/onebot` 除外；`/onebot` 由可选的 `onebot_post_token` 保护）。
8. **不杀 QQ 的边界**：`stop` 仅 `TerminateProcess` 自己记录且 node 可执行路径一致的进程；
   若 PID 已退出或镜像不一致则拒绝；`serve` 正常退出时也只 best-effort 停自有 node。
9. **网络**：仅访问官方 QQ `pcConfig.json`/下载地址、GitHub release API/资产、以及本机
   回环服务。不访问其它外网、不上传数据。

## 3. 首次准备

1. 安装 **Node.js >= 20**（本包不打包/不下载 Node）。可用 `config.json` 的 `node_path`、
   环境变量 `GALAXY_QQ_BRIDGE_NODE`、`<home>/runtime/node/node.exe`、包内
   `runtime/node/node.exe` 或 PATH 中的 `node`。缺失时报 `code:"node_missing"`（可操作提示）。
2. 复制 `config.example.json` 为 `<home>/config.json`（默认 home
   `~/.galaxy-qq-bridge`，可用 `--home` 或 `QQ_BRIDGE_HOME` 覆盖；文件 0600）。
3. 运行 `python -m galaxy_qq_bridge --home <home> ensure`：
   - 已装 QQ 版本 ≥ 最新（如 9.9.20 < 9.9.38 则需更新）→ 不下载；
   - 否则下载官方安装包 → sha256 → Authenticode → 若 **无 QQ 运行** 静默 `/S` 安装；
   - 同时准备 NeroNet（首次安全解压 / 已有安装走官方 `upgrade`）。
   可用 `--download-only`/`--no-install` 只下载校验；`--force` 强制重下；`--force-install`
   显式允许 QQ 运行时尝试静默安装。**QQ 在运行会返回 pending_install**。
4. 启动：`python -m galaxy_qq_bridge --home <home> serve`（或解压 zip 后 `run.cmd`）。
5. 打开官方 QQ（可 `POST /qq/open-qq`，显式操作），用户手机扫码；`GET /qq/qr` 可截取登录窗。
6. 绑定账号后 `POST /qq/configure` 生成 OneBot 配置（`onebot_<uin>.json`）；`POST /qq/start`
   默认安全待机。需要接入时显式：`POST /qq/start {"bot_pid": <pid>, "confirm_inject": true}`
   （建议小号）。接入后 `POST /onebot/call {"action":"get_status"}` 等。
7. 停止：`POST /qq/stop` / `stop` 只停本桥自有 node；QQ 由用户自行关闭。

## 4. 端口

| 端口 | 用途 | 说明 |
|---|---|---|
| 18095 | 桥 HTTP API | 仅 `127.0.0.1`，`--port` 可改 |
| 18094 | Phone Runtime | 默认转发目标 `/qq/onebot` |
| 18093 | Galaxy Hub | 转发回退 `/api/ingress/qq` |
| 13010 | OneBot HTTP (`onebot_http_port`) | 默认；若被占用启动报 `port_in_use` |
| 13011 | OneBot WS（默认 http+1） | 可配置 `onebot_ws_port` |
| 15099 | NeroNet WebUI (`webui_port`) | 默认；被占用同样报 `port_in_use` |

当前机器已有用户 NeroNet（PID 5576）占用 13010/15099：**不要杀它**；使用
`config.json` 改端口（如 13020/15109），或在独立测试/部署环境使用。状态中的
`webui_reachable` 可能来自外部 NeroNet；`bridge_running`/`owned_processes` 只统计本桥自有且
路径校验通过的 node 进程。

## 5. 配置项（`<home>/config.json`，0600）

见 `config.example.json`。关键项：`admin_key`、`allow_unverified_install`（默认 false）、
`allow_port_conflict`（默认 false）、`qq_path`、`qq_arch`（auto/x64/arm64/x86）、
`node_path`、`neronet_dir`、`ingest_url`、`hub_url`、`onebot_http_port`、`onebot_ws_port`、
`webui_port`、`onebot_post_url`（默认 `http://127.0.0.1:<port>/onebot`）、
`onebot_post_token`（可选，保护 `/onebot`）、`default_admin_pid`（仅待机时作 `-AdminPid`；
`confirm_inject+bot_pid` 模式只在请求显式给 `admin_pid` 时才带）、`mirror_fallback`（默认 true）、
`mirror_release_url`（默认 `https://api.github.com/repos/Rodert/qq-versions/releases/latest`）。
高级/测试用可选覆盖：`pc_config_urls`（列表）、`github_api_url`、`readiness_url`、`qq_min_bytes`、
`qq_retries`、`qq_download_timeout`、`forward_retries`、`forward_timeout`。
也支持环境变量 `QQ_BRIDGE_HOME`、`QQ_BRIDGE_ADMIN_KEY`、`QQ_BRIDGE_ONEBOT_POST_TOKEN`、
`GALAXY_QQ_BRIDGE_NODE`。`config` 命令输出时 `admin_key`/`onebot_post_token` 掩码。

## 6. CLI

`python -m galaxy_qq_bridge [--home DIR] <cmd>`（`--home` 放在子命令前后均可）：

```
serve [--host 127.0.0.1] [--port 18095] [--ingest-url URL] [--hub-url URL]
      [--qq-path PATH] [--node-path PATH] [--neronet-dir DIR]
      [--admin-pid PID] [--onebot-port 13010] [--webui-port 15099] [--onebot-ws-port 13011]
status
health
ensure [--download-only] [--no-install] [--force] [--force-install] [--qq-only] [--neronet-only] [--arch auto|x64|arm64|x86]
qr [--out PATH] [--hwnd HWND]
start [--admin-pid PID] [--bot-pid PID --confirm-inject]
stop
onebot-status
config
open-qq
download [--force] [--arch ...]         # 仅下载 QQ 官方安装包（不校验签名/不安装）
install [--force] [--force-install]     # ensure 的 QQ 安装流程
neronet-install [--background] [--download-only]   # 仅 NeroNet（等价 POST /qq/neronet/install）
configure [--restart]                   # 生成/更新 OneBot 配置
onebot-call ACTION [--params JSON] [--timeout 5]
onebot-event [--file PATH] [--token TOKEN]   # 默认读 stdin；与 POST /onebot 同逻辑
```

`qr --out PATH` 将 PNG 写入文件（0600 尽力而为），stdout 只输出元数据/保存路径，**不输出
base64**；不带 `--out` 时按 API 返回 base64（显式请求）。所有命令输出 JSON；`ok:false`
时退出码 1（参数/配置错误 2）。`serve` 正常退出仅 best-effort 停止本桥自有 node。

## 7. HTTP API（`127.0.0.1:18095`）

响应统一 JSON；错误统一 `{ok:false, code, error}`（业务失败通常 HTTP 200 + `ok:false`；
认证/请求体/转发失败用 400/401/403/404/413/502）。若配置 `admin_key`，除 `/health` 与
`/onebot` 外都要求 `X-QQ-Bridge-Admin: <admin_key>`。

| 方法 | 路径 | 说明 | 主要字段 |
|---|---|---|---|
| GET | `/health` | 轻量健康 | `ok, service:"galaxy-qq-bridge", version, time` |
| GET | `/status` | 结构化状态（无 token/QR） | `qq, neronet, running, onebot, forward`；`qq.download_source`、`qq.latest_version`（官方）、`qq.selected_version`、`qq.official_download_unavailable` |
| GET | `/qq/status` | Phone Runtime 兼容扁平状态（合并 QQ/NeroNet/自有进程） | `installed, installed_version, latest_version, bridge_running, onebot_http, bridge.qq, ...` |
| POST | `/ensure` | 准备 QQ+NeroNet | body `{download_only,no_install,force,force_install,qq_only,neronet_only,arch}`；返回 `{ok,qq,neronet,pending_install?,reason?,hint?,code?,error?}`，并透出 `latest_version/selected_version/download_source/official_download_unavailable/warning` |
| POST | `/qq/download` | 仅下载 QQ 安装包 | body `{force?,arch?}` |
| POST | `/qq/install` | QQ 校验+（无 QQ 运行时）安装 | body `{force?,force_install?,arch?}`；可能 `pending_install:true, reason:"qq_running"` |
| GET | `/qq/qr` | 截取 QQ 登录窗 | `?hwnd=` 可选；返回 `qr_image_data_url`/`image_data_url`/`data_url`, `hwnd,width,height,title`；无窗 `qq_window_not_found` |
| POST | `/qq/start` | 启动 NeroNet 桥 | body `{admin_pid?,bot_pid?,confirm_inject?}`；默认待机 `-AdminPid`；`-BotPid` 仅 `confirm_inject is true` 且 `bot_pid` |
| POST | `/qq/stop` | 只停自有 node | `{stopped,failed,checked,remaining}` |
| POST | `/qq/configure` | OneBot 配置 | body `{restart?,best_effort?}`；未绑定 `account_not_bound` |
| POST | `/qq/open-qq` | 显式启动官方 QQ（不关闭已有） | `{ok,pid,path}` |
| POST | `/onebot` | 接收事件并转发 | 原 body/headers → `ingest_url` → 回退 `hub_url/api/ingress/qq`；可选 token（`Authorization: Bearer` 或 `X-OneBot-Token`）；返回 `{ok,forwarded,via,upstream_http,attempts}` |
| POST | `/onebot/call` | 代理 OneBot HTTP 动作 | body `{action,params?,timeout?}`；桥内部读 token，响应/日志不含 token |
| GET | `/onebot/status` | 探测 OneBot 在线 | `reachable,online,authenticated,self_id?,http_port,ws_port,configured` |
| POST | `/qq/neronet/install` `/update` | 仅 NeroNet 下载/安装（Phone Runtime 委托用） | body `{background?,download_only?}`；`background:true` 立即返回 `{started:true}` |
| POST | `/qq/neronet/start` `/stop` `/configure` | 同 `/qq/start` `/qq/stop` `/qq/configure` 别名 | 兼容 Phone Runtime 旧端点 |

安全细节：`/onebot` 转发时保留原 body 与大部分原 headers（`Content-Type`、`X-Self-ID`、
`X-Signature` 等），但剥离 `Host`/`Content-Length`/`Connection`、`Cookie`、桥本地
`X-QQ-Bridge-Admin` 与事件 token（`Authorization`/`X-OneBot-Token`）→ 不向 Hub 泄露桥密钥。

## 8. Phone Runtime 委托

- 启动 Phone Runtime：`--qq-bridge-url http://127.0.0.1:18095` 或环境变量
  `GALAXY_QQ_BRIDGE_URL`；若设置了 `admin_key`，Phone Runtime 侧设置
  `GALAXY_QQ_BRIDGE_ADMIN_KEY` 即可自动带 `X-QQ-Bridge-Admin`。
- 设置后 `PhoneRuntime.neronet` 为 `QQBridgeClient`：`QQApp` 通过 `onebot_call` 发消息；
  `/qq/status` 合并桥状态；`/qq/qr`、`/qq/open-qq`、`/qq/neronet/install|update|start|stop|configure`
  转发到桥；`POST /qq/onebot` 仍由 Phone Runtime 本地 `QQApp.handle_onebot_event` 处理
  （桥转发事件到它）。
- 未设置 `GALAXY_QQ_BRIDGE_URL` 时完全保持旧内嵌 `NeroNetManager` 行为（旧测试不变）。

## 9. 许可与合规

- **本包不包含、不重新分发 NeroNet 二进制/源码或 QQ 安装包**；仅在首次/更新时从官方源
  下载并校验（QQ 安装包另行 Authenticode 校验）。
- NeroNet 采用 **NeroNet License**（源码可见但非开源，仅限非商业用途；`native/` 为专有
  组件，不得单独分发/逆向）；商业用途需向 NeroNet 作者取得书面授权。本包仅按其官方发布
  方式下载与调用，不修改/不打包其组件。
- QQ 为腾讯专有软件，受腾讯许可与服务条款约束；非官方方式接入 QQ（NeroNet 注入）可能
  违反 QQ 服务条款并导致账号受限，风险自担。建议仅使用小号并自行确认合规。
- 本包自身代码为 Galaxy 项目内部组件；分发时请保留本说明与上游链接：
  <https://github.com/RinkaSK/NeroNet>。

## 10. 目录与状态文件

```
<home>/
  config.json               # 可选（0600）；覆盖默认值
  downloads/QQ_<ver>_win-<arch>.exe
  downloads/neronet/NeroNet-<ver>-win-x64.zip, SHA256SUMS.txt, SHA256SUMS.txt.minisig
  state/qq_download.json    # sha256/version/arch/authenticode 摘要（0600）
  state/qq_install.json     # 最近一次安装退出码/重检测（0600）
  state/neronet_update.json # update_state 持久化（0600）
  state/neronet_download.json
  state/runtime.json        # 本桥 owned node PID/args/last_start（0600）
  neronet/app, neronet/data # 首次解压后的 NeroNet 及私有 data/config token
  logs/bridge.log           # 仅事件级脱敏审计（无 body/token/QR）
```

## 11. 验证边界（本包测试）

自动化测试见仓库 `tests/test_qq_bridge.py`：全离线（mock pcConfig/GitHub/下载/zip/Node/
安装器/win_qr/OneBot/Phone Runtime 桥；包括官方 403 → 镜像最高 x64 回退、镜像 SHA256
失败拒绝、镜像版本不高于已安装时不降级安装），**不启动真实 QQ、不运行真实安装/升级、
不注入个人 QQ、不碰 PID 5576、不访问真实外网**。真实 `status` 只做只读版本解析（轻量：
本机实测 `E:\QQ\QQ.exe` FileVersion 9.9.20 → `latest_version=9.9.38`、`update_available=true`；
Node v22.22.2；NeroNet 未安装、GitHub 最新 2.3.3）；约 300MB 的 QQ 安装包（官方/镜像）
未在本轮实际下载/安装（Lead 联调时可 `ensure --download-only` 验证），真实注入未执行
（需用户小号并显式 `confirm_inject:true`）。
