import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/dialogs.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';
import 'package:galaxy_ui/ui/features/users/user_widgets.dart';
import 'package:galaxy_ui/ui/features/users/users_controller.dart';

const _groupSuggestions = ['特别关注', '密友', '家人', '同事', '同学', '群聊', '未分组'];

Future<bool?> showUserEditorDialog(
  BuildContext context,
  UsersController controller, {
  UserProfile? existing,
}) {
  return showDialog<bool>(
    context: context,
    barrierDismissible: false,
    barrierColor: Colors.black.withValues(alpha: 0.66),
    builder: (ctx) => _UserEditorDialog(controller: controller, existing: existing),
  );
}

class _UserEditorDialog extends StatefulWidget {
  final UsersController controller;
  final UserProfile? existing;

  const _UserEditorDialog({required this.controller, required this.existing});

  @override
  State<_UserEditorDialog> createState() => _UserEditorDialogState();
}

class _UserEditorDialogState extends State<_UserEditorDialog> {
  late final TextEditingController _name;
  late final TextEditingController _external;
  late final TextEditingController _group;
  late final TextEditingController _notes;
  late final TextEditingController _tagInput;
  late List<String> _tags;
  late double _closeness;
  late double _trust;
  late String _platform; // custom | qq | web
  late String _qqKind; // private | group
  late String _priority;
  late bool _pinned, _starred, _muted, _archived;
  bool _saving = false;
  String? _nameError;

  bool get _isEdit => widget.existing != null;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _name = TextEditingController(text: e?.displayName ?? '');
    _external = TextEditingController(text: e?.externalId ?? '');
    _group = TextEditingController(text: e?.groupLabel ?? '未分组');
    _notes = TextEditingController(text: e?.notes ?? '');
    _tagInput = TextEditingController();
    _tags = [...?e?.tags];
    _closeness = e?.closeness ?? 0.5;
    _trust = e?.trust ?? 0.5;
    _platform = e != null && const ['custom', 'qq', 'web'].contains(e.platform) ? e.platform : (e?.isQq == true ? 'qq' : 'custom');
    _qqKind = e?.chatKey.startsWith('group:') == true || e?.isGroup == true ? 'group' : 'private';
    _priority = e?.priority ?? 'normal';
    _pinned = e?.pinned ?? false;
    _starred = e?.starred ?? false;
    _muted = e?.muted ?? false;
    _archived = e?.archived ?? false;
  }

  @override
  void dispose() {
    _name.dispose();
    _external.dispose();
    _group.dispose();
    _notes.dispose();
    _tagInput.dispose();
    super.dispose();
  }

  String get _previewKey {
    final ext = _external.text.trim();
    if (_isEdit) return widget.existing!.profileKey;
    if (_platform == 'qq') {
      if (ext.isEmpty) return 'qq:$_qqKind:<QQ号>';
      return 'qq:${_qqKind == 'group' ? 'group' : 'private'}:$ext';
    }
    if (ext.isNotEmpty) return '$_platform:$ext';
    return '$_platform:自动生成';
  }

  void _addTags(String raw) {
    final parts = raw.split(RegExp(r'[,，;；\n]'));
    final next = [..._tags];
    for (final p in parts) {
      final t = p.trim().replaceAll(RegExp(r'^#'), '');
      if (t.isEmpty) continue;
      if (!next.any((x) => x.toLowerCase() == t.toLowerCase())) next.add(t);
    }
    if (next.length > 12) next.removeRange(12, next.length);
    setState(() {
      _tags = next;
      _tagInput.clear();
    });
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _nameError = '请填写显示名称');
      return;
    }
    final ext = _external.text.trim();
    if (!_isEdit && _platform == 'qq' && ext.isEmpty) {
      setState(() => _nameError = 'QQ 平台需要填写 QQ 号或群号，才能与自动发现的会话合并');
      return;
    }
    setState(() {
      _saving = true;
      _nameError = null;
    });
    final group = _group.text.trim().isEmpty ? '未分组' : _group.text.trim();
    bool ok;
    if (_isEdit) {
      final e = widget.existing!;
      ok = await widget.controller.updateUser(e.profileKey, {
        'display_name': name,
        'group_label': group,
        'tags': _tags,
        'notes': _notes.text.trim(),
        'closeness': _closeness,
        'trust': _trust,
        'priority': _priority,
        'pinned': _pinned,
        'starred': _starred,
        'muted': _muted,
        'archived': _archived,
      });
    } else {
      String? key;
      String? chatKey;
      if (_platform == 'qq') {
        chatKey = '${_qqKind == 'group' ? 'group' : 'private'}:$ext';
        key = 'qq:$chatKey';
      } else if (ext.isNotEmpty) {
        key = '$_platform:$ext';
      }
      ok = await widget.controller.createUser({
        if (key != null) 'profile_key': key,
        'display_name': name,
        'platform': _platform,
        if (ext.isNotEmpty) 'external_id': ext,
        if (chatKey != null) 'chat_key': chatKey,
        if (_platform == 'qq') 'kind': _qqKind,
        'group_label': group,
        'tags': _tags,
        'notes': _notes.text.trim(),
        'closeness': _closeness,
        'trust': _trust,
        'priority': _priority,
        'pinned': _pinned,
        'starred': _starred,
        'muted': _muted,
        'archived': _archived,
      });
    }
    if (!mounted) return;
    setState(() => _saving = false);
    if (ok) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final e = widget.existing;
    return GalaxyDialog(
      title: _isEdit ? '编辑用户资料' : '新建用户档案',
      subtitle: _isEdit ? '修改将立即持久化到星核用户目录' : '为联系人、群聊或自定义用户建立可持久化的档案',
      icon: _isEdit ? Icons.edit_rounded : Icons.person_add_alt_1_rounded,
      width: 640,
      actions: [
        GradientButton(
          label: '取消',
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
        ),
        GradientButton(
          key: const Key('user_edit_save'),
          label: _saving ? '保存中…' : (_isEdit ? '保存修改' : '创建档案'),
          icon: _saving ? Icons.hourglass_top_rounded : Icons.check_rounded,
          primary: true,
          onPressed: _saving ? null : _save,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_isEdit) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(11),
                color: Colors.white.withValues(alpha: 0.04),
                border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
              ),
              child: Row(
                children: [
                  UserAvatar(user: e!, size: 32),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(e.profileKey, style: const TextStyle(fontSize: 11.5, color: GColors.textSoft, fontFamily: 'Consolas')),
                        Text(e.isSelf ? '系统主用户 · 名称与分组可改，关系数值与依恋槽联动' : '档案 ID ${e.id} · 来源 ${e.saved ? '手动保存' : '自动发现'}',
                            style: const TextStyle(fontSize: 10, color: GColors.muted)),
                      ],
                    ),
                  ),
                  KindPill(user: e, dense: true),
                ],
              ),
            ),
            const SizedBox(height: 14),
          ],
          LabeledField(
            label: '显示名称',
            required: true,
            hint: '最多 60 字',
            child: TextField(
              key: const Key('user_edit_name'),
              controller: _name,
              autofocus: true,
              maxLength: 60,
              decoration: InputDecoration(hintText: '例如：小林 / 爬山群 / 我的助手', errorText: _nameError, counterText: ''),
              style: const TextStyle(color: GColors.text, fontSize: 13.5, fontWeight: FontWeight.w600),
              onChanged: (_) {
                if (_nameError != null) setState(() => _nameError = null);
              },
            ),
          ),
          const SizedBox(height: 12),
          if (!_isEdit) ...[
            LabeledField(
              label: '平台类型',
              hint: 'QQ 号可与自动发现的 QQ 好友/群聊合并',
              child: Row(
                children: [
                  for (final p in const [('custom', '自定义 / 备注', Icons.person_rounded), ('qq', 'QQ 好友 / 群', Icons.chat_bubble_rounded), ('web', 'Web 会话', Icons.language_rounded)])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: _ChoiceChip(
                        key: Key('user_edit_platform_${p.$1}'),
                        label: p.$2,
                        icon: p.$3,
                        selected: _platform == p.$1,
                        color: p.$1 == 'qq' ? GColors.mint : (p.$1 == 'web' ? GColors.sky : GColors.amber),
                        onTap: () => setState(() => _platform = p.$1),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            if (_platform == 'qq') ...[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  LabeledField(
                    label: 'QQ 类型',
                    child: Row(
                      children: [
                        _ChoiceChip(label: '好友私聊', selected: _qqKind == 'private', color: GColors.mint, onTap: () => setState(() => _qqKind = 'private')),
                        const SizedBox(width: 6),
                        _ChoiceChip(label: '群聊', selected: _qqKind == 'group', color: GColors.violet, onTap: () => setState(() => _qqKind = 'group')),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: LabeledField(
                      label: _qqKind == 'group' ? '群号' : 'QQ 号',
                      required: true,
                      child: TextField(
                        key: const Key('user_edit_external'),
                        controller: _external,
                        onChanged: (_) => setState(() {}),
                        decoration: InputDecoration(hintText: _qqKind == 'group' ? '例如 123456' : '例如 888001'),
                        style: const TextStyle(color: GColors.text, fontSize: 13),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
            ] else ...[
              LabeledField(
                label: '外部标识（可选）',
                hint: '用于生成 profile_key；留空由服务端自动分配',
                child: TextField(
                  key: const Key('user_edit_external'),
                  controller: _external,
                  onChanged: (_) => setState(() {}),
                  decoration: const InputDecoration(hintText: '例如 wechat_lin / teammate_a'),
                  style: const TextStyle(color: GColors.text, fontSize: 13),
                ),
              ),
              const SizedBox(height: 10),
            ],
            Row(
              children: [
                const Icon(Icons.fingerprint_rounded, size: 13, color: GColors.cyan),
                const SizedBox(width: 5),
                Text('将保存为：$_previewKey', style: const TextStyle(fontSize: 11, color: GColors.cyan, fontFamily: 'Consolas')),
              ],
            ),
            const SizedBox(height: 12),
          ],
          LabeledField(
            label: '分组',
            hint: '可拖拽用户到左侧分组；也可在此输入自定义分组',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  key: const Key('user_edit_group'),
                  controller: _group,
                  maxLength: 30,
                  decoration: const InputDecoration(hintText: '未分组', counterText: ''),
                  style: const TextStyle(color: GColors.text, fontSize: 13),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final g in {..._groupSuggestions, ...widget.controller.groups.map((x) => x.name)})
                      TagChip(
                        label: g,
                        color: GColors.cyan,
                        selected: _group.text.trim() == g,
                        onTap: () => setState(() => _group.text = g),
                      ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          LabeledField(
            label: '标签',
            hint: '最多 12 个，每个 ≤24 字；回车或逗号分隔',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_tags.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final t in _tags)
                          TagChip(
                            label: t,
                            color: GColors.violet,
                            onRemove: () => setState(() => _tags.remove(t)),
                          ),
                      ],
                    ),
                  ),
                TextField(
                  key: const Key('user_edit_tag_input'),
                  controller: _tagInput,
                  decoration: InputDecoration(
                    hintText: '输入标签后回车添加，例如：游戏搭子',
                    prefixIcon: const Icon(Icons.label_outline_rounded, size: 15, color: GColors.muted),
                    prefixIconConstraints: const BoxConstraints(minWidth: 34),
                    suffixIcon: IconButton(
                      icon: const Icon(Icons.add_rounded, size: 17, color: GColors.cyan),
                      onPressed: () => _addTags(_tagInput.text),
                    ),
                  ),
                  style: const TextStyle(color: GColors.text, fontSize: 12.5),
                  onSubmitted: _addTags,
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    MetricSlider(label: '亲密度', value: _closeness, color: GColors.pink, onChanged: (v) => setState(() => _closeness = v)),
                    MetricSlider(label: '信任度', value: _trust, color: GColors.mint, onChanged: (v) => setState(() => _trust = v)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          LabeledField(
            label: '备注',
            hint: '最多 1000 字',
            child: TextField(
              key: const Key('user_edit_notes'),
              controller: _notes,
              maxLines: 3,
              maxLength: 1000,
              decoration: const InputDecoration(hintText: '记录这位联系人的偏好、关系背景或注意事项…', counterText: ''),
              style: const TextStyle(color: GColors.text, fontSize: 12.5, height: 1.5),
            ),
          ),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: LabeledField(
                  label: '优先级',
                  child: Row(
                    children: [
                      for (final p in const [('high', '高', GColors.coral), ('normal', '普通', GColors.cyan), ('low', '低', GColors.muted)])
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: _ChoiceChip(
                            label: p.$2,
                            selected: _priority == p.$1,
                            color: p.$3,
                            onTap: () => setState(() => _priority = p.$1),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          LabeledField(
            label: '标记',
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _FlagChip(label: '置顶', icon: Icons.push_pin_rounded, value: _pinned, color: GColors.cyan, onChanged: (v) => setState(() => _pinned = v)),
                _FlagChip(label: '星标', icon: Icons.star_rounded, value: _starred, color: GColors.amber, onChanged: (v) => setState(() => _starred = v)),
                _FlagChip(label: '静音', icon: Icons.notifications_off_rounded, value: _muted, color: GColors.textSoft, onChanged: (v) => setState(() => _muted = v)),
                _FlagChip(label: '归档', icon: Icons.archive_rounded, value: _archived, color: GColors.coral, onChanged: (v) => setState(() => _archived = v)),
              ],
            ),
          ),
          const SizedBox(height: 6),
        ],
      ),
    );
  }
}

class _ChoiceChip extends StatelessWidget {
  final String label;
  final IconData? icon;
  final bool selected;
  final Color color;
  final VoidCallback onTap;

  const _ChoiceChip({super.key, required this.label, this.icon, required this.selected, required this.color, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            color: selected ? color.withValues(alpha: 0.2) : Colors.white.withValues(alpha: 0.04),
            border: Border.all(color: selected ? color.withValues(alpha: 0.75) : Colors.white.withValues(alpha: 0.1)),
            boxShadow: selected ? [BoxShadow(color: color.withValues(alpha: 0.22), blurRadius: 12)] : null,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[Icon(icon, size: 13, color: selected ? color : GColors.textSoft), const SizedBox(width: 5)],
              Text(label, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: selected ? GColors.text : GColors.textSoft)),
            ],
          ),
        ),
      ),
    );
  }
}

class _FlagChip extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool value;
  final Color color;
  final ValueChanged<bool> onChanged;

  const _FlagChip({required this.label, required this.icon, required this.value, required this.color, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: () => onChanged(!value),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            color: value ? color.withValues(alpha: 0.18) : Colors.white.withValues(alpha: 0.035),
            border: Border.all(color: value ? color.withValues(alpha: 0.7) : Colors.white.withValues(alpha: 0.1)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 13, color: value ? color : GColors.muted),
              const SizedBox(width: 5),
              Text(label, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: value ? GColors.text : GColors.textSoft)),
            ],
          ),
        ),
      ),
    );
  }
}

/// Dialog to assign a thread-level active role to a user's conversation.
Future<bool?> showRoleDialog(
  BuildContext context,
  UsersController controller, {
  required String threadId,
  String? currentRole,
}) {
  return showDialog<bool>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.66),
    builder: (ctx) => _RoleDialog(controller: controller, threadId: threadId, currentRole: currentRole),
  );
}

class _RoleDialog extends StatefulWidget {
  final UsersController controller;
  final String threadId;
  final String? currentRole;

  const _RoleDialog({required this.controller, required this.threadId, this.currentRole});

  @override
  State<_RoleDialog> createState() => _RoleDialogState();
}

class _RoleDialogState extends State<_RoleDialog> {
  final _name = TextEditingController();
  final _detail = TextEditingController();
  final _cue = TextEditingController();
  bool _saving = false;

  @override
  void dispose() {
    _name.dispose();
    _detail.dispose();
    _cue.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    if (name.isEmpty) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('请填写角色名称')));
      return;
    }
    setState(() => _saving = true);
    final ok = await widget.controller.setThreadRole(widget.threadId, name, detail: _detail.text.trim(), cue: _cue.text.trim());
    if (!mounted) return;
    setState(() => _saving = false);
    if (ok) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    return GalaxyDialog(
      title: '分配会话角色',
      subtitle: '为会话 ${widget.threadId} 设置短时角色面具（核心价值与边界仍生效）',
      icon: Icons.theater_comedy_rounded,
      accent: GColors.pink,
      width: 520,
      actions: [
        GradientButton(label: '取消', onPressed: _saving ? null : () => Navigator.of(context).pop(false)),
        GradientButton(key: const Key('role_dialog_save'), label: _saving ? '保存中…' : '分配角色', primary: true, accent: GColors.pink, onPressed: _saving ? null : _save),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.currentRole != null && widget.currentRole!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: PillBadge('当前角色：${widget.currentRole}', color: GColors.pink, icon: Icons.theater_comedy_rounded),
            ),
          LabeledField(
            label: '角色名称',
            required: true,
            child: TextField(
              key: const Key('role_name_input'),
              controller: _name,
              autofocus: true,
              maxLength: 80,
              decoration: const InputDecoration(hintText: '例如：耐心的树洞 / 严格的项目教练', counterText: ''),
              style: const TextStyle(color: GColors.text, fontSize: 13.5),
            ),
          ),
          const SizedBox(height: 12),
          LabeledField(
            label: '角色说明',
            hint: '最多 300 字',
            child: TextField(
              controller: _detail,
              maxLength: 300,
              maxLines: 2,
              decoration: const InputDecoration(hintText: '这个角色如何说话、关注什么', counterText: ''),
              style: const TextStyle(color: GColors.text, fontSize: 12.5),
            ),
          ),
          const SizedBox(height: 12),
          LabeledField(
            label: '触发线索（可选）',
            hint: '最多 100 字',
            child: TextField(
              controller: _cue,
              maxLength: 100,
              decoration: const InputDecoration(hintText: '例如：当用户倾诉压力时', counterText: ''),
              style: const TextStyle(color: GColors.text, fontSize: 12.5),
            ),
          ),
        ],
      ),
    );
  }
}
