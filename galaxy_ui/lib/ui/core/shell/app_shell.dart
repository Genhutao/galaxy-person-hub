import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/effects/galaxy_backdrop.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';
import 'package:galaxy_ui/ui/features/memory/memory_view.dart';
import 'package:galaxy_ui/ui/features/models/models_view.dart';
import 'package:galaxy_ui/ui/features/overview/overview_view.dart';
import 'package:galaxy_ui/ui/features/persona/persona_view.dart';
import 'package:galaxy_ui/ui/features/qq/qq_view.dart';
import 'package:galaxy_ui/ui/features/system/system_view.dart';
import 'package:galaxy_ui/ui/features/users/users_view.dart';
import 'package:galaxy_ui/ui/features/world/world_view.dart';

class AppShell extends StatefulWidget {
  const AppShell({super.key});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  bool _paletteOpen = false;

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    super.dispose();
  }

  bool _isTyping() {
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx == null) return false;
    return ctx.widget is EditableText || ctx.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    final app = AppScope.of(context, listen: false);
    final keys = HardwareKeyboard.instance;
    final ctrl = keys.isControlPressed || keys.isMetaPressed;
    final shift = keys.isShiftPressed;
    final alt = keys.isAltPressed;
    final key = event.logicalKey;

    if (ctrl && key == LogicalKeyboardKey.keyK) {
      setState(() => _paletteOpen = !_paletteOpen);
      return true;
    }
    if (key == LogicalKeyboardKey.escape) {
      if (_paletteOpen) {
        setState(() => _paletteOpen = false);
        return true;
      }
      return false;
    }
    if (_paletteOpen) return false;
    if (alt && key == LogicalKeyboardKey.keyB) {
      app.toggleSidebar();
      return true;
    }
    if (ctrl && key == LogicalKeyboardKey.keyR) {
      app.refreshAll();
      app.toast('已刷新全部数据', kind: ToastKind.info);
      return true;
    }
    if (!ctrl && !alt && !_isTyping()) {
      final digits = <LogicalKeyboardKey, int>{
        LogicalKeyboardKey.digit1: 0,
        LogicalKeyboardKey.digit2: 1,
        LogicalKeyboardKey.digit3: 2,
        LogicalKeyboardKey.digit4: 3,
        LogicalKeyboardKey.digit5: 4,
        LogicalKeyboardKey.digit6: 5,
        LogicalKeyboardKey.digit7: 6,
        LogicalKeyboardKey.digit8: 7,
        LogicalKeyboardKey.numpad1: 0,
        LogicalKeyboardKey.numpad2: 1,
        LogicalKeyboardKey.numpad3: 2,
        LogicalKeyboardKey.numpad4: 3,
        LogicalKeyboardKey.numpad5: 4,
        LogicalKeyboardKey.numpad6: 5,
        LogicalKeyboardKey.numpad7: 6,
        LogicalKeyboardKey.numpad8: 7,
      };
      final idx = digits[key];
      if (idx != null && !shift) {
        app.selectTab(idx);
        return true;
      }
      if (key == LogicalKeyboardKey.slash) {
        setState(() => _paletteOpen = true);
        return true;
      }
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final width = MediaQuery.sizeOf(context).width;
    final compact = width < 1180;
    if (kDesktopMinimal) return _buildMinimal(context, app, compact);
    final accent = _accentForTab(app.tabId);

    return GalaxyBackdrop(
      accent: accent,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Stack(
          children: [
            Row(
              children: [
                _Sidebar(app: app, compact: compact),
                Expanded(
                  child: Column(
                    children: [
                      _TopBar(app: app, compact: compact, accent: accent, onOpenPalette: () => setState(() => _paletteOpen = true)),
                      Expanded(
                        child: AnimatedSwitcher(
                          duration: const Duration(milliseconds: 420),
                          switchInCurve: Curves.easeOutCubic,
                          switchOutCurve: Curves.easeInCubic,
                          // Default AnimatedSwitcher layout centers the child in a Stack;
                          // short pages (e.g. an empty memory tiers tab) would then float
                          // vertically centered with a large blank gap above. Top-align them.
                          layoutBuilder: (currentChild, previousChildren) => Stack(
                            alignment: Alignment.topLeft,
                            children: <Widget>[
                              ...previousChildren,
                              if (currentChild != null) currentChild,
                            ],
                          ),
                          transitionBuilder: (child, animation) {
                            final fade = FadeTransition(opacity: animation, child: child);
                            final slide = SlideTransition(
                              position: Tween<Offset>(begin: const Offset(0.035, 0.02), end: Offset.zero).animate(animation),
                              child: fade,
                            );
                            return ScaleTransition(scale: Tween<double>(begin: 0.985, end: 1.0).animate(animation), child: slide);
                          },
                          child: KeyedSubtree(key: ValueKey('page_${app.tabId}'), child: _buildPage(app)),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (_paletteOpen)
              _CommandPalette(
                onClose: () => setState(() => _paletteOpen = false),
              ),
            Positioned(right: 18, bottom: 18, child: _ToastHost(app: app)),
          ],
        ),
      ),
    );
  }

  // Desktop minimal shell: quiet surfaces + soft motion. Keeps web layout
  // (and its E2E coordinates) on a separate code path.
  Widget _buildMinimal(BuildContext context, AppController app, bool compact) {
    return GalaxyBackdrop(
      accent: GColors.accent,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Stack(
          children: [
            Row(
              children: [
                _MinimalSidebar(app: app, compact: compact),
                Expanded(
                  child: Column(
                    children: [
                      _MinimalTopBar(
                        app: app,
                        compact: compact,
                        onOpenPalette: () => setState(() => _paletteOpen = true),
                      ),
                      Expanded(
                        child: AnimatedSwitcher(
                          duration: const Duration(milliseconds: 460),
                          switchInCurve: Curves.easeOutCubic,
                          switchOutCurve: Curves.easeInCubic,
                          layoutBuilder: (currentChild, previousChildren) => Stack(
                            alignment: Alignment.topLeft,
                            children: <Widget>[
                              ...previousChildren,
                              if (currentChild != null) currentChild,
                            ],
                          ),
                          transitionBuilder: (child, animation) {
                            final fade = FadeTransition(opacity: animation, child: child);
                            return SlideTransition(
                              position: Tween<Offset>(begin: const Offset(0, 0.012), end: Offset.zero)
                                  .animate(CurvedAnimation(parent: animation, curve: Curves.easeOutCubic)),
                              child: fade,
                            );
                          },
                          child: KeyedSubtree(key: ValueKey('page_${app.tabId}'), child: _buildPage(app)),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (_paletteOpen) _CommandPalette(onClose: () => setState(() => _paletteOpen = false)),
            Positioned(right: 20, bottom: 18, child: _ToastHost(app: app)),
          ],
        ),
      ),
    );
  }

  Widget _buildPage(AppController app) {
    switch (app.tabId) {
      case 'overview':
        return const OverviewView();
      case 'users':
        return const UsersView();
      case 'memory':
        return const MemoryView();
      case 'persona':
        return const PersonaView();
      case 'world':
        return const WorldView();
      case 'qq':
        return const QqBridgeView();
      case 'models':
        return const ModelsView();
      case 'system':
        return const SystemView();
      default:
        return const OverviewView();
    }
  }

  Color _accentForTab(String id) {
    if (kDesktopMinimal) return GColors.accent;
    switch (id) {
      case 'users':
        return GColors.cyan;
      case 'memory':
        return GColors.violet;
      case 'persona':
        return GColors.pink;
      case 'world':
        return GColors.mint;
      case 'qq':
        return GColors.sky;
      case 'models':
        return GColors.amber;
      case 'system':
        return GColors.coral;
      default:
        return GColors.cyan;
    }
  }
}

// ---------------------------------------------------------------------------
// Sidebar
// ---------------------------------------------------------------------------

class _Sidebar extends StatelessWidget {
  final AppController app;
  final bool compact;

  const _Sidebar({required this.app, required this.compact});

  @override
  Widget build(BuildContext context) {
    final collapsed = app.sidebarCollapsed || compact;
    final width = collapsed ? 86.0 : 248.0;
    final activeAccent = _accentFor(app.tabId);

    return AnimatedContainer(
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
      width: width,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [const Color(0xCC0A1126), const Color(0xD2060A18)],
          stops: const [0.0, 1.0],
        ),
        border: Border(right: BorderSide(color: activeAccent.withValues(alpha: 0.16))),
      ),
      child: Column(
        children: [
          SizedBox(
            height: 92,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: collapsed ? 14 : 20),
              child: Row(
                mainAxisAlignment: collapsed ? MainAxisAlignment.center : MainAxisAlignment.start,
                children: [
                  const _OrbitMark(),
                  if (!collapsed) ...[
                    const SizedBox(width: 12),
                    const Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('GALAXY',
                              style: TextStyle(
                                  fontSize: 19, fontWeight: FontWeight.w800, letterSpacing: 3.4, color: GColors.text, height: 1.1)),
                          SizedBox(height: 3),
                          Text('PERSON HUB · 星核',
                              style: TextStyle(fontSize: 9.5, letterSpacing: 1.8, color: GColors.muted, fontWeight: FontWeight.w600)),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (!collapsed)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 2, 20, 10),
              child: Row(
                children: [
                  Expanded(child: Container(height: 1, color: Colors.white.withValues(alpha: 0.07))),
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 10),
                    child: Text('CONSOLE', style: TextStyle(fontSize: 9, letterSpacing: 2.4, color: GColors.muted, fontWeight: FontWeight.w700)),
                  ),
                  Expanded(child: Container(height: 1, color: Colors.white.withValues(alpha: 0.07))),
                ],
              ),
            )
          else
            const SizedBox(height: 8),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              itemCount: AppController.destinations.length,
              itemBuilder: (context, index) {
                final d = AppController.destinations[index];
                final selected = app.tabIndex == index;
                return _NavTile(
                  destination: d,
                  selected: selected,
                  collapsed: collapsed,
                  accent: _accentFor(d.id),
                  onTap: () {
                    if (d.id == 'users' && app.tabId == 'users') app.clearFocusUser();
                    app.selectTab(index);
                  },
                  index: index,
                );
              },
            ),
          ),
          _SidebarFooter(app: app, collapsed: collapsed),
        ],
      ),
    );
  }

  Color _accentFor(String id) {
    switch (id) {
      case 'users':
        return GColors.cyan;
      case 'memory':
        return GColors.violet;
      case 'persona':
        return GColors.pink;
      case 'world':
        return GColors.mint;
      case 'qq':
        return GColors.sky;
      case 'models':
        return GColors.amber;
      case 'system':
        return GColors.coral;
      default:
        return GColors.cyan;
    }
  }
}

class _OrbitMark extends StatefulWidget {
  const _OrbitMark();

  @override
  State<_OrbitMark> createState() => _OrbitMarkState();
}

class _OrbitMarkState extends State<_OrbitMark> with SingleTickerProviderStateMixin {
  late final AnimationController _c;

  @override
  void initState() {
    super.initState();
    _c = AnimationController(vsync: this, duration: const Duration(seconds: 14))..repeat();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 46,
      height: 46,
      child: AnimatedBuilder(
        animation: _c,
        builder: (context, _) {
          return Stack(
            alignment: Alignment.center,
            children: [
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: const RadialGradient(colors: [Color(0x5538E8FF), Color(0x00050814)]),
                  border: Border.all(color: GColors.cyan.withValues(alpha: 0.25)),
                ),
              ),
              Transform.rotate(
                angle: _c.value * 2 * math.pi,
                child: Transform.rotate(
                  angle: 0.5,
                  child: SizedBox(
                    width: 38,
                    height: 38,
                    child: Stack(
                      children: [
                        Align(
                          alignment: Alignment.centerLeft,
                          child: Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: GColors.cyan,
                              boxShadow: [BoxShadow(color: GColors.cyan.withValues(alpha: 0.8), blurRadius: 10)],
                            ),
                          ),
                        ),
                        Align(
                          alignment: Alignment.bottomRight,
                          child: Container(
                            width: 5,
                            height: 5,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: GColors.pink,
                              boxShadow: [BoxShadow(color: GColors.pink.withValues(alpha: 0.8), blurRadius: 8)],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              Container(
                width: 15,
                height: 15,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: const LinearGradient(colors: [GColors.cyan, GColors.violet]),
                  boxShadow: [BoxShadow(color: GColors.cyan.withValues(alpha: 0.65), blurRadius: 14)],
                ),
                child: const Icon(Icons.auto_awesome, size: 9, color: Color(0xFF04121C)),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _NavTile extends StatefulWidget {
  final NavDestination destination;
  final bool selected;
  final bool collapsed;
  final Color accent;
  final VoidCallback onTap;
  final int index;

  const _NavTile({
    required this.destination,
    required this.selected,
    required this.collapsed,
    required this.accent,
    required this.onTap,
    required this.index,
  });

  @override
  State<_NavTile> createState() => _NavTileState();
}

class _NavTileState extends State<_NavTile> {
  bool _hover = false;
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    Future.delayed(Duration(milliseconds: 40 * widget.index), () {
      if (mounted) setState(() => _visible = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    final accent = widget.accent;
    final content = AnimatedContainer(
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      height: 52,
      margin: const EdgeInsets.only(bottom: 6),
      padding: EdgeInsets.symmetric(horizontal: widget.collapsed ? 0 : 12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        gradient: selected
            ? LinearGradient(colors: [accent.withValues(alpha: 0.22), accent.withValues(alpha: 0.06)])
            : (_hover ? LinearGradient(colors: [Colors.white.withValues(alpha: 0.07), Colors.white.withValues(alpha: 0.02)]) : null),
        border: Border.all(color: selected ? accent.withValues(alpha: 0.5) : (_hover ? Colors.white.withValues(alpha: 0.12) : Colors.transparent)),
        boxShadow: selected ? [BoxShadow(color: accent.withValues(alpha: 0.24), blurRadius: 18, offset: const Offset(0, 4))] : null,
      ),
      child: Row(
        mainAxisAlignment: widget.collapsed ? MainAxisAlignment.center : MainAxisAlignment.start,
        children: [
          if (selected && !widget.collapsed)
            Container(
              width: 3,
              height: 22,
              margin: const EdgeInsets.only(right: 9),
              decoration: BoxDecoration(
                color: accent,
                borderRadius: BorderRadius.circular(4),
                boxShadow: [BoxShadow(color: accent.withValues(alpha: 0.9), blurRadius: 10)],
              ),
            ),
          Icon(widget.destination.icon, size: 19, color: selected ? accent : (_hover ? GColors.text : GColors.textSoft)),
          if (!widget.collapsed) ...[
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.destination.label,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: selected ? GColors.text : GColors.textSoft,
                    ),
                  ),
                  Text(
                    widget.destination.caption,
                    style: TextStyle(fontSize: 9.5, color: selected ? accent.withValues(alpha: 0.85) : GColors.muted, letterSpacing: 0.4),
                  ),
                ],
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: selected ? accent.withValues(alpha: 0.16) : Colors.white.withValues(alpha: 0.05),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(widget.destination.shortcut,
                  style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: selected ? accent : GColors.muted)),
            ),
          ],
        ],
      ),
    );

    final tile = Tooltip(
      message: widget.collapsed ? '${widget.destination.label}  (${widget.destination.shortcut})' : '',
      waitDuration: const Duration(milliseconds: 400),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: widget.onTap, child: content),
      ),
    );

    return AnimatedOpacity(
      opacity: _visible ? 1 : 0,
      duration: const Duration(milliseconds: 320),
      curve: Curves.easeOut,
      child: AnimatedSlide(
        offset: _visible ? Offset.zero : const Offset(-0.12, 0),
        duration: const Duration(milliseconds: 320),
        curve: Curves.easeOutCubic,
        child: tile,
      ),
    );
  }
}

class _SidebarFooter extends StatelessWidget {
  final AppController app;
  final bool collapsed;

  const _SidebarFooter({required this.app, required this.collapsed});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(collapsed ? 12 : 16, 8, collapsed ? 12 : 16, 16),
      child: Column(
        children: [
          if (!collapsed)
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                color: Colors.white.withValues(alpha: 0.035),
                border: Border.all(color: Colors.white.withValues(alpha: 0.07)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      _PulseDot(color: app.hubHealthy ? GColors.mint : GColors.coral, size: 7),
                      const SizedBox(width: 7),
                      Text(app.hubHealthy ? '星核在线' : '星核离线',
                          style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: app.hubHealthy ? GColors.mint : GColors.coral)),
                      const Spacer(),
                      Text('v${app.hubInfo['version'] ?? '1.0.0'}', style: const TextStyle(fontSize: 10, color: GColors.muted)),
                    ],
                  ),
                  const SizedBox(height: 9),
                  Row(
                    children: [
                      _MiniService(label: 'Phone', ok: app.phoneHealthy),
                      const SizedBox(width: 8),
                      _MiniService(label: 'QQ', ok: app.qqHealthy),
                      const SizedBox(width: 8),
                      _MiniService(label: 'Gateway', ok: app.gatewayHealthy),
                    ],
                  ),
                ],
              ),
            ),
          const SizedBox(height: 8),
          InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: app.toggleSidebar,
            child: Container(
              height: 36,
              width: double.infinity,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                color: Colors.white.withValues(alpha: 0.035),
                border: Border.all(color: Colors.white.withValues(alpha: 0.06)),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(app.sidebarCollapsed ? Icons.chevron_right_rounded : Icons.chevron_left_rounded, size: 18, color: GColors.muted),
                  if (!collapsed) ...[
                    const SizedBox(width: 4),
                    const Text('收起侧栏', style: TextStyle(fontSize: 11, color: GColors.muted)),
                    const Spacer(),
                    const KbdChip('Alt+B'),
                    const SizedBox(width: 6),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MiniService extends StatelessWidget {
  final String label;
  final bool ok;
  const _MiniService({required this.label, required this.ok});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 5,
          height: 5,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: ok ? GColors.mint : GColors.coral,
            boxShadow: [BoxShadow(color: (ok ? GColors.mint : GColors.coral).withValues(alpha: 0.7), blurRadius: 6)],
          ),
        ),
        const SizedBox(width: 4),
        Text(label, style: TextStyle(fontSize: 9.5, color: ok ? GColors.textSoft : GColors.muted)),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Top bar
// ---------------------------------------------------------------------------

class _TopBar extends StatefulWidget {
  final AppController app;
  final bool compact;
  final Color accent;
  final VoidCallback onOpenPalette;

  const _TopBar({required this.app, required this.compact, required this.accent, required this.onOpenPalette});

  @override
  State<_TopBar> createState() => _TopBarState();
}

class _TopBarState extends State<_TopBar> {
  final TextEditingController _search = TextEditingController();
  Timer? _clock;
  DateTime _now = DateTime.now();

  @override
  void initState() {
    super.initState();
    _clock = Timer.periodic(const Duration(seconds: 20), (_) {
      if (mounted) setState(() => _now = DateTime.now());
    });
  }

  @override
  void dispose() {
    _clock?.cancel();
    _search.dispose();
    super.dispose();
  }

  String _fmtNow(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    final d = app.destination;
    return Container(
      height: 76,
      padding: const EdgeInsets.symmetric(horizontal: 24),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: Colors.white.withValues(alpha: 0.06))),
        gradient: LinearGradient(colors: [const Color(0x66080E20), const Color(0x22080E20)]),
      ),
      child: Row(
        children: [
          Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: widget.accent,
                      boxShadow: [BoxShadow(color: widget.accent.withValues(alpha: 0.9), blurRadius: 8)],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(d.label, style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w800, color: GColors.text, letterSpacing: 0.4)),
                  const SizedBox(width: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: widget.accent.withValues(alpha: 0.10),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: widget.accent.withValues(alpha: 0.25)),
                    ),
                    child: Text(d.caption.toUpperCase(),
                        style: TextStyle(fontSize: 8.5, letterSpacing: 1.3, fontWeight: FontWeight.w700, color: widget.accent)),
                  ),
                ],
              ),
              const SizedBox(height: 3),
              Text(_subtitleFor(d.id), style: const TextStyle(fontSize: 11, color: GColors.muted, letterSpacing: 0.2)),
            ],
          ),
          const Spacer(),
          if (!widget.compact)
            _TopSearch(
              controller: _search,
              onSubmitted: (q) {
                app.searchUsers(q);
              },
            ),
          if (!widget.compact) const SizedBox(width: 12),
          _HealthChips(app: app, compact: widget.compact),
          const SizedBox(width: 10),
          Tooltip(
            message: '打开命令面板 (Ctrl+K)',
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: widget.onOpenPalette,
              child: Container(
                height: 36,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  color: Colors.white.withValues(alpha: 0.04),
                  border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
                ),
                child: Row(
                  children: const [
                    Icon(Icons.search_rounded, size: 15, color: GColors.textSoft),
                    SizedBox(width: 6),
                    KbdChip('Ctrl K'),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Tooltip(
            message: '刷新全部数据 (Ctrl+R)',
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: () {
                app.refreshAll();
                app.toast('已刷新全部数据', kind: ToastKind.success);
              },
              child: Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  color: Colors.white.withValues(alpha: 0.04),
                  border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
                ),
                child: AnimatedRotation(
                  turns: app.refreshing ? 0.5 : 0,
                  duration: const Duration(milliseconds: 600),
                  child: Icon(Icons.refresh_rounded, size: 17, color: app.refreshing ? widget.accent : GColors.textSoft),
                ),
              ),
            ),
          ),
          const SizedBox(width: 14),
          if (!widget.compact)
            Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(_fmtNow(_now), style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: GColors.text, fontFeatures: [FontFeature.tabularFigures()])),
                Text('本机时间', style: const TextStyle(fontSize: 9, color: GColors.muted, letterSpacing: 0.6)),
              ],
            ),
        ],
      ),
    );
  }

  String _subtitleFor(String id) {
    switch (id) {
      case 'overview':
        return '星核状态、服务健康与近期动态一览';
      case 'users':
        return '联系人星图 · 拖拽分组 · 亲密度与信任关系管理';
      case 'memory':
        return 'L1–L3 记忆分层 · 知识卡片 · L4 核心审计与回滚';
      case 'persona':
        return '人格九组参数 · 提案确认 · 心智与情绪状态';
      case 'world':
        return '分层世界 · 环境与位置 · 模拟手机实时屏幕';
      case 'qq':
        return '官方 QQ / NeroNet 管理 · 扫码登录 · 受控注入与 OneBot';
      case 'models':
        return '直连 Provider · 主模型与代理路由 · 调用与测试';
      case 'system':
        return '事件流 · Outbox · 动作账本 · 维护与重置';
      default:
        return '';
    }
  }
}

class _TopSearch extends StatelessWidget {
  final TextEditingController controller;
  final ValueChanged<String> onSubmitted;

  const _TopSearch({required this.controller, required this.onSubmitted});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 250,
      height: 38,
      child: TextField(
        controller: controller,
        onSubmitted: onSubmitted,
        style: const TextStyle(fontSize: 12.5, color: GColors.text),
        decoration: InputDecoration(
          hintText: '搜索用户 / 标签 / QQ 号…',
          hintStyle: const TextStyle(fontSize: 12, color: GColors.muted),
          prefixIcon: const Icon(Icons.travel_explore_rounded, size: 16, color: GColors.muted),
          prefixIconConstraints: const BoxConstraints(minWidth: 36),
          contentPadding: const EdgeInsets.symmetric(vertical: 8, horizontal: 10),
          filled: true,
          fillColor: Colors.white.withValues(alpha: 0.04),
          enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(11), borderSide: BorderSide(color: Colors.white.withValues(alpha: 0.08))),
          focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(11), borderSide: BorderSide(color: GColors.cyan.withValues(alpha: 0.6))),
        ),
      ),
    );
  }
}

class _HealthChips extends StatelessWidget {
  final AppController app;
  final bool compact;

  const _HealthChips({required this.app, required this.compact});

  @override
  Widget build(BuildContext context) {
    final items = <(String, bool, String)>[
      ('Hub', app.hubHealthy, '星核 Core · :18093'),
      ('Phone', app.phoneHealthy, '手机运行时 · :18094'),
      ('QQ', app.qqHealthy, 'QQ 桥接 · :18095'),
      ('UI', app.gatewayHealthy, '独立网关 · :18096'),
    ];
    return Row(
      children: [
        for (final it in items)
          Padding(
            padding: const EdgeInsets.only(right: 6),
            child: Tooltip(
              message: '${it.$3} · ${it.$2 ? '在线' : '离线'}',
              child: Container(
                height: 30,
                padding: EdgeInsets.symmetric(horizontal: compact ? 7 : 9),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(9),
                  color: (it.$2 ? GColors.mint : GColors.coral).withValues(alpha: 0.07),
                  border: Border.all(color: (it.$2 ? GColors.mint : GColors.coral).withValues(alpha: 0.25)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _PulseDot(color: it.$2 ? GColors.mint : GColors.coral, size: 6, pulse: it.$2),
                    if (!compact) ...[
                      const SizedBox(width: 5),
                      Text(it.$1, style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: it.$2 ? GColors.mint : GColors.coral)),
                    ],
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _PulseDot extends StatefulWidget {
  final Color color;
  final double size;
  final bool pulse;

  const _PulseDot({required this.color, this.size = 6, this.pulse = true});

  @override
  State<_PulseDot> createState() => _PulseDotState();
}

class _PulseDotState extends State<_PulseDot> with SingleTickerProviderStateMixin {
  late final AnimationController _c;

  @override
  void initState() {
    super.initState();
    _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800));
    if (widget.pulse) _c.repeat();
  }

  @override
  void didUpdateWidget(covariant _PulseDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.pulse && !_c.isAnimating) _c.repeat();
    if (!widget.pulse && _c.isAnimating) _c.stop();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) {
        final glow = 0.35 + 0.65 * (1 - Curves.easeOut.transform(_c.value));
        return Container(
          width: widget.size,
          height: widget.size,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: widget.color,
            boxShadow: widget.pulse ? [BoxShadow(color: widget.color.withValues(alpha: glow * 0.8), blurRadius: 4 + 7 * glow, spreadRadius: 0.4)] : null,
          ),
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Toasts
// ---------------------------------------------------------------------------

class _ToastHost extends StatelessWidget {
  final AppController app;
  const _ToastHost({required this.app});

  @override
  Widget build(BuildContext context) {
    if (app.toasts.isEmpty) return const SizedBox.shrink();
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 420),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          for (final t in app.toasts)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: _ToastCard(message: t, onDismiss: () => app.dismissToast(t.id)),
            ),
        ],
      ),
    );
  }
}

class _ToastCard extends StatefulWidget {
  final ToastMessage message;
  final VoidCallback onDismiss;

  const _ToastCard({required this.message, required this.onDismiss});

  @override
  State<_ToastCard> createState() => _ToastCardState();
}

class _ToastCardState extends State<_ToastCard> with SingleTickerProviderStateMixin {
  late final AnimationController _c;

  @override
  void initState() {
    super.initState();
    _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 280), value: 0)..forward();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final m = widget.message;
    final (color, icon) = switch (m.kind) {
      ToastKind.success => (GColors.mint, Icons.check_circle_rounded),
      ToastKind.warning => (GColors.amber, Icons.warning_amber_rounded),
      ToastKind.error => (GColors.coral, Icons.error_outline_rounded),
      ToastKind.info => (GColors.cyan, Icons.info_outline_rounded),
    };
    if (kDesktopMinimal) {
      return FadeTransition(
        opacity: _c,
        child: SlideTransition(
          position: Tween<Offset>(begin: const Offset(0, 0.12), end: Offset.zero)
              .animate(CurvedAnimation(parent: _c, curve: Curves.easeOutCubic)),
          child: Container(
            constraints: const BoxConstraints(minWidth: 220, maxWidth: 420),
            padding: const EdgeInsets.fromLTRB(13, 10, 6, 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              color: const Color(0xF21B1D22),
              border: Border.all(color: Colors.white.withValues(alpha: 0.09)),
              boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.5), blurRadius: 28, offset: const Offset(0, 12))],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 16, color: Color.lerp(color, GColors.text, 0.18)),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(m.text, style: const TextStyle(fontSize: 12.2, color: GColors.text, height: 1.4, fontWeight: FontWeight.w500)),
                ),
                if (m.actionLabel != null && m.onAction != null)
                  Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: TextButton(
                      onPressed: () {
                        m.onAction!.call();
                        widget.onDismiss();
                      },
                      style: TextButton.styleFrom(
                        foregroundColor: GColors.accent,
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: Text(m.actionLabel!, style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: GColors.accent)),
                    ),
                  ),
                IconButton(
                  onPressed: widget.onDismiss,
                  icon: const Icon(Icons.close_rounded, size: 14, color: GColors.muted),
                  padding: const EdgeInsets.all(6),
                  constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
                  tooltip: '关闭',
                ),
              ],
            ),
          ),
        ),
      );
    }
    return ScaleTransition(
      scale: CurvedAnimation(parent: _c, curve: Curves.easeOutBack),
      child: FadeTransition(
        opacity: _c,
        child: Container(
          constraints: const BoxConstraints(minWidth: 240, maxWidth: 420),
          padding: const EdgeInsets.fromLTRB(14, 11, 8, 11),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            gradient: const LinearGradient(colors: [Color(0xF5142144), Color(0xF50C142B)]),
            border: Border.all(color: color.withValues(alpha: 0.45)),
            boxShadow: [
              BoxShadow(color: Colors.black.withValues(alpha: 0.45), blurRadius: 24, offset: const Offset(0, 10)),
              BoxShadow(color: color.withValues(alpha: 0.18), blurRadius: 26),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 17, color: color),
              const SizedBox(width: 9),
              Flexible(
                child: Text(m.text, style: const TextStyle(fontSize: 12.5, color: GColors.text, height: 1.4, fontWeight: FontWeight.w500)),
              ),
              if (m.actionLabel != null && m.onAction != null)
                Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: TextButton(
                    onPressed: () {
                      m.onAction!.call();
                      widget.onDismiss();
                    },
                    style: TextButton.styleFrom(
                      foregroundColor: color,
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: Text(m.actionLabel!, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: color)),
                  ),
                ),
              IconButton(
                onPressed: widget.onDismiss,
                icon: const Icon(Icons.close_rounded, size: 15, color: GColors.muted),
                padding: const EdgeInsets.all(6),
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                tooltip: '关闭',
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Command palette
// ---------------------------------------------------------------------------

class _CommandPalette extends StatefulWidget {
  final VoidCallback onClose;

  const _CommandPalette({required this.onClose});

  @override
  State<_CommandPalette> createState() => _CommandPaletteState();
}

class _PaletteEntry {
  final IconData icon;
  final String title;
  final String subtitle;
  final Color color;
  final VoidCallback onRun;

  const _PaletteEntry({required this.icon, required this.title, required this.subtitle, required this.color, required this.onRun});
}

class _CommandPaletteState extends State<_CommandPalette> with SingleTickerProviderStateMixin {
  late final AnimationController _c;
  final TextEditingController _query = TextEditingController();
  final FocusNode _focus = FocusNode();
  List<UserProfile> _users = const [];
  bool _loadingUsers = true;
  int _selected = 0;
  String _q = '';

  @override
  void initState() {
    super.initState();
    _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 220))..forward();
    WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
    _loadUsers();
  }

  Future<void> _loadUsers() async {
    try {
      final res = await AppScope.of(context, listen: false).repo.fetchUsers();
      if (!mounted) return;
      setState(() {
        _users = res.items;
        _loadingUsers = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loadingUsers = false);
    }
  }

  @override
  void dispose() {
    _c.dispose();
    _query.dispose();
    _focus.dispose();
    super.dispose();
  }

  List<_PaletteEntry> _entries(BuildContext context, AppController app) {
    final q = _q.toLowerCase();
    bool match(String s) => q.isEmpty || s.toLowerCase().contains(q);
    final out = <_PaletteEntry>[];
    for (var i = 0; i < AppController.destinations.length; i++) {
      final d = AppController.destinations[i];
      if (match('${d.label} ${d.caption}')) {
        out.add(_PaletteEntry(
          icon: d.icon,
          title: d.label,
          subtitle: '${d.caption} · 按 ${d.shortcut} 直达',
          color: GColors.cyan,
          onRun: () {
            widget.onClose();
            app.selectTab(i);
          },
        ));
      }
    }
    if (match('新建用户 添加联系人 new user 创建')) {
      out.add(_PaletteEntry(
        icon: Icons.person_add_alt_1_rounded,
        title: '新建用户档案',
        subtitle: '创建自定义联系人 / 群聊资料',
        color: GColors.mint,
        onRun: () {
          widget.onClose();
          app.openUser(AppController.newUserSignal);
        },
      ));
    }
    if (match('刷新 refresh')) {
      out.add(_PaletteEntry(
        icon: Icons.refresh_rounded,
        title: '刷新全部数据',
        subtitle: '重新拉取所有服务状态',
        color: GColors.sky,
        onRun: () {
          widget.onClose();
          app.refreshAll();
          app.toast('已刷新全部数据', kind: ToastKind.success);
        },
      ));
    }
    if (match('toggle sidebar 侧栏 折叠')) {
      out.add(_PaletteEntry(
        icon: Icons.view_sidebar_rounded,
        title: '切换侧栏折叠',
        subtitle: 'Alt+B',
        color: GColors.violet,
        onRun: () {
          widget.onClose();
          app.toggleSidebar();
        },
      ));
    }
    if (match('重置布局 reset layout')) {
      out.add(_PaletteEntry(
        icon: Icons.dashboard_customize_rounded,
        title: '重置界面布局',
        subtitle: '恢复星图节点、卡片顺序与面板默认位置',
        color: GColors.amber,
        onRun: () {
          widget.onClose();
          app.resetLayouts();
        },
      ));
    }
    for (final u in _users) {
      if (_q.isEmpty || u.displayName.toLowerCase().contains(q) || u.profileKey.toLowerCase().contains(q) || u.externalId.contains(q)) {
        out.add(_PaletteEntry(
          icon: u.isSelf ? Icons.auto_awesome_rounded : (u.isGroup ? Icons.groups_rounded : Icons.person_rounded),
          title: u.displayName,
          subtitle: '${u.kindLabel} · ${u.groupLabel}${u.externalId.isNotEmpty ? ' · ${u.externalId}' : ''}',
          color: GColors.accentFor(u.paletteIndex),
          onRun: () {
            widget.onClose();
            app.openUser(u.profileKey);
          },
        ));
      }
    }
    return out;
  }

  void _onQueryChanged(String v) {
    setState(() {
      _q = v.trim();
      _selected = 0;
    });
  }

  void _onKey(KeyEvent event, List<_PaletteEntry> entries) {
    if (event is! KeyDownEvent) return;
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      setState(() => _selected = entries.isEmpty ? 0 : (_selected + 1) % entries.length);
    } else if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      setState(() => _selected = entries.isEmpty ? 0 : (_selected - 1 + entries.length) % entries.length);
    } else if (event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.numpadEnter) {
      if (entries.isNotEmpty) {
        final e = entries[_selected.clamp(0, entries.length - 1)];
        e.onRun();
      }
    }
  }

  Widget _buildMinimalPalette(BuildContext context, AppController app, List<_PaletteEntry> entries) {
    return Positioned.fill(
      child: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              onTap: widget.onClose,
              child: Container(color: Colors.black.withValues(alpha: 0.52)),
            ),
          ),
          Align(
            alignment: const Alignment(0, -0.58),
            child: FadeTransition(
              opacity: _c,
              child: SlideTransition(
                position: Tween<Offset>(begin: const Offset(0, 0.02), end: Offset.zero)
                    .animate(CurvedAnimation(parent: _c, curve: Curves.easeOutCubic)),
                child: Focus(
                  onKeyEvent: (node, event) {
                    _onKey(event, entries);
                    return event is KeyDownEvent &&
                            (event.logicalKey == LogicalKeyboardKey.arrowDown ||
                                event.logicalKey == LogicalKeyboardKey.arrowUp ||
                                event.logicalKey == LogicalKeyboardKey.enter)
                        ? KeyEventResult.handled
                        : KeyEventResult.ignored;
                  },
                  child: Material(
                    color: Colors.transparent,
                    child: Container(
                      width: 620,
                      constraints: const BoxConstraints(maxHeight: 500),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(18),
                        gradient: const LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Color(0xFF181A1F), Color(0xFF121418)]),
                        border: Border.all(color: Colors.white.withValues(alpha: 0.09)),
                        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.6), blurRadius: 54, offset: const Offset(0, 26))],
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(16, 12, 12, 10),
                            child: Row(
                              children: [
                                const Icon(Icons.search_rounded, color: GColors.muted, size: 17),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: TextField(
                                    controller: _query,
                                    focusNode: _focus,
                                    onChanged: _onQueryChanged,
                                    style: const TextStyle(fontSize: 14.5, color: GColors.text),
                                    decoration: const InputDecoration(
                                      hintText: '搜索页面、用户、操作…',
                                      hintStyle: TextStyle(color: GColors.muted, fontSize: 13.5),
                                      filled: false,
                                      border: InputBorder.none,
                                      enabledBorder: InputBorder.none,
                                      focusedBorder: InputBorder.none,
                                      contentPadding: EdgeInsets.zero,
                                      isDense: true,
                                    ),
                                  ),
                                ),
                                const KbdChip('Esc'),
                              ],
                            ),
                          ),
                          const Divider(height: 1, color: Color(0x14FFFFFF)),
                          Flexible(
                            child: entries.isEmpty
                                ? Padding(
                                    padding: const EdgeInsets.all(26),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(_loadingUsers ? Icons.hourglass_top_rounded : Icons.search_off_rounded, color: GColors.muted, size: 24),
                                        const SizedBox(height: 8),
                                        Text(_loadingUsers ? '正在同步用户目录…' : '没有匹配的页面或用户',
                                            style: const TextStyle(fontSize: 12, color: GColors.muted)),
                                      ],
                                    ),
                                  )
                                : ListView.builder(
                                    shrinkWrap: true,
                                    padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 7),
                                    itemCount: entries.length,
                                    itemBuilder: (context, i) {
                                      final e = entries[i];
                                      final sel = i == _selected;
                                      return MouseRegion(
                                        cursor: SystemMouseCursors.click,
                                        onEnter: (_) => setState(() => _selected = i),
                                        child: GestureDetector(
                                          behavior: HitTestBehavior.opaque,
                                          onTap: e.onRun,
                                          child: AnimatedContainer(
                                            duration: const Duration(milliseconds: 140),
                                            margin: const EdgeInsets.symmetric(vertical: 1.5),
                                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                            decoration: BoxDecoration(
                                              borderRadius: BorderRadius.circular(9),
                                              color: sel ? GColors.accent.withValues(alpha: 0.075) : Colors.transparent,
                                            ),
                                            child: Row(
                                              children: [
                                                Icon(e.icon, size: 16, color: sel ? GColors.accent : GColors.muted),
                                                const SizedBox(width: 10),
                                                Expanded(
                                                  child: Column(
                                                    crossAxisAlignment: CrossAxisAlignment.start,
                                                    children: [
                                                      Text(e.title, style: TextStyle(fontSize: 12.8, fontWeight: FontWeight.w600, color: sel ? GColors.text : GColors.textSoft)),
                                                      Text(e.subtitle, style: const TextStyle(fontSize: 10.2, color: GColors.muted), maxLines: 1, overflow: TextOverflow.ellipsis),
                                                    ],
                                                  ),
                                                ),
                                                if (sel) const Icon(Icons.keyboard_return_rounded, size: 14, color: GColors.accent),
                                              ],
                                            ),
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                            decoration: const BoxDecoration(
                              color: Color(0x08FFFFFF),
                              borderRadius: BorderRadius.vertical(bottom: Radius.circular(18)),
                              border: Border(top: BorderSide(color: Color(0x12FFFFFF))),
                            ),
                            child: Row(
                              children: const [
                                KbdChip('↑↓'),
                                SizedBox(width: 5),
                                Text('选择', style: TextStyle(fontSize: 9.8, color: GColors.muted)),
                                SizedBox(width: 12),
                                KbdChip('Enter'),
                                SizedBox(width: 5),
                                Text('打开', style: TextStyle(fontSize: 9.8, color: GColors.muted)),
                                Spacer(),
                                Text('工作台命令', style: TextStyle(fontSize: 9.5, letterSpacing: 1.2, color: GColors.muted, fontWeight: FontWeight.w600)),
                              ],
                            ),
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
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final entries = _entries(context, app);
    if (_selected >= entries.length) _selected = entries.isEmpty ? 0 : entries.length - 1;
    if (kDesktopMinimal) return _buildMinimalPalette(context, app, entries);

    return Positioned.fill(
      child: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              onTap: widget.onClose,
              child: Container(color: Colors.black.withValues(alpha: 0.55)),
            ),
          ),
          Align(
            alignment: const Alignment(0, -0.62),
            child: FadeTransition(
              opacity: _c,
              child: ScaleTransition(
                scale: Tween<double>(begin: 0.94, end: 1).animate(CurvedAnimation(parent: _c, curve: Curves.easeOutBack)),
                child: Focus(
                  onKeyEvent: (node, event) {
                    _onKey(event, entries);
                    return event is KeyDownEvent &&
                            (event.logicalKey == LogicalKeyboardKey.arrowDown ||
                                event.logicalKey == LogicalKeyboardKey.arrowUp ||
                                event.logicalKey == LogicalKeyboardKey.enter)
                        ? KeyEventResult.handled
                        : KeyEventResult.ignored;
                  },
                  child: Material(
                    color: Colors.transparent,
                    child: Container(
                      width: 640,
                      constraints: const BoxConstraints(maxHeight: 530),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(22),
                        gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xFC121D3D), Color(0xFC0A1128)]),
                        border: Border.all(color: GColors.cyan.withValues(alpha: 0.4)),
                        boxShadow: [
                          BoxShadow(color: Colors.black.withValues(alpha: 0.6), blurRadius: 50, offset: const Offset(0, 24)),
                          BoxShadow(color: GColors.cyan.withValues(alpha: 0.16), blurRadius: 60),
                        ],
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(18, 14, 14, 12),
                            child: Row(
                              children: [
                                const Icon(Icons.auto_awesome_rounded, color: GColors.cyan, size: 18),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: TextField(
                                    controller: _query,
                                    focusNode: _focus,
                                    onChanged: _onQueryChanged,
                                    style: const TextStyle(fontSize: 15, color: GColors.text),
                                    decoration: const InputDecoration(
                                      hintText: '搜索页面、用户、操作…',
                                      hintStyle: TextStyle(color: GColors.muted, fontSize: 14),
                                      filled: false,
                                      border: InputBorder.none,
                                      enabledBorder: InputBorder.none,
                                      focusedBorder: InputBorder.none,
                                      contentPadding: EdgeInsets.zero,
                                      isDense: true,
                                    ),
                                  ),
                                ),
                                const KbdChip('Esc'),
                              ],
                            ),
                          ),
                          const Divider(height: 1, color: GColors.stroke),
                          Flexible(
                            child: entries.isEmpty
                                ? Padding(
                                    padding: const EdgeInsets.all(28),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(_loadingUsers ? Icons.hourglass_top_rounded : Icons.search_off_rounded, color: GColors.muted, size: 28),
                                        const SizedBox(height: 10),
                                        Text(_loadingUsers ? '正在同步用户目录…' : '没有匹配的页面或用户',
                                            style: const TextStyle(fontSize: 12.5, color: GColors.muted)),
                                      ],
                                    ),
                                  )
                                : ListView.builder(
                                    shrinkWrap: true,
                                    padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 8),
                                    itemCount: entries.length,
                                    itemBuilder: (context, i) {
                                      final e = entries[i];
                                      final sel = i == _selected;
                                      return MouseRegion(
                                        cursor: SystemMouseCursors.click,
                                        onEnter: (_) => setState(() => _selected = i),
                                        child: GestureDetector(
                                          behavior: HitTestBehavior.opaque,
                                          onTap: e.onRun,
                                          child: AnimatedContainer(
                                            duration: const Duration(milliseconds: 120),
                                            margin: const EdgeInsets.symmetric(vertical: 2),
                                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                                            decoration: BoxDecoration(
                                              borderRadius: BorderRadius.circular(12),
                                              color: sel ? e.color.withValues(alpha: 0.14) : Colors.transparent,
                                              border: Border.all(color: sel ? e.color.withValues(alpha: 0.4) : Colors.transparent),
                                            ),
                                            child: Row(
                                              children: [
                                                Container(
                                                  width: 32,
                                                  height: 32,
                                                  decoration: BoxDecoration(
                                                    borderRadius: BorderRadius.circular(9),
                                                    color: e.color.withValues(alpha: 0.13),
                                                    border: Border.all(color: e.color.withValues(alpha: 0.3)),
                                                  ),
                                                  child: Icon(e.icon, size: 16, color: e.color),
                                                ),
                                                const SizedBox(width: 11),
                                                Expanded(
                                                  child: Column(
                                                    crossAxisAlignment: CrossAxisAlignment.start,
                                                    children: [
                                                      Text(e.title, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: sel ? GColors.text : GColors.textSoft)),
                                                      Text(e.subtitle, style: const TextStyle(fontSize: 10.5, color: GColors.muted), maxLines: 1, overflow: TextOverflow.ellipsis),
                                                    ],
                                                  ),
                                                ),
                                                if (sel) Icon(Icons.keyboard_return_rounded, size: 15, color: e.color),
                                              ],
                                            ),
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.025),
                              borderRadius: const BorderRadius.vertical(bottom: Radius.circular(22)),
                              border: const Border(top: BorderSide(color: GColors.stroke)),
                            ),
                            child: Row(
                              children: const [
                                KbdChip('↑↓'),
                                SizedBox(width: 5),
                                Text('选择', style: TextStyle(fontSize: 10, color: GColors.muted)),
                                SizedBox(width: 12),
                                KbdChip('Enter'),
                                SizedBox(width: 5),
                                Text('打开', style: TextStyle(fontSize: 10, color: GColors.muted)),
                                Spacer(),
                                Text('GALAXY COMMAND', style: TextStyle(fontSize: 9, letterSpacing: 1.8, color: GColors.muted, fontWeight: FontWeight.w700)),
                              ],
                            ),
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
      ),
    );
  }
}

// ===========================================================================
// Desktop minimal shell (compile-time DESKTOP_SKIN) — quiet, soft-motion skin
// ===========================================================================

class _MinimalSidebar extends StatelessWidget {
  final AppController app;
  final bool compact;

  const _MinimalSidebar({required this.app, required this.compact});

  @override
  Widget build(BuildContext context) {
    final collapsed = app.sidebarCollapsed || compact;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
      width: collapsed ? 74 : 226,
      decoration: const BoxDecoration(
        color: Color(0xB30C0D10),
        border: Border(right: BorderSide(color: Color(0x12FFFFFF))),
      ),
      child: Column(
        children: [
          SizedBox(
            height: 80,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: collapsed ? 0 : 18),
              child: Row(
                mainAxisAlignment: collapsed ? MainAxisAlignment.center : MainAxisAlignment.start,
                children: [
                  const _MinimalBrandMark(),
                  if (!collapsed) ...[
                    const SizedBox(width: 11),
                    const Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('Galaxy', style: TextStyle(fontSize: 18.5, fontWeight: FontWeight.w700, letterSpacing: 0.2, color: GColors.text, height: 1.15)),
                          SizedBox(height: 2),
                          Text('PERSON HUB', style: TextStyle(fontSize: 8.6, letterSpacing: 1.9, color: GColors.muted, fontWeight: FontWeight.w600)),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (!collapsed)
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 2, 20, 6),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('工作台', style: TextStyle(fontSize: 9.2, letterSpacing: 1.8, color: Color(0xFF686761), fontWeight: FontWeight.w600)),
              ),
            )
          else
            const SizedBox(height: 6),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              itemCount: AppController.destinations.length,
              itemBuilder: (context, index) {
                final d = AppController.destinations[index];
                return _MinimalNavTile(
                  destination: d,
                  selected: app.tabIndex == index,
                  collapsed: collapsed,
                  onTap: () {
                    if (d.id == 'users' && app.tabId == 'users') app.clearFocusUser();
                    app.selectTab(index);
                  },
                  index: index,
                );
              },
            ),
          ),
          _MinimalSidebarFooter(app: app, collapsed: collapsed),
        ],
      ),
    );
  }
}

class _MinimalBrandMark extends StatefulWidget {
  const _MinimalBrandMark();

  @override
  State<_MinimalBrandMark> createState() => _MinimalBrandMarkState();
}

class _MinimalBrandMarkState extends State<_MinimalBrandMark> with SingleTickerProviderStateMixin {
  late final AnimationController _c;

  @override
  void initState() {
    super.initState();
    _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 5200))..repeat(reverse: true);
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) {
        final t = Curves.easeInOut.transform(_c.value);
        final glow = 0.16 + 0.16 * t;
        return Container(
          width: 34,
          height: 34,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(11),
            gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xFF1D2328), Color(0xFF131619)]),
            border: Border.all(color: GColors.accent.withValues(alpha: 0.18 + 0.10 * t)),
            boxShadow: [
              BoxShadow(color: GColors.accent.withValues(alpha: glow * 0.55), blurRadius: 18 + 8 * t, spreadRadius: -2),
            ],
          ),
          child: Center(
            child: Container(
              width: 11,
              height: 11,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xFFB5F2DE), Color(0xFF7ACFB4)]),
                boxShadow: [BoxShadow(color: GColors.accent.withValues(alpha: 0.35 + 0.25 * t), blurRadius: 10 + 6 * t)],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _MinimalNavTile extends StatefulWidget {
  final NavDestination destination;
  final bool selected;
  final bool collapsed;
  final VoidCallback onTap;
  final int index;

  const _MinimalNavTile({required this.destination, required this.selected, required this.collapsed, required this.onTap, required this.index});

  @override
  State<_MinimalNavTile> createState() => _MinimalNavTileState();
}

class _MinimalNavTileState extends State<_MinimalNavTile> {
  bool _hover = false;
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    Future.delayed(Duration(milliseconds: 26 * widget.index), () {
      if (mounted) setState(() => _visible = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    final content = AnimatedContainer(
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      height: 46,
      margin: const EdgeInsets.only(bottom: 3),
      padding: EdgeInsets.symmetric(horizontal: widget.collapsed ? 0 : 10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        color: selected ? GColors.accent.withValues(alpha: 0.085) : (_hover ? Colors.white.withValues(alpha: 0.038) : Colors.transparent),
        border: Border.all(color: selected ? GColors.accent.withValues(alpha: 0.16) : Colors.transparent),
      ),
      child: Row(
        mainAxisAlignment: widget.collapsed ? MainAxisAlignment.center : MainAxisAlignment.start,
        children: [
          if (!widget.collapsed)
            AnimatedContainer(
              duration: const Duration(milliseconds: 260),
              curve: Curves.easeOutCubic,
              width: selected ? 2 : 0,
              height: selected ? 16 : 0,
              margin: EdgeInsets.only(right: selected ? 9 : 0),
              decoration: BoxDecoration(color: GColors.accent, borderRadius: BorderRadius.circular(2)),
            ),
          AnimatedScale(
            scale: (_hover || selected) ? 1.04 : 1.0,
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOutCubic,
            child: Icon(
              widget.destination.icon,
              size: 18,
              color: selected ? GColors.accent : (_hover ? GColors.textSoft : const Color(0xFF98978F)),
            ),
          ),
          if (!widget.collapsed) ...[
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                widget.destination.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  letterSpacing: 0.1,
                  color: selected ? GColors.text : (_hover ? GColors.textSoft : const Color(0xFFA9A8A1)),
                ),
              ),
            ),
          ],
        ],
      ),
    );

    final tile = Tooltip(
      message: widget.collapsed ? '${widget.destination.label}  (${widget.destination.shortcut})' : '',
      waitDuration: const Duration(milliseconds: 400),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: widget.onTap, child: content),
      ),
    );

    return AnimatedOpacity(
      opacity: _visible ? 1 : 0,
      duration: const Duration(milliseconds: 380),
      curve: Curves.easeOut,
      child: AnimatedSlide(
        offset: _visible ? Offset.zero : const Offset(-0.06, 0),
        duration: const Duration(milliseconds: 380),
        curve: Curves.easeOutCubic,
        child: tile,
      ),
    );
  }
}

class _MinimalSidebarFooter extends StatelessWidget {
  final AppController app;
  final bool collapsed;

  const _MinimalSidebarFooter({required this.app, required this.collapsed});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(collapsed ? 10 : 14, 8, collapsed ? 10 : 14, 14),
      child: Column(
        children: [
          if (!collapsed) ...[
            Row(
              children: [
                _MinimalPulseDot(color: app.hubHealthy ? GColors.mint : GColors.coral, size: 6),
                const SizedBox(width: 7),
                Text(
                  app.hubHealthy ? '星核在线' : '星核离线',
                  style: TextStyle(fontSize: 11.2, fontWeight: FontWeight.w500, color: app.hubHealthy ? const Color(0xFFD8D6CF) : GColors.coral),
                ),
                const Spacer(),
                Text('v${app.hubInfo['version'] ?? '1.0.0'}', style: const TextStyle(fontSize: 9.6, color: Color(0xFF6E6D68), fontFeatures: [FontFeature.tabularFigures()])),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                _MinimalService(label: 'Phone', ok: app.phoneHealthy),
                const SizedBox(width: 12),
                _MinimalService(label: 'QQ', ok: app.qqHealthy),
                const SizedBox(width: 12),
                _MinimalService(label: 'Gateway', ok: app.gatewayHealthy),
              ],
            ),
            const SizedBox(height: 10),
          ] else ...[
            _MinimalPulseDot(color: app.hubHealthy ? GColors.mint : GColors.coral, size: 6),
            const SizedBox(height: 10),
          ],
          _MinimalCollapseButton(app: app, collapsed: collapsed),
        ],
      ),
    );
  }
}

class _MinimalService extends StatelessWidget {
  final String label;
  final bool ok;
  const _MinimalService({required this.label, required this.ok});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 4.5,
          height: 4.5,
          decoration: BoxDecoration(shape: BoxShape.circle, color: (ok ? GColors.mint : GColors.coral).withValues(alpha: 0.9)),
        ),
        const SizedBox(width: 4),
        Text(label, style: TextStyle(fontSize: 9.4, color: ok ? const Color(0xFF92918B) : GColors.coral)),
      ],
    );
  }
}

class _MinimalCollapseButton extends StatefulWidget {
  final AppController app;
  final bool collapsed;
  const _MinimalCollapseButton({required this.app, required this.collapsed});

  @override
  State<_MinimalCollapseButton> createState() => _MinimalCollapseButtonState();
}

class _MinimalCollapseButtonState extends State<_MinimalCollapseButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.app.toggleSidebar,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            color: _hover ? Colors.white.withValues(alpha: 0.035) : Colors.transparent,
          ),
          child: Row(
            mainAxisAlignment: widget.collapsed ? MainAxisAlignment.center : MainAxisAlignment.start,
            children: [
              Icon(widget.app.sidebarCollapsed ? Icons.chevron_right_rounded : Icons.chevron_left_rounded, size: 17, color: GColors.muted),
              if (!widget.collapsed) ...[
                const SizedBox(width: 5),
                const Text('收起侧栏', style: TextStyle(fontSize: 10.6, color: GColors.muted)),
                const Spacer(),
                const KbdChip('Alt+B'),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _MinimalTopBar extends StatefulWidget {
  final AppController app;
  final bool compact;
  final VoidCallback onOpenPalette;

  const _MinimalTopBar({required this.app, required this.compact, required this.onOpenPalette});

  @override
  State<_MinimalTopBar> createState() => _MinimalTopBarState();
}

class _MinimalTopBarState extends State<_MinimalTopBar> {
  final TextEditingController _search = TextEditingController();
  Timer? _clock;
  DateTime _now = DateTime.now();

  @override
  void initState() {
    super.initState();
    _clock = Timer.periodic(const Duration(seconds: 20), (_) {
      if (mounted) setState(() => _now = DateTime.now());
    });
  }

  @override
  void dispose() {
    _clock?.cancel();
    _search.dispose();
    super.dispose();
  }

  String _fmtNow(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    final d = app.destination;
    return Container(
      height: 64,
      padding: const EdgeInsets.symmetric(horizontal: 22),
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: Color(0x0FFFFFFF))),
      ),
      child: Row(
        children: [
          Text('工作台', style: const TextStyle(fontSize: 11, color: Color(0xFF6E6D68), letterSpacing: 0.3)),
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 7),
            child: Icon(Icons.chevron_right_rounded, size: 15, color: Color(0xFF565550)),
          ),
          Text(d.label, style: const TextStyle(fontSize: 13.4, fontWeight: FontWeight.w600, color: GColors.text, letterSpacing: 0.2)),
          const Spacer(),
          if (!widget.compact) ...[
            SizedBox(
              width: 236,
              height: 34,
              child: TextField(
                controller: _search,
                onSubmitted: (q) => app.searchUsers(q),
                style: const TextStyle(fontSize: 12.2, color: GColors.text),
                decoration: InputDecoration(
                  hintText: '搜索用户 / 标签 / QQ 号…',
                  hintStyle: const TextStyle(fontSize: 11.8, color: Color(0xFF6E6D68)),
                  prefixIcon: const Icon(Icons.search_rounded, size: 15.5, color: Color(0xFF7C7B76)),
                  prefixIconConstraints: const BoxConstraints(minWidth: 32),
                  contentPadding: const EdgeInsets.symmetric(vertical: 7, horizontal: 8),
                  filled: true,
                  fillColor: Colors.white.withValues(alpha: 0.032),
                  enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(9), borderSide: const BorderSide(color: Color(0x17FFFFFF))),
                  focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(9), borderSide: BorderSide(color: GColors.accent.withValues(alpha: 0.5))),
                ),
              ),
            ),
            const SizedBox(width: 14),
          ],
          _MinimalHealthRow(app: app, compact: widget.compact),
          const SizedBox(width: 12),
          _MinimalIconButton(
            tooltip: '打开命令面板 (Ctrl+K)',
            onTap: widget.onOpenPalette,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: const [
                Icon(Icons.search_rounded, size: 15, color: Color(0xFF9A9993)),
                SizedBox(width: 5),
                KbdChip('Ctrl K'),
              ],
            ),
          ),
          const SizedBox(width: 6),
          _MinimalIconButton(
            tooltip: '刷新全部数据 (Ctrl+R)',
            onTap: () {
              app.refreshAll();
              app.toast('已刷新全部数据', kind: ToastKind.success);
            },
            child: AnimatedRotation(
              turns: app.refreshing ? 0.5 : 0,
              duration: const Duration(milliseconds: 620),
              curve: Curves.easeInOutCubic,
              child: Icon(Icons.refresh_rounded, size: 16.5, color: app.refreshing ? GColors.accent : const Color(0xFF9A9993)),
            ),
          ),
          if (!widget.compact) ...[
            const SizedBox(width: 14),
            Container(width: 1, height: 18, color: const Color(0x14FFFFFF)),
            const SizedBox(width: 14),
            Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(_fmtNow(_now),
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: GColors.text, fontFeatures: [FontFeature.tabularFigures()], height: 1.2)),
                const Text('本机时间', style: TextStyle(fontSize: 8.8, color: Color(0xFF6E6D68), letterSpacing: 0.5)),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _MinimalIconButton extends StatefulWidget {
  final String tooltip;
  final VoidCallback onTap;
  final Widget child;

  const _MinimalIconButton({required this.tooltip, required this.onTap, required this.child});

  @override
  State<_MinimalIconButton> createState() => _MinimalIconButtonState();
}

class _MinimalIconButtonState extends State<_MinimalIconButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            height: 34,
            padding: EdgeInsets.symmetric(horizontal: _isTextButton ? 9 : 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(9),
              color: _hover ? Colors.white.withValues(alpha: 0.055) : Colors.transparent,
              border: Border.all(color: _hover ? Colors.white.withValues(alpha: 0.10) : const Color(0x12FFFFFF)),
            ),
            child: Center(child: widget.child),
          ),
        ),
      ),
    );
  }

  bool get _isTextButton => widget.child is Row;
}

class _MinimalHealthRow extends StatelessWidget {
  final AppController app;
  final bool compact;

  const _MinimalHealthRow({required this.app, required this.compact});

  @override
  Widget build(BuildContext context) {
    final items = <(String, bool, String)>[
      ('Hub', app.hubHealthy, '星核 Core · :18093'),
      ('Phone', app.phoneHealthy, '手机运行时 · :18094'),
      ('QQ', app.qqHealthy, 'QQ 桥接 · :18095'),
      ('UI', app.gatewayHealthy, '独立网关 · :18096'),
    ];
    return Row(
      children: [
        for (final it in items)
          Tooltip(
            message: '${it.$3} · ${it.$2 ? '在线' : '离线'}',
            child: Padding(
              padding: EdgeInsets.only(right: compact ? 7 : 11),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _MinimalPulseDot(color: it.$2 ? GColors.mint : GColors.coral, size: 5, pulse: it.$2),
                  if (!compact) ...[
                    const SizedBox(width: 5),
                    Text(it.$1, style: TextStyle(fontSize: 10.2, color: it.$2 ? const Color(0xFF9A9993) : GColors.coral)),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _MinimalPulseDot extends StatefulWidget {
  final Color color;
  final double size;
  final bool pulse;

  const _MinimalPulseDot({required this.color, this.size = 6, this.pulse = true});

  @override
  State<_MinimalPulseDot> createState() => _MinimalPulseDotState();
}

class _MinimalPulseDotState extends State<_MinimalPulseDot> with SingleTickerProviderStateMixin {
  late final AnimationController _c;

  @override
  void initState() {
    super.initState();
    _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 2200));
    if (widget.pulse) _c.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(covariant _MinimalPulseDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.pulse && !_c.isAnimating) _c.repeat(reverse: true);
    if (!widget.pulse && _c.isAnimating) _c.stop();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) {
        final t = Curves.easeInOut.transform(_c.value);
        final glow = widget.pulse ? 0.22 + 0.42 * (1 - t) : 0.32;
        return Container(
          width: widget.size,
          height: widget.size,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: widget.color,
            boxShadow: [BoxShadow(color: widget.color.withValues(alpha: glow), blurRadius: 4 + 5 * glow, spreadRadius: 0.3)],
          ),
        );
      },
    );
  }
}
