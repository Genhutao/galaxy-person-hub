#pragma once

#include "config.hpp"
#include "context_tiers.hpp"
#include "db.hpp"
#include "events.hpp"
#include "memory_kb.hpp"
#include "util.hpp"
#include "world.hpp"

#include <string>
#include <vector>

namespace galaxy {

class L4Core;
class ModelBridge;

// T9: format an agent's active work experiences (private + team) as a prompt
// section for its LLM call. Cue/text hits and effectiveness rank the top-K
// entries; the block is advisory only and never overrides current evidence or
// system rules. Returns an empty string when no active experience exists.
std::string agent_experience_prompt(Database& db, const std::string& agent,
                                    const std::vector<std::string>& cues = {},
                                    const std::string& text = "", int limit = 3);

// P2/G3 maintenance-layer runtime:
//   Manager routes sub-agent requests / day settlements; KB ingestion agent
//   calls kb.* tools; every agent run/task/board message/experience is audited.
//   Zero user confirmation anywhere: requests are evaluated and dispatched
//   internally; `need` entries stay on the board as future-optimization notes.
class AgentRuntime {
public:
    AgentRuntime(Database& db, const Config& cfg, MemoryKb& kb, ContextTiers& tiers,
                 EventLog& events, ActionLedger& ledger, L4Core* l4 = nullptr);
    void set_model_bridge(ModelBridge* m) { models_ = m; }

    // Chat turn hook: Context Curator records L1/L2/L3 (deterministic core), then
    // (when maint_agents) records its run/experience and optionally runs a tick.
    json on_turn_end(const std::string& thread_id, const std::string& user_text,
                     const std::string& assistant_text, const std::string& maintenance_line,
                     const std::vector<std::string>& cues, const std::vector<std::string>& event_ids,
                     bool roleplay);

    // Process due settlements' pending jobs + open board requests; lease-guarded.
    json tick();

    // Board: request (sub-agent -> Manager -> dispatch to another agent) and
    // need (open future-optimization note kept on the board). No user confirmation.
    json board_post(const json& body);
    json board_list(const std::string& kind, const std::string& status, int limit);
    json tasks_list(int limit);
    json runs_list(int limit);
    json experience_list(int limit);
    json agents_status();

private:
    Database& db_;
    const Config& cfg_;
    MemoryKb& kb_;
    ContextTiers& tiers_;
    EventLog& events_;
    ActionLedger& ledger_;
    L4Core* l4_ = nullptr;
    ModelBridge* models_ = nullptr;
    std::string last_kb_model_;

    static const std::vector<std::string>& known_agents();
    static std::string now_ms_iso();
    std::string emit(const std::string& topic, const json& payload, const std::string& thread_id = "",
                     bool roleplay = false, const json& cues = json::array());
    bool lease_acquire(const std::string& key, const std::string& owner, int ttl_sec);
    void lease_release(const std::string& key, const std::string& owner);

    json board_entry(const std::string& id);
    std::string board_insert(const std::string& kind, const std::string& from_agent,
                             const std::string& to_agent, const std::string& subject,
                             const std::string& body, const json& payload, const json& evidence,
                             const std::string& thread_id, const std::string& task_id,
                             const std::string& status, int priority);
    json ensure_task(const std::string& kind, const std::string& title, const json& payload,
                     const std::string& to_agent, const std::string& dedupe_key);
    void finish_task(const std::string& task_id, const std::string& status, const json& result);
    std::string record_run(const std::string& agent, const std::string& task_id,
                           const std::string& trigger, const json& input_refs, const json& output,
                           const std::string& status, double ms, const std::string& error = "",
                           const std::string& model_used = "");

    json experience_retrieve(const std::string& agent, const std::vector<std::string>& cues,
                             const std::string& text);
    void experience_write(const std::string& agent, const std::string& title, const std::string& content,
                          const std::vector<std::string>& cues, const std::string& run_id,
                          const std::string& evidence_run_id, bool success);
    json manager_review_experience();

    json extract_relations(const std::string& text, const std::vector<std::string>& cues) const;
    json knowledge_from_text(const std::string& text, const std::vector<std::string>& cues,
                             const json& evidence_ids, const std::string& thread_id,
                             const std::string& trigger, json& tools, json& errors,
                             json& relations_out, json& merges_out);
    json run_kb_agent_text(const std::string& text, const std::vector<std::string>& cues,
                           const json& evidence_ids, const std::string& thread_id,
                           const std::string& trigger, const std::string& task_id);
    json process_day_job(const json& job);
    json process_pending_jobs();
    json process_board();
};

}  // namespace galaxy
