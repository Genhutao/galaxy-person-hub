import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/domain/models/galaxy_snapshots.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';
import 'package:galaxy_ui/ui/features/memory/memory_kit.dart'
    show fmtDateTime, statusColor, statusLabel, valueToText;

/// Mind / emotion / vision state: live controls + real-time readback.
class PersonaMindTab extends StatefulWidget {
  final MindSnapshot mind;
  final Map<String, dynamic> rawMind;
  final List<Map<String, dynamic>> hourly;
  final Future<void> Function() onChanged;

  const PersonaMindTab({
    super.key,
    required this.mind,
    required this.rawMind,
    required this.hourly,
    required this.onChanged,
  });

  @override
  State<PersonaMindTab> createState() => _PersonaMindTabState();
}

const List<String> _mindStateKeys = [
  'energy',
  'focus',
  'visual_clarity',
  'irritability',
  'intoxication',
];

class _PersonaMindTabState extends State<PersonaMindTab> {
  final Map<String, double> _orig = {};
  final Map<String, double> _draft = {};
  bool _origBlur = false;
  bool _blur = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final st = widget.mind.state;
    final defaults = <String, double>{
      'energy': 70,
      'focus': 65,
      'visual_clarity': 85,
      'irritability': 20,
      'intoxication': 0,
    };
    for (final k in _mindStateKeys) {
      final v = asDouble(st[k], defaults[k] ?? 0).clamp(0.0, 100.0);
      _orig[k] = v;
      _draft[k] = v;
    }
    _origBlur = asBool(widget.mind.vision['blur'], asBool(st['vision_blur']));
    _blur = _origBlur;
  }

  bool _dirtyValue(String key) =>
      ((_draft[key] ?? 0) - (_orig[key] ?? 0)).abs() > 0.01;

  List<String> get _dirtyKeys => [
    ..._mindStateKeys.where(_dirtyValue),
    if (_blur != _origBlur) 'vision_blur',
  ];

  bool get _dirty => _dirtyKeys.isNotEmpty;

  void _reset() {
    setState(() {
      for (final k in _mindStateKeys) {
        _draft[k] = _orig[k] ?? 0;
      }
      _blur = _origBlur;
    });
  }

  Future<void> _save() async {
    if (_saving || !_dirty) return;
    final app = AppScope.of(context, listen: false);
    setState(() => _saving = true);
    final fields = <String, dynamic>{
      for (final k in _mindStateKeys) k: _draft[k],
      'vision_blur': _blur,
      'reason': 'UI 手动调整',
    };
    try {
      await app.repo.setMind(fields);
      if (!mounted) return;
      app.toast('心智状态已保存', kind: ToastKind.success);
      await widget.onChanged();
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      app.toast('保存心智状态失败：$e', kind: ToastKind.error);
    }
  }

  String _expressionText() {
    final e = widget.rawMind['expression'];
    if (e is String) return e.trim();
    if (e is Map) {
      final m = asMap(e);
      for (final k in ['text', 'summary', 'style', 'tone']) {
        final s = asStr(m[k]).trim();
        if (s.isNotEmpty) return s;
      }
      return valueToText(m, maxLen: 300);
    }
    return '';
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 1000;
        final control = _buildControlPanel();
        final statePanel = _buildStatePanel();
        final hourly = _buildHourlyPanel();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (wide)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(flex: 6, child: control),
                  const SizedBox(width: 14),
                  Expanded(flex: 5, child: statePanel),
                ],
              )
            else ...[
              control,
              const SizedBox(height: 14),
              statePanel,
            ],
            const SizedBox(height: 14),
            hourly,
          ],
        );
      },
    );
  }

  // ------------------------------------------------------------------ controls
  Widget _buildControlPanel() {
    final dirtyKeys = _dirtyKeys;
    final energy = _draft['energy'] ?? 0;
    final energyWord = energy >= 72
        ? '精力充足'
        : (energy >= 42 ? '平稳可用' : (energy >= 20 ? '偏低，需要休息' : '接近耗尽'));
    final energyColor = energy >= 72
        ? GColors.mint
        : (energy >= 42
              ? GColors.cyan
              : (energy >= 20 ? GColors.amber : GColors.coral));

    return FeaturePanel(
      accent: GColors.amber,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            '心智调节',
            subtitle: 'Mind State · 0–100，手动调整后保存 · 仅影响空间轴配额 / 表达 / 视野表现',
            icon: Icons.tune_rounded,
            accent: GColors.amber,
            trailing: _dirty
                ? const PillBadge(
                    '未保存',
                    color: GColors.amber,
                    icon: Icons.edit_rounded,
                    dense: true,
                  )
                : const PillBadge(
                    '已同步',
                    color: GColors.mint,
                    icon: Icons.check_circle_outline_rounded,
                    dense: true,
                  ),
          ),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              _EnergyRing(value: energy, color: energyColor),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          '情绪能量',
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: GColors.text,
                          ),
                        ),
                        const SizedBox(width: 6),
                        PillBadge(energyWord, color: energyColor, dense: true),
                      ],
                    ),
                    const SizedBox(height: 4),
                    const Text(
                      '能量是整体可用精力的综合读数；保存后会影响带宽与空间轴配额。',
                      style: TextStyle(
                        fontSize: 10.5,
                        color: GColors.muted,
                        height: 1.45,
                      ),
                    ),
                    const SizedBox(height: 10),
                    _MindBar(
                      label: '专注',
                      value: _draft['focus'] ?? 0,
                      color: GColors.cyan,
                    ),
                    _MindBar(
                      label: '视觉清晰',
                      value: _draft['visual_clarity'] ?? 0,
                      color: GColors.sky,
                    ),
                    _MindBar(
                      label: '烦躁',
                      value: _draft['irritability'] ?? 0,
                      color: GColors.coral,
                    ),
                    _MindBar(
                      label: '醉意',
                      value: _draft['intoxication'] ?? 0,
                      color: GColors.violet,
                      last: true,
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(height: 1, color: Colors.white.withValues(alpha: 0.07)),
          const SizedBox(height: 10),
          _MindSlider(
            sliderKey: const Key('mind_energy_slider'),
            icon: Icons.battery_charging_full_rounded,
            label: '能量 energy',
            hint: '整体可用精力；偏低时表达更短、带宽更低',
            value: _draft['energy'] ?? 0,
            color: GColors.amber,
            onChanged: _saving
                ? null
                : (v) => setState(() => _draft['energy'] = v),
          ),
          _MindSlider(
            sliderKey: const Key('mind_focus_slider'),
            icon: Icons.center_focus_strong_rounded,
            label: '专注 focus',
            hint: '维持注意与回应的能力',
            value: _draft['focus'] ?? 0,
            color: GColors.cyan,
            onChanged: _saving
                ? null
                : (v) => setState(() => _draft['focus'] = v),
          ),
          _MindSlider(
            sliderKey: const Key('mind_visual_clarity_slider'),
            icon: Icons.visibility_rounded,
            label: '视觉清晰 visual_clarity',
            hint: '低于清晰阈值时视野开始模糊（vision_blur 可手动开关）',
            value: _draft['visual_clarity'] ?? 0,
            color: GColors.sky,
            onChanged: _saving
                ? null
                : (v) => setState(() => _draft['visual_clarity'] = v),
          ),
          _MindSlider(
            sliderKey: const Key('mind_irritability_slider'),
            icon: Icons.bolt_rounded,
            label: '烦躁 irritability',
            hint: '易怒与不耐烦倾向；越高表达越短促',
            value: _draft['irritability'] ?? 0,
            color: GColors.coral,
            onChanged: _saving
                ? null
                : (v) => setState(() => _draft['irritability'] = v),
          ),
          _MindSlider(
            sliderKey: const Key('mind_intoxication_slider'),
            icon: Icons.local_bar_rounded,
            label: '醉意 intoxication',
            hint: '迟钝与失控感；高于醉意阈值会影响清晰判断',
            value: _draft['intoxication'] ?? 0,
            color: GColors.violet,
            onChanged: _saving
                ? null
                : (v) => setState(() => _draft['intoxication'] = v),
          ),
          const SizedBox(height: 2),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.028),
              borderRadius: BorderRadius.circular(11),
              border: Border.all(color: Colors.white.withValues(alpha: 0.07)),
            ),
            child: Row(
              children: [
                Icon(
                  _blur
                      ? Icons.visibility_off_rounded
                      : Icons.visibility_rounded,
                  size: 16,
                  color: _blur ? GColors.coral : GColors.mint,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '视野模糊 vision_blur',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: GColors.text,
                        ),
                      ),
                      Text(
                        _blur == _origBlur
                            ? (_blur
                                  ? '当前已保存状态：视野模糊（blur_level 2）'
                                  : '当前已保存状态：视野清晰')
                            : '草稿修改：保存后切换为${_blur ? '视野模糊' : '视野清晰'}',
                        style: TextStyle(
                          fontSize: 10.5,
                          color: _blur == _origBlur
                              ? GColors.muted
                              : GColors.amber,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Switch(
                  key: const Key('mind_vision_blur_switch'),
                  value: _blur,
                  onChanged: _saving ? null : (v) => setState(() => _blur = v),
                  thumbColor: WidgetStateProperty.resolveWith(
                    (states) => states.contains(WidgetState.selected)
                        ? const Color(0xFF041220)
                        : GColors.muted,
                  ),
                  trackColor: WidgetStateProperty.resolveWith(
                    (states) => states.contains(WidgetState.selected)
                        ? GColors.cyan
                        : Colors.white.withValues(alpha: 0.12),
                  ),
                  trackOutlineColor: WidgetStateProperty.all(
                    Colors.white.withValues(alpha: 0.10),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Text(
                  _dirty
                      ? '有 ${dirtyKeys.length} 项未保存：${dirtyKeys.map(_mindFieldLabel).join('、')}'
                      : '与已保存状态一致',
                  style: TextStyle(
                    fontSize: 11,
                    color: _dirty ? GColors.amber : GColors.muted,
                    height: 1.4,
                  ),
                ),
              ),
              if (_dirty) ...[
                const SizedBox(width: 8),
                GradientButton(
                  key: const Key('mind_reset'),
                  label: '还原',
                  icon: Icons.restart_alt_rounded,
                  accent: GColors.muted,
                  compact: true,
                  onPressed: _saving ? null : _reset,
                ),
                const SizedBox(width: 7),
              ],
              GradientButton(
                key: const Key('mind_save'),
                label: _saving ? '保存中…' : '保存心智状态',
                icon: _saving ? null : Icons.save_rounded,
                primary: _dirty,
                accent: GColors.cyan,
                compact: true,
                onPressed: _dirty && !_saving ? _save : null,
              ),
            ],
          ),
        ],
      ),
    );
  }

  String _mindFieldLabel(String key) {
    switch (key) {
      case 'energy':
        return '能量';
      case 'focus':
        return '专注';
      case 'visual_clarity':
        return '视觉清晰';
      case 'irritability':
        return '烦躁';
      case 'intoxication':
        return '醉意';
      case 'vision_blur':
        return '视野模糊';
      default:
        return key;
    }
  }

  // ------------------------------------------------------------------ readback
  Widget _buildStatePanel() {
    final labels = widget.mind.labels;
    final expression = _expressionText();
    final vision = widget.mind.vision;
    final blur = asBool(vision['blur']);
    final blurLevel = asInt(vision['blur_level']);
    final cause = asStr(vision['cause']);
    final thresholds = widget.mind.thresholds;
    final worldNow = widget.mind.worldNow.isNotEmpty
        ? widget.mind.worldNow
        : asStr(widget.rawMind['world_now']);
    final bandwidthRaw = widget.mind.bandwidth;
    final bandwidth = bandwidthRaw is num
        ? bandwidthRaw.toDouble()
        : asDouble(bandwidthRaw);
    final safety = widget.mind.safetyNote.isNotEmpty
        ? widget.mind.safetyNote
        : asStr(
            widget.rawMind['safety_note'],
            '精神状态只影响空间轴配额/表达/视野表现，不修改 L1–L4/KB/L4 core；安全与事实底线不降级。',
          );
    final day = asStr(widget.rawMind['day']);
    final tacitLow = asInt(widget.rawMind['tacit_limit_low']);
    final tacitHigh = asInt(widget.rawMind['tacit_limit_high']);

    String causeLabel(String c) {
      switch (c) {
        case 'alcohol_or_fatigue':
          return '酒精或疲劳';
        case '':
          return '—';
        default:
          return c;
      }
    }

    return FeaturePanel(
      accent: GColors.violet,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            '情绪与表达',
            subtitle: 'Labels · Expression · Vision · Thresholds',
            icon: Icons.mood_rounded,
            accent: GColors.violet,
            trailing: PillBadge(
              widget.mind.enabled ? '心智引擎启用' : '心智引擎关闭',
              color: widget.mind.enabled ? GColors.mint : GColors.muted,
              icon: Icons.memory_rounded,
              dense: true,
            ),
          ),
          const SizedBox(height: 11),
          const _MiniLabel('当前情绪标签 labels'),
          const SizedBox(height: 6),
          if (labels.isEmpty)
            const Text(
              '当前没有情绪标签',
              style: TextStyle(fontSize: 11.5, color: GColors.muted),
            )
          else
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final l in labels)
                  PillBadge(
                    l,
                    color: GColors.amber,
                    icon: Icons.auto_awesome_rounded,
                    dense: true,
                  ),
              ],
            ),
          const SizedBox(height: 11),
          const _MiniLabel('表达倾向 expression'),
          const SizedBox(height: 6),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(11),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  GColors.violet.withValues(alpha: 0.12),
                  Colors.white.withValues(alpha: 0.02),
                ],
              ),
              border: Border.all(color: GColors.violet.withValues(alpha: 0.22)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.format_quote_rounded,
                    size: 15,
                    color: GColors.violet,
                  ),
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    expression.isEmpty ? '服务端未返回表达倾向文案' : expression,
                    style: const TextStyle(
                      fontSize: 12,
                      color: GColors.textSoft,
                      height: 1.6,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 11),
          const _MiniLabel('视野状态 vision'),
          const SizedBox(height: 6),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(11),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              color: (blur ? GColors.coral : GColors.mint).withValues(
                alpha: 0.07,
              ),
              border: Border.all(
                color: (blur ? GColors.coral : GColors.mint).withValues(
                  alpha: 0.25,
                ),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 7,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          blur
                              ? Icons.visibility_off_rounded
                              : Icons.visibility_rounded,
                          size: 17,
                          color: blur ? GColors.coral : GColors.mint,
                        ),
                        const SizedBox(width: 7),
                        Text(
                          blur ? '视野模糊' : '视野清晰',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: blur ? GColors.coral : GColors.mint,
                          ),
                        ),
                      ],
                    ),
                    PillBadge(
                      'blur_level $blurLevel',
                      color: blur ? GColors.coral : GColors.mint,
                      dense: true,
                    ),
                    if (blur)
                      PillBadge(
                        '原因 · ${causeLabel(cause)}',
                        color: GColors.amber,
                        dense: true,
                      ),
                  ],
                ),
                if (blur && cause.isEmpty)
                  const Padding(
                    padding: EdgeInsets.only(top: 5),
                    child: Text(
                      '未报告具体原因（可能为手动开启或累计疲劳）',
                      style: TextStyle(fontSize: 10.5, color: GColors.muted),
                    ),
                  ),
                if (_blur != _origBlur)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      _blur ? '草稿已开启视野模糊，保存后生效。' : '草稿已关闭视野模糊，保存后恢复清晰。',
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
          const SizedBox(height: 9),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _ThresholdChip('清晰阈值', thresholds['clear_clarity'], GColors.mint),
              _ThresholdChip(
                '醉意阈值',
                thresholds['clear_intoxication'],
                GColors.amber,
              ),
              _ThresholdChip(
                '模糊·清晰',
                thresholds['vision_blur_clarity'],
                GColors.sky,
              ),
              _ThresholdChip(
                '模糊·醉意',
                thresholds['vision_blur_intoxication'],
                GColors.coral,
              ),
              _ThresholdChip(
                '视野 TTL',
                thresholds['vision_ttl_minutes'],
                GColors.violet,
                unit: ' 分',
              ),
            ],
          ),
          const SizedBox(height: 11),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (day.isNotEmpty) _InfoText('日期', day),
              if (worldNow.isNotEmpty) _InfoText('世界时间', worldNow),
              if (bandwidthRaw != null)
                _InfoText('带宽', '${(bandwidth * 100).round()}%'),
              if (tacitHigh > 0) _InfoText('隐性上限', '$tacitLow–$tacitHigh'),
            ],
          ),
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(11),
              color: Colors.white.withValues(alpha: 0.03),
              border: Border.all(color: GColors.cyan.withValues(alpha: 0.16)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.shield_outlined,
                    size: 14,
                    color: GColors.cyan,
                  ),
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '安全边界 safety_note',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: GColors.cyan,
                          letterSpacing: 0.3,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        safety,
                        style: const TextStyle(
                          fontSize: 11,
                          color: GColors.muted,
                          height: 1.55,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          const Text(
            '保存接口：POST /api/maintenance/mind/set，仅提交 energy / focus / visual_clarity / irritability / intoxication（0–100）与 vision_blur；保存后会重新读取 /api/mind 与 /api/mind/hourly。',
            style: TextStyle(fontSize: 10.5, color: GColors.muted, height: 1.5),
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ hourly
  Widget _buildHourlyPanel() {
    final items = widget.hourly;
    return FeaturePanel(
      accent: GColors.cyan,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            '小时审查',
            subtitle: 'Hourly Reviews · 最近 ${items.length} 条状态汇总、规则调整与代理修正',
            icon: Icons.schedule_rounded,
            accent: GColors.cyan,
            trailing: PillBadge(
              '${items.length} 条',
              color: GColors.cyan,
              dense: true,
            ),
          ),
          const SizedBox(height: 10),
          if (items.isEmpty)
            const EmptyStateView(
              icon: Icons.schedule_outlined,
              title: '暂无小时审查记录',
              hint: '心智引擎按小时汇总状态变化与规则/代理调整；当对话与事件累积后才会出现记录，当前为空属正常。',
              accent: GColors.cyan,
            )
          else
            for (var i = 0; i < items.length; i++) ...[
              if (i > 0) const SizedBox(height: 8),
              _HourlyTile(item: items[i]),
            ],
        ],
      ),
    );
  }
}

class _HourlyTile extends StatelessWidget {
  final Map<String, dynamic> item;

  const _HourlyTile({required this.item});

  @override
  Widget build(BuildContext context) {
    final date = asStr(item['world_date']);
    final hour = item['hour'];
    final status = asStr(item['status'], 'done');
    final decision = asStr(item['manager_decision']);
    final result = asMap(item['result']);
    final ruleDeltas = asMap(item['rule_deltas']);
    final agentDeltas = asMap(item['agent_deltas']);
    final error = asStr(item['error']);
    final created = fmtDateTime(item['created_at']);
    final attempts = asInt(item['attempts'], 1);

    String summary = '';
    for (final k in ['summary', 'note', 'reason', 'text', 'description']) {
      final s = asStr(result[k]).trim();
      if (s.isNotEmpty) {
        summary = s;
        break;
      }
    }
    if (summary.isEmpty && result.isNotEmpty) {
      summary = valueToText(result, maxLen: 220);
    }
    final deltas = <String>[];
    for (final e in ruleDeltas.entries) {
      deltas.add('规则 ${e.key} ${_signed(e.value)}');
    }
    for (final e in agentDeltas.entries) {
      deltas.add('代理 ${e.key} ${_signed(e.value)}');
    }

    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.03),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: GColors.cyan.withValues(alpha: 0.15)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 5,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              PillBadge(
                '$date · ${hour ?? '—'} 时',
                color: GColors.cyan,
                icon: Icons.schedule_rounded,
                dense: true,
              ),
              PillBadge(
                statusLabel(status),
                color: statusColor(status),
                dense: true,
              ),
              if (decision.isNotEmpty)
                PillBadge('裁决 · $decision', color: GColors.violet, dense: true),
              if (attempts > 1)
                PillBadge('尝试 $attempts 次', color: GColors.amber, dense: true),
            ],
          ),
          if (summary.isNotEmpty) ...[
            const SizedBox(height: 7),
            Text(
              summary,
              style: const TextStyle(
                fontSize: 12,
                color: GColors.textSoft,
                height: 1.55,
              ),
            ),
          ],
          if (deltas.isNotEmpty) ...[
            const SizedBox(height: 7),
            Wrap(
              spacing: 5,
              runSpacing: 5,
              children: [
                for (final d in deltas)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: GColors.cyan.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(
                        color: GColors.cyan.withValues(alpha: 0.2),
                      ),
                    ),
                    child: Text(
                      d,
                      style: const TextStyle(fontSize: 10, color: GColors.cyan),
                    ),
                  ),
              ],
            ),
          ],
          if (error.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              '错误：$error',
              style: const TextStyle(
                fontSize: 11,
                color: GColors.coral,
                height: 1.45,
              ),
            ),
          ],
          const SizedBox(height: 7),
          Wrap(
            spacing: 8,
            children: [
              Text(
                '记录 $created',
                style: const TextStyle(fontSize: 10, color: GColors.muted),
              ),
              if (asStr(item['id']).isNotEmpty)
                Text(
                  'ID ${asStr(item['id'])}',
                  style: const TextStyle(
                    fontSize: 10,
                    color: GColors.muted,
                    fontFamily: 'Consolas',
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  String _signed(dynamic v) {
    if (v is num) {
      return '${v >= 0 ? '+' : ''}${v.toStringAsFixed(v is int ? 0 : 2)}';
    }
    return v.toString();
  }
}

class _EnergyRing extends StatelessWidget {
  final double value;
  final Color color;

  const _EnergyRing({required this.value, required this.color});

  @override
  Widget build(BuildContext context) {
    final clamped = value.clamp(0.0, 100.0).toDouble();
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: clamped / 100),
      duration: const Duration(milliseconds: 750),
      curve: Curves.easeOutCubic,
      builder: (context, t, _) {
        return SizedBox(
          width: 134,
          height: 134,
          child: Stack(
            alignment: Alignment.center,
            children: [
              CustomPaint(
                size: const Size(134, 134),
                painter: _EnergyRingPainter(progress: t),
              ),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '${clamped.round()}',
                    style: const TextStyle(
                      fontSize: 34,
                      fontWeight: FontWeight.w800,
                      color: GColors.text,
                      height: 1.05,
                    ),
                  ),
                  const SizedBox(height: 1),
                  const Text(
                    '能量 ENERGY',
                    style: TextStyle(
                      fontSize: 9,
                      color: GColors.muted,
                      letterSpacing: 1.1,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '0–100',
                    style: TextStyle(
                      fontSize: 9,
                      color: color.withValues(alpha: 0.85),
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

class _EnergyRingPainter extends CustomPainter {
  final double progress;

  const _EnergyRingPainter({required this.progress});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) / 2 - 11;
    final track = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 9
      ..color = Colors.white.withValues(alpha: 0.07);
    canvas.drawCircle(center, radius, track);

    // Subtle outer tick marks.
    final tick = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.round
      ..color = Colors.white.withValues(alpha: 0.16);
    for (var i = 0; i < 48; i++) {
      final a = math.pi * 2 * i / 48 - math.pi / 2;
      final r1 = radius + 7;
      final r2 = radius + (i % 4 == 0 ? 11 : 9);
      canvas.drawLine(
        center + Offset(math.cos(a) * r1, math.sin(a) * r1),
        center + Offset(math.cos(a) * r2, math.sin(a) * r2),
        tick,
      );
    }

    final p = progress.clamp(0.0, 1.0);
    if (p <= 0.001) return;
    final rect = Rect.fromCircle(center: center, radius: radius);
    final shader = const SweepGradient(
      startAngle: -math.pi / 2,
      endAngle: math.pi * 1.5,
      colors: [
        GColors.cyan,
        GColors.violet,
        GColors.pink,
        GColors.amber,
        GColors.cyan,
      ],
    ).createShader(rect);
    final glow = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 14
      ..strokeCap = StrokeCap.round
      ..color = GColors.cyan.withValues(alpha: 0.20)
      ..maskFilter = const ui.MaskFilter.blur(ui.BlurStyle.normal, 9);
    final arc = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 9
      ..strokeCap = StrokeCap.round
      ..shader = shader;
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(-math.pi / 2);
    canvas.translate(-center.dx, -center.dy);
    final sweep = math.pi * 2 * p;
    canvas.drawArc(rect, 0, sweep, false, glow);
    canvas.drawArc(rect, 0, sweep, false, arc);
    canvas.restore();

    canvas.drawCircle(
      center,
      radius - 13,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = Colors.white.withValues(alpha: 0.06),
    );
  }

  @override
  bool shouldRepaint(covariant _EnergyRingPainter oldDelegate) =>
      oldDelegate.progress != progress;
}

class _MindBar extends StatelessWidget {
  final String label;
  final double value;
  final Color color;
  final bool last;

  const _MindBar({
    required this.label,
    required this.value,
    required this.color,
    this.last = false,
  });

  @override
  Widget build(BuildContext context) {
    final v = value.clamp(0.0, 100.0).toDouble();
    return Padding(
      padding: EdgeInsets.only(bottom: last ? 0 : 7),
      child: Row(
        children: [
          SizedBox(
            width: 52,
            child: Text(
              label,
              style: const TextStyle(fontSize: 11, color: GColors.textSoft),
            ),
          ),
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(5),
              child: SizedBox(
                height: 7,
                child: Stack(
                  children: [
                    Container(color: Colors.white.withValues(alpha: 0.07)),
                    TweenAnimationBuilder<double>(
                      tween: Tween<double>(begin: 0, end: v / 100),
                      duration: const Duration(milliseconds: 550),
                      curve: Curves.easeOutCubic,
                      builder: (context, t, _) {
                        return FractionallySizedBox(
                          widthFactor: t.clamp(0.0, 1.0),
                          child: Container(
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(5),
                              gradient: LinearGradient(
                                colors: [color.withValues(alpha: 0.45), color],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          SizedBox(
            width: 26,
            child: Text(
              '${v.round()}',
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: color,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MindSlider extends StatelessWidget {
  final Key sliderKey;
  final IconData icon;
  final String label;
  final String hint;
  final double value;
  final Color color;
  final ValueChanged<double>? onChanged;

  const _MindSlider({
    required this.sliderKey,
    required this.icon,
    required this.label,
    required this.hint,
    required this.value,
    required this.color,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final v = value.clamp(0.0, 100.0).toDouble();
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.025),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white.withValues(alpha: 0.06)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 14, color: color),
              const SizedBox(width: 6),
              Text(
                label,
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: GColors.text,
                ),
              ),
              const Spacer(),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(7),
                  border: Border.all(color: color.withValues(alpha: 0.28)),
                ),
                child: Text(
                  '${v.round()}',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                    color: color,
                    fontFamily: 'Consolas',
                  ),
                ),
              ),
            ],
          ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              activeTrackColor: color,
              inactiveTrackColor: Colors.white.withValues(alpha: 0.08),
              thumbColor: Colors.white,
              overlayColor: color.withValues(alpha: 0.16),
              trackHeight: 4,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6.5),
            ),
            child: Slider(
              key: sliderKey,
              value: v,
              min: 0,
              max: 100,
              divisions: 100,
              activeColor: color,
              onChanged: onChanged == null
                  ? null
                  : (nv) => onChanged!(nv.roundToDouble()),
            ),
          ),
          Text(
            hint,
            style: const TextStyle(
              fontSize: 10,
              color: GColors.muted,
              height: 1.35,
            ),
          ),
        ],
      ),
    );
  }
}

class _MiniLabel extends StatelessWidget {
  final String text;

  const _MiniLabel(this.text);

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Container(
          width: 3,
          height: 11,
          decoration: BoxDecoration(
            color: GColors.violet,
            borderRadius: BorderRadius.circular(3),
          ),
        ),
        const SizedBox(width: 6),
        Text(
          text,
          style: const TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            color: GColors.textSoft,
            letterSpacing: 0.2,
          ),
        ),
      ],
    );
  }
}

class _ThresholdChip extends StatelessWidget {
  final String label;
  final dynamic value;
  final Color color;
  final String unit;

  const _ThresholdChip(this.label, this.value, this.color, {this.unit = ''});

  @override
  Widget build(BuildContext context) {
    if (value == null) return const SizedBox.shrink();
    final v = value is num
        ? (value as num).toStringAsFixed(0)
        : value.toString();
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.22)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '$label ',
            style: const TextStyle(fontSize: 10, color: GColors.muted),
          ),
          Text(
            '$v$unit',
            style: TextStyle(
              fontSize: 10.5,
              color: color,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}

class _InfoText extends StatelessWidget {
  final String label;
  final String value;

  const _InfoText(this.label, this.value);

  @override
  Widget build(BuildContext context) {
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: '$label ',
            style: const TextStyle(fontSize: 10.5, color: GColors.muted),
          ),
          TextSpan(
            text: value,
            style: const TextStyle(
              fontSize: 10.5,
              color: GColors.textSoft,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}
