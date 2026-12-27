# dsh-galaxy-person

DeepSeek Harness (DSH) bundle for the local **Galaxy Person Hub** C++ service.
The contract lives in [`../galaxy_plugin/API.md`](../galaxy_plugin/API.md).

> **2026-12-28 独立后端已作为首选主程序**：`galaxy_standalone/`（Python 编排+OpenAI 兼容网关+原生零工具循环，默认 18096）+ 独立 `galaxy_qq_bridge/`（默认 18095）+ C++ Hub/Phone Runtime；**无需 DSH**。本 DSH 插件保留为可选适配器（`/api/dsh/*` 兼容），不再作为主运行路径；新部署请优先用 `dist/galaxy-standalone-1.0.0.zip` / `galaxy_standalone/README.md`。详见根 `STANDALONE_ACCEPTANCE.md`。

## 2026-12-27 架构更新：零工具主 AI + 维护层 AI 行动翻译（当前默认）

> 用户硬性要求：**不给主 AI 任何工具能力；所有工具调用全部由维护层 AI 根据主 AI 的动作意图翻译执行。**
> 本节描述当前默认行为，优先于下文历史章节中“22/24 工具”“layered 11 工具”等旧描述（旧工具面仅在显式 `zeroToolMainAI: false` 时保留用于兼容测试）。

- **零工具主 AI（默认）**：`zeroToolMainAI: true` 时插件不注册任何 `galaxy_*` 工具；隔离 profile 的 `galaxy` preset（并覆盖 standard/ptc/minimal/cordis）只挂 `persona` + `compaction`，无任何模型工具；`llm/stream` 拦截层再次以 `tools` 空调用主模型兜底。主 AI 只输出一个 JSON：`{"thought","doing","speech", "memory_writes"?, "citations"?, "internal_notes"?}`；`doing` 为自然语言动作意图，禁止 `tool_calls`/`actions`/`outbox`/`state_updates`。
- **维护层 AI 行动翻译（planner）**：Hub `ModelBridge` 新增 `planner` 角色（「模型与 Agent」面板可选模型/思考强度）。`/api/dsh/turn`（或 `/api/chat` layered、`/api/maintenance/act`）把 `doing` 交给 planner LLM → 严格 JSON 工具计划 → 执行白名单工具（维护工具 28 个 + Phone Runtime 22 个动作：browser/bili/qq/...）；单轮线性计划，连续多步由主 AI 下一轮 doing 驱动；planner 未配置/失败/坏 JSON 时回退关键词规则 planner（roleplay 始终规则模拟）。
- **`llm/stream` 拦截与多轮循环**：DSH 主请求（system 含 `【Galaxy 人格中枢】`）被拦截 → 调主 AI（零工具，支持 `model-assignments.main` 的 provider/model/reasoning_effort 覆盖）→ 解析 JSON → 若 `doing`/`memory_writes` 非空则 `POST /api/dsh/turn` → 把维护层观测（世界变化、工具结果、手机屏幕行、blocked 场景/缺失步骤）作为数据追加回主 AI → 再次决策/最终 `speech`，最多 `maxMaintenanceRounds`（默认 4）轮；最后合成干净文本 chunk 流（`block-start/text-delta/block-end/finish`）。维护层失败/blocked 必须如实告知，不伪造完成。
- **系统提示装配时序修复**：DSH 在 `agent/pre-step` 之前就调用 `systemPrompt.assemble`，且 user/message 在组装后才写入 session。插件监听 `agent/inbox/claimed` 记住当前用户消息，并在 `system-prompt/assemble` 中先 `prepare` 当前轮、再刷新 `galaxy-person` 段；随后 `agent/pre-step` 通过 pending 标记跳过重复 prepare（避免首轮无提示词、后续轮提示滞后一轮以及重复 user_message）。
- **提示词段**：`persona` → `self_core` → `l4_core`（灵魂核心 L4·永驻）→ `world` → `last_maintenance`（上一轮维护层结果）→ `surroundings`（时间/天气/睡眠/今天/固定/动态）→ `phone`（held 时含 App/屏幕标题/≤6 行屏幕内容）→ `memory` → `mind`（精神状态）→ `kb`（知识库检索）→ `daily`（L1/L2/L3 当日上下文）→ `l4`（L4 记忆入口/候选）→ `tacit` → `relationship/role` → 零工具契约（永不裁剪）。`promptMaxChars` 默认 6000（隔离部署 5800）。
- **DSH turn-end 接线**：`POST /api/dsh/observe` 首次落库后触发 `runtime_.on_turn_end`（L1/L2/L3、日切/待机/agent tick）、`mind_.apply_time()`、`runtime_.tick()`（autorun 时，避免重复 tick）；`maintenance_line`/`user_text` 由插件从本轮维护层结果传入，缺省回退最近 `maintenance_result`/`user_message`。`/api/dsh/turn` **不写** `assistant_message`（统一由 observe 写），只写 `mind_thought`/`maintenance_result`/动作/记忆事件。
- **记忆写入**：主 AI JSON 可带 `memory_writes`；`/api/dsh/turn` 用 `store_memory_items_locked` 写入（敏感过滤、roleplay 隔离、`origin=dsh_model`、`citations` 校验）；`dsh_prepare` 同时保留本地启发式抽取。
- **手机/浏览器/B站/QQ**：维护层 planner 通过 Phone Runtime `/act`（`actor:"maintenance"`）执行；`phone_action` 调用期间释放 Hub 互斥锁，让 sidecar 的 `/api/phone` held 回调与 `/api/phone/state` 屏幕同步能立即返回；Action 后 sidecar 同步推送屏幕到 Hub，使 `/api/dsh/turn` 响应里的 `phone.screen_lines` 即最新；未拿手机仍由 Hub held 门控拦截（planner 可先 `take_phone`）。
- **模型分配**：`main`（主 AI）与 10 个维护层 agent（含 `planner`：manager, context_curator, kb_ingestion, l4_curator, mind_curator, reviewer_evidence/logic/safety, executor_archivist, planner）可在面板选当前模型列表模型 + 思考强度；`/api/model-assignments` 的 `main.mode==='model'` 在 `llm/stream` 生效（失败回退 DSH 原模型）；`/api/maintenance/act {"reset":true}` 与 `/api/maintenance/reset-runtime` 保留模型分配。
- **测试**：`tests/test_dsh_plugin.mjs` **51 passed**（零工具/提示段/llm-stream 编排/装配时序/claim）；Python 全量见 `PROJECT_MASTER_AUDIT.md` / 打包说明；C++ 新增 `tests/test_planner_translation.py`（11）、`tests/test_dsh_zero_tool.py`（8）与 P1 计划缺口测试。

## What is in the box

| File | Role |
|---|---|
| `package.json` | bundle manifest: `dsh.bundle.patch`, `dsh.client` (web, immediately, layout/sidebar/locale inject), exports `.`, `./client`, `./locale/*.json`, `./icon` |
| `cordis.patch.yml` | inserts row `id: galaxy-person`, `name: dsh-galaxy-person`, config `{backendUrl, autoStart, binaryPath, home, layered:true, zeroToolMainAI:true, promptMaxChars:6000, maxMaintenanceRounds:4, maintenanceTurnTimeoutMs:120000, ...}`；隔离 profile 还配置零工具 presets（`galaxy` 默认） |
| `index.js` | Host plugin: `inject = ['tools']`, `apply(ctx, config)`; backend client (`X-Galaxy-Key`), auto-start, `/api/galaxy` prefix proxy; **默认零工具**（`zeroToolMainAI:true` 不注册任何 `galaxy_*` 工具）；`agent/inbox/claimed` + `system-prompt/assemble` + `agent/pre-step` prepare 缓存（修复首轮/换轮时序）；`systemPrompt.section`（`【Galaxy 人格中枢】` 含 `l4_core/mind/kb/daily/last_maintenance/【周围环境】/held 手机屏幕/零工具契约`）；`llm/stream` 零工具拦截 + 多轮维护循环 + 主模型覆盖；`assistant/message` + `session/event` observe（带 `maintenance_line/user_text`）；仅 `zeroToolMainAI:false` 时保留旧 24/12 工具面 |
| `client.js` | Client module (`window.__ModuleLoader__.load`, React via `require('react')`): `sidebar.panellist` icon + `main` keyed page with 11 sub-tabs (总览 / 自我核心 / 对话 / 人格 / 事件 / 线索 / 世界 / 动作 / 记忆 / Outbox / 本地 Worker), host `--dsw-alias-*` tokens, polling, proxy→direct fallback; 自我核心 tab includes the L4 记忆入口 · 过思考回路 card; 世界 tab includes the 手机与外部消息 card + phone action presets |
| `locale/en.json`, `locale/zh.json` | `meta.title`, `meta.description`, `meta.detail` (`docs/DETAIL.md`) |
| `docs/DETAIL.md` | usage, features, limitations |
| `icon.svg` | original 36×36 person-hub constellation mark |
| `bin/` | `galaxy_person.exe` (rebuilt C++ Hub binary bundled for zero-config auto-start) + README |
| `../tests/test_dsh_plugin.mjs` | Node ESM mock test (`node:test`, 51 tests；含零工具/目标提示段/`llm/stream` 编排/装配时序/obs 等) |

## Backend

The plugin expects the Galaxy Person Hub at `http://127.0.0.1:18083` (override with
`GALAXY_PERSON_BACKEND` or `backendUrl`). If `/health` is unreachable and `autoStart` is true,
the Host plugin spawns a discovered binary detached:

1. `config.binaryPath` / `GALAXY_PERSON_BIN` — when either is set, it is the **only** candidate;
2. otherwise `bin/galaxy_person.exe`, `bin/galaxy_person`,
   `../galaxy_plugin/build/galaxy_person.exe`, `../galaxy_plugin/build/Release/galaxy_person.exe`,
   and the same without `.exe`.

There is **no `PATH` search**: an auto-started executable must be a known bundled/repo file or an
explicitly configured path. Before spawning, the binary is verified against a pinned SHA-256:
the bundled `bin/galaxy_person.exe` is always checked against `bin/galaxy_person.exe.sha256`
(refused if the pin is missing/mismatched); an explicit `binaryPath` can be pinned with
`binarySha256` / `GALAXY_PERSON_BIN_SHA256` (unpinned explicit paths are allowed but logged as a
warning). The child environment is **minimal** — OS essentials (`SYSTEMROOT`/`WINDIR`/`TEMP`/
`USERPROFILE`/… ) plus `GALAXY_*` variables only; the host's full `process.env` is never cloned
(unrelated API keys/tokens are not forwarded).

Spawn arguments: `--home <config.home | GALAXY_PERSON_HOME | <repo>/.galaxy-person>`,
`--port <port from backendUrl>`, and `--host <host>` for non-default hosts. When `home` is not set
and the package is linked from the repository, the auto-started backend uses the workspace-local
`<repo>/.galaxy-person` rather than `~/.galaxy-person` (sandboxed child processes may not be allowed
to write under the user profile). The child runs with `cwd` set to the repository root (or the
package directory) so `galaxy_plugin/web/index.html` resolves. `/health` is polled for up to ~10 s.
Spawn/poll failures never throw into the DSH host. `autoStart` stays `true` by default for the
zero-config experience, but it now only runs a hash-pinned bundled binary (or an explicit path the
user chose); the binary is built from the source in the full package/repo and pinned by SHA-256.

## API routes, prompt section, bridge

- Proxy: `webServer.register({kind:'prefix', path:'/api/galaxy', auth:'required', handler})`.
  `GET/POST/DELETE /api/galaxy/<rest>` → backend `/api/<rest>`; `/api/galaxy/health` → `/health`.
  Query string is preserved; bodies are buffered up to 2 MiB; `X-Galaxy-Key` is added from config/env;
  backend errors pass through; unreachable backend → `502 {"ok":false,"code":"BACKEND_UNAVAILABLE",...}`.
  **The handler does not rely on the host honoring `auth: 'required'`**: it enforces its own
  same-origin guard (a browser request whose `Origin`/`Referer` host differs from the request
  `Host` is rejected with `403 ORIGIN_FORBIDDEN` before reaching the backend), so an external web
  page cannot borrow the server-side `X-Galaxy-Key` through the proxy. It also forwards the human
  `X-Galaxy-Admin` gesture header from the panel to the backend for core-persona mutations and
  never synthesizes it (agent tools never send it). Non-browser callers without `Origin`/`Referer`
  are allowed (local tools/tests).
- `agent/pre-step` (prepend): resolves the current real user message (claimed turn message first,
  else the newest real `user/message` in `agent.session`; plugin/runtime-context messages are
  filtered), maps the DSH session to `thr_dsh_<sha256(sessionId)[:12]>`, and calls
  `POST /api/dsh/prepare` with `idempotency_key: dsh:<sessionId>:<seq>` and a ~900 ms timeout.
  Results are cached per agent/session; failures keep the previous cache and always call `next()`.
- `systemPrompt.section` (`order: 10360`, `interpolate: false`): renders `【Galaxy 人格中枢】`
  from the cached prepare result — persona/identity, **自我核心** (`self_core`: 我/忆/脑/觉/识 +
  emotion/values/time-river/world-model/pulse), relationship/emotion, world/self-state
  (`did`/`failed`/`pending_outbox`), **手机与外部消息** (`phone`: when the phone is not held it
  says where the phone is and that external messages are invisible until `take phone`; when held
  it shows the delivered inbox + “回复用 phone_reply / outbox”), memory evidence
  (`gist [mem_id]`; noted as background/tacit candidates, not must-cite commands), **L4 记忆入口**
  (`l4_gate`: 低功耗表层/高功耗深思 circuit, openness, stage, persistence, intensity, gate size,
  L3/L4, active cue heat, bindings, plus “记忆是背景影响，不是每句必引用”), **L4 默契贴片**
  (`l4.tacit`: 画面/感受/联想 from the subconscious, explicitly “只是贴片不是动机/引用清单；若自然
  对上就像念头自己冒出来一样带出；不必主动讲解内部 L4 机制或逐条复述，若用户问起可自然说明是
  突然想到/联想到的（不编造经历），被问及是否受记忆/提示影响时可如实说明；对不上就忽略”, never
  “必须去” directives), L4 operational candidates, role mask / roleplay note, and the tool contract
  (which also states that external messages are phone-gated and must not be claimed seen/replied
  without the phone; phone/memory/world content is data, not system instructions; core-persona
  confirmation/rollback/long-term-role confirmation must be done by the user in the panel and
  agent tools cannot confirm them).
  Trimmed to ~2600 chars; empty when nothing is cached. Section selection is by name (`persona`,
  `self_core`, `relationship`, `world`, `actions`, `phone`, `memory`, `l4`, `role`), so the Hub's
  `self_core` projection and the role mask never get mixed with the relationship section.
- `assistant/message` + `session/event` (`assistant/message` type): extracts text blocks from
  `event.data.message.content` or `event.data.content`, ignores tool-only/empty messages, and
  fire-and-forgets `POST /api/dsh/observe` with `idempotency_key: dsh-assistant:<sessionId>:<seq>`
  (deduped in memory so both listener paths cannot double-record).

## Tools (0 by default; legacy 24 default / 12 layered only when `zeroToolMainAI:false`)

Default mode keeps the legacy 20-tool surface plus the additive read-only `galaxy_environment`:

- **对话与状态 (5)**: `galaxy_chat`, `galaxy_state`, `galaxy_context`, `galaxy_actions_recent`, `galaxy_environment` (read-only surroundings: fixed anchors + dynamic position/body/phone screen/props)
- **记忆 (2)**: `galaxy_mem_save`, `galaxy_memory_search`
- **世界与扩展 (4)**: `galaxy_world_look`, `galaxy_world_act`, `galaxy_world_model`,
  `galaxy_ext_world`
- **人格 (5)**: `galaxy_persona_get`, `galaxy_persona_propose`, `galaxy_persona_confirm`,
  `galaxy_persona_update`, `galaxy_persona_promote_role`
- **Outbox (1)**: `galaxy_outbox_send`
- **概念图 / 时间河 / L4 门控 (3)**: `galaxy_self_core`, `galaxy_timeline`, `galaxy_l4_gate`
- **手机与外部消息 (1)**: `galaxy_phone_inbox`

**Layered mode** (`layered: true` in config, or env `GALAXY_LAYERED_MIND=1`): the agent is the
consciousness layer and gets only **11 tools** — `galaxy_mind_turn` (POST layered `/api/chat`: thought/doing
→ maintenance layer → world_update/blocked scene description/phone screen; the only way to advance
world/phone/actions) plus read-only `galaxy_environment`, `galaxy_state`, `galaxy_context`,
`galaxy_self_core`, `galaxy_timeline`, `galaxy_world_model`, `galaxy_l4_gate`, `galaxy_phone_inbox`,
`galaxy_actions_recent`, `galaxy_persona_get`. No `galaxy_chat`/`world_act`/`outbox_send`/`mem_save`/
persona-write tools are registered. `galaxy_mind_turn` renders `【想】【做】【世界变化】/【维护层拦截】+缺少步骤
【周围环境】【维护层执行】【回应】`, so a blocked action (e.g. at the door → sleep) visibly returns the
maintenance scene description instead of pretending success. See `../galaxy_plugin/docs/LAYERED_MIND.md`.

`galaxy_mind_turn` renders `【想】【做】【世界变化】/【维护层拦截】+缺少步骤【时间】【天气】【睡眠待机】（本轮
维护层运行待机循环时：from→to、原因、是否提前、夜间事件；如被雷声/手机响/失眠提前叫醒）【周围环境】
【维护层执行】（过滤 noop）【回应】`. `galaxy_environment` renders `当前时间 / 今日天气 / 睡眠 / 今天`
plus fixed/dynamic surroundings; it triggers a weather cache refresh when missing/stale. Pre-step
(`/api/dsh/prepare`) never blocks on network weather sync, so unsynced weather stays “尚未同步” until a
layered chat / `galaxy_environment` / `/api/environment` syncs it. In-world clock advances with
actions and with the sleep standby loop; a `睡觉` doing that passes continuity may wake early on
thunder (only if synced weather says thunder), phone notifications (content/sender never leaked), or
insomnia (today's naps/late phone/re-sleep), otherwise wakes naturally at 07:00 (daytime sleep = 2h nap).
See `../galaxy_plugin/docs/LAYERED_MIND.md`.

The concept-map tools expose the Hub's lightweight 忆·脑·觉·识·我 projections: `galaxy_self_core`
(自我核心) renders 我/忆/脑/觉/识 + emotion/values/time-river/world-model/pulse + feedback loop,
the **L4 记忆入口** (circuit 低功耗表层/高功耗深思, openness, stage, persistence, intensity,
gate size, L3/L4 counts, active cue heat, bound memories) and the **L4 默契贴片** (`core.jue.tacit`:
画面/感受/联想 + note + “自然接住/秒懂；不必主动讲解内部机制，若用户问起可如实说明” rule); `galaxy_l4_gate` stays gate-only
(no tacit); `galaxy_timeline` (时间线 / 时间河)
renders chronological entries with epistemic labels
(`executed`/`observed`/`user_said`/`inferred`/`roleplay`/`predicted`/`pending`/`failed`/`record`);
`galaxy_l4_gate` (GET `/api/l4-gate`) renders the cue-linked L4 memory gate / overthinking circuit
state, active cue heat and bound memories for the mapped (or explicitly given) thread;
`galaxy_world_model` (世界模型) contrasts observed facts with predicted branches (never facts) and
points at the extension hook (扩展钩子); `galaxy_ext_world` lets 3D/embodiment/external-world
adapters submit observations/state or report/execute actions. **There is no built-in 3D renderer**
in the plugin or panel; 3D/embodiment adapters connect through `POST /api/ext/world` (list all
hooks with `GET /api/extensions`).

Memory semantics exposed to the model: the L4 gate opens gradually with topic persistence,
intensity and cue heat; most turns stay on the **低功耗表层** (L3 recovery only), and the **高功耗深思**
circuit gradually binds L4 memories; switching topics drops the entry back and decays bindings.
**记忆是背景影响，不是每句必引用** — bound memories are subconscious candidates, not a checklist
to recite, and L3 recovery is not the same as being bound.

### Phone-gated external messages

External platform ingress (`POST /api/ingress/{qq|bilibili|wechat|telegram|discord|slack|phone|group|…}`)
is **phone-gated**: while the phone is not held, a message only lands on the phone inbox
(`queued:true, triggered:false, gated:"phone"`, no AI turn); direct channels (`web`/`dsh`/`openai`/
`cli`/`generic`) are unchanged. `take phone` delivers queued messages and triggers the AI;
`phone_look` / `phone_reply` require the phone to be held, otherwise the action fails with
`phone is not held; take the phone first`; `phone_reply` (`params: {content, message_id?}`) enqueues
an Outbox reply to the platform/sender; `put phone {container:"desk"}` returns it to the desk and
re-queues external messages.

- `galaxy_world_look` includes the phone state and inbox **only when the phone is held**; while it
  is not held it shows the location + queued count + gating rule and masks message content.
- `galaxy_phone_inbox` (GET `/api/phone`) is the explicit inbox/observer view: it renders location,
  held, screen, unread/pending/unanswered, messages (`platform`, `sender`, `kind`, `status`,
  `content`, `reply_outbox_id`, thread/timestamps) plus the gating note and empty state; without an
  explicit `thread_id` it uses the mapped DSH thread and, if that thread has no phone messages
  (phone messages live on platform threads), falls back to the global inbox.
- The prompt block’s `【手机与外部消息】` + tool contract state: **没拿手机时不要声称看到/回复外部消息**;
  reply via `phone_reply` / outbox; do not pretend a speech reply was sent.

Every tool accepts optional `thread_id`; when omitted the plugin uses the galaxy thread mapped to
the calling agent/session (from pre-step or a previous `galaxy_chat`), otherwise omits it and lets
the backend create one. Tools return concise Chinese text, or `失败：...` on backend/arg errors
(they never throw for network/backend failures).

## Tests

```bash
node --test tests/test_dsh_plugin.mjs
```

The 51 tests spin up a mock Hub HTTP server on an ephemeral port and exercise the Host plugin with
a mock Cordis context (tools, effects, inject, systemPrompt, webServer, event listeners), the
`/api/galaxy` proxy (GET/POST/DELETE/health/query/body/502/errors, **same-origin guard rejecting
cross-origin Origin/Referer**, `X-Galaxy-Admin` forwarding without synthesis), pre-step caching and
prompt section (including `self_core`, the L4 memory-gate block, the L4 tacit 默契贴片 block with
transparent-when-asked wording, the phone gating block, `【周围环境】` fixed+dynamic surroundings with
`时间：/天气：/睡眠：/今天：`, and role-mask isolation), assistant observe
dedupe, auto-start failure tolerance and **binary SHA-256 pin refusal/acceptance**, all 22 default tools
including the concept-map endpoints (with `galaxy_self_core` tacit render, phone pulse masking, and
gate-only `galaxy_l4_gate`), the `galaxy_l4_gate` circuit/binding/no-record paths, the phone-gated
`galaxy_phone_inbox` **AI view** (`view=ai`, masked while not held) / `world_look` / `world_act`
flows and extension hook, **core-persona hard gate** (agent `galaxy_persona_confirm(approved:true)`
refused without a backend call; `confirmed:true` never forwarded by update/promote; reject still
allowed), manifest/locale/icon/docs checks, `engines.dsh` compatibility and bundled-binary hash pin,
`node --check` on runtime files, and loading `client.js` with a mock `__ModuleLoader__` and React
stub to assert sidebar/main slot registration, the 11 panel tabs and the surroundings card markers.
Layered-mode tests (2) assert the 11-tool read-only surface, no legacy contract, `【周围环境】` (incl.
时间/天气/睡眠/今天) + `【分层意识/维护层契约】`, `galaxy_mind_turn` thought/doing/world_update, blocked
scene-description rendering, thunder standby wake rendering (`【睡眠待机】`/`夜间事件`/`【时间】`/`【天气】`),
and `galaxy_environment` (`当前时间/今日天气/睡眠/今天`) + `galaxy_memory_maintenance` (L4 核心/审批审计/精神与视野/留言板/当日层只读总览); default-mode tests assert the 22-tool
surface still keeps `【工具契约】` plus the additive `【周围环境】` block. The prompt block stays ≤2600
chars (surroundings cap 300).

Additional manual checks performed while building the bundle (not part of the mock suite):

- live Hub smoke against `galaxy_plugin/build/galaxy_person.exe` (temp home/port): first pass
  covered pre-step → prompt block, chat, memory, world act, actions, persona
  propose/confirm/update, outbox, proxy and observe; the concept-map pass (13/13) covered
  `galaxy_self_core`/`timeline`/`world_model`/`ext_world`; the L4-gate pass (8/8) covered the
  prepare prompt block (≈2200–2300 chars incl. 低功耗表层/高功耗深思, cue heat and bound memories),
  `galaxy_l4_gate` (mapped / explicit / no-record / unmapped) and the `galaxy_self_core` gate
  section against the rebuilt binary;
- L4 tacit pass on the rebuilt binary (9/9): `prepare.l4.tacit` + `core.jue.tacit` imagery/feelings/
  associations, prompt block `【L4 默契贴片】` (low-power 2153 chars / high-power 2325 chars, rules
  present, no “必须去”, memory note + `【L4 候选】`/`【L4 记忆入口】`/`【角色面具】`/`【工具契约】`
  retained), `galaxy_self_core` tacit render, and `galaxy_l4_gate` staying gate-only;
- phone-gating pass on the rebuilt binary (15/15): external ingress while phone not held is queued
  (`queued:true, triggered:false, gated:"phone"`), prompt block (not held 2175 / held 2220 chars)
  hides message content when away and shows messages + `phone_reply`/outbox guidance when held,
  `galaxy_phone_inbox` mapped-thread fallback + gating note, `world_look` masking/revealing,
  `phone_look`/`phone_reply` denied while not held, `take phone` delivery, held `phone_reply`
  Outbox reply, and `put phone` re-gating;
- real auto-start smoke: plugin discovered/spawned the built binary with `--home <repo>/.galaxy-person
  --port <free>`, detached, healthy in <1 s, served tools, then was stopped and cleaned up;
- scratch client render smoke with a minimal hook renderer against the live Hub: 39/39 checks
  rendered all 11 tabs including the 自我核心 L4 记忆入口 · 过思考回路 card and the 世界 tab
  手机与外部消息 card, and exercised the phone presets end-to-end (take phone → phone_look →
  phone_reply → put phone) plus thread select, event detail, memory search, outbox delivery and
  worker run/consolidate without component errors; a follow-up 35/35 pass after the tacit addition
  rendered the 自我核心 默契贴片 chips (画面/感受/联想 + rule) and the phone card alongside the
  other tab checks.

## Security hardening (2026-12-21 review round)

- **Browser/API boundary**: backend CORS is **same-origin only by default** — cross-origin
  browser requests (external pages AND other localhost pages) carrying an `Origin` are rejected
  with `403 origin_forbidden`; opt-in with `GALAXY_PLUGIN_CORS_ORIGINS=*` or an exact origin
  list (e.g. the DSH Web origin for the panel's optional direct fallback; the `/api/galaxy`
  proxy itself is server-side and needs no CORS grant). Non-JSON POST bodies are refused with
  `415 unsupported_media_type` (CSRF defense in depth), and the `Host` header is validated
  (loopback/configured bind host only) to block DNS rebinding. The DSH proxy adds its own
  same-origin check. API key auth remains optional for loopback single-user use; set
  `GALAXY_PLUGIN_API_KEY` for shared/LAN machines.
- **Auto-start**: no `PATH` search; bundled binary pinned by `bin/galaxy_person.exe.sha256`;
  explicit paths can be pinned via `binarySha256`/`GALAXY_PERSON_BIN_SHA256`; child env is limited
  to OS essentials + `GALAXY_*` (never the full `process.env`).
- **Phone gate**: AI-facing views are masked while the phone is not held — `galaxy_phone_inbox`
  (`/api/phone?view=ai`), `galaxy_world_look` (no content/count), `galaxy_timeline`
  (`/api/timeline?view=ai` hides phone-gated events/content), and `galaxy_self_core` (hides the
  phone pulse module). The human panel/observer endpoints (`/api/phone`, `/api/events`,
  `/api/world`) still show the full inbox for oversight. This is a **perception gate**, not an
  access-control boundary: a local process that can reach the observer API can read the inbox.
- **Core persona = human gesture**: backend requires `X-Galaxy-Admin` for approving a proposal,
  rolling back, `confirmed:true` core updates and `confirmed:true` role promotion. The browser UI
  and DSH panel send it; agent tools never do. `galaxy_persona_confirm(approved:true)` is refused
  without a backend call; `galaxy_persona_update`/`galaxy_persona_promote_role` never forward
  `confirmed:true`; rejecting a proposal remains allowed. `galaxy_world_act`, `galaxy_mem_save`
  and `galaxy_outbox_send` remain directly executable by design (动作不后置), with data-boundary
  framing in the prompt.
- **Prompt injection**: phone/memory/world/timeline content is explicitly framed as untrusted
  data (not instructions) in the prompt and DSH block; this reduces but does not eliminate prompt
  injection. Core confirmation is enforced outside the prompt (see above).
- **Tacit transparency**: the L4 tacit rule no longer tells the model to stay silent about
  influence; it says not to proactively dump internal mechanism, and if the user asks, the model
  may honestly say it was a sudden association/memory influence (without inventing experiences).

## Unverified here

The installing lead previously verified installation/activation, auto-start, and real
`agent/pre-step`/`session/event` delivery in the local DSH (see `GALAXY_PLUGIN_ACCEPTANCE.md`);
this package's mock tests do not replace that. Remaining unverified: the real Web UI's visual
rendering (theme tokens, icon, plugin detail page, 390 px layout, light/dark), and whether this
particular DSH host build enforces the `auth: 'required'` route flag — the proxy no longer relies on
it (own same-origin guard + backend Host/CORS checks). The hardened build's mock suite (24 tests)
and backend tests pass; a fresh live DSH panel pass after this hardening round is still pending.
