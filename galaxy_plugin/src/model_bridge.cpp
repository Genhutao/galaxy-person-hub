#include "model_bridge.hpp"

#include "envtime.hpp"
#include "providers.hpp"

#include <algorithm>
#include <cstdlib>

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
    return "http://127.0.0.1:18765/api/galaxy/_dsh/v1";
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
        {"bridge", {{"base_url", default_base}, {"enabled", true}}},
        {"main", {{"mode", "auto"}, {"provider", ""}, {"model", ""}, {"key", ""}}},
        {"agents", json::object()},
    };
    if (stored.is_object()) {
        if (stored.contains("bridge") && stored["bridge"].is_object()) {
            out["bridge"]["base_url"] = trim_str(jstr(stored["bridge"], "base_url", default_base));
            out["bridge"]["enabled"] = jbool(stored["bridge"], "enabled", true);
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

bool ModelBridge::bridge_enabled() const { return jbool(get()["bridge"], "enabled", true); }

std::string ModelBridge::bridge_base_url() const {
    std::string b = jstr(get()["bridge"], "base_url", "");
    return b.empty() ? cfg_bridge_default() : b;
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
    if (!jbool(g["bridge"], "enabled", true)) return false;
    auto it = g["agents"].find(agent);
    if (it == g["agents"].end()) return false;
    return !trim_str(jstr(*it, "model", "")).empty();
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
    return std::make_unique<OpenAICompatProvider>(bridge_base_url(), "", route_key, timeout_sec, 0.2,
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
