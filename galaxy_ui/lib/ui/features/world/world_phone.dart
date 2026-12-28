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
/// [AnimatedSwitcher] screen. **Read-only observer view**: the phone state only
/// changes through the main AI's own actions (maintenance layer / phone
/// runtime); the human observer can watch but never operate the AI's phone.
/// While the phone is not held it renders a locked "on the desk" screen and no
/// message contents or counts (same perception gate as the AI's prompt).
class WorldPhoneFrame extends StatefulWidget {
  final WorldPhoneScreen screen;

  const WorldPhoneFrame({super.key, required this.screen});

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
        return kDesktopMinimal ? const [Color(0xFF16181C), Color(0xFF101216), Color(0xFF0A0B0D)] : const [Color(0xFF0B2440), Color(0xFF0F1633), Color(0xFF070C1C)];
      case 'bilibili':
        return kDesktopMinimal ? const [Color(0xFF1A1719), Color(0xFF121013), Color(0xFF0B0A0C)] : const [Color(0xFF2B1438), Color(0xFF161638), Color(0xFF080C1E)];
      case 'browser':
        return kDesktopMinimal ? const [Color(0xFF15181B), Color(0xFF101214), Color(0xFF0A0B0D)] : const [Color(0xFF0A2738), Color(0xFF0D1B38), Color(0xFF070D1E)];
      default:
        return kDesktopMinimal ? const [Color(0xFF16181A), Color(0xFF101214), Color(0xFF0A0B0D)] : const [Color(0xFF0B2430), Color(0xFF0E1936), Color(0xFF070C1B)];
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
    final accent = !s.held
        ? GColors.sky
        : (s.app.isEmpty ? GColors.mint : phoneAppColor(s.app));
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
                      kDesktopMinimal ? const Color(0xFF22252A) : const Color(0xFF1E2A46),
                      kDesktopMinimal ? const Color(0xFF131518) : const Color(0xFF0A1022),
                      kDesktopMinimal ? const Color(0xFF090A0C) : const Color(0xFF05070F),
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
                            colors: s.held
                                ? _bgFor(s.app)
                                : const [
                                    kDesktopMinimal ? const Color(0xFF17191D) : const Color(0xFF0B1526),
                                    kDesktopMinimal ? const Color(0xFF111316) : const Color(0xFF0A1020),
                                    kDesktopMinimal ? const Color(0xFF0A0B0D) : const Color(0xFF060912),
                                  ],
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
                                  '${s.held}|${s.app}|${s.view}|${s.title}|${s.lines.join('\n')}',
                                ),
                                child: !s.held
                                    ? _buildLocked(s, accent)
                                    : (s.app.isEmpty
                                          ? _buildHome(s, accent)
                                          : _buildApp(s, accent)),
                              ),
                            ),
                          ),
                          _buildHomeIndicator(),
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
                Icons.visibility_rounded,
                size: 11,
                color: Colors.white.withValues(alpha: 0.4),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  '只读观察 · 手机界面仅由主 AI 自己的动作切换',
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

  Widget _buildHomeIndicator() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 9),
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
    );
  }

  /// Locked "on the desk" screen while the AI has not taken the phone.
  Widget _buildLocked(WorldPhoneScreen s, Color accent) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(22, 34, 22, 18),
      physics: const NeverScrollableScrollPhysics(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 46,
            height: 46,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
            ),
            child: Icon(
              Icons.lock_rounded,
              size: 22,
              color: Colors.white.withValues(alpha: 0.55),
            ),
          ),
          const SizedBox(height: 16),
          const Text(
            '手机在桌上',
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w800,
              color: Colors.white,
              height: 1.15,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'AI 尚未拿起手机',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: accent,
            ),
          ),
          const SizedBox(height: 14),
          Text(
            '只读观察 · 手机屏幕由主 AI 自己的动作点亮，观察者不能代替 AI 操作。未拿起手机时，手机内容、未读数量与屏幕画面都不会进入主 AI 的上下文。',
            style: TextStyle(
              fontSize: 10.6,
              height: 1.58,
              color: Colors.white.withValues(alpha: 0.55),
            ),
          ),
          const SizedBox(height: 18),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.045),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.white.withValues(alpha: 0.07)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.visibility_off_rounded,
                    size: 12,
                    color: Colors.white.withValues(alpha: 0.45),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '外部消息在手机里排队：只有主 AI 自己拿起手机（take phone）后才会看到并触发回复；放回桌上后新消息重新排队。',
                    style: TextStyle(
                      fontSize: 9.8,
                      height: 1.48,
                      color: Colors.white.withValues(alpha: 0.5),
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
}

class _HomeAppTile extends StatelessWidget {
  final String appId;
  final String name;
  final int badge;
  final bool highlighted;

  const _HomeAppTile({
    required this.appId,
    required this.name,
    required this.badge,
    required this.highlighted,
  });

  @override
  Widget build(BuildContext context) {
    final color = phoneAppColor(appId);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Stack(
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
                    color: color.withValues(alpha: 0.3),
                    blurRadius: 12,
                    offset: const Offset(0, 5),
                  ),
                ],
              ),
              child: Icon(phoneAppIcon(appId), size: 23, color: Colors.white),
            ),
            if (badge > 0)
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
                      color: kDesktopMinimal ? const Color(0xFF111316) : const Color(0xFF0B1226),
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
                    badge > 99 ? '99+' : '$badge',
                    style: const TextStyle(
                      fontSize: 9,
                      fontWeight: FontWeight.w800,
                      color: Colors.white,
                      height: 1.1,
                    ),
                  ),
                ),
              )
            else if (highlighted)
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
                      color: kDesktopMinimal ? const Color(0xFF111316) : const Color(0xFF0B1226),
                      width: 1.5,
                    ),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 7),
        Text(
          name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w600,
            color: Colors.white.withValues(alpha: 0.8),
          ),
        ),
      ],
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
