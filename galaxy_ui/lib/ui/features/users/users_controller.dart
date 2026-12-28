import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/data/repositories/galaxy_repository.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';

/// Payload carried when dragging one or more user cards/rows onto a bucket.
class UserDragPayload {
  final List<String> keys;
  const UserDragPayload(this.keys);
}

/// A saved snapshot used to undo a batch action.
class UserUndoSnapshot {
  final Map<String, Map<String, dynamic>> before;
  final String label;
  const UserUndoSnapshot(this.before, this.label);
}

class UsersController extends ChangeNotifier {
  final AppController app;
  UsersController({required this.app}) : repo = app.repo;

  final GalaxyRepository repo;

  // ---------------------------------------------------------------- data
  List<UserProfile> items = [];
  List<GroupStat> groups = [];
  List<TagStat> tags = [];
  Map<String, dynamic> summary = {};
  Map<String, dynamic> detail = {};
  bool loading = true;
  bool detailLoading = false;
  String? error;
  bool busy = false;
  bool saving = false;

  // ---------------------------------------------------------------- filters
  String query = '';
  String groupFilter = '';
  String platformFilter = '';
  String tagFilter = '';
  String sort = 'updated';
  bool showArchived = false;

  // ---------------------------------------------------------------- view / layout
  String viewMode = 'map'; // map | cards | list
  Map<String, Offset> positions = {};
  List<String> order = [];
  String? selectedKey;
  Set<String> selectedKeys = {};
  bool _layoutLoaded = false;
  Timer? _searchDebounce;
  Timer? _layoutDebounce;
  Timer? _sliderDebounce;
  bool _initialized = false;

  // ---------------------------------------------------------------- getters
  UserProfile? get selectedUser {
    final key = selectedKey;
    if (key == null) return null;
    for (final u in items) {
      if (u.profileKey == key) return u;
    }
    return null;
  }

  UserProfile? get selectedDetailUser {
    final u = detail['user'];
    if (u is Map) return UserProfile.fromJson(asMap(u));
    return selectedUser;
  }

  List<Map<String, dynamic>> get detailThreads => asMapList(detail['related_threads']);
  List<Map<String, dynamic>> get detailMessages => asMapList(detail['recent_messages']);
  List<Map<String, dynamic>> get detailMemories => asMapList(detail['memories']);
  List<Map<String, dynamic>> get detailOutbox => asMapList(detail['outbox_recent']);
  List<Map<String, dynamic>> get detailActions => asMapList(detail['actions_recent']);

  bool get hasActiveFilters =>
      query.isNotEmpty || groupFilter.isNotEmpty || platformFilter.isNotEmpty || tagFilter.isNotEmpty || showArchived;

  int get totalUsers => items.length;
  int get unreadTotal => items.fold(0, (s, u) => s + u.unread);

  bool isMultiSelected(String key) => selectedKeys.contains(key);

  List<GroupStat> get quickGroups {
    final list = groups.where((g) => g.name != '全部' && g.name != '未分组').toList();
    if (list.isEmpty) {
      return const [
        GroupStat(name: '特别关注', count: 0),
        GroupStat(name: '密友', count: 0),
        GroupStat(name: '家人', count: 0),
        GroupStat(name: '同事', count: 0),
        GroupStat(name: '同学', count: 0),
        GroupStat(name: '群聊', count: 0),
      ];
    }
    return list;
  }

  // ---------------------------------------------------------------- lifecycle
  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    await _loadLayout();
    await load(initial: true);
  }

  void disposeController() {
    _searchDebounce?.cancel();
    _layoutDebounce?.cancel();
    _sliderDebounce?.cancel();
  }

  Future<void> _loadLayout() async {
    if (_layoutLoaded) return;
    _layoutLoaded = true;
    final data = await app.loadLayout('users');
    if (data.isEmpty) return;
    final v = asStr(data['view'], 'map');
    viewMode = const {'map', 'cards', 'list'}.contains(v) ? v : 'map';
    sort = asStr(data['sort'], 'updated');
    groupFilter = asStr(data['group'], '');
    platformFilter = asStr(data['platform'], '');
    showArchived = asBool(data['show_archived'], false);
    order = asStringList(data['order']);
    final pos = asMap(data['positions']);
    positions = {};
    for (final entry in pos.entries) {
      final v = entry.value;
      if (v is List && v.length >= 2) {
        positions[entry.key] = Offset(asDouble(v[0]), asDouble(v[1]));
      }
    }
  }

  void _saveLayoutDebounced() {
    _layoutDebounce?.cancel();
    _layoutDebounce = Timer(const Duration(milliseconds: 450), () {
      final pos = <String, List<double>>{};
      for (final e in positions.entries) {
        pos[e.key] = [double.parse(e.value.dx.toStringAsFixed(1)), double.parse(e.value.dy.toStringAsFixed(1))];
      }
      app.saveLayout('users', {
        'view': viewMode,
        'sort': sort,
        'group': groupFilter,
        'platform': platformFilter,
        'show_archived': showArchived,
        'order': order,
        'positions': pos,
      });
    });
  }

  Future<void> resetLayout() async {
    viewMode = 'map';
    sort = 'updated';
    groupFilter = '';
    platformFilter = '';
    tagFilter = '';
    showArchived = false;
    query = '';
    order = [];
    positions = {};
    selectedKeys = {};
    notifyListeners();
    await load(silent: false);
    _saveLayoutDebounced();
  }

  // ---------------------------------------------------------------- loading
  Future<void> load({bool initial = false, bool silent = false}) async {
    if (initial) loading = true;
    if (!silent) {
      loading = loading || items.isEmpty;
      notifyListeners();
    }
    try {
      final res = await repo.fetchUsers(
        query: query,
        group: groupFilter,
        platform: platformFilter,
        tag: tagFilter,
        includeArchived: showArchived,
        sort: sort,
      );
      items = res.items;
      groups = res.groups;
      tags = res.tags;
      summary = res.summary;
      error = null;
      _ensurePositions(force: false);
      // Preserve selection when possible.
      if (selectedKey != null && !items.any((u) => u.profileKey == selectedKey)) {
        selectedKey = null;
        detail = {};
      }
      if (selectedKey == null && items.isNotEmpty) {
        final owner = items.where((u) => u.isSelf).toList();
        selectedKey = owner.isNotEmpty ? owner.first.profileKey : items.first.profileKey;
      }
      selectedKeys.removeWhere((k) => !items.any((u) => u.profileKey == k));
    } catch (e) {
      error = e.toString();
      if (!silent) app.toast('加载用户目录失败：$e', kind: ToastKind.error);
    }
    loading = false;
    notifyListeners();
    if (selectedKey != null) {
      unawaited(loadDetail(selectedKey!, silent: true));
    }
  }

  void _ensurePositions({bool force = false}) {
    if (force) positions.clear();
    for (final u in items) {
      positions.putIfAbsent(u.profileKey, () => defaultPositionFor(u, items));
    }
  }

  Future<void> refresh() => load(silent: true);

  /// Deterministic constellation layout: owner at origin, contacts clustered by group.
  static Offset defaultPositionFor(UserProfile u, List<UserProfile> all) {
    if (u.isSelf) return Offset.zero;
    final grouped = <String, List<UserProfile>>{};
    for (final x in all) {
      if (x.isSelf) continue;
      grouped.putIfAbsent(x.groupLabel, () => []).add(x);
    }
    final keys = grouped.keys.toList()
      ..sort((a, b) {
        final c = grouped[b]!.length.compareTo(grouped[a]!.length);
        if (c != 0) return c;
        return a.compareTo(b);
      });
    final gi = math.max(0, keys.indexOf(u.groupLabel));
    final members = grouped[u.groupLabel] ?? [u];
    final mi = math.max(0, members.indexWhere((x) => x.profileKey == u.profileKey));
    final n = keys.length;
    final sectorCenter = n <= 1 ? 0.0 : (gi / n) * 2 * math.pi - math.pi / 2;
    final clusterR = n <= 1 ? 0.0 : 238.0 + (gi.isEven ? 0.0 : 56.0);
    final cx = math.cos(sectorCenter) * clusterR;
    final cy = math.sin(sectorCenter) * clusterR;
    final count = members.length;
    final ring = count <= 1 ? 0.0 : (56.0 + (count > 6 ? 28.0 : 0.0));
    final angle = (mi / math.max(1, count)) * 2 * math.pi + gi * 0.55;
    final hash = u.profileKey.codeUnits.fold<int>(0, (p, c) => (p * 31 + c) & 0x7fffffff);
    final jitter = ((hash % 13) - 6) * 2.2;
    return Offset(cx + math.cos(angle) * (ring + jitter), cy + math.sin(angle) * (ring + jitter));
  }

  // ---------------------------------------------------------------- filters
  void setViewMode(String mode) {
    if (viewMode == mode) return;
    viewMode = mode;
    _saveLayoutDebounced();
    notifyListeners();
  }

  void setQuery(String q) {
    if (query == q) return;
    query = q;
    notifyListeners();
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 260), () {
      load(silent: true);
    });
  }

  void setGroupFilter(String g) {
    final next = g == '全部' ? '' : g;
    if (groupFilter == next) return;
    groupFilter = next;
    _saveLayoutDebounced();
    load(silent: true);
  }

  void setPlatformFilter(String p) {
    final next = p == '全部' ? '' : p;
    if (platformFilter == next) return;
    platformFilter = next;
    _saveLayoutDebounced();
    load(silent: true);
  }

  void setTagFilter(String t) {
    final next = t == '全部' ? '' : t;
    if (tagFilter == next) return;
    tagFilter = next;
    load(silent: true);
  }

  void setSort(String s) {
    if (sort == s) return;
    sort = s;
    _saveLayoutDebounced();
    load(silent: true);
  }

  void setShowArchived(bool v) {
    if (showArchived == v) return;
    showArchived = v;
    _saveLayoutDebounced();
    load(silent: true);
  }

  void clearFilters() {
    query = '';
    groupFilter = '';
    platformFilter = '';
    tagFilter = '';
    showArchived = false;
    _saveLayoutDebounced();
    load(silent: true);
  }

  // ---------------------------------------------------------------- selection
  void select(String? key) {
    if (selectedKey == key) return;
    selectedKey = key;
    detail = {};
    notifyListeners();
    if (key != null) loadDetail(key);
  }

  Future<void> loadDetail(String key, {bool silent = false}) async {
    if (!silent) {
      detailLoading = true;
      detail = {};
      notifyListeners();
    }
    try {
      final d = await repo.fetchUserDetail(key);
      if (selectedKey != key) return; // selection moved while loading
      detail = {
        'user': d.user.toJson(),
        'related_threads': d.relatedThreads,
        'recent_messages': [
          for (final m in d.recentMessages)
            {
              'id': m.id,
              'text': m.text,
              'sender': m.sender,
              'at': m.at,
              'direction': m.direction,
              'status': m.status,
            },
        ],
        'memories': d.memories,
        'outbox_recent': d.outboxRecent,
        'actions_recent': d.actionsRecent,
        'persona_relationship': d.personaRelationship,
      };
    } catch (e) {
      if (selectedKey == key) {
        detail = {'error': e.toString()};
      }
    }
    detailLoading = false;
    notifyListeners();
  }

  void toggleMultiSelect(String key) {
    if (selectedKeys.contains(key)) {
      selectedKeys.remove(key);
    } else {
      selectedKeys.add(key);
    }
    notifyListeners();
  }

  void clearMultiSelection() {
    if (selectedKeys.isEmpty) return;
    selectedKeys = {};
    notifyListeners();
  }

  void selectAllVisible() {
    selectedKeys = items.map((u) => u.profileKey).toSet();
    notifyListeners();
  }

  // ---------------------------------------------------------------- mutations
  Future<bool> createUser(Map<String, dynamic> body) async {
    busy = true;
    notifyListeners();
    try {
      final created = await repo.saveUser(body);
      busy = false;
      await load(silent: true);
      select(created.profileKey);
      app.toast('已创建用户「${created.displayName}」', kind: ToastKind.success);
      return true;
    } catch (e) {
      busy = false;
      notifyListeners();
      app.toast('创建失败：$e', kind: ToastKind.error);
      return false;
    }
  }

  Future<bool> updateUser(String key, Map<String, dynamic> patch, {bool reload = true}) async {
    saving = true;
    notifyListeners();
    try {
      final updated = await repo.patchUser(key, patch);
      _replaceLocal(updated);
      if (selectedKey == key) await loadDetail(key, silent: true);
      saving = false;
      notifyListeners();
      if (reload) await load(silent: true);
      return true;
    } catch (e) {
      saving = false;
      notifyListeners();
      app.toast('保存失败：$e', kind: ToastKind.error);
      return false;
    }
  }

  void _replaceLocal(UserProfile updated) {
    final idx = items.indexWhere((u) => u.profileKey == updated.profileKey);
    if (idx >= 0) {
      items = [...items]..[idx] = updated;
    }
    final dUser = detail['user'];
    if (selectedKey == updated.profileKey && dUser is Map) {
      detail = {...detail, 'user': updated.toJson()};
    }
  }

  /// Live slider updates: optimistic local value + debounced patch.
  void previewMetric(String key, {double? closeness, double? trust}) {
    final u = selectedUser;
    if (u == null) return;
    final next = u.copyWith(closeness: closeness ?? u.closeness, trust: trust ?? u.trust);
    _replaceLocal(next);
    notifyListeners();
    _sliderDebounce?.cancel();
    _sliderDebounce = Timer(const Duration(milliseconds: 320), () async {
      saving = true;
      notifyListeners();
      try {
        final patch = <String, dynamic>{
          if (closeness != null) 'closeness': closeness,
          if (trust != null) 'trust': trust,
        };
        final updated = await repo.patchUser(key, patch);
        _replaceLocal(updated);
      } catch (e) {
        app.toast('保存关系数值失败：$e', kind: ToastKind.error);
        await load(silent: true);
      }
      saving = false;
      notifyListeners();
    });
  }

  Future<void> toggleFlag(String key, String field, bool value) async {
    final u = items.where((u) => u.profileKey == key).firstOrNull;
    if (u == null) return;
    final next = switch (field) {
      'pinned' => u.copyWith(pinned: value),
      'starred' => u.copyWith(starred: value),
      'muted' => u.copyWith(muted: value),
      'archived' => u.copyWith(archived: value),
      _ => u,
    };
    _replaceLocal(next);
    notifyListeners();
    await updateUser(key, {field: value}, reload: true);
  }

  Future<void> addTag(String key, String tag) async {
    final t = tag.trim();
    if (t.isEmpty) return;
    await updateUser(key, {'add_tags': [t]}, reload: true);
  }

  Future<void> removeTag(String key, String tag) async {
    await updateUser(key, {'remove_tags': [tag]}, reload: true);
  }

  UserUndoSnapshot _snapshot(List<String> keys) {
    final map = <String, Map<String, dynamic>>{};
    for (final k in keys) {
      final u = items.where((u) => u.profileKey == k).firstOrNull;
      if (u == null) continue;
      map[k] = {
        'group_label': u.groupLabel,
        'tags': u.tags,
        'pinned': u.pinned,
        'starred': u.starred,
        'muted': u.muted,
        'archived': u.archived,
      };
    }
    return UserUndoSnapshot(map, '');
  }

  Future<void> _restoreSnapshot(UserUndoSnapshot snap) async {
    saving = true;
    notifyListeners();
    try {
      for (final entry in snap.before.entries) {
        await repo.patchUser(entry.key, entry.value);
      }
      await load(silent: true);
      app.toast('已撤销 ${snap.before.length} 位用户的更改', kind: ToastKind.success);
    } catch (e) {
      app.toast('撤销失败：$e', kind: ToastKind.error);
    }
    saving = false;
    notifyListeners();
  }

  /// Runs a batch action on the given keys, reloads and offers undo.
  Future<void> runBatch(
    String action, {
    List<String>? keys,
    String tag = '',
    String groupLabel = '',
    bool clearSelection = true,
  }) async {
    final target = keys ?? selectedKeys.toList();
    if (target.isEmpty) return;
    final snapshot = _snapshot(target);
    saving = true;
    notifyListeners();
    try {
      final updated = await repo.batchUsers(
        action: action,
        keys: target,
        tag: tag,
        groupLabel: groupLabel,
      );
      for (final u in updated) {
        _replaceLocal(u);
      }
      if (clearSelection) selectedKeys = {};
      saving = false;
      notifyListeners();
      await load(silent: true);
      final label = switch (action) {
        'tag' => '已为 ${target.length} 位用户添加标签「$tag」',
        'untag' => '已移除标签「$tag」',
        'set_group' || 'group' => '已移动 ${target.length} 位用户到「${groupLabel.isEmpty ? '未分组' : groupLabel}」',
        'pin' => '已置顶 ${target.length} 位用户',
        'unpin' => '已取消置顶',
        'star' => '已星标 ${target.length} 位用户',
        'unstar' => '已取消星标',
        'mute' => '已静音 ${target.length} 位用户',
        'unmute' => '已取消静音',
        'archive' => '已归档 ${target.length} 位用户',
        'unarchive' => '已恢复 ${target.length} 位用户',
        _ => '已更新 ${target.length} 位用户',
      };
      app.toast(label, kind: ToastKind.success, actionLabel: '撤销', onAction: () => _restoreSnapshot(snapshot));
    } catch (e) {
      saving = false;
      notifyListeners();
      app.toast('批量操作失败：$e', kind: ToastKind.error);
    }
  }

  Future<void> moveToGroup(List<String> keys, String groupLabel) => runBatch('set_group', keys: keys, groupLabel: groupLabel);

  Future<void> toggleArchiveSelected() async {
    if (selectedKeys.isEmpty) return;
    await runBatch('archive', clearSelection: true);
  }

  // ---------------------------------------------------------------- map / ordering
  void moveNode(String key, Offset pos) {
    positions[key] = pos;
    notifyListeners();
    _saveLayoutDebounced();
  }

  /// Reorder visible items (cards/list drag-sort). Persists `order_index` on Hub.
  Future<void> reorderVisible(int oldIndex, int newIndex) async {
    if (oldIndex < 0 || oldIndex >= items.length) return;
    if (newIndex > oldIndex) newIndex -= 1;
    newIndex = newIndex.clamp(0, items.length - 1);
    if (oldIndex == newIndex) return;
    final next = [...items];
    final moved = next.removeAt(oldIndex);
    next.insert(newIndex, moved);
    items = next;
    final allOrder = next.map((u) => u.profileKey).toList();
    order = allOrder;
    sort = 'order';
    _saveLayoutDebounced();
    notifyListeners();
    saving = true;
    notifyListeners();
    try {
      await repo.batchUsers(
        action: 'reorder',
        keys: allOrder,
        orders: [
          for (var i = 0; i < allOrder.length; i++) {'key': allOrder[i], 'order_index': i},
        ],
      );
      saving = false;
      notifyListeners();
      await load(silent: true);
    } catch (e) {
      saving = false;
      notifyListeners();
      app.toast('保存排序失败：$e', kind: ToastKind.error);
      await load(silent: true);
    }
  }

  // ---------------------------------------------------------------- messaging
  Future<String?> sendMessage(String key, String content) async {
    final text = content.trim();
    if (text.isEmpty) return null;
    busy = true;
    notifyListeners();
    String? note;
    try {
      final res = await repo.sendUserMessage(key, text);
      note = asStr(res['delivery_note'], '已进入 Outbox');
      app.toast(note, kind: ToastKind.success);
      await loadDetail(key, silent: true);
    } catch (e) {
      app.toast('发送失败：$e', kind: ToastKind.error);
      note = null;
    }
    busy = false;
    notifyListeners();
    return note;
  }

  Future<bool> setThreadRole(String threadId, String name, {String detail = '', String cue = ''}) async {
    saving = true;
    notifyListeners();
    try {
      await repo.api.postMap('hub', '/api/threads/${Uri.encodeComponent(threadId)}/role', body: {
        'name': name,
        'detail': detail,
        'cue': cue,
      });
      await loadDetail(selectedKey ?? '', silent: true);
      await load(silent: true);
      app.toast('已为会话分配角色「$name」', kind: ToastKind.success);
      saving = false;
      notifyListeners();
      return true;
    } catch (e) {
      saving = false;
      notifyListeners();
      app.toast('分配角色失败：$e', kind: ToastKind.error);
      return false;
    }
  }

  // ---------------------------------------------------------------- helpers
  /// Find key by profile key, internal id or QQ number.
  String? resolveKey(String needle) {
    final n = needle.trim();
    if (n.isEmpty) return null;
    for (final u in items) {
      if (u.profileKey == n || u.id == n || u.externalId == n) return u.profileKey;
    }
    return null;
  }

  List<String> suggestionsForTag(String input) {
    final q = input.trim().toLowerCase();
    return tags
        .map((t) => t.name)
        .where((t) => q.isEmpty || t.toLowerCase().contains(q))
        .take(8)
        .toList();
  }
}
