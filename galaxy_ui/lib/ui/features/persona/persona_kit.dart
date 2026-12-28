import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/features/memory/memory_kit.dart' show valueToText;

/// Persona editor metadata: 9 groups from /api/persona profile.groups.
/// Kept inside the persona feature directory; no core files are modified.

const Map<String, String> attachmentStyleLabels = {
  'secure': '安全型',
  'avoidant': '回避型',
  'anxious': '焦虑型',
  'disorganized': '混乱型',
  'mixed': '混合型',
};

const Map<String, String> defenseLabels = {
  'reaction_formation': '反向形成',
  'rationalization': '合理化',
  'projection': '投射',
  'displacement': '置换',
  'repression': '压抑',
};

const Map<String, String> defenseHints = {
  'reaction_formation': '以相反方式表达冲动',
  'rationalization': '为行为寻找合理解释',
  'projection': '把自身特质归到他人身上',
  'displacement': '把情绪转移到较安全对象',
  'repression': '把难以承受的内容压入无意识',
};

class PersonaFieldMeta {
  final String key;
  final String label;
  final String kind; // number | bipolar | style | readonly | multi
  final String? hint;

  const PersonaFieldMeta(
    this.key,
    this.label, {
    this.kind = 'number',
    this.hint,
  });
}

class PersonaGroupMeta {
  final String id;
  final String title;
  final String subtitle;
  final IconData icon;
  final Color accent;
  final List<PersonaFieldMeta> fields;

  const PersonaGroupMeta({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.accent,
    required this.fields,
  });
}

const List<PersonaGroupMeta> personaGroupMetas = [
  PersonaGroupMeta(
    id: 'attachment',
    title: '依恋模式',
    subtitle: 'Attachment · 亲密需求、信任与依恋风格',
    icon: Icons.favorite_border_rounded,
    accent: GColors.pink,
    fields: [
      PersonaFieldMeta('style', '依恋风格', kind: 'style'),
      PersonaFieldMeta('closeness_need', '亲密需求'),
      PersonaFieldMeta('abandonment_sensitivity', '遗弃敏感'),
      PersonaFieldMeta('trust_default', '默认信任'),
    ],
  ),
  PersonaGroupMeta(
    id: 'temperament',
    title: '气质底色',
    subtitle: 'Temperament · 唤醒、心境与恢复速度',
    icon: Icons.bolt_rounded,
    accent: GColors.amber,
    fields: [
      PersonaFieldMeta('mood', '心境', kind: 'bipolar', hint: '低落 ↔ 愉悦'),
      PersonaFieldMeta('arousal', '唤醒水平'),
      PersonaFieldMeta('impulse_control', '冲动控制'),
      PersonaFieldMeta('novelty_seeking', '新奇寻求'),
      PersonaFieldMeta('recovery_speed', '恢复速度'),
      PersonaFieldMeta('threat_sensitivity', '威胁敏感'),
    ],
  ),
  PersonaGroupMeta(
    id: 'social',
    title: '社会倾向',
    subtitle: 'Social · 温暖、支配、从众与道德情绪',
    icon: Icons.groups_rounded,
    accent: GColors.mint,
    fields: [
      PersonaFieldMeta('warmth', '温暖'),
      PersonaFieldMeta('dominance', '支配'),
      PersonaFieldMeta('conformity', '从众'),
      PersonaFieldMeta('shame', '羞耻'),
      PersonaFieldMeta('guilt', '内疚'),
    ],
  ),
  PersonaGroupMeta(
    id: 'cognitive',
    title: '认知风格',
    subtitle: 'Cognitive · 抽象、模糊容忍与反刍',
    icon: Icons.psychology_rounded,
    accent: GColors.cyan,
    fields: [
      PersonaFieldMeta('abstraction', '抽象思维'),
      PersonaFieldMeta('rumination', '反刍倾向'),
      PersonaFieldMeta('ambiguity_tolerance', '模糊容忍'),
      PersonaFieldMeta('source_confidence', '来源自信'),
    ],
  ),
  PersonaGroupMeta(
    id: 'expression',
    title: '表达风格',
    subtitle: 'Expression · 直接、幽默、话量与温度',
    icon: Icons.record_voice_over_rounded,
    accent: GColors.pink,
    fields: [
      PersonaFieldMeta('directness', '直接程度'),
      PersonaFieldMeta('verbosity', '话量'),
      PersonaFieldMeta('humor', '幽默'),
      PersonaFieldMeta('warmth', '温暖'),
      PersonaFieldMeta('profanity', '粗俗用语'),
    ],
  ),
  PersonaGroupMeta(
    id: 'drives',
    title: '核心驱动',
    subtitle: 'Drives · 九类长期动机强度',
    icon: Icons.local_fire_department_rounded,
    accent: GColors.coral,
    fields: [
      PersonaFieldMeta('care', '关怀'),
      PersonaFieldMeta('curiosity', '好奇'),
      PersonaFieldMeta('exploration', '探索'),
      PersonaFieldMeta('play', '玩心'),
      PersonaFieldMeta('rest', '休息'),
      PersonaFieldMeta('aggression', '攻击'),
      PersonaFieldMeta('dominance', '支配'),
      PersonaFieldMeta('touch', '触碰'),
      PersonaFieldMeta('sex', '性'),
    ],
  ),
  PersonaGroupMeta(
    id: 'defense',
    title: '防御机制',
    subtitle: 'Defense · 可用 / 偏好防御与僵化度',
    icon: Icons.shield_rounded,
    accent: GColors.violet,
    fields: [
      PersonaFieldMeta('available', '可用防御', kind: 'readonly'),
      PersonaFieldMeta('preferred', '偏好防御', kind: 'multi', hint: '可多选，最多 5 项'),
      PersonaFieldMeta('rigidity', '僵化程度'),
      PersonaFieldMeta('thresholds', '触发阈值', kind: 'readonly'),
    ],
  ),
  PersonaGroupMeta(
    id: 'plasticity',
    title: '可塑性',
    subtitle: 'Plasticity · 核心 / 气质 / 表达的更新速率',
    icon: Icons.auto_fix_high_rounded,
    accent: GColors.sky,
    fields: [
      PersonaFieldMeta('core', '核心可塑性'),
      PersonaFieldMeta('expression', '表达可塑性'),
      PersonaFieldMeta('temperament', '气质可塑性'),
    ],
  ),
];

PersonaGroupMeta? personaGroupMeta(String id) {
  for (final m in personaGroupMetas) {
    if (m.id == id) return m;
  }
  return null;
}

String personaFieldLabel(String group, String field) {
  final meta = personaGroupMeta(group);
  if (meta != null) {
    for (final f in meta.fields) {
      if (f.key == field) return f.label;
    }
  }
  switch (field) {
    case 'identity':
      return '核心身份';
    case 'values':
      return '价值';
    case 'boundaries':
      return '边界';
    default:
      return field;
  }
}

String personaGroupTitle(String group) {
  switch (group) {
    case 'core':
      return '核心自我';
    case 'all':
      return '全部';
    default:
      return personaGroupMeta(group)?.title ?? group;
  }
}

String personaFieldPath(String group, String field) =>
    '${personaGroupTitle(group)} · ${personaFieldLabel(group, field)}';

/// Formats persona values for proposal / history cards.
String formatPersonaValue(dynamic value, {int maxLen = 140}) {
  if (value == null) return '∅';
  if (value is num) {
    final d = value.toDouble();
    if (d == d.roundToDouble() && d.abs() >= 2) return d.toStringAsFixed(0);
    return d.toStringAsFixed(2);
  }
  if (value is List) {
    final parts = value
        .map((e) => e.toString())
        .where((e) => e.trim().isNotEmpty)
        .toList();
    if (parts.isEmpty) return '（空）';
    final s = parts.join(' / ');
    return s.length > maxLen ? '${s.substring(0, maxLen)}…' : s;
  }
  if (value is Map) {
    return valueToText(value, maxLen: maxLen);
  }
  final s = value.toString().trim();
  if (s.isEmpty) return '（空）';
  return s.length > maxLen ? '${s.substring(0, maxLen)}…' : s;
}

bool personaValuesEqual(dynamic a, dynamic b) {
  if (a is num && b is num) return (a.toDouble() - b.toDouble()).abs() < 1e-6;
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!personaValuesEqual(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final k in a.keys) {
      if (!b.containsKey(k) || !personaValuesEqual(a[k], b[k])) return false;
    }
    return true;
  }
  return a == b;
}

/// Small selectable pill used for attachment.style and defense.preferred.
class ChoicePill extends StatefulWidget {
  final String label;
  final String? subLabel;
  final bool selected;
  final Color color;
  final VoidCallback? onTap;
  final String? tooltip;

  const ChoicePill({
    super.key,
    required this.label,
    this.subLabel,
    required this.selected,
    required this.color,
    this.onTap,
    this.tooltip,
  });

  @override
  State<ChoicePill> createState() => _ChoicePillState();
}

class _ChoicePillState extends State<ChoicePill> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    Widget pill = MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 170),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            color: widget.selected
                ? widget.color.withValues(alpha: 0.18)
                : Colors.white.withValues(
                    alpha: _hover && enabled ? 0.08 : 0.035,
                  ),
            border: Border.all(
              color: widget.selected
                  ? widget.color.withValues(alpha: 0.7)
                  : Colors.white.withValues(
                      alpha: _hover && enabled ? 0.2 : 0.09,
                    ),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.selected) ...[
                Icon(Icons.check_rounded, size: 13, color: widget.color),
                const SizedBox(width: 4),
              ],
              Text(
                widget.label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: widget.selected
                      ? FontWeight.w700
                      : FontWeight.w500,
                  color: widget.selected ? GColors.text : GColors.textSoft,
                ),
              ),
              if (widget.subLabel != null) ...[
                const SizedBox(width: 5),
                Text(
                  widget.subLabel!,
                  style: TextStyle(
                    fontSize: 9.5,
                    color: widget.color.withValues(alpha: 0.85),
                    fontFamily: 'Consolas',
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
    if (widget.tooltip != null) {
      pill = Tooltip(message: widget.tooltip!, child: pill);
    }
    return pill;
  }
}
