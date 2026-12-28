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

const List<String> _l4Sections = ['core_self', 'people', 'loves', 'drives'];

const Map<String, String> _l4SectionLabels = {
  'core_self': '核心自我',
  'people': '重要的人',
  'loves': '所爱之物',
  'drives': '核心驱动',
};

const Map<String, String> _l4CoreKeyLabels = {
  'identity': '人格核心 · identity',
  'values': '价值清单 · values',
  'boundaries': '边界清单 · boundaries',
  'narrative': '我是谁 · narrative',
};

Color _sectionColor(String section) {
  switch (section) {
    case 'core_self':
      return GColors.pink;
    case 'people':
      return GColors.mint;
    case 'loves':
      return GColors.amber;
    case 'drives':
      return GColors.coral;
    default:
      return GColors.violet;
  }
}

IconData _sectionIcon(String section) {
  switch (section) {
    case 'core_self':
      return Icons.fingerprint_rounded;
    case 'people':
      return Icons.people_alt_rounded;
    case 'loves':
      return Icons.favorite_rounded;
    case 'drives':
      return Icons.local_fire_department_rounded;
    default:
      return Icons.diamond_rounded;
  }
}

List<Map<String, dynamic>> _rowsFor(Map<String, dynamic> core, String section) {
  final direct = asMapList(core[section]);
  if (direct.isNotEmpty) return direct;
  return asMapList(core['rows'])
      .where((r) => asStr(r['section']) == section)
      .toList();
}

/// L4 soul core tab: read-only groups + manual write entry.
class L4CoreTab extends StatelessWidget {
  final Map<String, dynamic> core;
  final List<Map<String, dynamic>> requests;
  final Future<void> Function() onChanged;

  const L4CoreTab({
    super.key,
    required this.core,
    required this.requests,
    required this.onChanged,
  });

  Future<void> _openManual(BuildContext context, {String? section}) async {
    final saved = await showDialog<bool>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.62),
      builder: (_) =>
          _ManualCoreDialog(core: core, initialSection: section ?? 'core_self'),
    );
    if (saved == true) {
      await onChanged();
    }
  }

  @override
  Widget build(BuildContext context) {
    final coreSelf = _rowsFor(core, 'core_self');
    final people = _rowsFor(core, 'people');
    final loves = _rowsFor(core, 'loves');
    final drives = _rowsFor(core, 'drives');
    final limits = asMap(core['limits']);
    final enabled = asBool(core['enabled'], true);
    final version = asInt(core['version'], 1);
    String lim(String key, List<Map<String, dynamic>> rows) {
      final l = asInt(limits[key], 0);
      return l > 0 ? '${rows.length} / $l' : '${rows.length}';
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        FeaturePanel(
          accent: GColors.pink,
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SectionHeader(
                'L4 灵魂核心',
                subtitle: '人格核心 / 所爱 / 重要的人 / 核心驱动 · 知识卡永不进入 L4',
                icon: Icons.diamond_rounded,
                accent: GColors.pink,
                trailing: GradientButton(
                  key: const Key('l4_manual_add'),
                  label: '手动写入',
                  icon: Icons.edit_note_rounded,
                  primary: true,
                  accent: GColors.pink,
                  compact: true,
                  onPressed: () => _openManual(context),
                ),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  PillBadge(
                    '版本 v$version',
                    color: GColors.pink,
                    icon: Icons.history_rounded,
                    dense: true,
                  ),
                  PillBadge(
                    enabled ? 'L4 已启用' : 'L4 未启用',
                    color: enabled ? GColors.mint : GColors.muted,
                    dense: true,
                  ),
                  PillBadge(
                    '核心自我 ${lim('core_self', coreSelf)}',
                    color: GColors.pink,
                    dense: true,
                  ),
                  PillBadge(
                    '所爱 ${lim('loves', loves)}',
                    color: GColors.amber,
                    dense: true,
                  ),
                  PillBadge(
                    '重要的人 ${lim('people', people)}',
                    color: GColors.mint,
                    dense: true,
                  ),
                  PillBadge(
                    '驱动 ${lim('drives', drives)}',
                    color: GColors.coral,
                    dense: true,
                  ),
                  PillBadge(
                    '变更请求 ${requests.length}',
                    color: GColors.cyan,
                    dense: true,
                  ),
                ],
              ),
              if (asStr(core['note']).isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  asStr(core['note']),
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: GColors.muted,
                    height: 1.5,
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 14),
        _CoreSectionPanel(
          section: 'core_self',
          title: '核心自我',
          subtitle: '身份、价值与边界 · 灵魂的稳定内核',
          rows: coreSelf,
          limit: asInt(limits['core_self'], 0),
          emptyTitle: '核心自我为空',
          emptyHint: 'L4 初始快照尚未写入；可通过手动写入补充身份、价值或边界。',
          onAdd: () => _openManual(context, section: 'core_self'),
        ),
        const SizedBox(height: 14),
        LayoutBuilder(
          builder: (context, constraints) {
            final wide = constraints.maxWidth >= 1000;
            final panels = [
              _CoreSectionPanel(
                section: 'loves',
                title: '所爱之物',
                subtitle: '真正喜欢的事物、活动与作品',
                rows: loves,
                limit: asInt(limits['loves'], 0),
                emptyTitle: '尚未记录所爱之物',
                emptyHint: '记录真正喜欢的事物、活动或作品，让核心自我保持温度；请避免写入敏感隐私。',
                onAdd: () => _openManual(context, section: 'loves'),
              ),
              _CoreSectionPanel(
                section: 'people',
                title: '重要的人',
                subtitle: '对你有意义的人与关系类型',
                rows: people,
                limit: asInt(limits['people'], 0),
                emptyTitle: '尚未记录重要的人',
                emptyHint:
                    '记录重要的人及关系类型（relation_kind）、关联引用（person_ref）；只写你愿意长期保留的内容。',
                onAdd: () => _openManual(context, section: 'people'),
              ),
              _CoreSectionPanel(
                section: 'drives',
                title: '核心驱动',
                subtitle: '长期动机：好奇、关怀、探索…',
                rows: drives,
                limit: asInt(limits['drives'], 0),
                emptyTitle: '尚未写入核心驱动',
                emptyHint: '驱动是长期而稳定的动机倾向，例如好奇心、关怀、探索与创造；可手动写入或等待 L4 审批流沉淀。',
                onAdd: () => _openManual(context, section: 'drives'),
              ),
            ];
            if (wide) {
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: panels[0]),
                  const SizedBox(width: 12),
                  Expanded(child: panels[1]),
                  const SizedBox(width: 12),
                  Expanded(child: panels[2]),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                panels[0],
                const SizedBox(height: 12),
                panels[1],
                const SizedBox(height: 12),
                panels[2],
              ],
            );
          },
        ),
      ],
    );
  }
}

class _CoreSectionPanel extends StatelessWidget {
  final String section;
  final String title;
  final String subtitle;
  final List<Map<String, dynamic>> rows;
  final int limit;
  final String emptyTitle;
  final String emptyHint;
  final VoidCallback onAdd;

  const _CoreSectionPanel({
    required this.section,
    required this.title,
    required this.subtitle,
    required this.rows,
    required this.limit,
    required this.emptyTitle,
    required this.emptyHint,
    required this.onAdd,
  });

  @override
  Widget build(BuildContext context) {
    final accent = _sectionColor(section);
    return FeaturePanel(
      accent: accent,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            title,
            subtitle: subtitle,
            icon: _sectionIcon(section),
            accent: accent,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                PillBadge(
                  limit > 0 ? '${rows.length} / $limit' : '${rows.length}',
                  color: accent,
                  dense: true,
                ),
                const SizedBox(width: 6),
                GhostIconButton(
                  key: Key('l4_add_$section'),
                  icon: Icons.add_rounded,
                  tooltip: '新增$title',
                  accent: accent,
                  size: 30,
                  onTap: onAdd,
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          if (rows.isEmpty)
            EmptyStateView(
              icon: _sectionIcon(section),
              title: emptyTitle,
              hint: emptyHint,
              accent: accent,
            )
          else
            for (var i = 0; i < rows.length; i++) ...[
              if (i > 0) const SizedBox(height: 9),
              _CoreRowCard(row: rows[i], section: section),
            ],
        ],
      ),
    );
  }
}

class _CoreRowCard extends StatelessWidget {
  final Map<String, dynamic> row;
  final String section;

  const _CoreRowCard({required this.row, required this.section});

  @override
  Widget build(BuildContext context) {
    final accent = _sectionColor(section);
    final title = asStr(row['title']);
    final key = asStr(row['key']);
    final content = asStr(row['content']);
    final why = asStr(row['why']);
    final status = asStr(row['status'], 'active');
    final relation = asStr(row['relation_kind']);
    final personRef = asStr(row['person_ref']);
    final intensity = asDouble(row['intensity'], 0.5).clamp(0.0, 1.0);
    final cues = asStringList(row['cues']);
    final source = asStr(row['source']);
    final confirmed = asStr(row['confirmed_mode']);
    final version = asInt(row['version'], 1);
    final updatedAt = row['updated_at'] ?? row['created_at'];
    final id = asStr(row['id']);

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        color: Colors.white.withValues(alpha: 0.035),
        border: Border.all(color: accent.withValues(alpha: 0.18)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 3,
                height: 16,
                margin: const EdgeInsets.only(top: 2),
                decoration: BoxDecoration(
                  color: accent,
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title.isEmpty ? key : title,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: GColors.text,
                    height: 1.3,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              if (key.isNotEmpty)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 112),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.05),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      key,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 10,
                        color: GColors.muted,
                        fontFamily: 'Consolas',
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            content.isEmpty ? '（空）' : content,
            style: const TextStyle(
              fontSize: 12.5,
              color: GColors.textSoft,
              height: 1.55,
            ),
          ),
          if (why.isNotEmpty) ...[
            const SizedBox(height: 7),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.only(top: 1.5),
                  child: Icon(
                    Icons.lightbulb_outline_rounded,
                    size: 12,
                    color: GColors.amber,
                  ),
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    '为什么：$why',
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
          const SizedBox(height: 9),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              PillBadge(
                statusLabel(status),
                color: statusColor(status),
                dense: true,
              ),
              if (source.isNotEmpty)
                PillBadge(source, color: GColors.muted, dense: true),
              if (confirmed.isNotEmpty)
                PillBadge(confirmed, color: GColors.violet, dense: true),
              if (relation.isNotEmpty)
                PillBadge('关系 · $relation', color: accent, dense: true),
              if (personRef.isNotEmpty)
                PillBadge('引用 · $personRef', color: GColors.sky, dense: true),
              if (section != 'core_self' || title.isNotEmpty)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text(
                      '强度',
                      style: TextStyle(fontSize: 10.5, color: GColors.muted),
                    ),
                    const SizedBox(width: 5),
                    SizedBox(
                      width: 52,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: LinearProgressIndicator(
                          value: intensity,
                          minHeight: 4,
                          backgroundColor: Colors.white.withValues(alpha: 0.08),
                          valueColor: AlwaysStoppedAnimation<Color>(accent),
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      intensity.toStringAsFixed(2),
                      style: const TextStyle(
                        fontSize: 10,
                        color: GColors.textSoft,
                      ),
                    ),
                  ],
                ),
            ],
          ),
          if (cues.isNotEmpty) ...[
            const SizedBox(height: 7),
            Wrap(
              spacing: 5,
              runSpacing: 5,
              children: [
                for (final cue in cues)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: GColors.cyan.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(
                        color: GColors.cyan.withValues(alpha: 0.22),
                      ),
                    ),
                    child: Text(
                      cue,
                      style: const TextStyle(fontSize: 10, color: GColors.cyan),
                    ),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 7),
          Text(
            [
              if (id.isNotEmpty) 'ID $id',
              'v$version',
              '更新 ${fmtDateTime(updatedAt)}',
            ].join(' · '),
            style: const TextStyle(
              fontSize: 10,
              color: GColors.muted,
              fontFamily: 'Consolas',
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }
}

/// L4 change-request audit tab with snapshot rollback.
class L4AuditTab extends StatefulWidget {
  final List<Map<String, dynamic>> requests;
  final Future<void> Function() onChanged;

  const L4AuditTab({
    super.key,
    required this.requests,
    required this.onChanged,
  });

  @override
  State<L4AuditTab> createState() => _L4AuditTabState();
}

class _L4AuditTabState extends State<L4AuditTab> {
  final Set<String> _rolling = {};

  bool _canRollback(Map<String, dynamic> req) {
    final status = asStr(req['status']);
    if (status == 'rolled_back' || status == 'rejected') return false;
    final before = asMap(req['before']);
    return before['rows'] is List;
  }

  Future<void> _rollback(Map<String, dynamic> req) async {
    final id = asStr(req['id']);
    if (id.isEmpty || _rolling.contains(id)) return;
    final section =
        _l4SectionLabels[asStr(req['target_section'])] ??
        asStr(req['target_section']);
    final key = asStr(req['target_key']);
    final ok = await showGalaxyConfirm(
      context,
      title: '回滚这条 L4 变更？',
      message:
          '将使用请求 $id 的 before 快照恢复「$section · $key」并同步人格核心；原变更状态会标记为 rolled_back，同时写入审计与事件。',
      confirmLabel: '确认回滚',
      danger: true,
      icon: Icons.history_rounded,
    );
    if (ok != true || !mounted) return;
    final app = AppScope.of(context, listen: false);
    setState(() => _rolling.add(id));
    try {
      final res = await app.repo.rollbackCoreRequest(id, reason: 'ui_rollback');
      if (!mounted) return;
      if (!asBool(res['ok'], true)) {
        app.toast(
          '回滚失败：${asStr(res['error'], '服务端拒绝')}',
          kind: ToastKind.error,
        );
        return;
      }
      app.toast('已回滚变更 $id', kind: ToastKind.success);
      await widget.onChanged();
    } catch (e) {
      if (!mounted) return;
      app.toast('回滚失败：$e', kind: ToastKind.error);
    } finally {
      if (mounted) setState(() => _rolling.remove(id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final requests = widget.requests;
    final applied = requests
        .where((r) => asStr(r['status']) == 'applied')
        .length;
    final rolled = requests
        .where((r) => asStr(r['status']) == 'rolled_back')
        .length;
    final rejected = requests
        .where((r) => asStr(r['status']) == 'rejected')
        .length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        FeaturePanel(
          accent: GColors.cyan,
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SectionHeader(
                'L4 变更审计',
                subtitle: '变更请求、审批结果与快照回滚 · 回滚会恢复 before 快照并同步人格核心',
                icon: Icons.policy_rounded,
                accent: GColors.cyan,
                trailing: PillBadge(
                  '${requests.length} 条记录',
                  color: GColors.cyan,
                  dense: true,
                ),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  PillBadge('已应用 $applied', color: GColors.mint, dense: true),
                  PillBadge('已回滚 $rolled', color: GColors.violet, dense: true),
                  PillBadge('已拒绝 $rejected', color: GColors.coral, dense: true),
                  const PillBadge(
                    '仅 applied / observing 等可回滚',
                    color: GColors.muted,
                    dense: true,
                  ),
                ],
              ),
              const SizedBox(height: 9),
              const Text(
                '审核链拒绝的请求没有写入核心，因此不提供回滚；回滚操作会先弹出确认，并写入 l4_core_rolled_back 事件与审计记录。',
                style: TextStyle(
                  fontSize: 11.5,
                  color: GColors.muted,
                  height: 1.5,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        if (requests.isEmpty)
          FeaturePanel(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: EmptyStateView(
              icon: Icons.fact_check_outlined,
              title: '暂无 L4 变更请求',
              hint: '手动写入或自动审批链产生的核心变更会记录在这里，包含前后快照与最终结果；当前还没有可审计的请求。',
              accent: GColors.cyan,
            ),
          )
        else
          for (var i = 0; i < requests.length; i++) ...[
            if (i > 0) const SizedBox(height: 10),
            _CoreRequestCard(
              req: requests[i],
              busy: _rolling.contains(asStr(requests[i]['id'])),
              canRollback: _canRollback(requests[i]),
              onRollback: () => _rollback(requests[i]),
            ),
          ],
      ],
    );
  }
}

class _CoreRequestCard extends StatelessWidget {
  final Map<String, dynamic> req;
  final bool busy;
  final bool canRollback;
  final VoidCallback onRollback;

  const _CoreRequestCard({
    required this.req,
    required this.busy,
    required this.canRollback,
    required this.onRollback,
  });

  @override
  Widget build(BuildContext context) {
    final id = asStr(req['id']);
    final section = asStr(req['target_section']);
    final key = asStr(req['target_key']);
    final changeKind = asStr(req['change_kind'], 'update');
    final status = asStr(req['status']);
    final finalResult = asStr(req['final_result']);
    final rationale = asStr(req['rationale']);
    final proposer = asStr(req['proposer_agent']);
    final created = fmtDateTime(req['created_at']);
    final updated = fmtDateTime(req['updated_at']);
    final before = asMap(req['before']);
    final after = asMap(req['after']);
    final beforeVal = before['target_value'];
    final afterVal = after['target_value'];
    final snapshotRows = asMapList(before['rows']).length;
    final evidence = req['evidence'];
    final evidenceCount = evidence is List ? evidence.length : 0;
    final accent = _sectionColor(section);
    final sc = statusColor(status);

    return GlassCard(
      accent: accent,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: accent.withValues(alpha: 0.3)),
                ),
                child: Icon(_sectionIcon(section), size: 16, color: accent),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${_l4SectionLabels[section] ?? section} · $key',
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: GColors.text,
                        height: 1.3,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '$id${rationale.isNotEmpty ? ' · $rationale' : ''}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11,
                        color: GColors.muted,
                        height: 1.45,
                        fontFamily: 'Consolas',
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              PillBadge(statusLabel(status), color: sc, dense: true),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              PillBadge(
                '变更 ${changeKind == 'create' ? '新增' : (changeKind == 'delete' ? '删除' : '更新')}',
                color: GColors.sky,
                dense: true,
              ),
              if (finalResult.isNotEmpty)
                PillBadge(finalResult, color: statusColor(status), dense: true),
              if (proposer.isNotEmpty)
                PillBadge('提出者 $proposer', color: GColors.violet, dense: true),
              PillBadge('创建 $created', color: GColors.muted, dense: true),
              if (updated != '—' && updated != created)
                PillBadge('更新 $updated', color: GColors.muted, dense: true),
              if (evidenceCount > 0)
                PillBadge(
                  '证据 $evidenceCount',
                  color: GColors.amber,
                  dense: true,
                ),
              if (snapshotRows > 0)
                PillBadge(
                  '快照 $snapshotRows 行',
                  color: GColors.cyan,
                  dense: true,
                ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _SnapshotBox(
                  label: '变更前',
                  value: valueToText(beforeVal, maxLen: 170),
                  color: GColors.muted,
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 6,
                  vertical: 14,
                ),
                child: Icon(
                  Icons.arrow_forward_rounded,
                  size: 15,
                  color: accent.withValues(alpha: 0.8),
                ),
              ),
              Expanded(
                child: _SnapshotBox(
                  label: '变更后',
                  value: valueToText(afterVal, maxLen: 170),
                  color: accent,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Text(
                  canRollback
                      ? '可回滚：将使用 before 快照恢复该条目'
                      : (status == 'rolled_back' ? '该变更已回滚' : '无可用回滚快照或请求未生效'),
                  style: const TextStyle(
                    fontSize: 11,
                    color: GColors.muted,
                    height: 1.4,
                  ),
                ),
              ),
              if (canRollback) ...[
                const SizedBox(width: 8),
                GradientButton(
                  key: Key('l4_rollback_$id'),
                  label: busy ? '回滚中…' : '回滚此变更',
                  icon: busy ? null : Icons.undo_rounded,
                  accent: GColors.coral,
                  compact: true,
                  onPressed: busy ? null : onRollback,
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

class _SnapshotBox extends StatelessWidget {
  final String label;
  final String value;
  final Color color;

  const _SnapshotBox({
    required this.label,
    required this.value,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(9),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.03),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.2)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w700,
              color: color,
              letterSpacing: 0.4,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            value,
            maxLines: 4,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 11.5,
              color: GColors.textSoft,
              height: 1.45,
            ),
          ),
        ],
      ),
    );
  }
}

class _ManualCoreDialog extends StatefulWidget {
  final Map<String, dynamic> core;
  final String initialSection;

  const _ManualCoreDialog({required this.core, required this.initialSection});

  @override
  State<_ManualCoreDialog> createState() => _ManualCoreDialogState();
}

class _ManualCoreDialogState extends State<_ManualCoreDialog> {
  late String _section;
  String _coreKey = 'identity';
  final _keyCtrl = TextEditingController();
  final _titleCtrl = TextEditingController();
  final _contentCtrl = TextEditingController();
  final _whyCtrl = TextEditingController();
  final _relationCtrl = TextEditingController();
  final _personCtrl = TextEditingController();
  final _rationaleCtrl = TextEditingController();
  double _intensity = 0.5;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _section = _l4Sections.contains(widget.initialSection)
        ? widget.initialSection
        : 'core_self';
    if (_section == 'core_self') {
      _coreKey = _defaultCoreKey();
    }
    _syncFromExisting();
  }

  @override
  void dispose() {
    _keyCtrl.dispose();
    _titleCtrl.dispose();
    _contentCtrl.dispose();
    _whyCtrl.dispose();
    _relationCtrl.dispose();
    _personCtrl.dispose();
    _rationaleCtrl.dispose();
    super.dispose();
  }

  String get _currentKey =>
      _section == 'core_self' ? _coreKey : _keyCtrl.text.trim();

  List<Map<String, dynamic>> _rows(String section) =>
      _rowsFor(widget.core, section);

  String _defaultCoreKey() {
    final existing = _rows('core_self').map((r) => asStr(r['key'])).toSet();
    for (final k in ['values', 'identity', 'boundaries', 'narrative']) {
      if (!existing.contains(k)) return k;
    }
    return 'identity';
  }

  Map<String, dynamic>? _findExisting() {
    final key = _currentKey;
    if (key.isEmpty) return null;
    for (final r in _rows(_section)) {
      if (asStr(r['key']) == key) return r;
    }
    return null;
  }

  void _syncFromExisting({bool onlyIfEmpty = false}) {
    final row = _findExisting();
    if (_section == 'core_self') {
      if (row != null) {
        if (!onlyIfEmpty || _contentCtrl.text.trim().isEmpty) {
          _contentCtrl.text = asStr(row['content']);
          _rationaleCtrl.text = asStr(row['why']);
        }
      } else {
        _contentCtrl.clear();
        _rationaleCtrl.clear();
      }
      return;
    }
    if (row != null) {
      if (!onlyIfEmpty ||
          (_titleCtrl.text.trim().isEmpty &&
              _contentCtrl.text.trim().isEmpty)) {
        _titleCtrl.text = asStr(row['title']);
        _contentCtrl.text = asStr(row['content']);
        _whyCtrl.text = asStr(row['why']);
        _relationCtrl.text = asStr(row['relation_kind']);
        _personCtrl.text = asStr(row['person_ref']);
        _intensity = asDouble(row['intensity'], 0.5).clamp(0.0, 1.0);
      }
    } else if (onlyIfEmpty) {
      // Keep whatever the user already typed when switching to a fresh key.
    } else {
      _titleCtrl.clear();
      _contentCtrl.clear();
      _whyCtrl.clear();
      _relationCtrl.clear();
      _personCtrl.clear();
      _intensity = 0.5;
    }
  }

  void _clearNonCore() {
    _keyCtrl.clear();
    _titleCtrl.clear();
    _contentCtrl.clear();
    _whyCtrl.clear();
    _relationCtrl.clear();
    _personCtrl.clear();
    _rationaleCtrl.clear();
    _intensity = 0.5;
  }

  Future<void> _submit() async {
    if (_saving) return;
    final key = _currentKey;
    final content = _contentCtrl.text.trim();
    String? err;
    if (_section == 'core_self') {
      if (key.isEmpty) err = '请选择 core_self 的目标键';
      if (content.isEmpty) err = '请填写内容 content';
      if (err == null &&
          (key == 'values' || key == 'boundaries') &&
          parseCsv(content).isEmpty) {
        err = '请至少填写一个条目（用逗号或换行分隔）';
      }
    } else {
      if (key.isEmpty) err = '请填写目标键 target_key';
      if (err == null && _titleCtrl.text.trim().isEmpty) err = '请填写标题 title';
      if (err == null && content.isEmpty) err = '请填写内容 content';
    }
    if (err != null) {
      setState(() => _error = err);
      return;
    }
    final app = AppScope.of(context, listen: false);
    final existing = _findExisting();
    final rationale = _rationaleCtrl.text.trim();
    final body = <String, dynamic>{
      'target_section': _section,
      'target_key': key,
      'change_kind': existing != null ? 'update' : 'create',
      'rationale': rationale.isEmpty
          ? (existing != null ? asStr(existing['why'], 'UI 手动调整') : 'UI 手动写入')
          : rationale,
      'proposer_agent': 'ui_manual',
    };
    if (_section == 'core_self') {
      if (key == 'values' || key == 'boundaries') {
        body['after'] = parseCsv(content);
      } else {
        body['after'] = content;
      }
    } else {
      final after = <String, dynamic>{
        'title': _titleCtrl.text.trim(),
        'content': content,
        'why': _whyCtrl.text.trim(),
        'intensity': _intensity,
      };
      final relation = _relationCtrl.text.trim();
      final person = _personCtrl.text.trim();
      if (relation.isNotEmpty) after['relation_kind'] = relation;
      if (person.isNotEmpty) after['person_ref'] = person;
      body['after'] = after;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final res = await app.repo.manualCoreSet(body);
      if (!mounted) return;
      if (!asBool(res['ok'], false)) {
        final msg = asStr(res['error'], '服务端拒绝了本次写入');
        setState(() {
          _saving = false;
          _error = msg;
        });
        app.toast('L4 写入失败：$msg', kind: ToastKind.error);
        return;
      }
      final rid = asStr(res['request_id']);
      final ver = asInt(res['version'], 0);
      app.toast(
        'L4 条目已${existing != null ? '更新' : '新增'}${rid.isNotEmpty ? '（$rid）' : ''}${ver > 0 ? ' · v$ver' : ''}',
        kind: ToastKind.success,
      );
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = e.toString();
      });
      app.toast('L4 写入失败：$e', kind: ToastKind.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final existing = _findExisting();
    final accent = _sectionColor(_section);
    final isCore = _section == 'core_self';
    final maxLen = _section == 'core_self' ? 200 : 200;

    return GalaxyDialog(
      title: existing != null ? '编辑 L4 条目' : '新增 L4 条目',
      subtitle: 'L4 灵魂核心 · 手动写入立即生效并记入变更审计，可回滚',
      icon: Icons.diamond_rounded,
      accent: accent,
      width: 640,
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          style: TextButton.styleFrom(foregroundColor: GColors.textSoft),
          child: const Text('取消'),
        ),
        GradientButton(
          key: const Key('l4_manual_submit'),
          label: _saving ? '写入中…' : (existing != null ? '保存更新' : '写入核心'),
          icon: _saving ? null : Icons.save_rounded,
          primary: true,
          accent: accent,
          onPressed: _saving ? null : _submit,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: LabeledField(
                  label: '目标分区 section',
                  required: true,
                  child: DropdownButtonFormField<String>(
                    key: const Key('l4_manual_section'),
                    initialValue: _section,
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
                      for (final s in _l4Sections)
                        DropdownMenuItem(
                          value: s,
                          child: Text('${_l4SectionLabels[s]} · $s'),
                        ),
                    ],
                    onChanged: _saving
                        ? null
                        : (v) {
                            final next = v ?? 'core_self';
                            setState(() {
                              _section = next;
                              _error = null;
                              if (next == 'core_self') {
                                _coreKey = _defaultCoreKey();
                                _syncFromExisting();
                              } else {
                                _clearNonCore();
                              }
                            });
                          },
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: LabeledField(
                  label: '目标键 key',
                  hint: isCore ? 'core_self 键' : '英文短标识',
                  required: true,
                  child: isCore
                      ? DropdownButtonFormField<String>(
                          key: const Key('l4_manual_core_key'),
                          initialValue: _coreKey,
                          isExpanded: true,
                          dropdownColor: const Color(0xFF132043),
                          borderRadius: BorderRadius.circular(12),
                          iconEnabledColor: GColors.muted,
                          style: const TextStyle(
                            color: GColors.text,
                            fontSize: 13,
                          ),
                          decoration: const InputDecoration(
                            contentPadding: EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 10,
                            ),
                          ),
                          items: [
                            for (final k in _l4CoreKeyLabels.keys)
                              DropdownMenuItem(
                                value: k,
                                child: Text(
                                  _l4CoreKeyLabels[k]!,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                          ],
                          onChanged: _saving
                              ? null
                              : (v) {
                                  setState(() {
                                    _coreKey = v ?? 'identity';
                                    _error = null;
                                    _syncFromExisting();
                                  });
                                },
                        )
                      : TextField(
                          key: const Key('l4_manual_key'),
                          controller: _keyCtrl,
                          enabled: !_saving,
                          maxLength: 80,
                          style: const TextStyle(
                            color: GColors.text,
                            fontSize: 13,
                          ),
                          decoration: const InputDecoration(
                            hintText: '如 coffee / friend_lin',
                            counterText: '',
                          ),
                          onChanged: (v) {
                            setState(() {
                              _error = null;
                              _syncFromExisting(onlyIfEmpty: true);
                            });
                          },
                        ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              PillBadge(
                existing != null
                    ? '将更新已有条目${existing['id'] != null ? ' · ${existing['id']}' : ''}'
                    : '将新增条目',
                color: existing != null ? GColors.amber : GColors.mint,
                icon: existing != null
                    ? Icons.edit_rounded
                    : Icons.add_circle_outline_rounded,
                dense: true,
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (!isCore) ...[
            LabeledField(
              label: '标题 title',
              required: true,
              hint: '≤80 字符',
              child: TextField(
                key: const Key('l4_manual_title'),
                controller: _titleCtrl,
                enabled: !_saving,
                maxLength: 80,
                style: const TextStyle(color: GColors.text, fontSize: 13),
                decoration: const InputDecoration(
                  hintText: '例如：清晨的手冲咖啡',
                  counterText: '',
                ),
              ),
            ),
            const SizedBox(height: 12),
          ],
          LabeledField(
            label: '内容 content',
            required: true,
            hint: isCore
                ? ((_coreKey == 'values' || _coreKey == 'boundaries')
                      ? '逗号或换行分隔多项；每项会合并入库'
                      : '单段文本，≤200 字符')
                : '≤200 字符',
            child: TextField(
              key: const Key('l4_manual_content'),
              controller: _contentCtrl,
              enabled: !_saving,
              maxLines:
                  isCore && (_coreKey == 'identity' || _coreKey == 'narrative')
                  ? 2
                  : 3,
              maxLength: maxLen,
              style: const TextStyle(color: GColors.text, fontSize: 13),
              decoration: InputDecoration(
                hintText: isCore
                    ? ((_coreKey == 'values' || _coreKey == 'boundaries')
                          ? '例如：真诚，好奇，尊重边界'
                          : '填写核心内容')
                    : '用一两句话写清楚这条内容',
                counterText: '',
              ),
            ),
          ),
          const SizedBox(height: 12),
          if (!isCore) ...[
            LabeledField(
              label: '为什么 why',
              hint: '可选，≤200 字符；记录这条内容为何重要',
              child: TextField(
                key: const Key('l4_manual_why'),
                controller: _whyCtrl,
                enabled: !_saving,
                maxLines: 2,
                maxLength: 200,
                style: const TextStyle(color: GColors.text, fontSize: 13),
                decoration: const InputDecoration(
                  hintText: '例如：它解释了我在疲惫时仍愿意倾听的原因',
                  counterText: '',
                ),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: LabeledField(
                    label: '关系 relation_kind',
                    hint: '可选',
                    child: TextField(
                      key: const Key('l4_manual_relation'),
                      controller: _relationCtrl,
                      enabled: !_saving,
                      style: const TextStyle(color: GColors.text, fontSize: 13),
                      decoration: const InputDecoration(
                        hintText: '如 friend / family / passion',
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: LabeledField(
                    label: '引用 person_ref',
                    hint: '可选',
                    child: TextField(
                      key: const Key('l4_manual_person_ref'),
                      controller: _personCtrl,
                      enabled: !_saving,
                      style: const TextStyle(color: GColors.text, fontSize: 13),
                      decoration: const InputDecoration(hintText: '人物标识或引用'),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            MetricSlider(
              key: const Key('l4_manual_intensity'),
              label: '强度 intensity',
              value: _intensity,
              color: accent,
              onChanged: _saving ? null : (v) => setState(() => _intensity = v),
            ),
          ],
          const SizedBox(height: 4),
          LabeledField(
            label: isCore ? '理由 why（写入条目并记入审计）' : '操作理由 rationale（记入审计）',
            hint: '可选',
            child: TextField(
              key: const Key('l4_manual_rationale'),
              controller: _rationaleCtrl,
              enabled: !_saving,
              maxLines: 2,
              style: const TextStyle(color: GColors.text, fontSize: 13),
              decoration: InputDecoration(
                hintText: isCore ? '这条核心内容为何成立 / 为何修改' : '例如：补充长期稳定的所爱之物',
              ),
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
          const SizedBox(height: 8),
          Text(
            '更新已有条目时系统会校验改动幅度（文本增量 / 语义相似度 / 强度变化）；若被 amplitude_* 拒绝，请缩小改动或改用新增条目。',
            style: const TextStyle(
              fontSize: 11,
              color: GColors.muted,
              height: 1.5,
            ),
          ),
        ],
      ),
    );
  }
}
