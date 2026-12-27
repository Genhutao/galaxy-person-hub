# Galaxy 记忆 / 维护层新系统 · 验收与审计（P0–P4 / G1–G5）

> 日期：2026-12-25（Asia/Shanghai）｜工作区：`I:\AI-new-Fram`  
> 设计/计划：[`MEMORY_MAINTENANCE_PLAN.md`](MEMORY_MAINTENANCE_PLAN.md)（v1.8）  
> 代码提交：`cb72002`（P0）→ `8124f83`（P1）→ `3959bae`（P2）→ `b0a7f2a`（P3）→ `358e4c2`（P4）→ 本验收提交（P5）  
> 交付包：`dist/galaxy-person-plugin-1.0.0.zip`、`dist/dsh-galaxy-person-1.0.0.zip`、`dist/galaxy-person-hub-1.0.0-win64.zip`；最终包哈希/校验以 `dist/SHA256SUMS.txt` 与 `dist/README.md` 为准（本文件在包内，无法自引用最终包哈希）；DSH 内置 `bin/galaxy_person.exe` 已同步为本次 P5 构建并更新 `.sha256`。  
> 目标：按用户要求“设立详细的分目标+总目标，开始完善整套系统，把整套系统打造到逻辑极其严密，同时完成目标升级优化”。

## 1. 交付总览（分目标 → 状态 → 证据）

| 分目标 | 阶段 | 状态 | 核心交付 | 自动化证据 |
|---|---|---|---|---|
| G1 知识库/线索图/混合检索 | P0 | ✅ | `memory_kb.cpp/.hpp`；`mm_knowledge_cards/cue_entities/cue_relations/card_cues/embeddings/card_audit`；cue/别名/关系(1–3 跳)/向量/词法混合；`hash`/`local_openai`/`none` + 降级；`/api/knowledge/*`、`/api/memory/search?hybrid=1`；旧 `l4_gate` 加 `axis:"space"` + 低功耗不写绑定/bound_ids/bound_total 旧账修复 | `tests/test_memory_kb_hybrid.py` 9 项；`讲解石` 四路径 |
| G2 时间层生命周期 | P1 | ✅ | `context_tiers.cpp/.hpp` + `day_settlement.cpp`；L1 跨天滚动（不按日清）；L2 出窗一句话（生成日）；L3 按首 cue 分组仅当天；当天检索只查当天 L2/L3；日切冻结→规则 KB 兜底/agent staging→丢弃；TTL/多日跳/回拨/重启幂等；旧事件 seed L1 | `tests/test_context_tiers_lifecycle.py` 7 项 |
| G3 多 agent/Manager/留言板/经验/KB 归纳 | P2 | ✅ | `agent_runtime.cpp/.hpp`；Manager 评判 request/need/dispatch/result/拒绝+note；KB 归纳 agent 工具轨迹（`kb.search_similar`/`upsert`/`merge`/`link_relation`/`embed`）处理日切快照与请求；Context Curator run/经验；经验注入→2 次成功且 eff≥0.7 晋升团队；租约/任务/运行/审计/事件 | `tests/test_maintenance_agents.py` 5 项 |
| G4 L4 灵魂核心 + 极严格自动审批 | P3+ | ✅ | `l4_core.cpp/.hpp`；四类（core_self/people≤5/loves≤8/drives≤5）；硬门槛（证据 event/L3 解析、来源≥2–3、跨天≥3–5、轮次≥5、评分≥4–6、用户来源、幅度、冷却/频率、提案者回避、CAS）；3 独立确定性评审（evidence/logic/safety；各自 prompt/context hash）；Manager 终审不得翻案；24h 观察期自动转正/安全信号自动回滚；手动 admin 校正/回滚；运行期 `state_updates` 的 `l4_*`/`core` 走内部链、零 pending 用户确认；**L4 Curator 日切跨日自动归纳**（L1 用户轮次+L3 快照→证据不足只记 skipped，达标自动提交严格审批链）；**每 agent 工作经验**（Manager/L4 Curator/3 评审/Executor/Context/KB/Mind 全部写入并可晋升团队）；L4 prompt 永驻不裁；KB core 先验仅加权 | `tests/test_l4_core_auto_approval.py` 5 项 + `tests/test_l4_auto_curation_and_agent_experience.py` 2 项 |
| G5 空间轴/心智/情绪/视界/酒精/配额 | P4 | ✅ | `mind.cpp/.hpp`；6 状态；睡眠/睡眠债/夜醒/宿醉/饮酒/休息/吃饭/深夜手机程序化消耗；小时审查桶幂等 + bounds 内 agent 精修 + Manager `approved_bounded`；`vision_blur` 请求→Manager→Executor 任务→状态→prompt/UI→恢复/TTL 清除；`bandwidth` 缩放 gate/quota/tacit/KB top-K/跳数 + 精确 cue 保底 + 安全题下限；roleplay 隔离；旧 L4 gate API 兼容 | `tests/test_mind_state_emotion.py` 4 项 |
| G6 交付/UI/DSH/真实模型/Chrome/打包/验收 | P5+ | ✅ | Web「维护层」13 面板（L4/审批/留言板/当日层/日切/KB/精神/视野模糊/agent/经验/审计）；KB 提示词段（`【知识库检索】`）+ L4/精神/当日层组合；DSH 只读 `galaxy_memory_maintenance`（22 默认/12 layered 工具）；真实模型、Chromium、打包、文档 | `tests/test_memory_maintenance_prompt.py` 2 项；`tests/test_ui_memory_maintenance.py` 1 项；真实模型实测；截图 |

## 2. 全量验证结果

| 验证 | 命令/方式 | 结果 |
|---|---|---|
| 插件后端 + UI（pytest） | `pytest tests/test_galaxy_plugin.py ... test_l4_auto_curation_and_agent_experience.py`（17 个插件测试文件） | **175 passed**（旧 140 + P0 9 + P1 7 + P2 5 + P3 5 + P4 4 + P5 prompt 2 + 新 UI 1 + P5+ L4 自动归纳/全 agent 经验 2；含旧 UI 2） |
| DSH 插件 mock 测试 | `node --test tests/test_dsh_plugin.mjs` | **28 passed**（原 27 + `galaxy_memory_maintenance` 只读总览 1） |
| C++ 自测（14 组） | `galaxy_plugin/build/galaxy_person.exe --selftest` | **ALL PASSED** |
| 真实浏览器（Chromium/Playwright） | `tests/test_ui_memory_maintenance.py`；另 `docs/screenshots/memory_maintenance_panel.png` | 真实页面：L4 手动核心、rollback、两次饮酒→视野模糊、关闭/开启遮罩、手动精神状态、L1/当日检索、KB 混合检索、need 留言板、tick、无 pageerror |
| 真实模型（DeepSeek `deepseek-flash` @ `api.deepseek.com/v1`） | 独立 Hub，全部新 flag 开启；L4 手动 `loves:核桃`；KB 卡 `讲解石`；mind 低能量；两轮 `include_prompt` | 两轮均 `mode=upstream, fallback=false`：① `讲解石` 命中 KB 段并答出“蒋介石谐音梗…不是正式称谓”；② L4 核桃 + 低能量状态答出“记得你喜欢核桃/合桃谐音梗…累了先歇会儿”；prompt 同时含 L4/精神/KB 段；输出契约解析正常（`MAX_TOKENS=900`） |
| 仓库 `tests/` 全量 | `python -m pytest tests -q`（在 `I:\AI-new-Fram`，P5+ 复跑） | **1563 passed, 2 skipped, 1 failed**（279s；唯一失败仍为并行 `natlife` 旧问题 `tests/test_frame_projection.py::test_release_encoder_only_during_hold`：`InitiatedConversation` 无 `suspended`；10352 subtests passed；插件相关 175 项全过） |
| 仓库根 `pytest .` | `python -m pytest -q` | 收集阶段 18 errors（`external/Adhara2` 可选依赖 + `natlife/adapters/test_review_browser.py` 浏览器依赖），与插件无关；插件在 `tests/` 子集全过，见上 |
| 打包/校验 | `python galaxy_plugin/scripts/package_zip.py` | 三个 zip 重建 + SHA256SUMS 校验；版本与文件清单见 §8 |

## 3. 关键不变量与安全/零确认审计

### 3.1 运行期零用户确认（绝对禁忌）

- 全链路无 `awaiting_user` / `pending_user` / 弹窗 / “等待用户确认”：
  - KB 写入（admin HTTP 是**人工/管理入口**；维护 agent 内部直调 `MemoryKb` 工具，不产生用户确认）。
  - L2 出窗、L3 日切、KB 归纳、staging/TTL：自动/内部；`request/need` 由 Manager 内部评判派发；need 留板供后续优化。
  - L4/core 自动改写：内部审批链；**`state_updates` 的 `l4_loves`/`core` 不再生成旧 `persona_proposed` 待确认**；证据不足内部拒绝（`state_updates` 结果 `needs_confirmation:false, user_prompted:false`）；测试断言 `persona_proposals` 中 core pending = 0。
  - 精神/视野模糊：Mind 请求→Manager 批准→Executor 落状态，无用户发问；`bounded_agent_note` 明示“不找用户”。
  - 观察期/自动回滚：自动执行并审计，不找用户。
- 旧 `persona` 手动 pending 提案路径仍保留，供人工治理/兼容旧测试；**外部直接 core 确认/回滚仍需 `X-Galaxy-Admin`**（未降级；无 admin 403）。
- 手动/调试 HTTP 写入（`/api/knowledge/*`、`/api/maintenance/core/{request,manual,rollback,observe}`、`/api/maintenance/board`、`/api/maintenance/mind/set`、`/api/maintenance/tick`）仍需 admin；未授权 403。

### 3.2 L4 / 知识 / 角色 / 精神隔离

- **知识永不进 L4**：L4 仅 `core_self/people/loves/drives`；`test_l4_core_auto_approval` 断言 `mm_l4_core` sections == `{core_self, loves}` 且 KB 卡不在 L4；`manual`/request 拒绝 `knowledge` 段。
- KB/日切/L4/精神互不改层：P4 测试断言配额/状态变化不改 KB 卡数、L4 版本、tier 计数；P3 测试断言 L4 变化不改 KB/知识。
- 角色扮演：不生成 L2/L3、不写 KB/经验/L4/core、不注入 L4/精神/KB prompt、不改真实 mind 状态（`simulated:true`）；roleplay 证据在 core 审批中被 R1/R3 拒绝。
- 精神状态不是事实/安全免责：prompt 明示安全/事实底线不降级；安全/事实查询 `demand_high_quality` 保留配额下限；精确 cue 命中不被低带宽过滤（测试 `测试卡` 低带宽仍返回 1 且 direct≥0.85）。
- 无通用内容安全拒答/激素/3D/真实外发/训练权重（沿用边界）。

### 3.3 审批与审计可回放

- `mm_core_change_requests/reviews/approval_audit` 记录提案、硬门槛、三评审（verdict/reasons/concerns/evidence_check/prompt_hash/independent_ctx_hash/model）、Manager 决策、应用/观察/转正/回滚；`GET /api/maintenance/core-requests[/{id}]`、`/core-reviews`、`/core/versions` 可回放。
- 3/3 才通过；任一 reject/abstain 不通过，Manager 不翻案；提案者/Manager 不能当评审（硬拒绝）；no-op R2 拒绝；注入/边界弱化 R3 拒绝；模型自证 R1 拒绝；roleplay R1 拒绝；超幅/证据不足/冷却/频率在评审前硬拒绝（测试覆盖）。
- 观察期：persona 键/删除/叙事 provisional；+24h 才转正（日期变了但不足 24h 不转正）；观察期内出现 R3 安全拒绝信号 → 自动回滚 core + persona；审计 `observation_rollback`。
- 手动 admin 回滚从 `before_json` 快照恢复行 + persona 同步 + 版本快照；`mm_l4_versions` 记录；测试验证 rollback 后版本/内容/状态。

## 4. 默认开关决策（P5）

新子系统全部 **默认 off**，`legacy` 行为保持旧测试/旧 API 字节级兼容：

| flag | 默认 | 作用 |
|---|---|---|
| `GALAXY_MEMORY_MAINTENANCE` | off | 新子系统总开关（旧路径不受影响） |
| `GALAXY_KB_HYBRID` | off | KB 混合检索 + 提示词 `【知识库检索】` 段 |
| `GALAXY_KB_VECTORS` + `GALAXY_EMBED_PROVIDER` | off / `none` | 向量检索；`hash` 离线确定性 / `local_openai` 兼容端点；无向量自动降级 cue+词法 |
| `GALAXY_CONTEXT_TIERS` | off | L1/L2/L3/当天检索/日切/丢弃 |
| `GALAXY_MAINT_AGENTS` | off | 多 agent runtime/Manager/留言板/经验/KB 归纳；开启后日切走 staging+agent（`day_rule_promote` 仅作为 off 时兜底） |
| `GALAXY_AGENT_AUTORUN` | on | 仅 `maint_agents` 开启时：时间推进/对话结束自动 tick；off 时可手动 tick |
| `GALAXY_CORE_AUTO_APPROVAL` | off | L4 核心/审批链/`state_updates` 内部路由/L4 prompt/核心先验；off 回旧 persona 提案/手动 |
| `GALAXY_MIND_STATE` | off | 精神/小时审查/饮酒/视野模糊/配额耦合/精神 prompt |

**推荐验收/使用档（显式开启，不改变默认）**：

```bat
set GALAXY_MEMORY_MAINTENANCE=1
set GALAXY_KB_HYBRID=1
set GALAXY_KB_VECTORS=1
set GALAXY_EMBED_PROVIDER=hash   & rem 或 local_openai + URL/model
set GALAXY_CONTEXT_TIERS=1
set GALAXY_MAINT_AGENTS=1
set GALAXY_AGENT_AUTORUN=1
set GALAXY_CORE_AUTO_APPROVAL=1
set GALAXY_MIND_STATE=1
```

> 说明：`core_auto_approval` 打开后，自动改写仍受“证据跨天/多源/3 评审/冷却/观察”极严格约束；日常单日/单轮对话基本只会得到内部拒绝（不产生用户确认），这是设计意图而非故障。

## 5. 迁移与回滚

- **增量建表**：`mm_*` 全部 `CREATE TABLE IF NOT EXISTS`；旧表结构不变；`mm_l1_turns.cues_json` 为 P1 增量列，`db.cpp` 启动时自动 `ALTER TABLE` 迁移旧库（已有 DB 无需手工操作）。
- **旧 API 兼容**：`/api/memory*`、`/api/l4-gate`（旧字段保留 + 新增 `axis/stage_label/tacit_limit/...`）、`/api/persona*`（admin 行为不变）、`/api/maintenance/time|act|tools`、`/api/events`、`/api/state`、`/api/self-core` 均保留；旧 140 测试 + DSH 原 27 测试全过。
- **回滚**：关闭对应 flag 即回到旧路径（数据仍留存，可再开）；L4 行/版本/请求支持 admin `rollback`；KB 卡支持 deprecate/forget；`compat` 数据不自动删除。
- **不污染旧数据**：新表独立；L4/KB 与旧 `memory` 分离；legacy `/api/memory` 内容不变（`backfill` 仅手动/管理端触发）。

## 6. 真实模型 / Chromium 证据摘要（已脱敏，不含 key）

- 真实模型（`deepseek-flash`，`max_tokens=900`，`mode=upstream`，`fallback=false`）：
  - Q1（`讲解石是什么梗？`，cues=`讲解石`）：KB 命中 `讲解石（蒋介石谐音梗）`（score≈0.88）；prompt 含 `【知识库检索】`（敏感卡中性标注）；回答：“‘讲解石’就是蒋介石的谐音梗…只是玩梗的说法，不是正式称谓…”。
  - Q2（`我有点累，你还记得我喜欢什么吗？`，cues=`核桃`，mind energy=32/focus=40/irrit=42/clarity=45）：prompt 含 `【灵魂核心（L4）】` 的 `核桃` 与 `【精神状态】` 标签（有点累/心里有点燥）；回答：“记得，你喜欢玩核桃、合桃那种谐音梗…累了就先歇会儿，别硬撑。”
- Chromium（Playwright headless，真实 `galaxy_person.exe` + 独立 `web/index.html`）：`tests/test_ui_memory_maintenance.py` 通过；截图见 `docs/screenshots/memory_maintenance_panel.png`（L4 核心/审批、留言板、当日层、KB、agent/经验、模糊预览/可关闭遮罩）。

## 7. 已知缺口 / 未实测项（如实列出，不冒充完成）

1. **LLM 评审/LLM planner 未接入**：L4 评审与 KB/Mind/Manager/L4 Curator 的决策目前是**确定性规则 + 工具执行 + 独立上下文 hash**（`deterministic-rules-v1` / heuristic）；真实模型仅用于主对话与真实模型验收。计划中的“LLM 评审/LLM 归纳增强/LLM Manager”保留为后续可插拔路径；当前实现满足“规则不可用时仍严格/可用（fail-closed 拒绝，不放行）”，但尚未做“LLM 不可用→parked 重试”的 LLM 分支。
2. **L4 日切自动候选提炼（已补，P5+）**：`L4Core::curate_day` 已接入 `process_day_job`：从当天 L3 概念/知识候选取 cue，汇总跨天 L1 用户轮次 + 近期 L3 快照；仅当用户轮次≥5、跨天≥3、L3 佐证≥1 且含喜欢/驱动/在意语义时才提交严格审批链（否则 `evidence_not_enough` 仅记 skipped）；`settlement.audit.l4_curation/l4_skipped` 留痕；`tests/test_l4_auto_curation_and_agent_experience.py` 覆盖自动 3/3 落库与证据不足跳过。仍限规则信号（LLM 提炼为后续）。
3. **每 agent 工作经验（已补，P5+）**：Manager/L4 Curator/3 评审/Executor 在 L4 链路写经验，Context/KB/Mind 既有；`mm_agent_experience` 覆盖 9 个维护 agent；2 次成功且 eff≥0.7 晋升团队；验收测试断言 9 个 agent 均有经验且至少 1 条 team。评审/Manager/Executor 经验目前用于审计/可复用记录，尚未反向注入确定性规则（LLM 版本可读经验）。
4. **L4-KB `key_memory_ids` 双向链接**未实现（L4 行有字段/空数组；KB 检索加权按 core cues 生效；未做 key_memory_ids 双向维护）。
5. **UI 审批申请表单**未提供：面板提供 L4 查看、审批/审计、管理员回滚、手动校正、need 留言板、mind 校正、KB/当日检索、tick；发起自动 L4 请求/手动 core 校正走 admin API；`test_ui_memory_maintenance` 覆盖回滚/校正/need/检索/模糊等。
6. **DSH**：新增只读 `galaxy_memory_maintenance`（总览精神/L4/agent/留言板/时间层），未单独再注册 `galaxy_mind_state`（已含于总览）；DSH 面板真实登录态（此前已知 401）未重新验证；DSH 只读兼容测试为 mock 后端。
7. **精神“晕”的噪声/邻域扰动**：实现为配额收窄/标签/表达/视野模糊/TTL；未加入随机语义噪声或邻域扰动（避免答非所问）；精确 cue/安全底线保底已实现。
8. **仓库全量测试**：`tests/` 下 1561 passed / 2 skipped / 1 failed，唯一失败与本次无关（并行 `natlife` 旧问题 `AttrError 'InitiatedConversation' object has no attribute 'suspended'`；未触碰 `natlife/`、`.gitattributes`、`HANDOVER*`、`N1_*`、`test_role_follow.py`、`test_frame_projection.py`）；仓库根 `pytest .` 因 `external/Adhara2` 可选依赖与 `natlife` 适配器浏览器依赖在收集阶段报错（非插件）；插件相关 173 + DSH 28 + selftest 全过。
9. **真实 DSH 面板视觉/Chromium 面板未重测**（独立 Web 维护层面板已 Chromium 实测）；真实模型只测两轮，未做长对话/多语言/工具循环压力测试。

## 8. 复现命令

```bat
cd I:\AI-new-Fram
galaxy_plugin\scripts\build_windows.bat
galaxy_plugin\build\galaxy_person.exe --selftest
python -m pytest tests/test_memory_kb_hybrid.py tests/test_context_tiers_lifecycle.py tests/test_maintenance_agents.py tests/test_l4_core_auto_approval.py tests/test_mind_state_emotion.py tests/test_memory_maintenance_prompt.py tests/test_ui_memory_maintenance.py -q
python -m pytest tests/test_galaxy_plugin.py tests/test_layered_mind.py tests/test_time_weather_standby.py tests/test_program_details.py tests/test_ui_regression.py tests/test_l4_gate.py tests/test_phone_gate.py tests/test_capability_details.py tests/test_architecture.py -q
node --test tests/test_dsh_plugin.mjs
python galaxy_plugin\scripts\package_zip.py
```

## 9. 2026-12-27 更新（P0 零工具主 AI/维护层 AI 行动翻译 + P1 计划缺口）

> 本文件 §1–§8 为 2026-12-25/26 阶段记录，其中 §7 的“LLM 评审/LLM planner 未接入、DSH 主对话未接记忆/精神/L4/KB、真实 DSH 面板未重测、经验未注入（LLM 版本可读经验）”等条目已被后续实现覆盖；以本节与 `PROJECT_MASTER_AUDIT.md` §0.1、`GALAXY_PLUGIN_ACCEPTANCE.md` §4.13 为准。

### P0（已实现并真实部署实测）

- **主 AI 零工具 + 维护层 LLM planner**：DSH 主 AI 不注册任何工具、只输出 `{thought,doing,speech,memory_writes?,citations?}`；维护层 `planner` 模型（第 10 个 agent）把 `doing` 翻译为线性工具计划（28 维护工具 + 22 Phone Runtime 动作），失败回退规则 planner；`/api/dsh/turn` 执行并写 `mind_thought`/`maintenance_result`/动作/记忆事件；`/api/dsh/prepare` 补 `daily/l4_core/mind/kb/last_maintenance`；`/api/dsh/observe` 首次触发 `on_turn_end`（L1/L2/L3/日切/待机/agent tick）、`mind.apply_time()`、`runtime.tick()`（去重）。真实隔离部署实测见 `GALAXY_PLUGIN_ACCEPTANCE.md` §4.13；测试：`test_planner_translation.py` 11、`test_dsh_zero_tool.py` 8、DSH 51。
- **经验与 LLM 注入（P1，见下）**、`key_memory_ids`、Context L3 LLM 结果见后续小节（若尚未完成会在此如实标注）。
- **真实 DSH 面板/宿主**：本机隔离部署（`I:\AI-myfish-2`，独立 profile + 真实 Edge/Playwright）已实测 DSH 主对话零工具闭环、面板「模型与 Agent」Planner 行、手机 App/模拟手机；此前“401 未重测”限制在隔离部署已绕过并验证。

### P1（已实现，2026-12-27；`tests/test_p1_plan_gaps.py` 5 项 + 全量 306 passed (1 skipped)）

- **经验注入 LLM prompt**：`agent_experience_prompt`（`agent_runtime.cpp/.hpp`）注入 L4 三 reviewer、Manager 终审、`l4_curator`、`mind_curator`、`context_curator`（L2 LLM）与 `kb_ingestion`；`executor_archivist` 无 LLM 调用（仅落库/归档+写经验），无需 prompt。测试断言各 prompt 含对应种子经验。
- **Manager LLM 终审**：显式分配 `manager` 时启用（通配 `*` 不改变旧规则流程）；3/3 后调用，输出 `approve`/`reject`；reject 写 `manager` 审计（`source:"llm"`/model）、`core_change_rejected`、manager 经验，不应用 core；approve 继续原子落库/观察期；失败/坏 JSON/无效 decision 回退规则（`manager_llm_fallback:true`），不卡审批链；评审者仍 fail-closed。Board Manager（AgentRuntime）也接 LLM（显式分配时）。
- **L4 ↔ KB/memory `key_memory_ids` 双向链接（最小可靠实现）**：`mm_knowledge_cards.key_memory_ids_json`（旧库迁移）；`link_core_kb_locked()` 在 L4 apply 事务内运行：L4 行 `key_memory_ids` = 匹配 cues/title/key/person_ref 的 active memory ids（≤8）+ 匹配 KB 卡 ids（≤8）；KB 卡 `key_memory_ids` = 反向链接的 L4 行 ids（≤16）。边界：apply 时刷新（非实时触发）；子串 compact 匹配非语义；初始 core_self 无 cues 跳过。
- **Context L3 LLM**：未加（仍规则聚合；计划允许规则/可选 LLM）；L2 LLM 已带 experience。
- **测试**：`tests/test_p1_plan_gaps.py` **5 passed**（reviewer/manager 经验 + Manager LLM approve；Manager reject + bad-JSON fallback；L4 Curator LLM 经验/提案；Mind/Context L2 经验；L4↔KB/memory 双向链接）。全量 Python **306 passed (1 skipped)**，selftest 14 组 ALL PASSED，DSH mock **51 passed**。
- **已知**：Manager LLM 仅在显式分配 manager 模型时启用（避免旧规则测试/通配批次改变行为；面板可为 manager 单独选模型）；L4-KB 链接在 apply 时重算；如后续新增 memory/KB 卡需重链可触发一次 rollback/manual/apply 或后续加钩子。
