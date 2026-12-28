import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/domain/models/galaxy_snapshots.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';
import 'package:galaxy_ui/ui/features/models/models_bulk_dialog.dart';
import 'package:galaxy_ui/ui/features/models/models_payloads.dart';
import 'package:galaxy_ui/ui/features/models/provider_editor.dart';

/// Models & Agents: primary route hero, role-routing matrix (main + 10
/// maintenance agents), direct-provider catalog, read-only bridge state and
/// a real chat test panel through the standalone gateway.
class ModelsView extends StatefulWidget {
  const ModelsView({super.key});

  @override
  State<ModelsView> createState() => _ModelsViewState();
}

class _RouteDraft {
  String provider;
  String model;
  String effort;

  _RouteDraft({
    required this.provider,
    required this.model,
    required this.effort,
  });

  String get key =>
      model.isEmpty ? '' : (provider.isEmpty ? model : '$provider::$model');

  _RouteDraft copy() =>
      _RouteDraft(provider: provider, model: model, effort: effort);
}

class _ModelOption {
  final String key;
  final String provider;
  final String model;
  final bool isMain;
  final List<String> roles;
  final String source;

  const _ModelOption({
    required this.key,
    required this.provider,
    required this.model,
    this.isMain = false,
    this.roles = const [],
    this.source = 'gateway',
  });
}

class _ChatMessage {
  final bool isUser;
  final bool isError;
  final String text;
  final String provider;
  final String model;
  final int elapsedMs;
  final int totalTokens;
  final List<String> warnings;
  final DateTime at;

  const _ChatMessage({
    required this.isUser,
    required this.text,
    this.isError = false,
    this.provider = '',
    this.model = '',
    this.elapsedMs = 0,
    this.totalTokens = 0,
    this.warnings = const [],
    required this.at,
  });

  factory _ChatMessage.user(String text) =>
      _ChatMessage(isUser: true, text: text, at: DateTime.now());

  factory _ChatMessage.assistant(
    String text, {
    String provider = '',
    String model = '',
    int elapsedMs = 0,
    int totalTokens = 0,
    List<String> warnings = const [],
  }) => _ChatMessage(
    isUser: false,
    text: text,
    provider: provider,
    model: model,
    elapsedMs: elapsedMs,
    totalTokens: totalTokens,
    warnings: warnings,
    at: DateTime.now(),
  );

  factory _ChatMessage.error(String text, {int elapsedMs = 0}) => _ChatMessage(
    isUser: false,
    isError: true,
    text: text,
    elapsedMs: elapsedMs,
    at: DateTime.now(),
  );
}

class _ModelsViewState extends State<ModelsView> {
  static const Map<String, String> _agentFallbackRoles = {
    'planner': '任务规划：拆解目标、编排步骤并调度工具与子代理',
    'world_narrator': '世界叙述：AI 描绘当前周围世界概况；外部信息由工具引用插入',
  };

  ModelsBundle? _bundle;
  List<Map<String, dynamic>> _available = const [];
  bool _availableFailed = false;
  bool _loading = true;
  bool _refreshing = false;
  bool _saving = false;
  String? _error;

  _RouteDraft _main = _RouteDraft(provider: '', model: '', effort: '');
  _RouteDraft _origMain = _RouteDraft(provider: '', model: '', effort: '');
  String _origMainMode = 'auto';
  Map<String, _RouteDraft> _agents = {};
  Map<String, _RouteDraft> _origAgents = {};
  bool _onlyAssigned = false;

  final TextEditingController _chatInput = TextEditingController();
  final ScrollController _chatScroll = ScrollController();
  final List<_ChatMessage> _messages = [];
  bool _sending = false;
  String? _chatThreadId;

  int _lastRefreshTick = -1;
  bool _initialized = false;

  // ------------------------------------------------------------------ lifecycle
  @override
  void initState() {
    super.initState();
    _chatInput.addListener(_onChatInputChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _load(initial: true);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.of(context);
    if (!_initialized) {
      _initialized = true;
      _lastRefreshTick = app.refreshTick;
      return;
    }
    if (app.refreshTick != _lastRefreshTick) {
      _lastRefreshTick = app.refreshTick;
      _load();
    }
  }

  @override
  void dispose() {
    _chatInput.removeListener(_onChatInputChanged);
    _chatInput.dispose();
    _chatScroll.dispose();
    super.dispose();
  }

  void _onChatInputChanged() {
    if (mounted) setState(() {});
  }

  // ------------------------------------------------------------------ data
  Future<T?> _safe<T>(Future<T> f) async {
    try {
      return await f;
    } catch (_) {
      return null;
    }
  }

  String _friendlyError(Object e) {
    final text = e.toString().replaceFirst('Exception: ', '');
    return text.isEmpty ? '未知错误' : text;
  }

  String _normalizeEffort(String raw) => normalizeReasoningEffort(raw);

  Future<void> _load({bool initial = false, bool notify = false}) async {
    if (!mounted) return;
    final app = AppScope.of(context, listen: false);
    if (_refreshing && !initial) return;
    setState(() {
      if (initial || _bundle == null) _loading = true;
      _refreshing = true;
      if (_bundle == null) _error = null;
    });

    final availableFuture = _safe(app.repo.fetchAvailableModels());
    ModelsBundle? bundle;
    String? errorText;
    try {
      bundle = await app.repo.fetchModelsBundle();
    } catch (e) {
      errorText = _friendlyError(e);
    }
    final availableResp = await availableFuture;
    if (!mounted) return;

    if (bundle == null) {
      setState(() {
        _loading = false;
        _refreshing = false;
        if (_bundle == null) _error = errorText ?? '无法读取模型路由配置';
      });
      if (notify) {
        app.toast('刷新失败：${errorText ?? '无法读取模型路由配置'}', kind: ToastKind.error);
      }
      return;
    }

    final main = asMap(bundle.assignments['main']);
    final agentsMap = asMap(bundle.assignments['agents']);
    final names = <String>[...bundle.agentNames];
    for (final k in agentsMap.keys) {
      if (!names.contains(k)) names.add(k);
    }
    final nextMain = _RouteDraft(
      provider: asStr(main['provider']),
      model: asStr(main['model']),
      effort: _normalizeEffort(asStr(main['reasoning_effort'])),
    );
    final nextAgents = <String, _RouteDraft>{};
    for (final n in names) {
      final a = asMap(agentsMap[n]);
      nextAgents[n] = _RouteDraft(
        provider: asStr(a['provider']),
        model: asStr(a['model']),
        effort: _normalizeEffort(asStr(a['reasoning_effort'])),
      );
    }
    setState(() {
      _bundle = bundle;
      _main = nextMain;
      _origMain = nextMain.copy();
      _origMainMode = asStr(main['mode'], 'auto');
      _agents = nextAgents;
      _origAgents = {for (final e in nextAgents.entries) e.key: e.value.copy()};
      final avail = availableResp;
      _available = avail == null ? const [] : asMapList(avail['data']);
      _availableFailed = avail == null;
      _loading = false;
      _refreshing = false;
      _error = null;
    });
    if (notify) app.toast('模型与路由已刷新', kind: ToastKind.success);
  }

  // ------------------------------------------------------------------ routing edits
  bool get _mainDirty =>
      _main.provider != _origMain.provider ||
      _main.model != _origMain.model ||
      _main.effort != _origMain.effort;

  bool _agentDirty(String name) {
    final a = _agents[name];
    final o = _origAgents[name];
    if (a == null || o == null) return false;
    return a.provider != o.provider ||
        a.model != o.model ||
        a.effort != o.effort;
  }

  int get _dirtyCount =>
      (_mainDirty ? 1 : 0) + _agents.keys.where(_agentDirty).length;

  List<String> get _agentNames {
    final b = _bundle;
    if (b == null) return const [];
    final names = <String>[...b.agentNames];
    final agentsMap = asMap(b.assignments['agents']);
    for (final k in agentsMap.keys) {
      if (!names.contains(k)) names.add(k);
    }
    for (final k in _agents.keys) {
      if (!names.contains(k)) names.add(k);
    }
    return names;
  }

  List<_ModelOption> _buildOptions() {
    final map = <String, _ModelOption>{};
    for (final m in _available) {
      final model = asStr(m['model']);
      final provider = asStr(m['provider']);
      final key = asStr(
        m['id'],
        model.isEmpty ? '' : (provider.isEmpty ? model : '$provider::$model'),
      );
      if (key.isEmpty) continue;
      map[key] = _ModelOption(
        key: key,
        provider: provider.isNotEmpty
            ? provider
            : (key.contains('::') ? key.split('::').first : ''),
        model: model.isNotEmpty
            ? model
            : (key.contains('::') ? key.split('::').last : key),
        isMain: asBool(m['galaxy_main']),
        roles: asStringList(m['galaxy_roles']),
        source: 'gateway',
      );
    }
    for (final p in _bundle?.providers ?? const <Map<String, dynamic>>[]) {
      final pid = asStr(p['id']);
      if (pid.isEmpty) continue;
      for (final m in asMapList(p['models'])) {
        final mid = asStr(m['id'] ?? m['model']);
        if (mid.isEmpty) continue;
        final key = '$pid::$mid';
        map.putIfAbsent(
          key,
          () => _ModelOption(
            key: key,
            provider: pid,
            model: mid,
            source: 'provider',
          ),
        );
      }
    }
    void addDraft(_RouteDraft d) {
      if (d.model.isEmpty) return;
      map.putIfAbsent(
        d.key,
        () => _ModelOption(
          key: d.key,
          provider: d.provider,
          model: d.model,
          source: 'assignment',
        ),
      );
    }

    addDraft(_main);
    for (final d in _agents.values) {
      addDraft(d);
    }
    final list = map.values.toList();
    list.sort((a, b) {
      if (a.isMain != b.isMain) return a.isMain ? -1 : 1;
      return a.key.compareTo(b.key);
    });
    return list;
  }

  void _selectRoute(_RouteDraft draft, String key, List<_ModelOption> options) {
    setState(() {
      if (key.isEmpty) {
        draft.provider = '';
        draft.model = '';
        return;
      }
      _ModelOption? opt;
      for (final o in options) {
        if (o.key == key) {
          opt = o;
          break;
        }
      }
      if (opt != null) {
        draft.provider = opt.provider;
        draft.model = opt.model;
      } else if (key.contains('::')) {
        final parts = key.split('::');
        draft.provider = parts.first;
        draft.model = parts.sublist(1).join('::');
      } else {
        draft.provider = '';
        draft.model = key;
      }
    });
  }

  void _resetEdits() {
    if (_dirtyCount == 0) return;
    setState(() {
      _main = _origMain.copy();
      _agents = {for (final e in _origAgents.entries) e.key: e.value.copy()};
    });
    final app = AppScope.of(context, listen: false);
    app.toast('已还原未保存的路由修改', kind: ToastKind.info);
  }

  Future<void> _saveRouting() async {
    if (_saving) return;
    final app = AppScope.of(context, listen: false);
    if (_dirtyCount == 0) {
      app.toast('没有待保存的路由变更', kind: ToastKind.info);
      return;
    }
    final patch = <String, dynamic>{};
    final mainRouteChanged =
        _main.model != _origMain.model || _main.provider != _origMain.provider;
    if (_mainDirty) {
      patch['main'] = <String, dynamic>{
        'provider': _main.provider,
        'model': _main.model,
        'reasoning_effort': _main.effort,
        if (mainRouteChanged) 'mode': _main.model.isEmpty ? 'auto' : 'model',
      };
    }
    final agentPatch = <String, dynamic>{};
    for (final name in _agents.keys) {
      if (!_agentDirty(name)) continue;
      final d = _agents[name]!;
      agentPatch[name] = <String, dynamic>{
        'provider': d.provider,
        'model': d.model,
        'reasoning_effort': d.effort,
      };
    }
    if (agentPatch.isNotEmpty) patch['agents'] = agentPatch;

    setState(() => _saving = true);
    try {
      final res = await app.repo.saveModelAssignments(patch);
      if (!mounted) return;
      if (res['ok'] == false) {
        final msg = asStr(res['error'], '服务端拒绝了路由更新');
        setState(() => _saving = false);
        app.toast('保存路由失败：$msg', kind: ToastKind.error);
        return;
      }
      final parts = <String>[];
      if (_mainDirty) parts.add('主模型 ${_main.key.isEmpty ? '未指定' : _main.key}');
      if (agentPatch.isNotEmpty) parts.add('${agentPatch.length} 个代理');
      app.toast('路由已保存：${parts.join(' · ')}', kind: ToastKind.success);
      await _load();
      if (mounted) setState(() => _saving = false);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      app.toast('保存路由失败：${_friendlyError(e)}', kind: ToastKind.error);
    }
  }

  // ------------------------------------------------------------------ bulk set
  Future<void> _openBulkSetDialog() async {
    if (_saving || _refreshing) return;
    final names = _agentNames;
    // Use the persisted (loaded) assignments, not unsaved row drafts: applying
    // reloads the bundle, so "only unassigned" must match what the Hub still
    // has empty (a draft that was never saved will not survive the reload).
    final currentAgentModels = <String, String>{
      for (final n in names) n: asStr(_origAgents[n]?.model).trim(),
    };
    final bulkOptions = <BulkModelOption>[
      for (final o in _buildOptions())
        BulkModelOption(
          key: o.key,
          provider: o.provider,
          model: o.model,
          isMain: o.isMain,
          roles: o.roles,
          source: o.source,
        ),
    ];
    final app = AppScope.of(context, listen: false);
    final request = await showBulkSetDialog(
      context,
      options: bulkOptions,
      agentNames: names,
      currentAgentModels: currentAgentModels,
      onApply: (req) async {
        // Explicit main + explicit per-agent map (no wildcard): every agent is
        // written and marked explicitly assigned. Unassigned scope only writes
        // agents whose current model is empty and leaves main untouched.
        final patch = buildBulkAssignmentsPatch(
          provider: req.provider,
          model: req.model,
          reasoningEffort: req.effort,
          unassignedOnly: req.scope == BulkSetScope.unassigned,
          agentNames: names,
          currentAgentModels: currentAgentModels,
        );
        if (patch.isEmpty) {
          const msg = '没有可应用的代理，请检查当前分配状态';
          app.toast('一键设置失败：$msg', kind: ToastKind.error);
          return msg;
        }
        try {
          final res = await app.repo.saveModelAssignments(patch);
          if (res['ok'] == false) {
            final msg = asStr(res['error'], '服务端拒绝了批量设置');
            app.toast('一键设置失败：$msg', kind: ToastKind.error);
            return msg;
          }
          return null;
        } catch (e) {
          final msg = _friendlyError(e);
          app.toast('一键设置失败：$msg', kind: ToastKind.error);
          return msg;
        }
      },
    );
    if (!mounted || request == null) return;
    final targetLabel = request.scope == BulkSetScope.all
        ? '主模型 + ${request.targetAgentNames.length} 个代理'
        : '${request.targetAgentNames.length} 个未指定代理';
    final effortLabel = reasoningEffortLabel(request.effort, bulk: true);
    app.toast(
      '已设置 $targetLabel：${request.routeKey} · $effortLabel',
      kind: ToastKind.success,
    );
    // Reload from the Hub so dirty indicators reset and the assigned counters
    // (hero + matrix) reflect the explicit assignments written above.
    await _load();
  }

  // ------------------------------------------------------------------ providers
  Future<void> _openProviderEditor({Map<String, dynamic>? existing}) async {
    final ids = (_bundle?.providers ?? const <Map<String, dynamic>>[])
        .map((p) => asStr(p['id']))
        .where((s) => s.isNotEmpty)
        .toList();
    final saved = await showProviderEditor(
      context,
      existing: existing,
      existingIds: ids,
    );
    if (!mounted) return;
    if (saved) {
      // The dialog surfaces server errors inline and refreshes its own masked
      // key status; reload the catalog from the Hub so provider cards reflect
      // the latest key status and model list (saved or cleared).
      await _load();
    }
  }

  // ------------------------------------------------------------------ chat
  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_chatScroll.hasClients) return;
      final target = _chatScroll.position.maxScrollExtent;
      _chatScroll.animateTo(
        target,
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
      );
    });
  }

  Future<void> _sendChat() async {
    if (_sending) return;
    final app = AppScope.of(context, listen: false);
    final text = _chatInput.text.trim();
    if (text.isEmpty) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _messages.add(_ChatMessage.user(text));
      _sending = true;
    });
    _chatInput.clear();
    _scrollToBottom();
    final sw = Stopwatch()..start();
    try {
      final res = await app.repo.standaloneChat(text, threadId: _chatThreadId);
      sw.stop();
      if (!mounted) return;
      final llm = asMap(res['llm']);
      final speech = asStr(
        res['speech'] ??
            res['reply'] ??
            res['text'] ??
            res['content'] ??
            res['message'],
      );
      final provider = asStr(res['provider'] ?? llm['provider']);
      final model = asStr(res['model'] ?? llm['model']);
      final usage = asMap(res['usage']);
      final warnings = asStringList(res['warnings']);
      final tid = asStr(res['thread_id']);
      setState(() {
        _sending = false;
        if (tid.isNotEmpty) _chatThreadId = tid;
        _messages.add(
          _ChatMessage.assistant(
            speech.isEmpty ? '模型未返回可见文本（可能被上游截断或安全策略拦截）。' : speech,
            provider: provider,
            model: model,
            elapsedMs: sw.elapsedMilliseconds,
            totalTokens: asInt(usage['total_tokens']),
            warnings: warnings,
          ),
        );
      });
      if (speech.isEmpty) {
        app.toast('模型返回为空，请查看回复中的警告信息', kind: ToastKind.warning);
      }
    } catch (e) {
      sw.stop();
      if (!mounted) return;
      final msg = _friendlyError(e);
      setState(() {
        _sending = false;
        _messages.add(
          _ChatMessage.error(msg, elapsedMs: sw.elapsedMilliseconds),
        );
      });
      app.toast('对话请求失败：$msg', kind: ToastKind.error);
    }
    _scrollToBottom();
  }

  void _clearChat() {
    if (_sending) return;
    final app = AppScope.of(context, listen: false);
    setState(() {
      _messages.clear();
      _chatThreadId = null;
    });
    app.toast('已清空对话并开启新线程', kind: ToastKind.info);
  }

  // ------------------------------------------------------------------ build
  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    return Padding(
      key: const Key('models_view'),
      padding: const EdgeInsets.fromLTRB(24, 18, 24, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildHeader(context, app),
          const SizedBox(height: 14),
          Expanded(
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 280),
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              child: _buildBody(context, app),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHeader(BuildContext context, AppController app) {
    final dirty = _dirtyCount;
    if (kDesktopMinimal) {
      return MinimalPageHeader(
        title: '模型与代理',
        subtitle: '模型路由矩阵、Provider 目录与对话测试',
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            GradientButton(
              key: const Key('models_refresh'),
              label: _refreshing ? '刷新中…' : '刷新',
              icon: Icons.refresh_rounded,
              compact: true,
              onPressed: _refreshing ? null : () => _load(notify: true),
            ),
            const SizedBox(width: 8),
            GradientButton(
              key: const Key('models_save'),
              label: _saving ? '保存中…' : (dirty > 0 ? '保存路由 ($dirty)' : '保存路由'),
              icon: Icons.save_rounded,
              primary: true,
              compact: true,
              onPressed: _saving ? null : () => _saveRouting,
            ),
          ],
        ),
      );
    }
    return Row(
      children: [
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            gradient: LinearGradient(
              colors: [
                GColors.amber.withValues(alpha: 0.24),
                GColors.amber.withValues(alpha: 0.06),
              ],
            ),
            border: Border.all(color: GColors.amber.withValues(alpha: 0.38)),
            boxShadow: [
              BoxShadow(
                color: GColors.amber.withValues(alpha: 0.16),
                blurRadius: 18,
              ),
            ],
          ),
          child: const Icon(Icons.hub_rounded, color: GColors.amber, size: 22),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Text(
                    '模型与代理',
                    style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w800,
                      color: GColors.text,
                      letterSpacing: 0.4,
                    ),
                  ),
                  const SizedBox(width: 10),
                  const PillBadge(
                    'ROUTING & AGENTS',
                    color: GColors.amber,
                    icon: Icons.auto_awesome_rounded,
                    dense: true,
                  ),
                  if (dirty > 0) ...[
                    const SizedBox(width: 6),
                    PillBadge(
                      '$dirty 项待保存',
                      color: GColors.amber,
                      icon: Icons.edit_rounded,
                      dense: true,
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 3),
              const Text(
                'Models & Agents · 角色路由矩阵、直连 Provider 目录与独立网关对话测试',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: GColors.muted),
              ),
            ],
          ),
        ),
        const SizedBox(width: 10),
        Wrap(
          spacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            GradientButton(
              key: const Key('models_refresh'),
              label: _refreshing ? '刷新中…' : '刷新',
              icon: Icons.refresh_rounded,
              compact: true,
              accent: GColors.amber,
              onPressed: _refreshing ? null : () => _load(notify: true),
            ),
            GradientButton(
              key: const Key('models_save'),
              label: _saving ? '保存中…' : (dirty > 0 ? '保存路由 ($dirty)' : '保存路由'),
              icon: Icons.save_rounded,
              primary: true,
              compact: true,
              accent: GColors.amber,
              onPressed: _saving ? null : _saveRouting,
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildBody(BuildContext context, AppController app) {
    if (_loading && _bundle == null) {
      return ListView(
        key: const ValueKey('models_loading'),
        children: const [
          SizedBox(height: 4),
          FeaturePanel(
            padding: EdgeInsets.all(18),
            child: SkeletonPanel(rows: 6, rowHeight: 62),
          ),
        ],
      );
    }
    if (_error != null && _bundle == null) {
      return ErrorRetryView(
        key: const ValueKey('models_error'),
        title: '模型与代理加载失败',
        message: _error!,
        onRetry: () => _load(initial: true),
      );
    }
    return SingleChildScrollView(
      key: const ValueKey('models_content'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Entrance(child: _buildHero(context, app)),
          const SizedBox(height: 14),
          Entrance(delayMs: 60, child: _buildMatrix(context, app)),
          const SizedBox(height: 14),
          Entrance(delayMs: 120, child: _buildProviders(context, app)),
          const SizedBox(height: 14),
          Entrance(delayMs: 160, child: _buildBridge(context, app)),
          const SizedBox(height: 14),
          Entrance(delayMs: 200, child: _buildChat(context, app)),
          const SizedBox(height: 6),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ hero
  Widget _buildHero(BuildContext context, AppController app) {
    final bundle = _bundle!;
    final assignments = bundle.assignments;
    final hubMain = asMap(assignments['main']);
    final standaloneMain = asMap(asMap(app.status['models'])['main']);
    final provider = asStr(hubMain['provider']).isNotEmpty
        ? asStr(hubMain['provider'])
        : asStr(standaloneMain['provider']);
    final model = asStr(hubMain['model']).isNotEmpty
        ? asStr(hubMain['model'])
        : asStr(standaloneMain['model']);
    final effort = asStr(hubMain['reasoning_effort']).isNotEmpty
        ? asStr(hubMain['reasoning_effort'])
        : asStr(standaloneMain['reasoning_effort']);
    final mode = asStr(hubMain['mode'], 'auto');
    final key = asStr(
      hubMain['key'],
      model.isEmpty ? '' : (provider.isEmpty ? model : '$provider::$model'),
    );
    final fromHub = asStr(hubMain['model']).isNotEmpty;
    final providers = bundle.providers;
    final agents = asMap(assignments['agents']);
    final totalAgents = bundle.agentNames.isEmpty
        ? agents.length
        : bundle.agentNames.length;
    final assignedAgents = agents.values
        .where((v) => asStr(asMap(v)['model']).isNotEmpty)
        .length;
    final gatewayOk = app.gatewayHealthy;
    final gatewayVersion = asStr(app.status['version']);
    final hubUpstream = asMap(asMap(app.status['hub'])['upstream']);
    final upstreamConfigured = asBool(hubUpstream['configured']);
    final upstreamModel = asStr(hubUpstream['model']);
    final bridge = asMap(assignments['bridge']);
    final bridgeEnabled = asBool(bridge['enabled']);
    final availableCount = _availableFailed ? null : _available.length;
    final routeKey = key.isEmpty ? '未指定主模型' : key;

    return Container(
      decoration: kDesktopMinimal
          ? BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xFF16181C), Color(0xFF111316)]),
              border: Border.all(color: const Color(0x12FFFFFF)),
              boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.28), blurRadius: 24, offset: const Offset(0, 10))],
            )
          : BoxDecoration(
              borderRadius: BorderRadius.circular(22),
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  GColors.amber.withValues(alpha: 0.15),
                  kDesktopMinimal ? const Color(0xFF17191D) : const Color(0xFF17182B),
                  kDesktopMinimal ? const Color(0xCC111316) : const Color(0xB30E1730),
                ],
              ),
              border: Border.all(color: GColors.amber.withValues(alpha: 0.3)),
              boxShadow: [
                BoxShadow(
                  color: GColors.amber.withValues(alpha: 0.1),
                  blurRadius: 26,
                  offset: const Offset(0, 10),
                ),
              ],
            ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(kDesktopMinimal ? 16 : 22),
        child: Stack(
          children: [
            if (!kDesktopMinimal)
              Positioned(
                right: -60,
                top: -80,
                child: IgnorePointer(
                  child: Container(
                    width: 260,
                    height: 260,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: RadialGradient(
                        colors: [
                          GColors.amber.withValues(alpha: 0.26),
                          GColors.amber.withValues(alpha: 0.0),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      const PillBadge(
                        '当前主模型',
                        color: GColors.amber,
                        icon: Icons.auto_awesome_rounded,
                      ),
                      const PillBadge(
                        'PRIMARY ROUTE',
                        color: GColors.amber,
                        dense: true,
                      ),
                      PillBadge(
                        gatewayOk
                            ? '独立网关在线${gatewayVersion.isEmpty ? '' : ' v$gatewayVersion'}'
                            : '独立网关离线',
                        color: gatewayOk ? GColors.mint : GColors.coral,
                        icon: Icons.circle,
                        dense: true,
                      ),
                      if (!fromHub)
                        const PillBadge(
                          'Hub 未分配 · 展示独立网关配置',
                          color: GColors.amber,
                          dense: true,
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (provider.isNotEmpty)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: GColors.amber.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: GColors.amber.withValues(alpha: 0.36),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.dns_rounded,
                                size: 13,
                                color: GColors.amber,
                              ),
                              const SizedBox(width: 5),
                              Text(
                                provider,
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  fontFamily: 'Consolas',
                                  fontWeight: FontWeight.w700,
                                  color: GColors.amber,
                                ),
                              ),
                            ],
                          ),
                        ),
                      if (provider.isNotEmpty)
                        const Text(
                          '::',
                          style: TextStyle(
                            fontSize: 16,
                            color: GColors.muted,
                            fontFamily: 'Consolas',
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 520),
                        child: Tooltip(
                          message: routeKey,
                          child: Text(
                            model.isEmpty ? '未指定主模型' : model,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 24,
                              fontFamily: 'Consolas',
                              fontWeight: FontWeight.w800,
                              color: model.isEmpty
                                  ? GColors.muted
                                  : GColors.text,
                              letterSpacing: 0.2,
                              height: 1.15,
                            ),
                          ),
                        ),
                      ),
                      PillBadge(
                        effort.isEmpty ? '推理强度 默认' : '推理强度 $effort',
                        color: GColors.amber,
                        icon: Icons.psychology_alt_rounded,
                        dense: true,
                      ),
                      PillBadge(
                        'mode=$mode',
                        color: mode == 'model' ? GColors.mint : GColors.amber,
                        dense: true,
                      ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  Tooltip(
                    message: '完整路由键：${key.isEmpty ? '（未分配）' : key}',
                    child: Text(
                      'route key  ${key.isEmpty ? '—' : key}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11,
                        color: GColors.muted,
                        fontFamily: 'Consolas',
                      ),
                    ),
                  ),
                  const SizedBox(height: 13),
                  LayoutBuilder(
                    builder: (context, c) {
                      final cols = c.maxWidth >= 760 ? 4 : 2;
                      final gap = 10.0;
                      final tileW = (c.maxWidth - gap * (cols - 1)) / cols;
                      return Wrap(
                        spacing: gap,
                        runSpacing: gap,
                        children: [
                          _HeroStat(
                            width: tileW,
                            label: 'Provider 目录',
                            value: '${providers.length}',
                            unit: '个直连 Provider',
                            icon: Icons.dns_rounded,
                            color: GColors.cyan,
                          ),
                          _HeroStat(
                            width: tileW,
                            label: '可用模型',
                            value: availableCount == null
                                ? '—'
                                : '$availableCount',
                            unit: _availableFailed
                                ? '网关 /v1/models 不可用'
                                : '来自 /v1/models + 目录',
                            icon: Icons.view_in_ar_rounded,
                            color: GColors.sky,
                          ),
                          _HeroStat(
                            width: tileW,
                            label: '代理路由',
                            value: '$assignedAgents / $totalAgents',
                            unit: '已显式分配 · 其余走规则回退',
                            icon: Icons.smart_toy_rounded,
                            color: GColors.violet,
                          ),
                          _HeroStat(
                            width: tileW,
                            label: 'Bridge 旧桥',
                            value: bridgeEnabled ? '已启用' : '已关闭',
                            unit: bridgeEnabled ? '流量可能回退 DSH 桥' : '默认关闭，不回退旧桥',
                            icon: Icons.device_hub_rounded,
                            color: bridgeEnabled ? GColors.amber : GColors.mint,
                          ),
                        ],
                      );
                    },
                  ),
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 11,
                      vertical: 9,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: 0.07),
                      ),
                    ),
                    child: Wrap(
                      spacing: 7,
                      runSpacing: 7,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        const Icon(
                          Icons.route_rounded,
                          size: 14,
                          color: GColors.amber,
                        ),
                        const Text(
                          '路由优先级',
                          style: TextStyle(
                            fontSize: 11,
                            color: GColors.muted,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        _FlowChip(
                          label: '直连 Provider 优先',
                          active: providers.isNotEmpty,
                          color: GColors.cyan,
                          icon: Icons.dns_rounded,
                        ),
                        const Icon(
                          Icons.arrow_forward_rounded,
                          size: 12,
                          color: GColors.muted,
                        ),
                        _FlowChip(
                          label: upstreamConfigured
                              ? 'upstream${upstreamModel.isEmpty ? '' : ' · $upstreamModel'}'
                              : 'upstream 未配置',
                          active: upstreamConfigured,
                          color: GColors.sky,
                          icon: Icons.cloud_rounded,
                        ),
                        const Icon(
                          Icons.arrow_forward_rounded,
                          size: 12,
                          color: GColors.muted,
                        ),
                        _FlowChip(
                          label: bridgeEnabled ? 'Bridge 已启用' : 'Bridge 默认关闭',
                          active: bridgeEnabled,
                          color: GColors.violet,
                          icon: Icons.device_hub_rounded,
                        ),
                        const SizedBox(width: 2),
                        const Text(
                          '· 未显式分配的代理使用内置确定性规则，模型失败自动回退规则',
                          style: TextStyle(
                            fontSize: 10.5,
                            color: GColors.muted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------------ role matrix
  Widget _buildMatrix(BuildContext context, AppController app) {
    final bundle = _bundle!;
    final names = _agentNames;
    final runtime = <String, Map<String, dynamic>>{
      for (final r in bundle.agentRuntime) asStr(r['agent']): r,
    };
    final options = _buildOptions();
    final visibleAgents = names
        .where((n) => !_onlyAssigned || asStr(_agents[n]?.model).isNotEmpty)
        .toList();
    final dirty = _dirtyCount;
    final assignedCount = names
        .where((n) => asStr(_agents[n]?.model).isNotEmpty)
        .length;

    return LayoutBuilder(
      builder: (context, c) {
        final wide = c.maxWidth >= 880;
        return _SectionPanel(
          icon: Icons.smart_toy_rounded,
          title: '角色路由矩阵',
          subtitle:
              '主模型 + ${names.length} 个维护代理 · 单行修改仅提交变更字段 · 支持「一键设置全部」统一主模型与代理',
          accent: GColors.amber,
          trailing: Wrap(
            spacing: 7,
            runSpacing: 7,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (dirty > 0)
                PillBadge(
                  '$dirty 项待保存',
                  color: GColors.amber,
                  icon: Icons.edit_rounded,
                  dense: true,
                ),
              GradientButton(
                key: const Key('models_bulk_set'),
                label: '一键设置全部',
                icon: Icons.auto_awesome_rounded,
                primary: true,
                compact: true,
                accent: GColors.amber,
                onPressed: (_saving || _refreshing) ? null : _openBulkSetDialog,
              ),
              _MiniToggle(
                key: const Key('models_only_assigned'),
                label: '仅显示已分配',
                icon: Icons.filter_alt_rounded,
                active: _onlyAssigned,
                accent: GColors.amber,
                onTap: () => setState(() => _onlyAssigned = !_onlyAssigned),
              ),
              _MiniButton(
                key: const Key('models_reset_edits'),
                label: '还原修改',
                icon: Icons.undo_rounded,
                enabled: dirty > 0 && !_saving,
                accent: GColors.muted,
                onTap: _resetEdits,
              ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  PillBadge(
                    '已分配 $assignedCount / ${names.length} 代理',
                    color: assignedCount > 0 ? GColors.violet : GColors.muted,
                    icon: Icons.account_tree_rounded,
                    dense: true,
                  ),
                  const PillBadge(
                    '主模型路由',
                    color: GColors.amber,
                    icon: Icons.auto_awesome_rounded,
                    dense: true,
                  ),
                  if (_availableFailed)
                    const PillBadge(
                      '网关 /v1/models 不可用 · 仅显示本地目录',
                      color: GColors.coral,
                      icon: Icons.cloud_off_rounded,
                      dense: true,
                    ),
                  Text(
                    _onlyAssigned
                        ? '筛选开启：仅显示已显式分配模型的代理'
                        : '未指定模型的代理按内置规则回退（fail-closed 评审不放行）',
                    style: const TextStyle(
                      fontSize: 10.5,
                      color: GColors.muted,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              _RoleRow(
                wide: wide,
                name: 'main',
                title: '主模型',
                badge: 'MAIN',
                role: '对话与独立网关的主推理路由；负责 /api/standalone/chat 与默认上游调用',
                icon: Icons.auto_awesome_rounded,
                accent: GColors.amber,
                draft: _main,
                dirty: _mainDirty,
                options: options,
                onRouteChanged: (k) => _selectRoute(_main, k, options),
                onEffortChanged: (e) => setState(() => _main.effort = e),
                stats: [
                  (
                    'mode',
                    _origMainMode == 'model'
                        ? 'model'
                        : (_main.model.isEmpty ? 'auto' : 'model'),
                  ),
                ],
                routeKey: const Key('models_route_main'),
                effortKey: const Key('models_effort_main'),
              ),
              for (final name in visibleAgents) ...[
                const SizedBox(height: 8),
                _RoleRow(
                  wide: wide,
                  name: name,
                  title: name,
                  badge: runtime[name] == null ? 'AGENT' : null,
                  role: _roleFor(name, runtime),
                  icon: Icons.smart_toy_rounded,
                  accent: GColors.violet,
                  draft:
                      _agents[name] ??
                      _RouteDraft(provider: '', model: '', effort: ''),
                  dirty: _agentDirty(name),
                  options: options,
                  onRouteChanged: (k) =>
                      _selectRoute(_agents[name]!, k, options),
                  onEffortChanged: (e) =>
                      setState(() => _agents[name]!.effort = e),
                  stats: [
                    ('runs', '${asInt(runtime[name]?['runs'])}'),
                    ('exp', '${asInt(runtime[name]?['experiences'])}'),
                  ],
                  permissions: asStringList(runtime[name]?['permissions']),
                  routeKey: Key('models_route_$name'),
                  effortKey: Key('models_effort_$name'),
                ),
              ],
              if (_onlyAssigned && visibleAgents.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.03),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: 0.07),
                      ),
                    ),
                    child: const Text(
                      '当前没有代理被显式分配模型（除主模型外）。关闭「仅显示已分配」可查看并配置全部代理。',
                      style: TextStyle(
                        fontSize: 12,
                        color: GColors.muted,
                        height: 1.5,
                      ),
                    ),
                  ),
                ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '保存时只提交发生变化的 main / agents 字段；主模型更换路由时同步写入 mode=model。保存后重新读取服务端确认。',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 10.5,
                        color: GColors.muted,
                        height: 1.45,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  GradientButton(
                    key: const Key('models_save_bottom'),
                    label: _saving
                        ? '保存中…'
                        : (dirty > 0 ? '保存路由 ($dirty)' : '保存路由'),
                    icon: Icons.save_rounded,
                    primary: true,
                    accent: GColors.amber,
                    compact: true,
                    onPressed: _saving ? null : _saveRouting,
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  String _roleFor(String name, Map<String, Map<String, dynamic>> runtime) {
    final role = asStr(runtime[name]?['role']);
    if (role.isNotEmpty) return role;
    final fallback = _agentFallbackRoles[name];
    if (fallback != null) return fallback;
    return '维护代理：按既定职责参与后台整理、评审与归档';
  }

  // ------------------------------------------------------------------ providers
  Widget _buildProviders(BuildContext context, AppController app) {
    final providers = _bundle!.providers;
    return _SectionPanel(
      icon: Icons.dns_rounded,
      title: 'Provider 目录',
      subtitle:
          '直连 Provider（base_url + API Key + 模型清单）· 密钥直接保存到服务端并脱敏展示，界面不回显明文 · 支持扫描模型',
      accent: GColors.cyan,
      trailing: GradientButton(
        key: const Key('models_add_provider'),
        label: '新增 Provider',
        icon: Icons.add_rounded,
        compact: true,
        accent: GColors.cyan,
        onPressed: () => _openProviderEditor(),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (providers.isEmpty)
            Container(
              padding: const EdgeInsets.symmetric(vertical: 18, horizontal: 14),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.025),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Colors.white.withValues(alpha: 0.07)),
              ),
              child: Column(
                children: [
                  const Icon(Icons.dns_rounded, size: 30, color: GColors.muted),
                  const SizedBox(height: 8),
                  const Text(
                    '尚未配置直连 Provider',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: GColors.text,
                    ),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    '新增 Provider 后即可在角色路由矩阵中选择 provider::model；API Key 直接保存到服务端（仅脱敏展示），并支持一键扫描可用模型。',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: GColors.muted,
                      height: 1.5,
                    ),
                  ),
                  const SizedBox(height: 10),
                  GradientButton(
                    label: '新增 Provider',
                    icon: Icons.add_rounded,
                    compact: true,
                    accent: GColors.cyan,
                    onPressed: () => _openProviderEditor(),
                  ),
                ],
              ),
            )
          else
            for (var i = 0; i < providers.length; i++) ...[
              if (i > 0) const SizedBox(height: 9),
              _ProviderCard(
                key: Key('models_provider_${asStr(providers[i]['id'])}'),
                provider: providers[i],
                onEdit: () => _openProviderEditor(existing: providers[i]),
              ),
            ],
          const SizedBox(height: 11),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(
                Icons.info_outline_rounded,
                size: 14,
                color: GColors.muted,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '密钥状态来自服务端 api_key_configured / api_key_masked：已保存的密钥只显示脱敏尾号（如 ••••••••abcd），界面不回显明文；编辑时留空保持不变、输入新值即覆盖，也可清除已保存密钥。本地回环端点可免密钥（local_no_key）。',
                  style: const TextStyle(
                    fontSize: 10.5,
                    color: GColors.muted,
                    height: 1.5,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ bridge
  Widget _buildBridge(BuildContext context, AppController app) {
    final bridge = asMap(_bundle!.assignments['bridge']);
    final enabled = asBool(bridge['enabled']);
    final baseUrl = asStr(bridge['base_url']);
    return _SectionPanel(
      icon: Icons.device_hub_rounded,
      title: 'Bridge 路由（旧 DSH 桥）',
      subtitle: '仅兼容旧 DSH Host 桥接时启用 · 默认关闭 · 当前为只读展示',
      accent: GColors.violet,
      trailing: Wrap(
        spacing: 7,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          PillBadge(
            enabled ? 'Bridge 已启用' : 'Bridge 关闭（默认）',
            color: enabled ? GColors.amber : GColors.mint,
            icon: enabled
                ? Icons.warning_amber_rounded
                : Icons.lock_outline_rounded,
            dense: true,
          ),
          const PillBadge(
            '只读',
            color: GColors.muted,
            icon: Icons.visibility_rounded,
            dense: true,
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              _BridgeFact(
                label: 'enabled',
                value: enabled ? 'true' : 'false',
                color: enabled ? GColors.amber : GColors.mint,
                icon: enabled
                    ? Icons.toggle_on_rounded
                    : Icons.toggle_off_rounded,
              ),
              _BridgeFact(
                label: 'base_url',
                value: baseUrl.isEmpty ? '（空 · 未配置）' : baseUrl,
                color: baseUrl.isEmpty ? GColors.muted : GColors.sky,
                icon: Icons.link_rounded,
              ),
              _BridgeFact(
                label: '回退行为',
                value: enabled
                    ? 'Provider 解析失败时可回退 DSH 桥'
                    : '不回退旧桥，未配置 Provider 时报错',
                color: enabled ? GColors.amber : GColors.violet,
                icon: Icons.alt_route_rounded,
              ),
            ],
          ),
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
            decoration: BoxDecoration(
              color: GColors.violet.withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: GColors.violet.withValues(alpha: 0.2)),
            ),
            child: const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.shield_outlined, size: 15, color: GColors.violet),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '路由顺序：直连 Provider 优先 → upstream → Bridge。仅当 Provider 未命中且 Bridge 启用时才回退旧 DSH 桥；为避免误启用，此页不提供开关，如需启用请在 Hub 管理端使用 POST /api/model-assignments 的 bridge 字段并明确评估风险。',
                    style: TextStyle(
                      fontSize: 11,
                      color: GColors.textSoft,
                      height: 1.55,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ chat
  Widget _buildChat(BuildContext context, AppController app) {
    final mainKey = _origMain.model.isEmpty
        ? '未指定主模型'
        : (_origMain.provider.isEmpty
              ? _origMain.model
              : '${_origMain.provider}::${_origMain.model}');
    final canSend = !_sending && _chatInput.text.trim().isNotEmpty;
    return _SectionPanel(
      icon: Icons.chat_bubble_outline_rounded,
      title: '模型对话测试',
      subtitle: '通过独立网关 POST /api/standalone/chat 直连主模型 · 非流式 · 会消耗真实模型调用',
      accent: GColors.amber,
      trailing: Wrap(
        spacing: 7,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (_chatThreadId != null)
            Tooltip(
              message: '当前 Hub 对话线程：$_chatThreadId',
              child: PillBadge(
                '线程 ${_chatThreadId!.length > 14 ? '${_chatThreadId!.substring(0, 14)}…' : _chatThreadId!}',
                color: GColors.violet,
                icon: Icons.forum_rounded,
                dense: true,
              ),
            ),
          PillBadge(
            '主模型 $mainKey',
            color: GColors.amber,
            icon: Icons.auto_awesome_rounded,
            dense: true,
          ),
          _MiniButton(
            key: const Key('models_chat_clear'),
            label: '清空对话',
            icon: Icons.delete_sweep_rounded,
            enabled:
                !_sending && (_messages.isNotEmpty || _chatThreadId != null),
            accent: GColors.coral,
            onTap: _clearChat,
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.24),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: Colors.white.withValues(alpha: 0.07)),
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 170, maxHeight: 380),
              child: _messages.isEmpty && !_sending
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 20,
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 46,
                              height: 46,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                gradient: RadialGradient(
                                  colors: [
                                    GColors.amber.withValues(alpha: 0.26),
                                    GColors.amber.withValues(alpha: 0.04),
                                  ],
                                ),
                                border: Border.all(
                                  color: GColors.amber.withValues(alpha: 0.36),
                                ),
                              ),
                              child: const Icon(
                                Icons.chat_bubble_outline_rounded,
                                size: 21,
                                color: GColors.amber,
                              ),
                            ),
                            const SizedBox(height: 10),
                            const Text(
                              '通过独立网关 /api/standalone/chat 直连主模型',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                                color: GColors.text,
                              ),
                            ),
                            const SizedBox(height: 5),
                            const Text(
                              '发送一条消息验证主模型、网关与上游链路。回复将展示 provider / model、耗时与 token 用量；首轮成功后会复用 Hub 线程延续上下文，清空对话即开启新线程。',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: GColors.muted,
                                height: 1.55,
                              ),
                            ),
                          ],
                        ),
                      ),
                    )
                  : ListView.builder(
                      controller: _chatScroll,
                      shrinkWrap: true,
                      padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
                      itemCount: _messages.length + (_sending ? 1 : 0),
                      itemBuilder: (context, index) {
                        if (index >= _messages.length) {
                          return const _TypingBubble();
                        }
                        return _ChatBubble(message: _messages[index]);
                      },
                    ),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: TextField(
                  key: const Key('models_chat_input'),
                  controller: _chatInput,
                  enabled: !_sending,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => _sendChat(),
                  maxLines: 1,
                  style: const TextStyle(color: GColors.text, fontSize: 13.5),
                  decoration: InputDecoration(
                    hintText: _sending
                        ? '主模型正在生成回复…'
                        : '输入测试消息，Enter 发送（会真实调用主模型）',
                    prefixIcon: const Icon(
                      Icons.chat_rounded,
                      size: 17,
                      color: GColors.amber,
                    ),
                    prefixIconConstraints: const BoxConstraints(
                      minWidth: 38,
                      minHeight: 38,
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 11,
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide(
                        color: GColors.amber.withValues(alpha: 0.24),
                      ),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: const BorderSide(
                        color: GColors.amber,
                        width: 1.4,
                      ),
                    ),
                    disabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide(
                        color: Colors.white.withValues(alpha: 0.08),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 9),
              GradientButton(
                key: const Key('models_chat_send'),
                label: _sending ? '生成中…' : '发送',
                icon: _sending ? null : Icons.send_rounded,
                primary: true,
                accent: GColors.amber,
                onPressed: canSend ? _sendChat : null,
              ),
            ],
          ),
          const SizedBox(height: 8),
          const Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.info_outline_rounded, size: 13, color: GColors.muted),
              SizedBox(width: 6),
              Expanded(
                child: Text(
                  '请求经网关代理到 Hub 主模型路由（默认非流式，超时 120s）；失败时显示服务端错误信息（如 402 配额不足、504 超时、密钥未配置）。此操作会真实消耗模型调用，测试节奏由验证方控制。',
                  style: TextStyle(
                    fontSize: 10.5,
                    color: GColors.muted,
                    height: 1.5,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Local widgets
// ---------------------------------------------------------------------------

class _SectionPanel extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final Color accent;
  final Widget? trailing;
  final Widget child;

  const _SectionPanel({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.accent,
    this.trailing,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(18, 15, 18, 16),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(20),
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: kDesktopMinimal ? const [Color(0x10FFFFFF), Color(0xCC121418)] : const [Color(0x16FFFFFF), Color(0xA60D1730)],
        ),
        border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.26),
            blurRadius: 24,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (kDesktopMinimal)
                Padding(
                  padding: const EdgeInsets.only(right: 2),
                  child: Icon(icon, size: 17, color: const Color(0xFFA9A8A1)),
                )
              else
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.13),
                    borderRadius: BorderRadius.circular(11),
                    border: Border.all(color: accent.withValues(alpha: 0.3)),
                  ),
                  child: Icon(icon, size: 17, color: accent),
                ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: GColors.text,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      subtitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 10.5,
                        color: GColors.muted,
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
              if (trailing != null) ...[
                const SizedBox(width: 10),
                Flexible(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: trailing!,
                  ),
                ),
              ],
            ],
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 11),
            child: Divider(
              height: 1,
              thickness: 1,
              color: Colors.white.withValues(alpha: 0.06),
            ),
          ),
          child,
        ],
      ),
    );
  }
}

class _HeroStat extends StatelessWidget {
  final double width;
  final String label;
  final String value;
  final String unit;
  final IconData icon;
  final Color color;

  const _HeroStat({
    required this.width,
    required this.label,
    required this.value,
    required this.unit,
    required this.icon,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: width,
      padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.2),
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: color.withValues(alpha: 0.22)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 13, color: color),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 10.5,
                    color: GColors.muted,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 5),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 19,
              fontWeight: FontWeight.w800,
              color: color,
              fontFamily: 'Consolas',
              height: 1.1,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            unit,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 9.5, color: GColors.muted),
          ),
        ],
      ),
    );
  }
}

class _FlowChip extends StatelessWidget {
  final String label;
  final bool active;
  final Color color;
  final IconData icon;

  const _FlowChip({
    required this.label,
    required this.active,
    required this.color,
    required this.icon,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: active ? 0.13 : 0.04),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: color.withValues(alpha: active ? 0.34 : 0.14),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: active ? color : GColors.muted),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: active ? GColors.text : GColors.muted,
            ),
          ),
        ],
      ),
    );
  }
}

class _MiniToggle extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool active;
  final Color accent;
  final VoidCallback onTap;

  const _MiniToggle({
    super.key,
    required this.label,
    required this.icon,
    required this.active,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(9),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
        decoration: BoxDecoration(
          color: active
              ? accent.withValues(alpha: 0.16)
              : Colors.white.withValues(alpha: 0.04),
          borderRadius: BorderRadius.circular(9),
          border: Border.all(
            color: active
                ? accent.withValues(alpha: 0.5)
                : Colors.white.withValues(alpha: 0.1),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: active ? accent : GColors.textSoft),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: active ? accent : GColors.textSoft,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MiniButton extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool enabled;
  final Color accent;
  final VoidCallback onTap;

  const _MiniButton({
    super.key,
    required this.label,
    required this.icon,
    required this.enabled,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final color = enabled ? accent : GColors.muted;
    return InkWell(
      borderRadius: BorderRadius.circular(9),
      onTap: enabled ? onTap : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: enabled ? 0.045 : 0.02),
          borderRadius: BorderRadius.circular(9),
          border: Border.all(
            color: color.withValues(alpha: enabled ? 0.34 : 0.12),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: color),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _RoleRow extends StatelessWidget {
  final bool wide;
  final String name;
  final String title;
  final String? badge;
  final String role;
  final IconData icon;
  final Color accent;
  final _RouteDraft draft;
  final bool dirty;
  final List<_ModelOption> options;
  final ValueChanged<String> onRouteChanged;
  final ValueChanged<String> onEffortChanged;
  final List<(String, String)> stats;
  final List<String> permissions;
  final Key routeKey;
  final Key effortKey;

  const _RoleRow({
    required this.wide,
    required this.name,
    required this.title,
    this.badge,
    required this.role,
    required this.icon,
    required this.accent,
    required this.draft,
    required this.dirty,
    required this.options,
    required this.onRouteChanged,
    required this.onEffortChanged,
    required this.stats,
    this.permissions = const [],
    required this.routeKey,
    required this.effortKey,
  });

  @override
  Widget build(BuildContext context) {
    final roleBlock = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 30,
          height: 30,
          decoration: BoxDecoration(
            color: accent.withValues(alpha: 0.13),
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: accent.withValues(alpha: 0.28)),
          ),
          child: Icon(icon, size: 15, color: accent),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: GColors.text,
                        fontFamily: name == 'main' ? null : 'Consolas',
                      ),
                    ),
                  ),
                  if (badge != null) ...[
                    const SizedBox(width: 6),
                    PillBadge(badge!, color: accent, dense: true),
                  ],
                  if (dirty) ...[
                    const SizedBox(width: 5),
                    const PillBadge('待保存', color: GColors.amber, dense: true),
                  ],
                ],
              ),
              const SizedBox(height: 2),
              Tooltip(
                message: role,
                child: Text(
                  role,
                  maxLines: wide ? 1 : 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 10.5,
                    color: GColors.muted,
                    height: 1.35,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );

    final effortValue = kReasoningEffortValues.contains(draft.effort)
        ? draft.effort
        : '';
    final effortWidget = _EffortDropdown(
      fieldKey: effortKey,
      value: effortValue,
      accent: accent,
      onChanged: onEffortChanged,
    );
    final routeWidget = _RouteDropdown(
      fieldKey: routeKey,
      value: draft.key,
      options: options,
      accent: accent,
      hint: name == 'main' ? '未指定主模型' : '未指定（继承规则回退）',
      onChanged: onRouteChanged,
    );
    final statsWidget = Wrap(
      spacing: 5,
      runSpacing: 4,
      children: [
        for (final s in stats)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.04),
              borderRadius: BorderRadius.circular(7),
              border: Border.all(color: Colors.white.withValues(alpha: 0.07)),
            ),
            child: Text(
              '${s.$1} ${s.$2}',
              style: const TextStyle(
                fontSize: 9.5,
                color: GColors.textSoft,
                fontFamily: 'Consolas',
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
      ],
    );

    final content = wide
        ? Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(flex: 4, child: roleBlock),
              const SizedBox(width: 10),
              Expanded(flex: 4, child: routeWidget),
              const SizedBox(width: 8),
              SizedBox(width: 104, child: effortWidget),
              const SizedBox(width: 8),
              SizedBox(width: 92, child: statsWidget),
            ],
          )
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              roleBlock,
              const SizedBox(height: 8),
              routeWidget,
              const SizedBox(height: 7),
              Row(
                children: [
                  SizedBox(width: 112, child: effortWidget),
                  const SizedBox(width: 8),
                  Expanded(child: statsWidget),
                ],
              ),
            ],
          );

    return Container(
      padding: EdgeInsets.fromLTRB(10, wide ? 8 : 10, 10, wide ? 8 : 10),
      decoration: BoxDecoration(
        color: dirty
            ? GColors.amber.withValues(alpha: 0.055)
            : Colors.white.withValues(alpha: 0.022),
        borderRadius: BorderRadius.circular(13),
        border: Border.all(
          color: dirty
              ? GColors.amber.withValues(alpha: 0.38)
              : Colors.white.withValues(alpha: 0.065),
        ),
      ),
      child: permissions.isNotEmpty && wide
          ? Tooltip(message: '权限：${permissions.join(' · ')}', child: content)
          : content,
    );
  }
}

class _RouteDropdown extends StatelessWidget {
  final Key? fieldKey;
  final String value;
  final List<_ModelOption> options;
  final Color accent;
  final String hint;
  final ValueChanged<String> onChanged;

  const _RouteDropdown({
    this.fieldKey,
    required this.value,
    required this.options,
    required this.accent,
    required this.hint,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final selected = options.any((o) => o.key == value) ? value : '';
    return Container(
      height: 38,
      padding: const EdgeInsets.symmetric(horizontal: 9),
      decoration: BoxDecoration(
        color: (kDesktopMinimal ? const Color(0xFF17191D) : const Color(0xFF101A36)).withValues(alpha: 0.9),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: value.isEmpty
              ? accent.withValues(alpha: 0.24)
              : accent.withValues(alpha: 0.44),
        ),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          key: fieldKey,
          value: selected,
          isExpanded: true,
          isDense: true,
          dropdownColor: kDesktopMinimal ? const Color(0xFF17191D) : const Color(0xFF101A36),
          borderRadius: BorderRadius.circular(12),
          menuMaxHeight: 360,
          icon: Icon(
            Icons.expand_more_rounded,
            size: 17,
            color: accent.withValues(alpha: 0.9),
          ),
          style: const TextStyle(
            fontSize: 12,
            color: GColors.text,
            fontFamily: 'Consolas',
            fontWeight: FontWeight.w600,
          ),
          selectedItemBuilder: (context) => [
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                hint,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 11.5,
                  color: GColors.muted,
                  fontFamily: 'Microsoft YaHei',
                ),
              ),
            ),
            for (final o in options)
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  o.key,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontFamily: 'Consolas',
                    fontWeight: FontWeight.w700,
                    color: o.isMain ? GColors.amber : GColors.text,
                  ),
                ),
              ),
          ],
          items: [
            DropdownMenuItem<String>(
              value: '',
              child: Text(
                hint,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 11.5,
                  color: GColors.muted,
                  fontFamily: 'Microsoft YaHei',
                ),
              ),
            ),
            for (final o in options)
              DropdownMenuItem<String>(
                value: o.key,
                child: Row(
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: o.isMain
                            ? GColors.amber
                            : (o.source == 'assignment'
                                  ? GColors.coral
                                  : GColors.cyan),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        o.key,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontFamily: 'Consolas',
                          fontWeight: FontWeight.w600,
                          color: o.isMain ? GColors.amber : GColors.text,
                        ),
                      ),
                    ),
                    if (o.isMain)
                      const PillBadge(
                        'MAIN',
                        color: GColors.amber,
                        dense: true,
                      ),
                    if (o.roles.any((r) => r.startsWith('agent:'))) ...[
                      const SizedBox(width: 4),
                      PillBadge('agent', color: GColors.violet, dense: true),
                    ],
                  ],
                ),
              ),
          ],
          onChanged: (v) => onChanged(v ?? ''),
        ),
      ),
    );
  }
}

class _EffortDropdown extends StatelessWidget {
  static const Map<String, String> _labels = {
    '': '默认',
    'low': 'low',
    'medium': 'medium',
    'high': 'high',
  };

  final Key? fieldKey;
  final String value;
  final Color accent;
  final ValueChanged<String> onChanged;

  const _EffortDropdown({
    this.fieldKey,
    required this.value,
    required this.accent,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final keys = <String>[..._labels.keys];
    if (!keys.contains(value)) keys.add(value);
    return Container(
      height: 38,
      padding: const EdgeInsets.only(left: 8, right: 2),
      decoration: BoxDecoration(
        color: (kDesktopMinimal ? const Color(0xFF17191D) : const Color(0xFF101A36)).withValues(alpha: 0.9),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          key: fieldKey,
          value: value,
          isExpanded: true,
          isDense: true,
          dropdownColor: kDesktopMinimal ? const Color(0xFF17191D) : const Color(0xFF101A36),
          borderRadius: BorderRadius.circular(12),
          icon: const Icon(
            Icons.expand_more_rounded,
            size: 16,
            color: GColors.muted,
          ),
          style: const TextStyle(
            fontSize: 11.5,
            color: GColors.text,
            fontFamily: 'Consolas',
            fontWeight: FontWeight.w600,
          ),
          items: [
            for (final k in keys)
              DropdownMenuItem<String>(
                value: k,
                child: Row(
                  children: [
                    Icon(
                      k.isEmpty
                          ? Icons.bolt_rounded
                          : Icons.psychology_alt_rounded,
                      size: 12,
                      color: k.isEmpty ? GColors.muted : accent,
                    ),
                    const SizedBox(width: 5),
                    Text(
                      _labels[k] ?? k,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: k.isEmpty ? GColors.textSoft : accent,
                        fontFamily: k.isEmpty ? 'Microsoft YaHei' : 'Consolas',
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
          ],
          onChanged: (v) => onChanged(v ?? ''),
        ),
      ),
    );
  }
}

class _ProviderCard extends StatelessWidget {
  final Map<String, dynamic> provider;
  final VoidCallback onEdit;

  const _ProviderCard({
    super.key,
    required this.provider,
    required this.onEdit,
  });

  @override
  Widget build(BuildContext context) {
    final id = asStr(provider['id'], 'provider');
    final display = asStr(provider['display_name'], id);
    final baseUrl = asStr(provider['base_url']);
    final configured = asBool(provider['api_key_configured']);
    final localNoKey = asBool(provider['local_no_key']);
    final models = asMapList(provider['models']);
    final keyColor = configured
        ? GColors.mint
        : (localNoKey ? GColors.sky : GColors.amber);
    // Display-safe status label derived from server fields only; the provider
    // response never contains a plaintext key and the card never shows env vars.
    final keyText = providerCardKeyLabel(provider);
    final keyIcon = configured
        ? Icons.verified_user_rounded
        : (localNoKey ? Icons.lan_rounded : Icons.key_off_rounded);

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            GColors.cyan.withValues(alpha: 0.07),
            Colors.white.withValues(alpha: 0.025),
          ],
        ),
        border: Border.all(color: GColors.cyan.withValues(alpha: 0.22)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(
                  color: GColors.cyan.withValues(alpha: 0.13),
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(
                    color: GColors.cyan.withValues(alpha: 0.28),
                  ),
                ),
                child: const Icon(
                  Icons.dns_rounded,
                  size: 16,
                  color: GColors.cyan,
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            id,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w800,
                              color: GColors.text,
                              fontFamily: 'Consolas',
                            ),
                          ),
                        ),
                        if (display.isNotEmpty && display != id) ...[
                          const SizedBox(width: 7),
                          Flexible(
                            child: Text(
                              display,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 11.5,
                                color: GColors.textSoft,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      baseUrl.isEmpty ? '（未配置 base_url）' : baseUrl,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11,
                        color: GColors.muted,
                        fontFamily: 'Consolas',
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              PillBadge(keyText, color: keyColor, icon: keyIcon, dense: true),
              const SizedBox(width: 6),
              _MiniButton(
                key: Key('models_edit_provider_$id'),
                label: '编辑',
                icon: Icons.edit_rounded,
                enabled: true,
                accent: GColors.cyan,
                onTap: onEdit,
              ),
            ],
          ),
          const SizedBox(height: 9),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final m in models)
                PillBadge(
                  asStr(m['id'], '?'),
                  color: GColors.amber,
                  icon: Icons.view_in_ar_rounded,
                  dense: true,
                ),
              if (models.isEmpty)
                const PillBadge('未登记模型', color: GColors.muted, dense: true),
            ],
          ),
        ],
      ),
    );
  }
}

class _BridgeFact extends StatelessWidget {
  final String label;
  final String value;
  final Color color;
  final IconData icon;

  const _BridgeFact({
    required this.label,
    required this.value,
    required this.color,
    required this.icon,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(minWidth: 200),
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.055),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: color.withValues(alpha: 0.2)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 7),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                style: const TextStyle(
                  fontSize: 9.5,
                  color: GColors.muted,
                  fontFamily: 'Consolas',
                ),
              ),
              const SizedBox(height: 1),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 320),
                child: Text(
                  value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: GColors.text,
                    fontFamily: 'Consolas',
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ChatBubble extends StatelessWidget {
  final _ChatMessage message;

  const _ChatBubble({required this.message});

  @override
  Widget build(BuildContext context) {
    final isUser = message.isUser;
    final accent = message.isError
        ? GColors.coral
        : (isUser ? GColors.cyan : GColors.amber);
    final bg = message.isError
        ? GColors.coral.withValues(alpha: 0.08)
        : (isUser
              ? GColors.cyan.withValues(alpha: 0.13)
              : Colors.white.withValues(alpha: 0.045));
    final border = message.isError
        ? GColors.coral.withValues(alpha: 0.42)
        : (isUser
              ? GColors.cyan.withValues(alpha: 0.34)
              : GColors.amber.withValues(alpha: 0.24));
    final bubble = Container(
      constraints: const BoxConstraints(maxWidth: 620),
      padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.only(
          topLeft: const Radius.circular(14),
          topRight: const Radius.circular(14),
          bottomLeft: Radius.circular(isUser ? 14 : 4),
          bottomRight: Radius.circular(isUser ? 4 : 14),
        ),
        border: Border.all(color: border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                isUser
                    ? Icons.person_rounded
                    : (message.isError
                          ? Icons.error_outline_rounded
                          : Icons.auto_awesome_rounded),
                size: 12,
                color: accent,
              ),
              const SizedBox(width: 5),
              Text(
                isUser ? '你' : (message.isError ? '请求失败' : 'Galaxy 主模型'),
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  color: accent,
                  letterSpacing: 0.3,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                _chatTime(message.at),
                style: const TextStyle(fontSize: 9.5, color: GColors.muted),
              ),
            ],
          ),
          const SizedBox(height: 5),
          SelectableText(
            message.text,
            style: TextStyle(
              fontSize: 13,
              color: message.isError ? const Color(0xFFFFC7CE) : GColors.text,
              height: 1.55,
            ),
          ),
          if (!isUser &&
              !message.isError &&
              (message.provider.isNotEmpty ||
                  message.model.isNotEmpty ||
                  message.elapsedMs > 0 ||
                  message.totalTokens > 0)) ...[
            const SizedBox(height: 7),
            Wrap(
              spacing: 5,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (message.provider.isNotEmpty || message.model.isNotEmpty)
                  PillBadge(
                    [
                      if (message.provider.isNotEmpty) message.provider,
                      if (message.model.isNotEmpty) message.model,
                    ].join('::'),
                    color: GColors.amber,
                    icon: Icons.hub_rounded,
                    dense: true,
                  ),
                if (message.elapsedMs > 0)
                  PillBadge(
                    '${(message.elapsedMs / 1000).toStringAsFixed(1)}s',
                    color: GColors.sky,
                    icon: Icons.timer_outlined,
                    dense: true,
                  ),
                if (message.totalTokens > 0)
                  PillBadge(
                    '${message.totalTokens} tokens',
                    color: GColors.violet,
                    icon: Icons.data_usage_rounded,
                    dense: true,
                  ),
              ],
            ),
          ],
          if (message.warnings.isNotEmpty) ...[
            const SizedBox(height: 7),
            for (final w in message.warnings)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(
                      Icons.warning_amber_rounded,
                      size: 12,
                      color: GColors.amber,
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        w,
                        style: const TextStyle(
                          fontSize: 10.5,
                          color: GColors.amber,
                          height: 1.4,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
          if (message.isError && message.elapsedMs > 0) ...[
            const SizedBox(height: 6),
            Text(
              '耗时 ${(message.elapsedMs / 1000).toStringAsFixed(1)}s · 可调整输入后重试',
              style: const TextStyle(fontSize: 10, color: GColors.muted),
            ),
          ],
        ],
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 9),
      child: Row(
        mainAxisAlignment: isUser
            ? MainAxisAlignment.end
            : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!isUser) ...[
            Container(
              width: 24,
              height: 24,
              margin: const EdgeInsets.only(top: 2, right: 7),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: accent.withValues(alpha: 0.14),
                border: Border.all(color: accent.withValues(alpha: 0.32)),
              ),
              child: Icon(
                isUser
                    ? Icons.person_rounded
                    : (message.isError
                          ? Icons.error_outline_rounded
                          : Icons.auto_awesome_rounded),
                size: 12,
                color: accent,
              ),
            ),
          ],
          Flexible(child: bubble),
          if (isUser) ...[
            const SizedBox(width: 7),
            Container(
              width: 24,
              height: 24,
              margin: const EdgeInsets.only(top: 2),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: GColors.cyan.withValues(alpha: 0.14),
                border: Border.all(color: GColors.cyan.withValues(alpha: 0.32)),
              ),
              child: const Icon(
                Icons.person_rounded,
                size: 13,
                color: GColors.cyan,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

String _chatTime(DateTime t) =>
    '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}';

class _TypingBubble extends StatefulWidget {
  const _TypingBubble();

  @override
  State<_TypingBubble> createState() => _TypingBubbleState();
}

class _TypingBubbleState extends State<_TypingBubble>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    )..repeat();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 9),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 24,
            height: 24,
            margin: const EdgeInsets.only(top: 2, right: 7),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: GColors.amber.withValues(alpha: 0.14),
              border: Border.all(color: GColors.amber.withValues(alpha: 0.32)),
            ),
            child: const Icon(
              Icons.auto_awesome_rounded,
              size: 12,
              color: GColors.amber,
            ),
          ),
          Container(
            padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.045),
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(14),
                topRight: Radius.circular(14),
                bottomRight: Radius.circular(14),
                bottomLeft: Radius.circular(4),
              ),
              border: Border.all(color: GColors.amber.withValues(alpha: 0.24)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedBuilder(
                  animation: _ctrl,
                  builder: (context, _) {
                    return Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (var i = 0; i < 3; i++)
                          Builder(
                            builder: (_) {
                              final raw = ((_ctrl.value * 3 - i) % 3)
                                  .toDouble();
                              final wave = raw < 1.0
                                  ? raw
                                  : (raw < 2.0 ? 2.0 - raw : 0.0);
                              return Padding(
                                padding: EdgeInsets.only(right: i == 2 ? 0 : 3),
                                child: Opacity(
                                  opacity: 0.3 + 0.7 * wave,
                                  child: Container(
                                    width: 6,
                                    height: 6,
                                    decoration: const BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: GColors.amber,
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                      ],
                    );
                  },
                ),
                const SizedBox(width: 7),
                const Text(
                  '正在调用主模型生成回复…',
                  style: TextStyle(fontSize: 11.5, color: GColors.textSoft),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
