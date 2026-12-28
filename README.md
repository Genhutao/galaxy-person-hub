# Galaxy Person Hub

> C++20 独立「人格 / 记忆 / 维护层 / 世界 / 动作 / 提示词」中枢 + DSH 适配插件 + Web 控制台。
> 处理本体是单进程服务，不依赖 DSH 或任何 harness；DSH 只是薄适配层。

- 设计总纲：[`UNIFIED_PERSON_ARCHITECTURE_PLAN.md`](UNIFIED_PERSON_ARCHITECTURE_PLAN.md)
- 记忆/维护层计划终稿：[`galaxy_plugin/docs/MEMORY_MAINTENANCE_PLAN.md`](galaxy_plugin/docs/MEMORY_MAINTENANCE_PLAN.md)
- 记忆/维护层验收与已知缺口：[`galaxy_plugin/docs/MEMORY_MAINTENANCE_ACCEPTANCE.md`](galaxy_plugin/docs/MEMORY_MAINTENANCE_ACCEPTANCE.md)
- API 契约：[`galaxy_plugin/API.md`](galaxy_plugin/API.md) · 模块说明：[`galaxy_plugin/README.md`](galaxy_plugin/README.md)
- 基线验收：[`GALAXY_PLUGIN_ACCEPTANCE.md`](GALAXY_PLUGIN_ACCEPTANCE.md) · 能力边界：[`GALAXY_PLUGIN_CAPABILITY_AUDIT.md`](GALAXY_PLUGIN_CAPABILITY_AUDIT.md)

## 新系统（P0–P5+）要点

- **时间轴 L1–L4**：L1 跨天滚动不按日清；L2 出窗一句话（生成日）；L3 仅当天、次日结算丢弃；L4 灵魂核心只存 `core_self/people/loves/drives`（知识永不进 L4）。
- **空间轴**：旧 `l4_gate` 加 `axis:"space"` 兼容；低/高功耗过思考回路；精神带宽缩放 gate/quota/tacit/top-K/跳数，精确 cue 保底、安全题下限。
- **永久知识库**：知识卡/线索别名关系图（1–3 跳）/cue+向量+词法混合检索；`hash`/`local_openai`/`none` 降级；`讲解石→蒋介石/汪精卫/反动派` 验收。
- **多 agent 维护层**：Manager/Context/KB/L4 Curator/3 独立评审/Mind/Executor；留言板 request/need/dispatch/result/拒绝；9 个 agent 各自工作经验与团队晋升。
- **Core 自动改写严格内部审批**：硬门槛（证据/幅度/冷却/频率/提案者回避/CAS）→3 评审全票→Manager 不得翻案→24h 观察期/自动回滚→审计；运行期零用户确认、零 pending-user；外部/手动仍 `X-Galaxy-Admin`。
- **精神/情绪/视野**：睡眠/睡眠债/饮酒/宿醉/行动程序化消耗；小时审查桶幂等；`vision_blur` 请求→Manager→Executor→TTL/恢复清除；roleplay 隔离。
- **交付面**：Web 第 13 面板「维护层」（`galaxy_plugin/web/index.html`）；KB 提示词 `【知识库检索】`；DSH 只读 `galaxy_memory_maintenance`（22 默认 / 12 layered 工具）。

新系统 flag 全部默认 **off**，旧 API/旧模式保持兼容。推荐验收档：`GALAXY_MEMORY_MAINTENANCE=1 GALAXY_KB_HYBRID=1 GALAXY_KB_VECTORS=1 GALAXY_EMBED_PROVIDER=hash GALAXY_CONTEXT_TIERS=1 GALAXY_MAINT_AGENTS=1 GALAXY_CORE_AUTO_APPROVAL=1 GALAXY_MIND_STATE=1`。

## 构建与验证

```bat
galaxy_plugin\scripts\build_windows.bat
galaxy_plugin\build\galaxy_person.exe --selftest
python -m pytest tests/test_galaxy_plugin.py tests/test_memory_kb_hybrid.py tests/test_context_tiers_lifecycle.py tests/test_maintenance_agents.py tests/test_l4_core_auto_approval.py tests/test_mind_state_emotion.py tests/test_l4_auto_curation_and_agent_experience.py tests/test_memory_maintenance_prompt.py tests/test_ui_memory_maintenance.py -q
node --test tests/test_dsh_plugin.mjs
```

- 回归：插件 pytest **191 passed**；仓库 `tests/` 全量 1563 passed/2 skipped/1 无关旧失败；DSH **32 passed**；selftest **14 组 ALL PASSED**；真实 DeepSeek `deepseek-flash` 与 Chromium 实测通过。
- 交付包：[`dist/galaxy-person-plugin-1.0.0.zip`](dist/galaxy-person-plugin-1.0.0.zip)、[`dist/dsh-galaxy-person-1.0.0.zip`](dist/dsh-galaxy-person-1.0.0.zip)、[`dist/galaxy-person-hub-1.0.0-win64.zip`](dist/galaxy-person-hub-1.0.0-win64.zip)；校验见 [`dist/SHA256SUMS.txt`](dist/SHA256SUMS.txt)。
- 维护层面板截图：[`galaxy_plugin/docs/screenshots/memory_maintenance_panel.png`](galaxy_plugin/docs/screenshots/memory_maintenance_panel.png)。

## DSH 内面板与模型路由（本次新增）

- DSH 内「Galaxy 人格」面板深度重构：分组侧边栏（概览 / 维护层 / 记忆与线索 / 人格与对话 / 运行与审计）+ 功能搜索、顶部主模型徽标；新增「维护总览」（L4/审批/留言板/日切/精神/视野）、「知识库」、「模型与 Agent」；线索页首次安装干净、支持隐藏碎片词；「模型与 Agent」可一键清空运行数据（保留模型设置）。
- **模型分配桥接**：下拉列表来自 DSH Host `ctx.llm` 当前模型目录（`/api/galaxy/_dsh/models`）；主 AI 与 9 个维护 agent 各自选择模型后，Hub 通过 DSH Host 的 OpenAI 兼容桥（`/api/galaxy/_dsh/v1/chat/completions` → `ctx.llm.prepareCall`）调用所选模型，无需另填 API Key；评审模型失败 fail-closed，其余回退规则/上游。
- **思考强度（reasoning_effort）**：主 AI 与 9 个维护 agent 均可独立设置思考强度（按所选模型能力列出 off/low/medium/high/max 等），支持一键批量应用到全部 Agent 或主 AI + 全部 Agent；模型不支持该档位时桥接自动回退模型默认强度并在回执注明。
- 新增测试 `tests/test_model_assignments.py`（主模型路由、L2/KB/评审 LLM、评审失败 fail-closed、reset 保留模型设置）。

## 手机兼容层与 QQ / B站 / 浏览器 App（本次新增）

- **维护层 Phone Runtime Sidecar**（`galaxy_plugin/phone_runtime/`，独立 Python 进程，默认 `127.0.0.1:18094`）：统一 App Manifest / 角标（未读、`@我`）/ 弹窗（群公告、`@我`）/ 屏幕行硬上限；所有重工具（ffmpeg HTTP Range 抽帧、Whisper 字幕转写、Playwright 网页读取、NeroNet 与 yt-dlp 下载更新）都在维护层执行。
- **QQ App（第一个接入 App，NeroNet 2.3.3）**：DSH 侧栏常驻「QQ 登录管理」专栏（官方登录窗口二维码截图直显、启动无头后台桥、一键下载/更新最新版）。原生机制如实说明：NeroNet 桥 Node 进程后台无头运行，Windows 官方 QQ 本体必须图形窗口扫码（原生 `login-qr` 仅 Linux X11），默认用 `-AdminPid` 保护个人 QQ 不注入，显式 `BotPid + confirm_inject` 才注入小号。OneBot v11 事件进模拟手机红点/`@我`/公告弹窗，并经 Hub `/api/ingress/qq` 受手机门控；发送统一走 Hub Outbox → OneBot HTTP 限速投递 → 回写 `/deliver` 回执。
- **B站 App**：热门/关键词刷视频 feed；严格真实墙钟预算桶（初始 20 秒缓冲 + 按倍速随真实时间回填，单次步长 ≤20s，并发连点也绝不可能一秒看完视频）+ 已播窗口抽帧拼图 + CC 字幕窗口切片或本地 Whisper（默认 tiny）区间转写；`yt-dlp` 自更新、B站扫码登录。
- **浏览器 App**：搜索每次推 10 条标题 → 往下滑翻批（最多 5 批）→ 点开只给第 1 屏（≤10 行/约 1100 字）→ 往下滑逐屏推进；SSRF 内网拦截；Bing 跳转链接解码还原真实域名。
- **DSH 模拟手机可视化**（新 Tab「手机 App」）：拟真机身、状态栏、App 图标红点与 `@` 角标、群公告/AT 弹窗、QQ 会话气泡、B站播放器帧画面+字幕条+进度、浏览器标题列表与逐屏正文；人类操作 `actor=human` 不会给 AI 绕过 Hub 手机 `held` 门控。
- **文档**：`galaxy_plugin/docs/PHONE_COMPATIBILITY_PLAN.md`（用户想法结构化总结 + 风控/原生事实 + 防秒看预算桶设计 + 后续优化建议）。新增测试 `test_phone_runtime.py`（14）与 `test_phone_sim_state.py`（1），全量 **191 passed**、DSH **32 passed**。NeroNet 专有二进制与 yt-dlp 不入库、不二次分发（仅本机官方下载）。

## 已知缺口（如实记录）

LLM 评审/planner/Curator 精修未接（当前确定性规则+独立上下文 hash+工具轨迹）；L4–KB `key_memory_ids` 双向链接未做；UI 发起审批申请表单未提供；精神“晕”的随机语义噪声未加；真实 DSH 面板登录态/视觉未重验。详见验收文档 §7。

## License

GNU Affero General Public License v3.0（见 [`LICENSE`](LICENSE)）。

## Flutter 用户管理界面（`galaxy_ui`）

> 深空极光风格的用户管理与星核控制台：Dart + Flutter 3.50.4，Web + Windows 双端，全部对接真实后端。

- 源码 / 文档 / 截图：[`galaxy_ui/README.md`](galaxy_ui/README.md) · 效果截图：[`galaxy_ui/docs/screenshots/`](galaxy_ui/docs/screenshots/)
- 8 个视图：**用户管理**（星图/卡片/列表三视图、节点与卡片拖拽分组/标签、滚轮/滑杆缩放、适应屏幕、双击放大、新建/编辑档案、亲密度/信任度、批量操作+撤销、发消息入 Outbox、会话角色分配、布局持久化）、总览（可拖拽重排卡片）、记忆与知识、人格与心智、世界与手机、QQ 桥接（安全待命 + 三步确认受控注入）、模型与代理、系统与事件。
- 新增后端：`/api/users`（用户目录聚合 + 建档/更新/批量/发消息）、`/api/ui/layouts`（布局持久化）、`/ui/*` 静态托管与 `/gateway/{hub,phone,qq}/*` 同源回环反代。
- 启动后访问：`http://127.0.0.1:18096/ui/`；桌面端：`dist/galaxy-ui-windows-x64-1.0.0.zip`（默认连接 18096）；`dist/galaxy-standalone-1.0.0.zip` 已内置 `ui/`。
- 验收：Flutter widget/交互测试 8 项、Playwright 真实浏览器 E2E 22 项、Galaxy pytest 全量 326 passed + 1 skipped、C++ `--selftest` ALL PASSED、DSH mock 51 项、`dart analyze` 0 error/0 warning。详见 `STANDALONE_ACCEPTANCE.md` §8。
