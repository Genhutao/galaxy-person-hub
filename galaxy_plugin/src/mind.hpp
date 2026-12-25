#pragma once

#include "config.hpp"
#include "db.hpp"
#include "events.hpp"
#include "util.hpp"
#include "world.hpp"

#include <string>
#include <vector>

namespace galaxy {

// P4/G5: programmatic mental state + emotion regulation + hourly review +
// alcohol/sleep effects + vision-blur request chain (Mind -> Manager -> Executor)
// + space-axis quota coupling (bandwidth scales tacit/gate/top-K/hops with a
// strong-cue floor; knowledge/L4/tiers are never locked or modified).
class ModelBridge;

class MindEngine {
public:
    void set_model_bridge(ModelBridge* m) { models_ = m; }
    MindEngine(Database& db, const Config& cfg, EventLog& events, ActionLedger& ledger);

    json ensure_state();
    json state_view();
    json prompt_info();
    json set_state(const json& body);        // admin/manual governance/debug
    json history(int limit = 50);
    json hourly_reviews(int limit = 50);
    json requests(int limit = 50);
    json status();

    // Programmatic consumption hooks.
    json on_drink(int units, bool roleplay, const std::string& thread_id, const std::string& source);
    json on_tools(const json& tools, const std::string& doing, bool roleplay, const std::string& thread_id);
    json apply_time();  // sleep debt/quality + hourly buckets + hangover + vision restore
    json process_vision_requests();

    // Space-axis coupling helpers (read current state; never mutate).
    double bandwidth() const;
    int tacit_limit(bool high_power) const;
    int scaled_top_k(int base) const;
    int scaled_hops(int base, bool high_power = false) const;
    bool demand_high_quality(const std::string& text) const;

private:
    Database& db_;
    const Config& cfg_;
    EventLog& events_;
    ActionLedger& ledger_;
    ModelBridge* models_ = nullptr;

    json load_state() const;
    void write_state(const json& st, const std::string& reason);
    json apply_deltas(const json& deltas, const std::string& trigger, const std::string& actor,
                      const std::string& world_date, const std::string& hour_bucket,
                      const json& evidence, bool emit_event);
    json current_state_json();
    std::string world_now();
    std::string world_date_now();
    std::string world_hour_bucket();
    std::string current_hour_bucket() const;
    static std::string add_minutes(const std::string& dt, int minutes);
    static long long parse_bucket(const std::string& bucket);
    static std::string format_bucket(long long epoch);
    static std::string hour_of_bucket(const std::string& bucket);
    static std::string date_of_bucket(const std::string& bucket);
    json labels_of(const json& st) const;
    std::string expression_of(const json& st) const;
    std::string emit(const std::string& topic, const json& payload, const std::string& thread_id = "");
    void write_experience(const std::string& title, const std::string& content, const std::vector<std::string>& cues,
                          const std::string& trigger, bool success);
    json process_sleep_record(const json& sleep_last, json& st);
    json run_hourly_bucket(const std::string& bucket, json& st, double& debt);
};

}  // namespace galaxy
