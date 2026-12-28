import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/effects/glass_card.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/dialogs.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';
import 'package:galaxy_ui/ui/features/memory/memory_kit.dart';

/// Knowledge Base (KB) tab: structured cards with cues / sensitivity / scope.
class KbTab extends StatefulWidget {
  final List<Map<String, dynamic>> cards;
  final Map<String, dynamic> status;
  final Future<void> Function() onChanged;

  const KbTab({
    super.key,
    required this.cards,
    required this.status,
    required this.onChanged,
  });

  @override
  State<KbTab> createState() => _KbTabState();
}

class _KbTabState extends State<KbTab> {
  final TextEditingController _filterCtrl = TextEditingController();
  String _filter = '';
  bool _opening = false;

  @override
  void dispose() {
    _filterCtrl.dispose();
    super.dispose();
  }

  Future<void> _openEditor([Map<String, dynamic>? card]) async {
    if (_opening) return;
    _opening = true;
    try {
      final saved = await showDialog<bool>(
        context: context,
        barrierColor: Colors.black.withValues(alpha: 0.62),
        builder: (_) => _KbCardDialog(card: card),
      );
      if (!mounted) return;
      if (saved == true) {
        await widget.onChanged();
      }
    } finally {
      _opening = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final counts = asMap(widget.status['counts']);
    final embedding = asMap(widget.status['embedding']);
    final flags = asMap(widget.status['flags']);
    final active = asInt(
      counts['cards_active'],
      widget.cards
          .where((c) => asStr(c['status'], 'active') == 'active')
          .length,
    );
    final total = asInt(counts['cards_total'], widget.cards.length);
    final q = _filter.trim().toLowerCase();
    final filtered = q.isEmpty
        ? widget.cards
        : widget.cards.where((c) {
            final hay = [
              asStr(c['canonical']),
              asStr(c['detail']),
              asStr(c['explanation']),
              asStr(c['context']),
              ...asStringList(c['cues']),
              ...asStringList(c['aliases']),
              ...asStringList(c['related_cues']),
            ].join(' ').toLowerCase();
            return hay.contains(q);
          }).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        FeaturePanel(
          accent: GColors.amber,
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SectionHeader(
                '知识卡片 · KB',
                subtitle: '结构化知识、线索与敏感级；独立于 L4 灵魂核心，支持创建与编辑',
                icon: Icons.auto_stories_rounded,
                accent: GColors.amber,
                trailing: GradientButton(
                  key: const Key('kb_add'),
                  label: '新建知识卡',
                  icon: Icons.add_rounded,
                  primary: true,
                  accent: GColors.amber,
                  compact: true,
                  onPressed: () => _openEditor(),
                ),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  PillBadge(
                    '活跃 $active',
                    color: GColors.mint,
                    icon: Icons.check_circle_outline_rounded,
                    dense: true,
                  ),
                  PillBadge(
                    '总卡 $total',
                    color: GColors.amber,
                    icon: Icons.layers_rounded,
                    dense: true,
                  ),
                  if (asInt(counts['cards_deprecated']) > 0)
                    PillBadge(
                      '已废弃 ${asInt(counts['cards_deprecated'])}',
                      color: GColors.muted,
                      dense: true,
                    ),
                  if (asInt(counts['cards_merged']) > 0)
                    PillBadge(
                      '已合并 ${asInt(counts['cards_merged'])}',
                      color: GColors.violet,
                      dense: true,
                    ),
                  PillBadge(
                    '线索实体 ${asInt(counts['cue_entities'])}',
                    color: GColors.sky,
                    dense: true,
                  ),
                  PillBadge(
                    '关系边 ${asInt(counts['cue_relations'])}',
                    color: GColors.purple,
                    dense: true,
                  ),
                  PillBadge(
                    '向量 ${asInt(counts['embeddings'])}',
                    color: GColors.cyan,
                    dense: true,
                  ),
                  PillBadge(
                    '嵌入 ${asStr(embedding['provider'], 'hash')}/${asStr(embedding['model'], '—')}${asBool(embedding['enabled']) ? ' · 已启用' : ' · 未启用'}',
                    color: asBool(embedding['enabled'])
                        ? GColors.mint
                        : GColors.muted,
                    icon: Icons.hub_outlined,
                    dense: true,
                  ),
                  if (asBool(flags['kb_hybrid']))
                    const PillBadge('混合检索', color: GColors.violet, dense: true),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('kb_search'),
                controller: _filterCtrl,
                onChanged: (v) => setState(() => _filter = v),
                style: const TextStyle(color: GColors.text, fontSize: 13),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: '筛选知识卡：标题 / 线索 / 释义 / 语境…',
                  prefixIcon: const Icon(
                    Icons.filter_alt_outlined,
                    size: 17,
                    color: GColors.muted,
                  ),
                  suffixIcon: _filter.isEmpty
                      ? null
                      : IconButton(
                          tooltip: '清空筛选',
                          icon: const Icon(
                            Icons.close_rounded,
                            size: 16,
                            color: GColors.muted,
                          ),
                          onPressed: () {
                            _filterCtrl.clear();
                            setState(() => _filter = '');
                          },
                        ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        if (widget.cards.isEmpty)
          FeaturePanel(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: EmptyStateView(
              icon: Icons.auto_stories_outlined,
              title: '知识库还没有卡片',
              hint: '知识卡用于沉淀可检索的稳定知识、事实与偏好；创建第一张卡后，可在此按标题、线索与释义筛选和编辑。',
              accent: GColors.amber,
              action: GradientButton(
                label: '新建知识卡',
                icon: Icons.add_rounded,
                primary: true,
                accent: GColors.amber,
                onPressed: () => _openEditor(),
              ),
            ),
          )
        else if (filtered.isEmpty)
          FeaturePanel(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: EmptyStateView(
              icon: Icons.search_off_rounded,
              title: '没有匹配的知识卡',
              hint: '当前筛选「${_filter.trim()}」没有命中任何卡片，换一个关键词或清空筛选查看全部。',
              accent: GColors.amber,
              action: GradientButton(
                label: '清空筛选',
                icon: Icons.restart_alt_rounded,
                onPressed: () {
                  _filterCtrl.clear();
                  setState(() => _filter = '');
                },
              ),
            ),
          )
        else
          LayoutBuilder(
            builder: (context, constraints) {
              final w = constraints.maxWidth;
              final cols = w >= 980 ? 2 : 1;
              final itemW = cols == 2 ? (w - 12) / 2 : w;
              return Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  for (final card in filtered)
                    SizedBox(
                      width: itemW,
                      child: _KbCard(
                        card: card,
                        filter: _filter,
                        onEdit: () => _openEditor(card),
                      ),
                    ),
                ],
              );
            },
          ),
      ],
    );
  }
}

class _KbCard extends StatelessWidget {
  final Map<String, dynamic> card;
  final String filter;
  final VoidCallback onEdit;

  const _KbCard({
    required this.card,
    required this.filter,
    required this.onEdit,
  });

  @override
  Widget build(BuildContext context) {
    final id = asStr(card['id']);
    final canonical = asStr(card['canonical']);
    final kind = asStr(card['kind'], 'knowledge');
    final sensitivity = asStr(card['sensitivity'], 'normal');
    final status = asStr(card['status'], 'active');
    final explanation = asStr(card['explanation']);
    final detail = asStr(card['detail']);
    final body = detail.isNotEmpty
        ? detail
        : (explanation.isNotEmpty ? explanation : asStr(card['gist']));
    final cues = asStringList(card['cues']);
    final related = asStringList(card['related_cues']);
    final aliases = asStringList(card['aliases']);
    final contextText = asStr(card['context']);
    final confidence = asDouble(card['confidence'], 0.6).clamp(0.0, 1.0);
    final importance = asDouble(card['importance'], 0.5).clamp(0.0, 1.0);
    final kc = kbKindColor(kind);
    final base = const TextStyle(
      fontSize: 15,
      fontWeight: FontWeight.w700,
      color: GColors.text,
      height: 1.35,
    );
    final hl = base.copyWith(color: GColors.amber, fontWeight: FontWeight.w800);

    return GlassCard(
      accent: kc,
      padding: const EdgeInsets.all(15),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text.rich(
                  highlightSpan(
                    canonical.isEmpty ? '未命名知识卡' : canonical,
                    filter,
                    base,
                    highlightStyle: hl,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 6),
              Tooltip(
                message: '编辑知识卡',
                child: InkWell(
                  key: Key('kb_edit_$id'),
                  borderRadius: BorderRadius.circular(9),
                  onTap: onEdit,
                  child: Container(
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.05),
                      borderRadius: BorderRadius.circular(9),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: 0.1),
                      ),
                    ),
                    child: const Icon(
                      Icons.edit_rounded,
                      size: 15,
                      color: GColors.textSoft,
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              PillBadge(kbKindLabels[kind] ?? kind, color: kc, dense: true),
              PillBadge(
                kbSensitivityLabels[sensitivity] ?? sensitivity,
                color: kbSensitivityColor(sensitivity),
                dense: true,
              ),
              if (status != 'active')
                PillBadge(
                  kbStatusLabels[status] ?? status,
                  color: statusColor(status),
                  dense: true,
                ),
              if (asBool(card['roleplay']))
                const PillBadge('角色扮演', color: GColors.pink, dense: true),
              if (asStr(card['scope'], 'global') == 'thread')
                PillBadge(
                  '会话级',
                  color: GColors.sky,
                  icon: Icons.tag_rounded,
                  dense: true,
                ),
            ],
          ),
          if (body.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text.rich(
              highlightSpan(
                body,
                filter,
                const TextStyle(
                  fontSize: 12.5,
                  color: GColors.textSoft,
                  height: 1.55,
                ),
              ),
              maxLines: 4,
              overflow: TextOverflow.ellipsis,
            ),
          ],
          if (contextText.isNotEmpty) ...[
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.only(top: 1.5),
                  child: Icon(
                    Icons.center_focus_strong_outlined,
                    size: 12,
                    color: GColors.muted,
                  ),
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    '适用语境：$contextText',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: GColors.muted,
                      height: 1.45,
                    ),
                  ),
                ),
              ],
            ),
          ],
          if (cues.isNotEmpty || related.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Text(
                  '线索',
                  style: TextStyle(fontSize: 10.5, color: GColors.muted),
                ),
                for (final cue in cues)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2.5,
                    ),
                    decoration: BoxDecoration(
                      color: GColors.cyan.withValues(alpha: 0.10),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: GColors.cyan.withValues(alpha: 0.25),
                      ),
                    ),
                    child: Text(
                      cue,
                      style: const TextStyle(
                        fontSize: 10.5,
                        color: GColors.cyan,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                for (final cue in related)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2.5,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.045),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: 0.1),
                      ),
                    ),
                    child: Text(
                      cue,
                      style: const TextStyle(
                        fontSize: 10.5,
                        color: GColors.textSoft,
                      ),
                    ),
                  ),
              ],
            ),
          ],
          if (aliases.isNotEmpty) ...[
            const SizedBox(height: 7),
            Text(
              '别名：${aliases.join(' · ')}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 11,
                color: GColors.muted,
                height: 1.4,
              ),
            ),
          ],
          const SizedBox(height: 11),
          Container(height: 1, color: Colors.white.withValues(alpha: 0.07)),
          const SizedBox(height: 9),
          Wrap(
            spacing: 12,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _MiniMeter(label: '置信', value: confidence, color: GColors.cyan),
              _MiniMeter(label: '重要', value: importance, color: GColors.amber),
              Text(
                'v${asInt(card['version'], 1)}',
                style: const TextStyle(fontSize: 10.5, color: GColors.muted),
              ),
              Text(
                '更新 ${fmtDateTime(card['updated_at'])}',
                style: const TextStyle(fontSize: 10.5, color: GColors.muted),
              ),
              Text(
                '来源 ${asStr(card['source'], '—')}',
                style: const TextStyle(fontSize: 10.5, color: GColors.muted),
              ),
            ],
          ),
          if (id.isNotEmpty) ...[
            const SizedBox(height: 5),
            Text(
              'ID  $id',
              style: const TextStyle(
                fontSize: 10,
                color: GColors.muted,
                fontFamily: 'Consolas',
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _MiniMeter extends StatelessWidget {
  final String label;
  final double value;
  final Color color;

  const _MiniMeter({
    required this.label,
    required this.value,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '$label ${(value * 100).round()}%',
          style: const TextStyle(fontSize: 10.5, color: GColors.muted),
        ),
        const SizedBox(width: 5),
        Container(
          width: 46,
          height: 4,
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(4),
          ),
          alignment: Alignment.centerLeft,
          child: FractionallySizedBox(
            widthFactor: value.clamp(0.0, 1.0),
            child: Container(
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(4),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _KbCardDialog extends StatefulWidget {
  final Map<String, dynamic>? card;

  const _KbCardDialog({this.card});

  @override
  State<_KbCardDialog> createState() => _KbCardDialogState();
}

class _KbCardDialogState extends State<_KbCardDialog> {
  final _canonical = TextEditingController();
  final _cues = TextEditingController();
  final _aliases = TextEditingController();
  final _detail = TextEditingController();
  final _context = TextEditingController();
  String _kind = 'knowledge';
  String _sensitivity = 'normal';
  double _confidence = 0.6;
  double _importance = 0.5;
  bool _saving = false;
  String? _error;

  bool get _editing =>
      widget.card != null && asStr(widget.card!['id']).isNotEmpty;

  @override
  void initState() {
    super.initState();
    final c = widget.card;
    if (c != null) {
      _canonical.text = asStr(c['canonical']);
      _cues.text = joinCsv(asStringList(c['cues']));
      _aliases.text = joinCsv(asStringList(c['aliases']));
      final d = asStr(c['detail']);
      final e = asStr(c['explanation']);
      _detail.text = d.isNotEmpty ? d : e;
      _context.text = asStr(c['context']);
      final k = asStr(c['kind'], 'knowledge');
      _kind = kbKindLabels.containsKey(k) ? k : 'knowledge';
      final s = asStr(c['sensitivity'], 'normal');
      _sensitivity = kbSensitivityLabels.containsKey(s) ? s : 'normal';
      _confidence = asDouble(c['confidence'], 0.6).clamp(0.0, 1.0);
      _importance = asDouble(c['importance'], 0.5).clamp(0.0, 1.0);
    }
  }

  @override
  void dispose() {
    _canonical.dispose();
    _cues.dispose();
    _aliases.dispose();
    _detail.dispose();
    _context.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    final canonical = _canonical.text.trim();
    if (canonical.isEmpty) {
      setState(() => _error = '请填写卡片标题（canonical）');
      return;
    }
    final app = AppScope.of(context, listen: false);
    setState(() {
      _saving = true;
      _error = null;
    });
    final cues = parseCsv(_cues.text);
    final aliases = parseCsv(_aliases.text);
    final detail = _detail.text.trim();
    final body = <String, dynamic>{
      if (_editing) 'id': asStr(widget.card!['id']),
      'canonical': canonical,
      'kind': _kind,
      'sensitivity': _sensitivity,
      'cues': cues,
      'aliases': aliases,
      'detail': detail,
      'explanation': detail,
      'context': _context.text.trim(),
      'confidence': _confidence,
      'importance': _importance,
      'scope': asStr(widget.card?['scope'], 'global') == 'thread'
          ? 'thread'
          : 'global',
      if (_editing && asStr(widget.card?['scope']) == 'thread')
        'thread_id': asStr(widget.card?['thread_id']),
    };
    try {
      final res = await app.repo.upsertKbCard(body);
      if (!mounted) return;
      final ok = asBool(res['ok'], true);
      if (!ok) {
        final msg = asStr(res['error'], '服务端拒绝写入');
        setState(() {
          _saving = false;
          _error = msg;
        });
        app.toast('保存知识卡失败：$msg', kind: ToastKind.error);
        return;
      }
      app.toast(
        asStr(res['action']) == 'update' || _editing ? '知识卡已更新' : '知识卡已创建',
        kind: ToastKind.success,
      );
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = e.toString();
      });
      app.toast('保存知识卡失败：$e', kind: ToastKind.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    return GalaxyDialog(
      title: _editing ? '编辑知识卡' : '新建知识卡',
      subtitle: _editing ? '更新已有卡片 · 保留 id 与版本递增' : '写入 KB · 标题必填，线索用于检索命中',
      icon: _editing ? Icons.edit_note_rounded : Icons.auto_stories_rounded,
      accent: GColors.amber,
      width: 620,
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          style: TextButton.styleFrom(foregroundColor: GColors.textSoft),
          child: const Text('取消'),
        ),
        GradientButton(
          key: const Key('kb_submit'),
          label: _saving ? '保存中…' : (_editing ? '保存修改' : '创建知识卡'),
          icon: _saving ? null : Icons.save_rounded,
          primary: true,
          accent: GColors.amber,
          onPressed: _saving ? null : _submit,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LabeledField(
            label: '标题 canonical',
            required: true,
            hint: '稳定、唯一的规范表述（≤300 字符）',
            child: TextField(
              key: const Key('kb_canonical'),
              controller: _canonical,
              autofocus: true,
              maxLength: 120,
              style: const TextStyle(color: GColors.text, fontSize: 13.5),
              decoration: const InputDecoration(
                hintText: '例如：用户偏好手冲咖啡',
                counterText: '',
              ),
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
            ),
          ),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: LabeledField(
                  label: '类型 kind',
                  child: DropdownButtonFormField<String>(
                    key: const Key('kb_kind'),
                    initialValue: _kind,
                    isExpanded: true,
                    dropdownColor: const Color(0xFF132043),
                    borderRadius: BorderRadius.circular(12),
                    iconEnabledColor: GColors.muted,
                    style: const TextStyle(color: GColors.text, fontSize: 13),
                    decoration: const InputDecoration(
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                    ),
                    items: [
                      for (final k in kbKindLabels.keys)
                        DropdownMenuItem(
                          value: k,
                          child: Text(
                            '${kbKindLabels[k]} · $k',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: _saving
                        ? null
                        : (v) => setState(() => _kind = v ?? 'knowledge'),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: LabeledField(
                  label: '敏感级 sensitivity',
                  child: DropdownButtonFormField<String>(
                    key: const Key('kb_sensitivity'),
                    initialValue: _sensitivity,
                    isExpanded: true,
                    dropdownColor: const Color(0xFF132043),
                    borderRadius: BorderRadius.circular(12),
                    iconEnabledColor: GColors.muted,
                    style: const TextStyle(color: GColors.text, fontSize: 13),
                    decoration: const InputDecoration(
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                    ),
                    items: [
                      for (final k in kbSensitivityLabels.keys)
                        DropdownMenuItem(
                          value: k,
                          child: Text(
                            '${kbSensitivityLabels[k]} · $k',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: _saving
                        ? null
                        : (v) => setState(() => _sensitivity = v ?? 'normal'),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          LabeledField(
            label: '线索 cues',
            hint: '逗号分隔，用于检索命中与线索关联',
            child: TextField(
              key: const Key('kb_cues'),
              controller: _cues,
              style: const TextStyle(color: GColors.text, fontSize: 13),
              decoration: const InputDecoration(hintText: '例如：咖啡, 手冲, 早晨'),
            ),
          ),
          const SizedBox(height: 12),
          LabeledField(
            label: '别名 aliases',
            hint: '可选，逗号分隔',
            child: TextField(
              key: const Key('kb_aliases'),
              controller: _aliases,
              style: const TextStyle(color: GColors.text, fontSize: 13),
              decoration: const InputDecoration(hintText: '例如：手冲, 挂耳'),
            ),
          ),
          const SizedBox(height: 12),
          LabeledField(
            label: '释义 detail',
            hint: '卡片正文 / 解释；留空时回退为标题',
            child: TextField(
              key: const Key('kb_detail'),
              controller: _detail,
              maxLines: 3,
              style: const TextStyle(color: GColors.text, fontSize: 13),
              decoration: const InputDecoration(hintText: '用一两句话说明这条知识的内容与边界'),
            ),
          ),
          const SizedBox(height: 12),
          LabeledField(
            label: '适用语境 context',
            hint: '可选：何时应该想起这张卡',
            child: TextField(
              key: const Key('kb_context'),
              controller: _context,
              style: const TextStyle(color: GColors.text, fontSize: 13),
              decoration: const InputDecoration(hintText: '例如：聊到饮品、早晨习惯或点单时'),
            ),
          ),
          const SizedBox(height: 8),
          MetricSlider(
            label: '置信度 confidence',
            value: _confidence,
            color: GColors.cyan,
            onChanged: _saving ? null : (v) => setState(() => _confidence = v),
          ),
          MetricSlider(
            label: '重要度 importance',
            value: _importance,
            color: GColors.amber,
            onChanged: _saving ? null : (v) => setState(() => _importance = v),
          ),
          if (_error != null) ...[
            const SizedBox(height: 6),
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
          const SizedBox(height: 4),
          const Text(
            '提示：标题、释义、语境会经过敏感内容校验；写入后会生成知识卡事件与审计记录。',
            style: TextStyle(fontSize: 11, color: GColors.muted, height: 1.45),
          ),
        ],
      ),
    );
  }
}
