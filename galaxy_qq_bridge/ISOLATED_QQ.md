# 专属 QQ · 隔离实例（Dedicated Isolated QQ）设计与 API 契约

> 2026-12-29。目标：主程序完全控制一个**专属 QQ 实例**——独立安装副本、独立 profile（账号/数据/缓存）、独立进程；
> 不触碰、不依赖、不阻塞主 QQ（个人 QQ，`E:\QQ\QQ.exe`）。直接弹出专属登录页（空 profile，不自动登录任何主 QQ 账号）；
> 登录后自动捕捉专属进程/账号并直接写入 NeroNet 绑定与 OneBot 配置（无候选窗口选择），以 NeroNet 桥接（仅接入专属 QQ 可执行文件，不接入主 QQ）；前端与接口提供「一键接入」。

## 1. 隔离模型（已实测）

- **安装副本**：`<home>/isolated/QQ/` 复制自官方安装（默认 `E:\\QQ`），含独立 `versions/`、资源与版本配置。
  专属 QQ 从副本目录启动；主 QQ 从原目录启动，二者进程/文件/更新互不干扰。
- **专属 profile**：`<home>/isolated/profile/`，启动副本时重定向 `USERPROFILE / APPDATA / LOCALAPPDATA / HOMEDRIVE / HOMEPATH / TEMP / TMP`，
  并传 `--user-data-dir=<profile>\\AppData\\Roaming\\QQ`。实测 QQ 会把 `Documents\\Tencent Files`、`AppData\\Roaming\\QQ`、`AppData\\Roaming\\Tencent` 都建在专属 profile 下；
  启动前预建 `profile/Documents/Tencent Files/nt_qq/global/nt_data`（实测预建后 QQ 不再弹「无法访问个人文件夹」警告，直接到 320×460 专属登录页）；真实 `C:\\Users\\PC\\Documents\\Tencent Files` 不被触碰，不会自动登录主 QQ 已登录账号。兜底：若个别环境仍弹该提示，`ack_personal_folder_dialog()` 仅在专属 PID 拥有的 `#32770` 对话框上点击「确认」（取消会退出 QQ）。
- **进程归属**：只认可执行文件完整路径 `== <home>/isolated/QQ/QQ.exe` 的 `QQ.exe` 进程为「专属进程」；
  主 QQ（`E:\\QQ\\QQ.exe`）只作只读计数展示，绝不结束/注入/重启。`stop` 在结束每个 PID 前再次校验镜像路径。
- **更新/安装**：`update` 先停专属 QQ，再从源安装（默认官方安装目录，独立于主 QQ 是否运行）同步文件到专属副本，必要时重启；
  不调用关闭主 QQ 的安装器、不要求退出主 QQ、不受主 QQ 进程占用限制。首次 `prepare` 同样只是复制源目录。
- **登录页/二维码**：只截取专属进程的可见 `QQ` 登录窗（约 320×460）；`/qq/isolated/qr` 永不截主 QQ 窗口。
- **账号捕捉与登录态判定**（无候选窗口，纯自动绑定）：
  1. 专属进程命令行 `--from-multiple-login <uin>` / `--uin <uin>`；
  2. 专属 profile `Documents/Tencent Files/<数字 uin>`（仅当 `is_default_profile_dir` 校验不是真实用户 Documents 时）；
  3. 兜底差分：重定向失败回退真实 Documents 时，对比启动时 `baseline_real_uins` 新增的 uin（`account_source:"documents_new"`）。
  - **可见专属登录二维码窗（320×460 等 `QQ` 小窗）且无主窗口时，一律判为未登录**——即使 profile 目录或 `account-binding.json` 残留旧账号，也不会误报已登录、隐藏二维码或提前拉起桥；`account-binding.json` 单独存在不算登录证明。
  - 主 QQ 的进程、窗口与账号目录只在只读 `personal_count` 中计数，永不用于登录或绑定。

## 2. NeroNet 隔离

- 专属桥接使用独立 NeroNet 数据目录 `<home>/isolated/neronet-data`（不使用默认 `<neronet>/data`）。
- 生成 deployment profile `<home>/isolated/neronet-deployment.json`：
  `schema=1, mode=portable, qqExecutable=<home>/isolated/QQ/QQ.exe, installRoot=<home>, homeRoot=<home>/isolated, managementHosts=[127.0.0.1,::1,localhost]`。
  NeroNet 只会接入 `qqExecutable` 指定的进程；主 QQ 路径不同，永不被接入。
- 启动参数：`node app/index.mjs start -DeploymentProfile <profile> -HomeDirectory <data> -BotPid <专属主进程PID>`（**不传 `-AdminPid`**：实测 `-AdminPid` 一旦退出会让 NeroNet supervisor 永久报 `administrator-generation-changed`；`qqExecutable` 路径过滤已保证永不接入个人 QQ）；
  端口经环境 `NERONET_WEBUI_PORT=15099 / NERONET_ONEBOT_HTTP_PORT=13010 / NERONET_ONEBOT_WS_PORT=13011`。
- **NeroNet 程序本体一键自动安装**：若 `<neronet>/app/index.mjs` 缺失，一键接入（或 supervisor 登录检测）会通过 `install_or_update(background=True)` 在后台自动下载/校验/安装 NeroNet（无需手动先跑 `ensure`）；下载安装期间用户扫码，装好后 supervisor 无需冷却立即桥接。Node 缺失时报 `code:"node_missing"` 并在卡片显示原因。
- 自动流程（`serve` 后台 supervisor，约 2s 轮询 + 一键 `POST /qq/isolated/connect`）：
  1. 专属 QQ 未运行/未准备 → 自动复制准备并启动；NeroNet 缺失则同步后台预安装；
  2. 登录后自动预写 NeroNet `account-binding.json`（`uin` + `enrolledPid`，已存在其它 uin 则返回 `account_mismatch` 不覆盖）与 OneBot 配置 `onebot_<uin>.json` 到独立数据目录（HTTP 13010 / WS 13011 / POST 回桥 `/onebot`）；
  3. 启动 NeroNet（部署 profile 限定专属 QQ + `-BotPid` 专属主进程，`-BotPid` 安全门校验目标 PID 镜像路径必须等于专属 exe）；launcher 2–4s 退出后由 `active-supervisor.json` 认领真正的长驻 node supervisor PID；
  4. 轮询 OneBot 探针（`get_status` + `get_login_info` 鉴权，`self_id` 匹配专属账号）→ `ready`；一键按钮使用非破坏性的 `retry_now()`（清零退避后走幂等 tick），桥启动中重复点击不会杀掉重启；
  5. 专属 QQ 退出 → 停止本桥自有 NeroNet（只结束自有 node）；重新登录后重新自动桥接。桥进程重启时只停自有 node，**专属 QQ 进程保持运行不退出**，登录态得以保留。
- **OneBot 统一走当前生效桥实例**：桥服务内部 `_active_neronet()` 在专属桥就绪/自有 node 存活/已有绑定时返回隔离 `isolated_neronet`（独立 `neronet-data` 与私有 token），使 `GET /status`、`/qq/status`、`/onebot/status`、`POST /onebot/call`、`POST /qq/configure` 以及 Phone Runtime / Outbox 的委托调用全部命中专属桥，不再打到旧 `<neronet>/data` 而出现 `onebot_token_missing`。
- **无候选窗口**：UI 不再有任何「候选窗口 / hwnd 选择」列表；旧 `GET /qq/qr` 在专属 QQ 运行时且未显式传 `hwnd` 时直接返回专属登录窗抓取（或已登录 `no_qr`），其余情况也会剥离 `candidate_windows` 与「可能已登录主界面」提示文案。`POST /qq/open-qq`、`/qq/start` 等旧接口仅保留兼容，新 UI 不调用。

## 3. 配置（`<qq-bridge home>/config.json`，可选；默认值即可工作）

```json
"isolated_qq": {
  "enabled": true,
  "dir": "",                 // 默认 <home>/isolated
  "qq_dir": "",              // 默认 <dir>/QQ
  "qq_exe": "",              // 默认 <dir>/QQ/QQ.exe
  "profile_dir": "",         // 默认 <dir>/profile
  "source_qq_path": "",      // 默认自动探测官方 QQ（E:\QQ\QQ.exe）
  "auto_bridge": true,       // 登录后自动 OneBot + NeroNet
  "neronet_data_dir": "",    // 默认 <dir>/neronet-data
  "neronet_deployment": "",  // 默认 <dir>/neronet-deployment.json
  "copy_timeout_sec": 900
}
```

## 4. HTTP API（桥 18095；UI 经网关 `/gateway/qq/...` 访问）

- `GET /qq/isolated/status` →
```json
{
  "ok": true,
  "isolated": {
    "enabled": true, "dir": "...", "prepared": true, "preparing": false,
    "prepare_state": {"state": "idle|copying|copying_done|error", "progress": 0, "message": "", "error": ""},
    "qq_exe": "...", "qq_dir": "...", "profile_dir": "...",
    "dedicated_version": "9.9.38-55539", "source_path": "E:\\QQ\\QQ.exe", "source_version": "9.9.38-55539",
    "update_available": false,
    "running": true, "pids": [32296], "main_pids": [32296], "personal_count": 8,
    "login_window": {"hwnd": 1052712, "title": "QQ", "w": 320, "h": 460},
    "logged_in": false, "account_uin": "", "account_source": "none", "bound_uin": "",
    "auto_bridge": true, "launched_at": 0.0, "last_error": ""
  },
  "bridge": {
    "auto": true, "state": "stopped|starting|waiting_binding|ready|error", "ready": false,
    "uin": "", "pid": 0, "bot_pid": 0, "admin_pid": 0, "mode": "isolated_auto",
    "onebot_http_ok": false, "onebot_http_port": 13010, "onebot_ws_port": 13011, "webui_port": 15099,
    "message": "", "error": "", "last_action": ""
  }
}
```
- `GET /qq/isolated/qr` → `{ok:true, logged_in, account_uin, hwnd, width, height, qr_image_data_url:"data:image/png;base64,...", captured_at, message}`
  - 已登录：`{ok:true, logged_in:true, no_qr:true, account_uin, message:"专属 QQ 已登录 ..."}`
  - 无窗口：`{ok:false, code:"qq_window_not_found"|"isolated_not_running", message}`
- `POST /qq/isolated/prepare` `{force?:bool, source?:string}` → 后台复制；`{ok:true, started:true, preparing:true}` / 已就绪 `{ok:true, started:false, prepared:true}` / 无源 `{ok:false, code:"source_qq_not_found"}`。
- `POST /qq/isolated/launch` `{source?:string}` →
  - 未准备：自动 `prepare` 并标记 `launch_after_prepare`，返回 `{ok:true, preparing:true, launch_pending:true, message:"正在准备专属 QQ（复制安装），完成后自动弹出专属登录页"}`；
  - 已就绪：启动副本（`--user-data-dir` + 重定向 env），返回 `{ok:true, launched:true, pid, qq_exe, profile_dir}`；已运行返回 `{ok:true, already_running:true, ...}`。
- `POST /qq/isolated/stop` `{}` → 只结束专属 exe 的进程 + 本桥自有 node；`{ok:true, stopped_pids:[...], bridge_stopped:[...], personal_untouched:true, personal_count}`。
- `POST /qq/isolated/update` `{force?:bool, source?:string, relaunch?:bool}` → 后台：停专属 QQ → 从源同步 → 如原来在运行/relaunch 则重启；`{ok:true, started:true, state:"copying", relaunch}` / 已最新 `{ok:true, started:false, up_to_date:true}`。
- `POST /qq/isolated/bridge/restart` `{}` → 停自有桥并触发 supervisor 重新自动桥接。
- `POST /qq/isolated/connect` `{}` → **一键自动接入**（前端主按钮调用）：
  - `action`: `preparing`（后台复制专属 QQ）/ `launching` / `awaiting_login`（专属登录页已打开待扫码，NeroNet 已在后台预装）/ `bridging`（已登录，正在自动绑定/启动桥）/ `ready`（专属账号已绑定且 OneBot + NeroNet 已就绪，并经实时 OneBot 探针复核）/ `bridge_error`（不可自动消除的硬错误，如 `account_mismatch`、`node_missing`，此时 `ok:false` 且 `error` 给出中文原因）。
  - 返回 `{ok, action, code, error, message, login_window, logged_in, account_uin, isolated, bridge, detail}`；全程只操作专属副本/profile/自有 node。

`/status` 与 `/qq/status` 追加 `"isolated": {enabled, prepared, running, logged_in, account_uin, auto_bridge, bridge:{state, ready}}` 摘要（向后兼容）。

## 5. UI 契约（QQ 页，`qq_view.dart`）

- 主叙事为「专属 QQ 运行总览 / 专属 QQ / 专属登录 / NeroNet 桥 / OneBot 与消息投递」，完全无候选窗口或手动窗口绑定；
- 一键入口：`POST /qq/isolated/connect`——Hero 主按钮与「专属 QQ」卡主按钮（`key: qq_iso_launch` / `qq_hero_connect`）显示「一键接入」；专属 QQ 运行中但尚未接入时仍可点击（自愈/重试）；仅当「已登录 + 桥 ready」时按钮显示「已自动接入」并禁用；「OneBot 与消息投递」卡内也有「一键自动接入 OneBot / NeroNet」辅助按钮（`qq_onebot_connect`）；
- 显示：专属实例状态、专属账号 uin、进程隔离统计（专属 n 个 / 主 QQ n 个不受影响）、桥接状态与 OneBot 在线状态；专属登录面板仅在专属登录窗打开且未登录时轮询 `/qq/isolated/qr`（1.8s），登录后自动切为绑定与桥接进度；
- 辅助维护按钮：停止专属 QQ（只停专属 PID 与自有 node）、准备专属 QQ、更新专属 QQ、重新桥接、更新 NeroNet；令牌永不在 UI 显示。
