# NeroNet 消息收发实现研究

> 研究对象：<https://github.com/RinkaSK/NeroNet>
> 研究版本：2.3.3（仓库当前 HEAD `0856d8d`，Native 控制 ABI 9）
> 研究日期：2026-12-25
> 研究方法：克隆仓库，阅读 README、`docs/`、`integrations/`、`native/BUILD_SUMMARY.json`、`native/native-manifest.json`，并通读 `app/index.mjs`（esbuild 打包产物，保留 `upper/*`、`native-*` 等模块名与源码结构）。未对 `native/` 下的专有二进制做反编译或逆向；涉及 Native 内部行为的结论，均来自 JS 侧调用代码、错误文案与文档，已在文中标注推断。

---

## 1. 一句话结论

NeroNet **不是**一个独立实现 QQ 协议的机器人框架。它的收发能力建立在三件事上：

1. **把 Native 组件注入已登录的官方 QQ 进程**，让这个 QQ 进程成为“执行端”；
2. **Node 主程序通过本地命名管道 / Unix socket 与 Native 组件通信**，用私有二进制帧把“QQ 服务命令 + protobuf 请求体”交给 QQ 执行，并从 QQ 接收原始推送包；
3. **Node 主程序自身实现 QQ 的上层业务协议**（TRPC / OIDB / Highway / protobuf 定义）以及 **OneBot v11 适配层**，把 QQ 的收发翻译成标准 OneBot 动作与事件。

所以“收发消息依靠什么”的准确回答是：**依靠官方 QQ 客户端自身已登录的收发能力（经进程内 Native 组件桥接）+ Node 侧自带的 QQ 协议编码实现 + OneBot v11 服务器（HTTP / 正向 WS / 反向 WS / HTTP POST）**。

---

## 2. 总体架构

```
┌─────────────────────────────────────────────────────────────┐
│ 机器人框架 / OneBot v11 客户端                                │
│ AstrBot · qq-bridge · 任意 OneBot v11 客户端                  │
└───────────────▲──────────────────────────┬──────────────────┘
                │ 事件：HTTP POST / 正向WS / 反向WS              │ 动作：HTTP / WS
                │                          ▼                  │
┌───────────────┴─────────────────────────────────────────────┐
│ NeroNet Node 主程序（app/index.mjs，单文件打包）              │
│                                                             │
│  upper/onebot/*   OneBot v11 适配层                           │
│    servers.mjs    管理四种网络节点                             │
│    events.mjs     内部事件 → OneBot 事件                      │
│    actions.mjs    动作实现与参数校验                           │
│    action-acl.mjs 动作权限                                    │
│    http-post.mjs / reverse-ws.mjs / ws-keepalive.mjs         │
│                                                             │
│  upper/core/*     QQ 上层业务核心（UpperCore）                 │
│    receive.mjs    收包解码、去重、补全、分发                    │
│    send.mjs       消息构造、长文拆分、发送回执                  │
│    delivery-queue.mjs  有序投递队列                            │
│                                                             │
│  upper/qq/*       QQ 协议实现                                 │
│    outbound.mjs   MessageSvc.PbSendMsg 等发送命令             │
│    inbound.mjs    推送消息解码（MsgPush）                      │
│    elements.mjs   OneBot 段 ↔ QQ 元素                         │
│    oidb.mjs       OIDB 通用调用                                │
│    highway.mjs    文件/媒体 Highway 上传下载                   │
│    ...            群管理、历史、表情、空间等（约 50 个模块）      │
│                                                             │
│  upper/store/message-store.mjs   SQLite 消息库                │
│  upper/management/*              管理界面/HTTP 服务            │
│  upper/receive-watch.mjs         接收通道静默看门狗             │
└───────────────▲──────────────────────────┬──────────────────┘
                │ 私有帧：push（QQ→Node）     │ 私有帧：request/reply
                │                          ▼ （Node→QQ）
┌───────────────┴─────────────────────────────────────────────┐
│ QQ 进程内 Native 组件                                         │
│  neronet_live_binding.dll / .so   驻留 QQ，暴露 IPC 端点       │
│  neronet_receive_consumer.dll     接收推送消费组件（推断）      │
│  neronet_native_host.exe (Win)    注入启动器                   │
└───────────────▲─────────────────────────────────────────────┘
                │ 调用 QQ 内部收发接口 / 订阅推送回调
┌───────────────┴─────────────────────────────────────────────┐
│ 官方 QQ 客户端（已登录的机器人账号）                           │
└─────────────────────────────────────────────────────────────┘
```

---

## 3. 仓库结构与职责

| 路径 | 内容 | 说明 |
|---|---|---|
| `app/index.mjs` | Node 主程序（约 43088 行，2.3 MB） | 打包后的单文件，含网关、QQ 协议、OneBot 适配、管理界面、更新等全部逻辑 |
| `app/silk.wasm` | SILK 语音编解码 | 用于 QQ 语音收发 |
| `app/neronet_qq_list.exe` | QQ 进程枚举 | 选择并绑定机器人 QQ |
| `native/neronet_native_host.exe` | 注入启动器（Windows） | 接收 `PID DLL` 参数，把 DLL 载入 QQ |
| `native/neronet_live_binding.dll` | QQ 进程内主组件（Windows） | 暴露本地 IPC、转发命令与推送 |
| `native/neronet_receive_consumer.dll` | QQ 进程内接收消费组件 | 与推送订阅/消费有关 |
| `native/native-manifest.json`、`BUILD_SUMMARY.json` | 构建清单与元数据 | 版本、ABI、哈希、编译器、引擎说明 |
| `webui/` | 管理界面静态资源 | 浏览器访问，默认 5099 |
| `integrations/` | AstrBot / qq-bridge 接入脚本与适配器 | 只写配置与适配，不属于核心收发 |
| `scripts/` | 启动、停止、校验、诊断脚本 | PowerShell / cmd |
| `docs/` | DEPLOY、KNOWN_LIMITS、PHONE、PROOT | 部署、限制、手机部署 |
| `data/`（运行时生成） | 配置、访问令牌、消息库、日志、媒体缓存 | `messages.sqlite` 在 `data/upper/` |

---

## 4. QQ 侧：注入与进程内组件

### 4.1 Windows：运行时注入

`app/index.mjs` 的 `native-driver.mjs` 中，驱动调用形式为：

```text
neronet_native_host.exe <QQ_PID> <neronet_live_binding.dll 路径> --runtime-<action>
```

错误文案保留了典型注入步骤（`native-driver-texts.mjs`、错误目录）：

- `remote system module unavailable` / `system export unavailable`
- `CreateRemoteThread failed`
- `remote path allocation failed` / `remote path write failed`
- `thread did not finish; leave remote allocation/module intact`
- `test DLL did not load`

据此可确认：启动器在 QQ 进程内分配内存写入 DLL 路径，并用远程线程加载 `neronet_live_binding.dll`。加载后还要校验：

- 已加载的 DLL 必须与请求的是同一构建（`LOADED_DLL_DIFFERS_FROM_REQUESTED_BUILD`，不做跨构建的 RVA 调用）；
- 同目录或同名不匹配会被拒绝（`NATIVE_INSTALLATION_MISMATCH`）；
- 加载进 QQ 的组件会驻留到 QQ 退出（文档明确“NeroNet 停止后，已经加载进 QQ 的组件会留在 QQ 进程里，直到 QQ 退出”）。

平台限制：需要 64 位 Windows 10/11、x64 QQ；QQ 以管理员身份运行时 NeroNet 也要以管理员身份启动；识别不出账号时可传 `-BotPid` / `-AdminPid`。

### 4.2 Linux：启动时预加载

Linux 不走注入，而是由 NeroNet 自己启动 QQ：

- 组件为 `neronet_live_binding.so` + `neronet_native_locator`；
- 启动环境设置 `LD_PRELOAD=<component>`、`NERONET_NATIVE_LAUNCH_FD=3`、`NERONET_NATIVE_ENDPOINT_DIR` 等变量；
- 组件通过 fd 3 回传一个 `OP.hello` 帧（`value0 == QQ PID`、`msg == "neronet-linux-native"`），Node 据此确认启动成功并得到 endpoint；
- 组件会在 QQ 已有进程里加载，所以接入已在运行的 QQ 需要重启该 QQ；没有桌面时 NeroNet 自动重启，桌面会话默认提示用户退出。

### 4.3 进程内组件的角色

**`neronet_live_binding.dll/.so`**（主组件）：

- 在 QQ 进程内暴露本地 IPC 端点；
- 接收 Node 发来的“QQ 服务命令 + 请求体”，调用 QQ 内部对应实现，返回结果；
- 接收 QQ 的推送回调并转成 `push` 帧发给 Node；
- 上报账号、在线状态、推送丢失等。
- 构建摘要显示引擎为 `native-host-cpp`，内置 **Capstone 5.0.7** 反汇编器，`linkage: static-x86-only`（Linux 另有实现，故此处指 Windows 构建），`externalInterpreter: false`，`childLocator: false`。也就是说组件在运行时按“识别规则”（`ruleId b885fede…`）扫描 QQ 镜像定位内部结构，而不是写死偏移；所以 README 强调“不挑 QQ 版本，遇到新版本首次启动自动识别”，识别结果缓存到 `%LOCALAPPDATA%\NeroNet\binding-cache`（Linux 另有缓存路径与 `--runtime` 准备流程）。

**`neronet_receive_consumer.dll`**（接收消费组件，推断）：

- 在必需文件清单 `REQUIRED_NATIVE_FILES` 中，与主 DLL 一起加载；
- 错误目录中有 `NERONET_NATIVE_PUSH_SUBSCRIPTION_OWN_CONSUMER_DLL_CONTRACT_REJECTED`（“接收消费组件加载或接口检查失败”）和 `NERONET_NATIVE_PUSH_SUBSCRIPTION_PUSH_COMMAND_ALLOCATION_FAILED` 等条目；
- 结合 README“只管收发”和网关侧只从 `push` 帧收到 `trpc.msg.olpush.OlPushService.MsgPush`，可推断它负责订阅/接管 QQ 的推送通道，把收到的包交给主组件转发。具体导出接口未在 JS 中暴露，此处为推断。

### 4.4 本地 IPC 端点与私有帧协议

`native-endpoint.mjs`：

- Windows：`\\.\pipe\neronet-own-live-<QQ_PID>`
- Linux：Node 侧要求传入绝对路径的 Unix socket（规范化、≤107 字节）

`wire.mjs` 的帧格式：

- 头部 40 字节；
- `frameMagic = 827344977`，`frameVersion = 1`；
- 头部包含 op、requestId、status（Int32）、flags、value0（BigUInt64）、长度字段等；
- 限制：`commandLimit = 4096`（命令名）、`messageLimit = 65536`、`bodyLimit = 16777216`（16 MiB）、`requestCapacity = 16`（在途请求上限）、`requestBodyLimit = 1048576`（单请求体 1 MiB，2.3.3 新增）；
- 操作码：`hello`(1)、`request`(2)、`ack`(3)、`reply`(4)、`error`(5)、`push`(6)、`policyExtension`(19)、`refusal`、`binding`、`pushLoss`、`account`、`network`、`stop`。

`NativeClient` 的收发语义：

- **request**：`{op: request, requestId, flags: 1, cmd, body}`；先等 `ack`，再等 `reply`，两者齐了才完成；`error` 直接变成异常 `NERONET_NATIVE_REJECTED: <reason>`；
- **push**：`{op: push, value0: seqId, status: error, cmd, body}` → JS 侧发出 `packet` 事件；
- **pushLoss**：`value0 = 队列已满数`、`status = 无法读取数`，网关写日志并告警；
- **account**：`status == accountServed` 时 `value0` 为 QQ 号；
- **network**：MSF 在线状态；
- 请求队列：最多排队 16 个在途请求；被阻塞后有超时；超时**不自动重试**（`NERONET_REPLY_TIMEOUT_NOT_RETRIED`），进入 abandoned 集合等待迟到的 ack/reply 以防 requestId 复用；
- 业务暂停（`businessPaused`）时拒绝发送，恢复后继续（`runtime-control.json` 持久化暂停状态）。

---

## 5. 收发消息的完整链路

### 5.1 收消息（QQ → 框架）

```
QQ 进程收到消息 / 通知 / 请求
  → QQ 内部推送回调（Native 订阅/消费）
  → neronet_receive_consumer.dll → IPC push 帧
        cmd = "trpc.msg.olpush.OlPushService.MsgPush"
        body = 原始 QQ protobuf 包体
  → NativeClient 发出 packet 事件
  → UpperCore.handlePacket()
  → Receiver（upper/core/receive.mjs）
       · 只处理 cmd === MSG_PUSH_COMMAND 且无 error 的包
       · decodeMessagePush() 解码（内置 MsgPush 的 protobuf 结构）
       · 按 kind:peer:tempGroupId:sequence:self 去重（DELIVERED_KEYS = 5000）
       · 记录临时会话（7 天有效）
       · 群消息先等成员列表（最多 1.5 秒）以补 sender.role / title
       · 名片变更在成员下次发言时发现并补发 group_card
       · 请求类推送 → #handleRequest；通知类 → #handleNotice
  → 内部事件（message / notice / request …）
  → 写入 SQLite 消息库（message-index / store）
  → UpperCore.emit("message" / "notice" / ...)
  → OneBotServers.onMessage / onNotice
  → 转成 OneBot 事件
  → 广播到所有接收事件的节点：正向 WS、反向 WS、HTTP POST
```

要点：

- 只处理 `trpc.msg.olpush.OlPushService.MsgPush`；其他命令不是消息推送（历史、回执等走 request/reply）。
- 事件类型还包括加好友/加群请求、群通知、`bot_status`（连接断开/恢复）、`group_card` 等，按 `upper/qq/notices.mjs`、`requests.mjs` 等映射。
- 离线消息默认不补推；开启 `messages.backfill` 后，恢复在线时针对最近 50 个群 + 20 个私聊，每个会话最多 100 条、最长 1440 分钟补推，事件带 `neronet_backfill: true`，其中的状态命令/管理命令不执行。
- 多个客户端同时连接时每条消息都会收到，**由客户端自己避免重复回复**。
- 接收通道静默看门狗 `receive-watch.mjs`：连续两次探测（每 60 秒、静默 10 分钟后查）无响应就记录 `receiveChannelSilent` 并以 `NERONET_RECEIVE_CHANNEL_SILENT` 主动停止，等待自动重连恢复。
- 自发的消息（self）也走这套推送，用于拿到发出后的序号/回执并写库；是否上报给框架由 `reportSelfMessage` 配置决定。

### 5.2 发消息（框架 → QQ）

```
框架调用 OneBot 动作：send_msg / send_private_msg / send_group_msg ...
  → HTTP 或 WS 节点接收请求，校验 access token
  → 动作分发（policyDispatch → actions 表 → 动作权限 action-acl）
  → 动作实现（upper/onebot/actions.mjs）
  → UpperCore.sendMessage(target, segments, options)
  → Sending（upper/core/send.mjs）
  → MessageSender（upper/qq/outbound.mjs）
       · segmentsToElements()：OneBot 消息段 → QQ 消息元素
       · 群聊：SendMessageRequest { routingHead.grp.groupCode, contentHead.type=1, messageBody.richText.elems, random }
       · 私聊：routingHead.c2c / grpTmp（临时会话），contentHead { type:1, subType:0, c2cCmd:11 }，clientSequence、random、ctrl.msgFlag=now
       · 文本过长时按行/句/空格拆成多条（单条约 15000 字节，最多 10 条）
       · 视频、音乐卡片等与其他内容混排时按顺序拆分
  → transport.send("MessageSvc.PbSendMsg", protobuf bytes)
  → IPC request 帧 → Native 在 QQ 内调用 QQ 自己的发送实现
  → IPC reply 帧（status + 响应体）→ NativeClient 解析
  → 解码 SendMessageResponse，result==0 才算成功
       · 群聊必须返回 groupSequence > 0，否则报 NERONET_SEND_UNCONFIRMED
       · 返回 { sequence, clientSequence, random, time, serverTime }
  → 消息写入消息库；后续 QQ 推送回同一消息时用来对齐 message_id
  → 返回 OneBot { status:"ok", retcode:0, data:{ message_id } }
```

要点：

- **发消息走 `MessageSvc.PbSendMsg`**，这是 QQ 自身的发消息服务名；撤回、历史、群管理、状态等分别对应 `trpc.msg.msg_svc.*`、`trpc.msg.register_proxy.*`、`trpc.qq_new_tech.status_svc.*`、`OidbSvcTrpcTcp.0x…` 等命令名，均由 `transport.send(cmd, body)` 发到 QQ 执行。
- **`invokeOidb()`**（`upper/qq/oidb.mjs`）：统一的 OIDB 调用包装——编码 `OidbEnvelope`（command、subCommand、errorCode、body、errorMsg、reserved），命令名为 `OidbSvcTrpcTcp.0x<command>_<subCommand>`；返回的 envelope 再解码出业务响应。
- **临时会话**：`send_private_msg` 带 `group_id` 走 `routingHead.grpTmp`；只能回复最近 7 天内发来过临时消息的成员，且不能发文件、合并转发、音乐卡片。
- **发送依赖在线**：离线/断网默认立即返回 `NERONET_ACCOUNT_OR_NETWORK_UNAVAILABLE`；可开启“断线时的发送”先等恢复（5–300 秒，最多 32 个请求但不重发）。
- **中断不重发**：NeroNet 与 QQ 通道中断时正在发送的消息不会自动重发。

### 5.3 媒体文件与语音

- **不经过** IPC 传大文件。Node 通过 OIDB 接口申请上传/下载地址与票据，再用 **Highway** 通道（`highway-connect.mjs`、`highway-http-decoder.mjs`、`highway-response.mjs`、`highway-endpoint-review.mjs`、`media-network.mjs`）直接 HTTP 与 QQ 文件服务器交互；
- 图片、视频、语音、文件的 URL/rkey 通过 QQ 媒体接口获取并缓存（`media/image-cache.mjs`、`media/source.mjs`、`media/music.mjs` 等）；
- 语音：`app/silk.wasm` 做 SILK 编解码；`get_record` 转非 wav 格式需要 ffmpeg（`media/record-convert.mjs`）；
- 下载限制：`download_file` 最大 100 MiB、一天后清理；按 URL 下载禁止访问本机和内网地址（已连接 OneBot 客户端所在主机的内网地址除外）；可用 `NERONET_ALLOW_PRIVATE_DOWNLOADS=1` 放开；
- 单请求体最大 1 MiB 是发消息（IPC request）的限制；HTTP/WS 请求体可到 64 MiB，更大的媒体要求用 URL、路径或 `upload_file_stream`。

---

## 6. OneBot v11 适配层

### 6.1 支持的节点类型

`upper/onebot/config.mjs`、`servers.mjs`：

| 类型 | 默认 | 行为 | 鉴权 |
|---|---|---|---|
| HTTP 服务 `httpServers` | `127.0.0.1:3000` | 客户端 `GET/POST /<action>`（JSON 或 `application/x-www-form-urlencoded`）调动作；同一端口可开 WS（`/` Universal、`/api`、`/event`） | `Authorization: Bearer/Token <token>` 或 `?access_token=` |
| 正向 WebSocket `wsServers` | `127.0.0.1:3001` | 客户端连入；角色 `Universal` / `API` / `Event`；`Event` 角色只推事件、不执行动作 | 同上 |
| 反向 WebSocket `wsClients` | 按配置 | NeroNet 主动连机器人框架的 `ws://`/`wss://` 地址；每 5 秒（可配 `reconnectIntervalMs`，1 秒–5 分钟）重连；建立连接后发送 `meta_event`（lifecycle）；请求头 `X-Self-ID`、`X-Client-Role`、`Authorization: Bearer` | 配置 `accessToken`；非回环监听强制要 token |
| HTTP POST `httpClients` | 按配置 | 事件 JSON POST 到 `url`；请求头 `Content-Type: application/json`、`User-Agent: OneBot`、`X-Self-ID`；有令牌时附带 `X-Signature: sha1=<HMAC-SHA1(token, body) hex>`；失败记录状态并重试后续事件 | 配置 `accessToken` |

公共特性：

- 同一节点可设 `actionPolicy` 严格模式：只允许列出的动作并限制 `userIds` / `groupIds`；
- 监听非回环地址且无 token 会拒绝启动（`NERONET_ONEBOT_TOKEN_REQUIRED`）；
- 端口被占用时定时重试（30 秒、60 秒、300 秒），其余节点照常工作；
- WS 有心跳/保活（`ws-keepalive.mjs`，检测无响应）；
- HTTP POST 有失败日志节流、重定向拒绝、恢复记录（`oneBotHttpPostRecovered`）。

### 6.2 事件

`upper/onebot/events.mjs` + `upper/qq/inbound.mjs`、`notices.mjs`、`requests.mjs` 等把内部事件转换成 OneBot v11：

- `message`（群聊/私聊，含临时会话；`sub_type=group`、`sender.group_id`）；
- `notice`（群名片、群成员增减、禁言、撤回、戳一戳等；`group_card` 由发言时发现）；
- `request`（加好友、加群，带 `flag`）；
- `meta_event`（`lifecycle` 连接/启用、`heartbeat` 每 30 秒）；
- `bot_status`（仅在连接断开/恢复时推，不推首次连接；`get_status` 可查）；
- 状态命令 `#状态` 默认开启（任何群/私聊任何人都能触发，可关闭；走 `status-command.mjs`）；
- 管理命令走 `owner-commands.mjs`，依赖配置的 `owners`。

消息统一以 `messageFormat: "array"` 为主（默认），也支持字符串格式（`message-format.mjs`、`sensitive-projection.mjs` 负责日志脱敏）。

### 6.3 动作

`upper/onebot/actions.mjs`、`action-docs.mjs`、`action-targets.mjs`、`action-acl.mjs`、`custom-actions.mjs`：

- 标准动作：`send_private_msg`、`send_group_msg`、`send_msg`、`delete_msg`、`get_msg`、`get_group_msg_history`、`get_friend_msg_history`、`get_friend_list`、`get_group_list`、`get_group_info`、`get_group_member_info`、`get_group_member_list`、`get_login_info`、`get_status`、`get_version_info`、`can_send_image`、`set_msg_emoji_like`、`get_msg_emoji_likes`、`send_poke`、`group_poke`、`friend_poke`、`send_forward_msg`、`upload_group_file`、`download_file`、`get_image`、`get_record`、`fetch_ptt_text`、`send_qzone_msg` 等（具体以 `get_supported_actions` 为准）；
- 返回结构遵循 OneBot：`{status:"ok"|"failed"|"async", retcode, data, wording, message}`；实现层内部错误码 `NERONET_*` 映射为 retcode（如 `1404` 表示动作未开放/未实现，`1400` 表示请求或消息段不支持）；
- **权限**：`upper/management/onebot-config.mjs` 为每个节点保存动作允许列表；默认开放收发，7 组敏感动作（群管理、解散、Web 凭据等）必须手动开启；`action-acl.mjs` 还支持按 `userIds` / `groupIds` 限制目标；
- **自定义动作**：`custom-actions.mjs` 允许脚本为动作名绑定多个 QQ 命令（命令名 + 编码参数），写进 TS 动作配置的 `extraActions`；未被 `action-docs.mjs` 校验的命令会在日志里提示 `unverified`；
- 不支持的消息段（markdown、poke、contact、share、location、收到的 flash_file 等）返回 `NERONET_SEGMENT_UNSUPPORTED`；戳一戳请用 `send_poke` 系列。

---

## 7. 消息库、配置与运行数据

来自 `docs/DEPLOY.md` 与 `upper/store/message-store.mjs`：

| 路径 | 内容 |
|---|---|
| `data/config/local-token` | 默认 OneBot 访问令牌（首次生成） |
| `data/config/onebot_<机器人QQ>.json` | OneBot 节点配置（含令牌） |
| `data/config/webui.json` | 管理界面配置与凭据（删除后重启会重新生成初始密码） |
| `data/config/neronet-actions.json` | 动作权限配置 |
| `data/upper/messages.sqlite` | 消息库；损坏时自动重建并保留可读消息，原文件改名 `.damaged-<时间>` |
| `data/upper/tmp/`、媒体缓存 | 临时文件、图片缓存 |
| `data/webui-initial-password.txt` | 初始密码，首次登录后修改即删除 |
| `gateway-metadata.jsonl`、`supervisor-metadata.jsonl` | 运行元数据（各约 24 MiB 上限） |
| `native-startup-unresolved.json` | 启动结果无法确认时对该 QQ 的保护记录 |
| `%LOCALAPPDATA%\NeroNet\binding-cache` | QQ 版本识别结果缓存 |

消息库的用途：

- 按 `message_id` 反查消息所属群/私聊（用于权限检查、撤回、引用、表情回应）；
- 语音转文字、单条转发、按 message_id 标记已读只对库中有的消息有效；
- 引用已有消息时，节点只能引用 NeroNet 收过或发过的消息；
- 离线补推依赖库中保存的消息。

配置生效时机：部署配置与动作配置只在启动时读取（修改需重启）；OneBot 配置可在管理界面或运行中重载（`onebotApply` / `oneBotConfigReloaded`）。

---

## 8. 账号绑定、接入与恢复机制

### 8.1 账号识别与绑定

- 启动时识别 QQ 进程登录的账号；已绑定则只接入该账号，登录的不是绑定账号时不加载组件；
- 尚未绑定且只有一个 QQ 时先接入，登录后再核对，不符则放开（组件留在该 QQ 进程直到退出）；
- 多个 QQ 且未识别时在管理界面「QQ 账号与连接」选择“设为机器人”，设置后不能更改；
- 可通过 `-BotPid`、`-AdminPid` 指定进程；
- 绑定信息写入数据目录（`account-binding.mjs`，`writeAccountBinding({uin, enrolledPid})`）。

### 8.2 启动、重试与恢复

- 接入失败不退出：启动窗口与 `http://127.0.0.1:5100/status` 显示原因、错误编号与处理建议；
- 可自动重试的失败：15 秒、60 秒，之后每次加倍，最长 5 分钟；再运行 `start.bat` 立即重试；
- 识别失败（同文件同规则）结果会被记住，临时性原因不记；
- 接入结果不能确认时该 QQ 进程进入保护（`recoveryBlocked`），直到 QQ 正常退出；
- 通道中断后自动重新接入，等待 2 秒、5 秒、15 秒、60 秒，之后每 5 分钟；恢复期间管理界面与 OneBot 服务不可用；
- QQ 退出后重新登录会自动接回（Windows 不重启 QQ）；Linux 会自己重新启动 QQ；
- 管理界面与动作调试的“可用/停止”对应 `businessPaused`（`setPaused`），可暂停对 QQ 的业务而不卸载组件。

---

## 9. 管理界面与外围服务

- **管理 WebUI**：默认 `http://127.0.0.1:5099`，仅本机访问；登录认证（初始密码文件、会话、可选 TOTP `upper/management/totp.mjs`）；页面包括运行总览、OneBot 配置、动作权限、日志、动作调试、数据与格式（ffmpeg 安装）、更新、健康报告与诊断包；
- **状态端点**：`http://127.0.0.1:5100/status`（`gateway.mjs` 中的 health server），显示运行时状态、适配器连接状态；
- **管理服务实现**：`upper/management/*`（`server.mjs`、`http.mjs`、`routes-*.mjs`、`credentials.mjs`、`session-store.mjs`、`backup.mjs`、`storage.mjs` 等）；
- **通知**：Webhook / SMTP 通知（`notifications/*`），可以按 OneBot 配置绑定通知通道；
- **更新**：`upgrade.bat` / 管理界面；校验发布签名（minisig）与 `SHA256SUMS.txt`、`native-manifest.json` 一致性；只接受更新版本；旧文件放 `data/upgrade/previous-<版本>/`，失败自动回退；
- **诊断包**：本机生成，去掉令牌、密码、消息内容，替换 QQ 号。

---

## 10. 安全模型

| 项 | 做法 |
|---|---|
| 监听地址 | OneBot 与管理界面默认只监听 `127.0.0.1` |
| 令牌 | 每个 OneBot 节点可设 `accessToken`；在非回环地址监听时强制要求；支持 Bearer/Token 头与 `access_token` 查询参数、反向 WS 的 Authorization 头、HTTP POST 的 HMAC-SHA1 签名 |
| 动作权限 | 敏感动作（作用于他人、不可撤销、交出网页登录凭据等 7 组）默认关闭，需手动开启；可按节点、按 `userIds` / `groupIds` 限制目标；只给消息编号的动作按该消息所在会话检查，库中没有的消息拒绝 |
| 管理界面 | 仅本机、必须登录、不能关闭认证；初始密码文件首次登录后删除 |
| 数据目录 | 首次启动时设置仅当前用户可访问；不保存 QQ 密码、无遥测 |
| 下载 SSRF 防护 | 按 URL 下载不访问本机/内网，已连接客户端主机内网地址除外；可用环境变量放开 |
| 脱敏 | 日志字段按关键字（cookie、skey、pskey、token、authorization 等）与 URL 参数脱敏（`secret-text.mjs`、`sensitive-projection.mjs`） |
| 组件校验 | 启动核对 `SHA256SUMS.txt` 与 `native-manifest.json`；不接受其他目录/构建的组件混用 |

---

## 11. 版本适配与已知限制

### 11.1 QQ 版本适配

- 不限定 QQ 版本，遇到未见过的版本先识别再接入（通常几秒，最长几分钟），规则在 QQ 9.9.25 及以后核对过；
- 识别基于规则（Capstone 反汇编 + `ruleId`）而非固定偏移；识别结果缓存，换电脑/换 Windows 用户重新识别；
- QQ 后续改动内部结构可能无法识别，此时显示原因、错误编号、不接入；不会带病运行；
- 升级/更换客户端后，QQ 进程里残留旧版本组件会提示，需要正常退出并重新登录 QQ。

### 11.2 主要功能限制（摘要）

- 不支持的消息段：`markdown`、`poke`、`contact`、`share`、`location`、收到的 `flash_file`；
- 单条文本超过约 15000 字节（约 5000 汉字）拆条发送，最多 10 条；
- 合并转发不拆分，最多嵌套 3 层，文件只能放在群聊转发里；
- 表情回应仅群消息可用；`send_custom_face` 只能用收藏表情；`music` 需配置签名服务 `musicSignUrl`；
- `get_group_msg_history` / `get_friend_msg_history` 一次最多 200 条；读取起点之后的消息只能从服务器读；
- 群名片变更仅在成员下次发言时发现；
- 离线期间消息默认不补推；
- `get_friend_list` 不含“我的设备”；
- 不支持全局 `onebot.json`；
- 临时会话只能回复 7 天内来过的成员，不能发文件/合并转发/音乐卡片；
- 未实现动作返回 `retcode 1404`（`NERONET_ACTION_NOT_SUPPORTED`）。

### 11.3 测试范围（README 自述）

- 2.3.3 在 Windows（QQ 9.9.37、9.9.38）、Linux x64 Docker（Ubuntu 24.04，Linux QQ 3.2.36-55173）、ARM64 PRoot（同版本）完成全部动作与媒体收发测试；
- 未做长时间连续运行测试；PRoot 未在真机测试；
- `native/BUILD_SUMMARY.json` 中 `runtimeOnlineVerified: false`（构建记录字段）。

---

## 12. 许可与合规风险

- 2.2.2 起采用 **NeroNet License**：源码可见，但**不是开源许可**，只允许非商业用途（个人、学习、研究、学校、公益等）；商业用途需书面授权；
- 允许修改和为自用构建安装包/容器，满足条件可发布非官方非商业版本（不收费、标注非官方、附仓库链接、Native 组件原样来自官方包等）；
- `native/` 是**专有组件**：不得单独分发、修改、用于其他项目，不得反编译或逆向；
- 第三方组件按各自许可（如 qq-bridge 适配器受 PolyForm Noncommercial 1.0.0 约束）；
- 非官方方式接入 QQ 可能违反 QQ 服务条款并导致账号受限，风险自担；NeroNet 与腾讯无关。

---

## 13. 代码索引（`app/index.mjs` 行号）

| 模块 | 起始行 | 作用 |
|---|---|---|
| `wire.mjs` | 19203 | 帧格式、magic/version、OP 定义、Reader |
| `native-endpoint.mjs` | 19287 | 命名管道 / Unix socket 端点 |
| `native-client.mjs` | 19307 | 连接、握手、请求/应答、push、超时、队列 |
| `native-manifest.mjs` | 1092 | 必需 Native 文件清单与校验 |
| `native-driver.mjs` | 21684 | `neronet_native_host.exe PID DLL --runtime-*` 驱动 |
| `upper/qq/oidb.mjs` | 22619 | OIDB 统一调用（`OidbSvcTrpcTcp.0x…`） |
| `upper/onebot/events.mjs` | 22800 | OneBot 事件定义/转换 |
| `upper/qq/inbound.mjs` | 11791 | `MSG_PUSH_COMMAND` 与推送解码 |
| `upper/qq/outbound.mjs` | 24868 | `MessageSvc.PbSendMsg` 消息发送 |
| `upper/qq/media.mjs`、`highway.mjs` | 约 26700–33000 | 媒体 URL、Highway 上传下载 |
| `upper/core/receive.mjs` | 31776 | 收包处理、去重、成员等待、分发 |
| `upper/core/send.mjs` | 33088 | 发送流程、拆分、引用、回执对齐 |
| `upper/core.mjs` | 33765 | `UpperCore`：把协议、存储、事件串起来 |
| `upper/onebot/http-post.mjs` | 39014 | HTTP POST 事件上报、HMAC 签名 |
| `upper/onebot/reverse-ws.mjs` | 39475 | 反向 WS 客户端、重连、保活 |
| `upper/onebot/servers.mjs` | 39800 | 四类节点管理与启停、重试、广播 |
| `upper/store/message-store.mjs` | 40513 | SQLite 消息库 |
| `upper/receive-watch.mjs` | 41020 | 接收通道静默检测 |
| `upper/gateway.mjs` | 41204 | 网关装配：连接 Native、创建 core/OneBot/管理服务 |
| `upper/management/*` | 2367–19100 | 管理界面、鉴权、配置、日志、更新 |
| `supervisor.mjs` | 21983 | 进程监管与接入事务 |

> 行号对应仓库 2.3.3 的 `app/index.mjs`；JavaScript 打包文件的源码链接可用 `https://github.com/RinkaSK/NeroNet/blob/main/app/index.mjs#L<行号>` 查看。

---

## 14. 术语表

| 术语 | 含义 |
|---|---|
| OneBot v11 | 机器人应用与 QQ 实现端之间的标准接口（事件 + 动作），支持 HTTP、WS、反向 WS、HTTP POST |
| Native 组件 | NeroNet 注入 QQ 进程的专有二进制（`neronet_live_binding`、`neronet_receive_consumer`、`neronet_native_host`） |
| 进程内绑定（live binding） | 在 QQ 进程里运行时识别并绑定 QQ 内部收发函数，而非静态写死偏移 |
| TRPC / OIDB | QQ 客户端使用的内部 RPC 服务名与协议封装；NeroNet 在 Node 侧用 protobuf 直接编码这些请求 |
| Highway | QQ 的大文件/媒体传输通道，NeroNet 用 HTTP 直连 |
| `MsgPush` | `trpc.msg.olpush.OlPushService.MsgPush`，QQ 推送新消息/通知/请求的命令名 |
| `PbSendMsg` | `MessageSvc.PbSendMsg`，QQ 发送消息的命令名 |
| binding-cache | QQ 版本识别结果缓存目录 |
| account binding | 机器人 QQ 号与进程的绑定信息 |

---

## 15. 参考链接

- 仓库：<https://github.com/RinkaSK/NeroNet>
- README：<https://github.com/RinkaSK/NeroNet/blob/main/README.md>
- 部署说明：<https://github.com/RinkaSK/NeroNet/blob/main/docs/DEPLOY.md>
- 已知限制：<https://github.com/RinkaSK/NeroNet/blob/main/docs/KNOWN_LIMITS.md>
- 许可（中文）：<https://github.com/RinkaSK/NeroNet/blob/main/LICENSE.zh-CN.md>
- 主程序：<https://github.com/RinkaSK/NeroNet/blob/main/app/index.mjs>
- Native 构建摘要：<https://github.com/RinkaSK/NeroNet/blob/main/native/BUILD_SUMMARY.json>
- Native 清单：<https://github.com/RinkaSK/NeroNet/blob/main/native/native-manifest.json>
- AstrBot 接入：<https://github.com/RinkaSK/NeroNet/blob/main/integrations/astrbot/README.md>
- qq-bridge 接入：<https://github.com/RinkaSK/NeroNet/blob/main/integrations/qq-bridge/README.md>

---

## 16. 研究结论与评价

1. **架构清晰且“薄桥 + 厚协议”**：Native 只做进程内驻留、命令转发与推送消费；QQ 协议语义（protobuf 结构、命令名、消息元素、媒体、权限）全部在可读的 Node JS 里，便于审计与排错，但也是维护成本所在（QQ 协议变动需改 JS）。
2. **运行时绑定换兼容性**：用 Capstone 扫描 + 规则识别替代固定偏移，是它能“不挑 QQ 版本”的关键；代价是首次识别耗时、版本结构大改时可能失效。
3. **OneBot 适配完整**：HTTP / 正向 WS / 反向 WS / HTTP POST 四类节点、细粒度动作权限、严格节点策略、自定义动作、状态与心跳、离线补推等，基本覆盖 AstrBot、qq-bridge 等框架的接入需求。
4. **安全默认值合理**：默认只监听本机、非回环强制令牌、敏感动作默认关闭、管理界面必须认证、下载有 SSRF 限制。
5. **风险与约束**：依赖注入官方 QQ、可能违反服务条款；许可证非开源且 Native 专有；未见长时间稳定性测试。作为个人/研究用途的 OneBot 实现端可用，商业或生产部署需谨慎评估授权与账号风险。
