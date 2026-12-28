import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';

/// Shared visual helpers for the Memory & Knowledge view.
/// Kept inside the feature directory so no shared core files are touched.

const Map<String, String> memoryKindLabels = {
  'preference': '偏好',
  'fact': '事实',
  'episode': '经历',
  'claim': '声明',
  'commitment': '承诺',
  'consolidation': '归纳',
};

const List<String> memoryKindOptions = [
  'preference',
  'fact',
  'episode',
  'claim',
  'commitment',
  'consolidation',
];

const Map<String, String> kbKindLabels = {
  'knowledge': '知识',
  'fact': '事实',
  'preference': '偏好',
  'episode': '经历',
};

const Map<String, String> kbSensitivityLabels = {
  'normal': '普通',
  'politics': '政治敏感',
  'adult': '成人内容',
};

const Map<String, String> kbStatusLabels = {
  'active': '生效中',
  'deprecated': '已废弃',
  'merged': '已合并',
};

String memoryKindLabel(String kind) =>
    memoryKindLabels[kind] ?? (kind.isEmpty ? '未分类' : kind);

Color memoryKindColor(String kind) {
  switch (kind) {
    case 'preference':
      return GColors.pink;
    case 'fact':
      return GColors.sky;
    case 'episode':
      return GColors.violet;
    case 'claim':
      return GColors.amber;
    case 'commitment':
      return GColors.mint;
    case 'consolidation':
      return GColors.cyan;
    default:
      return GColors.muted;
  }
}

Color kbSensitivityColor(String sensitivity) {
  switch (sensitivity) {
    case 'politics':
      return GColors.amber;
    case 'adult':
      return GColors.coral;
    default:
      return GColors.mint;
  }
}

Color kbKindColor(String kind) {
  switch (kind) {
    case 'fact':
      return GColors.sky;
    case 'preference':
      return GColors.pink;
    case 'episode':
      return GColors.violet;
    default:
      return GColors.amber;
  }
}

Color statusColor(String status) {
  switch (status) {
    case 'applied':
    case 'approved':
    case 'active':
    case 'done':
      return GColors.mint;
    case 'observing':
    case 'pending':
    case 'staging':
      return GColors.amber;
    case 'rolled_back':
    case 'rollback':
      return GColors.violet;
    case 'rejected':
    case 'failed':
      return GColors.coral;
    case 'deleted':
      return GColors.muted;
    default:
      return GColors.sky;
  }
}

String statusLabel(String status) {
  switch (status) {
    case 'applied':
      return '已应用';
    case 'approved':
      return '已批准';
    case 'rejected':
      return '已拒绝';
    case 'rolled_back':
      return '已回滚';
    case 'observing':
      return '观察期';
    case 'pending':
      return '待处理';
    case 'active':
      return '生效中';
    case 'done':
      return '已完成';
    case 'staging':
      return '暂存';
    case 'deleted':
      return '已遗忘';
    default:
      return status.isEmpty ? '未知' : status;
  }
}

/// Formats an ISO timestamp in local time; date-only strings pass through.
String fmtDateTime(Object? raw) {
  if (raw == null) return '—';
  final s = raw.toString().trim();
  if (s.isEmpty || s == 'null') return '—';
  if (RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(s)) return s;
  final dt = DateTime.tryParse(s);
  if (dt == null) return s.length > 19 ? s.substring(0, 19) : s;
  final local = dt.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
}

String shortId(String id, {int max = 12}) {
  final s = id.trim();
  if (s.isEmpty) return '—';
  if (s.length <= max) return s;
  return '${s.substring(0, max)}…';
}

/// Splits comma / Chinese-comma / enumeration-comma / newline separated input.
List<String> parseCsv(String raw) {
  final out = <String>[];
  for (final part in raw.split(RegExp(r'[,，、;；\n]'))) {
    final t = part.trim();
    if (t.isNotEmpty && !out.contains(t)) out.add(t);
  }
  return out;
}

/// Joins a list into the canonical comma-separated input format.
String joinCsv(Iterable<String> items) =>
    items.where((e) => e.trim().isNotEmpty).join('，');

/// Human readable rendering of arbitrary JSON values (lists / maps / scalars).
String valueToText(Object? value, {int maxLen = 160}) {
  String out;
  if (value == null) {
    out = '—';
  } else if (value is String) {
    out = value.trim().isEmpty ? '—' : value.trim();
  } else if (value is num || value is bool) {
    out = value.toString();
  } else if (value is List) {
    out = value
        .map((e) => valueToText(e, maxLen: maxLen))
        .where((e) => e != '—')
        .join(' / ');
  } else if (value is Map) {
    final m = asMap(value);
    if (m.containsKey('title') || m.containsKey('content')) {
      final title = asStr(m['title']);
      final content = asStr(m['content']);
      out = [
        if (title.isNotEmpty) title,
        if (content.isNotEmpty && content != title) content,
      ].join(' · ');
    } else {
      out = m.entries
          .map((e) => '${e.key}: ${valueToText(e.value, maxLen: maxLen)}')
          .join('，');
    }
  } else {
    out = value.toString();
  }
  if (out.isEmpty) return '—';
  if (out.length > maxLen) return '${out.substring(0, maxLen)}…';
  return out;
}

/// Gradient-filled heading text.
class GradientTitle extends StatelessWidget {
  final String text;
  final double fontSize;
  final FontWeight fontWeight;
  final Gradient? gradient;
  final double letterSpacing;

  const GradientTitle(
    this.text, {
    super.key,
    this.fontSize = 24,
    this.fontWeight = FontWeight.w800,
    this.gradient,
    this.letterSpacing = 0.4,
  });

  @override
  Widget build(BuildContext context) {
    final g =
        gradient ??
        const LinearGradient(
          colors: [
            Color(0xFFE9F6FF),
            GColors.cyan,
            Color(0xFFC4B5FD),
            GColors.pink,
          ],
          stops: [0.0, 0.38, 0.72, 1.0],
        );
    return ShaderMask(
      shaderCallback: (bounds) =>
          g.createShader(Rect.fromLTWH(0, 0, bounds.width, bounds.height)),
      blendMode: BlendMode.srcIn,
      child: Text(
        text,
        style: TextStyle(
          fontSize: fontSize,
          fontWeight: fontWeight,
          letterSpacing: letterSpacing,
          color: Colors.white,
          height: 1.15,
        ),
      ),
    );
  }
}

/// Compact square icon button with hover glow (refresh / edit / reset).
class GhostIconButton extends StatefulWidget {
  final IconData icon;
  final VoidCallback? onTap;
  final String? tooltip;
  final Color accent;
  final bool spinning;
  final double size;

  const GhostIconButton({
    super.key,
    required this.icon,
    this.onTap,
    this.tooltip,
    this.accent = GColors.cyan,
    this.spinning = false,
    this.size = 36,
  });

  @override
  State<GhostIconButton> createState() => _GhostIconButtonState();
}

class _GhostIconButtonState extends State<GhostIconButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    Widget box = InkWell(
      borderRadius: BorderRadius.circular(11),
      onTap: widget.onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        width: widget.size,
        height: widget.size,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(11),
          color: _hover && enabled
              ? widget.accent.withValues(alpha: 0.14)
              : Colors.white.withValues(alpha: 0.04),
          border: Border.all(
            color: _hover && enabled
                ? widget.accent.withValues(alpha: 0.5)
                : Colors.white.withValues(alpha: 0.09),
          ),
        ),
        child: AnimatedRotation(
          turns: widget.spinning ? 0.5 : 0,
          duration: const Duration(milliseconds: 600),
          child: Icon(
            widget.icon,
            size: 17,
            color: enabled
                ? (_hover ? widget.accent : GColors.textSoft)
                : GColors.muted,
          ),
        ),
      ),
    );
    if (widget.tooltip != null) {
      box = Tooltip(message: widget.tooltip!, child: box);
    }
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: box,
    );
  }
}

class TabSpec {
  final String id;
  final String label;
  final IconData icon;
  final String? badge;

  const TabSpec(this.id, this.label, this.icon, {this.badge});
}

/// Pill-style tab strip with horizontal overflow protection.
class TabPillBar extends StatelessWidget {
  final List<TabSpec> tabs;
  final int selected;
  final ValueChanged<int> onChanged;
  final String keyPrefix;
  final Color accent;

  const TabPillBar({
    super.key,
    required this.tabs,
    required this.selected,
    required this.onChanged,
    required this.keyPrefix,
    this.accent = GColors.cyan,
  });

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (var i = 0; i < tabs.length; i++) ...[
            if (i > 0) const SizedBox(width: 8),
            _Pill(
              key: Key('${keyPrefix}_${tabs[i].id}'),
              spec: tabs[i],
              selected: selected == i,
              accent: accent,
              onTap: () => onChanged(i),
            ),
          ],
        ],
      ),
    );
  }
}

class _Pill extends StatefulWidget {
  final TabSpec spec;
  final bool selected;
  final Color accent;
  final VoidCallback onTap;

  const _Pill({
    super.key,
    required this.spec,
    required this.selected,
    required this.accent,
    required this.onTap,
  });

  @override
  State<_Pill> createState() => _PillState();
}

class _PillState extends State<_Pill> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final a = widget.accent;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            gradient: widget.selected
                ? LinearGradient(
                    colors: [
                      a.withValues(alpha: 0.24),
                      GColors.violet.withValues(alpha: 0.22),
                    ],
                  )
                : null,
            color: widget.selected
                ? null
                : Colors.white.withValues(alpha: _hover ? 0.075 : 0.035),
            border: Border.all(
              color: widget.selected
                  ? a.withValues(alpha: 0.7)
                  : Colors.white.withValues(alpha: _hover ? 0.18 : 0.08),
            ),
            boxShadow: widget.selected
                ? [
                    BoxShadow(
                      color: a.withValues(alpha: 0.22),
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
                widget.spec.icon,
                size: 15,
                color: widget.selected ? a : GColors.muted,
              ),
              const SizedBox(width: 7),
              Text(
                widget.spec.label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: widget.selected
                      ? FontWeight.w700
                      : FontWeight.w500,
                  color: widget.selected ? GColors.text : GColors.textSoft,
                ),
              ),
              if (widget.spec.badge != null &&
                  widget.spec.badge!.isNotEmpty) ...[
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: (widget.selected ? a : GColors.muted).withValues(
                      alpha: 0.18,
                    ),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    widget.spec.badge!,
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: widget.selected ? a : GColors.textSoft,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Stat card with a ring gauge, real count in the centre and a caption.
class RingStatCard extends StatelessWidget {
  final String label;
  final int value;
  final String caption;
  final double progress;
  final Color color;
  final IconData icon;

  const RingStatCard({
    super.key,
    required this.label,
    required this.value,
    required this.caption,
    required this.progress,
    required this.color,
    required this.icon,
  });

  @override
  Widget build(BuildContext context) {
    final p = progress.isNaN ? 0.0 : progress.clamp(0.0, 1.0);
    final ringColor = kDesktopMinimal ? GColors.accent : color;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: kDesktopMinimal
          ? BoxDecoration(
              borderRadius: BorderRadius.circular(14),
              color: const Color(0xFF14161A),
              border: Border.all(color: const Color(0x10FFFFFF)),
              boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.24), blurRadius: 20, offset: const Offset(0, 8))],
            )
          : BoxDecoration(
              borderRadius: BorderRadius.circular(18),
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [color.withValues(alpha: 0.13), const Color(0xCC0F1934)],
              ),
              border: Border.all(color: color.withValues(alpha: 0.26)),
              boxShadow: [
                BoxShadow(
                  color: color.withValues(alpha: 0.10),
                  blurRadius: 20,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
      child: Row(
        children: [
          SizedBox(
            width: 62,
            height: 62,
            child: Stack(
              alignment: Alignment.center,
              children: [
                CustomPaint(
                  size: const Size(62, 62),
                  painter: _RingPainter(progress: p, color: ringColor),
                ),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '$value',
                      style: const TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w800,
                        color: GColors.text,
                        height: 1.05,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Icon(icon, size: 11, color: ringColor),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: GColors.text,
                    height: 1.25,
                  ),
                ),
                const SizedBox(height: 5),
                Text(
                  caption,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11,
                    color: GColors.muted,
                    height: 1.4,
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

class _RingPainter extends CustomPainter {
  final double progress;
  final Color color;

  const _RingPainter({required this.progress, required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) / 2 - 4.5;
    final track = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 5.5
      ..strokeCap = StrokeCap.round
      ..color = Colors.white.withValues(alpha: 0.08);
    canvas.drawCircle(center, radius, track);
    if (progress <= 0.001) return;
    final rect = Rect.fromCircle(center: center, radius: radius);
    final shader = SweepGradient(
      startAngle: -math.pi / 2,
      endAngle: math.pi * 1.5,
      colors: [
        color.withValues(alpha: 0.55),
        color,
        Color.lerp(color, Colors.white, 0.55)!,
      ],
    ).createShader(rect);
    final arc = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 5.5
      ..strokeCap = StrokeCap.round
      ..shader = shader;
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(-math.pi / 2);
    canvas.translate(-center.dx, -center.dy);
    canvas.drawArc(rect, 0, math.pi * 2 * progress, false, arc);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _RingPainter oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.color != color;
}

/// TextSpan builder that highlights search terms inside [text].
TextSpan highlightSpan(
  String text,
  String query,
  TextStyle base, {
  Color highlight = GColors.amber,
  TextStyle? highlightStyle,
}) {
  final terms =
      query
          .trim()
          .split(RegExp(r'[\s,，、;；]+'))
          .where((e) => e.trim().isNotEmpty)
          .map((e) => e.trim().toLowerCase())
          .toList()
        ..sort((a, b) => b.length.compareTo(a.length));
  if (terms.isEmpty || text.isEmpty) return TextSpan(text: text, style: base);
  final lower = text.toLowerCase();
  final spans = <TextSpan>[];
  var i = 0;
  while (i < text.length) {
    var matched = 0;
    for (final t in terms) {
      if (t.isNotEmpty && lower.startsWith(t, i)) {
        matched = t.length;
        break;
      }
    }
    if (matched > 0) {
      spans.add(
        TextSpan(
          text: text.substring(i, i + matched),
          style: (highlightStyle ?? base.copyWith(fontWeight: FontWeight.w800))
              .copyWith(
                color: highlight,
                backgroundColor: highlight.withValues(alpha: 0.16),
              ),
        ),
      );
      i += matched;
    } else {
      final next = i + 1;
      spans.add(TextSpan(text: text.substring(i, next), style: base));
      i = next;
    }
  }
  return TextSpan(children: spans, style: base);
}

/// Small inline empty state used inside dense panels.
class InlineEmpty extends StatelessWidget {
  final IconData icon;
  final String title;
  final String hint;
  final Widget? action;
  final Color accent;

  const InlineEmpty({
    super.key,
    required this.icon,
    required this.title,
    required this.hint,
    this.action,
    this.accent = GColors.cyan,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 22),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: accent.withValues(alpha: 0.10),
                border: Border.all(color: accent.withValues(alpha: 0.3)),
              ),
              child: Icon(icon, size: 22, color: accent),
            ),
            const SizedBox(height: 10),
            Text(
              title,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
                color: GColors.text,
              ),
            ),
            const SizedBox(height: 5),
            Text(
              hint,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 11.5,
                color: GColors.muted,
                height: 1.5,
              ),
            ),
            if (action != null) ...[const SizedBox(height: 12), action!],
          ],
        ),
      ),
    );
  }
}

/// Label + value row used in detail/audit cards.
class KeyValueLine extends StatelessWidget {
  final String label;
  final String value;
  final Color? valueColor;
  final bool mono;

  const KeyValueLine(
    this.label,
    this.value, {
    super.key,
    this.valueColor,
    this.mono = false,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 70,
          child: Text(
            label,
            style: const TextStyle(
              fontSize: 11.5,
              color: GColors.muted,
              height: 1.45,
            ),
          ),
        ),
        Expanded(
          child: Text(
            value.isEmpty ? '—' : value,
            style: TextStyle(
              fontSize: 12,
              color: valueColor ?? GColors.textSoft,
              height: 1.45,
              fontFamily: mono ? 'Consolas' : null,
            ),
          ),
        ),
      ],
    );
  }
}
