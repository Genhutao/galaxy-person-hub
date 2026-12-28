import 'package:galaxy_ui/domain/models/user_profile.dart';

/// Shared, pure helpers for the Models & Agents feature.
///
/// Payload construction, discovery merging and key-status label derivation live
/// here so they can be unit-tested without building the page or talking to the
/// Hub. The UI never reads, logs or embeds a plaintext API key: [apiKey] is only
/// forwarded when the user typed a new value in the current editing session.

// ---------------------------------------------------------------------------
// Reasoning effort
// ---------------------------------------------------------------------------

/// Reasoning-effort values supported by route rows and the bulk-set dialog.
const List<String> kReasoningEffortValues = <String>['', 'low', 'medium', 'high'];

/// Labels used by the per-route effort dropdowns ("默认" means unset).
const Map<String, String> kReasoningEffortLabels = <String, String>{
  '': '默认',
  'low': 'low',
  'medium': 'medium',
  'high': 'high',
};

/// Labels used by the bulk dialog, where the empty value is spelled out.
const Map<String, String> kBulkReasoningEffortLabels = <String, String>{
  '': '默认（空）',
  'low': 'low',
  'medium': 'medium',
  'high': 'high',
};

/// Normalizes `default` / `auto` / whitespace to the empty effort value.
String normalizeReasoningEffort(String raw) {
  final e = raw.trim().toLowerCase();
  if (e == 'default' || e == 'auto') return '';
  return e;
}

String reasoningEffortLabel(String effort, {bool bulk = false}) {
  final e = normalizeReasoningEffort(effort);
  final labels = bulk ? kBulkReasoningEffortLabels : kReasoningEffortLabels;
  return labels[e] ?? e;
}

// ---------------------------------------------------------------------------
// Provider model list parsing / discovery merge
// ---------------------------------------------------------------------------

/// Parses the free-form model-list field (comma / Chinese comma / newline
/// separated) into unique, trimmed model ids, preserving entered order.
List<String> parseModelIdList(String raw) {
  final seen = <String>{};
  final out = <String>[];
  for (final part in raw.split(RegExp(r'[,，\n]'))) {
    final id = part.trim();
    if (id.isNotEmpty && seen.add(id)) out.add(id);
  }
  return out;
}

/// Deterministic merge used after a provider model scan: keep the user's
/// entered / existing order first, then append newly discovered ids in the
/// order the server returned them. Duplicates are dropped.
List<String> mergeDiscoveredModelIds({
  required List<String> existing,
  required List<String> discovered,
}) {
  final seen = <String>{};
  final out = <String>[];
  for (final raw in <String>[...existing, ...discovered]) {
    final id = raw.trim();
    if (id.isNotEmpty && seen.add(id)) out.add(id);
  }
  return out;
}

/// Indexes an existing provider's model entries by id so reasoning metadata
/// (`reasoning_efforts`, `default_effort`, ...) survives edits and scans.
Map<String, Map<String, dynamic>> providerModelsById(
  Map<String, dynamic>? provider,
) {
  final out = <String, Map<String, dynamic>>{};
  for (final m in asMapList(provider?['models'])) {
    final id = asStr(m['id'] ?? m['model']).trim();
    if (id.isNotEmpty) out.putIfAbsent(id, () => m);
  }
  return out;
}

/// Builds the `models` list for `POST /api/model-providers`, deduping ids and
/// carrying over known reasoning metadata for ids that already existed.
List<Map<String, dynamic>> buildProviderModelsPayload(
  List<String> models, {
  Map<String, Map<String, dynamic>> existingModels = const {},
}) {
  final seen = <String>{};
  final out = <Map<String, dynamic>>[];
  for (final raw in models) {
    final id = raw.trim();
    if (id.isEmpty || !seen.add(id)) continue;
    final prev = existingModels[id];
    final entry = <String, dynamic>{'id': id};
    if (prev != null) {
      final efforts = prev['reasoning_efforts'];
      if (efforts is List && efforts.isNotEmpty) {
        entry['reasoning_efforts'] = List<dynamic>.from(efforts);
      }
      final def = asStr(prev['default_effort']).trim();
      if (def.isNotEmpty) entry['default_effort'] = def;
    }
    out.add(entry);
  }
  return out;
}

// ---------------------------------------------------------------------------
// Provider save payloads
// ---------------------------------------------------------------------------

/// Builds the single-provider shorthand payload for `POST /api/model-providers`.
///
/// - [apiKey] is included as `api_key` only when the user typed a non-empty
///   value. When blank the field is omitted, so an existing stored key is kept.
/// - [clearApiKey] adds `clear_api_key: true` (explicit "清除已保存密钥" action)
///   and takes precedence over any typed [apiKey].
/// - [apiKeyEnv] is the provider's existing hidden env name; it is never shown
///   or edited in the UI, but is sent back unchanged so legacy environment
///   fallback keeps working.
Map<String, dynamic> buildProviderPayload({
  required String id,
  required String displayName,
  required String baseUrl,
  required List<String> models,
  String apiKeyEnv = '',
  String apiKey = '',
  bool clearApiKey = false,
  Map<String, Map<String, dynamic>> existingModels = const {},
}) {
  final trimmedId = id.trim();
  final trimmedDisplay = displayName.trim();
  final trimmedKey = apiKey.trim();
  return <String, dynamic>{
    'id': trimmedId,
    'display_name': trimmedDisplay.isEmpty ? trimmedId : trimmedDisplay,
    'base_url': baseUrl.trim(),
    'api_key_env': apiKeyEnv.trim(),
    'models': buildProviderModelsPayload(
      models,
      existingModels: existingModels,
    ),
    if (clearApiKey)
      'clear_api_key': true
    else if (trimmedKey.isNotEmpty)
      'api_key': trimmedKey,
  };
}

/// Builds the explicit clear-key request body:
/// `{providers: {<id>: {<existing fields>, clear_api_key: true, api_key_env: <existing>}}}`.
///
/// Only the stored key is cleared; the provider's other stored fields (models
/// including reasoning metadata, base_url, display_name, hidden env name) are
/// echoed back unchanged so a clear action never drops unsaved-looking state.
Map<String, dynamic> buildProviderClearBody(Map<String, dynamic> existing) {
  final id = asStr(existing['id']).trim();
  final models = <Map<String, dynamic>>[];
  for (final m in asMapList(existing['models'])) {
    final mid = asStr(m['id'] ?? m['model']).trim();
    if (mid.isEmpty) continue;
    final entry = Map<String, dynamic>.from(m);
    entry['id'] = mid;
    models.add(entry);
  }
  final display = asStr(existing['display_name']).trim();
  final entry = <String, dynamic>{
    'id': id,
    'display_name': display.isEmpty ? id : display,
    'base_url': asStr(existing['base_url']).trim(),
    'api_key_env': asStr(existing['api_key_env']).trim(),
    'models': models,
    'clear_api_key': true,
  };
  return <String, dynamic>{
    'providers': <String, dynamic>{id: entry},
  };
}

/// Locates the saved provider entry inside a `POST /api/model-providers`
/// response (`{ok: true, providers: [...]}`), so the editor can refresh its
/// local key status (`api_key_configured`, `api_key_masked`, `api_key_source`)
/// straight from the server reply.
Map<String, dynamic>? findProviderInResponse(
  Map<String, dynamic> res,
  String id,
) {
  final wanted = id.trim();
  for (final p in asMapList(res['providers'])) {
    if (asStr(p['id']).trim() == wanted) return p;
  }
  final single = asMap(res['provider']);
  if (single.isNotEmpty &&
      (wanted.isEmpty || asStr(single['id']).trim() == wanted)) {
    return single;
  }
  return null;
}

// ---------------------------------------------------------------------------
// Key status labels (never contains a plaintext key)
// ---------------------------------------------------------------------------

/// Derived, display-safe key status for the provider editor / provider cards.
class ProviderKeyStatus {
  /// Server flag `api_key_configured`.
  final bool configured;

  /// Server flag `local_no_key` (loopback endpoint that needs no key).
  final bool localNoKey;

  /// Server-masked tail (e.g. `••••••••abcd`); may be empty.
  final String masked;

  /// Server `api_key_source` hint (`stored`, `env`, ...); may be empty.
  final String source;

  /// Compact chip shown in the editor, e.g. `已配置 · ••••••••abcd` / `未配置`.
  final String chipLabel;

  /// Helper line under the API Key field.
  final String helperText;

  /// Whether the "清除已保存密钥" action should be offered.
  final bool canClearStored;

  const ProviderKeyStatus({
    required this.configured,
    required this.localNoKey,
    required this.masked,
    required this.source,
    required this.chipLabel,
    required this.helperText,
    required this.canClearStored,
  });

  /// True when the endpoint has a usable key (stored or loopback-exempt).
  bool get effectiveConfigured => configured || localNoKey;
}

/// Resolves display-safe status for the editor (and returns empty/amber state
/// for a brand-new provider when [provider] is null).
ProviderKeyStatus resolveProviderKeyStatus(Map<String, dynamic>? provider) {
  final p = provider ?? const <String, dynamic>{};
  final configured = asBool(p['api_key_configured']);
  final localNoKey = asBool(p['local_no_key']);
  final masked = asStr(p['api_key_masked']).trim();
  final source = asStr(p['api_key_source']).trim().toLowerCase();

  final String chipLabel;
  if (configured && masked.isNotEmpty) {
    chipLabel = '已配置 · $masked';
  } else if (localNoKey) {
    chipLabel = '本机免密钥';
  } else if (configured) {
    chipLabel = '已配置';
  } else {
    chipLabel = '未配置';
  }

  final String helperText;
  if (configured) {
    helperText = masked.isEmpty
        ? '已配置 · 留空保持不变，输入新值即覆盖'
        : '已配置（$masked）· 留空保持不变，输入新值即覆盖';
  } else {
    helperText = '填写 API Key（直接保存到服务端，不在界面回显）';
  }

  // A stored key can be cleared when the provider is configured and the
  // credentials are not purely loopback-exempt. `api_key_source == stored`
  // wins when the backend reports it (covers loopback providers with a key).
  final canClearStored = provider != null &&
      configured &&
      (!localNoKey || source == 'stored' || source == 'saved');

  return ProviderKeyStatus(
    configured: configured,
    localNoKey: localNoKey,
    masked: masked,
    source: source,
    chipLabel: chipLabel,
    helperText: helperText,
    canClearStored: canClearStored,
  );
}

/// Compact status label for a provider card in the catalog list, e.g.
/// `密钥已配置 · ••••••••abcd`, `密钥已配置`, `本机免密钥` or `未配置`.
String providerCardKeyLabel(Map<String, dynamic> provider) {
  final configured = asBool(provider['api_key_configured']);
  final localNoKey = asBool(provider['local_no_key']);
  final masked = asStr(provider['api_key_masked']).trim();
  if (configured) {
    if (masked.isNotEmpty) return '密钥已配置 · $masked';
    return localNoKey ? '本机免密钥' : '密钥已配置';
  }
  if (localNoKey) return '本机免密钥';
  return '未配置';
}

// ---------------------------------------------------------------------------
// One-click bulk assignment
// ---------------------------------------------------------------------------

/// Dedupes and trims agent names while preserving their declared order.
List<String> uniqueAgentNames(Iterable<String> names) {
  final seen = <String>{};
  final out = <String>[];
  for (final raw in names) {
    final n = raw.trim();
    if (n.isNotEmpty && seen.add(n)) out.add(n);
  }
  return out;
}

/// Agent names whose current model is empty (i.e. they rely on the built-in
/// deterministic fallback rules and would be touched by the "only unassigned"
/// bulk scope).
List<String> unassignedAgentNames({
  required List<String> agentNames,
  required Map<String, String> currentAgentModels,
}) {
  final out = <String>[];
  for (final n in uniqueAgentNames(agentNames)) {
    if ((currentAgentModels[n] ?? '').trim().isEmpty) out.add(n);
  }
  return out;
}

/// Builds the `POST /api/model-assignments` patch for the bulk dialog.
///
/// - All scope ([unassignedOnly] false): writes `main` with `mode: "model"`
///   plus an explicit entry for every agent in [agentNames] (never a wildcard,
///   so every agent is marked explicitly assigned). `reasoning_effort` is
///   always included, even when empty (meaning "default").
/// - Unassigned scope ([unassignedOnly] true): writes only agents whose current
///   model in [currentAgentModels] is empty; `main` and already-assigned agents
///   are left untouched.
///
/// Returns an empty map when [model] is empty or when the unassigned scope has
/// nothing to assign (the dialog disables apply in both cases).
Map<String, dynamic> buildBulkAssignmentsPatch({
  required String provider,
  required String model,
  required String reasoningEffort,
  required bool unassignedOnly,
  required List<String> agentNames,
  Map<String, String> currentAgentModels = const {},
}) {
  final p = provider.trim();
  final m = model.trim();
  final effort = normalizeReasoningEffort(reasoningEffort);
  if (m.isEmpty) return <String, dynamic>{};

  final names = unassignedOnly
      ? unassignedAgentNames(
          agentNames: agentNames,
          currentAgentModels: currentAgentModels,
        )
      : uniqueAgentNames(agentNames);

  final agents = <String, dynamic>{
    for (final n in names)
      n: <String, dynamic>{
        'provider': p,
        'model': m,
        'reasoning_effort': effort,
      },
  };

  if (unassignedOnly) {
    if (agents.isEmpty) return <String, dynamic>{};
    return <String, dynamic>{'agents': agents};
  }

  return <String, dynamic>{
    'main': <String, dynamic>{
      'provider': p,
      'model': m,
      'mode': 'model',
      'reasoning_effort': effort,
    },
    'agents': agents,
  };
}
