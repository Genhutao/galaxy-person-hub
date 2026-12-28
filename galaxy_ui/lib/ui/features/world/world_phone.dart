import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';

/// App identity helpers shared by the simulated phone and the World page.
IconData phoneAppIcon(String id) {
  switch (id) {
    case 'qq':
      return Icons.forum_rounded;
    case 'bilibili':
      return Icons.live_tv_rounded;
    case 'browser':
      return Icons.public_rounded;
    default:
      return Icons.apps_rounded;
  }
}

Color phoneAppColor(String id) {
  switch (id) {
    case 'qq':
      return GColors.sky;
    case 'bilibili':
      return GColors.pink;
    case 'browser':
      return GColors.cyan;
    default:
      return GColors.violet;
  }
}

String phoneAppLabel(String id) {
  switch (id) {
    case 'qq':
      return 'QQ';
    case 'bilibili':
      return '哔哩哔哩';
    case 'browser':
      return '手机浏览器';
    case '':
      return '模拟手机';
    default:
      return id;
  }
}

/// Immutable snapshot rendered inside the simulated phone frame.
class WorldPhoneScreen {
  final String app;
  final String view;
  final String title;
  final List<String> lines;
  final String time;
  final int battery;
  final bool wifi;
  final bool held;
  final List<Map<String, dynamic>> apps;
  final Map<String, dynamic> badges;

  const WorldPhoneScreen({
    required this.app,
    required this.view,
    required this.title,
    required this.lines,
    required this.time,
    required this.battery,
    required this.wifi,
    required this.held,
    required this.apps,
    required this.badges,
  });
}

/// A deep-space glass phone frame with a breathing halo, scanline and an
/// [AnimatedSwitcher] screen. Purely presentational: every interaction is
/// delegated to the World page through [onOpenApp], [onBack] and [onHome].
class WorldPhoneFrame extends StatefulWidget {
  final WorldPhoneScreen screen;
  final ValueChanged<String> onOpenApp;
  final VoidCallback onBack;
  final VoidCallback onHome;
  final String? busyAction;
  final Key? backKey;
  final Key? homeKey;

  const WorldPhoneFrame({
    super.key,
    required this.screen,
    required this.onOpenApp,
    required this.onBack,
    required this.onHome,
    this.busyAction,
    this.backKey,
    this.homeKey,
  });

  @override
  State<WorldPhoneFrame> createState() => _WorldPhoneFrameState();
}

class _WorldPhoneFrameState extends State<WorldPhoneFrame>
    with SingleTickerProviderStateMixin {
  late final AnimationController _glow;

  @override
  void initState() {
    super.initState();
    _glow = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 4200),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _glow.dispose();
    super.dispose();
  }

  List<Color> _bgFor(String app) {
    switch (app) {
      case 'qq':
        return const [Color(0xFF0B2440), Color(0xFF0F1633), Color(0xFF070C1C)];
      case 'bilibili':
        return const [Color(0xFF2B1438), Color(0xFF161638), Color(0xFF080C1E)];
      case 'browser':
        return const [Color(0xFF0A2738), Color(0xFF0D1B38), Color(0xFF070D1E)];
      default:
        return const [Color(0xFF0B2430), Color(0xFF0E1936), Color(0xFF070C1B)];
    }
  }

  int _badgeFor(WorldPhoneScreen s, String appId) {
    var count = 0;
    for (final a in s.apps) {
      if (asStr(a['id']) == appId) {
        count = asInt(a['badge']);
        break;
      }
    }
    final raw = asMap(s.badges[appId]);
    final unread = asInt(raw['unread']);
    if (unread > count) count = unread;
    return count;
  }

  bool _hasNew(WorldPhoneScreen s, String appId) {
    final raw = asMap(s.badges[appId]);
    return asBool(raw['has_new']) ||
        asBool(raw['highlight']) ||
        _badgeFor(s, appId) > 0;
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.screen;
    final accent = s.app.isEmpty ? GColors.mint : phoneAppColor(s.app);
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxW = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 320.0;
        final w = math.min(316.0, maxW);
        final h = math.max(540.0, math.min(680.0, w * 1.94));
        return Center(
          child: AnimatedBuilder(
            animation: _glow,
            builder: (context, _) {
              final t = Curves.easeInOut.transform(_glow.value);
              return Container(
                width: w,
                height: h,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(w * 0.14),
                  gradient: const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      Color(0xFF1E2A46),
                      Color(0xFF0A1022),
                      Color(0xFF05070F),
                    ],
                  ),
                  border: Border.all(
                    color: Color.lerp(
                      accent.withValues(alpha: 0.34),
                      accent.withValues(alpha: 0.7),
                      t,
                    )!,
                    width: 1.6,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: accent.withValues(alpha: 0.11 + t * 0.12),
                      blurRadius: 42,
                      spreadRadius: 2,
                    ),
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.55),
                      blurRadius: 26,
                      offset: const Offset(0, 16),
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(w * 0.118),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: _bgFor(s.app),
                          ),
                        ),
                      ),
                      Positioned(
                        top: -70,
                        right: -50,
                        child: IgnorePointer(
                          child: Container(
                            width: 210,
                            height: 210,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: RadialGradient(
                                colors: [
                                  accent.withValues(alpha: 0.26),
                                  accent.withValues(alpha: 0.0),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                      Align(
                        alignment: Alignment(0, -1 + t * 2),
                        child: IgnorePointer(
                          child: Container(
                            height: 56,
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [
                                  accent.withValues(alpha: 0.0),
                                  accent.withValues(alpha: 0.075),
                                  accent.withValues(alpha: 0.0),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                      Column(
                        children: [
                          _buildStatusBar(s, accent),
                          Expanded(
                            child: AnimatedSwitcher(
                              duration: const Duration(milliseconds: 280),
                              switchInCurve: Curves.easeOutCubic,
                              switchOutCurve: Curves.easeInCubic,
                              layoutBuilder: (currentChild, previousChildren) =>
                                  Stack(
                                    alignment: Alignment.topCenter,
                                    children: [
                                      ...previousChildren,
                                      ?currentChild,
                                    ],
                                  ),
                              transitionBuilder: (child, animation) =>
                                  FadeTransition(
                                    opacity: animation,
                                    child: SlideTransition(
                                      position: Tween<Offset>(
                                        begin: const Offset(0, 0.035),
                                        end: Offset.zero,
                                      ).animate(animation),
                                      child: child,
                                    ),
                                  ),
                              child: KeyedSubtree(
                                key: ValueKey<String>(
                                  '${s.app}|${s.view}|${s.title}|${s.lines.join('\n')}',
                                ),
                                child: s.app.isEmpty
                                    ? _buildHome(s, accent)
                                    : _buildApp(s, accent),
                              ),
                            ),
                          ),
                          _buildNavBar(s, accent),
                        ],
                      ),
                      Positioned(
                        top: 9,
                        left: 0,
                        right: 0,
                        child: IgnorePointer(
                          child: Center(
                            child: Container(
                              width: 74,
                              height: 20,
                              decoration: BoxDecoration(
                                color: const Color(0xFF04060D),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.06),
                                ),
                              ),
                              child: Align(
                                alignment: Alignment.centerRight,
                                child: Padding(
                                  padding: const EdgeInsets.only(right: 8),
                                  child: Container(
                                    width: 6,
                                    height: 6,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: accent.withValues(alpha: 0.62),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }

  Widget _buildStatusBar(WorldPhoneScreen s, Color accent) {
    final battery = s.battery.clamp(0, 100);
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 11, 16, 6),
      child: Row(
        children: [
          Text(
            s.time,
            style: const TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              color: Colors.white,
              letterSpacing: 0.3,
            ),
          ),
          const Spacer(),
          Icon(
            s.wifi ? Icons.wifi_rounded : Icons.wifi_off_rounded,
            size: 13,
            color: Colors.white.withValues(alpha: s.wifi ? 0.85 : 0.4),
          ),
          const SizedBox(width: 5),
          Icon(
            battery > 20
                ? Icons.battery_full_rounded
                : Icons.battery_alert_rounded,
            size: 13,
            color: battery > 20
                ? Colors.white.withValues(alpha: 0.85)
                : GColors.coral,
          ),
          const SizedBox(width: 3),
          Text(
            '$battery%',
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              color: Colors.white.withValues(alpha: 0.78),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHome(WorldPhoneScreen s, Color accent) {
    final rawApps = s.apps.isNotEmpty
        ? s.apps
        : const <Map<String, dynamic>>[
            {'id': 'qq', 'name': 'QQ', 'badge': 0},
            {'id': 'bilibili', 'name': '哔哩哔哩', 'badge': 0},
            {'id': 'browser', 'name': '手机浏览器', 'badge': 0},
          ];
    final hintLines = s.lines
        .where((l) => l.trim().isNotEmpty)
        .take(4)
        .toList();
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 5, 16, 8),
      physics: const ClampingScrollPhysics(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'GALAXY · SIMULATED PHONE',
            style: TextStyle(
              fontSize: 8.8,
              letterSpacing: 1.7,
              fontWeight: FontWeight.w700,
              color: Colors.white.withValues(alpha: 0.48),
            ),
          ),
          const SizedBox(height: 4),
          Text(
            s.title.isEmpty ? '手机桌面' : s.title,
            style: const TextStyle(
              fontSize: 21,
              fontWeight: FontWeight.w800,
              color: Colors.white,
              height: 1.15,
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              for (final a in rawApps.take(4))
                Expanded(
                  child: _HomeAppTile(
                    appId: asStr(a['id']),
                    name: asStr(a['name'], phoneAppLabel(asStr(a['id']))),
                    badge: _badgeFor(s, asStr(a['id'])),
                    highlighted: _hasNew(s, asStr(a['id'])),
                    enabled: widget.busyAction == null,
                    busy: widget.busyAction == 'open_app:${asStr(a['id'])}',
                    onTap: () => widget.onOpenApp(asStr(a['id'])),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 18),
          if (hintLines.isNotEmpty)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(11, 9, 11, 10),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.055),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.sensors_rounded,
                        size: 11,
                        color: accent.withValues(alpha: 0.9),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '屏幕现场',
                        style: TextStyle(
                          fontSize: 9,
                          letterSpacing: 1.2,
                          fontWeight: FontWeight.w700,
                          color: Colors.white.withValues(alpha: 0.6),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  for (final ln in hintLines)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 3),
                      child: Text(
                        ln,
                        style: TextStyle(
                          fontSize: 9.8,
                          height: 1.45,
                          color: Colors.white.withValues(alpha: 0.72),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          const SizedBox(height: 10),
          Row(
            children: [
              Icon(
                Icons.touch_app_rounded,
                size: 11,
                color: Colors.white.withValues(alpha: 0.4),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  '点击应用图标或底部 Dock 切换手机前台（人类观察者通道）',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 9.4,
                    height: 1.35,
                    color: Colors.white.withValues(alpha: 0.42),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildApp(WorldPhoneScreen s, Color accent) {
    final appId = s.app;
    final lines = s.lines;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(14, 5, 14, 8),
      physics: const ClampingScrollPhysics(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(11),
                  color: accent.withValues(alpha: 0.2),
                  border: Border.all(color: accent.withValues(alpha: 0.45)),
                ),
                child: Icon(phoneAppIcon(appId), size: 17, color: accent),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${phoneAppLabel(appId)} · 前台运行',
                      style: TextStyle(
                        fontSize: 8.8,
                        letterSpacing: 1.1,
                        fontWeight: FontWeight.w700,
                        color: accent,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      s.title.isEmpty ? phoneAppLabel(appId) : s.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                        height: 1.2,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (lines.isEmpty)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.05),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.white.withValues(alpha: 0.07)),
              ),
              child: Text(
                '此处暂无屏幕行；应用可能仍在加载。',
                style: TextStyle(
                  fontSize: 11,
                  color: Colors.white.withValues(alpha: 0.62),
                ),
              ),
            )
          else
            for (var i = 0; i < lines.length; i++)
              Padding(
                padding: const EdgeInsets.only(bottom: 7),
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: i == 0 ? 0.09 : 0.05),
                    borderRadius: BorderRadius.circular(11),
                    border: Border.all(
                      color: Colors.white.withValues(
                        alpha: i == 0 ? 0.12 : 0.06,
                      ),
                    ),
                  ),
                  child: Text(
                    lines[i],
                    style: TextStyle(
                      fontSize: 11,
                      height: 1.5,
                      color: Colors.white.withValues(
                        alpha: i == 0 ? 0.92 : 0.78,
                      ),
                      fontWeight: i == 0 ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ),
              ),
        ],
      ),
    );
  }

  Widget _buildNavBar(WorldPhoneScreen s, Color accent) {
    final canBack = s.app.isNotEmpty;
    final backBusy = widget.busyAction == 'back';
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 2, 8, 7),
      child: Row(
        children: [
          SizedBox(
            width: 40,
            height: 32,
            child: canBack
                ? IconButton(
                    key: widget.backKey,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(
                      width: 36,
                      height: 30,
                    ),
                    tooltip: '返回上一级 (back)',
                    onPressed: widget.busyAction == null ? widget.onBack : null,
                    icon: backBusy
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              strokeWidth: 1.8,
                              color: Colors.white70,
                            ),
                          )
                        : Icon(
                            Icons.arrow_back_rounded,
                            size: 16,
                            color: Colors.white.withValues(alpha: 0.72),
                          ),
                  )
                : null,
          ),
          Expanded(
            child: Center(
              child: Container(
                width: 92,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.26),
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
            ),
          ),
          SizedBox(
            width: 40,
            height: 32,
            child: IconButton(
              key: widget.homeKey,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 36, height: 30),
              tooltip: '返回手机桌面 (home)',
              onPressed: widget.busyAction == null ? widget.onHome : null,
              icon: widget.busyAction == 'home'
                  ? SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.8,
                        color: accent,
                      ),
                    )
                  : Icon(
                      Icons.home_rounded,
                      size: 16,
                      color: Colors.white.withValues(alpha: 0.6),
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

class _HomeAppTile extends StatefulWidget {
  final String appId;
  final String name;
  final int badge;
  final bool highlighted;
  final bool enabled;
  final bool busy;
  final VoidCallback onTap;

  const _HomeAppTile({
    required this.appId,
    required this.name,
    required this.badge,
    required this.highlighted,
    required this.enabled,
    required this.busy,
    required this.onTap,
  });

  @override
  State<_HomeAppTile> createState() => _HomeAppTileState();
}

class _HomeAppTileState extends State<_HomeAppTile> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final color = phoneAppColor(widget.appId);
    return MouseRegion(
      cursor: widget.enabled
          ? SystemMouseCursors.click
          : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        key: Key('phone_app_${widget.appId}'),
        behavior: HitTestBehavior.opaque,
        onTap: widget.enabled ? widget.onTap : null,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedScale(
              scale: _hover && widget.enabled ? 1.08 : 1.0,
              duration: const Duration(milliseconds: 160),
              curve: Curves.easeOutCubic,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Container(
                    width: 50,
                    height: 50,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(16),
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          color.withValues(alpha: 0.95),
                          Color.lerp(color, GColors.bg1, 0.52)!,
                        ],
                      ),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: 0.22),
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: color.withValues(alpha: _hover ? 0.5 : 0.3),
                          blurRadius: _hover ? 20 : 12,
                          offset: const Offset(0, 5),
                        ),
                      ],
                    ),
                    child: widget.busy
                        ? const Center(
                            child: SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            ),
                          )
                        : Icon(
                            phoneAppIcon(widget.appId),
                            size: 23,
                            color: Colors.white,
                          ),
                  ),
                  if (widget.badge > 0)
                    Positioned(
                      top: -5,
                      right: -6,
                      child: Container(
                        constraints: const BoxConstraints(minWidth: 19),
                        height: 19,
                        padding: const EdgeInsets.symmetric(horizontal: 5),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: GColors.coral,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: const Color(0xFF0B1226),
                            width: 1.5,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: GColors.coral.withValues(alpha: 0.55),
                              blurRadius: 8,
                            ),
                          ],
                        ),
                        child: Text(
                          widget.badge > 99 ? '99+' : '${widget.badge}',
                          style: const TextStyle(
                            fontSize: 9,
                            fontWeight: FontWeight.w800,
                            color: Colors.white,
                            height: 1.1,
                          ),
                        ),
                      ),
                    )
                  else if (widget.highlighted)
                    Positioned(
                      top: -3,
                      right: -3,
                      child: Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          color: GColors.amber,
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: const Color(0xFF0B1226),
                            width: 1.5,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 7),
            Text(
              widget.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w600,
                color: Colors.white.withValues(
                  alpha: _hover && widget.enabled ? 0.96 : 0.8,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Small retry-aware placeholder used by the QR panel and other secondary areas.
class WorldKeyValueHint extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;
  final Color accent;

  const WorldKeyValueHint({
    super.key,
    required this.icon,
    required this.label,
    required this.value,
    this.accent = GColors.mint,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 13, color: accent.withValues(alpha: 0.9)),
        const SizedBox(width: 6),
        Expanded(
          child: Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: '$label ',
                  style: const TextStyle(color: GColors.muted, fontSize: 11.5),
                ),
                TextSpan(
                  text: value,
                  style: const TextStyle(
                    color: GColors.textSoft,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
