#include "model_bridge.hpp"

#include "envtime.hpp"
#include "providers.hpp"

#include <algorithm>
#include <cstdlib>

namespace galaxy {

namespace {

std::string trim_str(const std::string& s) { return trim(s); }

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
        "reviewer_evidence", "reviewer_logic", "reviewer_safety", "executor_archivist"};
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
            out["agents"][a] = {{"provider", ""}, {"model", ""}, {"key", ""}};
        } else {
            json& e = out["agents"][a];
            std::string p = jstr(e, "provider", "");
            std::string m = jstr(e, "model", "");
            e = {{"provider", p}, {"model", m}, {"key", m.empty() ? "" : (p.empty() ? m : p + "::" + m)}};
        }
    }
    std::string mmode = to_lower_ascii(trim_str(jstr(out["main"], "mode", "auto")));
    if (mmode != "auto" && mmode != "model" && mmode != "upstream" && mmode != "local" && mmode != "mock") mmode = "auto";
    std::string mp = jstr(out["main"], "provider", "");
    std::string mm = jstr(out["main"], "model", "");
    out["main"] = {{"mode", mmode}, {"provider", mp}, {"model", mm},
                   {"key", mm.empty() ? "" : (mp.empty() ? mm : mp + "::" + mm)}};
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
        cur["main"] = m;
    }
    if (body.is_object() && body.contains("agents") && body["agents"].is_object()) {
        for (auto it = body["agents"].begin(); it != body["agents"].end(); ++it) {
            std::string name = it.key();
            if (std::find(agent_names().begin(), agent_names().end(), name) == agent_names().end()) continue;
            if (!it.value().is_object()) continue;
            json e = cur["agents"][name];
            if (it.value().contains("provider")) e["provider"] = jstr(it.value(), "provider", "");
            if (it.value().contains("model")) e["model"] = jstr(it.value(), "model", "");
            if (trim_str(jstr(e, "model", "")).empty()) e = {{"provider", ""}, {"model", ""}};
            cur["agents"][name] = e;
        }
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
