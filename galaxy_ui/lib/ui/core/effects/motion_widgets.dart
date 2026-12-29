import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';

/// Staggered entrance animation (fade + gentle slide) without external deps.
class Entrance extends StatefulWidget {
  final Widget child;
  final int delayMs;
  final Duration duration;
  final double slideY;

  const Entrance({super.key, required this.child, this.delayMs = 0, this.duration = const Duration(milliseconds: 520), this.slideY = 18});

  @override
  State<Entrance> createState() => _EntranceState();
}

class _EntranceState extends State<Entrance> with SingleTickerProviderStateMixin {
  late final AnimationController _c;
  late final Animation<double> _fade;
  late final Animation<Offset> _slide;
  late final Animation<double> _scale;

  @override
  void initState() {
    super.initState();
    _c = AnimationController(vsync: this, duration: kDesktopMinimal ? const Duration(milliseconds: 620) : widget.duration);
    _fade = CurvedAnimation(parent: _c, curve: Curves.easeOutCubic);
    _slide = Tween<Offset>(begin: Offset(0, kDesktopMinimal ? 10 : widget.slideY), end: Offset.zero)
        .animate(CurvedAnimation(parent: _c, curve: Curves.easeOutCubic));
    _scale = Tween<double>(begin: kDesktopMinimal ? 1.0 : 0.96, end: 1.0)
        .animate(CurvedAnimation(parent: _c, curve: kDesktopMinimal ? Curves.easeOutCubic : Curves.easeOutBack));
    if (widget.delayMs <= 0) {
      _c.forward();
    } else {
      Future.delayed(Duration(milliseconds: widget.delayMs), () {
        if (mounted) _c.forward();
      });
    }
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
      builder: (context, child) {
        return Opacity(
          opacity: _fade.value.clamp(0.0, 1.0),
          child: Transform.translate(
            offset: _slide.value,
            child: kDesktopMinimal ? child : Transform.scale(scale: _scale.value, child: child),
          ),
        );
      },
      child: widget.child,
    );
  }
}

class GradientButton extends StatefulWidget {
  final String label;
  final IconData? icon;
  final VoidCallback? onPressed;
  final bool primary;
  final Color accent;
  final bool compact;

  const GradientButton({
    super.key,
    required this.label,
    this.icon,
    this.onPressed,
    this.primary = false,
    this.accent = GColors.cyan,
    this.compact = false,
  });

  @override
  State<GradientButton> createState() => _GradientButtonState();
}

class _GradientButtonState extends State<GradientButton> {
  bool _hover = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    if (kDesktopMinimal) return _buildMinimal();
    return _buildLegacy();
  }

  Widget _buildMinimal() {
    final enabled = widget.onPressed != null;
    final primary = widget.primary;
    final radius = BorderRadius.circular(10);
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.forbidden,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedScale(
        scale: _pressed ? 0.985 : 1.0,
        duration: const Duration(milliseconds: 110),
        curve: Curves.easeOut,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOutCubic,
          decoration: BoxDecoration(
            borderRadius: radius,
            gradient: primary && enabled
                ? LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: _hover ? [const Color(0xFFA6EDD5), const Color(0xFF8ADCC1)] : [const Color(0xFF98E6CC), const Color(0xFF80D3B7)],
                  )
                : null,
            color: primary
                ? null
                : (enabled ? Colors.white.withValues(alpha: _hover ? 0.065 : 0.035) : Colors.white.withValues(alpha: 0.018)),
            border: primary
                ? Border.all(color: const Color(0x33FFFFFF))
                : Border.all(color: Colors.white.withValues(alpha: _hover ? 0.16 : 0.085)),
            boxShadow: primary && enabled
                ? [
                    BoxShadow(
                      color: const Color(0xFF8FDFC3).withValues(alpha: _hover ? 0.26 : 0.14),
                      blurRadius: _hover ? 22 : 14,
                      offset: const Offset(0, 5),
                    ),
                  ]
                : null,
          ),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: radius,
              onTap: widget.onPressed,
              onHighlightChanged: (v) => setState(() => _pressed = v),
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: widget.compact ? 11 : 15, vertical: widget.compact ? 7 : 9.5),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (widget.icon != null) ...[
                      Icon(
                        widget.icon,
                        size: 15.5,
                        color: (primary && enabled) ? const Color(0xFF0A1512) : (enabled ? GColors.textSoft : GColors.muted),
                      ),
                      const SizedBox(width: 6),
                    ],
                    Text(
                      widget.label,
                      style: TextStyle(
                        fontSize: widget.compact ? 12 : 12.8,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.1,
                        color: (primary && enabled) ? const Color(0xFF0A1512) : (enabled ? GColors.text : GColors.muted),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLegacy() {
    final enabled = widget.onPressed != null;
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.forbidden,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          gradient: widget.primary && enabled
              ? LinearGradient(colors: [widget.accent, Color.lerp(widget.accent, GColors.violet, 0.55)!])
              : null,
          color: widget.primary ? null : (enabled ? Colors.white.withValues(alpha: _hover ? 0.09 : 0.05) : Colors.white.withValues(alpha: 0.03)),
          border: Border.all(color: enabled ? widget.accent.withValues(alpha: _hover ? 0.85 : 0.38) : Colors.white.withValues(alpha: 0.10)),
          boxShadow: widget.primary && enabled
              ? [BoxShadow(color: widget.accent.withValues(alpha: _hover ? 0.38 : 0.22), blurRadius: _hover ? 20 : 12, offset: const Offset(0, 4))]
              : null,
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: widget.onPressed,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: widget.compact ? 12 : 16, vertical: widget.compact ? 7 : 10),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.icon != null) ...[
                    Icon(widget.icon, size: 16, color: widget.primary ? const Color(0xFF041220) : (enabled ? widget.accent : GColors.muted)),
                    const SizedBox(width: 6),
                  ],
                  Text(widget.label,
                      style: TextStyle(
                        fontSize: widget.compact ? 12.5 : 13.5,
                        fontWeight: FontWeight.w600,
                        color: widget.primary ? const Color(0xFF041220) : (enabled ? GColors.text : GColors.muted),
                      )),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class PillBadge extends StatelessWidget {
  final String text;
  final Color color;
  final IconData? icon;
  final bool dense;

  const PillBadge(this.text, {super.key, this.color = GColors.cyan, this.icon, this.dense = false});

  @override
  Widget build(BuildContext context) {
    if (kDesktopMinimal) {
      final ink = Color.lerp(color, GColors.text, 0.22)!;
      return Container(
        padding: EdgeInsets.symmetric(horizontal: dense ? 7 : 9, vertical: dense ? 2.5 : 4),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.075),
          borderRadius: BorderRadius.circular(7),
          border: Border.all(color: color.withValues(alpha: 0.17)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[Icon(icon, size: dense ? 10.5 : 12, color: color), const SizedBox(width: 4)],
            Text(
              text,
              style: TextStyle(fontSize: dense ? 10.2 : 11, fontWeight: FontWeight.w600, color: ink, letterSpacing: 0.1),
            ),
          ],
        ),
      );
    }
    return Container(
      padding: EdgeInsets.symmetric(horizontal: dense ? 8 : 10, vertical: dense ? 3 : 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color.withValues(alpha: 0.32)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[Icon(icon, size: dense ? 11 : 13, color: color), const SizedBox(width: 4)],
          Text(text, style: TextStyle(fontSize: dense ? 10.5 : 11.5, fontWeight: FontWeight.w600, color: color)),
        ],
      ),
    );
  }
}

class SectionHeader extends StatelessWidget {
  final String title;
  final String? subtitle;
  final IconData? icon;
  final Widget? trailing;
  final Color accent;

  const SectionHeader(this.title, {super.key, this.subtitle, this.icon, this.trailing, this.accent = GColors.cyan});

  @override
  Widget build(BuildContext context) {
    if (kDesktopMinimal) {
      return Row(
        children: [
          if (icon != null) ...[
            Icon(icon, size: 17, color: Color.lerp(accent, GColors.text, 0.15)),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: GColors.text, letterSpacing: 0.1)),
                if (subtitle != null) ...[
                  const SizedBox(height: 2),
                  Text(subtitle!, style: const TextStyle(fontSize: 11.2, color: GColors.muted, height: 1.35)),
                ],
              ],
            ),
          ),
          if (trailing != null) trailing!,
        ],
      );
    }
    return Row(
      children: [
        if (icon != null) ...[
          Container(
            padding: const EdgeInsets.all(7),
            decoration: BoxDecoration(
              color: accent.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: accent.withValues(alpha: 0.28)),
            ),
            child: Icon(icon, size: 16, color: accent),
          ),
          const SizedBox(width: 10),
        ],
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: GColors.text)),
              if (subtitle != null) Text(subtitle!, style: const TextStyle(fontSize: 11.5, color: GColors.muted)),
            ],
          ),
        ),
        if (trailing != null) trailing!,
      ],
    );
  }
}

class EmptyStateView extends StatelessWidget {
  final IconData icon;
  final String title;
  final String hint;
  final Widget? action;
  final Color accent;

  const EmptyStateView({super.key, this.icon = Icons.inbox_outlined, required this.title, this.hint = '', this.action, this.accent = GColors.cyan});

  @override
  Widget build(BuildContext context) {
    if (kDesktopMinimal) {
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Padding(
            padding: const EdgeInsets.all(26),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 54,
                  height: 54,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: accent.withValues(alpha: 0.07),
                    border: Border.all(color: accent.withValues(alpha: 0.18)),
                  ),
                  child: Icon(icon, size: 23, color: Color.lerp(accent, GColors.textSoft, 0.2)),
                ),
                const SizedBox(height: 14),
                Text(title, textAlign: TextAlign.center, style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: GColors.text)),
                if (hint.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(hint, textAlign: TextAlign.center, style: const TextStyle(fontSize: 12, color: GColors.muted, height: 1.55)),
                ],
                if (action != null) ...[const SizedBox(height: 16), action!],
              ],
            ),
          ),
        ),
      );
    }
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(colors: [accent.withValues(alpha: 0.25), accent.withValues(alpha: 0.04)]),
                  border: Border.all(color: accent.withValues(alpha: 0.35)),
                ),
                child: Icon(icon, size: 32, color: accent),
              ),
              const SizedBox(height: 16),
              Text(title, textAlign: TextAlign.center, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: GColors.text)),
              if (hint.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(hint, textAlign: TextAlign.center, style: const TextStyle(fontSize: 12.5, color: GColors.muted, height: 1.5)),
              ],
              if (action != null) ...[const SizedBox(height: 18), action!],
            ],
          ),
        ),
      ),
    );
  }
}

/// Metric slider row with label, percentage and change callback.
class MetricSlider extends StatelessWidget {
  final String label;
  final double value;
  final Color color;
  final ValueChanged<double>? onChanged;
  final String? suffix;

  const MetricSlider({super.key, required this.label, required this.value, this.color = GColors.cyan, this.onChanged, this.suffix});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(label, style: TextStyle(fontSize: kDesktopMinimal ? 12 : 12.5, color: GColors.textSoft, fontWeight: FontWeight.w500)),
            Text(
              suffix ?? '${(value * 100).round()}%',
              style: TextStyle(fontSize: kDesktopMinimal ? 11.5 : 12, color: kDesktopMinimal ? GColors.accent : color, fontWeight: FontWeight.w700),
            ),
          ],
        ),
        Slider(value: value.clamp(0.0, 1.0), activeColor: kDesktopMinimal ? GColors.accent : color, onChanged: onChanged),
      ],
    );
  }
}

/// Quiet desktop page header: title + one-line subtitle + trailing actions.
/// No icon block, no uppercase badge, no glow.
class MinimalPageHeader extends StatelessWidget {
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final Widget? leading;

  const MinimalPageHeader({super.key, required this.title, this.subtitle, this.trailing, this.leading});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        if (leading != null) ...[leading!, const SizedBox(width: 10)],
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: const TextStyle(fontSize: 21, fontWeight: FontWeight.w700, color: GColors.text, letterSpacing: 0.1, height: 1.25)),
              if (subtitle != null) ...[
                const SizedBox(height: 4),
                Text(subtitle!, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11.8, color: GColors.muted, letterSpacing: 0.1)),
              ],
            ],
          ),
        ),
        if (trailing != null) ...[const SizedBox(width: 14), trailing!],
      ],
    );
  }
}

class MinimalIconButton extends StatefulWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback? onTap;
  final bool loading;
  final double size;

  const MinimalIconButton({super.key, required this.icon, required this.tooltip, this.onTap, this.loading = false, this.size = 16.5});

  @override
  State<MinimalIconButton> createState() => _MinimalIconButtonState();
}

class _MinimalIconButtonState extends State<MinimalIconButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: widget.onTap != null ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(9),
              color: _hover ? Colors.white.withValues(alpha: 0.055) : Colors.transparent,
              border: Border.all(color: _hover ? Colors.white.withValues(alpha: 0.10) : const Color(0x12FFFFFF)),
            ),
            child: Center(
              child: AnimatedRotation(
                turns: widget.loading ? 0.5 : 0,
                duration: const Duration(milliseconds: 620),
                curve: Curves.easeInOutCubic,
                child: Icon(widget.icon, size: widget.size, color: widget.loading ? GColors.accent : const Color(0xFF9A9993)),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
