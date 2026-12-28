import 'dart:ui';
import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';

/// Surface card with optional accent selection and hover lift.
///
/// - Desktop minimal: flat warm-graphite surface, hairline border, soft shadow,
///   gentle hover lift + shadow bloom.
/// - Legacy web: glassmorphism with neon gradient border / glow (unchanged).
class GlassCard extends StatefulWidget {
  final Widget child;
  final double borderRadius;
  final EdgeInsetsGeometry padding;
  final Color? accent;
  final bool selected;
  final bool blur;
  final VoidCallback? onTap;
  final VoidCallback? onDoubleTap;
  final bool hoverLift;
  final String? semanticLabel;

  const GlassCard({
    super.key,
    required this.child,
    this.borderRadius = 20,
    this.padding = const EdgeInsets.all(16),
    this.accent,
    this.selected = false,
    this.blur = false,
    this.onTap,
    this.onDoubleTap,
    this.hoverLift = true,
    this.semanticLabel,
  });

  @override
  State<GlassCard> createState() => _GlassCardState();
}

class _GlassCardState extends State<GlassCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    if (kDesktopMinimal) return _buildMinimal();
    return _buildLegacy();
  }

  Widget _buildMinimal() {
    final accent = widget.accent ?? GColors.accent;
    final hover = _hover && widget.hoverLift;
    final interactive = widget.onTap != null || widget.onDoubleTap != null;
    final radius = BorderRadius.circular(widget.borderRadius);
    final selected = widget.selected;

    Widget content = AnimatedContainer(
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
      padding: widget.padding,
      decoration: BoxDecoration(
        borderRadius: radius,
        color: selected ? Color.lerp(GColors.panel, accent, 0.07) : Color.lerp(GColors.panel, Colors.white, hover ? 0.022 : 0.0),
        border: Border.all(
          color: selected ? accent.withValues(alpha: 0.34) : Colors.white.withValues(alpha: hover ? 0.13 : 0.065),
          width: 1,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: hover ? 0.42 : 0.30),
            blurRadius: hover ? 34 : 22,
            offset: Offset(0, hover ? 16 : 10),
          ),
          if (selected) BoxShadow(color: accent.withValues(alpha: 0.07), blurRadius: 26, offset: const Offset(0, 8)),
        ],
      ),
      child: widget.child,
    );

    Widget result = MouseRegion(
      cursor: interactive ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedSlide(
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
        offset: hover && interactive ? const Offset(0, -0.012) : Offset.zero,
        child: content,
      ),
    );

    if (interactive) {
      result = GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        onDoubleTap: widget.onDoubleTap,
        child: result,
      );
    }
    return Semantics(label: widget.semanticLabel, button: widget.onTap != null, child: result);
  }

  Widget _buildLegacy() {
    final accent = widget.accent ?? GColors.cyan;
    final active = widget.selected || _hover;
    final radius = BorderRadius.circular(widget.borderRadius);

    Widget content = Container(
      padding: widget.padding,
      decoration: BoxDecoration(
        borderRadius: radius,
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: widget.selected
              ? [accent.withValues(alpha: 0.16), const Color(0xB8142246)]
              : _hover
                  ? [Colors.white.withValues(alpha: 0.075), const Color(0xA8121D3A)]
                  : [Colors.white.withValues(alpha: 0.05), const Color(0x99111B35)],
        ),
        border: Border.all(
          color: widget.selected ? accent.withValues(alpha: 0.7) : (active ? accent.withValues(alpha: 0.38) : Colors.white.withValues(alpha: 0.08)),
          width: widget.selected ? 1.5 : 1.0,
        ),
        boxShadow: [
          BoxShadow(
            color: accent.withValues(alpha: widget.selected ? 0.22 : (_hover && widget.hoverLift ? 0.16 : 0.04)),
            blurRadius: widget.selected ? 28 : (_hover ? 20 : 14),
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: widget.child,
    );

    if (widget.blur) {
      content = ClipRRect(borderRadius: radius, child: BackdropFilter(filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14), child: content));
    }

    Widget result = MouseRegion(
      cursor: (widget.onTap != null || widget.onDoubleTap != null) ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedScale(
        scale: (_hover && widget.hoverLift && widget.onTap != null) ? 1.012 : 1.0,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
        child: content,
      ),
    );

    if (widget.onTap != null || widget.onDoubleTap != null) {
      result = GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        onDoubleTap: widget.onDoubleTap,
        child: result,
      );
    }
    return Semantics(label: widget.semanticLabel, button: widget.onTap != null, child: result);
  }
}
