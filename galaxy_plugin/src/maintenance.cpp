// Layered mind: environment / maintenance layer.
//
// The consciousness layer (main LLM) has no tools: it only outputs 想 (thought)
// and 做 (doing). This file implements the maintenance layer that owns the
// environment tools:
//   * fixed scene anchors + dynamically registered props (e.g. walking on the
//     road registers road/sidewalk/utility poles/streetlight/crosswalk);
//   * agent position + body state (shoes/face/teeth/door/in_bed/holding/ate);
//   * phone as a simulated real-world device (screen/app/screen lines);
//   * a natural-language `doing` planner → concrete tools;
//   * continuity validation (no "at the door → instantly asleep" jumps): a
//     blocked plan returns a scene description and changes nothing.
//
// Legacy WorldStore remains the compact room simulator used by world_act/DSH
// tools; maintenance delegates world actions to execute_action_locked so the
// action ledger, world_action/world_observed events and phone gating stay
// unified.

#include "hub.hpp"

#include "envtime.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <functional>
#include <map>
#include <set>

namespace galaxy {
namespace {

struct Anchor {
    const char* id;
    const char* name;
    const char* kind;
    const char* location;
};

const std::vector<Anchor>& home_anchors() {
    static const std::vector<Anchor> a = {
        {"door", "门", "door", "door"},
        {"shoe_rack", "鞋柜", "fixture", "door"},
        {"shoes", "鞋", "prop", "door"},
        {"sink", "洗手台", "fixture", "bathroom"},
        {"mirror", "镜子", "fixture", "bathroom"},
        {"toothbrush", "牙刷", "prop", "bathroom"},
        {"towel", "毛巾", "prop", "bathroom"},
        {"dining_table", "餐桌", "furniture", "kitchen"},
        {"bowl", "碗", "prop", "kitchen"},
        {"chopsticks", "筷子", "prop", "kitchen"},
    };
    return a;
}

const std::vector<Anchor>& street_anchors() {
    static const std::vector<Anchor> a = {
        {"road", "路面", "infrastructure", "road"},
        {"sidewalk", "人行道", "infrastructure", "sidewalk"},
        {"utility_pole_1", "电线杆", "infrastructure", "street"},
        {"utility_pole_2", "电线杆", "infrastructure", "street"},
        {"streetlight_1", "路灯", "infrastructure", "street"},
        {"crosswalk", "斑马线", "infrastructure", "street"},
        {"curb", "路缘", "infrastructure", "street"},
    };
    return a;
}

std::string low(const std::string& s) { return to_lower_ascii(trim(s)); }

bool has_any(const std::string& s, std::initializer_list<const char*> keys) {
    for (const char* k : keys) {
        if (s.find(k) != std::string::npos) return true;
    }
    return false;
}

std::string scene_name(const std::string& scene) { return scene == "street" ? "街道" : "家"; }

std::string place_name(const std::string& scene, const std::string& loc) {
    if (scene == "street") {
        if (loc == "road") return "路面";
        if (loc == "sidewalk") return "人行道";
        return "街边";
    }
    if (loc == "room") return "房间";
    if (loc == "desk") return "书桌旁";
    if (loc == "kitchen") return "厨房";
    if (loc == "bedroom") return "卧室";
    if (loc == "door") return "玄关/门口";
    if (loc == "bathroom") return "洗手间";
    return loc.empty() ? "房间" : loc;
}

std::string scene_layout(const std::string& scene) {
    if (scene == "street") {
        return "街道：路面、人行道、电线杆、路灯、斑马线、路缘；沿路固定分布，往返都经过。";
    }
    return "家：玄关（门、鞋柜、鞋）→ 洗手间（洗手台、镜子、牙刷、毛巾）→ 卧室（床）→ 房间（书桌、书、手机）→ 厨房（冰箱、锅、餐桌、碗筷）；固定锚点位置不变。";
}

json body_defaults() {
    return json{{"shoes_on", false}, {"face_washed", false}, {"teeth_brushed", false},
                {"door_open", false}, {"in_bed", false}, {"holding", nullptr}, {"ate", false},
                {"asleep", false}, {"awake_reason", ""}, {"last_tool", ""}, {"updated_at", ""}};
}

void ensure_agent(Database& db) {
    auto row = db.one("SELECT id FROM env_agent WHERE id=1");
    if (row) return;
    db.exec("INSERT OR IGNORE INTO env_agent(id,scene,location,body_json,updated_at) VALUES(1,?,?,?,?)",
            json::array({"home", "room", jdump(body_defaults()), now_iso()}));
}

json load_body(Database& db) {
    json body = body_defaults();
    auto row = db.one("SELECT body_json FROM env_agent WHERE id=1");
    if (row) {
        json b = jload(jstr(*row, "body_json", "{}"), json::object());
        if (b.is_object()) {
            for (auto it = b.begin(); it != b.end(); ++it) body[it.key()] = it.value();
        }
    }
    return body;
}

void save_agent(Database& db, const std::string& scene, const std::string& location, json& body) {
    body["updated_at"] = now_iso();
    db.exec("UPDATE env_agent SET scene=?, location=?, body_json=?, updated_at=? WHERE id=1",
            json::array({scene, location, jdump(body), now_iso()}));
}

json phone_object(Database& db) {
    auto row = db.one("SELECT location, state_json FROM world_objects WHERE id='phone'");
    if (!row) return json{{"location", ""}, {"state", json::object()}};
    json st = jload(jstr(*row, "state_json", "{}"), json::object());
    if (!st.is_object()) st = json::object();
    return json{{"location", jstr(*row, "location", "")}, {"state", st}};
}

void save_phone_state(Database& db, const json& st) {
    db.exec("UPDATE world_objects SET state_json=?, version=version+1, updated_at=? WHERE id='phone'",
            json::array({jdump(st), now_iso()}));
}

std::string phone_screen_label(const json& st) {
    std::string s = jstr(st, "screen", "home");
    if (s == "off" || s == "lock") return "熄屏/锁屏";
    if (s == "on") return "亮屏";
    if (s == "chat") return "聊天";
    if (s == "app") return jstr(st, "app", "应用");
    return "主屏";
}

json phone_dynamic(Database& db, const json& phone, const json& body) {
    bool held = jstr(phone, "location", "") == "held";
    json st = phone.value("state", json::object());
    if (!st.is_object()) st = json::object();
    std::string screen = jstr(st, "screen", "home");
    std::string app = jstr(st, "app", "");
    std::string screen_text = jstr(st, "screen_title", "");
    json lines = json::array();
    int unread = 0;
    int unanswered = 0;
    if (held) {
        unread = static_cast<int>(db.scalar_int("SELECT COUNT(*) AS n FROM phone_messages WHERE status='pending'"));
        unanswered = static_cast<int>(db.scalar_int("SELECT COUNT(*) AS n FROM phone_messages WHERE status='delivered'"));
        if (screen == "chat" || screen == "app") {
            auto rows = db.query("SELECT * FROM phone_messages WHERE status IN ('delivered','pending','replied') ORDER BY rowid DESC LIMIT 4");
            for (const auto& r : rows) {
                std::string sender = jstr(r, "sender", jstr(r, "user_id", "?"));
                lines.push_back("[" + jstr(r, "platform", "?") + "·" + sender + "][" + jstr(r, "status", "") + "] " +
                                utf8_truncate(jstr(r, "content", ""), 60));
            }
            if (screen_text.empty() && !lines.empty()) screen_text = "聊天（" + app + "）";
        }
        if (screen == "home" || screen == "on") {
            screen_text = screen_text.empty() ? "主屏" : screen_text;
            if (lines.empty()) {
                lines = json::array({"QQ", "微信", "相机", "设置"});
            }
        }
    } else {
        if (screen == "off" || screen == "lock") screen_text = "熄屏/锁屏";
        else screen_text = "未拿在手上（看不到屏幕内容）";
    }
    if (screen_text.empty()) screen_text = phone_screen_label(st);
    return json{{"held", held}, {"location", jstr(phone, "location", "")}, {"screen", screen},
                {"app", app}, {"screen_text", screen_text}, {"screen_lines", lines},
                {"unread", unread}, {"unanswered", unanswered},
                {"body_phone_screen", jstr(body, "phone_screen", screen)}};
}

json props_for_scene(Database& db, const std::string& scene) {
    json arr = json::array();
    for (const auto& r : db.query("SELECT * FROM env_props WHERE scene=? ORDER BY fixed DESC, id", json::array({scene}))) {
        arr.push_back({{"id", jstr(r, "id", "")}, {"name", jstr(r, "name", "")}, {"kind", jstr(r, "kind", "prop")},
                       {"location", jstr(r, "location", "")}, {"fixed", jbool(r, "fixed", false)},
                       {"scene", jstr(r, "scene", scene)}});
    }
    return arr;
}

// Insert fixed anchors for a scene when missing; returns the newly registered props.
json ensure_props(Database& db, const std::string& scene) {
    const auto& anchors = scene == "street" ? street_anchors() : home_anchors();
    json added = json::array();
    std::string now = now_iso();
    for (const auto& a : anchors) {
        auto ex = db.one("SELECT id FROM env_props WHERE id=?", json::array({a.id}));
        if (ex) continue;
        db.exec("INSERT OR IGNORE INTO env_props(id,scene,location,name,kind,fixed,state_json,registered_by,created_at,updated_at) "
                "VALUES(?,?,?,?,?,?,?,?,?,?)",
                json::array({a.id, scene, a.location, a.name, a.kind, 1, "{}", "fixed-anchor", now, now}));
        added.push_back({{"id", a.id}, {"name", a.name}, {"kind", a.kind}, {"location", a.location}, {"fixed", true}});
    }
    return added;
}

std::string join_obs(const std::vector<std::string>& obs) {
    std::vector<std::string> out;
    for (const auto& s : obs) {
        std::string t = trim(s);
        while (!t.empty() && (t.back() == '\xE3' || t.size() >= 3)) {
            // strip trailing "。" (E3 80 82) / "；" (EF BC 9B) for clean joining
            if (t.size() >= 3 && t.compare(t.size() - 3, 3, "\xE3\x80\x82") == 0) { t.erase(t.size() - 3); continue; }
            if (t.size() >= 3 && t.compare(t.size() - 3, 3, "\xEF\xBC\x9B") == 0) { t.erase(t.size() - 3); continue; }
            break;
        }
        if (!t.empty()) out.push_back(t);
    }
    if (out.empty()) return "";
    return join(out, "；") + "。";
}

std::string after_colon(const std::string& doing) {
    size_t p = doing.find("：");
    if (p == std::string::npos) p = doing.find(':');
    if (p != std::string::npos) {
        std::string s = trim(doing.substr(p + (doing[p] == ':' ? 1 : 3)));
        if (!s.empty()) return s;
    }
    for (const char* verb : {"回复他", "回复她", "回应他", "回应她", "回复", "回他", "回她", "回消息", "回一句",
                             "告诉", "通知", "发给", "发消息给", "发消息", "说"}) {
        size_t q = doing.find(verb);
        if (q != std::string::npos) {
            // A matched message verb with no trailing payload yields empty content
            // (callers default it to "好的"), never the verb text itself.
            return trim(doing.substr(q + std::string(verb).size()));
        }
    }
    return trim(doing);
}

struct MTool {
    std::string name;
    std::string target;
    json params = json::object();
};

json tool_list_json(const std::vector<MTool>& tools) {
    json arr = json::array();
    for (const auto& t : tools) {
        json o;
        if (t.name == "phone_action") {
            // Phone Runtime actions are surfaced as phone_action + action (and a
            // dotted phone_tool alias) so UIs / DSH can display step names.
            o = {{"tool", "phone_action"}, {"action", t.target}, {"phone_tool", "phone." + t.target}};
        } else {
            o = {{"tool", t.name}};
            if (!t.target.empty()) o["target"] = t.target;
        }
        if (t.params.is_object() && !t.params.empty()) o["params"] = t.params;
        arr.push_back(o);
    }
    return arr;
}

// ---------------------------------------------------------------------------
// Maintenance-layer LLM planner (doing → tool calls) + Phone Runtime actions
// ---------------------------------------------------------------------------

// Phone Runtime action whitelist (must match phone_runtime/server.py's built-in
// actions; the sidecar enforces the phone-held gate & pacing budget itself).
const std::vector<std::string>& phone_action_names() {
    static const std::vector<std::string> names = {
        "home", "open_app", "back", "popup_dismiss",
        "qq.list_chats", "qq.open_chat", "qq.close_chat", "qq.send_message",
        "bili.feed_next", "bili.feed_refresh", "bili.open_video", "bili.watch_step",
        "bili.set_speed", "bili.pause", "bili.resume", "bili.status",
        "browser.search", "browser.scroll_results", "browser.scroll_up_results",
        "browser.open_result", "browser.scroll_page", "browser.back_to_results"};
    return names;
}

bool is_phone_action(const std::string& name) {
    const auto& names = phone_action_names();
    return std::find(names.begin(), names.end(), name) != names.end();
}

std::string planner_system_prompt(int max_tools) {
    return
        "你是 Galaxy 维护层的行动翻译 AI（planner）。意识层主 AI 没有任何工具能力，只会用自然语言给出「doing」动作意图；"
        "你的唯一职责是把当前这一条 doing 翻译成维护层可执行的、线性的工具调用计划，交给维护层执行器按顺序执行。\n"
        "【输出格式】只输出一个严格 JSON 对象，不要 Markdown、不要代码块、不要额外解释：\n"
        "{\"tool_calls\":[{\"tool\":\"工具名\",\"params\":{...}}],\"done\":true,\"reply\":\"\"}\n"
        "- tool_calls：按执行顺序排列的工具调用数组，最多 " + std::to_string(max_tools) + " 个；每次只翻译当前这一个 doing，不要做多轮探索（后续步骤由主 AI 下一轮再发 doing）。\n"
        "- 同一个 doing 明确包含多个顺序动作时，可以输出多个顺序工具（例如“打开浏览器搜索 X 并点开第 1 条”→ take_phone、open_app、browser.search、browser.open_result）。\n"
        "- 如果当前 doing 不需要任何工具（纯回答/观察/等待），输出 {\"tool_calls\":[],\"done\":true,\"reply\":\"简短说明\"}。\n"
        "- done 固定为 true；reply 仅在无需工具时可选填写一句简短说明（不要编造结果）。\n"
        "【硬性规则】\n"
        "1. 只能从用户消息给出的「可用工具」白名单中选择工具；绝不输出白名单之外的工具名，绝不编造不存在的参数。\n"
        "2. 不编造观测/执行结果/屏幕内容；你只负责规划，观测由维护层执行后产生。\n"
        "3. 手机门控：任何手机应用动作（browser.* / bili.* / qq.* / open_app / home / back / popup_dismiss）都要求手机在手上；"
        "手机不在手上时 Phone Runtime 会拒绝并返回 phone_not_held。若环境写明手机不在手上，必须在手机动作之前先输出维护工具 take_phone；手机已在手上则不必重复 take_phone。\n"
        "4. 手机 App 操作建议先 open_app {\"app\":\"browser\"|\"bilibili\"|\"qq\"}（Phone Runtime 对 browser.* / bili.* / qq.* 也会自动切屏，但先 open_app 更清晰）。\n"
        "5. 视频观看：每次 bili.watch_step 的 seconds 必须 ≤ 20（推荐 10）；严禁试图一秒看完或绕过真实时长预算。若执行返回 pacing_budget（观看预算不足），不要重试刷时长，结束本轮并如实留给主 AI 下一轮现实等待。\n"
        "6. 睡觉连续性：维护层会强制校验睡前条件（在家、已换鞋、洗过脸刷过牙、门关着、在卧室）。"
        "若 doing 是睡觉/睡前意图：环境已满足条件时只输出 [{\"tool\":\"sleep\"}]；未满足时只输出缺失的准备工具（如 put_on_shoes/open_door/go_out/go_home/take_off_shoes/wash_face/brush_teeth/move_to），"
        "不要编造已完成的准备，也不要在同一计划里把准备步骤和 sleep 混在一起；即使你输出 sleep，不满足条件也会被维护层拦截并返回场景描述。\n"
        "7. 其他连续性：出门/散步需先穿鞋开门（或使用 walk_road/go_out 维护工具，它们自行校验）；吃饭、休息等同样由维护层校验。不要输出违背当前场景的工具（例如在街上直接 sleep）。\n"
        "8. 维护工具直接用其 name 作为 tool；手机动作直接用其 action 名（如 browser.search、bili.watch_step、qq.send_message）作为 tool，维护层会自动转成 phone_action 调用 Phone Runtime。\n"
        "9. 发消息（Outbox）：给某人发消息用维护工具 send_message，params 至少含 {\"channel\":\"qq\"|\"wechat\"|\"sms\"|\"web\",\"content\":\"...\"}；收件人由 doing 文本解析，不要伪造真实发送成功。\n"
        "10. 不确定时宁可少做：只输出能明确对应 doing 的工具；不要执行列表外工具，不要改变 doing 没有要求的设备/位置状态。";
}

std::string phone_action_prompt_text() {
    return
        "- open_app {\"app\":\"qq\"|\"bilibili\"|\"browser\"}：打开手机 App（建议在 browser.*/bili.*/qq.* 之前使用）\n"
        "- home {}：回到手机主屏\n"
        "- back {}：返回上一级（正文→搜索结果，QQ 聊天→会话列表，否则回主屏）\n"
        "- popup_dismiss {\"id\":\"弹窗id\"}：关闭弹窗\n"
        "- qq.list_chats {}：列出 QQ 会话\n"
        "- qq.open_chat {\"chat_key\":\"会话key\"}：打开 QQ 会话（chat_key 从 qq.list_chats 的观测获取）\n"
        "- qq.close_chat {}：关闭当前 QQ 会话\n"
        "- qq.send_message {\"chat_key\":\"...\",\"kind\":\"...\",\"content\":\"...\"}：通过 QQ 发送消息（chat_key 可省略，由 QQ 后端解析）\n"
        "- bili.feed_next {}：刷下一个推荐视频\n"
        "- bili.feed_refresh {}：刷新 B 站推荐流\n"
        "- bili.open_video {\"bvid\":\"可选\"}：打开视频（bvid 可省略）\n"
        "- bili.watch_step {\"seconds\":10}：观看/推进视频（每次 ≤20 秒，推荐 10；受真实时长预算限制，不能秒看）\n"
        "- bili.set_speed {\"speed\":1.0}：设置播放倍速\n"
        "- bili.pause {} / bili.resume {} / bili.status {}：暂停 / 继续 / 查看播放状态\n"
        "- browser.search {\"query\":\"关键词\"}：手机浏览器搜索（返回 10 条结果标题）\n"
        "- browser.scroll_results {} / browser.scroll_up_results {}：结果列表下滑 / 上滑一批\n"
        "- browser.open_result {\"index\":1}：点开当前结果页第 1..10 条\n"
        "- browser.scroll_page {}：正文往下滑一屏（正文每次只给一屏，不会一次给全文）\n"
        "- browser.back_to_results {}：从正文返回搜索结果列表\n";
}

std::string planner_user_prompt(const std::string& doing, const std::string& thought,
                                const std::string& user_text, const std::string& env_line,
                                const std::string& time_line, const json& catalog, int max_tools) {
    std::string out;
    out += "【当前 doing】\n" + doing + "\n\n";
    out += "【主 AI 的 thought】\n" + (thought.empty() ? "（空）" : utf8_truncate(thought, 600)) + "\n\n";
    out += "【用户原话 user_text】\n" + (user_text.empty() ? "（空）" : utf8_truncate(user_text, 400)) + "\n\n";
    out += "【当前环境】\n" + env_line + "\n" + time_line + "\n\n";
    out += "【可用工具】\n维护工具（直接作为 tool 名）：\n";
    for (const auto& t : catalog.value("tools", json::array())) {
        if (!t.is_object()) continue;
        std::string name = jstr(t, "name", "");
        if (name.empty()) continue;
        // advance_time/sync_weather/set_clock are direct/debug controls; the
        // planner must not schedule them as world actions.
        if (name == "advance_time" || name == "sync_weather" || name == "set_clock") continue;
        std::string params;
        for (const auto& p : t.value("params", json::array())) {
            if (!p.is_string()) continue;
            if (!params.empty()) params += ",";
            params += p.get<std::string>();
        }
        out += "- " + name;
        if (!params.empty()) out += " {" + params + "}";
        out += "：" + utf8_truncate(jstr(t, "description", ""), 76) + "\n";
    }
    out += "\n手机动作（Phone Runtime，直接作为 tool 名；需要手机在手上，否则必须先 take_phone）：\n";
    out += phone_action_prompt_text();
    out += "\n【输出要求】只输出 JSON：{\"tool_calls\":[{\"tool\":\"...\",\"params\":{...}}],\"done\":true,\"reply\":\"\"}，"
           "tool_calls 最多 " + std::to_string(max_tools) + " 个；不要输出任何其他文字。";
    return out;
}

// Compact observation for a Phone Runtime /act response: use `observation` when
// present, otherwise compose lines (≤6) + key results (titles ≤10, screen index,
// playback position, sheet_url, etc.); never exceed 500 chars. Failures always
// carry the code/error, with explicit guidance for phone_not_held / pacing_budget.
std::string phone_action_observation(const json& resp, bool ok, std::string* out_code) {
    std::string code = jstr(resp, "code", "");
    std::string error = jstr(resp, "error", "");
    if (out_code) *out_code = code;
    auto lines = [&]() {
        std::vector<std::string> v;
        if (resp.contains("lines") && resp["lines"].is_array()) {
            for (const auto& x : resp["lines"]) {
                if (!x.is_string()) continue;
                std::string s = trim(x.get<std::string>());
                if (!s.empty()) v.push_back(utf8_truncate(s, 70));
                if (v.size() >= 6) break;
            }
        }
        return v;
    };
    auto titles = [&]() {
        std::vector<std::string> v;
        for (const char* key : {"results", "items"}) {
            if (!resp.contains(key) || !resp[key].is_array()) continue;
            for (const auto& it : resp[key]) {
                std::string t;
                if (it.is_string()) t = trim(it.get<std::string>());
                else if (it.is_object()) t = trim(jstr(it, "title", ""));
                if (!t.empty()) v.push_back(utf8_truncate(t, 48));
                if (v.size() >= 10) break;
            }
            if (!v.empty()) break;
        }
        return v;
    };
    if (!ok) {
        std::string reason;
        if (code == "phone_not_held") {
            reason = "手机不在手上，需先 take_phone（phone_not_held）";
        } else if (code == "pacing_budget") {
            double wait = jnum(resp, "required_wait_sec", 0.0);
            std::string wait_text = wait > 0 ? std::to_string(static_cast<int>(std::ceil(wait))) : std::string("若干");
            reason = "观看预算不足，需现实等待 " + wait_text + " 秒，不能秒看（pacing_budget）";
        } else if (!code.empty()) {
            reason = "手机动作失败（" + code + "）";
        } else {
            reason = "手机动作失败";
        }
        if (!error.empty()) {
            reason += "：" + error;
        } else {
            auto ls = lines();
            if (!ls.empty()) reason += "：" + join(ls, "；");
        }
        return utf8_truncate(reason, 500);
    }
    std::vector<std::string> parts;
    std::string observation = trim(jstr(resp, "observation", ""));
    if (!observation.empty()) parts.push_back(observation);
    auto ls = lines();
    auto ts = titles();
    bool covers_lines = !observation.empty() && !ls.empty() && observation.find(ls[0]) != std::string::npos;
    if (!ls.empty() && !covers_lines) parts.push_back("屏幕：" + join(ls, "；"));
    bool covers_titles = !ts.empty() &&
                         ((!observation.empty() && observation.find(ts[0]) != std::string::npos) ||
                          (!ls.empty() && ls[0].find(ts[0]) != std::string::npos));
    if (!ts.empty() && !covers_titles) parts.push_back("结果：" + join(ts, " / "));
    if (parts.empty()) {
        std::string title = trim(jstr(resp, "screen_title", jstr(resp, "title", "")));
        if (!title.empty()) parts.push_back("屏幕：" + title);
    }
    std::vector<std::string> meta;
    if (resp.contains("screen_index") || resp.contains("screen_count")) {
        meta.push_back("第 " + std::to_string(jint(resp, "screen_index", 0) + 1) + "/" +
                       std::to_string(std::max(1, jint(resp, "screen_count", 1))) + " 屏");
    }
    if (resp.contains("position_sec") || resp.contains("duration_sec")) {
        double pos = jnum(resp, "position_sec", 0.0);
        double dur = jnum(resp, "duration_sec", 0.0);
        if (dur > 0) {
            meta.push_back("进度 " + std::to_string(static_cast<int>(std::lround(pos))) + "/" +
                           std::to_string(static_cast<int>(std::lround(dur))) + " 秒");
        }
    }
    if (resp.contains("current_subtitle") && resp["current_subtitle"].is_string()) {
        std::string sub = trim(resp["current_subtitle"].get<std::string>());
        if (!sub.empty()) meta.push_back("字幕：" + utf8_truncate(sub, 80));
    }
    if (resp.contains("sheet_url") && resp["sheet_url"].is_string()) {
        std::string su = trim(resp["sheet_url"].get<std::string>());
        if (!su.empty()) meta.push_back("抽帧拼图：" + su);
    }
    if (resp.contains("budget_sec")) {
        meta.push_back("剩余观看预算 " + std::to_string(static_cast<int>(std::lround(jnum(resp, "budget_sec", 0.0)))) + " 秒");
    }
    if (resp.contains("note") && resp["note"].is_string()) {
        std::string note = trim(resp["note"].get<std::string>());
        if (!note.empty() && observation.find(note) == std::string::npos) meta.push_back(utf8_truncate(note, 80));
    }
    if (resp.contains("message") && resp["message"].is_string()) {
        std::string msg = trim(resp["message"].get<std::string>());
        if (!msg.empty() && observation.find(msg) == std::string::npos) meta.push_back(utf8_truncate(msg, 80));
    }
    std::string out = join(parts, "；");
    if (!meta.empty()) {
        if (!out.empty()) out += "；";
        out += join(meta, "，");
    }
    if (out.empty()) out = "手机动作已完成。";
    return utf8_truncate(out, 500);
}

json phone_action_effects(const std::string& action, const json& resp, bool ok) {
    json eff = {{"action", action}, {"kind", "phone"}};
    if (!ok) eff["code"] = jstr(resp, "code", "");
    for (const char* k : {"screen_title", "title", "screen_index", "screen_count", "position_sec", "duration_sec",
                          "sheet_url", "required_wait_sec", "budget_sec", "bvid"}) {
        if (resp.contains(k) && (resp[k].is_string() || resp[k].is_number())) eff[k] = resp[k];
    }
    if (resp.contains("results") && resp["results"].is_array()) {
        eff["results_count"] = static_cast<int>(resp["results"].size());
    }
    return eff;
}

// ---------------------------------------------------------------------------
// Time / day-log / RNG / sleep helpers (env_kv; clock & weather in envtime.cpp)
// ---------------------------------------------------------------------------

int tool_count(const json& tools, const std::string& name) {
    if (!tools.is_object() || !tools.contains(name)) return 0;
    const auto& v = tools[name];
    if (v.is_number_integer()) return v.get<int>();
    if (v.is_number()) return static_cast<int>(v.get<double>());
    return 0;
}

std::string daylog_summary(const json& dl) {
    if (!dl.is_object()) return "";
    json tools = dl.value("tools", json::object());
    json counts = dl.value("counts", json::object());
    if (!tools.is_object()) tools = json::object();
    if (!counts.is_object()) counts = json::object();
    std::vector<std::string> bits;
    int phone_uses = jint(counts, "phone_uses", 0);
    if (phone_uses > 0) bits.push_back("看手机 " + std::to_string(phone_uses) + " 次");
    int outings = jint(counts, "outings", 0);
    if (outings > 0) bits.push_back("出门 " + std::to_string(outings) + " 次");
    int meals = jint(counts, "meals", 0);
    if (meals > 0) bits.push_back("吃饭 " + std::to_string(meals) + " 次");
    int naps = jint(counts, "naps", 0);
    if (naps > 0) bits.push_back("白天休息 " + std::to_string(naps) + " 次");
    int wash = tool_count(tools, "wash_face") + tool_count(tools, "brush_teeth");
    if (wash > 0) bits.push_back("洗漱 " + std::to_string(wash) + " 次");
    int shoes = tool_count(tools, "put_on_shoes") + tool_count(tools, "take_off_shoes");
    if (shoes > 0) bits.push_back("换鞋 " + std::to_string(shoes) + " 次");
    int moves = tool_count(tools, "move_to");
    if (moves > 0) bits.push_back("走动 " + std::to_string(moves) + " 次");
    int reads = tool_count(tools, "read");
    if (reads > 0) bits.push_back("看书 " + std::to_string(reads) + " 次");
    int late = jint(counts, "late_phone", 0);
    if (late > 0) bits.push_back("深夜看手机 " + std::to_string(late) + " 次");
    // No "今天：" prefix here: callers label it as 【今天】/今天： themselves.
    if (bits.empty()) return "还没做什么特别的事";
    return join(bits, "、");
}

json daylog_load(Database& db, const Config& cfg) {
    json ci = envtime::clock_info(db, cfg);
    std::string date = jstr(ci, "date", "");
    auto st = envtime::kv_get(db, "daylog");
    json dl = (st && st->is_object()) ? *st : json::object();
    if (jstr(dl, "date", "") == date && !date.empty()) return dl;
    // Date changed: archive the previous day's compact record (keep 3 days).
    if (dl.is_object() && !jstr(dl, "date", "").empty()) {
        auto arch = envtime::kv_get(db, "daylog_history");
        json arr = (arch && arch->is_array()) ? *arch : json::array();
        bool exists = false;
        for (const auto& x : arr) {
            if (x.is_object() && jstr(x, "date", "") == jstr(dl, "date", "")) exists = true;
        }
        if (!exists) {
            arr.push_back({{"date", jstr(dl, "date", "")}, {"summary", daylog_summary(dl)},
                           {"counts", dl.value("counts", json::object())},
                           {"last_night", dl.value("last_night", json(nullptr))}});
            while (arr.size() > 3) arr.erase(arr.begin());
            envtime::kv_set(db, "daylog_history", arr);
        }
    }
    return json{{"date", date},
                {"day", jint(ci, "day", 1)},
                {"counts", {{"phone_uses", 0}, {"late_phone", 0}, {"naps", 0}, {"meals", 0},
                            {"outings", 0}, {"sleeps", 0}}},
                {"tools", json::object()},
                {"entries", json::array()},
                {"last_night", nullptr}};
}

void daylog_save(Database& db, const json& dl) { envtime::kv_set(db, "daylog", dl); }

void daylog_record(Database& db, const Config& cfg, const std::string& tool, const std::string& summary) {
    if (tool.empty() || tool == "noop") return;
    json ci = envtime::clock_info(db, cfg);
    json dl = daylog_load(db, cfg);
    json tools = dl.value("tools", json::object());
    if (!tools.is_object()) tools = json::object();
    tools[tool] = tool_count(tools, tool) + 1;
    dl["tools"] = tools;
    json counts = dl.value("counts", json::object());
    if (!counts.is_object()) counts = json::object();
    int hour = jint(ci, "hour", 12);
    bool late = hour >= 21 || hour < 2;
    if (tool == "use_phone") {
        counts["phone_uses"] = jint(counts, "phone_uses", 0) + 1;
        if (late) counts["late_phone"] = jint(counts, "late_phone", 0) + 1;
    }
    if (tool == "take_phone" && late) {
        counts["late_phone"] = jint(counts, "late_phone", 0) + 1;
    }
    if (tool == "rest" && hour >= 7 && hour < 19) counts["naps"] = jint(counts, "naps", 0) + 1;
    if (tool == "eat") counts["meals"] = jint(counts, "meals", 0) + 1;
    if (tool == "walk_road") counts["outings"] = jint(counts, "outings", 0) + 1;
    dl["counts"] = counts;
    json entries = dl.value("entries", json::array());
    if (!entries.is_array()) entries = json::array();
    entries.push_back({{"at", jstr(ci, "time", "")}, {"tool", tool},
                       {"summary", utf8_truncate(summary, 90)}});
    while (entries.size() > 40) entries.erase(entries.begin());
    dl["entries"] = entries;
    daylog_save(db, dl);
}

// After a standby sleep cycle: attach the night record to the (possibly new)
// day's log so "today"/"last night" stay coherent across midnight.
void daylog_after_wake(Database& db, const Config& cfg, const json& last) {
    json dl = daylog_load(db, cfg);
    json counts = dl.value("counts", json::object());
    if (!counts.is_object()) counts = json::object();
    counts["sleeps"] = jint(counts, "sleeps", 0) + 1;
    dl["counts"] = counts;
    dl["last_night"] = last;
    daylog_save(db, dl);
}

double rng_double(Database& db, const Config& cfg) {
    json st = envtime::kv_get(db, "rng").value_or(json::object());
    if (!st.is_object()) st = json::object();
    uint64_t seed = 0;
    if (cfg.standby_seed != 0) {
        seed = static_cast<uint64_t>(cfg.standby_seed);
    } else {
        seed = static_cast<uint64_t>(jint64(st, "seed", 0));
        if (seed == 0) {
            seed = static_cast<uint64_t>(std::chrono::high_resolution_clock::now().time_since_epoch().count()) ^
                   0x9E3779B97F4A7C15ULL;
        }
    }
    uint64_t counter = static_cast<uint64_t>(std::max<int64_t>(0, jint64(st, "counter", 0)));
    st["seed"] = static_cast<int64_t>(seed);
    st["counter"] = static_cast<int64_t>(counter + 1);
    envtime::kv_set(db, "rng", st);
    uint64_t z = seed + counter * 0x9E3779B97F4A7C15ULL + 0xBF58476D1CE4E5B9ULL;
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
    z = z ^ (z >> 31);
    return static_cast<double>(z >> 11) * (1.0 / 9007199254740992.0);
}

int tool_minutes(const std::string& tool) {
    static const std::map<std::string, int> m = {
        {"look", 2}, {"move_to", 2}, {"put_on_shoes", 1}, {"take_off_shoes", 1},
        {"open_door", 1}, {"close_door", 1}, {"go_out", 3}, {"go_home", 3},
        {"walk_road", 15}, {"take_phone", 1}, {"use_phone", 5}, {"put_phone", 1},
        {"wash_face", 5}, {"brush_teeth", 3}, {"eat", 20}, {"cook", 15}, {"clean", 8},
        {"read", 12}, {"rest", 30}, {"send_message", 1}, {"take_item", 1}, {"put_item", 1},
        {"register_prop", 1},
    };
    auto it = m.find(tool);
    return it == m.end() ? 0 : it->second;
}

// Environment-facing sleep projection (also rendered in the prompt).
json sleep_view(Database& db) {
    json body = load_body(db);
    json sleep = envtime::kv_get(db, "sleep").value_or(json::object());
    if (!sleep.is_object()) sleep = json::object();
    json last = (sleep.contains("last") && sleep["last"].is_object()) ? sleep["last"] : json::object();
    bool in_bed = jbool(body, "in_bed", false);
    bool asleep = jbool(body, "asleep", false);
    std::string reason = jstr(body, "awake_reason", "");
    if (reason.empty() && in_bed) reason = jstr(last, "awake_reason", "");
    std::string brief;
    if (asleep) {
        brief = "正在睡觉（待机中）";
    } else if (in_bed && !reason.empty() && reason != "morning" && reason != "nap") {
        auto hm = [](const std::string& s) { return s.size() >= 16 ? s.substr(11, 5) : s; };
        std::string st = hm(jstr(last, "started_at", ""));
        std::string wk = hm(jstr(last, "woke_at", ""));
        if (reason == "thunder") brief = "夜里 " + st + " 睡下，" + wk + " 被雷声吵醒，还躺在床上没起来";
        else if (reason == "phone") brief = "夜里 " + st + " 睡下，" + wk + " 被手机响吵醒，还躺在床上没起来";
        else if (reason == "insomnia") brief = "夜里 " + st + " 躺下，" + wk + " 还醒着（失眠），还躺在床上";
        else brief = "还躺在床上醒着";
    } else if (in_bed) {
        // Lying in bed awake without a night-wake reason (e.g. after 休息, or
        // after waking normally and getting back into bed): do not misreport the
        // previous night's sleep as the current state.
        brief = "现在躺在床上醒着（还没睡着）";
    } else if (!last.empty()) {
        std::string start = jstr(last, "started_at", "");
        std::string woke = jstr(last, "woke_at", "");
        auto hm = [](const std::string& s) { return s.size() >= 16 ? s.substr(11, 5) : s; };
        std::string ar = jstr(last, "awake_reason", "");
        if (ar == "morning") brief = "昨夜 " + hm(start) + " 睡下，" + hm(woke) + " 自然醒";
        else if (ar == "nap") brief = "白天 " + hm(start) + " 小睡了一会儿，" + hm(woke) + " 醒";
        else if (ar == "thunder") brief = "夜里 " + hm(start) + " 睡下，" + hm(woke) + " 被雷声吵醒";
        else if (ar == "phone") brief = "夜里 " + hm(start) + " 睡下，" + hm(woke) + " 被手机响吵醒";
        else if (ar == "insomnia") brief = "夜里 " + hm(start) + " 躺下，" + hm(woke) + " 还醒着（失眠）";
        else brief = "上次睡眠 " + hm(start) + "–" + hm(woke);
    } else {
        brief = "还没睡过";
    }
    json last_out = json::object();
    if (!last.empty()) {
        last_out = {{"started_at", jstr(last, "started_at", "")},
                    {"woke_at", jstr(last, "woke_at", "")},
                    {"planned_wake_at", jstr(last, "planned_wake_at", "")},
                    {"awake_reason", jstr(last, "awake_reason", "")},
                    {"quality", jstr(last, "quality", "")},
                    {"woke_early", jbool(last, "woke_early", false)},
                    {"sleep_minutes", jint(last, "sleep_minutes", 0)},
                    {"description", jstr(last, "description", "")},
                    {"today_before", jstr(last, "today_before", "")},
                    {"events", last.value("events", json::array())}};
    }
    return json{{"asleep", asleep}, {"in_bed", in_bed}, {"awake_reason", reason},
                {"brief", brief}, {"last", last_out}};
}


// ---------------------------------------------------------------------------
// World narrative (AI-authored simulated environment) + references
// ---------------------------------------------------------------------------
std::string make_ref_id() {
    static unsigned long long seq = 0;
    ++seq;
    long long ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                       std::chrono::system_clock::now().time_since_epoch())
                       .count();
    return "ref_" + std::to_string(ms) + "_" + std::to_string(seq);
}

// Stable signature of the simulated world facts a narrative is based on. Any
// change invalidates a stored narrative (surroundings then falls back to a
// template until the next maintenance step regenerates it), so the main AI can
// never read a narration that contradicts the program state.
std::string world_state_sig(Database& db, const Config& cfg) {
    auto row = db.one("SELECT scene,location,body_json FROM env_agent WHERE id=1");
    std::string scene = row ? jstr(*row, "scene", "home") : "home";
    std::string loc = row ? jstr(*row, "location", "room") : "room";
    json body = load_body(db);
    body.erase("updated_at");
    json ph = phone_object(db);
    json pst = ph.value("state", json::object());
    if (pst.is_object()) pst.erase("updated_at");
    json ci = envtime::clock_info(db, cfg);
    std::string hour_bucket = jstr(ci, "now", "");
    if (hour_bucket.size() > 13) hour_bucket = hour_bucket.substr(0, 13);
    json w = envtime::weather_info(db, cfg, false);
    std::string weather_sig = jbool(w, "synced", false)
                                  ? (jstr(w, "city", "") + "|" + jstr(w, "condition", "") + "|" + jstr(w, "updated_at", ""))
                                  : std::string("unsynced");
    json props = json::array();
    for (const auto& r : db.query("SELECT id,name,location FROM env_props ORDER BY id", json::array())) {
        props.push_back({{"id", jstr(r, "id", "")}, {"name", jstr(r, "name", "")}, {"location", jstr(r, "location", "")}});
    }
    std::string raw = "v1|" + scene + "|" + loc + "|" + jdump(body) + "|" + jstr(ph, "location", "desk") + "|" +
                      jdump(pst) + "|" + hour_bucket + "|" + weather_sig + "|" + jdump(props);
    return "sig_" + sha256_hex(raw).substr(0, 24);
}

// Deterministic fallback narration (model unassigned/failed): rich enough to be
// readable, derived ONLY from safe program facts (never phone message bodies).
std::string fallback_world_narrative(const json& env, bool phone_held_unused) {
    (void)phone_held_unused;
    json pos = env.value("position", json::object());
    json t = env.value("time", json::object());
    json w = env.value("weather", json::object());
    json sleep = env.value("sleep", json::object());
    json dyn = env.value("dynamic", json::object());
    json body = dyn.value("body", json::object());
    json ph = env.value("phone", json::object());
    bool phone_held = jbool(ph, "held", false);
    std::string place = jstr(pos, "scene", "home") == "home"
                            ? jstr(pos, "place", "房间")
                            : (jstr(pos, "scene_name", "家") + "的" + jstr(pos, "place", "房间"));
    std::string period = jstr(t, "period", "");
    std::string now = jstr(t, "now", "");
    std::ostringstream os;
    os << "你此刻在" << place;
    if (!period.empty()) os << "，正值" << period;
    if (now.size() >= 16) os << "（" << now.substr(11, 5) << "）";
    os << "。";
    if (jbool(w, "synced", false)) {
        std::string wd = jstr(w, "description", "");
        if (wd.empty()) wd = jstr(w, "city", "") + " " + jstr(w, "condition", "");
        if (!trim(wd).empty()) os << "窗外" << trim(wd) << "。";
    }
    if (jbool(body, "asleep", false)) {
        os << "你正睡着，屋里很安静。";
    } else if (jbool(body, "in_bed", false)) {
        os << "你躺在床上还醒着，被褥裹在身上。";
    } else {
        std::string hold = (body.contains("holding") && body["holding"].is_string() && !jstr(body, "holding", "").empty())
                               ? jstr(body, "holding", "")
                               : std::string();
        os << "你" << (jbool(body, "shoes_on", false) ? "穿着鞋" : "没穿鞋");
        if (!hold.empty()) os << "，手里拿着" << hold;
        os << "，";
        if (jbool(body, "door_open", false)) os << "门开着，屋里的空气和外面连在一起。";
        else os << "门关着，屋里自成一片安静的空间。";
    }
    if (phone_held) os << "手机正拿在手上，屏幕亮着。";
    else os << "手机放在" << (jstr(ph, "location", "desk") == "desk" ? "书桌上" : "一旁") << "，没有拿在手里。";
    json nearby = dyn.value("nearby", json::array());
    if (nearby.is_array() && !nearby.empty()) {
        os << "视线里能注意到";
        int n = 0;
        for (const auto& p : nearby) {
            if (!p.is_object() || n >= 5) continue;
            if (n) os << "、";
            os << jstr(p, "name", jstr(p, "id", "?"));
            ++n;
        }
        os << "等物件。";
    }
    return os.str();
}

std::string normalize_narrative_text(std::string t) {
    t = trim(t);
    if (t.size() >= 2 && ((t.front() == '"' && t.back() == '"') || (t.front() == '\'' && t.back() == '\''))) {
        t = t.substr(1, t.size() - 2);
    }
    std::string out;
    bool prev_space = false;
    for (unsigned char c : t) {
        if (c == '\n' || c == '\r' || c == '\t' || c == ' ') {
            if (!prev_space && !out.empty()) out.push_back(' ');
            prev_space = true;
        } else {
            out.push_back(static_cast<char>(c));
            prev_space = false;
        }
    }
    out = trim(out);
    return utf8_truncate(out, 600);
}

std::string narrator_system_prompt() {
    return std::string(
        "你是 Galaxy 维护层的「世界叙述 agent」（world_narrator）。你的唯一天职：把程序给出的当前世界事实与本轮动作，"
        "写成一段连续、具体、有画面感的中文环境描写，作为主 AI 的“周围世界”感知（模拟环境由你描绘）。\n"
        "硬约束：\n"
        "1. 只依据给定事实（位置/时间/天气/睡眠/身体/手机持有/附近物件/工具结果）描写；不得虚构未给出的物品、人物、数字、消息内容、网页内容或动作成功。\n"
        "2. 手机/网页/QQ/B站等外部信息正文由系统的“引用块”另行插入；你绝不能复述消息正文、搜索结果、网页/视频文字或聊天原文，只可描写“手机在手上/在桌上、屏幕亮着/应用停在…”这类状态与氛围。\n"
        "3. 保持连续：承接「上一轮世界叙事」，只写上一刻到此刻的变化与当前状态；不要逐项罗列参数，不要写成状态表或日程表。\n"
        "4. 动作被拦截/失败/未变化时如实描写“没有变化/没做成”，不得写成已经发生。\n"
        "5. 你不对用户说话、不替主 AI 做决定、不给动作指令；不要出现“系统/维护层/作为AI/根据数据”等元话语。\n"
        "6. 用第二人称“你”或客观场景描写均可；语气自然、克制、有细节。\n"
        "输出：只输出 JSON {\"narrative\": \"…\"}，narrative 约 80–220 个中文字符（最多 400 字），一段话，不要标题/列表。\n");
}

std::string narrator_user_prompt(const std::string& prev, const std::string& facts) {
    std::ostringstream os;
    os << "【上一轮世界叙事】\n" << (trim(prev).empty() ? "（无，这是第一次生成；请直接描写当前状态）" : utf8_truncate(trim(prev), 500)) << "\n\n";
    os << "【当前程序事实（必须遵守，不得虚构/更改）】\n" << facts << "\n\n";
    os << "请据此写出此刻的「周围世界概况」，承接上一轮、体现变化，不复述外部信息正文。只输出 JSON {\"narrative\": \"…\"}。\n";
    return os.str();
}

// Extract a structured reference from a Phone Runtime /act response (browser /
// Bilibili / QQ / other phone actions). The reference is quoted into the main
// AI's environment total; phone gating is enforced when rendering.
json phone_action_reference(const std::string& action, const json& resp, const std::string& thread_id) {
    if (action == "home" || action == "open_app" || action == "back" || action == "popup_dismiss" ||
        action == "qq.send_message") {
        return json(nullptr);
    }
    std::string kind = "phone";
    if (action.rfind("browser.", 0) == 0) kind = "web";
    else if (action.rfind("bili.", 0) == 0) kind = "bili";
    else if (action.rfind("qq.", 0) == 0) kind = "qq";
    json ref = {{"id", make_ref_id()}, {"gate", "phone"}, {"source", "tool"}, {"kind", kind},
                {"tool", action}, {"at", now_iso()}, {"thread_id", thread_id}};
    std::string title = trim(jstr(resp, "screen_title", jstr(resp, "title", "")));
    if (title.empty()) {
        std::string q = trim(jstr(resp, "query", jstr(resp, "keyword", "")));
        if (!q.empty() && action.rfind("browser.search", 0) == 0) title = "搜索：" + q;
        else if (!q.empty() && action.rfind("bili.", 0) == 0) title = "关键词：" + q;
        else title = action;
    }
    ref["title"] = utf8_truncate(title, 60);
    json lines = json::array();
    auto add_line = [&](const std::string& raw, int cap) {
        std::string x = trim(raw);
        if (x.empty() || lines.size() >= 6) return;
        lines.push_back(utf8_truncate(x, cap));
    };
    for (const char* key : {"lines", "screen_lines"}) {
        if (resp.contains(key) && resp[key].is_array()) {
            for (const auto& x : resp[key]) if (x.is_string()) add_line(x.get<std::string>(), 120);
        }
    }
    json results = json::array();
    for (const char* key : {"results", "items"}) {
        if (!resp.contains(key) || !resp[key].is_array()) continue;
        for (const auto& it : resp[key]) {
            if (results.size() >= 5) break;
            std::string t;
            if (it.is_string()) t = trim(it.get<std::string>());
            else if (it.is_object()) {
                t = trim(jstr(it, "title", jstr(it, "name", "")));
                std::string u = trim(jstr(it, "url", ""));
                if (!u.empty() && t.find(u) == std::string::npos) t += " — " + u;
                if (t.empty()) t = trim(jstr(it, "text", ""));
            }
            if (!t.empty()) results.push_back(utf8_truncate(t, 140));
        }
        if (!results.empty()) break;
    }
    if (!lines.empty()) ref["lines"] = lines;
    if (!results.empty()) ref["results"] = results;
    if (lines.empty() && results.empty()) {
        std::string obs = trim(jstr(resp, "observation", ""));
        if (!obs.empty()) ref["excerpt"] = utf8_truncate(obs, 220);
        else {
            std::string msg = trim(jstr(resp, "message", ""));
            if (!msg.empty()) ref["excerpt"] = utf8_truncate(msg, 220);
        }
    }
    if (!ref.contains("lines") && !ref.contains("results") && !ref.contains("excerpt")) return json(nullptr);
    return ref;
}

void world_ref_add(Database& db, const json& ref, int cap = 10) {
    if (!ref.is_object()) return;
    json refs = json::array();
    if (auto rv = envtime::kv_get(db, "world_refs"); rv && rv->is_array()) refs = *rv;
    // Drop an older ref of the same tool + title to avoid repetition (keep newest).
    std::string tool = jstr(ref, "tool", "");
    std::string title = jstr(ref, "title", "");
    json kept = json::array();
    for (const auto& r : refs) {
        if (r.is_object() && jstr(r, "tool", "") == tool && jstr(r, "title", "") == title) continue;
        kept.push_back(r);
    }
    kept.push_back(ref);
    while (static_cast<int>(kept.size()) > cap) kept.erase(kept.begin());
    envtime::kv_set(db, "world_refs", kept);
}

}  // namespace

// ---------------------------------------------------------------------------
// Public environment / maintenance API
// ---------------------------------------------------------------------------

json PersonHub::surroundings_locked(bool allow_weather_sync) {
    ensure_agent(db_);
    auto row = db_.one("SELECT * FROM env_agent WHERE id=1");
    std::string scene = row ? jstr(*row, "scene", "home") : "home";
    std::string location = row ? jstr(*row, "location", "room") : "room";
    json body = load_body(db_);
    json time_info = envtime::clock_info(db_, cfg_);
    json weather = envtime::weather_info(db_, cfg_, allow_weather_sync);
    json sleep = sleep_view(db_);
    json daylog = daylog_load(db_, cfg_);
    ensure_props(db_, scene);  // fixed anchors are materialized for the current scene
    json phone = phone_object(db_);
    const bool phone_held = jstr(phone, "location", "") == "held";
    json phone_dyn = phone_dynamic(db_, phone, body);
    json env_props = props_for_scene(db_, scene);
    json world = world_.look("room", true);

    json anchors = json::array();
    json nearby = json::array();
    auto add_anchor = [&](const json& p, const char* kind_override = nullptr) {
        if (!p.is_object()) return;
        json a = {{"id", jstr(p, "id", "")}, {"name", jstr(p, "name", "")},
                  {"kind", kind_override ? kind_override : jstr(p, "kind", "prop")},
                  {"location", jstr(p, "location", "")}};
        anchors.push_back(a);
        std::string pl = jstr(p, "location", "");
        bool near = scene == "street" || pl == location ||
                    (scene == "home" && location == "room" && (pl == "room" || pl == "door" || pl == "kitchen" || pl == "bedroom" || pl == "bathroom")) ||
                    (scene == "home" && location == "door" && (pl == "door" || pl == "room"));
        if (near) {
            json n = a;
            n["fixed"] = jbool(p, "fixed", true);
            nearby.push_back(n);
        }
    };
    for (const auto& p : env_props) add_anchor(p);
    if (scene == "home") {
        for (const auto& o : world.value("objects", json::array())) {
            if (!o.is_object()) continue;
            std::string loc = jstr(o, "location", "");
            if (loc == "held" || loc == "fridge" || loc == "pot") continue;
            add_anchor({{"id", jstr(o, "id", "")}, {"name", jstr(o, "name", "")},
                        {"kind", jstr(o, "type", "object")}, {"location", loc}});
        }
    }

    json recent = json::array();
    auto evs = events_.list(EventFilter{});
    int n = 0;
    for (auto it = evs.rbegin(); it != evs.rend() && n < 4; ++it) {
        std::string topic = jstr(*it, "topic", "");
        if (topic != "maintenance_result" && topic != "prop_registered" && topic != "world_action" &&
            topic != "maintenance_action") {
            continue;
        }
        // Roleplay audit events are simulations: they must not appear as real
        // "recent changes" in the surroundings/environment.
        if (jbool(*it, "roleplay", false)) continue;
        json p = it->value("payload", json::object());
        std::string summary;
        if (topic == "maintenance_result") summary = jstr(p, "world_update", jstr(p, "scene_description", ""));
        else if (topic == "prop_registered") {
            std::string names;
            for (const auto& x : p.value("props", json::array())) {
                if (!x.is_object()) continue;
                if (!names.empty()) names += "、";
                names += jstr(x, "name", jstr(x, "id", ""));
            }
            summary = "注册场景道具：" + names;
        } else summary = jstr(p, "observation", topic);
        if (summary.empty()) continue;
        // Phone perception gate: while the phone is not in the AI's hand, phone-derived
        // changes (take/look/reply/outbox, screen text, message content) must not enter
        // the AI-facing surroundings/prompt (nor the environment used to build it).
        // Human oversight can still read /api/events and /api/actions.
        if (!phone_held) {
            auto is_phone_tool = [](const std::string& tn) {
                return tn == "take_phone" || tn == "use_phone" || tn == "put_phone" ||
                       tn == "send_message" || tn == "open_app" || tn == "phone_action" ||
                       tn.rfind("phone", 0) == 0 || tn.rfind("browser.", 0) == 0 ||
                       tn.rfind("bili.", 0) == 0 || tn.rfind("qq.", 0) == 0;
            };
            std::string intent = jstr(p, "intent", "");
            std::string target = jstr(p, "target", "");
            std::string doing = jstr(p, "doing", "");
            std::string tool_name = jstr(p, "tool", "");
            bool phone_related = target == "phone" || intent.rfind("phone", 0) == 0 ||
                                 is_phone_tool(intent) || is_phone_tool(tool_name) ||
                                 doing.find("手机") != std::string::npos || summary.find("手机") != std::string::npos ||
                                 summary.find("浏览器") != std::string::npos || summary.find("B站") != std::string::npos ||
                                 summary.find("bilibili") != std::string::npos || summary.find("网页") != std::string::npos;
            if (!phone_related && p.contains("tools") && p["tools"].is_array()) {
                for (const auto& t : p["tools"]) {
                    if (!t.is_object()) continue;
                    std::string tn = jstr(t, "tool", jstr(t, "name", ""));
                    std::string pa = jstr(t, "phone_tool", jstr(t, "action", ""));
                    if (is_phone_tool(tn) || is_phone_tool(pa)) {
                        phone_related = true;
                        break;
                    }
                }
            }
            if (phone_related) continue;
        }
        recent.push_back({{"topic", topic}, {"summary", utf8_truncate(summary, 160)},
                          {"at", jstr(*it, "occurred_at", jstr(*it, "at", ""))}});
        ++n;
    }
    // newest first in the display list
    std::reverse(recent.begin(), recent.end());

    json pos = {{"scene", scene}, {"scene_name", scene_name(scene)}, {"location", location},
                {"place", place_name(scene, location)}};
    json phone_view = {{"held", jbool(phone_dyn, "held", false)},
                       {"location", jstr(phone_dyn, "location", "")},
                       {"screen", jstr(phone_dyn, "screen", "home")},
                       {"app", jstr(phone_dyn, "app", "")},
                       {"screen_text", jstr(phone_dyn, "screen_text", "")},
                       {"screen_lines", phone_dyn.value("screen_lines", json::array())},
                       {"unread", phone_dyn.value("unread", 0)},
                       {"unanswered", phone_dyn.value("unanswered", 0)}};
    // For surroundings, phone screen content is only visible when the phone is held
    // (same perception gate as the prompt phone section).
    json prompt_dyn = {{"body", body}, {"phone", phone_view},
                       {"nearby", nearby}, {"recent_changes", recent}};
    json fixed = {{"layout", scene_layout(scene)}, {"anchors", anchors}};
    json today = {{"date", jstr(daylog, "date", "")}, {"day", jint(daylog, "day", 1)},
                  {"summary", daylog_summary(daylog)}, {"counts", daylog.value("counts", json::object())}};
    auto standby_kv = envtime::kv_get(db_, "standby");
    json standby = (standby_kv && standby_kv->is_object()) ? *standby_kv : json(nullptr);
    json out = {
        {"ok", true},
        {"scene", {{"id", scene}, {"name", scene_name(scene)}}},
        {"location", location},
        {"position", pos},
        {"fixed", fixed},
        {"dynamic", prompt_dyn},
        {"props", env_props},
        {"phone", phone_view},
        {"time", time_info},
        {"weather", weather},
        {"sleep", sleep},
        {"today", today},
        {"standby", standby},
        {"updated_at", now_iso()},
        {"note", "固定锚点位置不变；动态道具/位置/身体/手机屏幕/时间/天气/睡眠由维护层随行动与网络同步更新。手机未拿在手上时看不到屏幕内容。"},
    };
    // Compact human-readable summary (UI/DSH/timeline).
    std::ostringstream sum;
    sum << scene_name(scene) << "·" << place_name(scene, location) << "；"
        << jstr(time_info, "now", "") << "（" << jstr(time_info, "period", "") << "）";
    if (jbool(weather, "synced", false)) sum << "；" << jstr(weather, "city", "") << " " << jstr(weather, "condition", "");
    else if (jbool(weather, "enabled", true) == false) sum << "；天气未启用";
    else sum << "；天气未同步";
    sum << "；手机：" << jstr(phone_view, "screen_text", "");
    sum << "；鞋=" << (jbool(body, "shoes_on", false) ? "穿着" : "没穿")
        << "，脸=" << (jbool(body, "face_washed", false) ? "洗过" : "没洗")
        << "，牙=" << (jbool(body, "teeth_brushed", false) ? "刷过" : "没刷")
        << "，门=" << (jbool(body, "door_open", false) ? "开着" : "关着");
    if (jbool(body, "asleep", false)) sum << "，正在睡觉";
    else if (jbool(body, "in_bed", false)) sum << "，在床上醒着";
    // ---- world narrative (AI-authored simulation) + references ----
    {
        std::string cur_sig = world_state_sig(db_, cfg_);
        std::string fb = fallback_world_narrative(out, phone_held);
        json wn = json::object();
        if (auto pv = envtime::kv_get(db_, "world_narrative"); pv && pv->is_object()) {
            json stored = *pv;
            std::string stext = jstr(stored, "text", "");
            if (!stext.empty() && jstr(stored, "sig", "") == cur_sig) {
                wn = stored;
                wn["stale"] = false;
            } else {
                wn = {{"text", fb}, {"mode", "template"}, {"stale", !stext.empty()}, {"sig", cur_sig},
                      {"at", now_iso()}, {"model", ""}, {"held", phone_held}, {"location", location}};
            }
        } else {
            wn = {{"text", fb}, {"mode", "template"}, {"stale", false}, {"sig", cur_sig},
                  {"at", now_iso()}, {"model", ""}, {"held", phone_held}, {"location", location}};
        }
        out["world_narrative"] = wn;

        // References = program facts + held-only phone messages + stored tool refs.
        json refs = json::array();
        refs.push_back({{"source", "program"}, {"kind", "time"}, {"label", "时间"},
                        {"text", jstr(time_info, "brief", jstr(time_info, "now", ""))}});
        {
            std::string wd;
            if (jbool(weather, "synced", false)) {
                wd = trim(jstr(weather, "description", ""));
                if (wd.empty()) wd = trim(jstr(weather, "city", "") + " " + jstr(weather, "condition", ""));
                if (wd.empty()) wd = "已同步";
            } else if (!jbool(weather, "enabled", true)) {
                wd = "天气同步已关闭";
            } else {
                wd = "天气尚未同步";
            }
            refs.push_back({{"source", "program"}, {"kind", "weather"}, {"label", "天气"}, {"text", wd}});
        }
        std::string ploc = jstr(phone_view, "location", "desk");
        std::string ploc_text = ploc == "desk" ? "书桌上" : (ploc == "held" ? "手上" : ploc);
        if (phone_held) {
            refs.push_back({{"source", "program"}, {"kind", "phone_gate"}, {"label", "手机"},
                            {"text", "在手上（屏幕：" + jstr(phone_view, "screen_text", "") + "；未读=" +
                                         std::to_string(jint(phone_view, "unread", 0)) + "；待回复=" +
                                         std::to_string(jint(phone_view, "unanswered", 0)) + "）"}});
            json ps = phone_summary_locked("", "", 8, true);
            json msgs = ps.value("messages", json::array());
            int added = 0;
            for (const auto& m : msgs) {
                if (!m.is_object() || added >= 6) continue;
                refs.push_back({{"source", "phone_inbox"}, {"kind", "message"}, {"gate", "phone"},
                                {"id", "ref_msg_" + jstr(m, "id", "")}, {"message_id", jstr(m, "id", "")},
                                {"platform", jstr(m, "platform", "")},
                                {"sender", jstr(m, "sender", jstr(m, "user_id", ""))},
                                {"status", jstr(m, "status", "pending")},
                                {"content", utf8_truncate(jstr(m, "content", ""), 180)},
                                {"at", jstr(m, "received_at", "")}});
                ++added;
            }
        } else {
            refs.push_back({{"source", "program"}, {"kind", "phone_gate"}, {"label", "手机"},
                            {"text", "不在手上（在" + ploc_text + "；未拿手机时看不到屏幕/消息内容与数量）"}});
        }
        if (auto rv = envtime::kv_get(db_, "world_refs"); rv && rv->is_array()) {
            std::vector<json> kept;
            for (const auto& r : *rv) {
                if (!r.is_object()) continue;
                if (jstr(r, "gate", "") == "phone" && !phone_held) continue;
                kept.push_back(r);
            }
            int start = static_cast<int>(kept.size()) > 4 ? static_cast<int>(kept.size()) - 4 : 0;
            for (int i = start; i < static_cast<int>(kept.size()); ++i) refs.push_back(kept[i]);
        }
        out["references"] = refs;
    }
    out["summary"] = sum.str();
    return out;
}

json PersonHub::environment() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return surroundings_locked(true);
}

json PersonHub::weather_refresh() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json w = envtime::weather_refresh(db_, cfg_);
    return json{{"ok", jbool(w, "synced", false)}, {"weather", w},
                {"environment", surroundings_locked(false)}};
}

json PersonHub::maintenance_time(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    if (cfg_.mind_state) mind_.ensure_state();
    bool changed = false;
    if (body.is_object() && body.contains("set")) {
        if (!body["set"].is_string()) throw ApiError(400, "bad_request", "set must be a string like 'YYYY-MM-DD HH:MM'");
        if (!envtime::clock_set(db_, cfg_, body["set"].get<std::string>())) {
            throw ApiError(400, "bad_request", "invalid time; expected 'YYYY-MM-DD HH:MM'");
        }
        changed = true;
    }
    if (body.is_object() && body.contains("advance_minutes")) {
        if (!body["advance_minutes"].is_number()) {
            throw ApiError(400, "bad_request", "advance_minutes must be a number");
        }
        double raw = body["advance_minutes"].get<double>();
        int minutes = static_cast<int>(std::lround(raw));
        if (minutes < 0) throw ApiError(400, "bad_request", "advance_minutes must be >= 0");
        if (minutes > 7 * 24 * 60) minutes = 7 * 24 * 60;
        envtime::clock_advance_minutes(db_, cfg_, minutes);
        changed = true;
    }
    if (body.is_object() && jbool(body, "sync_real", false)) {
        envtime::clock_sync_real(db_, cfg_);
        changed = true;
    }
    if (!changed) throw ApiError(400, "bad_request", "provide set, advance_minutes or sync_real");
    // Setting/advancing the clock is a local control action: never trigger a
    // blocking network weather sync from it.
    json env = surroundings_locked(false);
    if (cfg_.context_tiers) tiers_.sync_day();
    if (cfg_.maint_agents && cfg_.agent_autorun) runtime_.tick();
    if (cfg_.core_auto_approval) l4_core_.observe();
    json mind_out = json::object();
    if (cfg_.mind_state) {
        mind_.apply_time();
        mind_out = mind_.state_view();
    }
    return json{{"ok", true}, {"time", env["time"]}, {"environment", env}, {"mind", mind_out}};
}

json PersonHub::maintenance_tools() {
    json tools = json::array({
        {{"name", "walk_road"}, {"description", "走到街上/沿路行走：注册路面的固定道具（路面、人行道、电线杆、路灯、斑马线、路缘）；在家时会先穿鞋、开门、出门。"}, {"params", json::array({"doing"})}},
        {{"name", "go_out"}, {"description", "出门到街边（先穿鞋、开门）。"}, {"params", json::array()}},
        {{"name", "go_home"}, {"description", "从街上回家到玄关（关门、换鞋）。"}, {"params", json::array()}},
        {{"name", "put_on_shoes"}, {"description", "在玄关穿鞋。"}, {"params", json::array()}},
        {{"name", "take_off_shoes"}, {"description", "在玄关换鞋/脱鞋。"}, {"params", json::array()}},
        {{"name", "open_door"}, {"description", "打开家门。"}, {"params", json::array()}},
        {{"name", "close_door"}, {"description", "关好家门。"}, {"params", json::array()}},
        {{"name", "wash_face"}, {"description", "走到洗手间洗脸（自动补全洗手台/镜子/毛巾锚点）。"}, {"params", json::array()}},
        {{"name", "brush_teeth"}, {"description", "走到洗手间刷牙（自动补全牙刷锚点）。"}, {"params", json::array()}},
        {{"name", "take_phone"}, {"description", "拿起手机（送达排队外部消息）；更新手机/手里状态。"}, {"params", json::array()}},
        {{"name", "use_phone"}, {"description", "看手机：必要时先拿起；把手机屏幕切到主屏/聊天并更新屏幕内容。"}, {"params", json::array()}},
        {{"name", "put_phone"}, {"description", "把手机放回书桌（屏幕熄灭/主屏）。"}, {"params", json::array()}},
        {{"name", "eat"}, {"description", "走到厨房吃饭：有鱼时先做饭，注册餐桌/碗/筷子，更新吃饭状态。"}, {"params", json::array()}},
        {{"name", "sleep"}, {"description", "睡觉：要求已在家、已换鞋、洗过脸刷过牙、关好门、在卧室床边；否则返回场景描述并拦截。"}, {"params", json::array()}},
        {{"name", "get_up"}, {"description", "下床/起床。"}, {"params", json::array()}},
        {{"name", "read"}, {"description", "在书桌旁看书。"}, {"params", json::array()}},
        {{"name", "clean"}, {"description", "在厨房打扫/收拾锅具。"}, {"params", json::array()}},
        {{"name", "cook"}, {"description", "在厨房做饭（鱼从冰箱到锅）。"}, {"params", json::array()}},
        {{"name", "rest"}, {"description", "到卧室躺下休息（不要求完整睡前流程）。"}, {"params", json::array()}},
        {{"name", "look"}, {"description", "环顾四周，让未注意观察进入视野。"}, {"params", json::array()}},
        {{"name", "move_to"}, {"description", "在家内移动到 room/desk/kitchen/bedroom/door/bathroom。"}, {"params", json::array({"location"})}},
        {{"name", "send_message"}, {"description", "发消息：手机在手且回复手机会走 phone_reply→Outbox；否则入 Outbox 等适配器投递（不直接发真实平台）。"}, {"params", json::array({"content", "channel"})}},
        {{"name", "register_prop"}, {"description", "动态注册场景道具（非固定锚点，如特定物件）。"}, {"params", json::array({"id", "name", "location", "kind"})}},
        {{"name", "take_item"}, {"description", "拿起房间物件（书/鱼/锅等）。"}, {"params", json::array({"target"})}},
        {{"name", "put_item"}, {"description", "放下房间物件（默认放回书桌/锅）。"}, {"params", json::array({"target", "container"})}},
        {{"name", "advance_time"}, {"description", "让世界时间流逝若干分钟（维护层/测试/UI 用；不产生睡眠事件）。"}, {"params", json::array({"minutes"})}},
        {{"name", "sync_weather"}, {"description", "立即从网络同步今日天气并缓存（Open-Meteo 兼容）。"}, {"params", json::array()}},
        {{"name", "set_clock"}, {"description", "设置模拟世界时钟（测试/回放/调试；格式 YYYY-MM-DD HH:MM）。"}, {"params", json::array({"datetime"})}},
    });
    return json{{"ok", true}, {"tools", tools}, {"count", tools.size()},
                {"note", "维护层工具：意识层看不到也不能调用；只由维护层根据 doing 使用。维护层校验连续性，失败时返回场景描述且不改环境。sleep 成功后维护层会进入待机循环（到次日早上；可能因打雷/手机响/失眠概率性唤醒并更新世界）。"}};
}

// ---------------------------------------------------------------------------
// Maintenance execution: plan → continuity precheck → tools → environment
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// Maintenance standby loop (sleep → standby until morning, probabilistic wake)
// ---------------------------------------------------------------------------
//
// The consciousness layer decided "睡觉" and the maintenance layer verified the
// continuity preconditions. The maintenance layer now decides the loop:
//   * night sleep (19:00–07:00): standby until next 07:00; daytime sleep: 2h nap;
//   * step the night in 15-minute ticks and evaluate grounded wake events:
//       - thunder: only when network-synced weather says thunder today;
//       - phone: only when unanswered/pending phone notifications are waiting
//         (more waiting notifications → higher probability; never leaks content
//         or count into the prompt);
//       - insomnia: base probability + today's behavior (daytime naps, late
//         phone use, re-sleeping right after a night wake);
//   * wake early → still in bed, `awake_reason` = thunder|phone|insomnia;
//     otherwise natural morning wake → out of bed at 07:00;
//   * all decisions/evidence go into the `standby_loop` event and `sleep` kv.
//
// The loop runs when the sleep tool executes (deterministic, testable) and
// changes world state exactly as an asynchronous wake would: clock, body,
// `sleep.last`, `today.last_night`, events, and the returned world_update.

namespace {

struct StandbyEvent {
    std::string type;
    int tick = 0;
    double prob = 0.0;
    bool on = false;
    json evidence = json::array();
    std::string desc;
};

std::string clamp_hm(const std::string& dt) { return dt.size() >= 16 ? dt.substr(11, 5) : dt; }

double round3(double v) { return std::round(v * 1000.0) / 1000.0; }

}  // namespace

json PersonHub::standby_sleep_locked(const std::string& thread_id, bool roleplay,
                                     std::vector<std::string>& event_ids) {
    const Config& cfg = cfg_;
    int64_t start_ms = envtime::clock_now_ms(db_, cfg);
    envtime::LocalTime lt = envtime::local_time(start_ms, cfg.timezone_offset_min);
    json sleep_kv = envtime::kv_get(db_, "sleep").value_or(json::object());
    if (!sleep_kv.is_object()) sleep_kv = json::object();
    json prev_last = (sleep_kv.contains("last") && sleep_kv["last"].is_object()) ? sleep_kv["last"] : json::object();
    std::string prev_reason = jstr(prev_last, "awake_reason", "");
    json daylog = daylog_load(db_, cfg);
    // Roleplay standby is a simulation: never trigger a network weather sync.
    json weather = envtime::weather_info(db_, cfg, !roleplay);
    bool weather_synced = jbool(weather, "synced", false);
    bool thunder_weather = weather_synced && jbool(weather, "thunder", false);
    bool rain_weather = weather_synced && jbool(weather, "rain", false);
    bool snow_weather = weather_synced && jbool(weather, "snow", false);
    int phone_waiting = static_cast<int>(
        db_.scalar_int("SELECT COUNT(*) AS n FROM phone_messages WHERE status IN ('pending','delivered')"));

    // ---- standby window: night → next 07:00; daytime → 2h nap -----------------
    bool day_sleep = !(lt.hour >= 19 || lt.hour < 7);
    int64_t wake_ms = 0;
    if (!day_sleep) {
        if (lt.hour < 7) {
            wake_ms = envtime::local_to_ms(lt.year, lt.month, lt.day, 7, 0, cfg.timezone_offset_min);
            if (wake_ms <= start_ms) wake_ms += 86400000LL;
        } else {
            envtime::LocalTime tm = envtime::local_time(start_ms + 86400000LL, cfg.timezone_offset_min);
            wake_ms = envtime::local_to_ms(tm.year, tm.month, tm.day, 7, 0, cfg.timezone_offset_min);
        }
    } else {
        wake_ms = start_ms + 120 * 60000LL;
    }
    int total_min = static_cast<int>(std::max<int64_t>(1, (wake_ms - start_ms) / 60000LL));
    int ticks = std::max(1, (total_min + 14) / 15);
    auto tick_ms = [&](int ti) {
        int64_t off = std::min<int64_t>(total_min, static_cast<int64_t>(ti + 1) * 15);
        return start_ms + off * 60000LL;
    };

    // ---- grounded probabilities ----------------------------------------------
    json counts = daylog.value("counts", json::object());
    if (!counts.is_object()) counts = json::object();
    int naps = jint(counts, "naps", 0);
    int late_phone = jint(counts, "late_phone", 0);
    bool resleep = (prev_reason == "thunder" || prev_reason == "phone" || prev_reason == "insomnia");
    // Daytime naps do not evaluate night wake events (the night loop is for
    // overnight standby); probabilities are 0 so `considered` stays honest.
    double thunder_prob = (thunder_weather && !day_sleep) ? cfg.standby_thunder_prob : 0.0;
    double msg_prob = 0.0;
    if (!day_sleep) {
        if (phone_waiting >= 2) {
            msg_prob = std::min(0.95, cfg.standby_message_prob + 0.08 * std::min(phone_waiting - 2, 4));
        } else if (phone_waiting == 1) {
            msg_prob = cfg.standby_message_prob * 0.3;
        }
    }
    double ins_prob = 0.0;
    if (!day_sleep) {
        ins_prob = cfg.standby_insomnia_prob + 0.14 * std::min(naps, 2) + 0.08 * std::min(late_phone, 2) +
                   (resleep ? 0.20 : 0.0);
        if (ins_prob > 0.9) ins_prob = 0.9;
    }

    std::vector<StandbyEvent> evs;
    if (!day_sleep && ticks >= 3) {
        int last_ok = std::min(ticks - 2, 999);  // leave the final tick(s) for waking
        auto pick_tick = [&](int hi) {
            hi = std::min(hi, last_ok);
            if (hi < 0) hi = 0;
            int n = hi + 1;
            double r = rng_double(db_, cfg);
            int pick = static_cast<int>(std::floor(r * n));
            if (pick >= n) pick = n - 1;
            return pick;
        };
        {
            StandbyEvent e;
            e.type = "thunder";
            e.prob = thunder_prob;
            e.evidence = json::array({std::string("weather=") + jstr(weather, "condition", "?"),
                                      std::string("thunder=") + (thunder_weather ? "true" : "false")});
            e.desc = "外面的雷一直打，把你吵醒了。你睁开眼，窗外一道闪电，雨点噼里啪啦砸在玻璃上，雷声一阵接一阵。";
            if (e.prob > 0.0 && rng_double(db_, cfg) < e.prob) {
                e.on = true;
                e.tick = pick_tick(std::min(12, ticks - 2));  // within first ~3h
            }
            evs.push_back(e);
        }
        {
            StandbyEvent e;
            e.type = "phone";
            e.prob = msg_prob;
            e.evidence = json::array({phone_waiting >= 2 ? "睡前手机有未处理通知（持续震响）" : "睡前手机有一条未处理通知"});
            e.desc = "手机在书桌上一直震、屏幕亮了又亮，把你吵醒了。你还没拿手机，看不到是谁发的、有什么消息。";
            if (e.prob > 0.0 && rng_double(db_, cfg) < e.prob) {
                e.on = true;
                e.tick = pick_tick(std::min(10, ticks - 2));  // within first ~2.5h
            }
            evs.push_back(e);
        }
        {
            StandbyEvent e;
            e.type = "insomnia";
            e.prob = ins_prob;
            e.evidence = json::array({"基础概率", "今日作息/行为推断"});
            if (naps > 0) e.evidence.push_back("今天白天休息过（不困）");
            if (late_phone > 0) e.evidence.push_back("今天深夜用过手机（脑子还兴奋）");
            if (resleep) e.evidence.push_back("刚被吵醒又尝试入睡");
            e.desc = "你在床上翻来覆去，越想睡越睡不着——失眠了。屋里很静，脑子却清醒得很。";
            if (e.prob > 0.0 && rng_double(db_, cfg) < e.prob) {
                e.on = true;
                e.tick = pick_tick(std::min(6, ticks - 2));  // within first ~1.5h
            }
            evs.push_back(e);
        }
    }

    int chosen = -1;
    for (size_t i = 0; i < evs.size(); ++i) {
        if (!evs[i].on) continue;
        if (chosen < 0 || evs[i].tick < evs[chosen].tick) chosen = static_cast<int>(i);
    }
    bool woke_early = chosen >= 0;
    int64_t end_ms = woke_early ? tick_ms(evs[chosen].tick) : wake_ms;
    if (woke_early && end_ms >= wake_ms) {
        end_ms = std::max(start_ms + 60000LL, wake_ms - 60000LL);
    }
    int slept_min = static_cast<int>(std::max<int64_t>(1, (end_ms - start_ms) / 60000LL));

    std::string start_dt = envtime::local_datetime(start_ms, cfg.timezone_offset_min);
    std::string end_dt = envtime::local_datetime(end_ms, cfg.timezone_offset_min);
    std::string wake_dt = envtime::local_datetime(wake_ms, cfg.timezone_offset_min);
    std::string start_hm = clamp_hm(start_dt);
    std::string end_hm = clamp_hm(end_dt);

    std::string wake_reason;
    std::string quality;
    std::string world_update;
    if (woke_early) {
        const StandbyEvent& e = evs[chosen];
        wake_reason = e.type;
        quality = e.type;
        if (e.type == "insomnia") {
            world_update = "你 " + start_hm + " 躺下，躺了 " + std::to_string(slept_min) +
                           " 分钟，翻来覆去、越想睡越睡不着——失眠了，还醒着躺在床上。";
        } else {
            world_update = "你 " + start_hm + " 躺下睡了。夜里 " + end_hm + "，" + e.desc +
                           "你还在床上，没下床。";
        }
    } else if (day_sleep) {
        wake_reason = "nap";
        quality = "nap";
        world_update = "你 " + start_hm + " 躺下睡了个午觉，" + end_hm + " 自然醒了。";
    } else {
        wake_reason = "morning";
        quality = "morning";
        world_update = "你 " + start_hm + " 躺下睡了，一觉睡到早上 " + end_hm + " 自然醒。天亮了，新的一天开始了。";
        if (snow_weather) world_update += "窗外飘着雪。";
        else if (rain_weather) world_update += "窗外还下着雨。";
        else if (thunder_weather) world_update += "窗外天阴着，像是下过雷雨。";
    }

    // ---- apply state: clock, body, sleep kv, daylog, events ------------------
    json events_json = json::array();
    for (const auto& e : evs) {
        if (!e.on) continue;
        events_json.push_back({{"type", e.type},
                               {"at", envtime::local_datetime(tick_ms(e.tick), cfg.timezone_offset_min)},
                               {"probability", round3(e.prob)},
                               {"evidence", e.evidence},
                               {"description", e.desc}});
    }
    bool in_bed_after = woke_early;
    json body = load_body(db_);
    body["in_bed"] = in_bed_after;
    body["asleep"] = false;
    body["awake_reason"] = wake_reason;
    body["last_tool"] = "sleep";
    auto row = db_.one("SELECT scene FROM env_agent WHERE id=1");
    std::string scene = row ? jstr(*row, "scene", "home") : "home";
    save_agent(db_, scene, "bedroom", body);

    json last = {{"started_at", start_dt},
                 {"woke_at", end_dt},
                 {"planned_wake_at", wake_dt},
                 {"awake_reason", wake_reason},
                 {"quality", quality},
                 {"woke_early", woke_early},
                 {"sleep_minutes", slept_min},
                 {"day_sleep", day_sleep},
                 {"events", events_json},
                 {"description", world_update},
                 {"weather", {{"synced", weather_synced}, {"condition", jstr(weather, "condition", "")},
                              {"thunder", thunder_weather}, {"rain", rain_weather}, {"snow", snow_weather}}},
                 {"today_before", daylog_summary(daylog)}};
    sleep_kv["asleep"] = false;
    sleep_kv["in_bed"] = in_bed_after;
    sleep_kv["awake_reason"] = wake_reason;
    sleep_kv["last"] = last;
    sleep_kv["updated_at"] = now_iso();
    envtime::kv_set(db_, "sleep", sleep_kv);

    envtime::clock_set_ms(db_, cfg, end_ms);
    daylog_after_wake(db_, cfg, last);

    json evidence_summary = json::array();
    for (const auto& e : evs) {
        if (!e.on) continue;
        evidence_summary.push_back({{"type", e.type}, {"probability", round3(e.prob)}, {"evidence", e.evidence}});
    }
    EventInput se;
    se.topic = "standby_loop";
    se.producer = "maintenance";
    se.thread_id = thread_id;
    se.roleplay = roleplay;
    se.payload = {{"started_at", start_dt},
                  {"planned_wake_at", wake_dt},
                  {"woke_at", end_dt},
                  {"woke_early", woke_early},
                  {"awake_reason", wake_reason},
                  {"quality", quality},
                  {"sleep_minutes", slept_min},
                  {"ticks", ticks},
                  {"events", events_json},
                  {"considered", {{"thunder_prob", round3(thunder_prob)}, {"message_prob", round3(msg_prob)},
                                  {"insomnia_prob", round3(ins_prob)}}},
                  {"weather", last["weather"]},
                  {"behavior", {{"naps_today", naps > 0}, {"late_phone_today", late_phone > 0},
                                {"resleep_after_wake", resleep}, {"day_sleep", day_sleep},
                                {"summary", daylog_summary(daylog)}}},
                  {"world_update", world_update}};
    json sev = events_.append(se);
    event_ids.push_back(sev["id"]);

    json effects = {{"in_bed", in_bed_after},
                    {"asleep", false},
                    {"sleep_quality", quality},
                    {"wake_reason", wake_reason},
                    {"woke_at", end_dt},
                    {"woke_early", woke_early},
                    {"sleep_minutes", slept_min}};
    json standby_info = {{"ran", true}, {"from", start_dt}, {"to", end_dt}, {"planned_wake_at", wake_dt},
                         {"woke_early", woke_early}, {"quality", quality}, {"awake_reason", wake_reason},
                         {"ticks", ticks}, {"events", events_json},
                         {"considered", {{"thunder_prob", round3(thunder_prob)}, {"message_prob", round3(msg_prob)},
                                         {"insomnia_prob", round3(ins_prob)}}},
                         {"event_id", sev["id"]}};
    envtime::kv_set(db_, "standby", standby_info);
    json considered_out = {{"thunder_prob", round3(thunder_prob)}, {"message_prob", round3(msg_prob)},
                           {"insomnia_prob", round3(ins_prob)}};
    json behavior_out = {{"naps_today", naps > 0}, {"late_phone_today", late_phone > 0},
                         {"resleep_after_wake", resleep}, {"day_sleep", day_sleep},
                         {"summary", daylog_summary(daylog)}};
    return json{{"ok", true},
                {"ran", true},
                {"world_update", world_update},
                {"quality", quality},
                {"sleep_quality", quality},
                {"awake_reason", wake_reason},
                {"woke_early", woke_early},
                {"woke_at", end_dt},
                {"started_at", start_dt},
                {"from", start_dt},
                {"to", end_dt},
                {"planned_wake_at", wake_dt},
                {"sleep_minutes", slept_min},
                {"events", events_json},
                {"considered", considered_out},
                {"behavior", behavior_out},
                {"weather", last["weather"]},
                {"effects", effects},
                {"standby", standby_info},
                {"last", last}};
}

json PersonHub::maintenance_execute_locked(const std::string& doing_raw, const std::string& thought,
                                           const std::string& thread_id, bool roleplay,
                                           std::vector<std::string>& event_ids,
                                           std::vector<std::string>& warnings,
                                           json& action_results, json& executed_actions,
                                           std::vector<std::string>& action_ids,
                                           json& outbox_items, json& outbox_ids,
                                           int& actions_failed, json& maintenance_out,
                                           const std::string& user_text) {
    ensure_agent(db_);
    auto row = db_.one("SELECT * FROM env_agent WHERE id=1");
    std::string scene = row ? jstr(*row, "scene", "home") : "home";
    std::string location = row ? jstr(*row, "location", "room") : "room";
    json body = load_body(db_);
    json phone = phone_object(db_);
    bool phone_held = jstr(phone, "location", "") == "held";
    std::string doing = trim(doing_raw);
    if (doing.empty()) doing = "看看周围";
    std::string dlow = low(doing);

    json trace = json::array();
    json prop_ids = json::array();
    std::string world_update;
    std::string scene_description;
    json sleep_info = json(nullptr);
    auto reload_agent = [&]() {
        auto r = db_.one("SELECT * FROM env_agent WHERE id=1");
        if (r) {
            scene = jstr(*r, "scene", scene);
            location = jstr(*r, "location", location);
        }
        body = load_body(db_);
        phone_held = jstr(phone_object(db_), "location", "") == "held";
    };
    // Roleplay is simulation only: snapshot the layered environment (agent,
    // props, env_kv clock/weather/sleep/daylog/rng, plus phone object state) so
    // a roleplay maintenance turn never mutates the real environment, time,
    // weather, sleep record or phone screen. World actions already run through
    // the roleplay path in WorldStore; this covers the maintenance-owned tables
    // and phone state written by maintenance tools.
    auto take_env_snapshot = [&]() -> json {
        json snap = json::object();
        if (auto r = db_.one("SELECT * FROM env_agent WHERE id=1")) snap["agent"] = *r;
        json props = json::array();
        for (const auto& r : db_.query("SELECT * FROM env_props ORDER BY id", json::array())) props.push_back(r);
        snap["props"] = props;
        json kv = json::array();
        for (const auto& r : db_.query("SELECT * FROM env_kv ORDER BY key", json::array())) kv.push_back(r);
        snap["kv"] = kv;
        // Full phone row (location/state/version/updated_at) so roleplay phone
        // actions cannot even bump the real object's version/updated_at.
        if (auto r = db_.one("SELECT * FROM world_objects WHERE id='phone'")) {
            snap["phone"] = *r;
        }
        return snap;
    };
    auto restore_env_snapshot = [&](const json& snap) {
        if (!snap.is_object()) return;
        db_.exec("DELETE FROM env_agent");
        if (snap.contains("agent") && snap["agent"].is_object()) {
            const json& a = snap["agent"];
            db_.exec("INSERT INTO env_agent(id,scene,location,body_json,updated_at) VALUES(1,?,?,?,?)",
                     json::array({jstr(a, "scene", "home"), jstr(a, "location", "room"),
                                  jstr(a, "body_json", "{}"), jstr(a, "updated_at", now_iso())}));
        } else {
            ensure_agent(db_);
        }
        db_.exec("DELETE FROM env_props");
        for (const auto& p : snap.value("props", json::array())) {
            if (!p.is_object()) continue;
            db_.exec("INSERT OR REPLACE INTO env_props(id,scene,location,name,kind,fixed,state_json,registered_by,created_at,updated_at) "
                     "VALUES(?,?,?,?,?,?,?,?,?,?)",
                     json::array({jstr(p, "id", ""), jstr(p, "scene", "home"), jstr(p, "location", ""),
                                  jstr(p, "name", ""), jstr(p, "kind", "prop"), jint(p, "fixed", 0),
                                  jstr(p, "state_json", "{}"), jstr(p, "registered_by", "maintenance"),
                                  jstr(p, "created_at", now_iso()), jstr(p, "updated_at", now_iso())}));
        }
        db_.exec("DELETE FROM env_kv");
        for (const auto& kv : snap.value("kv", json::array())) {
            if (!kv.is_object()) continue;
            db_.exec("INSERT OR REPLACE INTO env_kv(key,value_json,updated_at) VALUES(?,?,?)",
                     json::array({jstr(kv, "key", ""), jstr(kv, "value_json", "{}"),
                                  jstr(kv, "updated_at", now_iso())}));
        }
        if (snap.contains("phone") && snap["phone"].is_object()) {
            const json& ph = snap["phone"];
            db_.exec("UPDATE world_objects SET location=?, state_json=?, version=?, updated_at=? WHERE id='phone'",
                     json::array({jstr(ph, "location", "desk"), jstr(ph, "state_json", "{}"),
                                  jint(ph, "version", 1), jstr(ph, "updated_at", now_iso())}));
        }
        reload_agent();
    };
    const json rp_snapshot = roleplay ? take_env_snapshot() : json(nullptr);
    bool blocked = false;
    bool unhandled = false;
    json missing = json::array();
    std::vector<std::string> tool_names;
    std::vector<std::string> observations;

    auto env_summary = [&]() {
        return std::string(scene_name(scene)) + "·" + place_name(scene, location) +
               "；鞋" + (jbool(body, "shoes_on", false) ? "穿着" : "没穿") +
               "，脸" + (jbool(body, "face_washed", false) ? "洗过" : "没洗") +
               "，牙" + (jbool(body, "teeth_brushed", false) ? "刷过" : "没刷") +
               "，门" + (jbool(body, "door_open", false) ? "开着" : "关着") +
               "，手机" + (phone_held ? "在手上" : "不在手上");
    };
    auto set_blocked = [&](const std::string& desc, std::initializer_list<const char*> miss) {
        blocked = true;
        scene_description = desc;
        missing = json::array();
        for (const char* m : miss) missing.push_back(m);
    };
    // ---- plan -----------------------------------------------------------
    std::vector<MTool> tools;
    auto add = [&](const std::string& name, const std::string& target = "", const json& params = json::object()) {
        tools.push_back(MTool{name, target, params});
    };
    const bool in_bed = jbool(body, "in_bed", false);
    const bool shoes_on = jbool(body, "shoes_on", false);
    const bool face_washed = jbool(body, "face_washed", false);
    const bool teeth_brushed = jbool(body, "teeth_brushed", false);
    const bool door_open = jbool(body, "door_open", false);
    // Sleep continuity precheck shared by the rule planner and the LLM planner:
    // on failure it fills blocked/scene_description/missing and returns true
    // without touching any environment state. `in_bed` may be true while awake
    // (woken early or after `rest`); trying to sleep again is allowed once the
    // preconditions pass, so only the body flags/scene/location are checked.
    auto sleep_precheck_blocked = [&]() -> bool {
        std::vector<std::string> miss;
        if (scene != "home") {
            miss.push_back("回家");
        } else {
            if (door_open) miss.push_back("关门");
            if (shoes_on) miss.push_back("换鞋");
            if (!face_washed) miss.push_back("洗脸");
            if (!teeth_brushed) miss.push_back("刷牙");
            if (location != "bedroom") miss.push_back("走到卧室床边");
        }
        if (miss.empty()) return false;
        std::string desc;
        if (scene == "street") {
            desc = "你行动的过程中突然发现自己还在街上：家门还没进、鞋还没换、脸还没洗、牙也还没刷，连卧室都没到——现在不能直接睡觉。先回家、换鞋、洗漱，再走到床边躺下。";
            miss = {"回家", "换鞋", "洗脸", "刷牙", "走到卧室床边"};
        } else {
            std::vector<std::string> need;
            if (door_open) need.push_back("关门");
            if (shoes_on) need.push_back("换鞋");
            if (!face_washed || !teeth_brushed) need.push_back("洗脸刷牙");
            if (location != "bedroom") need.push_back("走进卧室");
            std::string need_text = need.empty() ? join(miss, "、") : join(need, "、");
            desc = "你行动的过程中突然发现自己还没" + need_text + "——现在还站在" +
                   place_name(scene, location) + "，不能直接躺下睡觉。先把该做的做完，再走到床边躺下。";
        }
        blocked = true;
        scene_description = desc;
        missing = json::array();
        for (const auto& m : miss) missing.push_back(m);
        return true;
    };

    // A verb occurrence preceded (in the same clause) by a negation such as
    // "没有/不/别/未/无" is not a positive action: real models emit neutral
    // doings like "待在原地，没有躺下" or "没有出门". A punctuation mark between
    // the negation and the verb ends the negation scope ("不困，想睡觉" is positive).
    auto positive_any = [&](std::initializer_list<const char*> verbs) -> bool {
        auto is_negated = [&](const std::string& pre) -> bool {
            for (const char* nt : {"没有", "没", "不", "别", "未", "无"}) {
                std::string t = nt;
                size_t np = pre.rfind(t);
                if (np == std::string::npos) continue;
                std::string after = pre.substr(np + t.size());
                bool boundary = after.find("，") != std::string::npos || after.find(",") != std::string::npos ||
                                after.find("；") != std::string::npos || after.find(";") != std::string::npos ||
                                after.find("。") != std::string::npos || after.find("、") != std::string::npos ||
                                after.find(" ") != std::string::npos || after.find("的") != std::string::npos ||
                                after.find("是") != std::string::npos;
                if (!boundary && after.size() <= 9) return true;
            }
            return false;
        };
        for (const char* vp : verbs) {
            std::string v = vp;
            size_t pos = 0;
            while ((pos = dlow.find(v, pos)) != std::string::npos) {
                size_t from = pos > 12 ? pos - 12 : 0;
                std::string pre = dlow.substr(from, pos - from);
                if (!is_negated(pre)) return true;
                pos += v.size();
            }
        }
        return false;
    };
    // "准备睡觉 / 躺到床上准备睡觉 / 打算睡" is lying down to get ready, not a
    // commitment to fall asleep now: map to rest (in bed awake), never to a full
    // standby sleep. Real models phrase "还没睡，先躺到床上准备睡觉" this way.
    const bool rest_prep = has_any(dlow, {"准备睡", "准备睡觉", "准备入睡", "打算睡", "打算睡觉",
                                          "躺到床上", "躺到床", "去床上躺"});
    auto is_sleep = !rest_prep && positive_any({"睡觉", "晚安", "睡了", "去睡", "上床睡", "睡吧", "想睡", "直接睡", "先睡", "睡一觉",
                                                "继续睡", "再睡", "接着睡", "回去睡", "睡回笼觉", "补觉",
                                                "sleep", "go to bed", "goodnight", "bedtime"});
    auto is_get_up = positive_any({"起床", "下床", "起来", "get up", "wake up", "get out of bed"});
    auto is_walk = positive_any({"散步", "走路", "走在路上", "在路上走", "去路上", "压马路", "走走", "逛逛", "walk", "stroll"});
    auto is_go_out = positive_any({"出门", "出去", "上街", "去外面", "到外面", "go out", "leave home", "outside"});
    auto is_go_home = positive_any({"回家", "回屋", "回去", "往家走", "往家", "到家", "回趟家", "go home", "back home"});
    auto is_wash = positive_any({"洗漱", "洗脸", "洗把脸", "wash face", "wash up"});
    auto is_brush = positive_any({"刷牙", "brush teeth"});
    auto is_shoes_off = positive_any({"换鞋", "脱鞋", "换拖鞋", "take off shoes"});
    auto is_shoes_on = positive_any({"穿鞋", "穿上鞋", "put on shoes"});
    auto is_open_door = positive_any({"开门", "打开门", "open door"});
    auto is_close_door = positive_any({"关门", "关上门", "close door"});
    auto is_phone_put = positive_any({"放下手机", "收起手机", "把手机放", "put phone", "put down phone"});
    auto is_phone_look = positive_any({"看手机", "看消息", "刷手机", "打开手机", "看看手机", "查看手机", "看下手机", "look at phone", "check phone"});
    auto is_phone_take = positive_any({"拿起手机", "拿手机", "取手机", "拿一下手机", "take phone"});
    auto is_eat = positive_any({"吃饭", "吃个饭", "吃点东西", "吃午饭", "吃晚饭", "吃早饭", "吃一口", "eat"});
    auto is_read = positive_any({"看书", "读书", "阅读", "read"});
    auto is_clean = positive_any({"打扫", "收拾", "清理", "洗锅", "洗碗", "clean"});
    auto is_cook = positive_any({"做饭", "煮饭", "下厨", "做点吃", "cook"});
    auto is_rest = positive_any({"休息", "歇会", "歇一下", "躺下", "小憩", "rest"});
    auto is_look = positive_any({"环顾", "看看四周", "看看周围", "观察", "四处看看", "look around"});
    auto is_send = positive_any({"发消息", "发给", "告诉", "通知", "回他", "回她", "回应他", "回应她", "回复", "回消息", "回一句", "send message", "reply"});
    // Neutral / answer-only `doing` phrases real models emit for pure questions
    // ("回答用户", "待在房间里回答", "看一眼时间", "望向窗外"): they must not move
    // the body or send a message; treat as noop with an explanatory observation.
    // Explicit message verbs or a "：" payload keep the send path.
    const bool has_msg_verb = has_any(dlow, {"发消息", "发给", "告诉", "通知", "回他", "回她", "回应他", "回应她",
                                             "回消息", "回一句", "send message", "reply"});
    const bool has_payload = dlow.find("：") != std::string::npos || dlow.find(":") != std::string::npos;
    const bool is_answer_only = has_any(dlow, {"回答", "解答", "回应"}) && !has_payload && !has_msg_verb;
    const bool is_neutral = has_any(dlow, {"待在", "待着", "待一会", "待会儿", "留在", "站在原地", "看时间", "看看时间",
                                           "不想起床", "不起床", "不想动", "不想出门", "不出门", "不出去", "不想睡", "不睡",
                                           "不睡觉", "睡不着", "不想吃", "不吃", "不想看书", "不看书", "没有出门", "没有躺下", "不想躺",
                                           "看一眼时间", "看了一眼时间", "看了一眼表", "看了下时间", "看了眼时间",
                                           "瞄了一眼时间", "看看表", "看下表", "查看时间", "抬眼看时间", "抬头看时间",
                                           "看天气", "看看天气", "看一眼天气", "查看天气", "坐在", "坐着", "靠坐",
                                           "想想", "思考", "想事情", "聊天", "说说话", "陪着你",
                                           // literal "do nothing" phrases models sometimes emit as doing
                                           "noop", "none", "nothing", "无动作", "不做动作", "什么都不做", "什么也不做",
                                           "保持不动", "没事做"}) ||
                            has_any(dlow, {"没有", "不想", "不打算", "不用", "不必", "没打算", "不准备"}) ||
                            (has_any(dlow, {"回复用户", "回复问题", "回复一下"}) && !has_payload);

    // ---- LLM planner (maintenance-layer action translation) ---------------
    // The main AI has no tools: when a `planner` model is assigned (and this is
    // not a roleplay simulation), translate the single `doing` phrase into a
    // linear tool plan via the planner LLM. The rule planner below is the
    // fallback (planner unconfigured, call failed, or unparseable output) and
    // stays the only path for roleplay. Continuity for `sleep` is re-checked
    // below with the same precheck the rule planner uses.
    bool planned_by_llm = false;
    std::string llm_reply;
    json planner_meta = {{"mode", "rule"}, {"model", ""}, {"ms", 0.0}, {"steps", 0}, {"fallback", false}};
    if (models_.agent_llm_enabled("planner") && !roleplay) {
        const auto pstart = std::chrono::steady_clock::now();
        std::string perr;
        planner_meta["mode"] = "llm";
        planner_meta["model"] = models_.agent_model_label("planner");
        std::string user_text_eff = trim(user_text);
        if (user_text_eff.empty() && !thread_id.empty()) {
            if (auto ur = db_.one("SELECT payload_json FROM events WHERE thread_id=? AND topic='user_message' ORDER BY rowid DESC LIMIT 1",
                                  json::array({thread_id}))) {
                json up = jload(jstr(*ur, "payload_json", "{}"), json::object());
                user_text_eff = trim(jstr(up, "text", ""));
            }
        }
        json ci = envtime::clock_info(db_, cfg_);
        json catalog = maintenance_tools();
        std::string env_line = "位置：" + scene_name(scene) + "·" + place_name(scene, location) + "；" + env_summary() +
                               "；床=" + (in_bed ? "在床上" : "不在床上") +
                               "；睡着=" + (jbool(body, "asleep", false) ? "是" : "否") +
                               "；手机位置=" + (phone_held ? std::string("held（在手上）")
                                                          : (jstr(phone, "location", "desk") + "（不在手上）"));
        std::string time_line = "时间：" + jstr(ci, "brief", jstr(ci, "now", ""));
        std::string usr = planner_user_prompt(doing, thought, user_text_eff, env_line, time_line, catalog, cfg_.planner_max_tools);
        auto ptxt = models_.call_agent("planner", planner_system_prompt(cfg_.planner_max_tools), usr, 900, &perr,
                                       cfg_.planner_timeout_sec);
        double pms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - pstart).count();
        planner_meta["ms"] = std::round(pms * 10.0) / 10.0;

        std::set<std::string> maint_names;
        for (const auto& mt : catalog.value("tools", json::array())) {
            if (mt.is_object()) maint_names.insert(to_lower_ascii(trim(jstr(mt, "name", ""))));
        }
        maint_names.insert("noop");

        bool parsed_ok = false;
        json calls = json::array();
        std::string parse_note;
        if (!ptxt) {
            parse_note = perr.empty() ? "planner model call failed" : perr;
        } else {
            json pj = parse_llm_json(*ptxt);
            if (pj.is_array()) {
                calls = pj;
                parsed_ok = true;
            } else if (pj.is_object()) {
                if (pj.contains("tool_calls")) {
                    // A present but non-array tool_calls is malformed → fallback.
                    if (pj["tool_calls"].is_array()) {
                        calls = pj["tool_calls"];
                        parsed_ok = true;
                    }
                } else if (pj.contains("tool") && pj["tool"].is_string()) {
                    calls = json::array({pj});
                    parsed_ok = true;
                } else if (pj.contains("done") || pj.contains("reply")) {
                    calls = json::array();
                    parsed_ok = true;
                }
                if (pj.contains("reply") && pj["reply"].is_string()) llm_reply = trim(pj["reply"].get<std::string>());
            }
            if (!parsed_ok) parse_note = "planner output is not valid JSON tool_calls";
        }

        if (!parsed_ok) {
            // Never silently drop `doing`: fall back to the rule planner.
            planner_meta["mode"] = "rule";
            planner_meta["fallback"] = true;
            if (!parse_note.empty()) planner_meta["error"] = utf8_truncate(parse_note, 160);
            warnings.push_back("planner_fallback");
        } else {
            planned_by_llm = true;
            bool truncated = false;
            std::vector<std::string> invalid_names;
            for (size_t i = 0; i < calls.size(); ++i) {
                if (static_cast<int>(tools.size()) >= cfg_.planner_max_tools) {
                    truncated = true;
                    break;
                }
                const json& c = calls[i];
                if (!c.is_object()) continue;
                std::string tname = to_lower_ascii(trim(jstr(c, "tool", jstr(c, "name", ""))));
                json params = c.contains("params") ? c["params"] : json::object();
                if (tname.empty() || !params.is_object()) {
                    if (!tname.empty()) invalid_names.push_back(tname);
                    continue;
                }
                if (maint_names.count(tname) > 0) {
                    std::string target = jstr(params, "target", "");
                    if (target.empty() && (tname == "take_item" || tname == "put_item")) target = "book";
                    add(tname, target, params);
                } else if (is_phone_action(tname)) {
                    add("phone_action", tname, params);
                } else {
                    invalid_names.push_back(tname);
                }
            }
            if (truncated) warnings.push_back("planner_truncated");
            for (const auto& n : invalid_names) warnings.push_back("planner_invalid_tool:" + n);
            if (tools.empty() && !calls.empty()) {
                // The planner answered in-protocol but no call was legal: fail safe.
                unhandled = true;
                scene_description = "维护层 planner 没有给出可执行的合法工具（“" + utf8_truncate(doing, 40) +
                                    "”）；环境保持不变：" + env_summary() + "。";
                warnings.push_back("planner_invalid_tools");
            }
        }
    }

    if (planned_by_llm) {
        // LLM plans must obey the same sleep continuity precheck as the rule
        // planner. A blocked plan never mutates the environment and returns the
        // scene description + missing steps (handled by the `blocked` path).
        bool has_sleep = false;
        for (const auto& t : tools) {
            if (t.name == "sleep") {
                has_sleep = true;
                break;
            }
        }
        if (has_sleep) {
            if (jbool(body, "asleep", false)) {
                // Mirror the rule planner's already-asleep guard (no standby loop re-run).
                for (auto& t : tools) {
                    if (t.name == "sleep") {
                        t.name = "noop";
                        t.target = "";
                        t.params = json{{"observation", "你已经睡着了（待机中）。"}};
                    }
                }
            } else if (!sleep_precheck_blocked()) {
                // Mirror the rule planner: put the phone down before sleeping if
                // it is still in hand (only when the preconditions actually pass).
                if (phone_held) {
                    bool has_put = false;
                    for (const auto& t : tools) {
                        if (t.name == "put_phone") {
                            has_put = true;
                            break;
                        }
                    }
                    if (!has_put) tools.insert(tools.begin(), MTool{"put_phone", "", json::object()});
                }
            }
        }
    }

    if (!planned_by_llm) {
    if (is_get_up) {
        if (!in_bed) add("noop", "", json{{"observation", "你已经不在床上了。"}});
        else add("get_up");
    } else if (is_sleep) {
        if (jbool(body, "asleep", false)) {
            add("noop", "", json{{"observation", "你已经睡着了（待机中）。"}});
        } else if (!sleep_precheck_blocked()) {
            // Put the phone down before sleeping if it is still in hand.
            if (phone_held) add("put_phone");
            add("sleep");
        }
    } else if (is_eat) {
        if (scene != "home") {
            set_blocked("你还在外面，不能直接吃饭；先回家进厨房，再坐下吃饭。", {"回家/进厨房"});
        } else if (in_bed) {
            set_blocked("你还在床上，先下床再去厨房吃饭。", {"下床"});
        } else {
            add("eat");
        }
    } else if (is_walk) {
        if (in_bed) {
            set_blocked("你还在床上，先下床、换鞋出门，才能在路上走。", {"下床", "换鞋", "出门"});
        } else if (scene == "street") {
            add("walk_road");
        } else {
            add("put_on_shoes");
            add("open_door");
            add("go_out");
            add("walk_road");
        }
    } else if (is_go_out) {
        if (in_bed) {
            set_blocked("你还在床上，先下床、换鞋、开门才能出门。", {"下床", "换鞋", "开门"});
        } else if (scene == "street") {
            add("noop", "", json{{"observation", "你已经在街边了。"}});
        } else {
            add("put_on_shoes");
            add("open_door");
            add("go_out");
        }
    } else if (is_go_home) {
        if (scene == "home") {
            add("noop", "", json{{"observation", "你已经在家了。"}});
        } else {
            add("go_home");
            add("close_door");
            add("take_off_shoes");
        }
    } else if (is_phone_put) {
        add("put_phone");
    } else if (is_phone_look) {
        add("use_phone");  // self-contained: takes the phone first if needed
    } else if (is_phone_take) {
        add("take_phone");
    } else if (is_wash || is_brush) {
        if (scene != "home") {
            set_blocked("你还在外面，得先回家再到洗手间洗漱。", {"回家", "走到洗手间"});
        } else {
            add("move_to", "", json{{"location", "bathroom"}});
            if (is_wash) add("wash_face");
            if (is_brush || has_any(dlow, {"洗漱"})) add("brush_teeth");
        }
    } else if (is_shoes_off) {
        if (scene != "home") set_blocked("你还在外面，先回家到玄关再换鞋。", {"回家", "到玄关"});
        else {
            add("move_to", "", json{{"location", "door"}});
            add("take_off_shoes");
            // "脱鞋，走回卧室" style: one doing phrase may include the next immediate
            // movement; execute both coherently (still one immediate step over all).
            if (has_any(dlow, {"卧室", "房间", "床边", "床上", "bedroom", "bed"})) {
                add("move_to", "", json{{"location", "bedroom"}});
            }
        }
    } else if (is_shoes_on) {
        if (scene != "home") set_blocked("你已经在外面了；要穿鞋请先回家。", {"回家"});
        else { add("move_to", "", json{{"location", "door"}}); add("put_on_shoes"); }
    } else if (is_open_door) {
        if (scene != "home") set_blocked("门在屋里，先回家再到玄关开门。", {"回家"});
        else { add("move_to", "", json{{"location", "door"}}); add("open_door"); }
    } else if (is_close_door) {
        if (scene != "home") set_blocked("门在屋里，先回家再到玄关关门。", {"回家"});
        else { add("move_to", "", json{{"location", "door"}}); add("close_door"); }
    } else if (is_read) {
        if (scene != "home") set_blocked("你还在外面，先回家再到书桌旁看书。", {"回家"});
        else { add("move_to", "", json{{"location", "desk"}}); add("read"); }
    } else if (is_clean) {
        if (scene != "home") set_blocked("你还在外面，先回家再到厨房收拾。", {"回家"});
        else { add("move_to", "", json{{"location", "kitchen"}}); add("clean"); }
    } else if (is_cook) {
        if (scene != "home") set_blocked("你还在外面，先回家再到厨房做饭。", {"回家"});
        else { add("move_to", "", json{{"location", "kitchen"}}); add("cook"); }
    } else if (is_look) {
        add("look");
    } else if (is_rest || rest_prep) {
        if (scene != "home") set_blocked("你还在外面，先回家再到卧室休息。", {"回家"});
        else { add("move_to", "", json{{"location", "bedroom"}}); add("rest"); }
    } else if (is_answer_only || (is_neutral && !has_msg_verb && !(is_answer_only && has_payload))) {
        std::string note = "你回应着，没有做改变环境的动作。";
        if (has_any(dlow, {"noop", "none", "nothing", "无动作", "不做动作", "什么都不做", "什么也不做", "保持不动", "没事做"})) {
            note = "你没有做改变环境的动作。";
        } else if (has_any(dlow, {"待在", "待着", "留在", "站在原地", "坐在", "坐着", "靠坐"})) note = "你待在原地，没有走动。";
        else if (has_any(dlow, {"时间"})) note = "你留意了一下时间，环境没有变化。";
        else if (has_any(dlow, {"天气"})) note = "你留意了一下天气，环境没有变化。";
        else if (has_any(dlow, {"聊天", "说说话", "陪着你"})) note = "你陪着对方说话，没有改变环境。";
        add("noop", "", json{{"observation", note}});
    } else if (is_send) {
        json params = {{"content", after_colon(doing)}};
        if (has_any(dlow, {"qq", "qq上", "扣扣"})) params["channel"] = "qq";
        else if (has_any(dlow, {"微信", "wechat"})) params["channel"] = "wechat";
        else if (has_any(dlow, {"短信", "sms"})) params["channel"] = "sms";
        else params["channel"] = "web";
        add("send_message", "", params);
    } else if (has_any(dlow, {"去厨房", "到厨房", "走向厨房"})) {
        if (scene != "home") set_blocked("你还在外面，先回家。", {"回家"});
        else add("move_to", "", json{{"location", "kitchen"}});
    } else if (has_any(dlow, {"去卧室", "到卧室", "去床边", "回卧室", "回房间", "去房间", "到床上", "上床"})) {
        if (scene != "home") set_blocked("你还在外面，先回家。", {"回家"});
        else add("move_to", "", json{{"location", "bedroom"}});
    } else if (has_any(dlow, {"去洗手间", "去卫生间", "去厕所", "到洗手间", "去浴室"})) {
        if (scene != "home") set_blocked("你还在外面，先回家。", {"回家"});
        else add("move_to", "", json{{"location", "bathroom"}});
    } else if (has_any(dlow, {"去门口", "去玄关", "到门口", "走到门口"})) {
        if (scene != "home") set_blocked("你还在外面，先回家。", {"回家"});
        else add("move_to", "", json{{"location", "door"}});
    } else if (has_any(dlow, {"去书桌", "到书桌", "去桌边", "走到书桌"})) {
        if (scene != "home") set_blocked("你还在外面，先回家。", {"回家"});
        else add("move_to", "", json{{"location", "desk"}});
    } else if (is_phone_take || has_any(dlow, {"拿手机", "手机"})) {
        if (has_any(dlow, {"拿", "取", "拿起"})) add("take_phone");
        else add("use_phone");  // just "手机" → look at phone
    } else if (has_any(dlow, {"拿起", "拿", "取"}) && has_any(dlow, {"书", "鱼", "锅", "冰箱", "book", "fish", "pot"})) {
        std::string target = "book";
        if (has_any(dlow, {"鱼", "fish"})) target = "fridge_fish_01";
        else if (has_any(dlow, {"锅", "pot"})) target = "pot";
        add("take_item", target);
    } else if (has_any(dlow, {"放下", "放回", "放到", "放进", "放入", "搁"}) && has_any(dlow, {"书", "鱼", "锅", "book", "fish", "pot"})) {
        std::string target = "book";
        if (has_any(dlow, {"鱼", "fish"})) target = "fridge_fish_01";
        else if (has_any(dlow, {"书", "book"})) target = "book";
        else if (has_any(dlow, {"锅", "pot"})) target = "pot";
        json p = {{"target", target}};
        // Container keyword applies to any target except the pot itself ("把锅放下"
        // means put the pot on the desk, not inside itself).
        if (has_any(dlow, {"锅", "pot"}) && target != "pot") p["container"] = "pot";
        else if (has_any(dlow, {"冰箱", "fridge"})) p["container"] = "fridge";
        else p["container"] = "desk";
        add("put_item", target, p);
    } else if (has_any(dlow, {"窗外", "窗边", "窗台", "窗前", "window", "看看外面", "看外面", "望向外面"})) {
        // Harmless attention/observation phrases real models often emit ("望向窗外",
        // "走到窗边看看外面"): a look at the window never changes the environment.
        std::string nobs = in_bed ? "你躺在床上，望向窗外看了一会儿。"
                          : (has_any(dlow, {"走到窗", "走到窗前", "去窗边", "到窗边", "去窗台", "走到阳台", "走到阳台边"})
                                 ? "你走到窗边，看了看外面。"
                                 : "你望向窗外看了一会儿。");
        add("noop", "", json{{"observation", nobs}});
    } else if (has_any(dlow, {"躺在床上", "躺着", "继续躺", "躺一会", "躺会儿", "赖床"})) {
        if (in_bed) add("noop", "", json{{"observation", "你正躺在床上，没有起身。"}});
        else if (scene == "home") { add("move_to", "", json{{"location", "bedroom"}}); add("rest"); }
        else set_blocked("你还在外面，不能躺下；先回家到卧室。", {"回家", "走到卧室"});
    } else if (has_any(dlow, {"发呆", "愣神", "出神", "走神"})) {
        add("noop", "", json{{"observation", "你发了会儿呆，什么也没做。"}});
    } else if (has_any(dlow, {"注册道具", "注册"})) {
        // "注册道具：雨伞[@kitchen]" — optional @location for direct tool calls.
        std::string spec = after_colon(doing);
        std::string rname = spec;
        std::string rloc = location;
        size_t at = spec.rfind('@');
        if (at != std::string::npos) {
            std::string tail_loc = trim(spec.substr(at + 1));
            std::string head = trim(spec.substr(0, at));
            if (!tail_loc.empty() && !head.empty()) {
                rname = head;
                rloc = tail_loc;
            }
        }
        add("register_prop", "", json{{"name", rname}, {"location", rloc}});
    } else {
        unhandled = true;
        scene_description = "维护层没有匹配到需要改变环境的动作（“" + utf8_truncate(doing, 40) + "”）；环境保持不变：" + env_summary() + "。";
    }
    }  // !planned_by_llm (rule planner)
    planner_meta["steps"] = static_cast<int>(tools.size());

    // If a specific tool was requested directly (maintenance_act tool=...), the
    // caller passes it encoded as doing text; handled by the planner above.

    // ---- blocked: no mutation, return a scene description -----------------
    if (blocked) {
        json blocked_action = {{"index", 0}, {"intent", "blocked"}, {"target", ""}, {"ok", false},
                               {"status", "blocked"}, {"blocked", true}, {"missing", missing},
                               {"observation", scene_description}, {"error", ""},
                               {"effects", json::object()}, {"action_id", nullptr}, {"ledger_status", "blocked"}};
        action_results.push_back(blocked_action);
        warnings.push_back("maintenance_blocked");
        world_update = scene_description;
        json env_now = surroundings_locked(false);
        if (roleplay) restore_env_snapshot(rp_snapshot);  // viewing env may materialize anchors
        if (!roleplay) {
            // Blocked step still refreshes the world narrative (it must say nothing changed).
            refresh_world_narrative_locked(thread_id, doing, thought, json::array(), true, false, event_ids);
            env_now = surroundings_locked(false);
        }
        EventInput me;
        me.topic = "maintenance_result";
        me.producer = "maintenance";
        me.thread_id = thread_id;
        me.roleplay = roleplay;
        me.payload = {{"thought", utf8_truncate(thought, 600)}, {"doing", utf8_truncate(doing, 200)},
                      {"blocked", true}, {"unhandled", false}, {"missing", missing},
                      {"simulated", roleplay}, {"tools", json::array()}, {"world_update", world_update},
                      {"scene_description", scene_description},
                      {"environment", {{"position", env_now["position"]}, {"summary", env_now["summary"]},
                                       {"time", env_now.value("time", json(nullptr))}}},
                      {"planner", planner_meta}, {"trace", trace},
                      {"action_ids", json::array()}, {"prop_ids", json::array()}};
        json mev = events_.append(me);
        event_ids.push_back(mev["id"]);
        maintenance_out = {{"ok", false}, {"blocked", true}, {"unhandled", false}, {"doing", doing},
                           {"thought", thought}, {"missing", missing}, {"tools", json::array()},
                           {"world_update", world_update}, {"scene_description", scene_description},
                           {"event_id", mev["id"]}, {"environment", env_now},
                           {"simulated", roleplay}, {"roleplay", roleplay},
                           {"planner", planner_meta}, {"trace", trace}};
        return maintenance_out;
    }

    // ---- helpers used by tool execution -----------------------------------
    auto emit_prop_event = [&](const std::string& sc, const json& added, const std::string& reason) {
        if (!added.is_array() || added.empty()) return;
        EventInput pe;
        pe.topic = "prop_registered";
        pe.producer = "maintenance";
        pe.thread_id = thread_id;
        pe.roleplay = roleplay;
        pe.payload = {{"scene", sc}, {"reason", reason}, {"props", added}};
        for (const auto& p : added) if (p.is_object()) prop_ids.push_back(jstr(p, "id", ""));
        json pev = events_.append(pe);
        event_ids.push_back(pev["id"]);
    };

    auto add_world_event = [&](const std::string& intent, const std::string& target, const json& params,
                               const json& result, const std::string& tool_name) -> json {
        bool ok = jbool(result, "ok", false);
        std::string status = jstr(result, "status", ok ? "executed" : "failed");
        std::string error = jstr(result, "error", "");
        json act = ledger_.record("world", intent, target, params, status, result,
                                  result.value("effects", json::object()), thread_id, "maintenance", roleplay,
                                  {}, "", error);
        action_ids.push_back(act["id"]);
        int idx = static_cast<int>(action_results.size());
        EventInput we;
        we.topic = "world_action";
        we.producer = "maintenance";
        we.thread_id = thread_id;
        we.roleplay = roleplay;
        we.payload = {{"action_id", act["id"]}, {"index", idx}, {"intent", intent}, {"target", target},
                      {"params", params}, {"status", status}, {"ok", ok},
                      {"simulated", jbool(result, "simulated", false)}, {"roleplay", roleplay},
                      {"effects", result.value("effects", json::object())},
                      {"observation", jstr(result, "observation", "")}, {"error", error},
                      {"tool", tool_name}};
        json wev = events_.append(we);
        event_ids.push_back(wev["id"]);
        std::string obs = jstr(result, "observation", "");
        if (ok && !roleplay && !obs.empty()) {
            EventInput wo;
            wo.topic = "world_observed";
            wo.producer = "maintenance";
            wo.thread_id = thread_id;
            wo.cues = extract_cues(obs);
            wo.payload = {{"action_id", act["id"]}, {"intent", intent}, {"target", target},
                          {"observation", obs}, {"source", "maintenance"}};
            event_ids.push_back(events_.append(wo)["id"]);
        }
        action_results.push_back({{"index", idx}, {"intent", intent}, {"target", target}, {"ok", ok},
                                  {"status", status}, {"simulated", jbool(result, "simulated", false)},
                                  {"roleplay", roleplay}, {"effects", result.value("effects", json::object())},
                                  {"observation", obs}, {"error", error}, {"action_id", act["id"]},
                                  {"ledger_status", status}, {"tool", tool_name}, {"kind", "world"}});
        executed_actions.push_back({{"intent", intent}, {"target", target}, {"params", params},
                                    {"kind", "world"}, {"tool", tool_name},
                                    {"simulated", jbool(result, "simulated", false) || roleplay}});
        if (!ok) {
            ++actions_failed;
            warnings.push_back("action_failed:" + intent);
        }
        return result;
    };

    auto run_world = [&](const std::string& tool_name, const std::string& intent, const std::string& target,
                         const json& params) -> json {
        // Roleplay: WorldStore returns a simulated result and does not mutate the
        // world/phone tables; maintenance snapshots/restores its own env tables.
        json r = execute_action_locked(intent, target, params, thread_id, "maintenance", roleplay);
        for (const auto& e : r.value("delivered_event_ids", json::array())) {
            if (e.is_string()) event_ids.push_back(e.get<std::string>());
        }
        return add_world_event(intent, target, params, r, tool_name);
    };

    auto add_maint_result = [&](const std::string& tool, const std::string& target, const json& params,
                                bool ok, const json& effects, const std::string& observation,
                                const std::string& error = "") -> json {
        int idx = static_cast<int>(action_results.size());
        json res = {{"ok", ok}, {"status", ok ? "executed" : "failed"}, {"tool", tool},
                    {"intent", tool}, {"target", target}, {"params", params},
                    {"effects", effects}, {"observation", observation}, {"error", error}};
        json act = ledger_.record("maintenance", tool, target, params, ok ? "executed" : "failed",
                                  res, effects, thread_id, "maintenance", roleplay, {}, "", error);
        action_ids.push_back(act["id"]);
        EventInput me;
        me.topic = "maintenance_action";
        me.producer = "maintenance";
        me.thread_id = thread_id;
        me.roleplay = roleplay;
        me.payload = {{"action_id", act["id"]}, {"tool", tool}, {"target", target}, {"params", params},
                      {"status", ok ? "executed" : "failed"}, {"ok", ok}, {"effects", effects},
                      {"observation", observation}, {"error", error}};
        json mev = events_.append(me);
        event_ids.push_back(mev["id"]);
        action_results.push_back({{"index", idx}, {"intent", tool}, {"target", target}, {"ok", ok},
                                  {"status", ok ? "executed" : "failed"}, {"simulated", roleplay},
                                  {"roleplay", roleplay}, {"effects", effects}, {"observation", observation},
                                  {"error", error}, {"action_id", act["id"]}, {"ledger_status", ok ? "executed" : "failed"},
                                  {"tool", tool}, {"kind", "maintenance"}});
        executed_actions.push_back({{"intent", tool}, {"target", target}, {"params", params},
                                    {"kind", "maintenance"}, {"tool", tool}, {"simulated", roleplay}});
        return res;
    };

    auto set_phone_screen = [&](const std::string& screen, const std::string& app, const std::string& title,
                                const json& lines) {
        json p = phone_object(db_);
        json st = p.value("state", json::object());
        if (!st.is_object()) st = json::object();
        st["screen"] = screen;
        st["app"] = app;
        st["screen_title"] = title;
        st["screen_lines"] = lines;
        st["screen_updated_at"] = now_iso();
        save_phone_state(db_, st);
        body["phone_screen"] = screen;
    };

    auto mark_take = [&](const std::string& item) {
        body["holding"] = item;
    };
    auto mark_put = [&]() { body["holding"] = nullptr; };

    // ---- execute tools ----------------------------------------------------
    bool tool_failed = false;
    for (const auto& t : tools) {
        tool_names.push_back(t.name);
        std::string obs;
        std::string phone_code;  // Phone Runtime failure code (phone_action only)
        json effects = json::object();
        bool ok = true;
        if (t.name == "noop") {
            obs = jstr(t.params, "observation", "环境没有变化。");
            add_maint_result("noop", "", t.params, true, json::object(), obs);
        } else if (t.name == "move_to") {
            std::string to = jstr(t.params, "location", "room");
            if (scene != "home") { ok = false; obs = "你还在外面，不能在家里移动。"; }
            else if (to != "room" && to != "desk" && to != "kitchen" && to != "bedroom" && to != "door" && to != "bathroom") {
                ok = false; obs = "没有这个地方：" + to;
            } else {
                location = to;
                if (jbool(body, "in_bed", false)) {
                    // Getting up/moving around means leaving the bed.
                    body["in_bed"] = false;
                    body["awake_reason"] = "";
                }
                obs = "走到了" + place_name(scene, location) + "。";
                effects = {{"location", location}};
            }
            add_maint_result("move_to", location, t.params, ok, effects, obs, ok ? "" : obs);
        } else if (t.name == "put_on_shoes") {
            if (scene != "home") { ok = false; obs = "你还在外面，不能回家穿鞋。"; }
            else { body["shoes_on"] = true; mark_put(); obs = "在玄关换上了鞋，准备出门。"; effects = {{"shoes_on", true}}; }
            add_maint_result("put_on_shoes", "shoes", t.params, ok, effects, obs, ok ? "" : obs);
        } else if (t.name == "take_off_shoes") {
            if (scene != "home") { ok = false; obs = "你还在外面，先回家到玄关再换鞋。"; }
            else { body["shoes_on"] = false; obs = "在玄关换了鞋，把鞋放回鞋柜。"; effects = {{"shoes_on", false}}; }
            add_maint_result("take_off_shoes", "shoes", t.params, ok, effects, obs, ok ? "" : obs);
        } else if (t.name == "open_door") {
            if (scene != "home") { ok = false; obs = "门在屋里，你还在外面。"; }
            else { body["door_open"] = true; obs = "打开了家门。"; effects = {{"door_open", true}}; }
            add_maint_result("open_door", "door", t.params, ok, effects, obs, ok ? "" : obs);
        } else if (t.name == "close_door") {
            if (scene != "home") { ok = false; obs = "门在屋里，你还在外面。"; }
            else { body["door_open"] = false; obs = "关好了家门。"; effects = {{"door_open", false}}; }
            add_maint_result("close_door", "door", t.params, ok, effects, obs, ok ? "" : obs);
        } else if (t.name == "go_out") {
            if (scene != "home") { ok = false; obs = "你已经在外面了。"; }
            else if (!jbool(body, "shoes_on", false)) { ok = false; obs = "还没穿鞋，不能出门。"; }
            else if (!jbool(body, "door_open", false)) { ok = false; obs = "门还关着，先开门。"; }
            else if (jbool(body, "in_bed", false)) { ok = false; obs = "你还在床上，先下床。"; }
            else {
                scene = "street";
                location = "sidewalk";
                body["in_bed"] = false;
                json added = ensure_props(db_, "street");
                emit_prop_event("street", added, "go_out");
                obs = "推门出去，来到街边。";
                effects = {{"scene", scene}, {"location", location}, {"props_registered", added}};
            }
            add_maint_result("go_out", "street", t.params, ok, effects, obs, ok ? "" : obs);
        } else if (t.name == "walk_road") {
            if (scene != "street") { ok = false; obs = "你还没出门，不能在路上走。"; }
            else {
                json added = ensure_props(db_, "street");
                emit_prop_event("street", added, "walk_road");
                location = "road";
                obs = "走在路上：脚下是路面，旁边有人行道、电线杆、路灯和斑马线。";
                effects = {{"location", "road"}, {"props_registered", added}};
            }
            add_maint_result("walk_road", "road", t.params, ok, effects, obs, ok ? "" : obs);
        } else if (t.name == "go_home") {
            if (scene != "street") { ok = false; obs = "你已经在家了。"; }
            else {
                scene = "home";
                location = "door";
                body["in_bed"] = false;
                json added = ensure_props(db_, "home");
                emit_prop_event("home", added, "go_home");
                obs = "回到了家里，站在玄关。";
                effects = {{"scene", "home"}, {"location", "door"}};
            }
            add_maint_result("go_home", "home", t.params, ok, effects, obs, ok ? "" : obs);
        } else if (t.name == "wash_face") {
            if (scene != "home") { ok = false; obs = "你还在外面，得先回家。"; }
            else {
                location = "bathroom";
                body["face_washed"] = true;
                obs = "在洗手台前洗了把脸，清醒了不少。";
                effects = {{"face_washed", true}};
            }
            add_maint_result("wash_face", "sink", t.params, ok, effects, obs, ok ? "" : obs);
        } else if (t.name == "brush_teeth") {
            if (scene != "home") { ok = false; obs = "你还在外面，得先回家。"; }
            else {
                location = "bathroom";
                body["teeth_brushed"] = true;
                obs = "认真刷了牙。";
                effects = {{"teeth_brushed", true}};
            }
            add_maint_result("brush_teeth", "toothbrush", t.params, ok, effects, obs, ok ? "" : obs);
        } else if (t.name == "take_phone") {
            json ph = phone_object(db_);
            if (jstr(ph, "location", "") == "held") {
                obs = "手机已经在手上了。";
                if (!(body.contains("holding") && body["holding"].is_string() && !jstr(body, "holding", "").empty())) {
                    mark_take("phone");
                }
                add_maint_result("take_phone", "phone", t.params, true, json{{"already_held", true}}, obs);
            } else {
                json r = run_world("take_phone", "take", "phone", json::object());
                ok = jbool(r, "ok", false);
                obs = jstr(r, "observation", "");
                if (ok) {
                    mark_take("phone");
                    body["phone_screen"] = "on";
                }
            }
        } else if (t.name == "use_phone") {
            json ph = phone_object(db_);
            if (jstr(ph, "location", "") != "held") {
                // Real-world feel: reaching for the phone is part of "看手机".
                json tr = run_world("take_phone", "take", "phone", json::object());
                if (!jbool(tr, "ok", false)) {
                    ok = false; obs = "手机拿不起来，得先看看手机在哪。";
                    add_maint_result("use_phone", "phone", t.params, ok, json::object(), obs, obs);
                } else {
                    mark_take("phone");
                    body["phone_screen"] = "on";
                }
            }
            if (ok) {
                json r = run_world("phone_look", "phone_look", "phone", json::object());
                ok = jbool(r, "ok", false);
                if (ok) {
                    int unanswered = static_cast<int>(db_.scalar_int("SELECT COUNT(*) AS n FROM phone_messages WHERE status='delivered'"));
                    int pending = static_cast<int>(db_.scalar_int("SELECT COUNT(*) AS n FROM phone_messages WHERE status='pending'"));
                    std::string screen = "home";
                    std::string app;
                    json lines = json::array();
                    if (unanswered > 0 || pending > 0) {
                        screen = "chat";
                        auto rows = db_.query("SELECT * FROM phone_messages WHERE status IN ('delivered','pending') ORDER BY rowid DESC LIMIT 4");
                        for (const auto& m : rows) {
                            std::string sender = jstr(m, "sender", jstr(m, "user_id", "?"));
                            if (app.empty()) app = jstr(m, "platform", "消息") + "·" + sender;
                            lines.push_back("[" + jstr(m, "platform", "?") + "·" + sender + "] " + utf8_truncate(jstr(m, "content", ""), 70));
                        }
                    } else {
                        lines = json::array({"QQ", "微信", "相机", "设置"});
                    }
                    std::string title = screen == "chat" ? ("聊天（" + app + "，" + std::to_string(unanswered + pending) + " 条待处理）") : "主屏";
                    set_phone_screen(screen, app, title, lines);
                    mark_take("phone");
                    obs = "手机屏幕：" + title + "；" + (screen == "chat" ? "看到了新消息。" : "没有新消息。");
                    effects = {{"screen", screen}, {"app", app}, {"screen_title", title}, {"screen_lines", lines}};
                    add_maint_result("use_phone", "phone", t.params, true, effects, obs);
                } else {
                    add_maint_result("use_phone", "phone", t.params, false, json::object(), "手机屏幕没能亮起来。", "phone_look failed");
                }
            }
        } else if (t.name == "put_phone") {
            if (jstr(phone_object(db_), "location", "") != "held") {
                obs = "手机本来就不在手上。";
                add_maint_result("put_phone", "phone", t.params, true, json{{"already_put", true}}, obs);
            } else {
                json r = run_world("put_phone", "put", "phone", json{{"container", "desk"}});
                ok = jbool(r, "ok", false);
                obs = jstr(r, "observation", "");
                if (ok) {
                    set_phone_screen("home", "", "主屏", json::array());
                    mark_put();
                    body["phone_screen"] = "home";
                }
            }
        } else if (t.name == "eat") {
            if (scene != "home") { ok = false; obs = "你还在外面，不能吃饭。"; }
            else if (jbool(body, "in_bed", false)) { ok = false; obs = "你还在床上，先下床。"; }
            else {
                location = "kitchen";
                json fish = world_.get_object("fridge_fish_01").value_or(json(nullptr));
                json fridge = world_.get_object("fridge").value_or(json(nullptr));
                bool fish_in_fridge = false;
                if (fridge.is_object() && fridge.contains("inventory") && fridge["inventory"].is_array()) {
                    for (const auto& x : fridge["inventory"]) if (x == "fridge_fish_01") fish_in_fridge = true;
                }
                bool fish_in_pot = fish.is_object() && jstr(fish, "location", "") == "pot";
                std::string how = "在厨房简单吃了点东西";
                if (fish_in_fridge) {
                    json cr = run_world("cook", "cook", "pot", json::object());
                    if (jbool(cr, "ok", false)) {
                        how = "把鱼做好，在餐桌旁吃了饭";
                        run_world("clean", "clean", "pot", json::object());
                    } else {
                        how = "在厨房吃了点东西（鱼没做成）";
                    }
                } else if (fish_in_pot) {
                    how = "把锅里的鱼吃了，在餐桌旁吃了饭";
                    run_world("clean", "clean", "pot", json::object());
                }
                body["ate"] = true;
                body["in_bed"] = false;
                obs = how + "；餐桌、碗筷都摆好了。";
                effects = {{"ate", true}, {"location", "kitchen"}, {"props", json::array({"dining_table", "bowl", "chopsticks"})}};
                add_maint_result("eat", "dining_table", t.params, true, effects, obs);
            }
            if (!ok) add_maint_result("eat", "dining_table", t.params, false, json::object(), obs, obs);
        } else if (t.name == "sleep") {
            // Planner already prechecked; double-check here for direct tool calls.
            bool ready = scene == "home" && !jbool(body, "shoes_on", false) && jbool(body, "face_washed", false) &&
                         jbool(body, "teeth_brushed", false) && !jbool(body, "door_open", false) &&
                         location == "bedroom";
            if (!ready) {
                ok = false;
                obs = "睡前准备还没完成：需要在家、换鞋、洗脸、刷牙、关门并走到卧室床边。";
                add_maint_result("sleep", "bed", t.params, false, json::object(), obs, obs);
            } else {
                // Consciousness decided sleep; maintenance layer now owns the loop:
                // stand by until morning, evaluate grounded night events, update world.
                location = "bedroom";
                body["in_bed"] = true;
                body["asleep"] = true;
                body["awake_reason"] = "";
                save_agent(db_, scene, location, body);
                daylog_record(db_, cfg_, "sleep", "躺下睡觉");
                sleep_info = standby_sleep_locked(thread_id, roleplay, event_ids);
                obs = jstr(sleep_info, "world_update", "");
                effects = sleep_info.value("effects", json::object());
                add_maint_result("sleep", "bed", t.params, true, effects, obs);
                reload_agent();
            }
        } else if (t.name == "get_up") {
            body["in_bed"] = false;
            body["asleep"] = false;
            body["awake_reason"] = "";
            location = "bedroom";
            obs = "从床上起来，走到床边。";
            effects = {{"in_bed", false}};
            add_maint_result("get_up", "bed", t.params, true, effects, obs);
        } else if (t.name == "read") {
            json r = run_world("read", "read", "book", json::object());
            ok = jbool(r, "ok", false);
            obs = jstr(r, "observation", obs);
            if (!ok) add_maint_result("read", "book", t.params, false, json::object(), obs, obs);
        } else if (t.name == "clean") {
            json r = run_world("clean", "clean", "pot", json::object());
            ok = jbool(r, "ok", false);
            obs = jstr(r, "observation", obs);
            if (!ok) add_maint_result("clean", "pot", t.params, false, json::object(), obs, obs);
        } else if (t.name == "cook") {
            json r = run_world("cook", "cook", "pot", json::object());
            ok = jbool(r, "ok", false);
            obs = jstr(r, "observation", obs);
            if (!ok) add_maint_result("cook", "pot", t.params, false, json::object(), obs, obs);
        } else if (t.name == "rest") {
            json r = run_world("rest", "rest", "bed", json::object());
            ok = jbool(r, "ok", false);
            obs = jstr(r, "observation", obs);
            if (ok) { body["in_bed"] = true; effects = {{"in_bed", true}}; }
            if (!ok) add_maint_result("rest", "bed", t.params, false, json::object(), obs, obs);
        } else if (t.name == "look") {
            json r = run_world("look", "look", "room", json::object());
            ok = jbool(r, "ok", false);
            obs = jstr(r, "observation", obs);
            if (!ok) add_maint_result("look", "room", t.params, false, json::object(), obs, obs);
        } else if (t.name == "take_item") {
            json r = run_world("take_item", "take", t.target, json::object());
            ok = jbool(r, "ok", false);
            obs = jstr(r, "observation", obs);
            if (ok) mark_take(t.target);
            if (!ok) add_maint_result("take_item", t.target, t.params, false, json::object(), obs, obs);
        } else if (t.name == "put_item") {
            std::string container = jstr(t.params, "container", "desk");
            json r = run_world("put_item", "put", t.target, json{{"container", container}});
            ok = jbool(r, "ok", false);
            obs = jstr(r, "observation", obs);
            if (ok) mark_put();
            if (!ok) add_maint_result("put_item", t.target, t.params, false, json::object(), obs, obs);
        } else if (t.name == "send_message") {
            std::string content = trim(jstr(t.params, "content", ""));
            if (content.empty()) content = "好的";
            std::string channel = jstr(t.params, "channel", "web");
            if (roleplay) {
                // Simulation only: do not enqueue real Outbox items.
                obs = "（角色扮演模拟）会把消息发到 " + channel + "：" + utf8_truncate(content, 40) + "（不真正入 Outbox）。";
                effects = {{"simulated", true}, {"channel", channel}};
                add_maint_result("send_message", channel, t.params, true, effects, obs);
            } else {
            bool replied = false;
            // "回复他/回复小林/回消息" replies to the latest delivered external
            // message via phone_reply; an explicit "回复用户/回你" targets the user
            // and goes through the generic Outbox (web→user) path instead.
            if (phone_held && has_any(dlow, {"回", "reply"}) && !has_any(dlow, {"发给", "告诉", "通知"}) &&
                !has_any(dlow, {"回复用户", "回用户", "回复你", "回你"})) {
                // Reply to the latest delivered external message via phone_reply → Outbox.
                auto msg = db_.one("SELECT * FROM phone_messages WHERE status='delivered' ORDER BY rowid DESC LIMIT 1");
                if (msg) {
                    json p = {{"content", content}, {"message_id", jstr(*msg, "id", "")}};
                    json r = run_world("send_message", "phone_reply", "phone", p);
                    ok = jbool(r, "ok", false);
                    obs = ok ? ("在手机上回复了 " + jstr(*msg, "sender", jstr(*msg, "user_id", "对方")) + "：" + utf8_truncate(content, 40)) : "回复失败。";
                    effects = r.value("effects", json::object());
                    replied = ok;
                    if (ok) {
                        // Refresh the phone screen after replying (replied messages are no
                        // longer "待回复"; the chat screen still lists the thread).
                        int un = static_cast<int>(db_.scalar_int("SELECT COUNT(*) AS n FROM phone_messages WHERE status='delivered'"));
                        int pe = static_cast<int>(db_.scalar_int("SELECT COUNT(*) AS n FROM phone_messages WHERE status='pending'"));
                        auto rows = db_.query("SELECT * FROM phone_messages WHERE status IN ('delivered','pending','replied') ORDER BY rowid DESC LIMIT 4");
                        json lines = json::array();
                        std::string app2;
                        for (const auto& m : rows) {
                            std::string sender = jstr(m, "sender", jstr(m, "user_id", "?"));
                            if (app2.empty()) app2 = jstr(m, "platform", "消息") + "·" + sender;
                            lines.push_back("[" + jstr(m, "platform", "?") + "·" + sender + "][" + jstr(m, "status", "") + "] " +
                                            utf8_truncate(jstr(m, "content", ""), 70));
                        }
                        std::string title = "聊天（" + app2 + "，" + std::to_string(un + pe) + " 条待处理）";
                        set_phone_screen("chat", app2, title, lines);
                        effects["screen"] = "chat";
                        effects["screen_title"] = title;
                    }
                    if (!ok) add_maint_result("send_message", "phone", t.params, false, json::object(), obs, obs);
                }
            }
            if (!replied) {
                std::string to = "user";
                // "给<recipient>发消息：..." / "发消息到qq给<recipient>：..." → recipient;
                // "给我..." or no 给-clause → the user.
                {
                    size_t gpos = doing.find("给");
                    size_t cpos = doing.find("：");
                    if (cpos == std::string::npos) cpos = doing.find(":");
                    size_t glen = std::string("给").size();
                    if (gpos != std::string::npos && (cpos == std::string::npos || gpos < cpos) &&
                        (cpos == std::string::npos || cpos > gpos + glen)) {
                        std::string seg = trim(doing.substr(gpos + glen, (cpos == std::string::npos ? doing.size() : cpos) - gpos - glen));
                        for (const char* suf : {"发消息", "发信息", "发个消息", "回消息", "回一句", "说"}) {
                            std::string s = suf;
                            if (ends_with(seg, s)) {
                                seg = trim(seg.substr(0, seg.size() - s.size()));
                                break;
                            }
                        }
                        if (!seg.empty() && seg.rfind("我", 0) != 0) to = seg;
                    }
                }
                if (to == "user" && has_any(dlow, {"小林"})) to = "小林";
                json target = {{"channel", channel}, {"to", to}};
                try {
                    json item = outbox_.enqueue(target, content, "reply", thread_id, "", {});
                    EventInput oe;
                    oe.topic = "outbox_enqueued";
                    oe.producer = "maintenance";
                    oe.thread_id = thread_id;
                    oe.payload = {{"outbox_id", item["id"]}, {"target", item["target"]}, {"content", item["content"]},
                                  {"kind", item["kind"]}, {"status", "pending"}, {"origin", "maintenance"}};
                    event_ids.push_back(events_.append(oe)["id"]);
                    outbox_items.push_back(item);
                    outbox_ids.push_back(item["id"]);
                    obs = "已把消息放进 Outbox（" + channel + "→" + to + "），等待通道适配器投递。";
                    effects = {{"outbox_id", item["id"]}, {"channel", channel}, {"to", to}};
                    add_maint_result("send_message", channel, t.params, true, effects, obs);
                } catch (const std::exception& e) {
                    warnings.push_back("outbox_invalid");
                    add_maint_result("send_message", channel, t.params, false, json::object(), "发消息失败。", e.what());
                }
            }
            }  // !roleplay
        } else if (t.name == "register_prop") {
            std::string name = jstr(t.params, "name", "道具");
            std::string loc = jstr(t.params, "location", location);
            std::string id = "dyn_" + std::to_string(static_cast<long long>(std::hash<std::string>{}(name + loc) % 1000000));
            json added = json::array();
            if (!db_.one("SELECT id FROM env_props WHERE id=?", json::array({id}))) {
                std::string now = now_iso();
                db_.exec("INSERT INTO env_props(id,scene,location,name,kind,fixed,state_json,registered_by,created_at,updated_at) "
                         "VALUES(?,?,?,?,?,?,?,?,?,?)",
                         json::array({id, scene, loc, name, "prop", 0, "{}", "maintenance", now, now}));
                added.push_back({{"id", id}, {"name", name}, {"kind", "prop"}, {"location", loc}, {"fixed", false}});
                emit_prop_event(scene, added, "register_prop");
            }
            obs = "注册了场景道具：" + name + "（" + place_name(scene, loc) + "）。";
            add_maint_result("register_prop", id, t.params, true, {{"prop", added}}, obs);
        } else if (t.name == "phone_action") {
            // LLM-planned Phone Runtime action (browser/bili/qq/...). The sidecar
            // enforces the phone-held gate (Hub /api/phone) and the real-time video
            // pacing budget; `take_phone` earlier in the plan makes the phone held.
            const std::string action = t.target;
            std::string url = cfg_.phone_runtime_url;
            while (!url.empty() && url.back() == '/') url.pop_back();
            json req = {{"action", action}, {"params", t.params}, {"actor", "maintenance"}, {"thread_id", thread_id}};
            json resp = json::object();
            bool responded = false;
            std::string link_err;
            try {
                // Release the Hub mutex while the sidecar (browser / video / Whisper /
                // QQ) runs. The sidecar enforces the phone-held gate by calling back
                // Hub /api/phone and syncs the screen via /api/phone/state; holding the
                // lock across this HTTP call would block those callbacks (and the
                // held check itself) until its timeout, causing false phone_not_held.
                HttpResult hr;
                {
                    HubUnlockGuard ug(mu_);
                    hr = http_request("POST", url + "/act", jdump(req), {{"Content-Type", "application/json"}},
                                      cfg_.phone_action_timeout_sec);
                }
                if (!hr.error.empty() && hr.status == 0) {
                    link_err = "手机运行时不可用：" + hr.error;
                } else {
                    json rj = jload(hr.body, json());
                    if (rj.is_object()) {
                        resp = rj;
                        responded = true;
                    } else {
                        link_err = "手机运行时返回了非 JSON 响应（HTTP " + std::to_string(hr.status) + "）";
                    }
                }
            } catch (const std::exception& e) {
                link_err = std::string("手机运行时调用异常：") + e.what();
            }
            if (!responded) {
                ok = false;
                phone_code = "phone_runtime_unavailable";
                obs = "手机动作失败（phone_runtime_unavailable）：" + link_err;
                add_maint_result("phone_action", action, t.params, false, json::object(), obs, obs);
            } else {
                ok = jbool(resp, "ok", false);
                obs = phone_action_observation(resp, ok, &phone_code);
                std::string perr;
                if (!ok) {
                    std::string err = jstr(resp, "error", "");
                    perr = phone_code.empty() ? (err.empty() ? "phone action failed" : err)
                                              : (phone_code + (err.empty() ? "" : ": " + err));
                }
                json eff = phone_action_effects(action, resp, ok);
                if (ok) {
                    // Tool-fetched external information → reference snapshot (gated on
                    // phone held at render time); gets inserted into the environment total.
                    json ref = phone_action_reference(action, resp, thread_id);
                    if (ref.is_object()) world_ref_add(db_, ref);
                }
                add_maint_result("phone_action", action, t.params, ok, eff, obs, perr);
            }
        } else {
            ok = false;
            obs = "未知维护工具：" + t.name;
            add_maint_result(t.name, t.target, t.params, ok, json::object(), obs, obs);
        }
        // Track whether this tool was recorded as a world action; for maintenance
        // tools add_maint_result already appended trace/obs. For world actions we
        // need the observation from the latest action_results entry.
        if (t.name == "noop" || t.name == "move_to" || t.name == "put_on_shoes" || t.name == "take_off_shoes" ||
            t.name == "open_door" || t.name == "close_door" || t.name == "go_out" || t.name == "walk_road" ||
            t.name == "go_home" || t.name == "wash_face" || t.name == "brush_teeth" || t.name == "eat" ||
            t.name == "sleep" || t.name == "get_up" || t.name == "send_message" || t.name == "register_prop") {
            if (!action_results.empty() && action_results.back().is_object()) {
                std::string o2 = jstr(action_results.back(), "observation", "");
                if (!o2.empty()) observations.push_back(o2);
            }
        } else {
            if (!action_results.empty() && action_results.back().is_object()) {
                std::string o2 = jstr(action_results.back(), "observation", "");
                if (!o2.empty()) observations.push_back(o2);
            }
        }
        json tr = {{"tool", t.name}, {"ok", ok}, {"observation", obs}};
        if (t.name == "phone_action") {
            // Trace uses the dotted phone tool name (phone.browser.search) while
            // keeping kind/action explicit for auditing.
            tr["tool"] = "phone." + t.target;
            tr["kind"] = "phone_action";
            tr["action"] = t.target;
            if (!phone_code.empty()) tr["code"] = phone_code;
        }
        trace.push_back(tr);
        if (!ok) { tool_failed = true; break; }
        // Coherence: lying in bed only holds while in the bedroom. Moving to
        // another place (bathroom/kitchen/door/street) means getting out of bed
        // and clears the "awake in bed" reason.
        if (t.name != "sleep" && t.name != "rest" && location != "bedroom" && jbool(body, "in_bed", false)) {
            body["in_bed"] = false;
            body["awake_reason"] = "";
        }
        save_agent(db_, scene, location, body);
        if (t.name != "sleep") {
            // Time passes with each real action; record it in today's behavior log.
            daylog_record(db_, cfg_, t.name, obs);
            int mins = tool_minutes(t.name);
            if (mins > 0) envtime::clock_advance_minutes(db_, cfg_, mins);
        }
        // refresh held flag for later tools
        phone_held = jstr(phone_object(db_), "location", "") == "held";
        body = load_body(db_);
    }

    // Persist final agent state (even if a sequence ended early).
    save_agent(db_, scene, location, body);

    // Roleplay is simulation only: roll back the layered environment (agent,
    // props, clock/weather/sleep/daylog/rng, phone state) so nothing in the
    // real world changed; world_update still describes the simulated result.
    if (roleplay) restore_env_snapshot(rp_snapshot);

    // ---- world update + maintenance_result event --------------------------
    std::string joined = join_obs(observations);
    // For an unhandled phrase, keep the explanatory "环境没有变化" description as
    // the visible world_update; scene_description carries the current env summary.
    // A planner that explicitly returned no tools (done + optional reply) keeps
    // the environment untouched and surfaces its reply (or a neutral note).
    if (planned_by_llm && tools.empty() && !unhandled && joined.empty()) {
        world_update = llm_reply.empty() ? "没有需要执行的动作，环境保持不变。" : llm_reply;
    } else {
        world_update = (unhandled && !scene_description.empty()) ? scene_description : (joined.empty() ? "环境没有明显变化。" : joined);
    }
    json env_now = surroundings_locked(roleplay ? false : true);
    if (roleplay) restore_env_snapshot(rp_snapshot);  // env reads materialize anchors/clock; keep DB pristine
    if (!roleplay) {
        // World narrator: AI-authored surroundings narrative based on program facts
        // + this step's action/tool outcomes; tool references are already captured.
        refresh_world_narrative_locked(thread_id, doing, thought, trace, false, unhandled, event_ids);
        env_now = surroundings_locked(false);
    }
    scene_description = env_now.value("summary", "");
    EventInput me;
    me.topic = "maintenance_result";
    me.producer = "maintenance";
    me.thread_id = thread_id;
    me.roleplay = roleplay;
    me.payload = {{"thought", utf8_truncate(thought, 600)}, {"doing", utf8_truncate(doing, 200)},
                  {"blocked", false}, {"unhandled", unhandled},
                  {"missing", json::array()}, {"simulated", roleplay},
                  {"tools", tool_list_json(tools)},
                  {"world_update", world_update}, {"scene_description", scene_description},
                  {"environment", {{"position", env_now["position"]}, {"summary", env_now["summary"]},
                                   {"time", env_now["time"]}}},
                  {"planner", planner_meta}, {"trace", trace},
                  {"action_ids", action_ids}, {"prop_ids", prop_ids}};
    if (sleep_info.is_object()) me.payload["sleep"] = sleep_info;
    json mev = events_.append(me);
    event_ids.push_back(mev["id"]);
    if (unhandled) warnings.push_back("maintenance_unhandled");

    maintenance_out = {{"ok", !unhandled && !tool_failed}, {"blocked", false}, {"unhandled", unhandled},
                       {"doing", doing}, {"thought", thought}, {"missing", json::array()},
                       {"tools", tool_list_json(tools)}, {"world_update", world_update},
                       {"scene_description", scene_description}, {"event_id", mev["id"]},
                       {"environment", env_now}, {"simulated", roleplay}, {"roleplay", roleplay},
                       {"planner", planner_meta}, {"trace", trace}};
    if (sleep_info.is_object()) {
        sleep_info["simulated"] = roleplay;
        maintenance_out["sleep"] = sleep_info;
    }
    return maintenance_out;
}

// World narrator: produce the rich current-surroundings narrative that becomes
// the primary "simulated world" block in the environment total sent to the main
// AI. The narrator only sees safe program facts + previous narrative + tool
// names/outcomes (never phone message bodies / search result text), so it can't
// leak or fake external content; exact external facts are quoted separately from
// tool references by surroundings_locked(). Model unassigned/failed → template.
json PersonHub::refresh_world_narrative_locked(const std::string& thread_id, const std::string& doing,
                                               const std::string& thought, const json& trace,
                                               bool blocked, bool unhandled,
                                               std::vector<std::string>& event_ids) {
    (void)thought;
    json env = surroundings_locked(false);
    json pos = env.value("position", json::object());
    json t = env.value("time", json::object());
    json w = env.value("weather", json::object());
    json sleep = env.value("sleep", json::object());
    json dyn = env.value("dynamic", json::object());
    json body = dyn.value("body", json::object());
    json ph = env.value("phone", json::object());
    bool phone_held = jbool(ph, "held", false);
    std::string prev;
    if (auto pv = envtime::kv_get(db_, "world_narrative"); pv && pv->is_object()) {
        prev = jstr(*pv, "text", "");
    }

    std::ostringstream fx;
    fx << "位置：" << jstr(pos, "scene_name", "家") << "·" << jstr(pos, "place", "房间") << "；";
    fx << "时间：" << jstr(t, "brief", jstr(t, "now", "")) << "；";
    if (jbool(w, "synced", false)) {
        std::string wd = trim(jstr(w, "description", ""));
        if (wd.empty()) wd = trim(jstr(w, "city", "") + " " + jstr(w, "condition", ""));
        fx << "天气：" << wd << "；";
    } else {
        fx << "天气：" << (jbool(w, "enabled", true) ? "尚未同步" : "同步已关闭") << "；";
    }
    fx << "睡眠：" << jstr(sleep, "brief", "还没睡过");
    if (jbool(sleep, "asleep", false)) fx << "（正在睡）";
    else if (jbool(sleep, "in_bed", false)) fx << "（在床上醒着）";
    fx << "；身体：鞋" << (jbool(body, "shoes_on", false) ? "穿着" : "没穿")
       << "，脸" << (jbool(body, "face_washed", false) ? "洗过" : "没洗")
       << "，牙" << (jbool(body, "teeth_brushed", false) ? "刷过" : "没刷")
       << "，门" << (jbool(body, "door_open", false) ? "开着" : "关着")
       << "，床" << (jbool(body, "in_bed", false) ? "在床上" : "不在床上");
    std::string hold = (body.contains("holding") && body["holding"].is_string() && !jstr(body, "holding", "").empty())
                           ? jstr(body, "holding", "")
                           : std::string();
    fx << "，手里=" << (hold.empty() ? "空" : hold) << "；";
    if (phone_held) {
        fx << "手机：在手上（有 " << jint(ph, "unread", 0) << " 条待处理消息；具体内容由引用块另行提供，不要复述）"
           << "；";
    } else {
        std::string ploc = jstr(ph, "location", "desk");
        fx << "手机：不在手上（在" << (ploc == "desk" ? "书桌" : "一旁") << "，未拿手机时内容不可见）" << "；";
    }
    json nearby = dyn.value("nearby", json::array());
    if (nearby.is_array() && !nearby.empty()) {
        fx << "附近物件：";
        int n = 0;
        for (const auto& p : nearby) {
            if (!p.is_object() || n >= 10) continue;
            if (n) fx << "、";
            fx << jstr(p, "name", jstr(p, "id", "?"));
            ++n;
        }
        fx << "；";
    }
    fx << "本轮 doing=「" << utf8_truncate(doing, 120) << "」；";
    if (blocked) {
        fx << "动作被连续性/前置校验拦截，世界没有变化；";
    } else if (unhandled) {
        fx << "维护层未匹配到可执行动作，世界没有变化；";
    } else if (trace.is_array() && !trace.empty()) {
        fx << "工具结果：";
        int n = 0;
        for (const auto& tr : trace) {
            if (!tr.is_object() || n >= 6) continue;
            if (n) fx << "、";
            fx << jstr(tr, "tool", "?") << (jbool(tr, "ok", false) ? " 成功" : " 失败");
            ++n;
        }
        fx << "；";
    }
    std::string facts = fx.str();

    std::string text, mode = "template", model, err;
    bool fallback = true;
    if (models_.agent_llm_enabled("world_narrator")) {
        std::string perr;
        auto raw = models_.call_agent("world_narrator", narrator_system_prompt(),
                                      narrator_user_prompt(prev, facts), 420, &perr, 20.0);
        std::string cand;
        if (raw && !trim(*raw).empty()) {
            std::string rtxt = *raw;
            json pj = parse_llm_json(rtxt);
            if (pj.is_object() && pj.contains("narrative") && pj["narrative"].is_string()) {
                cand = pj["narrative"].get<std::string>();
            } else if (rtxt.find("```") == std::string::npos && rtxt.find('{') == std::string::npos &&
                       rtxt.find('[') == std::string::npos) {
                cand = rtxt;  // tolerate plain prose
            }
            cand = normalize_narrative_text(cand);
            if (cand.size() >= 24) {
                text = cand;
                mode = "llm";
                model = models_.agent_model_label("world_narrator");
                fallback = false;
            } else {
                err = perr.empty() ? "narrator output invalid/too short" : perr;
            }
        } else {
            err = perr.empty() ? "narrator model call failed" : perr;
        }
    }
    if (fallback) text = fallback_world_narrative(env, phone_held);

    json wn = {{"text", text}, {"mode", mode}, {"model", model}, {"fallback", fallback},
               {"at", now_iso()}, {"thread_id", thread_id}, {"doing", doing},
               {"held", phone_held}, {"scene", jstr(pos, "scene", "home")},
               {"location", jstr(pos, "location", "room")}, {"sig", world_state_sig(db_, cfg_)}};
    if (!err.empty()) wn["error"] = utf8_truncate(err, 140);
    envtime::kv_set(db_, "world_narrative", wn);
    EventInput ev;
    ev.topic = "world_narrated";
    ev.producer = "maintenance";
    ev.thread_id = thread_id;
    ev.payload = {{"text", text}, {"mode", mode}, {"model", model}, {"fallback", fallback},
                  {"doing", utf8_truncate(doing, 120)}, {"held", phone_held}, {"blocked", blocked},
                  {"unhandled", unhandled}};
    if (!err.empty()) ev.payload["error"] = utf8_truncate(err, 140);
    json evj = events_.append(ev);
    event_ids.push_back(evj["id"]);
    return wn;
}

// Direct maintenance tool call for UI / tests / human debugging. This is the
// maintenance layer's own tool surface; the consciousness prompt never sees it.
json PersonHub::maintenance_act(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    if (jbool(body, "reset", false)) {
        db_.exec("DELETE FROM env_props");
        db_.exec("DELETE FROM env_agent");
        // Keep user model/agent assignments (planner + per-agent models) across an
        // environment reset; everything else in env_kv (clock/weather/sleep/daylog/rng)
        // is re-seeded below.
        db_.exec("DELETE FROM env_kv WHERE key NOT IN ('model_assignments','model_assignments_explicit','model_providers')");
        ensure_agent(db_);
        // Reset clears layered env state only (legacy world/phone tables are not
        // reset). Keep the re-seeded agent coherent with the phone's real
        // location/screen: a held phone stays in hand (holding/phone_screen).
        json rb = load_body(db_);
        json ph = phone_object(db_);
        json pst = ph.value("state", json::object());
        if (!pst.is_object()) pst = json::object();
        rb["holding"] = (jstr(ph, "location", "") == "held") ? json("phone") : json(nullptr);
        rb["phone_screen"] = jstr(pst, "screen", "home");
        save_agent(db_, "home", "room", rb);
        // Never trigger a network weather sync from a reset call.
        return json{{"ok", true}, {"reset", true}, {"environment", surroundings_locked(false)}};
    }
    auto bs = [&](const char* k) -> std::string {
        if (!body.is_object() || !body.contains(k) || !body[k].is_string()) return "";
        return trim(body[k].get<std::string>());
    };
    std::string doing = bs("doing");
    std::string tool = bs("tool");
    json params = body.contains("params") && body["params"].is_object() ? body["params"] : json::object();
    // Maintenance-level time/weather control tools (direct calls only; the
    // consciousness planner never emits these).
    if (tool == "advance_time" || tool == "sync_weather" || tool == "set_clock") {
        if (cfg_.mind_state) mind_.ensure_state();
        json tbody = json::object();
        if (tool == "advance_time") {
            if (params.contains("minutes") && !params["minutes"].is_number()) {
                throw ApiError(400, "bad_request", "minutes must be a number");
            }
            int minutes = static_cast<int>(std::lround(jnum(params, "minutes", 0.0)));
            if (minutes < 0) throw ApiError(400, "bad_request", "minutes must be >= 0");
            if (minutes > 7 * 24 * 60) minutes = 7 * 24 * 60;
            envtime::clock_advance_minutes(db_, cfg_, minutes);
            json env = surroundings_locked(false);
            if (cfg_.mind_state) mind_.apply_time();
            return json{{"ok", true}, {"tool", tool}, {"minutes", minutes},
                        {"time", env["time"]}, {"environment", env},
                        {"mind", cfg_.mind_state ? mind_.state_view() : json::object()}};
        }
        if (tool == "set_clock") {
            std::string dt = jstr(params, "datetime", "");
            if (!envtime::clock_set(db_, cfg_, dt)) {
                throw ApiError(400, "bad_request", "invalid datetime; expected 'YYYY-MM-DD HH:MM'");
            }
            json env = surroundings_locked(false);
            if (cfg_.mind_state) mind_.apply_time();
            return json{{"ok", true}, {"tool", tool}, {"time", env["time"]}, {"environment", env},
                        {"mind", cfg_.mind_state ? mind_.state_view() : json::object()}};
        }
        json w = envtime::weather_refresh(db_, cfg_);
        json env = surroundings_locked(false);
        return json{{"ok", jbool(w, "synced", false)}, {"tool", tool}, {"weather", w}, {"environment", env}};
    }
    if (doing.empty() && !tool.empty()) {
        static const std::map<std::string, std::string> map = {
            {"take_phone", "拿起手机"}, {"use_phone", "看手机"}, {"put_phone", "放下手机"},
            {"sleep", "睡觉"}, {"get_up", "起床"}, {"eat", "吃饭"}, {"walk_road", "走在路上"},
            {"go_out", "出门"}, {"go_home", "回家"}, {"wash_face", "洗脸"}, {"brush_teeth", "刷牙"},
            {"take_off_shoes", "换鞋"}, {"put_on_shoes", "穿鞋"}, {"open_door", "开门"},
            {"close_door", "关门"}, {"read", "看书"}, {"clean", "打扫"}, {"cook", "做饭"},
            {"rest", "休息"}, {"drink", "喝一杯"}, {"look", "环顾四周"}, {"register_prop", "注册道具"},
            {"take_item", "拿起 " + jstr(params, "target", "书")},
            {"put_item", "放下 " + jstr(params, "target", "书")},
            {"send_message", "发消息：" + jstr(params, "content", "好")},
        };
        auto it = map.find(tool);
        if (it == map.end()) throw ApiError(400, "bad_request", "unknown maintenance tool: " + tool);
        doing = it->second;
        if (tool == "send_message") {
            // Preserve channel/to params of the direct tool call in the doing text
            // (the planner reads channel/to from keywords and the 给<to> clause).
            std::string content = trim(jstr(params, "content", ""));
            if (content.empty()) content = "好的";
            std::string ch = to_lower_ascii(trim(jstr(params, "channel", "web")));
            std::string prefix = "发消息";
            if (ch == "qq" || ch == "qq上") prefix += "到qq";
            else if (ch == "wechat" || ch == "微信") prefix += "到微信";
            else if (ch == "sms" || ch == "短信") prefix += "到短信";
            std::string to = trim(jstr(params, "to", "user"));
            if (!to.empty() && to != "user" && to != "我") prefix += "给" + to;
            doing = prefix + "：" + content;
        } else if (tool == "put_item") {
            std::string tgt = trim(jstr(params, "target", "book"));
            std::string cn = (tgt == "fridge_fish_01" || tgt == "fish") ? "鱼" : (tgt == "pot" ? "锅" : "书");
            std::string cont = trim(jstr(params, "container", "desk"));
            if (cont == "pot") doing = "把" + cn + "放进锅";
            else if (cont == "fridge") doing = "把" + cn + "放回冰箱";
            else doing = "把" + cn + "放下";
        } else if (tool == "register_prop") {
            std::string name = trim(jstr(params, "name", ""));
            if (name.empty()) name = "道具";
            std::string loc = trim(jstr(params, "location", ""));
            doing = "注册道具：" + name + (loc.empty() ? "" : "@" + loc);
        } else if (tool == "take_item") {
            std::string tgt = trim(jstr(params, "target", "book"));
            std::string cn = (tgt == "fridge_fish_01" || tgt == "fish") ? "鱼" : (tgt == "pot" ? "锅" : "书");
            doing = "拿起" + cn;
        }
    }
    if (doing.empty()) throw ApiError(400, "bad_request", "doing or tool is required");
    std::string thread_id = bs("thread_id");
    bool roleplay = jbool(body, "roleplay", false);
    if (cfg_.mind_state) mind_.ensure_state();
    // Alcohol action (minimal A): Mind rule engine + potential vision-blur request;
    // roleplay is simulated only and never touches real mind state.
    {
        bool is_drink = tool == "drink";
        for (const char* w : {"喝酒", "喝一杯", "喝点酒", "喝醉", "喝一口酒", "来杯酒", "饮酒", "一杯酒"}) {
            if (doing.find(w) != std::string::npos) { is_drink = true; break; }
        }
        if (is_drink) {
            if (!cfg_.mind_state) {
                return json{{"ok", true}, {"drink", true}, {"mind", json::object()},
                            {"doing", doing}, {"world_update", "你喝了一杯酒。"},
                            {"note", "mind_state disabled: no mind/vision effects are applied."}};
            }
            if (roleplay) {
                return json{{"ok", true}, {"drink", true}, {"simulated", true}, {"doing", doing},
                            {"mind", mind_.state_view()},
                            {"note", "roleplay 饮酒只模拟，不改变真实精神/世界状态；不鼓励饮酒。"}};
            }
            json md = mind_.on_drink(1, false, thread_id, doing);
            envtime::clock_advance_minutes(db_, cfg_, 5);
            if (cfg_.mind_state) mind_.apply_time();
            json env = surroundings_locked(false);
            return json{{"ok", true}, {"drink", true}, {"doing", doing}, {"units", 1},
                        {"world_update", "你喝了一杯酒，喉咙有点热。"},
                        {"mind", mind_.state_view()}, {"mind_drink", md},
                        {"time", env["time"]}, {"environment", env}, {"event_ids", json::array()}};
        }
    }
    std::vector<std::string> event_ids;
    std::vector<std::string> warnings;
    json action_results = json::array();
    json executed_actions = json::array();
    std::vector<std::string> action_ids;
    json outbox_items = json::array();
    json outbox_ids = json::array();
    int actions_failed = 0;
    json mout;
    json res = maintenance_execute_locked(doing, bs("thought"), thread_id, roleplay,
                                          event_ids, warnings, action_results, executed_actions, action_ids,
                                          outbox_items, outbox_ids, actions_failed, mout, bs("user_text"));
    json mind_out = json::object();
    if (cfg_.mind_state) {
        if (!roleplay) {
            mind_.on_tools(res.value("tools", json::array()), doing, false, thread_id);
            mind_.apply_time();
        }
        mind_out = mind_.state_view();
    }
    json eids = json::array();
    for (const auto& e : event_ids) eids.push_back(e);
    return json{{"ok", jbool(res, "ok", false)}, {"blocked", jbool(res, "blocked", false)},
                {"unhandled", jbool(res, "unhandled", false)}, {"doing", doing},
                {"missing", res.value("missing", json::array())},
                {"tools", res.value("tools", json::array())},
                {"world_update", jstr(res, "world_update", "")},
                {"scene_description", jstr(res, "scene_description", "")},
                {"environment", res.value("environment", json::object())},
                {"actions", executed_actions}, {"action_results", action_results},
                {"outbox", outbox_items}, {"warnings", warnings}, {"event_ids", eids},
                {"time", res.value("environment", json::object()).value("time", json(nullptr))},
                {"sleep", res.value("sleep", json(nullptr))},
                {"mind", mind_out},
                {"maintenance", res}};
}

}  // namespace galaxy
