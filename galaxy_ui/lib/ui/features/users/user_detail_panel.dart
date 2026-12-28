import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/dialogs.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';
import 'package:galaxy_ui/ui/features/users/user_editor_dialog.dart';
import 'package:galaxy_ui/ui/features/users/user_widgets.dart';
import 'package:galaxy_ui/ui/features/users/users_controller.dart';

/// Right-hand detail panel shown beside the map/cards/list.
class UserDetailPanel extends StatelessWidget {
  final UsersController controller;
  final VoidCallback onClose;
  final VoidCallback onEdit;
  final VoidCallback onOpenFocus;

  const UserDetailPanel({
    super.key,
    required this.controller,
    required this.onClose,
    required this.onEdit,
    required this.onOpenFocus,
  });

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final key = c.selectedKey;
    if (key == null) {
      return _PanelShell(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 74,
                  height: 74,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: RadialGradient(colors: [GColors.cyan.withValues(alpha: 0.22), GColors.cyan.withValues(alpha: 0.03)]),
                    border: Border.all(color: GColors.cyan.withValues(alpha: 0.3)),
                  ),
                  child: const Icon(Icons.touch_app_rounded, size: 30, color: GColors.cyan),
                ),
                const SizedBox(height: 14),
                const Text('选择一位用户', style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: GColors.text)),
                const SizedBox(height: 7),
                const Text('在星图点击节点、卡片或列表行查看资料；\n双击可打开放大视图。', textAlign: TextAlign.center, style: TextStyle(fontSize: 11.5, color: GColors.muted, height: 1.55)),
              ],
            ),
          ),
        ),
      );
    }

    final user = c.selectedDetailUser ?? c.selectedUser;
    if (user == null) {
      return _PanelShell(
        child: c.detailLoading
            ? const Padding(padding: EdgeInsets.all(18), child: SkeletonPanel(rows: 4))
            : Center(child: Text('用户不存在或已被移除', style: TextStyle(fontSize: 12.5, color: GColors.muted))),
      );
    }

    return _PanelShell(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 10, 8),
            child: Row(
              children: [
                const Icon(Icons.badge_rounded, size: 14, color: GColors.cyan),
                const SizedBox(width: 6),
                const Text('用户详情', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: GColors.textSoft, letterSpacing: 0.4)),
                const Spacer(),
                _IconAction(icon: Icons.open_in_full_rounded, tooltip: '放大查看', onTap: onOpenFocus, key: const Key('user_detail_expand')),
                const SizedBox(width: 2),
                _IconAction(icon: Icons.edit_rounded, tooltip: '编辑资料', onTap: onEdit, key: const Key('user_detail_edit')),
                const SizedBox(width: 2),
                _IconAction(icon: Icons.close_rounded, tooltip: '关闭详情', onTap: onClose, key: const Key('user_detail_close')),
              ],
            ),
          ),
          Expanded(
            child: c.detailLoading && c.detail.isEmpty
                ? const Padding(padding: EdgeInsets.all(16), child: SkeletonPanel(rows: 5))
                : c.detail['error'] != null
                    ? ErrorRetryView(
                        title: '详情加载失败',
                        message: '${c.detail['error']}',
                        onRetry: () => c.loadDetail(key),
                      )
                    : _UserDetailCore(controller: c, user: user, expanded: false, onEdit: onEdit),
          ),
        ],
      ),
    );
  }
}

class _PanelShell extends StatelessWidget {
  final Widget child;
  const _PanelShell({required this.child});

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: kDesktopMinimal ? const [Color(0xF216181C), Color(0xF2121418)] : const [Color(0xE0121D3C), Color(0xE60A1126)]),
        border: Border.all(color: Colors.white.withValues(alpha: 0.075)),
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(color: Colors.black.withValues(alpha: 0.35), blurRadius: 28, offset: const Offset(0, 12)),
        ],
      ),
      child: ClipRRect(borderRadius: BorderRadius.circular(20), child: child),
    );
  }
}

class _IconAction extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  const _IconAction({super.key, required this.icon, required this.tooltip, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(5),
          child: Icon(icon, size: 15, color: GColors.textSoft),
        ),
      ),
    );
  }
}

/// Shared body for both the side panel (compact) and the enlarged focus modal.
class _UserDetailCore extends StatefulWidget {
  final UsersController controller;
  final UserProfile user;
  final bool expanded;
  final VoidCallback onEdit;

  const _UserDetailCore({required this.controller, required this.user, required this.expanded, required this.onEdit});

  @override
  State<_UserDetailCore> createState() => _UserDetailCoreState();
}

class _UserDetailCoreState extends State<_UserDetailCore> {
  final TextEditingController _msg = TextEditingController();
  final FocusNode _msgFocus = FocusNode();
  bool _sending = false;

  @override
  void dispose() {
    _msg.dispose();
    _msgFocus.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final text = _msg.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    final note = await widget.controller.sendMessage(widget.user.profileKey, text);
    if (!mounted) return;
    setState(() {
      _sending = false;
      if (note != null) _msg.clear();
    });
  }

  String get _composerHint {
    final u = widget.user;
    if (u.isSelf) return '写入 Web Outbox（主用户本机会话）';
    if (u.isQq) return u.isGroup ? '发送到 QQ 群（经统一 Outbox）' : '发送到 QQ 好友（经统一 Outbox）';
    return '发送到 ${u.platform} 通道';
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final u = widget.user;
    final accent = GColors.accentFor(u.paletteIndex);
    final messages = c.detailMessages;
    final memories = c.detailMemories;
    final outbox = c.detailOutbox;

    if (widget.expanded) {
      return Column(
        children: [
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(24, 6, 24, 18),
              children: [
                _ExpandedHero(user: u, controller: c, onEdit: widget.onEdit),
                const SizedBox(height: 18),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final twoCol = constraints.maxWidth >= 820;
                    if (!twoCol) {
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _RelationshipSection(controller: c, user: u),
                          const SizedBox(height: 14),
                          _TagsAndNotes(controller: c, user: u),
                          const SizedBox(height: 14),
                          _ThreadsSection(controller: c, user: u, onEdit: widget.onEdit),
                          const SizedBox(height: 14),
                          _MessagesSection(user: u, messages: messages, outbox: outbox),
                          const SizedBox(height: 14),
                          _MemoriesSection(memories: memories),
                        ],
                      );
                    }
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              _RelationshipSection(controller: c, user: u),
                              const SizedBox(height: 14),
                              _TagsAndNotes(controller: c, user: u),
                              const SizedBox(height: 14),
                              _ThreadsSection(controller: c, user: u, onEdit: widget.onEdit),
                              const SizedBox(height: 14),
                              _MemoriesSection(memories: memories),
                            ],
                          ),
                        ),
                        const SizedBox(width: 18),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              _MessagesSection(user: u, messages: messages, outbox: outbox),
                            ],
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
          _Composer(
            controller: _msg,
            focusNode: _msgFocus,
            hint: _composerHint,
            sending: _sending,
            onSend: _send,
            accent: accent,
          ),
        ],
      );
    }

    // Compact panel body
    return Column(
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 2, 16, 14),
            children: [
              _CompactHero(user: u, controller: c),
              const SizedBox(height: 12),
              _RelationshipSection(controller: c, user: u, compact: true),
              const SizedBox(height: 10),
              _TagsAndNotes(controller: c, user: u),
              const SizedBox(height: 10),
              _ThreadsSection(controller: c, user: u, onEdit: widget.onEdit),
              const SizedBox(height: 10),
              _MessagesSection(user: u, messages: messages, outbox: outbox, compact: true),
              const SizedBox(height: 10),
              _MemoriesSection(memories: memories, compact: true),
              const SizedBox(height: 4),
            ],
          ),
        ),
        _Composer(
          controller: _msg,
          focusNode: _msgFocus,
          hint: _composerHint,
          sending: _sending,
          onSend: _send,
          accent: accent,
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Hero blocks
// ---------------------------------------------------------------------------

class _CompactHero extends StatelessWidget {
  final UserProfile user;
  final UsersController controller;
  const _CompactHero({required this.user, required this.controller});

  @override
  Widget build(BuildContext context) {
    final u = user;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            UserAvatar(user: u, size: 52, ring: true),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(u.displayName, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: GColors.text, height: 1.2)),
                      ),
                      if (u.muted) ...[const SizedBox(width: 5), const Icon(Icons.notifications_off_rounded, size: 14, color: GColors.muted)],
                      if (u.archived) ...[const SizedBox(width: 5), const Icon(Icons.archive_rounded, size: 14, color: GColors.muted)],
                    ],
                  ),
                  const SizedBox(height: 5),
                  Wrap(
                    spacing: 5,
                    runSpacing: 5,
                    children: [
                      KindPill(user: u),
                      PillBadge(u.groupLabel, color: GColors.cyan, icon: Icons.folder_rounded, dense: true),
                      if (u.roleName.isNotEmpty) PillBadge('角色 · ${u.roleName}', color: GColors.pink, icon: Icons.theater_comedy_rounded, dense: true),
                      if (u.priority == 'high') const PillBadge('高优先级', color: GColors.coral, icon: Icons.priority_high_rounded, dense: true),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: Text(
                u.profileKey,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 10.5, color: GColors.muted, fontFamily: 'Consolas'),
              ),
            ),
            _FlagToggle(icon: Icons.star_rounded, active: u.starred, color: GColors.amber, tooltip: u.starred ? '取消星标' : '星标', onTap: () => controller.toggleFlag(u.profileKey, 'starred', !u.starred)),
            _FlagToggle(icon: Icons.push_pin_rounded, active: u.pinned, color: GColors.cyan, tooltip: u.pinned ? '取消置顶' : '置顶', onTap: () => controller.toggleFlag(u.profileKey, 'pinned', !u.pinned)),
            _FlagToggle(icon: Icons.notifications_off_rounded, active: u.muted, color: GColors.textSoft, tooltip: u.muted ? '取消静音' : '静音', onTap: () => controller.toggleFlag(u.profileKey, 'muted', !u.muted)),
            _FlagToggle(icon: Icons.archive_rounded, active: u.archived, color: GColors.coral, tooltip: u.archived ? '取消归档' : '归档', onTap: () => controller.toggleFlag(u.profileKey, 'archived', !u.archived)),
          ],
        ),
      ],
    );
  }
}

class _ExpandedHero extends StatelessWidget {
  final UserProfile user;
  final UsersController controller;
  final VoidCallback onEdit;

  const _ExpandedHero({required this.user, required this.controller, required this.onEdit});

  @override
  Widget build(BuildContext context) {
    final u = user;
    final accent = GColors.accentFor(u.paletteIndex);
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(20),
        gradient: kDesktopMinimal ? const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xFF1A1C20), Color(0xFF131519)]) : LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [accent.withValues(alpha: 0.22), const Color(0xCC101B38), const Color(0xCC0A1126)]),
        border: Border.all(color: accent.withValues(alpha: 0.45)),
        boxShadow: [BoxShadow(color: accent.withValues(alpha: 0.2), blurRadius: 34, offset: const Offset(0, 10))],
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          UserAvatar(user: u, size: 86, ring: true),
          const SizedBox(width: 20),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(u.displayName, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 25, fontWeight: FontWeight.w800, color: GColors.text, letterSpacing: 0.2)),
                    ),
                    const SizedBox(width: 10),
                    KindPill(user: u),
                    if (u.roleName.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      PillBadge('角色 · ${u.roleName}', color: GColors.pink, icon: Icons.theater_comedy_rounded),
                    ],
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    PillBadge(u.groupLabel, color: GColors.cyan, icon: Icons.folder_rounded),
                    if (u.externalId.isNotEmpty) PillBadge(u.isGroup ? '群号 ${u.externalId}' : 'ID ${u.externalId}', color: GColors.violet, icon: Icons.fingerprint_rounded),
                    if (u.priority == 'high') const PillBadge('高优先级', color: GColors.coral, icon: Icons.priority_high_rounded),
                    Text(u.profileKey, style: const TextStyle(fontSize: 10.5, color: GColors.muted, fontFamily: 'Consolas')),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    MiniMetric(label: '消息', value: 0, color: GColors.cyan, width: 0, showValue: false),
                    Text('${u.messageCount} 条消息', style: const TextStyle(fontSize: 11, color: GColors.textSoft)),
                    const SizedBox(width: 12),
                    Text('未读 ${u.unread}', style: TextStyle(fontSize: 11, color: u.unread > 0 ? GColors.coral : GColors.textSoft, fontWeight: FontWeight.w600)),
                    const SizedBox(width: 12),
                    Text('来源 ${u.saved ? '手动档案' : (u.source == 'system' ? '系统主用户' : '自动发现')}', style: const TextStyle(fontSize: 11, color: GColors.textSoft)),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              GradientButton(label: '编辑资料', icon: Icons.edit_rounded, onPressed: onEdit, compact: true),
              const SizedBox(height: 8),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _FlagToggle(icon: Icons.star_rounded, active: u.starred, color: GColors.amber, tooltip: u.starred ? '取消星标' : '星标', onTap: () => controller.toggleFlag(u.profileKey, 'starred', !u.starred), size: 18),
                  _FlagToggle(icon: Icons.push_pin_rounded, active: u.pinned, color: GColors.cyan, tooltip: u.pinned ? '取消置顶' : '置顶', onTap: () => controller.toggleFlag(u.profileKey, 'pinned', !u.pinned), size: 18),
                  _FlagToggle(icon: Icons.notifications_off_rounded, active: u.muted, color: GColors.textSoft, tooltip: u.muted ? '取消静音' : '静音', onTap: () => controller.toggleFlag(u.profileKey, 'muted', !u.muted), size: 18),
                  _FlagToggle(icon: Icons.archive_rounded, active: u.archived, color: GColors.coral, tooltip: u.archived ? '取消归档' : '归档', onTap: () => controller.toggleFlag(u.profileKey, 'archived', !u.archived), size: 18),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _FlagToggle extends StatelessWidget {
  final IconData icon;
  final bool active;
  final Color color;
  final String tooltip;
  final VoidCallback onTap;
  final double size;

  const _FlagToggle({required this.icon, required this.active, required this.color, required this.tooltip, required this.onTap, this.size = 15});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 1.5),
          padding: const EdgeInsets.all(5),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            color: active ? color.withValues(alpha: 0.16) : Colors.transparent,
            border: Border.all(color: active ? color.withValues(alpha: 0.5) : Colors.white.withValues(alpha: 0.07)),
          ),
          child: Icon(icon, size: size, color: active ? color : GColors.muted),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Relationship
// ---------------------------------------------------------------------------

class _RelationshipSection extends StatelessWidget {
  final UsersController controller;
  final UserProfile user;
  final bool compact;

  const _RelationshipSection({required this.controller, required this.user, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final u = user;
    final closenessLabel = u.closeness >= 0.75 ? '非常亲近' : (u.closeness >= 0.5 ? '熟悉信任' : (u.closeness >= 0.25 ? '普通来往' : '疏离'));
    final trustLabel = u.trust >= 0.75 ? '深度信任' : (u.trust >= 0.5 ? '可靠' : (u.trust >= 0.25 ? '观察中' : '谨慎'));
    return _SectionCard(
      icon: Icons.favorite_rounded,
      iconColor: GColors.pink,
      title: '关系维度',
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (controller.saving)
            const Padding(
              padding: EdgeInsets.only(right: 6),
              child: SizedBox(width: 10, height: 10, child: CircularProgressIndicator(strokeWidth: 1.5, color: GColors.cyan)),
            ),
          const Text('自动保存', style: TextStyle(fontSize: 9.5, color: GColors.muted)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Text('亲密度', style: TextStyle(fontSize: 12, color: GColors.textSoft, fontWeight: FontWeight.w600)),
                        const SizedBox(width: 6),
                        Text('${(u.closeness * 100).round()}%', style: const TextStyle(fontSize: 12, color: GColors.pink, fontWeight: FontWeight.w800)),
                        const SizedBox(width: 6),
                        Text(closenessLabel, style: const TextStyle(fontSize: 10, color: GColors.muted)),
                      ],
                    ),
                    SliderTheme(
                      data: SliderTheme.of(context).copyWith(activeTrackColor: GColors.pink, thumbColor: Colors.white, overlayColor: GColors.pink.withValues(alpha: 0.18)),
                      child: Slider(
                        key: const Key('user_closeness_slider'),
                        value: u.closeness.clamp(0.0, 1.0),
                        onChanged: (v) => controller.previewMetric(u.profileKey, closeness: v),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Text('信任度', style: TextStyle(fontSize: 12, color: GColors.textSoft, fontWeight: FontWeight.w600)),
                        const SizedBox(width: 6),
                        Text('${(u.trust * 100).round()}%', style: const TextStyle(fontSize: 12, color: GColors.mint, fontWeight: FontWeight.w800)),
                        const SizedBox(width: 6),
                        Text(trustLabel, style: const TextStyle(fontSize: 10, color: GColors.muted)),
                      ],
                    ),
                    SliderTheme(
                      data: SliderTheme.of(context).copyWith(activeTrackColor: GColors.mint, thumbColor: Colors.white, overlayColor: GColors.mint.withValues(alpha: 0.18)),
                      child: Slider(
                        key: const Key('user_trust_slider'),
                        value: u.trust.clamp(0.0, 1.0),
                        onChanged: (v) => controller.previewMetric(u.profileKey, trust: v),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          Row(
            children: [
              const Icon(Icons.info_outline_rounded, size: 11, color: GColors.muted),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  u.isSelf ? '主用户关系与人格依恋槽联动：亲密度 ↔ closeness_need，信任度 ↔ trust_default。' : '关系数值仅用于辅助理解与排序，不会自动改写人格或对话内容；可在放大视图中查看关联记忆与消息。',
                  style: const TextStyle(fontSize: 10, color: GColors.muted, height: 1.45),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Tags & notes
// ---------------------------------------------------------------------------

class _TagsAndNotes extends StatelessWidget {
  final UsersController controller;
  final UserProfile user;
  const _TagsAndNotes({required this.controller, required this.user});

  @override
  Widget build(BuildContext context) {
    final u = user;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionCard(
          icon: Icons.label_rounded,
          iconColor: GColors.violet,
          title: '标签',
          trailing: Text('${u.tags.length}/12', style: const TextStyle(fontSize: 10, color: GColors.muted)),
          child: _TagEditor(controller: controller, user: u),
        ),
        const SizedBox(height: 10),
        _SectionCard(
          icon: Icons.sticky_note_2_outlined,
          iconColor: GColors.amber,
          title: '备注',
          trailing: InkWell(
            borderRadius: BorderRadius.circular(7),
            onTap: () async {
              final v = await showGalaxyPrompt(
                context,
                title: '编辑备注 · ${u.displayName}',
                initialValue: u.notes,
                hint: '记录偏好、关系背景、注意事项…',
                maxLines: 5,
                maxLength: 1000,
                required: false,
                confirmLabel: '保存备注',
              );
              if (v != null) await controller.updateUser(u.profileKey, {'notes': v});
            },
            child: const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.edit_rounded, size: 12, color: GColors.cyan),
                SizedBox(width: 3),
                Text('编辑', style: TextStyle(fontSize: 10.5, color: GColors.cyan, fontWeight: FontWeight.w600)),
              ],
            ),
          ),
          child: Text(
            u.notes.isEmpty ? '暂无备注。点击右上角「编辑」记录这位联系人的偏好与背景。' : u.notes,
            style: TextStyle(fontSize: 12, height: 1.55, color: u.notes.isEmpty ? GColors.muted : GColors.textSoft, fontStyle: u.notes.isEmpty ? FontStyle.italic : FontStyle.normal),
          ),
        ),
      ],
    );
  }
}

class _TagEditor extends StatefulWidget {
  final UsersController controller;
  final UserProfile user;
  const _TagEditor({required this.controller, required this.user});

  @override
  State<_TagEditor> createState() => _TagEditorState();
}

class _TagEditorState extends State<_TagEditor> {
  final TextEditingController _input = TextEditingController();
  bool _busy = false;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _add(String raw) async {
    final parts = raw.split(RegExp(r'[,，;；\n]')).map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (parts.isEmpty || _busy) return;
    setState(() => _busy = true);
    for (final t in parts) {
      await widget.controller.addTag(widget.user.profileKey, t);
    }
    if (mounted) {
      _input.clear();
      setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final u = widget.user;
    final suggestions = widget.controller.suggestionsForTag(_input.text).where((t) => !u.tags.contains(t)).take(5).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (u.tags.isEmpty)
          const Padding(
            padding: EdgeInsets.only(bottom: 6),
            child: Text('还没有标签。添加后可在左侧按标签筛选，或把卡片拖到标签上批量归类。', style: TextStyle(fontSize: 10.5, color: GColors.muted, height: 1.45)),
          )
        else
          Padding(
            padding: const EdgeInsets.only(bottom: 7),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final t in u.tags)
                  TagChip(
                    label: t,
                    color: GColors.violet,
                    onRemove: _busy ? null : () => widget.controller.removeTag(u.profileKey, t),
                  ),
              ],
            ),
          ),
        Row(
          children: [
            Expanded(
              child: TextField(
                key: const Key('user_detail_tag_input'),
                controller: _input,
                enabled: !_busy,
                style: const TextStyle(fontSize: 11.5, color: GColors.text),
                decoration: InputDecoration(
                  hintText: '添加标签，回车确认',
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  prefixIcon: const Icon(Icons.add_rounded, size: 14, color: GColors.muted),
                  prefixIconConstraints: const BoxConstraints(minWidth: 28),
                ),
                onSubmitted: _add,
                onChanged: (_) => setState(() {}),
              ),
            ),
            const SizedBox(width: 6),
            GradientButton(
              key: const Key('user_detail_tag_add'),
              label: _busy ? '…' : '添加',
              compact: true,
              onPressed: _busy ? null : () => _add(_input.text),
            ),
          ],
        ),
        if (suggestions.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Wrap(
              spacing: 5,
              runSpacing: 5,
              children: [
                for (final s in suggestions)
                  TagChip(
                    label: '+ $s',
                    color: GColors.mint,
                    onTap: _busy ? null : () => _add(s),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Threads / role
// ---------------------------------------------------------------------------

class _ThreadsSection extends StatelessWidget {
  final UsersController controller;
  final UserProfile user;
  final VoidCallback onEdit;

  const _ThreadsSection({required this.controller, required this.user, required this.onEdit});

  @override
  Widget build(BuildContext context) {
    final u = user;
    final threads = controller.detailThreads;
    final threadIds = u.threadIds;
    return _SectionCard(
      icon: Icons.forum_rounded,
      iconColor: GColors.sky,
      title: '会话与角色',
      trailing: threadIds.isNotEmpty
          ? GradientButton(
              key: const Key('user_detail_role_btn'),
              label: u.roleName.isEmpty ? '分配角色' : '更换角色',
              icon: Icons.theater_comedy_rounded,
              compact: true,
              accent: GColors.pink,
              onPressed: () async {
                final tid = threads.isNotEmpty ? asStr(threads.first['id'], threadIds.first) : threadIds.first;
                await showRoleDialog(context, controller, threadId: tid, currentRole: u.roleName);
              },
            )
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (u.roleName.isNotEmpty) ...[
            Row(
              children: [
                const Icon(Icons.theater_comedy_rounded, size: 13, color: GColors.pink),
                const SizedBox(width: 5),
                Text('当前角色', style: const TextStyle(fontSize: 10.5, color: GColors.muted)),
                const SizedBox(width: 6),
                PillBadge(u.roleName, color: GColors.pink, dense: true),
              ],
            ),
            const SizedBox(height: 8),
          ],
          if (threads.isEmpty)
            Text(
              threadIds.isEmpty ? '尚无关联会话。收到该用户消息后会自动建立会话，届时可在这里分配短时角色。' : '关联会话 ${threadIds.length} 个（${threadIds.take(2).join('、')}），详情加载中或已归档。',
              style: const TextStyle(fontSize: 10.5, color: GColors.muted, height: 1.45),
            )
          else
            for (final t in threads.take(4))
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(9),
                    color: Colors.white.withValues(alpha: 0.035),
                    border: Border.all(color: Colors.white.withValues(alpha: 0.07)),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.chat_bubble_outline_rounded, size: 12, color: GColors.sky),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(asStr(t['title'], asStr(t['id'], '会话')), maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11, color: GColors.textSoft, fontWeight: FontWeight.w600)),
                            Text(asStr(t['id']), maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 9, color: GColors.muted, fontFamily: 'Consolas')),
                          ],
                        ),
                      ),
                      PillBadge(asStr(t['kind'], 'thread'), color: GColors.sky, dense: true),
                    ],
                  ),
                ),
              ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Messages & outbox
// ---------------------------------------------------------------------------

class _MessagesSection extends StatelessWidget {
  final UserProfile user;
  final List<Map<String, dynamic>> messages;
  final List<Map<String, dynamic>> outbox;
  final bool compact;

  const _MessagesSection({required this.user, required this.messages, required this.outbox, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final u = user;
    final visible = messages.length > (compact ? 8 : 24) ? messages.sublist(messages.length - (compact ? 8 : 24)) : messages;
    return _SectionCard(
      icon: Icons.chat_rounded,
      iconColor: GColors.cyan,
      title: '最近消息',
      trailing: Text('${messages.length} 条', style: const TextStyle(fontSize: 10, color: GColors.muted)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (visible.isEmpty)
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(borderRadius: BorderRadius.circular(12), color: Colors.white.withValues(alpha: 0.03), border: Border.all(color: Colors.white.withValues(alpha: 0.06))),
              child: Row(
                children: [
                  const Icon(Icons.mark_chat_unread_outlined, size: 16, color: GColors.muted),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      u.isQq
                          ? '暂无 QQ 消息记录。当收到该${u.isGroup ? '群' : '好友'}的消息（或由 QQ 桥接转发）后，会实时出现在这里。'
                          : '暂无消息记录。发送第一条消息或开始对话后会显示在这里。',
                      style: const TextStyle(fontSize: 10.5, color: GColors.muted, height: 1.5),
                    ),
                  ),
                ],
              ),
            )
          else
            for (final m in visible) _MessageBubble(item: m, isGroup: u.isGroup),
          if (outbox.isNotEmpty) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                const Icon(Icons.outbox_rounded, size: 12, color: GColors.amber),
                const SizedBox(width: 5),
                Text('Outbox 记录 · ${outbox.length}', style: const TextStyle(fontSize: 10.5, color: GColors.textSoft, fontWeight: FontWeight.w600)),
              ],
            ),
            const SizedBox(height: 5),
            for (final o in outbox.take(4)) _OutboxRow(item: o),
          ],
        ],
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  final Map<String, dynamic> item;
  final bool isGroup;
  const _MessageBubble({required this.item, required this.isGroup});

  @override
  Widget build(BuildContext context) {
    final dir = asStr(item['direction'], 'in');
    final out = dir == 'out' || dir == 'sent';
    final text = asStr(item['text'] ?? item['content']);
    final sender = asStr(item['sender'] ?? item['sender_name'], out ? '我' : '');
    final at = _fmtDateTime(asStr(item['at'] ?? item['received_at'] ?? item['created_at']));
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: out ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!out) ...[
                Container(width: 14, height: 14, decoration: BoxDecoration(shape: BoxShape.circle, color: GColors.mint.withValues(alpha: 0.25), border: Border.all(color: GColors.mint.withValues(alpha: 0.6)))),
                const SizedBox(width: 5),
              ],
              Text(out ? '我' : (sender.isEmpty ? (isGroup ? '群成员' : '对方') : sender), style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w600, color: out ? GColors.cyan : GColors.mint)),
              const SizedBox(width: 6),
              Text(at, style: const TextStyle(fontSize: 9, color: GColors.muted)),
            ],
          ),
          const SizedBox(height: 3),
          Container(
            constraints: const BoxConstraints(maxWidth: 340),
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.only(
                topLeft: Radius.circular(out ? 12 : 4),
                topRight: Radius.circular(out ? 4 : 12),
                bottomLeft: const Radius.circular(12),
                bottomRight: const Radius.circular(12),
              ),
              gradient: out ? LinearGradient(colors: [GColors.cyan.withValues(alpha: 0.26), GColors.violet.withValues(alpha: 0.2)]) : null,
              color: out ? null : Colors.white.withValues(alpha: 0.055),
              border: Border.all(color: out ? GColors.cyan.withValues(alpha: 0.35) : Colors.white.withValues(alpha: 0.08)),
            ),
            child: SelectableText(text, style: const TextStyle(fontSize: 12, height: 1.5, color: GColors.text)),
          ),
        ],
      ),
    );
  }
}

class _OutboxRow extends StatelessWidget {
  final Map<String, dynamic> item;
  const _OutboxRow({required this.item});

  @override
  Widget build(BuildContext context) {
    final status = asStr(item['status'], 'pending');
    final color = status == 'delivered' || status == 'sent' ? GColors.mint : (status == 'failed' ? GColors.coral : GColors.amber);
    final target = asMap(item['target']);
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        children: [
          PillBadge(status, color: color, dense: true),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '${asStr(target['channel'], 'web')} → ${asStr(target['to'], '-')} · ${asStr(item['content'])}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 10, color: GColors.textSoft),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Memories
// ---------------------------------------------------------------------------

class _MemoriesSection extends StatelessWidget {
  final List<Map<String, dynamic>> memories;
  final bool compact;
  const _MemoriesSection({required this.memories, this.compact = false});

  @override
  Widget build(BuildContext context) {
    return _SectionCard(
      icon: Icons.psychology_alt_rounded,
      iconColor: GColors.violet,
      title: '关联记忆',
      trailing: Text('${memories.length} 条', style: const TextStyle(fontSize: 10, color: GColors.muted)),
      child: memories.isEmpty
          ? const Text('暂未发现与该用户关联的记忆。当对话中提及 TA 的名字或 QQ 号（或关联会话产生记忆）后会自动出现在这里。', style: TextStyle(fontSize: 10.5, color: GColors.muted, height: 1.5))
          : Column(
              children: [
                for (final m in memories.take(compact ? 4 : 10))
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(10),
                        color: GColors.violet.withValues(alpha: 0.07),
                        border: Border.all(color: GColors.violet.withValues(alpha: 0.18)),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            margin: const EdgeInsets.only(top: 3),
                            width: 5,
                            height: 5,
                            decoration: BoxDecoration(shape: BoxShape.circle, color: GColors.violet, boxShadow: [BoxShadow(color: GColors.violet.withValues(alpha: 0.8), blurRadius: 6)]),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(asStr(m['gist'], '（无摘要）'), style: const TextStyle(fontSize: 11.5, color: GColors.text, height: 1.45, fontWeight: FontWeight.w500)),
                                const SizedBox(height: 3),
                                Row(
                                  children: [
                                    PillBadge(asStr(m['kind'], 'memory'), color: GColors.violet, dense: true),
                                    const SizedBox(width: 5),
                                    Text(_fmtDateTime(asStr(m['updated_at'] ?? m['created_at'])), style: const TextStyle(fontSize: 9, color: GColors.muted)),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
    );
  }
}

// ---------------------------------------------------------------------------
// Composer & shell helpers
// ---------------------------------------------------------------------------

class _Composer extends StatelessWidget {
  final TextEditingController controller;
  final FocusNode focusNode;
  final String hint;
  final bool sending;
  final VoidCallback onSend;
  final Color accent;

  const _Composer({required this.controller, required this.focusNode, required this.hint, required this.sending, required this.onSend, required this.accent});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 9, 12, 10),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: Colors.white.withValues(alpha: 0.07))),
        color: const Color(0xAA0A1126),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: TextField(
                  key: const Key('user_msg_input'),
                  controller: controller,
                  focusNode: focusNode,
                  minLines: 1,
                  maxLines: 3,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => onSend(),
                  style: const TextStyle(fontSize: 12.5, color: GColors.text),
                  decoration: InputDecoration(
                    hintText: hint,
                    hintStyle: const TextStyle(fontSize: 11, color: GColors.muted),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                  ),
                ),
              ),
              const SizedBox(width: 7),
              Tooltip(
                message: '发送 (Enter)',
                child: InkWell(
                  key: const Key('user_msg_send'),
                  borderRadius: BorderRadius.circular(11),
                  onTap: sending ? null : onSend,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 160),
                    width: 40,
                    height: 38,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(11),
                      gradient: LinearGradient(colors: kDesktopMinimal ? const [Color(0xFF9BE7CD), Color(0xFF82D7BC)] : [accent, Color.lerp(accent, GColors.violet, 0.5)!]),
                      boxShadow: [BoxShadow(color: accent.withValues(alpha: 0.36), blurRadius: 14, offset: const Offset(0, 4))],
                    ),
                    child: sending
                        ? const Padding(padding: EdgeInsets.all(11), child: CircularProgressIndicator(strokeWidth: 1.8, color: Color(0xFF04121C)))
                        : const Icon(Icons.send_rounded, size: 17, color: Color(0xFF04121C)),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              const Icon(Icons.info_outline_rounded, size: 10, color: GColors.muted),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  '消息会进入统一 Outbox 队列；QQ 通道在 OneBot 在线时由桥接限速投递，离线时保持 pending，不会重复发送。',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 9, color: GColors.muted.withValues(alpha: 0.92)),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SectionCard extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final String title;
  final Widget? trailing;
  final Widget child;

  const _SectionCard({required this.icon, required this.iconColor, required this.title, this.trailing, required this.child});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 11),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        color: Colors.white.withValues(alpha: 0.032),
        border: Border.all(color: Colors.white.withValues(alpha: 0.065)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(icon, size: 13, color: iconColor),
              const SizedBox(width: 6),
              Text(title, style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: GColors.textSoft, letterSpacing: 0.3)),
              const Spacer(),
              if (trailing != null) trailing!,
            ],
          ),
          const SizedBox(height: 8),
          child,
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Focus modal (double click / enlarge)
// ---------------------------------------------------------------------------

Future<void> showUserFocusModal(BuildContext context, UsersController controller) {
  return showDialog<void>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.74),
    barrierDismissible: true,
    builder: (ctx) => _UserFocusDialog(controller: controller),
  );
}

class _UserFocusDialog extends StatelessWidget {
  final UsersController controller;
  const _UserFocusDialog({required this.controller});

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(28),
      child: AnimatedBuilder(
        animation: controller,
        builder: (context, _) {
          final u = controller.selectedDetailUser;
          final accent = u != null ? GColors.accentFor(u.paletteIndex) : GColors.cyan;
          return ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 1120, maxHeight: MediaQuery.sizeOf(context).height * 0.9),
            child: Container(
              key: const Key('user_focus_modal'),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(26),
                gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xFC111C3B), Color(0xFC080E20)]),
                border: Border.all(color: accent.withValues(alpha: 0.45)),
                boxShadow: [
                  BoxShadow(color: Colors.black.withValues(alpha: 0.65), blurRadius: 60, offset: const Offset(0, 26)),
                  BoxShadow(color: accent.withValues(alpha: 0.22), blurRadius: 80),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(26),
                child: Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(22, 14, 12, 10),
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(7),
                            decoration: BoxDecoration(color: accent.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(10), border: Border.all(color: accent.withValues(alpha: 0.35))),
                            child: Icon(Icons.open_in_full_rounded, size: 15, color: accent),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text('用户放大视图', style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: GColors.text)),
                                Text('双击节点/卡片进入 · 完整资料、关系、消息、记忆与角色一屏掌握', style: TextStyle(fontSize: 10.5, color: GColors.muted)),
                              ],
                            ),
                          ),
                          if (u != null)
                            GradientButton(
                              label: '编辑资料',
                              icon: Icons.edit_rounded,
                              compact: true,
                              onPressed: () async {
                                final saved = await showUserEditorDialog(context, controller, existing: u);
                                if (saved == true && controller.selectedKey != null) {
                                  await controller.loadDetail(controller.selectedKey!, silent: true);
                                }
                              },
                            ),
                          const SizedBox(width: 8),
                          IconButton(
                            key: const Key('user_focus_close'),
                            onPressed: () => Navigator.of(context).pop(),
                            icon: const Icon(Icons.close_rounded, size: 19, color: GColors.textSoft),
                            tooltip: '关闭 (Esc)',
                          ),
                        ],
                      ),
                    ),
                    const Divider(height: 1, color: GColors.stroke),
                    Expanded(
                      child: u == null
                          ? const Center(child: Text('用户已不存在', style: TextStyle(color: GColors.muted)))
                          : _UserDetailCore(
                              controller: controller,
                              user: u,
                              expanded: true,
                              onEdit: () async {
                                final saved = await showUserEditorDialog(context, controller, existing: u);
                                if (saved == true && controller.selectedKey != null) {
                                  await controller.loadDetail(controller.selectedKey!, silent: true);
                                }
                              },
                            ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

String _fmtDateTime(String iso) {
  if (iso.isEmpty) return '';
  final dt = DateTime.tryParse(iso);
  if (dt == null) return iso.length > 16 ? iso.substring(0, 16) : iso;
  final l = dt.toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(l.month)}-${two(l.day)} ${two(l.hour)}:${two(l.minute)}';
}
