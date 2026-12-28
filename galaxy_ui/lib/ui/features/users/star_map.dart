import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';

class _DropChip {
  final String label;
  final String? group;
  final String? action; // star | pin
  final bool more;
  final IconData? icon;
  final Color color;

  const _DropChip({required this.label, this.group, this.action, this.more = false, this.icon, this.color = GColors.cyan});
}

/// Interactive constellation map of the user directory.
///
/// - Drag a node to reposition it (persisted through [onMoveNode]) or drop it
///   on the bottom bucket bar to batch-assign a group / star / pin.
/// - Drag empty space to pan; wheel or controls to zoom; fit-to-screen button.
/// - Click a node to select; click twice quickly (or double click) to enlarge.
class StarMapCanvas extends StatefulWidget {
  final List<UserProfile> users;
  final Map<String, Offset> positions;
  final String? selectedKey;
  final Set<String> selectedKeys;
  final List<GroupStat> quickGroups;
  final void Function(String? key) onSelect;
  final void Function(String key, Offset pos) onMoveNode;
  final void Function(String key) onOpenFocus;
  final void Function(List<String> keys, String groupLabel) onDropGroup;
  final void Function(List<String> keys, String action) onDropAction;
  final void Function(List<String> keys) onPickGroup;

  const StarMapCanvas({
    super.key,
    required this.users,
    required this.positions,
    required this.selectedKey,
    required this.selectedKeys,
    required this.quickGroups,
    required this.onSelect,
    required this.onMoveNode,
    required this.onOpenFocus,
    required this.onDropGroup,
    required this.onDropAction,
    required this.onPickGroup,
  });

  @override
  State<StarMapCanvas> createState() => _StarMapCanvasState();
}

class _StarMapCanvasState extends State<StarMapCanvas> with TickerProviderStateMixin {
  static const double _chipW = 96;
  static const double _chipGap = 8;
  static const double _chipStride = _chipW + _chipGap;

  double _scale = 1.0;
  Offset _offset = Offset.zero;
  Size _size = Size.zero;
  bool _fitted = false;

  // animation for fit / focus / zoom buttons
  late final AnimationController _anim;
  double _animScaleFrom = 1, _animScaleTo = 1;
  Offset _animOffsetFrom = Offset.zero, _animOffsetTo = Offset.zero;

  // continuous pulse for selected ring & travelling particles
  late final AnimationController _pulse;

  String? _hoverKey;
  String? _dragKey;
  Offset? _dragWorld;
  int? _hoverDrop;
  List<_DropChip> _dropChips = const [];

  // pan state
  bool _panning = false;
  bool _moved = false;
  Offset _downPos = Offset.zero;

  // manual double-click detection
  String? _lastTapKey;
  DateTime _lastTapTime = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    _anim = AnimationController(vsync: this, duration: const Duration(milliseconds: 320));
    _anim.addListener(_onAnimTick);
    _pulse = AnimationController(vsync: this, duration: const Duration(seconds: 3))..repeat();
  }

  void _onAnimTick() {
    final t = Curves.easeOutCubic.transform(_anim.value);
    setState(() {
      _scale = _animScaleFrom + (_animScaleTo - _animScaleFrom) * t;
      _offset = Offset.lerp(_animOffsetFrom, _animOffsetTo, t)!;
    });
  }

  @override
  void dispose() {
    _anim.dispose();
    _pulse.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant StarMapCanvas oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedKey != widget.selectedKey && widget.selectedKey != null && _fitted && _size != Size.zero) {
      final pos = widget.positions[widget.selectedKey!];
      if (pos != null) {
        final s = pos * _scale + _offset;
        final margin = 70.0;
        final visible = s.dx > margin && s.dx < _size.width - margin && s.dy > margin && s.dy < _size.height - 90;
        if (!visible) {
          final target = Offset(_size.width / 2, (_size.height - 30) / 2) - pos * _scale;
          _animateTo(_scale, target);
        }
      }
    }
  }

  // ------------------------------------------------------------------ transforms
  Offset _toScreen(Offset w) => w * _scale + _offset;
  Offset _toWorld(Offset s) => (s - _offset) / _scale;

  double get _ownerRadius => widget.users.any((u) => u.isSelf) ? 32.0 : 0.0;

  double _nodeWorldRadius(UserProfile u) {
    if (u.isSelf) return 32;
    if (u.isGroup) return 26 + u.closeness * 4;
    return 18 + u.closeness * 8 + math.min(u.messageCount, 12) * 0.35;
  }

  Offset _posOf(UserProfile u) {
    if (_dragKey == u.profileKey && _dragWorld != null) return _dragWorld!;
    return widget.positions[u.profileKey] ?? Offset.zero;
  }

  Offset _ownerWorld() {
    for (final u in widget.users) {
      if (u.isSelf) return widget.positions[u.profileKey] ?? Offset.zero;
    }
    return Offset.zero;
  }

  void _fitTo(Size size, {bool animate = true, double topInset = 0}) {
    if (widget.users.isEmpty || size == Size.zero) return;
    double minX = 0, maxX = 0, minY = 0, maxY = 0;
    for (final u in widget.users) {
      final p = widget.positions[u.profileKey] ?? Offset.zero;
      minX = math.min(minX, p.dx);
      maxX = math.max(maxX, p.dx);
      minY = math.min(minY, p.dy);
      maxY = math.max(maxY, p.dy);
    }
    final bw = math.max(1.0, maxX - minX);
    final bh = math.max(1.0, maxY - minY);
    final availW = math.max(120.0, size.width - 96);
    final availH = math.max(120.0, size.height - 150 - topInset);
    final s = math.min(availW / (bw + 150), availH / (bh + 150)).clamp(0.32, 1.55);
    final center = Offset((minX + maxX) / 2, (minY + maxY) / 2);
    final target = Offset(size.width / 2, (size.height - 54 + topInset) / 2) - center * s;
    if (animate) {
      _animateTo(s, target);
    } else {
      setState(() {
        _scale = s;
        _offset = target;
      });
    }
  }

  void _animateTo(double scale, Offset offset) {
    _animScaleFrom = _scale;
    _animScaleTo = scale.clamp(0.28, 2.6);
    _animOffsetFrom = _offset;
    _animOffsetTo = offset;
    _anim.forward(from: 0);
  }

  void _zoomAround(Offset focal, double nextScale) {
    final s = nextScale.clamp(0.28, 2.6);
    final world = _toWorld(focal);
    final nextOffset = focal - world * s;
    setState(() {
      _scale = s;
      _offset = nextOffset;
    });
  }

  // ------------------------------------------------------------------ drop chips
  List<_DropChip> _computeChips(double width) {
    final maxChips = ((width - 32 + _chipGap) / _chipStride).floor().clamp(2, 8);
    final chips = <_DropChip>[];
    final groups = widget.quickGroups;
    // reserve 2 slots for star/pin
    final groupSlots = maxChips - 2;
    if (groups.length <= groupSlots) {
      for (final g in groups) {
        chips.add(_DropChip(label: g.name, group: g.name, icon: Icons.folder_rounded, color: GColors.cyan));
      }
    } else {
      for (var i = 0; i < groupSlots - 1; i++) {
        chips.add(_DropChip(label: groups[i].name, group: groups[i].name, icon: Icons.folder_rounded, color: GColors.cyan));
      }
      chips.add(const _DropChip(label: '更多分组…', more: true, icon: Icons.more_horiz_rounded, color: GColors.textSoft));
    }
    if (maxChips >= 2) {
      chips.add(const _DropChip(label: '星标', action: 'star', icon: Icons.star_rounded, color: GColors.amber));
      chips.add(const _DropChip(label: '置顶', action: 'pin', icon: Icons.push_pin_rounded, color: GColors.cyan));
    }
    return chips;
  }

  int? _chipIndexAt(Offset local, Size size) {
    if (_dropChips.isEmpty) return null;
    if (local.dy < size.height - 96) return null;
    final idx = ((local.dx - 16) / _chipStride).floor();
    if (idx < 0 || idx >= _dropChips.length) return null;
    return idx;
  }

  // ------------------------------------------------------------------ hit test
  UserProfile? _hitNode(Offset local) {
    UserProfile? best;
    double bestDist = double.infinity;
    for (final u in widget.users) {
      final s = _toScreen(_posOf(u));
      final r = math.max(12.0, _nodeWorldRadius(u) * _scale);
      final d = (s - local).distance;
      if (d <= r + 10 && d < bestDist) {
        bestDist = d;
        best = u;
      }
    }
    return best;
  }

  // ------------------------------------------------------------------ pointer handlers
  void _handleTap(Offset local) {
    final hit = _hitNode(local);
    final now = DateTime.now();
    if (hit != null) {
      if (_lastTapKey == hit.profileKey && now.difference(_lastTapTime) < Duration(milliseconds: 360)) {
        _lastTapKey = null;
        widget.onOpenFocus(hit.profileKey);
        return;
      }
      _lastTapKey = hit.profileKey;
      _lastTapTime = now;
      widget.onSelect(hit.profileKey);
    } else {
      _lastTapKey = null;
      if (widget.selectedKey != null) widget.onSelect(null);
    }
  }

  List<String> _dragKeys() {
    final k = _dragKey;
    if (k == null) return const [];
    if (widget.selectedKeys.contains(k) && widget.selectedKeys.length > 1) {
      return widget.selectedKeys.toList();
    }
    return [k];
  }

  void _onPanStart(DragStartDetails d) {
    _downPos = d.localPosition;
    _moved = false;
    final hit = _hitNode(d.localPosition);
    if (hit != null) {
      _dragKey = hit.profileKey;
      _dragWorld = _posOf(hit);
      _hoverDrop = null;
      _anim.stop();
      setState(() {});
    } else {
      _panning = true;
    }
  }

  void _onPanUpdate(DragUpdateDetails d) {
    if (_dragKey != null) {
      if (!_moved && (d.localPosition - _downPos).distance > 4) _moved = true;
      setState(() {
        _dragWorld = _dragWorld! + d.delta / _scale;
        _hoverDrop = _chipIndexAt(d.localPosition, _size);
      });
    } else if (_panning) {
      if (!_moved && (d.localPosition - _downPos).distance > 4) _moved = true;
      setState(() {
        _offset += d.delta;
      });
    }
  }

  void _onPanEnd(DragEndDetails d) {
    if (_dragKey != null) {
      final key = _dragKey!;
      final drop = _hoverDrop;
      final world = _dragWorld;
      final moved = _moved;
      final keys = _dragKeys();
      setState(() {
        _dragKey = null;
        _dragWorld = null;
        _hoverDrop = null;
      });
      if (drop != null && drop < _dropChips.length) {
        final chip = _dropChips[drop];
        if (chip.more) {
          widget.onPickGroup(keys);
        } else if (chip.group != null) {
          widget.onDropGroup(keys, chip.group!);
        } else if (chip.action != null) {
          widget.onDropAction(keys, chip.action!);
        }
      } else if (moved && world != null) {
        widget.onMoveNode(key, world);
      } else {
        _handleTap(_downPos);
      }
    } else if (_panning) {
      final wasMoved = _moved;
      _panning = false;
      if (!wasMoved) _handleTap(_downPos);
    }
    _moved = false;
  }

  void _onPanCancel() {
    setState(() {
      _dragKey = null;
      _dragWorld = null;
      _hoverDrop = null;
      _panning = false;
    });
  }

  void _onHover(PointerHoverEvent e) {
    if (_dragKey != null) return;
    final hit = _hitNode(e.localPosition);
    final key = hit?.profileKey;
    if (key != _hoverKey) setState(() => _hoverKey = key);
  }

  // ------------------------------------------------------------------ build
  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        if (!_fitted && size.width > 10 && size.height > 10 && widget.users.isNotEmpty) {
          _size = size;
          _fitted = true;
          final posSnapshot = Map<String, Offset>.from(widget.positions);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            final anyVisible = widget.users.any((u) {
              final p = posSnapshot[u.profileKey];
              if (p == null) return false;
              return p.dx.abs() < 900 && p.dy.abs() < 900;
            });
            _fitTo(size, animate: false);
            if (!anyVisible) _fitTo(size, animate: false);
          });
        } else if (_fitted && size != _size && size.width > 10 && size.height > 10) {
          // Keep current center while resizing.
          final delta = Offset((size.width - _size.width) / 2, (size.height - _size.height) / 2);
          _offset += delta;
          _size = size;
        }

        _dropChips = _computeChips(size.width);
        final effectivePositions = <String, Offset>{};
        for (final u in widget.users) {
          effectivePositions[u.profileKey] = _posOf(u);
        }

        final ownerScreen = _toScreen(_ownerWorld());

        return ClipRRect(
          borderRadius: BorderRadius.circular(22),
          child: Stack(
            children: [
              Positioned.fill(
                child: MouseRegion(
                  cursor: _dragKey != null
                      ? SystemMouseCursors.grabbing
                      : (_hoverKey != null ? SystemMouseCursors.click : SystemMouseCursors.grab),
                  onHover: _onHover,
                  onExit: (_) {
                    if (_hoverKey != null) setState(() => _hoverKey = null);
                  },
                  child: Listener(
                    onPointerSignal: (event) {
                      if (event is PointerScrollEvent) {
                        final factor = math.exp(-event.scrollDelta.dy * 0.0016);
                        _zoomAround(event.localPosition, _scale * factor);
                      }
                    },
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapUp: (d) {
                        if (!_moved) _handleTap(d.localPosition);
                      },
                      onPanStart: _onPanStart,
                      onPanUpdate: _onPanUpdate,
                      onPanEnd: _onPanEnd,
                      onPanCancel: _onPanCancel,
                      child: RepaintBoundary(
                        child: AnimatedBuilder(
                          animation: _pulse,
                          builder: (context, _) {
                            return CustomPaint(
                              size: Size.infinite,
                              painter: _StarMapPainter(
                                users: widget.users,
                                positions: effectivePositions,
                                selectedKey: widget.selectedKey,
                                multiSelected: widget.selectedKeys,
                                hoverKey: _hoverKey,
                                draggingKey: _dragKey,
                                scale: _scale,
                                offset: _offset,
                                ownerScreen: ownerScreen,
                                pulse: _pulse.value,
                                ownerRadius: _ownerRadius,
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              // Top-left hint chips
              Positioned(
                left: 14,
                top: 48,
                child: IgnorePointer(
                  child: Row(
                    children: const [
                      _MapHint(icon: Icons.open_with_rounded, label: '拖拽节点'),
                      SizedBox(width: 6),
                      _MapHint(icon: Icons.zoom_in_rounded, label: '滚轮缩放'),
                      SizedBox(width: 6),
                      _MapHint(icon: Icons.touch_app_rounded, label: '双击放大'),
                    ],
                  ),
                ),
              ),
              // Zoom controls
              Positioned(
                right: 14,
                top: 14,
                child: _ZoomBar(
                  scale: _scale,
                  onZoom: (s) => _zoomAround(Offset(size.width / 2, (size.height - 40) / 2), s),
                  onStep: (dir) => _zoomAround(Offset(size.width / 2, (size.height - 40) / 2), _scale * (dir > 0 ? 1.22 : 1 / 1.22)),
                  onFit: () => _fitTo(size),
                  onCenter: () => _fitTo(size),
                ),
              ),
              // Legend
              Positioned(
                left: 16,
                bottom: 16,
                child: IgnorePointer(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: const Color(0x99101A33),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final e in const [
                          ('主用户', GColors.cyan),
                          ('QQ 好友', GColors.mint),
                          ('QQ 群', GColors.violet),
                          ('自定义', GColors.amber),
                        ])
                          Padding(
                            padding: const EdgeInsets.only(right: 9),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 6,
                                  height: 6,
                                  decoration: BoxDecoration(shape: BoxShape.circle, color: e.$2, boxShadow: [BoxShadow(color: e.$2.withValues(alpha: 0.7), blurRadius: 6)]),
                                ),
                                const SizedBox(width: 4),
                                Text(e.$1, style: const TextStyle(fontSize: 9.5, color: GColors.textSoft)),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
              // Drop bucket bar
              Positioned(
                left: 16,
                right: 16,
                bottom: 12,
                child: IgnorePointer(
                  ignoring: _dragKey == null,
                  child: AnimatedSlide(
                    offset: _dragKey != null ? Offset.zero : const Offset(0, 0.35),
                    duration: const Duration(milliseconds: 200),
                    curve: Curves.easeOutCubic,
                    child: AnimatedOpacity(
                      opacity: _dragKey != null ? 1 : 0,
                      duration: const Duration(milliseconds: 180),
                      child: Container(
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(16),
                          gradient: LinearGradient(colors: kDesktopMinimal ? const [Color(0xF2181A1E), Color(0xF2121417)] : const [Color(0xF2131F40), Color(0xF20B1228)]),
                          border: Border.all(color: GColors.cyan.withValues(alpha: 0.45)),
                          boxShadow: [
                            BoxShadow(color: Colors.black.withValues(alpha: 0.5), blurRadius: 26, offset: const Offset(0, 10)),
                            BoxShadow(color: GColors.cyan.withValues(alpha: 0.16), blurRadius: 30),
                          ],
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(left: 4, bottom: 6),
                              child: Row(
                                children: [
                                  const Icon(Icons.drag_indicator_rounded, size: 13, color: GColors.cyan),
                                  const SizedBox(width: 4),
                                  Text(
                                    '松开以应用：移动 ${_dragKeys().length > 1 ? '${_dragKeys().length} 位用户' : '该用户'} 到分组 / 星标 / 置顶',
                                    style: const TextStyle(fontSize: 10.5, color: GColors.textSoft, fontWeight: FontWeight.w600),
                                  ),
                                ],
                              ),
                            ),
                            Row(
                              children: [
                                for (var i = 0; i < _dropChips.length; i++)
                                  Padding(
                                    padding: const EdgeInsets.only(right: _chipGap),
                                    child: _DropChipView(chip: _dropChips[i], active: _hoverDrop == i, width: _chipW),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _MapHint extends StatelessWidget {
  final IconData icon;
  final String label;
  const _MapHint({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: const Color(0x99101A33),
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 11, color: GColors.textSoft),
          const SizedBox(width: 4),
          Text(label, style: const TextStyle(fontSize: 9.5, color: GColors.textSoft)),
        ],
      ),
    );
  }
}

class _DropChipView extends StatelessWidget {
  final _DropChip chip;
  final bool active;
  final double width;
  const _DropChipView({required this.chip, required this.active, required this.width});

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 140),
      width: width,
      height: 34,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        color: active ? chip.color.withValues(alpha: 0.26) : Colors.white.withValues(alpha: 0.05),
        border: Border.all(color: active ? chip.color : Colors.white.withValues(alpha: 0.12), width: active ? 1.5 : 1),
        boxShadow: active ? [BoxShadow(color: chip.color.withValues(alpha: 0.4), blurRadius: 16)] : null,
      ),
      child: Row(
        children: [
          Icon(chip.icon ?? Icons.folder_rounded, size: 13, color: active ? chip.color : GColors.textSoft),
          const SizedBox(width: 5),
          Expanded(
            child: Text(
              chip.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: active ? GColors.text : GColors.textSoft),
            ),
          ),
        ],
      ),
    );
  }
}

class _ZoomBar extends StatelessWidget {
  final double scale;
  final ValueChanged<double> onZoom;
  final ValueChanged<int> onStep;
  final VoidCallback onFit;
  final VoidCallback onCenter;

  const _ZoomBar({required this.scale, required this.onZoom, required this.onStep, required this.onFit, required this.onCenter});

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 38,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      decoration: BoxDecoration(
        color: const Color(0xD9101A33),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white.withValues(alpha: 0.10)),
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.35), blurRadius: 16, offset: const Offset(0, 6))],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _ZoomIconButton(icon: Icons.remove_rounded, tooltip: '缩小', onTap: () => onStep(-1), key: const Key('map_zoom_out')),
          SizedBox(
            width: 104,
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
              ),
              child: Slider(
                key: const Key('map_zoom_slider'),
                value: scale.clamp(0.28, 2.6),
                min: 0.28,
                max: 2.6,
                onChanged: onZoom,
              ),
            ),
          ),
          _ZoomIconButton(icon: Icons.add_rounded, tooltip: '放大', onTap: () => onStep(1), key: const Key('map_zoom_in')),
          Container(
            width: 44,
            alignment: Alignment.center,
            child: Text(
              '${(scale * 100).round()}%',
              key: const Key('map_zoom_percent'),
              style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: GColors.textSoft, fontFeatures: [FontFeature.tabularFigures()]),
            ),
          ),
          Container(width: 1, height: 18, margin: const EdgeInsets.symmetric(horizontal: 2), color: Colors.white.withValues(alpha: 0.10)),
          _ZoomIconButton(icon: Icons.fit_screen_rounded, tooltip: '适应屏幕 (F)', onTap: onFit, key: const Key('map_fit')),
          _ZoomIconButton(icon: Icons.my_location_rounded, tooltip: '回到中心', onTap: onCenter),
        ],
      ),
    );
  }
}

class _ZoomIconButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  const _ZoomIconButton({super.key, required this.icon, required this.tooltip, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: SizedBox(width: 28, height: 30, child: Icon(icon, size: 16, color: GColors.textSoft)),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Painter
// ---------------------------------------------------------------------------

class _StarMapPainter extends CustomPainter {
  final List<UserProfile> users;
  final Map<String, Offset> positions;
  final String? selectedKey;
  final Set<String> multiSelected;
  final String? hoverKey;
  final String? draggingKey;
  final double scale;
  final Offset offset;
  final Offset ownerScreen;
  final double pulse;
  final double ownerRadius;

  _StarMapPainter({
    required this.users,
    required this.positions,
    required this.selectedKey,
    required this.multiSelected,
    required this.hoverKey,
    required this.draggingKey,
    required this.scale,
    required this.offset,
    required this.ownerScreen,
    required this.pulse,
    required this.ownerRadius,
  });

  Offset _screenOf(UserProfile u) => (positions[u.profileKey] ?? Offset.zero) * scale + offset;

  double _radiusOf(UserProfile u) {
    final base = u.isSelf ? 32.0 : (u.isGroup ? 26 + u.closeness * 4 : 18 + u.closeness * 8 + math.min(u.messageCount, 12) * 0.35);
    return math.max(9.0, base * scale);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;

    // 1. Deep-space base
    canvas.drawRect(
      rect,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(-0.2, -0.35),
          radius: 1.35,
          colors: kDesktopMinimal ? const [Color(0xFF111316), Color(0xFF0D0F12), Color(0xFF0A0B0D)] : const [Color(0xFF121E42), Color(0xFF0A1128), Color(0xFF060A17)],
          stops: const [0.0, 0.55, 1.0],
        ).createShader(rect),
    );

    // 2. Star specks (legacy only; desktop keeps a clean calm canvas)
    final rnd = math.Random(20261228);
    final starPaint = Paint();
    for (var i = 0; i < (kDesktopMinimal ? 0 : 130); i++) {
      final x = rnd.nextDouble() * size.width;
      final y = rnd.nextDouble() * size.height;
      final tw = 0.25 + 0.55 * (0.5 + 0.5 * math.sin(pulse * 2 * math.pi + i * 1.3));
      starPaint.color = Colors.white.withValues(alpha: tw * 0.55);
      canvas.drawCircle(Offset(x, y), i % 11 == 0 ? 1.5 : 0.95, starPaint);
    }

    // 3. Concentric orbit rings around owner (legacy only)
    if (!kDesktopMinimal) {
      for (final r in [86.0, 150.0, 228.0, 318.0, 420.0]) {
        final rr = r * scale;
        if (rr < 20 || rr > size.longestSide * 1.4) continue;
        canvas.drawCircle(
          ownerScreen,
          rr,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1
            ..color = GColors.cyan.withValues(alpha: 0.055),
        );
      }
      // Owner aura
      canvas.drawCircle(
        ownerScreen,
        math.max(60.0, 240 * scale),
        Paint()
          ..shader = RadialGradient(colors: [GColors.cyan.withValues(alpha: 0.10), GColors.violet.withValues(alpha: 0.05), Colors.transparent], stops: const [0.0, 0.5, 1.0])
              .createShader(Rect.fromCircle(center: ownerScreen, radius: math.max(60.0, 240 * scale))),
      );
    }

    // 4. Group cluster glows + labels
    final byGroup = <String, List<UserProfile>>{};
    for (final u in users) {
      if (u.isSelf) continue;
      byGroup.putIfAbsent(u.groupLabel, () => []).add(u);
    }
    for (final entry in byGroup.entries) {
      final members = entry.value;
      if (members.isEmpty) continue;
      var cx = 0.0, cy = 0.0;
      for (final u in members) {
        final p = _screenOf(u);
        cx += p.dx;
        cy += p.dy;
      }
      final centroid = Offset(cx / members.length, cy / members.length);
      var maxDist = 0.0;
      for (final u in members) {
        maxDist = math.max(maxDist, (_screenOf(u) - centroid).distance + _radiusOf(u));
      }
      final color = GColors.avatarPairs[entry.key.runes.fold<int>(0, (p, c) => (p * 31 + c) & 0x7fffffff) % GColors.avatarPairs.length][0];
      final rad = math.max(60.0, maxDist + 36);
      if (!kDesktopMinimal) {
        canvas.drawCircle(
          centroid,
          rad,
          Paint()
            ..shader = RadialGradient(colors: [color.withValues(alpha: 0.085), color.withValues(alpha: 0.02), Colors.transparent], stops: const [0.0, 0.55, 1.0])
                .createShader(Rect.fromCircle(center: centroid, radius: rad)),
        );
      }
      if (scale > 0.42) {
        _text(
          canvas,
          '${entry.key} · ${members.length}',
          Offset(centroid.dx, centroid.dy - rad * (kDesktopMinimal ? 0.42 : 0.55)),
          TextStyle(
            fontSize: 9.5,
            letterSpacing: kDesktopMinimal ? 0.6 : 1.2,
            fontWeight: kDesktopMinimal ? FontWeight.w600 : FontWeight.w700,
            color: kDesktopMinimal ? const Color(0xFF8A8982).withValues(alpha: 0.72) : color.withValues(alpha: 0.72),
          ),
          alignCenter: true,
        );
      }
    }

    // 5. Edges from owner to contacts (and selected-cluster links)
    final owner = users.where((u) => u.isSelf).firstOrNull;
    final sorted = [...users]..sort((a, b) {
        int w(UserProfile u) => u.profileKey == selectedKey ? 3 : (u.profileKey == hoverKey ? 2 : (u.isSelf ? 0 : 1));
        return w(a).compareTo(w(b));
      });
    if (owner != null) {
      for (final u in sorted) {
        if (u.isSelf) continue;
        final a = _screenOf(owner);
        final b = _screenOf(u);
        final dist = (b - a).distance;
        if (dist < 4) continue;
        final dir = (b - a) / dist;
        final perp = Offset(-dir.dy, dir.dx);
        final bow = ((u.profileKey.codeUnits.fold<int>(0, (p, c) => p + c) % 21) - 10) / 10.0 * 0.16;
        final ctrl = a + (b - a) * 0.5 + perp * dist * bow;
        final isSel = u.profileKey == selectedKey || selectedKey == owner.profileKey;
        final color = kDesktopMinimal ? (isSel ? GColors.accent : const Color(0xFF8E8D87)) : GColors.accentFor(u.paletteIndex);
        final alpha = kDesktopMinimal
            ? (0.055 + u.closeness * 0.13 + (isSel ? 0.30 : 0.0)).clamp(0.0, 0.8)
            : (0.08 + u.closeness * 0.26 + (isSel ? 0.26 : 0.0)).clamp(0.0, 0.8);
        final width = kDesktopMinimal
            ? (0.6 + u.closeness * 0.8 + (isSel ? 0.7 : 0.0)).clamp(0.6, 2.4)
            : (0.7 + u.closeness * 1.3 + (isSel ? 0.9 : 0.0)).clamp(0.6, 3.4);
        final path = Path()
          ..moveTo(a.dx, a.dy)
          ..quadraticBezierTo(ctrl.dx, ctrl.dy, b.dx, b.dy);
        if (isSel && !kDesktopMinimal) {
          canvas.drawPath(
            path,
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = width + 3
              ..strokeCap = StrokeCap.round
              ..color = color.withValues(alpha: 0.16)
              ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5),
          );
        }
        canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = width
            ..strokeCap = StrokeCap.round
            ..color = color.withValues(alpha: alpha),
        );
        if (isSel && !kDesktopMinimal) {
          // Travelling light particles along selected edge.
          for (var k = 0; k < 2; k++) {
            final t = (pulse + k * 0.5 + (u.profileKey.hashCode & 0xff) / 255.0) % 1.0;
            final mt = 1 - t;
            final p = a * (mt * mt) + ctrl * (2 * mt * t) + b * (t * t);
            canvas.drawCircle(p, 2.0 + 1.6 * (0.5 + 0.5 * math.sin(pulse * 2 * math.pi)), Paint()..color = color.withValues(alpha: 0.9));
            canvas.drawCircle(
              p,
              7,
              Paint()
                ..shader = RadialGradient(colors: [color.withValues(alpha: 0.5), Colors.transparent]).createShader(Rect.fromCircle(center: p, radius: 7)),
            );
          }
        }
      }
    }

    // 6. Nodes
    for (final u in sorted) {
      final c = _screenOf(u);
      if (c.dx < -80 || c.dy < -80 || c.dx > size.width + 80 || c.dy > size.height + 80) continue;
      final r = _radiusOf(u);
      final palette = GColors.avatarPairs[u.paletteIndex % GColors.avatarPairs.length];
      final accent = palette[0];
      final isSelected = u.profileKey == selectedKey;
      final isHover = u.profileKey == hoverKey;
      final isDragging = u.profileKey == draggingKey;
      final isMulti = multiSelected.contains(u.profileKey);
      final rr = isDragging ? r * 1.12 : (isHover ? r * 1.07 : r);

      // outer glow (desktop: barely-there halo; legacy: neon bloom)
      final glowR = kDesktopMinimal ? rr * 1.75 + (isSelected ? 6 : 0) : rr * 2.4 + (isSelected ? 14 : 0);
      canvas.drawCircle(
        c,
        glowR,
        Paint()
          ..shader = RadialGradient(colors: [
            accent.withValues(alpha: kDesktopMinimal ? (isSelected ? 0.20 : (isHover ? 0.14 : 0.055)) : (isSelected ? 0.42 : (isHover ? 0.32 : 0.18))),
            accent.withValues(alpha: kDesktopMinimal ? 0.03 : 0.08),
            Colors.transparent,
          ], stops: const [0.0, 0.5, 1.0])
              .createShader(Rect.fromCircle(center: c, radius: glowR)),
      );

      // selected pulse rings (desktop: one quiet breathing ring)
      if (isSelected) {
        final breath = 0.5 + 0.5 * math.sin(pulse * 2 * math.pi);
        if (!kDesktopMinimal) {
          final pr = rr + 7 + 5 * breath;
          canvas.drawCircle(
            c,
            pr,
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1.6
              ..color = accent.withValues(alpha: 0.55 + 0.3 * breath),
          );
        }
        canvas.drawCircle(
          c,
          rr + (kDesktopMinimal ? 4.0 + 1.4 * breath : 3.5),
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = kDesktopMinimal ? 1.6 : 2.3
            ..color = kDesktopMinimal ? GColors.accent.withValues(alpha: 0.55 + 0.3 * breath) : accent,
        );
      }

      // multi-select ring
      if (isMulti) {
        canvas.drawCircle(
          c,
          rr + 6,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2
            ..color = GColors.mint.withValues(alpha: 0.9),
        );
        canvas.drawCircle(c + Offset(rr * 0.72, -rr * 0.72), 7, Paint()..color = GColors.mint);
        final check = Paint()
          ..color = const Color(0xFF04121C)
          ..strokeWidth = 1.8
          ..style = PaintingStyle.stroke;
        final p1 = c + Offset(rr * 0.72 - 3.2, -rr * 0.72);
        final p2 = c + Offset(rr * 0.72 - 0.8, -rr * 0.72 + 2.4);
        final p3 = c + Offset(rr * 0.72 + 3.2, -rr * 0.72 - 2.2);
        canvas.drawPath(Path()..moveTo(p1.dx, p1.dy)..lineTo(p2.dx, p2.dy)..lineTo(p3.dx, p3.dy), check);
      }

      // avatar body
      final avatarRect = Rect.fromCircle(center: c, radius: rr);
      canvas.drawCircle(
        c,
        rr,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [palette[0], palette[1]],
          ).createShader(avatarRect),
      );
      // glossy highlight
      canvas.drawCircle(
        c + Offset(-rr * 0.28, -rr * 0.32),
        rr * 0.52,
        Paint()
          ..shader = RadialGradient(colors: [Colors.white.withValues(alpha: kDesktopMinimal ? 0.14 : 0.34), Colors.transparent])
              .createShader(Rect.fromCircle(center: c + Offset(-rr * 0.28, -rr * 0.32), radius: rr * 0.52)),
      );
      // rim
      canvas.drawCircle(
        c,
        rr,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = kDesktopMinimal ? (isSelected ? 2.0 : 1.1) : (isSelected ? 2.4 : 1.3)
          ..color = kDesktopMinimal ? Colors.white.withValues(alpha: isSelected ? 0.86 : 0.26) : Colors.white.withValues(alpha: isSelected ? 0.9 : 0.4),
      );

      // initial / glyph
      final glyph = u.isSelf ? '我' : (u.isGroup ? '群' : u.initial);
      _text(
        canvas,
        glyph,
        c,
        TextStyle(fontSize: math.max(9.0, rr * 0.82), fontWeight: FontWeight.w800, color: Colors.white, height: 1.0, shadows: const [Shadow(color: Color(0x66000000), blurRadius: 4)]),
        alignCenter: true,
        centerVertically: true,
      );

      // kind badge at bottom-right
      if (u.isGroup) {
        final bp = c + Offset(rr * 0.72, rr * 0.72);
        canvas.drawCircle(bp, math.max(5.0, rr * 0.30), Paint()..color = kDesktopMinimal ? const Color(0xFF14161A) : const Color(0xFF0B1430));
        canvas.drawCircle(bp, math.max(5.0, rr * 0.30), Paint()..style = PaintingStyle.stroke..strokeWidth = 1.2..color = GColors.violet);
        _drawGroupGlyph(canvas, bp, math.max(5.0, rr * 0.30) * 0.62, GColors.violet);
      } else if (u.isSelf) {
        _drawStar(canvas, c + Offset(rr * 0.74, -rr * 0.72), math.max(5.0, rr * 0.27), GColors.amber);
      }

      // star badge
      if (u.starred && !u.isSelf) {
        _drawStar(canvas, c + Offset(-rr * 0.74, -rr * 0.72), math.max(4.2, rr * 0.24), GColors.amber);
      }
      // pin diamond badge
      if (u.pinned && !u.isSelf) {
        final p = c + Offset(rr * 0.74, -rr * 0.72);
        final d = math.max(4.5, rr * 0.26);
        canvas.drawPath(
          Path()
            ..moveTo(p.dx, p.dy - d)
            ..lineTo(p.dx + d, p.dy)
            ..lineTo(p.dx, p.dy + d)
            ..lineTo(p.dx - d, p.dy)
            ..close(),
          Paint()..color = GColors.cyan,
        );
      }
      // unread badge
      if (u.unread > 0) {
        final text = u.unread > 99 ? '99+' : '${u.unread}';
        final bp = c + Offset(rr * 0.76, -rr * 0.78);
        final bw = math.max(14.0, 9.0 + text.length * 5.6);
        final badgeRect = RRect.fromRectAndRadius(Rect.fromCenter(center: bp, width: bw, height: 15), const Radius.circular(8));
        canvas.drawRRect(badgeRect, Paint()..color = GColors.coral);
        canvas.drawRRect(badgeRect, Paint()..style = PaintingStyle.stroke..strokeWidth = 1.4..color = const Color(0xFF0B1020));
        _text(canvas, text, bp + const Offset(0, -0.5), const TextStyle(fontSize: 8.6, fontWeight: FontWeight.w800, color: Colors.white, height: 1.0), alignCenter: true, centerVertically: true);
      }

      // name pill below
      final showLabel = scale > 0.5 || isSelected || isHover || u.isSelf;
      if (showLabel) {
        final maxChars = isSelected ? 12 : 8;
        var name = u.displayName;
        if (name.runes.length > maxChars) name = '${String.fromCharCodes(name.runes.take(maxChars))}…';
        final tp = TextPainter(
          text: TextSpan(
            text: name,
            style: TextStyle(
              fontSize: isSelected ? 11.5 : 10.5,
              fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
              color: isSelected ? GColors.text : (u.muted ? GColors.muted : GColors.textSoft),
              height: 1.0,
            ),
          ),
          textDirection: TextDirection.ltr,
          maxLines: 1,
        )..layout();
        final pillW = tp.width + 14;
        final pillH = tp.height + 8;
        final pillCenter = c + Offset(0, rr + 9 + pillH / 2);
        final pillRect = RRect.fromRectAndRadius(Rect.fromCenter(center: pillCenter, width: pillW, height: pillH), const Radius.circular(8));
        canvas.drawRRect(pillRect, Paint()..color = kDesktopMinimal ? const Color(0xE615171B) : const Color(0xB80B1226));
        canvas.drawRRect(
          pillRect,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1
            ..color = isSelected ? (kDesktopMinimal ? GColors.accent.withValues(alpha: 0.38) : accent.withValues(alpha: 0.85)) : Colors.white.withValues(alpha: kDesktopMinimal ? 0.08 : 0.10),
        );
        tp.paint(canvas, pillCenter - Offset(tp.width / 2, tp.height / 2));
      }
    }

    // 7. Hover / selected tooltip hints at bottom center is handled by widgets.
  }

  void _text(Canvas canvas, String text, Offset at, TextStyle style, {bool alignCenter = false, bool centerVertically = false}) {
    final tp = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    var paintAt = at;
    if (alignCenter) {
      paintAt = Offset(at.dx - tp.width / 2, centerVertically ? at.dy - tp.height / 2 : at.dy);
    }
    tp.paint(canvas, paintAt);
  }

  void _drawStar(Canvas canvas, Offset center, double r, Color color) {
    final path = Path();
    for (var i = 0; i < 10; i++) {
      final rad = i.isEven ? r : r * 0.45;
      final a = -math.pi / 2 + i * math.pi / 5;
      final p = center + Offset(math.cos(a) * rad, math.sin(a) * rad);
      if (i == 0) {
        path.moveTo(p.dx, p.dy);
      } else {
        path.lineTo(p.dx, p.dy);
      }
    }
    path.close();
    canvas.drawPath(path, Paint()..color = color);
    canvas.drawPath(path, Paint()..style = PaintingStyle.stroke..strokeWidth = 0.9..color = const Color(0xFF0B1020));
  }

  void _drawGroupGlyph(Canvas canvas, Offset center, double r, Color color) {
    final p = Paint()..color = color..style = PaintingStyle.fill;
    canvas.drawCircle(center + Offset(-r * 0.35, -r * 0.25), r * 0.36, p);
    canvas.drawCircle(center + Offset(r * 0.38, -r * 0.25), r * 0.36, p);
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromCenter(center: center + Offset(0, r * 0.4), width: r * 1.9, height: r * 0.9), Radius.circular(r * 0.45)),
      p,
    );
  }

  @override
  bool shouldRepaint(covariant _StarMapPainter oldDelegate) {
    return true;
  }
}
