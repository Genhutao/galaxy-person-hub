#include "model_bridge.hpp"

#include "envtime.hpp"
#include "providers.hpp"

#include <algorithm>
#include <cctype>
#include <cstdlib>
#include <set>

namespace galaxy {

namespace {

std::string trim_str(const std::string& s) { return trim(s); }

std::string normalize_effort(const std::string& raw) {
    std::string e = to_lower_ascii(trim(raw));
    if (e.empty() || e == "default" || e == "auto") return "";
    if (e == "none") e = "off";
    for (char c : e) {
        if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_')) return "";
    }
    return e.size() <= 24 ? e : "";
}

std::string cfg_bridge_default() {
    const char* e = std::getenv("GALAXY_DSH_BRIDGE_URL");
    if (e && *e) return trim(std::string(e));
    // Standalone default: no DSH bridge. DSH deployments explicitly register the
    // bridge via POST /api/model-assignments/bridge (or GALAXY_DSH_BRIDGE_URL).
    return "";
}

bool is_loopback_base(const std::string& base_url) {
    std::string b = to_lower_ascii(trim(base_url));
    return b.rfind("http://127.0.0.1", 0) == 0 || b.rfind("http://localhost", 0) == 0 ||
           b.rfind("http://[::1]", 0) == 0 || b.rfind("https://127.0.0.1", 0) == 0;
}

bool valid_env_name(const std::string& name) {
    if (name.empty() || name.size() > 80) return false;
    if (!(std::isalpha(static_cast<unsigned char>(name[0])) || name[0] == '_')) return false;
    for (char c : name) {
        if (!(std::isalnum(static_cast<unsigned char>(c)) || c == '_')) return false;
    }
    return true;
}

bool valid_provider_id(const std::string& id) {
    if (id.empty() || id.size() > 40) return false;
    for (char c : id) {
        if (!(std::isalnum(static_cast<unsigned char>(c)) || c == '_' || c == '-' || c == '.')) return false;
    }
    return true;
}

std::string trim_slashes(std::string u) {
    while (!u.empty() && u.back() == '/') u.pop_back();
    return u;
}

std::string env_str(const char* name) {
    const char* v = std::getenv(name);
    return v && *v ? trim(std::string(v)) : "";
}

json stored_providers_map(const json& stored) {
    if (stored.is_object()) {
        if (stored.contains("providers") && stored["providers"].is_object()) return stored["providers"];
        // Tolerate a bare {provider_id: {...}} map.
        bool looks_map = true;
        for (auto it = stored.begin(); it != stored.end(); ++it) {
            if (it.key() == "replace" || it.key() == "ok") { looks_map = false; break; }
            if (!it.value().is_object()) { looks_map = false; break; }
        }
        if (looks_map) return stored;
    }
    return json::object();
}

std::string route_provider_of(const std::string& route_key) {
    size_t p = route_key.find("::");
    return p == std::string::npos ? std::string() : trim(route_key.substr(0, p));
}

std::string route_model_of(const std::string& route_key) {
    size_t p = route_key.find("::");
    return trim(p == std::string::npos ? route_key : route_key.substr(p + 2));
}

}  // namespace

json parse_llm_json(const std::string& text) {
    std::string t = trim(text);
    auto direct = jload(t, json());
    if (direct.is_object() || direct.is_array()) return direct;
    size_t fence = t.find("```");
    if (fence != std::string::npos) {
        size_t start = t.find('\n', fence);
        size_t end = t.find("```", fence + 3);
        if (start != std::string::npos && end != std::string::npos && end > start) {
            auto j = jload(t.substr(start + 1, end - start - 1), json());
            if (j.is_object() || j.is_array()) return j;
        }
    }
    size_t ob = t.find('{');
    size_t oe = t.rfind('}');
    if (ob != std::string::npos && oe != std::string::npos && oe > ob) {
        auto j = jload(t.substr(ob, oe - ob + 1), json());
        if (j.is_object()) return j;
    }
    size_t ab = t.find('[');
    size_t ae = t.rfind(']');
    if (ab != std::string::npos && ae != std::string::npos && ae > ab) {
        auto j = jload(t.substr(ab, ae - ab + 1), json());
        if (j.is_array()) return j;
    }
    return json(nullptr);
}

ModelBridge::ModelBridge(Database& db) : db_(db) {}

const std::vector<std::string>& ModelBridge::agent_names() {
    static const std::vector<std::string> names = {
        "manager", "context_curator", "kb_ingestion", "l4_curator", "mind_curator",
        "reviewer_evidence", "reviewer_logic", "reviewer_safety", "executor_archivist", "planner"};
    return names;
}

json ModelBridge::get() const {
    std::string default_base = cfg_bridge_default();
    json stored = envtime::kv_get(db_, "model_assignments").value_or(json::object());
    json out = {
        {"bridge", {{"base_url", default_base}, {"enabled", false}}},
        {"main", {{"mode", "auto"}, {"provider", ""}, {"model", ""}, {"key", ""}}},
        {"agents", json::object()},
    };
    if (stored.is_object()) {
        if (stored.contains("bridge") && stored["bridge"].is_object()) {
            out["bridge"]["base_url"] = trim_str(jstr(stored["bridge"], "base_url", default_base));
            out["bridge"]["enabled"] = jbool(stored["bridge"], "enabled", false);
        }
        if (stored.contains("main") && stored["main"].is_object()) {
            out["main"] = stored["main"];
        }
        if (stored.contains("agents") && stored["agents"].is_object()) {
            for (auto it = stored["agents"].begin(); it != stored["agents"].end(); ++it) {
                if (it.value().is_object()) out["agents"][it.key()] = it.value();
            }
        }
    }
    for (const auto& a : agent_names()) {
        if (!out["agents"].contains(a)) {
            out["agents"][a] = {{"provider", ""}, {"model", ""}, {"key", ""}, {"reasoning_effort", ""}};
        } else {
            json& e = out["agents"][a];
            std::string p = jstr(e, "provider", "");
            std::string m = jstr(e, "model", "");
            std::string eff = normalize_effort(jstr(e, "reasoning_effort", ""));
            e = {{"provider", p}, {"model", m}, {"key", m.empty() ? "" : (p.empty() ? m : p + "::" + m)},
                 {"reasoning_effort", eff}};
        }
    }
    std::string mmode = to_lower_ascii(trim_str(jstr(out["main"], "mode", "auto")));
    if (mmode != "auto" && mmode != "model" && mmode != "upstream" && mmode != "local" && mmode != "mock") mmode = "auto";
    std::string mp = jstr(out["main"], "provider", "");
    std::string mm = jstr(out["main"], "model", "");
    out["main"] = {{"mode", mmode}, {"provider", mp}, {"model", mm},
                   {"key", mm.empty() ? "" : (mp.empty() ? mm : mp + "::" + mm)},
                   {"reasoning_effort", normalize_effort(jstr(out["main"], "reasoning_effort", ""))}};
    return out;
}

json ModelBridge::set(const json& body) {
    json cur = get();
    if (body.is_object() && body.contains("bridge") && body["bridge"].is_object()) {
        if (body["bridge"].contains("base_url")) {
            std::string b = trim_str(jstr(body["bridge"], "base_url", ""));
            if (!b.empty()) cur["bridge"]["base_url"] = b;
        }
        if (body["bridge"].contains("enabled")) cur["bridge"]["enabled"] = jbool(body["bridge"], "enabled", true);
    }
    if (body.is_object() && body.contains("main") && body["main"].is_object()) {
        json m = cur["main"];
        if (body["main"].contains("mode")) m["mode"] = body["main"]["mode"];
        if (body["main"].contains("provider")) m["provider"] = jstr(body["main"], "provider", "");
        if (body["main"].contains("model")) m["model"] = jstr(body["main"], "model", "");
        if (body["main"].contains("reasoning_effort")) m["reasoning_effort"] = normalize_effort(jstr(body["main"], "reasoning_effort", ""));
        cur["main"] = m;
    }
    // Track which agents were assigned directly (per-agent entry with a model).
    // Stored separately so GET /api/model-assignments keeps its existing shape.
    json explicit_meta = envtime::kv_get(db_, "model_assignments_explicit").value_or(json::object());
    if (!explicit_meta.is_object()) explicit_meta = json::object();
    if (!explicit_meta.contains("agents") || !explicit_meta["agents"].is_object()) explicit_meta["agents"] = json::object();
    if (body.is_object() && body.contains("agents") && body["agents"].is_object()) {
        // Wildcard "*" applies batch fields to all agents first; per-agent keys override.
        auto apply_entry = [&](const std::string& name, const json& patch) {
            if (std::find(agent_names().begin(), agent_names().end(), name) == agent_names().end() || !patch.is_object()) return;
            json e = cur["agents"][name];
            if (patch.contains("provider")) e["provider"] = jstr(patch, "provider", "");
            if (patch.contains("model")) e["model"] = jstr(patch, "model", "");
            if (patch.contains("reasoning_effort")) e["reasoning_effort"] = normalize_effort(jstr(patch, "reasoning_effort", ""));
            std::string eff = normalize_effort(jstr(e, "reasoning_effort", ""));
            if (trim_str(jstr(e, "model", "")).empty()) e = {{"provider", ""}, {"model", ""}, {"reasoning_effort", eff}};
            else e["reasoning_effort"] = eff;
            cur["agents"][name] = e;
        };
        auto wit = body["agents"].find("*");
        if (wit != body["agents"].end() && wit->is_object()) {
            for (const auto& name : agent_names()) apply_entry(name, *wit);
        }
        for (auto it = body["agents"].begin(); it != body["agents"].end(); ++it) {
            if (it.key() == "*") continue;
            if (std::find(agent_names().begin(), agent_names().end(), it.key()) == agent_names().end()) continue;
            apply_entry(it.key(), it.value());
            if (it.value().is_object() && it.value().contains("model")) {
                explicit_meta["agents"][it.key()] = !trim_str(jstr(cur["agents"][it.key()], "model", "")).empty();
            }
        }
        envtime::kv_set(db_, "model_assignments_explicit", explicit_meta);
    }
    envtime::kv_set(db_, "model_assignments", cur);
    return get();
}

json ModelBridge::set_bridge(const json& body) {
    return set(json{{"bridge", body}});
}

bool ModelBridge::bridge_enabled() const { return jbool(get()["bridge"], "enabled", false); }

std::string ModelBridge::bridge_base_url() const {
    std::string b = jstr(get()["bridge"], "base_url", "");
    if (b.empty()) b = cfg_bridge_default();
    return b;
}

json ModelBridge::model_providers_public() const {
    json stored = envtime::kv_get(db_, "model_providers").value_or(json::object());
    json map = stored_providers_map(stored);
    json arr = json::array();
    std::vector<std::string> ids;
    for (auto it = map.begin(); it != map.end(); ++it) ids.push_back(it.key());
    std::sort(ids.begin(), ids.end());
    for (const auto& id : ids) {
        const json& e = map[id];
        if (!e.is_object()) continue;
        std::string base = trim_slashes(trim_str(jstr(e, "base_url", "")));
        std::string envn = trim_str(jstr(e, "api_key_env", ""));
        bool configured = envn.empty() ? true : !env_str(envn.c_str()).empty();
        if (is_loopback_base(base)) configured = true;
        json models = e.value("models", json::array());
        if (!models.is_array()) models = json::array();
        arr.push_back({{"id", id}, {"display_name", jstr(e, "display_name", id)},
                       {"base_url", base}, {"api_key_env", envn},
                       {"api_key_configured", configured}, {"local_no_key", is_loopback_base(base)},
                       {"models", models}});
    }
    return json{{"ok", true}, {"providers", arr}};
}

json ModelBridge::set_model_providers(const json& body) {
    json cur = envtime::kv_get(db_, "model_providers").value_or(json::object());
    json map = stored_providers_map(cur);
    json in = json::object();
    bool replace = false;
    if (body.is_object()) {
        if (body.contains("replace")) replace = jbool(body, "replace", false);
        if (body.contains("providers") && body["providers"].is_object()) in = body["providers"];
        else {
            // Single-provider shorthand: {id, base_url, api_key_env, models}
            if (body.contains("id") && body.contains("base_url")) {
                std::string id = trim_str(jstr(body, "id", ""));
                in[id] = body;
            } else {
                // Treat object keys other than control fields as provider map.
                json tmp = json::object();
                for (auto it = body.begin(); it != body.end(); ++it) {
                    if (it.key() == "replace" || it.key() == "ok") continue;
                    if (!it.value().is_object()) continue;
                    tmp[it.key()] = it.value();
                }
                in = tmp;
            }
        }
    }
    if (replace) map = json::object();
    int added = 0;
    for (auto it = in.begin(); it != in.end(); ++it) {
        std::string id = trim_str(it.key());
        if (!valid_provider_id(id)) return json{{"ok", false}, {"code", "invalid_provider_id"}, {"error", "invalid provider id: " + id}};
        const json& p = it.value();
        if (!p.is_object()) return json{{"ok", false}, {"code", "bad_request"}, {"error", "provider " + id + " must be an object"}};
        if ((p.contains("api_key") && p["api_key"].is_string() && !trim_str(p["api_key"].get<std::string>()).empty()) ||
            (p.contains("api_key_value") && p["api_key_value"].is_string() && !trim_str(p["api_key_value"].get<std::string>()).empty())) {
            return json{{"ok", false}, {"code", "api_key_not_stored"},
                        {"error", "literal API keys are not stored in the Hub; pass api_key_env (environment variable name) and put the key in the Hub process env"}};
        }
        std::string base = trim_slashes(trim_str(jstr(p, "base_url", "")));
        if (base.rfind("http://", 0) != 0 && base.rfind("https://", 0) != 0) {
            return json{{"ok", false}, {"code", "invalid_base_url"}, {"error", "provider " + id + " base_url must start with http:// or https://"}};
        }
        std::string envn = trim_str(jstr(p, "api_key_env", ""));
        if (!envn.empty() && !valid_env_name(envn)) {
            return json{{"ok", false}, {"code", "invalid_api_key_env"}, {"error", "provider " + id + " api_key_env must be an env var name"}};
        }
        json models = json::array();
        json src_models = p.value("models", json::array());
        if (src_models.is_array()) {
            for (const auto& m : src_models) {
                if (m.is_string()) {
                    std::string mid = trim_str(m.get<std::string>());
                    if (!mid.empty()) models.push_back({{"id", mid}});
                } else if (m.is_object()) {
                    std::string mid = trim_str(jstr(m, "id", ""));
                    if (mid.empty()) mid = trim_str(jstr(m, "model", ""));
                    if (mid.empty()) continue;
                    json mo = {{"id", mid}};
                    if (m.contains("reasoning_efforts") && m["reasoning_efforts"].is_array()) mo["reasoning_efforts"] = m["reasoning_efforts"];
                    if (m.contains("default_effort")) mo["default_effort"] = jstr(m, "default_effort", "");
                    models.push_back(mo);
                }
            }
        }
        json entry = {{"base_url", base}, {"api_key_env", envn},
                      {"display_name", trim_str(jstr(p, "display_name", id))}, {"models", models}};
        map[id] = entry;
        ++added;
    }
    envtime::kv_set(db_, "model_providers", json{{"providers", map}});
    json out = model_providers_public();
    out["updated"] = added;
    return out;
}

ModelBridge::ResolvedRoute ModelBridge::resolve_route(const std::string& route_key) const {
    ResolvedRoute r;
    std::string key = trim_str(route_key);
    if (key.empty()) { r.error = "empty route"; return r; }
    r.provider = route_provider_of(key);
    r.model = route_model_of(key);
    r.route_key = key;
    if (!r.provider.empty()) {
        json stored = envtime::kv_get(db_, "model_providers").value_or(json::object());
        json map = stored_providers_map(stored);
        if (map.contains(r.provider) && map[r.provider].is_object()) {
            const json& p = map[r.provider];
            std::string base = trim_slashes(trim_str(jstr(p, "base_url", "")));
            std::string envn = trim_str(jstr(p, "api_key_env", ""));
            std::string keyv = envn.empty() ? "" : env_str(envn.c_str());
            if (base.empty()) { r.error = "provider base_url missing"; return r; }
            if (!envn.empty() && keyv.empty() && !is_loopback_base(base)) {
                r.error = "api_key_env_missing:" + envn;
                return r;
            }
            r.ok = true; r.mode = "direct"; r.base_url = base; r.api_key = keyv;
            if (r.model.empty()) r.error = "model missing";
            if (r.model.empty()) { r.ok = false; return r; }
            return r;
        }
        if (r.provider == "upstream") {
            std::string base = env_str("GALAXY_UPSTREAM_BASE_URL");
            std::string keyv = env_str("GALAXY_UPSTREAM_API_KEY");
            std::string um = env_str("GALAXY_UPSTREAM_MODEL");
            if (base.empty() || (keyv.empty() && !is_loopback_base(base))) {
                r.error = "upstream_not_configured";
                return r;
            }
            r.ok = true; r.mode = "upstream"; r.base_url = base; r.api_key = keyv;
            if (r.model.empty()) r.model = um;
            return r;
        }
    }
    if (bridge_enabled()) {
        std::string b = bridge_base_url();
        if (b.empty()) { r.error = "bridge_base_url_empty"; return r; }
        r.ok = true; r.mode = "bridge"; r.base_url = b; r.api_key = ""; r.model = key;
        return r;
    }
    r.error = "provider_not_configured:" + (r.provider.empty() ? r.model : r.provider);
    return r;
}

bool ModelBridge::route_available(const std::string& route_key) const {
    return resolve_route(route_key).ok;
}

std::string ModelBridge::route_mode(const std::string& route_key) const {
    return resolve_route(route_key).mode;
}

std::string ModelBridge::main_effort() const {
    return normalize_effort(jstr(get()["main"], "reasoning_effort", ""));
}

std::string ModelBridge::agent_effort(const std::string& agent) const {
    json g = get();
    auto it = g["agents"].find(agent);
    if (it == g["agents"].end()) return "";
    return normalize_effort(jstr(*it, "reasoning_effort", ""));
}

std::string ModelBridge::main_route_key() const {
    json m = get()["main"];
    if (jstr(m, "mode", "auto") != "model") return "";
    std::string model = trim_str(jstr(m, "model", ""));
    std::string prov = trim_str(jstr(m, "provider", ""));
    if (model.empty()) return "";
    return prov.empty() ? model : prov + "::" + model;
}

bool ModelBridge::agent_llm_enabled(const std::string& agent) const {
    json g = get();
    auto it = g["agents"].find(agent);
    if (it == g["agents"].end()) return false;
    std::string model = trim_str(jstr(*it, "model", ""));
    if (model.empty()) return false;
    std::string prov = trim_str(jstr(*it, "provider", ""));
    std::string route = prov.empty() ? model : prov + "::" + model;
    return route_available(route);
}

bool ModelBridge::agent_explicitly_assigned(const std::string& agent) const {
    if (!agent_llm_enabled(agent)) return false;
    json meta = envtime::kv_get(db_, "model_assignments_explicit").value_or(json::object());
    if (meta.is_object() && meta.contains("agents") && meta["agents"].is_object() &&
        meta["agents"].contains(agent) && meta["agents"][agent].is_boolean()) {
        return meta["agents"][agent].get<bool>();
    }
    // Legacy data written before explicit tracking: a wildcard-only batch gives
    // every agent the same provider+model, anything else is a direct assignment.
    json stored = envtime::kv_get(db_, "model_assignments").value_or(json::object());
    json ag = stored.is_object() ? stored.value("agents", json::object()) : json::object();
    if (!ag.is_object() || !ag.contains(agent) || !ag[agent].is_object()) return false;
    std::string m = trim_str(jstr(ag[agent], "model", ""));
    std::string p = trim_str(jstr(ag[agent], "provider", ""));
    if (m.empty()) return false;
    int non_empty = 0, same = 0;
    for (const auto& a : agent_names()) {
        if (!ag.contains(a) || !ag[a].is_object()) continue;
        std::string am = trim_str(jstr(ag[a], "model", ""));
        if (am.empty()) continue;
        ++non_empty;
        if (am == m && trim_str(jstr(ag[a], "provider", "")) == p) ++same;
    }
    bool wildcard_only = non_empty >= static_cast<int>(agent_names().size()) && same == non_empty;
    return !wildcard_only;
}

std::string ModelBridge::agent_model_label(const std::string& agent) const {
    json g = get();
    auto it = g["agents"].find(agent);
    if (it == g["agents"].end()) return "";
    std::string model = trim_str(jstr(*it, "model", ""));
    std::string prov = trim_str(jstr(*it, "provider", ""));
    if (model.empty()) return "";
    return prov.empty() ? model : prov + "/" + model;
}

std::unique_ptr<OpenAICompatProvider> ModelBridge::make_provider(const std::string& route_key,
                                                                 double timeout_sec, int max_tokens,
                                                                 bool json_mode) const {
    ResolvedRoute r = resolve_route(route_key);
    if (!r.ok) throw ProviderError("model route unavailable: " + (r.error.empty() ? route_key : r.error));
    // DSH bridge expects the full "<provider>::<model>" route key as its model id;
    // direct/upstream providers expect the bare model id.
    std::string model_id = (r.mode == "bridge") ? route_key : r.model;
    return std::make_unique<OpenAICompatProvider>(r.base_url, r.api_key, model_id, timeout_sec, 0.2,
                                                  max_tokens, json_mode);
}

std::unique_ptr<OpenAICompatProvider> ModelBridge::make_route_provider(const std::string& route_key,
                                                                       double timeout_sec,
                                                                       bool json_mode) const {
    return make_provider(route_key, timeout_sec, 1024, json_mode);
}

std::optional<std::string> ModelBridge::call_agent(const std::string& agent, const std::string& system,
                                                   const std::string& user, int max_tokens,
                                                   std::string* err, double timeout_sec) {
    if (!agent_llm_enabled(agent)) return std::nullopt;
    json g = get();
    json e = g["agents"].value(agent, json::object());
    std::string model = trim_str(jstr(e, "model", ""));
    std::string prov = trim_str(jstr(e, "provider", ""));
    std::string route = prov.empty() ? model : prov + "::" + model;
    auto prov_inst = make_provider(route, timeout_sec, max_tokens, true);
    prov_inst->set_reasoning_effort(agent_effort(agent));
    json msgs = json::array({{{"role", "system"}, {"content", system}}, {{"role", "user"}, {"content", user}}});
    try {
        ProviderResult r = prov_inst->chat(msgs, max_tokens, 0.2);
        std::string t = trim(r.text);
        if (t.empty()) {
            if (err) *err = "empty model response";
            return std::nullopt;
        }
        return t;
    } catch (const std::exception& ex) {
        if (err) *err = ex.what();
        return std::nullopt;
    }
}

}  // namespace galaxy
