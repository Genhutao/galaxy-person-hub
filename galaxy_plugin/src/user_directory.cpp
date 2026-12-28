#include "hub.hpp"

#include <algorithm>
#include <map>
#include <set>

namespace galaxy {

namespace {

std::string s_of(const json& j, const char* k, const std::string& def = "") {
    return jstr(j, k, def);
}

std::string lower_s(const std::string& s) { return to_lower_ascii(s); }

std::vector<std::string> clean_tags(const json& arr, int max_items = 12, bool* capped = nullptr) {
    std::vector<std::string> out;
    if (capped) *capped = false;
    if (!arr.is_array()) return out;
    std::set<std::string> seen;
    for (const auto& item : arr) {
        std::string t = trim(item.is_string() ? item.get<std::string>() : item.dump());
        if (t.empty()) continue;
        if (utf8_len(t) > 24) t = utf8_truncate(t, 24);
        std::string low = lower_s(t);
        if (seen.insert(low).second) {
            if (static_cast<int>(out.size()) >= max_items) {
                if (capped) *capped = true;
                break;
            }
            out.push_back(t);
        }
    }
    return out;
}

std::string tags_json_of(const std::vector<std::string>& tags) { return jdump(json(tags)); }

std::string derive_chat_key(const json& row, const json& meta) {
    std::string ck = trim(s_of(meta, "chat_key"));
    if (!ck.empty()) return ck;
    std::string kind = lower_s(trim(s_of(meta, "kind")));
    std::string gid = trim(s_of(meta, "group_id"));
    if (gid == "0") gid.clear();
    if (!gid.empty()) return "group:" + gid;
    if (kind == "group") {
        std::string ch = trim(s_of(row, "channel"));
        if (!ch.empty()) return "group:" + ch;
    }
    std::string uid = trim(s_of(row, "user_id"));
    if (uid.empty()) uid = trim(s_of(meta, "user_id"));
    if (!uid.empty()) return "private:" + uid;
    std::string ch = trim(s_of(row, "channel"));
    if (!ch.empty()) return "private:" + ch;
    std::string tid = trim(s_of(row, "thread_id"));
    if (!tid.empty()) return "thread:" + tid;
    return std::string();
}

std::string derive_display_name(const std::string& platform, const std::string& chat_key,
                                const json& meta, const json& row) {
    if (chat_key.rfind("group:", 0) == 0) {
        for (const char* k : {"chat_name", "group_name", "title"}) {
            std::string v = trim(s_of(meta, k));
            if (!v.empty()) return v;
        }
        return "群 " + chat_key.substr(6);
    }
    if (chat_key.rfind("private:", 0) == 0) {
        std::string meta_name = trim(s_of(meta, "nickname", s_of(meta, "sender_name")));
        if (!meta_name.empty()) return meta_name;
        std::string sender = trim(s_of(row, "sender"));
        if (!sender.empty()) return sender;
        std::string ext = chat_key.substr(8);
        return platform == "qq" ? ("QQ " + ext) : ext;
    }
    std::string sender = trim(s_of(row, "sender"));
    return sender.empty() ? (platform + " 联系人") : sender;
}

json make_base_entry(const std::string& key, const std::string& platform, const std::string& external_id,
                     const std::string& chat_key, const std::string& name, const std::string& group_label,
                     const std::string& source) {
    return json{
        {"id", "auto_" + hash_short(key, 12)},
        {"profile_key", key},
        {"platform", platform},
        {"external_id", external_id},
        {"chat_key", chat_key},
        {"display_name", name},
        {"group_label", group_label},
        {"tags", json::array()},
        {"notes", ""},
        {"closeness", 0.5},
        {"trust", 0.5},
        {"priority", "normal"},
        {"pinned", false},
        {"starred", false},
        {"muted", false},
        {"archived", false},
        {"order_index", 0},
        {"extra", json::object()},
        {"source", source},
        {"saved", source == "system"},
        {"unread", 0},
        {"message_count", 0},
        {"thread_ids", json::array()},
        {"thread_count", 0},
        {"last_message", ""},
        {"last_message_at", ""},
        {"role_name", ""},
        {"created_at", ""},
        {"updated_at", ""},
    };
}

void append_thread_id(json& entry, const std::string& tid) {
    if (tid.empty()) return;
    json ids = entry.value("thread_ids", json::array());
    for (const auto& x : ids) {
        if (x.is_string() && x.get<std::string>() == tid) return;
    }
    if (ids.size() < 30) ids.push_back(tid);
    entry["thread_ids"] = ids;
    entry["thread_count"] = static_cast<int>(ids.size());
}

void apply_saved_row_to_entry(json& entry, const json& row, bool mark_saved = true) {
    if (!row.is_object()) return;
    std::string name = trim(s_of(row, "display_name"));
    if (!name.empty()) entry["display_name"] = name;
    std::string grp = trim(s_of(row, "group_label"));
    entry["group_label"] = grp.empty() ? "未分组" : grp;
    entry["tags"] = jload(s_of(row, "tags_json", "[]"), json::array());
    entry["notes"] = s_of(row, "notes");
    entry["closeness"] = jnum(row, "closeness", 0.5);
    entry["trust"] = jnum(row, "trust", 0.5);
    entry["priority"] = s_of(row, "priority", "normal");
    entry["pinned"] = jbool(row, "pinned", false);
    entry["starred"] = jbool(row, "starred", false);
    entry["muted"] = jbool(row, "muted", false);
    entry["archived"] = jbool(row, "archived", false);
    entry["order_index"] = jint(row, "order_index", 0);
    json extra = jload(s_of(row, "extra_json", "{}"), json::object());
    entry["extra"] = extra.is_object() ? extra : json::object();
    entry["id"] = s_of(row, "id", jstr(entry, "id"));
    entry["created_at"] = s_of(row, "created_at");
    if (!s_of(row, "updated_at").empty()) entry["updated_at"] = s_of(row, "updated_at");
    if (mark_saved) {
        if (entry.value("source", "") != "system") entry["source"] = "manual";
        entry["saved"] = true;
    }
}

std::vector<json> collect_merged_entries(Database& db, PersonaStore& persona, ThreadRegistry& threads) {
    std::map<std::string, json> by_key;

    // (1) Owner card from persona attachment projection.
    json groups = persona.get().value("groups", json::object());
    json att = groups.value("attachment", json::object());
    json owner = make_base_entry("self:owner", "self", "owner", "", "主用户（我）", "特别关注", "system");
    owner["closeness"] = clampd(jnum(att, "closeness_need", 0.5), 0.0, 1.0);
    owner["trust"] = clampd(jnum(att, "trust_default", 0.5), 0.0, 1.0);
    owner["tags"] = json::array({"本人"});
    owner["notes"] = "本机对话主用户（亲密度/信任与依恋关系槽联动）";
    {
        auto uev = db.query("SELECT thread_id, payload_json FROM events WHERE topic='user_message' ORDER BY rowid DESC LIMIT 1000");
        int count = 0;
        std::string last_text, last_at;
        json tids = json::array();
        std::set<std::string> seen_t;
        for (const auto& e : uev) {
            json p = jload(s_of(e, "payload_json", "{}"), json::object());
            std::string pl = lower_s(s_of(p, "platform"));
            if (pl == "qq" || pl == "wechat" || pl == "telegram" || pl == "bilibili") continue;
            std::string txt = trim(s_of(p, "text"));
            if (txt.empty()) continue;
            ++count;
            if (last_text.empty()) {
                last_text = txt;
                last_at = s_of(e, "occurred_at");
            }
            std::string tid = s_of(e, "thread_id");
            if (!tid.empty() && seen_t.insert(tid).second && tids.size() < 30) tids.push_back(tid);
        }
        owner["message_count"] = count;
        owner["thread_ids"] = tids;
        owner["thread_count"] = static_cast<int>(tids.size());
        owner["last_message"] = utf8_truncate(last_text, 120);
        owner["last_message_at"] = last_at;
        if (!last_at.empty()) owner["updated_at"] = last_at;
    }
    by_key["self:owner"] = owner;

    // (2) phone_messages aggregation (QQ / external platform contacts & groups).
    auto msgs = db.query("SELECT * FROM phone_messages ORDER BY rowid ASC LIMIT 20000");
    for (const auto& r : msgs) {
        std::string platform = lower_s(s_of(r, "platform", "qq"));
        if (platform.empty()) platform = "qq";
        json meta = jload(s_of(r, "meta_json", "{}"), json::object());
        if (!meta.is_object()) meta = json::object();
        std::string ck = derive_chat_key(r, meta);
        if (ck.empty()) continue;
        std::string key = platform + ":" + ck;
        if (!by_key.count(key)) {
            std::string ext_id = s_of(r, "user_id");
            if (ck.rfind("private:", 0) == 0) ext_id = ck.substr(8);
            else if (ck.rfind("group:", 0) == 0) ext_id = ck.substr(6);
            std::string def_grp = ck.rfind("group:", 0) == 0 ? "群聊" : "未分组";
            by_key[key] = make_base_entry(key, platform, ext_id, ck,
                                          derive_display_name(platform, ck, meta, r), def_grp, "auto");
        }
        json& e = by_key[key];
        if (!e.value("saved", false)) {
            std::string cur = s_of(e, "display_name");
            std::string nicer = derive_display_name(platform, ck, meta, r);
            if ((cur.rfind("QQ ", 0) == 0 || cur.rfind("群 ", 0) == 0) && !nicer.empty()) {
                e["display_name"] = nicer;
            }
        }
        e["message_count"] = jint(e, "message_count", 0) + 1;
        std::string st = lower_s(s_of(r, "status"));
        if (st == "pending" || st == "unread") e["unread"] = jint(e, "unread", 0) + 1;
        e["last_message"] = utf8_truncate(s_of(r, "content"), 120);
        std::string at = s_of(r, "received_at", s_of(r, "updated_at"));
        e["last_message_at"] = at;
        e["updated_at"] = at;
        append_thread_id(e, s_of(r, "thread_id"));
    }

    // (3) QQ threads that exist in threads but not phone_messages (e.g. replied-only).
    // Skip any thread already linked to a message-derived entry: QQ group ingress
    // threads are titled "qq/<sender>" too, so title alone cannot distinguish
    // private chats from group senders.
    std::set<std::string> known_tids;
    for (const auto& kv : by_key) {
        for (const auto& t : kv.second.value("thread_ids", json::array())) {
            if (t.is_string()) known_tids.insert(t.get<std::string>());
        }
    }
    auto qths = db.query("SELECT * FROM threads WHERE id LIKE 'thr_qq_%' OR title LIKE 'qq/%' ORDER BY updated_at DESC LIMIT 500");
    for (const auto& t : qths) {
        std::string tid = s_of(t, "id");
        if (known_tids.count(tid)) continue;
        std::string title = trim(s_of(t, "title"));
        std::string ext_id;
        if (title.rfind("qq/", 0) == 0) ext_id = trim(title.substr(3));
        if (ext_id.empty()) {
            // id thr_qq_<hash>: keep only if title gave us an id, else skip to avoid hash ids.
            continue;
        }
        std::string ck = "private:" + ext_id;
        std::string key = "qq:" + ck;
        if (!by_key.count(key)) {
            by_key[key] = make_base_entry(key, "qq", ext_id, ck, "QQ " + ext_id, "未分组", "auto");
        }
        append_thread_id(by_key[key], s_of(t, "id"));
        if (s_of(by_key[key], "last_message").empty()) {
            by_key[key]["last_message"] = utf8_truncate(s_of(t, "summary"), 120);
            by_key[key]["last_message_at"] = s_of(t, "updated_at");
        }
    }

    // (4) Saved manual profiles merge/override.
    auto saved = db.query("SELECT * FROM user_profiles ORDER BY rowid ASC");
    for (const auto& row : saved) {
        std::string key = trim(s_of(row, "profile_key"));
        if (key.empty()) continue;
        if (!by_key.count(key)) {
            std::string platform = lower_s(s_of(row, "platform", "custom"));
            std::string ck = s_of(row, "chat_key");
            std::string ext = s_of(row, "external_id");
            std::string grp = s_of(row, "group_label", "未分组");
            std::string name = s_of(row, "display_name");
            if (name.empty()) name = ext.empty() ? key : ext;
            by_key[key] = make_base_entry(key, platform.empty() ? "custom" : platform, ext, ck, name,
                                          grp.empty() ? "未分组" : grp, "manual");
            // For phone-linked rows without messages in this DB, still carry message stats if any.
        }
        apply_saved_row_to_entry(by_key[key], row, true);
        // Fill display name from phone stats if saved name was left empty.
    }

    // Attach active role names for linked threads.
    for (auto& kv : by_key) {
        json& e = kv.second;
        auto tids = e.value("thread_ids", json::array());
        for (const auto& t : tids) {
            if (!t.is_string()) continue;
            auto role = threads.active_role(t.get<std::string>());
            if (role && !s_of(*role, "name").empty()) {
                e["role_name"] = s_of(*role, "name");
                break;
            }
        }
    }

    std::vector<json> out;
    out.reserve(by_key.size());
    for (auto& kv : by_key) out.push_back(kv.second);
    return out;
}


}  // namespace

// ---------------------------------------------------------------------------
// Directory list
// ---------------------------------------------------------------------------

json PersonHub::users_list(const std::string& q, const std::string& group, const std::string& platform,
                           const std::string& tag, bool include_archived, const std::string& sort) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    auto all = collect_merged_entries(db_, persona_, threads_);
    std::string ql = lower_s(trim(q));
    std::string group_f = trim(group);
    std::string plat_f = lower_s(trim(platform));
    std::string tag_f = trim(tag);

    json groups_stat = json::array();
    json tags_stat = json::array();
    std::map<std::string, int> group_counts;
    std::map<std::string, int> tag_counts;
    std::map<std::string, int> platform_counts;
    int pinned_n = 0, unread_sum = 0, manual_n = 0, contact_n = 0, qq_group_n = 0;

    std::vector<json> filtered;
    filtered.reserve(all.size());
    for (const auto& u : all) {
        if (!include_archived && jbool(u, "archived", false)) continue;
        std::string plat = s_of(u, "platform");
        if (plat_f.empty() || plat == plat_f) {
            if (plat == "self") group_counts["特别关注"];  // counted below with group map
            std::string g = s_of(u, "group_label", "未分组");
            group_counts[g] += 1;
            for (const auto& t : u.value("tags", json::array())) {
                if (t.is_string()) tag_counts[t.get<std::string>()] += 1;
            }
            platform_counts[plat] += 1;
            if (jbool(u, "pinned", false)) ++pinned_n;
            unread_sum += jint(u, "unread", 0);
            if (jbool(u, "saved", false) && u.value("source", "") != "system") ++manual_n;
            if (u.value("profile_key", "") != "self:owner") ++contact_n;
            std::string ck = s_of(u, "chat_key");
            if (plat == "qq" && ck.rfind("group:", 0) == 0) ++qq_group_n;
        }

        if (!group_f.empty() && group_f != "全部" && s_of(u, "group_label") != group_f) continue;
        if (!plat_f.empty() && s_of(u, "platform") != plat_f) continue;
        if (!tag_f.empty() && tag_f != "全部") {
            bool has_tag = false;
            for (const auto& t : u.value("tags", json::array())) {
                if (t.is_string() && lower_s(t.get<std::string>()) == lower_s(tag_f)) has_tag = true;
            }
            if (!has_tag) continue;
        }
        if (!ql.empty()) {
            std::string hay = lower_s(s_of(u, "display_name") + " " + s_of(u, "external_id") + " " +
                                      s_of(u, "profile_key") + " " + s_of(u, "notes") + " " +
                                      s_of(u, "last_message") + " " + u.value("tags", json::array()).dump());
            if (hay.find(ql) == std::string::npos) continue;
        }
        filtered.push_back(u);
    }

    std::string sort_key = lower_s(trim(sort));
    std::sort(filtered.begin(), filtered.end(), [&](const json& a, const json& b) {
        if (sort_key == "order") {
            int oa = jint(a, "order_index", 0), ob = jint(b, "order_index", 0);
            if (oa != ob) return oa < ob;
            if (jbool(a, "pinned") != jbool(b, "pinned")) return jbool(a, "pinned") > jbool(b, "pinned");
            return s_of(a, "display_name") < s_of(b, "display_name");
        }
        if (jbool(a, "pinned") != jbool(b, "pinned")) return jbool(a, "pinned") > jbool(b, "pinned");
        if (sort_key == "name") return lower_s(s_of(a, "display_name")) < lower_s(s_of(b, "display_name"));
        if (sort_key == "closeness") {
            double ca = jnum(a, "closeness", 0), cb = jnum(b, "closeness", 0);
            if (std::abs(ca - cb) > 1e-9) return ca > cb;
        }
        if (sort_key == "unread") {
            int ua = jint(a, "unread"), ub = jint(b, "unread");
            if (ua != ub) return ua > ub;
        }
        if (jbool(a, "starred") != jbool(b, "starred")) return jbool(a, "starred") > jbool(b, "starred");
        std::string ta = s_of(a, "last_message_at").empty() ? s_of(a, "updated_at") : s_of(a, "last_message_at");
        std::string tb = s_of(b, "last_message_at").empty() ? s_of(b, "updated_at") : s_of(b, "last_message_at");
        if (ta != tb) return ta > tb;
        int oa = jint(a, "order_index", 0), ob = jint(b, "order_index", 0);
        if (oa != ob) return oa < ob;
        return s_of(a, "profile_key") < s_of(b, "profile_key");
    });

    for (const auto& kv : group_counts) groups_stat.push_back({{"name", kv.first}, {"count", kv.second}});
    std::sort(groups_stat.begin(), groups_stat.end(), [](const json& a, const json& b) {
        if (jint(a, "count") != jint(b, "count")) return jint(a, "count") > jint(b, "count");
        return s_of(a, "name") < s_of(b, "name");
    });
    for (const auto& kv : tag_counts) tags_stat.push_back({{"name", kv.first}, {"count", kv.second}});
    std::sort(tags_stat.begin(), tags_stat.end(), [](const json& a, const json& b) {
        if (jint(a, "count") != jint(b, "count")) return jint(a, "count") > jint(b, "count");
        return s_of(a, "name") < s_of(b, "name");
    });

    json items = json::array();
    for (const auto& u : filtered) items.push_back(u);
    json plat_obj = json::object();
    for (const auto& kv : platform_counts) plat_obj[kv.first] = kv.second;
    return json{
        {"ok", true}, {"total", static_cast<int>(items.size())}, {"count", static_cast<int>(items.size())},
        {"items", items}, {"groups", groups_stat}, {"tags", tags_stat},
        {"summary", {{"total", contact_n + 1}, {"total_non_system", contact_n}, {"users", contact_n},
                     {"manual_count", manual_n}, {"contacts", contact_n - qq_group_n}, {"groups_qq", qq_group_n},
                     {"pinned", pinned_n}, {"unread_total", unread_sum}, {"platforms", plat_obj}}},
    };
}

// ---------------------------------------------------------------------------
// Write helpers
// ---------------------------------------------------------------------------

namespace {

json load_saved_row_by_id_or_key(Database& db, const std::string& id_or_key) {
    std::string s = trim(id_or_key);
    if (s.empty()) return nullptr;
    auto r = db.one("SELECT * FROM user_profiles WHERE id=?", json::array({s}));
    if (r) return *r;
    return db.one("SELECT * FROM user_profiles WHERE profile_key=?", json::array({s})).value_or(json(nullptr));
}


std::string make_new_profile_key(const std::string& platform, const std::string& chat_key,
                                 const std::string& external_id) {
    std::string pl = lower_s(platform.empty() ? "custom" : platform);
    std::string ck = trim(chat_key);
    if (ck.empty() && !trim(external_id).empty()) {
        if (ck.rfind("private:", 0) == 0 || ck.rfind("group:", 0) == 0) ck = trim(external_id);
        else ck = "private:" + trim(external_id);
    }
    if (!ck.empty()) return pl + ":" + ck;
    return pl + ":custom:" + hash_short(new_id("cust") + now_iso(), 10);
}

json upsert_profile_row(Database& db, const json& existing, const json& patch, bool create_mode, json* err) {
    json row = existing.is_object() ? existing : json::object();
    std::string now = now_iso();
    bool is_new = !existing.is_object() || s_of(existing, "id").empty();
    std::vector<std::string> warnings;

    if (is_new) {
        row["id"] = "up_" + new_id("u").substr(2);
        row["created_at"] = now;
        row["profile_key"] = trim(s_of(patch, "profile_key"));
        row["platform"] = lower_s(trim(s_of(patch, "platform", "custom")));
        if (s_of(row, "platform").empty()) row["platform"] = "custom";
        row["external_id"] = trim(s_of(patch, "external_id"));
        row["chat_key"] = trim(s_of(patch, "chat_key"));
        if (s_of(row, "chat_key").empty() && s_of(row, "platform") == "qq" && !s_of(row, "external_id").empty()) {
            std::string pk = trim(s_of(patch, "kind", "private"));
            row["chat_key"] = (pk == "group" ? "group:" : "private:") + s_of(row, "external_id");
        }
        row["display_name"] = "";
        row["group_label"] = "未分组";
        row["tags_json"] = "[]";
        row["notes"] = "";
        row["closeness"] = 0.5;
        row["trust"] = 0.5;
        row["priority"] = "normal";
        row["pinned"] = 0;
        row["starred"] = 0;
        row["muted"] = 0;
        row["archived"] = 0;
        row["order_index"] = 0;
        row["extra_json"] = "{}";
    }

    std::string profile_key = trim(s_of(patch, "profile_key", s_of(row, "profile_key")));
    if (is_new || patch.contains("profile_key")) {
        if (profile_key.empty()) {
            std::string ck = trim(s_of(patch, "chat_key", s_of(row, "chat_key")));
            std::string ext = trim(s_of(patch, "external_id", s_of(row, "external_id")));
            profile_key = make_new_profile_key(s_of(patch, "platform", s_of(row, "platform")), ck, ext);
        }
    }
    row["profile_key"] = profile_key;
    if (patch.contains("platform")) {
        std::string pl = lower_s(trim(s_of(patch, "platform")));
        if (pl.empty()) pl = "custom";
        row["platform"] = pl;
    }
    if (patch.contains("external_id")) row["external_id"] = trim(s_of(patch, "external_id"));
    if (patch.contains("chat_key")) row["chat_key"] = trim(s_of(patch, "chat_key"));
    if (s_of(row, "chat_key").empty() && !s_of(row, "external_id").empty() && s_of(row, "platform") == "qq") {
        row["chat_key"] = "private:" + s_of(row, "external_id");
    }

    if (patch.contains("display_name") || patch.contains("name")) {
        std::string name = trim(s_of(patch, "display_name", s_of(patch, "name")));
        if (name.empty()) {
            *err = json{{"code", "bad_request"}, {"error", "display_name 不能为空"}};
            return nullptr;
        }
        if (utf8_len(name) > 60) name = utf8_truncate(name, 60);
        row["display_name"] = name;
    } else if (trim(s_of(row, "display_name")).empty()) {
        std::string ext = trim(s_of(row, "external_id"));
        row["display_name"] = ext.empty() ? "联系人" : ext;
    }

    if (patch.contains("group_label") || patch.contains("group")) {
        std::string g = trim(s_of(patch, "group_label", s_of(patch, "group")));
        if (g.empty()) g = "未分组";
        row["group_label"] = utf8_truncate(g, 30);
    }
    if (patch.contains("notes")) row["notes"] = utf8_truncate(s_of(patch, "notes"), 1000);

    if (patch.contains("tags")) {
        if (!patch["tags"].is_array()) {
            *err = json{{"code", "bad_request"}, {"error", "tags 必须是字符串数组"}};
            return nullptr;
        }
        bool capped = false;
        auto ts = clean_tags(patch["tags"], 12, &capped);
        row["tags_json"] = tags_json_of(ts);
        if (capped) warnings.push_back("tags_capped_to_12");
    }
    // add_tags / remove_tags apply after tags if both given.
    if (patch.contains("add_tags") || patch.contains("remove_tags")) {
        std::vector<std::string> cur = clean_tags(jload(s_of(row, "tags_json", "[]"), json::array()), 50);
        auto rm = clean_tags(patch.value("remove_tags", json::array()), 50);
        if (patch.contains("remove_tags")) {
            std::vector<std::string> kept;
            for (const auto& t : cur) {
                bool removed = false;
                for (const auto& r : rm) if (lower_s(t) == lower_s(r)) removed = true;
                if (!removed) kept.push_back(t);
            }
            cur = kept;
        }
        json merged = json(cur);
        if (patch.contains("add_tags")) {
            if (!patch["add_tags"].is_array()) {
                *err = json{{"code", "bad_request"}, {"error", "add_tags 必须是字符串数组"}};
                return nullptr;
            }
            for (const auto& x : patch["add_tags"]) merged.push_back(x);
        }
        bool capped = false;
        auto ts = clean_tags(merged, 12, &capped);
        row["tags_json"] = tags_json_of(ts);
        if (capped) warnings.push_back("tags_capped_to_12");
    }

    if (patch.contains("closeness")) row["closeness"] = clampd(jnum(patch, "closeness", 0.5), 0.0, 1.0);
    if (patch.contains("trust")) row["trust"] = clampd(jnum(patch, "trust", 0.5), 0.0, 1.0);
    if (patch.contains("priority")) {
        std::string pr = lower_s(trim(s_of(patch, "priority")));
        if (pr != "high" && pr != "normal" && pr != "low") pr = "normal";
        row["priority"] = pr;
    }
    if (patch.contains("pinned")) row["pinned"] = jbool(patch, "pinned") ? 1 : 0;
    if (patch.contains("starred")) row["starred"] = jbool(patch, "starred") ? 1 : 0;
    if (patch.contains("muted")) row["muted"] = jbool(patch, "muted") ? 1 : 0;
    if (patch.contains("archived")) row["archived"] = jbool(patch, "archived") ? 1 : 0;
    if (patch.contains("order_index")) row["order_index"] = jint(patch, "order_index", 0);

    if (patch.contains("extra") && patch["extra"].is_object()) {
        json ex = jload(s_of(row, "extra_json", "{}"), json::object());
        if (!ex.is_object()) ex = json::object();
        for (auto it = patch["extra"].begin(); it != patch["extra"].end(); ++it) ex[it.key()] = it.value();
        row["extra_json"] = jdump(ex);
    }

    row["updated_at"] = now;
    if (is_new) {
        db.exec("INSERT INTO user_profiles(id,profile_key,platform,external_id,chat_key,display_name,group_label,"
                "tags_json,notes,closeness,trust,priority,pinned,starred,muted,archived,order_index,extra_json,"
                "created_at,updated_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                json::array({s_of(row, "id"), s_of(row, "profile_key"), s_of(row, "platform"),
                             s_of(row, "external_id"), s_of(row, "chat_key"), s_of(row, "display_name"),
                             s_of(row, "group_label"), s_of(row, "tags_json", "[]"), s_of(row, "notes"),
                             jnum(row, "closeness", 0.5), jnum(row, "trust", 0.5), s_of(row, "priority", "normal"),
                             jint(row, "pinned", 0), jint(row, "starred", 0), jint(row, "muted", 0),
                             jint(row, "archived", 0), jint(row, "order_index", 0), s_of(row, "extra_json", "{}"),
                             s_of(row, "created_at", now), now}));
    } else {
        db.exec("UPDATE user_profiles SET profile_key=?,platform=?,external_id=?,chat_key=?,display_name=?,group_label=?,"
                "tags_json=?,notes=?,closeness=?,trust=?,priority=?,pinned=?,starred=?,muted=?,archived=?,order_index=?,"
                "extra_json=?,updated_at=? WHERE id=?",
                json::array({s_of(row, "profile_key"), s_of(row, "platform"), s_of(row, "external_id"),
                             s_of(row, "chat_key"), s_of(row, "display_name"), s_of(row, "group_label"),
                             s_of(row, "tags_json", "[]"), s_of(row, "notes"),
                             jnum(row, "closeness", 0.5), jnum(row, "trust", 0.5), s_of(row, "priority", "normal"),
                             jint(row, "pinned", 0), jint(row, "starred", 0), jint(row, "muted", 0),
                             jint(row, "archived", 0), jint(row, "order_index", 0), s_of(row, "extra_json", "{}"),
                             now, s_of(row, "id")}));
    }
    if (err) (*err)["warnings"] = json(warnings);
    return row;
}

json find_aggregated_summary(const std::vector<json>& all, const std::string& id, const std::string& profile_key) {
    for (const auto& u : all) {
        if (s_of(u, "profile_key") == profile_key || (!id.empty() && s_of(u, "id") == id)) return u;
    }
    return json(nullptr);
}

// Synthesize an auto entry from a well-formed profile key when no live message
// or saved row exists yet (e.g. POST /api/users/qq:group:123456 from the UI).
json entry_from_profile_key(const std::string& raw_key) {
    std::string key = trim(raw_key);
    auto pos = key.find(':');
    if (pos == std::string::npos || pos == 0) return nullptr;
    std::string pl = lower_s(key.substr(0, pos));
    std::string rest = key.substr(pos + 1);
    if (rest.empty() || pl == "self") return nullptr;
    if (pl == "qq" && rest.rfind("private:", 0) == 0) {
        std::string ext = rest.substr(8);
        if (ext.empty()) return nullptr;
        return make_base_entry(key, "qq", ext, rest, "QQ " + ext, "未分组", "auto");
    }
    if (pl == "qq" && rest.rfind("group:", 0) == 0) {
        std::string ext = rest.substr(6);
        if (ext.empty()) return nullptr;
        return make_base_entry(key, "qq", ext, rest, "群 " + ext, "群聊", "auto");
    }
    return make_base_entry(key, pl, rest, "", rest, "未分组", "auto");
}

}  // namespace

json PersonHub::user_upsert(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    if (!body.is_object()) throw ApiError(400, "bad_request", "body must be an object");
    std::string key = trim(s_of(body, "profile_key"));
    json existing = nullptr;
    if (!key.empty()) {
        existing = load_saved_row_by_id_or_key(db_, key);
        if (existing.is_null()) {
            // Reuse defaults from an auto-discovered entry with the same profile_key if present.
            auto all = collect_merged_entries(db_, persona_, threads_);
            for (const auto& u : all) {
                if (s_of(u, "profile_key") == key) {
                    json seed = body;
                    if (!seed.contains("display_name") && !seed.contains("name")) seed["display_name"] = s_of(u, "display_name");
                    if (!seed.contains("platform")) seed["platform"] = s_of(u, "platform");
                    if (!seed.contains("external_id")) seed["external_id"] = s_of(u, "external_id");
                    if (!seed.contains("chat_key")) seed["chat_key"] = s_of(u, "chat_key");
                    json err = json::object();
                    json saved = upsert_profile_row(db_, json(nullptr), seed, true, &err);
                    if (!saved.is_object()) throw ApiError(400, s_of(err, "code", "bad_request"), s_of(err, "error"));
                    EventInput ev;
                    ev.topic = "user_profile_saved";
                    ev.producer = "user_directory";
                    ev.payload = {{"id", s_of(saved, "id")}, {"profile_key", s_of(saved, "profile_key")},
                                  {"display_name", s_of(saved, "display_name")}, {"created", true}};
                    events_.append(ev);
                    auto all2 = collect_merged_entries(db_, persona_, threads_);
                    return json{{"ok", true}, {"created", true},
                                {"user", find_aggregated_summary(all2, s_of(saved, "id"), s_of(saved, "profile_key"))},
                                {"warnings", err.value("warnings", json::array())}};
                }
            }
        }
    }
    std::string dn = trim(s_of(body, "display_name", s_of(body, "name")));
    if (dn.empty()) throw ApiError(400, "bad_request", "display_name 不能为空");
    bool created = existing.is_null();
    json err = json::object();
    json saved = upsert_profile_row(db_, existing, body, created, &err);
    if (!saved.is_object()) throw ApiError(400, s_of(err, "code", "bad_request"), s_of(err, "error"));

    EventInput ev;
    ev.topic = created ? "user_profile_saved" : "user_profile_updated";
    ev.producer = "user_directory";
    ev.payload = {{"id", s_of(saved, "id")}, {"profile_key", s_of(saved, "profile_key")},
                  {"display_name", s_of(saved, "display_name")}, {"group_label", s_of(saved, "group_label")},
                  {"created", created}};
    events_.append(ev);

    auto all = collect_merged_entries(db_, persona_, threads_);
    return json{{"ok", true}, {"created", created},
                {"user", find_aggregated_summary(all, s_of(saved, "id"), s_of(saved, "profile_key"))},
                {"warnings", err.value("warnings", json::array())}};
}

json PersonHub::user_patch(const std::string& id, const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string key_or_id = trim(id);
    if (key_or_id.empty()) throw ApiError(400, "bad_request", "id is required");
    if (!body.is_object()) throw ApiError(400, "bad_request", "body must be an object");
    json existing = load_saved_row_by_id_or_key(db_, key_or_id);
    if (existing.is_null()) {
        // Lazy materialize an auto-discovered user so drag-to-tag/group works on first touch.
        auto all = collect_merged_entries(db_, persona_, threads_);
        json found = find_aggregated_summary(all, key_or_id, key_or_id);
        if (found.is_null()) found = entry_from_profile_key(key_or_id);
        if (found.is_null()) throw ApiError(404, "not_found", "user profile not found: " + key_or_id);
        json seed = json::object();
        seed["profile_key"] = s_of(found, "profile_key");
        seed["platform"] = s_of(found, "platform");
        seed["external_id"] = s_of(found, "external_id");
        seed["chat_key"] = s_of(found, "chat_key");
        seed["display_name"] = s_of(found, "display_name");
        seed["group_label"] = s_of(found, "group_label");
        seed["tags"] = body.contains("tags") ? body["tags"] : found.value("tags", json::array());
        // Apply base patch fields from found, then body overrides via upsert_profile_row.
        json base_patch = seed;
        json base_err = json::object();
        existing = upsert_profile_row(db_, json(nullptr), base_patch, true, &base_err);
        if (!existing.is_object()) throw ApiError(400, "bad_request", "failed to materialize profile");
    }
    json merged_patch = body;
    if (!merged_patch.contains("profile_key")) merged_patch["profile_key"] = s_of(existing, "profile_key");
    json err = json::object();
    json saved = upsert_profile_row(db_, existing, merged_patch, false, &err);
    if (!saved.is_object()) throw ApiError(400, s_of(err, "code", "bad_request"), s_of(err, "error"));

    EventInput ev;
    ev.topic = "user_profile_updated";
    ev.producer = "user_directory";
    ev.payload = {{"id", s_of(saved, "id")}, {"profile_key", s_of(saved, "profile_key")},
                  {"display_name", s_of(saved, "display_name")}, {"group_label", s_of(saved, "group_label")},
                  {"tags", jload(s_of(saved, "tags_json", "[]"), json::array())}};
    events_.append(ev);

    auto all = collect_merged_entries(db_, persona_, threads_);
    return json{{"ok", true},
                {"user", find_aggregated_summary(all, s_of(saved, "id"), s_of(saved, "profile_key"))},
                {"warnings", err.value("warnings", json::array())}};
}

json PersonHub::users_batch(const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string action = lower_s(trim(s_of(body, "action")));
    static const std::set<std::string> allowed = {
        "tag", "untag", "set_group", "group", "pin", "unpin", "star", "unstar",
        "mute", "unmute", "archive", "unarchive", "reorder"};
    if (!allowed.count(action)) throw ApiError(400, "bad_request", "unsupported batch action: " + action);
    std::vector<std::string> keys = jstrs(body, "keys");
    if (keys.empty() && body.contains("orders") && body["orders"].is_array()) {
        for (const auto& o : body["orders"]) {
            std::string k = trim(s_of(o, "key", s_of(o, "profile_key", s_of(o, "id"))));
            if (!k.empty()) keys.push_back(k);
        }
    }
    if (keys.size() > 200) throw ApiError(400, "bad_request", "keys 最多 200 个");
    std::string tag = trim(s_of(body, "tag"));
    std::string group_label = trim(s_of(body, "group_label", s_of(body, "group")));
    if (action == "tag" && tag.empty()) throw ApiError(400, "bad_request", "tag 不能为空");

    std::vector<std::string> affected_ids;
    json out_users = json::array();
    int updated = 0;
    db_.transaction([&]() {
        auto all = collect_merged_entries(db_, persona_, threads_);
        for (size_t idx = 0; idx < keys.size(); ++idx) {
            std::string k = trim(keys[idx]);
            if (k.empty()) continue;
            json row = load_saved_row_by_id_or_key(db_, k);
            if (row.is_null()) {
                json found = find_aggregated_summary(all, k, k);
                if (found.is_null()) found = entry_from_profile_key(k);
                if (found.is_null()) continue;
                json seed = {{"profile_key", s_of(found, "profile_key")}, {"platform", s_of(found, "platform")},
                             {"external_id", s_of(found, "external_id")}, {"chat_key", s_of(found, "chat_key")},
                             {"display_name", s_of(found, "display_name")}, {"group_label", s_of(found, "group_label")},
                             {"tags", found.value("tags", json::array())}};
                json se = json::object();
                row = upsert_profile_row(db_, json(nullptr), seed, true, &se);
                if (!row.is_object()) continue;
            }
            json patch = json::object();
            if (action == "tag") {
                patch["add_tags"] = json::array({tag});
            } else if (action == "untag") {
                patch["remove_tags"] = json::array({tag});
            } else if (action == "set_group" || action == "group") {
                patch["group_label"] = group_label.empty() ? "未分组" : group_label;
            } else if (action == "pin") patch["pinned"] = true;
            else if (action == "unpin") patch["pinned"] = false;
            else if (action == "star") patch["starred"] = true;
            else if (action == "unstar") patch["starred"] = false;
            else if (action == "mute") patch["muted"] = true;
            else if (action == "unmute") patch["muted"] = false;
            else if (action == "archive") patch["archived"] = true;
            else if (action == "unarchive") patch["archived"] = false;
            else if (action == "reorder") {
                if (body.contains("orders") && body["orders"].is_array()) {
                    for (const auto& o : body["orders"]) {
                        std::string ok = trim(s_of(o, "key", s_of(o, "profile_key", s_of(o, "id"))));
                        if (ok == s_of(row, "profile_key") || ok == s_of(row, "id") || ok == k) {
                            patch["order_index"] = jint(o, "order_index", static_cast<int>(idx));
                        }
                    }
                }
                if (!patch.contains("order_index")) patch["order_index"] = static_cast<int>(idx);
            }
            json se = json::object();
            json saved = upsert_profile_row(db_, row, patch, false, &se);
            if (saved.is_object()) {
                ++updated;
                affected_ids.push_back(s_of(saved, "profile_key"));
            }
        }
    });
    auto after = collect_merged_entries(db_, persona_, threads_);
    for (const auto& pk : affected_ids) {
        json found = find_aggregated_summary(after, "", pk);
        if (!found.is_null()) out_users.push_back(found);
    }
    EventInput ev;
    ev.topic = "user_batch_updated";
    ev.producer = "user_directory";
    ev.payload = {{"action", action}, {"count", updated}, {"tag", tag}, {"group_label", group_label}};
    events_.append(ev);
    return json{{"ok", true}, {"action", action}, {"updated", updated}, {"users", out_users}};
}

// ---------------------------------------------------------------------------
// Detail & send message
// ---------------------------------------------------------------------------

json PersonHub::user_detail(const std::string& id) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string key = trim(id);
    auto all = collect_merged_entries(db_, persona_, threads_);
    json u = find_aggregated_summary(all, key, key);
    if (u.is_null()) {
        // Also allow lookup by internal user_profiles.id when entry exists.
        auto row = load_saved_row_by_id_or_key(db_, key);
        if (!row.is_null()) u = find_aggregated_summary(all, s_of(row, "id"), s_of(row, "profile_key"));
    }
    if (u.is_null()) throw ApiError(404, "not_found", "user not found: " + key);

    json tids = u.value("thread_ids", json::array());
    json related_threads = json::array();
    std::set<std::string> tid_set;
    for (const auto& t : tids) {
        std::string tid = t.is_string() ? t.get<std::string>() : "";
        if (tid.empty() || !tid_set.insert(tid).second) continue;
        auto th = threads_.get(tid);
        if (th) related_threads.push_back(*th);
        if (related_threads.size() >= 20) break;
    }

    std::vector<json> msgs;
    std::string ck = s_of(u, "chat_key");
    std::string plat = s_of(u, "platform");
    if (plat == "qq" && !ck.empty()) {
        msgs = db_.query("SELECT * FROM phone_messages WHERE platform='qq' ORDER BY rowid DESC LIMIT 400");
        std::vector<json> mine;
        for (const auto& m : msgs) {
            json meta = jload(s_of(m, "meta_json", "{}"), json::object());
            if (!meta.is_object()) meta = json::object();
            if (derive_chat_key(m, meta) == ck) {
                json clean = m;
                clean["meta"] = meta;
                clean.erase("meta_json");
                mine.push_back(clean);
            }
            if (mine.size() >= 20) break;
        }
        std::reverse(mine.begin(), mine.end());
        msgs = mine;
    } else {
        json tmp = json::array();
        for (const auto& tid : tids) {
            if (!tid.is_string()) continue;
            auto rows = db_.query("SELECT * FROM phone_messages WHERE thread_id=? ORDER BY rowid DESC LIMIT 5",
                                  json::array({tid.get<std::string>()}));
            for (const auto& m : rows) tmp.push_back(m);
        }
        std::sort(tmp.begin(), tmp.end(), [](const json& a, const json& b) {
            return s_of(a, "received_at") > s_of(b, "received_at");
        });
        for (size_t i = 0; i < tmp.size() && i < 20; ++i) {
            json m = tmp[i];
            m.erase("meta_json");
            msgs.push_back(m);
        }
        std::reverse(msgs.begin(), msgs.end());
    }
    json recent_messages = json::array();
    for (const auto& m : msgs) {
        json item = m;
        item["text"] = s_of(m, "content");
        item["at"] = s_of(m, "received_at");
        item["sender"] = s_of(m, "sender");
        item["direction"] = s_of(m, "status") == "replied" ? "out" : "in";
        recent_messages.push_back(item);
    }

    // Related memories: match thread_ids or non-generic name / QQ number cues.
    json memories = json::array();
    std::string ext = s_of(u, "external_id");
    std::string name = s_of(u, "display_name");
    auto mems = db_.query("SELECT * FROM memory WHERE status='active' AND tombstone=0 ORDER BY updated_at DESC LIMIT 500");
    for (const auto& m : mems) {
        bool hit = false;
        std::string mt = s_of(m, "thread_id");
        for (const auto& t : tid_set) if (mt == t) hit = true;
        std::string gist = s_of(m, "gist") + " " + s_of(m, "detail") + " " + s_of(m, "cues_json");
        if (ext.size() >= 4 && gist.find(ext) != std::string::npos) hit = true;
        if (name.size() >= 4 && name != "主用户（我）" && gist.find(name) != std::string::npos) hit = true;
        if (hit) {
            json item = m;
            item["cues"] = jload(s_of(m, "cues_json", "[]"), json::array());
            item.erase("cues_json");
            memories.push_back(item);
            if (memories.size() >= 15) break;
        }
    }

    auto outs = outbox_.list("", 30);
    json outbox_recent = json::array();
    for (const auto& o : outs) {
        json target = o.value("target", o.value("target_json", json::object()));
        if (!target.is_object()) target = json::object();
        bool match = false;
        std::string to = s_of(target, "to");
        std::string tch = s_of(target, "channel");
        for (const auto& t : tid_set) {
            if (!t.empty() && s_of(o, "thread_id") == t) match = true;
        }
        if (!ext.empty() && to == ext) match = true;
        if (tch == "qq" && ck.rfind("private:", 0) == 0 && to == ck.substr(8)) match = true;
        if (tch == "qq" && ck.rfind("group:", 0) == 0 && (to == ck.substr(6) || s_of(target, "group_id") == ck.substr(6))) match = true;
        if (match) {
            outbox_recent.push_back(o);
            if (outbox_recent.size() >= 10) break;
        }
    }

    EventFilter af;
    if (!tid_set.empty()) af.thread_id = *tid_set.begin();
    af.limit = 30;
    json actions_recent = json::array();
    for (const auto& a : ledger_.list("", 20)) {
        actions_recent.push_back(a);
    }

    json groups = persona_.get().value("groups", json::object());
    json rel = groups.value("attachment", json::object());
    return json{
        {"ok", true}, {"user", u}, {"related_threads", related_threads},
        {"recent_messages", recent_messages}, {"memories", memories},
        {"outbox_recent", outbox_recent}, {"actions_recent", actions_recent},
        {"persona_relationship", rel},
        {"relationship", {{"closeness", u.value("closeness", 0.5)}, {"trust", u.value("trust", 0.5)}}},
    };
}

json PersonHub::user_send_message(const std::string& id, const json& body) {
    std::lock_guard<std::recursive_mutex> lock(mu_);
    std::string content = trim(s_of(body, "content"));
    if (content.empty()) throw ApiError(400, "bad_request", "content 不能为空");
    if (utf8_len(content) > 2000) content = utf8_truncate(content, 2000);

    auto all = collect_merged_entries(db_, persona_, threads_);
    json u = find_aggregated_summary(all, id, id);
    if (u.is_null()) {
        auto row = load_saved_row_by_id_or_key(db_, id);
        if (!row.is_null()) u = find_aggregated_summary(all, s_of(row, "id"), s_of(row, "profile_key"));
    }
    if (u.is_null()) throw ApiError(404, "not_found", "user not found: " + id);

    std::string plat = lower_s(s_of(u, "platform"));
    std::string ck = s_of(u, "chat_key");
    std::string ext = trim(s_of(body, "to", s_of(u, "external_id")));
    json target = json::object();
    std::string thread_id = "";
    auto tids = u.value("thread_ids", json::array());
    if (!tids.empty() && tids[0].is_string()) thread_id = tids[0].get<std::string>();

    if (plat == "qq" || ck.rfind("private:", 0) == 0 || ck.rfind("group:", 0) == 0) {
        std::string peer_kind;
        std::string peer_id;
        if (ck.rfind("group:", 0) == 0) {
            peer_kind = "group";
            peer_id = ck.substr(6);
        } else if (ck.rfind("private:", 0) == 0) {
            peer_kind = "private";
            peer_id = ck.substr(8);
        } else if (!ck.empty()) {
            std::string pl = lower_s(s_of(body, "kind", "private"));
            peer_kind = pl == "group" ? "group" : "private";
            peer_id = ext;
        } else {
            peer_kind = lower_s(s_of(body, "kind", "private")) == "group" ? "group" : "private";
            peer_id = ext;
        }
        if (peer_id.empty()) throw ApiError(400, "bad_request", "缺少 QQ 接收方 ID");
        target = {{"channel", "qq"}, {"to", peer_id}, {"kind", peer_kind}, {"chat_key", "qq_peer"}};
        target["chat_key"] = (peer_kind == "group" ? "group:" : "private:") + peer_id;
        if (peer_kind == "group") target["group_id"] = peer_id;
        else target["user_id"] = peer_id;
    } else {
        std::string channel = plat == "self" || plat == "standalone" || plat == "web" ? "web" : (plat.empty() ? "web" : plat);
        std::string to = ext.empty() ? "user" : ext;
        target = {{"channel", channel}, {"to", to}};
    }

    std::string idem = trim(s_of(body, "idempotency_key"));
    if (idem.empty()) idem = "uimsg_" + hash_short(s_of(u, "profile_key") + "|" + content + "|" + now_iso(), 16);
    json item = outbox_.enqueue(target, content, "reply", thread_id, idem, {});
    if (!jbool(item, "idempotent_replay", false)) {
        EventInput oe;
        oe.topic = "outbox_enqueued";
        oe.producer = "user_directory";
        oe.thread_id = thread_id;
        oe.payload = {{"outbox_id", s_of(item, "id")}, {"channel", s_of(target, "channel")},
                      {"to", s_of(target, "to")}, {"kind", "reply"}, {"content", utf8_truncate(content, 300)},
                      {"origin", "user_manager"}};
        events_.append(oe);
    }
    EventInput ue;
    ue.topic = "user_message_sent";
    ue.producer = "user_directory";
    ue.thread_id = thread_id;
    ue.payload = {{"profile_key", s_of(u, "profile_key")}, {"outbox_id", s_of(item, "id")},
                  {"channel", s_of(target, "channel")}, {"kind", s_of(target, "kind")},
                  {"to", s_of(target, "to")}, {"idempotent_replay", jbool(item, "idempotent_replay", false)}};
    events_.append(ue);
    ledger_.record("message", "send_user_message", s_of(u, "profile_key"), {{"content", utf8_truncate(content, 120)}},
                   "pending", item, {}, thread_id, "human_panel", false);

    json resp = {{"ok", true}, {"outbox", item},
                 {"delivery_note", "已进入统一 Outbox；OneBot 在线时由投递线程限速投递，离线保持 pending"}};
    return resp;
}

}  // namespace galaxy
