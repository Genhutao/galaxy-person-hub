import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/domain/models/galaxy_snapshots.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';

/// Overview dashboard: live star-core status, service health, people,
/// mind, QQ bridge, model routing, recent events and quick entries.
/// Cards are reorderable (drag handle) and the order is persisted.
class OverviewView extends StatefulWidget {
  const OverviewView({super.key});

  @override
  State<OverviewView> createState() => _OverviewViewState();
}

class _OverviewViewState extends State<OverviewView> {
  static const List<String> _defaultOrder = [
    'hero',
    'services',
    'people',
    'mind',
    'qq',
    'models',
    'events',
    'quick',
  ];

  bool _loading = true;
  bool _refreshing = false;
  String? _error;

  Map<String, dynamic> _state = const {};
  UsersResponse? _users;
  List<Map<String, dynamic>>? _events;
  MindSnapshot? _mind;
  Map<String, dynamic>? _qq;
  ModelsBundle? _models;
  Map<String, dynamic> _outbox = const {};
  DateTime? _updatedAt;

  List<String> _order = List<String>.of(_defaultOrder);
  bool _layoutLoaded = false;
  Timer? _saveTimer;

  int _lastRefreshTick = -1;
  int _lastLayoutResetTick = -1;
  bool _initialized = false;

  // ------------------------------------------------------------------ lifecycle
  @override
  void initState() {
    super.initState();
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
      _lastLayoutResetTick = app.layoutResetTick;
      return;
    }
    if (app.refreshTick != _lastRefreshTick) {
      _lastRefreshTick = app.refreshTick;
      _load();
    }
    if (app.layoutResetTick != _lastLayoutResetTick) {
      _lastLayoutResetTick = app.layoutResetTick;
      _restoreDefaultLayout();
    }
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    super.dispose();
  }

  // ------------------------------------------------------------------ data
  Future<T?> _safe<T>(Future<T> future) async {
    try {
      return await future;
    } catch (_) {
      return null;
    }
  }

  Future<void> _load({bool initial = false, bool notify = false}) async {
    if (!mounted) return;
    final app = AppScope.of(context, listen: false);
    if (_refreshing && !initial) return;
    setState(() {
      if (initial || _state.isEmpty) _loading = true;
      _refreshing = true;
    });

    Map<String, dynamic>? state;
    String? errorText;
    try {
      state = await app.repo.fetchState();
    } catch (e) {
      errorText = _friendlyError(e);
    }

    if (!mounted) return;
    final repo = app.repo;
    final layoutFuture = _layoutLoaded
        ? Future<Map<String, dynamic>?>.value(null)
        : _safe(app.loadLayout('overview'));
    final results = await Future.wait<Object?>([
      _safe(repo.fetchUsers()),
      _safe(repo.fetchEvents(limit: 8)),
      _safe(repo.fetchMind()),
      _safe(repo.fetchQqBridgeStatus()),
      _safe(repo.fetchModelsBundle()),
      _safe(repo.fetchOutbox()),
      layoutFuture,
    ]);
    if (!mounted) return;

    if (state == null) {
      setState(() {
        _refreshing = false;
        _loading = false;
        if (_state.isEmpty) _error = errorText ?? '无法连接 Galaxy Hub';
      });
      if (notify) {
        app.toast(
          '刷新失败：${errorText ?? '无法连接 Galaxy Hub'}',
          kind: ToastKind.error,
        );
      }
      return;
    }

    final users = results[0] as UsersResponse?;
    final eventsResp = results[1] as Map<String, dynamic>?;
    final mind = results[2] as MindSnapshot?;
    final qq = results[3] as Map<String, dynamic>?;
    final models = results[4] as ModelsBundle?;
    final outbox = results[5] as Map<String, dynamic>?;
    final layout = results[6] as Map<String, dynamic>?;

    setState(() {
      _state = state!;
      _users = users;
      _events = eventsResp == null ? null : asMapList(eventsResp['events']);
      _mind = mind;
      _qq = qq;
      _models = models;
      _outbox = outbox ?? const {};
      _error = null;
      _loading = false;
      _refreshing = false;
      _updatedAt = DateTime.now();
      if (!_layoutLoaded) {
        _applyLayout(layout ?? const {});
        _layoutLoaded = true;
      }
    });
    if (notify) {
      app.toast('总览数据已刷新', kind: ToastKind.success);
    }
  }

  void _applyLayout(Map<String, dynamic> data) {
    final raw = asStringList(data['order']);
    final seen = <String>{};
    final next = <String>[];
    for (final id in raw) {
      if (_defaultOrder.contains(id) && seen.add(id)) next.add(id);
    }
    for (final id in _defaultOrder) {
      if (seen.add(id)) next.add(id);
    }
    _order = next;
  }

  void _persistLayout() {
    final app = AppScope.of(context, listen: false);
    app.saveLayout('overview', {
      'order': List<String>.of(_order),
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    });
  }

  void _restoreDefaultLayout() {
    setState(() {
      _order = List<String>.of(_defaultOrder);
    });
    _persistLayout();
    _load();
  }

  // ReorderableListView.onReorderItem already adjusts newIndex for downward
  // moves, so the item can be removed and inserted at newIndex directly.
  void _onReorder(int oldIndex, int newIndex) {
    if (oldIndex == newIndex || oldIndex < 0 || oldIndex >= _order.length) {
      return;
    }
    setState(() {
      final id = _order.removeAt(oldIndex);
      _order.insert(newIndex.clamp(0, _order.length), id);
    });
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 500), () {
      if (mounted) _persistLayout();
    });
  }

  String _friendlyError(Object e) {
    final text = e.toString().replaceFirst('Exception: ', '');
    return text.isEmpty ? '未知错误' : text;
  }

  // ------------------------------------------------------------------ build
  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    return Padding(
      key: const Key('overview_view'),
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
    if (kDesktopMinimal) {
      return MinimalPageHeader(
        title: '总览',
        subtitle: '星核状态、服务健康与近期动态',
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_updatedAt != null)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: Text('更新于 ${_hms(_updatedAt!)}', style: const TextStyle(fontSize: 10.6, color: GColors.muted)),
              ),
            GradientButton(
              key: const Key('overview_reset_layout'),
              label: '重置布局',
              icon: Icons.dashboard_customize_rounded,
              onPressed: _refreshing ? null : () => app.resetLayouts(),
              compact: true,
            ),
            const SizedBox(width: 8),
            GradientButton(
              key: const Key('overview_refresh'),
              label: _refreshing ? '刷新中…' : '刷新',
              icon: Icons.refresh_rounded,
              onPressed: _refreshing ? null : () => _load(notify: true),
              primary: true,
              compact: true,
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
                GColors.cyan.withValues(alpha: 0.22),
                GColors.violet.withValues(alpha: 0.2),
              ],
            ),
            border: Border.all(color: GColors.cyan.withValues(alpha: 0.36)),
            boxShadow: [
              BoxShadow(
                color: GColors.cyan.withValues(alpha: 0.16),
                blurRadius: 18,
              ),
            ],
          ),
          child: const Icon(
            Icons.grid_view_rounded,
            color: GColors.cyan,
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
                    '总览',
                    style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w800,
                      color: GColors.text,
                      letterSpacing: 0.4,
                    ),
                  ),
                  const SizedBox(width: 10),
                  const PillBadge(
                    '星核实时态势',
                    color: GColors.cyan,
                    icon: Icons.auto_awesome_rounded,
                    dense: true,
                  ),
                  if (app.hubHealthy) ...[
                    const SizedBox(width: 6),
                    PillBadge(
                      'HUB 在线',
                      color: GColors.mint,
                      icon: Icons.circle,
                      dense: true,
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 3),
              Text(
                'Overview · 拖拽卡片右上角手柄可重排顺序（自动保存） · 数据来自本机实时接口',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11.5, color: GColors.muted),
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
              key: const Key('overview_reset_layout'),
              label: '重置布局',
              icon: Icons.dashboard_customize_rounded,
              onPressed: _refreshing ? null : () => app.resetLayouts(),
              compact: true,
              accent: GColors.violet,
            ),
            GradientButton(
              key: const Key('overview_refresh'),
              label: _refreshing ? '刷新中…' : '刷新',
              icon: Icons.refresh_rounded,
              onPressed: _refreshing ? null : () => _load(notify: true),
              primary: true,
              compact: true,
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildBody(BuildContext context, AppController app) {
    if (_loading && _state.isEmpty) {
      return ListView(
        key: const ValueKey('overview_loading'),
        children: const [
          SizedBox(height: 4),
          FeaturePanel(
            padding: EdgeInsets.all(18),
            child: SkeletonPanel(rows: 6, rowHeight: 62),
          ),
        ],
      );
    }
    if (_error != null && _state.isEmpty) {
      return ErrorRetryView(
        key: const ValueKey('overview_error'),
        title: '总览加载失败',
        message: _error!,
        onRetry: () => _load(initial: true),
      );
    }
    return LayoutBuilder(
      key: const ValueKey('overview_content'),
      builder: (context, constraints) {
        final width = math.min(constraints.maxWidth, 1240.0);
        return Center(
          child: SizedBox(
            width: width,
            height: constraints.maxHeight,
            child: ReorderableListView.builder(
              buildDefaultDragHandles: false,
              padding: const EdgeInsets.only(bottom: 6),
              itemCount: _order.length,
              onReorderItem: _onReorder,
              proxyDecorator: (child, index, animation) {
                return AnimatedBuilder(
                  animation: animation,
                  builder: (context, _) {
                    final t = Curves.easeOutCubic.transform(animation.value);
                    return Transform.scale(
                      scale: 1 + 0.012 * t,
                      child: Material(
                        color: Colors.transparent,
                        elevation: 0,
                        child: child,
                      ),
                    );
                  },
                  child: child,
                );
              },
              itemBuilder: (context, index) {
                final id = _order[index];
                final meta = _metaFor(id);
                return Padding(
                  key: ValueKey('overview_card_$id'),
                  padding: const EdgeInsets.only(bottom: 14),
                  child: Entrance(
                    delayMs: index * 55,
                    child: _DashCard(
                      meta: meta,
                      dragHandleKey: Key('overview_drag_$id'),
                      dragIndex: index,
                      child: _buildCard(context, app, id),
                    ),
                  ),
                );
              },
            ),
          ),
        );
      },
    );
  }

  // ------------------------------------------------------------------ cards
  Widget _buildCard(BuildContext context, AppController app, String id) {
    switch (id) {
      case 'hero':
        return _buildHero(context, app);
      case 'services':
        return _buildServices(context, app);
      case 'people':
        return _buildPeople(context, app);
      case 'mind':
        return _buildMind(context, app);
      case 'qq':
        return _buildQq(context, app);
      case 'models':
        return _buildModels(context, app);
      case 'events':
        return _buildEvents(context, app);
      case 'quick':
        return _buildQuick(context, app);
      default:
        return const SizedBox.shrink();
    }
  }

  Widget _buildHero(BuildContext context, AppController app) {
    final persona = asMap(_state['persona']);
    final counts = asMap(_state['counts']);
    final summary = asMap(_users?.summary);
    final mainA = asMap(asMap(_models?.assignments)['main']);
    final statusMain = asMap(asMap(app.status['models'])['main']);
    final provider = asStr(mainA['provider']).isNotEmpty
        ? asStr(mainA['provider'])
        : asStr(statusMain['provider']);
    final model = asStr(mainA['model']).isNotEmpty
        ? asStr(mainA['model'])
        : asStr(statusMain['model']);
    final effort = asStr(mainA['reasoning_effort']).isNotEmpty
        ? asStr(mainA['reasoning_effort'])
        : asStr(statusMain['reasoning_effort']);
    final identity = asStr(persona['identity'], 'Galaxy');
    final version = asInt(persona['version'], 1);
    final digest = asStr(persona['digest']);
    final groupsCount = asInt(persona['groups_count']);
    final hour = DateTime.now().hour;
    final greet = hour < 6
        ? '夜深了'
        : hour < 12
        ? '上午好'
        : hour < 14
        ? '中午好'
        : hour < 18
        ? '下午好'
        : '晚上好';
    final usersTotal = _users == null ? null : asInt(summary['total']);
    final unread = _users == null ? null : asInt(summary['unread_total']);
    final pendingOutbox = asInt(
      counts['outbox_pending'],
      asInt(asMap(_outbox['by_status'])['pending']),
    );
    final eventCount = asInt(counts['events'], _events?.length ?? 0);
    final modelLabel = model.isEmpty
        ? '未配置主模型'
        : (provider.isEmpty ? model : '$provider::$model');

    if (kDesktopMinimal) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 12,
            runSpacing: 10,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('$greet，欢迎回来', style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: GColors.text, letterSpacing: 0.2)),
                  const SizedBox(height: 5),
                  Text(
                    '$identity · 版本 v$version · 心智分组 $groupsCount · 主模型 $modelLabel${effort.isEmpty ? '' : ' · 推理 $effort'}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11.3, color: GColors.muted),
                  ),
                ],
              ),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  GradientButton(
                    key: const Key('overview_new_user'),
                    label: '新建用户',
                    icon: Icons.person_add_alt_1_rounded,
                    primary: true,
                    compact: true,
                    onPressed: () => app.openUser(AppController.newUserSignal),
                  ),
                  GradientButton(
                    key: const Key('overview_open_users'),
                    label: '进入用户管理',
                    icon: Icons.people_alt_rounded,
                    compact: true,
                    onPressed: () => app.selectTabById('users'),
                  ),
                  GradientButton(
                    key: const Key('overview_refresh_all'),
                    label: '刷新全部',
                    icon: Icons.sync_rounded,
                    compact: true,
                    onPressed: () {
                      app.refreshAll();
                      app.toast('已触发全局刷新', kind: ToastKind.info);
                    },
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 16),
          LayoutBuilder(
            builder: (context, c) {
              final cols = c.maxWidth >= 720 ? 4 : 2;
              final gap = 10.0;
              final tileW = (c.maxWidth - gap * (cols - 1)) / cols;
              return Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [
                  _HeroMetric(width: tileW, label: '用户总数', value: usersTotal, icon: Icons.groups_rounded, color: GColors.accent, hint: usersTotal == null ? '用户目录不可用' : '星图档案'),
                  _HeroMetric(width: tileW, label: '未读消息', value: unread, icon: Icons.mark_chat_unread_rounded, color: GColors.amber, hint: unread == null ? '用户目录不可用' : '待回应的关注'),
                  _HeroMetric(width: tileW, label: 'Outbox 待发', value: pendingOutbox, icon: Icons.outbox_rounded, color: GColors.sky, hint: '等待通道投递'),
                  _HeroMetric(width: tileW, label: '事件总数', value: eventCount, icon: Icons.bolt_rounded, color: GColors.violet, hint: '时间河脉冲'),
                ],
              );
            },
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                GColors.cyan.withValues(alpha: 0.16),
                GColors.violet.withValues(alpha: 0.12),
                Colors.white.withValues(alpha: 0.025),
              ],
            ),
            border: Border.all(color: GColors.cyan.withValues(alpha: 0.26)),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(18),
            child: Stack(
              children: [
                Positioned(
                  right: -50,
                  top: -70,
                  child: IgnorePointer(
                    child: Container(
                      width: 240,
                      height: 240,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        gradient: RadialGradient(
                          colors: [
                            GColors.violet.withValues(alpha: 0.35),
                            GColors.violet.withValues(alpha: 0.0),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 12,
                        runSpacing: 10,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        alignment: WrapAlignment.spaceBetween,
                        children: [
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Flexible(
                                    child: Text(
                                      '$greet，欢迎回到星核中枢',
                                      style: const TextStyle(
                                        fontSize: 20,
                                        fontWeight: FontWeight.w800,
                                        color: GColors.text,
                                        letterSpacing: 0.3,
                                      ),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  const _PulseDot(color: GColors.mint),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  PillBadge(
                                    '星核人格 $identity',
                                    color: GColors.cyan,
                                    icon: Icons.fingerprint_rounded,
                                    dense: true,
                                  ),
                                  PillBadge(
                                    '版本 v$version',
                                    color: GColors.violet,
                                    dense: true,
                                  ),
                                  PillBadge(
                                    '心智分组 $groupsCount',
                                    color: GColors.sky,
                                    dense: true,
                                  ),
                                  if (digest.isNotEmpty)
                                    Tooltip(
                                      message: '人格摘要 SHA-256\n$digest',
                                      child: PillBadge(
                                        '摘要 ${digest.length > 10 ? digest.substring(0, 10) : digest}…',
                                        color: GColors.muted,
                                        icon: Icons.tag_rounded,
                                        dense: true,
                                      ),
                                    ),
                                ],
                              ),
                            ],
                          ),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              GradientButton(
                                key: const Key('overview_new_user'),
                                label: '新建用户',
                                icon: Icons.person_add_alt_1_rounded,
                                primary: true,
                                compact: true,
                                onPressed: () =>
                                    app.openUser(AppController.newUserSignal),
                              ),
                              GradientButton(
                                key: const Key('overview_open_users'),
                                label: '进入用户管理',
                                icon: Icons.people_alt_rounded,
                                compact: true,
                                onPressed: () => app.selectTabById('users'),
                              ),
                              GradientButton(
                                key: const Key('overview_refresh_all'),
                                label: '刷新全部',
                                icon: Icons.sync_rounded,
                                compact: true,
                                accent: GColors.violet,
                                onPressed: () {
                                  app.refreshAll();
                                  app.toast('已触发全局刷新', kind: ToastKind.info);
                                },
                              ),
                            ],
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          const Icon(
                            Icons.hub_rounded,
                            size: 15,
                            color: GColors.amber,
                          ),
                          const SizedBox(width: 6),
                          const Text(
                            '主模型',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: GColors.muted,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Tooltip(
                              message: modelLabel,
                              child: Text(
                                modelLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 13,
                                  fontFamily: 'Consolas',
                                  fontWeight: FontWeight.w700,
                                  color: GColors.amber,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          PillBadge(
                            effort.isEmpty ? '推理强度 默认' : '推理强度 $effort',
                            color: GColors.amber,
                            dense: true,
                          ),
                          const SizedBox(width: 8),
                          if (_state['upstream'] is Map)
                            PillBadge(
                              'upstream ${asMap(_state['upstream'])['configured'] == true ? '已配置' : '未配置'}',
                              color: GColors.sky,
                              dense: true,
                            ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      LayoutBuilder(
                        builder: (context, c) {
                          final cols = c.maxWidth >= 720 ? 4 : 2;
                          final gap = 10.0;
                          final tileW = (c.maxWidth - gap * (cols - 1)) / cols;
                          final tiles = <Widget>[
                            _HeroMetric(
                              width: tileW,
                              label: '用户总数',
                              value: usersTotal,
                              icon: Icons.groups_rounded,
                              color: GColors.cyan,
                              hint: usersTotal == null ? '用户目录不可用' : '星图档案',
                            ),
                            _HeroMetric(
                              width: tileW,
                              label: '未读消息',
                              value: unread,
                              icon: Icons.mark_chat_unread_rounded,
                              color: GColors.pink,
                              hint: unread == null ? '用户目录不可用' : '待回应的关注',
                            ),
                            _HeroMetric(
                              width: tileW,
                              label: 'Outbox 待发',
                              value: pendingOutbox,
                              icon: Icons.outbox_rounded,
                              color: GColors.amber,
                              hint: '等待通道投递',
                            ),
                            _HeroMetric(
                              width: tileW,
                              label: '事件总数',
                              value: eventCount,
                              icon: Icons.bolt_rounded,
                              color: GColors.violet,
                              hint: '时间河脉冲',
                            ),
                          ];
                          return Wrap(
                            spacing: gap,
                            runSpacing: gap,
                            children: tiles,
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildServices(BuildContext context, AppController app) {
    final status = app.status;
    final stateInfo = asMap(status['state']);
    final ports = asMap(stateInfo['ports']);
    final hub = app.hubInfo;
    final phone = app.phoneInfo;
    final qq = app.qqInfo;
    final gateway = asMap(status['gateway']);
    final checking = app.statusLoading && status.isEmpty;
    bool? health(bool healthy) => checking ? null : healthy;
    final tiles = <Widget>[
      _ServiceTile(
        name: 'Galaxy Hub',
        caption: '星核中枢 · C++ 内核',
        icon: Icons.hub_rounded,
        color: GColors.cyan,
        healthy: status.isEmpty
            ? (checking ? null : false)
            : health(app.hubHealthy),
        version: asStr(hub['version'], '—'),
        detail: asStr(
          hub['url'],
          ports['hub'] != null ? '127.0.0.1:${ports['hub']}' : '—',
        ),
        extra: stateInfo['hub_pid'] != null
            ? 'PID ${stateInfo['hub_pid']}'
            : null,
      ),
      _ServiceTile(
        name: 'Phone Runtime',
        caption: '模拟手机与感知',
        icon: Icons.smartphone_rounded,
        color: GColors.mint,
        healthy: status.isEmpty
            ? (checking ? null : false)
            : health(app.phoneHealthy),
        version: asStr(phone['version'], '—'),
        detail: asStr(
          phone['url'],
          ports['phone'] != null ? '127.0.0.1:${ports['phone']}' : '—',
        ),
        extra: phone['phone_held'] == true ? '手机持有中' : '手机未持有',
      ),
      _ServiceTile(
        name: 'QQ Bridge',
        caption: 'OneBot 与 QQ 适配',
        icon: Icons.forum_rounded,
        color: GColors.sky,
        healthy: status.isEmpty
            ? (checking ? null : false)
            : health(app.qqHealthy),
        version: asStr(qq['version'], '—'),
        detail: asStr(
          qq['url'],
          ports['qq'] != null ? '127.0.0.1:${ports['qq']}' : '—',
        ),
        extra: stateInfo['qq_pid'] != null
            ? 'PID ${stateInfo['qq_pid']}'
            : null,
      ),
      _ServiceTile(
        name: 'Standalone Gateway',
        caption: '独立网关与本机代理',
        icon: Icons.router_rounded,
        color: GColors.violet,
        healthy: status.isEmpty ? (checking ? null : false) : !app.statusError,
        version: asStr(status['version'], '—'),
        detail:
            asStr(status['service'], 'galaxy-standalone') == 'galaxy-standalone'
            ? '127.0.0.1:${gateway['port'] ?? ports['gateway'] ?? 18096}'
            : '—',
        extra: gateway['pid'] != null
            ? 'PID ${gateway['pid']}'
            : (status['pid'] != null ? 'PID ${status['pid']}' : null),
      ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, c) {
            final cols = c.maxWidth >= 760 ? 4 : 2;
            final gap = 10.0;
            final tileW = (c.maxWidth - gap * (cols - 1)) / cols;
            return Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [
                for (final t in tiles) SizedBox(width: tileW, child: t),
              ],
            );
          },
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            const Icon(Icons.schedule_rounded, size: 13, color: GColors.muted),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                app.statusError
                    ? '网关状态检测失败：${app.statusErrorText.isEmpty ? '无法连接' : app.statusErrorText}'
                    : '健康轮询每 8 秒自动探测 · 最近检测 ${app.lastStatusAt == null ? '—' : _hms(app.lastStatusAt!)} · Hub ${asStr(hub['url'], '—')} · Phone ${asStr(phone['url'], '—')} · QQ ${asStr(qq['url'], '—')} · 网关 :${gateway['port'] ?? ports['gateway'] ?? '—'}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  color: app.statusError ? GColors.coral : GColors.muted,
                ),
              ),
            ),
            TextButton(
              onPressed: () => app.selectTabById('system'),
              style: TextButton.styleFrom(
                foregroundColor: GColors.coral,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text(
                '系统与事件 →',
                style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildPeople(BuildContext context, AppController app) {
    final users = _users;
    if (users == null) {
      return _Unavailable(
        message: '用户目录接口暂不可用，无法读取联系人与未读统计。',
        onRetry: () => _load(notify: true),
      );
    }
    final s = users.summary;
    final total = asInt(s['total'], users.total);
    final contacts = asInt(s['contacts']);
    final groupsQq = asInt(s['groups_qq']);
    final pinned = asInt(s['pinned']);
    final manual = asInt(s['manual_count']);
    final unread = asInt(s['unread_total']);
    final platforms = asMap(s['platforms']);
    final groups = users.groups.take(5).toList();
    final tags = users.tags.take(5).toList();
    final stats = <List<Object>>[
      ['总用户', total, Icons.people_alt_rounded, GColors.cyan],
      ['联系人', contacts, Icons.person_rounded, GColors.sky],
      ['QQ 群', groupsQq, Icons.forum_rounded, GColors.violet],
      ['收藏置顶', pinned, Icons.push_pin_rounded, GColors.amber],
      ['手动档案', manual, Icons.edit_note_rounded, GColors.mint],
      ['未读合计', unread, Icons.mark_chat_unread_rounded, GColors.pink],
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final stat in stats)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 11,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.035),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.075),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      stat[2] as IconData,
                      size: 14,
                      color: stat[3] as Color,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '${stat[0]}',
                      style: const TextStyle(
                        fontSize: 11,
                        color: GColors.muted,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '${stat[1]}',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w800,
                        color: stat[3] as Color,
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
        const SizedBox(height: 12),
        if (total == 0)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Text(
              '用户星图暂无联系人，可在用户管理中新建或同步 QQ 会话。',
              style: TextStyle(fontSize: 12, color: GColors.muted, height: 1.5),
            ),
          )
        else ...[
          if (groups.isNotEmpty) ...[
            const Text(
              '分组分布',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: GColors.textSoft,
              ),
            ),
            const SizedBox(height: 7),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final g in groups)
                  PillBadge(
                    '${g.name} · ${g.count}',
                    color: GColors.sky,
                    dense: true,
                  ),
              ],
            ),
            const SizedBox(height: 10),
          ],
          if (tags.isNotEmpty) ...[
            const Text(
              '高频标签',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: GColors.textSoft,
              ),
            ),
            const SizedBox(height: 7),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final t in tags)
                  PillBadge(
                    '#${t.name} · ${t.count}',
                    color: GColors.violet,
                    dense: true,
                  ),
              ],
            ),
            const SizedBox(height: 10),
          ],
          if (platforms.isNotEmpty)
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Text(
                  '来源平台',
                  style: TextStyle(fontSize: 11, color: GColors.muted),
                ),
                for (final e in platforms.entries)
                  PillBadge(
                    '${e.key} · ${e.value}',
                    color: GColors.muted,
                    dense: true,
                  ),
              ],
            ),
        ],
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: Text(
                total == 0
                    ? '等待第一位联系人进入星图'
                    : '共 ${users.items.length} 条档案已载入 · 关系与亲密度可在用户管理中维护',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11, color: GColors.muted),
              ),
            ),
            GradientButton(
              key: const Key('overview_people_open'),
              label: '打开用户星图',
              icon: Icons.arrow_forward_rounded,
              compact: true,
              accent: GColors.sky,
              onPressed: () => app.selectTabById('users'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildMind(BuildContext context, AppController app) {
    final mind = _mind;
    if (mind == null) {
      return _Unavailable(
        message: '心智状态接口暂不可用，无法读取能量与情绪分布。',
        onRetry: () => _load(notify: true),
      );
    }
    final st = mind.state;
    final bars = <_MindBarData>[
      _MindBarData('精力 energy', asDouble(st['energy']), GColors.amber),
      _MindBarData('专注 focus', asDouble(st['focus']), GColors.sky),
      _MindBarData(
        '烦躁 irritability',
        asDouble(st['irritability']),
        GColors.coral,
      ),
      _MindBarData(
        '醉意 intoxication',
        asDouble(st['intoxication']),
        GColors.pink,
      ),
      _MindBarData(
        '视界清晰 visual_clarity',
        asDouble(st['visual_clarity']),
        GColors.mint,
      ),
    ];
    final bandwidth = mind.bandwidth is num
        ? (mind.bandwidth as num).toDouble()
        : null;
    final worldNow = mind.worldNow.isNotEmpty
        ? mind.worldNow
        : asStr(mind.state['world_now']);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (mind.labels.isNotEmpty)
              for (final l in mind.labels)
                PillBadge(
                  l,
                  color: GColors.pink,
                  icon: Icons.mood_rounded,
                  dense: true,
                ),
            PillBadge(
              mind.enabled ? '心智系统启用' : '心智系统关闭',
              color: mind.enabled ? GColors.mint : GColors.muted,
              dense: true,
            ),
            if (bandwidth != null)
              PillBadge(
                '带宽 ${(bandwidth * 100).round()}%',
                color: GColors.violet,
                dense: true,
              ),
            if (worldNow.isNotEmpty)
              PillBadge('世界时间 $worldNow', color: GColors.sky, dense: true),
          ],
        ),
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (context, c) {
            final twoCols = c.maxWidth >= 620;
            final gap = 14.0;
            final itemW = twoCols ? (c.maxWidth - gap) / 2 : c.maxWidth;
            return Wrap(
              spacing: gap,
              runSpacing: 12,
              children: [
                for (final b in bars)
                  SizedBox(
                    width: itemW,
                    child: _MindBar(data: b),
                  ),
              ],
            );
          },
        ),
        if (mind.expression.isNotEmpty) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
            decoration: BoxDecoration(
              color: GColors.pink.withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: GColors.pink.withValues(alpha: 0.18)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(
                  Icons.record_voice_over_rounded,
                  size: 14,
                  color: GColors.pink,
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Tooltip(
                    message: mind.expression,
                    child: Text(
                      mind.expression,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: GColors.textSoft,
                        height: 1.45,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: Text(
                mind.vision['blur'] == true
                    ? '视界当前模糊：${asStr(mind.vision['cause'], '状态影响')}'
                    : '视界清晰，表达与空间配额正常；状态只影响表达与视野，不降低事实与安全底线。',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11, color: GColors.muted),
              ),
            ),
            GradientButton(
              key: const Key('overview_mind_open'),
              label: '人格与心智',
              icon: Icons.fingerprint_rounded,
              compact: true,
              accent: GColors.pink,
              onPressed: () => app.selectTabById('persona'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildQq(BuildContext context, AppController app) {
    final qqData = _qq;
    final qqInfo = app.qqInfo;
    final bridgeHealthy = app.qqHealthy;
    if (qqData == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              PillBadge(
                'QQ 桥接服务 ${bridgeHealthy ? '在线' : '离线'}',
                color: bridgeHealthy ? GColors.mint : GColors.coral,
                icon: Icons.circle,
                dense: true,
              ),
              if (qqInfo['version'] != null)
                PillBadge(
                  '版本 ${qqInfo['version']}',
                  color: GColors.sky,
                  dense: true,
                ),
            ],
          ),
          const SizedBox(height: 10),
          _Unavailable(
            message: 'QQ 桥接详细状态暂不可用（版本、NeroNet 与 OneBot 详情需桥接服务可达）。',
            onRetry: () => _load(notify: true),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerRight,
            child: GradientButton(
              label: '打开 QQ 桥接',
              icon: Icons.forum_rounded,
              compact: true,
              accent: GColors.sky,
              onPressed: () => app.selectTabById('qq'),
            ),
          ),
        ],
      );
    }
    final qq = asMap(qqData['qq']);
    final neronet = asMap(qqData['neronet']);
    final onebot = asMap(neronet['onebot_http']);
    final installed = asStr(qq['installed_version'] ?? qq['version'], '—');
    final latest = asStr(qq['latest_version'], '—');
    final qqUpdate = asBool(qq['update_available']);
    final latestDate = asStr(qq['latest_update_date']);
    final qqRunning = asBool(qq['running']);
    final neroInstalled = asStr(neronet['installed_version'], '—');
    final neroLatest = asStr(neronet['latest_version'], '—');
    final neroUpdate = asBool(neronet['update_available']);
    final bridgeRunning = asBool(neronet['bridge_running']);
    final onebotOnline = asBool(onebot['online']);
    final onebotConfigured = asBool(
      neronet['onebot_configured'] ?? onebot['configured'],
    );
    final onebotPort = asInt(
      onebot['http_port'],
      asInt(neronet['onebot_http_port'], 13010),
    );
    final onebotCode = asStr(onebot['code']);
    final webuiPort = asInt(neronet['webui_port'], 15099);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _QqFact(
              icon: Icons.desktop_windows_rounded,
              label: 'QQ 客户端',
              value: qqUpdate ? '$installed → $latest' : installed,
              color: qqUpdate ? GColors.amber : GColors.mint,
              badge: qqUpdate
                  ? '可更新${latestDate.isEmpty ? '' : ' · $latestDate'}'
                  : '已是最新',
              badgeColor: qqUpdate ? GColors.amber : GColors.mint,
            ),
            _QqFact(
              icon: Icons.lan_rounded,
              label: 'NeroNet',
              value: neroInstalled,
              color: neroUpdate ? GColors.amber : GColors.mint,
              badge: neroUpdate ? '可更新 → $neroLatest' : '已是最新',
              badgeColor: neroUpdate ? GColors.amber : GColors.mint,
            ),
            _QqFact(
              icon: Icons.cable_rounded,
              label: 'OneBot HTTP',
              value: onebotOnline ? '在线 :$onebotPort' : '未连接 :$onebotPort',
              color: onebotOnline ? GColors.mint : GColors.amber,
              badge: onebotOnline
                  ? '可收发消息'
                  : (onebotConfigured ? '等待连接' : '未配置 Token'),
              badgeColor: onebotOnline ? GColors.mint : GColors.amber,
            ),
            _QqFact(
              icon: Icons.play_circle_outline_rounded,
              label: '桥接进程',
              value: bridgeRunning ? 'NeroNet 运行中' : 'NeroNet 未运行',
              color: bridgeRunning ? GColors.mint : GColors.muted,
              badge: qqRunning ? 'QQ 进程在线' : 'QQ 进程未检测到',
              badgeColor: qqRunning ? GColors.sky : GColors.muted,
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: Text(
                onebotCode.isNotEmpty && !onebotOnline
                    ? 'OneBot 状态码：$onebotCode · WebUI 端口 $webuiPort · QQ 通道在桥接 OneBot 在线时投递'
                    : 'WebUI 端口 $webuiPort · QQ 通道由桥接 OneBot 在线时投递，离线时进入 Outbox 待人工处理',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11, color: GColors.muted),
              ),
            ),
            GradientButton(
              key: const Key('overview_qq_open'),
              label: '打开 QQ 桥接',
              icon: Icons.forum_rounded,
              compact: true,
              accent: GColors.sky,
              onPressed: () => app.selectTabById('qq'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildModels(BuildContext context, AppController app) {
    final bundle = _models;
    if (bundle == null) {
      return _Unavailable(
        message: '模型路由接口暂不可用，无法读取主模型与代理分配。',
        onRetry: () => _load(notify: true),
      );
    }
    final assignments = bundle.assignments;
    final main = asMap(assignments['main']);
    final agents = asMap(assignments['agents']);
    final bridge = asMap(assignments['bridge']);
    final provider = asStr(main['provider']);
    final model = asStr(main['model']);
    final routeKey = asStr(
      main['key'],
      model.isEmpty ? '' : (provider.isEmpty ? model : '$provider::$model'),
    );
    final effort = asStr(main['reasoning_effort']);
    final mode = asStr(main['mode'], 'auto');
    final providers = bundle.providers;
    final modelCount = providers.fold<int>(
      0,
      (sum, p) => sum + asMapList(p['models']).length,
    );
    final totalAgents = bundle.agentNames.isEmpty
        ? agents.length
        : bundle.agentNames.length;
    final assignedAgents = agents.values
        .where((v) => asStr(asMap(v)['model']).isNotEmpty)
        .length;
    final bridgeEnabled = asBool(bridge['enabled']);
    final bridgeBase = asStr(bridge['base_url']);
    final upstream = asMap(_state['upstream']);
    final upstreamConfigured = asBool(upstream['configured']);
    final upstreamModel = asStr(upstream['model']);
    final modelsAvailable = _state['counts'] != null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 10,
          runSpacing: 10,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                gradient: LinearGradient(
                  colors: [
                    GColors.amber.withValues(alpha: 0.16),
                    GColors.amber.withValues(alpha: 0.04),
                  ],
                ),
                border: Border.all(
                  color: GColors.amber.withValues(alpha: 0.32),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.auto_awesome_rounded,
                    size: 15,
                    color: GColors.amber,
                  ),
                  const SizedBox(width: 7),
                  Flexible(
                    child: Tooltip(
                      message: routeKey.isEmpty ? '未配置主模型' : routeKey,
                      child: Text(
                        routeKey.isEmpty ? '未配置主模型' : routeKey,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontFamily: 'Consolas',
                          fontWeight: FontWeight.w700,
                          color: GColors.amber,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  PillBadge(
                    '主模型 · mode=$mode',
                    color: GColors.amber,
                    dense: true,
                  ),
                  const SizedBox(width: 6),
                  PillBadge(
                    effort.isEmpty ? 'effort 默认' : 'effort $effort',
                    color: GColors.amber,
                    dense: true,
                  ),
                ],
              ),
            ),
            PillBadge(
              'Provider ${providers.length} 个',
              color: GColors.cyan,
              icon: Icons.dns_rounded,
              dense: true,
            ),
            PillBadge(
              '模型 $modelCount 个',
              color: GColors.sky,
              icon: Icons.view_in_ar_rounded,
              dense: true,
            ),
            PillBadge(
              '代理 $assignedAgents / $totalAgents 已分配',
              color: assignedAgents > 0 ? GColors.violet : GColors.muted,
              icon: Icons.smart_toy_rounded,
              dense: true,
            ),
          ],
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.03),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: Colors.white.withValues(alpha: 0.07)),
          ),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _FlowNode(
                label: '直连 Provider',
                detail: '${providers.length} 个目录',
                color: GColors.cyan,
                active: true,
                icon: Icons.dns_rounded,
              ),
              const Icon(
                Icons.arrow_forward_rounded,
                size: 14,
                color: GColors.muted,
              ),
              _FlowNode(
                label: 'upstream',
                detail: upstreamConfigured
                    ? (upstreamModel.isEmpty ? '已配置' : upstreamModel)
                    : '未配置',
                color: GColors.sky,
                active: upstreamConfigured,
                icon: Icons.cloud_rounded,
              ),
              const Icon(
                Icons.arrow_forward_rounded,
                size: 14,
                color: GColors.muted,
              ),
              _FlowNode(
                label: 'Bridge 桥接',
                detail: bridgeEnabled
                    ? (bridgeBase.isEmpty ? '已启用' : bridgeBase)
                    : '默认关闭',
                color: GColors.violet,
                active: bridgeEnabled,
                icon: Icons.device_hub_rounded,
              ),
              if (!modelsAvailable)
                const Tooltip(
                  message: '状态接口未返回 upstream 信息',
                  child: Icon(
                    Icons.info_outline_rounded,
                    size: 14,
                    color: GColors.muted,
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            for (final p in providers.take(4))
              PillBadge(
                '${asStr(p['id'], '?')} · ${asMapList(p['models']).length} 模型${asBool(p['api_key_configured']) ? ' · Key 已配置' : ' · Key 未配置'}',
                color: asBool(p['api_key_configured'])
                    ? GColors.mint
                    : GColors.amber,
                dense: true,
              ),
            if (providers.isEmpty)
              const Text(
                '尚未配置 Provider，请前往模型与代理添加直连目录。',
                style: TextStyle(fontSize: 11.5, color: GColors.amber),
              ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: Text(
                '路由优先级：直连 Provider 优先 → upstream → Bridge（旧 DSH 桥，默认关闭）；未显式分配的代理使用内置规则回退。',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11, color: GColors.muted),
              ),
            ),
            GradientButton(
              key: const Key('overview_models_open'),
              label: '打开模型路由',
              icon: Icons.hub_rounded,
              compact: true,
              accent: GColors.amber,
              onPressed: () => app.selectTabById('models'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildEvents(BuildContext context, AppController app) {
    final events = _events;
    if (events == null) {
      return _Unavailable(
        message: '事件流接口暂不可用，无法读取最近事件。',
        onRetry: () => _load(notify: true),
      );
    }
    final recent = events.take(6).toList();
    final total = asInt(asMap(_state['counts'])['events'], events.length);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (recent.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 14),
            child: Column(
              children: [
                Icon(Icons.bolt_rounded, size: 30, color: GColors.muted),
                SizedBox(height: 8),
                Text(
                  '暂无事件',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: GColors.text,
                  ),
                ),
                SizedBox(height: 4),
                Text(
                  '系统运行、对话与手机动作产生的脉冲会实时记录在这里。',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: GColors.muted,
                    height: 1.5,
                  ),
                ),
              ],
            ),
          )
        else
          for (var i = 0; i < recent.length; i++)
            _EventRow(
              event: recent[i],
              isLast: i == recent.length - 1,
              onTap: () => app.selectTabById('system'),
            ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: Text(
                recent.isEmpty
                    ? '事件总数 $total'
                    : '展示最近 ${recent.length} 条 / 共 $total 条事件 · 点击任一条进入系统事件流',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11, color: GColors.muted),
              ),
            ),
            GradientButton(
              key: const Key('overview_events_open'),
              label: '系统事件',
              icon: Icons.bolt_rounded,
              compact: true,
              accent: GColors.violet,
              onPressed: () => app.selectTabById('system'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildQuick(BuildContext context, AppController app) {
    const items = <List<Object>>[
      [
        'users',
        '用户管理',
        'People & Relations',
        Icons.people_alt_rounded,
        GColors.cyan,
      ],
      [
        'memory',
        '记忆与知识',
        'Memory & Knowledge',
        Icons.auto_awesome_mosaic_rounded,
        GColors.violet,
      ],
      [
        'persona',
        '人格与心智',
        'Persona & Mind',
        Icons.fingerprint_rounded,
        GColors.pink,
      ],
      [
        'world',
        '世界与手机',
        'World & Phone',
        Icons.smartphone_rounded,
        GColors.mint,
      ],
      ['qq', 'QQ 桥接', 'QQ Bridge', Icons.forum_rounded, GColors.sky],
      ['models', '模型与代理', 'Models & Agents', Icons.hub_rounded, GColors.amber],
      [
        'system',
        '系统与事件',
        'System & Events',
        Icons.monitor_heart_rounded,
        GColors.coral,
      ],
    ];
    return LayoutBuilder(
      builder: (context, c) {
        final cols = c.maxWidth >= 980 ? 4 : (c.maxWidth >= 640 ? 3 : 2);
        final gap = 10.0;
        final tileW = (c.maxWidth - gap * (cols - 1)) / cols;
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children: [
            for (final it in items)
              SizedBox(
                width: tileW,
                child: _QuickTile(
                  key: Key('overview_quick_${it[0]}'),
                  title: it[1] as String,
                  caption: it[2] as String,
                  icon: it[3] as IconData,
                  color: it[4] as Color,
                  onTap: () => app.selectTabById(it[0] as String),
                ),
              ),
          ],
        );
      },
    );
  }

  // ------------------------------------------------------------------ metadata
  static _CardMeta _metaFor(String id) {
    switch (id) {
      case 'hero':
        return const _CardMeta(
          id: 'hero',
          title: '星核中枢',
          subtitle: 'STAR CORE · 问候、人格与关键指标',
          icon: Icons.auto_awesome_rounded,
          accent: GColors.cyan,
        );
      case 'services':
        return const _CardMeta(
          id: 'services',
          title: '服务健康',
          subtitle: 'SERVICES · Hub / Phone / QQ / Gateway',
          icon: Icons.monitor_heart_rounded,
          accent: GColors.mint,
        );
      case 'people':
        return const _CardMeta(
          id: 'people',
          title: '用户与关系',
          subtitle: 'PEOPLE · 联系人星图与未读关注',
          icon: Icons.people_alt_rounded,
          accent: GColors.sky,
        );
      case 'mind':
        return const _CardMeta(
          id: 'mind',
          title: '心智能量',
          subtitle: 'MIND · 精力、情绪与视界',
          icon: Icons.fingerprint_rounded,
          accent: GColors.pink,
        );
      case 'qq':
        return const _CardMeta(
          id: 'qq',
          title: 'QQ 桥接',
          subtitle: 'QQ BRIDGE · 版本、NeroNet 与 OneBot',
          icon: Icons.forum_rounded,
          accent: GColors.sky,
        );
      case 'models':
        return const _CardMeta(
          id: 'models',
          title: '模型路由',
          subtitle: 'MODELS · 主模型、Provider 与代理分配',
          icon: Icons.hub_rounded,
          accent: GColors.amber,
        );
      case 'events':
        return const _CardMeta(
          id: 'events',
          title: '最近事件',
          subtitle: 'EVENTS · 系统脉冲时间线',
          icon: Icons.bolt_rounded,
          accent: GColors.violet,
        );
      case 'quick':
        return const _CardMeta(
          id: 'quick',
          title: '快捷入口',
          subtitle: 'QUICK ACCESS · 常用视图直达',
          icon: Icons.grid_view_rounded,
          accent: GColors.cyan,
        );
      default:
        return const _CardMeta(
          id: 'unknown',
          title: '卡片',
          subtitle: '',
          icon: Icons.widgets_rounded,
          accent: GColors.cyan,
        );
    }
  }
}

String _hms(DateTime t) =>
    '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}';

String _payloadSummary(Map<String, dynamic> payload) {
  if (payload.isEmpty) return '（空载荷）';
  final parts = <String>[];
  for (final e in payload.entries) {
    if (parts.length >= 4) break;
    final v = e.value;
    if (v == null) continue;
    if (v is Map || v is List) {
      final s = jsonEncode(v);
      parts.add('${e.key}=${s.length > 28 ? '${s.substring(0, 28)}…' : s}');
    } else {
      final s = v.toString();
      parts.add('${e.key}=${s.length > 34 ? '${s.substring(0, 34)}…' : s}');
    }
  }
  return parts.isEmpty ? '（空载荷）' : parts.join(' · ');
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

// ---------------------------------------------------------------------------
// Local widgets
// ---------------------------------------------------------------------------

class _CardMeta {
  final String id;
  final String title;
  final String subtitle;
  final IconData icon;
  final Color accent;

  const _CardMeta({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.accent,
  });
}

class _DashCard extends StatefulWidget {
  final _CardMeta meta;
  final Key dragHandleKey;
  final int dragIndex;
  final Widget child;

  const _DashCard({
    required this.meta,
    required this.dragHandleKey,
    required this.dragIndex,
    required this.child,
  });

  @override
  State<_DashCard> createState() => _DashCardState();
}

class _DashCardState extends State<_DashCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final a = widget.meta.accent;
    if (kDesktopMinimal) {
      return MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            color: _hover ? const Color(0xFF17191D) : const Color(0xFF131519),
            border: Border.all(color: Colors.white.withValues(alpha: _hover ? 0.12 : 0.065)),
            boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: _hover ? 0.38 : 0.28), blurRadius: _hover ? 30 : 24, offset: Offset(0, _hover ? 14 : 10))],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 13, 12, 10),
                child: Row(
                  children: [
                    Icon(widget.meta.icon, size: 16, color: const Color(0xFFA9A8A1)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(widget.meta.title, style: const TextStyle(fontSize: 14.2, fontWeight: FontWeight.w600, color: GColors.text, letterSpacing: 0.1)),
                          const SizedBox(height: 1),
                          Text(widget.meta.subtitle, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 10.4, color: GColors.muted, letterSpacing: 0.1)),
                        ],
                      ),
                    ),
                    Tooltip(
                      message: '按住拖动调整卡片顺序',
                      child: ReorderableDragStartListener(
                        index: widget.dragIndex,
                        child: MouseRegion(
                          cursor: SystemMouseCursors.grab,
                          child: AnimatedContainer(
                            key: widget.dragHandleKey,
                            duration: const Duration(milliseconds: 180),
                            padding: const EdgeInsets.all(6),
                            decoration: BoxDecoration(
                              color: _hover ? Colors.white.withValues(alpha: 0.05) : Colors.transparent,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Icon(Icons.drag_indicator_rounded, size: 16, color: _hover ? GColors.textSoft : const Color(0xFF66655F)),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1, thickness: 1, color: Color(0x12FFFFFF)),
              Padding(padding: const EdgeInsets.fromLTRB(18, 14, 18, 16), child: widget.child),
            ],
          ),
        ),
      );
    }
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(22),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              _hover
                  ? Colors.white.withValues(alpha: 0.078)
                  : Colors.white.withValues(alpha: 0.05),
              const Color(0xAA0F1830),
            ],
          ),
          border: Border.all(
            color: _hover
                ? a.withValues(alpha: 0.42)
                : Colors.white.withValues(alpha: 0.085),
          ),
          boxShadow: [
            BoxShadow(
              color: a.withValues(alpha: _hover ? 0.17 : 0.045),
              blurRadius: _hover ? 30 : 16,
              offset: const Offset(0, 8),
            ),
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.26),
              blurRadius: 24,
              offset: const Offset(0, 12),
            ),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 13, 12, 10),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(7),
                    decoration: BoxDecoration(
                      color: a.withValues(alpha: 0.13),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: a.withValues(alpha: 0.28)),
                    ),
                    child: Icon(widget.meta.icon, size: 16, color: a),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.meta.title,
                          style: const TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                            color: GColors.text,
                          ),
                        ),
                        const SizedBox(height: 1),
                        Text(
                          widget.meta.subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 10.5,
                            color: GColors.muted,
                            letterSpacing: 0.3,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Tooltip(
                    message: '按住拖动调整卡片顺序',
                    child: ReorderableDragStartListener(
                      index: widget.dragIndex,
                      child: MouseRegion(
                        cursor: SystemMouseCursors.grab,
                        child: Container(
                          key: widget.dragHandleKey,
                          padding: const EdgeInsets.all(7),
                          decoration: BoxDecoration(
                            color: _hover
                                ? a.withValues(alpha: 0.14)
                                : Colors.white.withValues(alpha: 0.04),
                            borderRadius: BorderRadius.circular(9),
                            border: Border.all(
                              color: _hover
                                  ? a.withValues(alpha: 0.35)
                                  : Colors.white.withValues(alpha: 0.08),
                            ),
                          ),
                          child: Icon(
                            Icons.drag_indicator_rounded,
                            size: 17,
                            color: _hover ? a : GColors.muted,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Divider(
              height: 1,
              thickness: 1,
              color: Colors.white.withValues(alpha: 0.06),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 16),
              child: widget.child,
            ),
          ],
        ),
      ),
    );
  }
}

class _PulseDot extends StatefulWidget {
  final Color color;
  const _PulseDot({required this.color});

  @override
  State<_PulseDot> createState() => _PulseDotState();
}

class _PulseDotState extends State<_PulseDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    )..repeat();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (context, _) {
        final t = _ctrl.value;
        return SizedBox(
          width: 14,
          height: 14,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Container(
                width: 6 + 8 * t,
                height: 6 + 8 * t,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: widget.color.withValues(alpha: (1 - t) * 0.4),
                ),
              ),
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: widget.color,
                  boxShadow: [
                    BoxShadow(
                      color: widget.color.withValues(alpha: 0.7),
                      blurRadius: 8,
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _HeroMetric extends StatelessWidget {
  final double width;
  final String label;
  final int? value;
  final IconData icon;
  final Color color;
  final String hint;

  const _HeroMetric({
    required this.width,
    required this.label,
    required this.value,
    required this.icon,
    required this.color,
    required this.hint,
  });

  @override
  Widget build(BuildContext context) {
    if (kDesktopMinimal) {
      return Container(
        width: width,
        padding: const EdgeInsets.fromLTRB(13, 11, 13, 11),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          color: const Color(0xFF15171B),
          border: Border.all(color: const Color(0x12FFFFFF)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, size: 13, color: Color.lerp(color, GColors.textSoft, 0.45)),
                const Spacer(),
              ],
            ),
            const SizedBox(height: 8),
            if (value == null)
              const Text('—', style: TextStyle(fontSize: 27, fontWeight: FontWeight.w700, color: GColors.muted, height: 1.05))
            else
              TweenAnimationBuilder<double>(
                tween: Tween<double>(begin: 0, end: value!.toDouble()),
                duration: const Duration(milliseconds: 900),
                curve: Curves.easeOutCubic,
                builder: (context, v, _) => Text('${v.round()}',
                    style: const TextStyle(fontSize: 27, fontWeight: FontWeight.w700, color: GColors.text, height: 1.05, fontFeatures: [FontFeature.tabularFigures()])),
              ),
            const SizedBox(height: 5),
            Text(label, style: const TextStyle(fontSize: 11.4, fontWeight: FontWeight.w500, color: GColors.textSoft)),
            const SizedBox(height: 1),
            Text(hint, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 9.5, color: GColors.muted)),
          ],
        ),
      );
    }
    return Container(
      width: width,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        color: Colors.black.withValues(alpha: 0.22),
        border: Border.all(color: color.withValues(alpha: 0.22)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 14, color: color),
              const SizedBox(width: 3),
              const Spacer(),
              Container(
                width: 5,
                height: 5,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: color.withValues(alpha: 0.8),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          if (value == null)
            Text(
              '—',
              style: TextStyle(
                fontSize: 26,
                fontWeight: FontWeight.w800,
                color: color.withValues(alpha: 0.6),
                height: 1.05,
              ),
            )
          else
            TweenAnimationBuilder<double>(
              tween: Tween<double>(begin: 0, end: value!.toDouble()),
              duration: const Duration(milliseconds: 900),
              curve: Curves.easeOutCubic,
              builder: (context, v, _) => Text(
                '${v.round()}',
                style: TextStyle(
                  fontSize: 26,
                  fontWeight: FontWeight.w800,
                  color: color,
                  height: 1.05,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          const SizedBox(height: 4),
          Text(
            label,
            style: const TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: GColors.textSoft,
            ),
          ),
          const SizedBox(height: 1),
          Text(
            hint,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 9.5, color: GColors.muted),
          ),
        ],
      ),
    );
  }
}

class _ServiceTile extends StatelessWidget {
  final String name;
  final String caption;
  final IconData icon;
  final Color color;
  final bool? healthy;
  final String version;
  final String detail;
  final String? extra;

  const _ServiceTile({
    required this.name,
    required this.caption,
    required this.icon,
    required this.color,
    required this.healthy,
    required this.version,
    required this.detail,
    this.extra,
  });

  @override
  Widget build(BuildContext context) {
    final online = healthy == true;
    final checking = healthy == null;
    final statusColor = checking
        ? GColors.amber
        : (online ? GColors.mint : GColors.coral);
    final statusText = checking ? '检测中' : (online ? '在线' : '离线');
    if (kDesktopMinimal) {
      return Container(
        padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          color: const Color(0xFF15171B),
          border: Border.all(color: const Color(0x12FFFFFF)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, size: 14.5, color: Color.lerp(color, GColors.textSoft, 0.4)),
                const SizedBox(width: 7),
                Expanded(child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12.3, fontWeight: FontWeight.w600, color: GColors.text))),
                Container(
                  width: 5,
                  height: 5,
                  decoration: BoxDecoration(shape: BoxShape.circle, color: statusColor),
                ),
                const SizedBox(width: 4),
                Text(statusText, style: TextStyle(fontSize: 9.8, fontWeight: FontWeight.w500, color: statusColor)),
              ],
            ),
            const SizedBox(height: 8),
            Text(caption, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 10, color: GColors.muted)),
            const SizedBox(height: 3),
            Row(
              children: [
                Text('v$version', style: const TextStyle(fontSize: 10.2, color: GColors.textSoft, fontWeight: FontWeight.w600, fontFamily: 'Consolas')),
                const SizedBox(width: 6),
                Expanded(child: Text(detail, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 9.8, color: GColors.muted, fontFamily: 'Consolas'))),
              ],
            ),
            if (extra != null) ...[
              const SizedBox(height: 3),
              Text(extra!, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 9.4, color: GColors.muted)),
            ],
          ],
        ),
      );
    }
    return Container(
      padding: const EdgeInsets.fromLTRB(11, 10, 11, 10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            color.withValues(alpha: 0.11),
            Colors.white.withValues(alpha: 0.025),
          ],
        ),
        border: Border.all(color: color.withValues(alpha: 0.22)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Icon(icon, size: 15, color: color),
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: GColors.text,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                decoration: BoxDecoration(
                  color: statusColor.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                    color: statusColor.withValues(alpha: 0.32),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 5,
                      height: 5,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: statusColor,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      statusText,
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: statusColor,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            caption,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 10, color: GColors.muted),
          ),
          const SizedBox(height: 3),
          Row(
            children: [
              Text(
                'v$version',
                style: const TextStyle(
                  fontSize: 10.5,
                  color: GColors.textSoft,
                  fontWeight: FontWeight.w600,
                  fontFamily: 'Consolas',
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  detail,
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
          if (extra != null) ...[
            const SizedBox(height: 3),
            Text(
              extra!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 9.5, color: GColors.muted),
            ),
          ],
        ],
      ),
    );
  }
}

class _QqFact extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;
  final Color color;
  final String badge;
  final Color badgeColor;

  const _QqFact({
    required this.icon,
    required this.label,
    required this.value,
    required this.color,
    required this.badge,
    required this.badgeColor,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(minWidth: 190),
      padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(13),
        color: Colors.white.withValues(alpha: 0.032),
        border: Border.all(color: color.withValues(alpha: 0.24)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 13, color: color),
              const SizedBox(width: 5),
              Text(
                label,
                style: const TextStyle(
                  fontSize: 10.5,
                  color: GColors.muted,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            value,
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w800,
              color: color,
              fontFamily: 'Consolas',
            ),
          ),
          const SizedBox(height: 4),
          PillBadge(badge, color: badgeColor, dense: true),
        ],
      ),
    );
  }
}

class _FlowNode extends StatelessWidget {
  final String label;
  final String detail;
  final Color color;
  final bool active;
  final IconData icon;

  const _FlowNode({
    required this.label,
    required this.detail,
    required this.color,
    required this.active,
    required this.icon,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: active ? 0.12 : 0.04),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: color.withValues(alpha: active ? 0.34 : 0.14),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: active ? color : GColors.muted),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              color: active ? GColors.text : GColors.muted,
            ),
          ),
          const SizedBox(width: 5),
          Text(
            detail,
            style: TextStyle(
              fontSize: 10.5,
              color: active ? color : GColors.muted,
              fontFamily: 'Consolas',
            ),
          ),
        ],
      ),
    );
  }
}

class _MindBarData {
  final String label;
  final double value;
  final Color color;

  const _MindBarData(this.label, this.value, this.color);
}

class _MindBar extends StatelessWidget {
  final _MindBarData data;
  const _MindBar({required this.data});

  @override
  Widget build(BuildContext context) {
    final pct = (data.value / 100).clamp(0.0, 1.0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                data.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 11.5,
                  color: GColors.textSoft,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            Text(
              '${data.value.round()}',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w800,
                color: data.color,
                fontFamily: 'Consolas',
              ),
            ),
            const Text(
              ' / 100',
              style: TextStyle(fontSize: 9.5, color: GColors.muted),
            ),
          ],
        ),
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: Container(
            height: 8,
            color: Colors.white.withValues(alpha: 0.06),
            child: LayoutBuilder(
              builder: (context, c) => TweenAnimationBuilder<double>(
                tween: Tween<double>(begin: 0, end: pct),
                duration: const Duration(milliseconds: 800),
                curve: Curves.easeOutCubic,
                builder: (context, v, _) => Align(
                  alignment: Alignment.centerLeft,
                  child: Container(
                    width: c.maxWidth * v,
                    height: 8,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(6),
                      gradient: LinearGradient(
                        colors: [
                          data.color.withValues(alpha: 0.55),
                          data.color,
                        ],
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: data.color.withValues(alpha: 0.35),
                          blurRadius: 6,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _EventRow extends StatelessWidget {
  final Map<String, dynamic> event;
  final bool isLast;
  final VoidCallback onTap;

  const _EventRow({
    required this.event,
    required this.isLast,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final topic = asStr(event['topic'], 'event');
    final producer = asStr(event['producer']);
    final thread = asStr(event['thread_id']);
    final at = _relativeTime(
      asStr(event['occurred_at'] ?? event['known_at'] ?? event['created_at']),
    );
    final payload = asMap(event['payload']);
    final color = _topicColor(topic);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: 20,
                child: Column(
                  children: [
                    const SizedBox(height: 4),
                    Container(
                      width: 9,
                      height: 9,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: color,
                        boxShadow: [
                          BoxShadow(
                            color: color.withValues(alpha: 0.55),
                            blurRadius: 7,
                          ),
                        ],
                      ),
                    ),
                    if (!isLast)
                      Expanded(
                        child: Container(
                          width: 1.5,
                          margin: const EdgeInsets.symmetric(vertical: 3),
                          color: color.withValues(alpha: 0.22),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Padding(
                  padding: EdgeInsets.only(bottom: isLast ? 2 : 11),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          PillBadge(topic, color: color, dense: true),
                          const SizedBox(width: 6),
                          if (producer.isNotEmpty)
                            Flexible(
                              child: Text(
                                'by $producer',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 10,
                                  color: GColors.muted,
                                ),
                              ),
                            ),
                          if (thread.isNotEmpty) ...[
                            const SizedBox(width: 6),
                            Text(
                              thread.length > 12
                                  ? '${thread.substring(0, 12)}…'
                                  : thread,
                              style: const TextStyle(
                                fontSize: 9.5,
                                color: GColors.muted,
                                fontFamily: 'Consolas',
                              ),
                            ),
                          ],
                          const Spacer(),
                          Text(
                            at,
                            style: const TextStyle(
                              fontSize: 10,
                              color: GColors.muted,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        _payloadSummary(payload),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: GColors.textSoft,
                          fontFamily: 'Consolas',
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _QuickTile extends StatefulWidget {
  final String title;
  final String caption;
  final IconData icon;
  final Color color;
  final VoidCallback onTap;

  const _QuickTile({
    super.key,
    required this.title,
    required this.caption,
    required this.icon,
    required this.color,
    required this.onTap,
  });

  @override
  State<_QuickTile> createState() => _QuickTileState();
}

class _QuickTileState extends State<_QuickTile> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final a = widget.color;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.fromLTRB(11, 10, 10, 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                a.withValues(alpha: _hover ? 0.2 : 0.1),
                Colors.white.withValues(alpha: _hover ? 0.05 : 0.025),
              ],
            ),
            border: Border.all(
              color: a.withValues(alpha: _hover ? 0.55 : 0.22),
            ),
            boxShadow: _hover
                ? [
                    BoxShadow(
                      color: a.withValues(alpha: 0.25),
                      blurRadius: 18,
                      offset: const Offset(0, 6),
                    ),
                  ]
                : null,
          ),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(
                  color: a.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: a.withValues(alpha: 0.3)),
                ),
                child: Icon(widget.icon, size: 17, color: a),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: GColors.text,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      widget.caption,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 9, color: GColors.muted),
                    ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                size: 17,
                color: _hover ? a : GColors.muted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Unavailable extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;

  const _Unavailable({required this.message, required this.onRetry});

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
