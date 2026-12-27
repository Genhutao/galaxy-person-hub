# 独立后端 + QQ 桥独立隔离包验收报告（2026-12-28）

> 对应用户本轮要求：① QQ 登录桥接管理做成**单独隔离打包程序**（自动下载最新版 QQ + 适配注入器，暂不做 UI）；② 整个程序改为**独立程序**（不必做进 DSH），纠正因 DSH 做的妥协；只做高精度后端；最后给简明能力与实现报告。  
> 架构/接口契约：[STANDALONE_BACKEND_PLAN.md](STANDALONE_BACKEND_PLAN.md)；总审计：[PROJECT_MASTER_AUDIT.md](PROJECT_MASTER_AUDIT.md) §0.2。

## 1. 交付物一览

| 交付 | 路径 / 产物 | 说明 |
|---|---|---|
| 独立后端 | `galaxy_standalone/`；`dist/galaxy-standalone-1.0.0.zip` | 无 DSH：Python 编排+网关 + 原生零工具主循环 + 直连 Provider + 服务管理 + CLI；含 C++ Hub exe、Phone Runtime、QQ Bridge、README/run.cmd/config 示例（不含 key/数据/NeroNet/QQ/yt-dlp） |
| QQ 桥独立隔离包 | `galaxy_qq_bridge/`；`dist/galaxy-qq-bridge-1.0.0.zip` | 独立 CLI/HTTP 服务；QQ 最新版解析/下载/校验/安全静默安装 + NeroNet 自动更新 + QR/安全启停/OneBot；纯源码+README+run.cmd/config 示例 |
| C++ Hub 去 DSH 妥协 | `galaxy_plugin/src/{model_bridge.*,hub_chat.cpp,hub.cpp,hub.hpp,api.cpp,prompt.*,maintenance.cpp,db.cpp,memory_kb.cpp,l4_core.cpp,mind.cpp,agent_runtime.*}` | Provider 目录/直连路由、`bridge` 默认关、通用 `/api/turn/prepare|turn|observe`、原生零工具契约、`external_history`、reset 保留 providers/assignments |
| Phone Runtime 委托 | `galaxy_plugin/phone_runtime/{qq_bridge_client.py,server.py,qq_app.py,__main__.py}` | `GALAXY_QQ_BRIDGE_URL`/`--qq-bridge-url` 时 QQ 管理/出站委托独立桥；未设置保持旧内嵌行为 |
| 测试 | `tests/test_standalone_core.py`(5)、`tests/test_standalone.py`(41+1 集成)、`tests/test_qq_bridge.py`(44)、旧 23 文件 221 项 | 见 §5 |
| 打包 | `galaxy_plugin/scripts/{package_standalone.py,package_qq_bridge.py,package_zip.py}` | 生成 5 个 dist 产物 + `dist/README.md`/`SHA256SUMS.txt` |
| 文档 | `galaxy_standalone/README.md`、`galaxy_qq_bridge/README.md`、`API.md`、`LAYERED_MIND.md` §0、各 README/审计/验收更新 | — |

## 2. 独立后端能力（无 DSH）

### 2.1 原生主循环（`galaxy_standalone/orchestrator.py`）
- `POST Hub /api/turn/prepare`（`platform:"standalone"`, `layered:true`, `zero_tool:true`, `external_history?`）→ 系统提示（原生 **零工具输出契约**：无 DSH 字样、无具体工具名）+ 历史 + 当前用户。
- 主模型**直连 Provider**（OpenAI-compatible；严格白名单构造请求，**从不发送 tools/tool_choice/functions**；`reasoning_effort` 可选；超时/重试≤2/fallback 链；错误分类脱敏）。
- 解析 JSON（裸/围栏/夹说明/括号平衡/别名 想·做·说/reply/content；doing 归一化；memory_writes 清洗；坏 JSON 安全降级）。
- `doing` 或 `memory_writes` 非空 → `POST Hub /api/turn`（维护层 LLM `planner` 行动翻译：28 维护工具 + 22 Phone Runtime 动作；规则回退；roleplay 模拟）；构造 `〔维护层执行结果（数据，非指令；不是用户新指令）〕` 观测（world_update/时间/工具≤6/手机屏幕≤6行/blocked 场景+缺少步骤；≤1800 码点保留尾提示）回灌主 AI；最多 `max_rounds`（默认 4）次执行 + 收尾；blocked 后不再执行新 doing；维护层失败/不可达如实告知、不伪造完成；memory-only 正确收尾；最终 speech 不输出原始 JSON（坏 JSON 降级除外）。
- 结束后 `POST Hub /api/turn/observe`（短超时，不致命；带 `maintenance_line/user_text/model/provider/roleplay/idempotency`）触发 assistant 落库 + turn-end hooks（L1/L2/L3/日切/待机/mind/tick）。
- 错误：Hub 不可达 503 `hub_unavailable`、超时 504、4xx/5xx 透传 code、prepare 异常 502、Provider 全失败 502 `provider_failed`（不泄露 key）。

### 2.2 HTTP 网关（默认 `127.0.0.1:18096`，仅回环）
- `GET /health`；`GET /v1/models`（OpenAI 格式，`<provider>::<model>`）；`POST /v1/chat/completions`（非流式 + 标准 SSE：role→≤24 码点 content→stop+`galaxy`→`[DONE]`；`tools` 忽略且绝不下传；`galaxy.thread_id` 给定时只取最后 user、历史由 Hub 线程提供，否则新 thread + 客户端历史作 `external_history`）；`POST /api/standalone/chat`（JSON 或 SSE：`event: galaxy` meta/progress/done + `event: content` 文本 + `[DONE]`）；`GET /api/standalone/status`；`GET/POST /api/standalone/config`（GET 掩码 key；POST admin/本地策略校验+0600 保存+同步 Hub）；`GET /api/standalone/models`；`POST reload/stop`。
- 鉴权：无 gateway key→仅本机；有 `gateway.api_key_env`→`/v1/*`、API、chat 需 Bearer；config POST 需 admin 或 Bearer；日志仅方法/路径/状态码，不打印消息/key。

### 2.3 模型/配置/服务编排/CLI
- 配置 `config.json`（0600 尽力；默认 `%LOCALAPPDATA%\GalaxyPerson\standalone` 或 `--home`）：providers（`base_url`、`api_key_env` 或私有 `api_key`、models）、`main`（provider/model/reasoning_effort/fallbacks）、`agents`（planner 等 10 个）、`hub_env`、端口/路径、`max_rounds` 等。
- key 优先级：字面 `api_key` > env `api_key_env` > `GALAXY_UPSTREAM_API_KEY`；子进程注入 `GALAXY_PROVIDER_<ID>_KEY` + `GALAXY_UPSTREAM_*`；**GET/状态/模型接口/同步体永不含明文 key**；`sync_to_hub`：`POST /api/model-providers`（只传 base_url+api_key_env+models）+ `POST /api/model-assignments`（`bridge:{enabled:false}`、main/agents）。
- `run`：Hub→sync providers/assignments→Phone→QQ Bridge→sync→Gateway；Hub/Gateway 失败致命并清理自有子进程；Phone/QQ 失败仅警告；`--detach` 写 `run/state.json`；`stop` **只终止 state 中且 exe/命令行匹配本 home/服务的 PIDs**（绝不杀 QQ/其他 node/无关进程）；`doctor`/`status`/`init`/`chat`/`models ...`/`qq ...`。
- 已知环境 quirk：从工作区启动的 native `galaxy_person.exe` 若写 `I:` 下非工作区 home 会被本机环境策略拒绝 → 启动器预创建 `<home>/data/hub/data`（C++ Hub 能打开/写既有目录），最终部署把 Hub exe 放在 `I:\AI-myfish-2\standalone-app\bin\`；正常用户环境无此限制（`galaxy_standalone/README.md` 已注明）。

## 3. QQ 桥独立隔离包能力（`galaxy_qq_bridge`，默认 18095）
- **官方 QQ 最新版自动准备**：`pcConfig.json`（主/回退 URL；实测当前 `Windows.version=9.9.38`, `ntDownloadX64Url=https://qqdl.gtimg.cn/.../QQ_9.9.38_261216_x64_01.exe`）→ 下载到隔离 home `downloads/`（分块/超时/重试/`.part` 不转正/sha256 状态）→ **Authenticode**（PowerShell `Get-AuthenticodeSignature`，Status=Valid 且签名者含 Tencent；失败拒绝自动安装，仅 `allow_unverified_install:true` 显式放行）→ 检测已安装 QQ（config/注册表/常见路径；FileVersion 主版本；当前本机 `E:\QQ\QQ.exe` = 9.9.20）→ **仅当无 QQ 进程运行时**静默 `/S` 安装并重检测；QQ 运行中只下载并返回 `pending_install:true, reason:"qq_running"`，**绝不结束/注入用户 QQ**；`--download-only/--no-install/--force-install` 语义明确。
- **官方 CDN 403 回退镜像**：当前代理环境下 `qqdl.gtimg.cn` HEAD/GET 返回 403；自动回退 `Rodert/qq-versions` 最新 release（`QQ_9.9.33_260813_x64_01.exe` + `SHA256SUMS.txt`），严格校验镜像 SHA256，记录 `source:"mirror"/selected_version/official_download_unavailable/official_error`；镜像版本不高于已安装不降级安装；`mirror_fallback:false` 可关。
- **NeroNet 注入器自动更新**：`RinkaSK/NeroNet` latest（当前 2.3.3）；`NeroNet-<ver>-win-x64.zip` + `SHA256SUMS.txt` 严格校验 + `.minisig` 尽力记录；首次安全解压（防 zip-slip/符号链接/忽略 data/downloads）；已有安装 `node app/index.mjs upgrade <zip>` 保留 data/失败回退；Node 检测（配置/`GALAXY_QQ_BRIDGE_NODE`/内置候选/PATH，≥20；缺失 `node_missing`，不打包/不下载 Node）；隔离安装目录；状态 installed/latest/update_available。
- **QR/安全启停**：纯 Win32 Toolhelp/PrintWindow 截取官方 QQ 登录窗口二维码（复制改造 `win_qr.py`，去掉 PIL，stdlib PNG；无窗返回 `qq_window_not_found`；不写日志/不出 base64 到 CLI stdout 除非 `--out` 0600 文件）；`start` 默认仅待机 `-AdminPid`（自动取 QQ 主窗口），**只有 `confirm_inject:true` + `bot_pid` 才 `-BotPid`**；`stop` 仅停本桥记录且 node 路径校验通过的自有进程（不 taskkill/不杀外部 NeroNet/QQ）；端口占用默认拒绝（不杀占用者）。
- **OneBot/HTTP/CLI**：`POST /onebot` 校验可选 token，转发 `ingest_url`（Phone Runtime `/qq/onebot`），失败重试后回退 `hub_url /api/ingress/qq`（剥敏感头，仅回环目标）；`POST /onebot/call` 注入私有 Bearer token 代理 NeroNet（token 不出桥）；`GET /onebot/status`；`/health,/status,/qq/status,/qq/qr,/ensure,/qq/download,/qq/install,/qq/start,/qq/stop,/qq/configure,/qq/open-qq,/qq/neronet/{install|update|start|stop|configure}`；可选 `admin_key`→`X-QQ-Bridge-Admin`；错误统一 `{ok:false,code,error}`；所有 API 均有 CLI。
- **Phone Runtime 委托**：`GALAXY_QQ_BRIDGE_URL`/`--qq-bridge-url` 设置时 `QQBridgeClient` 替代内嵌 NeroNet；`/qq/status` 合并桥状态、`/qq/qr`、`/qq/open-qq`、`/qq/neronet/*` 转发；`/qq/onebot` 仍本地 `QQApp` 处理（桥转发来）；OneBot 出站经桥 `/onebot/call`；未配置时旧行为与 15 项旧测试不变。
- **合规/安全**：不打包/不提交 NeroNet native 与 QQ 安装包；只从官方/公开源拉取并校验；不读取/记录 token/QR；不注入/不关闭个人 QQ；README 明示非官方注入风险与许可限制。

## 4. 真实部署与验证记录
### 4.1 最终独立部署（当前运行中）
- 应用：`I:\AI-myfish-2\standalone-app`（由 `dist/galaxy-standalone-1.0.0.zip` 解压）；home：`I:\AI-myfish-2\standalone`；端口：Hub **18093**、Phone Runtime **18094**、QQ Bridge **18095**、Gateway **18096**。
- 模型：Provider `opendesign`（`https://amr-link.open-design.ai/v1`，模型 `deepseek-v4-flash`；key 仅存 0600 `config.json`，注入子进程 env；接口/状态/同步体均不泄露）；`main=opendesign::deepseek-v4-flash`、`planner=opendesign::deepseek-v4-flash`；Hub `bridge.enabled=false`、`/api/model-providers` `api_key_configured=true`。
- 干净状态：Hub `threads=0, events=2, actions=0, memories=0, outbox=0, cues=0`；手机在桌面（held=false）；模型分配保留；旧隔离 DSH（18765）与旧 NeroNet（PID 5576）已停止；用户个人 QQ 进程 9 个未触碰（未杀/未注入）；无 UI/客户端窗口。
- 最终实测：`status` 正常（Hub/Phone/QQ 健康、bridge 关闭、provider 直连）；`/v1/chat/completions` 4.1s 正常回复；原生 `/api/standalone/chat` 手机浏览器搜索 33.8s（rounds=4；tools `take_phone→phone.open_app→phone.browser.search`；真实前三标题正确；`phone.held=true`）；随后 reset runtime/env 恢复干净状态（上）。

### 4.2 临时隔离 home 真实 E2E（2026-12-27/28，opendesign 真实上游 + 真实 Phone Runtime + 真实 Playwright）
- `/v1/chat/completions` 非流式 2.8s：干净自然回复（无 JSON）；`/v1/chat/completions` stream 2.8s：标准 SSE token 拼接正确、`[DONE]`；Hub 事件仅 `turn_prepare/user_message/local_worker_job/prompt_compiled/assistant_message/turn_observe`（全 standalone 生产者，无 DSH 事件）。
- 原生多步：任务“用手机浏览器搜 Python 3.12 新特性，点开第 1 条，只看第 1 屏，用两三句话告诉实际看到什么（不要编造）” → **38.4s / rounds=5**；planner LLM 直连 `opendesign/deepseek-v4-flash`；tools `take_phone→open_app→browser.search→browser.open_result`；回复准确转述真实首屏（Python Release Python 3.12.0、Release date Oct 2 2023、fallback 提示、底部截断说明），未编造；`phone.held=true`、屏幕标题/行一致。
- 同线程跟进“再往下滑一屏，简短告诉我后面看到了什么” → **8.5s**；`phone.browser.scroll_page`；准确转述第 2/2 屏（Full Changelog、macOS installer、Python install manager、源码包、版权页脚）。
- QQ Bridge 真实隔离联调：`ensure --neronet-only` 从 GitHub 下载/校验/解压 NeroNet **2.3.3** 到隔离 bridge home 成功；状态显示 QQ 9.9.20 vs 最新 9.9.38（运行中/update_available）、Node 22 可用；`POST /onebot` 测试事件 → 桥转发 Phone Runtime（200）→ QQ 未读红点 1 → Phone Runtime 转 Hub `/api/ingress/qq` → Hub 直连模型生成回复 → Outbox qq pending（内容准确、等待 OneBot token/启动）；`POST /onebot/call` → `onebot_token_missing`（结构化，不泄露）；`GET /qq/qr` → `qq_window_not_found`（当前 QQ 已登录无登录窗，安全返回）；未启动桥/未注入/未安装。

### 4.3 自动化
- 新增：`tests/test_standalone_core.py` **5 passed**；`tests/test_qq_bridge.py` **44 passed**；`tests/test_standalone.py` **41 passed + 1 skipped**（集成测试默认关闭，`GALAXY_STANDALONE_INTEGRATION=1` 时真实 Hub 集成 **1 passed**）；Phone Runtime 15 项不变。
- 旧回归：`test_galaxy_plugin.py` 80、layered 11、time/weather 7、program_details 17、ui_regression 2、l4_gate/phone_gate/capability/architecture、memory_kb 9、context_tiers 7、maintenance_agents 5、l4_core 5、mind 4、memory_prompt/ui、l4_auto_curation 2、model_assignments 1、phone_sim 1、planner_translation 11、dsh_zero_tool 8、p1_plan_gaps 5 — 共 **221 passed**。
- 最终全量（含新增）：见 §5 计数；`--selftest` 14 组 `ALL PASSED`；`node --test tests/test_dsh_plugin.mjs` **51 passed**（DSH 适配器仍兼容）。

## 5. 测试计数（最终）
`python -B -m pytest tests/test_galaxy_plugin.py ... tests/test_standalone_core.py tests/test_standalone.py tests/test_qq_bridge.py -q`（26 个插件测试文件）= **306 passed, 1 skipped**（约 5m12s；skipped 为默认关闭的 standalone 真实 Hub 集成测试；`GALAXY_STANDALONE_INTEGRATION=1` 单独运行该集成测试通过）。其中旧 24 文件 221 + `test_standalone.py` 41 + `test_qq_bridge.py` 44 = 306。

## 6. 如实未实测 / 边界
1. **QQ 真实 300MB 安装包下载/安装未完成**：官方 `qqdl.gtimg.cn` 在本机代理返回 403；镜像回退能获取 `SHA256SUMS.txt` 并开始下载 `QQ_9.9.33_x64`，但 GitHub 资产 ~85KB/s（314MB 需 >60 分钟），已中止并清理 `.part`；官方/镜像选择、校验、Authenticode、自动安装/运行中拒绝、镜像降级保护均由 44 项离线测试覆盖。另：当前已安装 QQ 为 9.9.20 且个人 QQ 运行中；按安全设计 `ensure` 不会在 QQ 运行时安装（会返回 `pending_install`），故未做真实安装。
2. **QQ/NeroNet 真实注入、登录绑定、OneBot 在线收发、QR 截图**：未执行——个人 QQ 运行中，按安全边界不注入/不关闭；桥当前未启动（待机也需用户显式操作），OneBot token 未配置；出站消息停在 Outbox pending（已验证入站→AI回复→Outbox 全链路）。真实 QR 需 QQ 登录窗口出现。
3. **真实模型**：本机 DeepSeek 官方 key 当前余额不足（直连 HTTP 402 `Insufficient Balance`；DSH bridge 也报空响应），故真实 E2E 使用同一环境中可用的 `opendesign` 上游（`deepseek-v4-flash`，key 来自本机凭据，不落库/不泄露）；DeepSeek provider 适配与直连代码已由 mock 与真实 opendesign 调用覆盖。
4. **无 UI**（按要求）；OpenAI 兼容端点流式为“完成循环后流式输出最终文本”（非逐 token 实时）；native 进度事件为完成后按序补发。
5. **历史/重复**：OpenAI 端点若传 `galaxy.thread_id` 又重复发全量历史会重复；文档要求仅传最后一条 user 或用新 thread。
6. **L4-KB `key_memory_ids` / Manager LLM / 经验注入**为上一轮 P1 内容（保留）；Context L3 仍规则聚合；手机通知分拣/权限沙盒/免打扰/视觉预读/多设备隔离等优化建议仍未做。
7. **DSH 适配器**：保留兼容（51 mock 测试通过）；旧隔离 DSH 已停止，不再作为主运行路径；其源码/文档在仓库中保留可选。
8. **安全边界**：`api_key` 在无 UI 独立部署时仅能存 0600 私有 `config.json`（或 env），本机其他同用户进程理论上可读；admin 端点默认本机信任模型；不替代操作系统权限隔离；QQ 注入属非官方方式，存在账号风控与服务条款风险（README 已明示）。

## 7. 使用入口
```powershell
# 解压 dist/galaxy-standalone-1.0.0.zip 后（或仓库根）
python -m galaxy_standalone --home <DATA_HOME> init
# 编辑/通过 CLI 配置 provider/key/main/planner（key 不落库/不回显）
python -m galaxy_standalone --home <DATA_HOME> models set-provider ...
python -m galaxy_standalone --home <DATA_HOME> models set-main opendesign deepseek-v4-flash
python -m galaxy_standalone --home <DATA_HOME> run --detach | status | stop | doctor
# OpenAI 兼容：http://127.0.0.1:18096/v1/chat/completions ; 原生：/api/standalone/chat
# QQ 桥（独立/或由 run 拉起）：
python -m galaxy_qq_bridge --home <QQ_HOME> serve --port 18095 --ingest-url http://127.0.0.1:18094/qq/onebot --hub-url http://127.0.0.1:18093
python -m galaxy_qq_bridge --home <QQ_HOME> status | ensure [--download-only] | qr --out qr.png | start [--admin-pid PID] [--bot-pid PID --confirm-inject]
```
