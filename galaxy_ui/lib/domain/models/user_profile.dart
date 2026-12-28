double asDouble(Object? v, [double fallback = 0.0]) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v) ?? fallback;
  return fallback;
}

int asInt(Object? v, [int fallback = 0]) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v) ?? fallback;
  return fallback;
}

bool asBool(Object? v, [bool fallback = false]) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) return v.toLowerCase() == 'true' || v == '1';
  return fallback;
}

String asStr(Object? v, [String fallback = '']) => v is String ? v : (v == null ? fallback : v.toString());

List<String> asStringList(Object? v) {
  if (v is List) return v.map((e) => e.toString()).where((s) => s.isNotEmpty).toList();
  if (v is String && v.trim().isNotEmpty) return [v.trim()];
  return const <String>[];
}

Map<String, dynamic> asMap(Object? v) {
  if (v is Map<String, dynamic>) return v;
  if (v is Map) return Map<String, dynamic>.from(v);
  return <String, dynamic>{};
}

List<Map<String, dynamic>> asMapList(Object? v) {
  if (v is List) return v.whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList();
  return const <Map<String, dynamic>>[];
}

/// Immutable user / contact / group profile displayed in User Management.
class UserProfile {
  final String id;
  final String profileKey;
  final String platform;
  final String externalId;
  final String chatKey;
  final String displayName;
  final String groupLabel;
  final List<String> tags;
  final String notes;
  final double closeness;
  final double trust;
  final String priority;
  final bool pinned;
  final bool starred;
  final bool muted;
  final bool archived;
  final int orderIndex;
  final String source;
  final bool saved;
  final int unread;
  final int messageCount;
  final List<String> threadIds;
  final String lastMessage;
  final String lastMessageAt;
  final String roleName;
  final Map<String, dynamic> extra;

  const UserProfile({
    required this.id,
    required this.profileKey,
    required this.platform,
    required this.externalId,
    required this.chatKey,
    required this.displayName,
    required this.groupLabel,
    required this.tags,
    required this.notes,
    required this.closeness,
    required this.trust,
    required this.priority,
    required this.pinned,
    required this.starred,
    required this.muted,
    required this.archived,
    required this.orderIndex,
    required this.source,
    required this.saved,
    required this.unread,
    required this.messageCount,
    required this.threadIds,
    required this.lastMessage,
    required this.lastMessageAt,
    required this.roleName,
    required this.extra,
  });

  factory UserProfile.fromJson(Map<String, dynamic> json) {
    final name = asStr(json['display_name'] ?? json['name']).trim();
    final rawGroup = asStr(json['group_label'] ?? json['group'], '未分组').trim();
    return UserProfile(
      id: asStr(json['id'] ?? json['profile_key']),
      profileKey: asStr(json['profile_key'] ?? json['key'] ?? json['id']),
      platform: asStr(json['platform'], 'qq'),
      externalId: asStr(json['external_id'] ?? json['user_id'] ?? json['uid']),
      chatKey: asStr(json['chat_key']),
      displayName: name.isEmpty ? '未命名联系人' : name,
      groupLabel: rawGroup.isEmpty ? '未分组' : rawGroup,
      tags: asStringList(json['tags']),
      notes: asStr(json['notes']),
      closeness: asDouble(json['closeness'], 0.5).clamp(0.0, 1.0),
      trust: asDouble(json['trust'], 0.5).clamp(0.0, 1.0),
      priority: asStr(json['priority'], 'normal'),
      pinned: asBool(json['pinned']),
      starred: asBool(json['starred'] ?? json['favorite']),
      muted: asBool(json['muted']),
      archived: asBool(json['archived']),
      orderIndex: asInt(json['order_index']),
      source: asStr(json['source'], 'auto'),
      saved: asBool(json['saved'] ?? json['active'], asBool(json['id'] != null && !asStr(json['id']).startsWith('auto_'))),
      unread: asInt(json['unread'] ?? json['pending']),
      messageCount: asInt(json['message_count']),
      threadIds: asStringList(json['thread_ids']),
      lastMessage: asStr(json['last_message']),
      lastMessageAt: asStr(json['last_message_at']),
      roleName: asStr(json['role_name'] ?? json['role']),
      extra: asMap(json['extra']),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'profile_key': profileKey,
        'platform': platform,
        'external_id': externalId,
        'chat_key': chatKey,
        'display_name': displayName,
        'group_label': groupLabel,
        'tags': tags,
        'notes': notes,
        'closeness': closeness,
        'trust': trust,
        'priority': priority,
        'pinned': pinned,
        'starred': starred,
        'muted': muted,
        'archived': archived,
        'order_index': orderIndex,
        'source': source,
        'saved': saved,
        'unread': unread,
        'message_count': messageCount,
        'thread_ids': threadIds,
        'last_message': lastMessage,
        'last_message_at': lastMessageAt,
        'role_name': roleName,
        'extra': extra,
      };

  UserProfile copyWith({
    String? displayName,
    String? groupLabel,
    List<String>? tags,
    String? notes,
    double? closeness,
    double? trust,
    String? priority,
    bool? pinned,
    bool? starred,
    bool? muted,
    bool? archived,
    int? orderIndex,
  }) {
    return UserProfile(
      id: id,
      profileKey: profileKey,
      platform: platform,
      externalId: externalId,
      chatKey: chatKey,
      displayName: displayName ?? this.displayName,
      groupLabel: groupLabel ?? this.groupLabel,
      tags: tags ?? this.tags,
      notes: notes ?? this.notes,
      closeness: closeness ?? this.closeness,
      trust: trust ?? this.trust,
      priority: priority ?? this.priority,
      pinned: pinned ?? this.pinned,
      starred: starred ?? this.starred,
      muted: muted ?? this.muted,
      archived: archived ?? this.archived,
      orderIndex: orderIndex ?? this.orderIndex,
      source: source,
      saved: saved,
      unread: unread,
      messageCount: messageCount,
      threadIds: threadIds,
      lastMessage: lastMessage,
      lastMessageAt: lastMessageAt,
      roleName: roleName,
      extra: extra,
    );
  }

  bool get isSelf => platform == 'self' || profileKey == 'self:owner';
  bool get isGroup => chatKey.startsWith('group:') || groupLabel == '群聊';
  bool get isQq => platform == 'qq';

  String get kindLabel {
    if (isSelf) return '主用户';
    if (isQq && isGroup) return 'QQ 群';
    if (isQq) return 'QQ 好友';
    if (platform == 'web' || platform == 'standalone' || platform == 'dsh' || platform == 'openai') return 'Web 会话';
    return '自定义';
  }

  String get initial {
    if (isSelf) return '我';
    if (isGroup) return '群';
    final clean = displayName.replaceAll(RegExp(r'^@'), '').trim();
    if (clean.isEmpty) return '友';
    return clean.characters.first.toUpperCase();
  }

  /// Palette index 0..5 (deterministic by profileKey).
  int get paletteIndex {
    var h = 0;
    for (final r in profileKey.runes) {
      h = (h * 31 + r) & 0x7fffffff;
    }
    return h % 6;
  }
}

class GroupStat {
  final String name;
  final int count;
  const GroupStat({required this.name, required this.count});
  factory GroupStat.fromJson(Map<String, dynamic> json) =>
      GroupStat(name: asStr(json['name'] ?? json['group_label']), count: asInt(json['count']));
}

class TagStat {
  final String name;
  final int count;
  const TagStat({required this.name, required this.count});
  factory TagStat.fromJson(Map<String, dynamic> json) =>
      TagStat(name: asStr(json['name'] ?? json['tag']), count: asInt(json['count']));
}

class UsersResponse {
  final List<UserProfile> items;
  final int total;
  final List<GroupStat> groups;
  final List<TagStat> tags;
  final Map<String, dynamic> summary;

  const UsersResponse({
    required this.items,
    required this.total,
    required this.groups,
    required this.tags,
    required this.summary,
  });

  factory UsersResponse.fromJson(Map<String, dynamic> json) {
    final items = asMapList(json['items']).map(UserProfile.fromJson).toList();
    return UsersResponse(
      items: items,
      total: asInt(json['total'], items.length),
      groups: asMapList(json['groups']).map(GroupStat.fromJson).where((g) => g.name.isNotEmpty).toList(),
      tags: asMapList(json['tags']).map(TagStat.fromJson).where((t) => t.name.isNotEmpty).toList(),
      summary: asMap(json['summary']),
    );
  }
}

class MessageItem {
  final String id;
  final String text;
  final String sender;
  final String at;
  final String direction;
  final String status;

  const MessageItem({
    required this.id,
    required this.text,
    required this.sender,
    required this.at,
    required this.direction,
    required this.status,
  });

  factory MessageItem.fromJson(Map<String, dynamic> json) {
    return MessageItem(
      id: asStr(json['id'] ?? json['message_id']),
      text: asStr(json['text'] ?? json['content']),
      sender: asStr(json['sender_name'] ?? json['sender'] ?? json['sender_id'] ?? json['platform']),
      at: asStr(json['created_at'] ?? json['at'] ?? json['occurred_at']),
      direction: asStr(json['direction'] ?? (asStr(json['role']) == 'assistant' ? 'out' : 'in')),
      status: asStr(json['status']),
    );
  }
}

class UserDetail {
  final UserProfile user;
  final List<Map<String, dynamic>> relatedThreads;
  final List<MessageItem> recentMessages;
  final List<Map<String, dynamic>> memories;
  final List<Map<String, dynamic>> outboxRecent;
  final List<Map<String, dynamic>> actionsRecent;
  final Map<String, dynamic> personaRelationship;

  const UserDetail({
    required this.user,
    required this.relatedThreads,
    required this.recentMessages,
    required this.memories,
    required this.outboxRecent,
    required this.actionsRecent,
    required this.personaRelationship,
  });

  factory UserDetail.fromJson(Map<String, dynamic> json) {
    return UserDetail(
      user: UserProfile.fromJson(asMap(json['user'])),
      relatedThreads: asMapList(json['related_threads']),
      recentMessages: asMapList(json['recent_messages']).map(MessageItem.fromJson).toList().reversed.toList(),
      memories: asMapList(json['memories']),
      outboxRecent: asMapList(json['outbox_recent']),
      actionsRecent: asMapList(json['actions_recent']),
      personaRelationship: asMap(json['persona_relationship']),
    );
  }
}

extension _CharExt on String {
  // `characters` requires the characters package; implement the minimal need here.
  // ignore: library_private_types_in_public_api
  _SimpleChars get characters => _SimpleChars(this);
}

class _SimpleChars {
  final String value;
  _SimpleChars(this.value);
  String get first => value.isEmpty ? '' : value.substring(0, 1);
}
