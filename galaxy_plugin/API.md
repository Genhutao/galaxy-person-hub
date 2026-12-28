# Galaxy Person Hub — C++ API Contract (v1.0)

> Final implementation: **C++20** (`galaxy_plugin`), standalone local service, default
> `http://127.0.0.1:18083`. The DSH plugin (`dsh-galaxy-person`) is a thin Node/React adapter
> over this API. The plugin body does not depend on DSH or any harness.

All JSON is UTF-8. `Content-Type: application/json`. Errors are
`{"ok":false,"error":"...","code":"..."}` with a 4xx/5xx status unless a domain failure is
explicitly documented as HTTP 200 `ok:false`.

Auth: when `GALAXY_PLUGIN_API_KEY` (or `api_key` in config) is non-empty, `/api/*` and `/v1/*`
require `Authorization: Bearer <key>` or `X-Galaxy-Key: <key>`. `/health` and `/` stay open.
Default is empty = local-only unauthenticated on loopback (recommended for single-user local use;
set a key when other users/processes share the machine or when binding a LAN address).

**Browser boundary (hardened):** CORS is **same-origin only by default** — no
`Access-Control-Allow-Origin` is emitted; same-origin browser requests (standalone UI) work
without CORS, while **any cross-origin request** (external web page, another localhost page, or
the DSH panel's direct fallback) that carries an `Origin` header is rejected with
`403 {"ok":false,"code":"origin_forbidden"}` (OpenAI error shape on `/v1/*`) before routing, for
every method. Opt in explicitly with `GALAXY_PLUGIN_CORS_ORIGINS` (`*` or a comma-separated exact
origin list, e.g. `http://127.0.0.1:61421` for the DSH Web origin; config key `cors_origins`,
exposed in `GET /api/config`); allowed origins get `Access-Control-Allow-Origin` echoed +
`Vary: Origin` and preflight allows `X-Galaxy-Key`/`X-Galaxy-Admin`. The DSH plugin's
`/api/galaxy` proxy is server-side and needs no CORS allowlist; only its optional direct fallback
does. The `Host` header is validated against the loopback names + configured bind host (default
`127.0.0.1`; when bound to `0.0.0.0`/`::` any Host is accepted for LAN mode) — foreign Host
headers get `403 {"ok":false,"code":"invalid_host"}` before routing, which blocks browser
DNS-rebinding. **CSRF defense in depth:** state-changing requests (`POST`/`PUT`/`PATCH`) with a
non-empty body must use `Content-Type: application/json`; non-JSON bodies (text/plain, form,
sendBeacon) get `415 {"ok":false,"code":"unsupported_media_type"}` before the handler runs.

**Human/admin gesture (`X-Galaxy-Admin: 1`):** required on `POST /api/persona/confirm` when
approving (`approved` true/default), `POST /api/persona/rollback`, `POST /api/persona/update`
when `group=="core"` and `confirmed:true`, and `POST /api/persona/promote-role` when
`confirmed:true`. Missing/incorrect header → `403 {"ok":false,"code":"admin_confirmation_required"}`.
The standalone Web UI and DSH panel send this header; DSH agent tools never do (the DSH
`galaxy_persona_confirm(approved:true)` tool refuses without calling the backend, and update/promote
never forward `confirmed:true`). Rejecting a proposal (`approved:false`) and non-core updates do
not require the header. This is a human-gesture gate against prompt-injected tool calls, not
cryptographic authorization: a local process that can call the API can set the header (and can read
the SQLite data anyway).

Transport/handling details: request bodies are limited to **4 MiB**; oversized requests return
HTTP 413 with the JSON error contract (`{ok:false,code:"payload_too_large",...}`; `/v1/*` uses the
OpenAI error shape). Responses carry `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`,
`Referrer-Policy: no-referrer`, `Permissions-Policy: camera=(), microphone=(), geolocation=()`;
JSON/HTML responses use `Cache-Control: no-store`. The hub mutex is released around slow model /
local-worker calls, so `/api/state`, `/health`, `/api/events` and other chats stay responsive while
a model call is in flight (see `docs/INTERNAL_ARCHITECTURE.md` §2).

## 1. Shared object shapes

### Event
```json
{
  "id": "evt_ab12cd34ef567890", "seq": 12, "topic": "user_message", "producer": "user",
  "thread_id": "thr_...", "parent_event_id": null, "correlation_id": "thr_...", "causal_id": null,
  "cues": ["鱼", "做饭"], "roleplay": false, "priority": "normal", "evidence": [],
  "confidence": 1.0, "idempotency_key": null, "failure_policy": "retry", "target": null,
  "payload": {"text": "..."}, "status": "new",
  "occurred_at": "2026-12-20T14:00:00.000Z", "known_at": "2026-12-20T14:00:00.000Z"
}
```
`seq` is the monotonically increasing SQLite rowid. Event topics used by the hub:
`thread_created`, `thread_linked`, `thread_renamed`, `role_set`, `role_cleared`, `user_message`,
`prompt_compiled`, `local_worker_job`, `world_action`, `world_observed` (emitted for each executed
non-roleplay world action with a non-empty observation; payload `{action_id,intent,target,observation,source}`),
`phone_message_received` (external message landed on the phone inbox, not yet visible to AI),
`phone_message_delivered` (message revealed/delivered after `take phone`/`phone_look` or held ingress),
`memory_written`,
`memory_forgotten`, `memory_corrected`, `memory_consolidated`, `outbox_enqueued`,
`outbox_delivered`, `persona_proposed`, `persona_updated`, `persona_confirmed`,
`persona_rejected`, `persona_rollback`, `role_promoted`, `action_recorded`, `feedback`,
`assistant_message`, `chat_completed`, `ingress_received`, `dsh_prepare`, `dsh_observe`,
`mind_thought` (layered consciousness 想/做), `maintenance_result` (maintenance plan result /
blocked scene description), `maintenance_action` (maintenance environment tool), `prop_registered`
(dynamic scene prop registration; payload `{scene,reason,props}`), `standby_loop` (sleep standby
cycle: night → 07:00 / daytime nap; probabilistic grounded early wake; payload
`{started_at,planned_wake_at,woke_at,woke_early,awake_reason,quality,sleep_minutes,ticks,events,
considered,weather,behavior,world_update}`; timeline epistemic `executed` or `roleplay`; summary
`待机到早上：…` / `待机唤醒：…`).
Event categories for `GET /api/events?category=`:
- `conversation`: user_message, assistant_message, thread_created, thread_renamed, thread_linked, role_set, role_cleared, prompt_compiled, chat_completed, ingress_received, dsh_prepare, dsh_observe, mind_thought
- `persona`: persona_proposed, persona_updated, persona_confirmed, persona_rejected, persona_rollback, role_promoted
- `memory`: memory_written, memory_forgotten, memory_corrected, memory_consolidated
- `world`: world_action, world_observed, phone_message_received, phone_message_delivered, maintenance_action, maintenance_result, prop_registered, standby_loop
- `actions`: action_recorded
- `outbox`: outbox_enqueued, outbox_delivered
- `local`: local_worker_job
- `feedback`: feedback
- `system`: any other topic

### Thread
```json
{"id":"thr_...","kind":"conversation","title":"...","status":"active","summary":"",
 "tags":[],"privacy":"personal","created_at":"...","updated_at":"...",
 "event_count":4,"last_event_at":"...","active_role":null}
```
`active_role` is `{"name":"...","detail":"...","cue":"..."}` or null.

### Cue (GET /api/cues)
```json
{"cue":"星桥项目","count":3,"threads":["thr_..."],"last_at":"...","event_ids":["evt_..."]}
```

### Persona
9 groups: `core`, `temperament`, `attachment`, `defense`, `social`, `cognitive`, `expression`,
`drives`, `plasticity`. Default identity is `Galaxy v0.1`. Core = `core.identity`, `core.values`,
`core.boundaries`; core changes always require a pending proposal + confirm. Non-core updates
apply immediately (numeric feedback/relationship/reflection/long_term_role moves only a
plasticity-scaled fraction). Long-term role promotion writes `core.identity` and a
`persistent_roles` row; confirming the pending proposal activates the persistent role.
Rollback restores the `snapshot` recorded before a historical change.

### Memory
```json
{"id":"mem_...","kind":"episode|claim|preference|consolidation","thread_id":"thr_...|null",
 "gist":"...","detail":"","cues":["..."],"source":"user_said|model|local_worker|consolidation",
 "epistemic":"user_said","status":"active|deleted","valid_from":"...","valid_to":null,
 "created_at":"...","updated_at":"...","deleted_at":null,"tombstone":false,
 "metadata":{"roleplay":false},"roleplay":false}
```
Sensitive content (password/token/key/id-card etc.) is rejected. Roleplay memories are stored
with `roleplay:true` and excluded from normal search unless `allow_roleplay:true`; cross-thread
memories are excluded unless `allow_cross_thread:true` or the thread matches.

### Action (ActionLedger)
```json
{"id":"act_...","idempotency_key":null,"thread_id":"thr_...","actor":"Galaxy v0.1",
 "kind":"speech|world|outbox|memory|persona|tool|autonomous","intent":"...","target":null,
 "params":{},"status":"proposed|pending|executed|failed|rejected","result":{},"effect":{},
 "evidence":[],"roleplay":false,"created_at":"...","executed_at":"...","error":null}
```
`SelfActionState` (`/api/actions/self-state`):
```json
{"did":[{"action_id":"act_...","kind":"speech","intent":"reply","target":null,"status":"executed",
         "label":"说：...","result":{},"effect":{},"roleplay":false,"created_at":"..."}],
 "pending":[],"failed":[],"pending_outbox":[],"summary":"；".join(did labels[:4]) or "还没有动作"}
```

### World
Objects: `pot`(锅, kitchen), `book`(书, desk), `phone`(手机, desk), `desk`, `bed`, `fridge_fish_01`(鱼, fridge).
Containers: `fridge` (inventory `["fridge_fish_01"]`, capacity 10), `pot` (capacity 3).
Intents: `take`/`pick`, `put`/`place` (params.container|to), `move` (params.to), `use`/`cook`,
`clean`, `read`, `rest`, `phone_look`, `phone_reply` (params.content|text), `look`.
Only successful non-roleplay execution mutates world. Roleplay actions return
`status:"executed", simulated:true` and never mutate world. Failures are recorded in the ledger
with `status:"failed"` and do not change world.

`cook` accepts the fish either still in the fridge (`source:"fridge"`) or already placed in the pot
(`put fish → pot` then `cook`, `source:"pot"`); it fails if the fish is held (put it in the pot first),
if there is no fish in fridge/pot, or if the pot is already cooking (`pot is already cooking`).
A successful cook sets `pot.state.cooking=true`, `fish.location="pot"`, and leaves pot inventory as-is
(putting the fish in the pot adds it to `pot.inventory`). `take` of the fish clears pot contents/cooking.
`predict_world_branches` mirrors these preconditions (no mutation).
`put`/`place` onto a known **surface location** (`desk`, `bed`, `room`, `kitchen`, `table`, `floor`, `sofa`, `chair`)
instead of a container is normalized to a move-to-location: e.g. `put book {container:"desk"}` (book held)
succeeds with `effects:{location:"desk", from_put:true}` and `observation:"把书放到了书桌"`; a real container
(`fridge`, `pot`) keeps container semantics; unknown container ids still fail with `container not found`.

### Outbox
```json
{"id":"out_...","thread_id":"thr_...","target":{"channel":"web","to":"user"},
 "kind":"reply|proactive","content":"...","status":"pending|sent|failed|dead",
 "idempotency_key":null,"evidence":[],"created_at":"...","sent_at":null,
 "receipt":{},"retry_count":0,"error":null}
```

### Persona proposal
```json
{"id":"prop_...","group":"core","field":"identity","old_value":"Galaxy v0.1",
 "new_value":"...","reason":"...","evidence":[],"mode":"user_edit","thread_id":null,
 "status":"pending|approved|rejected","created_at":"...","resolved_at":null}
```

## 2. Endpoints

### Health / config / state
- `GET /health` → `{ok:true,name:"galaxy-person",version:"1.0.0",time,upstream:{configured,mode,model,base_url},local_worker:{enabled,provider_configured,mode,model},threads,events}`
- `GET /api/config` → public config (secrets masked): `{ok:true, version, home, db_path, host, port, upstream:{base_url,model,api_key_set,timeout,temperature,max_tokens}, local:{enabled,base_url,model,api_key_set,timeout}, main_provider, kb:{enabled,url}, max_history_turns, max_history_chars, memory_limit, action_limit, prompt_max_chars, auto_consolidate, strict_roleplay_isolation, api_key_set}`
  - `strict_roleplay_isolation` (default `true`, env `GALAXY_PLUGIN_STRICT_ROLEPLAY_ISOLATION`): when `false`, roleplay memories and roleplay history participate in normal retrieval/history (explicit opt-out); default keeps them isolated.
  - `auto_consolidate` (default `false`, env `GALAXY_PLUGIN_AUTO_CONSOLIDATE`): **reserved** for a future automatic consolidation policy; currently consolidation is explicit via `POST /api/memory/consolidate` (the flag does not auto-write).
  - `kb` (`enabled:false` by default, env `GALAXY_KB_ENABLED`/`GALAXY_KB_URL`/`GALAXY_KB_TIMEOUT`): **reserved external knowledge-base hook** (kbmem/8765 in the architecture plan); no KB retrieval is wired into prompts yet, so enabling it does not affect chat.
- `GET /api/state` →
```json
{"ok":true,"version":"1.0.0","time":"...",
 "persona":{"identity":"Galaxy v0.1","version":1,"updated_at":"...","digest":"...",
            "groups_count":9,"pending_proposals":0,"persistent_roles":0},
 "counts":{"threads":0,"events":0,"memories":0,"active_memories":0,"actions":0,
           "outbox_pending":0,"outbox_sent":0,"outbox_failed":0,"proposals_pending":0,
           "local_jobs":0,"prompt_versions":0,"feedback":0},
 "upstream":{"configured":false,"mode":"mock","main_provider":"auto","base_url":"https://api.deepseek.com/v1","model":"deepseek-chat"},
 "local_worker":{"enabled":false,"provider_configured":false,"mode":"heuristic","model":"galaxy-v0.1","base_url":null,"jobs":0},
 "world":{"scene":{...},"objects":[...],"containers":[...],"observations":[...]},
 "self_state":{...},
 "recent_events":[...12 newest first...],
 "recent_actions":[...8...],
 "pending_outbox":[...8...],
 "pending_proposals":[...8...],
 "threads":[...10 newest...],
 "cues":[...12...]}
```
`upstream.mode` is `"upstream"` when configured else `"mock"`. `main_provider` is the configured
default (`auto|upstream|local|mock`).

### Events
- `GET /api/events?limit=100&thread_id=&topic=&category=&q=&before_seq=` → `{ok:true,events:[...newest first...],count,total,limit,has_more}`. `topic` exact, or prefix when ending with `*` (e.g. `persona_*`). `q` is a case-insensitive substring over topic + payload JSON.
- `GET /api/events/{id}` → `{ok:true,event}` (404 if missing).

### Threads / cues
- `GET /api/threads?limit=50` → `{ok:true,threads:[...],count}`
- `POST /api/threads` `{title?,kind?,tags?,privacy?,thread_id?}` → `{ok:true,thread,event_id}`
- `GET /api/threads/{id}?event_limit=100` → `{ok:true,thread,events:[...chronological...],links:[...],cues:[...],active_role,memory:[...active thread+global...]}` (404 if missing)
- `POST /api/threads/{id}/link` `{to_thread,kind?,evidence?,confidence?}` → `{ok:true,link,event_id}`; 400 if invalid/self.
- `POST /api/threads/{id}/role` `{name,detail?,cue?}` → `{ok:true,role,event_id}`; `DELETE /api/threads/{id}/role` → `{ok:true,cleared:true,event_id}`. (Setting a role is a short-term mask; it does not write core.)
- `GET /api/cues?thread_id=&limit=50&q=` → `{ok:true,cues:[...],count}`.

### Persona
- `GET /api/persona?history_limit=50&proposal_status=pending&proposal_limit=50` → `{ok:true,profile:{id,version,digest,updated_at,updated_by,groups,evidence},history:[...],proposals:[...],persistent_roles:[...],history_limit,proposal_limit}`. `proposal_status=all` returns all.
- `POST /api/persona/propose` `{group,field,value,reason?,evidence?,mode?,thread_id?}` → `{ok:true,needs_confirmation:true,proposal_id,group,field,old,new,proposal,event_id}`. Always creates a pending proposal (even non-core); 400 on unknown/invalid.
- `POST /api/persona/update` `{group,field,value,reason?,evidence?,mode?,confirmed?,thread_id?,actor?}` → if core and not confirmed: `{ok:true,needs_confirmation:true,proposal_id,group,field,old,new,proposal,event_id}`; otherwise `{ok:true,needs_confirmation:false,applied:true,version,digest,group,field,old,new,event_id}`. Mode may be `user_edit|feedback|reflection|relationship|long_term_role`. **`group:"core"` + `confirmed:true` requires `X-Galaxy-Admin: 1`** (403 otherwise); non-core and unconfirmed core updates do not.
- `POST /api/persona/confirm` `{proposal_id,approved?:true,actor?}` → `{ok:true,approved:true,proposal_id,version,digest,group,field,old,new,persistent_role?,event_id}`; reject: `{ok:true,approved:false,proposal_id,status:"rejected",event_id}`; 404 unknown; 409 already resolved. **Approving requires `X-Galaxy-Admin: 1`** (403 `admin_confirmation_required` otherwise); rejecting does not.
- `POST /api/persona/rollback` `{version,reason?,actor?}` → `{ok:true,version,digest,restored_from,roles_updated,event_id}`; 404 unknown. **Requires `X-Galaxy-Admin: 1`.**
- `POST /api/persona/promote-role` `{name,detail?,cue?,thread_id?,reason?,evidence?,confirmed?:false}` → if pending: `{ok:true,needs_confirmation:true,role_id,persistent_role:{id,name,detail,status:"pending"},proposal,event_ids:[...]}`; confirmed: `{ok:true,needs_confirmation:false,role_id,persistent_role:{...,status:"active"},persona:{...},event_ids:[...]}`. **`confirmed:true` requires `X-Galaxy-Admin: 1`** (403 otherwise); pending proposals do not.
- `GET /api/persona/history?limit=50` → `{ok:true,history:[...],count}`
- `GET /api/persona/proposals?status=pending|approved|rejected|all&limit=50` → `{ok:true,proposals:[...],count}`

### Feedback
- `POST /api/feedback` `{thread_id?,query?,output?,target?,verified?,rating?,text?,adjustments?:[{group,field,value,reason?,mode?}],relationship?:{person?,closeness?,trust?,abandonment_sensitivity?},evidence?}` → `{ok:true,feedback_id,event_id,adjustments:[...],relationship:{...},warnings:[]}`. Records a feedback row + event; applies adjustments via persona update mode `feedback` (core still proposes), relationship via update_relationship.
- `GET /api/feedback?limit=50` → `{ok:true,items:[...],count}`. Each row joins the `feedback` event payload, so it carries `rating`, `text`, `adjustments`, `relationship`, `warnings` in addition to the core row (`id,thread_id,event_id,query,output,target,verified,created_at`).

### World / actions / outbox
- `GET /api/world` → `{ok:true,scene,objects,containers,observations,ticks,self_state,phone}`. `phone` is the phone-gated inbox summary (see below).
- `GET /api/phone?thread_id=&status=&limit=50&view=observer|ai` → `{ok:true,view:"observer|ai",location:"desk|held",held,state:{screen,unread,last_reply?},unread,pending,unanswered,messages:[{id:"pmsg_...",thread_id,platform,channel,sender,user_id,content,kind:"message|notification",status:"pending|delivered|replied",external_message_id?,received_at,delivered_at?,replied_at?,reply_outbox_id?,meta,event_id?,user_event_id?,delivered_event_id?}],total,note}`. External platform messages (QQ/Bilibili/WeChat/Telegram/Discord/Slack/SMS/group/…) land here first; the AI only sees them / triggers on them after it has the phone (`take phone` / `phone_look`). **Default `view=observer`** is for the human panel and returns the full inbox. **`view=ai`** is the AI-facing view used by DSH `galaxy_phone_inbox`: while the phone is not `held` it returns `{view:"ai",held:false,location,state:{screen:"off",unread:0},unread:0,pending:null,unanswered:null,messages:[],total:null,note}` — no content, counts or existence; when held it returns the full inbox. `/api/timeline?view=ai` hides phone-gated events/content while not held (observer timeline shows them); `/api/world` remains observer-side (the DSH `galaxy_world_look` tool masks the phone block itself). This is a perception gate for the AI, not an access-control boundary: human observers and local processes can still call the observer endpoints.
- `POST /api/world/act` `{intent,target?,params?,thread_id?,roleplay?:false,actor?}` → `{ok,status,simulated?,roleplay?,intent,target,effects,observation?,error?,action_id,action,event_id,self_state,phone?,delivered?,delivered_event_ids?}`. Domain failure returns HTTP 200 with `ok:false,status:"failed",error`. Missing intent → 400.
  Phone actions: `take phone` moves it to `held`, sets `screen:"on"`, delivers pending external messages (`effects.delivered`, `effects.message_ids`; observation `拿到了手机，屏幕亮起：有 N 条新消息` or `…没有新消息`). `phone_look` and `phone_reply` require the phone **in hand** (`ok:false,error:"phone is not held; take the phone first"` otherwise); `phone_look` lists delivered/unanswered messages; `phone_reply` (`params.content`, optional `params.message_id`, `channel`, `to`) enqueues an Outbox reply to the message's platform/sender (`effects:{reply_queued,content,outbox_id,channel,to,platform,message_id?}`, observation `在手机上回复 …`), marks the message `replied`, sets `screen:"chat"`/`last_reply`. `put phone {container:"desk"}` (or `move phone`) puts it back: `effects.screen:"home"`, observation `把手机放回了书桌，屏幕熄了`; external messages then queue again.
  `look` marks unnoted external observations as noticed (`effects:{looked:true,noticed_observations:N}`; observation `环顾四周…`); only noticed observations enter the prompt world section. External observation with `noticed:false` stays out of the AI context until `look`.
- `GET /api/actions?thread_id=&limit=50` → `{ok:true,actions:[...newest first...],count,self_state}`
- `GET /api/actions/self-state?thread_id=&limit=8` → `{ok:true,did,pending,failed,pending_outbox,summary}`
- `POST /api/actions` `{kind?,intent?,target?,params?,status?,result?,effect?,thread_id?,roleplay?,error?,evidence?,idempotency_key?}` → `{ok:true,action,event_id}` (records arbitrary tool/autonomous action; status default executed).
- `GET /api/outbox?status=&limit=50` → `{ok:true,items:[...],count,by_status:{pending,sent,failed,dead}}`
- `POST /api/outbox` `{channel,to?,content,kind?,thread_id?,target?,idempotency_key?,evidence?}` → `{ok:true,item,event_id}`; 400 missing content/channel.
- `GET /api/outbox/{id}` → `{ok:true,item}`; 404.
- `POST /api/outbox/{id}/deliver` `{success?:true,receipt?,error?,actor?}` → `{ok:<success>,already_final?,item,action?,event_id?}`. `ok` reflects delivery success; already final returns `{ok:true,already_final:true,item}`. Five failed deliveries move the item to `status:"dead"` (dead-letter; final like `sent`, further deliveries return `already_final`); `by_status.dead` counts them.

### Layered environment / maintenance layer (`docs/LAYERED_MIND.md`)
- `GET /api/environment` → `{ok,scene:{id,name},position:{scene,scene_name,location,place},fixed:{layout,anchors:[{id,name,kind,location}]},dynamic:{body:{shoes_on,face_washed,teeth_brushed,door_open,in_bed,asleep,awake_reason,holding,ate,...},phone:{held,location,screen,app,screen_text,screen_lines,unread,unanswered},nearby:[...],recent_changes:[{topic,summary,at}]},props:[{id,name,kind,location,fixed,scene}],phone:{...},time:{now,date,time,weekday,period,day,epoch_ms,offset_min,timezone,source,brief},weather:{enabled,synced,stale,city,condition,temp_c,temp_min,temp_max,thunder,rain,snow,description,error?},sleep:{asleep,in_bed,awake_reason,brief,last:{started_at,woke_at,planned_wake_at,awake_reason,quality,woke_early,sleep_minutes,description,today_before,events}},today:{date,day,summary,counts:{phone_uses,late_phone,naps,meals,outings,sleeps}},standby:{...}|null,summary,updated_at,note}`. Fixed anchors exist for home (door/shoe_rack/shoes/sink/mirror/toothbrush/towel/dining_table/bowl/chopsticks + legacy desk/bed/phone/book/pot/fridge/fish) and street (road/sidewalk/utility_pole_1/2/streetlight_1/crosswalk/curb). Dynamic props are registered on demand (walking on the road registers the street set; `register_prop` adds non-fixed props). Phone screen content is only exposed when the phone is held. This is the observer/debug view (weathered sync allowed); the AI gets the same structure through the `surroundings` prompt section / `galaxy_environment` / `galaxy_mind_turn`.
- **In-world clock** (`time.source` = `system` | `manual` | `config`): by default (`system`) it tracks the **live local wall clock** plus any accumulated simulated offset (`now_ms = real_now + offset_ms`), so it never freezes at the first-seed time. Actions that consume time (and `advance_minutes`) add to the offset; sleep/wake or `clock_set_ms` jumps adjust the offset; an explicit `set` pins the clock (`source="manual"`) until `{sync_real:true}` returns it to `system`. With `GALAXY_CLOCK_START`, the clock starts pinned (`source="config"`) and is advanced by stored `now_ms` as before (deterministic tests/replay); `set` on a config clock updates its stored time and keeps `config`. `GALAXY_TIMEZONE_OFFSET_MIN`/`GALAXY_TIMEZONE` default Asia/Shanghai +480; `第 N 天` counts from `day0`; `reset` clears the clock kv and re-seeds. Legacy stored `clock` rows written before live tracking (`source="system"`, no `offset_ms`) are migrated on first read: elapsed simulated time (`now_ms - init_ms`) becomes `offset_ms` and reads immediately follow real time — no DB edit needed.
- `POST /api/maintenance/time` `{set:"YYYY-MM-DD HH:MM"}` or `{advance_minutes:N}` (0..10080) or `{sync_real:true}` → `{ok,time,environment,mind}`; 400 `bad_request` on invalid/missing input. `sync_real:true` switches to `source="system"` with `offset_ms=0` (live wall clock). Direct maintenance tools: `advance_time {minutes}`, `set_clock {datetime}`, `sync_weather`.
- **Network-synced daily weather** (Open-Meteo compatible): `GALAXY_WEATHER_ENABLED` (default true), `GALAXY_WEATHER_URL` (default `https://api.open-meteo.com/v1/forecast`), `GALAXY_WEATHER_LAT`/`LON` (default Beijing 39.9042/116.4074), `GALAXY_WEATHER_CITY` (default 北京), `GALAXY_WEATHER_TIMEOUT` (default 6s), `GALAXY_WEATHER_TTL_SEC` (default 1800). Success cache TTL `weather_ttl_sec`; failure backoff 300s; on refresh failure an older good cache is returned with `stale:true` + `error`. `POST /api/weather/refresh` → `{ok,weather,environment}`; `GET /api/environment.weather` shows `synced/stale/description`. Unsynced/disabled states are explicit (`天气尚未同步（…）` / `天气同步已关闭`), never fabricated. `/api/state` and `/api/dsh/prepare` do not trigger network sync.
- `GET /api/maintenance/tools` → `{ok,tools:[{name,description,params}],count,note}` — the maintenance layer's **28** tools (never exposed to the consciousness layer): 25 world/phone/action tools + `advance_time`, `sync_weather`, `set_clock`.
- `POST /api/maintenance/act` `{doing}` or `{tool,params}` or `{reset:true}` → maintenance layer direct call (UI/tests/human debugging): `{ok,blocked,unhandled,doing,missing,tools,world_update,scene_description,environment,actions,action_results,outbox,warnings,event_ids,time,sleep,maintenance}`. `reset:true` clears `env_agent`/`env_props`/`env_kv` and re-seeds the default home state + clock (legacy world/phone tables are not reset). `sleep` is the standby record if this call ran the standby loop, else null; `environment.sleep` is always the sleep view. `roleplay:true` runs the whole maintenance layer as a simulation (env/time/weather/sleep/daylog/phone/Outbox unchanged; `simulated:true`).
- Continuity examples: at the door/at home without shoes-off/face/teeth/bedroom, `{doing:"睡觉"}` returns `blocked:true`, `missing:["换鞋","洗脸","刷牙","走到卧室床边"]`, `actions:[]`, `scene_description:"你行动的过程中突然发现自己还没换鞋、洗脸刷牙，走进卧室——现在还站在玄关/门口，不能直接躺下睡觉……"`, and changes nothing. At the street, sleep is blocked with `["回家","换鞋","洗脸","刷牙","走到卧室床边"]`. Unmatched phrases (`unhandled:true`) change nothing and explain that no environment action matched. Neutral/answer/observation phrases (`回答用户`, `待在房间里回答`, `看一眼时间`, `望向窗外`, `躺在床上`, `发呆`, …) are `noop` with an explanatory `world_update` (no movement, no message, no unhandled warning); only explicit message verbs or a `：` payload go through `send_message`.
- **Sleep standby loop** (after a continuity-checked `睡觉`): night (19:00–07:00) → standby until next 07:00; daytime → ~2h nap (`nap`; night wake events are not evaluated). Night ticks every 15 min; each grounded wake event is rolled once:
  - `thunder`: only when synced weather has `thunder`; `GALAXY_STANDBY_THUNDER_PROB` (default 0.8); within ~3h; evidence `weather=…`/`thunder=true`.
  - `phone`: only when `pending`/`delivered` phone notifications exist; `min(0.95, prob+0.08*min(n-2,4))` for n≥2 or `0.3*prob` for 1 (`GALAXY_STANDBY_MESSAGE_PROB`, default 0.6); within ~2.5h; never leaks content/sender/platform/count into `world_update` or prompt.
  - `insomnia`: `GALAXY_STANDBY_INSOMNIA_PROB` (default 0.12) + 0.14 per daytime nap (cap 2) + 0.08 per late (21:00–02:00) phone use (cap 2) + 0.20 if re-sleeping after a night wake; cap 0.9; within ~1.5h; evidence lists the matched behavior terms.
  Earliest triggered event → `woke_early:true`, `quality`/`awake_reason` = event type, still `in_bed`, clock at that tick, `world_update` describes the grounded cause. No event → natural wake at 07:00 (`morning`, out of bed) with weather-aware line; daytime → `nap`. `GALAXY_STANDBY_SEED` (0=random, non-zero=reproducible splitmix64). Records `standby_loop` event + `sleep.last` + `today.counts.sleeps` + `today.last_night` (attached to the new day across midnight). `继续睡`/`再睡` can re-enter standby (resleep term); `起床` clears `in_bed`/`awake_reason`.
- New events: `mind_thought` (`{thought,doing,speech}`, epistemic `expressed`), `maintenance_result` (`{blocked,unhandled,missing,simulated,tools,world_update,scene_description,environment,sleep?,...}`, epistemic `executed|pending|record`), `maintenance_action` (`{tool,target,status,effects,observation}`, epistemic `executed|failed`), `prop_registered` (`{scene,reason,props}`, epistemic `observed`), `standby_loop` (see event list above). Legacy `world_action`/`world_observed`/`action_recorded` still carry maintenance-executed world actions (with `tool`), and the action ledger records maintenance env actions with `kind:"maintenance"`.

### Memory
- `GET /api/memory?thread_id=&limit=100&include_deleted=false&kind=` → `{ok:true,items:[...newest first...],count}`. With `thread_id`, returns that thread + global (`thread_id IS NULL`) rows.
- `POST /api/memory` `{gist,detail?,kind?,cues?,thread_id?,source?,epistemic?,roleplay?:false,metadata?,valid_from?,valid_to?}` → `{ok:true,item,event_id,action_id}`; 400 sensitive/empty.
- `POST /api/memory/search` `{query,cues?,thread_id?,limit?:5,allow_roleplay?:false,allow_cross_thread?:false}` → `{ok:true,query,cues,items,ignored_cues,total,allow_roleplay,allow_cross_thread}`; each item has `score`, `matched_cues`.
- `GET /api/memory/search?query=&thread_id=&limit=&allow_roleplay=&allow_cross_thread=` → same.
- `POST /api/memory/forget` `{id,reason?}` → `{ok:true,id,status:"deleted",tombstone:true,event_id}`; 404.
- `POST /api/memory/correct` `{id,gist?,detail?,cues?,evidence?}` → `{ok:true,id,old,new,event_id}`; 400 sensitive; 404.
- `POST /api/memory/consolidate` `{thread_id?,limit?:20,store?:false,query?}` → `{ok:true,summary,items,worker,model,job_id,ms,memory?,event_ids}`. Uses local worker (LLM if enabled, heuristic otherwise); `store:true` writes a `consolidation` memory unless sensitive/empty.

### Context / prompt versions
- `POST /api/context` (also `GET /api/context?text=&thread_id=&roleplay=&ensure_thread=1`) body `{text?,thread_id?,roleplay?,role?,cues?,allow_cross_thread?,allow_roleplay?,ensure_thread?:false,history?:[{role,content}],extra_system?}` → preview prompt without calling a model. Does not append a user event; `ensure_thread:true` creates the thread if missing (and records `thread_created`). Uses heuristic L4 (no local job). Response:
```json
{"ok":true,"thread_id":"thr_..."|null,"thread":{...}|null,"roleplay":false,"role":null,
 "text":"...","cues":[...],"ignored_cues":[...],
 "system":"...","messages":[{"role":"user","content":"..."}],
 "sections":[{"name":"persona","title":"人格与身份","text":"...","chars":123,"hash":"..."}],
 "hash":"...","chars":1234,"estimated_tokens":300,
 "truncated":false,"truncated_sections":[],
 "memory_search":{...},"l4":{...},"self_state":{...},"warnings":[]}
```
  `truncated` is true when the prompt exceeded `prompt_max_chars`; `truncated_sections` lists the
  shortened section names (plus `"history"`/`"current_user"` when messages were shortened/dropped).
  The same metadata is stored in `prompt_versions.metrics`, the `prompt_compiled` event, chat's
  `prompt` object, and `/api/prompts/{id}`.
- `GET /api/prompts?limit=20` → `{ok:true,items:[{id,version,provider,hash,chars,created_at,metrics,sections:[{name,title,chars,hash}]}],count}`
- `GET /api/prompts/{id}` → `{ok:true,prompt:{id,version,provider,hash,created_at,metrics,sections:[{name,title,text,chars,hash}],system,truncated,truncated_sections}}`; 404.

### Chat (main hub turn)
`POST /api/chat` body:
```json
{"text":"用户消息","thread_id":"optional","title":"optional","platform":"web","user_id":"optional",
 "roleplay":false,"role":{"name":"...","detail":"...","cue":"..."},
 "cues":["optional"],"allow_cross_thread":false,"allow_roleplay":false,
 "provider":"auto|mock|upstream|local","max_tokens":512,"temperature":0.3,
 "include_prompt":false,"metadata":{}}
```
- `text` required (aliases `message`, `content`). If `thread_id` is absent, a new thread is created; if provided but missing, it is created with that id.
- `roleplay` omitted → auto-detect from roleplay words or a non-empty role name. Explicit `false` disables. `role` omitted → reuse thread's active role; `role:null` or `{"clear":true}` clears it; string → `{name}`.
  Auto-detection is guarded: identity questions ("你现在是什么身份/你叫什么名字/你是谁/你是老师吗？") do **not**
  enter roleplay; role assignments ("你是一位骑士/我们来角色扮演/用骑士的口吻") do. Exit phrases
  ("不用扮演了/退出角色/恢复正常/做回你自己") on a thread with an active role clear the role mask
  (event `role_cleared`, reason `role_exit`) and return to normal talk even without `role:null`.
- Output contract (model is asked to return JSON):
  `speech`, `actions`, `memory_writes`, `outbox`, `state_updates`, `citations`, `internal_notes`.
  Parser accepts direct JSON, fenced JSON, or a balanced JSON object; plain text falls back to
  `speech` (recorded as fallback). Unknown/underscore-prefixed keys are dropped. `internal_notes`
  is returned here and stored in events, but stripped from `/api/ingress/*` and `/v1/*` (those are
  user/platform-facing; `/v1` only reports `internal_notes_present`).
- Every turn appends events: `user_message`, `prompt_compiled`, `local_worker_job`(s),
  `world_action`/`memory_written`/`outbox_enqueued`/`persona_updated|proposed`,
  `assistant_message`, `chat_completed`. Actions execute immediately; failures are recorded and
  reported, never silently dropped. Memory extraction runs via LocalWorker (local LLM when
  enabled, heuristic fallback). Speech is recorded in the ActionLedger as `kind:"speech"`.
- Response:
```json
{"ok":true,"thread_id":"thr_...","user_event_id":"evt_...","event_id":"evt_...",
 "completion_event_id":"evt_...","prompt_event_id":"evt_...",
 "speech":"...","reply":"...","internal_notes":"...",
 "layered":false,"thought":"","doing":"","world_update":"","scene_description":"",
 "blocked":false,"unhandled":false,"consciousness_speech":"","missing":[],
 "maintenance":{},"environment":{...},
 "time":{...},"weather":{...},"sleep":{...},
 "roleplay":false,"role":null,
 "cues":[...],"ignored_cues":[...],
 "actions":[{"intent":"cook","target":"pot","params":{}}],
 "action_results":[{"index":0,"intent":"cook","target":"pot","ok":true,"status":"executed",
   "simulated":false,"roleplay":false,"effects":{},"observation":"...","action_id":"act_...",
   "ledger_status":"executed","error":null}],
 "memory_writes":[{"id":"mem_...","kind":"episode","gist":"...","status":"stored","origin":"local_worker|model"}],
 "memory_skipped":[{"gist":"...","reason":"duplicate|sensitive|invalid|empty"}],
 "outbox":[{...outbox item...}],
 "state_updates":[{"group":"temperament","field":"mood","applied":true,"old":0.0,"new":-0.02,
   "needs_confirmation":false,"action_id":"act_...","event_id":"evt_..."}],
 "citations":["mem_..."],"citation_details":[{"id":"mem_...","valid":true,"gist":"..."}],
 "unknown_citations":[],
 "provider":{"mode":"mock","model":"mock-galaxy","fallback":false,"fallback_from":null,
   "latency_ms":1,"prompt_tokens":10,"completion_tokens":8},
 "local_worker":{"l4":{"worker":"heuristic","summary":"...","candidates":[...],"job_id":"job_..."},
   "memory":{"worker":"heuristic","job_id":"job_...","items":0},
   "validation":{"worker":"heuristic","ok":true,"issues":[],"job_id":"job_..."}},
 "prompt":{"id":"prm_...","hash":"...","chars":1234,"estimated_tokens":300,
   "sections":[{"name":"persona","chars":123}],"truncated":false},
 "self_state":{...},"warnings":[],"event_ids":["evt_..."]}
```
  With `include_prompt:true`, `prompt.system`, `prompt.messages` and full `prompt.sections` are included.
- **Layered consciousness/maintenance mode** (`layered:true` or `mode:"layered"`, or `GALAXY_LAYERED_MIND=1`):
  the main LLM is the consciousness layer and has **no tools**; it outputs `thought` (想, may contain a
  multi-step plan), `doing` (做, the single immediate action phrase), optional `speech`, plus
  `memory_writes`/`citations`/`internal_notes`. It must not output `actions`/`outbox`/`state_updates`;
  if it does, those are ignored (`consciousness_actions_ignored`, `consciousness_outbox_ignored`,
  `consciousness_state_updates_ignored`). The maintenance layer plans `doing` into maintenance tools,
  validates continuity, executes world/phone actions, registers scene props, updates body/phone screen
  and returns `world_update` (or a blocked `scene_description` + `missing`), `actions` (executed tools),
  `action_results`, `environment`, `time`, `weather`, `sleep`. `sleep` is the standby record when the
  maintenance layer ran the standby loop this turn (`ran/from/to/woke_early/quality/awake_reason/
  sleep_minutes/events/considered/behavior/simulated`), otherwise the current sleep view
  (`asleep/in_bed/awake_reason/brief/last`); `environment.sleep` is always the sleep view.
  `consciousness_speech` keeps the consciousness's original speech; when `blocked`, `speech` becomes
  the maintenance scene description so the visible result never claims a blocked action happened.
  When the action succeeds but the maintenance layer produces an unexpected world change (e.g.
  thunder wakes the agent after it said “晚安”), `speech` stays the pre-action line and
  `world_update`/`sleep` carry the wake fact; the next turn's surroundings show 【睡眠】/【当前时间】
  so the consciousness responds truthfully. `prompt` includes the dedicated `surroundings` section
  (`周围环境（固定位置 + 动态变化）`, with 【当前时间】【今日天气】【睡眠】【今天】+ fixed/dynamic) and
  the layered output contract (time/nap/standby rules included). Roleplay layered turns simulate
  without mutating environment/time/weather/sleep/phone/Outbox (`simulated:true`, events roleplay).
  See `docs/LAYERED_MIND.md`.
- Provider fallback: `provider:auto` chooses upstream when an API key is configured, else local
  when local worker is enabled, else mock. On failure it falls back to local (if configured) then
  mock, with `provider.fallback:true`, `fallback_from`, a `provider_fallback:<from>-><to>` warning,
  a concise `provider_error:<reason>` warning and `provider.fallback_errors:[{from,error}]` (secrets
  redacted). Explicit `provider:mock` never calls network. `provider:local` uses the local
  OpenAI-compatible endpoint for the main reply (optional local main generation) and falls back to
  mock with a warning if unavailable.
- Reasoning models: `reasoning_content` is never used as `speech`/content. If upstream returns empty
  `content` (e.g. reasoning consumed the token budget), the provider retries with a larger
  `max_tokens` (up to 4096) and only then reports `upstream returned empty content ...`; the router
  may fall back to local/mock with a warning. Defaults: upstream `timeout=90s`, `max_tokens=2048`
  (override with `GALAXY_UPSTREAM_TIMEOUT` / `GALAXY_UPSTREAM_MAX_TOKENS`). For contract JSON the
  OpenAI-compatible provider requests `response_format:{"type":"json_object"}`; gateways that reject
  it (HTTP 400/422 mentioning response_format/json_object) are retried once without it, and plain-text
  model output still falls back to `speech` (with `plain_text_fallback` warning) so the chat remains
  usable. **JSON-mode whitespace retry:** DeepSeek's official API can return whitespace-only
  `content` with `finish_reason:"stop"` under `response_format:json_object` for some meta/phone
  questions; when that happens (and there is no reasoning content), the provider retries the same
  request once **without** `response_format` for that request only (global JSON mode stays enabled
  for later requests); the non-JSON answer is parsed as plain text (`plain_text_fallback`). Verified
  against `https://api.deepseek.com/v1` + `deepseek-chat` (model `deepseek-flash`) and earlier
  against `https://amr-link.open-design.ai/v1` + `deepseek-v4.1-flash-eco`.
- `GALAXY_MOCK_SCRIPT=/path/script.json` may hold a JSON array of strings or contract objects
  consumed in order by the mock provider (used by tests).

### Platform ingress / channels
- `POST /api/ingress/{platform}` (platform is any URL-safe name). **Two gating modes:**
  - **Direct conversation channels** (`web`, `dsh`, `openai`, `cli`, `generic`, `api`, `test`, `system`, `internal`, `local`, `debug`, `mock`, `playground`): immediate turn, as before.
  - **Phone-gated external platforms** (everything else, e.g. `qq`, `bilibili`, `wechat`, `weixin`, `telegram`, `discord`, `slack`, `phone`, `sms`, `group`, `whatsapp`, `email`, `weibo`, `douyin`, `xiaohongshu`, `kook`, `feishu`, `dingtalk`, `line`, `messenger`, `instagram`, `twitter`, `x`, `matrix`, `irc`, `teams`, …): messages land on the **phone inbox** first and do **not** become `user_message` / trigger the AI while the phone is not in the AI's hand.
    * **Phone NOT held** (default: phone on desk): returns `{ok:true,platform,thread_id,queued:true,triggered:false,gated:"phone",message_id:"pmsg_...",event_id,event_ids,reply:"",speech:"",roleplay:false,actions:[],action_results:[],memory_writes:[],outbox:[],citations:[],warnings:[],provider:{mode:"queued"},phone:{...},note}`. Events: `ingress_received` (`queued:true`) + `phone_message_received`; thread is created (deterministic `thr_<platform>_<hash(channel|user_id)>`) but no AI turn/provider call occurs. `auto_outbox`/`auto_deliver` have nothing to send yet.
    * **Phone held** (`take phone` already executed): older pending messages are delivered, this message is marked delivered, then an AI turn is triggered: `{ok:true,...,queued:false,triggered:true,gated:"phone",message_id,reply,speech,...,event_id,...}`; user message text is formatted `[platform sender] content` with `source:"phone"`, `external:true`, `phone_message_id`; events `phone_message_delivered` + `ingress_received(triggered:true)` + chat events.
    * `auto_outbox:true` enqueues the reply speech to `{channel:platform,to:user_id}`; `auto_deliver:true` also marks it sent with receipt. **If the model already replied via a `phone_reply` action, auto_outbox does not duplicate its meta speech**: the `phone_reply` outbox item is the one surfaced/delivered (`auto_deliver` marks that item sent).
  - Body: `{"text":"...","user_id":"alice","sender":"昵称","channel":"room-1","thread_id":"optional","message_id":"external-id","kind":"message|notification","roleplay":false,"role":{...},"cues":[],"metadata":{},"auto_outbox":false,"auto_deliver":false,"outbox_target":{"channel":"qq","to":"alice"},"provider":"auto","title":"optional"}`. `sender` defaults to `user_id`; `kind:"notification"` marks non-reply notifications (same inbox/gating; user_message prefix `[platform sender 通知]`).
  - Response (triggered/direct): `{ok:true,platform,thread_id,queued:false,triggered:true,gated:"direct|phone",event_id,reply,speech,roleplay,actions,action_results,memory_writes,outbox,citations,warnings,provider,event_ids,phone}` — **no** `internal_notes` or prompt. Queued response is described above.
- `POST /api/channels/{channel}` → alias of ingress with `platform=channel` (body `platform` ignored); external channel names (wechat/qq/bilibili/discord/telegram/slack/phone/group/…) are phone-gated, `generic` is direct.
- `GET /api/channels` → `{ok:true,channels:[{name,gating:"direct"|"phone",description}],ingress_endpoint:"/api/ingress/{platform}",pending_outbox:[{channel,count}]}`.
- Typical external adapter loop: deliver inbound platform message to `/api/ingress/{platform}` → if `queued`, it waits on the phone; when the AI takes/looks at the phone it is delivered and can be answered with `phone_reply` (Outbox item) → adapter polls `/api/outbox?status=pending` and calls `/api/outbox/{id}/deliver` with the real transport receipt. If the phone is already held, ingress triggers the AI immediately and the reply/outbox comes back in the same response.

### DSH bridge endpoints
- `POST /api/dsh/prepare` `{thread_id,text,user_id?,session_id?,event_id?,roleplay?,cues?,idempotency_key?,platform?:"dsh",title?, layered?, zero_tool?}`:
  ensures thread; appends `user_message` idempotently (if `idempotency_key` matches an existing event, reuse it and skip duplicate memory extraction); runs memory extraction + L4 + prompt compile (when the corresponding memory-maintenance flags are on, also fills `daily`/`l4_core`/`mind`/`kb` like `/api/chat`); stores prompt version; returns
  `{ok:true,thread_id,user_event_id,prompt_event_id,roleplay,role,cues,ignored_cues,
    sections:[{name,title,text,chars,hash}],system,messages,hash,chars,estimated_tokens,
    l4,memory_search,memory_writes,memory_skipped,self_state,warnings,
    daily,l4_core,mind,kb,last_maintenance,zero_tool}`.
  `zero_tool:true` forces `layered:true` for the compiled contract; `daily/l4_core/mind/kb` are objects (empty `{}` when flags off/roleplay); `last_maintenance` is `{world_update,doing,blocked,occurred_at}` of the thread's latest `maintenance_result` or `null`. `phone` (held) includes `screen/screen_title/screen_lines/app`. Does not call a model. `user_event_id`/`prompt_event_id` always the ids (existing or new); `reused:true` when idempotent replay.
- **Standalone/direct provider catalog**（独立后端默认；不依赖 DSH）:
  - `GET /api/model-providers` → `{ok:true, providers:[{id, display_name, base_url, api_key_env, api_key_configured, api_key_source, api_key_masked, local_no_key, models}]}`。**明文 api_key 永不返回**：`api_key_masked` 仅显示 `••••••••` + 末 4 位（key 长度 ≥12 时）或全 `••••••••`，未配置为 `""`；`api_key_source` ∈ `stored`（用户在界面直接填写并保存的密钥，独立存于 `env_kv model_provider_keys`，不写入 provider 目录 JSON/日志）、`env`（旧式 `api_key_env` 环境变量回退）、`none`。`api_key_configured` = 有密钥或 loopback 免密钥端点（清除密钥后非 loopback 显示 `false`）。
  - `POST /api/model-providers`（`X-Galaxy-Admin: 1`）`{replace?:bool, providers:{id:{display_name?,base_url?,api_key_env?,api_key?,clear_api_key?,models:[...]}}}` 或单 provider `{id, base_url,...}`。**直接填写/覆盖密钥**：`api_key` 非空 → 保存/覆盖（独立存储、可写不可读）；空/缺省 → 保持已存密钥；`clear_api_key:true` → 删除已存密钥（同时给非空 `api_key` 时新密钥优先）。更新时缺省的 `base_url`/`display_name`/`models`/`api_key_env` 保持原值（部分更新不会清空模型或旧 env 回退）；`replace:true` 重建目录但**保留仍存在 provider 的已存密钥**，仅清理被移除 provider 的密钥。非法 id/base_url/env → 400；`api_key` 非字符串、超过 512 字符或含换行/空字节 → 400 `invalid_api_key`。
  - `POST /api/model-providers/discover`（`X-Galaxy-Admin: 1`）`{provider_id?, base_url?, api_key?}` → 以 OpenAI 兼容 `GET {base_url}/models` 扫描可用模型（`Authorization: Bearer <key>` 仅当有 key；15s 超时）。候选 provider 取已存目录（`provider_id`），`base_url`/`api_key` 可在本次请求临时覆盖而**不持久化、不回显**；未保存的 `base_url` 可直接探测。成功：HTTP 200 `{ok:true, provider_id, base_url, models:[{id}], count, latency_ms, source:"stored"|"override"|"env"|"none", code:"", error:""}`（去重、保序、上限 200；兼容 `{data:[...]}`/`{models:[...]}`/裸数组）。上游失败：HTTP 200 `{ok:false, code:"discover_failed", error:"<脱敏短消息，不含 key>", base_url, models:[], count:0}`；参数错误（缺 base_url、非法 scheme、非法 api_key）→ 400 `bad_request`/`invalid_base_url`/`invalid_api_key`。
  - 路由：`<provider>::<model>` 优先直接 Provider 目录（密钥优先级：已存字面量 key → `api_key_env` 环境变量；loopback 可免 key）→ `upstream` → 旧 DSH bridge；`bridge.enabled` 默认 **false**（DSH 插件仍用 `/api/model-assignments/bridge` 显式开启）。`/api/chat` 主模型走 direct 时 `provider.mode="model_direct"`（`dsh_bridge` 仅旧桥接）；失败回退 upstream/mock 并 warning `model_route_fallback:<err>`。维护层 agent（planner/reviewer/manager/...）`call_agent` 同样直连。
  - `GET /api/model-assignments` 额外返回 `explicit_agents:{<name>:bool}`（10 个维护 agent 中哪些被显式分配）；`POST /api/model-assignments` 支持 `agents:{"*":{provider?,model?,reasoning_effort?}}` 批量（`*` 带 `model` 时把全部 10 个 agent 标记为显式分配；仅 `reasoning_effort` 不改显式标记），随后可用具体 agent 键覆盖；一键设置全部主模型 + 10 个 agent 由界面一次提交 `{main:{...}, agents:{<每个 agent>:{...}}}`。
  - `GET /api/models` → `{ok, providers, upstream:{configured,base_url,model}, assignments, bridge}`。
- `POST /api/dsh/turn` `{thread_id,user_text?,thought?,doing?,speech?,session_id?,roleplay?,memory_writes?,citations?}`:
  **zero-tool main-AI turn bridge**: writes `mind_thought` (when `doing` non-empty), runs the maintenance layer (LLM `planner` translation → maintenance tools + Phone Runtime `phone_action`; rule planner fallback; roleplay simulation), writes `maintenance_result` and action/ledger/outbox events; stores `memory_writes` via `store_memory_items_locked` (`origin:"dsh_model"`, sensitive filtering, roleplay isolation) and validates `citations`; **never writes `assistant_message`**. Returns
  `{ok:true,thread_id,no_action?,thought,doing,speech,consciousness_speech,blocked,unhandled,missing,
    world_update,scene_description,tools:[{tool,ok,observation,params,action?}],maintenance,environment,phone,
    memory_writes,memory_skipped,memory_ids,citations,citation_details,unknown_citations,event_ids,planner,warnings}`.
  `speech` = `blocked ? scene_description/world_update : (speech || world_update)`; `tools` normalizes phone steps to `phone.<action>` with an `action` field. When `doing` is empty but `memory_writes` is non-empty, only memory writes happen (`no_action:true`); when both empty it is a pure-chat no-op (`no_action:true`).
- `POST /api/dsh/observe` `{thread_id,text,model?,provider?,session_id?,event_id?,idempotency_key?,roleplay?,maintenance_line?,user_text?}`:
  records DSH assistant speech as an `assistant_message` event (producer `dsh`) and a `speech`
  action in the ledger; creates the thread if missing; idempotent by `idempotency_key`; on first write runs DSH turn-end hooks: `runtime_.on_turn_end` (L1/L2/L3, day settlement, standby, agent tick when enabled) with `user_text`/`maintenance_line` (body or fallback to latest `user_message`/`maintenance_result`), `mind_.apply_time()` when mind state is on and not roleplay, and `runtime_.tick()` when maint agents + autorun are on (deduped against on_turn_end's tick); idempotent replay skips all hooks. Returns
  `{ok:true,thread_id,event_id,action_id,reused,self_state,event_ids,tier?,mind?,tick?}`.

### Generic standalone turn endpoints（独立后端主路径；旧 `/api/dsh/*` 保留兼容）
- `POST /api/turn/prepare`：同 `/api/dsh/prepare` 请求字段（额外支持 `external_history:[{role:"user|assistant",content}]` 与 `external_history_mode:"replace"|"append"`）；差异：`platform="standalone"`、默认标题 `Galaxy 对话`、事件 `turn_prepare`/`user_message` producer=`standalone`、`pi.contract="zero_tool"` → `output_contract` 段为 **`零工具输出契约`**（原生零工具/维护层翻译/JSON `thought·doing·speech·memory_writes·citations`，无 DSH 措辞）；响应含 `platform,zero_tool:true,layered:true` 等与 dsh_prepare 同构字段。
- `POST /api/turn`：同 `/api/dsh/turn`（doing → 维护层 AI planner/规则执行、memory_writes/citations、不写 assistant_message）。
- `POST /api/turn/observe`：同 `/api/dsh/observe`；`assistant_message` producer/source/platform=`standalone`；写 `turn_observe` 事件（不写 `dsh_observe`）；turn-end hooks/幂等同。
- 运行期重置（`/api/maintenance/act {"reset":true}`、`/api/maintenance/reset-runtime`）保留 `model_assignments`、`model_assignments_explicit`、`model_providers`。

### Local worker
- `GET /api/local/worker` → `{ok:true,status:{enabled,provider_configured,base_url,model,mode,recent_jobs},jobs:[...],jobs_total}`.
  `mode` is `"local+fallback"` when the local endpoint is enabled/configured, else `"heuristic"`.
- `POST /api/local/worker` `{kind:"l4|extract_memory|validate|consolidate|summarize_actions|sensitive", ...}`:
  - `l4`: `{query?,thread_id?,cues?}` → `{ok:true,kind,result:{candidates,summary,worker,model,job_id,ms},job,event_id?}`
  - `extract_memory`: `{text,roleplay?,thread_id?}` → `{ok:true,kind,result:{items,worker,model,job_id,ms},job,event_id?}`
  - `validate`: `{parsed,thread_id?}` → `{ok:true,kind,result:{ok,issues,worker,model,checked,job_id,ms},job,event_id?}`
  - `consolidate`: `{thread_id?,limit?,query?,store?}` → `{ok:true,kind,result:{summary,items,worker,model,job_id,ms,memory?},job,event_id?}`; `store:true` stores a consolidation memory and emits both `memory_written(kind:"consolidation")` and `memory_consolidated`.
  - `summarize_actions`: `{thread_id?}` → `{ok:true,kind,result:{summary,worker,job_id,ms},job,event_id?}`
  - `sensitive`: `{text}` → `{ok:true,kind,result:{sensitive,reason,worker,job_id,ms},job,event_id?}`
  Unknown kind → 400. Jobs are stored in `local_jobs` and emitted as `local_worker_job` events.
- `GET /api/local/jobs?limit=20` → `{ok:true,jobs:[...],count}`.

### L4 memory gate (cue-linked, gradual; high/low-power overthinking circuit)
L4 is not a fixed top-k memory dump and not a "cite memory in every sentence" rule. It is a
**memory entrance** between the **L3 recovery layer** (surface cue association / recent recall) and
**L4 binding** (memories that gradually bind as the topic persists and intensifies). High/low power
is the **overthinking circuit**: most turns stay in **low-power surface talk**, where memory is only
a **subconscious background influence**; when topic persistence, intensity and cue heat rise, the
gate opens, the high-power circuit engages, and L4 memories gradually bind. A topic shift closes the
gate and decays bindings. Cues are the shared seed: cue heat (repeated cues, continuation markers,
recency) feeds the gate, hot cues can surface memories as background influence, and bindings record
`via_cues`. Low-power turns never force citations; `citations` only list memories actually relied on.

**Tacit interaction (默契交互)**: L4 does not only hand the main text flow explicit motives to filter. `l4.tacit` attaches a few non-directive **imagery / feelings / associations** derived from the current vague intent + cues + bound memories, e.g. `{"mode":"low_power|high_power","associations":[{"text":"终末地","source":"memory:mem_x","layer":"L4","strength":0.62}],"imagery":["「终末地」的画面"],"feelings":["平静、熟悉","淡淡的、不急着说清"],"note":"潜意识贴片：只贴画面/感受/联想，不是动机指令；由表层自然接住/秒懂；若用户问起可如实说明是联想到的（不编造经历）；对不上就忽略。"}`. The `l4` prompt section renders a `L4 潜意识贴片（默契交互；不是动机指令，也不是引用清单）` block with usage: if it naturally matches the current thread, let the thought surface as if it came by itself ("我想到了终末地"); do not proactively lecture about the internal L4 mechanism or recite each item; if the user asks why you thought of it, you may naturally say it was a sudden association/remembrance (do not invent experiences), and if asked whether memory/a hint influenced you, you may answer honestly; ignore what doesn't fit. Low power = faint background; high power = clearer. Memory hints in `candidates` are reworded as `潜意识贴片…（不是动机）`; operational candidates (repair/outbox/care/continuity/drive/reply) remain. `tacit` is exposed in `/api/context` `l4.tacit`, `/api/chat` `local_worker.l4.tacit`, `/api/self-core` `core.jue.tacit`, `/api/dsh/prepare` `l4.tacit`; constraints rule 9 states the tacit rule. Heuristic derivation: association = 《title》 in gist, else matched cue, else gist fragment; imagery = `「assoc」的画面`; feelings from persona mood + gate (explicit recall/high power/intensity); if no memory matched, active cues are used unless they are generic filler. Local Worker may supply `tacit` in its JSON; heuristic fills gaps.

Gate state fields: `thread_id, openness (0..1), stage ("L3-recovery"|"L4-opening"|"L4-open"|"L4-deep"),
circuit ("low_power"|"high_power"), mode_label ("低功耗表层"|"高功耗深思"), persistence, intensity,
gate_size (1..8), min_score, l3_quota, l4_quota, influence (0..1), continuity, overlap, topic_key,
previous_openness, previous_circuit, turn_count, explicit_recall, continue_marker, topic_shift,
gap_minutes, active_cues:[{cue,heat,hits,current}], reason, l3_count, l4_count, admitted, bound_total,
bound_ids, updated_at`.

- `GET /api/l4-gate?thread_id=` → `{ok,thread_id,state,bindings:[{memory_id,gist,kind,active,strength,hits,first_seq,last_seq,via_cues,updated_at}],active_cues,note}`.
  Without `thread_id`, returns the most recently updated gate; if none, `state:null` with a note.
- `POST /api/l4-gate` `{thread_id,text,cues?,roleplay?,allow_roleplay?,allow_cross_thread?,persist?:true}` →
  evaluates the gate and returns `{ok,thread_id,preview,state,memory_search,l3,l4,bound,cues,search_cues,active_cues,reason}`.
  `memory_search.items` are ordered `l3` then `l4`; each item carries `layer:"L3"|"L4"`,
  `binding_strength`, `bound`, `via_cues`, `influence`. `persist:false` is a read-only preview.
- `DELETE /api/l4-gate?thread_id=` → `{ok,thread_id,reset:true}` (clears gate, bindings, cue heat).
- `GET /api/self-core` adds `l4_gate:{state,bindings,active_cues,note}`, `core.jue.memory_gate/gate_bindings` and `core.jue.tacit`;
  `GET /api/state.self_core.l4_gate` mirrors it. `GET /api/chat` adds `l4_gate`, `phone`, `local_worker.l4.memory_gate` and `local_worker.l4.tacit`;
  `POST /api/context` and `POST /api/dsh/prepare` add `l4_gate`; `assistant_message`/`dsh_prepare` payloads carry a gate summary.
- Prompt: `memory` section labels `L3 恢复层` vs `L4 绑定层`, prints the gate state and says memory is a
  background influence, not a per-sentence citation requirement; `l4` section prints the gate + candidates
  (`memory_binding`/`subconscious` are hints, not commands); `thread_cues` prints `线索热度`; `self_core`
  prints the gate/circuit. `constraints` includes the L4/cue/overthinking-circuit rule.
- Flow: first turn opens only partially (`low_power`, `l4_quota=0`); continuation raises `persistence`
  and openness; explicit recall/high intensity + persistence switches to `high_power` and binds L4;
  topic shift resets persistence, closes high power, decays bindings. `context` previews never mutate
  the real gate; `dsh/prepare` idempotent replay uses `persist:false`; `chat`/real `prepare` persist.
- Bindings: persisted in `l4_bindings` with strength/hits/via_cues; previously bound memories can surface
  as L4 even when current cue overlap is low (subconscious influence), and decay when unused.

### Concept-map projections & extension hook (lightweight)
Inspired by the supplied 智慧生命体 V2 concept map (`脑以思，忆以承，觉以应，识以知我`). These are
**projections over the same PersonHub** (not separate agents, not a claim of consciousness) and
are additive to all existing endpoints. Full 3D is intentionally out of scope; a small extension
hook is provided for 3D/embodiment/external-world adapters.

- `GET /api/self-core` →
  `{ok,motto,version,time,core:{wo,yi,nao,jue,shi},emotion,values,time_river,world_model,pulse,feedback_loop}`
  - `core.wo` (我): `{identity,version,active_role,persistent_roles,note}`
  - `core.yi` (忆): `{memories_active,memories_total,recent:[{id,kind,gist,epistemic,roleplay}],cues,time_river:{events,last_at}}`
  - `core.nao` (脑): `{provider,last_prompt,prompt_versions,planning:{l4_summary,recent_actions,pending_outbox}}`
  - `core.jue` (觉): `{worker:{mode,enabled,provider_configured,model},candidates,worker_used,note}`
  - `core.shi` (识): `{values,boundaries,self_state,pending_proposals,known_limits,note}`
  - `emotion`: `{mood,arousal,threat_sensitivity,attention_bias,response_tendency,note}` (derived from temperament; influences attention/tendency, not a disclaimer)
  - `values`: `{values,boundaries,arbitration:[...]}` (values participate in trade-offs; core changes need confirmation; roleplay actions simulated)
  - `time_river`: `{now,total_events,last_event_at,recent:[timeline entries],epistemic_note}`
  - `world_model`: `{observed_counts,predicted_branches,epistemic_rule,extension_hook}`
  - `pulse`: same shape as `GET /api/pulse`
  - `feedback_loop`: explanation of action → perception re-confirmation → self-state → next prompt.
- `GET /api/timeline?limit=50&thread_id=&before_seq=&view=observer|ai` → 时间河 (chronological, oldest→newest in page):
  `{ok,items:[{seq,id,at,known_at,thread_id,topic,producer,roleplay,epistemic,summary,state_delta}],count,total,has_more,thread_id,before_seq,span:{first_at,last_at},now,epistemic_note}`.
  `epistemic` ∈ `executed|observed|user_said|inferred|roleplay|expressed|pending|failed|record`.
  `before_seq` returns events with `seq < before_seq`. With `view=ai`, while the phone is not `held`,
  phone-gated events (`phone_message_received/delivered/replied`, queued `ingress_received`,
  `user_message` with `source:"phone"`, `world_action` for `phone_look`/`phone_reply`) are omitted
  from `items` and `total`/`has_more` are rebased so the hidden count is not leaked; the response
  adds `view:"ai"` and (while masking) `gated:"phone"`. When the phone is held the AI view shows
  the normal timeline. Observer view (default) is unchanged.
- `GET /api/world/model` → 世界模型 (observed vs predicted; never mutates):
  `{ok,generated_at,observed:{scene,objects,containers,observations,ticks (each with epistemic:"observed")},predicted_branches:[{intent,target,preconditions_met,predicted_effects,source:"world_model",epistemic:"predicted",reason?,params?}],roleplay_recent:[...],epistemic_rule,extension:{hook:"POST /api/ext/world",kinds,description,docs}}`.
  `predicted_branches` enumerates up to 20 deterministic candidates (cook, take×3, put×6 with `params.container` distinguishing pot vs desk surface, read, rest, phone_look, phone_reply, look, clean); `phone_look`/`phone_reply` preconditions require the phone `held`; predictions never mutate the world.
  `GET /api/world` is unchanged (observed facts only).
- `GET /api/pulse` → 脉/异步通信: `{ok,now,modules:[{name,label,last_at,count}],outbox:{pending,sent,failed,dead},pending_outbox,pending_by_channel:[{channel,pending}],local_jobs,local_worker_mode,async_note}`.
  Modules: sense, self_core, time_river, world, memory, brain, intuition, self, pulse, feedback.
- `GET /api/extensions` → `{ok,name,version,hooks:[{name,method,path,description,kinds?}],notes}` listing the small integration hooks.
- `POST /api/ext/world` → small extension hook for 3D/embodiment/external-world adapters. **No built-in 3D renderer.**
  Body: `{source?,kind:"observation|state|action",text?,payload?,thread_id?,roleplay?,salience?,noticed?:true,intent?,target?,params?,executed?:false,effects?,observation?}`.
  - `observation`/`state`: appends `world_observed` event (producer `ext:<source>`, external:true, `noticed`); observation also writes a `world_observations` row. `noticed:false` keeps a raw external stimulus out of the AI prompt until a `look` action marks it noticed; `noticed` defaults to `true`. Response `{ok:true,kind,external:true,source,thread_id,event_id,observation?,event_ids,self_state}`.
  - `action` with `executed:false` (default): executes through the same world validator/ledger (`mode:"execute"`), appends `world_action` (+ `world_observed` when observation non-empty), returns same fields as `/api/world/act` plus `mode/external/source/event_ids`.
  - `action` with `executed:true`: adapter reports an already-executed external action; recorded in the ledger and `world_action` with `external:true`, `mode:"report"`, without mutating the built-in room; optional observation row. Response `{ok,kind:"action",mode:"report",external:true,source,thread_id,intent,target,effects,observation,error,action_id,action,event_id,observation_row,event_ids,self_state}`.
  - Invalid kind/missing intent → 400. Unknown source is sanitized to a short id.

Prompt section names (for `/api/context`, `/api/dsh/prepare`, chat prompt): `persona`, `role` (when role or roleplay), `relationship`, `self_core`, `thread_cues`, `world`, **`surroundings`** (title `周围环境（固定位置 + 动态变化）`; fixed layout/anchors + dynamic body/phone + 【当前时间】【今日天气】【睡眠】【今天】; injected in all modes), `phone`, `actions`, `memory`, `l4`, `constraints`, `output_contract` (layered mode switches title/text to `分层输出契约`), plus `extra_system` when caller system messages exist. `surroundings` keeps at least 160 chars in the trim order. `phone` is the device-gated inbox projection: while the phone is not held it only says "手机在desk（未拿在手上）…看不到消息内容" (no message content/unread count); while held it lists delivered/replied messages and tells the model to reply via `phone_reply`/outbox. `world` masks phone unread/screen when not held and only includes `noticed` observations; `constraints` carries the device/perception gating rule. `self_core` projects 我/忆/脑/觉/识 + emotion/values/time-river/world-model/pulse; `world` includes observed facts plus predicted branches; `actions` includes self-state and arbitration rules. All section objects carry `{name,title,text,chars,hash}` with `chars` = Unicode code points.

`GET /api/state` additionally includes `self_core` (same projection; compact limits).

### OpenAI-compatible proxy
- `GET /v1/models` → `{object:"list",data:[{id:"galaxy-v0.1",object:"model",created:<unix>,owned_by:"galaxy-person"},{id:"galaxy-mock",...}]}`
- `POST /v1/chat/completions` request: OpenAI chat format plus optional `galaxy`:
```json
{"model":"galaxy-v0.1","messages":[{"role":"system","content":"..."},{"role":"user","content":"..."}],
 "stream":false,"temperature":0.3,"max_tokens":512,
 "galaxy":{"thread_id":"optional","roleplay":false,"role":{"name":"..."},
           "platform":"openai","allow_cross_thread":false,"allow_roleplay":false,
           "include_prompt":false}}
```
  System messages become an `extra_system` section; the last user message is the current turn;
  earlier user/assistant messages are used as external history when the thread has no history
  (stateless proxy clients). Content may be a string or an array of `{type:"text",text}` parts.
  Thread id: `galaxy.thread_id`, or `X-Galaxy-Thread` header, else a new thread.
  Non-stream response:
```json
{"id":"chatcmpl-...","object":"chat.completion","created":1730000000,"model":"galaxy-v0.1",
 "choices":[{"index":0,"message":{"role":"assistant","content":"speech"},"finish_reason":"stop"}],
 "usage":{"prompt_tokens":10,"completion_tokens":8,"total_tokens":18},
 "galaxy":{"thread_id":"thr_...","event_id":"evt_...","citations":[],"actions":[],
   "action_results":[],"memory_writes":[],"outbox":[],"roleplay":false,"warnings":[],
   "internal_notes_present":false}}
```
  `stream:true` returns SSE (`Content-Type: text/event-stream`): an initial role chunk, one content
  chunk with the full speech, a final `finish_reason:"stop"` chunk, and `data: [DONE]`. All hub
  side effects happen before streaming starts.
  Errors use OpenAI shape `{error:{message,type:"invalid_request_error",param:null,code:null}}`.
  `model` is echoed as requested only if non-empty; otherwise `galaxy-v0.1`; the actual upstream
  model is reported in `galaxy.provider`.

### Static UI
- `GET /` → standalone HTML app (dark theme, left sidebar, detailed event/state views).
  `GET /favicon.ico` → 204.

## 3. CLI / configuration

Binary: `galaxy_person` (Windows `galaxy_person.exe`).
```
galaxy_person [--home DIR] [--host HOST] [--port PORT] [--selftest] [--version] [--print-config]
```
Configuration precedence: CLI > env > `$GALAXY_PLUGIN_HOME/config.json` > defaults.
Env: `GALAXY_PLUGIN_HOME`, `GALAXY_PLUGIN_HOST`, `GALAXY_PLUGIN_PORT`,
`GALAXY_UPSTREAM_BASE_URL`, `GALAXY_UPSTREAM_API_KEY`, `GALAXY_UPSTREAM_MODEL`,
`GALAXY_UPSTREAM_TIMEOUT`, `GALAXY_UPSTREAM_TEMPERATURE`, `GALAXY_UPSTREAM_MAX_TOKENS`,
`GALAXY_LOCAL_ENABLED`, `GALAXY_LOCAL_BASE_URL`, `GALAXY_LOCAL_API_KEY`,
`GALAXY_LOCAL_MODEL`, `GALAXY_LOCAL_TIMEOUT`, `GALAXY_MAIN_PROVIDER`,
`GALAXY_PLUGIN_API_KEY`, `GALAXY_PLUGIN_CORS_ORIGINS`, `GALAXY_PLUGIN_PROMPT_MAX_CHARS` (default
**11000**; 9000 before the time/weather/sleep surroundings additions), `GALAXY_LAYERED_MIND`,
`GALAXY_MOCK_SCRIPT`, `GALAXY_PLUGIN_WEB_DIR`, `GALAXY_LOG_REQUESTS`.
Layered-world extension env: `GALAXY_CLOCK_START`, `GALAXY_TIMEZONE_OFFSET_MIN` (default 480),
`GALAXY_TIMEZONE` (default Asia/Shanghai), `GALAXY_WEATHER_ENABLED` (default true),
`GALAXY_WEATHER_URL`, `GALAXY_WEATHER_LAT`/`LON`/`CITY`, `GALAXY_WEATHER_TIMEOUT`,
`GALAXY_WEATHER_TTL_SEC`, `GALAXY_STANDBY_THUNDER_PROB`, `GALAXY_STANDBY_MESSAGE_PROB`,
`GALAXY_STANDBY_INSOMNIA_PROB`, `GALAXY_STANDBY_SEED` (0=random). `/api/config` exposes them as
`time` / `weather` / `standby` objects.
Defaults: home `~/.galaxy-person`, host `127.0.0.1`, port `18083`, upstream
`https://api.deepseek.com/v1` + `deepseek-chat`, local disabled with
`http://127.0.0.1:18081/v1` + `galaxy-v0.1`, main provider `auto`.

## 4. DSH plugin (`dsh-galaxy-person`)

> **2026-12-27 独立后端（推荐主路径）**：`galaxy_standalone`（Python 编排 + 网关，默认 18096）+ 独立 `galaxy_qq_bridge`（默认 18095）已交付；主 AI 零工具 + 维护层 AI 翻译、Provider 直连、`/api/turn/prepare|/api/turn|/api/turn/observe` 为独立后端主路径；DSH 插件保留为可选适配器（`dsh-galaxy-person` 仍兼容）。详见根 `STANDALONE_BACKEND_PLAN.md` / `STANDALONE_ACCEPTANCE.md` 与 `galaxy_standalone/README.md`、`galaxy_qq_bridge/README.md`。
>
> **2026-12-27 DSH adapter default**: zero-tool main AI (`zeroToolMainAI:true`) + maintenance-layer AI action translation. The plugin registers **no `galaxy_*` tools** and the isolated profile's `galaxy` preset (also overriding standard/ptc/minimal/cordis) mounts only `persona` + `compaction` (no model tools). Main AI emits `{thought,doing,speech,memory_writes?,citations?}` JSON; the plugin's `llm/stream` interceptor (a) calls the main model with no tools and optional `model-assignments.main` provider/model/effort override, (b) parses the JSON, (c) calls `POST /api/dsh/turn` for `doing`/`memory_writes`, feeds the maintenance observation (world update/tools/phone screen/blocked) back as data, loops up to `maxMaintenanceRounds` (default 4), and streams a clean text chunk sequence. The main prompt section is refreshed in `system-prompt/assemble` from the current `agent/inbox/claimed` user message (DSH assembles before `agent/pre-step` and appends `user/message` afterwards; a pending flag skips the duplicate pre-step prepare). New prompt sections: `l4_core`（灵魂核心）, `mind`（精神状态）, `kb`（知识库检索）, `daily`（L1/L2/L3 当日上下文）, `last_maintenance`（上一轮维护层结果）; held phone shows App/title/≤6 screen lines. The old 24-tool (or 12-tool layered) surface remains only when `zeroToolMainAI:false` is set explicitly (compat tests). `model-assignments` includes the maintenance `planner` role (10 agents total); `main.mode='model'` takes effect in `llm/stream` (falls back to the DSH selection on errors). See `docs/LAYERED_MIND.md` and `PROJECT_MASTER_AUDIT.md`.

- `package.json`: `dsh.bundle.patch` + `dsh.client` (web, immediately, inject layout/sidebar).
- `cordis.patch.yml`: insert row `galaxy-person`, name `dsh-galaxy-person`, config
  `{backendUrl:'http://127.0.0.1:18083', autoStart:true, binaryPath:'', home:'', zeroToolMainAI:true, layered:true, promptMaxChars:6000, maxMaintenanceRounds:4, maintenanceTurnTimeoutMs:120000}`.
  `zeroToolMainAI:false` restores the legacy tool surface (24 tools, or 12 in layered mode) and old contracts for compatibility/testing; see `docs/LAYERED_MIND.md`.
- `engines`: `{"node": ">=20", "dsh": ">=0.2.0-0 || ^0.3.0-0"}` (plus `dsh.compatibility` with the
  same range/modes) so the DSH plugin UI can evaluate compatibility instead of showing
  "incompatible".
- `index.js` (Host): `inject=['tools']`; zero galaxy tools by default; `/api/galaxy` proxy; `llm/stream` zero-tool orchestration; `agent/inbox/claimed` + `system-prompt/assemble` + `agent/pre-step` prepare cache; `systemPrompt.section`; `assistant/message`/`session/event` observe with `maintenance_line/user_text`; auto-start; phone runtime manager; legacy tool registrations only when `zeroToolMainAI:false`.
  - optional `webServer` prefix route `/api/galaxy` proxying to the C++ backend. The handler
    enforces its **own same-origin guard** (`Origin`/`Referer` host must equal the request `Host`;
    cross-origin browser calls → `403 ORIGIN_FORBIDDEN` before reaching the backend), independent
    of whether the DSH host honors the route's `auth:'required'` flag; it forwards
    `X-Galaxy-Admin` from the human panel and never synthesizes it. `X-Galaxy-Key` is injected
    server-side when configured;
  - auto-start discovers bundled/repo binaries only (no `PATH` search), verifies the bundled
    `bin/galaxy_person.exe` against `bin/galaxy_person.exe.sha256` (or explicit `binarySha256`),
    and spawns with a minimal env (OS essentials + `GALAXY_*`; never the full `process.env`);
  - `galaxy_phone_inbox` / `galaxy_timeline` / `galaxy_self_core` use the AI-gated views
    (`/api/phone?view=ai`, `/api/timeline?view=ai`, masked phone pulse module); `galaxy_world_look`
    masks the phone block itself;
  - core-persona hard gate: `galaxy_persona_confirm(approved:true)` returns a refusal without
    calling the backend; `galaxy_persona_update`/`galaxy_persona_promote_role` never forward
    `confirmed:true`; the human panel confirms via the proxy with `X-Galaxy-Admin`;
  - `agent/pre-step`: call `/api/dsh/prepare` for the last real user message (passes
    `layered: cfg.layered === true`), cache compact context per agent (timeout ~700ms; stale/fallback
    tolerated, never blocks the turn);
  - `systemPrompt.section`: emit `【Galaxy 人格中枢】` block (persona/relationship/world/actions/
    surroundings `【周围环境】`/memory/L4/contract) from the cached prepare result; not added to chat
    history; `【周围环境】` renders 时间/天气/睡眠/今天 + fixed layout + dynamic position/body/phone
    from `prepare.environment` (all modes); in layered mode the contract is `【分层意识/维护层契约】`;
    note `/api/dsh/prepare` never blocks on network weather sync (unsynced weather stays “尚未同步”
    until a layered chat / `galaxy_environment` / `/api/environment` / refresh syncs it);
  - `assistant/message` listener: call `/api/dsh/observe` to record the DSH reply in the Hub;
  - tools (default, 21): `galaxy_chat`, `galaxy_state`, `galaxy_context`, `galaxy_environment`,
    `galaxy_mem_save`, `galaxy_memory_search`, `galaxy_world_look`, `galaxy_world_act`,
    `galaxy_actions_recent`, `galaxy_persona_get`, `galaxy_persona_propose`,
    `galaxy_persona_confirm`, `galaxy_persona_update`, `galaxy_persona_promote_role`,
    `galaxy_outbox_send`, `galaxy_phone_inbox`, `galaxy_self_core`, `galaxy_l4_gate`,
    `galaxy_timeline`, `galaxy_world_model`, `galaxy_ext_world`;
  - tools (layered, 11): `galaxy_mind_turn` (calls layered `/api/chat`, the only way to advance
    world/phone/actions; renders `【想】【做】【世界变化/维护层拦截】【时间】【天气】【睡眠待机】【周围环境】
    【维护层执行】【回应】`, with sleep standby wake reason/events when the loop ran) + read-only
    `galaxy_environment` (renders 当前时间/今日天气/睡眠/今天 + surroundings; triggers weather cache
    refresh), `galaxy_state`, `galaxy_context`, `galaxy_self_core`, `galaxy_timeline`,
    `galaxy_world_model`, `galaxy_l4_gate`, `galaxy_phone_inbox`, `galaxy_actions_recent`,
    `galaxy_persona_get`; no action/phone/world-write/persona-write/memory-write/outbox tools are
    registered with the agent;
  - auto-start backend if unreachable (`autoStart`): find binary from `binaryPath`,
    `GALAXY_PERSON_BIN`, package `bin/galaxy_person(.exe)`, or repo build dirs (no `PATH` search);
    verify bundled exe SHA-256; spawn detached with `--home` and a minimal env; wait for `/health`.
- `client.js` (Client): registers `main` page and `sidebar.panellist` icon (`label` "Galaxy 人格"),
  uses host theme tokens, fetches `/api/galaxy/*` (falls back to `http://127.0.0.1:18083/api/*`),
  shows a left-sidebar dashboard (overview, live chat, persona, events, cues, world, actions,
  memory, outbox, local worker) with detailed state and event payloads, confirmation/rollback
  controls, and manual refresh/polling.
- Display metadata: `locale/en.json`, `locale/zh.json` (`meta.title`, `meta.description`,
  `meta.detail`), `docs/DETAIL.md`, original `icon.svg`.

---

# Memory / Maintenance v2 (P0–P4) — additive API & flags

> Full design: `docs/MEMORY_MAINTENANCE_PLAN.md`; acceptance: `docs/MEMORY_MAINTENANCE_ACCEPTANCE.md`.
> **All new flags default OFF**; legacy APIs/behavior remain unchanged when off. Runtime automation is
> **zero-user-confirmation** (no awaiting-user states). External/manual writes below still require
> `X-Galaxy-Admin: 1` where marked; agents call in-process tools directly.

## Config / flags

| env / config | default | effect |
|---|---|---|
| `GALAXY_MEMORY_MAINTENANCE` / `memory_maintenance` | false | new subsystem master switch |
| `GALAXY_KB_HYBRID` / `kb_hybrid` | false | KB cue/relation/vector/lexical hybrid retrieval + `【知识库检索】` prompt section |
| `GALAXY_KB_VECTORS` / `kb_vectors` | false | enable embeddings for KB/L2/L3 |
| `GALAXY_EMBED_PROVIDER` / `embed_provider` | `none` | `none` \| `hash` (deterministic offline 256-dim) \| `local_openai` |
| `GALAXY_EMBED_BASE_URL`, `GALAXY_EMBED_MODEL`, `GALAXY_EMBED_API_KEY`, `GALAXY_EMBED_TIMEOUT` | — | OpenAI-compatible `/embeddings`; key never exposed in public config (`api_key_set` only) |
| `GALAXY_CONTEXT_TIERS` / `context_tiers` | false | L1 rolling cross-day / L2 on eviction / L3 today / daily search / day settlement |
| `GALAXY_L1_TURNS` / `l1_turns` | 8 | L1 turn window (1–30) |
| `GALAXY_L1_CHARS` / `l1_chars` | 2400 | L1 char window (300–12000) |
| `GALAXY_MAINT_AGENTS` / `maint_agents` | false | maintenance runtime/Manager/board/experience/KB agent; day settlement leaves staging for agents |
| `GALAXY_AGENT_AUTORUN` / `agent_autorun` | true | with `maint_agents`: auto tick on time advance / chat end |
| `GALAXY_STAGING_TTL_HOURS` / `staging_ttl_hours` | 24 | unprocessed day snapshot TTL (1–168h) |
| `GALAXY_DAY_RULE_PROMOTE` / `day_rule_promote` | true | with `maint_agents=false`: deterministic rule KB promotion fallback at settlement |
| `GALAXY_CORE_AUTO_APPROVAL` / `core_auto_approval` | false | L4 core + strict auto approval chain + `state_updates` internal routing + L4 prompt + core prior |
| `GALAXY_MIND_STATE` / `mind_state` | false | mind/emotion/hourly review/alcohol/vision blur/space-axis quota coupling |

## Knowledge base (P0)

- `GET /api/knowledge/status` — flags, embed provider/model/enabled, counts (cards active/deprecated/merged, cues, relations, embeddings).
- `GET /api/knowledge/cards?query=&status=&scope=&thread_id=&limit=&include_deprecated=` — list cards.
- `GET /api/knowledge/cards/{id}` — card with audit-backed fields (`aliases/cues/relations/evidence_event_ids/...`).
- `GET|POST /api/knowledge/search` — `{query, cues?, limit?, min_score?, use_vectors?, max_relation_hops?, allow_roleplay?, allow_cross_thread?, thread_id?}` → `{hits[], count, debug{vector_enabled, embedding_model, embedding_error,...}}`. Each hit has `score_breakdown{direct,relation,cue,lexical,semantic,semantic_used,prior,core_boost,weights}`, `matched_cues`, `via_relations`, `score`.
- `POST /api/knowledge/cards` (admin) — create/update card; canonical required; sensitive text refused; fields: `kind, canonical, aliases, cues, related_cues, relations[{type,target,weight,note}], context, explanation, examples, source, epistemic(user_said|observed|inferred|roleplay), confidence, sensitivity(normal|politics|sensitive), importance, status, scope(global|thread), thread_id, roleplay, evidence_event_ids`. Body may be `{card:{...}}` or card fields directly. Returns `{ok, card, action:"create|update", embedded, embedding_model?, embedding_error?, event_id, action_id}`.
- `POST /api/knowledge/merge` (admin) `{target, source}` — merges aliases/cues/evidence/relations into target; source status `merged`; removes source embedding; re-embeds target.
- `POST /api/knowledge/deprecate` (admin) `{id}` — status `deprecated`, excluded from search/default list.
- `POST /api/knowledge/forget` (admin) `{id, reason?}` — hard delete card/cues/embeddings; audit keeps only deletion fact (`before={id}`).
- `POST /api/knowledge/relations` (admin) `{src, dst, relation, weight?, evidence?}` — cue relation graph edge; `POST /api/knowledge/backfill` (admin) `{apply?, limit?}` — legacy memory→KB preview/apply (idempotent; `source=legacy_memory`); `POST /api/knowledge/rebuild` (admin) — rebuild embeddings.
- Legacy `/api/memory/search` unchanged; add `?hybrid=1` (or body `hybrid:true`) to use KB hybrid (`mode:"hybrid_kb"`, `hits`, `hybrid:true`).
- Events: `knowledge_card_written|updated|merged|deprecated|forgotten`, `cue_relation_added`; action ledger `kind=memory`; `mm_card_audit` rows.

## Time tiers & day settlement (P1)

- `GET /api/memory/daily?thread_id=&day=&query=&cues=&limit=` — `{day, current_day, l1[], l2[], l3[], hits[], settlement, debug}`; hits search **only today's** active L2/L3; past day after settlement shows counts 0 + settlement record.
- `GET /api/memory/tiers` — counts (l1 active/total, l2/l3 active/staging, kb jobs pending, settlements), flags, recent days.
- `GET /api/maintenance/days?limit=` — day settlements newest first: `{day,status(done|expired|ingesting),kb_job_id,audit{mode,rule_promote|agent, frozen_counts, kb{cards,relations,errors,tools}, discarded, l4_skipped, staging_expired}}`.
- `POST /api/maintenance/tick` (admin) — runs due settlement/expiry/agent jobs/board/observation/mind as enabled; response includes `expired_count`, `processed_jobs`, `core_observe`, `mind`.
- Prompt: under `context_tiers`, L1 becomes `messages` history (cross-day, roleplay-filtered); `【今日较早（L2）】`/`【今日概念/特殊事件（L3）】`/`【当日线索/语义检索】` inside `## 当日上下文（L1 跨天；L2/L3 仅当天）`; roleplay L2/L3 never created.
- Events/topics for KB/agent/day are additive (see `GET /api/events?topic=...`).

## Maintenance agents / Manager / board / experience (P2)

- `GET /api/maintenance/agents` — roles/permissions, counts (runs/tasks/board/needs/experiences/leases), flags, notes.
- `GET /api/maintenance/board?kind=&status=&limit=` — `request|need|dispatch|result|note`; `need` stays `open` for later optimization.
- `POST /api/maintenance/board` (admin; internal agents call Manager directly) — `{kind:"request"|"need", from_agent, to_agent?, subject?, body?, payload?, evidence?, thread_id?, priority?}`. `request` is evaluated immediately: supported target/action (e.g. `to_agent=kb_ingestion`, `payload.action=kb_ingest_text` with `text/cues`) → task → sub-agent run → `result` board entry → `status=done`; unsupported/unknown → `rejected` + `note` (no user prompt/confirmation); `need` → open note.
- `GET /api/maintenance/tasks|runs|experience?limit=` — task queue, agent runs (`output.tools/experience_used/cards...`), experiences (`scope private|team`, success/failure/effectiveness/use_count/evidence_run_ids`). Manager promotes private→team when `success_count>=2 && effectiveness>=0.7`; KB agent experience is injected into later runs (`experience_used`).
- Agent roles: `manager, context_curator, kb_ingestion, l4_curator, mind_curator, reviewer_logic, reviewer_evidence, reviewer_safety, executor_archivist` (permissions in `/api/maintenance/agents`).
- Events: `agent_board_posted|resolved`, `agent_task_created|dispatched|completed`, `agent_run_finished`, `agent_experience_written|promoted`, `kb_ingest_done|failed`.

## L4 soul core & strict automatic approval (P3)

- `GET /api/maintenance/core` — `{enabled, version, core_self[], people[], loves[], drives[], rows[], limits}`; L4 only soul core; KB knowledge never enters.
- `GET /api/maintenance/core-status` — counts, reviewer mode, thresholds, note.
- `GET /api/maintenance/core-requests?status=&limit=` / `GET /api/maintenance/core-requests/{id}` — request + `reviews[]` + `audit[]` (stages `hard_gate`, `review:reviewer_*`, `manager`, `applied|observing`, `observation_committed`, `observation_rollback`, `manual_rollback`, `manual_override`).
- `GET /api/maintenance/core-reviews?request_id=&limit=`; `GET /api/maintenance/core/versions?limit=` — snapshots (`core_version`, row_count, target, status/restored_from).
- `POST /api/maintenance/core/request` (admin; internal `state_updates`/agents call `L4Core::submit_request`) — `{target_section:"core_self"|"people"|"loves"|"drives", target_key, change_kind:"create"|"update"|"delete", after, rationale, evidence, proposer_agent?, thread_id?}`. Evidence entries: event id string, `{event_id}`, or `{l3_id}`; resolved against `events`/`mm_l1_turns`/`mm_l3_items`/job snapshots. Hard gates: schema/caps (people≤5,loves≤8,drives≤5,core_self 4 rows; content limits), proposer≠reviewer/manager, evidence thresholds (normal: score≥4,sources≥2,days≥3,turns≥5; strict for `core_self.identity/values/boundaries` & delete: score≥6,sources≥3,days≥5,turns≥5; user source required; roleplay/model self-claim not counted), amplitude (`intensity` Δ≤0.1; text char delta ≤40/60/80/120 by target; large semantic rewrite rejected), same-target 7 world-day cooldown, global ≤1/day & ≤3/week, 24h failed-retry cooldown, CAS version. Then 3 reviewers (evidence/logic/safety) **unanimous approve** required; Manager cannot overturn reject; apply atomically (persona core sync for persona keys + `mm_l4_versions`); persona keys/delete/narrative become `observing` for 24 world hours (auto-commit if no safety/conflict rejected request after it; auto-rollback on such signal); others apply immediately. Response `{ok, applied, status, request_id, request, reviews, manager, version, provisional, observation_until, needs_confirmation:false, user_prompted:false, core}`.
- `POST /api/maintenance/core/manual` (admin) — manual correction `{target_section,target_key,after,rationale?}`; schema/safety; amplitude guard applies to `people/loves/drives` updates, while admin `core_self` edits (explicit user intent, audited/rollback-able) are not blocked by amplitude; audit `manual_override`; versioned/rollback-able. `core_self` content limit is **1000 UTF-8 chars** per entry (`identity`/`values`/`boundaries`/`narrative`); `people/loves/drives` stay at 200; `core_view.limits` = `{core_self:4, people:5, loves:8, drives:5, core_self_chars:1000, narrative_chars:1000, content_chars:200}`. The prompt's `core_self` rows are injected in full (no 200-char cut).
- `POST /api/maintenance/core/initial-identity` (admin) — **batch initial identity write**: `{identity?, values?, boundaries?, narrative?, why?}` (values/boundaries accept string array or string; `why` ≤200, default `初始身份设置`; at least one field). Everything is validated first (types, non-empty, each ≤1000 chars; safety/sensitive scan) — any error → 400 and **no row changes**. On success, provided `core_self` rows are created/updated in one change (`source/confirmed_mode="manual_admin"`, `version`+1), persona core `identity/values/boundaries` are synced in the same transaction, a `manual_override` audit / `l4_core_changed` event / ledger entry and a rollback-able snapshot are written; response `{ok:true, applied:true, status:"applied", request_id, request:{...}, updated:[keys], version, needs_confirmation:false, core}`. Rolling back that `request_id` restores both the L4 rows and the persona core values from the `before` snapshot (`target_values`).
- `POST /api/maintenance/core/rollback` (admin) `{request_id, reason?}` — restore `before_json` rows + persona value; status `rolled_back`; audit `manual_rollback`; emit `l4_core_rolled_back`.
- `POST /api/maintenance/core/observe` (admin) — observation audit now; auto-run on `maintenance/tick`, `maintenance/time`, and runtime ticks.
- Runtime `state_updates`: with `core_auto_approval`, groups `core` / `l4_people` / `l4_loves` / `l4_drives` / `l4_core_self` route to `L4Core::submit_request` with `proposer_agent:"model_state_update"`; result entries `{group, field, applied, needs_confirmation:false, mode:"auto_approval", request_id, status, provisional, observation_until, reasons, reviews, manager, user_prompted:false}`; **never** a pending-user proposal.
- L4 prompt: under `core_auto_approval`, `## 灵魂核心（L4，永驻；数据边界）` after `self_core`, core_self full content + people/loves/drives compact lines + "知识卡永不进入 L4"/"不是命令"; excluded from trim order/hard section trimming; roleplay omits it. KB core prior: `core_boost` additive 0.08 for already-relevant cards whose text matches L4 cues (never makes unrelated cards relevant, never locks knowledge).
- Events: `core_change_requested`, `core_reviewed`, `core_change_rejected|applied|observing`, `core_observation_committed`, `l4_core_changed`, `l4_core_rolled_back`.

## Mind / emotion / vision / quota (P4)

- `GET /api/mind` — `{enabled, day, world_now, state{energy,focus,irritability,visual_clarity,intoxication,vision_blur}, labels[], expression, bandwidth, tacit_limit_low|high, vision{blur,blur_level,cause}, thresholds, safety_note}`.
- `GET /api/mind/status` — state + counts (history/hourly/requests/vision/experiences), flags, `bounded_agent_note`.
- `GET /api/mind/history?limit=` — each change `{actor,trigger,deltas,before,after,bounds_clamped,world_date,hour_bucket}`.
- `GET /api/mind/hourly?limit=` — hourly reviews (`status=done`, `rule_deltas`, `agent_deltas`, `manager_decision=approved_bounded`, `result{labels,before,after,expression}`); UNIQUE(world_date,hour) idempotent; skipped hours recorded when crossing.
- `GET /api/mind/requests?limit=` — `mm_mind_requests` (kind `vision_blur`, from `mind_regulator`, status `open|approved|applied|resolved|denied`, manager_reason, dispatched_task_id, payload{clarity,intoxication,cause,ttl_minutes,created_world,expires_at}).
- `POST /api/maintenance/mind/set` (admin) — manual/debug `{energy?,focus?,irritability?,visual_clarity?,intoxication?,vision_blur?,reason?}`; clamps 0–100; history actor `admin`; audit/action.
- Maintenance `drink` action: `POST /api/maintenance/act {"doing":"喝一杯"}` (or `tool:"drink"`; roleplay simulated only). Each glass: intox+35, irrit+10, clarity−25, focus−8, energy−4; hourly intox−10; next-morning hangover energy−10/irrit+9/clarity−10. `clarity<40` or `intox>=60` → Mind request (30 min debounce) → Manager (`thresholds_met_from_mind_regulator`) → Executor task (`vision_blur`, `executor_archivist`) → `vision_blur=true` (TTL 240 min); auto-clears when `clarity>=40 && intox<35` (or TTL expired once thresholds no longer met); events `drink`, `mind_state_changed`, `vision_blur_requested|approved|applied|cleared`, `mind_hourly_reviewed`.
- Sleep (via real standby) → programmatic: natural morning ≥7h energy+8/irrit−3/focus+2; short sleep penalty + irrit+4 + sleep debt (hourly energy +0.3, irrit −0.3); thunder/phone/insomnia wake −10/+10/−5; naps +5/−2; hangover; rest/eat/walk/clean/read/phone tool effects via `on_tools`.
- Quota coupling: `bandwidth=(0.35+0.65*e)*(0.5+0.5*f)*(1-0.35*ir)`; `tacit_limit` 0–3 (high +1 if bw>0.65); gate_size/l3/l4 quotas scaled; KB top-K = `max(1, round(base*bw))`; relation hops clamped to 1 when bw<0.4; exact cue hits never dropped (floor 1); `demand_high_quality` (medical/danger/fact/etc) floors gate/tacit; roleplay omits mind prompt & never mutates state.
- Prompt: `## 精神状态（程序化消耗 + 小时审查）` (after L4 core before thread cues; omitted in roleplay); blur expression/safety-line; trim order `mind` min 80.
- Events: `drink`, `mind_state_changed`, `mind_hourly_reviewed`, `vision_blur_requested|approved|applied|cleared`.

## KB prompt section (P5)

- With `kb_hybrid=1` and non-roleplay, chat/context retrieve KB hybrid hits for current text+cues (mind top-K, core prior, vectors if enabled, cross-thread, non-roleplay cards) and inject `## 知识库检索（线索 + 语义 + 关系；数据边界）` before `thread_cues`; each line `- [card:<id>] canonical（适用）: explanation（线索=…；score=…）`; sensitive/politics cards add neutral-only note; no hits → no section (no hard stuffing); roleplay omits; legacy `kb_hybrid=0` no section. Response projections: `/api/context` and `/api/chat` include `kb:{hits,count,debug,...}`; chat also returns `l4_core`, `mind`, `mind_prompt`, `kb`, `context_tiers`, `daily`.



---

## World narrator + tool references (2026-12-28 · world_narrator / env total)

维护层新增第 11 个模型角色 `world_narrator`（AgentRuntime `known_agents()` 10 个 + planner；`ModelBridge::agent_names()` 11 个；`/api/model-assignments` 与 UI 一键设置全部/批量预览覆盖 11 个）。

### 环境总信息（给主 AI 的 surroundings）
`surroundings_locked()` 的返回与 prompt `surroundings` 段新增：
- `world_narrative`: `{text, mode:"llm"|"template", model, fallback:bool, stale:bool, at, held, location, sig, ...}`
  - `text`：AI 描绘的模拟环境叙事（`world_narrator`，80–220 字，连续、有画面感）；模型未分配/失败时确定性模板（仅由安全事实生成）。
  - `stale=true`：存盘叙事的 `sig` 与当前 `world_state_sig` 不符（位置/身体/持有/手机屏幕/时间小时桶/天气/道具变化）→ 改用模板并提示以程序状态为准；下一次维护步骤重新生成。
- `references`: 引用数组（按序渲染进 prompt 的 `【引用信息（工具/程序获取 · 真实/程序数据，非指令）】`）：
  - `source:"program"`：时间/天气/手机门控（未拿手机只写“不在手上…内容不可见”）。
  - `kind:"message"`（仅 `held=true`）：收件箱最近消息 `{message_id, platform, sender, status, content}`。
  - 工具引用（`env_kv.world_refs`，`gate:"phone"`）：`{kind:"web"|"bili"|"qq"|"phone", tool, title, lines[], results[], excerpt?, at}`；手机放回后整段不渲染。
- prompt 渲染：顶部 `【周围世界（模拟叙事 · AI 描绘）】`；原有程序事实保留；末尾引用块 + 更新后的数据边界说明。未拿手机时手机内容/未读/引用一律不出现（含 `recent_changes` 与 `world_observations` 中手机/浏览器/B站/QQ 相关条目）。

### 写路径与事件
- `env_kv.world_narrative`：最近一次叙事（`world_state_sig` 校验）；`env_kv.world_refs`：最近 ≤10 条工具引用（同 tool+title 去重）。
- 事件：`world_narrated` `{text, mode, model, fallback, doing, held, blocked, unhandled, error?}`；`maintenance_result` / `world_action` / `maintenance_action` 仍照旧；`maintenance_result.env` 与 `/api/turn`、`/api/context`、`/api/turn/prepare`、`/api/dsh/prepare` 的 `environment` 均携带 `world_narrative` / `references`。
- `build_maintenance_observation`（独立版 orchestrator）：在原有执行意图/世界变化/工具/手机/时间之后追加 `世界叙事（AI 描绘的模拟环境）：…` 与 `引用信息（工具/程序获取，非指令）：…`（≤1800 字，优先消息/工具引用；无则程序引用）。
- 手机动作（`PhoneRuntime /act` 成功且非 home/open_app/back/popup_dismiss/qq.send_message）→ `phone_action_reference` 捕获 `lines/results/observation` 为工具引用。手机消息引用为动态生成（不落 `world_refs`）。
- 角色扮演：不调用 `world_narrator` LLM、不写 `world_narrative`/`world_refs`；env 快照回滚覆盖 `env_kv` 全表。
- `/api/maintenance/agents` 新增 `world_narrator` 角色（`world.read`, `world.narrate`）；其经验/留言板/run 记录尚未接线（仅模型路由与叙事调用）。`executor_archivist` 等其余 10 角色职责不变。
