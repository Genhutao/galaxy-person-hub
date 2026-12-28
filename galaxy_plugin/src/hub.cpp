#include "hub.hpp"

#include "envtime.hpp"

#include <algorithm>
#include <chrono>
#include <fstream>
#include <set>
#include <sstream>

namespace galaxy {

namespace {

std::string body_str(const json& b, const char* key, const std::string& def = "") {
    return jstr(b, key, def);
}

bool has(const json& b, const char* key) { return b.is_object() && b.contains(key); }

std::string require_str(const json& b, const char* key, const std::string& what) {
    std::string v = trim(jstr(b, key, ""));
    if (v.empty()) throw ApiError(400, "bad_request", what + " is required");
    return v;
}

std::vector<std::string> evidence_from(const json& b) {
    return jstrs(b, "evidence");
}

json job_from_row(const json& row) {
    json d = row;
    d["output"] = jload(jstr(d, "output_json", "{}"), json::object());
    d.erase("output_json");
    return d;
}

}  // namespace

PersonHub::PersonHub(Config cfg)
    : cfg_(std::move(cfg)),
      db_(cfg_.db_path()),
      threads_(db_),
      events_(db_),
      persona_(db_),
      memory_(db_),
      models_(db_),
      kb_(db_, cfg_),
      tiers_(db_, cfg_, kb_),
      l4_gate_(db_),
      world_(db_),
      outbox_(db_),
      ledger_(db_),
      l4_core_(db_, cfg_, persona_, events_, ledger_, kb_),
      mind_(db_, cfg_, events_, ledger_),
      mock_([&]() {
          std::vector<json> script;
          if (!cfg_.mock_script_path.empty()) {
              std::ifstream in(cfg_.mock_script_path, std::ios::binary);
              if (in) {
                  std::ostringstream ss;
                  ss << in.rdbuf();
                  json arr = jload(ss.str(), json::array());
                  if (arr.is_array()) {
                      for (const auto& x : arr) {
                          if (x.is_string() || x.is_object()) script.push_back(x);
                      }
                  }
              }
          }
          return script;
      }()),
      upstream_(cfg_.upstream_configured()
                    ? std::make_unique<OpenAICompatProvider>(cfg_.upstream_base_url, cfg_.upstream_api_key,
                                                             cfg_.upstream_model, cfg_.upstream_timeout,
                                                             cfg_.upstream_temperature, cfg_.upstream_max_tokens, true)
                    : nullptr),
      local_provider_(cfg_.local_enabled && !cfg_.local_base_url.empty()
                          ? std::make_unique<OpenAICompatProvider>(cfg_.local_base_url, cfg_.local_api_key,
                                                                   cfg_.local_model, cfg_.local_timeout, 0.0, 320, true)
                          : nullptr),
      router_(cfg_, mock_, upstream_.get(), local_provider_.get()),
      worker_(cfg_, db_, local_provider_.get()),
      runtime_(db_, cfg_, kb_, tiers_, events_, ledger_, &l4_core_) {
    cfg_.ensure_dirs();
    runtime_.set_model_bridge(&models_);
    l4_core_.set_model_bridge(&models_);
    mind_.set_model_bridge(&models_);
    tiers_.set_l2_llm([this](const std::string& sys, const std::string& user) {
        std::string err;
        std::string s = sys;
        std::string es = agent_experience_prompt(db_, "context_curator", {"上下文", "摘要", "L2"}, user, 3);
        if (!es.empty()) s += "\n\n" + es;
        return models_.call_agent("context_curator", s, user, 120, &err, 18.0);
    });
}

json PersonHub::ensure_thread_locked(const std::string& thread_id, const std::string& kind,
                                     const std::string& title, const std::string& summary, const json& tags) {
    if (!thread_id.empty()) {
        auto existing = threads_.get(thread_id);
        if (existing) return *existing;
    }
    std::string tid = thread_id.empty() ? new_id("thr") : thread_id;
    std::string k = kind.empty() ? cfg_.default_thread_kind : kind;
    std::string t = title.empty() ? (k == "conversation" ? "新对话" : k) : title;
    auto created = threads_.ensure(tid, k, t, tags, "personal", true);
    if (!created) throw ApiError(500, "internal", "failed to create thread");
    if (!summary.empty()) threads_.touch(tid, summary);
    return *created;
}

// ---------------------------------------------------------------------------
// health / config / state
// ---------------------------------------------------------------------------

json PersonHub::health() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return json{
        {"ok", true},
        {"name", "galaxy-person"},
        {"version", "1.0.0"},
        {"time", now_iso()},
        {"upstream", {{"configured", cfg_.upstream_configured()},
                      {"mode", cfg_.upstream_configured() ? "upstream" : "mock"},
                      {"model", cfg_.upstream_model},
                      {"base_url", cfg_.upstream_base_url}}},
        {"local_worker", {{"enabled", cfg_.local_enabled},
                          {"provider_configured", worker_.available()},
                          {"mode", worker_.available() ? "local+fallback" : "heuristic"},
                          {"model", cfg_.local_model}}},
        {"threads", db_.scalar_int("SELECT COUNT(*) AS n FROM threads")},
        {"events", db_.scalar_int("SELECT COUNT(*) AS n FROM events")},
    };
}

json PersonHub::public_config() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json out = cfg_.to_public();
    out["ok"] = true;
    return out;
}

json PersonHub::state() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json profile = persona_.get();
    json groups = profile["groups"];
    json roles_all = persona_.persistent_roles(false);
    int active_roles = 0;
    for (const auto& r : roles_all) if (jstr(r, "status", "") == "active") ++active_roles;

    json counts = {
        {"threads", db_.scalar_int("SELECT COUNT(*) AS n FROM threads")},
        {"events", db_.scalar_int("SELECT COUNT(*) AS n FROM events")},
        {"memories", db_.scalar_int("SELECT COUNT(*) AS n FROM memory")},
        {"active_memories", db_.scalar_int("SELECT COUNT(*) AS n FROM memory WHERE status='active' AND tombstone=0")},
        {"actions", db_.scalar_int("SELECT COUNT(*) AS n FROM actions")},
        {"outbox_pending", db_.scalar_int("SELECT COUNT(*) AS n FROM outbox WHERE status='pending'")},
        {"outbox_sent", db_.scalar_int("SELECT COUNT(*) AS n FROM outbox WHERE status='sent'")},
        {"outbox_failed", db_.scalar_int("SELECT COUNT(*) AS n FROM outbox WHERE status='failed'")},
        {"proposals_pending", db_.scalar_int("SELECT COUNT(*) AS n FROM persona_proposals WHERE status='pending'")},
        {"local_jobs", db_.scalar_int("SELECT COUNT(*) AS n FROM local_jobs")},
        {"prompt_versions", db_.scalar_int("SELECT COUNT(*) AS n FROM prompt_versions")},
        {"feedback", db_.scalar_int("SELECT COUNT(*) AS n FROM feedback")},
    };
    json upstream = {{"configured", cfg_.upstream_configured()},
                     {"mode", cfg_.upstream_configured() ? "upstream" : "mock"},
                     {"main_provider", cfg_.main_provider},
                     {"base_url", cfg_.upstream_base_url},
                     {"model", cfg_.upstream_model}};
    json lw = worker_.status();
    lw["jobs"] = counts["local_jobs"];
    json lw_public = {{"enabled", lw.value("enabled", false)},
                      {"provider_configured", lw.value("provider_configured", false)},
                      {"mode", lw.value("mode", "heuristic")},
                      {"model", lw.value("model", cfg_.local_model)},
                      {"base_url", lw.value("base_url", json(nullptr))},
                      {"jobs", counts["local_jobs"]}};
    json world_json = world_.look("room", true);
    json ss = ledger_.self_state("", 8);
    EventFilter ef;
    ef.limit = 12;
    json recent_events = json::array();
    for (const auto& e : events_.list(ef)) recent_events.push_back(e);
    json recent_actions = json::array();
    for (const auto& a : ledger_.list("", 8)) recent_actions.push_back(a);
    json pending_outbox = json::array();
    for (const auto& o : outbox_.list("pending", 8)) pending_outbox.push_back(o);
    json pending_props = json::array();
    for (const auto& p : persona_.proposals("pending", 8)) pending_props.push_back(p);
    json thread_list = json::array();
    for (const auto& t : threads_.list(10)) thread_list.push_back(t);
    json cue_list = events_.cues("", "", 12);

    return json{
        {"ok", true},
        {"version", "1.0.0"},
        {"time", now_iso()},
        {"persona", {{"identity", groups["core"].value("identity", "Galaxy v0.1")},
                     {"version", profile.value("version", 1)},
                     {"updated_at", profile.value("updated_at", "")},
                     {"digest", profile.value("digest", "")},
                     {"groups_count", 9},
                     {"pending_proposals", counts["proposals_pending"]},
                     {"persistent_roles", active_roles}}},
        {"counts", counts},
        {"upstream", upstream},
        {"local_worker", lw_public},
        {"world", world_json},
        {"environment", surroundings_locked()},
        {"self_state", ss},
        {"recent_events", recent_events},
        {"recent_actions", recent_actions},
        {"pending_outbox", pending_outbox},
        {"pending_proposals", pending_props},
        {"threads", thread_list},
        {"cues", cue_list},
        {"self_core", self_core_locked()},
    };
}

// ---------------------------------------------------------------------------
// events / threads / cues
// ---------------------------------------------------------------------------

json PersonHub::events(const EventFilter& f) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    EventFilter q = f;
    if (q.limit <= 0) q.limit = 100;
    if (q.limit > 500) q.limit = 500;
    auto list = events_.list(q);
    int64_t total = events_.count(q);
    json arr = json::array();
    for (const auto& e : list) arr.push_back(e);
    return json{{"ok", true}, {"events", arr}, {"count", arr.size()}, {"total", total},
                {"limit", q.limit}, {"has_more", total > static_cast<int64_t>(arr.size())}};
}

json PersonHub::event_detail(const std::string& id) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    auto e = events_.get(id);
    if (!e) throw ApiError(404, "not_found", "event not found: " + id);
    return json{{"ok", true}, {"event", *e}};
}

json PersonHub::threads(int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json arr = json::array();
    for (const auto& t : threads_.list(limit)) arr.push_back(t);
    return json{{"ok", true}, {"threads", arr}, {"count", arr.size()}};
}

json PersonHub::create_thread(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string tid = trim(body_str(body, "thread_id", ""));
    std::string kind = trim(body_str(body, "kind", cfg_.default_thread_kind));
    if (kind.empty()) kind = "conversation";
    std::string title = trim(body_str(body, "title", ""));
    json tags = body.contains("tags") && body["tags"].is_array() ? body["tags"] : json::array();
    std::string privacy = trim(body_str(body, "privacy", "personal"));
    if (!tid.empty()) {
        auto existing = threads_.get(tid);
        if (existing) return json{{"ok", true}, {"thread", *existing}, {"event_id", nullptr}, {"existing", true}};
    }
    std::string id = tid.empty() ? new_id("thr") : tid;
    auto thread = threads_.ensure(id, kind, title, tags, privacy, true);
    if (!thread) throw ApiError(500, "internal", "failed to create thread");
    EventInput in;
    in.topic = "thread_created";
    in.producer = "hub";
    in.thread_id = id;
    in.payload = {{"thread_id", id}, {"title", thread->value("title", "")}, {"kind", kind},
                  {"tags", tags}, {"privacy", privacy}};
    json ev = events_.append(in);
    auto refreshed = threads_.get(id);
    return json{{"ok", true}, {"thread", refreshed ? *refreshed : *thread}, {"event_id", ev["id"]}};
}

json PersonHub::thread_detail(const std::string& id, int event_limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    auto thread = threads_.get(id);
    if (!thread) throw ApiError(404, "not_found", "thread not found: " + id);
    if (event_limit <= 0) event_limit = 100;
    if (event_limit > 1000) event_limit = 1000;
    json evs = json::array();
    for (const auto& e : events_.thread_events(id, event_limit)) evs.push_back(e);
    json links = json::array();
    for (const auto& l : threads_.links(id)) links.push_back(l);
    json cues = events_.cues(id, "", 100);
    auto role = threads_.active_role(id);
    json mem = json::array();
    for (const auto& m : memory_.list(id, false, 30)) mem.push_back(m);
    return json{{"ok", true}, {"thread", *thread}, {"events", evs}, {"links", links}, {"cues", cues},
                {"active_role", role ? *role : json(nullptr)}, {"memory", mem}};
}

json PersonHub::link_threads(const std::string& id, const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    auto from = threads_.get(id);
    if (!from) throw ApiError(404, "not_found", "thread not found: " + id);
    std::string to = trim(body_str(body, "to_thread", ""));
    if (to.empty() || to == id) throw ApiError(400, "bad_request", "to_thread must be another thread");
    if (!threads_.get(to)) throw ApiError(400, "bad_request", "to_thread does not exist: " + to);
    std::string kind = trim(body_str(body, "kind", "related"));
    double conf = body.contains("confidence") ? jnum(body, "confidence", 0.5) : 0.5;
    conf = clampd(conf, 0.0, 1.0);
    json link = threads_.link(id, to, kind, body.value("evidence", json::array()), conf);
    EventInput in;
    in.topic = "thread_linked";
    in.producer = "hub";
    in.thread_id = id;
    in.payload = {{"from_thread", id}, {"to_thread", to}, {"kind", kind}, {"confidence", conf},
                  {"evidence", body.value("evidence", json::array())}};
    json ev = events_.append(in);
    return json{{"ok", true}, {"link", link}, {"event_id", ev["id"]}};
}

json PersonHub::set_role(const std::string& id, const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    if (!threads_.get(id)) throw ApiError(404, "not_found", "thread not found: " + id);
    std::string name = trim(body_str(body, "name", ""));
    if (name.empty()) throw ApiError(400, "bad_request", "role name is required");
    json role = {{"name", utf8_truncate(name, 80)},
                 {"detail", utf8_truncate(trim(body_str(body, "detail", "")), 300)},
                 {"cue", utf8_truncate(trim(body_str(body, "cue", "")), 100)}};
    threads_.set_role(id, role);
    EventInput in;
    in.topic = "role_set";
    in.producer = "hub";
    in.thread_id = id;
    in.payload = {{"role", role}};
    json ev = events_.append(in);
    return json{{"ok", true}, {"role", role}, {"event_id", ev["id"]}};
}

json PersonHub::clear_role(const std::string& id) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    if (!threads_.get(id)) throw ApiError(404, "not_found", "thread not found: " + id);
    threads_.clear_role(id);
    EventInput in;
    in.topic = "role_cleared";
    in.producer = "hub";
    in.thread_id = id;
    in.payload = {{"thread_id", id}};
    json ev = events_.append(in);
    return json{{"ok", true}, {"cleared", true}, {"event_id", ev["id"]}};
}

json PersonHub::cues(const std::string& thread_id, const std::string& q, int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json arr = events_.cues(thread_id, q, limit);
    return json{{"ok", true}, {"cues", arr}, {"count", arr.size()}};
}

// ---------------------------------------------------------------------------
// persona
// ---------------------------------------------------------------------------

json PersonHub::persona(int history_limit, const std::string& proposal_status, int proposal_limit,
                        const std::string& roles_filter) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json profile = persona_.get();
    json hist = persona_.history(history_limit);
    json props = persona_.proposals(proposal_status, proposal_limit);
    json roles = persona_.persistent_roles(roles_filter == "active");
    return json{{"ok", true}, {"profile", profile}, {"history", hist}, {"proposals", props},
                {"persistent_roles", roles}, {"history_limit", history_limit},
                {"proposal_limit", proposal_limit}};
}

json PersonHub::persona_propose(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string group = require_str(body, "group", "group");
    std::string field = require_str(body, "field", "field");
    if (!has(body, "value")) throw ApiError(400, "bad_request", "value is required");
    std::string mode = body_str(body, "mode", "user_edit");
    std::string reason = body_str(body, "reason", "");
    std::string thread_id = body_str(body, "thread_id", "");
    try {
        json res = persona_.propose(group, field, body["value"], mode, reason, evidence_from(body), thread_id);
        EventInput in;
        in.topic = "persona_proposed";
        in.producer = "hub";
        in.thread_id = thread_id;
        in.payload = {{"proposal_id", res["proposal_id"]}, {"group", group}, {"field", field},
                      {"old", res["old"]}, {"new", res["new"]}, {"reason", reason}, {"mode", mode},
                      {"status", "pending"}};
        json ev = events_.append(in);
        res["event_id"] = ev["id"];
        return res;
    } catch (const std::invalid_argument& e) {
        throw ApiError(400, "bad_request", e.what());
    }
}

json PersonHub::persona_update(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string group = require_str(body, "group", "group");
    std::string field = require_str(body, "field", "field");
    if (!has(body, "value")) throw ApiError(400, "bad_request", "value is required");
    std::string mode = body_str(body, "mode", "user_edit");
    std::string reason = body_str(body, "reason", "");
    std::string thread_id = body_str(body, "thread_id", "");
    bool confirmed = jbool(body, "confirmed", false);
    std::string actor = body_str(body, "actor", "user");
    try {
        json res = persona_.update(group, field, body["value"], mode, reason, evidence_from(body), confirmed, thread_id, actor);
        if (jbool(res, "needs_confirmation", false)) {
            json proposal = res.value("proposal", json::object());
            EventInput in;
            in.topic = "persona_proposed";
            in.producer = "hub";
            in.thread_id = thread_id;
            in.payload = {{"proposal_id", res["proposal_id"]}, {"group", group}, {"field", field},
                          {"old", res["old"]}, {"new", res["new"]}, {"reason", reason}, {"mode", mode},
                          {"status", "pending"}};
            json ev = events_.append(in);
            return json{{"ok", true}, {"needs_confirmation", true}, {"proposal_id", res["proposal_id"]},
                        {"group", group}, {"field", field}, {"old", res["old"]}, {"new", res["new"]},
                        {"proposal", proposal}, {"event_id", ev["id"]}};
        }
        EventInput in;
        in.topic = "persona_updated";
        in.producer = "hub";
        in.thread_id = thread_id;
        in.payload = {{"version", res["version"]}, {"group", group}, {"field", field}, {"old", res["old"]},
                      {"new", res["new"]}, {"mode", mode}, {"reason", reason}, {"actor", actor}};
        json ev = events_.append(in);
        return json{{"ok", true}, {"needs_confirmation", false}, {"applied", true}, {"version", res["version"]},
                    {"digest", res["digest"]}, {"group", group}, {"field", field}, {"old", res["old"]},
                    {"new", res["new"]}, {"mode", mode}, {"event_id", ev["id"]}};
    } catch (const std::invalid_argument& e) {
        throw ApiError(400, "bad_request", e.what());
    }
}

json PersonHub::persona_confirm(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string pid = require_str(body, "proposal_id", "proposal_id");
    bool approved = jbool(body, "approved", true);
    std::string actor = body_str(body, "actor", "user");
    json res;
    try {
        res = persona_.confirm(pid, approved, actor);
    } catch (const std::invalid_argument& e) {
        throw ApiError(404, "not_found", e.what());
    }
    if (!jbool(res, "ok", true)) {
        throw ApiError(409, "conflict", jstr(res, "error", "proposal already resolved"));
    }
    EventInput in;
    in.topic = approved ? "persona_confirmed" : "persona_rejected";
    in.producer = "hub";
    in.thread_id = body_str(body, "thread_id", "");
    in.payload = {{"proposal_id", pid}, {"approved", approved}, {"group", res.value("group", "")},
                  {"field", res.value("field", "")}, {"old", res.value("old", json(nullptr))},
                  {"new", res.value("new", json(nullptr))}, {"actor", actor}};
    if (res.contains("version")) in.payload["version"] = res["version"];
    if (res.contains("persistent_role")) in.payload["persistent_role"] = res["persistent_role"];
    json ev = events_.append(in);
    res["event_id"] = ev["id"];
    if (res.contains("persistent_role") && res["persistent_role"].is_object()) {
        const json& pr = res["persistent_role"];
        EventInput re;
        re.topic = "role_promoted";
        re.producer = "hub";
        re.thread_id = jstr(pr, "thread_id", "");
        re.payload = {{"role_id", pr.value("id", "")}, {"role", pr.value("role", json::object())},
                      {"status", "active"}, {"confirmed", true}, {"proposal_id", pid}};
        json rev = events_.append(re);
        res["role_event_id"] = rev["id"];
    }
    return res;
}

json PersonHub::persona_rollback(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    if (!has(body, "version")) throw ApiError(400, "bad_request", "version is required");
    int version = jint(body, "version", 0);
    std::string reason = body_str(body, "reason", "rollback");
    std::string actor = body_str(body, "actor", "user");
    json res;
    try {
        res = persona_.rollback(version, actor, reason);
    } catch (const std::invalid_argument& e) {
        std::string msg = e.what();
        if (msg.find("not found") != std::string::npos) throw ApiError(404, "not_found", msg);
        throw ApiError(400, "bad_request", msg);
    }
    EventInput in;
    in.topic = "persona_rollback";
    in.producer = "hub";
    in.payload = {{"version", res["version"]}, {"restored_from", version}, {"reason", reason},
                  {"actor", actor}, {"roles_updated", res.value("roles_updated", 0)}};
    json ev = events_.append(in);
    res["event_id"] = ev["id"];
    return res;
}

json PersonHub::persona_promote_role(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string name = require_str(body, "name", "name");
    json role = {{"name", name}, {"detail", body_str(body, "detail", "")}, {"cue", body_str(body, "cue", "")}};
    std::string thread_id = body_str(body, "thread_id", "");
    std::string reason = body_str(body, "reason", "");
    bool confirmed = jbool(body, "confirmed", false);
    json res;
    try {
        res = persona_.promote_role(role, thread_id, reason, confirmed, evidence_from(body));
    } catch (const std::invalid_argument& e) {
        throw ApiError(400, "bad_request", e.what());
    }
    json event_ids = json::array();
    {
        EventInput in;
        in.topic = "role_promoted";
        in.producer = "hub";
        in.thread_id = thread_id;
        in.payload = {{"role_id", res["role_id"]}, {"role", role},
                      {"status", res.value("persistent_role", json::object()).value("status", "pending")},
                      {"reason", reason}, {"confirmed", confirmed}};
        json ev = events_.append(in);
        event_ids.push_back(ev["id"]);
    }
    if (jbool(res, "needs_confirmation", false)) {
        json proposal = res.value("proposal", json::object());
        EventInput in;
        in.topic = "persona_proposed";
        in.producer = "hub";
        in.thread_id = thread_id;
        in.payload = {{"proposal_id", proposal.value("proposal_id", "")}, {"group", "core"}, {"field", "identity"},
                      {"old", proposal.value("old", json(nullptr))}, {"new", proposal.value("new", name)},
                      {"reason", reason}, {"mode", "long_term_role"}, {"status", "pending"}};
        json ev = events_.append(in);
        event_ids.push_back(ev["id"]);
    } else {
        json p = res.value("persona", json::object());
        EventInput in;
        in.topic = "persona_updated";
        in.producer = "hub";
        in.thread_id = thread_id;
        in.payload = {{"version", p.value("version", 0)}, {"group", "core"}, {"field", "identity"},
                      {"old", p.value("old", json(nullptr))}, {"new", p.value("new", name)},
                      {"mode", "long_term_role"}, {"reason", reason}, {"actor", "role_promote"}};
        json ev = events_.append(in);
        event_ids.push_back(ev["id"]);
    }
    res["event_ids"] = event_ids;
    return res;
}

json PersonHub::persona_history(int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json arr = persona_.history(limit);
    return json{{"ok", true}, {"history", arr}, {"count", arr.size()}};
}

json PersonHub::persona_proposals(const std::string& status, int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json arr = persona_.proposals(status, limit);
    return json{{"ok", true}, {"proposals", arr}, {"count", arr.size()}};
}

// ---------------------------------------------------------------------------
// feedback
// ---------------------------------------------------------------------------

json PersonHub::feedback(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string thread_id = body_str(body, "thread_id", "");
    std::string query = body_str(body, "query", "");
    std::string output = body_str(body, "output", "");
    std::string target = body_str(body, "target", "");
    bool verified = jbool(body, "verified", true);
    std::string fid = new_id("fb");
    std::string now = now_iso();
    db_.exec("INSERT INTO feedback(id,thread_id,event_id,query,output,target,verified,created_at) VALUES(?,?,?,?,?,?,?,?)",
             json::array({fid, thread_id.empty() ? json(nullptr) : json(thread_id), nullptr,
                          utf8_truncate(query, 1000), utf8_truncate(output, 4000),
                          target.empty() ? json(nullptr) : json(target), verified ? 1 : 0, now}));
    json adjustments = json::array();
    std::vector<std::string> warnings;
    json raw_adj = body.contains("adjustments") && body["adjustments"].is_array() ? body["adjustments"] : json::array();
    for (const auto& a : raw_adj) {
        if (!a.is_object()) continue;
        std::string group = jstr(a, "group", "");
        std::string field = jstr(a, "field", "");
        if (group.empty() || field.empty() || !a.contains("value")) {
            warnings.push_back("adjustment_invalid:" + group + "." + field);
            continue;
        }
        std::string mode = jstr(a, "mode", "feedback");
        std::string reason = jstr(a, "reason", body_str(body, "text", "user feedback"));
        std::vector<std::string> evd = {"feedback:" + fid};
        for (const auto& e : jstrs(body, "evidence")) evd.push_back(e);
        try {
            json res = persona_.update(group, field, a["value"], mode, reason, evd, false, thread_id, "feedback");
            EventInput pe;
            pe.producer = "feedback";
            pe.thread_id = thread_id;
            if (jbool(res, "needs_confirmation", false)) {
                pe.topic = "persona_proposed";
                pe.payload = {{"proposal_id", res["proposal_id"]}, {"group", group}, {"field", field},
                              {"old", res["old"]}, {"new", res["new"]}, {"reason", reason}, {"mode", mode},
                              {"status", "pending"}};
            } else {
                pe.topic = "persona_updated";
                pe.payload = {{"version", res["version"]}, {"group", group}, {"field", field}, {"old", res["old"]},
                              {"new", res["new"]}, {"mode", mode}, {"reason", reason}, {"actor", "feedback"}};
            }
            json pev = events_.append(pe);
            adjustments.push_back({{"group", group}, {"field", field}, {"value", a["value"]}, {"mode", mode},
                                   {"result", res}, {"event_id", pev["id"]}});
        } catch (const std::invalid_argument& e) {
            warnings.push_back("adjustment_invalid:" + group + "." + field + ":" + e.what());
        }
    }

    json relationship = {{"person", "user"}, {"updated", json::array()}, {"event_ids", json::array()}};
    if (body.contains("relationship") && body["relationship"].is_object()) {
        const json& rel = body["relationship"];
        std::string person = jstr(rel, "person", "user");
        if (person.empty()) person = "user";
        json closeness = rel.contains("closeness") ? rel["closeness"] : (rel.contains("closeness_need") ? rel["closeness_need"] : json(nullptr));
        json trust = rel.contains("trust") ? rel["trust"] : (rel.contains("trust_default") ? rel["trust_default"] : json(nullptr));
        json abandon = rel.contains("abandonment_sensitivity") ? rel["abandonment_sensitivity"] : json(nullptr);
        std::vector<std::string> evd = {"feedback:" + fid};
        for (const auto& e : jstrs(body, "evidence")) evd.push_back(e);
        try {
            json rr = persona_.update_relationship(person, closeness, trust, abandon, thread_id,
                                                   body_str(body, "text", "user feedback"), evd, false);
            json updated = json::array();
            for (const auto& u : rr.value("updated", json::array())) {
                if (!u.is_object()) continue;
                json item = u;
                EventInput pe;
                pe.topic = jbool(u, "needs_confirmation", false) ? "persona_proposed" : "persona_updated";
                pe.producer = "feedback";
                pe.thread_id = thread_id;
                pe.payload = {{"group", jstr(u, "group", "attachment")}, {"field", jstr(u, "field", "")},
                              {"old", u.value("old", json(nullptr))}, {"new", u.value("new", json(nullptr))},
                              {"mode", "relationship"}, {"reason", body_str(body, "text", "user feedback")},
                              {"actor", "feedback"}};
                if (u.contains("version")) pe.payload["version"] = u["version"];
                if (u.contains("proposal_id")) pe.payload["proposal_id"] = u["proposal_id"];
                json pev = events_.append(pe);
                item["event_id"] = pev["id"];
                updated.push_back(item);
                relationship["event_ids"].push_back(pev["id"]);
            }
            relationship["person"] = person;
            relationship["updated"] = updated;
        } catch (const std::invalid_argument& e) {
            warnings.push_back(std::string("relationship_invalid:") + e.what());
        }
    }
    // Append the feedback event after adjustments/relationship so the event
    // payload (and the joined feedback list) carries the full feedback detail.
    EventInput in;
    in.topic = "feedback";
    in.producer = "user";
    in.thread_id = thread_id;
    in.payload = {{"feedback_id", fid}, {"query", query}, {"output", output}, {"target", target},
                  {"verified", verified}, {"rating", body.value("rating", json(nullptr))},
                  {"text", body_str(body, "text", "")}, {"adjustments", adjustments},
                  {"relationship", relationship}, {"warnings", warnings}};
    json ev = events_.append(in);
    db_.exec("UPDATE feedback SET event_id=? WHERE id=?", json::array({ev["id"], fid}));
    json result = {{"ok", true}, {"feedback_id", fid}, {"event_id", ev["id"]},
                   {"adjustments", adjustments}, {"relationship", relationship}, {"warnings", warnings}};
    return result;
}

json PersonHub::feedback_list(int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    if (limit <= 0) limit = 50;
    if (limit > 500) limit = 500;
    // Join the feedback event payload so list rows carry rating/text/adjustments/
    // relationship/warnings (the feedback table itself only stores the core row).
    auto rows = db_.query("SELECT f.*, e.payload_json AS _event_payload FROM feedback f "
                          "LEFT JOIN events e ON e.id = f.event_id ORDER BY f.rowid DESC LIMIT ?",
                          json::array({limit}));
    json arr = json::array();
    for (auto r : rows) {
        json payload = jload(jstr(r, "_event_payload", "{}"), json::object());
        r.erase("_event_payload");
        r["verified"] = jbool(r, "verified", true);
        r["rating"] = payload.value("rating", json(nullptr));
        r["text"] = payload.value("text", "");
        r["adjustments"] = payload.value("adjustments", json::array());
        r["relationship"] = payload.value("relationship", json::object());
        r["warnings"] = payload.value("warnings", json::array());
        arr.push_back(r);
    }
    return json{{"ok", true}, {"items", arr}, {"count", arr.size()}};
}

// ---------------------------------------------------------------------------
// world / actions / outbox
// ---------------------------------------------------------------------------

json PersonHub::world() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json w = world_.look("room", true);
    w["self_state"] = ledger_.self_state("", 8);
    w["phone"] = phone_summary_locked("", "", 30);
    w["ok"] = true;
    return w;
}

json PersonHub::world_act(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string intent = require_str(body, "intent", "intent");
    std::string target = normalize_target(body_str(body, "target", ""));
    json params = body.contains("params") && body["params"].is_object() ? body["params"] : json::object();
    if (params.contains("container") && params["container"].is_string()) {
        params["container"] = normalize_target(params["container"].get<std::string>());
    }
    if (params.contains("to") && params["to"].is_string()) {
        params["to"] = normalize_target(params["to"].get<std::string>());
    }
    std::string thread_id = body_str(body, "thread_id", "");
    bool roleplay = jbool(body, "roleplay", false);
    std::string actor = body_str(body, "actor", "Galaxy v0.1");
    json result = execute_action_locked(intent, target, params, thread_id, actor, roleplay);
    bool ok = jbool(result, "ok", false);
    std::string status = jstr(result, "status", ok ? "executed" : "failed");
    std::string error = jstr(result, "error", "");
    json action = ledger_.record("world", intent, target, params, status, result, result.value("effects", json::object()),
                                 thread_id, actor, roleplay, {}, "", error);
    EventInput in;
    in.topic = "world_action";
    in.producer = "hub";
    in.thread_id = thread_id;
    in.roleplay = roleplay;
    in.payload = {{"action_id", action["id"]}, {"intent", intent}, {"target", target}, {"params", params},
                  {"status", status}, {"ok", ok}, {"simulated", jbool(result, "simulated", false)},
                  {"roleplay", roleplay}, {"effects", result.value("effects", json::object())},
                  {"observation", jstr(result, "observation", "")}, {"error", error}};
    json ev = events_.append(in);
    std::string obs_text = jstr(result, "observation", "");
    if (ok && !roleplay && !obs_text.empty()) {
        EventInput wo;
        wo.topic = "world_observed";
        wo.producer = "hub";
        wo.thread_id = thread_id;
        wo.cues = extract_cues(obs_text);
        wo.payload = {{"action_id", action["id"]}, {"intent", intent}, {"target", target},
                      {"observation", obs_text}, {"source", "world_executed"}};
        events_.append(wo);
    }
    json out = result;
    out["ok"] = ok;
    out["status"] = status;
    out["roleplay"] = roleplay;
    out["action_id"] = action["id"];
    out["action"] = action;
    out["event_id"] = ev["id"];
    if (result.contains("delivered_event_ids")) out["delivered_event_ids"] = result["delivered_event_ids"];
    if (result.contains("delivered")) out["delivered"] = result["delivered"];
    out["phone"] = phone_summary_locked(thread_id, "", 20);
    out["self_state"] = ledger_.self_state(thread_id, cfg_.action_limit);
    return out;
}

json PersonHub::actions(const std::string& thread_id, int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json arr = json::array();
    for (const auto& a : ledger_.list(thread_id, limit)) arr.push_back(a);
    return json{{"ok", true}, {"actions", arr}, {"count", arr.size()},
                {"self_state", ledger_.self_state(thread_id, cfg_.action_limit)}};
}

json PersonHub::action_record(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string kind = trim(body_str(body, "kind", "action"));
    if (kind.empty()) kind = "action";
    std::string intent = body_str(body, "intent", "");
    std::string target = body_str(body, "target", "");
    std::string status = trim(body_str(body, "status", "executed"));
    if (status.empty()) status = "executed";
    bool roleplay = jbool(body, "roleplay", false);
    std::string error = body_str(body, "error", "");
    json params = body.contains("params") && body["params"].is_object() ? body["params"] : json::object();
    json result = body.contains("result") && body["result"].is_object() ? body["result"] : json::object();
    json effect = body.contains("effect") && body["effect"].is_object() ? body["effect"] : json::object();
    json action = ledger_.record(kind, intent, target, params, status, result, effect,
                                 body_str(body, "thread_id", ""), body_str(body, "actor", "Galaxy v0.1"),
                                 roleplay, evidence_from(body), body_str(body, "idempotency_key", ""), error);
    if (jbool(action, "idempotent_replay", false)) {
        action.erase("idempotent_replay");
        return json{{"ok", true}, {"action", action}, {"event_id", nullptr}, {"idempotent_replay", true}};
    }
    EventInput in;
    in.topic = "action_recorded";
    in.producer = "hub";
    in.thread_id = body_str(body, "thread_id", "");
    in.roleplay = roleplay;
    in.payload = {{"action_id", action["id"]}, {"kind", kind}, {"intent", intent}, {"target", target},
                  {"status", status}, {"roleplay", roleplay}, {"error", error}};
    json ev = events_.append(in);
    return json{{"ok", true}, {"action", action}, {"event_id", ev["id"]}};
}

json PersonHub::self_state(const std::string& thread_id, int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json ss = ledger_.self_state(thread_id, limit);
    ss["ok"] = true;
    return ss;
}

json PersonHub::outbox_list(const std::string& status, int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json arr = json::array();
    for (const auto& o : outbox_.list(status, limit)) arr.push_back(o);
    return json{{"ok", true}, {"items", arr}, {"count", arr.size()}, {"by_status", outbox_.stats()}};
}

json PersonHub::outbox_enqueue(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string content = trim(body_str(body, "content", ""));
    if (content.empty()) throw ApiError(400, "bad_request", "content is required");
    json target = body.contains("target") && body["target"].is_object() ? body["target"] : json::object();
    std::string channel = trim(body_str(body, "channel", jstr(target, "channel", "")));
    std::string to = trim(body_str(body, "to", jstr(target, "to", "")));
    if (channel.empty()) throw ApiError(400, "bad_request", "channel is required");
    if (target.empty()) target = {{"channel", channel}, {"to", to.empty() ? "user" : to}};
    else {
        if (!target.contains("channel") || jstr(target, "channel", "").empty()) target["channel"] = channel;
        if (!target.contains("to") && !to.empty()) target["to"] = to;
    }
    try {
        json item = outbox_.enqueue(target, content, body_str(body, "kind", "reply"), body_str(body, "thread_id", ""),
                                    body_str(body, "idempotency_key", ""), evidence_from(body));
        if (jbool(item, "idempotent_replay", false)) {
            item.erase("idempotent_replay");
            return json{{"ok", true}, {"item", item}, {"event_id", nullptr}, {"idempotent_replay", true}};
        }
        EventInput in;
        in.topic = "outbox_enqueued";
        in.producer = "hub";
        in.thread_id = body_str(body, "thread_id", "");
        in.payload = {{"outbox_id", item["id"]}, {"target", item["target"]}, {"content", item["content"]},
                      {"kind", item["kind"]}, {"status", "pending"}};
        json ev = events_.append(in);
        return json{{"ok", true}, {"item", item}, {"event_id", ev["id"]}};
    } catch (const std::invalid_argument& e) {
        throw ApiError(400, "bad_request", e.what());
    }
}

json PersonHub::outbox_get(const std::string& id) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    auto item = outbox_.get(id);
    if (!item) throw ApiError(404, "not_found", "outbox item not found: " + id);
    return json{{"ok", true}, {"item", *item}};
}

json PersonHub::outbox_deliver(const std::string& id, const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    bool success = jbool(body, "success", true);
    json receipt = body.contains("receipt") && body["receipt"].is_object() ? body["receipt"] : json::object();
    std::string error = body_str(body, "error", "");
    std::string actor = body_str(body, "actor", "channel");
    json item;
    try {
        item = outbox_.deliver(id, success, receipt, error, actor);
    } catch (const std::invalid_argument& e) {
        throw ApiError(404, "not_found", e.what());
    }
    if (jbool(item, "already_final", false)) {
        return json{{"ok", true}, {"already_final", true}, {"item", item}};
    }
    json target = item.value("target", json::object());
    std::string channel = jstr(target, "channel", "");
    json action = ledger_.record("outbox", "send", channel, target,
                                 success ? "executed" : "failed",
                                 {{"outbox_id", id}, {"receipt", receipt}, {"target", target}},
                                 {{"channel", channel}}, jstr(item, "thread_id", ""), actor, false, {}, "", error);
    EventInput in;
    in.topic = "outbox_delivered";
    in.producer = "hub";
    in.thread_id = jstr(item, "thread_id", "");
    in.payload = {{"outbox_id", id}, {"status", jstr(item, "status", "")}, {"success", success},
                  {"receipt", receipt}, {"error", error}, {"action_id", action["id"]}};
    json ev = events_.append(in);
    return json{{"ok", success}, {"item", item}, {"action", action}, {"event_id", ev["id"]}};
}

// ---------------------------------------------------------------------------
// memory
// ---------------------------------------------------------------------------

json PersonHub::memory_list(const std::string& thread_id, bool include_deleted, int limit, const std::string& kind) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json arr = json::array();
    for (const auto& m : memory_.list(thread_id, include_deleted, limit, kind)) arr.push_back(m);
    return json{{"ok", true}, {"items", arr}, {"count", arr.size()}};
}

json PersonHub::memory_add(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string gist = trim(body_str(body, "gist", ""));
    if (gist.empty()) throw ApiError(400, "bad_request", "gist is required");
    bool roleplay = jbool(body, "roleplay", false);
    std::string thread_id = body_str(body, "thread_id", "");
    try {
        json item = memory_.remember(body_str(body, "kind", "episode"), gist, body_str(body, "detail", ""),
                                     jstrs(body, "cues"), thread_id, body_str(body, "source", "user_said"),
                                     body_str(body, "epistemic", "user_said"), roleplay,
                                     body.contains("metadata") && body["metadata"].is_object() ? body["metadata"] : json::object(),
                                     body_str(body, "valid_from", ""), body_str(body, "valid_to", ""));
        EventInput in;
        in.topic = "memory_written";
        in.producer = "user";
        in.thread_id = thread_id;
        in.roleplay = roleplay;
        in.payload = {{"memory_id", item["id"]}, {"kind", item["kind"]}, {"gist", item["gist"]},
                      {"detail", item["detail"]}, {"cues", item["cues"]}, {"source", item["source"]},
                      {"epistemic", item["epistemic"]}, {"roleplay", roleplay}, {"origin", "api"}};
        json ev = events_.append(in);
        json action = ledger_.record("memory", "remember", item["id"].get<std::string>(),
                                     {{"kind", item["kind"]}, {"gist", item["gist"]}}, "executed",
                                     {{"memory_id", item["id"]}, {"gist", item["gist"]}}, {{"kind", item["kind"]}},
                                     thread_id, "user", roleplay);
        return json{{"ok", true}, {"item", item}, {"event_id", ev["id"]}, {"action_id", action["id"]}};
    } catch (const std::invalid_argument& e) {
        throw ApiError(400, "bad_request", e.what());
    }
}

json PersonHub::memory_search(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string query = body_str(body, "query", body_str(body, "q", ""));
    std::vector<std::string> cues = jstrs(body, "cues");
    std::string thread_id = body_str(body, "thread_id", "");
    int limit = has(body, "limit") ? jint(body, "limit", cfg_.memory_limit) : cfg_.memory_limit;
    bool allow_roleplay = jbool(body, "allow_roleplay", false);
    bool allow_cross_thread = jbool(body, "allow_cross_thread", false);
    // Opt-in hybrid KB retrieval; default `/api/memory/search` keeps the legacy
    // lexical MemoryStore behavior byte-for-byte.
    if (jbool(body, "hybrid", false) || jbool(body, "kb", false)) {
        KbSearchOptions opt;
        opt.limit = limit;
        opt.min_score = has(body, "min_score") ? jnum(body, "min_score", 0.12) : 0.12;
        opt.allow_roleplay = allow_roleplay;
        opt.allow_cross_thread = has(body, "allow_cross_thread") ? jbool(body, "allow_cross_thread", true) : true;
        opt.use_vectors = has(body, "use_vectors") ? jbool(body, "use_vectors", true) : true;
        opt.max_relation_hops = has(body, "max_relation_hops") ? jint(body, "max_relation_hops", 1) : 1;
        opt.thread_id = thread_id;
        if (cfg_.mind_state) {
            opt.limit = mind_.scaled_top_k(opt.limit);
            opt.max_relation_hops = mind_.scaled_hops(opt.max_relation_hops, has(body, "high_power") ? jbool(body, "high_power", false) : false);
        }
        if (cfg_.core_auto_approval) {
            for (const auto& c : l4_core_.core_cues()) if (c.is_string()) opt.core_cues.push_back(c.get<std::string>());
        }
        json res = kb_.search(query, cues, opt);
        res["hybrid"] = true;
        res["mode"] = "hybrid_kb";
        res["ok"] = true;
        return res;
    }
    json res = memory_.search(query, cues, thread_id, limit, allow_roleplay, allow_cross_thread);
    res["ok"] = true;
    return res;
}

// ---------------- knowledge base v2 (P0) ----------------
json PersonHub::kb_status() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return kb_.status();
}

json PersonHub::kb_search(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string query = body_str(body, "query", body_str(body, "q", ""));
    std::vector<std::string> cues = jstrs(body, "cues");
    KbSearchOptions opt;
    opt.limit = has(body, "limit") ? jint(body, "limit", cfg_.memory_limit) : cfg_.memory_limit;
    opt.min_score = has(body, "min_score") ? jnum(body, "min_score", 0.12) : 0.12;
    opt.allow_roleplay = jbool(body, "allow_roleplay", false);
    opt.allow_cross_thread = has(body, "allow_cross_thread") ? jbool(body, "allow_cross_thread", true) : true;
    opt.use_vectors = has(body, "use_vectors") ? jbool(body, "use_vectors", true) : true;
    opt.max_relation_hops = has(body, "max_relation_hops") ? jint(body, "max_relation_hops", 1) : 1;
    opt.thread_id = body_str(body, "thread_id", "");
    if (cfg_.mind_state) {
        opt.limit = mind_.scaled_top_k(opt.limit);
        opt.max_relation_hops = mind_.scaled_hops(opt.max_relation_hops, has(body, "high_power") ? jbool(body, "high_power", false) : false);
    }
    if (cfg_.core_auto_approval) {
        for (const auto& c : l4_core_.core_cues()) if (c.is_string()) opt.core_cues.push_back(c.get<std::string>());
    }
    return kb_.search(query, cues, opt);
}

json PersonHub::kb_list(const std::string& query, const std::string& status, const std::string& scope,
                        const std::string& thread_id, int limit, bool include_deprecated) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return kb_.list_cards(query, status, scope, thread_id, limit, include_deprecated);
}

json PersonHub::kb_get(const std::string& id) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    auto card = kb_.get_card(id);
    if (!card) throw ApiError(404, "not_found", "knowledge card not found");
    return json{{"ok", true}, {"card", *card}};
}

namespace {
json kb_cue_list(const json& card) {
    json out = json::array();
    std::set<std::string> seen;
    for (const char* key : {"aliases", "cues", "related_cues"}) {
        for (const auto& s : jstrs(card, key)) {
            std::string t = trim(s);
            if (t.empty() || !seen.insert(to_lower_ascii(t)).second) continue;
            out.push_back(t);
        }
    }
    return out;
}
}  // namespace

json PersonHub::kb_upsert(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json card = body.is_object() && body.contains("card") && body["card"].is_object() ? body["card"] : body;
    std::string actor = body_str(body, "actor", "api");
    std::string err;
    json up = kb_.upsert_card(card, actor, &err);
    if (!jbool(up, "ok", false)) {
        std::string e = jstr(up, "error", err);
        throw ApiError(400, "bad_request", e.empty() ? "knowledge card write failed" : e);
    }
    json c = up.value("card", json::object());
    std::string cid = jstr(c, "id", "");
    bool roleplay = jbool(c, "roleplay", false);
    EventInput in;
    in.topic = jstr(up, "action", "create") == "create" ? "knowledge_card_written" : "knowledge_card_updated";
    in.producer = "kb";
    in.thread_id = jstr(c, "thread_id", "");
    in.roleplay = roleplay;
    in.cues = jstrs(c, "cues");
    json rel_types = json::array();
    if (c.value("relations", json::array()).is_array()) {
        for (const auto& r : c["relations"]) if (r.is_object()) rel_types.push_back(jstr(r, "type", "related"));
    }
    in.payload = {{"card_id", cid}, {"canonical", jstr(c, "canonical", "")}, {"kind", jstr(c, "kind", "")},
                  {"aliases", c.value("aliases", json::array())}, {"cues", c.value("cues", json::array())},
                  {"related_cues", c.value("related_cues", json::array())}, {"relation_types", rel_types},
                  {"source", jstr(c, "source", "")}, {"epistemic", jstr(c, "epistemic", "")},
                  {"sensitivity", jstr(c, "sensitivity", "")}, {"confidence", jnum(c, "confidence", 0.0)},
                  {"version", jint(c, "version", 1)}, {"action", up.value("action", "create")},
                  {"evidence_event_ids", c.value("evidence_event_ids", json::array())}, {"roleplay", roleplay}};
    json ev = events_.append(in);
    json action = ledger_.record("memory", jstr(up, "action", "create") == "create" ? "knowledge_create" : "knowledge_update",
                                 cid, {{"canonical", jstr(c, "canonical", "")}}, "executed",
                                 {{"card_id", cid}, {"version", jint(c, "version", 1)}},
                                 {{"source", "kb"}}, jstr(c, "thread_id", ""), actor, roleplay);
    up["event_id"] = ev["id"];
    up["action_id"] = action["id"];
    up["cues"] = kb_cue_list(c);
    return up;
}

json PersonHub::kb_merge(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string target = require_str(body, "target", "target");
    std::string source = require_str(body, "source", "source");
    std::string actor = body_str(body, "actor", "api");
    json r = kb_.merge_cards(target, source, actor);
    if (!jbool(r, "ok", false)) {
        std::string err = jstr(r, "error", "merge failed");
        throw ApiError(err.find("not found") != std::string::npos ? 404 : 400, "bad_request", err);
    }
    json tc = r.value("target", json::object());
    EventInput in;
    in.topic = "knowledge_card_merged";
    in.producer = "kb";
    in.thread_id = jstr(tc, "thread_id", "");
    in.roleplay = jbool(tc, "roleplay", false);
    in.cues = jstrs(tc, "cues");
    in.payload = {{"target_id", target}, {"source_id", source}, {"canonical", jstr(tc, "canonical", "")},
                  {"aliases", tc.value("aliases", json::array())}, {"cues", tc.value("cues", json::array())},
                  {"source", jstr(tc, "source", "")}, {"roleplay", jbool(tc, "roleplay", false)}};
    json ev = events_.append(in);
    json action = ledger_.record("memory", "knowledge_merge", target, {{"source", source}}, "executed",
                                 {{"target_id", target}, {"source_id", source}}, {{"source", "kb"}},
                                 jstr(tc, "thread_id", ""), actor, jbool(tc, "roleplay", false));
    r["event_id"] = ev["id"];
    r["action_id"] = action["id"];
    return r;
}

json PersonHub::kb_deprecate(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string id = require_str(body, "id", "id");
    std::string actor = body_str(body, "actor", "api");
    json r = kb_.deprecate_card(id, actor);
    if (!jbool(r, "ok", false)) throw ApiError(404, "not_found", jstr(r, "error", "knowledge card not found"));
    auto c = kb_.get_card(id);
    EventInput in;
    in.topic = "knowledge_card_deprecated";
    in.producer = "kb";
    in.thread_id = c ? jstr(*c, "thread_id", "") : "";
    in.roleplay = c ? jbool(*c, "roleplay", false) : false;
    in.payload = {{"card_id", id}, {"canonical", c ? jstr(*c, "canonical", "") : ""},
                  {"action", "deprecate"}, {"roleplay", in.roleplay}};
    json ev = events_.append(in);
    json action = ledger_.record("memory", "knowledge_deprecate", id, json::object(), "executed",
                                 {{"card_id", id}}, {{"source", "kb"}}, in.thread_id, actor, in.roleplay);
    r["event_id"] = ev["id"];
    r["action_id"] = action["id"];
    return r;
}

json PersonHub::kb_forget(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string id = require_str(body, "id", "id");
    std::string actor = body_str(body, "actor", "api");
    json r = kb_.forget_card(id, actor);
    if (!jbool(r, "ok", false)) throw ApiError(404, "not_found", jstr(r, "error", "knowledge card not found"));
    EventInput in;
    in.topic = "knowledge_card_forgotten";
    in.producer = "kb";
    in.payload = {{"card_id", id}, {"reason", body_str(body, "reason", "user_forget")},
                  {"removed_embeddings", r.value("removed_embeddings", 0)},
                  {"removed_cues", r.value("removed_cues", 0)}};
    json ev = events_.append(in);
    json action = ledger_.record("memory", "knowledge_forget", id, json::object(), "executed",
                                 {{"card_id", id}, {"deleted", true}}, {{"source", "kb"}}, "", actor, false);
    r["event_id"] = ev["id"];
    r["action_id"] = action["id"];
    return r;
}

json PersonHub::kb_link(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string src = require_str(body, "src", "src");
    std::string dst = require_str(body, "dst", "dst");
    std::string relation = body_str(body, "relation", "related");
    double weight = has(body, "weight") ? jnum(body, "weight", 0.8) : 0.8;
    json evidence = body.contains("evidence") && body["evidence"].is_array() ? body["evidence"] : json::array();
    std::string actor = body_str(body, "actor", "api");
    json r = kb_.link_relation(src, dst, relation, weight, evidence, "api", actor);
    if (!jbool(r, "ok", false)) throw ApiError(400, "bad_request", jstr(r, "error", "invalid relation"));
    EventInput in;
    in.topic = "cue_relation_added";
    in.producer = "kb";
    in.cues = json::array({src, dst});
    in.payload = {{"src", src}, {"dst", dst}, {"relation", relation}, {"weight", clampd(weight, 0.0, 1.0)},
                  {"evidence", evidence}};
    json ev = events_.append(in);
    json action = ledger_.record("memory", "cue_relation_add", src + "->" + dst, {{"relation", relation}}, "executed",
                                 r.value("relation", json::object()), {{"source", "kb"}}, "", actor, false);
    r["event_id"] = ev["id"];
    r["action_id"] = action["id"];
    return r;
}

json PersonHub::kb_backfill(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    int limit = has(body, "limit") ? jint(body, "limit", 200) : 200;
    bool apply = jbool(body, "apply", true);
    std::string actor = body_str(body, "actor", "backfill");
    return kb_.backfill_from_memory(limit, apply, actor);
}

json PersonHub::kb_rebuild(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    (void)body;
    return kb_.rebuild_embeddings(true);
}

// ---------------- time-axis context tiers (P1) ----------------
json PersonHub::daily_view(const std::string& thread_id, const std::string& day, const std::string& query,
                           const std::vector<std::string>& cues, int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return tiers_.daily_view(thread_id, day, query, cues, limit);
}

json PersonHub::memory_tiers() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return tiers_.tiers_status();
}

json PersonHub::maintenance_days(int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return tiers_.days(limit);
}

json PersonHub::maintenance_tick() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json out = cfg_.maint_agents ? runtime_.tick() : tiers_.tick();
    if (cfg_.core_auto_approval) out["core_observe"] = l4_core_.observe();
    if (cfg_.mind_state) out["mind"] = mind_.apply_time();
    return out;
}

// ---------------- L4 soul core + strict auto approval (P3) ----------------
json PersonHub::core_view() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return l4_core_.core_view();
}
json PersonHub::core_status() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return l4_core_.status();
}
json PersonHub::core_for_prompt() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return l4_core_.core_for_prompt();
}
json PersonHub::core_request(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json r = l4_core_.submit_request(body);
    if (!jbool(r, "ok", false)) throw ApiError(400, "bad_request", jstr(r, "error", "invalid core request"));
    return r;
}
json PersonHub::core_manual(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json r = l4_core_.manual_set(body);
    if (!jbool(r, "ok", false)) throw ApiError(400, "bad_request", jstr(r, "error", "invalid manual core set"));
    return r;
}
json PersonHub::core_initial_identity(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json r = l4_core_.initial_identity(body);
    if (!jbool(r, "ok", false)) throw ApiError(400, "bad_request", jstr(r, "error", "invalid initial identity"));
    return r;
}
json PersonHub::core_rollback(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json r = l4_core_.rollback_request(body, "admin");
    if (!jbool(r, "ok", false)) throw ApiError(404, "not_found", jstr(r, "error", "rollback failed"));
    return r;
}
json PersonHub::core_observe() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return l4_core_.observe();
}
json PersonHub::core_requests(const std::string& status, int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return l4_core_.requests(status, limit);
}
json PersonHub::core_request_detail(const std::string& id) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json r = l4_core_.request_detail(id);
    if (!jbool(r, "ok", false)) throw ApiError(404, "not_found", jstr(r, "error", "core request not found"));
    return r;
}
json PersonHub::core_reviews(const std::string& request_id, int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return l4_core_.reviews(request_id, limit);
}
json PersonHub::core_versions(int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return l4_core_.versions(limit);
}

// ---------------- P4 mind / emotion / vision / quota ----------------
json PersonHub::mind_view() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return mind_.state_view();
}
json PersonHub::mind_status() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return mind_.status();
}
json PersonHub::mind_set(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json r = mind_.set_state(body);
    if (!jbool(r, "ok", false)) throw ApiError(400, "bad_request", jstr(r, "error", "invalid mind state"));
    return r;
}
json PersonHub::mind_history(int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return mind_.history(limit);
}
json PersonHub::mind_hourly(int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return mind_.hourly_reviews(limit);
}
json PersonHub::mind_requests(int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return mind_.requests(limit);
}

// ---------------- simulated phone screen sync ----------------
json PersonHub::set_phone_screen_state(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    auto row = db_.one("SELECT state_json FROM world_objects WHERE id='phone'");
    if (!row) throw ApiError(404, "not_found", "phone object missing");
    json st = jload(jstr(*row, "state_json", "{}"), json::object());
    if (!st.is_object()) st = json::object();
    std::string screen = to_lower_ascii(trim(jstr(body, "screen", st.value("screen", std::string("home")))));
    if (screen != "home" && screen != "on" && screen != "chat" && screen != "app") screen = "app";
    std::string app = utf8_truncate(trim(jstr(body, "app", "")), 32);
    std::string title = utf8_truncate(trim(jstr(body, "screen_title", "")), 80);
    json lines = json::array();
    if (body.contains("screen_lines") && body["screen_lines"].is_array()) {
        for (const auto& v : body["screen_lines"]) {
            if (!v.is_string()) continue;
            std::string t = utf8_truncate(trim(v.get<std::string>()), 80);
            if (t.empty()) continue;
            lines.push_back(t);
            if (lines.size() >= 12) break;
        }
    }
    json badges = json::object();
    if (body.contains("app_badges") && body["app_badges"].is_object()) {
        int n = 0;
        for (auto it = body["app_badges"].begin(); it != body["app_badges"].end() && n < 20; ++it, ++n) {
            badges[it.key()] = clampd(it.value().is_number() ? it.value().get<double>() : 0.0, 0.0, 9999.0);
        }
    }
    json popups = json::array();
    if (body.contains("popups") && body["popups"].is_array()) {
        for (const auto& pv : body["popups"]) {
            if (!pv.is_object()) continue;
            json item = {{"id", utf8_truncate(jstr(pv, "id", ""), 40)},
                         {"app", utf8_truncate(jstr(pv, "app", app), 24)},
                         {"type", utf8_truncate(jstr(pv, "type", "message"), 24)},
                         {"title", utf8_truncate(jstr(pv, "title", ""), 40)},
                         {"body", utf8_truncate(jstr(pv, "body", ""), 120)},
                         {"created_at", jstr(pv, "created_at", "")}};
            popups.push_back(item);
            if (popups.size() >= 5) break;
        }
    }
    st["screen"] = screen;
    st["app"] = app;
    st["screen_title"] = title;
    st["screen_lines"] = lines;
    st["app_badges"] = badges;
    st["popups"] = popups;
    st["unread"] = static_cast<int>(db_.scalar_int("SELECT COUNT(*) AS n FROM phone_messages WHERE status='pending'"));
    std::string now = now_iso();
    db_.exec("UPDATE world_objects SET state_json=?, version=version+1, updated_at=? WHERE id='phone'",
             json::array({jdump(st), now}));
    // Notify observers (never leaks screen content to unheld AI views; timeline filters topic).
    EventInput ei;
    ei.topic = "phone_screen_changed";
    ei.producer = "phone_runtime";
    ei.payload = {{"app", app}, {"screen", screen}, {"screen_title", title}, {"lines_count", lines.size()}};
    json ev = events_.append(ei);
    auto ph = phone_summary_locked("", "", 8, false);
    return json{{"ok", true}, {"phone", ph}, {"event_id", jstr(ev, "id", "")}};
}

// ---------------- model assignments + runtime reset ----------------
json PersonHub::model_assignments() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return json{{"ok", true}, {"assignments", models_.get()},
                {"agents", ModelBridge::agent_names()}, {"explicit_agents", models_.explicit_agents()},
                {"note", "模型可由 /api/model-providers 配置直接 Provider 目录（base_url + api_key_env；独立后端默认），或经 DSH Host 桥接（旧模式）。未给某维护 agent 指定模型时使用内置确定性规则；指定后调用所选模型，失败自动回退规则（评审失败则 fail-closed 不放行）。"}};
}

json PersonHub::set_model_assignments(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json out = models_.set(body);
    return json{{"ok", true}, {"assignments", out}, {"saved", true}};
}

json PersonHub::set_model_bridge_config(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json out = models_.set_bridge(body);
    return json{{"ok", true}, {"bridge", out["bridge"]}};
}

json PersonHub::model_providers() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return models_.model_providers_public();
}

json PersonHub::set_model_providers(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json out = models_.set_model_providers(body);
    if (!jbool(out, "ok", true)) {
        throw ApiError(400, jstr(out, "code", "bad_request"), jstr(out, "error", "invalid model providers"));
    }
    return out;
}

json PersonHub::discover_provider_models(const json& body) {
    // Do not hold the hub mutex across the upstream HTTP probe; the database has
    // its own lock and this method does not mutate hub state.
    json r = models_.discover_provider_models(body);
    if (!jbool(r, "ok", true)) {
        std::string code = jstr(r, "code", "");
        if (code == "bad_request" || code == "invalid_api_key" || code == "invalid_base_url") {
            throw ApiError(400, code, jstr(r, "error", "invalid discover request"));
        }
    }
    return r;
}

json PersonHub::models_catalog() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json prov = models_.model_providers_public();
    json assign = models_.get();
    json upstream = {{"configured", cfg_.upstream_configured()},
                     {"base_url", cfg_.upstream_base_url},
                     {"model", cfg_.upstream_model}};
    return json{{"ok", true}, {"providers", prov.value("providers", json::array())},
                {"upstream", upstream}, {"assignments", assign},
                {"bridge", assign.value("bridge", json::object())}};
}

json PersonHub::reset_runtime_data(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    bool include_persona = jbool(body, "include_persona", false);
    std::string err;
    static const char* tables[] = {
        "events", "thread_links", "threads", "memory", "l4_gate", "l4_cue_heat", "l4_bindings",
        "actions", "outbox", "feedback", "prompt_versions", "local_jobs",
        "mm_knowledge_cards", "mm_cue_entities", "mm_cue_relations", "mm_card_cues",
        "mm_embeddings", "mm_card_audit", "mm_kb_ingest_jobs",
        "mm_l1_turns", "mm_l2_summaries", "mm_l3_items", "mm_day_settlements",
        "mm_l4_core", "mm_l4_versions", "mm_core_change_requests", "mm_core_reviews", "mm_core_approval_audit",
        "mm_agent_runs", "mm_agent_tasks", "mm_agent_board", "mm_agent_experience", "mm_agent_leases",
        "mm_mind_history", "mm_hourly_reviews", "mm_mind_requests",
        "phone_messages", "persona_proposals"};
    try {
        db_.transaction([&]() {
            for (const char* t : tables) db_.exec(std::string("DELETE FROM ") + t);
            db_.exec("DELETE FROM env_kv WHERE key NOT IN ('clock','model_assignments','model_assignments_explicit','model_providers','model_provider_keys')");
            db_.exec("UPDATE world_objects SET location='desk', state_json='{\"unread\":0,\"screen\":\"home\",\"app\":\"\",\"screen_lines\":[]}' WHERE id='phone'");
            db_.exec("UPDATE mm_mind_state SET energy=70,focus=65,irritability=20,visual_clarity=85,intoxication=0,"
                     "vision_blur=0,reason='reset',hour_bucket='',version=1");
            if (include_persona) {
                db_.exec("DELETE FROM persona_history");
            }
        });
    } catch (const std::exception& e) {
        err = e.what();
        throw ApiError(500, "reset_failed", err);
    }
    EventInput in;
    in.topic = "runtime_data_reset";
    in.producer = "user";
    // Note: user_profiles (manual contact directory curation) is intentionally
    // omitted from `tables` above so runtime resets preserve it.
    in.payload = {{"cleared", true}, {"model_assignments_kept", true}, {"include_persona", include_persona},
                  {"user_profiles_kept", true}};
    json ev = events_.append(in);
    return json{{"ok", true}, {"cleared", true}, {"model_assignments_kept", true},
                {"user_profiles_kept", true}, {"event_id", jstr(ev, "id", "")}};
}

json PersonHub::agents_status() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return runtime_.agents_status();
}

json PersonHub::board_list(const std::string& kind, const std::string& status, int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return runtime_.board_list(kind, status, limit);
}

json PersonHub::board_post(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json r = runtime_.board_post(body);
    if (!jbool(r, "ok", false)) throw ApiError(400, "bad_request", jstr(r, "error", "invalid board request"));
    return r;
}

json PersonHub::tasks_list(int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return runtime_.tasks_list(limit);
}

json PersonHub::runs_list(int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return runtime_.runs_list(limit);
}

json PersonHub::experience_list(int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return runtime_.experience_list(limit);
}

json PersonHub::memory_forget(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string id = require_str(body, "id", "id");
    std::string reason = body_str(body, "reason", "user_forget");
    json res;
    try {
        res = memory_.forget(id, reason);
    } catch (const std::invalid_argument& e) {
        throw ApiError(404, "not_found", e.what());
    }
    EventInput in;
    in.topic = "memory_forgotten";
    in.producer = "user";
    in.payload = {{"memory_id", id}, {"reason", reason}};
    json ev = events_.append(in);
    res["event_id"] = ev["id"];
    return res;
}

json PersonHub::memory_correct(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string id = require_str(body, "id", "id");
    std::optional<std::string> gist, detail, cues_opt;
    if (has(body, "gist") && body["gist"].is_string()) gist = body["gist"].get<std::string>();
    if (has(body, "detail") && body["detail"].is_string()) detail = body["detail"].get<std::string>();
    std::optional<std::vector<std::string>> cues;
    if (has(body, "cues")) cues = jstrs(body, "cues");
    json res;
    try {
        res = memory_.correct(id, gist, detail, cues, evidence_from(body));
    } catch (const std::invalid_argument& e) {
        std::string msg = e.what();
        if (msg.find("not found") != std::string::npos) throw ApiError(404, "not_found", msg);
        throw ApiError(400, "bad_request", msg);
    }
    EventInput in;
    in.topic = "memory_corrected";
    in.producer = "user";
    in.payload = {{"memory_id", id}, {"old_gist", res["old"].value("gist", "")},
                  {"new_gist", res["new"].value("gist", "")}, {"evidence", evidence_from(body)}};
    json ev = events_.append(in);
    res["event_id"] = ev["id"];
    return res;
}

json PersonHub::consolidate_impl_locked(const json& body) {
    std::string thread_id = body_str(body, "thread_id", "");
    int limit = has(body, "limit") ? jint(body, "limit", 20) : 20;
    if (limit <= 0) limit = 20;
    if (limit > 50) limit = 50;
    std::string query = body_str(body, "query", "");
    bool store = jbool(body, "store", false);
    json items = json::array();
    for (const auto& m : memory_.list(thread_id, false, limit)) items.push_back(m);
    json result;
    {
        HubUnlockGuard ug(mu_);
        result = worker_.consolidate(items, query, thread_id);
    }
    std::vector<std::string> warnings;
    std::vector<std::string> event_ids;
    if (jbool(result, "fallback", false)) warnings.push_back("local_worker_fallback:consolidate");
    json job_ev = emit_local_job_locked("consolidate", result, thread_id, event_ids);
    json out = {{"ok", true}, {"summary", result["summary"]}, {"items", items}, {"worker", result["worker"]},
                {"model", result["model"]}, {"job_id", result["job_id"]}, {"ms", result["ms"]},
                {"fallback", result.value("fallback", false)}, {"event_ids", event_ids},
                {"warnings", warnings}, {"job", local_job_by_id(jstr(result, "job_id", ""))},
                {"job_event_id", job_ev["id"]}};
    if (store) {
        std::string summary = trim(jstr(result, "summary", ""));
        if (items.empty()) {
            warnings.push_back("nothing_to_consolidate");
        } else if (summary.empty() || is_sensitive_text(summary)) {
            warnings.push_back("consolidation_skipped:sensitive");
        } else {
            try {
                json mem = memory_.remember("consolidation", summary, "", extract_cues(query + " " + summary),
                                            thread_id, "consolidation", "inferred", false,
                                            {{"source", "local_worker"}, {"worker", result["worker"]},
                                             {"model", result["model"]}, {"job_id", result["job_id"]}});
                EventInput in;
                in.topic = "memory_written";
                in.producer = "local_worker";
                in.thread_id = thread_id;
                in.payload = {{"memory_id", mem["id"]}, {"kind", "consolidation"}, {"gist", mem["gist"]},
                              {"detail", ""}, {"cues", mem["cues"]}, {"source", "consolidation"},
                              {"epistemic", "inferred"}, {"roleplay", false}, {"origin", "local_worker"}};
                json ev = events_.append(in);
                json action = ledger_.record("memory", "consolidate", mem["id"].get<std::string>(),
                                             {{"kind", "consolidation"}, {"gist", mem["gist"]}}, "executed",
                                             {{"memory_id", mem["id"]}, {"summary", summary}},
                                             {{"kind", "consolidation"}}, thread_id, "local_worker", false);
                EventInput ce;
                ce.topic = "memory_consolidated";
                ce.producer = "local_worker";
                ce.thread_id = thread_id;
                ce.payload = {{"memory_id", mem["id"]}, {"gist", mem["gist"]}, {"kind", "consolidation"},
                              {"worker", result["worker"]}, {"model", result["model"]},
                              {"job_id", result["job_id"]}, {"memory_event_id", ev["id"]}};
                json cev = events_.append(ce);
                out["memory"] = mem;
                out["memory_event_id"] = ev["id"];
                out["consolidated_event_id"] = cev["id"];
                out["memory_action_id"] = action["id"];
                out["event_ids"].push_back(ev["id"]);
                out["event_ids"].push_back(cev["id"]);
            } catch (const std::invalid_argument& e) {
                warnings.push_back(std::string("consolidation_skipped:") + e.what());
            }
        }
        out["warnings"] = warnings;
    }
    return out;
}

json PersonHub::memory_consolidate(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return consolidate_impl_locked(body);
}

// ---------------------------------------------------------------------------
// context / prompts
// ---------------------------------------------------------------------------

json PersonHub::context(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return context_impl_locked(body, jbool(body, "ensure_thread", false));
}

json PersonHub::prompts(int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    if (limit <= 0) limit = 20;
    if (limit > 200) limit = 200;
    auto rows = db_.query("SELECT * FROM prompt_versions ORDER BY rowid DESC LIMIT ?", json::array({limit}));
    json arr = json::array();
    for (const auto& r : rows) {
        json sections = jload(jstr(r, "sections_json", "[]"), json::array());
        json sec_summary = json::array();
        for (const auto& s : sections) {
            if (!s.is_object()) continue;
            sec_summary.push_back({{"name", jstr(s, "name", "")}, {"title", jstr(s, "title", "")},
                                   {"chars", s.value("chars", 0)}, {"hash", jstr(s, "hash", "")}});
        }
        json metrics = jload(jstr(r, "metrics_json", "{}"), json::object());
        metrics.erase("system");
        metrics.erase("messages");
        arr.push_back({{"id", r["id"]}, {"version", r["version"]}, {"provider", r["provider"]},
                       {"hash", r["hash"]}, {"chars", metrics.value("total_chars", 0)},
                       {"created_at", r["created_at"]}, {"metrics", metrics}, {"sections", sec_summary}});
    }
    return json{{"ok", true}, {"items", arr}, {"count", arr.size()}};
}

json PersonHub::prompt_get(const std::string& id) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    auto row = db_.one("SELECT * FROM prompt_versions WHERE id=?", json::array({id}));
    if (!row) throw ApiError(404, "not_found", "prompt not found: " + id);
    json sections = jload(jstr(*row, "sections_json", "[]"), json::array());
    json metrics = jload(jstr(*row, "metrics_json", "{}"), json::object());
    std::string system = jstr(metrics, "system", "");
    json messages = metrics.value("messages", json::array());
    metrics.erase("system");
    metrics.erase("messages");
    json prompt = {{"id", (*row)["id"]}, {"version", (*row)["version"]}, {"provider", (*row)["provider"]},
                   {"hash", (*row)["hash"]}, {"created_at", (*row)["created_at"]}, {"metrics", metrics},
                   {"sections", sections}, {"system", system}, {"messages", messages},
                   {"chars", metrics.value("total_chars", 0)},
                   {"truncated", metrics.value("truncated", false)},
                   {"truncated_sections", metrics.value("truncated_sections", json::array())}};
    return json{{"ok", true}, {"prompt", prompt}};
}

// ---------------------------------------------------------------------------
// local worker
// ---------------------------------------------------------------------------

json PersonHub::local_job_by_id(const std::string& id) {
    auto row = db_.one("SELECT * FROM local_jobs WHERE id=?", json::array({id}));
    if (!row) return json(nullptr);
    return job_from_row(*row);
}

json PersonHub::local_jobs(int limit) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    if (limit <= 0) limit = 20;
    if (limit > 200) limit = 200;
    auto rows = db_.query("SELECT * FROM local_jobs ORDER BY rowid DESC LIMIT ?", json::array({limit}));
    json arr = json::array();
    for (const auto& r : rows) arr.push_back(job_from_row(r));
    return json{{"ok", true}, {"jobs", arr}, {"count", arr.size()},
                {"jobs_total", db_.scalar_int("SELECT COUNT(*) AS n FROM local_jobs")}};
}

json PersonHub::local_worker_status() {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    json st = worker_.status();
    json jobs = json::array();
    for (const auto& j : worker_.recent_jobs(20)) jobs.push_back(j);
    json recent5 = json::array();
    for (int i = 0; i < static_cast<int>(jobs.size()) && i < 5; ++i) recent5.push_back(jobs[i]);
    st["recent_jobs"] = recent5;
    return json{{"ok", true}, {"status", st}, {"jobs", jobs}, {"count", jobs.size()},
                {"jobs_total", db_.scalar_int("SELECT COUNT(*) AS n FROM local_jobs")}};
}

json PersonHub::local_worker_run(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    return local_worker_run_locked(body);
}

}  // namespace galaxy
