import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/domain/models/galaxy_snapshots.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';
import 'package:galaxy_ui/ui/features/memory/memory_kit.dart'
    show GhostIconButton, GradientTitle, TabPillBar, TabSpec;
import 'package:galaxy_ui/ui/features/persona/persona_governance_tab.dart';
import 'package:galaxy_ui/ui/features/persona/persona_mind_tab.dart';
import 'package:galaxy_ui/ui/features/persona/persona_profile_tab.dart';

/// Persona & Mind view: 9-group portrait, proposals / roles / history, mind state.
class PersonaView extends StatefulWidget {
  const PersonaView({super.key});

  @override
  State<PersonaView> createState() => _PersonaViewState();
}

class _PersonaViewState extends State<PersonaView> {
  int _tab = 0;
  int _lastTick = -1;
  bool _initialized = false;
  bool _loading = true;
  bool _refreshing = false;
  String? _error;
  int _loadSeq = 0;
  int _revision = 0;

  PersonaBundle? _persona;
  Map<String, dynamic> _rawPersona = const {};
  MindSnapshot? _mind;
  Map<String, dynamic> _rawMind = const {};
  List<Map<String, dynamic>> _hourly = const [];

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

  Future<void> _load({bool manual = false}) async {
    final app = AppScope.of(context, listen: false);
    final seq = ++_loadSeq;
    if (mounted) {
      setState(() {
        if (_persona == null || _mind == null) {
          _loading = true;
          _error = null;
        } else {
          _refreshing = true;
        }
      });
    }
    try {
      final results = await Future.wait<dynamic>([
        app.repo.fetchPersona(),
        app.repo.api.getMap(
          'hub',
          '/api/persona',
          query: {'proposal_status': 'all', 'history_limit': '40'},
        ),
        app.repo.fetchMind(),
        app.repo.api.getMap('hub', '/api/mind'),
        app.repo.fetchMindHourly(limit: 12),
      ]);
      if (!mounted || seq != _loadSeq) return;
      final bundle = results[0] as PersonaBundle;
      final rawPersona = results[1] as Map<String, dynamic>;
      final mind = results[2] as MindSnapshot;
      final rawMind = results[3] as Map<String, dynamic>;
      final hourly = results[4] as List<Map<String, dynamic>>;
      setState(() {
        _persona = bundle;
        _rawPersona = rawPersona;
        _mind = mind;
        _rawMind = rawMind;
        _hourly = hourly;
        _loading = false;
        _refreshing = false;
        _error = null;
        _revision++;
      });
      if (manual) app.toast('已刷新人格与心智数据', kind: ToastKind.success);
    } catch (e) {
      if (!mounted || seq != _loadSeq) return;
      final msg = e.toString();
      setState(() {
        _loading = false;
        _refreshing = false;
        if (_persona == null || _mind == null) _error = msg;
      });
      app.toast('加载人格与心智失败：$msg', kind: ToastKind.error);
    }
  }

  Map<String, dynamic> get _groups {
    final rawProfile = asMap(_rawPersona['profile']);
    final g = asMap(rawProfile['groups']);
    if (g.isNotEmpty) return g;
    return _persona?.groups ?? const <String, dynamic>{};
  }

  String get _identity {
    final core = asMap(_groups['core']);
    final s = asStr(core['identity']);
    if (s.isNotEmpty) return s;
    return _persona?.identity ?? 'Galaxy';
  }

  int get _version {
    final v = asInt(asMap(_rawPersona['profile'])['version'], 0);
    if (v > 0) return v;
    return _persona?.version ?? 1;
  }

  List<Map<String, dynamic>> get _proposals {
    final raw = asMapList(_rawPersona['proposals']);
    if (raw.isNotEmpty) return raw;
    return _persona?.proposals ?? const <Map<String, dynamic>>[];
  }

  List<Map<String, dynamic>> get _roles {
    final raw = asMapList(_rawPersona['persistent_roles']);
    if (raw.isNotEmpty) return raw;
    return _persona?.persistentRoles ?? const <Map<String, dynamic>>[];
  }

  List<Map<String, dynamic>> get _history => asMapList(_rawPersona['history']);

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    return Padding(
      key: const Key('persona_view'),
      padding: const EdgeInsets.fromLTRB(24, 18, 24, 20),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          if (_loading && (_persona == null || _mind == null)) {
            return _buildSkeleton(app, width);
          }
          if (_persona == null || _mind == null) return _buildError(app, width);
          final pendingCount = _proposals
              .where((p) => asStr(p['status'], 'pending') == 'pending')
              .length;
          final tabs = [
            const TabSpec('profile', '人格画像', Icons.fingerprint_rounded),
            TabSpec(
              'governance',
              '提案与角色',
              Icons.how_to_vote_rounded,
              badge: pendingCount > 0 ? '$pendingCount' : null,
            ),
            const TabSpec('mind', '心智状态', Icons.mood_rounded),
          ];
          return SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildHeader(app, width),
                const SizedBox(height: 16),
                TabPillBar(
                  keyPrefix: 'persona_tab',
                  tabs: tabs,
                  selected: _tab,
                  accent: GColors.pink,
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
                    key: ValueKey('persona_tab_body_$_tab'),
                    child: _buildTabBody(),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _buildTabBody() {
    switch (_tab) {
      case 0:
        return PersonaProfileTab(
          key: ValueKey('persona_profile_$_revision'),
          groups: _groups,
          onChanged: () => _load(),
        );
      case 1:
        return PersonaGovernanceTab(
          key: ValueKey('persona_governance_$_revision'),
          proposals: _proposals,
          roles: _roles,
          history: _history,
          onChanged: () => _load(),
        );
      default:
        return PersonaMindTab(
          key: ValueKey('persona_mind_$_revision'),
          mind: _mind!,
          rawMind: _rawMind,
          hourly: _hourly,
          onChanged: () => _load(),
        );
    }
  }

  // ------------------------------------------------------------------ chrome
  Widget _buildHeader(AppController app, double width) {
    final pendingCount = _proposals
        .where((p) => asStr(p['status'], 'pending') == 'pending')
        .length;
    final rolesCount = _roles.length;
    final state = asMap(_mind?.state);
    final energy = asDouble(state['energy'], 0).round();
    final focus = asDouble(state['focus'], 0).round();
    final identity = _persona == null && _rawPersona.isEmpty ? '—' : _identity;
    final version = _version;
    if (kDesktopMinimal) {
      return MinimalPageHeader(
        title: '人格与心智',
        subtitle: '九组人格参数、核心身份、提案与长期角色、心智状态与小时审查 · 人格 v$version · 待确认 $pendingCount · 长期角色 $rolesCount',
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_mind != null)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Text('能量 $energy · 专注 $focus', style: const TextStyle(fontSize: 10.6, color: GColors.muted, fontFeatures: [FontFeature.tabularFigures()])),
              ),
            MinimalIconButton(
              key: const Key('persona_refresh'),
              icon: Icons.refresh_rounded,
              tooltip: '刷新人设与心智',
              loading: _refreshing,
              onTap: _refreshing ? null : () => _load(manual: true),
            ),
          ],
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
                    GColors.pink.withValues(alpha: 0.34),
                    GColors.violet.withValues(alpha: 0.2),
                  ],
                ),
                border: Border.all(color: GColors.pink.withValues(alpha: 0.45)),
              ),
              child: const Icon(
                Icons.fingerprint_rounded,
                size: 19,
                color: GColors.pink,
              ),
            ),
            const SizedBox(width: 10),
            const Flexible(
              child: GradientTitle(
                '人格与心智',
                fontSize: 24,
                gradient: LinearGradient(
                  colors: [
                    Color(0xFFFDF2F8),
                    Color(0xFFF9A8D4),
                    GColors.violet,
                    GColors.cyan,
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
            const PillBadge('PERSONA', color: GColors.pink, dense: true),
          ],
        ),
        const SizedBox(height: 6),
        const Text(
          '九组人格参数、核心身份、提案与长期角色、心智状态与小时审查 · 所有数值与条目均来自本机 Hub 实时数据',
          style: TextStyle(fontSize: 12, color: GColors.muted, height: 1.45),
        ),
      ],
    );

    final actions = Wrap(
      spacing: 7,
      runSpacing: 7,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Tooltip(
          message: '核心身份：$identity',
          child: PillBadge(
            '身份 · ${identity.length > 16 ? '${identity.substring(0, 16)}…' : identity}',
            color: GColors.pink,
            icon: Icons.badge_outlined,
            dense: true,
          ),
        ),
        PillBadge('人格 v$version', color: GColors.violet, dense: true),
        PillBadge(
          '待确认 $pendingCount',
          color: pendingCount > 0 ? GColors.amber : GColors.muted,
          dense: true,
        ),
        PillBadge('长期角色 $rolesCount', color: GColors.mint, dense: true),
        if (_mind != null)
          PillBadge(
            '能量 $energy · 专注 $focus',
            color: GColors.cyan,
            icon: Icons.bolt_rounded,
            dense: true,
          ),
        GhostIconButton(
          key: const Key('persona_refresh'),
          icon: Icons.refresh_rounded,
          tooltip: '刷新人设与心智',
          accent: GColors.pink,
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
        _buildHeader(app, width),
        Expanded(
          child: ErrorRetryView(
            message: _error ?? '无法加载人格与心智数据',
            onRetry: _load,
          ),
        ),
      ],
    );
  }

  Widget _buildSkeleton(AppController app, double width) {
    final cols = width >= 980 ? 2 : 1;
    final itemW = cols == 2 ? (width - 12) / 2 : width;
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildHeader(app, width),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (var i = 0; i < 3; i++)
                SkeletonBox(width: 104 + i * 10.0, height: 34, radius: 12),
            ],
          ),
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              color: Colors.white.withValues(alpha: 0.03),
              border: Border.all(color: Colors.white.withValues(alpha: 0.06)),
            ),
            child: const Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SkeletonBox(width: 160, height: 16),
                SizedBox(height: 12),
                SkeletonBox(width: double.infinity, height: 54, radius: 12),
                SizedBox(height: 10),
                SkeletonBox(width: 240, height: 12),
              ],
            ),
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              for (var i = 0; i < 4; i++)
                SizedBox(
                  width: itemW,
                  child: Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(20),
                      color: Colors.white.withValues(alpha: 0.03),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: 0.06),
                      ),
                    ),
                    child: const SkeletonPanel(rows: 3, rowHeight: 44),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
