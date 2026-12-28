import 'package:galaxy_ui/data/services/api_client.dart';
import 'package:galaxy_ui/domain/models/galaxy_snapshots.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';

/// Single repository used by all ViewModels (data layer single source of truth).
class GalaxyRepository {
  final ApiClient api;

  GalaxyRepository({ApiClient? api, String? gatewayOrigin}) : api = api ?? ApiClient(gatewayOrigin: gatewayOrigin);

  void dispose() => api.dispose();

  // ---------------------------------------------------------------- users
  Future<UsersResponse> fetchUsers({
    String query = '',
    String group = '',
    String platform = '',
    String tag = '',
    bool includeArchived = false,
    String sort = 'updated',
  }) async {
    final data = await api.getMap('hub', '/api/users', query: {
      if (query.isNotEmpty) 'q': query,
      if (group.isNotEmpty) 'group': group,
      if (platform.isNotEmpty) 'platform': platform,
      if (tag.isNotEmpty) 'tag': tag,
      'include_archived': includeArchived ? 'true' : 'false',
      'sort': sort,
    });
    return UsersResponse.fromJson(data);
  }

  Future<UserDetail> fetchUserDetail(String idOrKey) async {
    final data = await api.getMap('hub', '/api/users/${Uri.encodeComponent(idOrKey)}');
    return UserDetail.fromJson(data);
  }

  Future<UserProfile> saveUser(Map<String, dynamic> body) async {
    final data = await api.postMap('hub', '/api/users', body: body);
    return UserProfile.fromJson(asMap(data['user']));
  }

  Future<UserProfile> patchUser(String idOrKey, Map<String, dynamic> patch) async {
    final data = await api.postMap('hub', '/api/users/${Uri.encodeComponent(idOrKey)}', body: patch);
    return UserProfile.fromJson(asMap(data['user']));
  }

  Future<List<UserProfile>> batchUsers({
    required String action,
    List<String> keys = const [],
    String tag = '',
    String groupLabel = '',
    List<Map<String, dynamic>> orders = const [],
  }) async {
    final body = <String, dynamic>{
      'action': action,
      'keys': keys,
      if (tag.isNotEmpty) 'tag': tag,
      if (groupLabel.isNotEmpty) 'group_label': groupLabel,
      if (orders.isNotEmpty) 'orders': orders,
    };
    final data = await api.postMap('hub', '/api/users/batch', body: body);
    return asMapList(data['users']).map(UserProfile.fromJson).toList();
  }

  Future<Map<String, dynamic>> sendUserMessage(String idOrKey, String content, {String? idempotencyKey}) {
    return api.postMap('hub', '/api/users/${Uri.encodeComponent(idOrKey)}/message', body: {
      'content': content,
      if (idempotencyKey != null) 'idempotency_key': idempotencyKey,
    });
  }

  // ---------------------------------------------------------------- overview / state
  Future<Map<String, dynamic>> fetchState() => api.getMap('hub', '/api/state');

  Future<Map<String, dynamic>> fetchHealth() => api.getMap('hub', '/health');

  Future<Map<String, dynamic>> fetchStandaloneHealth() => api.getMap('gateway', '/health');

  Future<Map<String, dynamic>> fetchStandaloneStatus() => api.getMap('gateway', '/api/standalone/status');

  // ---------------------------------------------------------------- persona
  Future<PersonaBundle> fetchPersona() async {
    final data = await api.getMap('hub', '/api/persona');
    return PersonaBundle.fromJson(data);
  }

  Future<Map<String, dynamic>> proposePersona({
    required String group,
    required String field,
    required dynamic value,
    String reason = '',
    String mode = 'manual',
  }) {
    return api.postMap('hub', '/api/persona/propose', body: {
      'group': group,
      'field': field,
      'value': value,
      if (reason.isNotEmpty) 'reason': reason,
      'mode': mode,
    });
  }

  Future<Map<String, dynamic>> updatePersona({
    required String group,
    required String field,
    required dynamic value,
    bool confirmed = false,
    String reason = '',
  }) {
    return api.postMap('hub', '/api/persona/update', body: {
      'group': group,
      'field': field,
      'value': value,
      'confirmed': confirmed,
      if (reason.isNotEmpty) 'reason': reason,
    });
  }

  Future<Map<String, dynamic>> confirmPersonaProposal(String id, bool approved) {
    return api.postMap('hub', '/api/persona/confirm', body: {'proposal_id': id, 'approved': approved});
  }

  Future<Map<String, dynamic>> rollbackPersona(int version) {
    return api.postMap('hub', '/api/persona/rollback', body: {'version': version, 'reason': 'ui_rollback', 'actor': 'user'});
  }

  Future<Map<String, dynamic>> promoteRole(String name, {String detail = ''}) {
    return api.postMap('hub', '/api/persona/promote-role', body: {'name': name, 'detail': detail, 'confirmed': true});
  }

  // ---------------------------------------------------------------- mind
  Future<MindSnapshot> fetchMind() async {
    final data = await api.getMap('hub', '/api/mind');
    return MindSnapshot.fromJson(data);
  }

  Future<MindSnapshot> setMind(Map<String, dynamic> fields) async {
    await api.postMap('hub', '/api/maintenance/mind/set', body: fields);
    return fetchMind();
  }

  Future<List<Map<String, dynamic>>> fetchMindHourly({int limit = 12}) async {
    final data = await api.getMap('hub', '/api/mind/hourly', query: {'limit': '$limit'});
    return asMapList(data['items']);
  }

  // ---------------------------------------------------------------- memory & L4
  Future<MemoryBundle> fetchMemoryBundle({String query = '', int limit = 40}) async {
    final results = await Future.wait([
      api.getMap('hub', '/api/memory/daily'),
      api.getMap('hub', '/api/memory/tiers'),
      api.getMap('hub', '/api/memory/search', query: {'q': query, 'limit': '$limit'}),
      api.getMap('hub', '/api/knowledge/cards', query: {'limit': '80'}),
      api.getMap('hub', '/api/knowledge/status'),
      api.getMap('hub', '/api/maintenance/core'),
      api.getMap('hub', '/api/maintenance/core-requests', query: {'limit': '30'}),
    ]);
    return MemoryBundle(
      daily: results[0],
      tiers: results[1],
      searchItems: asMapList(results[2]['items']),
      kbCards: asMapList(results[3]['items']),
      kbStatus: results[4],
      core: results[5],
      coreRequests: asMapList(results[6]['items']),
    );
  }

  Future<Map<String, dynamic>> saveMemory({
    required String gist,
    String detail = '',
    String kind = 'preference',
    List<String> cues = const [],
  }) {
    return api.postMap('hub', '/api/memory', body: {
      'gist': gist,
      'detail': detail,
      'kind': kind,
      if (cues.isNotEmpty) 'cues': cues,
    });
  }

  Future<Map<String, dynamic>> forgetMemory(String id) =>
      api.postMap('hub', '/api/memory/forget', body: {'id': id, 'memory_id': id});

  Future<Map<String, dynamic>> upsertKbCard(Map<String, dynamic> card) =>
      api.postMap('hub', '/api/knowledge/cards', body: card);

  Future<Map<String, dynamic>> submitCoreRequest(Map<String, dynamic> body) =>
      api.postMap('hub', '/api/maintenance/core/request', body: body);

  Future<Map<String, dynamic>> manualCoreSet(Map<String, dynamic> body) =>
      api.postMap('hub', '/api/maintenance/core/manual', body: body);

  /// Batch-write the four core_self entries (identity/values/boundaries/narrative)
  /// in one request; used by the "写入初始身份" flow.
  Future<Map<String, dynamic>> saveCoreInitialIdentity(Map<String, dynamic> body) =>
      api.postMap('hub', '/api/maintenance/core/initial-identity', body: body);

  Future<Map<String, dynamic>> rollbackCoreRequest(String requestId, {String reason = ''}) =>
      api.postMap('hub', '/api/maintenance/core/rollback',
          body: {'request_id': requestId, 'reason': reason.isEmpty ? 'ui_rollback' : reason});

  // ---------------------------------------------------------------- world & phone
  Future<WorldBundle> fetchWorldBundle() async {
    final results = await Future.wait([
      api.getMap('hub', '/api/environment'),
      api.getMap('hub', '/api/world'),
      api.getMap('hub', '/api/phone'),
      api.getMap('phone', '/apps'),
    ]);
    return WorldBundle(
      environment: results[0],
      world: results[1],
      phone: results[2],
      phoneApps: results[3],
    );
  }

  Future<Map<String, dynamic>> refreshWeather() => api.postMap('hub', '/api/weather/refresh', body: {});

  /// Snap the in-world clock back to the live wall clock (real time).
  Future<Map<String, dynamic>> syncWorldTime() =>
      api.postMap('hub', '/api/maintenance/time', body: {'sync_real': true});

  Future<Map<String, dynamic>> worldAct(String intent, String target, {Map<String, dynamic>? params}) =>
      api.postMap('hub', '/api/world/act', body: {
        'intent': intent,
        'target': target,
        'params': params ?? <String, dynamic>{},
      });

  /// actor='human' lets the human observer operate the simulated phone screen directly;
  /// actor='ai' exercises the maintenance gate (phone_not_held etc.).
  Future<Map<String, dynamic>> phoneRuntimeAct(String action, {Map<String, dynamic>? params, String actor = 'human'}) =>
      api.postMap('phone', '/act', body: {'action': action, 'params': params ?? <String, dynamic>{}, 'actor': actor});

  // ---------------------------------------------------------------- QQ bridge
  Future<Map<String, dynamic>> fetchQqBridgeStatus() => api.getMap('qq', '/status');

  Future<Map<String, dynamic>> fetchPhoneQqStatus() => api.getMap('phone', '/qq/status');

  Future<Map<String, dynamic>> qqBridgePost(String path, {Map<String, dynamic>? body, Duration? timeout}) =>
      api.postMap('qq', path, body: body ?? <String, dynamic>{}, timeout: timeout ?? const Duration(seconds: 120));

  Future<Map<String, dynamic>> fetchQqQr({int? hwnd}) => api.getMap('qq', '/qq/qr',
      query: {if (hwnd != null) 'hwnd': '$hwnd'});

  /// Cached/downloaded QQ installers known to the isolated bridge.
  Future<Map<String, dynamic>> fetchQqInstallers() => api.getMap('qq', '/qq/installers');

  /// Install a specific cached installer (by id) or the ready/current one.
  Future<Map<String, dynamic>> installQqInstaller({String? installerId, String? path, bool update = false}) =>
      api.postMap('qq', '/qq/install', body: {
        if (installerId != null) 'installer_id': installerId,
        if (path != null) 'path': path,
        'update': update,
      }, timeout: const Duration(seconds: 300));

  // ---------------------------------------------------------------- models & agents
  Future<ModelsBundle> fetchModelsBundle() async {
    final results = await Future.wait([
      api.getMap('hub', '/api/model-assignments'),
      api.getMap('hub', '/api/model-providers'),
      api.getMap('hub', '/api/maintenance/agents'),
    ]);
    final ma = results[0];
    final providers = asMapList(results[1]['providers']);
    final agentRuntime = asMapList(results[2]['agents']);
    final agentNames = asStringList(results[0]['agents']);
    return ModelsBundle(
      assignments: asMap(ma['assignments']),
      agentNames: agentNames.isNotEmpty ? agentNames : agentRuntime.map((e) => asStr(e['agent'])).toList(),
      providers: providers,
      upstream: asMap(results[0].length > 0 ? asMap(ma['assignments'])['upstream'] : {}),
      agentRuntime: agentRuntime,
    );
  }

  Future<Map<String, dynamic>> fetchAvailableModels() => api.getMap('gateway', '/v1/models');

  Future<Map<String, dynamic>> saveModelAssignments(Map<String, dynamic> patch) =>
      api.postMap('hub', '/api/model-assignments', body: patch);

  Future<Map<String, dynamic>> saveModelProviders(Map<String, dynamic> body) =>
      api.postMap('hub', '/api/model-providers', body: body);

  /// Ask the Hub to query a provider's OpenAI-compatible /models endpoint.
  /// Body: {provider_id?, base_url?, api_key?} — a non-empty api_key overrides
  /// the stored key for this probe only and is never echoed back.
  Future<Map<String, dynamic>> discoverProviderModels(Map<String, dynamic> body) =>
      api.postMap('hub', '/api/model-providers/discover', body: body, timeout: const Duration(seconds: 40));

  Future<Map<String, dynamic>> standaloneChat(String text, {String? threadId}) => api.postMap(
        'gateway',
        '/api/standalone/chat',
        body: {'text': text, if (threadId != null) 'thread_id': threadId},
        timeout: const Duration(seconds: 120),
      );

  // ---------------------------------------------------------------- maintenance / events / outbox
  Future<Map<String, dynamic>> fetchEvents({String topic = '', String threadId = '', int limit = 80}) =>
      api.getMap('hub', '/api/events', query: {
        'limit': '$limit',
        if (topic.isNotEmpty) 'topic': topic,
        if (threadId.isNotEmpty) 'thread_id': threadId,
      });

  Future<Map<String, dynamic>> fetchActions({int limit = 50}) =>
      api.getMap('hub', '/api/actions', query: {'limit': '$limit'});

  Future<Map<String, dynamic>> fetchOutbox({String status = ''}) =>
      api.getMap('hub', '/api/outbox', query: {if (status.isNotEmpty) 'status': status, 'limit': '60'});

  Future<Map<String, dynamic>> deliverOutbox(String id, {bool success = true}) =>
      api.postMap('hub', '/api/outbox/$id/deliver', body: {'success': success});

  Future<Map<String, dynamic>> fetchBoard({String kind = '', String status = ''}) =>
      api.getMap('hub', '/api/maintenance/board', query: {
        if (kind.isNotEmpty) 'kind': kind,
        if (status.isNotEmpty) 'status': status,
      });

  Future<Map<String, dynamic>> fetchExperience() => api.getMap('hub', '/api/maintenance/experience');

  Future<Map<String, dynamic>> maintenanceTick() => api.postMap('hub', '/api/maintenance/tick', body: {});

  Future<Map<String, dynamic>> resetRuntime() =>
      api.postMap('hub', '/api/maintenance/reset-runtime', body: {});

  // ---------------------------------------------------------------- layout persistence
  Future<Map<String, dynamic>> loadLayout(String id) =>
      api.getMap('gateway', '/api/ui/layouts').then((all) => asMap(asMap(all['layouts'])[id]));

  Future<void> saveLayout(String id, Map<String, dynamic> data) async {
    await api.postMap('gateway', '/api/ui/layouts', body: {'id': id, 'data': data});
  }
}
