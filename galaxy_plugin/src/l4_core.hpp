#pragma once

#include "config.hpp"
#include "db.hpp"
#include "events.hpp"
#include "memory_kb.hpp"
#include "persona.hpp"
#include "util.hpp"
#include "world.hpp"

#include <string>
#include <vector>

namespace galaxy {

// P3/G4: L4 soul core + extremely strict automatic core rewrite approval chain.
//   - Only core_self / people / loves / drives live here; knowledge never enters.
//   - All automatic changes: proposal -> deterministic hard gates -> 3 independent
//     reviewers (unanimous) -> Manager sign-off (cannot overturn rejects) -> atomic
//     apply -> observation window / audit / auto-or-manual rollback.
//   - Zero user confirmation at runtime; external/manual HTTP paths stay admin-only.
class ModelBridge;

class L4Core {
public:
    void set_model_bridge(ModelBridge* m) { models_ = m; }
    L4Core(Database& db, const Config& cfg, PersonaStore& persona, EventLog& events,
           ActionLedger& ledger, MemoryKb& kb);

    json ensure_initial();
    json core_view();
    json core_for_prompt();
    json core_cues();

    // Internal/external(admin) proposal entry: runs the whole chain automatically.
    json submit_request(const json& body);
    // Manual/admin correction path (admin only at API layer); applies without the
    // automatic reviewers but is audited/versioned and rollback-able.
    json manual_set(const json& body);
    // Batch initial-identity write for core_self (identity/values/boundaries/
    // narrative) in one audited, rollback-able change; used by the "写入初始身份"
    // UI flow. Core_self entries allow up to 1000 UTF-8 chars each.
    json initial_identity(const json& body);
    // Manual/admin or automatic observation rollback.
    json rollback_request(const json& body, const std::string& actor = "admin");
    // Observation audit: auto-commit matured provisional changes or auto-rollback
    // on safety/conflict signals; called by tick/time hooks; no user confirmation.
    json observe();
    // L4 Curator (day settlement): scan cross-day user turns + L3 snapshots for a
    // recurring "favorite/thing/drive" cue and submit through the strict chain.
    json curate_day(const json& snapshot, const std::string& day);

    json requests(const std::string& status, int limit);
    json request_detail(const std::string& id);
    json reviews(const std::string& request_id, int limit);
    json versions(int limit);
    json status();

private:
    Database& db_;
    const Config& cfg_;
    PersonaStore& persona_;
    EventLog& events_;
    ActionLedger& ledger_;
    MemoryKb& kb_;
    ModelBridge* models_ = nullptr;

    struct EvSummary {
        bool ok = false;
        std::string reject_reason;
        int valid = 0;
        int user_count = 0;
        int behavior_count = 0;
        int l3_count = 0;
        int roleplay_count = 0;
        int model_count = 0;
        int untrusted_count = 0;
        double score = 0.0;
        int sources = 0;
        int days = 0;
        int turns = 0;
        bool strict = false;
        std::vector<std::string> detail_events;
        json ignored = json::array();
        json source_list = json::array();
        json day_list = json::array();
        json resolved = json::array();
        std::string evidence_text;
    };

    std::string world_day();
    std::string world_now();
    static int day_number(const std::string& ymd);
    static std::string add_days(const std::string& ymd, int delta);
    static std::string add_hours(const std::string& dt, int hours);
    static std::string display_value(const std::string& section, const std::string& key, const json& value);
    static bool is_persona_key(const std::string& section, const std::string& key);
    std::vector<json> rows_all();
    int core_version_of(const std::vector<json>& rows);
    json snapshot(const std::vector<json>& rows, int version, const std::string& section = "",
                  const std::string& key = "", const json& target_value = json(nullptr));
    json snapshot_rows(const json& snap);
    int snapshot_version(const json& snap);
    json find_row(const std::vector<json>& rows, const std::string& section, const std::string& key);
    json target_value_from_snapshot(const json& snap);

    EvSummary evaluate_evidence(const json& evidence, bool strict);
    json build_after_row(const json& body, const json& before, std::string& err);
    bool amplitude_ok(const json& before, const json& after, std::string& reason) const;
    bool frequency_ok(const std::string& section, const std::string& key, const json& after,
                      const std::string& change_kind, std::string& reason);
    json run_reviewer(const std::string& reviewer, const json& req, const json& before, const json& after,
                      const EvSummary& ev, const std::vector<json>& rows);
    std::string scan_safety(const std::string& text) const;
    bool apply_snapshot(const json& after_snap, const std::string& request_id, const std::string& actor,
                        const std::string& reason, const json& evidence, const std::string& restored_from,
                        const std::string& version_status, std::string& err);
    json rollback_locked(const json& req, const std::string& actor, const std::string& reason,
                         const std::string& audit_stage);
    json ensure_initial_locked();
    void audit(const std::string& request_id, const std::string& stage, const json& detail,
               const std::string& actor = "manager");
    void write_agent_exp(const std::string& agent, const std::string& title, const std::string& content,
                         const std::vector<std::string>& cues, const std::string& trigger, bool success);
    std::string emit(const std::string& topic, const json& payload, const std::string& thread_id = "");
    json row_to_public(const json& r);
    // P3/P1: refresh L4 ↔ memory/KB key_memory_ids links after an L4 snapshot apply.
    void link_core_kb_locked();
};

}  // namespace galaxy
