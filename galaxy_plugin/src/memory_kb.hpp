#pragma once

#include "config.hpp"
#include "db.hpp"
#include "util.hpp"

#include <optional>
#include <string>
#include <vector>

namespace galaxy {

struct KbSearchOptions {
    int limit = 5;
    double min_score = 0.12;
    bool allow_roleplay = false;
    bool allow_cross_thread = true;
    bool use_vectors = true;
    int max_relation_hops = 1;
    std::string thread_id;
    // L4 soul-core relation prior (P3): relevant cards get a small additive boost,
    // never a hard filter and never a relevance bypass for unrelated queries.
    std::vector<std::string> core_cues;
    double core_boost = 0.08;
};

// Knowledge base for memory-maintenance v2 (P0/P2):
//  - structured knowledge cards (aliases / cues / cue relations / evidence / source)
//  - cue entity + relation graph (a KB index anchored to event/thread evidence;
//    the event log remains the single runtime cue spine)
//  - hybrid retrieval: cue/alias/relation + vector + char-ngram lexical + prior
//  - pluggable embedding: none | hash (deterministic offline n-gram) | local_openai
// Additive to the legacy `memory` table: `/api/memory*` keeps its old behavior.
class MemoryKb {
public:
    MemoryKb(Database& db, const Config& cfg);

    static std::string normalize_text(const std::string& s);
    static std::string compact_text(const std::string& s);
    static std::string normalize_cue(const std::string& s);

    // Write side. upsert returns {ok, card, action:"create|update", embedded,
    // embedding_model?, embedding_error?}; on validation/sensitive failure
    // {ok:false, error} and *err is set. Cards never store secrets.
    json upsert_card(const json& card, const std::string& actor = "manual", std::string* err = nullptr);
    std::optional<json> get_card(const std::string& id);
    json list_cards(const std::string& query, const std::string& status, const std::string& scope,
                    const std::string& thread_id, int limit, bool include_deprecated = false);
    json merge_cards(const std::string& target, const std::string& source, const std::string& actor = "kb_agent");
    json deprecate_card(const std::string& id, const std::string& actor = "user");
    json forget_card(const std::string& id, const std::string& actor = "user");
    json add_evidence(const std::string& id, const std::vector<std::string>& event_ids,
                      const std::string& actor = "kb_agent");
    json link_relation(const std::string& src, const std::string& dst, const std::string& relation,
                       double weight = 0.8, const json& evidence = json::array(),
                       const std::string& source = "kb_agent", const std::string& actor = "kb_agent");

    // Read side: cue+relation+vector+lexical hybrid retrieval.
    json search(const std::string& query, const std::vector<std::string>& extra_cues,
                const KbSearchOptions& opt = KbSearchOptions{});

    json status();
    json rebuild_embeddings(bool force = false);
    json backfill_from_memory(int limit = 500, bool apply = true, const std::string& actor = "backfill");

    // Embedding provider details (useful for tests / diagnostics).
    std::string active_embedding_model() const;
    bool embedding_enabled() const;
    std::vector<float> embed_text(const std::string& text, std::string* model = nullptr,
                                  std::string* err = nullptr) const;
    // Shared vector helpers for other mm owners (L2/L3 daily summaries, agent
    // experience, L4 core). Text-hash keyed: stale vectors are ignored on read.
    bool store_embedding_for(const std::string& owner_kind, const std::string& owner_id,
                             const std::vector<float>& vec, const std::string& text);
    std::optional<std::vector<float>> load_embedding_for(const std::string& owner_kind,
                                                         const std::string& owner_id,
                                                         const std::string& text);

private:
    Database& db_;
    const Config& cfg_;

    static uint64_t fnv1a64(const std::string& s);
    static std::vector<std::string> str_list(const json& v);
    std::string display_cue(const std::string& normalized) const;
    void ensure_entity(const std::string& raw, const std::string& kind = "concept");
    bool store_embedding(const std::string& owner_kind, const std::string& owner_id, const std::string& model,
                         const std::vector<float>& vec, const std::string& text_hash);
    std::optional<std::vector<float>> load_embedding(const std::string& owner_kind, const std::string& owner_id,
                                                     const std::string& model, const std::string& text_hash);
    bool link_relation_impl(const std::string& src, const std::string& dst, const std::string& relation,
                            double weight, const json& evidence, const std::string& source);
    std::string card_text(const json& card) const;
    void insert_audit(const std::string& card_id, const std::string& action, const json& before,
                      const json& after, const std::string& actor, const json& evidence);
    json row_to_card(const json& row) const;
    std::optional<json> find_card_by_canonical(const std::string& canonical);
};

}  // namespace galaxy
