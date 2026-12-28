import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/features/users/users_controller.dart';

/// Gradient avatar disc with initial / group glyph.
class UserAvatar extends StatelessWidget {
  final UserProfile user;
  final double size;
  final bool ring;
  final bool dimmed;

  const UserAvatar({super.key, required this.user, this.size = 42, this.ring = false, this.dimmed = false});

  @override
  Widget build(BuildContext context) {
    final grad = GColors.gradientFor(user.paletteIndex);
    return Opacity(
      opacity: dimmed ? 0.55 : 1,
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: grad,
          border: ring ? Border.all(color: Colors.white.withValues(alpha: 0.65), width: 1.6) : null,
          boxShadow: kDesktopMinimal
              ? [BoxShadow(color: Colors.black.withValues(alpha: 0.35), blurRadius: size * 0.28, offset: const Offset(0, 3))]
              : [BoxShadow(color: grad.colors.first.withValues(alpha: 0.42), blurRadius: size * 0.42, offset: const Offset(0, 4))],
        ),
        child: Stack(
          alignment: Alignment.center,
          children: [
            Text(
              user.isSelf ? '我' : (user.isGroup ? '群' : user.initial),
              style: TextStyle(
                fontSize: size * 0.42,
                fontWeight: FontWeight.w800,
                color: Colors.white,
                height: 1,
                shadows: const [Shadow(color: Color(0x55000000), blurRadius: 4)],
              ),
            ),
            if (user.unread > 0)
              Positioned(
                right: -2,
                top: -2,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                  constraints: const BoxConstraints(minWidth: 15),
                  decoration: BoxDecoration(
                    color: GColors.coral,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: kDesktopMinimal ? const Color(0xFF0C0D10) : const Color(0xFF0B1020), width: 1.3),
                  ),
                  child: Text(
                    user.unread > 99 ? '99+' : '${user.unread}',
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 8, fontWeight: FontWeight.w800, color: Colors.white, height: 1.2),
                  ),
                ),
              ),
            if (user.starred)
              Positioned(
                left: -3,
                top: -3,
                child: Container(
                  padding: const EdgeInsets.all(2.4),
                  decoration: const BoxDecoration(color: GColors.amber, shape: BoxShape.circle),
                  child: const Icon(Icons.star_rounded, size: 8, color: Color(0xFF221500)),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class KindPill extends StatelessWidget {
  final UserProfile user;
  final bool dense;
  const KindPill({super.key, required this.user, this.dense = false});

  @override
  Widget build(BuildContext context) {
    final color = user.isSelf
        ? GColors.cyan
        : user.isGroup
            ? GColors.violet
            : user.isQq
                ? GColors.mint
                : GColors.amber;
    final icon = user.isSelf
        ? Icons.auto_awesome_rounded
        : user.isGroup
            ? Icons.groups_rounded
            : user.isQq
                ? Icons.chat_bubble_rounded
                : Icons.person_rounded;
    return PillBadge(user.kindLabel, color: color, icon: icon, dense: dense);
  }
}

class TagChip extends StatelessWidget {
  final String label;
  final Color color;
  final VoidCallback? onTap;
  final VoidCallback? onRemove;
  final bool selected;

  const TagChip({super.key, required this.label, this.color = GColors.cyan, this.onTap, this.onRemove, this.selected = false});

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: onTap != null ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: const EdgeInsets.fromLTRB(7, 3, 7, 3),
          decoration: BoxDecoration(
            color: kDesktopMinimal ? (selected ? GColors.accent.withValues(alpha: 0.10) : Colors.white.withValues(alpha: 0.032)) : color.withValues(alpha: selected ? 0.24 : 0.10),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: kDesktopMinimal ? (selected ? GColors.accent.withValues(alpha: 0.28) : Colors.white.withValues(alpha: 0.075)) : color.withValues(alpha: selected ? 0.8 : 0.28)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.tag_rounded, size: 10, color: kDesktopMinimal ? GColors.muted : color.withValues(alpha: 0.9)),
              const SizedBox(width: 3),
              Text(label, style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: kDesktopMinimal ? (selected ? GColors.text : GColors.textSoft) : (selected ? GColors.text : color))),
              if (onRemove != null) ...[
                const SizedBox(width: 3),
                GestureDetector(
                  onTap: onRemove,
                  child: Icon(Icons.close_rounded, size: 11, color: kDesktopMinimal ? GColors.muted : color.withValues(alpha: 0.8)),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Tiny labelled progress bar used for closeness / trust.
class MiniMetric extends StatelessWidget {
  final String label;
  final double value;
  final Color color;
  final double width;
  final bool showValue;

  const MiniMetric({super.key, required this.label, required this.value, this.color = GColors.cyan, this.width = 72, this.showValue = false});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label, style: const TextStyle(fontSize: 9.5, color: GColors.muted)),
        const SizedBox(width: 5),
        SizedBox(
          width: width,
          height: 5,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: Stack(
              children: [
                Container(color: Colors.white.withValues(alpha: 0.08)),
                FractionallySizedBox(
                  widthFactor: value.clamp(0.0, 1.0),
                  child: Container(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(colors: [color.withValues(alpha: 0.6), color]),
                      boxShadow: [BoxShadow(color: color.withValues(alpha: 0.6), blurRadius: 5)],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (showValue) ...[
          const SizedBox(width: 5),
          Text('${(value * 100).round()}', style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: color)),
        ],
      ],
    );
  }
}

class _FlagIcon extends StatelessWidget {
  final IconData icon;
  final bool active;
  final Color color;
  final String tooltip;
  final VoidCallback onTap;
  final double size;

  const _FlagIcon({required this.icon, required this.active, required this.color, required this.tooltip, required this.onTap, this.size = 15});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(7),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(3),
          child: Icon(icon, size: size, color: active ? color : GColors.muted.withValues(alpha: 0.75)),
        ),
      ),
    );
  }
}

/// Grid card for a user with drag support (to sidebar buckets), multi-select and quick flags.
class UserCard extends StatefulWidget {
  final UserProfile user;
  final bool selected;
  final bool multiSelected;
  final List<String> dragKeys;
  final VoidCallback onTap;
  final VoidCallback onDoubleTap;
  final VoidCallback onToggleSelect;
  final void Function(String field, bool value) onToggleFlag;
  final VoidCallback onOpenFocus;

  const UserCard({
    super.key,
    required this.user,
    required this.selected,
    required this.multiSelected,
    required this.dragKeys,
    required this.onTap,
    required this.onDoubleTap,
    required this.onToggleSelect,
    required this.onToggleFlag,
    required this.onOpenFocus,
  });

  @override
  State<UserCard> createState() => _UserCardState();
}

class _UserCardState extends State<UserCard> {
  bool _hover = false;
  DateTime? _lastTapAt;

  void _handleTap() {
    final now = DateTime.now();
    final last = _lastTapAt;
    if (last != null && now.difference(last) < const Duration(milliseconds: 380)) {
      _lastTapAt = null;
      widget.onDoubleTap();
      return;
    }
    _lastTapAt = now;
    widget.onTap();
  }

  @override
  Widget build(BuildContext context) {
    final u = widget.user;
    final accent = GColors.accentFor(u.paletteIndex);
    final card = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _handleTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOutCubic,
          height: 204,
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: kDesktopMinimal
                  ? (widget.selected ? [GColors.accent.withValues(alpha: 0.10), const Color(0xFF15171B)] : (_hover ? [const Color(0xFF191B1F), const Color(0xFF131519)] : [const Color(0xFF16181C), const Color(0xFF111316)]))
                  : widget.selected
                      ? [accent.withValues(alpha: 0.18), const Color(0xE6132044)]
                      : _hover
                          ? [Colors.white.withValues(alpha: 0.09), const Color(0xD9111C3A)]
                          : [Colors.white.withValues(alpha: 0.055), const Color(0xB80D1730)],
            ),
            border: Border.all(
              color: kDesktopMinimal
                  ? (widget.selected || widget.multiSelected
                      ? GColors.accent.withValues(alpha: 0.34)
                      : (_hover ? Colors.white.withValues(alpha: 0.14) : Colors.white.withValues(alpha: 0.065)))
                  : (widget.selected
                      ? accent.withValues(alpha: 0.8)
                      : widget.multiSelected
                          ? GColors.mint.withValues(alpha: 0.8)
                          : _hover
                              ? accent.withValues(alpha: 0.42)
                              : Colors.white.withValues(alpha: 0.08)),
              width: widget.selected || widget.multiSelected ? 1.6 : 1,
            ),
            boxShadow: [
              BoxShadow(color: Colors.black.withValues(alpha: 0.3), blurRadius: 20, offset: const Offset(0, 10)),
              if (widget.selected || _hover) BoxShadow(color: kDesktopMinimal ? Colors.black.withValues(alpha: 0.34) : accent.withValues(alpha: widget.selected ? 0.24 : 0.14), blurRadius: 26, offset: const Offset(0, 8)),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _SelectDot(checked: widget.multiSelected, accent: GColors.mint, onTap: widget.onToggleSelect),
                  const SizedBox(width: 8),
                  UserAvatar(user: u, size: 44, ring: widget.selected),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          u.displayName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: GColors.text, height: 1.2),
                        ),
                        const SizedBox(height: 3),
                        Row(
                          children: [
                            Flexible(child: KindPill(user: u, dense: true)),
                            const SizedBox(width: 5),
                            Flexible(
                              child: Text(
                                u.groupLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 10.5, color: GColors.textSoft, fontWeight: FontWeight.w500),
                              ),
                            ),
                          ],
                        ),
                        if (u.externalId.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Text(
                              u.isGroup ? '群号 ${u.externalId}' : 'ID ${u.externalId}',
                              style: const TextStyle(fontSize: 9.5, color: GColors.muted, fontFamily: 'Consolas'),
                            ),
                          ),
                      ],
                    ),
                  ),
                  Column(
                    children: [
                      _FlagIcon(
                        icon: u.pinned ? Icons.push_pin_rounded : Icons.push_pin_outlined,
                        active: u.pinned,
                        color: GColors.cyan,
                        tooltip: u.pinned ? '取消置顶' : '置顶',
                        onTap: () => widget.onToggleFlag('pinned', !u.pinned),
                      ),
                      _FlagIcon(
                        icon: u.starred ? Icons.star_rounded : Icons.star_outline_rounded,
                        active: u.starred,
                        color: GColors.amber,
                        tooltip: u.starred ? '取消星标' : '星标',
                        onTap: () => widget.onToggleFlag('starred', !u.starred),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                u.lastMessage.isNotEmpty ? '“${u.lastMessage}”' : (u.notes.isNotEmpty ? u.notes : '暂无消息记录，点击编辑资料添加备注'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  height: 1.42,
                  color: u.lastMessage.isNotEmpty ? GColors.textSoft : GColors.muted,
                  fontStyle: u.lastMessage.isNotEmpty ? FontStyle.normal : FontStyle.italic,
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                height: 22,
                child: Row(
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        physics: const NeverScrollableScrollPhysics(),
                        child: Row(
                          children: [
                            for (final t in u.tags.take(3)) ...[TagChip(label: t, color: accent), const SizedBox(width: 5)],
                            if (u.tags.length > 3) Text('+${u.tags.length - 3}', style: const TextStyle(fontSize: 10, color: GColors.muted)),
                          ],
                        ),
                      ),
                    ),
                    if (u.muted) const Padding(padding: EdgeInsets.only(left: 4), child: Icon(Icons.notifications_off_rounded, size: 12, color: GColors.muted)),
                    if (u.archived) const Padding(padding: EdgeInsets.only(left: 4), child: Icon(Icons.archive_rounded, size: 12, color: GColors.muted)),
                  ],
                ),
              ),
              const Spacer(),
              Row(
                children: [
                  if (u.roleName.isNotEmpty) ...[
                    Flexible(child: PillBadge('角色 · ${u.roleName}', color: GColors.pink, icon: Icons.theater_comedy_rounded, dense: true)),
                    const SizedBox(width: 6),
                  ],
                  MiniMetric(label: '亲密', value: u.closeness, color: GColors.pink, width: 38),
                  const SizedBox(width: 8),
                  MiniMetric(label: '信任', value: u.trust, color: GColors.mint, width: 38),
                  const Spacer(),
                  if (u.messageCount > 0) ...[
                    const Icon(Icons.forum_outlined, size: 11, color: GColors.muted),
                    const SizedBox(width: 3),
                    Text('${u.messageCount}', style: const TextStyle(fontSize: 10, color: GColors.muted)),
                  ],
                  const SizedBox(width: 8),
                  InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: widget.onOpenFocus,
                    child: Tooltip(
                      message: '放大查看 (双击卡片)',
                      child: Container(
                        padding: const EdgeInsets.all(4),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(7),
                          color: Colors.white.withValues(alpha: 0.05),
                          border: Border.all(color: Colors.white.withValues(alpha: 0.10)),
                        ),
                        child: Icon(Icons.open_in_full_rounded, size: 12, color: _hover ? accent : GColors.textSoft),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );

    final ghost = Material(
      color: Colors.transparent,
      child: Container(
        width: 220,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          gradient: LinearGradient(colors: kDesktopMinimal ? const [Color(0xF2181A1E), Color(0xF2121417)] : const [Color(0xF2162448), Color(0xF20B1228)]),
          border: Border.all(color: accent.withValues(alpha: 0.8)),
          boxShadow: [BoxShadow(color: accent.withValues(alpha: 0.36), blurRadius: 24)],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            UserAvatar(user: u, size: 28),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                widget.dragKeys.length > 1 ? '${u.displayName} 等 ${widget.dragKeys.length} 位' : u.displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: GColors.text),
              ),
            ),
            const SizedBox(width: 6),
            const Icon(Icons.drag_indicator_rounded, size: 14, color: GColors.cyan),
          ],
        ),
      ),
    );

    return Draggable<UserDragPayload>(
      data: UserDragPayload(widget.dragKeys),
      feedback: ghost,
      childWhenDragging: Opacity(opacity: 0.32, child: card),
      child: card,
    );
  }
}

class _SelectDot extends StatelessWidget {
  final bool checked;
  final Color accent;
  final VoidCallback onTap;

  const _SelectDot({required this.checked, required this.accent, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: checked ? '取消选择' : '多选（可批量操作）',
      child: InkWell(
        borderRadius: BorderRadius.circular(7),
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          width: 18,
          height: 18,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(6),
            color: checked ? accent : Colors.transparent,
            border: Border.all(color: checked ? accent : Colors.white.withValues(alpha: 0.28), width: 1.3),
            boxShadow: checked ? [BoxShadow(color: accent.withValues(alpha: 0.5), blurRadius: 8)] : null,
          ),
          child: checked ? const Icon(Icons.check_rounded, size: 13, color: Color(0xFF04121C)) : null,
        ),
      ),
    );
  }
}

/// Compact list row with a reorder handle (for ReorderableListView).
class UserListRow extends StatefulWidget {
  final int index;
  final UserProfile user;
  final bool selected;
  final bool multiSelected;
  final VoidCallback onTap;
  final VoidCallback onDoubleTap;
  final VoidCallback onToggleSelect;
  final void Function(String field, bool value) onToggleFlag;
  final VoidCallback onOpenFocus;

  const UserListRow({
    super.key,
    required this.index,
    required this.user,
    required this.selected,
    required this.multiSelected,
    required this.onTap,
    required this.onDoubleTap,
    required this.onToggleSelect,
    required this.onToggleFlag,
    required this.onOpenFocus,
  });

  @override
  State<UserListRow> createState() => _UserListRowState();
}

class _UserListRowState extends State<UserListRow> {
  bool _hover = false;
  DateTime? _lastTapAt;

  void _handleTap() {
    final now = DateTime.now();
    final last = _lastTapAt;
    if (last != null && now.difference(last) < const Duration(milliseconds: 380)) {
      _lastTapAt = null;
      widget.onDoubleTap();
      return;
    }
    _lastTapAt = now;
    widget.onTap();
  }

  @override
  Widget build(BuildContext context) {
    final u = widget.user;
    final accent = GColors.accentFor(u.paletteIndex);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _handleTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 170),
          height: 66,
          margin: const EdgeInsets.only(bottom: 7),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            gradient: LinearGradient(
              colors: kDesktopMinimal
                  ? (widget.selected ? [GColors.accent.withValues(alpha: 0.09), const Color(0xFF15171B)] : (_hover ? [const Color(0xFF191B1F), const Color(0xFF131519)] : [const Color(0xFF16181C), const Color(0xFF111316)]))
                  : widget.selected
                      ? [accent.withValues(alpha: 0.17), const Color(0xCC111D3B)]
                      : _hover
                          ? [Colors.white.withValues(alpha: 0.075), const Color(0xB80E1832)]
                          : [Colors.white.withValues(alpha: 0.04), const Color(0x8C0C152B)],
            ),
            border: Border.all(
              color: kDesktopMinimal
                  ? (widget.selected || widget.multiSelected
                      ? GColors.accent.withValues(alpha: 0.30)
                      : Colors.white.withValues(alpha: _hover ? 0.14 : 0.06))
                  : (widget.selected
                      ? accent.withValues(alpha: 0.7)
                      : widget.multiSelected
                          ? GColors.mint.withValues(alpha: 0.7)
                          : Colors.white.withValues(alpha: _hover ? 0.14 : 0.065)),
            ),
            boxShadow: widget.selected && !kDesktopMinimal ? [BoxShadow(color: accent.withValues(alpha: 0.18), blurRadius: 18)] : null,
          ),
          child: Row(
            children: [
              ReorderableDragStartListener(
                index: widget.index,
                child: Tooltip(
                  message: '拖拽调整顺序',
                  child: MouseRegion(
                    cursor: SystemMouseCursors.grab,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
                      child: Icon(Icons.drag_indicator_rounded, size: 17, color: _hover ? GColors.cyan : GColors.muted.withValues(alpha: 0.7)),
                    ),
                  ),
                ),
              ),
              _SelectDot(checked: widget.multiSelected, accent: GColors.mint, onTap: widget.onToggleSelect),
              const SizedBox(width: 8),
              UserAvatar(user: u, size: 38, ring: widget.selected),
              const SizedBox(width: 10),
              SizedBox(
                width: 168,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(u.displayName, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: GColors.text)),
                        ),
                        if (u.pinned) const Padding(padding: EdgeInsets.only(left: 4), child: Icon(Icons.push_pin_rounded, size: 11, color: GColors.cyan)),
                        if (u.starred) const Padding(padding: EdgeInsets.only(left: 2), child: Icon(Icons.star_rounded, size: 11, color: GColors.amber)),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Flexible(child: KindPill(user: u, dense: true)),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(u.groupLabel, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 10, color: GColors.textSoft)),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 3,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      u.lastMessage.isNotEmpty ? u.lastMessage : (u.notes.isNotEmpty ? u.notes : '—'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: u.lastMessage.isNotEmpty ? GColors.textSoft : GColors.muted),
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        for (final t in u.tags.take(3)) ...[TagChip(label: t, color: accent), const SizedBox(width: 4)],
                        if (u.tags.length > 3) Text('+${u.tags.length - 3}', style: const TextStyle(fontSize: 9.5, color: GColors.muted)),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 122,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    MiniMetric(label: '亲密', value: u.closeness, color: GColors.pink, width: 52),
                    const SizedBox(height: 4),
                    MiniMetric(label: '信任', value: u.trust, color: GColors.mint, width: 52),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 46,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    if (u.unread > 0)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                        decoration: BoxDecoration(color: GColors.coral.withValues(alpha: 0.9), borderRadius: BorderRadius.circular(9)),
                        child: Text(u.unread > 99 ? '99+' : '${u.unread}', style: const TextStyle(fontSize: 9.5, fontWeight: FontWeight.w800, color: Colors.white)),
                      )
                    else
                      Text(u.messageCount > 0 ? '${u.messageCount} 条' : '—', style: const TextStyle(fontSize: 9.5, color: GColors.muted)),
                    const SizedBox(height: 3),
                    Text(_shortTime(u.lastMessageAt), style: const TextStyle(fontSize: 9, color: GColors.muted)),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              _FlagIcon(
                icon: u.starred ? Icons.star_rounded : Icons.star_outline_rounded,
                active: u.starred,
                color: GColors.amber,
                tooltip: u.starred ? '取消星标' : '星标',
                onTap: () => widget.onToggleFlag('starred', !u.starred),
                size: 16,
              ),
              _FlagIcon(
                icon: Icons.open_in_full_rounded,
                active: false,
                color: GColors.cyan,
                tooltip: '放大查看',
                onTap: widget.onOpenFocus,
                size: 14,
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _shortTime(String iso) {
    if (iso.isEmpty) return '';
    final dt = DateTime.tryParse(iso);
    if (dt == null) return iso.length > 10 ? iso.substring(5, 10) : iso;
    final local = dt.toLocal();
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    if (local.year == now.year && local.month == now.month && local.day == now.day) {
      return '${two(local.hour)}:${two(local.minute)}';
    }
    return '${two(local.month)}-${two(local.day)}';
  }
}

/// Left rail: groups and tags as drop targets for batch assignment.
class UsersSidebar extends StatelessWidget {
  final UsersController controller;
  final VoidCallback onNewUser;

  const UsersSidebar({super.key, required this.controller, required this.onNewUser});

  static const _defaultGroups = ['特别关注', '密友', '家人', '同事', '同学', '群聊', '未分组'];

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final serverGroups = c.groups;
    final groups = serverGroups.isEmpty
        ? _defaultGroups.map((g) => GroupStat(name: g, count: 0)).toList()
        : serverGroups;
    final totalCount = c.summary['total'] is num ? (c.summary['total'] as num).toInt() : c.items.length;

    return Container(
      width: 234,
      decoration: BoxDecoration(
        gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: kDesktopMinimal ? const [Color(0xCC111316), Color(0xCC0C0D10)] : const [Color(0x990B1228), Color(0x66070B17)]),
        border: Border(right: BorderSide(color: Colors.white.withValues(alpha: 0.055))),
      ),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 14, 6),
            child: Row(
              children: [
                const Icon(Icons.folder_copy_rounded, size: 15, color: GColors.cyan),
                const SizedBox(width: 7),
                const Text('分组与标签', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: GColors.text)),
                const Spacer(),
                Tooltip(
                  message: '重置筛选',
                  child: InkWell(
                    borderRadius: BorderRadius.circular(7),
                    onTap: c.hasActiveFilters ? c.clearFilters : null,
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: Icon(Icons.filter_alt_off_rounded, size: 14, color: c.hasActiveFilters ? GColors.cyan : GColors.muted.withValues(alpha: 0.5)),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
            child: GradientButton(label: '新建用户档案', icon: Icons.person_add_alt_1_rounded, onPressed: onNewUser, primary: true, compact: true),
          ),
          SizedBox(
            height: 30,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Row(
                children: [
                  const SizedBox(width: 4),
                  const Icon(Icons.lightbulb_outline_rounded, size: 11, color: GColors.muted),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text('拖拽用户卡片/节点到分组或标签即可批量归类',
                        maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 9, color: GColors.muted.withValues(alpha: 0.9))),
                  ),
                ],
              ),
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(10, 4, 10, 14),
              children: [
                _DropRow(
                  label: '全部用户',
                  icon: Icons.public_rounded,
                  count: totalCount,
                  accent: GColors.cyan,
                  selected: c.groupFilter.isEmpty && c.tagFilter.isEmpty && !c.showArchived,
                  onTap: () {
                    c.setGroupFilter('');
                    c.setTagFilter('');
                    c.setShowArchived(false);
                  },
                  onAccept: null,
                ),
                const SizedBox(height: 2),
                for (final g in groups) ...[
                  _DropRow(
                    label: g.name,
                    icon: g.name == '特别关注'
                        ? Icons.favorite_rounded
                        : g.name == '群聊'
                            ? Icons.groups_rounded
                            : g.name == '未分组'
                                ? Icons.inbox_rounded
                                : Icons.folder_rounded,
                    count: g.count,
                    accent: _groupColor(g.name),
                    selected: c.groupFilter == g.name,
                    onTap: () => c.setGroupFilter(c.groupFilter == g.name ? '' : g.name),
                    onAccept: (payload) {
                      c.runBatch('set_group', keys: payload.keys, groupLabel: g.name);
                    },
                    key: Key('bucket_group_${g.name}'),
                  ),
                  const SizedBox(height: 2),
                ],
                const SizedBox(height: 8),
                Row(
                  children: [
                    const SizedBox(width: 4),
                    const Icon(Icons.label_rounded, size: 12, color: GColors.violet),
                    const SizedBox(width: 5),
                    const Text('标签', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: GColors.textSoft)),
                    const Spacer(),
                    if (c.tags.isNotEmpty) Text('${c.tags.length} 个', style: const TextStyle(fontSize: 9.5, color: GColors.muted)),
                  ],
                ),
                const SizedBox(height: 6),
                if (c.tags.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                    child: Text('暂无标签。可在用户详情中添加，或把卡片拖到这里时先创建标签。', style: TextStyle(fontSize: 10, height: 1.5, color: GColors.muted.withValues(alpha: 0.9))),
                  )
                else
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final t in c.tags)
                        DragTarget<UserDragPayload>(
                          onWillAcceptWithDetails: (_) => true,
                          onAcceptWithDetails: (d) => c.runBatch('tag', keys: d.data.keys, tag: t.name),
                          builder: (context, candidate, rejected) {
                            final hover = candidate.isNotEmpty;
                            return AnimatedScale(
                              scale: hover ? 1.12 : 1.0,
                              duration: const Duration(milliseconds: 140),
                              child: TagChip(
                                label: '${t.name} ${t.count}',
                                color: hover ? GColors.mint : GColors.violet,
                                selected: c.tagFilter == t.name || hover,
                                onTap: () => c.setTagFilter(c.tagFilter == t.name ? '' : t.name),
                              ),
                            );
                          },
                        ),
                    ],
                  ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    const SizedBox(width: 4),
                    const Icon(Icons.bolt_rounded, size: 13, color: GColors.amber),
                    const SizedBox(width: 5),
                    const Text('快捷拖放', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: GColors.textSoft)),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: _MiniDrop(
                        label: '星标',
                        icon: Icons.star_rounded,
                        color: GColors.amber,
                        onAccept: (p) => c.runBatch('star', keys: p.keys),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _MiniDrop(
                        label: '置顶',
                        icon: Icons.push_pin_rounded,
                        color: GColors.cyan,
                        onAccept: (p) => c.runBatch('pin', keys: p.keys),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: _MiniDrop(
                        label: '取消星标',
                        icon: Icons.star_outline_rounded,
                        color: GColors.textSoft,
                        onAccept: (p) => c.runBatch('unstar', keys: p.keys),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _MiniDrop(
                        label: '归档',
                        icon: Icons.archive_rounded,
                        color: GColors.coral,
                        onAccept: (p) => c.runBatch('archive', keys: p.keys),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          Container(
            padding: const EdgeInsets.fromLTRB(14, 8, 10, 10),
            decoration: BoxDecoration(border: Border(top: BorderSide(color: Colors.white.withValues(alpha: 0.06)))),
            child: Row(
              children: [
                const Icon(Icons.inventory_2_outlined, size: 13, color: GColors.muted),
                const SizedBox(width: 6),
                const Expanded(child: Text('显示已归档', style: TextStyle(fontSize: 11, color: GColors.textSoft))),
                Transform.scale(
                  scale: 0.72,
                  child: Switch(
                    key: const Key('users_show_archived'),
                    value: c.showArchived,
                    activeThumbColor: GColors.cyan,
                    onChanged: c.setShowArchived,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Color _groupColor(String name) {
    switch (name) {
      case '特别关注':
        return GColors.pink;
      case '密友':
        return GColors.violet;
      case '家人':
        return GColors.amber;
      case '群聊':
        return GColors.sky;
      case '未分组':
        return GColors.muted;
      default:
        return GColors.cyan;
    }
  }
}

class _DropRow extends StatefulWidget {
  final String label;
  final IconData icon;
  final int count;
  final Color accent;
  final bool selected;
  final VoidCallback onTap;
  final void Function(UserDragPayload payload)? onAccept;

  const _DropRow({
    super.key,
    required this.label,
    required this.icon,
    required this.count,
    required this.accent,
    required this.selected,
    required this.onTap,
    this.onAccept,
  });

  @override
  State<_DropRow> createState() => _DropRowState();
}

class _DropRowState extends State<_DropRow> {
  bool _hoverDrop = false;
  bool _hoverRow = false;

  @override
  Widget build(BuildContext context) {
    final accent = widget.accent;
    final selected = widget.selected;
    final row = AnimatedContainer(
      duration: const Duration(milliseconds: 150),
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 9),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        gradient: selected ? LinearGradient(colors: [accent.withValues(alpha: 0.2), accent.withValues(alpha: 0.05)]) : null,
        color: selected ? null : (_hoverRow ? Colors.white.withValues(alpha: 0.045) : Colors.transparent),
        border: Border.all(
          color: _hoverDrop ? accent : (selected ? accent.withValues(alpha: 0.5) : Colors.transparent),
          width: _hoverDrop ? 1.4 : 1,
        ),
        boxShadow: _hoverDrop ? [BoxShadow(color: accent.withValues(alpha: 0.35), blurRadius: 14)] : null,
      ),
      child: Row(
        children: [
          Icon(widget.icon, size: 14, color: selected || _hoverDrop ? accent : GColors.textSoft),
          const SizedBox(width: 8),
          Expanded(
            child: Text(widget.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, fontWeight: selected ? FontWeight.w700 : FontWeight.w500, color: selected ? GColors.text : GColors.textSoft)),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
            decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.06), borderRadius: BorderRadius.circular(7)),
            child: Text('${widget.count}', style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: selected ? accent : GColors.muted)),
          ),
        ],
      ),
    );

    final clickable = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hoverRow = true),
      onExit: (_) => setState(() => _hoverRow = false),
      child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: widget.onTap, child: row),
    );

    if (widget.onAccept == null) return clickable;
    return DragTarget<UserDragPayload>(
      onWillAcceptWithDetails: (_) => true,
      onAcceptWithDetails: (d) => widget.onAccept!(d.data),
      onMove: (_) {
        if (!_hoverDrop) setState(() => _hoverDrop = true);
      },
      onLeave: (_) {
        if (_hoverDrop) setState(() => _hoverDrop = false);
      },
      builder: (context, candidate, rejected) {
        final hovering = candidate.isNotEmpty;
        if (hovering != _hoverDrop) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _hoverDrop != hovering) setState(() => _hoverDrop = hovering);
          });
        }
        return clickable;
      },
    );
  }
}

class _MiniDrop extends StatelessWidget {
  final String label;
  final IconData icon;
  final Color color;
  final void Function(UserDragPayload payload) onAccept;

  const _MiniDrop({required this.label, required this.icon, required this.color, required this.onAccept});

  @override
  Widget build(BuildContext context) {
    return DragTarget<UserDragPayload>(
      onWillAcceptWithDetails: (_) => true,
      onAcceptWithDetails: (d) => onAccept(d.data),
      builder: (context, candidate, rejected) {
        final hover = candidate.isNotEmpty;
        return AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          height: 32,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(9),
            color: color.withValues(alpha: hover ? 0.24 : 0.07),
            border: Border.all(color: color.withValues(alpha: hover ? 0.9 : 0.22), width: hover ? 1.4 : 1),
            boxShadow: hover ? [BoxShadow(color: color.withValues(alpha: 0.35), blurRadius: 14)] : null,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 12, color: color),
              const SizedBox(width: 4),
              Text(label, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: hover ? GColors.text : GColors.textSoft)),
            ],
          ),
        );
      },
    );
  }
}
