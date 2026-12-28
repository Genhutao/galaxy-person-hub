#pragma once

#include "db.hpp"
#include "util.hpp"

#include <map>
#include <memory>
#include <optional>
#include <string>
#include <vector>

namespace galaxy {

class OpenAICompatProvider;

// Parse a JSON object (or array wrapped in `wrap`) from LLM output, tolerating
// markdown code fences and surrounding prose. Returns null json on failure.
json parse_llm_json(const std::string& text);

// Model routing configuration for main AI and every maintenance-layer agent.
// Stored in env_kv under key `model_assignments` (user-selected from the current
// DSH model list via the Host plugin bridge).
//
// Schema:
// {
//   "bridge": { "base_url": "http://127.0.0.1:<dsh>/api/galaxy/_dsh/v1", "enabled": true },
//   "main":   { "mode": "auto"|"model"|"upstream"|"local"|"mock", "provider": "...", "model": "...", "key": "provider::model" },
//   "agents": { "manager": { "provider": "", "model": "", "key": "" }, ... }
// }
//
// Empty agent model => pure rule engine (zero network I/O; tests stay deterministic).
class ModelBridge {
public:
    explicit ModelBridge(Database& db);

    static const std::vector<std::string>& agent_names();

    json get() const;
    json set(const json& body);
    // Internal bridge base_url sync (called by Host plugin auto-registration).
    json set_bridge(const json& body);

    bool bridge_enabled() const;
    std::string bridge_base_url() const;
    // Standalone/direct provider catalog (`env_kv model_providers`). Providers
    // are configured with `base_url` + `api_key` (write-only literal key stored
    // in a separate KV entry) and/or legacy `api_key_env`; keys are never
    // returned by the API (only configured flags + masked tail).
    json model_providers_public() const;
    json set_model_providers(const json& body);
    // Probe a provider's OpenAI-compatible GET /models (api_key override is used
    // for this call only; never persisted or echoed). Network I/O; call without
    // holding the hub mutex.
    json discover_provider_models(const json& body) const;
    // Route availability / mode for a "<provider>::<model>" route key:
    //   direct provider catalog -> upstream -> legacy DSH bridge.
    bool route_available(const std::string& route_key) const;
    std::string route_mode(const std::string& route_key) const;

    // Main AI model override: returns route key ("provider::model") when main
    // assignment mode == "model" and model non-empty; empty string otherwise.
    std::string main_route_key() const;
    std::string main_effort() const;
    std::string agent_effort(const std::string& agent) const;

    bool agent_llm_enabled(const std::string& agent) const;
    // True only when the agent's model was assigned directly via a per-agent
    // entry (wildcard "*" batches do NOT count). Used to gate opt-in LLM stages
    // such as the Manager final sign-off without affecting rule-engine defaults.
    bool agent_explicitly_assigned(const std::string& agent) const;
    // Per-agent explicit-assignment flags (including agents without a model).
    json explicit_agents() const;
    std::string agent_model_label(const std::string& agent) const;

    // Execute an LLM call for an assigned agent model through the DSH Host bridge.
    // Returns nullopt on disabled/unconfigured/failure and sets *err when non-null.
    std::optional<std::string> call_agent(const std::string& agent, const std::string& system,
                                          const std::string& user, int max_tokens = 800,
                                          std::string* err = nullptr, double timeout_sec = 22.0);

    // Main AI provider for the assigned route key (through the DSH bridge).
    std::unique_ptr<OpenAICompatProvider> make_route_provider(const std::string& route_key,
                                                               double timeout_sec = 60.0,
                                                               bool json_mode = true) const;

private:
    Database& db_;
    struct ResolvedRoute {
        bool ok = false;
        std::string mode;  // direct | upstream | bridge | ""
        std::string provider;
        std::string model;
        std::string base_url;
        std::string api_key;
        std::string route_key;
        std::string error;
    };
    ResolvedRoute resolve_route(const std::string& route_key) const;
    std::unique_ptr<OpenAICompatProvider> make_provider(const std::string& route_key, double timeout_sec,
                                                        int max_tokens, bool json_mode) const;
};

}  // namespace galaxy
