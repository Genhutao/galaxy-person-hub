#pragma once

#include "config.hpp"
#include "db.hpp"
#include "memory_kb.hpp"
#include "util.hpp"

#include <functional>
#include <optional>
#include <string>
#include <vector>

namespace galaxy {

// Time-axis resident context compression (P1/G2):
//   L1: rolling recent raw turns, retained across day boundaries (only evicted
//       by the turn/char window; never cleared by date).
//   L2: one-sentence summary created when a turn is evicted from L1; belongs to
//       the day it was generated; discarded at day settlement if not promoted.
//   L3: day-level concepts / special events / knowledge candidates; today only.
//   Daily retrieval searches ONLY today's L2 + L3 (never older days).
// Day settlement freezes daily layers, runs KB promotion (rule fallback now,
// maintenance KB agent in P2 when maint_agents=true leaves snapshots staging),
// then discards unfinalized L2/L3. L1 is never cleared by settlement.
class ContextTiers {
public:
    ContextTiers(Database& db, const Config& cfg, MemoryKb& kb);
    // Optional LLM refinement hook for L2 one-sentence summaries (set when a
    // context_curator model is assigned; returns nullopt to keep rule summary).
    void set_l2_llm(std::function<std::optional<std::string>(const std::string&, const std::string&)> fn);

    std::string current_day() const;

    // L1 ------------------------------------------------------------------
    // Record one completed chat turn (user + assistant + compact action line),
    // enforce the rolling window, evict oldest turns (creating L2 for
    // non-roleplay evictions), refresh L3, then settle any day != current day.
    json record_turn(const std::string& thread_id, const std::string& user_text,
                     const std::string& assistant_text, const std::string& maintenance_line,
                     const std::vector<std::string>& extra_cues,
                     const std::vector<std::string>& event_ids, bool roleplay);
    // Prompt history from the active L1 window (roleplay-filtered); seeds from
    // existing events on first use for pre-existing threads.
    json l1_messages(const std::string& thread_id, bool roleplay);

    // L2/L3 ---------------------------------------------------------------
    json summarize_turn(const json& turn, const std::vector<std::string>& extra_cues) const;
    void refresh_l3(const std::string& day, const std::string& thread_id);
    json prompt_daily(const std::string& thread_id, const std::string& query,
                      const std::vector<std::string>& cues);
    json search_daily(const std::string& query, const std::vector<std::string>& cues,
                      const std::string& thread_id, int limit = 6, bool use_vectors = true);
    json daily_view(const std::string& thread_id, const std::string& day, const std::string& query,
                    const std::vector<std::string>& cues, int limit = 6);

    // Day settlement / observability ---------------------------------------
    // Settle every daily layer whose day != current day (forward days and a
    // clock rollback both settle old layers; discarded layers are never revived).
    void sync_day();
    json tick();
    json settle_day(const std::string& day);
    // Called by the KB ingestion agent after it processed a frozen day snapshot:
    // persist job result, discard staging L2/L3, finish the settlement audit.
    json finish_agent_day(const std::string& day, const json& result);
    json days(int limit = 20);
    json tiers_status();

private:
    Database& db_;
    const Config& cfg_;
    MemoryKb& kb_;
    std::function<std::optional<std::string>(const std::string&, const std::string&)> l2_llm_;

    std::string current_day_impl() const;
    void seed_l1_if_empty(const std::string& thread_id);
    void enforce_window(const std::string& thread_id, const std::string& day, std::vector<std::string>& evicted,
                       json& l2_created);
    std::string l2_store(const json& turn, const json& summary, const std::string& day, const std::string& thread_id);
    json expire_staging();
    json promote_rule_day(const std::string& day, const json& snapshot);
    void discard_day_rows(const std::string& day);
    json settlement_row(const std::string& day);
};

}  // namespace galaxy
