# Galaxy Phone Runtime Sidecar

监听 `127.0.0.1:18094` 的手机兼容层 Sidecar（stdlib `ThreadingHTTPServer`），供 DSH 插件统一代理到 `/api/galaxy/_phone/<rest>`。

## 启动

```bash
python -m galaxy_plugin.phone_runtime --port 18094 --hub-url http://127.0.0.1:18093 --data-dir <dir> --ffmpeg ffmpeg --whisper-model base
# 或直接脚本方式（自动补包路径）：
python galaxy_plugin/phone_runtime/__main__.py --port 18094 --data-dir <dir>
```

## 硬约束

- **AI 手机门控**：`/act`（`actor` 默认 `ai`）与 `/ai/screen` 每次先查 Hub `/api/phone`（回退 `/api/world`），`held != True` 时拒绝执行并返回 `code:'phone_not_held'`，不泄露未读数、搜索结果、字幕或聊天内容。`actor='human'`（模拟器面板）可直接操作并带 `human_observer:true`。
- **屏幕硬限制**：`MAX_SCREEN_LINES=12`、`MAX_LINE_CHARS=80`、`MAX_PAGE_TEXT_CHARS=1100`、`MAX_RESULTS_PER_PUSH=10`。搜索结果每次 10 条标题；网页正文按 ≤10 行/屏切片；B站字幕只返回已看区间；QQ 聊天气泡只给最近 8 条。
- **防秒看双层预算**：单次 `watch_step` ≤20s；真实墙钟预算桶初始 20s、上限 30s，按 `speed` 倍率每秒真实时间回填。预算耗尽返回 `code:'pacing_budget'` 与 `required_wait_sec`。
- **下载抗代理卡死**：NeroNet zip 与 `yt-dlp.exe` 二进制下载统一走 `stream_download`（64KB `read1` 分块、每次 socket 读超时 20s、单文件总时限 120s、失败后最多重试 2 次）；校验 Content-Length 与最小体积，部分下载 `.part` 绝不转正，失败写入 `update_state.state='error'` 并带「网络代理下载超时/中断」说明，绝不永久卡在 `downloading`。
- **安全边界**：所有发给 QQ 的消息先进 Hub Outbox（`target.channel='qq'`），由 Outbox 投递线程在 OneBot 在线时限速发送（≥2s 间隔、≤12条/分钟）并回写 deliver 回执；OneBot 不在线时保持 pending 不动。NeroNet `start_bridge` 未传 `confirm_inject=True` 绝不带 `-BotPid`，待机自动以 `-AdminPid` 排除现有 QQ。Windows 官方 QQ 需图形窗口扫码，原生 `login-qr` 仅 Linux X11。SESSDATA / OneBot token 仅存内存或 `0600` 私有文件，不出现在 API 响应或日志中。

## 主要路由

- 兼容层与审计：`GET /health`、`GET /apps`、`POST /apps/register`、`POST /act`、`GET /ai/screen`、`GET /trace`
- QQ / NeroNet：`GET /qq/status`、`GET /qq/qr?hwnd=`、`POST /qq/open-qq`、`POST /qq/neronet/install|update|start|stop|configure`、`POST /qq/onebot`
- B站：`GET /bili/status`、`POST /bili/update`、`GET /bili/qr`、`GET /bili/qr/status`、`POST /bili/logout`
- 媒体：`GET /media/<安全文件名.jpg|png>`（仅 `<data_dir>/media`）

## 内置 action

`home`, `open_app`, `back`, `popup_dismiss`,
`qq.list_chats`, `qq.open_chat`, `qq.close_chat`, `qq.send_message`,
`bili.feed_next`, `bili.next_feed`, `bili.feed_refresh`, `bili.search_video`, `bili.open_video`, `bili.watch_step`(`bili.advance`), `bili.set_speed`, `bili.pause`, `bili.resume`, `bili.status`, `bili.update_tools`,
`browser.search`, `browser.scroll_results`, `browser.scroll_up_results`, `browser.open_result`, `browser.scroll_page`, `browser.back_to_results`。
