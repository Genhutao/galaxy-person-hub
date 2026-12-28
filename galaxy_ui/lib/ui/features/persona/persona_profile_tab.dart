import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/dialogs.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';
import 'package:galaxy_ui/ui/features/memory/memory_kit.dart'
    show GhostIconButton;
import 'package:galaxy_ui/ui/features/persona/persona_kit.dart';

/// Persona portrait tab: core identity/values/boundaries + 8 numeric/special groups.
/// Numeric edits stay in a local draft until the user presses save (no optimistic writes).
class PersonaProfileTab extends StatefulWidget {
  final Map<String, dynamic> groups;
  final Future<void> Function() onChanged;

  const PersonaProfileTab({
    super.key,
    required this.groups,
    required this.onChanged,
  });

  @override
  State<PersonaProfileTab> createState() => _PersonaProfileTabState();
}

class _PersonaProfileTabState extends State<PersonaProfileTab> {
  late Map<String, Map<String, dynamic>> _original;
  late Map<String, Map<String, dynamic>> _draft;
  final Set<String> _saving = {};

  @override
  void initState() {
    super.initState();
    _resetFromGroups();
  }

  dynamic _cloneValue(dynamic v) {
    if (v is List) return v.map((e) => e.toString()).toList();
    if (v is Map) return Map<String, dynamic>.from(v);
    if (v is num) return v.toDouble();
    return v;
  }

  void _resetFromGroups() {
    _original = {};
    _draft = {};
    for (final meta in personaGroupMetas) {
      final g = asMap(widget.groups[meta.id]);
      final orig = <String, dynamic>{};
      final draft = <String, dynamic>{};
      for (final f in meta.fields) {
        if (!g.containsKey(f.key)) continue;
        orig[f.key] = _cloneValue(g[f.key]);
        draft[f.key] = _cloneValue(g[f.key]);
      }
      for (final entry in g.entries) {
        if (orig.containsKey(entry.key)) continue;
        orig[entry.key] = _cloneValue(entry.value);
        draft[entry.key] = _cloneValue(entry.value);
      }
      _original[meta.id] = orig;
      _draft[meta.id] = draft;
    }
  }

  bool _isDirty(String group, String field) {
    return !personaValuesEqual(_original[group]?[field], _draft[group]?[field]);
  }

  List<String> _dirtyFields(String group) {
    final keys = <String>[
      ...?_original[group]?.keys,
      ...?_draft[group]?.keys.where(
        (k) => !(_original[group]?.containsKey(k) ?? false),
      ),
    ];
    return keys.where((k) => _isDirty(group, k)).toList();
  }

  void _setDraft(String group, String field, dynamic value) {
    setState(() {
      _draft[group]![field] = value;
    });
  }

  void _resetGroup(String group) {
    final orig = _original[group] ?? const <String, dynamic>{};
    setState(() {
      final next = <String, dynamic>{};
      for (final e in orig.entries) {
        next[e.key] = _cloneValue(e.value);
      }
      _draft[group] = next;
    });
  }

  Future<void> _saveGroup(PersonaGroupMeta meta) async {
    if (_saving.contains(meta.id)) return;
    final fields = _dirtyFields(meta.id);
    if (fields.isEmpty) return;
    final app = AppScope.of(context, listen: false);
    setState(() => _saving.add(meta.id));
    var applied = 0;
    var proposed = 0;
    try {
      for (final field in fields) {
        final value = _draft[meta.id]![field];
        final res = await app.repo.updatePersona(
          group: meta.id,
          field: field,
          value: value,
          confirmed: true,
          reason: 'UI 手动调整',
        );
        if (!asBool(res['ok'], true)) {
          throw Exception(
            asStr(res['error'], '服务端拒绝 ${personaFieldLabel(meta.id, field)}'),
          );
        }
        if (asBool(res['needs_confirmation'], false)) {
          proposed++;
        } else {
          applied++;
        }
      }
      if (!mounted) return;
      if (proposed > 0) {
        app.toast(
          '${meta.title}：$applied 项已保存，$proposed 项转为待确认提案',
          kind: ToastKind.warning,
        );
      } else {
        app.toast('${meta.title}：已保存 $applied 项人格参数', kind: ToastKind.success);
      }
      await widget.onChanged();
    } catch (e) {
      if (!mounted) return;
      app.toast('保存「${meta.title}」失败：$e', kind: ToastKind.error);
      await widget.onChanged();
    } finally {
      if (mounted) {
        setState(() => _saving.remove(meta.id));
      }
    }
  }

  Future<void> _editCore(String field) async {
    final core = asMap(widget.groups['core']);
    final saved = await showDialog<bool>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.62),
      builder: (_) => _CoreEditDialog(field: field, current: core[field]),
    );
    if (!mounted || saved != true) return;
    await widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final core = asMap(widget.groups['core']);
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        final cols = w >= 980 ? 2 : 1;
        const gap = 12.0;
        final itemW = cols == 2 ? (w - gap) / 2 : w;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildCoreCard(core),
            const SizedBox(height: 16),
            Row(
              children: [
                const Icon(Icons.tune_rounded, size: 15, color: GColors.pink),
                const SizedBox(width: 6),
                const Text(
                  '可调人格维度',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: GColors.text,
                  ),
                ),
                const SizedBox(width: 7),
                PillBadge(
                  '${personaGroupMetas.length} 组',
                  color: GColors.pink,
                  dense: true,
                ),
                const Spacer(),
                const Flexible(
                  child: Text(
                    '拖动滑块后需点击卡片右上角「保存」',
                    textAlign: TextAlign.right,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: GColors.muted),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [
                for (final meta in personaGroupMetas)
                  SizedBox(width: itemW, child: _buildGroupCard(meta)),
              ],
            ),
            const SizedBox(height: 12),
            const Text(
              '数值与选项修改会先停留在本地草稿（卡片高亮并标记「未保存」），点击保存后逐项调用 POST /api/persona/update（confirmed=true）并重新加载真实返回；核心身份/价值/边界通过对话框编辑，立即生效并生成版本历史。',
              style: TextStyle(
                fontSize: 11,
                color: GColors.muted,
                height: 1.55,
              ),
            ),
          ],
        );
      },
    );
  }

  // ------------------------------------------------------------------ core
  Widget _buildCoreCard(Map<String, dynamic> core) {
    final identity = asStr(core['identity'], '—');
    final values = asStringList(core['values']);
    final boundaries = asStringList(core['boundaries']);
    return FeaturePanel(
      accent: GColors.pink,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            '核心自我',
            subtitle: 'Core · 身份 / 价值 / 边界（确认后立即生效，并写入版本历史）',
            icon: Icons.fingerprint_rounded,
            accent: GColors.pink,
            trailing: const PillBadge(
              '核心层',
              color: GColors.pink,
              icon: Icons.lock_outline_rounded,
              dense: true,
            ),
          ),
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(13),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(14),
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  GColors.pink.withValues(alpha: 0.14),
                  GColors.violet.withValues(alpha: 0.10),
                ],
              ),
              border: Border.all(color: GColors.pink.withValues(alpha: 0.26)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: GColors.pink.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: GColors.pink.withValues(alpha: 0.32),
                    ),
                  ),
                  child: const Icon(
                    Icons.badge_outlined,
                    size: 17,
                    color: GColors.pink,
                  ),
                ),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '身份 identity',
                        style: TextStyle(
                          fontSize: 10.5,
                          color: GColors.muted,
                          letterSpacing: 0.4,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        identity.isEmpty ? '—' : identity,
                        style: const TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w800,
                          color: GColors.text,
                          height: 1.3,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                _EditTextButton(
                  key: const Key('persona_edit_identity'),
                  label: '编辑',
                  accent: GColors.pink,
                  onTap: () => _editCore('identity'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _coreListBlock(
            label: '价值 values',
            hint: '长期珍视的原则与品质',
            items: values,
            accent: GColors.amber,
            editKey: const Key('persona_edit_values'),
            onEdit: () => _editCore('values'),
          ),
          const SizedBox(height: 12),
          _coreListBlock(
            label: '边界 boundaries',
            hint: '不可越过的行为底线',
            items: boundaries,
            accent: GColors.cyan,
            editKey: const Key('persona_edit_boundaries'),
            onEdit: () => _editCore('boundaries'),
          ),
        ],
      ),
    );
  }

  Widget _coreListBlock({
    required String label,
    required String hint,
    required List<String> items,
    required Color accent,
    required Key editKey,
    required VoidCallback onEdit,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              width: 3,
              height: 13,
              decoration: BoxDecoration(
                color: accent,
                borderRadius: BorderRadius.circular(3),
              ),
            ),
            const SizedBox(width: 7),
            Text(
              label,
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: GColors.text,
              ),
            ),
            const SizedBox(width: 7),
            Expanded(
              child: Text(
                hint,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11, color: GColors.muted),
              ),
            ),
            _EditTextButton(
              key: editKey,
              label: '编辑',
              accent: accent,
              onTap: onEdit,
            ),
          ],
        ),
        const SizedBox(height: 7),
        if (items.isEmpty)
          const Text(
            '尚未设置，点击「编辑」添加',
            style: TextStyle(fontSize: 11.5, color: GColors.muted),
          )
        else
          Wrap(
            spacing: 7,
            runSpacing: 7,
            children: [
              for (final v in items)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(color: accent.withValues(alpha: 0.28)),
                  ),
                  child: Text(
                    v,
                    style: TextStyle(
                      fontSize: 12,
                      color: accent,
                      fontWeight: FontWeight.w600,
                      height: 1.35,
                    ),
                  ),
                ),
            ],
          ),
      ],
    );
  }

  // ------------------------------------------------------------------ group card
  Widget _buildGroupCard(PersonaGroupMeta meta) {
    final dirtyFields = _dirtyFields(meta.id);
    final dirty = dirtyFields.isNotEmpty;
    final saving = _saving.contains(meta.id);
    return FeaturePanel(
      accent: meta.accent,
      selected: dirty,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            meta.title,
            subtitle: meta.subtitle,
            icon: meta.icon,
            accent: meta.accent,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (dirty) ...[
                  const PillBadge(
                    '未保存',
                    color: GColors.amber,
                    icon: Icons.edit_rounded,
                    dense: true,
                  ),
                  const SizedBox(width: 5),
                ],
                GhostIconButton(
                  key: Key('persona_reset_${meta.id}'),
                  icon: Icons.restart_alt_rounded,
                  tooltip: '还原未保存修改',
                  accent: meta.accent,
                  size: 30,
                  onTap: dirty && !saving ? () => _resetGroup(meta.id) : null,
                ),
                const SizedBox(width: 5),
                GradientButton(
                  key: Key('persona_save_${meta.id}'),
                  label: saving ? '保存中…' : (dirty ? '保存' : '已同步'),
                  icon: saving
                      ? null
                      : (dirty ? Icons.save_rounded : Icons.check_rounded),
                  primary: dirty,
                  accent: meta.accent,
                  compact: true,
                  onPressed: dirty && !saving ? () => _saveGroup(meta) : null,
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Container(height: 1, color: Colors.white.withValues(alpha: 0.06)),
          const SizedBox(height: 8),
          for (final f in meta.fields) _buildField(meta, f, saving),
          if (dirty) ...[
            const SizedBox(height: 2),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: GColors.amber.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(9),
                border: Border.all(
                  color: GColors.amber.withValues(alpha: 0.25),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(
                    Icons.info_outline_rounded,
                    size: 13,
                    color: GColors.amber,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '未保存 ${dirtyFields.length} 项：${dirtyFields.map((k) => personaFieldLabel(meta.id, k)).join('、')}',
                      style: const TextStyle(
                        fontSize: 10.5,
                        color: GColors.amber,
                        height: 1.4,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ] else ...[
            const SizedBox(height: 2),
            const Text(
              '与已保存配置一致',
              style: TextStyle(fontSize: 10, color: GColors.muted),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildField(PersonaGroupMeta meta, PersonaFieldMeta f, bool saving) {
    final value = _draft[meta.id]?[f.key];
    switch (f.kind) {
      case 'style':
        final current = asStr(value, 'secure');
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(
                    f.label,
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: GColors.textSoft,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    current,
                    style: TextStyle(
                      fontSize: 11,
                      color: meta.accent,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 7),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final entry in attachmentStyleLabels.entries)
                    ChoicePill(
                      key: Key('persona_style_${entry.key}'),
                      label: entry.value,
                      subLabel: entry.key,
                      selected: current == entry.key,
                      color: meta.accent,
                      onTap: saving
                          ? null
                          : () => _setDraft(meta.id, f.key, entry.key),
                    ),
                ],
              ),
            ],
          ),
        );
      case 'multi':
        final selected = asStringList(value);
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(
                    f.label,
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: GColors.textSoft,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      selected.isEmpty
                          ? '未选择 · 可多选，最多 5 项'
                          : '已选 ${selected.length} 项',
                      style: const TextStyle(
                        fontSize: 10.5,
                        color: GColors.muted,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 7),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final entry in defenseLabels.entries)
                    ChoicePill(
                      key: Key('persona_defense_${entry.key}'),
                      label: entry.value,
                      selected: selected.contains(entry.key),
                      color: meta.accent,
                      tooltip:
                          '${entry.key} · ${defenseHints[entry.key] ?? ''}',
                      onTap: saving
                          ? null
                          : () {
                              final next = List<String>.from(selected);
                              if (next.contains(entry.key)) {
                                next.remove(entry.key);
                              } else if (next.length < 5) {
                                next.add(entry.key);
                              }
                              _setDraft(meta.id, f.key, next);
                            },
                    ),
                ],
              ),
            ],
          ),
        );
      case 'readonly':
        if (f.key == 'available') {
          final available = asStringList(value);
          return Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      f.label,
                      style: const TextStyle(
                        fontSize: 12.5,
                        color: GColors.textSoft,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const SizedBox(width: 6),
                    const Text(
                      '只读 · 服务端能力集合',
                      style: TextStyle(fontSize: 10.5, color: GColors.muted),
                    ),
                  ],
                ),
                const SizedBox(height: 7),
                if (available.isEmpty)
                  const Text(
                    '暂无可用防御',
                    style: TextStyle(fontSize: 11.5, color: GColors.muted),
                  )
                else
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final d in available)
                        Tooltip(
                          message: defenseHints[d] ?? d,
                          child: PillBadge(
                            defenseLabels[d] ?? d,
                            color: GColors.violet,
                            icon: Icons.shield_outlined,
                            dense: true,
                          ),
                        ),
                    ],
                  ),
              ],
            ),
          );
        }
        final thresholds = asMap(value);
        return Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(
                    f.label,
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: GColors.textSoft,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(width: 6),
                  const Text(
                    '只读 · 触发阈值',
                    style: TextStyle(fontSize: 10.5, color: GColors.muted),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              if (thresholds.isEmpty)
                const Text(
                  '尚未配置触发阈值（沿用默认行为）',
                  style: TextStyle(fontSize: 11.5, color: GColors.muted),
                )
              else
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final e in thresholds.entries)
                      PillBadge(
                        '${defenseLabels[e.key] ?? e.key} · ${formatPersonaValue(e.value)}',
                        color: GColors.violet,
                        dense: true,
                      ),
                  ],
                ),
            ],
          ),
        );
      case 'bipolar':
        final v = asDouble(value).clamp(-1.0, 1.0);
        final positive = v >= 0;
        return Padding(
          padding: const EdgeInsets.only(bottom: 2),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(
                    f.label,
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: GColors.textSoft,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(width: 6),
                  if (f.hint != null)
                    Expanded(
                      child: Text(
                        f.hint!,
                        style: const TextStyle(
                          fontSize: 10,
                          color: GColors.muted,
                        ),
                      ),
                    )
                  else
                    const Spacer(),
                  Text(
                    '${positive ? '+' : ''}${v.toStringAsFixed(2)}',
                    style: TextStyle(
                      fontSize: 12,
                      color: positive ? meta.accent : GColors.coral,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  activeTrackColor: positive ? meta.accent : GColors.coral,
                  thumbColor: Colors.white,
                ),
                child: Slider(
                  key: Key('persona_slider_${meta.id}_${f.key}'),
                  min: -1,
                  max: 1,
                  divisions: 40,
                  value: v,
                  activeColor: positive ? meta.accent : GColors.coral,
                  onChanged: saving
                      ? null
                      : (nv) =>
                            _setDraft(meta.id, f.key, (nv * 100).round() / 100),
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(left: 12, right: 12, bottom: 4),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: const [
                    Text(
                      '低落 −1',
                      style: TextStyle(fontSize: 9.5, color: GColors.muted),
                    ),
                    Text(
                      '愉悦 +1',
                      style: TextStyle(fontSize: 9.5, color: GColors.muted),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      default:
        // Numeric 0..1 metric (plus generic fallback for unknown values).
        if (value is num) {
          return MetricSlider(
            key: Key('persona_slider_${meta.id}_${f.key}'),
            label: f.label,
            value: asDouble(value).clamp(0.0, 1.0),
            color: meta.accent,
            onChanged: saving ? null : (v) => _setDraft(meta.id, f.key, v),
          );
        }
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 96,
                child: Text(
                  f.label,
                  style: const TextStyle(
                    fontSize: 12.5,
                    color: GColors.textSoft,
                  ),
                ),
              ),
              Expanded(
                child: Text(
                  formatPersonaValue(value),
                  style: const TextStyle(fontSize: 12, color: GColors.textSoft),
                ),
              ),
            ],
          ),
        );
    }
  }
}

class _EditTextButton extends StatelessWidget {
  final String label;
  final Color accent;
  final VoidCallback onTap;

  const _EditTextButton({
    super.key,
    required this.label,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: accent.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: accent.withValues(alpha: 0.3)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.edit_rounded, size: 12, color: accent),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: accent,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Core field editor → POST /api/persona/update {group: core, confirmed: true}.
class _CoreEditDialog extends StatefulWidget {
  final String field;
  final dynamic current;

  const _CoreEditDialog({required this.field, required this.current});

  @override
  State<_CoreEditDialog> createState() => _CoreEditDialogState();
}

class _CoreEditDialogState extends State<_CoreEditDialog> {
  final TextEditingController _ctrl = TextEditingController();
  bool _saving = false;
  String? _error;

  bool get _isList => widget.field == 'values' || widget.field == 'boundaries';

  @override
  void initState() {
    super.initState();
    if (_isList) {
      _ctrl.text = asStringList(widget.current).join('\n');
    } else {
      _ctrl.text = asStr(widget.current);
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  String get _title {
    switch (widget.field) {
      case 'identity':
        return '编辑核心身份';
      case 'values':
        return '编辑价值清单';
      case 'boundaries':
        return '编辑边界清单';
      default:
        return '编辑核心自我';
    }
  }

  String get _label {
    switch (widget.field) {
      case 'identity':
        return '身份 identity';
      case 'values':
        return '价值 values';
      case 'boundaries':
        return '边界 boundaries';
      default:
        return widget.field;
    }
  }

  List<String> _parseList() {
    final raw = _ctrl.text;
    final lines = raw
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (lines.length == 1 &&
        (lines.first.contains('，') || lines.first.contains(','))) {
      return lines.first
          .split(RegExp(r'[,，]'))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
    }
    return lines;
  }

  Future<void> _submit() async {
    if (_saving) return;
    dynamic value;
    if (_isList) {
      value = _parseList();
      if ((value as List).isEmpty) {
        setState(() => _error = '请至少填写一项（每行一项）');
        return;
      }
    } else {
      final v = _ctrl.text.trim();
      if (v.isEmpty) {
        setState(() => _error = '核心身份不能为空');
        return;
      }
      value = v;
    }
    final app = AppScope.of(context, listen: false);
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final res = await app.repo.updatePersona(
        group: 'core',
        field: widget.field,
        value: value,
        confirmed: true,
        reason: 'UI 手动调整',
      );
      if (!mounted) return;
      if (!asBool(res['ok'], true)) {
        final msg = asStr(res['error'], '服务端拒绝了本次修改');
        setState(() {
          _saving = false;
          _error = msg;
        });
        app.toast('保存核心自我失败：$msg', kind: ToastKind.error);
        return;
      }
      if (asBool(res['needs_confirmation'], false)) {
        app.toast('核心变更已转为待确认提案，请到「提案与角色」中处理', kind: ToastKind.warning);
      } else {
        final ver = asInt(res['version'], 0);
        app.toast(
          '$_label 已更新${ver > 0 ? '（v$ver）' : ''}',
          kind: ToastKind.success,
        );
      }
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = e.toString();
      });
      app.toast('保存核心自我失败：$e', kind: ToastKind.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isIdentity = widget.field == 'identity';
    return GalaxyDialog(
      title: _title,
      subtitle: _isList ? '每行一项；保存后立即生效并写入人格版本历史' : '保存后立即生效并写入人格版本历史',
      icon: Icons.fingerprint_rounded,
      accent: GColors.pink,
      width: 560,
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          style: TextButton.styleFrom(foregroundColor: GColors.textSoft),
          child: const Text('取消'),
        ),
        GradientButton(
          key: const Key('persona_core_save'),
          label: _saving ? '保存中…' : '保存核心字段',
          icon: _saving ? null : Icons.save_rounded,
          primary: true,
          accent: GColors.pink,
          onPressed: _saving ? null : _submit,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LabeledField(
            label: _label,
            required: true,
            hint: isIdentity
                ? '≤80 字符；这会成为 Galaxy 的核心身份'
                : '每行一项，最多 24 项；每项 ≤80 字符',
            child: TextField(
              key: const Key('persona_core_field'),
              controller: _ctrl,
              autofocus: true,
              maxLines: isIdentity ? 2 : 8,
              minLines: isIdentity ? 1 : 5,
              style: TextStyle(
                color: GColors.text,
                fontSize: 13.5,
                height: 1.55,
                fontFamily: isIdentity ? null : 'Consolas',
              ),
              decoration: InputDecoration(
                hintText: isIdentity
                    ? '例如：Galaxy v0.1'
                    : '每行一项，例如：\n谨慎\n务实\n有温度',
              ),
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
            ),
          ),
          const SizedBox(height: 8),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: GColors.pink.withValues(alpha: 0.07),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: GColors.pink.withValues(alpha: 0.22)),
            ),
            child: const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.info_outline_rounded, size: 14, color: GColors.pink),
                SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '核心字段属于人格最高层：保存会直接应用并生成新版本；如需试用提案流程，可在「提案与角色」中由系统或手动提案产生待确认项。',
                    style: TextStyle(
                      fontSize: 11,
                      color: GColors.textSoft,
                      height: 1.5,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
              decoration: BoxDecoration(
                color: GColors.coral.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: GColors.coral.withValues(alpha: 0.35),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(
                    Icons.error_outline_rounded,
                    size: 15,
                    color: GColors.coral,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      _error!,
                      style: const TextStyle(
                        fontSize: 12,
                        color: GColors.coral,
                        height: 1.45,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}
