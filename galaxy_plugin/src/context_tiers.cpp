#include "context_tiers.hpp"

#include "envtime.hpp"
#include "events.hpp"

#include <algorithm>
#include <cmath>
#include <map>
#include <set>
#include <unordered_set>

namespace galaxy {

namespace {

bool contains_any(const std::string& text, std::initializer_list<const char*> words) {
    for (const char* w : words) if (text.find(w) != std::string::npos) return true;
    return false;
}

std::string clean_line(const std::string& s) {
    std::string out;
    for (const auto& c : utf8_chars(trim(s))) {
        if (c == "\n" || c == "\r" || c == "\t") out += " ";
        else out += c;
    }
    return trim(out);
}

std::unordered_set<std::string> grams_of(const std::string& text) {
    auto chars = utf8_chars(text);
    std::unordered_set<std::string> out;
    for (size_t i = 0; i + 1 < chars.size(); ++i) out.insert(chars[i] + chars[i + 1]);
    return out;
}

double cosine(const std::vector<float>& a, const std::vector<float>& b) {
    if (a.empty() || a.size() != b.size()) return 0.0;
    double dot = 0.0, na = 0.0, nb = 0.0;
    for (size_t i = 0; i < a.size(); ++i) {
        dot += static_cast<double>(a[i]) * static_cast<double>(b[i]);
        na += static_cast<double>(a[i]) * static_cast<double>(a[i]);
        nb += static_cast<double>(b[i]) * static_cast<double>(b[i]);
    }
    if (na <= 1e-12 || nb <= 1e-12) return 0.0;
    double c = dot / (std::sqrt(na) * std::sqrt(nb));
    return c < 0.0 ? 0.0 : (c > 1.0 ? 1.0 : c);
}

double r3(double v) { return std::round(v * 1000.0) / 1000.0; }

json arr_of(const json& row, const char* json_key, const char* out_key) {
    json v = jload(jstr(row, json_key, "[]"), json::array());
    if (!v.is_array()) v = json::array();
    return v;
}

std::string join_cues(const json& cues) {
    std::vector<std::string> out;
    if (cues.is_array()) for (const auto& c : cues) if (c.is_string()) out.push_back(c.get<std::string>());
    return join(out, " ");
}

std::string l2_vec_text(const json& row) {
    return clean_line(jstr(row, "text", "")) + " " + join_cues(arr_of(row, "cues_json", "cues"));
}

std::string l3_vec_text(const json& row) {
    return clean_line(jstr(row, "title", "")) + " " + clean_line(jstr(row, "summary", "")) + " " +
           join_cues(arr_of(row, "cues_json", "cues"));
}

}  // namespace

ContextTiers::ContextTiers(Database& db, const Config& cfg, MemoryKb& kb) : db_(db), cfg_(cfg), kb_(kb) {}

void ContextTiers::set_l2_llm(std::function<std::optional<std::string>(const std::string&, const std::string&)> fn) {
    l2_llm_ = std::move(fn);
}

std::string ContextTiers::current_day_impl() const {
    json ci = envtime::clock_info(db_, cfg_);
    std::string d = jstr(ci, "date", "");
    if (d.size() >= 10) return d.substr(0, 10);
    std::string now = now_iso();
    return now.size() >= 10 ? now.substr(0, 10) : now;
}

std::string ContextTiers::current_day() const { return current_day_impl(); }

// ---------------------------------------------------------------------------
// L2 summarisation (deterministic fallback; P2 agents can refine with LLM)
// ---------------------------------------------------------------------------

json ContextTiers::summarize_turn(const json& turn, const std::vector<std::string>& extra_cues) const {
    std::string user = clean_line(jstr(turn, "user_text", ""));
    std::string ai = clean_line(jstr(turn, "assistant_text", ""));
    std::string maint = clean_line(jstr(turn, "maintenance_line", ""));
    std::string text;
    if (!user.empty() && !ai.empty()) {
        text = "用户说“" + utf8_truncate(user, 26) + "”，AI 回应“" + utf8_truncate(ai, 26) + "”";
    } else if (!user.empty()) {
        text = "用户说“" + utf8_truncate(user, 40) + "”";
    } else if (!ai.empty()) {
        text = "AI 回应“" + utf8_truncate(ai, 40) + "”";
    }
    if (!maint.empty()) {
        if (!text.empty()) text += "；";
        text += "行动：" + utf8_truncate(maint, 24);
    }
    text = utf8_truncate(trim(text), 80);

    // Explicit cues (provided by the caller/KB entity hints) are authoritative;
    // otherwise fall back to heuristic cue extraction (P2 agents replace this
    // with LLM entity/cue extraction when available).
    std::vector<std::string> cues;
    std::set<std::string> seen;
    if (!extra_cues.empty()) {
        for (const auto& c : extra_cues) {
            std::string t = trim(c);
            if (!t.empty() && seen.insert(to_lower_ascii(t)).second && cues.size() < 12) cues.push_back(t);
        }
    } else {
        for (const auto& c : extract_cues(user + " " + ai + " " + maint, {}, 8)) {
            std::string t = trim(c);
            if (!t.empty() && seen.insert(to_lower_ascii(t)).second) cues.push_back(t);
        }
    }

    double importance = 0.45;
    if (!maint.empty()) importance += 0.15;
    std::string all = user + " " + ai + " " + maint;
    if (contains_any(all, {"重要", "记得", "记住", "喜欢", "最爱", "在意", "讨厌", "生气", "难过", "开心", "害怕",
                           "约定", "以后", "决定", "梗", "谐音", "典故", "来源", "意思是", "指的是"})) {
        importance += 0.15;
    }
    importance += 0.05 * static_cast<double>(std::min<size_t>(cues.size(), 3));
    if (utf8_len(user) >= 30) importance += 0.05;
    importance = clampd(importance, 0.2, 1.0);

    std::string kind = "concept";
    if (contains_any(all, {"梗", "谐音", "典故", "来源", "意思是", "指的是", "代表", "叫做", "知识", "定义", "记住",
                           "为什么"})) {
        kind = "knowledge_candidate";
    } else if (!maint.empty()) {
        kind = "event";
    }
    return json{{"text", text}, {"cues", json(cues)}, {"importance", round4(importance)}, {"kind", kind}};
}

// ---------------------------------------------------------------------------
// L1: rolling window + eviction -> L2
// ---------------------------------------------------------------------------

json ContextTiers::l1_messages(const std::string& thread_id, bool roleplay) {
    std::string tid = trim(thread_id);
    if (tid.empty()) return json::array();
    sync_day();
    seed_l1_if_empty(tid);
    auto rows = db_.query("SELECT * FROM mm_l1_turns WHERE thread_id=? AND evicted_at IS NULL ORDER BY rowid ASC",
                          json::array({tid}));
    json msgs = json::array();
    for (const auto& r : rows) {
        if (jbool(r, "roleplay", false) != roleplay) continue;
        std::string u = jstr(r, "user_text", "");
        std::string a = jstr(r, "assistant_text", "");
        std::string m = jstr(r, "maintenance_line", "");
        if (!u.empty()) msgs.push_back({{"role", "user"}, {"content", utf8_truncate(u, 2000)}});
        if (!a.empty() || !m.empty()) {
            std::string content = utf8_truncate(a, 2000);
            if (!m.empty()) {
                if (!content.empty()) content += "\n";
                content += "（" + utf8_truncate(m, 240) + "）";
            }
            msgs.push_back({{"role", "assistant"}, {"content", utf8_truncate(content, 2200)}});
        }
    }
    return msgs;
}

void ContextTiers::seed_l1_if_empty(const std::string& thread_id) {
    if (db_.scalar_int("SELECT COUNT(*) AS n FROM mm_l1_turns WHERE thread_id=?", json::array({thread_id})) > 0) return;
    auto rows = db_.query("SELECT topic,payload_json,roleplay,occurred_at,id FROM events WHERE thread_id=? AND topic IN ('user_message','assistant_message') ORDER BY rowid DESC LIMIT 80",
                          json::array({thread_id}));
    std::reverse(rows.begin(), rows.end());
    struct Turn {
        std::string user, assistant, started, ended, day;
        bool roleplay = false;
        std::vector<std::string> ids;
    };
    std::vector<Turn> turns;
    Turn cur;
    bool has = false;
    std::string pending_user, pending_start, pending_id;
    bool pending_roleplay = false;
    auto flush = [&]() {
        if (!pending_user.empty() || has) {
            cur.user = pending_user;
            cur.started = pending_start.empty() ? now_iso() : pending_start;
            cur.ended = cur.started;
            cur.roleplay = pending_roleplay;
            if (!pending_id.empty()) cur.ids.push_back(pending_id);
            turns.push_back(cur);
            cur = Turn{};
            has = false;
            pending_user.clear();
            pending_start.clear();
            pending_id.clear();
            pending_roleplay = false;
        }
    };
    for (const auto& r : rows) {
        std::string topic = jstr(r, "topic", "");
        json p = jload(jstr(r, "payload_json", "{}"), json::object());
        std::string text = trim(jstr(p, "text", ""));
        std::string at = jstr(r, "occurred_at", "");
        bool rp = jbool(r, "roleplay", false);
        if (topic == "user_message") {
            if (has && !pending_user.empty()) flush();
            pending_user = text;
            pending_start = at;
            pending_id = jstr(r, "id", "");
            pending_roleplay = rp;
            cur = Turn{};
            has = true;
        } else if (topic == "assistant_message") {
            if (!has && pending_user.empty()) {
                // assistant without preceding user in the window: keep as its own turn
                cur = Turn{};
                cur.started = at;
                has = true;
            }
            cur.user = pending_user;
            cur.assistant = text;
            cur.started = pending_start.empty() ? at : pending_start;
            cur.ended = at;
            cur.roleplay = pending_roleplay || rp;
            cur.day = at.size() >= 10 ? at.substr(0, 10) : current_day_impl();
            if (!pending_id.empty()) cur.ids.push_back(pending_id);
            cur.ids.push_back(jstr(r, "id", ""));
            turns.push_back(cur);
            cur = Turn{};
            has = false;
            pending_user.clear();
            pending_start.clear();
            pending_id.clear();
            pending_roleplay = false;
        }
    }
    if (!pending_user.empty()) {
        cur.user = pending_user;
        cur.assistant = "";
        cur.started = pending_start.empty() ? now_iso() : pending_start;
        cur.ended = cur.started;
        cur.roleplay = pending_roleplay;
        cur.day = pending_start.size() >= 10 ? pending_start.substr(0, 10) : current_day_impl();
        cur.ids.push_back(pending_id);
        turns.push_back(cur);
    }
    if (static_cast<int>(turns.size()) > cfg_.l1_turns) {
        turns.erase(turns.begin(), turns.begin() + (static_cast<int>(turns.size()) - cfg_.l1_turns));
    }
    std::string now = now_iso();
    for (const auto& t : turns) {
        std::string tid_turn = new_id("turn");
        json eids = json::array();
        for (const auto& e : t.ids) if (!e.empty()) eids.push_back(e);
        db_.exec("INSERT OR IGNORE INTO mm_l1_turns(thread_id,turn_id,day,started_at,ended_at,user_text,assistant_text,"
                 "maintenance_line,event_ids_json,token_est,pinned,roleplay,created_at,updated_at) "
                 "VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                 json::array({thread_id, tid_turn, t.day.empty() ? current_day_impl() : t.day,
                              t.started.empty() ? now : t.started, t.ended.empty() ? now : t.ended,
                              utf8_truncate(t.user, 2000), utf8_truncate(t.assistant, 2000), "",
                              jdump(eids), static_cast<int>((utf8_len(t.user) + utf8_len(t.assistant)) / 2), 0,
                              t.roleplay ? 1 : 0, now, now}));
    }
}

void ContextTiers::enforce_window(const std::string& thread_id, const std::string& day,
                                  std::vector<std::string>& evicted, json& l2_created) {
    auto rows = db_.query("SELECT * FROM mm_l1_turns WHERE thread_id=? AND evicted_at IS NULL ORDER BY rowid ASC",
                          json::array({thread_id}));
    auto chars_of = [](const json& r) {
        return utf8_len(jstr(r, "user_text", "")) + utf8_len(jstr(r, "assistant_text", "")) +
               utf8_len(jstr(r, "maintenance_line", ""));
    };
    size_t total = 0;
    for (const auto& r : rows) total += chars_of(r);
    size_t count = rows.size();
    size_t idx = 0;
    std::string now = now_iso();
    while (idx < rows.size() &&
           (static_cast<int>(count) > cfg_.l1_turns || (static_cast<int>(total) > cfg_.l1_chars && count > 1))) {
        const json& r = rows[idx];
        std::string turn_id = jstr(r, "turn_id", "");
        bool rp = jbool(r, "roleplay", false);
        db_.exec("UPDATE mm_l1_turns SET evicted_at=?, updated_at=? WHERE thread_id=? AND turn_id=?",
                 json::array({now, now, thread_id, turn_id}));
        evicted.push_back(turn_id);
        total -= chars_of(r);
        --count;
        if (!rp) {
            json turn = {{"turn_id", turn_id}, {"user_text", jstr(r, "user_text", "")},
                         {"assistant_text", jstr(r, "assistant_text", "")},
                         {"maintenance_line", jstr(r, "maintenance_line", "")},
                         {"event_ids", arr_of(r, "event_ids_json", "event_ids")},
                         {"day", jstr(r, "day", day)}};
            std::vector<std::string> extra;
            for (const auto& c : arr_of(r, "cues_json", "cues")) {
                if (c.is_string()) extra.push_back(c.get<std::string>());
            }
            json summary = summarize_turn(turn, extra);
            std::string l2id = l2_store(turn, summary, day, thread_id);
            if (!l2id.empty()) l2_created.push_back(l2id);
        }
        ++idx;
    }
}

std::string ContextTiers::l2_store(const json& turn, const json& summary, const std::string& day,
                                   const std::string& thread_id) {
    std::string turn_id = jstr(turn, "turn_id", "");
    std::string now = now_iso();
    json refined = summary;
    if (l2_llm_) {
        std::string user = clean_line(jstr(turn, "user_text", ""));
        std::string ai = clean_line(jstr(turn, "assistant_text", ""));
        std::string maint = clean_line(jstr(turn, "maintenance_line", ""));
        auto out = l2_llm_(
            "你是上下文维护 agent（context_curator）。把这一轮的对话压缩成一句客观中文摘要（不超过 60 字），"
            "保留关键对象、偏好/事件/约定，不要评论、不要换行。只输出这句摘要本身。",
            "用户：" + user + "\n助手：" + ai + (maint.empty() ? "" : "\n行动：" + maint));
        if (out && !trim(*out).empty()) {
            refined["text"] = utf8_truncate(clean_line(*out), 80);
            refined["summary_mode"] = "llm";
        }
    }
    const json& summary_use = refined;
    auto existing = db_.one("SELECT id FROM mm_l2_summaries WHERE thread_id=? AND from_turn_id=? AND to_turn_id=''",
                            json::array({thread_id, turn_id}));
    std::string id = existing ? jstr(*existing, "id", "") : new_id("l2");
    json refs = json::array({turn_id});
    if (turn.value("event_ids", json::array()).is_array()) {
        for (const auto& e : turn["event_ids"]) if (e.is_string()) refs.push_back(e);
    }
    std::string text = utf8_truncate(clean_line(jstr(summary_use, "text", "")), 80);
    json cues = summary_use.value("cues", json::array());
    double imp = jnum(summary_use, "importance", 0.5);
    std::string kind = jstr(summary_use, "kind", "concept");
    if (existing) {
        db_.exec("UPDATE mm_l2_summaries SET text=?,cues_json=?,importance=?,kind=?,source_refs_json=?,status='active',"
                 "expires_day=?,updated_at=? WHERE id=?",
                 json::array({text, jdump(cues), imp, kind, jdump(refs), day, now, id}));
    } else {
        db_.exec("INSERT INTO mm_l2_summaries(id,thread_id,day,from_turn_id,to_turn_id,text,cues_json,importance,kind,"
                 "source_refs_json,status,expires_day,created_at,updated_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                 json::array({id, thread_id, day, turn_id, "", text, jdump(cues), imp, kind, jdump(refs), "active",
                              day, now, now}));
    }
    if (kb_.embedding_enabled()) {
        std::string vtext = clean_line(text) + " " + join_cues(cues);
        std::string emodel;
        std::string eerr;
        std::vector<float> vec = kb_.embed_text(vtext, &emodel, &eerr);
        if (!vec.empty()) kb_.store_embedding_for("l2", id, vec, vtext);
    }
    return id;
}

json ContextTiers::record_turn(const std::string& thread_id, const std::string& user_text,
                               const std::string& assistant_text, const std::string& maintenance_line,
                               const std::vector<std::string>& extra_cues,
                               const std::vector<std::string>& event_ids, bool roleplay) {
    std::string tid = trim(thread_id);
    if (tid.empty()) return json{{"ok", false}, {"error", "thread_id is required"}};
    std::string day = current_day_impl();
    std::string now = now_iso();
    std::string turn_id = new_id("turn");
    json eids = json::array();
    for (const auto& e : event_ids) if (!e.empty()) eids.push_back(e);
    int token_est = static_cast<int>((utf8_len(user_text) + utf8_len(assistant_text)) / 2);
    json l1_cues = json::array();
    for (const auto& c : extra_cues) {
        std::string t = trim(c);
        if (!t.empty()) l1_cues.push_back(t);
    }
    db_.exec("INSERT INTO mm_l1_turns(thread_id,turn_id,day,started_at,ended_at,user_text,assistant_text,maintenance_line,"
             "cues_json,event_ids_json,token_est,pinned,roleplay,created_at,updated_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
             json::array({tid, turn_id, day, now, now, utf8_truncate(clean_line(user_text), 2000),
                          utf8_truncate(clean_line(assistant_text), 2000),
                          utf8_truncate(clean_line(maintenance_line), 240), jdump(l1_cues), jdump(eids), token_est, 0,
                          roleplay ? 1 : 0, now, now}));
    std::vector<std::string> evicted;
    json l2_created = json::array();
    enforce_window(tid, day, evicted, l2_created);
    if (!roleplay) refresh_l3(day, tid);
    sync_day();
    json out = {{"ok", true}, {"day", day}, {"turn_id", turn_id},
                {"l1_active", static_cast<int>(db_.scalar_int(
                     "SELECT COUNT(*) AS n FROM mm_l1_turns WHERE thread_id=? AND evicted_at IS NULL", json::array({tid})))},
                {"evicted", json(evicted)}, {"l2_created", l2_created},
                {"l3_count", static_cast<int>(db_.scalar_int(
                     "SELECT COUNT(*) AS n FROM mm_l3_items WHERE day=? AND thread_id=? AND status='active'",
                     json::array({day, tid})))}};
    return out;
}

// ---------------------------------------------------------------------------
// L3: group today's L2 by first cue; concept / special_event / knowledge_candidate
// ---------------------------------------------------------------------------

void ContextTiers::refresh_l3(const std::string& day, const std::string& thread_id) {
    auto rows = db_.query("SELECT * FROM mm_l2_summaries WHERE day=? AND thread_id=? AND status='active' ORDER BY rowid ASC",
                          json::array({day, thread_id}));
    struct Group {
        std::string key;
        std::vector<json> rows;
        double max_imp = 0.0;
        bool knowledge = false;
        bool event = false;
        json cues = json::array();
        std::set<std::string> cue_seen;
    };
    std::map<std::string, Group> groups;
    for (const auto& r : rows) {
        json cues = arr_of(r, "cues_json", "cues");
        std::string key = "当日对话";
        if (cues.is_array() && !cues.empty() && cues[0].is_string()) key = trim(cues[0].get<std::string>());
        if (key.empty()) key = "当日对话";
        auto& g = groups[key];
        g.key = key;
        g.rows.push_back(r);
        g.max_imp = std::max(g.max_imp, jnum(r, "importance", 0.5));
        std::string kind = jstr(r, "kind", "concept");
        if (kind == "knowledge_candidate") g.knowledge = true;
        if (kind == "event") g.event = true;
        if (cues.is_array()) {
            for (const auto& c : cues) {
                if (!c.is_string()) continue;
                std::string t = trim(c.get<std::string>());
                if (t.empty() || !g.cue_seen.insert(to_lower_ascii(t)).second) continue;
                if (g.cues.size() < 8) g.cues.push_back(t);
            }
        }
    }
    std::vector<Group> ordered;
    for (auto& [k, g] : groups) ordered.push_back(g);
    std::sort(ordered.begin(), ordered.end(), [](const Group& a, const Group& b) {
        if (std::abs(a.max_imp - b.max_imp) > 1e-9) return a.max_imp > b.max_imp;
        return a.key < b.key;
    });
    if (ordered.size() > 30) ordered.resize(30);
    std::set<std::string> keep_ids;
    std::string now = now_iso();
    for (const auto& g : ordered) {
        std::string key_norm = MemoryKb::compact_text(g.key);
        std::string id = "l3_" + hash_short(day + "|" + thread_id + "|" + key_norm, 16);
        keep_ids.insert(id);
        std::string kind = g.knowledge ? "knowledge_candidate" : (g.event ? "special_event" : "concept");
        std::vector<std::string> parts;
        json evidence = json::array();
        for (const auto& r : g.rows) {
            parts.push_back(utf8_truncate(jstr(r, "text", ""), 60));
            evidence.push_back(jstr(r, "id", ""));
            json refs = arr_of(r, "source_refs_json", "source_refs");
            if (refs.is_array()) {
                for (const auto& x : refs) if (x.is_string()) evidence.push_back(x.get<std::string>());
            }
        }
        std::string summary = utf8_truncate(join(parts, "；"), 240);
        std::string title = utf8_truncate(g.key, 40);
        auto existing = db_.one("SELECT id FROM mm_l3_items WHERE id=?", json::array({id}));
        if (existing) {
            db_.exec("UPDATE mm_l3_items SET kind=?,title=?,summary=?,cues_json=?,importance=?,evidence_refs_json=?,"
                     "status='active',expires_day=?,updated_at=? WHERE id=?",
                     json::array({kind, title, summary, jdump(g.cues), round4(g.max_imp), jdump(evidence), day, now, id}));
        } else {
            db_.exec("INSERT INTO mm_l3_items(id,day,thread_id,kind,title,summary,cues_json,importance,evidence_refs_json,"
                     "knowledge_card_id,status,expires_day,created_at,updated_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                     json::array({id, day, thread_id, kind, title, summary, jdump(g.cues), round4(g.max_imp),
                                  jdump(evidence), json(nullptr), "active", day, now, now}));
        }
        if (kb_.embedding_enabled()) {
            std::string vtext = title + " " + summary + " " + join_cues(g.cues);
            std::string emodel;
            std::string eerr;
            std::vector<float> vec = kb_.embed_text(vtext, &emodel, &eerr);
            if (!vec.empty()) kb_.store_embedding_for("l3", id, vec, vtext);
        }
    }
    // Remove stale L3 rows (and their vectors) for this day/thread.
    auto old = db_.query("SELECT id FROM mm_l3_items WHERE day=? AND thread_id=?", json::array({day, thread_id}));
    for (const auto& r : old) {
        std::string id = jstr(r, "id", "");
        if (keep_ids.count(id)) continue;
        db_.exec("DELETE FROM mm_l3_items WHERE id=?", json::array({id}));
        db_.exec("DELETE FROM mm_embeddings WHERE owner_kind='l3' AND owner_id=?", json::array({id}));
    }
}

// ---------------------------------------------------------------------------
// Daily retrieval: ONLY today's L2 + L3 (cue + lexical + optional vector)
// ---------------------------------------------------------------------------

json ContextTiers::search_daily(const std::string& raw_query, const std::vector<std::string>& cues,
                                const std::string& thread_id, int limit, bool use_vectors) {
    sync_day();
    std::string day = current_day_impl();
    int lim = limit <= 0 ? 6 : (limit > 30 ? 30 : limit);
    std::string query = trim(raw_query);
    std::string qc = MemoryKb::compact_text(query);
    std::vector<std::string> seed;
    {
        std::set<std::string> seen;
        for (const auto& c : extract_cues(query, cues, 12)) {
            std::string t = trim(c);
            if (!t.empty() && seen.insert(MemoryKb::compact_text(t)).second) seed.push_back(t);
        }
        for (const auto& c : cues) {
            std::string t = trim(c);
            if (!t.empty() && seen.insert(MemoryKb::compact_text(t)).second) seed.push_back(t);
        }
    }
    std::string emodel = kb_.active_embedding_model();
    bool vec_on = use_vectors && kb_.embedding_enabled() && !emodel.empty() && !query.empty();
    std::vector<float> qvec;
    std::string embed_error;
    if (vec_on) {
        qvec = kb_.embed_text(query, nullptr, &embed_error);
        if (qvec.empty()) vec_on = false;
    }
    auto qgrams = grams_of(qc);

    struct Cand {
        json item;
        std::string source_kind;
        std::string vec_text;
        std::string id;
        json cues;
        double importance = 0.5;
        double direct = 0;
        double lex = 0;
        double sem = 0;
        bool sem_used = false;
    };
    std::vector<Cand> cands;
    auto add_rows = [&](const std::string& src_kind, const std::string& table) {
        auto rows = db_.query("SELECT * FROM " + table + " WHERE day=? AND thread_id=? AND status='active' ORDER BY rowid ASC",
                              json::array({day, thread_id}));
        for (const auto& r : rows) {
            Cand c;
            c.source_kind = src_kind;
            c.id = jstr(r, "id", "");
            c.cues = arr_of(r, "cues_json", "cues");
            c.importance = jnum(r, "importance", 0.5);
            bool l2 = src_kind == "l2";
            std::string text = l2 ? jstr(r, "text", "") : (jstr(r, "title", "") + "：" + jstr(r, "summary", ""));
            c.vec_text = l2 ? l2_vec_text(r) : l3_vec_text(r);
            c.item = {{"id", c.id}, {"source_kind", src_kind}, {"day", day}, {"text", text},
                      {"cues", c.cues}, {"importance", c.importance}};
            if (!l2) {
                c.item["title"] = jstr(r, "title", "");
                c.item["kind"] = jstr(r, "kind", "");
            }
            std::string tc = MemoryKb::compact_text(text);
            // direct cue match: a query cue/seed appears in the row text or row cues
            for (const auto& c0 : c.cues) {
                if (!c0.is_string()) continue;
                std::string cc = MemoryKb::compact_text(c0.get<std::string>());
                if (cc.empty()) continue;
                bool hit = !qc.empty() && (qc == cc || qc.find(cc) != std::string::npos);
                if (!hit) {
                    for (const auto& s : seed) {
                        std::string sc = MemoryKb::compact_text(s);
                        if (!sc.empty() && (sc == cc || sc.find(cc) != std::string::npos || cc.find(sc) != std::string::npos)) {
                            hit = true;
                            break;
                        }
                    }
                }
                if (hit) {
                    c.direct = 1.0;
                    break;
                }
            }
            auto g = grams_of(tc);
            int overlap = 0;
            for (const auto& x : qgrams) if (g.count(x)) ++overlap;
            if (!qgrams.empty() && overlap > 0) {
                c.lex = clampd(static_cast<double>(overlap) / static_cast<double>(std::max<size_t>(1, std::min<size_t>(qgrams.size(), 6))), 0.0, 1.0);
            }
            if (vec_on) {
                auto ev = kb_.load_embedding_for(src_kind, c.id, c.vec_text);
                if (ev) {
                    c.sem = clampd(cosine(qvec, *ev), 0.0, 1.0);
                    c.sem_used = true;
                }
            }
            cands.push_back(c);
        }
    };
    add_rows("l2", "mm_l2_summaries");
    add_rows("l3", "mm_l3_items");

    json hits = json::array();
    for (auto& c : cands) {
        double prior = clampd(0.5 + 0.5 * c.importance, 0.0, 1.0);
        double score = vec_on ? (0.55 * c.direct + 0.25 * c.sem + 0.10 * c.lex + 0.10 * prior)
                              : (0.70 * c.direct + 0.15 * c.lex + 0.15 * prior);
        bool relevant = c.direct > 0 || (vec_on && c.sem_used && c.sem >= 0.35) || c.lex >= 0.6;
        if (!relevant || score < 0.12) continue;
        json h = c.item;
        h["score"] = r3(score);
        h["score_breakdown"] = {{"cue", r3(c.direct)}, {"semantic", r3(c.sem)}, {"semantic_used", c.sem_used},
                                {"lexical", r3(c.lex)}, {"prior", r3(prior)},
                                {"weights", vec_on ? "0.55cue+0.25sem+0.10lex+0.10prior"
                                                   : "0.70cue+0.15lex+0.15prior"}};
        hits.push_back(h);
    }
    std::sort(hits.begin(), hits.end(), [](const json& a, const json& b) {
        double sa = jnum(a, "score", 0.0), sb = jnum(b, "score", 0.0);
        if (std::abs(sa - sb) > 1e-9) return sa > sb;
        return jstr(a, "id", "") < jstr(b, "id", "");
    });
    json out = json::array();
    for (size_t i = 0; i < hits.size() && static_cast<int>(i) < lim; ++i) out.push_back(hits[i]);
    return json{{"ok", true}, {"day", day}, {"query", query}, {"cues", json(seed)}, {"hits", out},
                {"count", out.size()}, {"total_candidates", hits.size()},
                {"debug", {{"vector_enabled", vec_on}, {"embedding_model", vec_on ? emodel : ""},
                           {"embedding_error", embed_error}, {"l2_rows", static_cast<int>(std::count_if(cands.begin(), cands.end(), [](const Cand& c) { return c.source_kind == "l2"; }))},
                           {"l3_rows", static_cast<int>(std::count_if(cands.begin(), cands.end(), [](const Cand& c) { return c.source_kind == "l3"; }))}}}};
}

json ContextTiers::prompt_daily(const std::string& thread_id, const std::string& query,
                                const std::vector<std::string>& cues) {
    std::string tid = trim(thread_id);
    sync_day();
    std::string day = current_day_impl();
    json out = {{"day", day}, {"l1_count", 0}, {"l2", json::array()}, {"l3", json::array()},
                {"hits", json::array()}, {"search", json::object()}};
    if (tid.empty()) return out;
    auto l2rows = db_.query("SELECT * FROM mm_l2_summaries WHERE day=? AND thread_id=? AND status='active' ORDER BY rowid DESC LIMIT 8",
                            json::array({day, tid}));
    std::reverse(l2rows.begin(), l2rows.end());
    for (const auto& r : l2rows) {
        out["l2"].push_back({{"id", jstr(r, "id", "")}, {"text", jstr(r, "text", "")},
                             {"cues", arr_of(r, "cues_json", "cues")}, {"importance", jnum(r, "importance", 0.5)},
                             {"kind", jstr(r, "kind", "concept")}});
    }
    auto l3rows = db_.query("SELECT * FROM mm_l3_items WHERE day=? AND thread_id=? AND status='active' ORDER BY importance DESC, rowid ASC LIMIT 10",
                            json::array({day, tid}));
    for (const auto& r : l3rows) {
        out["l3"].push_back({{"id", jstr(r, "id", "")}, {"title", jstr(r, "title", "")},
                             {"summary", jstr(r, "summary", "")}, {"kind", jstr(r, "kind", "concept")},
                             {"cues", arr_of(r, "cues_json", "cues")}, {"importance", jnum(r, "importance", 0.5)}});
    }
    json hits = search_daily(query, cues, tid, 5, true);
    out["hits"] = hits.value("hits", json::array());
    out["search"] = {{"day", hits.value("day", day)}, {"count", hits.value("count", 0)},
                     {"debug", hits.value("debug", json::object())}};
    out["l1_count"] = static_cast<int>(db_.scalar_int(
        "SELECT COUNT(*) AS n FROM mm_l1_turns WHERE thread_id=? AND evicted_at IS NULL", json::array({tid})));
    return out;
}

json ContextTiers::daily_view(const std::string& thread_id, const std::string& day, const std::string& query,
                              const std::vector<std::string>& cues, int limit) {
    sync_day();
    std::string tid = trim(thread_id);
    std::string d = trim(day).empty() ? current_day_impl() : trim(day);
    json l1 = json::array();
    {
        auto rows = db_.query("SELECT * FROM mm_l1_turns WHERE thread_id=? AND evicted_at IS NULL ORDER BY rowid ASC",
                              json::array({tid}));
        for (const auto& r : rows) {
            l1.push_back({{"turn_id", jstr(r, "turn_id", "")}, {"day", jstr(r, "day", "")},
                          {"user_text", jstr(r, "user_text", "")}, {"assistant_text", jstr(r, "assistant_text", "")},
                          {"maintenance_line", jstr(r, "maintenance_line", "")},
                          {"event_ids", arr_of(r, "event_ids_json", "event_ids")},
                          {"roleplay", jbool(r, "roleplay", false)}});
        }
    }
    json l2 = json::array(), l3 = json::array();
    {
        auto rows = db_.query("SELECT * FROM mm_l2_summaries WHERE day=? AND thread_id=? ORDER BY rowid ASC",
                              json::array({d, tid}));
        for (const auto& r : rows) {
            l2.push_back({{"id", jstr(r, "id", "")}, {"day", jstr(r, "day", "")},
                          {"thread_id", jstr(r, "thread_id", "")}, {"text", jstr(r, "text", "")},
                          {"cues", arr_of(r, "cues_json", "cues")}, {"importance", jnum(r, "importance", 0.5)},
                          {"kind", jstr(r, "kind", "concept")},
                          {"source_refs", arr_of(r, "source_refs_json", "source_refs")},
                          {"status", jstr(r, "status", "")}, {"expires_day", jstr(r, "expires_day", "")}});
        }
        rows = db_.query("SELECT * FROM mm_l3_items WHERE day=? AND thread_id=? ORDER BY rowid ASC",
                         json::array({d, tid}));
        for (const auto& r : rows) {
            l3.push_back({{"id", jstr(r, "id", "")}, {"day", jstr(r, "day", "")},
                          {"thread_id", jstr(r, "thread_id", "")}, {"kind", jstr(r, "kind", "concept")},
                          {"title", jstr(r, "title", "")}, {"summary", jstr(r, "summary", "")},
                          {"cues", arr_of(r, "cues_json", "cues")}, {"importance", jnum(r, "importance", 0.5)},
                          {"evidence_refs", arr_of(r, "evidence_refs_json", "evidence_refs")},
                          {"knowledge_card_id", jstr(r, "knowledge_card_id", "")},
                          {"status", jstr(r, "status", "")}, {"expires_day", jstr(r, "expires_day", "")}});
        }
    }
    json out = {{"ok", true}, {"day", d}, {"current_day", current_day_impl()}, {"thread_id", tid},
                {"l1", l1}, {"l1_count", l1.size()}, {"l2", l2}, {"l2_count", l2.size()},
                {"l3", l3}, {"l3_count", l3.size()}, {"hits", json::array()}};
    auto st = settlement_row(d);
    out["settlement"] = st.is_object() ? st : json(nullptr);
    if (!trim(query).empty() || !cues.empty()) {
        json s = search_daily(query, cues, tid, limit > 0 ? limit : 6, true);
        out["hits"] = s.value("hits", json::array());
        out["search_day"] = s.value("day", d);
        out["debug"] = s.value("debug", json::object());
    }
    return out;
}

// ---------------------------------------------------------------------------
// status (settlement functions live in day_settlement.cpp)
// ---------------------------------------------------------------------------

json ContextTiers::tiers_status() {
    sync_day();
    auto cnt = [&](const std::string& sql) { return db_.scalar_int(sql); };
    json out = {{"ok", true}, {"day", current_day_impl()},
                {"flags", {{"context_tiers", cfg_.context_tiers}, {"l1_turns", cfg_.l1_turns},
                           {"l1_chars", cfg_.l1_chars}, {"maint_agents", cfg_.maint_agents},
                           {"staging_ttl_hours", cfg_.staging_ttl_hours},
                           {"day_rule_promote", cfg_.day_rule_promote}}},
                {"counts", {{"l1_total", cnt("SELECT COUNT(*) AS n FROM mm_l1_turns")},
                            {"l1_active", cnt("SELECT COUNT(*) AS n FROM mm_l1_turns WHERE evicted_at IS NULL")},
                            {"l1_evicted", cnt("SELECT COUNT(*) AS n FROM mm_l1_turns WHERE evicted_at IS NOT NULL")},
                            {"l2_active", cnt("SELECT COUNT(*) AS n FROM mm_l2_summaries WHERE status='active'")},
                            {"l2_staging", cnt("SELECT COUNT(*) AS n FROM mm_l2_summaries WHERE status='staging'")},
                            {"l3_active", cnt("SELECT COUNT(*) AS n FROM mm_l3_items WHERE status='active'")},
                            {"l3_staging", cnt("SELECT COUNT(*) AS n FROM mm_l3_items WHERE status='staging'")},
                            {"kb_jobs_pending", cnt("SELECT COUNT(*) AS n FROM mm_kb_ingest_jobs WHERE status IN ('pending','running')")},
                            {"settlements", cnt("SELECT COUNT(*) AS n FROM mm_day_settlements")}}}};
    out["days"] = days(5);
    return out;
}

}  // namespace galaxy
