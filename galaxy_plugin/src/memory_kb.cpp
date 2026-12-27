#include "memory_kb.hpp"

#include "events.hpp"
#include "memory.hpp"
#include "providers.hpp"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <limits>
#include <map>
#include <set>
#include <tuple>
#include <unordered_map>
#include <unordered_set>

namespace galaxy {

namespace {

const std::set<std::string>& punct_set() {
    static const std::set<std::string> p = {
        "，", "。", "！", "？", "、", "；", "：", ",", ".", "!", "?", ";", ":", " ",
        "\t", "\n", "\r", "\"", "'", "“", "”", "‘", "’", "「", "」", "『", "』",
        "《", "》", "（", "）", "(", ")", "[", "]", "{", "}", "—", "…", "~"};
    return p;
}

bool is_punct(const std::string& c) { return punct_set().count(c) > 0; }

int utf8_len_safe(const std::string& s) { return static_cast<int>(utf8_len(s)); }

std::vector<std::string> split_targets(const std::string& raw) {
    std::vector<std::string> out;
    std::string cur;
    for (const auto& c : utf8_chars(trim(raw))) {
        if (c == "/" || c == "／" || c == "、" || c == "," || c == "，") {
            if (!trim(cur).empty()) out.push_back(trim(cur));
            cur.clear();
        } else {
            cur += c;
        }
    }
    if (!trim(cur).empty()) out.push_back(trim(cur));
    return out;
}

double clamp01(double v) { return v < 0.0 ? 0.0 : (v > 1.0 ? 1.0 : v); }
double r3(double v) { return std::round(v * 1000.0) / 1000.0; }

std::unordered_set<std::string> gram_set(const std::string& text) {
    auto chars = utf8_chars(text);
    std::unordered_set<std::string> out;
    for (size_t i = 0; i + 1 < chars.size(); ++i) out.insert(chars[i] + chars[i + 1]);
    return out;
}

std::string hash_embed_text(const std::string& raw) {
    // Deterministic offline fallback embedding: hashed character bigrams/trigrams
    // + ASCII words into 256 signed buckets, L2 normalized. It is a lexical
    // similarity projection (not a trained semantic model); a real embedding
    // provider (local_openai) replaces it when configured.
    const int dim = 256;
    std::vector<double> v(static_cast<size_t>(dim), 0.0);
    auto add = [&](const std::string& gram, double w) {
        if (gram.empty()) return;
        uint64_t h = 1469598103934665603ULL;
        for (unsigned char c : gram) {
            h ^= static_cast<uint64_t>(c);
            h *= 1099511628211ULL;
        }
        int idx = static_cast<int>(h % static_cast<uint64_t>(dim));
        double sign = ((h >> 63) & 1ULL) ? -1.0 : 1.0;
        v[static_cast<size_t>(idx)] += sign * w;
    };
    auto chars = utf8_chars(MemoryKb::compact_text(raw));
    for (size_t i = 0; i < chars.size(); ++i) {
        add(chars[i], 0.35);
        if (i + 1 < chars.size()) add(chars[i] + chars[i + 1], 1.0);
        if (i + 2 < chars.size()) add(chars[i] + chars[i + 1] + chars[i + 2], 0.6);
    }
    // ASCII words (handle spaces from lowercased source text).
    {
        std::string low = to_lower_ascii(raw);
        std::string word;
        for (unsigned char c : low) {
            if (c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '_') {
                word.push_back(static_cast<char>(c));
            } else {
                if (word.size() >= 2) add("W:" + word, 1.2);
                word.clear();
            }
        }
        if (word.size() >= 2) add("W:" + word, 1.2);
    }
    double norm = 0.0;
    for (double x : v) norm += x * x;
    norm = std::sqrt(norm);
    std::vector<float> out(static_cast<size_t>(dim), 0.0f);
    if (norm <= 1e-12) return std::string(out.size() * sizeof(float), '\0');
    for (size_t i = 0; i < v.size(); ++i) out[i] = static_cast<float>(v[i] / norm);
    return std::string(reinterpret_cast<const char*>(out.data()), out.size() * sizeof(float));
}

std::string pack_vec(const std::vector<float>& v) {
    return std::string(reinterpret_cast<const char*>(v.data()), v.size() * sizeof(float));
}

std::vector<float> unpack_vec(const std::string& raw, int dim) {
    std::vector<float> out;
    if (dim <= 0 || raw.size() != static_cast<size_t>(dim) * sizeof(float)) return out;
    out.resize(static_cast<size_t>(dim));
    std::memcpy(out.data(), raw.data(), raw.size());
    return out;
}

double cosine(const std::vector<float>& a, const std::vector<float>& b) {
    if (a.empty() || a.size() != b.size()) return 0.0;
    double dot = 0.0, na = 0.0, nb = 0.0;
    for (size_t i = 0; i < a.size(); ++i) {
        dot += static_cast<double>(a[i]) * static_cast<double>(b[i]);
        na += static_cast<double>(a[i]) * static_cast<double>(a[i]);
        nb += static_cast<double>(b[i]) * static_cast<double>(b[i]);
    }
    if (na <= 1e-12 || nb <= 1e-12) return 0.0;
    double c = dot / (std::sqrt(na) * std::sqrt(nb));
    return c < 0.0 ? 0.0 : (c > 1.0 ? 1.0 : c);
}

}  // namespace

MemoryKb::MemoryKb(Database& db, const Config& cfg) : db_(db), cfg_(cfg) {}

uint64_t MemoryKb::fnv1a64(const std::string& s) {
    uint64_t h = 1469598103934665603ULL;
    for (unsigned char c : s) {
        h ^= static_cast<uint64_t>(c);
        h *= 1099511628211ULL;
    }
    return h;
}

std::string MemoryKb::normalize_text(const std::string& s) {
    auto chars = utf8_chars(trim(s));
    std::string out;
    bool pending_space = false;
    for (const auto& c : chars) {
        if (c == " " || c == "\t" || c == "\n" || c == "\r") {
            pending_space = !out.empty();
            continue;
        }
        if (pending_space) {
            out += " ";
            pending_space = false;
        }
        out += to_lower_ascii(c);
    }
    return trim(out);
}

std::string MemoryKb::compact_text(const std::string& s) {
    std::string out;
    for (const auto& c : utf8_chars(trim(s))) {
        if (is_punct(c)) continue;
        out += to_lower_ascii(c);
    }
    return out;
}

std::string MemoryKb::normalize_cue(const std::string& s) { return compact_text(s); }

std::vector<std::string> MemoryKb::str_list(const json& v) {
    std::vector<std::string> out;
    std::set<std::string> seen;
    auto add = [&](const std::string& raw) {
        std::string s = trim(raw);
        if (s.empty()) return;
        std::string k = compact_text(s);
        if (k.empty() || seen.count(k)) return;
        seen.insert(k);
        out.push_back(s);
    };
    if (v.is_array()) {
        for (const auto& x : v) {
            if (x.is_string()) add(x.get<std::string>());
        }
    } else if (v.is_string()) {
        add(v.get<std::string>());
    }
    return out;
}

std::string MemoryKb::display_cue(const std::string& normalized) const {
    auto row = db_.one("SELECT canonical FROM mm_cue_entities WHERE id=?", json::array({normalized}));
    return row ? jstr(*row, "canonical", normalized) : normalized;
}

std::string MemoryKb::active_embedding_model() const {
    std::string p = to_lower_ascii(trim(cfg_.embed_provider));
    if (p == "hash") return "hash-ngram-256";
    if (p == "local_openai") return cfg_.embed_model.empty() ? "local-embedding" : cfg_.embed_model;
    return "";
}

bool MemoryKb::embedding_enabled() const { return cfg_.kb_vectors && !active_embedding_model().empty(); }

std::vector<float> MemoryKb::embed_text(const std::string& text, std::string* model, std::string* err) const {
    if (model) *model = active_embedding_model();
    if (err) err->clear();
    std::string p = to_lower_ascii(trim(cfg_.embed_provider));
    if (!cfg_.kb_vectors || p.empty() || p == "none") {
        if (err) *err = "embedding disabled";
        return {};
    }
    std::string txt = trim(text);
    if (txt.empty()) {
        if (err) *err = "empty text";
        return {};
    }
    if (p == "hash") {
        std::string raw = hash_embed_text(txt);
        int dim = static_cast<int>(raw.size() / sizeof(float));
        return unpack_vec(raw, dim);
    }
    if (p == "local_openai") {
        std::string base = trim(cfg_.embed_base_url);
        while (!base.empty() && base.back() == '/') base.pop_back();
        if (base.empty()) {
            if (err) *err = "embed_base_url is empty";
            return {};
        }
        std::string url = base + "/embeddings";
        json payload = {{"model", cfg_.embed_model}, {"input", txt}};
        std::map<std::string, std::string> headers = {{"Content-Type", "application/json"}};
        if (!cfg_.embed_api_key.empty()) headers["Authorization"] = "Bearer " + cfg_.embed_api_key;
        HttpResult hr = http_request("POST", url, jdump(payload), headers, cfg_.embed_timeout);
        if (hr.status < 200 || hr.status >= 300) {
            if (err) *err = hr.error.empty() ? ("HTTP " + std::to_string(hr.status)) : hr.error;
            return {};
        }
        json j = jload(hr.body, json::object());
        if (!j.is_object() || !j.contains("data") || !j["data"].is_array() || j["data"].empty() ||
            !j["data"][0].is_object() || !j["data"][0].contains("embedding") || !j["data"][0]["embedding"].is_array()) {
            if (err) *err = "invalid embedding response";
            return {};
        }
        std::vector<float> out;
        for (const auto& x : j["data"][0]["embedding"]) {
            if (!x.is_number()) {
                if (err) *err = "non-numeric embedding value";
                return {};
            }
            out.push_back(static_cast<float>(x.get<double>()));
        }
        if (out.empty()) {
            if (err) *err = "empty embedding";
            return {};
        }
        return out;
    }
    if (err) *err = "unknown embedding provider: " + p;
    return {};
}

bool MemoryKb::store_embedding(const std::string& owner_kind, const std::string& owner_id,
                               const std::string& model, const std::vector<float>& vec,
                               const std::string& text_hash) {
    if (vec.empty() || model.empty()) return false;
    double norm = 0.0;
    for (float x : vec) norm += static_cast<double>(x) * static_cast<double>(x);
    norm = std::sqrt(norm);
    std::string blob = pack_vec(vec);
    std::string now = now_iso();
    db_.exec("INSERT INTO mm_embeddings(owner_kind,owner_id,model,dim,vec,norm,text_hash,created_at,updated_at) "
             "VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(owner_kind,owner_id,model) DO UPDATE SET "
             "dim=excluded.dim,vec=excluded.vec,norm=excluded.norm,text_hash=excluded.text_hash,updated_at=excluded.updated_at",
             json::array({owner_kind, owner_id, model, static_cast<int>(vec.size()), blob, norm, text_hash, now, now}));
    return true;
}

std::optional<std::vector<float>> MemoryKb::load_embedding(const std::string& owner_kind, const std::string& owner_id,
                                                           const std::string& model, const std::string& text_hash) {
    auto row = db_.one("SELECT dim, vec, text_hash FROM mm_embeddings WHERE owner_kind=? AND owner_id=? AND model=?",
                       json::array({owner_kind, owner_id, model}));
    if (!row) return std::nullopt;
    if (!text_hash.empty() && jstr(*row, "text_hash", "") != text_hash) return std::nullopt;
    int dim = jint(*row, "dim", 0);
    const json& v = (*row)["vec"];
    if (!v.is_string()) return std::nullopt;
    std::vector<float> out = unpack_vec(v.get<std::string>(), dim);
    if (out.empty()) return std::nullopt;
    return out;
}

bool MemoryKb::store_embedding_for(const std::string& owner_kind, const std::string& owner_id,
                                   const std::vector<float>& vec, const std::string& text) {
    if (!embedding_enabled() || vec.empty() || owner_id.empty()) return false;
    return store_embedding(owner_kind, owner_id, active_embedding_model(), vec, sha256_hex(text));
}

std::optional<std::vector<float>> MemoryKb::load_embedding_for(const std::string& owner_kind,
                                                               const std::string& owner_id,
                                                               const std::string& text) {
    if (!embedding_enabled() || owner_id.empty()) return std::nullopt;
    std::string model = active_embedding_model();
    if (model.empty()) return std::nullopt;
    return load_embedding(owner_kind, owner_id, model, sha256_hex(text));
}

std::string MemoryKb::card_text(const json& card) const {
    std::string out = jstr(card, "canonical", "");
    for (const auto& k : {"aliases", "cues", "related_cues"}) {
        for (const auto& s : str_list(card.value(k, json::array()))) out += " " + s;
    }
    for (const auto& k : {"context", "explanation", "gist", "detail"}) {
        std::string s = jstr(card, k, "");
        if (!s.empty()) out += " " + s;
    }
    return out;
}

json MemoryKb::row_to_card(const json& row) const {
    json c = row;
    auto parse_arr = [&](const char* src, const char* dst) {
        json v = jload(jstr(c, src, "[]"), json::array());
        c.erase(src);
        if (!v.is_array()) v = json::array();
        c[dst] = v;
    };
    parse_arr("aliases_json", "aliases");
    parse_arr("cues_json", "cues");
    parse_arr("related_cues_json", "related_cues");
    parse_arr("relations_json", "relations");
    parse_arr("examples_json", "examples");
    parse_arr("evidence_event_ids_json", "evidence_event_ids");
    parse_arr("key_memory_ids_json", "key_memory_ids");
    c["roleplay"] = jbool(c, "roleplay", false);
    return c;
}

void MemoryKb::ensure_entity(const std::string& raw, const std::string& kind) {
    std::string display = trim(raw);
    std::string id = normalize_cue(display);
    if (id.empty()) return;
    std::string now = now_iso();
    auto row = db_.one("SELECT * FROM mm_cue_entities WHERE id=?", json::array({id}));
    if (!row) {
        json aliases = json::array({display});
        db_.exec("INSERT INTO mm_cue_entities(id,canonical,normalized,aliases_json,kind,sensitivity,status,created_at,updated_at) "
                 "VALUES(?,?,?,?,?,?,?,?,?)",
                 json::array({id, display, id, jdump(aliases), kind.empty() ? "concept" : kind,
                              "normal", "active", now, now}));
    } else {
        // Keep the first canonical label; remember alternative spellings as aliases.
        json aliases = jload(jstr(*row, "aliases_json", "[]"), json::array());
        if (!aliases.is_array()) aliases = json::array();
        bool has = false;
        for (const auto& a : aliases) if (a.is_string() && compact_text(a.get<std::string>()) == id) has = true;
        if (!has) {
            aliases.push_back(display);
            db_.exec("UPDATE mm_cue_entities SET aliases_json=?, updated_at=? WHERE id=?",
                     json::array({jdump(aliases), now, id}));
        }
    }
}

bool MemoryKb::link_relation_impl(const std::string& src, const std::string& dst, const std::string& relation,
                                  double weight, const json& evidence, const std::string& source) {
    std::string sid = normalize_cue(src);
    std::string did = normalize_cue(dst);
    if (sid.empty() || did.empty() || sid == did) return false;
    ensure_entity(trim(src), "concept");
    ensure_entity(trim(dst), "concept");
    std::string rel = trim(relation);
    if (rel.empty()) rel = "related";
    std::string now = now_iso();
    json ev = evidence.is_array() ? evidence : json::array();
    db_.exec("INSERT INTO mm_cue_relations(src_cue,dst_cue,relation,weight,evidence_json,source,status,created_at,updated_at) "
             "VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(src_cue,dst_cue,relation) DO UPDATE SET "
             "weight=excluded.weight,evidence_json=excluded.evidence_json,source=excluded.source,status='active',updated_at=excluded.updated_at",
             json::array({sid, did, rel, clamp01(weight), jdump(ev), source.empty() ? "kb_agent" : source, "active", now, now}));
    return true;
}

void MemoryKb::insert_audit(const std::string& card_id, const std::string& action, const json& before,
                            const json& after, const std::string& actor, const json& evidence) {
    db_.exec("INSERT INTO mm_card_audit(id,card_id,action,before_json,after_json,actor,run_id,evidence_json,created_at) "
             "VALUES(?,?,?,?,?,?,?,?,?)",
             json::array({new_id("kba"), card_id, action, jdump(before.is_object() ? before : json::object()),
                          jdump(after.is_object() ? after : json::object()), actor.empty() ? "system" : actor,
                          json(nullptr), jdump(evidence.is_array() ? evidence : json::array()), now_iso()}));
}

std::optional<json> MemoryKb::find_card_by_canonical(const std::string& canonical) {
    std::string target = compact_text(canonical);
    if (target.empty()) return std::nullopt;
    auto rows = db_.query("SELECT * FROM mm_knowledge_cards WHERE status='active' ORDER BY rowid DESC LIMIT 2000");
    for (const auto& r : rows) {
        if (compact_text(jstr(r, "canonical", "")) == target) return row_to_card(r);
    }
    return std::nullopt;
}

std::optional<json> MemoryKb::get_card(const std::string& id) {
    auto row = db_.one("SELECT * FROM mm_knowledge_cards WHERE id=?", json::array({trim(id)}));
    if (!row) return std::nullopt;
    return row_to_card(*row);
}

json MemoryKb::upsert_card(const json& raw, const std::string& actor, std::string* errp) {
    auto fail = [&](const std::string& msg) -> json {
        if (errp) *errp = msg;
        return json{{"ok", false}, {"error", msg}};
    };
    if (!raw.is_object()) return fail("card must be an object");
    json c = raw;

    std::string id = trim(jstr(c, "id", ""));
    std::optional<json> existing;
    if (!id.empty()) existing = get_card(id);
    std::string canonical = trim(jstr(c, "canonical", ""));
    if (canonical.empty() && existing) canonical = jstr(*existing, "canonical", "");
    if (canonical.empty()) canonical = trim(jstr(c, "gist", ""));
    if (canonical.empty()) return fail("canonical is required");
    if (canonical.size() > 300) return fail("canonical is too long (max 300 bytes)");
    if (existing && jstr(*existing, "status", "") == "merged") {
        // Writing to a merged card redirects to its merge target.
        std::string tgt = jstr(*existing, "merged_into", "");
        if (!tgt.empty()) {
            auto trow = get_card(tgt);
            if (trow) {
                existing = trow;
                id = tgt;
            }
        }
    }
    if (id.empty()) {
        auto found = find_card_by_canonical(canonical);
        if (found) {
            existing = found;
            id = jstr(*existing, "id", "");
        } else {
            id = new_id("kn");
        }
    }
    const bool is_update = existing.has_value() && !jstr(*existing, "id", "").empty() && get_card(id).has_value();

    // Backfill fields from existing card where the patch omits them.
    auto pick_str = [&](const char* key, const std::string& def) -> std::string {
        if (c.contains(key) && c[key].is_string()) return trim(c[key].get<std::string>());
        if (existing && existing->contains(key)) {
            const auto& v = (*existing)[key];
            if (v.is_string()) return v.get<std::string>();
        }
        return def;
    };
    auto pick_num = [&](const char* key, double def) -> double {
        if (c.contains(key) && c[key].is_number()) return c[key].get<double>();
        if (existing && existing->contains(key) && (*existing)[key].is_number()) return (*existing)[key].get<double>();
        return def;
    };
    auto pick_arr = [&](const char* key) -> std::vector<std::string> {
        if (c.contains(key)) return str_list(c[key]);
        if (existing && existing->contains(key)) return str_list((*existing)[key]);
        return {};
    };
    auto pick_bool = [&](const char* key, bool def) -> bool {
        if (c.contains(key) && c[key].is_boolean()) return c[key].get<bool>();
        if (existing && existing->contains(key) && (*existing)[key].is_boolean()) return (*existing)[key].get<bool>();
        return def;
    };

    std::string kind = pick_str("kind", "knowledge");
    if (kind != "knowledge" && kind != "fact" && kind != "preference" && kind != "episode") kind = "knowledge";
    std::string gist = pick_str("gist", canonical);
    if (gist.empty()) gist = canonical;
    std::string detail = pick_str("detail", "");
    std::string explanation = pick_str("explanation", detail.empty() ? gist : detail);
    std::string context = pick_str("context", "");
    std::vector<std::string> aliases = pick_arr("aliases");
    std::vector<std::string> cues = pick_arr("cues");
    std::vector<std::string> related = pick_arr("related_cues");
    std::vector<std::string> examples = pick_arr("examples");
    std::vector<std::string> evidence_ids = pick_arr("evidence_event_ids");
    std::string source = pick_str("source", "conversation");
    std::string epistemic = pick_str("epistemic", "inferred");
    if (epistemic != "user_said" && epistemic != "inferred" && epistemic != "observed") epistemic = "inferred";
    std::string sensitivity = pick_str("sensitivity", "normal");
    if (sensitivity != "normal" && sensitivity != "politics" && sensitivity != "adult") sensitivity = "normal";
    std::string status = pick_str("status", "active");
    if (status != "active" && status != "deprecated" && status != "merged") status = "active";
    std::string scope = pick_str("scope", "global");
    if (scope != "global" && scope != "thread") scope = "global";
    std::string thread_id = pick_str("thread_id", "");
    if (scope == "global") thread_id.clear();
    if (scope == "thread" && thread_id.empty()) scope = "global";
    double confidence = clamp01(pick_num("confidence", 0.6));
    double importance = clamp01(pick_num("importance", 0.5));
    bool roleplay = pick_bool("roleplay", false);
    if (is_sensitive_text(canonical + " " + gist + " " + detail + " " + explanation)) {
        return fail("refusing to store sensitive content");
    }

    // Relations: [{type/relation, target, weight, note}] or strings.
    json relations_in = c.contains("relations") ? c["relations"] : (existing ? existing->value("relations", json::array()) : json::array());
    if (!relations_in.is_array()) relations_in = json::array();
    json relations_norm = json::array();
    std::vector<std::tuple<std::string, std::string, std::string, double>> rel_edges;
    std::string cn = normalize_cue(canonical);
    for (const auto& r : relations_in) {
        std::string type, target, note;
        double weight = 0.8;
        if (r.is_string()) {
            target = r.get<std::string>();
        } else if (r.is_object()) {
            type = jstr(r, "type", jstr(r, "relation", "related"));
            target = jstr(r, "target", "");
            note = jstr(r, "note", "");
            weight = clamp01(jnum(r, "weight", 0.8));
        }
        if (trim(type).empty()) type = "related";
        for (const auto& one : split_targets(target)) {
            std::string tn = normalize_cue(one);
            if (tn.empty() || tn == cn) continue;
            relations_norm.push_back({{"type", trim(type)}, {"target", trim(one)}, {"weight", weight},
                                      {"note", utf8_truncate(note, 160)}});
            rel_edges.push_back({cn, tn, trim(type), weight});
        }
    }

    std::string now = now_iso();
    json before = existing ? *existing : json::object();
    std::string created_at = is_update ? jstr(*existing, "created_at", now) : now;
    int version = is_update ? jint(*existing, "version", 1) + 1 : 1;

    auto write_json = [&](const char* key, const json& v) -> json { return c.contains(key) || !is_update ? json(v) : json(nullptr); };
    (void)write_json;
    std::string aliases_s = jdump(json(aliases));
    std::string cues_s = jdump(json(cues));
    std::string related_s = jdump(json(related));
    std::string relations_s = jdump(relations_norm);
    std::string examples_s = jdump(json(examples));
    std::string evidence_s = jdump(json(evidence_ids));
    if (is_update) {
        db_.exec("UPDATE mm_knowledge_cards SET kind=?,canonical=?,aliases_json=?,cues_json=?,related_cues_json=?,"
                 "relations_json=?,context=?,explanation=?,examples_json=?,gist=?,detail=?,source=?,epistemic=?,"
                 "confidence=?,sensitivity=?,status=?,scope=?,thread_id=?,roleplay=?,evidence_event_ids_json=?,"
                 "importance=?,updated_at=?,version=? WHERE id=?",
                 json::array({kind, canonical, aliases_s, cues_s, related_s, relations_s, context, explanation,
                              examples_s, gist, detail, source, epistemic, confidence, sensitivity, status, scope,
                              thread_id.empty() ? json(nullptr) : json(thread_id), roleplay ? 1 : 0, evidence_s,
                              importance, now, version, id}));
    } else {
        db_.exec("INSERT INTO mm_knowledge_cards(id,kind,canonical,aliases_json,cues_json,related_cues_json,"
                 "relations_json,context,explanation,examples_json,gist,detail,source,epistemic,confidence,sensitivity,"
                 "status,scope,thread_id,roleplay,evidence_event_ids_json,importance,created_at,updated_at,version) "
                 "VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                 json::array({id, kind, canonical, aliases_s, cues_s, related_s, relations_s, context, explanation,
                              examples_s, gist, detail, source, epistemic, confidence, sensitivity, status, scope,
                              thread_id.empty() ? json(nullptr) : json(thread_id), roleplay ? 1 : 0, evidence_s,
                              importance, created_at, now, version}));
    }

    // Cue entities + card<->cue index.
    ensure_entity(canonical, kind == "knowledge" ? "meme" : "concept");
    for (const auto& a : aliases) ensure_entity(a, "alias");
    for (const auto& cue : cues) ensure_entity(cue, "concept");
    for (const auto& cue : related) ensure_entity(cue, "concept");
    std::set<std::string> linked;
    db_.exec("DELETE FROM mm_card_cues WHERE card_id=?", json::array({id}));
    auto link_cue = [&](const std::string& display, double weight, const std::string& role) {
        std::string n = normalize_cue(display);
        if (n.empty() || linked.count(n)) return;
        linked.insert(n);
        db_.exec("INSERT OR REPLACE INTO mm_card_cues(card_id,cue_id,weight,role,source,created_at) VALUES(?,?,?,?,?,?)",
                 json::array({id, n, clamp01(weight), role, "card", now}));
    };
    link_cue(canonical, 1.0, "alias");
    for (const auto& a : aliases) link_cue(a, 1.0, "alias");
    for (const auto& cue : cues) link_cue(cue, 0.85, "trigger");
    for (const auto& cue : related) link_cue(cue, 0.65, "related");
    for (const auto& [s, d, rel_type, w] : rel_edges) {
        link_relation_impl(s, d, rel_type, w, evidence_ids, "card:" + id);
    }

    // Embedding (optional; failure keeps the card usable via cue/lexical retrieval).
    bool embedded = false;
    std::string emodel = active_embedding_model();
    std::string eerr;
    if (embedding_enabled()) {
        std::string text = card_text(get_card(id).value_or(json::object()));
        std::vector<float> vec = embed_text(text, &emodel, &eerr);
        if (!vec.empty()) embedded = store_embedding("card", id, emodel, vec, sha256_hex(text));
    }

    json card = get_card(id).value_or(json::object());
    insert_audit(id, is_update ? "update" : "create", before, card, actor, evidence_ids);
    json out = {{"ok", true}, {"card", card}, {"action", is_update ? "update" : "create"},
                {"embedded", embedded}, {"embedding_model", embedded ? emodel : ""}};
    if (!embedded && !eerr.empty()) out["embedding_error"] = eerr;
    return out;
}

json MemoryKb::list_cards(const std::string& query, const std::string& status, const std::string& scope,
                          const std::string& thread_id, int limit, bool include_deprecated) {
    if (limit <= 0) limit = 50;
    if (limit > 500) limit = 500;
    std::string sql = "SELECT * FROM mm_knowledge_cards WHERE 1=1";
    json params = json::array();
    if (!status.empty()) {
        sql += " AND status=?";
        params.push_back(status);
    } else if (!include_deprecated) {
        sql += " AND status='active'";
    }
    if (!scope.empty()) {
        sql += " AND scope=?";
        params.push_back(scope);
    }
    if (!thread_id.empty()) {
        sql += " AND (thread_id=? OR thread_id IS NULL OR scope='global')";
        params.push_back(thread_id);
    }
    std::string q = trim(query);
    if (!q.empty()) {
        sql += " AND (canonical LIKE ? OR gist LIKE ? OR detail LIKE ? OR explanation LIKE ? OR aliases_json LIKE ? OR cues_json LIKE ?)";
        std::string like = "%" + q + "%";
        for (int i = 0; i < 6; ++i) params.push_back(like);
    }
    sql += " ORDER BY updated_at DESC, rowid DESC LIMIT ?";
    params.push_back(limit);
    auto rows = db_.query(sql, params);
    json items = json::array();
    for (const auto& r : rows) items.push_back(row_to_card(r));
    return json{{"ok", true}, {"items", items}, {"count", items.size()}, {"limit", limit}};
}

json MemoryKb::merge_cards(const std::string& target, const std::string& source, const std::string& actor) {
    if (target == source) return json{{"ok", false}, {"error", "target and source must differ"}};
    auto trow = get_card(target);
    auto srow = get_card(source);
    if (!trow) return json{{"ok", false}, {"error", "target card not found"}};
    if (!srow) return json{{"ok", false}, {"error", "source card not found"}};
    if (jstr(*srow, "status", "") == "merged") return json{{"ok", false}, {"error", "source card already merged"}};
    json merged = *trow;
    auto append = [&](const char* key, const std::vector<std::string>& more) {
        std::vector<std::string> all = str_list(merged.value(key, json::array()));
        for (const auto& s : more) all.push_back(s);
        // dedupe by compact form
        std::vector<std::string> dedup;
        std::set<std::string> seen;
        for (const auto& s : all) {
            std::string k = compact_text(s);
            if (k.empty() || seen.count(k)) continue;
            seen.insert(k);
            dedup.push_back(s);
        }
        merged[key] = json(dedup);
    };
    append("aliases", str_list(json::array({jstr(*srow, "canonical", "")})));
    append("aliases", str_list(srow->value("aliases", json::array())));
    append("cues", str_list(srow->value("cues", json::array())));
    append("related_cues", str_list(srow->value("related_cues", json::array())));
    append("evidence_event_ids", str_list(srow->value("evidence_event_ids", json::array())));
    {
        json rels = merged.value("relations", json::array());
        if (!rels.is_array()) rels = json::array();
        json srels = srow->value("relations", json::array());
        if (srels.is_array()) for (const auto& r : srels) rels.push_back(r);
        merged["relations"] = rels;
    }
    merged["importance"] = std::max(jnum(merged, "importance", 0.5), jnum(*srow, "importance", 0.5));
    merged["confidence"] = std::max(jnum(merged, "confidence", 0.6), jnum(*srow, "confidence", 0.6));
    if (jstr(merged, "explanation", "").empty()) merged["explanation"] = jstr(*srow, "explanation", "");
    if (jstr(merged, "context", "").empty()) merged["context"] = jstr(*srow, "context", "");
    merged.erase("id");
    merged["id"] = target;
    std::string err;
    json up = upsert_card(merged, actor, &err);
    if (!jbool(up, "ok", false)) return up;
    std::string now = now_iso();
    db_.exec("UPDATE mm_knowledge_cards SET status='merged', merged_into=?, updated_at=? WHERE id=?",
             json::array({target, now, source}));
    db_.exec("DELETE FROM mm_embeddings WHERE owner_kind='card' AND owner_id=?", json::array({source}));
    insert_audit(source, "merge", *srow, json{{"id", source}, {"merged_into", target}}, actor,
                 srow->value("evidence_event_ids", json::array()));
    return json{{"ok", true}, {"target", up.value("card", json::object())}, {"source_id", source},
                {"merged_into", target}, {"embedded", up.value("embedded", false)}};
}

json MemoryKb::deprecate_card(const std::string& id, const std::string& actor) {
    auto row = get_card(id);
    if (!row) return json{{"ok", false}, {"error", "card not found"}};
    std::string now = now_iso();
    db_.exec("UPDATE mm_knowledge_cards SET status='deprecated', updated_at=?, version=version+1 WHERE id=?",
             json::array({now, trim(id)}));
    insert_audit(trim(id), "deprecate", *row, get_card(id).value_or(json::object()), actor,
                 row->value("evidence_event_ids", json::array()));
    return json{{"ok", true}, {"id", trim(id)}, {"status", "deprecated"}};
}

json MemoryKb::forget_card(const std::string& id, const std::string& actor) {
    auto row = get_card(id);
    if (!row) return json{{"ok", false}, {"error", "card not found"}};
    std::string cid = trim(id);
    int64_t emb = db_.scalar_int("SELECT COUNT(*) AS n FROM mm_embeddings WHERE owner_kind='card' AND owner_id=?", json::array({cid}));
    int64_t ccs = db_.scalar_int("SELECT COUNT(*) AS n FROM mm_card_cues WHERE card_id=?", json::array({cid}));
    db_.exec("DELETE FROM mm_card_cues WHERE card_id=?", json::array({cid}));
    db_.exec("DELETE FROM mm_embeddings WHERE owner_kind='card' AND owner_id=?", json::array({cid}));
    db_.exec("DELETE FROM mm_knowledge_cards WHERE id=?", json::array({cid}));
    // Audit keeps only the fact of deletion, not the deleted content.
    insert_audit(cid, "delete", json{{"id", cid}}, json{{"deleted", true}}, actor, json::array());
    return json{{"ok", true}, {"id", cid}, {"deleted", true}, {"removed_embeddings", emb}, {"removed_cues", ccs}};
}

json MemoryKb::add_evidence(const std::string& id, const std::vector<std::string>& event_ids, const std::string& actor) {
    auto row = get_card(id);
    if (!row) return json{{"ok", false}, {"error", "card not found"}};
    json c = *row;
    std::vector<std::string> ev = str_list(c.value("evidence_event_ids", json::array()));
    for (const auto& e : event_ids) ev.push_back(e);
    c["evidence_event_ids"] = json(ev);
    std::string err;
    return upsert_card(c, actor, &err);
}

json MemoryKb::link_relation(const std::string& src, const std::string& dst, const std::string& relation,
                             double weight, const json& evidence, const std::string& source, const std::string& actor) {
    (void)actor;
    if (!link_relation_impl(src, dst, relation, weight, evidence, source)) {
        return json{{"ok", false}, {"error", "invalid relation (src/dst empty or equal)"}};
    }
    std::string sid = normalize_cue(src);
    std::string did = normalize_cue(dst);
    std::string rel = trim(relation).empty() ? "related" : trim(relation);
    return json{{"ok", true}, {"relation", {{"src", display_cue(sid)}, {"src_norm", sid},
                                           {"dst", display_cue(did)}, {"dst_norm", did},
                                           {"relation", rel}, {"weight", clamp01(weight)},
                                           {"source", source.empty() ? "kb_agent" : source}}}};
}

json MemoryKb::status() {
    json out = {{"ok", true},
                {"flags", {{"memory_maintenance", cfg_.memory_maintenance}, {"kb_hybrid", cfg_.kb_hybrid},
                           {"kb_vectors", cfg_.kb_vectors}, {"embed_provider", cfg_.embed_provider}}},
                {"embedding", {{"enabled", embedding_enabled()}, {"provider", cfg_.embed_provider},
                               {"model", active_embedding_model()},
                               {"base_url", cfg_.embed_provider == "local_openai" ? json(cfg_.embed_base_url) : json(nullptr)}}}};
    auto cnt = [&](const std::string& sql) { return db_.scalar_int(sql); };
    out["counts"] = {{"cards_active", cnt("SELECT COUNT(*) AS n FROM mm_knowledge_cards WHERE status='active'")},
                     {"cards_total", cnt("SELECT COUNT(*) AS n FROM mm_knowledge_cards")},
                     {"cards_deprecated", cnt("SELECT COUNT(*) AS n FROM mm_knowledge_cards WHERE status='deprecated'")},
                     {"cards_merged", cnt("SELECT COUNT(*) AS n FROM mm_knowledge_cards WHERE status='merged'")},
                     {"cue_entities", cnt("SELECT COUNT(*) AS n FROM mm_cue_entities WHERE status='active'")},
                     {"cue_relations", cnt("SELECT COUNT(*) AS n FROM mm_cue_relations WHERE status='active'")},
                     {"card_cues", cnt("SELECT COUNT(*) AS n FROM mm_card_cues")},
                     {"embeddings", cnt("SELECT COUNT(*) AS n FROM mm_embeddings WHERE owner_kind='card'")}};
    return out;
}

json MemoryKb::rebuild_embeddings(bool force) {
    (void)force;
    if (!embedding_enabled()) return json{{"ok", false}, {"error", "embedding disabled (requires kb_vectors=true and embed_provider != none)"}};
    std::string model = active_embedding_model();
    auto rows = db_.query("SELECT * FROM mm_knowledge_cards WHERE status='active' ORDER BY rowid");
    int ok = 0, failed = 0;
    json errors = json::array();
    for (const auto& r : rows) {
        json card = row_to_card(r);
        std::string id = jstr(card, "id", "");
        std::string text = card_text(card);
        std::string eerr;
        std::vector<float> vec = embed_text(text, nullptr, &eerr);
        if (vec.empty() || !store_embedding("card", id, model, vec, sha256_hex(text))) {
            ++failed;
            if (errors.size() < 10) errors.push_back({{"card_id", id}, {"error", eerr.empty() ? "empty vector" : eerr}});
        } else {
            ++ok;
        }
    }
    return json{{"ok", true}, {"model", model}, {"total", rows.size()}, {"embedded", ok}, {"failed", failed}, {"errors", errors}};
}

json MemoryKb::backfill_from_memory(int limit, bool apply, const std::string& actor) {
    if (limit <= 0) limit = 200;
    if (limit > 2000) limit = 2000;
    auto mems = db_.query("SELECT * FROM memory WHERE status='active' AND tombstone=0 ORDER BY rowid DESC LIMIT ?",
                          json::array({limit}));
    auto existing_rows = db_.query("SELECT canonical FROM mm_knowledge_cards WHERE status IN ('active','deprecated')");
    std::set<std::string> existing;
    for (const auto& r : existing_rows) existing.insert(compact_text(jstr(r, "canonical", "")));
    json preview = json::array();
    int created = 0, skipped_existing = 0, skipped_sensitive = 0, skipped_roleplay = 0, failed = 0;
    for (const auto& m : mems) {
        if (jbool(m, "roleplay", false) || jbool(jload(jstr(m, "metadata_json", "{}"), json::object()), "roleplay", false)) {
            ++skipped_roleplay;
            continue;
        }
        std::string gist = trim(jstr(m, "gist", ""));
        std::string detail = trim(jstr(m, "detail", ""));
        if (gist.empty() || is_sensitive_text(gist + " " + detail)) {
            ++skipped_sensitive;
            continue;
        }
        std::string canonical = utf8_truncate(gist, 120);
        std::string ck = compact_text(canonical);
        if (existing.count(ck)) {
            ++skipped_existing;
            continue;
        }
        std::string mk = jstr(m, "kind", "episode");
        std::string ck2 = mk == "claim" ? "fact" : (mk == "preference" ? "preference" : (mk == "episode" ? "episode" : "knowledge"));
        json cues = jload(jstr(m, "cues_json", "[]"), json::array());
        json card = {{"kind", ck2}, {"canonical", canonical}, {"aliases", json::array()},
                     {"cues", cues}, {"related_cues", json::array()},
                     {"context", ""}, {"explanation", utf8_truncate(detail.empty() ? gist : detail, 600)},
                     {"gist", utf8_truncate(gist, 400)}, {"detail", utf8_truncate(detail, 1000)},
                     {"source", "legacy_memory"}, {"epistemic", jstr(m, "epistemic", "user_said")},
                     {"confidence", 0.7}, {"sensitivity", "normal"}, {"status", "active"},
                     {"scope", jstr(m, "thread_id", "").empty() ? "global" : "thread"},
                     {"thread_id", jstr(m, "thread_id", "")}, {"roleplay", false},
                     {"evidence_event_ids", json::array()}, {"importance", 0.5}};
        if (!apply) {
            preview.push_back({{"canonical", canonical}, {"kind", ck2}, {"cues", cues},
                               {"source_memory_id", jstr(m, "id", "")}, {"thread_id", jstr(m, "thread_id", "")}});
            continue;
        }
        std::string err;
        json r = upsert_card(card, actor, &err);
        if (jbool(r, "ok", false)) {
            ++created;
            existing.insert(ck);
        } else {
            ++failed;
        }
    }
    json out = {{"ok", true}, {"apply", apply}, {"scanned", mems.size()}, {"created", created},
                {"skipped_existing", skipped_existing}, {"skipped_sensitive", skipped_sensitive},
                {"skipped_roleplay", skipped_roleplay}, {"failed", failed}};
    if (!apply) out["items"] = preview;
    return out;
}

json MemoryKb::search(const std::string& raw_query, const std::vector<std::string>& extra_cues,
                      const KbSearchOptions& opt) {
    int limit = opt.limit <= 0 ? 5 : (opt.limit > 50 ? 50 : opt.limit);
    double min_score = opt.min_score < 0.0 ? 0.0 : (opt.min_score > 1.0 ? 1.0 : opt.min_score);
    int max_hops = opt.max_relation_hops < 1 ? 1 : (opt.max_relation_hops > 3 ? 3 : opt.max_relation_hops);
    std::string query = trim(raw_query);
    std::string qn = normalize_text(query);
    std::string qc = compact_text(query);
    std::vector<std::string> seed_raw = extra_cues;
    for (const auto& c : extract_cues(query, extra_cues)) seed_raw.push_back(c);
    std::vector<std::string> seed_norm;
    {
        std::set<std::string> seen;
        for (const auto& s : seed_raw) {
            std::string n = normalize_cue(s);
            if (!n.empty() && seen.insert(n).second) seed_norm.push_back(n);
        }
    }

    std::string emodel = active_embedding_model();
    bool vector_available = opt.use_vectors && cfg_.kb_vectors && !emodel.empty();
    std::vector<float> qvec;
    std::string embed_error;
    if (vector_available && !query.empty()) {
        qvec = embed_text(query, nullptr, &embed_error);
        if (qvec.empty()) vector_available = false;
    } else {
        vector_available = false;
    }

    // Entities: match canonical/aliases against the compact query -> seed cues.
    struct EntityRow { std::string id; std::string canonical; std::vector<std::string> aliases; };
    std::vector<EntityRow> entities;
    {
        auto rows = db_.query("SELECT * FROM mm_cue_entities WHERE status='active' LIMIT 4000");
        for (const auto& r : rows) {
            EntityRow e;
            e.id = jstr(r, "id", "");
            e.canonical = jstr(r, "canonical", "");
            for (const auto& a : str_list(jload(jstr(r, "aliases_json", "[]"), json::array()))) e.aliases.push_back(a);
            entities.push_back(e);
        }
    }
    std::set<std::string> seed_set(seed_norm.begin(), seed_norm.end());
    if (!qc.empty()) {
        for (const auto& e : entities) {
            std::vector<std::string> names = e.aliases;
            if (!e.canonical.empty()) names.push_back(e.canonical);
            for (const auto& nm : names) {
                std::string nc = compact_text(nm);
                if (nc.empty()) continue;
                if (qc == nc || (utf8_len_safe(nc) >= 2 && qc.find(nc) != std::string::npos)) {
                    seed_set.insert(e.id);
                    break;
                }
            }
        }
    }

    // Relation graph (KB index; the event log remains the runtime cue spine).
    struct Edge { std::string to; std::string relation; double weight; };
    std::unordered_map<std::string, std::vector<Edge>> adj;
    {
        auto rels = db_.query("SELECT * FROM mm_cue_relations WHERE status='active' LIMIT 4000");
        for (const auto& r : rels) {
            std::string s = jstr(r, "src_cue", ""), d = jstr(r, "dst_cue", ""), rel = jstr(r, "relation", "related");
            double w = jnum(r, "weight", 0.6);
            if (s.empty() || d.empty()) continue;
            adj[s].push_back({d, rel, w});
            adj[d].push_back({s, rel, w * 0.7});  // reverse traversal is weaker
        }
    }
    std::map<std::string, int> hop;
    std::map<std::string, json> via;
    for (const auto& s : seed_set) hop[s] = 0;
    std::vector<std::string> frontier(seed_set.begin(), seed_set.end());
    for (int h = 1; h <= max_hops && !frontier.empty(); ++h) {
        std::vector<std::string> next;
        for (const auto& node : frontier) {
            auto it = adj.find(node);
            if (it == adj.end()) continue;
            for (const auto& e : it->second) {
                if (hop.count(e.to)) continue;
                hop[e.to] = h;
                via[e.to] = {{"from", display_cue(node)}, {"from_norm", node},
                             {"to", display_cue(e.to)}, {"to_norm", e.to},
                             {"relation", e.relation}, {"weight", r3(e.weight)}, {"hop", h}};
                next.push_back(e.to);
            }
        }
        frontier = next;
    }

    // Card-cue links (role/weight), and display labels.
    struct CardCue { double weight; std::string role; };
    std::unordered_map<std::string, std::vector<std::pair<std::string, CardCue>>> ccs;
    {
        auto rows = db_.query("SELECT card_id,cue_id,weight,role FROM mm_card_cues LIMIT 20000");
        for (const auto& r : rows) {
            ccs[jstr(r, "card_id", "")].push_back({jstr(r, "cue_id", ""),
                                                    {jnum(r, "weight", 0.8), jstr(r, "role", "trigger")}});
        }
    }
    std::unordered_map<std::string, std::string> cue_display;
    for (const auto& e : entities) cue_display[e.id] = e.canonical.empty() ? e.id : e.canonical;

    std::unordered_set<std::string> qgrams = gram_set(qc);

    auto rows = db_.query("SELECT * FROM mm_knowledge_cards WHERE status='active' ORDER BY updated_at DESC, rowid DESC LIMIT 2000");
    json hits = json::array();
    int scanned = 0;
    for (const auto& r : rows) {
        json card = row_to_card(r);
        std::string cid = jstr(card, "id", "");
        if (!opt.allow_roleplay && jbool(card, "roleplay", false)) continue;
        std::string scope = jstr(card, "scope", "global");
        std::string ctid = jstr(card, "thread_id", "");
        if (scope == "thread" && !opt.allow_cross_thread && !opt.thread_id.empty() && ctid != opt.thread_id) continue;
        if (!opt.thread_id.empty() && scope == "thread" && ctid != opt.thread_id && !opt.allow_cross_thread) continue;
        ++scanned;

        // Trigger set from card fields + card_cues index.
        struct Trig { std::string display; std::string norm; double weight; std::string role; };
        std::unordered_map<std::string, Trig> trigs;
        auto add_trig = [&](const std::string& display, double weight, const std::string& role) {
            std::string n = normalize_cue(display);
            if (n.empty()) return;
            auto it = trigs.find(n);
            if (it == trigs.end() || weight > it->second.weight) {
                trigs[n] = {trim(display).empty() ? display_cue(n) : trim(display), n, clamp01(weight), role};
            }
        };
        add_trig(jstr(card, "canonical", ""), 1.0, "alias");
        for (const auto& a : str_list(card.value("aliases", json::array()))) add_trig(a, 1.0, "alias");
        for (const auto& c : str_list(card.value("cues", json::array()))) add_trig(c, 0.85, "trigger");
        for (const auto& c : str_list(card.value("related_cues", json::array()))) add_trig(c, 0.65, "related");
        auto cit = ccs.find(cid);
        if (cit != ccs.end()) {
            for (const auto& [cue_id, info] : cit->second) {
                auto dit = cue_display.find(cue_id);
                add_trig(dit != cue_display.end() ? dit->second : cue_id, info.weight, info.role);
            }
        }

        double direct = 0.0;
        double relation = 0.0;
        json matched = json::array();
        json via_rels = json::array();
        std::set<std::string> matched_seen, via_seen;
        for (const auto& [norm, trig] : trigs) {
            std::string tn = compact_text(trig.display);
            if (tn.empty()) tn = norm;
            bool hit = !qc.empty() && (qc == tn || (utf8_len_safe(tn) >= 2 && qc.find(tn) != std::string::npos));
            if (!hit && !seed_norm.empty()) {
                for (const auto& s : seed_norm) if (s == norm) hit = true;
            }
            if (hit) {
                if (trig.weight > direct) direct = trig.weight;
                if (!matched_seen.count(trig.display)) {
                    matched_seen.insert(trig.display);
                    matched.push_back(trig.display);
                }
                continue;
            }
            auto hit2 = hop.find(norm);
            if (hit2 != hop.end() && hit2->second >= 1) {
                auto vit = via.find(norm);
                if (vit != via.end()) {
                    double w = jnum(vit->second, "weight", 0.6) * std::pow(0.65, hit2->second - 1);
                    if (w > relation) relation = w;
                    std::string key = jstr(vit->second, "from_norm", "") + "->" + norm;
                    if (!via_seen.count(key)) {
                        via_seen.insert(key);
                        via_rels.push_back(vit->second);
                    }
                }
            }
        }
        double cue_score = clamp01(direct + 0.55 * relation);

        // Lexical char-bigram overlap.
        std::string text = compact_text(card_text(card));
        auto grams = gram_set(text);
        int overlap = 0;
        for (const auto& g : qgrams) if (grams.count(g)) ++overlap;
        double lex_score = 0.0;
        if (!qgrams.empty() && overlap > 0) {
            lex_score = clamp01(static_cast<double>(overlap) / static_cast<double>(std::max<size_t>(1, std::min<size_t>(qgrams.size(), 6))));
        }

        // Vector cosine (optional; hash or local embedding provider).
        double sem_score = 0.0;
        bool sem_used = false;
        if (vector_available) {
            std::string th = sha256_hex(card_text(card));
            auto ev = load_embedding("card", cid, emodel, th);
            if (ev && !qvec.empty()) {
                sem_score = clamp01(cosine(qvec, *ev));
                sem_used = true;
            }
        }

        double prior = clamp01(0.5 + 0.3 * jnum(card, "importance", 0.5) + 0.2 * jnum(card, "confidence", 0.6));
        double score = vector_available ? (0.45 * cue_score + 0.35 * sem_score + 0.10 * lex_score + 0.10 * prior)
                                        : (0.65 * cue_score + 0.15 * lex_score + 0.20 * prior);
        // L4 soul-core prior: only boosts already-relevant cards whose cues/text
        // relate to the core; unrelated cards never become relevant from this.
        double core_add = 0.0;
        if (!opt.core_cues.empty()) {
            std::string cc_text = compact_text(card_text(card));
            for (const auto& cc0 : opt.core_cues) {
                std::string cc = compact_text(cc0);
                if (cc.empty()) continue;
                if (cc_text.find(cc) != std::string::npos) {
                    core_add = std::max(0.0, opt.core_boost);
                    break;
                }
            }
        }
        bool relevant = direct > 0.0 || relation > 0.0 || (vector_available && sem_used && sem_score >= 0.35) ||
                        (!vector_available && lex_score >= 0.6) || (vector_available && lex_score >= 0.6);
        if (!relevant) continue;
        score = clamp01(score + core_add);
        if (score < min_score) continue;

        json hit = card;
        hit["score"] = r3(score);
        hit["score_breakdown"] = {{"direct", r3(direct)}, {"relation", r3(relation)},
                                  {"cue", r3(cue_score)}, {"lexical", r3(lex_score)},
                                  {"semantic", r3(sem_score)}, {"semantic_used", sem_used},
                                  {"prior", r3(prior)}, {"core_boost", r3(core_add)},
                                  {"weights", vector_available ? "0.45cue+0.35sem+0.10lex+0.10prior"
                                                               : "0.65cue+0.15lex+0.20prior"}};
        hit["matched_cues"] = matched;
        hit["via_relations"] = via_rels;
        hit["source_kind"] = "kb";
        hit["embedding_model"] = sem_used ? emodel : "";
        hits.push_back(hit);
    }
    std::sort(hits.begin(), hits.end(), [](const json& a, const json& b) {
        double sa = jnum(a, "score", 0.0), sb = jnum(b, "score", 0.0);
        if (std::abs(sa - sb) > 1e-9) return sa > sb;
        return jstr(a, "updated_at", "") > jstr(b, "updated_at", "");
    });
    json out_hits = json::array();
    for (size_t i = 0; i < hits.size() && static_cast<int>(i) < limit; ++i) out_hits.push_back(hits[i]);
    return json{{"ok", true}, {"mode", "hybrid_kb"}, {"query", query}, {"cues", json(seed_norm)},
                {"hits", out_hits}, {"items", out_hits}, {"count", out_hits.size()},
                {"total_candidates", hits.size()}, {"min_score", min_score},
                {"debug", {{"cards_scanned", scanned}, {"vector_enabled", vector_available},
                           {"embedding_model", vector_available ? emodel : ""},
                           {"embedding_error", embed_error}, {"relation_hops", max_hops},
                           {"graph_nodes", hop.size()}}}};
}

}  // namespace galaxy
