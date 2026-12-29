# Galaxy Person Hub · Flutter 管理界面（`galaxy_ui`）

> 深空极光风格的 **用户管理与星核控制台**：以「用户管理」为核心，覆盖总览、记忆与知识、人格与心智、世界与手机、QQ 桥接、模型与代理、系统与事件共 8 个视图。
> 由 **Dart + Flutter 3.50.4** 构建，Web 与 Windows 桌面双端；后端为独立运行的真实星核服务（C++ Hub + Phone Runtime + QQ Bridge + Python 网关），无 mock 数据。

![用户星图](docs/screenshots/01_users_starmap.jpg)

## 1. 立即使用

**本机生产部署（已运行）**

- Web：<http://127.0.0.1:18096/ui/>（由 `galaxy_standalone` 网关同源托管，静态文件位于 `<home>/ui/`）
- Windows 桌面端：`dist/galaxy-ui-windows-x64-1.0.0.zip` → 解压后双击 `galaxy_ui.exe`（默认连接 `http://127.0.0.1:18096`）；源码构建产物在 `galaxy_ui/build/windows/x64/runner/Release/`。
- 桌面端需先启动独立后端（`python -m galaxy_standalone --home <HOME> run --detach`）。

**从源码运行 / 构建**

```powershell
# 本目录（galaxy_ui）；Flutter 3.50.4 位于 I:\AI-myfish-2\tools\flutter\bin
flutter pub get
flutter run -d edge                          # 开发调试（Web，直连 18096 需同源或改用网关托管）
flutter build web --release --base-href /ui/ --no-web-resources-cdn
flutter build windows --release
flutter test                                 # 8 项 widget / 交互测试
dart analyze lib test                        # 0 error / 0 warning（20 条 info）
```

Web 产物部署：将 `build/web/` 复制到独立后端 home 的 `ui/` 目录（或在 `<home>/config.json` 的 `ui.dir` 指定路径），刷新 `http://127.0.0.1:18096/ui/` 即可；网关也会自动发现仓库内 `galaxy_ui/build/web`。

## 2. 功能地图（全部对接真实接口）

| 视图 | 关键能力 | 主要接口 |
|---|---|---|
| **用户管理**（核心） | 星图/卡片/列表三视图；节点拖拽定位、滚轮/滑杆/按钮缩放、适应屏幕、双击放大；节点/卡片**拖到分组、标签、星标、置顶、归档桶**批量归类；列表拖拽排序；搜索/平台/分组/标签筛选与排序；多选批量栏+撤销；新建/编辑档案（标签、备注、亲密度、信任度、优先级、标记）；QQ 好友/群/自定义/Web/主用户档案；向 QQ 用户发消息写入统一 Outbox；会话角色分配（`/api/threads/{id}/role`）；布局（视图、节点坐标、排序、筛选）持久化 | `GET/POST /api/users`、`POST /api/users/{id}`、`/api/users/batch`、`POST /api/users/{id}/message`、`GET /api/users/{id}`、`POST /api/threads/{id}/role`、`GET/POST /api/ui/layouts` |
| **总览** | 可拖拽重排的仪表盘卡片（顺序持久化）：主用户问候与星核摘要、4 项大数字滚动、四服务健康、用户与关系、心智能量、QQ 版本、模型路由、近期事件时间线、快捷入口 | `/api/standalone/status`、`/api/state`、`/api/users`、`/api/events`、`/api/mind`、`/api/model-*`、`/api/ui/layouts` |
| **记忆与知识** | L1/L2/L3 分层与计数、日切信息；记忆检索（关键词高亮/类型筛选）、新增、遗忘；知识卡片列表/创建/编辑；L4 核心（core_self/people/loves/drives）：**核心自我每项最长 1000 字**、长文折叠展开、**「写入初始身份」引导弹窗**（一次设置 身份/价值/边界/叙事，字符计数、预填、原子校验、同步人格 core、审计与回滚）、手动写入、变更审计与回滚 | `/api/memory/*`、`/api/knowledge/*`、`/api/maintenance/core*`（含 `POST /api/maintenance/core/initial-identity`） |
| **人格与心智** | 9 组人格参数草稿/未保存提示/逐组保存/还原（含依恋风格、防御偏好、核心身份/价值/边界编辑）；提案批准/拒绝、长期角色晋升、版本历史回滚；心智能量环、5 项可调状态、视界模糊、情绪标签/表达、安全边界、小时审查 | `/api/persona*`、`/api/mind*`、`/api/maintenance/mind/set` |
| **世界与手机** | 房间/时间/天气/位置、身体状态与环境物品、可达物品；**世界时钟默认跟随本机真实时间推进**（`实时时间` 徽标；`手动设定` 后可用 **「同步现实时间」** 一键回归现实时间；`配置起始` 仅用于确定性回放）；**实时手机为只读观察视图**（未拿手机时显示「手机在桌上 · AI 尚未拿起手机」锁定屏与「未拿手机 · 内容不会推送给 AI」提示；持有后只读显示当前手机屏，观察者不能点击/开应用/返回/忽略弹窗）；手机收件箱为**人类观察视图**（明确标注不属于主 AI 输入）；**世界页不提供任何强制主 AI 执行动作的按钮**（无环顾四周/拿起手机/放回书桌；世界动作只由主 AI 自己的维护层「想/做」与动作循环驱动；`同步现实时间`/`刷新天气` 仅校正环境）；**新增「世界叙事」面板**：AI 叙事（`world_narrator` 描绘的模拟环境，未分配/失败时模板回退）+ 程序状态 + 工具/程序引用（`引用 N 条`；未拿手机时手机消息与手机工具引用整段消失）；含状态签名失效提示；每 5 秒同步 | `/api/environment`、`/api/world`、`/api/phone`、`/api/phone/apps`、`/api/phone/act`、`/api/weather/refresh`、`POST /api/maintenance/time` |
| **QQ 桥接** | 官方 QQ 已装/最新版本与更新提示、NeroNet 状态、精简的运行状态（QQ 运行进程数 + PID 列表，不再堆叠安全声明/安全约束卡片）、下载/安装（QQ 运行时禁用）、**安装包就绪下方可展开的「安装包列表」**（版本/大小/来源/时间/SHA-256/校验/当前就绪/最近已安装 + 逐包「安装」按钮，QQ 运行时禁用并提示先退出）、**安全待命启动**与**三步确认受控注入**（选/输 PID → 勾选专用 QQ → 逐字输入 `INJECT`，弹窗保留精简风险确认）、扫码登录检测与候选窗口、OneBot 配置/状态、QQ 渠道 Outbox、模拟 QQ App | `/gateway/qq/status`、`/qq/qq/installers`、`/qq/qq/install`（`installer_id`）、`/qq/qr`、`/ensure`、`/qq/download`、`/qq/start`、`/qq/stop`、`/onebot/*` |
| **模型与代理** | 主模型 Hero、角色路由矩阵（主模型 + 10 个 agent 的 provider::model / 推理强度，只提交改动）、**「一键设置全部」**（一次选模型 + 思考强度，全部 = 主模型 + 10 代理，或仅未指定代理；预览 + 单请求写入 + 自动重载）、Provider 目录（**直接填写/覆盖 API Key：可写不可读，仅脱敏显示尾 4 位；留空保持、可清除已存密钥；无环境变量/安全声明**；**「扫描模型」** 实时请求 `/models` 并合并去重；旧 `api_key_env` 仅作为隐藏兼容字段保留）、Bridge 只读说明、独立网关对话测试 | `/api/model-assignments`、`/api/model-providers`、`/api/model-providers/discover`、`/api/maintenance/agents`、`/v1/models`、`/api/standalone/chat` |
| **系统与事件** | 四服务健康与运行计数、实时事件流（4s 自动刷新、topic 过滤、搜索、展开/复制 JSON）、Outbox 队列（手动成功/失败投递、状态筛选）、动作账本、维护看板/经验、维护巡检、危险区重置（双重确认 + 输入 `RESET`） | `/api/events`、`/api/outbox*`、`/api/actions`、`/api/maintenance/*`、`/api/state` |


## Windows 桌面端 · 极简皮肤（2026-12-29）

同一 Flutter 工程以编译期开关 **`--dart-define=DESKTOP_SKIN=true`** 构建 Windows 桌面端专属皮肤；Web 默认构建保持原深空主题与其像素级 E2E 不变。桌面端连接本机网关 `http://127.0.0.1:18096`。

| 总览（极简卡片 / 柔光） | 用户星图（无星点/轨道环的静默星座） |
|---|---|
| ![桌面总览](docs/screenshots/20_desktop_overview.jpg) | ![桌面用户](docs/screenshots/21_desktop_users.jpg) |
| **世界与手机（AI 叙事 + 引用，中性手机屏）** | **QQ 桥接（专属隔离 QQ 进程：独立副本/profile，直接自动绑定账号、零候选窗口；「一键接入」自动完成登录页弹出、NeroNet 自动安装/桥接与 OneBot 自动配置）** |
| ![桌面世界](docs/screenshots/22_desktop_world.jpg) | ![桌面QQ](docs/screenshots/23_desktop_qq.jpg) |
| **模型与代理（平卡 + 细边）** | **记忆与知识（中性指标 + 玉色环）** |
| ![桌面模型](docs/screenshots/24_desktop_models.jpg) | ![桌面记忆](docs/screenshots/25_desktop_memory.jpg) |

### 设计原则（极简配色 + 柔和光影 + 柔和动效）

- **配色**：暖石墨中性（`#0A0B0D / #121418 / #15171B`）+ 单一玉色强调 `#8FDFC3`；琥珀/珊瑚/雾蓝/灰紫仅作语义提示，全部降饱和；不再按页切换霓虹主题色。
- **去花纹**：背景不再有星空、网格、星云团、轨道环、渐变霓虹边、角落光斑；仅保留深墨渐变 + 三团极慢漂移（48s 周期）的低透明柔光 + 轻晕影；手机屏/QQ/模型/星图等原蓝紫渐变全部中和为石墨色。
- **材质**：平卡 + 1px 细边（`white 6.5%`）+ 深柔影（`black 28–42%`，blur 22–34）；悬停仅轻抬（-1.2%）+ 阴影呼吸 + 细边提亮；不再有彩色 glow 边。
- **层级**：侧栏只留图标 + 中文页名（悬停提示英文/快捷键）、细点服务状态、精简页脚；顶栏只留面包屑 + 搜索 + 状态细点 + 命令面板 + 刷新 + 时间；页头 = 标题 + 一句说明 + 操作，无 44px 渐变图标块与 `LIVE/ROUTING` 徽标堆叠。
- **柔和动效（全部低幅度、无弹跳/无炫光）**：
  - 背景柔光漂移 + 指针轻微视差；品牌标记 5.2s 呼吸光；在线状态 2.2s 呼吸点；
  - 页面切换 460ms 淡入 + 1.2% 上移；导航项错峰入场 + 选中指示条 260ms 展开 + 悬停微缩放；
  - 卡片悬停轻抬/阴影呼吸 240ms；按钮悬停 200ms、按压 0.985 缩放 110ms；
  - 数字 900ms `easeOutCubic` 缓动；世界叙事 480ms 淡入位移切换、引用 chips 380ms 切换；
  - 骨架 1.4s 轻脉冲；对话框/命令面板柔和缩放淡入；刷新图标 620ms 旋转。

### 桌面端构建与验证

```powershell
# 桌面端（极简皮肤）
flutter build windows --release --dart-define=DESKTOP_SKIN=true
# 浏览器预览同一皮肤（用于无桌面环境验证/截图）
flutter build web --release --base-href /ui/ --no-web-resources-cdn --dart-define=DESKTOP_SKIN=true
python galaxy_ui/tool/desktop_smoke.py            # 语义驱动冒烟：24/24
```

- Win32 runner（`windows/runner/`）：Win11 深色标题栏（自绘墨色 caption/文字色/细边并强制 dark）、深色窗口背景防白闪、最小窗口 1120×700、初始 1440×900、新极简应用图标（`resources/app_icon.ico`）。
- 桌面端 zip：`dist/galaxy-ui-windows-x64-1.0.0.zip`，含 `Start Galaxy Person Hub.cmd`（确认/自动启动本机 18096 后端再拉起 `galaxy_ui.exe`）与 `README.txt`。
- 本轮验证：`desktop_smoke.py` **24/24**（8 页面语义与渲染、命令面板、Alt+B 折叠/恢复、用户新建对话框、记忆知识库/L4 标签页、模型一键设置对话框、世界叙事面板、0 控制台错误；1440×900 与 1280×800 截图无报错）；Flutter widget **56 passed**；`dart analyze lib test` 0 error/0 warning；原深空 Web Playwright E2E **22/22 + 67/67** 保持通过；桌面真机启动验证：窗口标题 `Galaxy Person Hub`、深色标题栏、响应正常、加载生产 18096 数据、页面与「写入初始身份」对话框可用（真机截图 `artifacts/desktop_window_screen.png`，含生产数据仅本地留存）。

### 桌面端边界（如实）

1. **Web 仍是原深空主题**：极简皮肤是桌面端编译期皮肤；`18096/ui/` Web 保持原布局与已验证 E2E。若希望 Web 也切换极简皮肤，需同步重调 Web E2E 的像素坐标脚本。
2. 桌面端为纯客户端（不含 API Key/后端）；需本机 18096 后端在线。`Start Galaxy Person Hub.cmd` 在本机存在 `I:\AI-myfish-2\standalone-app` 时会自动拉起后端，否则请先启动 `Galaxy Standalone`。
3. `desktop_smoke.py` 在浏览器中验证同一皮肤与交互（语义/文本驱动），不替代桌面窗口的像素级点击；真机验证覆盖窗口启动/标题栏/数据加载/对话框/页面，未做桌面端全流程像素自动化。
4. 1280×800/1440×900 截图与 1120×700 最小窗口逻辑基于响应式 `compact` 分支；未做 4K/多显示器缩放专项测试。
5. 生产真机截图含本机路径/身份等数据，仅保留在本地 `artifacts/`，不进入公开仓库与分发包。

### 本次增强截图（2026-12-28）

| 写入初始身份（最长 1000 字，批量设置 + 原子校验） | 保存后的核心自我（长文折叠 / 展开） |
|---|---|
| ![写入初始身份](docs/screenshots/14_l4_initial_identity_dialog.jpg) | ![L4 保存](docs/screenshots/13_l4_saved_long_identity.jpg) |
| **世界页：实时时钟 + 世界叙事（AI/模板）+ 引用 + 只读手机锁定屏** | **主 AI 自己拿起手机后：世界叙事含「手机在手上」，消息作为引用块插入** |
| ![世界实时时间](docs/screenshots/15_world_live_time.jpg) | ![手机在手上](docs/screenshots/15b_world_phone_held.jpg) |
| **Provider 编辑：直接填写 API Key + 扫描模型** | **一键设置全部模型 + 思考强度（主模型 + 11 代理）** |
| ![Provider 编辑](docs/screenshots/16_provider_editor.jpg) | ![一键设置](docs/screenshots/17_models_bulk_dialog.jpg) |
| **应用后：主模型 + 10 代理统一路由** | **QQ 桥接：精简安全文字 + 安装包列表（逐包安装）** |
| ![模型应用](docs/screenshots/18_models_applied.jpg) | ![QQ 安装包列表](docs/screenshots/19_qq_installers.jpg) |

生产实测（`opendesign::deepseek-v4-flash` · world_narrator medium）：[`docs/screenshots/15d_world_narrative_live.jpg`](docs/screenshots/15d_world_narrative_live.jpg) —— 「AI 描绘」徽标 + 连续场景叙事 + 程序引用 3 条 + 只读锁定手机；未拿手机时叙事明确写「手机…屏幕是暗的，没去碰它」，无消息正文。

**架构导图**（仓库 `docs/`）：[维护层架构思维导图](../docs/maintenance-layer-mindmap.png)（`docs/maintenance-layer-mindmap.html`）· [单轮理想循环调用链与职责划分](../docs/ideal-single-loop-mindmap.png)（`docs/ideal-single-loop-mindmap.html`）。

### 用户管理交互速查

| 操作 | 方式 |
|---|---|
| 选中用户 | 星图点击节点 / 卡片或列表行单击 |
| 放大查看 | 星图节点或卡片**双击**；卡片右下角放大按钮；详情面板右上角 `⤢`；详情/卡片命中后打开全屏放大视图（关系、标签、备注、会话角色、消息、Outbox、记忆、发送） |
| 移动节点 | 星图拖拽节点（位置持久化） |
| 缩放到光标 | 鼠标滚轮；顶部缩放条 `− / 滑杆 / +`、百分比；`适应屏幕` 按钮；`回到中心` |
| 拖到分组桶 | 星图：拖节点到底部「松开以应用」条（分组 / 星标 / 置顶 / 更多分组…）；卡片：拖卡片到左侧分组行；标签：拖到左侧标签 chip；快捷拖放：星标、置顶、取消星标、归档、标签 |
| 调整顺序 | 列表视图拖左侧手柄；总览拖卡片右上角手柄（均自动保存） |
| 批量操作 | 勾选卡片/列表行左侧圆点 → 顶部批量栏（移动分组 / 加标签 / 移除标签 / 星标 / 置顶 / 归档 / 全选 / 取消）；批量结果可**撤销** |
| 发消息 | 选中用户 → 底部输入框回车或发送；QQ 用户写入统一 Outbox（OneBot 在线时投递，离线保持 pending）；响应中的幂等键防重复点击 |
| 分配角色 | 详情「会话与角色」→ 分配角色（写 `/api/threads/{id}/role`） |
| 快捷键 | `Ctrl+K` 命令面板（页面/用户/操作搜索）；`1–8` 切换视图；`/` 聚焦用户搜索；`N` 新建用户；`G` 循环星图/卡片/列表；`Esc` 取消选择/关闭；`Alt+B` 折叠侧栏；`Ctrl+R` 刷新全部 |

> 所有写操作均走 `galaxy_standalone` 同源代理 `/gateway/{hub,phone,qq}/...`：由服务端注入 `X-Galaxy-Admin`（仅回环、校验 `Origin`），前端代码不含任何管理员密钥或 API key。

## 3. 架构与设计（遵循 Flutter 官方 skills）

实现遵循 `flutter/agent-plugins` 的 `flutter-build-responsive-layout`、`flutter-apply-architecture-best-practices`、`flutter-use-http-package`、`flutter-implement-json-serialization`、`flutter-add-widget-test` 与 `dart-run-static-analysis` 指引，分层清晰：

```
lib/
├── main.dart / app.dart                 入口；AppScope 注入全局控制器
├── data/
│   ├── services/api_client.dart         HTTP 封装、统一错误、同源网关路径映射、超时
│   └── repositories/galaxy_repository.dart  唯一数据源：所有后端接口的强类型封装
├── domain/models/                       UserProfile / UserDetail / PersonaBundle / MindSnapshot / MemoryBundle …
├── state/
│   ├── app_controller.dart              导航、健康轮询（8s）、Toast、布局读写、全局刷新
│   └── app_scope.dart                   InheritedNotifier 作用域（`AppScope.of(context)`）
└── ui/
    ├── core/theme/galaxy_theme.dart     深空配色、头像渐变、Material 3 主题
    ├── core/effects/                    星云视差背景、玻璃卡片、入场/按钮/徽章/滑杆动效
    ├── core/widgets/                    骨架屏、错误重试、对话框、表单组件
    ├── core/shell/app_shell.dart        侧栏、顶栏、服务健康、命令面板、Toast、页面切换
    └── features/{users,overview,memory,persona,world,qq,models,system}/
```

- **状态管理**：`ChangeNotifier` ViewModel + `AnimatedBuilder`/`InheritedNotifier`（无第三方状态库）；`UsersController` 负责目录/筛选/布局/批量/撤销/详情/消息；页面懒加载，`refreshTick` 触发刷新，健康轮询不引发重复加载。
- **网络**：`http` 包；`ApiClient` 统一超时、非 2xx 抛出 `ApiException`（解析 `{error, code}`），禁止返回 `null` 静默失败；桌面端默认 `http://127.0.0.1:18096`，Web 端按 `Uri.base` 推导同源；支持 `--dart-define=GATEWAY_ORIGIN=...`。
- **视觉**：`#050814` 深空底 + 青/紫/粉/琥珀霓虹；Canvas 绘制星云、星点、轨道与星座连线；节点大小随亲密度/消息量变化，选中节点脉冲光环与沿连线流动的光点；`Entrance` 错峰入场；悬停辉光、弹簧缩放；三种密度（星图 / 卡片 / 列表）；窗口宽度 < 1180 自动收窄侧栏与工具栏；内容在 1280–1920 与窄视口下不溢出。
- **用户星图**：`StarMapCanvas`（`CustomPainter`，屏幕空间绘制以保持文字锐利）；确定性分组聚类初始布局；节点/连线/角标/标签；底部拖放桶；滚轮以光标为中心缩放；`fit` 自适应；受控平移；双击手动判定（与星图/卡片/列表一致，避免手势竞技场延迟）。
- **持久化**：`GET/POST /api/ui/layouts`（服务端原子写 `<home>/ui_layouts.json`）；用户管理保存视图/节点坐标/排序/筛选；总览保存卡片顺序；`重置布局` 可恢复默认。
- **错误与空状态**：首次加载骨架屏；失败 `ErrorRetryView` 可重试并保留旧数据（静默刷新失败只 Toast）；每个视图与每个子区均有中文空状态说明，不用假数据填充；`404/400/403` 服务端文案直接呈现。

## 4. 安全边界

- 客户端不读取、不存储、不回显任何 API key/token；Provider 仅展示 `api_key_configured`/`api_key_env`。
- 网关 `/gateway/...` 仅允许回环目标（`127.0.0.1/localhost/::1`），拒绝跨源 `Origin`，剔除 hop-by-hop 头；`X-Galaxy-Admin` 仅在服务端注入。
- QQ 桥接：**绝不动个人 QQ**。安全待命仅以 `-AdminPid` 排除现有 QQ 进程；受控注入必须完成三步确认（选择 PID → 勾选“专用 QQ” → 逐字输入 `INJECT`）才发送 `{confirm_inject:true, bot_pid}`；QQ 运行中禁用安装；停止操作仅针对桥自有的 `owned_processes`。UI 不会自动启动、注入或关闭 QQ。
- 重置运行时：先红色确认，再输入 `RESET`；清空事件/线程/记忆/Outbox 等运行数据，保留 `user_profiles`、模型分配与 Provider 目录。

## 5. 测试与验收

| 层级 | 内容 | 结果 |
|---|---|---|
| 静态分析 | `dart analyze lib test` | **0 error / 0 warning**（21 条 info：文档/风格提示） |
| Widget / 组件测试 | `flutter test`：设计组件、`UserProfile` 解析、星座布局确定性、详情面板（合成 + 真实 Hub 抓取 JSON fixture）、星图（选中/空白取消/双击放大/节点拖拽/缩放按钮/滚轮/拖到分组桶）、QQ 注入三步确认门禁与取消、QQ 页面（安装包列表/切换/安装成功/待安装/错误/空态/精简运行提示/移除安全文案/1280×720 无溢出）、模型页（一键设置全部 10 代理/仅未指定/预览/错误/重载、Provider 编辑：脱敏状态/留空保持/输入覆盖/清除/扫描成功失败与合并）、纯 payload 构造 | **56 passed**（覆盖 5 个测试文件；`flutter test` 全量） |
| 真实浏览器 E2E | Playwright + Edge（1600×1000），隔离栈（Hub `18193` + 网关 `18196`）加载新构建 Web，校验后端真实状态并留存截图：基线 7 用户、节点拖拽持久化、搜索、UI 新建用户（名称/分组/标签/备注落库）、卡片拖到「家人」桶、发送消息入 Outbox、双击放大+Esc 关闭、刷新后视图/节点/数据持久化、列表拖拽排序、总览卡片拖拽重排持久化、记忆/知识/人格/心智/世界/QQ 页面加载、全程 0 控制台错误 | **22/22 checks**，截图见 `artifacts/e2e_*.png` |
| 真实浏览器 E2E（6 项改进 + 世界页只读/世界叙事 + 手机门控） | `e2e_improvements.py`：写入初始身份（824 字身份 + 425 字叙事落库、persona 同步、审计请求、展开）；**世界页无强制动作按钮**（按语义节点校验无环顾四周/拿起手机/放回书桌）、**手机只读观察**（未拿起显示锁定桌面；拿起后只读屏）；**世界叙事面板**：初始模板叙事「你此刻在房间」+ 程序引用 3 条（时间/天气/手机不在手上），`/api/environment` 含 `world_narrative` + `references`；拿起后展示「手机正拿在手上」与「手机消息 · qq·阿茶」引用；放回后手机引用消失并回到模板/锁定桌面；**手机门控链**：未拿手机时 `/api/context` 的 system/messages/environment 不含「新到的龙井」与未读计数、`phone_look` 被拒 → `take` 成功送达 → prompt 可见 → UI「AI 手持中」→ `phone_look` 可见 → `put` 后 `phone_look` 再次被拒，新上下文 system/messages/environment/recent_changes 均无手机内容 → UI 回到锁定桌面；手动固定 2026-01-02 08:30 → UI 手动设定 → 点击同步现实时间恢复实时；Provider 编辑（无安全/env 声明、直接输入新 Key、扫描用新 Key 覆盖探测 4 模型并合并、保存后尾号 9876 且不回显、无覆盖 discover 使用已存 Key）；一键设置全部（GUI 选模型 + high → main+11 agents 全 high、显式全 true、11/11）；QQ 页面（安全文案移除、安装包列表 2 个、运行中待安装且不写安装状态、非法 id 拒绝）；全程 0 控制台错误 | **67/67 checks**（`e2e_improvements.py`），截图 `artifacts/e2e_imp_*.png` |
| Windows 桌面端（极简皮肤） | `desktop_smoke.py`（语义驱动）：8 页面加载与内容、命令面板、Alt+B 折叠/恢复、用户新建对话框、记忆知识库/L4、模型一键设置对话框、世界叙事+引用+只读手机、0 控制台错误；1440×900/1280×800 截图；真机启动窗口验证（标题/深色标题栏/响应/生产 18096 数据/对话框） | **24/24 checks**；真机窗口截图本地 `artifacts/desktop_window_screen.png`；桌面包 `dist/galaxy-ui-windows-x64-1.0.0.zip` |
| 后端 pytest | 用户目录 6 项 + 网关 UI/反代 14 项 + **本轮后端 10 项**（provider 直写/脱敏/保留/清除/非法 key、discover 覆盖 Key 临时性与错误脱敏、直连路由使用已存 Key、通配符 **11 代理**显式标记、L4 core_self 1000 字与 full prompt、初始身份批量/原子校验/回滚/persona 恢复、世界时钟实时/advance/set/sync_real、config 确定性、旧冻结时钟迁移、**手机感知门控/步骤连续性/未拿手机零泄露/put 后再次隐藏**、**AI 世界叙事（LLM/模板/状态签名失效）+ 工具引用（手机消息/网页）+ 单轮回灌观测 + 引用正文不进叙事 agent**）+ QQ 安装包 13 项 | 全量 **349 passed, 1 skipped**；见 `STANDALONE_ACCEPTANCE.md §8/§9/§10/§11` |
| 构建产物 | Web release（33 MB）、Windows x64 release（`galaxy_ui.exe` + `flutter_windows.dll` + `data/`） | 构建成功；桌面端启动验证窗口标题 `Galaxy Person Hub`、进程响应正常 |

E2E 复现：

```powershell
# 隔离栈（不触碰生产 18093-18096），自动种子 7 位用户 / 5 条记忆 / 3 张知识卡 / Outbox
python galaxy_ui/tool/e2e_stack.py start --seed      # 隔离 Hub 18193 + 隔离 QQ 18195(伪安装包) + 网关 18196
python galaxy_ui/tool/e2e_playwright.py             # 22 checks（用户管理主流程）
python galaxy_ui/tool/e2e_improvements.py           # 50 checks（本轮 6 项改进）
python galaxy_ui/tool/e2e_stack.py stop
```

## 6. 生产部署现状

- 生产栈：Hub `127.0.0.1:18093`、Phone Runtime `:18094`、QQ Bridge `:18095`、Gateway `:18096`（已更新为新 Hub exe + 新网关代码 + `ui_host.py`；`<home>/ui/` 为本次 Flutter Web 构建）。
- 生产数据保持真实且干净：用户目录仅 `self:owner`（尚无 QQ 入站消息），未写入任何测试数据；真实浏览器验证生产 `/ui/` 加载 0 错误、`/gateway/hub/api/users`、`/gateway/phone/apps`、`/gateway/qq/status` 均 200。
- 旧版网关/可执行文件备份于 `I:\AI-myfish-2\backup-ui-20261228\`。

## 7. 如实说明的边界（未自动化验证项）

1. **写操作覆盖**：浏览器 E2E 真实验证了用户新建、标签、分组拖拽、列表排序、Outbox 消息、布局保存，以及本轮：**写入初始身份**（824 字身份 + 425 字叙事落库、persona 同步、审计请求）、**一键设置全部**（main+11 agents 模型与 high 强度落库）、**Provider 编辑**（新 Key 覆盖保存 + 扫描合并模型 + 清除）、**同步现实时间**、**手机门控链**（未拿隐藏 → take 送达可见 → look 可见 → put 后再次隐藏/拒绝）、**世界叙事面板**（模板→held 引用→put 后引用消失）、**QQ 安装包列表**与运行中待安装。其余写操作（记忆新增/遗忘、KB 编辑、L4 手动逐条写入/回滚、人格保存/回滚、角色晋升、心智保存、维护巡检、Outbox 手动投递、系统重置、QQ 下载/真实安装/待命/注入）由后端 pytest / Widget 测试 / 源码核对覆盖，未在浏览器中逐个点击；QQ/NeroNet 真实注入、下载与扫码按安全边界未对真实 QQ 执行。
2. **世界动作与手机门控（2026-12-28 收紧）**：世界页已删除「环顾四周 / 拿起手机 / 放回书桌」等一切强制主 AI 执行动作的按钮；模拟手机改为**只读观察**（观察者不能点击应用、返回、回桌面、忽略弹窗，也不能调用手机动作）；手机状态只由主 AI 自己的维护层（「想/做」→ planner → 工具）或动作循环改变。未拿手机时，AI 输入（`system`/`messages`/`phone`/`environment`/`recent_changes`/世界观察）都不含手机消息内容与数量；`take phone` 是唯一送达入口，`phone_look`/`phone_reply` 在未持有或已放回时一律拒绝；持有期间看到的内容只在持有期间进入感知（如需长期记住，由主 AI 自己写 `memory_writes`，或重拿手机查看保留在收件箱里的记录）。人类观察视图（`/api/phone`、`/api/world`、`/api/events`、世界页收件箱）仍可查看收件箱用于监督，界面已明确标注「不属于主 AI 输入」；`/api/chat` 响应自带的 `phone` 字段也已改为 AI 门控视图。可选旧 DSH 适配器面板（非独立版运行路径）仍保留其调试用世界动作表单，未纳入本轮独立版 UI。
3. **世界叙事 + 工具引用（2026-12-28 晚落地）**：维护层新增第 11 个模型角色 **`world_narrator`**（AgentRuntime 注册 10 个 + planner = 11；模型列表/一键设置全部/批量预览均覆盖 11 个 agent）。主 AI 每步 `doing` 执行后，`world_narrator` 仅凭安全事实（位置/时间/天气/睡眠/身体/手机持有/附近物件 + doing + 工具名与成败 + 上轮叙事）输出 80–220 字「周围世界（模拟叙事）」；**手机消息正文/网页正文/搜索结果绝不进入叙述 agent**；模型未分配或失败时确定性模板回退。工具侧只改**最小事实**（位置/身体/持有/时钟/道具），并把真实外部信息（手机收件箱仅 held、浏览器/B站/QQ 工具结果）存为 `env_kv.world_refs` 引用；给主 AI 的环境总信息 = **模拟叙事（AI）+ 程序状态 + 引用信息（工具/程序，gate=phone）**。状态签名 `world_state_sig` 变化→旧叙事标记 stale 并回退模板；`/api/turn` 的 `environment` 与同轮观测（`build_maintenance_observation`）均携带叙事与引用；`/api/chat`/`/api/turn/prepare` 的 prompt 同步呈现。手机放回后所有 `gate=phone` 引用（含网页工具引用与消息引用）整段消失；`world_narrated` 事件入审计。
4. **QQ 安装包点击安装**：本机个人 QQ 正在运行（9–11 个进程），按安全设计任何缓存包安装都会返回 `pending_install` 且不执行安装器；E2E 在隔离 QQ Bridge（独立 `qq-home`，伪安装包）上验证列表、按钮禁用、点击后 `pending_install`、不写 `last_install` 状态，以及 Widget 测试的安装成功/待安装/错误分支。真实静默安装未执行。
3. **模型扫描**：E2E 用本地临时 OpenAI 兼容 mock（`127.0.0.1:18199/v1/models`）验证 `Authorization: Bearer <新 Key>` 的探测与合并；未向外部真实 Provider 扫描。真实 provider 的 `/models` 行为取决于其 OpenAI 兼容程度；探测失败时界面显示脱敏错误且保留原模型清单。
5. **L1/L2/L3 记忆为空**是正常状态：需要真实对话或日切后产生；页面对空态做了完整说明。
6. **QQ 扫码登录**：当前个人 QQ 已登录且无登录窗口，按设计不操作个人 QQ，页面显示“未检测到登录窗口/请自行扫码”提示；未做真实扫码绑定。
7. **Windows 桌面端**：已重新构建 release 并验证进程启动、窗口标题与响应；受桌面会话限制未自动化截取桌面窗口画面（同一 Dart/Web 代码由浏览器 E2E 验证）；未做桌面端独立自动化测试。
8. **响应式**：重点验证 1600×1000 与 1280×720/窄窗布局逻辑；未做手机触控真机验证。`AppShell` 页面切换已修复默认居中导致的短页面顶部空白（改为顶部对齐）。
9. **E2E 文本断言**：Flutter Web CanvasKit 的语义树按需构建；弹窗内主操作按钮（`GradientButton`）不暴露语义节点，E2E 通过弹窗内「取消」按钮的相对位置点击主按钮，并以 Hub API 状态、DOM 输入值、截图人工审阅与语义文本共同判定。
10. **生产 UI 数据较少**（仅主用户）：丰富场景截图来自隔离栈种子数据；生产环境接入 QQ 消息或手动新建联系人后即呈现完整星图。生产环境中的初始身份/初始快照未被 E2E 改写。
11. **性能**：当前星图按 20–50 节点设计；数百节点未做虚拟化/聚类折叠压测。
