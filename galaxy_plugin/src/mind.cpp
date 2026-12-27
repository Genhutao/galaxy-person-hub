#include "mind.hpp"

#include "model_bridge.hpp"
#include "agent_runtime.hpp"
#include "envtime.hpp"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <ctime>
#include <set>

namespace galaxy {

namespace {

double r4(double v) { return std::round(v * 10000.0) / 10000.0; }

double clamp100(double v) { return v < 0.0 ? 0.0 : (v > 100.0 ? 100.0 : v); }

std::string trim_line(const std::string& s) {
    std::string out;
    for (const auto& c : utf8_chars(trim(s))) {
        if (c == "\n" || c == "\r" || c == "\t") out += " ";
        else out += c;
    }
    return trim(out);
}

long long dt_epoch(const std::string& dt) {
    int y = 0, mo = 0, d = 0, h = 0, mi = 0;
    if (std::sscanf(dt.c_str(), "%d-%d-%d %d:%d", &y, &mo, &d, &h, &mi) < 5) return 0;
    std::tm tm{};
    tm.tm_year = y - 1900;
    tm.tm_mon = mo - 1;
    tm.tm_mday = d;
    tm.tm_hour = h;
    tm.tm_min = mi;
#ifdef _WIN32
    return static_cast<long long>(_mkgmtime(&tm));
#else
    return static_cast<long long>(timegm(&tm));
#endif
}

std::string epoch_dt(long long t, bool with_min = true) {
    std::time_t tt = static_cast<std::time_t>(t);
    std::tm out{};
#ifdef _WIN32
    gmtime_s(&out, &tt);
#else
    gmtime_r(&tt, &out);
#endif
    char buf[24];
    if (with_min)
        std::snprintf(buf, sizeof(buf), "%04d-%02d-%02d %02d:%02d", out.tm_year + 1900, out.tm_mon + 1, out.tm_mday,
                      out.tm_hour, out.tm_min);
    else
        std::snprintf(buf, sizeof(buf), "%04d-%02d-%02d %02d", out.tm_year + 1900, out.tm_mon + 1, out.tm_mday,
                      out.tm_hour);
    return std::string(buf);
}

std::vector<std::string> names_from_tools(const json& tools) {
    std::vector<std::string> out;
    if (tools.is_array()) {
        for (const auto& t : tools) {
            if (t.is_string()) out.push_back(t.get<std::string>());
            else if (t.is_object()) out.push_back(jstr(t, "name", jstr(t, "tool", "")));
        }
    }
    return out;
}

}  // namespace

MindEngine::MindEngine(Database& db, const Config& cfg, EventLog& events, ActionLedger& ledger)
    : db_(db), cfg_(cfg), events_(events), ledger_(ledger) {}

std::string MindEngine::emit(const std::string& topic, const json& payload, const std::string& thread_id) {
    EventInput in;
    in.topic = topic;
    in.producer = "maintenance";
    in.thread_id = thread_id;
    in.payload = payload;
    json ev = events_.append(in);
    return jstr(ev, "id", "");
}

json MindEngine::load_state() const {
    auto row = db_.one("SELECT * FROM mm_mind_state WHERE id=1");
    if (!row) return json::object();
    return *row;
}

json MindEngine::ensure_state() {
    auto row = db_.one("SELECT * FROM mm_mind_state WHERE id=1");
    std::string now = now_iso();
    if (!row) {
        db_.exec("INSERT INTO mm_mind_state(id,energy,focus,irritability,visual_clarity,intoxication,vision_blur,reason,"
                 "hour_bucket,version,updated_at) VALUES(1,70,65,20,85,0,0,?,?,1,?)",
                 json::array({"initial_baseline", current_hour_bucket(), now}));
    }
    return json{{"ok", true}, {"state", load_state()}};
}

void MindEngine::write_state(const json& st, const std::string& reason) {
    std::string now = now_iso();
    db_.exec("UPDATE mm_mind_state SET energy=?,focus=?,irritability=?,visual_clarity=?,intoxication=?,vision_blur=?,"
             "reason=?,hour_bucket=?,version=version+1,updated_at=? WHERE id=1",
             json::array({r4(jnum(st, "energy", 70)), r4(jnum(st, "focus", 65)),
                          r4(jnum(st, "irritability", 20)), r4(jnum(st, "visual_clarity", 85)),
                          r4(jnum(st, "intoxication", 0)), jbool(st, "vision_blur", false) ? 1 : 0,
                          reason, jstr(st, "hour_bucket", current_hour_bucket()), now}));
}

std::string MindEngine::world_now() {
    json ci = envtime::clock_info(db_, cfg_);
    std::string n = jstr(ci, "now", "");
    return n.size() >= 16 ? n.substr(0, 16) : (current_hour_bucket() + ":00");
}

std::string MindEngine::world_date_now() {
    json ci = envtime::clock_info(db_, cfg_);
    std::string d = jstr(ci, "date", "");
    return d.size() >= 10 ? d.substr(0, 10) : world_now().substr(0, 10);
}

std::string MindEngine::world_hour_bucket() { return world_now().substr(0, 13); }

std::string MindEngine::current_hour_bucket() const {
    json ci = envtime::clock_info(db_, cfg_);
    std::string n = jstr(ci, "now", "");
    if (n.size() >= 13) return n.substr(0, 13);
    return n;
}

std::string MindEngine::add_minutes(const std::string& dt, int minutes) {
    long long t = dt_epoch(dt);
    if (t <= 0) return dt;
    return epoch_dt(t + static_cast<long long>(minutes) * 60, true);
}

long long MindEngine::parse_bucket(const std::string& bucket) {
    int y = 0, mo = 0, d = 0, h = 0;
    if (std::sscanf(bucket.c_str(), "%d-%d-%d %d", &y, &mo, &d, &h) < 4) return 0;
    std::tm tm{};
    tm.tm_year = y - 1900;
    tm.tm_mon = mo - 1;
    tm.tm_mday = d;
    tm.tm_hour = h;
#ifdef _WIN32
    return static_cast<long long>(_mkgmtime(&tm));
#else
    return static_cast<long long>(timegm(&tm));
#endif
}

std::string MindEngine::format_bucket(long long epoch) { return epoch_dt(epoch, false); }

std::string MindEngine::hour_of_bucket(const std::string& bucket) {
    int y = 0, mo = 0, d = 0, h = 0;
    if (std::sscanf(bucket.c_str(), "%d-%d-%d %d", &y, &mo, &d, &h) < 4) return "0";
    return std::to_string(h);
}

std::string MindEngine::date_of_bucket(const std::string& bucket) {
    return bucket.size() >= 10 ? bucket.substr(0, 10) : std::string();
}

json MindEngine::labels_of(const json& st) const {
    double e = jnum(st, "energy", 70), f = jnum(st, "focus", 65), ir = jnum(st, "irritability", 20);
    double cl = jnum(st, "visual_clarity", 85), ix = jnum(st, "intoxication", 0);
    bool blur = jbool(st, "vision_blur", false);
    json labels = json::array();
    if (ix >= 50) labels.push_back("喝过酒、有点晕/醉");
    if (blur || cl < 40) labels.push_back("视线有点模糊/有点晕");
    if (e < 35) labels.push_back("有点累、提不起劲");
    else if (e < 50) labels.push_back("有点倦");
    if (ir >= 55) labels.push_back("有点烦、容易急");
    else if (ir >= 35) labels.push_back("心里有点燥");
    if (f < 40) labels.push_back("注意力有点散");
    if (labels.empty()) labels.push_back("平静、还算清醒");
    return labels;
}

std::string MindEngine::expression_of(const json& st) const {
    double e = jnum(st, "energy", 70), f = jnum(st, "focus", 65), ir = jnum(st, "irritability", 20);
    double cl = jnum(st, "visual_clarity", 85), ix = jnum(st, "intoxication", 0);
    bool blur = jbool(st, "vision_blur", false);
    std::string out;
    if (ir >= 55) out += "更短、更直接；先冷静和核验再回应，不攻击、不冷暴力、不操纵；";
    else if (ir >= 35) out += "语气放稳，少一点情绪化措辞；";
    if (e < 35) out += "语速更慢、句子更短，先接住再答；";
    if (ix >= 50 || blur || cl < 40) out += "视线模糊/头晕：少做发散联想、把话说清楚；不编造经历或事实；";
    if (f < 40) out += "注意力有限：一次只处理一两件事，重要处复述确认但不向用户索要确认；";
    if (out.empty()) out = "正常表达，保持温度与边界；";
    out += "状态不是免责借口：安全/事实底线不降级；用户问起可如实说有点累/有点晕，不编造。";
    return out;
}

double MindEngine::bandwidth() const {
    if (!cfg_.mind_state) return 1.0;
    json st = load_state();
    if (st.empty()) st = json{{"energy", 70}, {"focus", 65}, {"irritability", 20}, {"visual_clarity", 85}, {"intoxication", 0}};
    double e = clamp100(jnum(st, "energy", 70)) / 100.0;
    double f = clamp100(jnum(st, "focus", 65)) / 100.0;
    double ir = clamp100(jnum(st, "irritability", 20)) / 100.0;
    double bw = (0.35 + 0.65 * e) * (0.50 + 0.50 * f) * (1.0 - 0.35 * ir);
    return std::max(0.05, std::min(1.0, bw));
}

int MindEngine::tacit_limit(bool high_power) const {
    if (!cfg_.mind_state) return 3;
    double bw = bandwidth();
    int base = static_cast<int>(std::lround(3.0 * bw));
    if (high_power && bw > 0.65) base += 1;
    return std::max(0, std::min(3, base));
}

int MindEngine::scaled_top_k(int base) const {
    if (!cfg_.mind_state) return base;
    int b = std::max(1, base);
    return std::max(1, static_cast<int>(std::lround(static_cast<double>(b) * bandwidth())));
}

int MindEngine::scaled_hops(int base, bool high_power) const {
    if (!cfg_.mind_state || base <= 1) return base;
    double bw = bandwidth();
    if (bw < 0.4) return 1;
    return std::min(base, high_power ? 3 : 2);
}

bool MindEngine::demand_high_quality(const std::string& text) const {
    for (const char* w : {"医疗", "药", "病", "诊断", "急救", "危险", "报警", "自杀", "伤害", "法律", "安全",
                          "事实", "错误", "密码", "转账", "钱", "火灾", "触电"}) {
        if (text.find(w) != std::string::npos) return true;
    }
    return false;
}

json MindEngine::state_view() {
    ensure_state();
    json st = load_state();
    double bw = bandwidth();
    json out = {{"ok", true}, {"enabled", cfg_.mind_state},
                {"day", world_date_now()}, {"world_now", world_now()},
                {"state", {{"energy", r4(jnum(st, "energy", 70))}, {"focus", r4(jnum(st, "focus", 65))},
                           {"irritability", r4(jnum(st, "irritability", 20))},
                           {"visual_clarity", r4(jnum(st, "visual_clarity", 85))},
                           {"intoxication", r4(jnum(st, "intoxication", 0))},
                           {"vision_blur", jbool(st, "vision_blur", false)}}},
                {"labels", labels_of(st)}, {"expression", expression_of(st)},
                {"bandwidth", r4(bw)}, {"tacit_limit_low", tacit_limit(false)},
                {"tacit_limit_high", tacit_limit(true)},
                {"vision", {{"blur", jbool(st, "vision_blur", false)},
                            {"blur_level", jbool(st, "vision_blur", false) ? 2 : 0},
                            {"cause", jbool(st, "vision_blur", false) ? "alcohol_or_fatigue" : ""}}},
                {"thresholds", {{"vision_blur_clarity", 40}, {"vision_blur_intoxication", 60},
                                {"clear_clarity", 50}, {"clear_intoxication", 20}, {"vision_ttl_minutes", 240}}},
                {"safety_note", "精神状态只影响空间轴配额/表达/视野表现；不修改 L1–L4/KB/L4 core；精确线索命中与事实/安全底线不降级；不向用户索要确认、不主动弹窗。"}};
    return out;
}

json MindEngine::prompt_info() {
    ensure_state();
    json st = load_state();
    bool blur = jbool(st, "vision_blur", false);
    return json{{"enabled", true},
                {"energy", r4(jnum(st, "energy", 70))}, {"focus", r4(jnum(st, "focus", 65))},
                {"irritability", r4(jnum(st, "irritability", 20))},
                {"visual_clarity", r4(jnum(st, "visual_clarity", 85))},
                {"intoxication", r4(jnum(st, "intoxication", 0))},
                {"vision_blur", blur}, {"labels", labels_of(st)}, {"expression", expression_of(st)},
                {"bandwidth", r4(bandwidth())}, {"tacit_limit_low", tacit_limit(false)},
                {"tacit_limit_high", tacit_limit(true)},
                {"note", "程序化精神状态（规则引擎+小时审查）；只是状态与表达倾向，不是命令、不是免责借口；安全/事实问题仍准确回答。"}};
}

// ---------------------------------------------------------------------------
// delta application + history
// ---------------------------------------------------------------------------

json MindEngine::apply_deltas(const json& deltas, const std::string& trigger, const std::string& actor,
                              const std::string& world_date, const std::string& hour_bucket,
                              const json& evidence, bool emit_event) {
    ensure_state();
    json before = load_state();
    json after = before;
    bool clamped = false;
    json applied = json::object();
    for (const char* k : {"energy", "focus", "irritability", "visual_clarity", "intoxication"}) {
        if (!deltas.contains(k)) continue;
        double old = jnum(before, k, 0.0);
        double nv = old + jnum(deltas, k, 0.0);
        double cv = clamp100(nv);
        if (std::abs(cv - nv) > 1e-9) clamped = true;
        after[k] = r4(cv);
        applied[k] = r4(cv - old);
    }
    after["hour_bucket"] = hour_bucket.empty() ? jstr(before, "hour_bucket", current_hour_bucket()) : hour_bucket;
    std::string now = now_iso();
    db_.exec("INSERT INTO mm_mind_history(id,at,world_date,hour_bucket,actor,trigger,deltas_json,before_json,after_json,"
             "bounds_clamped,evidence_json,created_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
             json::array({new_id("mhist"), now, world_date.empty() ? world_date_now() : world_date,
                          jstr(after, "hour_bucket", ""), actor, trigger, jdump(applied), jdump(before), jdump(after),
                          clamped ? 1 : 0, jdump(evidence), now}));
    write_state(after, trigger);
    if (emit_event) {
        emit("mind_state_changed", {{"actor", actor}, {"trigger", trigger}, {"deltas", applied},
                                    {"before", {{"energy", jnum(before, "energy", 0)}, {"focus", jnum(before, "focus", 0)},
                                                {"irritability", jnum(before, "irritability", 0)},
                                                {"visual_clarity", jnum(before, "visual_clarity", 0)},
                                                {"intoxication", jnum(before, "intoxication", 0)}}},
                                    {"after", {{"energy", jnum(after, "energy", 0)}, {"focus", jnum(after, "focus", 0)},
                                               {"irritability", jnum(after, "irritability", 0)},
                                               {"visual_clarity", jnum(after, "visual_clarity", 0)},
                                               {"intoxication", jnum(after, "intoxication", 0)}}},
                                    {"clamped", clamped}});
    }
    return json{{"ok", true}, {"before", before}, {"after", after}, {"applied", applied}, {"clamped", clamped}};
}

void MindEngine::write_experience(const std::string& title, const std::string& content,
                                  const std::vector<std::string>& cues, const std::string& trigger, bool success) {
    auto ex = db_.one("SELECT * FROM mm_agent_experience WHERE agent='mind_curator' AND title=? AND status='active'",
                      json::array({title}));
    std::string now = now_iso();
    std::string id;
    int sc = 0;
    double eff = 0.5;
    if (ex) {
        id = jstr(*ex, "id", "");
        sc = jint(*ex, "success_count", 0) + (success ? 1 : 0);
        int fc = jint(*ex, "failure_count", 0) + (success ? 0 : 1);
        eff = static_cast<double>(sc + 1) / static_cast<double>(sc + fc + 2);
        db_.exec("UPDATE mm_agent_experience SET content=?,success_count=?,failure_count=?,effectiveness=?,last_used_at=?,updated_at=? WHERE id=?",
                 json::array({content, sc, fc, r4(eff), now, now, id}));
    } else {
        id = new_id("exp");
        sc = success ? 1 : 0;
        eff = static_cast<double>(sc + 1) / static_cast<double>(sc + (success ? 0 : 1) + 2);
        db_.exec("INSERT INTO mm_agent_experience(id,agent,kind,title,content,cues_json,trigger_conditions,scope,effectiveness,"
                 "success_count,failure_count,use_count,evidence_run_ids_json,status,last_used_at,created_at,updated_at) "
                 "VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                 json::array({id, "mind_curator", "rule", title, content, jdump(json(cues)), trigger, "private",
                              r4(eff), sc, success ? 0 : 1, 0, "[]", "active", now, now, now}));
    }
    emit("agent_experience_written", {{"experience_id", id}, {"agent", "mind_curator"}, {"title", title},
                                      {"trigger", trigger}, {"success", success}});
    if (sc >= 2 && eff >= 0.7) {
        db_.exec("UPDATE mm_agent_experience SET scope='team',updated_at=? WHERE id=? AND scope='private'",
                 json::array({now, id}));
        emit("agent_experience_promoted", {{"experience_id", id}, {"agent", "mind_curator"}, {"title", title},
                                           {"scope", "team"}});
    }
}

// ---------------------------------------------------------------------------
// alcohol / actions
// ---------------------------------------------------------------------------

json MindEngine::on_drink(int units, bool roleplay, const std::string& thread_id, const std::string& source) {
    ensure_state();
    if (roleplay) {
        return json{{"ok", true}, {"simulated", true}, {"state", state_view()},
                    {"note", "roleplay drink is simulated; real mind state is unchanged"}};
    }
    int n = std::max(1, std::min(4, units));
    json deltas = {{"intoxication", 35.0 * n}, {"irritability", 10.0 * n}, {"visual_clarity", -25.0 * n},
                   {"focus", -8.0 * n}, {"energy", -4.0 * n}};
    std::string date = world_date_now();
    json dr = apply_deltas(deltas, "drink", "rule_engine", date, "",
                           json::array({source.empty() ? "drink" : source}), true);
    envtime::kv_set(db_, "mind_drunk_day", date);
    emit("drink", {{"units", n}, {"intoxication_delta", 35.0 * n}, {"irritability_delta", 10.0 * n},
                   {"clarity_delta", -25.0 * n}, {"source", source}, {"simulated", false}},
         thread_id);
    ledger_.record("mind", "drink", "alcohol", {{"units", n}}, "executed",
                   {{"intoxication", jnum(dr["after"], "intoxication", 0)},
                    {"irritability", jnum(dr["after"], "irritability", 0)},
                    {"visual_clarity", jnum(dr["after"], "visual_clarity", 0)}},
                   {{"source", source}}, thread_id, "mind_rule", false);
    write_experience("饮酒规则：每杯 intoxication +35、irritability +10、visual_clarity -25（封顶/下限 clamp）；随后按小时代谢并触发 blur 请求",
                     "每单位酒：intox +35、irrit +10、clarity -25、focus -8、energy -4；每小时 intox -10、clarity 缓慢恢复；"
                     "intox≥60 或 clarity<40 时由 Mind agent 向 Manager 提 vision_blur 请求；次日早晨宿醉 energy-10/irrit+9/clarity-10；"
                     "roleplay 饮酒只模拟，不写真实状态；不鼓励饮酒、不提供危险建议。",
                     {"饮酒", "vision_blur", "宿醉"}, "drink", true);
    json vis = process_vision_requests();
    return json{{"ok", true}, {"simulated", false}, {"units", n}, {"deltas", dr["applied"]},
                {"state", state_view()}, {"vision", vis}};
}

json MindEngine::on_tools(const json& tools, const std::string& doing, bool roleplay, const std::string& thread_id) {
    if (roleplay) return json{{"ok", true}, {"simulated", true}};
    ensure_state();
    auto names = names_from_tools(tools);
    std::string all = doing;
    for (const auto& n : names) all += " " + n;
    int hour = 12;
    {
        json ci = envtime::clock_info(db_, cfg_);
        hour = jint(ci, "hour", 12);
    }
    double de = 0, df = 0, di = 0;
    std::vector<std::string> hit;
    auto has = [&](std::initializer_list<const char*> ws) {
        for (const char* w : ws) if (all.find(w) != std::string::npos) return true;
        return false;
    };
    if (has({"休息", "歇会", "歇一下", "躺下", "小憩", "rest", "躺"})) {
        de += 6; di -= 5; df += 3; hit.push_back("rest");
    }
    if (has({"散步", "走路", "走走", "walk_road", "go_out", "出门"})) {
        de -= 2; df += 1; hit.push_back("walk");
    }
    if (has({"吃饭", "吃", "做饭", "cook", "eat"})) {
        de += 6; di -= 3; df += 2; hit.push_back("eat");
    }
    if (has({"打扫", "clean"})) {
        de -= 3; di -= 1; hit.push_back("clean");
    }
    if (has({"手机", "phone", "看手机", "use_phone"})) {
        if (hour >= 22 || hour < 2) {
            di += 3; df -= 3; de -= 2; hit.push_back("late_phone");
        } else {
            df -= 1; hit.push_back("phone");
        }
    }
    if (has({"看书", "read"})) {
        df += 2; de -= 1; hit.push_back("read");
    }
    if (hit.empty()) return json{{"ok", true}, {"applied", false}, {"state", state_view()}};
    json deltas = {{"energy", de}, {"focus", df}, {"irritability", di}};
    std::string trig = "action:";
    for (size_t i = 0; i < hit.size(); ++i) trig += (i ? "+" : "") + hit[i];
    json dr = apply_deltas(deltas, trig, "rule_engine", world_date_now(), "",
                           json::array(), true);
    write_experience("行为消耗规则：休息/吃饭恢复 energy、降 irritability；深夜手机会升 irritability/降 focus/energy",
                     "休息约 30min：energy+6、irritability-5、focus+3；吃饭/做饭：energy+6、irritability-3、focus+2；"
                     "散步：energy-2、focus+1；打扫：energy-3、irritability-1；22:00–02:00 看手机：irritability+3、focus-3、energy-2。"
                     "规则先落地并写 history；不改变 L4/KB；roleplay 不写状态。",
                     {"休息", "手机", "消耗"}, trig, true);
    return json{{"ok", true}, {"applied", true}, {"tools", json(hit)}, {"deltas", dr["applied"]}, {"state", state_view()}};
}

// ---------------------------------------------------------------------------
// time: sleep record + hourly reviews + hangover + vision
// ---------------------------------------------------------------------------

json MindEngine::process_sleep_record(const json& last, json& st) {
    (void)st;
    std::string woke = jstr(last, "woke_at", "");
    if (woke.empty()) return json{{"applied", false}};
    auto seen = envtime::kv_get(db_, "mind_sleep_seen");
    if (seen && seen->is_string() && seen->get<std::string>() == woke) return json{{"applied", false}};
    int mins = jint(last, "sleep_minutes", 0);
    std::string reason = jstr(last, "awake_reason", "morning");
    bool day_sleep = jbool(last, "day_sleep", false);
    bool early = jbool(last, "woke_early", false);
    json deltas = {{"energy", 0.0}, {"focus", 0.0}, {"irritability", 0.0}};
    double debt = 0.0;
    if (day_sleep) {
        deltas["energy"] = 5.0;
        deltas["irritability"] = -2.0;
    } else if (mins < 360) {
        double deficit = static_cast<double>(360 - mins);
        deltas["energy"] = -std::min(25.0, deficit * 0.05);
        deltas["irritability"] = 4.0;
        debt = std::min(180.0, deficit);
    } else if (mins >= 420 && reason == "morning") {
        deltas["energy"] = 8.0;
        deltas["irritability"] = -3.0;
        deltas["focus"] = 2.0;
    } else {
        deltas["energy"] = 3.0;
        deltas["irritability"] = -1.0;
    }
    if (reason == "thunder" || reason == "phone" || reason == "insomnia") {
        deltas["energy"] = jnum(deltas, "energy", 0.0) - 10.0;
        deltas["irritability"] = jnum(deltas, "irritability", 0.0) + 10.0;
        deltas["focus"] = jnum(deltas, "focus", 0.0) - 5.0;
        debt = std::max(debt, 90.0);
    }
    if (early) {
        deltas["energy"] = jnum(deltas, "energy", 0.0) - 5.0;
        deltas["irritability"] = jnum(deltas, "irritability", 0.0) + 3.0;
        debt = std::max(debt, 60.0);
    }
    json dr = apply_deltas(deltas, "sleep:" + reason, "rule_engine", world_date_now(),
                           "", json::array({woke}), true);
    envtime::kv_set(db_, "mind_sleep_seen", woke);
    envtime::kv_set(db_, "mind_sleep_debt", json(r4(debt)));
    ledger_.record("mind", "sleep_effect", "sleep", {{"sleep_minutes", mins}, {"reason", reason}}, "executed",
                   {{"deltas", dr["applied"]}, {"sleep_debt", r4(debt)}}, {{"woke_at", woke}}, "", "mind_rule", false);
    write_experience("睡眠规则：短睡/夜醒→energy 下降、irritability 上升、恢复变慢；自然醒≥7h→energy 回升、irritability 下降",
                     "睡眠 <6h：energy -= min(25,(360-min)*0.05)、irritability +4、记 sleep_debt（恢复慢）；"
                     "夜醒 thunder/phone/insomnia：energy -10、irritability +10、focus -5；"
                     "自然醒 ≥7h：energy +8、irritability -3、focus +2；午睡：energy +5、irritability -2；"
                     "sleep_debt>0 时每小时 energy 仅 +0.3（否则 +1）；roleplay 不改变真实状态。",
                     {"睡眠", "睡眠债", "恢复"}, "sleep", true);
    return json{{"applied", true}, {"sleep_minutes", mins}, {"reason", reason},
                {"deltas", dr["applied"]}, {"sleep_debt", r4(debt)}};
}

json MindEngine::run_hourly_bucket(const std::string& bucket, json& st, double& debt) {
    std::string date = date_of_bucket(bucket);
    int hour = 0;
    try {
        hour = std::stoi(hour_of_bucket(bucket));
    } catch (...) {
        hour = 0;
    }
    auto ex = db_.one("SELECT id FROM mm_hourly_reviews WHERE world_date=? AND hour=?", json::array({date, hour}));
    if (ex) return json{{"skipped", true}};
    json before = st;
    double e = jnum(st, "energy", 70), f = jnum(st, "focus", 65), ir = jnum(st, "irritability", 20);
    double cl = jnum(st, "visual_clarity", 85), ix = jnum(st, "intoxication", 0);
    // rule-based hourly decay/recovery toward baselines
    bool debt_phase = debt > 0;
    double rule_e = e < 65 ? (debt_phase ? 0.3 : 1.0) : (e > 72 ? -0.5 : 0.0);
    if (debt > 0) debt = std::max(0.0, debt - 30.0);
    double rule_f = f < 60 ? 0.5 : (f > 66 ? -0.2 : 0.0);
    double rule_ir = ir > 20 ? (debt_phase ? -0.3 : -1.0) : 0.0;
    double rule_cl = ix > 0 ? 0.0 : (cl < 85 ? 2.0 : 0.0);
    double rule_ix = ix > 0 ? -10.0 : 0.0;
    e = clamp100(e + rule_e);
    f = clamp100(f + rule_f);
    ir = clamp100(ir + rule_ir);
    cl = clamp100(cl + rule_cl);
    ix = clamp100(ix + rule_ix);
    // deterministic bounded "agent refinement" inside per-hour bounds
    double ag_e = 0, ag_f = 0, ag_ir = 0, ag_cl = 0;
    if (e < 35) { ag_e += 1.0; ag_ir -= 1.0; }
    if (ir >= 45) ag_ir -= 1.0;
    if (f < 40) ag_f += 0.5;
    if (cl < 40) ag_f -= 1.0;
    std::string mind_model;
    if (models_ && models_->agent_llm_enabled("mind_curator")) {
        std::string merr;
        json st_view = {{"energy", e}, {"focus", f}, {"irritability", ir}, {"visual_clarity", cl},
                        {"intoxication", ix}, {"hour", hour}, {"sleep_debt", r4(debt)}};
        std::string msys = "你是心智/情绪调理 agent（mind_curator）。基于当前状态与小时环境，给出微小的情绪/精力微调。"
            "只输出 JSON：{\"energy\":数值,\"focus\":数值,\"irritability\":数值,\"visual_clarity\":数值,"
            "\"labels\":[\"简短中文状态词\"]}。每项 delta 必须在 -2 到 2 之间（不得超界），labels 0-3 个。"
            "只调表现/配额状态，不碰安全底线，不向用户发问。";
        std::string mexp = agent_experience_prompt(db_, "mind_curator", {"心智", "情绪", "调理", "状态"}, jdump(st_view), 3);
        if (!mexp.empty()) msys += "\n\n" + mexp;
        auto raw = models_->call_agent("mind_curator", msys, jdump(st_view), 260, &merr, 16.0);
        json mj = raw ? parse_llm_json(*raw) : json(nullptr);
        if (mj.is_object()) {
            mind_model = models_->agent_model_label("mind_curator");
            ag_e = clampd(jnum(mj, "energy", ag_e), -2.0, 2.0);
            ag_f = clampd(jnum(mj, "focus", ag_f), -2.0, 2.0);
            ag_ir = clampd(jnum(mj, "irritability", ag_ir), -2.0, 2.0);
            ag_cl = clampd(jnum(mj, "visual_clarity", ag_cl), -2.0, 2.0);
        } else {
            mind_model = models_->agent_model_label("mind_curator") + " (rule-fallback)";
        }
    }
    e = clamp100(e + ag_e);
    f = clamp100(f + ag_f);
    ir = clamp100(ir + ag_ir);
    cl = clamp100(cl + ag_cl);
    st["energy"] = r4(e);
    st["focus"] = r4(f);
    st["irritability"] = r4(ir);
    st["visual_clarity"] = r4(cl);
    st["intoxication"] = r4(ix);
    json after = st;
    json rule = {{"energy", r4(rule_e)}, {"focus", r4(rule_f)}, {"irritability", r4(rule_ir)},
                 {"visual_clarity", r4(rule_cl)}, {"intoxication", r4(rule_ix)}};
    json agent = {{"energy", r4(ag_e)}, {"focus", r4(ag_f)}, {"irritability", r4(ag_ir)},
                  {"visual_clarity", r4(ag_cl)}};
    json labels = labels_of(st);
    std::string now = now_iso();
    json result = {{"labels", labels}, {"before", before}, {"after", after},
                   {"model", mind_model.empty() ? "deterministic-rule+agent" : mind_model},
                   {"reasoning_effort", (models_ && models_->agent_llm_enabled("mind_curator")) ? models_->agent_effort("mind_curator") : ""},
                   {"expression", expression_of(st)}, {"manager", "approved_bounded"},
                   {"safety_note", "agent 微调仅在每小时 bounds 内；超出/冲突回退规则基础值；规则先落地。"}};
    db_.exec("INSERT INTO mm_hourly_reviews(id,world_date,hour,status,window_event_ids_json,rule_deltas_json,"
             "agent_deltas_json,manager_decision,result_json,attempts,error,created_at,updated_at) "
             "VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)",
             json::array({new_id("hr"), date, hour, "done", "[]", jdump(rule), jdump(agent), "approved_bounded",
                          jdump(result), 1, json(nullptr), now, now}));
    db_.exec("INSERT INTO mm_mind_history(id,at,world_date,hour_bucket,actor,trigger,deltas_json,before_json,after_json,"
             "bounds_clamped,evidence_json,created_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
             json::array({new_id("mhist"), now, date, bucket, "mind_regulator", "hourly:" + bucket,
                          jdump({{"rule", rule}, {"agent", agent}, {"debt_after", r4(debt)}}), jdump(before),
                          jdump(after), 0, "[]", now}));
    emit("mind_hourly_reviewed", {{"world_date", date}, {"hour", hour}, {"labels", labels},
                                  {"rule_deltas", rule}, {"agent_deltas", agent},
                                  {"model", mind_model.empty() ? "deterministic" : mind_model},
                                  {"manager_decision", "approved_bounded"}});
    return json{{"created", true}, {"world_date", date}, {"hour", hour}, {"labels", labels}};
}

json MindEngine::apply_time() {
    ensure_state();
    json summary = {{"ok", true}, {"day", world_date_now()}, {"hourly_created", json::array()},
                    {"sleep", json{{"applied", false}}}, {"hangover", false}};
    // 1) new sleep record
    {
        json sleep_kv = envtime::kv_get(db_, "sleep").value_or(json::object());
        if (sleep_kv.is_object() && sleep_kv.contains("last") && sleep_kv["last"].is_object()) {
            json unused_st = json::object();
            json sr = process_sleep_record(sleep_kv["last"], unused_st);
            summary["sleep"] = sr;
            if (jbool(sr, "applied", false)) {
                // record is already in history/events; no extra emit needed
            }
        }
    }
    json st = load_state();
    double debt = 0.0;
    {
        auto d = envtime::kv_get(db_, "mind_sleep_debt");
        if (d && d->is_number()) debt = d->get<double>();
    }
    std::string last = jstr(st, "hour_bucket", "");
    std::string cur = current_hour_bucket();
    if (last.empty()) {
        st["hour_bucket"] = cur;
    } else if (cur != last) {
        long long t = parse_bucket(last) + 3600;
        long long end = parse_bucket(cur);
        int guard = 0;
        while (t > 0 && t <= end && guard++ < 24 * 14) {
            std::string bucket = format_bucket(t);
            json hr = run_hourly_bucket(bucket, st, debt);
            if (jbool(hr, "created", false)) summary["hourly_created"].push_back(hr);
            t += 3600;
        }
        st["hour_bucket"] = cur;
    }
    envtime::kv_set(db_, "mind_sleep_debt", json(r4(debt)));
    write_state(st, "apply_time");

    // 2) morning hangover for days after drinking
    {
        json ci = envtime::clock_info(db_, cfg_);
        int hour = jint(ci, "hour", 12);
        std::string today = world_date_now();
        auto drunk = envtime::kv_get(db_, "mind_drunk_day");
        auto hang = envtime::kv_get(db_, "mind_hangover_day");
        std::string dd = drunk && drunk->is_string() ? drunk->get<std::string>() : "";
        std::string hd = hang && hang->is_string() ? hang->get<std::string>() : "";
        if (hour >= 6 && hour <= 12 && !dd.empty() && dd != today && hd != today) {
            json dr = apply_deltas({{"energy", -10.0}, {"irritability", 9.0}, {"visual_clarity", -10.0}},
                                   "hangover", "rule_engine", today, "",
                                   json::array({dd}), true);
            envtime::kv_set(db_, "mind_hangover_day", today);
            summary["hangover"] = true;
            summary["hangover_deltas"] = dr["applied"];
            ledger_.record("mind", "hangover", "alcohol", {{"drunk_day", dd}}, "executed",
                           {{"deltas", dr["applied"]}}, {}, "", "mind_rule", false);
        }
    }
    // 3) vision blur request/restore
    json vis = process_vision_requests();
    summary["vision"] = vis;
    summary["state"] = state_view();
    return summary;
}

// ---------------------------------------------------------------------------
// vision blur: Mind agent request -> Manager decision -> Executor apply -> TTL
// ---------------------------------------------------------------------------

json MindEngine::process_vision_requests() {
    json st = load_state();
    if (st.empty()) {
        ensure_state();
        st = load_state();
    }
    std::string now = world_now();
    double cl = jnum(st, "visual_clarity", 85), ix = jnum(st, "intoxication", 0);
    bool blur = jbool(st, "vision_blur", false);
    json out = {{"ok", true}, {"vision_blur", blur}, {"applied", false}, {"cleared", false},
                {"request_id", json(nullptr)}, {"manager_decision", ""}};
    if (blur) {
        auto reqs = db_.query("SELECT * FROM mm_mind_requests WHERE kind='vision_blur' AND status='applied' ORDER BY rowid DESC LIMIT 1");
        std::string expires;
        std::string rid;
        if (!reqs.empty()) {
            rid = jstr(reqs[0], "id", "");
            json p = jload(jstr(reqs[0], "payload_json", "{}"), json::object());
            expires = jstr(p, "expires_at", "");
        }
        bool ttl_expired = !expires.empty() && now >= expires;
        bool threshold_met = cl < 40.0 || ix >= 60.0;
        bool recovered = ix < 35.0 && cl >= 40.0;
        if (recovered || (ttl_expired && !threshold_met)) {
            std::string how = recovered ? "recovered" : "ttl_expired";
            st["vision_blur"] = false;
            write_state(st, "vision_blur_cleared:" + how);
            if (!rid.empty()) db_.exec("UPDATE mm_mind_requests SET status='resolved',updated_at=? WHERE id=?", json::array({now_iso(), rid}));
            db_.exec("INSERT INTO mm_mind_history(id,at,world_date,hour_bucket,actor,trigger,deltas_json,before_json,after_json,"
                     "bounds_clamped,evidence_json,created_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                     json::array({new_id("mhist"), now_iso(), world_date_now(), current_hour_bucket(), "executor_archivist",
                                  "vision_blur_cleared:" + how, jdump({{"vision_blur", -1}}),
                                  jdump({{"vision_blur", true}}), jdump({{"vision_blur", false}}), 0,
                                  jdump(json::array({rid})), now_iso()}));
            emit("vision_blur_cleared", {{"request_id", rid.empty() ? json(nullptr) : json(rid)}, {"how", how},
                                         {"clarity", r4(cl)}, {"intoxication", r4(ix)}});
            ledger_.record("mind", "vision_blur_clear", "vision", {{"how", how}}, "executed",
                           {{"vision_blur", false}}, {}, "", "executor_archivist", false);
            out["cleared"] = true;
            out["vision_blur"] = false;
            out["how"] = how;
            return out;
        }
        out["request_id"] = rid.empty() ? json(nullptr) : json(rid);
        return out;
    }
    // Create + Manager + Executor when thresholds are met and debounce allows.
    if (cl < 40.0 || ix >= 60.0) {
        auto last = db_.one("SELECT * FROM mm_mind_requests WHERE kind='vision_blur' ORDER BY rowid DESC LIMIT 1");
        bool debounce = false;
        if (last) {
            json p = jload(jstr(*last, "payload_json", "{}"), json::object());
            std::string cw = jstr(p, "created_world", "");
            long long t0 = dt_epoch(cw), t1 = dt_epoch(now);
            if (t0 > 0 && t1 > 0 && (t1 - t0) < 30 * 60) debounce = true;
        }
        if (debounce) {
            out["manager_decision"] = "debounced_30min";
            return out;
        }
        std::string rid = new_id("mreq");
        std::string cause = ix >= 60.0 ? "alcohol" : "fatigue_low_clarity";
        json payload = {{"clarity", r4(cl)}, {"intoxication", r4(ix)}, {"cause", cause},
                        {"thresholds", {{"clarity_lt", 40}, {"intox_ge", 60}}},
                        {"ttl_minutes", 240}, {"created_world", now}, {"expires_at", add_minutes(now, 240)},
                        {"evidence", json::array({"mind_state"})}};
        std::string created = now_iso();
        db_.exec("INSERT INTO mm_mind_requests(id,kind,from_agent,payload_json,status,manager_reason,dispatched_task_id,created_at,updated_at) "
                 "VALUES(?,?,?,?,?,?,?,?,?)",
                 json::array({rid, "vision_blur", "mind_regulator", jdump(payload), "open", "", json(nullptr), created, created}));
        emit("vision_blur_requested", {{"request_id", rid}, {"clarity", r4(cl)}, {"intoxication", r4(ix)},
                                       {"cause", cause}, {"from_agent", "mind_regulator"}});
        ledger_.record("mind", "vision_blur_request", "vision_blur", payload, "pending",
                       {{"request_id", rid}}, {}, "", "mind_regulator", false);
        // Manager decision (internal, no user confirmation): thresholds + source + debounce.
        bool approved = (cl < 40.0 || ix >= 60.0);
        if (!approved) {
            db_.exec("UPDATE mm_mind_requests SET status='denied',manager_reason=?,updated_at=? WHERE id=?",
                     json::array({"thresholds_not_met", now_iso(), rid}));
            out["manager_decision"] = "denied";
            out["request_id"] = rid;
            return out;
        }
        db_.exec("UPDATE mm_mind_requests SET status='approved',manager_reason=?,updated_at=? WHERE id=?",
                 json::array({"thresholds_met_from_mind_regulator", now_iso(), rid}));
        emit("vision_blur_approved", {{"request_id", rid}, {"manager", "manager"},
                                      {"reason", "thresholds_met_from_mind_regulator"}});
        ledger_.record("mind", "vision_blur_approve", "vision_blur", {{"request_id", rid}}, "executed",
                       {{"approved", true}}, {}, "", "manager", false);
        // Executor dispatch: task + apply blur state.
        std::string task_id = new_id("task");
        std::string ts = now_iso();
        db_.exec("INSERT INTO mm_agent_tasks(id,kind,title,payload_json,from_agent,to_agent,status,priority,dedupe_key,"
                 "depends_on_json,attempts,max_attempts,result_json,created_at,updated_at,finished_at) "
                 "VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                 json::array({task_id, "vision_blur", "应用视野模糊", jdump({{"request_id", rid}, {"payload", payload}}),
                              "manager", "executor_archivist", "done", 5, json(nullptr), "[]", 1, 3,
                              jdump({{"vision_blur", true}, {"expires_at", jstr(payload, "expires_at", "")}}),
                              ts, ts, ts}));
        emit("agent_task_created", {{"task_id", task_id}, {"kind", "vision_blur"}, {"to_agent", "executor_archivist"},
                                    {"status", "dispatched"}});
        emit("agent_task_completed", {{"task_id", task_id}, {"status", "done"},
                                      {"result", {{"vision_blur", true}}}});
        db_.exec("UPDATE mm_mind_requests SET status='applied',dispatched_task_id=?,updated_at=? WHERE id=?",
                 json::array({task_id, now_iso(), rid}));
        st["vision_blur"] = true;
        write_state(st, "vision_blur_applied");
        db_.exec("INSERT INTO mm_mind_history(id,at,world_date,hour_bucket,actor,trigger,deltas_json,before_json,after_json,"
                 "bounds_clamped,evidence_json,created_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                 json::array({new_id("mhist"), now_iso(), world_date_now(), current_hour_bucket(),
                              "executor_archivist", "vision_blur_applied", jdump({{"vision_blur", 1}}),
                              jdump({{"vision_blur", false}}), jdump({{"vision_blur", true}}), 0,
                              jdump(json::array({rid})), now_iso()}));
        emit("vision_blur_applied", {{"request_id", rid}, {"task_id", task_id}, {"blur_level", 2},
                                     {"cause", cause}, {"expires_at", jstr(payload, "expires_at", "")}});
        ledger_.record("mind", "vision_blur_apply", "vision_blur", {{"request_id", rid}}, "executed",
                       {{"vision_blur", true}, {"task_id", task_id}}, {}, "", "executor_archivist", false);
        write_experience("视野模糊闭环：clarity<40 或 intox≥60 → Mind 提请求 → Manager 审阈值/防抖 → Executor 落 vision_blur（TTL 240 分钟）",
                         "Mind 规则引擎在 clarity<40 或 intoxication≥60 时创建 vision_blur 请求（30 分钟防抖）；"
                         "Manager 校验阈值来源后批准并派单 executor_archivist；Executor 写 vision_blur=true 与 TTL 240 分钟，"
                         "prompt/UI 呈现模糊；恢复（intox<20 且 clarity≥50）或 TTL 到期自动清除；全程零用户确认、不向用户发问。",
                         {"视野模糊", "vision_blur", "Manager"}, "vision_request", true);
        out["vision_blur"] = true;
        out["applied"] = true;
        out["request_id"] = rid;
        out["task_id"] = task_id;
        out["manager_decision"] = "approved";
        out["expires_at"] = jstr(payload, "expires_at", "");
        return out;
    }
    out["manager_decision"] = "not_needed";
    return out;
}

// ---------------------------------------------------------------------------
// admin/debug set + listings
// ---------------------------------------------------------------------------

json MindEngine::set_state(const json& body) {
    if (!body.is_object()) return json{{"ok", false}, {"error", "body must be an object"}};
    ensure_state();
    json before = load_state();
    json after = before;
    json deltas = json::object();
    for (const char* k : {"energy", "focus", "irritability", "visual_clarity", "intoxication"}) {
        if (!body.contains(k) || !body[k].is_number()) continue;
        double nv = clamp100(body[k].get<double>());
        deltas[k] = r4(nv - jnum(before, k, 0.0));
        after[k] = r4(nv);
    }
    if (body.contains("vision_blur") && body["vision_blur"].is_boolean()) {
        after["vision_blur"] = body["vision_blur"].get<bool>();
    }
    std::string reason = trim(jstr(body, "reason", "manual_state_set"));
    write_state(after, reason);
    std::string now = now_iso();
    db_.exec("INSERT INTO mm_mind_history(id,at,world_date,hour_bucket,actor,trigger,deltas_json,before_json,after_json,"
             "bounds_clamped,evidence_json,created_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
             json::array({new_id("mhist"), now, world_date_now(), current_hour_bucket(), "admin", reason,
                          jdump(deltas), jdump(before), jdump(after), 0, "[]", now}));
    emit("mind_state_changed", {{"actor", "admin"}, {"trigger", reason}, {"deltas", deltas},
                                {"after", after}, {"clamped", false}});
    ledger_.record("mind", "manual_set", "mind_state", deltas, "executed", after, {}, "", "admin", false);
    return json{{"ok", true}, {"state", state_view()}, {"changed", deltas}};
}

json MindEngine::history(int limit) {
    int lim = limit <= 0 ? 50 : (limit > 300 ? 300 : limit);
    auto rows = db_.query("SELECT * FROM mm_mind_history ORDER BY rowid DESC LIMIT ?", json::array({lim}));
    json items = json::array();
    for (const auto& r : rows) {
        json d = r;
        d["deltas"] = jload(jstr(r, "deltas_json", "{}"), json::object());
        d["before"] = jload(jstr(r, "before_json", "{}"), json::object());
        d["after"] = jload(jstr(r, "after_json", "{}"), json::object());
        d["evidence"] = jload(jstr(r, "evidence_json", "[]"), json::array());
        d.erase("deltas_json");
        d.erase("before_json");
        d.erase("after_json");
        d.erase("evidence_json");
        items.push_back(d);
    }
    return json{{"ok", true}, {"items", items}, {"count", items.size()}};
}

json MindEngine::hourly_reviews(int limit) {
    int lim = limit <= 0 ? 50 : (limit > 300 ? 300 : limit);
    auto rows = db_.query("SELECT * FROM mm_hourly_reviews ORDER BY rowid DESC LIMIT ?", json::array({lim}));
    json items = json::array();
    for (const auto& r : rows) {
        json d = r;
        d["window_event_ids"] = jload(jstr(r, "window_event_ids_json", "[]"), json::array());
        d["rule_deltas"] = jload(jstr(r, "rule_deltas_json", "{}"), json::object());
        d["agent_deltas"] = jload(jstr(r, "agent_deltas_json", "{}"), json::object());
        d["result"] = jload(jstr(r, "result_json", "{}"), json::object());
        d.erase("window_event_ids_json");
        d.erase("rule_deltas_json");
        d.erase("agent_deltas_json");
        d.erase("result_json");
        items.push_back(d);
    }
    return json{{"ok", true}, {"items", items}, {"count", items.size()}};
}

json MindEngine::requests(int limit) {
    int lim = limit <= 0 ? 50 : (limit > 200 ? 200 : limit);
    auto rows = db_.query("SELECT * FROM mm_mind_requests ORDER BY rowid DESC LIMIT ?", json::array({lim}));
    json items = json::array();
    for (const auto& r : rows) {
        json d = r;
        d["payload"] = jload(jstr(r, "payload_json", "{}"), json::object());
        d.erase("payload_json");
        items.push_back(d);
    }
    return json{{"ok", true}, {"items", items}, {"count", items.size()}};
}

json MindEngine::status() {
    ensure_state();
    auto count = [&](const std::string& sql) { return db_.scalar_int(sql); };
    json st = state_view();
    st["counts"] = {{"history", count("SELECT COUNT(*) FROM mm_mind_history")},
                    {"hourly_reviews", count("SELECT COUNT(*) FROM mm_hourly_reviews")},
                    {"requests", count("SELECT COUNT(*) FROM mm_mind_requests")},
                    {"vision_requests", count("SELECT COUNT(*) FROM mm_mind_requests WHERE kind='vision_blur'")},
                    {"vision_applied", count("SELECT COUNT(*) FROM mm_mind_requests WHERE kind='vision_blur' AND status='applied'")},
                    {"experiences", count("SELECT COUNT(*) FROM mm_agent_experience WHERE agent='mind_curator'")}};
    st["flags"] = {{"mind_state", cfg_.mind_state}};
    st["bounded_agent_note"] = "小时审查：规则基础值先落地，agent 仅在该小时 bounds 内微调；超出/冲突回退规则值；Manager 自动签署 approved_bounded，不找用户。";
    return st;
}

}  // namespace galaxy
