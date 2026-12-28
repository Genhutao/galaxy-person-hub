import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';

/// Shimmering skeleton block for loading states.
class SkeletonBox extends StatefulWidget {
  final double? width;
  final double height;
  final double radius;

  const SkeletonBox({super.key, this.width, this.height = 14, this.radius = 8});

  @override
  State<SkeletonBox> createState() => _SkeletonBoxState();
}

class _SkeletonBoxState extends State<SkeletonBox> with SingleTickerProviderStateMixin {
  late final AnimationController _c;

  @override
  void initState() {
    super.initState();
    _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400))..repeat(reverse: true);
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
        if (kDesktopMinimal) {
          return Container(
            width: widget.width,
            height: widget.height,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(widget.radius),
              color: Colors.white.withValues(alpha: 0.035 + 0.035 * t),
            ),
          );
        }
        return Container(
          width: widget.width,
          height: widget.height,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(widget.radius),
            gradient: LinearGradient(
              begin: Alignment(-1 + t * 2 - 0.6, 0),
              end: Alignment(-1 + t * 2 + 0.6, 0),
              colors: [
                Colors.white.withValues(alpha: 0.045),
                Colors.white.withValues(alpha: 0.10),
                Colors.white.withValues(alpha: 0.045),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// A full-panel loading placeholder composed of skeleton rows.
class SkeletonPanel extends StatelessWidget {
  final int rows;
  final double rowHeight;
  const SkeletonPanel({super.key, this.rows = 5, this.rowHeight = 62});

  @override
  Widget build(BuildContext context) {
    return Column(
      children: List.generate(
        rows,
        (i) => Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Row(
            children: [
              const SkeletonBox(width: 44, height: 44, radius: 14),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SkeletonBox(width: 140 + (i % 3) * 40, height: 13),
                    const SizedBox(height: 8),
                    SkeletonBox(width: 90 + (i % 2) * 60, height: 10),
                  ],
                ),
              ),
              SkeletonBox(width: 64, height: rowHeight * 0.4, radius: 12),
            ],
          ),
        ),
      ),
    );
  }
}

/// Error state with a retry affordance.
class ErrorRetryView extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;
  final String title;

  const ErrorRetryView({super.key, required this.message, required this.onRetry, this.title = '加载失败'});

  @override
  Widget build(BuildContext context) {
    final compact = kDesktopMinimal;
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: compact ? 400 : 460),
        child: Padding(
          padding: EdgeInsets.all(compact ? 22 : 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: compact ? 54 : 68,
                height: compact ? 54 : 68,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: GColors.coral.withValues(alpha: compact ? 0.07 : 0.10),
                  border: Border.all(color: GColors.coral.withValues(alpha: compact ? 0.2 : 0.4)),
                ),
                child: Icon(Icons.cloud_off_rounded, color: GColors.coral, size: compact ? 23 : 30),
              ),
              SizedBox(height: compact ? 14 : 16),
              Text(title, style: TextStyle(color: GColors.text, fontSize: compact ? 14.5 : 16, fontWeight: compact ? FontWeight.w600 : FontWeight.w700)),
              const SizedBox(height: 8),
              Text(message, textAlign: TextAlign.center, style: TextStyle(color: GColors.muted, fontSize: compact ? 12 : 12.5, height: 1.55)),
              SizedBox(height: compact ? 16 : 18),
              GradientButton(label: '重新加载', icon: Icons.refresh_rounded, onPressed: onRetry, primary: true),
            ],
          ),
        ),
      ),
    );
  }
}

/// Styled section container used inside feature pages.
class FeaturePanel extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color? accent;
  final bool selected;
  final double radius;

  const FeaturePanel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(18),
    this.accent,
    this.selected = false,
    this.radius = 20,
  });

  @override
  Widget build(BuildContext context) {
    if (kDesktopMinimal) {
      final a = accent ?? GColors.accent;
      final r = BorderRadius.circular(radius > 20 ? 16 : radius);
      return Container(
        padding: padding,
        decoration: BoxDecoration(
          borderRadius: r,
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: selected
                ? [Color.lerp(GColors.panel, a, 0.085)!, Color.lerp(GColors.panel, Colors.black, 0.06)!]
                : [const Color(0xFF14161A), const Color(0xFF101216)],
          ),
          border: Border.all(color: selected ? a.withValues(alpha: 0.30) : Colors.white.withValues(alpha: 0.065)),
          boxShadow: [
            BoxShadow(color: Colors.black.withValues(alpha: 0.28), blurRadius: 24, offset: const Offset(0, 10)),
            if (selected) BoxShadow(color: a.withValues(alpha: 0.06), blurRadius: 28, offset: const Offset(0, 8)),
          ],
        ),
        child: child,
      );
    }
    final a = accent ?? GColors.cyan;
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: selected
              ? [a.withValues(alpha: 0.14), const Color(0xB3121D3C)]
              : [Colors.white.withValues(alpha: 0.055), const Color(0x9E0D1730)],
        ),
        border: Border.all(color: selected ? a.withValues(alpha: 0.6) : Colors.white.withValues(alpha: 0.075)),
        boxShadow: [
          BoxShadow(color: Colors.black.withValues(alpha: 0.25), blurRadius: 22, offset: const Offset(0, 10)),
          if (selected) BoxShadow(color: a.withValues(alpha: 0.16), blurRadius: 30, offset: const Offset(0, 6)),
        ],
      ),
      child: child,
    );
  }
}

/// Small keyboard-key chip.
class KbdChip extends StatelessWidget {
  final String label;
  const KbdChip(this.label, {super.key});

  @override
  Widget build(BuildContext context) {
    if (kDesktopMinimal) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.035),
          borderRadius: BorderRadius.circular(5),
          border: Border.all(color: Colors.white.withValues(alpha: 0.09)),
        ),
        child: Text(label, style: const TextStyle(fontSize: 9.2, color: GColors.muted, fontWeight: FontWeight.w600, fontFamily: 'Consolas', letterSpacing: 0.2)),
      );
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: Colors.white.withValues(alpha: 0.14)),
      ),
      child: Text(label, style: const TextStyle(fontSize: 10, color: GColors.textSoft, fontWeight: FontWeight.w600, fontFamily: 'Consolas')),
    );
  }
}

/// Reusable labelled field wrapper for forms.
class LabeledField extends StatelessWidget {
  final String label;
  final Widget child;
  final String? hint;
  final bool required;

  const LabeledField({super.key, required this.label, required this.child, this.hint, this.required = false});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(label, style: const TextStyle(fontSize: 12.5, color: GColors.textSoft, fontWeight: FontWeight.w600)),
            if (required) const Text(' *', style: TextStyle(color: GColors.coral, fontSize: 12.5)),
            if (hint != null) ...[
              const SizedBox(width: 8),
              Expanded(child: Text(hint!, style: const TextStyle(fontSize: 11, color: GColors.muted))),
            ],
          ],
        ),
        const SizedBox(height: 7),
        child,
      ],
    );
  }
}
