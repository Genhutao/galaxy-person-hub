import 'dart:math' as math;
import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';

/// Deep-space animated backdrop: drifting nebula glows, twinkling stars and
/// gentle pointer parallax. Repaint-bound isolated so UI stays smooth.
class GalaxyBackdrop extends StatefulWidget {
  final Widget child;
  final Color accent;

  const GalaxyBackdrop({super.key, required this.child, this.accent = GColors.cyan});

  @override
  State<GalaxyBackdrop> createState() => _GalaxyBackdropState();
}

class _GalaxyBackdropState extends State<GalaxyBackdrop> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  Offset _mouse = Offset.zero;
  Offset _smooth = Offset.zero;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: const Duration(seconds: 28))..repeat();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerHover: (e) => setState(() {
        final size = MediaQuery.sizeOf(context);
        _mouse = Offset((e.position.dx / math.max(1, size.width)) - 0.5, (e.position.dy / math.max(1, size.height)) - 0.5);
      }),
      child: Stack(
        fit: StackFit.expand,
        children: [
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [GColors.bg0, Color(0xFF080D1E), Color(0xFF0B1028), Color(0xFF090D1B)],
              ),
            ),
          ),
          Positioned.fill(
            child: IgnorePointer(
              child: RepaintBoundary(
                child: AnimatedBuilder(
                  animation: _ctrl,
                  builder: (context, _) {
                    _smooth = _smooth + (_mouse - _smooth) * 0.06;
                    return CustomPaint(painter: _NebulaPainter(_ctrl.value, _smooth, widget.accent));
                  },
                ),
              ),
            ),
          ),
          Positioned.fill(child: widget.child),
        ],
      ),
    );
  }
}

class _NebulaPainter extends CustomPainter {
  final double t;
  final Offset mouse;
  final Color accent;
  late final List<Offset> _stars;

  _NebulaPainter(this.t, this.mouse, this.accent) {
    final rnd = math.Random(42);
    _stars = List.generate(110, (_) => Offset(rnd.nextDouble(), rnd.nextDouble()));
  }

  @override
  void paint(Canvas canvas, Size size) {
    final angle = t * 2 * math.pi;
    void blob(double cx, double cy, double r, Color color, Offset drift) {
      final center = Offset(cx * size.width, cy * size.height) + drift;
      final rect = Rect.fromCircle(center: center, radius: r * math.max(size.width, size.height));
      final paint = Paint()
        ..shader = RadialGradient(colors: [color.withValues(alpha: 0.16), color.withValues(alpha: 0.05), color.withValues(alpha: 0.0)], stops: const [0.0, 0.45, 1.0]).createShader(rect);
      canvas.drawCircle(center, rect.width / 2, paint);
    }

    blob(0.18 + 0.05 * math.sin(angle), 0.12 + 0.06 * math.cos(angle), 0.55, accent, Offset(mouse.dx * -28, mouse.dy * -28));
    blob(0.88 + 0.04 * math.cos(angle * 0.8), 0.18 + 0.05 * math.sin(angle * 1.2), 0.50, GColors.violet, Offset(mouse.dx * -40, mouse.dy * -40));
    blob(0.72 + 0.05 * math.sin(angle * 0.6 + 1), 0.88 + 0.03 * math.cos(angle), 0.55, GColors.pink.withValues(alpha: 0.8), Offset(mouse.dx * -22, mouse.dy * -22));
    blob(0.22, 0.86 + 0.04 * math.sin(angle + 2), 0.42, GColors.sky, Offset(mouse.dx * -35, mouse.dy * -35));

    final starPaint = Paint()..color = Colors.white;
    for (var i = 0; i < _stars.length; i++) {
      final s = _stars[i];
      final px = (s.dx * size.width + mouse.dx * (i % 5 + 2) * 5) % size.width;
      final py = (s.dy * size.height + mouse.dy * (i % 5 + 2) * 5) % size.height;
      final twinkle = 0.18 + 0.45 * (0.5 + 0.5 * math.sin(angle * 3 + i * 1.7));
      starPaint.color = (i % 7 == 0 ? accent : Colors.white).withValues(alpha: twinkle);
      canvas.drawCircle(Offset(px, py), (i % 9 == 0) ? 1.6 : 1.05, starPaint);
    }

    // Subtle grid lines for spatial depth.
    final grid = Paint()
      ..color = accent.withValues(alpha: 0.028)
      ..strokeWidth = 1;
    const step = 64.0;
    final offX = mouse.dx * -10;
    for (double x = offX % step; x < size.width; x += step) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), grid);
    }
    for (double y = (mouse.dy * -10) % step; y < size.height; y += step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }
  }

  @override
  bool shouldRepaint(covariant _NebulaPainter oldDelegate) => true;
}
