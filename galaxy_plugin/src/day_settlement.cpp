#include "context_tiers.hpp"

#include "envtime.hpp"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <ctime>
#include <set>

namespace galaxy {

namespace {

double r3(double v) { return std::round(v * 1000.0) / 1000.0; }

json json_arr(const json& row, const char* key, const json& def = json::array()) {
    json v = jload(jstr(row, key, "[]"), def);
    return v.is_array() ? v : def;
}

std::vector<std::string> str_vec(const json& arr) {
    std::vector<std::string> out;
    if (arr.is_array()) for (const auto& x : arr) if (x.is_string()) out.push_back(x.get<std::string>());
    return out;
}

double iso_age_hours(const std::string& iso) {
    int Y = 0, M = 0, D = 0, h = 0, m = 0, s = 0;
    if (std::sscanf(iso.c_str(), "%d-%d-%dT%d:%d:%d", &Y, &M, &D, &h, &m, &s) < 5) return 0.0;
    std::tm tm{};
    tm.tm_year = Y - 1900;
    tm.tm_mon = M - 1;
    tm.tm_mday = D;
    tm.tm_hour = h;
    tm.tm_min = m;
    tm.tm_sec = s;
#ifdef _WIN32
    long long t = static_cast<long long>(_mkgmtime(&tm));
#else
    long long t = static_cast<long long>(timegm(&tm));
#endif
    long long now = static_cast<long long>(std::time(nullptr));
    if (t <= 0) return 0.0;
    return static_cast<double>(now - t) / 3600.0;
}

bool politics_like(const std::string& text) {
    for (const char* w : {"政治", "历史人物", "反动派", "蒋介石", "汪精卫", "历史梗", "人物梗", "政党"}) {
        if (text.find(w) != std::string::npos) return true;
    }
    return false;
}

}  // namespace

json ContextTiers::settlement_row(const std::string& day) {
    auto row = db_.one("SELECT * FROM mm_day_settlements WHERE day=?", json::array({day}));
    if (!row) return json(nullptr);
    json d = *row;
    d["audit"] = jload(jstr(d, "audit_json", "{}"), json::object());
    d.erase("audit_json");
    return d;
}

void ContextTiers::discard_day_rows(const std::string& day) {
    auto l2 = db_.query("SELECT id FROM mm_l2_summaries WHERE day=?", json::array({day}));
    for (const auto& r : l2) {
        std::string id = jstr(r, "id", "");
        db_.exec("DELETE FROM mm_embeddings WHERE owner_kind='l2' AND owner_id=?", json::array({id}));
    }
    auto l3 = db_.query("SELECT id FROM mm_l3_items WHERE day=?", json::array({day}));
    for (const auto& r : l3) {
        std::string id = jstr(r, "id", "");
        db_.exec("DELETE FROM mm_embeddings WHERE owner_kind='l3' AND owner_id=?", json::array({id}));
    }
    db_.exec("DELETE FROM mm_l2_summaries WHERE day=?", json::array({day}));
    db_.exec("DELETE FROM mm_l3_items WHERE day=?", json::array({day}));
}

// Deterministic fallback KB promotion used in P1 when maintenance agents are not
// enabled. P2 replaces this with the KB Ingestion Agent (which calls kb.* tools
// against the frozen snapshot); both keep the same "day snapshot -> KB card" flow.
json ContextTiers::promote_rule_day(const std::string& day, const json& snapshot) {
    json cards = json::array();
    json errors = json::array();
    json l2 = snapshot.value("l2", json::array());
    json l3 = snapshot.value("l3", json::array());
    // Event evidence ids from L2 source refs (turn id + evt_* ids).
    std::vector<std::string> ev;
    std::set<std::string> ev_seen;
    if (l2.is_array()) {
        for (const auto& r : l2) {
            for (const auto& x : str_vec(json_arr(r, "source_refs_json", json::array()))) {
                if (x.rfind("evt_", 0) == 0 && ev_seen.insert(x).second && ev.size() < 12) ev.push_back(x);
            }
        }
    }
    if (l3.is_array()) {
        for (const auto& it : l3) {
            std::string kind = jstr(it, "kind", "");
            auto cues = str_vec(json_arr(it, "cues_json", json::array()));
            double imp = jnum(it, "importance", 0.5);
            bool promote = kind == "knowledge_candidate" || (imp >= 0.7 && !cues.empty());
            if (!promote) continue;
            std::string title = trim(jstr(it, "title", ""));
            std::string summary = trim(jstr(it, "summary", ""));
            if (summary.empty() || cues.empty()) continue;
            std::string canonical = (title.empty() || title == "当日对话") ? utf8_truncate(summary, 60) : utf8_truncate(title, 40);
            std::string all = canonical + " " + summary + " " + join(cues, " ");
            json card = {{"kind", "knowledge"},
                         {"canonical", canonical},
                         {"aliases", json(cues)},
                         {"cues", json(cues)},
                         {"related_cues", json::array()},
                         {"relations", json::array()},
                         {"context", "当日对话中归纳的知识/梗候选（24 小时规则归纳；后续可由知识卡 agent 细化）"},
                         {"explanation", utf8_truncate(summary, 600)},
                         {"examples", json::array()},
                         {"gist", utf8_truncate(summary, 400)},
                         {"detail", ""},
                         {"source", "day_settlement_rule"},
                         {"epistemic", "inferred"},
                         {"confidence", 0.55},
                         {"sensitivity", politics_like(all) ? "politics" : "normal"},
                         {"status", "active"},
                         {"scope", "global"},
                         {"thread_id", ""},
                         {"roleplay", false},
                         {"evidence_event_ids", json(ev)},
                         {"importance", round4(clampd(imp, 0.0, 1.0))}};
            std::string err;
            json up = kb_.upsert_card(card, "day_settlement", &err);
            if (jbool(up, "ok", false)) {
                json c = up.value("card", json::object());
                cards.push_back({{"id", jstr(c, "id", "")}, {"canonical", jstr(c, "canonical", "")},
                                 {"action", up.value("action", "create")}, {"cues", json(cues)},
                                 {"sensitivity", jstr(c, "sensitivity", "normal")}});
            } else {
                std::string e = jstr(up, "error", err);
                errors.push_back({{"l3_id", jstr(it, "id", "")}, {"error", e}});
            }
        }
    }
    return json{{"cards", cards}, {"errors", errors}, {"mode", "rule"}};
}

json ContextTiers::settle_day(const std::string& raw_day) {
    std::string day = trim(raw_day);
    if (day.empty()) return json{{"ok", false}, {"error", "day is required"}};
    auto existing = settlement_row(day);
    int64_t l2n = db_.scalar_int("SELECT COUNT(*) AS n FROM mm_l2_summaries WHERE day=? AND status IN ('active','staging')", json::array({day}));
    int64_t l3n = db_.scalar_int("SELECT COUNT(*) AS n FROM mm_l3_items WHERE day=? AND status IN ('active','staging')", json::array({day}));
    if (existing.is_object() && jstr(existing, "status", "") == "done" && l2n == 0 && l3n == 0) {
        json r = existing;
        r["ok"] = true;
        r["idempotent"] = true;
        return r;
    }
    if (l2n == 0 && l3n == 0) {
        if (existing.is_object()) {
            json r = existing;
            r["ok"] = true;
            return r;
        }
        return json{{"ok", true}, {"day", day}, {"status", "empty"}, {"l2_count", 0}, {"l3_count", 0}};
    }

    // Freeze snapshot (L2/L3 rows are kept only until discard or agent processing).
    json snap_l2 = json::array(), snap_l3 = json::array();
    auto l2rows = db_.query("SELECT * FROM mm_l2_summaries WHERE day=? AND status IN ('active','staging') ORDER BY rowid ASC", json::array({day}));
    for (const auto& r : l2rows) {
        snap_l2.push_back({{"id", jstr(r, "id", "")}, {"thread_id", jstr(r, "thread_id", "")},
                           {"from_turn_id", jstr(r, "from_turn_id", "")},
                           {"text", jstr(r, "text", "")}, {"cues_json", jstr(r, "cues_json", "[]")},
                           {"importance", jnum(r, "importance", 0.5)}, {"kind", jstr(r, "kind", "concept")},
                           {"source_refs_json", jstr(r, "source_refs_json", "[]")},
                           {"status", jstr(r, "status", "active")}});
    }
    auto l3rows = db_.query("SELECT * FROM mm_l3_items WHERE day=? AND status IN ('active','staging') ORDER BY rowid ASC", json::array({day}));
    for (const auto& r : l3rows) {
        snap_l3.push_back({{"id", jstr(r, "id", "")}, {"thread_id", jstr(r, "thread_id", "")},
                           {"kind", jstr(r, "kind", "concept")}, {"title", jstr(r, "title", "")},
                           {"summary", jstr(r, "summary", "")}, {"cues_json", jstr(r, "cues_json", "[]")},
                           {"importance", jnum(r, "importance", 0.5)},
                           {"evidence_refs_json", jstr(r, "evidence_refs_json", "[]")},
                           {"knowledge_card_id", jstr(r, "knowledge_card_id", "")},
                           {"status", jstr(r, "status", "active")}});
    }
    json snapshot = {{"day", day}, {"l2", snap_l2}, {"l3", snap_l3}};
    std::string now = now_iso();
    db_.exec("UPDATE mm_l2_summaries SET status='staging', updated_at=? WHERE day=?", json::array({now, day}));
    db_.exec("UPDATE mm_l3_items SET status='staging', updated_at=? WHERE day=?", json::array({now, day}));

    auto get_job = [&]() -> std::optional<json> {
        return db_.one("SELECT * FROM mm_kb_ingest_jobs WHERE day=? ORDER BY rowid DESC LIMIT 1", json::array({day}));
    };
    auto upsert_job = [&](const std::string& status, const json& result, const std::string& err, int attempts) -> std::string {
        auto j = get_job();
        std::string jid = j ? jstr(*j, "id", "") : new_id("kbjob");
        if (j) {
            db_.exec("UPDATE mm_kb_ingest_jobs SET status=?,input_refs_json=?,result_json=?,attempts=?,last_error=?,updated_at=? WHERE id=?",
                     json::array({status, jdump(snapshot), jdump(result), attempts, err.empty() ? json(nullptr) : json(err), now, jid}));
        } else {
            db_.exec("INSERT INTO mm_kb_ingest_jobs(id,day,status,input_refs_json,result_json,attempts,last_error,created_at,updated_at) "
                     "VALUES(?,?,?,?,?,?,?,?,?)",
                     json::array({jid, day, status, jdump(snapshot), jdump(result), attempts,
                                  err.empty() ? json(nullptr) : json(err), now, now}));
        }
        return jid;
    };

    const bool agent_mode = cfg_.maint_agents;
    if (agent_mode) {
        // P2: leave the frozen snapshot staging for the KB/L4 maintenance agents.
        // Not injected, not retrievable; TTL cleanup expires unprocessed snapshots.
        json pending = {{"mode", "agent_pending"}, {"l2_count", l2n}, {"l3_count", l3n}};
        std::string jid = upsert_job("pending", pending, "", 0);
        json audit = {{"mode", "agent_pending"}, {"frozen_counts", {{"l2", l2n}, {"l3", l3n}}},
                      {"kb_job_id", jid}, {"l4_job_id", json(nullptr)}, {"l4_skipped", true},
                      {"staging", true}};
        db_.exec("INSERT INTO mm_day_settlements(day,status,kb_job_id,l4_job_id,frozen_at,attempts,audit_json) "
                 "VALUES(?,?,?,?,?,?,?) ON CONFLICT(day) DO UPDATE SET status=excluded.status,kb_job_id=excluded.kb_job_id,"
                 "l4_job_id=excluded.l4_job_id,frozen_at=excluded.frozen_at,attempts=excluded.attempts,audit_json=excluded.audit_json",
                 json::array({day, "ingesting", jid, json(nullptr), now, 1, jdump(audit)}));
        return json{{"ok", true}, {"day", day}, {"status", "staging"}, {"idempotent", false},
                    {"kb_job_id", jid}, {"l2_count", l2n}, {"l3_count", l3n}, {"mode", "agent_pending"}};
    }

    // P1 rule fallback: promote knowledge candidates to KB, then discard daily rows.
    json promoted = {{"cards", json::array()}, {"errors", json::array()}, {"mode", "disabled"}};
    if (cfg_.day_rule_promote) promoted = promote_rule_day(day, snapshot);
    json job_result = {{"mode", "rule"}, {"cards", promoted.value("cards", json::array())},
                       {"errors", promoted.value("errors", json::array())},
                       {"l2_count", l2n}, {"l3_count", l3n}};
    std::string jid = upsert_job("done", job_result, "", 1);
    discard_day_rows(day);
    json audit = {{"mode", "rule"}, {"rule_promote", cfg_.day_rule_promote},
                  {"frozen_counts", {{"l2", l2n}, {"l3", l3n}}},
                  {"kb", {{"job_id", jid}, {"cards", promoted.value("cards", json::array())},
                          {"errors", promoted.value("errors", json::array())}}},
                  {"l4_job_id", json(nullptr)}, {"l4_skipped", true},
                  {"discarded", {{"l2", l2n}, {"l3", l3n}, {"embeddings", true}}}};
    db_.exec("INSERT INTO mm_day_settlements(day,status,kb_job_id,l4_job_id,frozen_at,finished_at,attempts,audit_json) "
             "VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(day) DO UPDATE SET status=excluded.status,kb_job_id=excluded.kb_job_id,"
             "l4_job_id=excluded.l4_job_id,frozen_at=excluded.frozen_at,finished_at=excluded.finished_at,"
             "attempts=excluded.attempts,audit_json=excluded.audit_json",
             json::array({day, "done", jid, json(nullptr), now, now, 1, jdump(audit)}));
    return json{{"ok", true}, {"day", day}, {"status", "done"}, {"idempotent", false},
                {"l2_count", l2n}, {"l3_count", l3n}, {"kb_job_id", jid},
                {"cards", promoted.value("cards", json::array())},
                {"errors", promoted.value("errors", json::array())}};
}

json ContextTiers::finish_agent_day(const std::string& raw_day, const json& result) {
    std::string day = trim(raw_day);
    auto jrow = db_.one("SELECT * FROM mm_kb_ingest_jobs WHERE day=? ORDER BY rowid DESC LIMIT 1", json::array({day}));
    if (!jrow) return json{{"ok", false}, {"error", "no KB ingest job for day"}};
    std::string jid = jstr(*jrow, "id", "");
    std::string now = now_iso();
    int attempts = jint(*jrow, "attempts", 0) + 1;
    int64_t l2n = db_.scalar_int("SELECT COUNT(*) AS n FROM mm_l2_summaries WHERE day=? AND status='staging'", json::array({day}));
    int64_t l3n = db_.scalar_int("SELECT COUNT(*) AS n FROM mm_l3_items WHERE day=? AND status='staging'", json::array({day}));
    db_.exec("UPDATE mm_kb_ingest_jobs SET status='done', result_json=?, attempts=?, last_error=NULL, updated_at=? WHERE id=?",
             json::array({jdump(result), attempts, now, jid}));
    discard_day_rows(day);
    auto st = settlement_row(day);
    json audit = st.is_object() ? st.value("audit", json::object()) : json::object();
    audit["mode"] = "agent";
    audit["kb"] = {{"job_id", jid}, {"cards", result.value("cards", json::array())},
                   {"relations", result.value("relations", json::array())},
                   {"merges", result.value("merges", json::array())},
                   {"errors", result.value("errors", json::array())},
                   {"tools", result.value("tools", json::array())}};
    json l4c = result.value("l4_curation", json::object());
    bool l4_submitted = l4c.is_object() && jint(l4c, "submitted", 0) > 0;
    audit["l4_job_id"] = json(nullptr);
    audit["l4_skipped"] = !l4_submitted;
    audit["l4_curation"] = l4c;
    audit["discarded"] = {{"l2", l2n}, {"l3", l3n}, {"embeddings", true}};
    audit["staging"] = false;
    db_.exec("INSERT INTO mm_day_settlements(day,status,kb_job_id,l4_job_id,frozen_at,finished_at,attempts,audit_json) "
             "VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(day) DO UPDATE SET status=excluded.status,kb_job_id=excluded.kb_job_id,"
             "l4_job_id=excluded.l4_job_id,finished_at=excluded.finished_at,attempts=excluded.attempts,audit_json=excluded.audit_json",
             json::array({day, "done", jid, json(nullptr), st.is_object() ? jstr(st, "frozen_at", now) : now, now,
                          attempts, jdump(audit)}));
    return json{{"ok", true}, {"day", day}, {"status", "done"}, {"kb_job_id", jid},
                {"cards", result.value("cards", json::array())},
                {"relations", result.value("relations", json::array())},
                {"discarded_l2", l2n}, {"discarded_l3", l3n}};
}

json ContextTiers::expire_staging() {
    json expired = json::array();
    auto jobs = db_.query("SELECT * FROM mm_kb_ingest_jobs WHERE status IN ('pending','running') ORDER BY rowid ASC");
    for (const auto& j : jobs) {
        std::string day = jstr(j, "day", "");
        double age = iso_age_hours(jstr(j, "created_at", ""));
        if (age <= cfg_.staging_ttl_hours) continue;
        std::string jid = jstr(j, "id", "");
        int64_t l2n = db_.scalar_int("SELECT COUNT(*) AS n FROM mm_l2_summaries WHERE day=? AND status='staging'", json::array({day}));
        int64_t l3n = db_.scalar_int("SELECT COUNT(*) AS n FROM mm_l3_items WHERE day=? AND status='staging'", json::array({day}));
        discard_day_rows(day);
        std::string now = now_iso();
        db_.exec("UPDATE mm_kb_ingest_jobs SET status='expired',last_error=?,updated_at=? WHERE id=?",
                 json::array({"staging_ttl_expired", now, jid}));
        auto st = settlement_row(day);
        json audit = st.is_object() ? st.value("audit", json::object()) : json::object();
        audit["staging_expired"] = true;
        audit["staging_expired_counts"] = {{"l2", l2n}, {"l3", l3n}, {"hours", round4(age)}};
        db_.exec("UPDATE mm_day_settlements SET status='expired', finished_at=?, audit_json=? WHERE day=?",
                 json::array({now, jdump(audit), day}));
        expired.push_back({{"day", day}, {"job_id", jid}, {"l2", l2n}, {"l3", l3n}, {"age_hours", round4(age)}});
    }
    return json{{"expired", expired}, {"count", expired.size()}};
}

void ContextTiers::sync_day() {
    std::string today = current_day_impl();
    // Any daily layer (active or staging) belonging to another day is settled or
    // left staging (agent mode); a clock rollback also settles old layers and
    // never revives already discarded ones.
    std::set<std::string> days;
    {
        auto rows = db_.query("SELECT DISTINCT day FROM mm_l2_summaries WHERE status IN ('active','staging') "
                              "UNION SELECT DISTINCT day FROM mm_l3_items WHERE status IN ('active','staging')");
        for (const auto& r : rows) {
            std::string d = jstr(r, "day", "");
            if (!d.empty() && d != today) days.insert(d);
        }
    }
    {
        auto rows = db_.query("SELECT day FROM mm_day_settlements WHERE status IN ('frozen','ingesting')");
        for (const auto& r : rows) {
            std::string d = jstr(r, "day", "");
            if (!d.empty() && d != today) days.insert(d);
        }
    }
    for (const auto& d : days) settle_day(d);
    expire_staging();
}

json ContextTiers::tick() {
    std::string before = current_day_impl();
    // Expire first so TTL cleanup is visible in this tick even if sync_day's
    // internal settlement pass would also run it.
    json ex1 = expire_staging();
    sync_day();
    json ex2 = expire_staging();
    json expired = ex1.value("expired", json::array());
    if (ex2.value("expired", json::array()).is_array()) {
        for (const auto& x : ex2["expired"]) expired.push_back(x);
    }
    return json{{"ok", true}, {"day", before}, {"expired", expired}, {"expired_count", expired.size()}};
}

json ContextTiers::days(int limit) {
    sync_day();
    int lim = limit <= 0 ? 20 : (limit > 100 ? 100 : limit);
    auto rows = db_.query("SELECT * FROM mm_day_settlements ORDER BY day DESC LIMIT ?", json::array({lim}));
    json items = json::array();
    for (const auto& r : rows) {
        json d = r;
        d["audit"] = jload(jstr(d, "audit_json", "{}"), json::object());
        d.erase("audit_json");
        items.push_back(d);
    }
    return json{{"ok", true}, {"items", items}, {"count", items.size()}, {"limit", lim}};
}

}  // namespace galaxy
