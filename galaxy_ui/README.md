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
| **记忆与知识** | L1/L2/L3 分层与计数、日切信息；记忆检索（关键词高亮/类型筛选）、新增、遗忘；知识卡片列表/创建/编辑；L4 核心（core_self/people/loves/drives）只读+手动写入；变更审计与回滚 | `/api/memory/*`、`/api/knowledge/*`、`/api/maintenance/core*` |
| **人格与心智** | 9 组人格参数草稿/未保存提示/逐组保存/还原（含依恋风格、防御偏好、核心身份/价值/边界编辑）；提案批准/拒绝、长期角色晋升、版本历史回滚；心智能量环、5 项可调状态、视界模糊、情绪标签/表达、安全边界、小时审查 | `/api/persona*`、`/api/mind*`、`/api/maintenance/mind/set` |
| **世界与手机** | 房间/时间/天气/位置、身体状态与环境物品、可达物品；实时模拟手机（状态栏、屏幕行、应用网格、未读角标、弹窗、Dock 快捷操作）；手机收件箱与 Outbox 待发；每 5 秒同步 | `/api/environment`、`/api/world`、`/api/phone`、`/api/phone/apps`、`/api/phone/act`、`/api/weather/refresh` |
| **QQ 桥接** | 官方 QQ 已装/最新版本与更新提示、NeroNet 状态、安全声明（个人 QQ 9 进程只读检测、不注入/不关闭）、下载/安装（QQ 运行时禁用）、**安全待命启动**与**三步确认受控注入**（选/输 PID → 勾选专用 QQ → 逐字输入 `INJECT`）、扫码登录检测与候选窗口、OneBot 配置/状态、QQ 渠道 Outbox、模拟 QQ App | `/gateway/qq/status`、`/qq/qr`、`/ensure`、`/qq/download`、`/qq/install`、`/qq/start`、`/qq/stop`、`/onebot/*` |
| **模型与代理** | 主模型 Hero、角色路由矩阵（主模型 + 10 个 agent 的 provider::model / 推理强度，只提交改动）、Provider 目录（密钥仅显示配置状态，永不回显）、Bridge 只读说明、独立网关对话测试 | `/api/model-assignments`、`/api/model-providers`、`/api/maintenance/agents`、`/v1/models`、`/api/standalone/chat` |
| **系统与事件** | 四服务健康与运行计数、实时事件流（4s 自动刷新、topic 过滤、搜索、展开/复制 JSON）、Outbox 队列（手动成功/失败投递、状态筛选）、动作账本、维护看板/经验、维护巡检、危险区重置（双重确认 + 输入 `RESET`） | `/api/events`、`/api/outbox*`、`/api/actions`、`/api/maintenance/*`、`/api/state` |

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
| 静态分析 | `dart analyze lib test` | **0 error / 0 warning**（20 条 info：文档/风格提示） |
| Widget / 组件测试 | `flutter test`：设计组件、`UserProfile` 解析、星座布局确定性、详情面板（合成 + 真实 Hub 抓取 JSON fixture）、星图（选中/空白取消/双击放大/节点拖拽/缩放按钮/滚轮/拖到分组桶）、QQ 注入三步确认门禁与取消 | **8 passed** |
| 真实浏览器 E2E | Playwright + Edge（1600×1000），隔离栈（Hub `18193` + 网关 `18196`）加载新构建 Web，校验后端真实状态并留存截图：基线 7 用户、节点拖拽持久化、搜索、UI 新建用户（名称/分组/标签/备注落库）、卡片拖到「家人」桶、发送消息入 Outbox、双击放大+Esc 关闭、刷新后视图/节点/数据持久化、列表拖拽排序、总览卡片拖拽重排持久化、记忆/知识/人格/心智/世界/QQ 页面加载、全程 0 控制台错误 | **22/22 checks**，截图见 `artifacts/e2e_*.png` |
| 后端 pytest | 用户目录 6 项（空库主用户、QQ ingress 自动发现、admin 门禁/校验/标签、批量拖拽与排序、Outbox target 对齐 `qq_app.py`、详情/记忆/归档/重置保留）+ 网关 UI/反代 14 项 + 既有回归 | 见 `STANDALONE_ACCEPTANCE.md §8` |
| 构建产物 | Web release（33 MB）、Windows x64 release（`galaxy_ui.exe` + `flutter_windows.dll` + `data/`） | 构建成功；桌面端启动验证窗口标题 `Galaxy Person Hub`、进程响应正常 |

E2E 复现：

```powershell
# 隔离栈（不触碰生产 18093-18096），自动种子 7 位用户 / 5 条记忆 / 3 张知识卡 / Outbox
python galaxy_ui/tool/e2e_stack.py start --seed
python galaxy_ui/tool/e2e_playwright.py      # 22 checks
python galaxy_ui/tool/e2e_stack.py stop
```

## 6. 生产部署现状

- 生产栈：Hub `127.0.0.1:18093`、Phone Runtime `:18094`、QQ Bridge `:18095`、Gateway `:18096`（已更新为新 Hub exe + 新网关代码 + `ui_host.py`；`<home>/ui/` 为本次 Flutter Web 构建）。
- 生产数据保持真实且干净：用户目录仅 `self:owner`（尚无 QQ 入站消息），未写入任何测试数据；真实浏览器验证生产 `/ui/` 加载 0 错误、`/gateway/hub/api/users`、`/gateway/phone/apps`、`/gateway/qq/status` 均 200。
- 旧版网关/可执行文件备份于 `I:\AI-myfish-2\backup-ui-20261228\`。

## 7. 如实说明的边界（未自动化验证项）

1. **写操作覆盖**：E2E 真实验证了用户新建、标签、分组拖拽、列表排序、Outbox 消息、布局保存；其余写操作（记忆新增/遗忘、KB 编辑、L4 手动写入/回滚、人格保存/回滚、角色晋升、心智保存、模型分配保存、Provider 编辑、维护巡检、Outbox 手动投递、系统重置、QQ 下载/安装/待命/注入）均由后端 pytest 或源码参数核对 + Widget 测试（QQ 注入门禁）覆盖，**未在浏览器 E2E 中逐个点击**；其中 QQ/NeroNet 注入与下载按安全边界未对真实 QQ 执行。
2. **L1/L2/L3 记忆为空**是正常状态：需要真实对话或日切后产生；页面对空态做了完整说明。
3. **QQ 扫码登录**：当前个人 QQ 已登录且无登录窗口，按设计不操作个人 QQ，页面显示“未检测到登录窗口/请自行扫码”提示；未做真实扫码绑定。
4. **Windows 桌面端**：已验证构建、进程启动、窗口标题与响应；受桌面会话限制未自动化截取桌面窗口画面（同一 Dart 代码已由 Web 端 E2E 完整验证）；未做桌面端独立自动化测试。
5. **响应式**：重点验证 1600×1000 与 1280×720/窄窗布局逻辑；未做手机触控真机验证。
6. **E2E 文本断言**：Flutter Web CanvasKit 的语义树按需构建，E2E 以 API 状态 + DOM 输入值 + 截图人工审阅 + 关键语义文本共同判定；不以 innerText 作为唯一依据。
7. **生产 UI 数据较少**（仅主用户）：丰富场景截图来自隔离栈种子数据；生产环境接入 QQ 消息或手动新建联系人后即呈现完整星图。
8. **性能**：当前星图按 20–50 节点设计；数百节点未做虚拟化/聚类折叠压测。
