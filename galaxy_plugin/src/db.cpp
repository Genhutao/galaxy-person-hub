#include "db.hpp"

#include <filesystem>
#include <stdexcept>

namespace galaxy {

namespace {

const char* SCHEMA_LEGACY = R"SQL(
CREATE TABLE IF NOT EXISTS meta (
  key TEXT PRIMARY KEY, value TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS events (
  id TEXT PRIMARY KEY, topic TEXT NOT NULL, producer TEXT NOT NULL,
  occurred_at TEXT NOT NULL, known_at TEXT NOT NULL,
  thread_id TEXT, parent_event_id TEXT, correlation_id TEXT, causal_id TEXT,
  cues_json TEXT NOT NULL DEFAULT '[]', roleplay INTEGER NOT NULL DEFAULT 0,
  priority TEXT NOT NULL DEFAULT 'normal', deadline_ms INTEGER,
  evidence_json TEXT NOT NULL DEFAULT '[]', confidence REAL NOT NULL DEFAULT 1.0,
  idempotency_key TEXT UNIQUE, failure_policy TEXT DEFAULT 'retry',
  target_json TEXT, payload_json TEXT NOT NULL DEFAULT '{}', status TEXT NOT NULL DEFAULT 'new'
);
CREATE INDEX IF NOT EXISTS idx_events_thread ON events(thread_id, occurred_at);
CREATE INDEX IF NOT EXISTS idx_events_topic ON events(topic, occurred_at);
CREATE TABLE IF NOT EXISTS threads (
  id TEXT PRIMARY KEY, kind TEXT NOT NULL, title TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'active', summary TEXT NOT NULL DEFAULT '',
  tags_json TEXT NOT NULL DEFAULT '[]', privacy TEXT NOT NULL DEFAULT 'personal',
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS thread_links (
  from_thread TEXT NOT NULL, to_thread TEXT NOT NULL, kind TEXT NOT NULL,
  evidence_json TEXT NOT NULL DEFAULT '[]', confidence REAL NOT NULL DEFAULT 0.5,
  created_at TEXT NOT NULL, PRIMARY KEY(from_thread, to_thread, kind)
);
CREATE TABLE IF NOT EXISTS persona_profile (
  id TEXT PRIMARY KEY DEFAULT 'personal', version INTEGER NOT NULL DEFAULT 1,
  digest TEXT NOT NULL, updated_at TEXT NOT NULL, updated_by TEXT NOT NULL,
  groups_json TEXT NOT NULL, evidence_json TEXT NOT NULL DEFAULT '[]'
);
CREATE TABLE IF NOT EXISTS persona_history (
  id INTEGER PRIMARY KEY AUTOINCREMENT, version INTEGER NOT NULL,
  changed_at TEXT NOT NULL, changed_by TEXT NOT NULL, group_name TEXT NOT NULL,
  field TEXT NOT NULL, old_value_json TEXT, new_value_json TEXT,
  reason TEXT NOT NULL DEFAULT '', evidence_json TEXT NOT NULL DEFAULT '[]',
  mode TEXT NOT NULL DEFAULT 'user_edit', snapshot_json TEXT NOT NULL,
  thread_id TEXT
);
CREATE TABLE IF NOT EXISTS persona_proposals (
  id TEXT PRIMARY KEY, group_name TEXT NOT NULL, field TEXT NOT NULL,
  old_value_json TEXT, new_value_json TEXT, reason TEXT NOT NULL DEFAULT '',
  evidence_json TEXT NOT NULL DEFAULT '[]', mode TEXT NOT NULL DEFAULT 'user_edit',
  thread_id TEXT, status TEXT NOT NULL DEFAULT 'pending',
  created_at TEXT NOT NULL, resolved_at TEXT
);
CREATE TABLE IF NOT EXISTS role_sessions (
  session_id TEXT PRIMARY KEY, role_json TEXT NOT NULL, thread_id TEXT,
  active INTEGER NOT NULL DEFAULT 1, updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS persistent_roles (
  id TEXT PRIMARY KEY, role_json TEXT NOT NULL, thread_id TEXT,
  promoted_at TEXT NOT NULL, evidence_json TEXT NOT NULL DEFAULT '[]',
  status TEXT NOT NULL DEFAULT 'active', version INTEGER NOT NULL DEFAULT 1,
  source TEXT NOT NULL DEFAULT 'user_promote'
);
CREATE TABLE IF NOT EXISTS memory (
  id TEXT PRIMARY KEY, kind TEXT NOT NULL, thread_id TEXT,
  gist TEXT NOT NULL, detail TEXT NOT NULL DEFAULT '',
  cues_json TEXT NOT NULL DEFAULT '[]', source TEXT NOT NULL DEFAULT 'user_said',
  epistemic TEXT NOT NULL DEFAULT 'user_said', status TEXT NOT NULL DEFAULT 'active',
  valid_from TEXT, valid_to TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
  deleted_at TEXT, tombstone INTEGER NOT NULL DEFAULT 0,
  metadata_json TEXT NOT NULL DEFAULT '{}'
);
CREATE INDEX IF NOT EXISTS idx_memory_thread ON memory(thread_id, status);
CREATE TABLE IF NOT EXISTS world_scenes (
  id TEXT PRIMARY KEY, name TEXT NOT NULL, description TEXT NOT NULL DEFAULT '',
  version INTEGER NOT NULL DEFAULT 1, created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS world_objects (
  id TEXT PRIMARY KEY, type TEXT NOT NULL, name TEXT NOT NULL,
  scene_id TEXT NOT NULL, location TEXT NOT NULL DEFAULT '',
  state_json TEXT NOT NULL DEFAULT '{}', lifecycle TEXT NOT NULL DEFAULT 'active',
  owner TEXT, visibility TEXT NOT NULL DEFAULT 'visible',
  provisional INTEGER NOT NULL DEFAULT 0, version INTEGER NOT NULL DEFAULT 1,
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
  deleted_at TEXT, tombstone INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS world_containers (
  id TEXT PRIMARY KEY, scene_id TEXT NOT NULL, location TEXT NOT NULL DEFAULT '',
  capacity INTEGER NOT NULL DEFAULT 20, inventory_json TEXT NOT NULL DEFAULT '[]',
  version INTEGER NOT NULL DEFAULT 1, updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS world_ticks (
  id TEXT PRIMARY KEY, world_time TEXT NOT NULL, effects_json TEXT NOT NULL DEFAULT '[]',
  created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS world_observations (
  id TEXT PRIMARY KEY, scene_id TEXT NOT NULL, text TEXT NOT NULL,
  source TEXT NOT NULL DEFAULT 'user_said', salience REAL NOT NULL DEFAULT 0.5,
  noticed INTEGER NOT NULL DEFAULT 1, thread_id TEXT,
  evidence_json TEXT NOT NULL DEFAULT '[]', created_at TEXT NOT NULL
);
-- Layered consciousness/maintenance environment (fixed anchors + dynamic props +
-- agent position/body + phone screen; see maintenance.cpp). Kept separate from the
-- legacy compact room tables so legacy world tests/contracts stay stable.
CREATE TABLE IF NOT EXISTS env_agent (
  id INTEGER PRIMARY KEY CHECK(id=1),
  scene TEXT NOT NULL DEFAULT 'home',
  location TEXT NOT NULL DEFAULT 'room',
  body_json TEXT NOT NULL DEFAULT '{}',
  updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS env_props (
  id TEXT PRIMARY KEY,
  scene TEXT NOT NULL,
  location TEXT NOT NULL DEFAULT '',
  name TEXT NOT NULL,
  kind TEXT NOT NULL DEFAULT 'prop',
  fixed INTEGER NOT NULL DEFAULT 0,
  state_json TEXT NOT NULL DEFAULT '{}',
  registered_by TEXT NOT NULL DEFAULT 'maintenance',
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_env_props_scene ON env_props(scene, location);

-- Layered environment key/value state: in-world clock, cached network weather,
-- sleep/standby record, today's behavior log, RNG state (see envtime.cpp /
-- maintenance.cpp). Kept separate from persona/memory/events tables.
CREATE TABLE IF NOT EXISTS env_kv (
  key TEXT PRIMARY KEY,
  value_json TEXT NOT NULL DEFAULT '{}',
  updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS actions (
  id TEXT PRIMARY KEY, idempotency_key TEXT UNIQUE, thread_id TEXT,
  actor TEXT NOT NULL DEFAULT 'Galaxy v0.1', kind TEXT NOT NULL DEFAULT 'action',
  intent TEXT NOT NULL DEFAULT '', target TEXT, params_json TEXT NOT NULL DEFAULT '{}',
  status TEXT NOT NULL DEFAULT 'proposed', result_json TEXT NOT NULL DEFAULT '{}',
  effect_json TEXT NOT NULL DEFAULT '{}', evidence_json TEXT NOT NULL DEFAULT '[]',
  roleplay INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL,
  executed_at TEXT, error TEXT
);
CREATE INDEX IF NOT EXISTS idx_actions_thread ON actions(thread_id, created_at);
CREATE TABLE IF NOT EXISTS outbox (
  id TEXT PRIMARY KEY, thread_id TEXT, target_json TEXT NOT NULL,
  kind TEXT NOT NULL DEFAULT 'reply', content TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending', idempotency_key TEXT UNIQUE,
  evidence_json TEXT NOT NULL DEFAULT '[]', created_at TEXT NOT NULL,
  sent_at TEXT, receipt_json TEXT, retry_count INTEGER NOT NULL DEFAULT 0, error TEXT
);
CREATE TABLE IF NOT EXISTS feedback (
  id TEXT PRIMARY KEY, thread_id TEXT, event_id TEXT, query TEXT NOT NULL,
  output TEXT NOT NULL, target TEXT, verified INTEGER NOT NULL DEFAULT 1,
  created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS local_jobs (
  id TEXT PRIMARY KEY, kind TEXT NOT NULL, thread_id TEXT,
  status TEXT NOT NULL DEFAULT 'done', output_json TEXT NOT NULL DEFAULT '{}',
  worker TEXT NOT NULL DEFAULT 'heuristic', model TEXT, ms REAL NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL, error TEXT
);
CREATE TABLE IF NOT EXISTS prompt_versions (
  id TEXT PRIMARY KEY, version TEXT NOT NULL, provider TEXT, hash TEXT NOT NULL,
  sections_json TEXT NOT NULL DEFAULT '[]', created_at TEXT NOT NULL,
  metrics_json TEXT NOT NULL DEFAULT '{}'
);
CREATE TABLE IF NOT EXISTS l4_gate (
  thread_id TEXT PRIMARY KEY,
  topic_key TEXT NOT NULL DEFAULT '',
  cues_json TEXT NOT NULL DEFAULT '[]',
  persistence REAL NOT NULL DEFAULT 0,
  intensity REAL NOT NULL DEFAULT 0,
  openness REAL NOT NULL DEFAULT 0,
  stage TEXT NOT NULL DEFAULT 'L3-recovery',
  gate_size INTEGER NOT NULL DEFAULT 2,
  turn_count INTEGER NOT NULL DEFAULT 0,
  circuit TEXT NOT NULL DEFAULT 'low_power',
  influence REAL NOT NULL DEFAULT 0,
  active_cues_json TEXT NOT NULL DEFAULT '[]',
  last_turn_at TEXT,
  meta_json TEXT NOT NULL DEFAULT '{}',
  updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS l4_cue_heat (
  thread_id TEXT NOT NULL,
  cue TEXT NOT NULL,
  heat REAL NOT NULL DEFAULT 0,
  hits INTEGER NOT NULL DEFAULT 0,
  last_seen_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY(thread_id, cue)
);
CREATE TABLE IF NOT EXISTS l4_bindings (
  thread_id TEXT NOT NULL,
  memory_id TEXT NOT NULL,
  strength REAL NOT NULL DEFAULT 0,
  hits INTEGER NOT NULL DEFAULT 0,
  first_seq INTEGER,
  last_seq INTEGER,
  via_cues_json TEXT NOT NULL DEFAULT '[]',
  updated_at TEXT NOT NULL,
  PRIMARY KEY(thread_id, memory_id)
);
CREATE INDEX IF NOT EXISTS idx_l4_bindings_thread ON l4_bindings(thread_id, strength);
CREATE TABLE IF NOT EXISTS phone_messages (
  id TEXT PRIMARY KEY,
  thread_id TEXT,
  platform TEXT NOT NULL,
  channel TEXT,
  sender TEXT,
  user_id TEXT,
  content TEXT NOT NULL,
  kind TEXT NOT NULL DEFAULT 'message',
  status TEXT NOT NULL DEFAULT 'pending',
  external_message_id TEXT,
  received_at TEXT NOT NULL,
  delivered_at TEXT,
  replied_at TEXT,
  reply_outbox_id TEXT,
  meta_json TEXT NOT NULL DEFAULT '{}'
);
CREATE INDEX IF NOT EXISTS idx_phone_messages_status ON phone_messages(status);
CREATE INDEX IF NOT EXISTS idx_phone_messages_thread ON phone_messages(thread_id);

-- Persistent manual user/contact directory profiles. Merged with live aggregates
-- from phone_messages/threads and the system owner card; intentionally NOT cleared
-- by reset-runtime so manual contact curation survives runtime resets.
CREATE TABLE IF NOT EXISTS user_profiles (
  id TEXT PRIMARY KEY,
  profile_key TEXT NOT NULL UNIQUE,
  platform TEXT NOT NULL DEFAULT 'qq',
  external_id TEXT NOT NULL DEFAULT '',
  chat_key TEXT NOT NULL DEFAULT '',
  display_name TEXT NOT NULL DEFAULT '',
  group_label TEXT NOT NULL DEFAULT '未分组',
  tags_json TEXT NOT NULL DEFAULT '[]',
  notes TEXT NOT NULL DEFAULT '',
  closeness REAL NOT NULL DEFAULT 0.5,
  trust REAL NOT NULL DEFAULT 0.5,
  priority TEXT NOT NULL DEFAULT 'normal',
  pinned INTEGER NOT NULL DEFAULT 0,
  starred INTEGER NOT NULL DEFAULT 0,
  muted INTEGER NOT NULL DEFAULT 0,
  archived INTEGER NOT NULL DEFAULT 0,
  order_index INTEGER NOT NULL DEFAULT 0,
  extra_json TEXT NOT NULL DEFAULT '{}',
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_user_profiles_group ON user_profiles(group_label);
CREATE INDEX IF NOT EXISTS idx_user_profiles_platform ON user_profiles(platform);
CREATE INDEX IF NOT EXISTS idx_user_profiles_updated ON user_profiles(updated_at);

)SQL";

// Split into two literals: MSVC C2026 limits a single string literal; the full
// schema is assembled at runtime in Database::Database().
const char* SCHEMA_MM = R"SQL(-- ===================== memory-maintenance v2 (mm_*, additive) =====================
-- P0/P1/P2/P3/P4 tables are added up front (additive; old tables untouched).
CREATE TABLE IF NOT EXISTS mm_knowledge_cards (
  id TEXT PRIMARY KEY, kind TEXT NOT NULL DEFAULT 'knowledge',
  canonical TEXT NOT NULL, aliases_json TEXT NOT NULL DEFAULT '[]',
  cues_json TEXT NOT NULL DEFAULT '[]', related_cues_json TEXT NOT NULL DEFAULT '[]',
  relations_json TEXT NOT NULL DEFAULT '[]', context TEXT NOT NULL DEFAULT '',
  explanation TEXT NOT NULL DEFAULT '', examples_json TEXT NOT NULL DEFAULT '[]',
  gist TEXT NOT NULL DEFAULT '', detail TEXT NOT NULL DEFAULT '',
  source TEXT NOT NULL DEFAULT 'conversation', epistemic TEXT NOT NULL DEFAULT 'inferred',
  confidence REAL NOT NULL DEFAULT 0.6, sensitivity TEXT NOT NULL DEFAULT 'normal',
  status TEXT NOT NULL DEFAULT 'active', scope TEXT NOT NULL DEFAULT 'global', thread_id TEXT,
  roleplay INTEGER NOT NULL DEFAULT 0, merged_into TEXT,
  evidence_event_ids_json TEXT NOT NULL DEFAULT '[]', importance REAL NOT NULL DEFAULT 0.5,
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL, version INTEGER NOT NULL DEFAULT 1,
  key_memory_ids_json TEXT NOT NULL DEFAULT '[]'
);
CREATE INDEX IF NOT EXISTS idx_mm_cards_status ON mm_knowledge_cards(status, scope, thread_id);
CREATE INDEX IF NOT EXISTS idx_mm_cards_canonical ON mm_knowledge_cards(canonical);
CREATE TABLE IF NOT EXISTS mm_cue_entities (
  id TEXT PRIMARY KEY, canonical TEXT NOT NULL, normalized TEXT NOT NULL,
  aliases_json TEXT NOT NULL DEFAULT '[]', kind TEXT NOT NULL DEFAULT 'concept',
  sensitivity TEXT NOT NULL DEFAULT 'normal', status TEXT NOT NULL DEFAULT 'active',
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_mm_cues_norm ON mm_cue_entities(normalized);
CREATE TABLE IF NOT EXISTS mm_cue_relations (
  src_cue TEXT NOT NULL, dst_cue TEXT NOT NULL, relation TEXT NOT NULL,
  weight REAL NOT NULL DEFAULT 0.6, evidence_json TEXT NOT NULL DEFAULT '[]',
  source TEXT NOT NULL DEFAULT 'kb_agent', status TEXT NOT NULL DEFAULT 'active',
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
  PRIMARY KEY(src_cue, dst_cue, relation)
);
CREATE INDEX IF NOT EXISTS idx_mm_cue_rel_src ON mm_cue_relations(src_cue, status);
CREATE INDEX IF NOT EXISTS idx_mm_cue_rel_dst ON mm_cue_relations(dst_cue, status);
CREATE TABLE IF NOT EXISTS mm_card_cues (
  card_id TEXT NOT NULL, cue_id TEXT NOT NULL, weight REAL NOT NULL DEFAULT 0.8,
  role TEXT NOT NULL DEFAULT 'trigger', source TEXT NOT NULL DEFAULT 'card',
  created_at TEXT NOT NULL, PRIMARY KEY(card_id, cue_id)
);
CREATE INDEX IF NOT EXISTS idx_mm_card_cues_cue ON mm_card_cues(cue_id);
CREATE TABLE IF NOT EXISTS mm_embeddings (
  owner_kind TEXT NOT NULL, owner_id TEXT NOT NULL, model TEXT NOT NULL,
  dim INTEGER NOT NULL DEFAULT 0, vec BLOB, norm REAL NOT NULL DEFAULT 0,
  text_hash TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_kind, owner_id, model)
);
CREATE TABLE IF NOT EXISTS mm_card_audit (
  id TEXT PRIMARY KEY, card_id TEXT NOT NULL, action TEXT NOT NULL,
  before_json TEXT NOT NULL DEFAULT '{}', after_json TEXT NOT NULL DEFAULT '{}',
  actor TEXT NOT NULL DEFAULT 'system', run_id TEXT, evidence_json TEXT NOT NULL DEFAULT '[]',
  created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_mm_card_audit_card ON mm_card_audit(card_id, created_at);
CREATE TABLE IF NOT EXISTS mm_kb_ingest_jobs (
  id TEXT PRIMARY KEY, day TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending',
  input_refs_json TEXT NOT NULL DEFAULT '[]', result_json TEXT NOT NULL DEFAULT '{}',
  attempts INTEGER NOT NULL DEFAULT 0, last_error TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_mm_kb_jobs_day ON mm_kb_ingest_jobs(day, status);

CREATE TABLE IF NOT EXISTS mm_l1_turns (
  thread_id TEXT NOT NULL, turn_id TEXT NOT NULL, day TEXT NOT NULL DEFAULT '',
  started_at TEXT NOT NULL, ended_at TEXT NOT NULL DEFAULT '',
  user_text TEXT NOT NULL DEFAULT '', assistant_text TEXT NOT NULL DEFAULT '',
  maintenance_line TEXT NOT NULL DEFAULT '', cues_json TEXT NOT NULL DEFAULT '[]',
  event_ids_json TEXT NOT NULL DEFAULT '[]',
  token_est INTEGER NOT NULL DEFAULT 0, pinned INTEGER NOT NULL DEFAULT 0, roleplay INTEGER NOT NULL DEFAULT 0,
  evicted_at TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
  PRIMARY KEY(thread_id, turn_id)
);
CREATE INDEX IF NOT EXISTS idx_mm_l1_thread ON mm_l1_turns(thread_id, evicted_at, started_at);
CREATE TABLE IF NOT EXISTS mm_l2_summaries (
  id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, day TEXT NOT NULL,
  from_turn_id TEXT NOT NULL, to_turn_id TEXT NOT NULL DEFAULT '',
  text TEXT NOT NULL, cues_json TEXT NOT NULL DEFAULT '[]', importance REAL NOT NULL DEFAULT 0.5,
  kind TEXT NOT NULL DEFAULT 'concept', source_refs_json TEXT NOT NULL DEFAULT '[]',
  status TEXT NOT NULL DEFAULT 'active', expires_day TEXT NOT NULL,
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
  UNIQUE(thread_id, from_turn_id, to_turn_id)
);
CREATE INDEX IF NOT EXISTS idx_mm_l2_day ON mm_l2_summaries(day, status);
CREATE TABLE IF NOT EXISTS mm_l3_items (
  id TEXT PRIMARY KEY, day TEXT NOT NULL, thread_id TEXT NOT NULL DEFAULT '',
  kind TEXT NOT NULL DEFAULT 'concept', title TEXT NOT NULL DEFAULT '',
  summary TEXT NOT NULL DEFAULT '', cues_json TEXT NOT NULL DEFAULT '[]',
  importance REAL NOT NULL DEFAULT 0.5, evidence_refs_json TEXT NOT NULL DEFAULT '[]',
  knowledge_card_id TEXT, status TEXT NOT NULL DEFAULT 'active', expires_day TEXT NOT NULL,
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_mm_l3_day ON mm_l3_items(day, status);
CREATE TABLE IF NOT EXISTS mm_day_settlements (
  day TEXT PRIMARY KEY, status TEXT NOT NULL DEFAULT 'frozen',
  kb_job_id TEXT, l4_job_id TEXT, frozen_at TEXT NOT NULL, finished_at TEXT,
  attempts INTEGER NOT NULL DEFAULT 0, error TEXT, audit_json TEXT NOT NULL DEFAULT '{}'
);

CREATE TABLE IF NOT EXISTS mm_l4_core (
  id TEXT PRIMARY KEY, section TEXT NOT NULL, key TEXT NOT NULL,
  title TEXT NOT NULL DEFAULT '', content TEXT NOT NULL DEFAULT '', why TEXT NOT NULL DEFAULT '',
  intensity REAL NOT NULL DEFAULT 0.5, cues_json TEXT NOT NULL DEFAULT '[]',
  relation_kind TEXT NOT NULL DEFAULT '', person_ref TEXT NOT NULL DEFAULT '',
  key_memory_ids_json TEXT NOT NULL DEFAULT '[]', evidence_json TEXT NOT NULL DEFAULT '[]',
  status TEXT NOT NULL DEFAULT 'active', version INTEGER NOT NULL DEFAULT 1,
  source TEXT NOT NULL DEFAULT 'auto_approval', confirmed_mode TEXT NOT NULL DEFAULT 'auto',
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL, last_review_at TEXT,
  UNIQUE(section, key)
);
CREATE TABLE IF NOT EXISTS mm_l4_versions (
  id TEXT PRIMARY KEY, change_request_id TEXT, snapshot_json TEXT NOT NULL,
  reason TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'committed',
  restored_from TEXT, created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS mm_core_change_requests (
  id TEXT PRIMARY KEY, target_section TEXT NOT NULL, target_key TEXT NOT NULL,
  change_kind TEXT NOT NULL DEFAULT 'update', before_json TEXT NOT NULL DEFAULT '{}',
  after_json TEXT NOT NULL DEFAULT '{}', rationale TEXT NOT NULL DEFAULT '',
  evidence_json TEXT NOT NULL DEFAULT '[]', evidence_score REAL NOT NULL DEFAULT 0,
  proposer_agent TEXT NOT NULL DEFAULT 'l4_core_agent', proposer_run_id TEXT,
  status TEXT NOT NULL DEFAULT 'reviewing', provisional INTEGER NOT NULL DEFAULT 0,
  target_core_version INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
  observation_until TEXT, final_result TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS idx_mm_core_req_status ON mm_core_change_requests(status);
CREATE TABLE IF NOT EXISTS mm_core_reviews (
  id TEXT PRIMARY KEY, request_id TEXT NOT NULL, reviewer TEXT NOT NULL,
  verdict TEXT NOT NULL DEFAULT 'abstain', reasons TEXT NOT NULL DEFAULT '',
  concerns_json TEXT NOT NULL DEFAULT '[]', evidence_check_json TEXT NOT NULL DEFAULT '{}',
  model TEXT, prompt_hash TEXT NOT NULL DEFAULT '', independent_ctx_hash TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_mm_core_reviews_req ON mm_core_reviews(request_id);
CREATE TABLE IF NOT EXISTS mm_core_approval_audit (
  id TEXT PRIMARY KEY, request_id TEXT NOT NULL, stage TEXT NOT NULL,
  detail_json TEXT NOT NULL DEFAULT '{}', actor TEXT NOT NULL DEFAULT 'manager', created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_mm_core_audit_req ON mm_core_approval_audit(request_id);

CREATE TABLE IF NOT EXISTS mm_agent_runs (
  id TEXT PRIMARY KEY, agent TEXT NOT NULL, task_id TEXT, parent_run_id TEXT,
  trigger TEXT NOT NULL DEFAULT 'hook', input_refs_json TEXT NOT NULL DEFAULT '[]',
  output_json TEXT NOT NULL DEFAULT '{}', status TEXT NOT NULL DEFAULT 'ok',
  model TEXT, provider TEXT, tokens_in INTEGER NOT NULL DEFAULT 0, tokens_out INTEGER NOT NULL DEFAULT 0,
  ms REAL NOT NULL DEFAULT 0, cost_est REAL NOT NULL DEFAULT 0, error TEXT,
  fallback_used INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_mm_agent_runs_agent ON mm_agent_runs(agent, created_at);
CREATE TABLE IF NOT EXISTS mm_agent_tasks (
  id TEXT PRIMARY KEY, kind TEXT NOT NULL, title TEXT NOT NULL DEFAULT '',
  payload_json TEXT NOT NULL DEFAULT '{}', from_agent TEXT NOT NULL DEFAULT 'manager',
  to_agent TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'open',
  priority INTEGER NOT NULL DEFAULT 5, dedupe_key TEXT, depends_on_json TEXT NOT NULL DEFAULT '[]',
  attempts INTEGER NOT NULL DEFAULT 0, max_attempts INTEGER NOT NULL DEFAULT 3,
  result_json TEXT NOT NULL DEFAULT '{}', created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
  finished_at TEXT, UNIQUE(dedupe_key)
);
CREATE INDEX IF NOT EXISTS idx_mm_agent_tasks_status ON mm_agent_tasks(status, to_agent, priority);
CREATE TABLE IF NOT EXISTS mm_agent_board (
  id TEXT PRIMARY KEY, kind TEXT NOT NULL DEFAULT 'request', from_agent TEXT NOT NULL,
  to_agent TEXT, subject TEXT NOT NULL DEFAULT '', body TEXT NOT NULL DEFAULT '',
  payload_json TEXT NOT NULL DEFAULT '{}', evidence_json TEXT NOT NULL DEFAULT '[]',
  thread_id TEXT, task_id TEXT, status TEXT NOT NULL DEFAULT 'open', priority INTEGER NOT NULL DEFAULT 5,
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL, resolved_by TEXT, resolved_at TEXT
);
CREATE INDEX IF NOT EXISTS idx_mm_board_status ON mm_agent_board(status, to_agent, created_at);
CREATE TABLE IF NOT EXISTS mm_agent_experience (
  id TEXT PRIMARY KEY, agent TEXT NOT NULL, scope TEXT NOT NULL DEFAULT 'private',
  kind TEXT NOT NULL DEFAULT 'heuristic', title TEXT NOT NULL DEFAULT '', content TEXT NOT NULL,
  cues_json TEXT NOT NULL DEFAULT '[]', trigger_conditions TEXT NOT NULL DEFAULT '',
  evidence_run_ids_json TEXT NOT NULL DEFAULT '[]', success_count INTEGER NOT NULL DEFAULT 0,
  failure_count INTEGER NOT NULL DEFAULT 0, effectiveness REAL NOT NULL DEFAULT 0.5,
  status TEXT NOT NULL DEFAULT 'active', version INTEGER NOT NULL DEFAULT 1,
  use_count INTEGER NOT NULL DEFAULT 0, last_used_at TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_mm_experience_agent ON mm_agent_experience(agent, status);
CREATE TABLE IF NOT EXISTS mm_agent_leases (
  lease_key TEXT PRIMARY KEY, owner TEXT NOT NULL, expires_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS mm_mind_state (
  id INTEGER PRIMARY KEY CHECK(id=1),
  energy REAL NOT NULL DEFAULT 70, focus REAL NOT NULL DEFAULT 65,
  irritability REAL NOT NULL DEFAULT 20, visual_clarity REAL NOT NULL DEFAULT 85,
  intoxication REAL NOT NULL DEFAULT 0, vision_blur INTEGER NOT NULL DEFAULT 0,
  reason TEXT NOT NULL DEFAULT '', hour_bucket TEXT NOT NULL DEFAULT '',
  version INTEGER NOT NULL DEFAULT 1, updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS mm_mind_history (
  id TEXT PRIMARY KEY, at TEXT NOT NULL, world_date TEXT NOT NULL DEFAULT '',
  hour_bucket TEXT NOT NULL DEFAULT '', actor TEXT NOT NULL DEFAULT 'rule_engine',
  trigger TEXT NOT NULL DEFAULT '', deltas_json TEXT NOT NULL DEFAULT '{}',
  before_json TEXT NOT NULL DEFAULT '{}', after_json TEXT NOT NULL DEFAULT '{}',
  bounds_clamped INTEGER NOT NULL DEFAULT 0, evidence_json TEXT NOT NULL DEFAULT '[]',
  run_id TEXT, created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_mm_mind_hist_day ON mm_mind_history(world_date, hour_bucket);
CREATE TABLE IF NOT EXISTS mm_hourly_reviews (
  id TEXT PRIMARY KEY, world_date TEXT NOT NULL, hour INTEGER NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending', window_event_ids_json TEXT NOT NULL DEFAULT '[]',
  rule_deltas_json TEXT NOT NULL DEFAULT '{}', agent_deltas_json TEXT NOT NULL DEFAULT '{}',
  manager_decision TEXT NOT NULL DEFAULT '', result_json TEXT NOT NULL DEFAULT '{}',
  attempts INTEGER NOT NULL DEFAULT 0, error TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
  UNIQUE(world_date, hour)
);
CREATE TABLE IF NOT EXISTS mm_mind_requests (
  id TEXT PRIMARY KEY, kind TEXT NOT NULL, from_agent TEXT NOT NULL DEFAULT 'mind_regulator',
  payload_json TEXT NOT NULL DEFAULT '{}', status TEXT NOT NULL DEFAULT 'open',
  manager_reason TEXT NOT NULL DEFAULT '', dispatched_task_id TEXT,
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL
);
)SQL";

std::string col_name(sqlite3_stmt* stmt, int i) {
    const char* n = sqlite3_column_name(stmt, i);
    return n ? std::string(n) : std::string();
}

}  // namespace

Database::Database(const std::string& path) : path_(path) {
    std::error_code ec;
    std::filesystem::create_directories(std::filesystem::path(path).parent_path(), ec);
    int rc = sqlite3_open_v2(path.c_str(), &db_,
                             SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nullptr);
    if (rc != SQLITE_OK) {
        std::string msg = db_ ? sqlite3_errmsg(db_) : "open failed";
        if (db_) {
            sqlite3_close(db_);
            db_ = nullptr;
        }
        throw std::runtime_error("sqlite open " + path + ": " + msg);
    }
    sqlite3_busy_timeout(db_, 5000);
    sqlite3_exec(db_, "PRAGMA journal_mode=WAL;", nullptr, nullptr, nullptr);
    sqlite3_exec(db_, "PRAGMA synchronous=NORMAL;", nullptr, nullptr, nullptr);
    sqlite3_exec(db_, "PRAGMA foreign_keys=OFF;", nullptr, nullptr, nullptr);
    char* err = nullptr;
    std::string schema = std::string(SCHEMA_LEGACY) + SCHEMA_MM;
    if (sqlite3_exec(db_, schema.c_str(), nullptr, nullptr, &err) != SQLITE_OK) {
        std::string msg = err ? err : "schema failed";
        if (err) sqlite3_free(err);
        throw std::runtime_error("sqlite schema: " + msg);
    }
    // Additive migration for databases created before P1 (mm_l1_turns was first
    // introduced without cues_json; CREATE TABLE IF NOT EXISTS does not alter it).
    {
        bool has_cues = false;
        auto cols = query("PRAGMA table_info(mm_l1_turns)");
        for (const auto& c : cols) {
            if (jstr(c, "name", "") == "cues_json") { has_cues = true; break; }
        }
        if (!has_cues) exec("ALTER TABLE mm_l1_turns ADD COLUMN cues_json TEXT NOT NULL DEFAULT '[]'");
    }
    // Additive migration: KB card ↔ L4 key_memory_ids links (bidirectional link
    // stored on the card as linked L4 core row ids; L4 row keeps memory/card ids).
    {
        bool has_l4links = false;
        auto cols = query("PRAGMA table_info(mm_knowledge_cards)");
        for (const auto& c : cols) {
            if (jstr(c, "name", "") == "key_memory_ids_json") { has_l4links = true; break; }
        }
        if (!has_l4links) exec("ALTER TABLE mm_knowledge_cards ADD COLUMN key_memory_ids_json TEXT NOT NULL DEFAULT '[]'");
    }
}

Database::~Database() {
    if (db_) {
        sqlite3_close(db_);
        db_ = nullptr;
    }
}

void Database::exec_script(const std::string& sql) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    char* err = nullptr;
    if (sqlite3_exec(db_, sql.c_str(), nullptr, nullptr, &err) != SQLITE_OK) {
        std::string msg = err ? err : "sql error";
        if (err) sqlite3_free(err);
        throw std::runtime_error("sqlite: " + msg);
    }
}

void Database::bind(sqlite3_stmt* stmt, const json& params) {
    if (params.is_null()) return;
    if (!params.is_array()) throw std::runtime_error("sql params must be an array");
    int idx = 1;
    for (const auto& p : params) {
        if (p.is_null()) {
            sqlite3_bind_null(stmt, idx++);
        } else if (p.is_boolean()) {
            sqlite3_bind_int(stmt, idx++, p.get<bool>() ? 1 : 0);
        } else if (p.is_number_integer()) {
            sqlite3_bind_int64(stmt, idx++, p.get<int64_t>());
        } else if (p.is_number_unsigned()) {
            sqlite3_bind_int64(stmt, idx++, static_cast<int64_t>(p.get<uint64_t>()));
        } else if (p.is_number_float()) {
            sqlite3_bind_double(stmt, idx++, p.get<double>());
        } else if (p.is_string()) {
            const std::string& s = p.get_ref<const std::string&>();
            sqlite3_bind_text(stmt, idx++, s.c_str(), static_cast<int>(s.size()), SQLITE_TRANSIENT);
        } else {
            std::string s = jdump(p);
            sqlite3_bind_text(stmt, idx++, s.c_str(), static_cast<int>(s.size()), SQLITE_TRANSIENT);
        }
    }
}

void Database::exec(const std::string& sql, const json& params) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    sqlite3_stmt* stmt = nullptr;
    if (sqlite3_prepare_v2(db_, sql.c_str(), -1, &stmt, nullptr) != SQLITE_OK) {
        std::string msg = sqlite3_errmsg(db_);
        throw std::runtime_error("sqlite prepare: " + msg + " :: " + sql.substr(0, 160));
    }
    try {
        bind(stmt, params);
        int rc = sqlite3_step(stmt);
        if (rc != SQLITE_DONE && rc != SQLITE_ROW) {
            std::string msg = sqlite3_errmsg(db_);
            sqlite3_finalize(stmt);
            throw std::runtime_error("sqlite step: " + msg + " :: " + sql.substr(0, 160));
        }
    } catch (...) {
        sqlite3_finalize(stmt);
        throw;
    }
    sqlite3_finalize(stmt);
}

std::vector<json> Database::query(const std::string& sql, const json& params) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::vector<json> out;
    sqlite3_stmt* stmt = nullptr;
    if (sqlite3_prepare_v2(db_, sql.c_str(), -1, &stmt, nullptr) != SQLITE_OK) {
        std::string msg = sqlite3_errmsg(db_);
        throw std::runtime_error("sqlite prepare: " + msg + " :: " + sql.substr(0, 160));
    }
    try {
        bind(stmt, params);
        while (true) {
            int rc = sqlite3_step(stmt);
            if (rc == SQLITE_ROW) {
                json row = json::object();
                int n = sqlite3_column_count(stmt);
                for (int i = 0; i < n; ++i) {
                    std::string name = col_name(stmt, i);
                    switch (sqlite3_column_type(stmt, i)) {
                        case SQLITE_INTEGER:
                            row[name] = static_cast<int64_t>(sqlite3_column_int64(stmt, i));
                            break;
                        case SQLITE_FLOAT:
                            row[name] = sqlite3_column_double(stmt, i);
                            break;
                        case SQLITE_NULL:
                            row[name] = nullptr;
                            break;
                        case SQLITE_BLOB: {
                            const void* blob = sqlite3_column_blob(stmt, i);
                            int bytes = sqlite3_column_bytes(stmt, i);
                            row[name] = std::string(static_cast<const char*>(blob), static_cast<size_t>(bytes));
                            break;
                        }
                        default: {
                            const unsigned char* txt = sqlite3_column_text(stmt, i);
                            int bytes = sqlite3_column_bytes(stmt, i);
                            row[name] = txt ? std::string(reinterpret_cast<const char*>(txt), static_cast<size_t>(bytes)) : "";
                            break;
                        }
                    }
                }
                out.push_back(std::move(row));
            } else if (rc == SQLITE_DONE) {
                break;
            } else {
                std::string msg = sqlite3_errmsg(db_);
                sqlite3_finalize(stmt);
                throw std::runtime_error("sqlite step: " + msg);
            }
        }
    } catch (...) {
        sqlite3_finalize(stmt);
        throw;
    }
    sqlite3_finalize(stmt);
    return out;
}

std::optional<json> Database::one(const std::string& sql, const json& params) {
    auto rows = query(sql, params);
    if (rows.empty()) return std::nullopt;
    return rows.front();
}

int64_t Database::scalar_int(const std::string& sql, const json& params) {
    auto rows = query(sql, params);
    if (rows.empty()) return 0;
    for (auto& [k, v] : rows.front().items()) {
        (void)k;
        if (v.is_number_integer()) return v.get<int64_t>();
        if (v.is_number_float()) return static_cast<int64_t>(v.get<double>());
        if (v.is_string()) {
            try { return std::stoll(v.get<std::string>()); } catch (...) { return 0; }
        }
        return 0;
    }
    return 0;
}

std::string Database::scalar_text(const std::string& sql, const json& params) {
    auto rows = query(sql, params);
    if (rows.empty()) return "";
    for (auto& [k, v] : rows.front().items()) {
        (void)k;
        if (v.is_string()) return v.get<std::string>();
        if (v.is_number_integer()) return std::to_string(v.get<int64_t>());
        if (v.is_number_float()) return std::to_string(v.get<double>());
        if (v.is_boolean()) return v.get<bool>() ? "1" : "0";
        return "";
    }
    return "";
}

}  // namespace galaxy
