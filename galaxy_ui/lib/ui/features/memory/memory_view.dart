import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/domain/models/galaxy_snapshots.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/effects/glass_card.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/dialogs.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';
import 'package:galaxy_ui/ui/features/memory/memory_kb.dart';
import 'package:galaxy_ui/ui/features/memory/memory_kit.dart';
import 'package:galaxy_ui/ui/features/memory/memory_l4.dart';

/// Memory & Knowledge view: L1–L4 tiers, memory search/forget, KB cards and L4 core.
class MemoryView extends StatefulWidget {
  const MemoryView({super.key});

  @override
  State<MemoryView> createState() => _MemoryViewState();
}

class _MemoryViewState extends State<MemoryView> {
  static const List<TabSpec> _tabs = [
    TabSpec('layers', '记忆分层', Icons.layers_rounded),
    TabSpec('search', '记忆检索', Icons.manage_search_rounded),
    TabSpec('kb', '知识库', Icons.auto_stories_rounded),
    TabSpec('l4', 'L4 核心', Icons.diamond_rounded),
    TabSpec('audit', '变更审计', Icons.policy_rounded),
  ];

  final TextEditingController _searchCtrl = TextEditingController();
  int _tab = 0;
  int _lastTick = -1;
  bool _initialized = false;
  bool _loading = true;
  bool _refreshing = false;
  String? _error;
  MemoryBundle? _bundle;
  List<Map<String, dynamic>> _allMemories = const [];
  String _query = '';
  String _kindFilter = 'all';
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _load();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.of(context);
    if (!_initialized) {
      _initialized = true;
      _lastTick = app.refreshTick;
    } else if (app.refreshTick != _lastTick) {
      _lastTick = app.refreshTick;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _load();
      });
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _load({bool manual = false}) async {
    final app = AppScope.of(context, listen: false);
    final seq = ++_loadSeq;
    if (mounted) {
      setState(() {
        if (_bundle == null) {
          _loading = true;
          _error = null;
        } else {
          _refreshing = true;
        }
      });
    }
    try {
      final results = await Future.wait<dynamic>([
        app.repo.fetchMemoryBundle(query: _query, limit: 40),
        app.repo.api.getMap('hub', '/api/memory', query: {'limit': '100'}),
      ]);
      if (!mounted || seq != _loadSeq) return;
      final bundle = results[0] as MemoryBundle;
      final allRaw = results[1] as Map<String, dynamic>;
      setState(() {
        _bundle = bundle;
        _allMemories = asMapList(allRaw['items']);
        _loading = false;
        _refreshing = false;
        _error = null;
      });
      if (manual) app.toast('已刷新记忆与知识数据', kind: ToastKind.success);
    } catch (e) {
      if (!mounted || seq != _loadSeq) return;
      final msg = e.toString();
      setState(() {
        _loading = false;
        _refreshing = false;
        if (_bundle == null) _error = msg;
      });
      app.toast('加载记忆与知识失败：$msg', kind: ToastKind.error);
    }
  }

  Future<void> _runSearch() async {
    final q = _searchCtrl.text.trim();
    setState(() {
      _query = q;
      _kindFilter = 'all';
      _tab = 1;
    });
    await _load();
  }

  Future<void> _clearSearch() async {
    _searchCtrl.clear();
    setState(() {
      _query = '';
      _kindFilter = 'all';
    });
    await _load();
  }

  Future<void> _openAddMemory() async {
    final saved = await showDialog<bool>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.62),
      builder: (_) => const _MemoryAddDialog(),
    );
    if (!mounted || saved != true) return;
    _searchCtrl.clear();
    setState(() {
      _query = '';
      _kindFilter = 'all';
      _tab = 1;
    });
    await _load();
  }

  Future<void> _forgetMemory(Map<String, dynamic> item) async {
    final id = asStr(item['id']);
    if (id.isEmpty) return;
    final gist = asStr(item['gist'], '未命名记忆');
    final ok = await showGalaxyConfirm(
      context,
      title: '遗忘这条记忆？',
      message: '将把「$gist」标记为已遗忘（tombstone），并从后续检索中移除；该操作会写入事件与审计记录，界面内不可撤销。',
      confirmLabel: '确认遗忘',
      danger: true,
      icon: Icons.delete_sweep_rounded,
    );
    if (ok != true || !mounted) return;
    final app = AppScope.of(context, listen: false);
    try {
      final res = await app.repo.forgetMemory(id);
      if (!mounted) return;
      if (!asBool(res['ok'], true)) {
        app.toast(
          '遗忘失败：${asStr(res['error'], '服务端拒绝')}',
          kind: ToastKind.error,
        );
        return;
      }
      app.toast('已遗忘该记忆', kind: ToastKind.success);
      await _load();
    } catch (e) {
      if (!mounted) return;
      app.toast('遗忘失败：$e', kind: ToastKind.error);
    }
  }

  Map<String, int> _metrics(MemoryBundle? b) {
    if (b == null) {
      return const {
        'l1': 0,
        'l2': 0,
        'l3': 0,
        'l4': 0,
        'kb': 0,
        'l1Total': 0,
        'l1Evicted': 0,
        'l2Staging': 0,
        'l3Staging': 0,
        'kbTotal': 0,
        'kbEmbeddings': 0,
        'l1Turns': 0,
        'l1Chars': 0,
        'ttl': 24,
      };
    }
    final counts = asMap(b.tiers['counts']);
    final flags = asMap(b.tiers['flags']);
    final kbc = asMap(b.kbStatus['counts']);
    final l1 = asInt(counts['l1_active'], asInt(b.daily['l1_count']));
    final l2 = asInt(counts['l2_active'], asInt(b.daily['l2_count']));
    final l3 = asInt(counts['l3_active'], asInt(b.daily['l3_count']));
    final kb = asInt(kbc['cards_active'], b.kbCards.length);
    final l4 = asMapList(b.core['rows']).length;
    return {
      'l1': l1,
      'l2': l2,
      'l3': l3,
      'l4': l4,
      'kb': kb,
      'l1Total': asInt(counts['l1_total'], l1),
      'l1Evicted': asInt(counts['l1_evicted']),
      'l2Staging': asInt(counts['l2_staging']),
      'l3Staging': asInt(counts['l3_staging']),
      'kbTotal': asInt(kbc['cards_total'], kb),
      'kbEmbeddings': asInt(kbc['embeddings']),
      'l1Turns': asInt(flags['l1_turns'], 8),
      'l1Chars': asInt(flags['l1_chars'], 2400),
      'ttl': asInt(flags['staging_ttl_hours'], 24),
    };
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    return Padding(
      key: const Key('memory_view'),
      padding: const EdgeInsets.fromLTRB(24, 18, 24, 20),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          if (_loading && _bundle == null) return _buildSkeleton(app, width);
          if (_bundle == null) return _buildError(app, width);
          final bundle = _bundle!;
          return SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildHeader(app, bundle, width),
                const SizedBox(height: 16),
                _buildStats(bundle, width),
                const SizedBox(height: 16),
                TabPillBar(
                  keyPrefix: 'memory_tab',
                  tabs: _tabs,
                  selected: _tab,
                  accent: GColors.violet,
                  onChanged: (i) => setState(() => _tab = i),
                ),
                const SizedBox(height: 14),
                AnimatedSwitcher(
                  duration: const Duration(milliseconds: 280),
                  switchInCurve: Curves.easeOutCubic,
                  switchOutCurve: Curves.easeInCubic,
                  transitionBuilder: (child, animation) {
                    return FadeTransition(
                      opacity: animation,
                      child: SlideTransition(
                        position: Tween<Offset>(
                          begin: const Offset(0, 0.015),
                          end: Offset.zero,
                        ).animate(animation),
                        child: child,
                      ),
                    );
                  },
                  child: KeyedSubtree(
                    key: ValueKey('memory_tab_body_$_tab'),
                    child: _buildTabBody(bundle, width),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  // ------------------------------------------------------------------ chrome
  Widget _buildHeader(AppController app, MemoryBundle? bundle, double width) {
    final m = _metrics(bundle);
    if (kDesktopMinimal) {
      return MinimalPageHeader(
        title: '记忆与知识',
        subtitle: '分层上下文、记忆检索、知识卡片与 L4 灵魂核心 · L1 ${m['l1']} · L2 ${m['l2']} · L3 ${m['l3']} · L4 ${m['l4']} · KB ${m['kb']}',
        trailing: MinimalIconButton(
          key: const Key('memory_refresh'),
          icon: Icons.refresh_rounded,
          tooltip: '刷新记忆与知识',
          loading: _refreshing,
          onTap: _refreshing ? null : () => _load(manual: true),
        ),
      );
    }
    final titleBlock = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                gradient: LinearGradient(
                  colors: [
                    GColors.violet.withValues(alpha: 0.35),
                    GColors.cyan.withValues(alpha: 0.2),
                  ],
                ),
                border: Border.all(
                  color: GColors.violet.withValues(alpha: 0.45),
                ),
              ),
              child: const Icon(
                Icons.auto_awesome_mosaic_rounded,
                size: 19,
                color: GColors.cyan,
              ),
            ),
            const SizedBox(width: 10),
            const Flexible(
              child: GradientTitle(
                '记忆与知识',
                fontSize: 24,
                gradient: LinearGradient(
                  colors: [
                    Color(0xFFF5F3FF),
                    Color(0xFFC4B5FD),
                    GColors.cyan,
                    GColors.pink,
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
            const PillBadge('MEMORY', color: GColors.violet, dense: true),
          ],
        ),
        const SizedBox(height: 6),
        const Text(
          '分层上下文、记忆检索、知识卡片与 L4 灵魂核心 · 所有数值与条目均来自本机 Hub 实时数据',
          style: TextStyle(fontSize: 12, color: GColors.muted, height: 1.45),
        ),
      ],
    );
    final actions = Wrap(
      spacing: 7,
      runSpacing: 7,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        PillBadge('L1 · ${m['l1']}', color: GColors.cyan, dense: true),
        PillBadge('L2 · ${m['l2']}', color: GColors.sky, dense: true),
        PillBadge('L3 · ${m['l3']}', color: GColors.violet, dense: true),
        PillBadge('L4 · ${m['l4']}', color: GColors.pink, dense: true),
        PillBadge('KB · ${m['kb']}', color: GColors.amber, dense: true),
        GhostIconButton(
          key: const Key('memory_refresh'),
          icon: Icons.refresh_rounded,
          tooltip: '刷新记忆与知识',
          accent: GColors.violet,
          spinning: _refreshing,
          onTap: _refreshing ? null : () => _load(manual: true),
        ),
      ],
    );
    if (width < 960) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [titleBlock, const SizedBox(height: 10), actions],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(flex: 5, child: titleBlock),
        const SizedBox(width: 12),
        Flexible(
          flex: 4,
          child: Padding(
            padding: const EdgeInsets.only(top: 2),
            child: actions,
          ),
        ),
      ],
    );
  }

  Widget _buildError(AppController app, double width) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildHeader(app, null, width),
        Expanded(
          child: ErrorRetryView(
            message: _error ?? '无法加载记忆与知识数据',
            onRetry: _load,
          ),
        ),
      ],
    );
  }

  Widget _buildSkeleton(AppController app, double width) {
    final itemW = _statItemWidth(width);
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildHeader(app, null, width),
          const SizedBox(height: 16),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              for (var i = 0; i < 4; i++)
                SizedBox(
                  width: itemW,
                  child: Container(
                    height: 92,
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(18),
                      color: Colors.white.withValues(alpha: 0.03),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: 0.06),
                      ),
                    ),
                    child: const Row(
                      children: [
                        SkeletonBox(width: 62, height: 62, radius: 31),
                        SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              SkeletonBox(width: 84, height: 13),
                              SizedBox(height: 8),
                              SkeletonBox(width: 120, height: 10),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (var i = 0; i < 4; i++)
                SkeletonBox(width: 92 + i * 8.0, height: 34, radius: 12),
            ],
          ),
          const SizedBox(height: 16),
          const SkeletonPanel(rows: 5),
        ],
      ),
    );
  }

  double _statItemWidth(double width) {
    final cols = width >= 900 ? 4 : (width >= 520 ? 2 : 1);
    return (width - 12.0 * (cols - 1)) / cols;
  }

  Widget _buildStats(MemoryBundle bundle, double width) {
    final m = _metrics(bundle);
    final itemW = _statItemWidth(width);
    final cards = [
      RingStatCard(
        key: const Key('memory_stat_l1'),
        label: 'L1 活跃窗口',
        value: m['l1']!,
        caption:
            '总轮次 ${m['l1Total']} · 已归档 ${m['l1Evicted']} · 窗口 ${m['l1Turns']} 轮 / ${m['l1Chars']} 字',
        progress: m['l1Total']! > 0 ? m['l1']! / m['l1Total']! : 0,
        color: GColors.cyan,
        icon: Icons.window_rounded,
      ),
      RingStatCard(
        key: const Key('memory_stat_l2'),
        label: 'L2 摘要',
        value: m['l2']!,
        caption: '暂存 ${m['l2Staging']} · 当天摘要，日切后晋升沉淀',
        progress: (m['l2']! + m['l2Staging']!) > 0
            ? m['l2']! / (m['l2']! + m['l2Staging']!)
            : 0,
        color: GColors.sky,
        icon: Icons.summarize_rounded,
      ),
      RingStatCard(
        key: const Key('memory_stat_l3'),
        label: 'L3 当天层',
        value: m['l3']!,
        caption: '暂存 ${m['l3Staging']} · 当日概念与事件，暂存 TTL ${m['ttl']}h',
        progress: (m['l3']! + m['l3Staging']!) > 0
            ? m['l3']! / (m['l3']! + m['l3Staging']!)
            : 0,
        color: GColors.violet,
        icon: Icons.layers_rounded,
      ),
      RingStatCard(
        key: const Key('memory_stat_kb'),
        label: 'KB 知识卡片',
        value: m['kb']!,
        caption: '总卡 ${m['kbTotal']} · 向量 ${m['kbEmbeddings']} · 知识库独立于 L4',
        progress: m['kbTotal']! > 0 ? m['kb']! / m['kbTotal']! : 0,
        color: GColors.amber,
        icon: Icons.auto_stories_rounded,
      ),
    ];
    return Wrap(
      spacing: 12,
      runSpacing: 12,
      children: [for (final c in cards) SizedBox(width: itemW, child: c)],
    );
  }

  Widget _buildTabBody(MemoryBundle bundle, double width) {
    switch (_tab) {
      case 0:
        return _buildLayers(bundle, width);
      case 1:
        return _buildSearch(bundle, width);
      case 2:
        return KbTab(
          cards: bundle.kbCards,
          status: bundle.kbStatus,
          onChanged: () => _load(),
        );
      case 3:
        return L4CoreTab(
          core: bundle.core,
          requests: bundle.coreRequests,
          onChanged: () => _load(),
        );
      default:
        return L4AuditTab(
          requests: bundle.coreRequests,
          onChanged: () => _load(),
        );
    }
  }

  // ------------------------------------------------------------------ layers tab
  Widget _buildLayers(MemoryBundle bundle, double width) {
    final m = _metrics(bundle);
    final daily = bundle.daily;
    final day = asStr(daily['day'], '—');
    final currentDay = asStr(daily['current_day'], day);
    final threadId = asStr(daily['thread_id']);
    final settlement = daily['settlement'];
    final l1 = asMapList(daily['l1']);
    final l2 = asMapList(daily['l2']);
    final l3 = asMapList(daily['l3']);
    final settlementMap = asMap(settlement);
    final settled = settlementMap.isNotEmpty;

    final strip = FeaturePanel(
      accent: GColors.violet,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Wrap(
        spacing: 8,
        runSpacing: 7,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          const Icon(
            Icons.calendar_month_rounded,
            size: 15,
            color: GColors.violet,
          ),
          const Text(
            '上下文分层',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              color: GColors.text,
            ),
          ),
          PillBadge('当日 $day', color: GColors.violet, dense: true),
          if (currentDay.isNotEmpty && currentDay != day)
            PillBadge('当前 $currentDay', color: GColors.sky, dense: true),
          PillBadge(
            threadId.isEmpty ? '全部会话' : '会话 ${shortId(threadId, max: 16)}',
            color: GColors.cyan,
            dense: true,
          ),
          if (settled)
            PillBadge(
              '已日切${asStr(settlementMap['day']).isNotEmpty ? ' · ${asStr(settlementMap['day'])}' : ''}',
              color: GColors.mint,
              icon: Icons.task_alt_rounded,
              dense: true,
            )
          else
            const PillBadge(
              '尚未日切',
              color: GColors.muted,
              icon: Icons.hourglass_empty_rounded,
              dense: true,
            ),
          PillBadge(
            'L1 窗口 ${m['l1Turns']} 轮 / ${m['l1Chars']} 字',
            color: GColors.cyan,
            dense: true,
          ),
          PillBadge('暂存 TTL ${m['ttl']}h', color: GColors.amber, dense: true),
        ],
      ),
    );

    final panels = [
      _layerPanel(
        title: 'L1 窗口',
        subtitle: '最近 8 轮对话原文 · 超窗后归档',
        icon: Icons.window_rounded,
        accent: GColors.cyan,
        countLabel: '${l1.length} 轮',
        child: l1.isEmpty
            ? EmptyStateView(
                icon: Icons.chat_bubble_outline_rounded,
                title: '窗口内暂无对话轮次',
                hint: '当对话发生、L1 记录最近轮次后，这里才会出现内容；当前为空不是错误。',
                accent: GColors.cyan,
                action: GradientButton(
                  label: '新增记忆',
                  icon: Icons.add_rounded,
                  primary: true,
                  accent: GColors.violet,
                  compact: true,
                  onPressed: _openAddMemory,
                ),
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < l1.length; i++)
                    _l1Tile(l1[i], i == l1.length - 1),
                ],
              ),
      ),
      _layerPanel(
        title: 'L2 摘要',
        subtitle: '当天会话摘要 · 暂存后晋升',
        icon: Icons.summarize_rounded,
        accent: GColors.sky,
        countLabel: '${l2.length} 条',
        child: l2.isEmpty
            ? EmptyStateView(
                icon: Icons.summarize_outlined,
                title: '暂无 L2 摘要',
                hint: '当日摘要通常在对话累积或日切结算后生成并暂存；当前为空属正常状态。',
                accent: GColors.sky,
                action: GradientButton(
                  label: '查看知识库',
                  icon: Icons.auto_stories_rounded,
                  accent: GColors.amber,
                  compact: true,
                  onPressed: () => setState(() => _tab = 2),
                ),
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < l2.length; i++)
                    _l2Tile(l2[i], i == l2.length - 1),
                ],
              ),
      ),
      _layerPanel(
        title: 'L3 当天层',
        subtitle: '当日概念与事件沉淀 · 日切晋升',
        icon: Icons.layers_rounded,
        accent: GColors.violet,
        countLabel: '${l3.length} 条',
        child: l3.isEmpty
            ? EmptyStateView(
                icon: Icons.auto_awesome_outlined,
                title: '当天层暂无条目',
                hint: 'L3 会在日切后沉淀当天值得保留的概念与事件；当前为空属正常状态。',
                accent: GColors.violet,
                action: GradientButton(
                  label: '查看记忆检索',
                  icon: Icons.manage_search_rounded,
                  accent: GColors.violet,
                  compact: true,
                  onPressed: () => setState(() => _tab = 1),
                ),
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < l3.length; i++)
                    _l3Tile(l3[i], i == l3.length - 1),
                ],
              ),
      ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        strip,
        const SizedBox(height: 14),
        if (width >= 1000)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: panels[0]),
              const SizedBox(width: 12),
              Expanded(child: panels[1]),
              const SizedBox(width: 12),
              Expanded(child: panels[2]),
            ],
          )
        else
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              panels[0],
              const SizedBox(height: 12),
              panels[1],
              const SizedBox(height: 12),
              panels[2],
            ],
          ),
      ],
    );
  }

  Widget _layerPanel({
    required String title,
    required String subtitle,
    required IconData icon,
    required Color accent,
    required String countLabel,
    required Widget child,
  }) {
    return FeaturePanel(
      accent: accent,
      padding: const EdgeInsets.all(14),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            title,
            subtitle: subtitle,
            icon: icon,
            accent: accent,
            trailing: PillBadge(countLabel, color: accent, dense: true),
          ),
          const SizedBox(height: 10),
          child,
        ],
      ),
    );
  }

  Widget _l1Tile(Map<String, dynamic> item, bool last) {
    final userText = asStr(item['user_text']);
    final assistantText = asStr(item['assistant_text']);
    final maint = asStr(item['maintenance_line']);
    final day = asStr(item['day']);
    final turnId = asStr(item['turn_id']);
    final roleplay = asBool(item['roleplay']);
    return Container(
      margin: EdgeInsets.only(bottom: last ? 0 : 8),
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.03),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: GColors.cyan.withValues(alpha: 0.14)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 5,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              const PillBadge('用户', color: GColors.cyan, dense: true),
              if (day.isNotEmpty)
                PillBadge(day, color: GColors.muted, dense: true),
              if (roleplay)
                const PillBadge('角色扮演', color: GColors.pink, dense: true),
              if (turnId.isNotEmpty)
                Text(
                  shortId(turnId, max: 14),
                  style: const TextStyle(
                    fontSize: 10,
                    color: GColors.muted,
                    fontFamily: 'Consolas',
                  ),
                ),
            ],
          ),
          const SizedBox(height: 7),
          Text(
            userText.isEmpty ? '（空轮次）' : userText,
            style: const TextStyle(
              fontSize: 12.5,
              color: GColors.text,
              height: 1.5,
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 2),
                child: Icon(
                  Icons.smart_toy_outlined,
                  size: 13,
                  color: GColors.violet,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  assistantText.isEmpty ? '（尚未回复）' : assistantText,
                  style: const TextStyle(
                    fontSize: 12,
                    color: GColors.textSoft,
                    height: 1.5,
                  ),
                ),
              ),
            ],
          ),
          if (maint.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              '维护线：$maint',
              style: const TextStyle(
                fontSize: 10.5,
                color: GColors.muted,
                height: 1.45,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _l2Tile(Map<String, dynamic> item, bool last) {
    final text = asStr(item['text']);
    final cues = asStringList(item['cues']);
    final kind = asStr(item['kind'], 'concept');
    final importance = asDouble(item['importance'], 0.5).clamp(0.0, 1.0);
    final status = asStr(item['status'], 'active');
    final expires = asStr(item['expires_day']);
    return Container(
      margin: EdgeInsets.only(bottom: last ? 0 : 8),
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.03),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: GColors.sky.withValues(alpha: 0.14)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            text.isEmpty ? '（无摘要正文）' : text,
            style: const TextStyle(
              fontSize: 12.5,
              color: GColors.textSoft,
              height: 1.55,
            ),
          ),
          if (cues.isNotEmpty) ...[
            const SizedBox(height: 7),
            Wrap(
              spacing: 5,
              runSpacing: 5,
              children: [
                for (final c in cues)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: GColors.cyan.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(
                        color: GColors.cyan.withValues(alpha: 0.22),
                      ),
                    ),
                    child: Text(
                      c,
                      style: const TextStyle(fontSize: 10, color: GColors.cyan),
                    ),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 5,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              PillBadge(kind, color: GColors.sky, dense: true),
              PillBadge(
                statusLabel(status),
                color: statusColor(status),
                dense: true,
              ),
              _TinyMeter(value: importance, color: GColors.sky, label: '重要'),
              if (expires.isNotEmpty)
                PillBadge('到期 $expires', color: GColors.muted, dense: true),
            ],
          ),
        ],
      ),
    );
  }

  Widget _l3Tile(Map<String, dynamic> item, bool last) {
    final title = asStr(item['title']);
    final summary = asStr(item['summary']);
    final cues = asStringList(item['cues']);
    final kind = asStr(item['kind'], 'concept');
    final importance = asDouble(item['importance'], 0.5).clamp(0.0, 1.0);
    final status = asStr(item['status'], 'active');
    final cardId = asStr(item['knowledge_card_id']);
    final expires = asStr(item['expires_day']);
    return Container(
      margin: EdgeInsets.only(bottom: last ? 0 : 8),
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.03),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: GColors.violet.withValues(alpha: 0.16)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 3,
                height: 15,
                margin: const EdgeInsets.only(top: 2),
                decoration: BoxDecoration(
                  color: GColors.violet,
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  title.isEmpty ? '（未命名条目）' : title,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: GColors.text,
                    height: 1.35,
                  ),
                ),
              ),
            ],
          ),
          if (summary.isNotEmpty) ...[
            const SizedBox(height: 5),
            Text(
              summary,
              style: const TextStyle(
                fontSize: 12,
                color: GColors.textSoft,
                height: 1.55,
              ),
            ),
          ],
          if (cues.isNotEmpty) ...[
            const SizedBox(height: 7),
            Wrap(
              spacing: 5,
              runSpacing: 5,
              children: [
                for (final c in cues)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: GColors.violet.withValues(alpha: 0.10),
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(
                        color: GColors.violet.withValues(alpha: 0.25),
                      ),
                    ),
                    child: Text(
                      c,
                      style: const TextStyle(
                        fontSize: 10,
                        color: GColors.violet,
                      ),
                    ),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 5,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              PillBadge(kind, color: GColors.violet, dense: true),
              PillBadge(
                statusLabel(status),
                color: statusColor(status),
                dense: true,
              ),
              _TinyMeter(value: importance, color: GColors.violet, label: '重要'),
              if (cardId.isNotEmpty)
                PillBadge(
                  '知识卡 ${shortId(cardId, max: 10)}',
                  color: GColors.amber,
                  dense: true,
                ),
              if (expires.isNotEmpty)
                PillBadge('到期 $expires', color: GColors.muted, dense: true),
            ],
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ search tab
  Widget _buildSearch(MemoryBundle bundle, double width) {
    final searchMode = _query.isNotEmpty;
    final source = searchMode ? bundle.searchItems : _allMemories;
    final kindCounts = <String, int>{};
    for (final it in source) {
      final k = asStr(it['kind'], 'other');
      kindCounts[k] = (kindCounts[k] ?? 0) + 1;
    }
    final extraKinds =
        kindCounts.keys
            .where((k) => !memoryKindOptions.contains(k) && k.isNotEmpty)
            .toList()
          ..sort();
    final filterKinds = ['all', ...memoryKindOptions, ...extraKinds];
    final filtered = _kindFilter == 'all'
        ? source
        : source
              .where((it) => asStr(it['kind'], 'other') == _kindFilter)
              .toList();

    final searchField = TextField(
      key: const Key('memory_search'),
      controller: _searchCtrl,
      textInputAction: TextInputAction.search,
      onSubmitted: (_) => _runSearch(),
      onChanged: (_) => setState(() {}),
      style: const TextStyle(color: GColors.text, fontSize: 13.5),
      decoration: InputDecoration(
        hintText: '搜索记忆：关键词、线索或描述，回车检索…',
        prefixIcon: const Icon(
          Icons.search_rounded,
          size: 18,
          color: GColors.muted,
        ),
        suffixIcon: _searchCtrl.text.isEmpty
            ? null
            : IconButton(
                key: const Key('memory_search_clear'),
                tooltip: '清空检索',
                icon: const Icon(
                  Icons.close_rounded,
                  size: 17,
                  color: GColors.muted,
                ),
                onPressed: _clearSearch,
              ),
      ),
    );
    final searchBtn = GradientButton(
      key: const Key('memory_search_btn'),
      label: '检索',
      icon: Icons.search_rounded,
      primary: true,
      accent: GColors.violet,
      onPressed: _runSearch,
    );

    final headerPanel = FeaturePanel(
      accent: GColors.violet,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            '记忆检索',
            subtitle: searchMode
                ? '检索词「$_query」· 命中 ${bundle.searchItems.length} 条（按相关度排序）'
                : '浏览全部活跃记忆（最近写入优先）；输入关键词或线索后回车检索',
            icon: Icons.manage_search_rounded,
            accent: GColors.violet,
            trailing: GradientButton(
              key: const Key('memory_add'),
              label: '新增记忆',
              icon: Icons.add_rounded,
              primary: true,
              accent: GColors.violet,
              compact: true,
              onPressed: _openAddMemory,
            ),
          ),
          const SizedBox(height: 12),
          if (width < 640) ...[
            searchField,
            const SizedBox(height: 8),
            Row(
              children: [
                searchBtn,
                if (searchMode) ...[
                  const SizedBox(width: 8),
                  GradientButton(
                    key: const Key('memory_search_reset'),
                    label: '清空检索',
                    icon: Icons.restart_alt_rounded,
                    accent: GColors.muted,
                    compact: true,
                    onPressed: _clearSearch,
                  ),
                ],
              ],
            ),
          ] else
            Row(
              children: [
                Expanded(child: searchField),
                const SizedBox(width: 8),
                searchBtn,
                if (searchMode) ...[
                  const SizedBox(width: 8),
                  GradientButton(
                    key: const Key('memory_search_reset'),
                    label: '清空检索',
                    icon: Icons.restart_alt_rounded,
                    accent: GColors.muted,
                    compact: true,
                    onPressed: _clearSearch,
                  ),
                ],
              ],
            ),
          const SizedBox(height: 11),
          Wrap(
            spacing: 7,
            runSpacing: 7,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              const Text(
                '类型',
                style: TextStyle(fontSize: 11.5, color: GColors.muted),
              ),
              for (final k in filterKinds)
                _KindChip(
                  key: Key('memory_kind_$k'),
                  label: k == 'all' ? '全部' : memoryKindLabel(k),
                  count: k == 'all' ? source.length : (kindCounts[k] ?? 0),
                  color: k == 'all' ? GColors.violet : memoryKindColor(k),
                  selected: _kindFilter == k,
                  onTap: () => setState(() => _kindFilter = k),
                ),
            ],
          ),
          if (searchMode) ...[
            const SizedBox(height: 9),
            Row(
              children: [
                const Icon(
                  Icons.auto_awesome_rounded,
                  size: 13,
                  color: GColors.amber,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '检索词「$_query」· 共 ${bundle.searchItems.length} 条命中；列表仅做类型筛选，不再二次请求。',
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: GColors.muted,
                      height: 1.45,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );

    Widget body;
    if (filtered.isEmpty) {
      if (source.isEmpty && searchMode) {
        body = FeaturePanel(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: EmptyStateView(
            icon: Icons.search_off_rounded,
            title: '未检索到匹配记忆',
            hint: '没有记忆命中「$_query」。可尝试更短的关键词或线索词；清空检索可查看全部记忆。',
            accent: GColors.amber,
            action: GradientButton(
              label: '清空检索',
              icon: Icons.restart_alt_rounded,
              primary: true,
              accent: GColors.violet,
              onPressed: _clearSearch,
            ),
          ),
        );
      } else if (source.isEmpty) {
        body = FeaturePanel(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: EmptyStateView(
            icon: Icons.psychology_alt_outlined,
            title: '还没有写入任何记忆',
            hint: '记忆是 Galaxy 对用户偏好、事实与经历的长期记录；新增第一条后即可在此检索、查看线索与遗忘。',
            accent: GColors.violet,
            action: GradientButton(
              label: '新增记忆',
              icon: Icons.add_rounded,
              primary: true,
              accent: GColors.violet,
              onPressed: _openAddMemory,
            ),
          ),
        );
      } else {
        body = FeaturePanel(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: EmptyStateView(
            icon: Icons.filter_alt_off_rounded,
            title: '该类型下暂无记忆',
            hint: '当前类型筛选「${memoryKindLabel(_kindFilter)}」没有结果；可切换类型或查看全部。',
            accent: GColors.violet,
            action: GradientButton(
              label: '查看全部类型',
              icon: Icons.restart_alt_rounded,
              onPressed: () => setState(() => _kindFilter = 'all'),
            ),
          ),
        );
      }
    } else {
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 8, left: 2),
            child: Row(
              children: [
                Text(
                  searchMode ? '检索结果' : '全部记忆',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: GColors.text,
                  ),
                ),
                const SizedBox(width: 7),
                PillBadge(
                  '${filtered.length} 条',
                  color: GColors.violet,
                  dense: true,
                ),
                if (_kindFilter != 'all') ...[
                  const SizedBox(width: 6),
                  PillBadge(
                    '类型 · ${memoryKindLabel(_kindFilter)}',
                    color: memoryKindColor(_kindFilter),
                    dense: true,
                  ),
                ],
                const Spacer(),
                Text(
                  searchMode ? '按相关度排序' : '按写入时间倒序',
                  style: const TextStyle(fontSize: 11, color: GColors.muted),
                ),
              ],
            ),
          ),
          for (var i = 0; i < filtered.length; i++) ...[
            if (i > 0) const SizedBox(height: 10),
            _MemoryCard(
              key: Key('memory_item_${asStr(filtered[i]['id'])}'),
              item: filtered[i],
              query: _query,
              searchMode: searchMode,
              onForget: () => _forgetMemory(filtered[i]),
            ),
          ],
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        headerPanel,
        const SizedBox(height: 14),
        body,
        const SizedBox(height: 8),
        const Text(
          '检索走 /api/memory/search（词面 + 线索匹配）；空查询时列出 /api/memory 的最近 100 条活跃记忆。遗忘会写入事件与审计，并从检索中移除。',
          style: TextStyle(fontSize: 11, color: GColors.muted, height: 1.5),
        ),
      ],
    );
  }
}

class _TinyMeter extends StatelessWidget {
  final double value;
  final Color color;
  final String label;

  const _TinyMeter({
    required this.value,
    required this.color,
    required this.label,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '$label ${(value * 100).round()}%',
          style: const TextStyle(fontSize: 10, color: GColors.muted),
        ),
        const SizedBox(width: 4),
        Container(
          width: 42,
          height: 4,
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(4),
          ),
          alignment: Alignment.centerLeft,
          child: FractionallySizedBox(
            widthFactor: value.clamp(0.0, 1.0),
            child: Container(
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(4),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _KindChip extends StatefulWidget {
  final String label;
  final int count;
  final Color color;
  final bool selected;
  final VoidCallback onTap;

  const _KindChip({
    super.key,
    required this.label,
    required this.count,
    required this.color,
    required this.selected,
    required this.onTap,
  });

  @override
  State<_KindChip> createState() => _KindChipState();
}

class _KindChipState extends State<_KindChip> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = widget.color;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 170),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            color: widget.selected
                ? c.withValues(alpha: 0.18)
                : Colors.white.withValues(alpha: _hover ? 0.075 : 0.04),
            border: Border.all(
              color: widget.selected
                  ? c.withValues(alpha: 0.7)
                  : Colors.white.withValues(alpha: _hover ? 0.2 : 0.09),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.selected) ...[
                Container(
                  width: 5,
                  height: 5,
                  decoration: BoxDecoration(shape: BoxShape.circle, color: c),
                ),
                const SizedBox(width: 5),
              ],
              Text(
                widget.label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: widget.selected
                      ? FontWeight.w700
                      : FontWeight.w500,
                  color: widget.selected ? GColors.text : GColors.textSoft,
                ),
              ),
              const SizedBox(width: 4),
              Text(
                '${widget.count}',
                style: TextStyle(
                  fontSize: 10.5,
                  color: widget.selected ? c : GColors.muted,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MemoryCard extends StatelessWidget {
  final Map<String, dynamic> item;
  final String query;
  final bool searchMode;
  final VoidCallback onForget;

  const _MemoryCard({
    super.key,
    required this.item,
    required this.query,
    required this.searchMode,
    required this.onForget,
  });

  @override
  Widget build(BuildContext context) {
    final id = asStr(item['id']);
    final kind = asStr(item['kind'], 'episode');
    final gist = asStr(item['gist']);
    final detail = asStr(item['detail']);
    final cues = asStringList(item['cues']);
    final matched = asStringList(item['matched_cues']);
    final source = asStr(item['source']);
    final epistemic = asStr(item['epistemic']);
    final createdAt = fmtDateTime(item['created_at'] ?? item['updated_at']);
    final threadId = asStr(item['thread_id']);
    final roleplay = asBool(item['roleplay']);
    final score = item['score'];
    final kc = memoryKindColor(kind);
    final gistStyle = const TextStyle(
      fontSize: 15,
      fontWeight: FontWeight.w700,
      color: GColors.text,
      height: 1.4,
    );
    final detailStyle = const TextStyle(
      fontSize: 12.5,
      color: GColors.textSoft,
      height: 1.58,
    );

    return GlassCard(
      accent: kc,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    PillBadge(memoryKindLabel(kind), color: kc, dense: true),
                    if (searchMode && score is num)
                      PillBadge(
                        '相关度 ${(asDouble(score) * 100).round()}%',
                        color: GColors.amber,
                        icon: Icons.bolt_rounded,
                        dense: true,
                      ),
                    if (roleplay)
                      const PillBadge('角色扮演', color: GColors.pink, dense: true),
                    if (threadId.isNotEmpty)
                      PillBadge(
                        '会话 ${shortId(threadId, max: 12)}',
                        color: GColors.sky,
                        dense: true,
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Tooltip(
                message: '遗忘这条记忆',
                child: InkWell(
                  key: Key('memory_forget_$id'),
                  borderRadius: BorderRadius.circular(9),
                  onTap: onForget,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: GColors.coral.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(9),
                      border: Border.all(
                        color: GColors.coral.withValues(alpha: 0.28),
                      ),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.delete_outline_rounded,
                          size: 13,
                          color: GColors.coral,
                        ),
                        SizedBox(width: 4),
                        Text(
                          '遗忘',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: GColors.coral,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 9),
          Text.rich(
            highlightSpan(gist.isEmpty ? '（无要点）' : gist, query, gistStyle),
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
          ),
          if (detail.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text.rich(
              highlightSpan(detail, query, detailStyle),
              maxLines: 4,
              overflow: TextOverflow.ellipsis,
            ),
          ],
          if (matched.isNotEmpty || cues.isNotEmpty) ...[
            const SizedBox(height: 9),
            Wrap(
              spacing: 5,
              runSpacing: 5,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (matched.isNotEmpty) ...[
                  const Text(
                    '命中线索',
                    style: TextStyle(fontSize: 10.5, color: GColors.amber),
                  ),
                  for (final c in matched)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: GColors.amber.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(
                          color: GColors.amber.withValues(alpha: 0.35),
                        ),
                      ),
                      child: Text(
                        c,
                        style: const TextStyle(
                          fontSize: 10.5,
                          color: GColors.amber,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  if (cues.isNotEmpty) const SizedBox(width: 3),
                ],
                if (cues.isNotEmpty) ...[
                  const Text(
                    '线索',
                    style: TextStyle(fontSize: 10.5, color: GColors.muted),
                  ),
                  for (final c in cues)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: GColors.cyan.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(
                          color: GColors.cyan.withValues(alpha: 0.22),
                        ),
                      ),
                      child: Text(
                        c,
                        style: const TextStyle(
                          fontSize: 10.5,
                          color: GColors.cyan,
                        ),
                      ),
                    ),
                ],
              ],
            ),
          ],
          const SizedBox(height: 10),
          Container(height: 1, color: Colors.white.withValues(alpha: 0.07)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 10,
            runSpacing: 5,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (source.isNotEmpty) _MetaText('来源', source),
              if (epistemic.isNotEmpty) _MetaText('认知', epistemic),
              _MetaText('写入', createdAt),
              if (id.isNotEmpty) _MetaText('ID', id, mono: true),
            ],
          ),
        ],
      ),
    );
  }
}

class _MetaText extends StatelessWidget {
  final String label;
  final String value;
  final bool mono;

  const _MetaText(this.label, this.value, {this.mono = false});

  @override
  Widget build(BuildContext context) {
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: '$label ',
            style: const TextStyle(fontSize: 10.5, color: GColors.muted),
          ),
          TextSpan(
            text: value,
            style: TextStyle(
              fontSize: 10.5,
              color: GColors.textSoft,
              fontFamily: mono ? 'Consolas' : null,
            ),
          ),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }
}

/// Add-memory dialog → POST /api/memory {gist, detail, kind, cues}.
class _MemoryAddDialog extends StatefulWidget {
  const _MemoryAddDialog();

  @override
  State<_MemoryAddDialog> createState() => _MemoryAddDialogState();
}

class _MemoryAddDialogState extends State<_MemoryAddDialog> {
  final _gist = TextEditingController();
  final _detail = TextEditingController();
  final _cues = TextEditingController();
  String _kind = 'preference';
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _gist.dispose();
    _detail.dispose();
    _cues.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    final gist = _gist.text.trim();
    if (gist.isEmpty) {
      setState(() => _error = '请填写要点 gist');
      return;
    }
    final app = AppScope.of(context, listen: false);
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final res = await app.repo.saveMemory(
        gist: gist,
        detail: _detail.text.trim(),
        kind: _kind,
        cues: parseCsv(_cues.text),
      );
      if (!mounted) return;
      if (!asBool(res['ok'], true)) {
        final msg = asStr(res['error'], '服务端拒绝了本次写入');
        setState(() {
          _saving = false;
          _error = msg;
        });
        app.toast('写入记忆失败：$msg', kind: ToastKind.error);
        return;
      }
      app.toast('记忆已写入', kind: ToastKind.success);
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = e.toString();
      });
      app.toast('写入记忆失败：$e', kind: ToastKind.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    return GalaxyDialog(
      title: '新增记忆',
      subtitle: '写入记忆库（POST /api/memory）· gist 必填，线索用于后续检索命中',
      icon: Icons.psychology_alt_rounded,
      accent: GColors.violet,
      width: 600,
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          style: TextButton.styleFrom(foregroundColor: GColors.textSoft),
          child: const Text('取消'),
        ),
        GradientButton(
          key: const Key('memory_add_submit'),
          label: _saving ? '写入中…' : '写入记忆',
          icon: _saving ? null : Icons.save_rounded,
          primary: true,
          accent: GColors.violet,
          onPressed: _saving ? null : _submit,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LabeledField(
            label: '要点 gist',
            required: true,
            hint: '一句话概括要记住的内容（≤400 字符）',
            child: TextField(
              key: const Key('memory_add_gist'),
              controller: _gist,
              autofocus: true,
              maxLength: 200,
              style: const TextStyle(color: GColors.text, fontSize: 13.5),
              decoration: const InputDecoration(
                hintText: '例如：用户偏好清晨喝手冲咖啡，不喜欢加糖',
                counterText: '',
              ),
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
              onSubmitted: (_) => _submit(),
            ),
          ),
          const SizedBox(height: 12),
          LabeledField(
            label: '类型 kind',
            hint: '决定记忆分类与检索加权',
            child: DropdownButtonFormField<String>(
              key: const Key('memory_add_kind'),
              initialValue: _kind,
              isExpanded: true,
              dropdownColor: const Color(0xFF132043),
              borderRadius: BorderRadius.circular(12),
              iconEnabledColor: GColors.muted,
              style: const TextStyle(color: GColors.text, fontSize: 13),
              decoration: const InputDecoration(
                contentPadding: EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
              ),
              items: [
                for (final k in memoryKindOptions)
                  DropdownMenuItem(
                    value: k,
                    child: Text(
                      '${memoryKindLabel(k)} · $k',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: _saving
                  ? null
                  : (v) => setState(() => _kind = v ?? 'preference'),
            ),
          ),
          const SizedBox(height: 12),
          LabeledField(
            label: '细节 detail',
            hint: '补充上下文，可留空',
            child: TextField(
              key: const Key('memory_add_detail'),
              controller: _detail,
              maxLines: 3,
              style: const TextStyle(color: GColors.text, fontSize: 13),
              decoration: const InputDecoration(
                hintText: '例如：早上 8 点前、手冲、浅烘豆；加糖会觉得腻',
              ),
            ),
          ),
          const SizedBox(height: 12),
          LabeledField(
            label: '线索 cues',
            hint: '逗号分隔，可留空（服务端也会自动抽取线索）',
            child: TextField(
              key: const Key('memory_add_cues'),
              controller: _cues,
              style: const TextStyle(color: GColors.text, fontSize: 13),
              decoration: const InputDecoration(hintText: '例如：咖啡, 手冲, 偏好'),
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
              decoration: BoxDecoration(
                color: GColors.coral.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: GColors.coral.withValues(alpha: 0.35),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(
                    Icons.error_outline_rounded,
                    size: 15,
                    color: GColors.coral,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      _error!,
                      style: const TextStyle(
                        fontSize: 12,
                        color: GColors.coral,
                        height: 1.45,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 8),
          const Text(
            '提示：包含密码、密钥、验证码等敏感内容的记忆会被服务端拒绝；写入后会出现在「全部记忆」与检索结果中。',
            style: TextStyle(fontSize: 11, color: GColors.muted, height: 1.5),
          ),
        ],
      ),
    );
  }
}
