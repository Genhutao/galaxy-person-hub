import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/dialogs.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';

/// System & Events: service health + runtime counters, live event stream
/// (4s polling), outbox queue with manual delivery, action ledger, maintenance
/// board / experience (read-only) and a guarded runtime reset danger zone.
class SystemView extends StatefulWidget {
  const SystemView({super.key});

  @override
  State<SystemView> createState() => _SystemViewState();
}

class _EventsFetch {
  final List<Map<String, dynamic>>? items;
  final int total;
  final bool hasMore;
  final String? error;

  const _EventsFetch({
    this.items,
    this.total = 0,
    this.hasMore = false,
    this.error,
  });
}

class _SystemViewState extends State<SystemView> {
  static const List<int> _limitOptions = [50, 100, 200];
  static const Set<String> _secretKeys = {
    'api_key',
    'api_key_value',
    'authorization',
    'secret',
  };

  bool _loading = true;
  bool _refreshing = false;
  bool _eventsRefreshing = false;
  String? _error;
  DateTime? _updatedAt;
  DateTime? _eventsUpdatedAt;

  List<Map<String, dynamic>> _events = const [];
  int _eventsTotal = 0;
  bool _eventsHasMore = false;
  String? _eventsError;
  int _limit = 100;
  String _topic = '';
  String _query = '';
  final Set<String> _expandedEvents = {};
  final TextEditingController _searchCtrl = TextEditingController();

  List<Map<String, dynamic>> _outboxItems = const [];
  Map<String, dynamic> _byStatus = const {};
  bool _outboxFailed = false;
  String _outboxTab = 'all';
  bool _delivering = false;
  String? _deliveringId;

  List<Map<String, dynamic>> _actions = const [];
  Map<String, dynamic> _selfState = const {};
  bool _actionsFailed = false;

  List<Map<String, dynamic>> _board = const [];
  bool _boardFailed = false;
  List<Map<String, dynamic>> _experience = const [];
  bool _experienceFailed = false;

  Map<String, dynamic> _counts = const {};
  bool _stateFailed = false;

  bool _autoRefresh = true;
  Timer? _timer;
  bool _ticking = false;
  bool _resetting = false;

  int _lastRefreshTick = -1;
  bool _initialized = false;

  // ------------------------------------------------------------------ lifecycle
  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(
      const Duration(seconds: 4),
      (_) => _autoRefreshTick(),
    );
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
    _timer?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------------ helpers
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

  Future<_EventsFetch> _fetchEvents(int limit) async {
    try {
      final app = AppScope.of(context, listen: false);
      final r = await app.repo.fetchEvents(limit: limit);
      return _EventsFetch(
        items: asMapList(r['events']),
        total: asInt(r['total'], asMapList(r['events']).length),
        hasMore: asBool(r['has_more']),
      );
    } catch (e) {
      return _EventsFetch(error: _friendlyError(e));
    }
  }

  void _autoRefreshTick() {
    if (!mounted ||
        !_autoRefresh ||
        _loading ||
        _error != null ||
        _eventsRefreshing) {
      return;
    }
    _refreshEvents(silent: true);
  }

  Future<void> _load({bool initial = false, bool notify = false}) async {
    if (!mounted) return;
    final app = AppScope.of(context, listen: false);
    if (_refreshing && !initial) return;
    setState(() {
      if (initial || (_events.isEmpty && _error != null)) _loading = true;
      _refreshing = true;
      if (_events.isEmpty) _error = null;
    });
    final repo = app.repo;
    final results = await Future.wait<Object?>([
      _fetchEvents(_limit),
      _safe(repo.fetchActions(limit: 80)),
      _safe(repo.fetchOutbox()),
      _safe(repo.fetchBoard()),
      _safe(repo.fetchExperience()),
      _safe(repo.fetchState()),
    ]);
    if (!mounted) return;
    final ev = results[0] as _EventsFetch;
    final actionsResp = results[1] as Map<String, dynamic>?;
    final outboxResp = results[2] as Map<String, dynamic>?;
    final boardResp = results[3] as Map<String, dynamic>?;
    final expResp = results[4] as Map<String, dynamic>?;
    final stateResp = results[5] as Map<String, dynamic>?;

    final allFailed =
        ev.items == null &&
        actionsResp == null &&
        outboxResp == null &&
        boardResp == null &&
        expResp == null &&
        stateResp == null;
    if (allFailed) {
      setState(() {
        _loading = false;
        _refreshing = false;
        if (_events.isEmpty) _error = ev.error ?? '无法连接 Galaxy Hub';
        _eventsError = ev.error;
      });
      if (notify) {
        app.toast(
          '刷新失败：${ev.error ?? '无法连接 Galaxy Hub'}',
          kind: ToastKind.error,
        );
      }
      return;
    }

    setState(() {
      if (ev.items != null) {
        _events = ev.items!;
        _eventsTotal = ev.total;
        _eventsHasMore = ev.hasMore;
        _eventsError = null;
        _eventsUpdatedAt = DateTime.now();
      } else {
        _eventsError = ev.error;
      }
      if (actionsResp != null) {
        _actions = asMapList(actionsResp['actions']);
        _selfState = asMap(actionsResp['self_state']);
        _actionsFailed = false;
      } else if (_actions.isEmpty) {
        _actionsFailed = true;
      }
      if (outboxResp != null) {
        _outboxItems = asMapList(outboxResp['items']);
        _byStatus = asMap(outboxResp['by_status']);
        _outboxFailed = false;
      } else if (_outboxItems.isEmpty) {
        _outboxFailed = true;
      }
      if (boardResp != null) {
        _board = asMapList(boardResp['items']);
        _boardFailed = false;
      } else if (_board.isEmpty) {
        _boardFailed = true;
      }
      if (expResp != null) {
        _experience = asMapList(expResp['items']);
        _experienceFailed = false;
      } else if (_experience.isEmpty) {
        _experienceFailed = true;
      }
      if (stateResp != null) {
        _counts = asMap(stateResp['counts']);
        _stateFailed = false;
      } else if (_counts.isEmpty) {
        _stateFailed = true;
      }
      _updatedAt = DateTime.now();
      _loading = false;
      _refreshing = false;
      _error = null;
    });
    if (notify) {
      if (ev.items == null && _events.isEmpty) {
        app.toast(
          '刷新完成，但事件流获取失败：${ev.error ?? '未知错误'}',
          kind: ToastKind.warning,
        );
      } else {
        app.toast('系统与事件已刷新', kind: ToastKind.success);
      }
    }
  }

  Future<void> _refreshEvents({bool silent = false}) async {
    if (_eventsRefreshing || !mounted) return;
    final app = AppScope.of(context, listen: false);
    _eventsRefreshing = true;
    if (!silent) setState(() {});
    final res = await _fetchEvents(_limit);
    if (!mounted) {
      _eventsRefreshing = false;
      return;
    }
    setState(() {
      _eventsRefreshing = false;
      if (res.items != null) {
        _events = res.items!;
        _eventsTotal = res.total;
        _eventsHasMore = res.hasMore;
        _eventsError = null;
        _eventsUpdatedAt = DateTime.now();
      } else {
        _eventsError = res.error;
      }
    });
    if (!silent) {
      if (res.items != null) {
        app.toast('事件流已刷新（${res.items!.length} 条）', kind: ToastKind.success);
      } else {
        app.toast('刷新事件失败：${res.error ?? '未知错误'}', kind: ToastKind.error);
      }
    }
  }

  Future<void> _changeLimit(int limit) async {
    if (limit == _limit) return;
    setState(() => _limit = limit);
    await _refreshEvents();
  }

  Future<void> _toggleAutoRefresh() async {
    if (!mounted) return;
    final app = AppScope.of(context, listen: false);
    setState(() => _autoRefresh = !_autoRefresh);
    app.toast(
      _autoRefresh ? '已开启自动刷新：每 4 秒刷新事件流' : '已暂停自动刷新（仅保留手动刷新）',
      kind: ToastKind.info,
    );
  }

  void _clearEventFilters() {
    setState(() {
      _topic = '';
      _query = '';
      _searchCtrl.clear();
    });
  }

  // ------------------------------------------------------------------ mutations
  Future<void> _runTick() async {
    if (_ticking) return;
    final app = AppScope.of(context, listen: false);
    setState(() => _ticking = true);
    try {
      final res = await app.repo.maintenanceTick();
      if (!mounted) return;
      if (res['ok'] == false) {
        final msg = asStr(res['error'], '维护巡检返回失败');
        app.toast('维护巡检失败：$msg', kind: ToastKind.error);
        return;
      }
      final summary = _tickSummary(res);
      app.toast(
        '维护巡检完成${summary.isEmpty ? '' : '：$summary'}',
        kind: res['skipped'] == true ? ToastKind.info : ToastKind.success,
      );
      await _load();
    } catch (e) {
      if (!mounted) return;
      app.toast('维护巡检失败：${_friendlyError(e)}', kind: ToastKind.error);
    } finally {
      if (mounted) setState(() => _ticking = false);
    }
  }

  String _tickSummary(Map<String, dynamic> res) {
    if (res['skipped'] == true) return '存在并发租约，本次跳过';
    final parts = <String>[];
    final day = asStr(res['day']);
    if (day.isNotEmpty) parts.add('日切 $day');
    parts.add('处理任务 ${asInt(res['processed_jobs'])}');
    parts.add('出窗 ${asInt(res['expired_count'])}');
    final promoted = res['experience_promoted'];
    if (promoted is List) {
      parts.add('晋升经验 ${promoted.length}');
    } else if (promoted is Map) {
      parts.add('晋升经验 ${asInt(promoted['count'])}');
    }
    return parts.join(' · ');
  }

  Future<void> _deliverOutbox(Map<String, dynamic> item, bool success) async {
    if (_delivering) return;
    final app = AppScope.of(context, listen: false);
    final id = asStr(item['id']);
    if (id.isEmpty) return;
    final target = asMap(item['target']);
    final channel = asStr(target['channel'], 'unknown');
    final to = asStr(target['to'], '—');
    final kind = asStr(item['kind'], 'reply');
    final content = asStr(item['content']);
    final ok = await showGalaxyConfirm(
      context,
      title: success ? '确认手动投递成功' : '确认标记投递失败',
      message: success
          ? '将把 Outbox 项 $id（$channel → $to · $kind）标记为「已投递」，并写入动作账本与 outbox_delivered 事件。\n\n内容摘要：${_truncate(content, 90)}\n\n仅在未来得及由通道投递、需要人工补偿确认时使用。'
          : '将把 Outbox 项 $id（$channel → $to · $kind）标记为「失败」，重试计数 +1；累计 5 次失败后进入死信（dead）。\n\n内容摘要：${_truncate(content, 90)}',
      confirmLabel: success ? '标记为已投递' : '标记为失败',
      cancelLabel: '取消',
      danger: !success,
      icon: success ? Icons.send_rounded : Icons.report_gmailerrorred_rounded,
    );
    if (!ok || !mounted) return;
    setState(() {
      _delivering = true;
      _deliveringId = id;
    });
    try {
      // NOTE: Hub returns {"ok": success, ...} for manual delivery, so HTTP 2xx
      // means the transition succeeded even when success=false (ok=false).
      final res = await app.repo.deliverOutbox(id, success: success);
      if (!mounted) return;
      final already = res['already_final'] == true;
      if (already) {
        app.toast('该 Outbox 项已处于终态，无需重复投递', kind: ToastKind.info);
      } else {
        app.toast(
          success ? '已标记为投递成功（sent）' : '已标记为投递失败（failed，重试计数 +1）',
          kind: success ? ToastKind.success : ToastKind.warning,
        );
      }
      await _load();
    } catch (e) {
      if (!mounted) return;
      app.toast('投递状态更新失败：${_friendlyError(e)}', kind: ToastKind.error);
    } finally {
      if (mounted) {
        setState(() {
          _delivering = false;
          _deliveringId = null;
        });
      }
    }
  }

  Future<void> _confirmReset() async {
    if (_resetting) return;
    final app = AppScope.of(context, listen: false);
    final ok = await showGalaxyConfirm(
      context,
      title: '重置运行时数据',
      message: '将清空事件、线程、记忆、动作、Outbox、维护看板、心智历史与手机消息等运行数据，并重置心智与手机状态。\n\n用户档案（user_profiles）、模型分配与 Provider 目录会保留。\n\n此操作不可撤销，请确认是否继续。',
      confirmLabel: '继续 · 需输入 RESET 二次确认',
      cancelLabel: '取消',
      danger: true,
      icon: Icons.warning_amber_rounded,
    );
    if (!ok || !mounted) return;
    final typed = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      barrierColor: Colors.black.withValues(alpha: 0.66),
      builder: (_) => const _ResetConfirmDialog(),
    );
    if (!mounted) return;
    if (typed != 'RESET') {
      if (typed != null) app.toast('确认文本不匹配，已取消重置运行时', kind: ToastKind.warning);
      return;
    }
    setState(() => _resetting = true);
    try {
      final res = await app.repo.resetRuntime();
      if (!mounted) return;
      final kept =
          res['user_profiles_kept'] == true ||
          res['model_assignments_kept'] == true;
      app.toast(
        '运行时数据已重置${kept ? ' · 用户档案与模型配置已保留' : ''}',
        kind: ToastKind.success,
      );
      setState(() {
        _expandedEvents.clear();
        _topic = '';
        _query = '';
        _searchCtrl.clear();
        _outboxTab = 'all';
      });
      await _load();
    } catch (e) {
      if (!mounted) return;
      app.toast('重置运行时失败：${_friendlyError(e)}', kind: ToastKind.error);
    } finally {
      if (mounted) setState(() => _resetting = false);
    }
  }

  Future<void> _copyEvent(Map<String, dynamic> event) async {
    final app = AppScope.of(context, listen: false);
    final text = _eventPretty(event);
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (!mounted) return;
      app.toast(
        '已复制事件 JSON（${asStr(event['id'], 'event')}）',
        kind: ToastKind.success,
      );
    } catch (e) {
      if (!mounted) return;
      app.toast('复制失败：${_friendlyError(e)}', kind: ToastKind.error);
    }
  }

  // ------------------------------------------------------------------ derived data
  List<String> get _topics {
    final counts = <String, int>{};
    for (final e in _events) {
      final t = asStr(e['topic']);
      if (t.isNotEmpty) counts[t] = (counts[t] ?? 0) + 1;
    }
    final list = counts.keys.toList()
      ..sort((a, b) {
        final c = counts[b]!.compareTo(counts[a]!);
        return c != 0 ? c : a.compareTo(b);
      });
    if (_topic.isNotEmpty && !list.contains(_topic)) list.insert(0, _topic);
    return list;
  }

  List<Map<String, dynamic>> get _filteredEvents {
    final q = _query.trim().toLowerCase();
    return _events.where((e) {
      if (_topic.isNotEmpty && asStr(e['topic']) != _topic) return false;
      if (q.isEmpty) return true;
      final hay =
          '${asStr(e['topic'])} ${asStr(e['producer'])} ${asStr(e['thread_id'])} ${asStr(e['id'])} ${_eventPretty(e)}'
              .toLowerCase();
      return hay.contains(q);
    }).toList();
  }

  List<Map<String, dynamic>> get _filteredOutbox {
    if (_outboxTab == 'all') return _outboxItems;
    return _outboxItems.where((e) => asStr(e['status']) == _outboxTab).toList();
  }

  int _outboxCount(String status) {
    if (status == 'all') {
      final sum =
          asInt(_byStatus['pending']) +
          asInt(_byStatus['sent']) +
          asInt(_byStatus['failed']) +
          asInt(_byStatus['dead']);
      return sum > 0 ? sum : _outboxItems.length;
    }
    return asInt(_byStatus[status]);
  }

  // ------------------------------------------------------------------ build
  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    return Padding(
      key: const Key('system_view'),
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
    final evCount = _eventsTotal > 0
        ? _eventsTotal
        : asInt(_counts['events'], _events.length);
    if (kDesktopMinimal) {
      return MinimalPageHeader(
        title: '系统与事件',
        subtitle: '四服务健康、实时事件流、Outbox、动作账本与维护看板 · 事件 $evCount',
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_updatedAt != null)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: Text('更新于 ${_hms(_updatedAt!)}', style: const TextStyle(fontSize: 10.6, color: GColors.muted)),
              ),
            GradientButton(
              key: const Key('system_refresh_all'),
              label: _refreshing ? '刷新中…' : '刷新全部',
              icon: Icons.refresh_rounded,
              primary: true,
              compact: true,
              onPressed: _refreshing ? null : () => _load(notify: true),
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
                GColors.coral.withValues(alpha: 0.24),
                GColors.coral.withValues(alpha: 0.07),
              ],
            ),
            border: Border.all(color: GColors.coral.withValues(alpha: 0.38)),
            boxShadow: [
              BoxShadow(
                color: GColors.coral.withValues(alpha: 0.16),
                blurRadius: 18,
              ),
            ],
          ),
          child: const Icon(
            Icons.monitor_heart_rounded,
            color: GColors.coral,
            size: 22,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Text(
                    '系统与事件',
                    style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w800,
                      color: GColors.text,
                      letterSpacing: 0.4,
                    ),
                  ),
                  const SizedBox(width: 10),
                  const PillBadge(
                    'OBSERVABILITY',
                    color: GColors.coral,
                    icon: Icons.sensors_rounded,
                    dense: true,
                  ),
                  const SizedBox(width: 6),
                  PillBadge(
                    '事件 $evCount',
                    color: GColors.violet,
                    icon: Icons.bolt_rounded,
                    dense: true,
                  ),
                ],
              ),
              const SizedBox(height: 3),
              const Text(
                'System & Events · 四服务健康、实时事件流、Outbox 队列、动作账本与维护看板',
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
            if (_updatedAt != null)
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: Text(
                  '更新于 ${_hms(_updatedAt!)}',
                  style: const TextStyle(fontSize: 11, color: GColors.muted),
                ),
              ),
            GradientButton(
              key: const Key('system_refresh_all'),
              label: _refreshing ? '刷新中…' : '刷新全部',
              icon: Icons.refresh_rounded,
              primary: true,
              compact: true,
              accent: GColors.coral,
              onPressed: _refreshing ? null : () => _load(notify: true),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildBody(BuildContext context, AppController app) {
    if (_loading && _events.isEmpty && _error == null) {
      return ListView(
        key: const ValueKey('system_loading'),
        children: const [
          SizedBox(height: 4),
          FeaturePanel(
            padding: EdgeInsets.all(18),
            child: SkeletonPanel(rows: 7, rowHeight: 62),
          ),
        ],
      );
    }
    if (_error != null && _events.isEmpty) {
      return ErrorRetryView(
        key: const ValueKey('system_error'),
        title: '系统与事件加载失败',
        message: _error!,
        onRetry: () => _load(initial: true),
      );
    }
    return SingleChildScrollView(
      key: const ValueKey('system_content'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Entrance(child: _buildHealthPanel(context, app)),
          const SizedBox(height: 14),
          Entrance(delayMs: 55, child: _buildEventsPanel(context, app)),
          const SizedBox(height: 14),
          Entrance(delayMs: 110, child: _buildOutboxPanel(context, app)),
          const SizedBox(height: 14),
          Entrance(delayMs: 150, child: _buildActionsPanel(context, app)),
          const SizedBox(height: 14),
          Entrance(delayMs: 190, child: _buildMaintenanceRow(context, app)),
          const SizedBox(height: 14),
          Entrance(delayMs: 230, child: _buildDangerZone(context, app)),
          const SizedBox(height: 6),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ health
  Widget _buildHealthPanel(BuildContext context, AppController app) {
    final status = app.status;
    final stateInfo = asMap(status['state']);
    final ports = asMap(stateInfo['ports']);
    final hub = app.hubInfo;
    final phone = app.phoneInfo;
    final qq = app.qqInfo;
    final gatewayOk = status.isNotEmpty && !app.statusError;
    final checking = app.statusLoading && status.isEmpty;
    final services = <_ServiceStatus>[
      _ServiceStatus(
        'Galaxy Hub',
        app.hubHealthy,
        checking,
        asStr(hub['version'], '—'),
        '127.0.0.1:${ports['hub'] ?? 18093}',
        Icons.hub_rounded,
        GColors.cyan,
      ),
      _ServiceStatus(
        'Phone Runtime',
        app.phoneHealthy,
        checking,
        asStr(phone['version'], '—'),
        '127.0.0.1:${ports['phone'] ?? 18094}',
        Icons.smartphone_rounded,
        GColors.mint,
      ),
      _ServiceStatus(
        'QQ Bridge',
        app.qqHealthy,
        checking,
        asStr(qq['version'], '—'),
        '127.0.0.1:${ports['qq'] ?? 18095}',
        Icons.forum_rounded,
        GColors.sky,
      ),
      _ServiceStatus(
        'Standalone Gateway',
        gatewayOk,
        checking,
        asStr(status['version'], '—'),
        '127.0.0.1:${ports['gateway'] ?? (asMap(status['gateway'])['port'] ?? 18096)}',
        Icons.router_rounded,
        GColors.violet,
      ),
    ];
    final counts = <List<Object>>[
      ['线程', _counts['threads'], Icons.forum_rounded, GColors.cyan],
      ['事件', _counts['events'], Icons.bolt_rounded, GColors.violet],
      ['动作', _counts['actions'], Icons.receipt_long_rounded, GColors.sky],
      [
        '记忆',
        _counts['memories'],
        Icons.auto_awesome_mosaic_rounded,
        GColors.mint,
      ],
      ['活跃记忆', _counts['active_memories'], Icons.bolt_rounded, GColors.mint],
      [
        'Outbox 待发',
        _counts['outbox_pending'],
        Icons.outbox_rounded,
        GColors.amber,
      ],
      [
        'Outbox 失败',
        _counts['outbox_failed'],
        Icons.report_gmailerrorred_rounded,
        GColors.coral,
      ],
      ['待确认提案', _counts['proposals_pending'], Icons.rule_rounded, GColors.pink],
      ['本地任务', _counts['local_jobs'], Icons.memory_rounded, GColors.muted],
    ];

    return _SystemPanel(
      icon: Icons.monitor_heart_rounded,
      title: '系统健康与运行时计数',
      subtitle:
          '四服务健康（全局轮询每 8s）· /api/state 实时计数 · 最近检测 ${app.lastStatusAt == null ? '—' : _hms(app.lastStatusAt!)}',
      accent: GColors.coral,
      trailing: GradientButton(
        key: const Key('system_tick_btn'),
        label: _ticking ? '巡检中…' : '维护巡检',
        icon: Icons.play_circle_outline_rounded,
        compact: true,
        accent: GColors.mint,
        onPressed: _ticking || _loading ? null : _runTick,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LayoutBuilder(
            builder: (context, c) {
              final cols = c.maxWidth >= 820 ? 4 : 2;
              final gap = 9.0;
              final w = (c.maxWidth - gap * (cols - 1)) / cols;
              return Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [
                  for (final s in services)
                    SizedBox(
                      width: w,
                      child: _ServiceStatusTile(service: s),
                    ),
                ],
              );
            },
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 7,
            runSpacing: 7,
            children: [
              for (final c in counts)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.032),
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(
                      color: (c[3] as Color).withValues(alpha: 0.2),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(c[2] as IconData, size: 12, color: c[3] as Color),
                      const SizedBox(width: 5),
                      Text(
                        '${c[0]}',
                        style: const TextStyle(
                          fontSize: 10.5,
                          color: GColors.muted,
                        ),
                      ),
                      const SizedBox(width: 5),
                      Text(
                        _stateFailed ? '—' : '${c[1] is num ? c[1] : 0}',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w800,
                          color: c[3] as Color,
                          fontFamily: 'Consolas',
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
          if (app.statusError || _stateFailed) ...[
            const SizedBox(height: 9),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(
                  Icons.warning_amber_rounded,
                  size: 14,
                  color: GColors.amber,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    [
                      if (app.statusError)
                        '健康状态检测失败：${app.statusErrorText.isEmpty ? '无法连接网关' : app.statusErrorText}',
                      if (_stateFailed) '/api/state 计数暂不可用，部分数字以事件/队列响应为准。',
                    ].join(' · '),
                    style: const TextStyle(
                      fontSize: 11,
                      color: GColors.amber,
                      height: 1.45,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: _refreshing ? null : () => _load(notify: true),
                  style: TextButton.styleFrom(
                    foregroundColor: GColors.amber,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: const Text(
                    '重试',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ events
  Widget _buildEventsPanel(BuildContext context, AppController app) {
    final topics = _topics;
    final filtered = _filteredEvents;
    final active = _topic.isNotEmpty || _query.trim().isNotEmpty;
    return _SystemPanel(
      icon: Icons.sensors_rounded,
      title: '实时事件流',
      subtitle:
          'GET /api/events · 时间河脉冲 · 自动轮询每 4s 仅刷新事件 · 最近刷新 ${_eventsUpdatedAt == null ? '—' : _hms(_eventsUpdatedAt!)}',
      accent: GColors.violet,
      trailing: Wrap(
        spacing: 7,
        runSpacing: 7,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          _AutoToggle(
            key: const Key('system_auto_refresh'),
            active: _autoRefresh,
            onTap: _toggleAutoRefresh,
          ),
          GradientButton(
            key: const Key('system_refresh_events'),
            label: _eventsRefreshing ? '刷新中…' : '刷新事件',
            icon: Icons.refresh_rounded,
            compact: true,
            accent: GColors.violet,
            onPressed: _eventsRefreshing ? null : () => _refreshEvents(),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LayoutBuilder(
            builder: (context, c) {
              final searchW = c.maxWidth >= 720 ? 280.0 : c.maxWidth;
              return Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SizedBox(
                    width: searchW,
                    height: 36,
                    child: TextField(
                      key: const Key('system_event_search'),
                      controller: _searchCtrl,
                      onChanged: (v) => setState(() => _query = v),
                      style: const TextStyle(
                        color: GColors.text,
                        fontSize: 12.5,
                      ),
                      decoration: InputDecoration(
                        hintText: '搜索 topic / producer / thread / payload…',
                        hintStyle: const TextStyle(
                          color: GColors.muted,
                          fontSize: 12,
                        ),
                        prefixIcon: const Icon(
                          Icons.search_rounded,
                          size: 16,
                          color: GColors.muted,
                        ),
                        prefixIconConstraints: const BoxConstraints(
                          minWidth: 34,
                          minHeight: 34,
                        ),
                        suffixIcon: _query.isNotEmpty
                            ? IconButton(
                                tooltip: '清除搜索',
                                icon: const Icon(
                                  Icons.close_rounded,
                                  size: 15,
                                  color: GColors.muted,
                                ),
                                onPressed: () => setState(() {
                                  _query = '';
                                  _searchCtrl.clear();
                                }),
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                  minWidth: 32,
                                  minHeight: 32,
                                ),
                              )
                            : null,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide(
                            color: Colors.white.withValues(alpha: 0.1),
                          ),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: const BorderSide(
                            color: GColors.violet,
                            width: 1.3,
                          ),
                        ),
                      ),
                    ),
                  ),
                  _LimitDropdown(
                    fieldKey: const Key('system_events_limit'),
                    value: _limit,
                    options: _limitOptions,
                    onChanged: _changeLimit,
                  ),
                  Text(
                    active
                        ? '筛选命中 ${filtered.length} / 已载入 ${_events.length} 条'
                        : '已载入 ${_events.length} 条 · 服务端总数 $_eventsTotal',
                    style: const TextStyle(fontSize: 11, color: GColors.muted),
                  ),
                  if (active)
                    _MiniButton(
                      key: const Key('system_events_clear_filter'),
                      label: '清除筛选',
                      icon: Icons.filter_alt_off_rounded,
                      enabled: true,
                      accent: GColors.violet,
                      onTap: _clearEventFilters,
                    ),
                ],
              );
            },
          ),
          const SizedBox(height: 9),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              _TopicChip(
                key: const Key('system_topic_all'),
                label: '全部 ${_events.length}',
                selected: _topic.isEmpty,
                color: GColors.violet,
                onTap: () => setState(() => _topic = ''),
              ),
              for (final t in topics)
                _TopicChip(
                  key: Key('system_topic_$t'),
                  label:
                      '$t · ${_events.where((e) => asStr(e['topic']) == t).length}',
                  selected: _topic == t,
                  color: _topicColor(t),
                  onTap: () => setState(() => _topic = _topic == t ? '' : t),
                ),
            ],
          ),
          const SizedBox(height: 10),
          if (_eventsError != null && _events.isEmpty)
            _InlineUnavailable(
              message: '事件流加载失败：$_eventsError',
              onRetry: () => _refreshEvents(),
            )
          else if (_events.isEmpty)
            const EmptyStateView(
              icon: Icons.bolt_rounded,
              title: '暂无事件',
              hint: '系统运行、对话与手机动作产生的脉冲会实时记录在这里；开启自动刷新时每 4 秒自动探测。',
              accent: GColors.violet,
            )
          else if (filtered.isEmpty)
            EmptyStateView(
              icon: Icons.search_off_rounded,
              title: '没有匹配的事件',
              hint: '当前主题或搜索词没有命中事件，调整筛选条件或清除筛选查看全部。',
              accent: GColors.violet,
              action: GradientButton(
                label: '清除筛选',
                icon: Icons.filter_alt_off_rounded,
                compact: true,
                accent: GColors.violet,
                onPressed: _clearEventFilters,
              ),
            )
          else
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < filtered.length; i++)
                  Padding(
                    padding: EdgeInsets.only(
                      bottom: i == filtered.length - 1 ? 0 : 8,
                    ),
                    child: _EventCard(
                      key: Key('system_event_${asStr(filtered[i]['id'])}'),
                      event: filtered[i],
                      expanded: _expandedEvents.contains(
                        asStr(filtered[i]['id']),
                      ),
                      onToggle: () {
                        final id = asStr(filtered[i]['id']);
                        setState(() {
                          if (!_expandedEvents.add(id)) {
                            _expandedEvents.remove(id);
                          }
                        });
                      },
                      onCopy: () => _copyEvent(filtered[i]),
                    ),
                  ),
              ],
            ),
          const SizedBox(height: 9),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(
                Icons.info_outline_rounded,
                size: 13,
                color: GColors.muted,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  _eventsHasMore
                      ? '服务端仅返回最近 $_limit 条，共 $_eventsTotal 条（has_more=true）；可切换 limit 为 200 或使用主题 / 关键词筛选定位更早事件。'
                      : '已展示服务端返回的全部 ${_events.length} 条事件（total=$_eventsTotal）· limit=$_limit · 展开可查看格式化 JSON 并复制。',
                  style: const TextStyle(
                    fontSize: 10.5,
                    color: GColors.muted,
                    height: 1.45,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ outbox
  Widget _buildOutboxPanel(BuildContext context, AppController app) {
    final items = _filteredOutbox;
    final tabs = <List<Object>>[
      ['all', '全部', GColors.textSoft],
      ['pending', '待投递 pending', GColors.amber],
      ['sent', '已投递 sent', GColors.mint],
      ['failed', '失败 failed', GColors.coral],
      if (_outboxCount('dead') > 0) ['dead', '死信 dead', GColors.muted],
    ];
    return _SystemPanel(
      icon: Icons.outbox_rounded,
      title: 'Outbox 队列',
      subtitle: 'GET /api/outbox · pending 项支持人工补偿投递（先确认，再 POST /api/outbox/{id}/deliver）· QQ 通道由桥接 OneBot 在线时投递',
      accent: GColors.amber,
      trailing: Wrap(
        spacing: 7,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          PillBadge(
            '待投递 ${_outboxCount('pending')}',
            color: GColors.amber,
            icon: Icons.hourglass_top_rounded,
            dense: true,
          ),
          if (_delivering)
            const PillBadge(
              '投递处理中…',
              color: GColors.cyan,
              icon: Icons.sync_rounded,
              dense: true,
            ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final t in tabs)
                _StatusTab(
                  key: Key('system_outbox_tab_${t[0]}'),
                  label: t[1] as String,
                  count: _outboxCount(t[0] as String),
                  selected: _outboxTab == t[0],
                  color: t[2] as Color,
                  onTap: () => setState(() => _outboxTab = t[0] as String),
                ),
            ],
          ),
          const SizedBox(height: 7),
          Text(
            'by_status · pending ${asInt(_byStatus['pending'])} · sent ${asInt(_byStatus['sent'])} · failed ${asInt(_byStatus['failed'])} · dead ${asInt(_byStatus['dead'])}'
            '${_outboxItems.length >= 60 ? ' · 仅载入最近 60 条' : ''}',
            style: const TextStyle(
              fontSize: 10.5,
              color: GColors.muted,
              fontFamily: 'Consolas',
            ),
          ),
          const SizedBox(height: 10),
          if (_outboxFailed && _outboxItems.isEmpty)
            _InlineUnavailable(
              message: 'Outbox 队列加载失败，暂时无法读取待投递消息。',
              onRetry: () => _load(notify: true),
            )
          else if (_outboxItems.isEmpty)
            const EmptyStateView(
              icon: Icons.outbox_rounded,
              title: 'Outbox 队列为空',
              hint: '待发送的回复与通知会进入 Outbox；QQ 通道由桥接 OneBot 在线时投递，失败或离线时可在此人工确认。',
              accent: GColors.amber,
            )
          else if (items.isEmpty)
            EmptyStateView(
              icon: Icons.inbox_rounded,
              title: '该状态下暂无队列项',
              hint: '当前筛选为「$_outboxTab」，切换其他状态或查看全部。',
              accent: GColors.amber,
              action: GradientButton(
                label: '查看全部',
                icon: Icons.list_alt_rounded,
                compact: true,
                accent: GColors.amber,
                onPressed: () => setState(() => _outboxTab = 'all'),
              ),
            )
          else
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < items.length; i++)
                  Padding(
                    padding: EdgeInsets.only(
                      bottom: i == items.length - 1 ? 0 : 8,
                    ),
                    child: _OutboxCard(
                      key: Key('system_outbox_${asStr(items[i]['id'])}'),
                      item: items[i],
                      busy:
                          _delivering && _deliveringId == asStr(items[i]['id']),
                      anyBusy: _delivering,
                      onDeliver: () => _deliverOutbox(items[i], true),
                      onFail: () => _deliverOutbox(items[i], false),
                    ),
                  ),
              ],
            ),
          const SizedBox(height: 9),
          const Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.info_outline_rounded, size: 13, color: GColors.muted),
              SizedBox(width: 6),
              Expanded(
                child: Text(
                  '人工投递成功会写入「已投递 sent」并生成 outbox 动作与 outbox_delivered 事件；标记失败会累加重试计数，5 次失败后转为 dead（终态）。QQ 通道在桥接 OneBot 在线时由桥接自动投递，此处仅用于离线补偿与人工确认。',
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

  // ------------------------------------------------------------------ actions
  Widget _buildActionsPanel(BuildContext context, AppController app) {
    final summary = asStr(_selfState['summary']);
    final did = asStringList(_selfState['did']);
    final failed = asStringList(_selfState['failed']);
    final pending = asStringList(_selfState['pending']);
    return _SystemPanel(
      icon: Icons.receipt_long_rounded,
      title: '动作账本',
      subtitle: 'GET /api/actions · 动作、执行结果与自检回读（Action Ledger / Self State）',
      accent: GColors.sky,
      trailing: Wrap(
        spacing: 7,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          PillBadge(
            '动作 ${_actions.length}',
            color: GColors.sky,
            icon: Icons.receipt_long_rounded,
            dense: true,
          ),
          if (summary.isNotEmpty)
            PillBadge(
              '自检：$summary',
              color: GColors.mint,
              icon: Icons.fact_check_rounded,
              dense: true,
            ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (did.isNotEmpty || failed.isNotEmpty || pending.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 9),
              child: Wrap(
                spacing: 7,
                runSpacing: 6,
                children: [
                  if (did.isNotEmpty)
                    PillBadge(
                      '已做 ${did.length}',
                      color: GColors.mint,
                      icon: Icons.check_circle_outline_rounded,
                      dense: true,
                    ),
                  if (failed.isNotEmpty)
                    PillBadge(
                      '失败 ${failed.length}',
                      color: GColors.coral,
                      icon: Icons.error_outline_rounded,
                      dense: true,
                    ),
                  if (pending.isNotEmpty)
                    PillBadge(
                      '待定 ${pending.length}',
                      color: GColors.amber,
                      icon: Icons.hourglass_bottom_rounded,
                      dense: true,
                    ),
                ],
              ),
            ),
          if (_actionsFailed && _actions.isEmpty)
            _InlineUnavailable(
              message: '动作账本加载失败，暂时无法读取动作记录。',
              onRetry: () => _load(notify: true),
            )
          else if (_actions.isEmpty)
            const EmptyStateView(
              icon: Icons.receipt_long_rounded,
              title: '暂无动作记录',
              hint: '对话与维护流程触发的动作（发消息、手机操作、Outbox 投递等）会记录在动作账本中，并回读为自检状态。',
              accent: GColors.sky,
            )
          else
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < _actions.length; i++)
                  Padding(
                    padding: EdgeInsets.only(
                      bottom: i == _actions.length - 1 ? 0 : 7,
                    ),
                    child: _ActionRow(
                      key: Key('system_action_${asStr(_actions[i]['id'])}'),
                      action: _actions[i],
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ board / experience
  Widget _buildMaintenanceRow(BuildContext context, AppController app) {
    final boardPanel = _SystemPanel(
      icon: Icons.dashboard_customize_rounded,
      title: '维护看板',
      subtitle: 'GET /api/maintenance/board · 请求 / 需求 / 派发 / 结果（只读）',
      accent: GColors.violet,
      trailing: PillBadge(
        '${_board.length} 条',
        color: GColors.violet,
        icon: Icons.dashboard_customize_rounded,
        dense: true,
      ),
      child: _buildDynamicList(
        items: _board,
        failed: _boardFailed,
        emptyIcon: Icons.dashboard_customize_rounded,
        emptyTitle: '维护看板暂无条目',
        emptyHint: 'Manager 派发、子代理请求与经验晋升会写入维护看板；当前没有待处理或历史条目。',
        accent: GColors.violet,
        kind: 'board',
      ),
    );
    final expPanel = _SystemPanel(
      icon: Icons.psychology_alt_rounded,
      title: '团队经验',
      subtitle: 'GET /api/maintenance/experience · 可复用经验沉淀（只读）',
      accent: GColors.mint,
      trailing: PillBadge(
        '${_experience.length} 条',
        color: GColors.mint,
        icon: Icons.psychology_alt_rounded,
        dense: true,
      ),
      child: _buildDynamicList(
        items: _experience,
        failed: _experienceFailed,
        emptyIcon: Icons.psychology_alt_rounded,
        emptyTitle: '暂无团队经验',
        emptyHint: '日切与维护流程沉淀的经验会在此展示（scope / cues / 证据），当前尚无条目。',
        accent: GColors.mint,
        kind: 'experience',
      ),
    );
    return LayoutBuilder(
      builder: (context, c) {
        if (c.maxWidth >= 880) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: boardPanel),
              const SizedBox(width: 14),
              Expanded(child: expPanel),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [boardPanel, const SizedBox(height: 14), expPanel],
        );
      },
    );
  }

  Widget _buildDynamicList({
    required List<Map<String, dynamic>> items,
    required bool failed,
    required IconData emptyIcon,
    required String emptyTitle,
    required String emptyHint,
    required Color accent,
    required String kind,
  }) {
    if (failed && items.isEmpty) {
      return _InlineUnavailable(
        message: '${kind == 'board' ? '维护看板' : '团队经验'}加载失败，暂时无法读取条目。',
        onRetry: () => _load(notify: true),
      );
    }
    if (items.isEmpty) {
      return EmptyStateView(
        icon: emptyIcon,
        title: emptyTitle,
        hint: emptyHint,
        accent: accent,
      );
    }
    final shown = items.take(20).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < shown.length; i++)
          Padding(
            padding: EdgeInsets.only(bottom: i == shown.length - 1 ? 0 : 7),
            child: _DynamicEntryCard(
              key: Key('system_${kind}_${asStr(shown[i]['id'], '$i')}'),
              item: shown[i],
              accent: accent,
              isExperience: kind == 'experience',
            ),
          ),
        if (items.length > shown.length)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              '仅展示前 ${shown.length} 条 / 共 ${items.length} 条，完整列表可通过 GET /api/maintenance/$kind 查看。',
              style: const TextStyle(fontSize: 10.5, color: GColors.muted),
            ),
          ),
      ],
    );
  }

  // ------------------------------------------------------------------ danger zone
  Widget _buildDangerZone(BuildContext context, AppController app) {
    return Container(
      key: const Key('system_danger_zone'),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 15),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            GColors.coral.withValues(alpha: 0.11),
            const Color(0xB30E1428),
          ],
        ),
        border: Border.all(color: GColors.coral.withValues(alpha: 0.36)),
        boxShadow: [
          BoxShadow(
            color: GColors.coral.withValues(alpha: 0.08),
            blurRadius: 22,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: GColors.coral.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: GColors.coral.withValues(alpha: 0.34),
                  ),
                ),
                child: const Icon(
                  Icons.warning_amber_rounded,
                  size: 17,
                  color: GColors.coral,
                ),
              ),
              const SizedBox(width: 10),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '危险区域 · Danger Zone',
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w800,
                        color: GColors.coral,
                      ),
                    ),
                    SizedBox(height: 1),
                    Text(
                      '不可逆的运行时数据重置 · 需要确认 + 输入 RESET 二次校验',
                      style: TextStyle(fontSize: 10.5, color: GColors.muted),
                    ),
                  ],
                ),
              ),
              const PillBadge(
                '需二次确认',
                color: GColors.coral,
                icon: Icons.lock_rounded,
                dense: true,
              ),
            ],
          ),
          const SizedBox(height: 11),
          Container(
            padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.24),
              borderRadius: BorderRadius.circular(11),
              border: Border.all(color: Colors.white.withValues(alpha: 0.06)),
            ),
            child: const Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '重置运行时（POST /api/maintenance/reset-runtime）会清空：',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: GColors.textSoft,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                SizedBox(height: 4),
                Text(
                  '事件 / 线程与关联 / 记忆与 L4 核心 / 动作账本 / Outbox / 维护看板与经验 / 心智历史与请求 / 手机消息与 Persona 提案 / 维护运行记录。',
                  style: TextStyle(
                    fontSize: 11,
                    color: GColors.muted,
                    height: 1.55,
                  ),
                ),
                SizedBox(height: 4),
                Text(
                  '会保留：用户档案（user_profiles）、模型分配（main / agents / bridge）、Provider 目录与人格核心（include_persona 默认 false）。',
                  style: TextStyle(
                    fontSize: 11,
                    color: GColors.mint,
                    height: 1.55,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 11),
          Row(
            children: [
              Expanded(
                child: Text(
                  _resetting
                      ? '正在重置运行时，请稍候…'
                      : '重置前请确认已备份需要保留的事件与队列；操作完成后页面将自动重新加载真实状态。',
                  style: const TextStyle(
                    fontSize: 10.5,
                    color: GColors.muted,
                    height: 1.45,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              _DangerButton(
                key: const Key('system_reset_btn'),
                label: _resetting ? '重置中…' : '重置运行时…',
                icon: Icons.delete_forever_rounded,
                enabled: !_resetting && !_refreshing,
                onTap: _confirmReset,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

String _hms(DateTime t) =>
    '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}';

String _truncate(String s, int max) =>
    s.length <= max ? s : '${s.substring(0, max)}…';

String _fmtAbsolute(String iso) {
  final t = DateTime.tryParse(iso);
  if (t == null) return iso.isEmpty ? '—' : iso;
  final l = t.toLocal();
  String p(int v) => v.toString().padLeft(2, '0');
  return '${l.year}-${p(l.month)}-${p(l.day)} ${p(l.hour)}:${p(l.minute)}:${p(l.second)}';
}

String _relativeTime(String iso) {
  final t = DateTime.tryParse(iso);
  if (t == null) return iso.isEmpty ? '时间未知' : iso;
  final local = t.toLocal();
  final diff = DateTime.now().difference(local);
  if (diff.isNegative || diff.inSeconds < 45) return '刚刚';
  if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前';
  if (diff.inHours < 24) return '${diff.inHours} 小时前';
  if (diff.inDays < 7) return '${diff.inDays} 天前';
  return '${local.month.toString().padLeft(2, '0')}-${local.day.toString().padLeft(2, '0')} ${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
}

Object? _redactSecrets(Object? value) {
  if (value is Map) {
    final out = <String, dynamic>{};
    for (final e in value.entries) {
      final k = e.key.toString();
      if (_SystemViewState._secretKeys.contains(k.toLowerCase())) continue;
      out[k] = _redactSecrets(e.value);
    }
    return out;
  }
  if (value is List) return value.map(_redactSecrets).toList();
  return value;
}

String _eventPretty(Map<String, dynamic> event) {
  try {
    return const JsonEncoder.withIndent('  ').convert(_redactSecrets(event));
  } catch (_) {
    return event.toString();
  }
}

String _payloadSummary(Map<String, dynamic> payload) {
  if (payload.isEmpty) return '（空载荷）';
  final parts = <String>[];
  for (final e in payload.entries) {
    if (parts.length >= 5) break;
    final v = e.value;
    if (v == null) continue;
    if (v is Map || v is List) {
      final s = jsonEncode(v);
      parts.add('${e.key}=${_truncate(s, 36)}');
    } else {
      parts.add('${e.key}=${_truncate(v.toString(), 40)}');
    }
  }
  return parts.isEmpty ? '（空载荷）' : parts.join(' · ');
}

Color _topicColor(String topic) {
  switch (topic) {
    case 'phone_screen_changed':
    case 'phone_screen':
      return GColors.sky;
    case 'runtime_data_reset':
      return GColors.coral;
    case 'outbox_delivered':
    case 'outbox_enqueued':
      return GColors.mint;
    case 'action_recorded':
      return GColors.violet;
    case 'memory_written':
    case 'memory_forgotten':
    case 'memory_corrected':
      return GColors.amber;
    case 'thread_created':
    case 'ingress_received':
      return GColors.cyan;
    case 'dsh_observe':
      return GColors.pink;
    default:
      const palette = [
        GColors.cyan,
        GColors.violet,
        GColors.sky,
        GColors.mint,
        GColors.amber,
        GColors.pink,
        GColors.coral,
      ];
      return palette[topic.hashCode.abs() % palette.length];
  }
}

Color _outboxStatusColor(String status) {
  switch (status) {
    case 'pending':
      return GColors.amber;
    case 'sent':
    case 'delivered':
      return GColors.mint;
    case 'failed':
      return GColors.coral;
    case 'dead':
      return GColors.muted;
    default:
      return GColors.textSoft;
  }
}

String _outboxStatusLabel(String status) {
  switch (status) {
    case 'pending':
      return '待投递 pending';
    case 'sent':
    case 'delivered':
      return '已投递 sent';
    case 'failed':
      return '失败 failed';
    case 'dead':
      return '死信 dead';
    default:
      return status.isEmpty ? '未知' : status;
  }
}

Color _actionStatusColor(String status) {
  switch (status) {
    case 'executed':
    case 'ok':
    case 'success':
      return GColors.mint;
    case 'failed':
    case 'error':
      return GColors.coral;
    case 'pending':
      return GColors.amber;
    case 'blocked':
      return GColors.violet;
    case 'skipped':
      return GColors.muted;
    default:
      return GColors.sky;
  }
}

String _actionStatusLabel(String status) {
  switch (status) {
    case 'executed':
      return '已执行';
    case 'failed':
      return '失败';
    case 'pending':
      return '待执行';
    case 'blocked':
      return '已阻止';
    case 'skipped':
      return '已跳过';
    case '':
      return '未知';
    default:
      return status;
  }
}

Color _kindColor(String kind) {
  switch (kind) {
    case 'outbox':
    case 'send_message':
      return GColors.amber;
    case 'phone':
    case 'phone_reply':
      return GColors.mint;
    case 'world':
    case 'world_action':
      return GColors.sky;
    case 'memory':
      return GColors.pink;
    default:
      const palette = [
        GColors.cyan,
        GColors.violet,
        GColors.sky,
        GColors.mint,
        GColors.amber,
        GColors.pink,
      ];
      return palette[kind.hashCode.abs() % palette.length];
  }
}

String _resultSummary(Map<String, dynamic> action) {
  for (final m in [
    asMap(action['result']),
    asMap(action['effect']),
    asMap(action['params']),
  ]) {
    if (m.isEmpty) continue;
    final parts = <String>[];
    for (final e in m.entries) {
      if (parts.length >= 3) break;
      final v = e.value;
      if (v == null) continue;
      final s = v is Map || v is List ? jsonEncode(v) : v.toString();
      parts.add('${e.key}=${_truncate(s, 28)}');
    }
    if (parts.isNotEmpty) return parts.join(' · ');
  }
  return '';
}

String _pickText(Map<String, dynamic> item, List<String> keys) {
  for (final k in keys) {
    final v = item[k];
    if (v is String && v.trim().isNotEmpty) return v.trim();
    if (v != null &&
        v is! Map &&
        v is! List &&
        v.toString().trim().isNotEmpty) {
      return v.toString().trim();
    }
  }
  return '';
}

// ---------------------------------------------------------------------------
// Local widgets
// ---------------------------------------------------------------------------

class _SystemPanel extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final Color accent;
  final Widget? trailing;
  final Widget child;

  const _SystemPanel({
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

class _ServiceStatus {
  final String name;
  final bool healthy;
  final bool checking;
  final String version;
  final String address;
  final IconData icon;
  final Color color;

  const _ServiceStatus(
    this.name,
    this.healthy,
    this.checking,
    this.version,
    this.address,
    this.icon,
    this.color,
  );
}

class _ServiceStatusTile extends StatelessWidget {
  final _ServiceStatus service;

  const _ServiceStatusTile({required this.service});

  @override
  Widget build(BuildContext context) {
    final s = service;
    final online = s.healthy && !s.checking;
    final color = s.checking
        ? GColors.amber
        : (online ? GColors.mint : GColors.coral);
    final label = s.checking ? '检测中' : (online ? '在线' : '离线');
    return Container(
      padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(13),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            s.color.withValues(alpha: 0.11),
            Colors.white.withValues(alpha: 0.025),
          ],
        ),
        border: Border.all(color: s.color.withValues(alpha: 0.22)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: s.color.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(s.icon, size: 14, color: s.color),
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  s.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: GColors.text,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: color.withValues(alpha: 0.32)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 5,
                      height: 5,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: color,
                        boxShadow: online
                            ? [
                                BoxShadow(
                                  color: color.withValues(alpha: 0.7),
                                  blurRadius: 6,
                                ),
                              ]
                            : null,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: color,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
          Row(
            children: [
              Text(
                'v${s.version}',
                style: const TextStyle(
                  fontSize: 10.5,
                  color: GColors.textSoft,
                  fontFamily: 'Consolas',
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  s.address,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 10,
                    color: GColors.muted,
                    fontFamily: 'Consolas',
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

class _AutoToggle extends StatelessWidget {
  final bool active;
  final VoidCallback onTap;

  const _AutoToggle({super.key, required this.active, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final color = active ? GColors.mint : GColors.muted;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
        decoration: BoxDecoration(
          color: color.withValues(alpha: active ? 0.13 : 0.05),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: color.withValues(alpha: active ? 0.45 : 0.18),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: color,
                boxShadow: active
                    ? [
                        BoxShadow(
                          color: color.withValues(alpha: 0.7),
                          blurRadius: 7,
                        ),
                      ]
                    : null,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              active ? '自动刷新 4s' : '自动刷新已暂停',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: active ? GColors.mint : GColors.textSoft,
              ),
            ),
            const SizedBox(width: 5),
            Icon(
              active
                  ? Icons.pause_circle_outline_rounded
                  : Icons.play_circle_outline_rounded,
              size: 13,
              color: color,
            ),
          ],
        ),
      ),
    );
  }
}

class _LimitDropdown extends StatelessWidget {
  final Key? fieldKey;
  final int value;
  final List<int> options;
  final ValueChanged<int> onChanged;

  const _LimitDropdown({
    this.fieldKey,
    required this.value,
    required this.options,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 36,
      padding: const EdgeInsets.only(left: 10, right: 4),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<int>(
          key: fieldKey,
          value: options.contains(value) ? value : options.first,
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
            for (final n in options)
              DropdownMenuItem<int>(
                value: n,
                child: Text(
                  'limit $n',
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: GColors.text,
                    fontFamily: 'Consolas',
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
          ],
          onChanged: (v) {
            if (v != null) onChanged(v);
          },
        ),
      ),
    );
  }
}

class _TopicChip extends StatelessWidget {
  final String label;
  final bool selected;
  final Color color;
  final VoidCallback onTap;

  const _TopicChip({
    super.key,
    required this.label,
    required this.selected,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: selected
              ? color.withValues(alpha: 0.18)
              : Colors.white.withValues(alpha: 0.035),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: selected
                ? color.withValues(alpha: 0.6)
                : Colors.white.withValues(alpha: 0.09),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (selected) ...[
              Icon(Icons.check_rounded, size: 12, color: color),
              const SizedBox(width: 4),
            ],
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: selected ? color : GColors.textSoft,
                fontFamily: 'Consolas',
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StatusTab extends StatelessWidget {
  final String label;
  final int count;
  final bool selected;
  final Color color;
  final VoidCallback onTap;

  const _StatusTab({
    super.key,
    required this.label,
    required this.count,
    required this.selected,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? color.withValues(alpha: 0.16)
              : Colors.white.withValues(alpha: 0.035),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: selected
                ? color.withValues(alpha: 0.55)
                : Colors.white.withValues(alpha: 0.09),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: selected ? color : GColors.textSoft,
              ),
            ),
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: color.withValues(alpha: selected ? 0.24 : 0.1),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Text(
                '$count',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w800,
                  color: selected ? color : GColors.muted,
                  fontFamily: 'Consolas',
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EventCard extends StatelessWidget {
  final Map<String, dynamic> event;
  final bool expanded;
  final VoidCallback onToggle;
  final VoidCallback onCopy;

  const _EventCard({
    super.key,
    required this.event,
    required this.expanded,
    required this.onToggle,
    required this.onCopy,
  });

  @override
  Widget build(BuildContext context) {
    final id = asStr(event['id'], 'event');
    final topic = asStr(event['topic'], 'event');
    final producer = asStr(event['producer']);
    final thread = asStr(event['thread_id']);
    final seq = event['seq'];
    final status = asStr(event['status']);
    final occurred = asStr(
      event['occurred_at'] ?? event['known_at'] ?? event['created_at'],
    );
    final payload = asMap(event['payload']);
    final color = _topicColor(topic);
    final pretty = _eventPretty(event);
    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            color.withValues(alpha: expanded ? 0.12 : 0.065),
            Colors.white.withValues(alpha: 0.022),
          ],
        ),
        border: Border.all(
          color: color.withValues(alpha: expanded ? 0.48 : 0.22),
        ),
        boxShadow: expanded
            ? [
                BoxShadow(
                  color: color.withValues(alpha: 0.14),
                  blurRadius: 18,
                  offset: const Offset(0, 6),
                ),
              ]
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(11, 9, 7, 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 5),
                  child: Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: color,
                      boxShadow: [
                        BoxShadow(
                          color: color.withValues(alpha: 0.6),
                          blurRadius: 7,
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 6,
                        runSpacing: 5,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          PillBadge(topic, color: color, dense: true),
                          if (producer.isNotEmpty)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.white.withValues(alpha: 0.05),
                                borderRadius: BorderRadius.circular(7),
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.08),
                                ),
                              ),
                              child: Text(
                                'by $producer',
                                style: const TextStyle(
                                  fontSize: 10,
                                  color: GColors.textSoft,
                                  fontFamily: 'Consolas',
                                ),
                              ),
                            ),
                          if (thread.isNotEmpty)
                            Tooltip(
                              message: 'thread_id: $thread',
                              child: PillBadge(
                                'thread ${_truncate(thread, 14)}',
                                color: GColors.sky,
                                icon: Icons.forum_rounded,
                                dense: true,
                              ),
                            ),
                          if (seq != null)
                            PillBadge(
                              'seq $seq',
                              color: GColors.muted,
                              dense: true,
                            ),
                          if (status.isNotEmpty)
                            PillBadge(
                              status,
                              color: GColors.muted,
                              dense: true,
                            ),
                          if (event['roleplay'] == true)
                            const PillBadge(
                              'roleplay',
                              color: GColors.pink,
                              dense: true,
                            ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      Row(
                        children: [
                          Tooltip(
                            message: '绝对时间：${_fmtAbsolute(occurred)}',
                            child: Text(
                              _relativeTime(occurred),
                              style: const TextStyle(
                                fontSize: 10.5,
                                color: GColors.muted,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _fmtAbsolute(occurred),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 10,
                                color: GColors.muted,
                                fontFamily: 'Consolas',
                              ),
                            ),
                          ),
                          Text(
                            _truncate(id, 20),
                            style: const TextStyle(
                              fontSize: 9.5,
                              color: GColors.muted,
                              fontFamily: 'Consolas',
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                _IconAction(
                  key: Key('system_event_copy_$id'),
                  icon: Icons.copy_rounded,
                  tooltip: '复制事件 JSON',
                  color: color,
                  onTap: onCopy,
                ),
                _IconAction(
                  key: Key('system_event_toggle_$id'),
                  icon: expanded
                      ? Icons.expand_less_rounded
                      : Icons.expand_more_rounded,
                  tooltip: expanded ? '收起 JSON' : '展开格式化 JSON',
                  color: color,
                  onTap: onToggle,
                ),
              ],
            ),
          ),
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onToggle,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(27, 0, 11, 9),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(
                      Icons.data_object_rounded,
                      size: 13,
                      color: GColors.muted,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        _payloadSummary(payload),
                        maxLines: expanded ? 2 : 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: GColors.textSoft,
                          fontFamily: 'Consolas',
                          height: 1.45,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      expanded ? '收起' : '展开 JSON',
                      style: TextStyle(
                        fontSize: 10,
                        color: color,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (expanded)
            Padding(
              padding: const EdgeInsets.fromLTRB(11, 0, 11, 11),
              child: Container(
                constraints: const BoxConstraints(maxHeight: 260),
                decoration: BoxDecoration(
                  color: const Color(0xCC050A18),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: color.withValues(alpha: 0.24)),
                ),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(10),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SelectableText(
                      pretty,
                      style: const TextStyle(
                        fontSize: 11,
                        color: Color(0xFFD7E3FF),
                        fontFamily: 'Consolas',
                        height: 1.55,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _OutboxCard extends StatelessWidget {
  final Map<String, dynamic> item;
  final bool busy;
  final bool anyBusy;
  final VoidCallback onDeliver;
  final VoidCallback onFail;

  const _OutboxCard({
    super.key,
    required this.item,
    required this.busy,
    required this.anyBusy,
    required this.onDeliver,
    required this.onFail,
  });

  @override
  Widget build(BuildContext context) {
    final id = asStr(item['id'], 'outbox');
    final target = asMap(item['target']);
    final channel = asStr(target['channel'], 'unknown');
    final to = asStr(target['to'], '—');
    final kind = asStr(item['kind'], 'reply');
    final content = asStr(item['content']);
    final status = asStr(item['status'], 'pending');
    final idem = asStr(item['idempotency_key']);
    final createdAt = asStr(item['created_at']);
    final sentAt = asStr(item['sent_at']);
    final retry = asInt(item['retry_count']);
    final error = asStr(item['error']);
    final receipt = asMap(item['receipt']);
    final thread = asStr(item['thread_id']);
    final color = _outboxStatusColor(status);
    final pending = status == 'pending';
    return Container(
      padding: const EdgeInsets.fromLTRB(11, 10, 11, 10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            color.withValues(alpha: pending ? 0.1 : 0.055),
            Colors.white.withValues(alpha: 0.022),
          ],
        ),
        border: Border.all(
          color: color.withValues(alpha: pending ? 0.42 : 0.22),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 5,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              PillBadge(
                _outboxStatusLabel(status),
                color: color,
                icon: pending
                    ? Icons.hourglass_top_rounded
                    : (status == 'sent' || status == 'delivered'
                          ? Icons.check_circle_rounded
                          : Icons.error_outline_rounded),
                dense: true,
              ),
              PillBadge(
                '$channel → $to',
                color: GColors.cyan,
                icon: Icons.send_rounded,
                dense: true,
              ),
              PillBadge('kind $kind', color: GColors.violet, dense: true),
              if (retry > 0)
                PillBadge(
                  '重试 $retry',
                  color: retry >= 5 ? GColors.coral : GColors.amber,
                  icon: Icons.replay_rounded,
                  dense: true,
                ),
              if (thread.isNotEmpty)
                Tooltip(
                  message: 'thread_id: $thread',
                  child: PillBadge(
                    'thread ${_truncate(thread, 14)}',
                    color: GColors.sky,
                    dense: true,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.fromLTRB(9, 7, 9, 7),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.24),
              borderRadius: BorderRadius.circular(9),
              border: Border.all(color: Colors.white.withValues(alpha: 0.06)),
            ),
            child: Text(
              content.isEmpty ? '（空内容）' : content,
              maxLines: pending ? 4 : 3,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 12,
                color: GColors.text,
                height: 1.5,
              ),
            ),
          ),
          const SizedBox(height: 7),
          Wrap(
            spacing: 10,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                '创建 ${_relativeTime(createdAt)}',
                style: const TextStyle(fontSize: 10, color: GColors.muted),
              ),
              if (sentAt.isNotEmpty)
                Text(
                  '投递 ${_relativeTime(sentAt)}',
                  style: const TextStyle(fontSize: 10, color: GColors.mint),
                ),
              Tooltip(
                message:
                    'outbox id: $id${idem.isEmpty ? '' : '\nidempotency_key: $idem'}',
                child: Text(
                  'id ${_truncate(id, 18)}',
                  style: const TextStyle(
                    fontSize: 10,
                    color: GColors.muted,
                    fontFamily: 'Consolas',
                  ),
                ),
              ),
              if (idem.isNotEmpty)
                Tooltip(
                  message: '幂等键：$idem',
                  child: Text(
                    'idem ${_truncate(idem, 20)}',
                    style: const TextStyle(
                      fontSize: 10,
                      color: GColors.muted,
                      fontFamily: 'Consolas',
                    ),
                  ),
                ),
              if (receipt.isNotEmpty)
                Tooltip(
                  message: jsonEncode(receipt),
                  child: Text(
                    'receipt ${_truncate(jsonEncode(receipt), 26)}',
                    style: const TextStyle(
                      fontSize: 10,
                      color: GColors.mint,
                      fontFamily: 'Consolas',
                    ),
                  ),
                ),
            ],
          ),
          if (error.isNotEmpty) ...[
            const SizedBox(height: 6),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(
                  Icons.error_outline_rounded,
                  size: 13,
                  color: GColors.coral,
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    '投递错误：$error',
                    style: const TextStyle(
                      fontSize: 10.5,
                      color: GColors.coral,
                      height: 1.45,
                    ),
                  ),
                ),
              ],
            ),
          ],
          if (pending) ...[
            const SizedBox(height: 9),
            Wrap(
              spacing: 7,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                GradientButton(
                  key: Key('system_outbox_deliver_$id'),
                  label: busy ? '处理中…' : '投递成功',
                  icon: Icons.send_rounded,
                  compact: true,
                  primary: true,
                  accent: GColors.mint,
                  onPressed: anyBusy ? null : onDeliver,
                ),
                GradientButton(
                  key: Key('system_outbox_fail_$id'),
                  label: '标记失败',
                  icon: Icons.report_gmailerrorred_rounded,
                  compact: true,
                  accent: GColors.coral,
                  onPressed: anyBusy ? null : onFail,
                ),
                const Text(
                  '人工补偿前请确认目标通道与内容',
                  style: TextStyle(fontSize: 10, color: GColors.muted),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _ActionRow extends StatelessWidget {
  final Map<String, dynamic> action;

  const _ActionRow({super.key, required this.action});

  @override
  Widget build(BuildContext context) {
    final id = asStr(action['id'], 'action');
    final kind = asStr(action['kind'], 'action');
    final intent = asStr(action['intent']);
    final target = asStr(action['target']);
    final status = asStr(action['status'], 'executed');
    final actor = asStr(action['actor'], 'Galaxy');
    final createdAt = asStr(action['created_at'] ?? action['executed_at']);
    final error = asStr(action['error']);
    final roleplay = action['roleplay'] == true;
    final resultSummary = _resultSummary(action);
    final kindColor = _kindColor(kind);
    final statusColor = _actionStatusColor(status);
    final resultMap = asMap(action['result']);
    final effectMap = asMap(action['effect']);
    return Container(
      padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        color: Colors.white.withValues(alpha: 0.026),
        border: Border.all(color: statusColor.withValues(alpha: 0.22)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 5,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              PillBadge(
                kind,
                color: kindColor,
                icon: Icons.bolt_rounded,
                dense: true,
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 1),
                child: Tooltip(
                  message:
                      'intent: ${intent.isEmpty ? '—' : intent}\ntarget: ${target.isEmpty ? '—' : target}',
                  child: Text(
                    intent.isEmpty ? '（无 intent）' : _truncate(intent, 44),
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: GColors.text,
                    ),
                  ),
                ),
              ),
              if (target.isNotEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.24),
                    borderRadius: BorderRadius.circular(7),
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.07),
                    ),
                  ),
                  child: Text(
                    '→ ${_truncate(target, 32)}',
                    style: const TextStyle(
                      fontSize: 10.5,
                      color: GColors.textSoft,
                      fontFamily: 'Consolas',
                    ),
                  ),
                ),
              PillBadge(
                _actionStatusLabel(status),
                color: statusColor,
                dense: true,
              ),
              if (roleplay)
                const PillBadge('roleplay', color: GColors.pink, dense: true),
              if (error.isNotEmpty)
                PillBadge(
                  '有错误',
                  color: GColors.coral,
                  icon: Icons.error_outline_rounded,
                  dense: true,
                ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(Icons.output_rounded, size: 12, color: GColors.muted),
              const SizedBox(width: 5),
              Expanded(
                child: Tooltip(
                  message: resultMap.isEmpty
                      ? 'result: （空）'
                      : 'result:\n${const JsonEncoder.withIndent('  ').convert(_redactSecrets(resultMap))}${effectMap.isEmpty ? '' : '\neffect:\n${const JsonEncoder.withIndent('  ').convert(_redactSecrets(effectMap))}'}',
                  child: Text(
                    resultSummary.isEmpty ? '结果：—' : '结果：$resultSummary',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 11,
                      color: GColors.textSoft,
                      fontFamily: 'Consolas',
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (error.isNotEmpty) ...[
            const SizedBox(height: 4),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(
                  Icons.error_outline_rounded,
                  size: 12,
                  color: GColors.coral,
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    '错误：$error',
                    style: const TextStyle(
                      fontSize: 10.5,
                      color: GColors.coral,
                    ),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 5),
          Wrap(
            spacing: 10,
            runSpacing: 3,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                'actor $actor',
                style: const TextStyle(fontSize: 10, color: GColors.muted),
              ),
              Tooltip(
                message: '绝对时间：${_fmtAbsolute(createdAt)}',
                child: Text(
                  '${_relativeTime(createdAt)} · ${_fmtAbsolute(createdAt)}',
                  style: const TextStyle(fontSize: 10, color: GColors.muted),
                ),
              ),
              Tooltip(
                message: 'action id: $id',
                child: Text(
                  'id ${_truncate(id, 18)}',
                  style: const TextStyle(
                    fontSize: 10,
                    color: GColors.muted,
                    fontFamily: 'Consolas',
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

class _DynamicEntryCard extends StatelessWidget {
  final Map<String, dynamic> item;
  final Color accent;
  final bool isExperience;

  const _DynamicEntryCard({
    super.key,
    required this.item,
    required this.accent,
    required this.isExperience,
  });

  @override
  Widget build(BuildContext context) {
    final title = _pickText(item, [
      'title',
      'label',
      'summary',
      'gist',
      'content',
      'intent',
      'name',
      'note',
    ]);
    final kind = _pickText(item, ['kind', 'type', 'category']);
    final status = _pickText(item, ['status', 'state']);
    final agent = _pickText(item, ['agent', 'role', 'owner', 'actor']);
    final scope = _pickText(item, ['scope']);
    final createdAt = _pickText(item, [
      'created_at',
      'updated_at',
      'at',
      'occurred_at',
    ]);
    final body = _pickText(item, [
      'summary',
      'body',
      'description',
      'note',
      'lesson',
      'gist',
      'detail',
      'content',
    ]);
    final payload = asMap(item['payload']);
    final cues = asStringList(item['cues']);
    final id = asStr(item['id']);
    final fallbackTitle = id.isEmpty ? '未命名条目' : '条目 $id';
    final accentColor = status.isEmpty
        ? accent
        : (status == 'open' || status == 'active' || status == 'pending'
              ? GColors.amber
              : (status == 'failed' ||
                        status == 'rejected' ||
                        status == 'archived'
                    ? GColors.muted
                    : GColors.mint));
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 9),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        color: Colors.white.withValues(alpha: 0.026),
        border: Border.all(color: accent.withValues(alpha: 0.2)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                margin: const EdgeInsets.only(top: 3),
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: accentColor,
                ),
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Tooltip(
                  message: title.isEmpty ? fallbackTitle : title,
                  child: Text(
                    title.isEmpty ? fallbackTitle : title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: GColors.text,
                      height: 1.4,
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (kind.isNotEmpty ||
              status.isNotEmpty ||
              agent.isNotEmpty ||
              scope.isNotEmpty) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 5,
              runSpacing: 5,
              children: [
                if (kind.isNotEmpty)
                  PillBadge(kind, color: _kindColor(kind), dense: true),
                if (status.isNotEmpty)
                  PillBadge(status, color: accentColor, dense: true),
                if (agent.isNotEmpty)
                  PillBadge(
                    agent,
                    color: GColors.violet,
                    icon: Icons.smart_toy_rounded,
                    dense: true,
                  ),
                if (scope.isNotEmpty)
                  PillBadge('scope $scope', color: GColors.sky, dense: true),
                if (isExperience && item['active'] == true)
                  const PillBadge('active', color: GColors.mint, dense: true),
              ],
            ),
          ],
          if (body.isNotEmpty && body != title) ...[
            const SizedBox(height: 5),
            Tooltip(
              message: body,
              child: Text(
                body,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 11,
                  color: GColors.textSoft,
                  height: 1.5,
                ),
              ),
            ),
          ],
          if (payload.isNotEmpty) ...[
            const SizedBox(height: 5),
            Tooltip(
              message: const JsonEncoder.withIndent('  ')
                  .convert(_redactSecrets(payload)),
              child: Text(
                _payloadSummary(payload),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 10.5,
                  color: GColors.muted,
                  fontFamily: 'Consolas',
                ),
              ),
            ),
          ],
          if (cues.isNotEmpty) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 5,
              runSpacing: 4,
              children: [
                for (final c in cues.take(6))
                  PillBadge(
                    c,
                    color: GColors.mint,
                    icon: Icons.tag_rounded,
                    dense: true,
                  ),
              ],
            ),
          ],
          if (createdAt.isNotEmpty || id.isNotEmpty) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 2,
              children: [
                if (createdAt.isNotEmpty)
                  Text(
                    _relativeTime(createdAt),
                    style: const TextStyle(fontSize: 10, color: GColors.muted),
                  ),
                if (createdAt.isNotEmpty)
                  Text(
                    _fmtAbsolute(createdAt),
                    style: const TextStyle(
                      fontSize: 9.5,
                      color: GColors.muted,
                      fontFamily: 'Consolas',
                    ),
                  ),
                if (id.isNotEmpty)
                  Tooltip(
                    message: 'id: $id',
                    child: Text(
                      'id ${_truncate(id, 18)}',
                      style: const TextStyle(
                        fontSize: 9.5,
                        color: GColors.muted,
                        fontFamily: 'Consolas',
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _IconAction extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final Color color;
  final VoidCallback onTap;

  const _IconAction({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Icon(icon, size: 17, color: color),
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

class _DangerButton extends StatefulWidget {
  final String label;
  final IconData icon;
  final bool enabled;
  final VoidCallback onTap;

  const _DangerButton({
    super.key,
    required this.label,
    required this.icon,
    required this.enabled,
    required this.onTap,
  });

  @override
  State<_DangerButton> createState() => _DangerButtonState();
}

class _DangerButtonState extends State<_DangerButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.enabled;
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.forbidden,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? widget.onTap : null,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(11),
            color: enabled
                ? GColors.coral.withValues(alpha: _hover ? 0.24 : 0.08)
                : Colors.white.withValues(alpha: 0.03),
            border: Border.all(
              color: enabled
                  ? GColors.coral.withValues(alpha: _hover ? 0.95 : 0.62)
                  : Colors.white.withValues(alpha: 0.1),
              width: 1.2,
            ),
            boxShadow: enabled && _hover
                ? [
                    BoxShadow(
                      color: GColors.coral.withValues(alpha: 0.3),
                      blurRadius: 16,
                      offset: const Offset(0, 4),
                    ),
                  ]
                : null,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                widget.icon,
                size: 16,
                color: enabled ? GColors.coral : GColors.muted,
              ),
              const SizedBox(width: 7),
              Text(
                widget.label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: enabled ? GColors.coral : GColors.muted,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _InlineUnavailable extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;

  const _InlineUnavailable({required this.message, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(
        color: GColors.amber.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: GColors.amber.withValues(alpha: 0.22)),
      ),
      child: Row(
        children: [
          const Icon(Icons.cloud_off_rounded, size: 16, color: GColors.amber),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(
                fontSize: 11.5,
                color: GColors.textSoft,
                height: 1.45,
              ),
            ),
          ),
          TextButton(
            onPressed: onRetry,
            style: TextButton.styleFrom(
              foregroundColor: GColors.amber,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text(
              '重试',
              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }
}

class _ResetConfirmDialog extends StatefulWidget {
  const _ResetConfirmDialog();

  @override
  State<_ResetConfirmDialog> createState() => _ResetConfirmDialogState();
}

class _ResetConfirmDialogState extends State<_ResetConfirmDialog> {
  final TextEditingController _ctrl = TextEditingController();
  bool _submitted = false;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  bool get _matched => _ctrl.text == 'RESET';

  @override
  Widget build(BuildContext context) {
    return GalaxyDialog(
      title: '二次确认：输入 RESET',
      subtitle: '危险操作 · 立即清空运行时数据，不可撤销',
      icon: Icons.warning_amber_rounded,
      accent: GColors.coral,
      width: 520,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          style: TextButton.styleFrom(foregroundColor: GColors.textSoft),
          child: const Text('取消'),
        ),
        GradientButton(
          key: const Key('system_reset_confirm_btn'),
          label: '确认重置运行时',
          icon: Icons.delete_forever_rounded,
          primary: true,
          accent: GColors.coral,
          onPressed: _matched
              ? () {
                  if (_submitted) return;
                  _submitted = true;
                  Navigator.of(context).pop('RESET');
                }
              : null,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
            decoration: BoxDecoration(
              color: GColors.coral.withValues(alpha: 0.09),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: GColors.coral.withValues(alpha: 0.34)),
            ),
            child: const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.report_gmailerrorred_rounded,
                  size: 17,
                  color: GColors.coral,
                ),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '即将调用 POST /api/maintenance/reset-runtime（include_persona=false）。\n事件、线程、记忆、动作、Outbox、维护看板、心智历史与手机消息将被清空；用户档案与模型配置保留。',
                    style: TextStyle(
                      fontSize: 12,
                      color: GColors.textSoft,
                      height: 1.55,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 13),
          const Text(
            '请在下方输入大写 RESET 以确认执行：',
            style: TextStyle(
              fontSize: 12.5,
              color: GColors.textSoft,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            key: const Key('system_reset_confirm_input'),
            controller: _ctrl,
            autofocus: true,
            autocorrect: false,
            enableSuggestions: false,
            textCapitalization: TextCapitalization.characters,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) {
              if (_matched) Navigator.of(context).pop('RESET');
            },
            style: const TextStyle(
              color: GColors.text,
              fontSize: 14,
              fontFamily: 'Consolas',
              letterSpacing: 2,
              fontWeight: FontWeight.w700,
            ),
            decoration: InputDecoration(
              hintText: 'RESET',
              hintStyle: const TextStyle(
                color: GColors.muted,
                fontSize: 14,
                fontFamily: 'Consolas',
                letterSpacing: 2,
              ),
              prefixIcon: const Icon(
                Icons.lock_outline_rounded,
                size: 17,
                color: GColors.coral,
              ),
              suffixIcon: _ctrl.text.isEmpty
                  ? null
                  : Icon(
                      _matched
                          ? Icons.check_circle_rounded
                          : Icons.cancel_rounded,
                      size: 18,
                      color: _matched ? GColors.mint : GColors.muted,
                    ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(
                  color: _ctrl.text.isEmpty
                      ? Colors.white.withValues(alpha: 0.14)
                      : (_matched ? GColors.mint : GColors.coral),
                  width: _matched ? 1.5 : 1.1,
                ),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(
                  color: _matched ? GColors.mint : GColors.coral,
                  width: 1.6,
                ),
              ),
            ),
          ),
          const SizedBox(height: 7),
          Text(
            _ctrl.text.isEmpty
                ? '确认按钮仅在输入完全匹配「RESET」后可用。'
                : (_matched ? '已匹配 RESET，可确认重置。' : '输入不匹配：需要大写、无空格的 RESET。'),
            style: TextStyle(
              fontSize: 11,
              color: _ctrl.text.isEmpty
                  ? GColors.muted
                  : (_matched ? GColors.mint : GColors.coral),
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}
