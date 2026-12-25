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

- 回归：插件 pytest **176 passed**；仓库 `tests/` 全量 1563 passed/2 skipped/1 无关旧失败；DSH **29 passed**；selftest **14 组 ALL PASSED**；真实 DeepSeek `deepseek-flash` 与 Chromium 实测通过。
- 交付包：[`dist/galaxy-person-plugin-1.0.0.zip`](dist/galaxy-person-plugin-1.0.0.zip)、[`dist/dsh-galaxy-person-1.0.0.zip`](dist/dsh-galaxy-person-1.0.0.zip)、[`dist/galaxy-person-hub-1.0.0-win64.zip`](dist/galaxy-person-hub-1.0.0-win64.zip)；校验见 [`dist/SHA256SUMS.txt`](dist/SHA256SUMS.txt)。
- 维护层面板截图：[`galaxy_plugin/docs/screenshots/memory_maintenance_panel.png`](galaxy_plugin/docs/screenshots/memory_maintenance_panel.png)。

## DSH 内面板与模型路由（本次新增）

- DSH 内「Galaxy 人格」面板深度重构：分组侧边栏（概览 / 维护层 / 记忆与线索 / 人格与对话 / 运行与审计）+ 功能搜索、顶部主模型徽标；新增「维护总览」（L4/审批/留言板/日切/精神/视野）、「知识库」、「模型与 Agent」；线索页首次安装干净、支持隐藏碎片词；「模型与 Agent」可一键清空运行数据（保留模型设置）。
- **模型分配桥接**：下拉列表来自 DSH Host `ctx.llm` 当前模型目录（`/api/galaxy/_dsh/models`）；主 AI 与 9 个维护 agent 各自选择模型后，Hub 通过 DSH Host 的 OpenAI 兼容桥（`/api/galaxy/_dsh/v1/chat/completions` → `ctx.llm.prepareCall`）调用所选模型，无需另填 API Key；评审模型失败 fail-closed，其余回退规则/上游。
- **思考强度（reasoning_effort）**：主 AI 与 9 个维护 agent 均可独立设置思考强度（按所选模型能力列出 off/low/medium/high/max 等），支持一键批量应用到全部 Agent 或主 AI + 全部 Agent；模型不支持该档位时桥接自动回退模型默认强度并在回执注明。
- 新增测试 `tests/test_model_assignments.py`（主模型路由、L2/KB/评审 LLM、评审失败 fail-closed、reset 保留模型设置）。

## 已知缺口（如实记录）

LLM 评审/planner/Curator 精修未接（当前确定性规则+独立上下文 hash+工具轨迹）；L4–KB `key_memory_ids` 双向链接未做；UI 发起审批申请表单未提供；精神“晕”的随机语义噪声未加；真实 DSH 面板登录态/视觉未重验。详见验收文档 §7。

## License

GNU Affero General Public License v3.0（见 [`LICENSE`](LICENSE)）。
