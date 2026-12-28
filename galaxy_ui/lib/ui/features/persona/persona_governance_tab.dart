import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/effects/glass_card.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/dialogs.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';
import 'package:galaxy_ui/ui/features/memory/memory_kit.dart'
    show fmtDateTime, statusColor, statusLabel;
import 'package:galaxy_ui/ui/features/persona/persona_kit.dart';

/// Proposals, persistent roles and persona version history (with rollback).
class PersonaGovernanceTab extends StatefulWidget {
  final List<Map<String, dynamic>> proposals;
  final List<Map<String, dynamic>> roles;
  final List<Map<String, dynamic>> history;
  final Future<void> Function() onChanged;

  const PersonaGovernanceTab({
    super.key,
    required this.proposals,
    required this.roles,
    required this.history,
    required this.onChanged,
  });

  @override
  State<PersonaGovernanceTab> createState() => _PersonaGovernanceTabState();
}

class _PersonaGovernanceTabState extends State<PersonaGovernanceTab> {
  final Set<String> _busy = {};

  Future<void> _confirmProposal(Map<String, dynamic> p, bool approved) async {
    final id = asStr(p['id']);
    if (id.isEmpty || _busy.contains('proposal:$id')) return;
    final app = AppScope.of(context, listen: false);
    setState(() => _busy.add('proposal:$id'));
    try {
      final res = await app.repo.confirmPersonaProposal(id, approved);
      if (!mounted) return;
      if (!asBool(res['ok'], true)) {
        app.toast(
          '处理提案失败：${asStr(res['error'], '服务端拒绝')}',
          kind: ToastKind.error,
        );
        return;
      }
      app.toast(
        approved ? '提案已批准并应用' : '提案已拒绝',
        kind: approved ? ToastKind.success : ToastKind.info,
      );
      await widget.onChanged();
    } catch (e) {
      if (!mounted) return;
      app.toast('${approved ? '批准' : '拒绝'}提案失败：$e', kind: ToastKind.error);
    } finally {
      if (mounted) setState(() => _busy.remove('proposal:$id'));
    }
  }

  Future<void> _addRole() async {
    if (_busy.contains('role')) return;
    final data = await showDialog<Map<String, String>>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.62),
      builder: (_) => const _RoleDialog(),
    );
    if (!mounted || data == null) return;
    final name = data['name'] ?? '';
    final detail = data['detail'] ?? '';
    if (name.isEmpty) return;
    final ok = await showGalaxyConfirm(
      context,
      title: '设定长期角色？',
      message:
          '将把「$name」设为长期角色，并把人格核心 identity 更新为该角色名；角色状态设为 active，同时生成版本历史，可在版本历史中回滚。',
      confirmLabel: '确认设定',
      icon: Icons.theater_comedy_rounded,
    );
    if (ok != true || !mounted) return;
    final app = AppScope.of(context, listen: false);
    setState(() => _busy.add('role'));
    try {
      final res = await app.repo.promoteRole(name, detail: detail);
      if (!mounted) return;
      if (!asBool(res['ok'], true)) {
        app.toast(
          '设定长期角色失败：${asStr(res['error'], '服务端拒绝')}',
          kind: ToastKind.error,
        );
        return;
      }
      final ver = asInt(asMap(res['persona'])['version'], 0);
      app.toast(
        '长期角色已设定：「$name」${ver > 0 ? ' · 人格 v$ver' : ''}',
        kind: ToastKind.success,
      );
      await widget.onChanged();
    } catch (e) {
      if (!mounted) return;
      app.toast('设定长期角色失败：$e', kind: ToastKind.error);
    } finally {
      if (mounted) setState(() => _busy.remove('role'));
    }
  }

  Future<void> _rollback(Map<String, dynamic> h) async {
    final version = asInt(h['version'], 0);
    if (version <= 0 || _busy.contains('rollback:$version')) return;
    final group = asStr(h['group'], 'all');
    final field = asStr(h['field'], 'rollback');
    final label = group == 'all'
        ? '全量快照'
        : '${personaGroupTitle(group)} · ${personaFieldLabel(group, field)}';
    final ok = await showGalaxyConfirm(
      context,
      title: '回滚到该变更之前？',
      message:
          '将把人格配置恢复到 v$version（$label）这次变更之前的快照，并生成新的版本号；长期角色状态会按身份同步，当前未保存的数值草稿将丢失。',
      confirmLabel: '确认回滚',
      danger: true,
      icon: Icons.history_rounded,
    );
    if (ok != true || !mounted) return;
    final app = AppScope.of(context, listen: false);
    setState(() => _busy.add('rollback:$version'));
    try {
      // NOTE: hub.cpp reads `version` (not `to_version`), so call the endpoint
      // directly through repo.api; repo.rollbackPersona() currently sends
      // `to_version`, which hub rejects with "version is required".
      final res = await app.repo.api.postMap(
        'hub',
        '/api/persona/rollback',
        body: {'version': version, 'reason': 'UI 回滚', 'actor': 'user'},
      );
      if (!mounted) return;
      if (!asBool(res['ok'], true)) {
        app.toast(
          '回滚失败：${asStr(res['error'], '服务端拒绝')}',
          kind: ToastKind.error,
        );
        return;
      }
      final newVer = asInt(res['version'], 0);
      app.toast(
        '已回滚到 v$version 变更前的快照${newVer > 0 ? '（新版本 v$newVer）' : ''}',
        kind: ToastKind.success,
      );
      await widget.onChanged();
    } catch (e) {
      if (!mounted) return;
      app.toast('回滚失败：$e', kind: ToastKind.error);
    } finally {
      if (mounted) setState(() => _busy.remove('rollback:$version'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final pending = widget.proposals
        .where((p) => asStr(p['status'], 'pending') == 'pending')
        .toList();
    final resolved = widget.proposals
        .where((p) => asStr(p['status'], 'pending') != 'pending')
        .toList();
    final proposalsPanel = _buildProposalsPanel(pending, resolved);
    final rolesPanel = _buildRolesPanel();
    final historyPanel = _buildHistoryPanel();

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 1000;
        if (wide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 6,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    proposalsPanel,
                    const SizedBox(height: 14),
                    rolesPanel,
                  ],
                ),
              ),
              const SizedBox(width: 14),
              Expanded(flex: 5, child: historyPanel),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            proposalsPanel,
            const SizedBox(height: 14),
            rolesPanel,
            const SizedBox(height: 14),
            historyPanel,
          ],
        );
      },
    );
  }

  // ------------------------------------------------------------------ proposals
  Widget _buildProposalsPanel(
    List<Map<String, dynamic>> pending,
    List<Map<String, dynamic>> resolved,
  ) {
    return FeaturePanel(
      accent: GColors.amber,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            '待确认提案',
            subtitle: 'Proposals · 人格核心与自动反思变更需人工确认',
            icon: Icons.how_to_vote_rounded,
            accent: GColors.amber,
            trailing: PillBadge(
              '${pending.length} 待处理',
              color: pending.isEmpty ? GColors.muted : GColors.amber,
              icon: Icons.pending_actions_rounded,
              dense: true,
            ),
          ),
          const SizedBox(height: 10),
          if (pending.isEmpty)
            const EmptyStateView(
              icon: Icons.task_alt_rounded,
              title: '没有待确认的提案',
              hint: '当人格核心、长期角色或自动反思提出变更时，会在这里等待你批准或拒绝；批准后立即生效并写入版本历史。',
              accent: GColors.mint,
            )
          else
            for (var i = 0; i < pending.length; i++) ...[
              if (i > 0) const SizedBox(height: 9),
              _ProposalCard(
                proposal: pending[i],
                pending: true,
                busy: _busy.contains('proposal:${asStr(pending[i]['id'])}'),
                onApprove: () => _confirmProposal(pending[i], true),
                onReject: () => _confirmProposal(pending[i], false),
              ),
            ],
          if (resolved.isNotEmpty) ...[
            const SizedBox(height: 12),
            Container(height: 1, color: Colors.white.withValues(alpha: 0.07)),
            const SizedBox(height: 9),
            Row(
              children: [
                const Text(
                  '已处理提案',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: GColors.textSoft,
                  ),
                ),
                const SizedBox(width: 6),
                PillBadge(
                  '${resolved.length} 条',
                  color: GColors.muted,
                  dense: true,
                ),
              ],
            ),
            const SizedBox(height: 7),
            for (var i = 0; i < resolved.length; i++) ...[
              if (i > 0) const SizedBox(height: 8),
              _ProposalCard(
                proposal: resolved[i],
                pending: false,
                busy: false,
                onApprove: null,
                onReject: null,
              ),
            ],
          ],
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ roles
  Widget _buildRolesPanel() {
    final roles = widget.roles;
    return FeaturePanel(
      accent: GColors.violet,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            '长期角色',
            subtitle: 'Persistent Roles · 设为长期角色会同步核心身份 identity',
            icon: Icons.theater_comedy_rounded,
            accent: GColors.violet,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                PillBadge(
                  '${roles.length} 个',
                  color: GColors.violet,
                  dense: true,
                ),
                const SizedBox(width: 6),
                GradientButton(
                  key: const Key('persona_add_role'),
                  label: '新建角色',
                  icon: Icons.add_rounded,
                  accent: GColors.violet,
                  compact: true,
                  onPressed: _busy.contains('role') ? null : _addRole,
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          if (roles.isEmpty)
            const EmptyStateView(
              icon: Icons.theater_comedy_outlined,
              title: '尚未设定长期角色',
              hint: '当某个角色被确认为长期身份时会记录在这里；也可新建角色并写入核心身份，之后可在版本历史中回滚。',
              accent: GColors.violet,
            )
          else
            for (var i = 0; i < roles.length; i++) ...[
              if (i > 0) const SizedBox(height: 9),
              _RoleCard(role: roles[i]),
            ],
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ history
  Widget _buildHistoryPanel() {
    final history = widget.history;
    return FeaturePanel(
      accent: GColors.cyan,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            '版本历史',
            subtitle: 'History · 回滚会恢复到该次变更之前的快照并生成新版本',
            icon: Icons.history_rounded,
            accent: GColors.cyan,
            trailing: PillBadge(
              '${history.length} 条',
              color: GColors.cyan,
              dense: true,
            ),
          ),
          const SizedBox(height: 10),
          if (history.isEmpty)
            const EmptyStateView(
              icon: Icons.history_toggle_off_rounded,
              title: '暂无版本历史',
              hint: '保存人格参数、编辑核心自我或设定长期角色后，每次变更都会生成版本快照；可在这里回滚到历史状态。',
              accent: GColors.cyan,
            )
          else
            for (var i = 0; i < history.length; i++) ...[
              if (i > 0) const SizedBox(height: 9),
              _HistoryCard(
                item: history[i],
                busy: _busy.contains(
                  'rollback:${asInt(history[i]['version'], 0)}',
                ),
                onRollback: () => _rollback(history[i]),
              ),
            ],
          if (history.isNotEmpty) ...[
            const SizedBox(height: 9),
            const Text(
              '回滚接口：POST /api/persona/rollback {version}（hub 读取 version 字段）；可在审计「系统与事件」中查看 persona_rollback 事件。',
              style: TextStyle(
                fontSize: 10.5,
                color: GColors.muted,
                height: 1.5,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ProposalCard extends StatelessWidget {
  final Map<String, dynamic> proposal;
  final bool pending;
  final bool busy;
  final VoidCallback? onApprove;
  final VoidCallback? onReject;

  const _ProposalCard({
    required this.proposal,
    required this.pending,
    required this.busy,
    required this.onApprove,
    required this.onReject,
  });

  @override
  Widget build(BuildContext context) {
    final id = asStr(proposal['id']);
    final group = asStr(proposal['group']);
    final field = asStr(proposal['field']);
    final oldValue = proposal['old_value'];
    final newValue = proposal['new_value'];
    final reason = asStr(proposal['reason']);
    final evidence = asStringList(proposal['evidence']);
    final mode = asStr(proposal['mode']);
    final threadId = asStr(proposal['thread_id']);
    final status = asStr(proposal['status'], 'pending');
    final createdAt = fmtDateTime(proposal['created_at']);
    final resolvedAt = proposal['resolved_at'];
    final sc = statusColor(status);

    return GlassCard(
      accent: pending ? GColors.amber : GColors.muted,
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: (pending ? GColors.amber : GColors.muted).withValues(
                    alpha: 0.12,
                  ),
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(
                    color: (pending ? GColors.amber : GColors.muted).withValues(
                      alpha: 0.3,
                    ),
                  ),
                ),
                child: Icon(
                  pending
                      ? Icons.hourglass_top_rounded
                      : Icons.fact_check_outlined,
                  size: 14,
                  color: pending ? GColors.amber : GColors.muted,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${personaGroupTitle(group)} · ${personaFieldLabel(group, field)}',
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: GColors.text,
                        height: 1.3,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '$group.$field${mode.isNotEmpty ? ' · $mode' : ''}${threadId.isNotEmpty ? ' · 会话 ${threadId.length > 12 ? '${threadId.substring(0, 12)}…' : threadId}' : ''}',
                      style: const TextStyle(
                        fontSize: 10,
                        color: GColors.muted,
                        fontFamily: 'Consolas',
                        height: 1.4,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              PillBadge(statusLabel(status), color: sc, dense: true),
            ],
          ),
          const SizedBox(height: 9),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _ValueBox(
                  label: '原值',
                  value: formatPersonaValue(oldValue, maxLen: 150),
                  color: GColors.muted,
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 6,
                  vertical: 12,
                ),
                child: Icon(
                  Icons.arrow_forward_rounded,
                  size: 14,
                  color: GColors.amber.withValues(alpha: 0.85),
                ),
              ),
              Expanded(
                child: _ValueBox(
                  label: '新值',
                  value: formatPersonaValue(newValue, maxLen: 150),
                  color: pending ? GColors.amber : sc,
                ),
              ),
            ],
          ),
          if (reason.isNotEmpty) ...[
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.only(top: 1.5),
                  child: Icon(
                    Icons.format_quote_rounded,
                    size: 13,
                    color: GColors.muted,
                  ),
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    reason,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: GColors.textSoft,
                      height: 1.5,
                    ),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 5,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                '创建 $createdAt',
                style: const TextStyle(fontSize: 10.5, color: GColors.muted),
              ),
              if (resolvedAt != null)
                Text(
                  '处理 ${fmtDateTime(resolvedAt)}',
                  style: const TextStyle(fontSize: 10.5, color: GColors.muted),
                ),
              if (id.isNotEmpty)
                Text(
                  'ID $id',
                  style: const TextStyle(
                    fontSize: 10,
                    color: GColors.muted,
                    fontFamily: 'Consolas',
                  ),
                ),
            ],
          ),
          if (evidence.isNotEmpty) ...[
            const SizedBox(height: 7),
            Wrap(
              spacing: 5,
              runSpacing: 5,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Text(
                  '证据',
                  style: TextStyle(fontSize: 10, color: GColors.muted),
                ),
                for (final e in evidence.take(4))
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.04),
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: 0.1),
                      ),
                    ),
                    child: Text(
                      e.length > 34 ? '${e.substring(0, 34)}…' : e,
                      style: const TextStyle(
                        fontSize: 10,
                        color: GColors.textSoft,
                        fontFamily: 'Consolas',
                      ),
                    ),
                  ),
              ],
            ),
          ],
          if (pending && onApprove != null && onReject != null) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                const Expanded(
                  child: Text(
                    '批准后立即应用并写入版本历史',
                    style: TextStyle(
                      fontSize: 10.5,
                      color: GColors.muted,
                      height: 1.4,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                GradientButton(
                  key: Key('persona_proposal_reject_$id'),
                  label: '拒绝',
                  icon: Icons.close_rounded,
                  accent: GColors.coral,
                  compact: true,
                  onPressed: busy ? null : onReject,
                ),
                const SizedBox(width: 7),
                GradientButton(
                  key: Key('persona_proposal_approve_$id'),
                  label: busy ? '处理中…' : '批准并应用',
                  icon: busy ? null : Icons.check_rounded,
                  primary: true,
                  accent: GColors.mint,
                  compact: true,
                  onPressed: busy ? null : onApprove,
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _ValueBox extends StatelessWidget {
  final String label;
  final String value;
  final Color color;

  const _ValueBox({
    required this.label,
    required this.value,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.03),
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: color.withValues(alpha: 0.22)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 9.5,
              fontWeight: FontWeight.w700,
              color: color,
              letterSpacing: 0.4,
            ),
          ),
          const SizedBox(height: 3),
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

class _RoleCard extends StatelessWidget {
  final Map<String, dynamic> role;

  const _RoleCard({required this.role});

  @override
  Widget build(BuildContext context) {
    // Rows from /api/persona carry role data nested under `role`; the
    // promote-role response returns a flat object. Accept both shapes.
    final nested = asMap(role['role']);
    final name = asStr(role['name']).isNotEmpty
        ? asStr(role['name'])
        : asStr(nested['name']);
    final detail = asStr(role['detail']).isNotEmpty
        ? asStr(role['detail'])
        : asStr(nested['detail']);
    final cue = asStr(role['cue']).isNotEmpty
        ? asStr(role['cue'])
        : asStr(nested['cue']);
    final status = asStr(role['status'], 'active');
    final threadId = asStr(role['thread_id']);
    final id = asStr(role['id']);
    final promotedAt = fmtDateTime(role['promoted_at']);
    final sc = statusColor(status);

    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.03),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: GColors.violet.withValues(alpha: 0.2)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: LinearGradient(
                    colors: [
                      GColors.violet.withValues(alpha: 0.5),
                      GColors.pink.withValues(alpha: 0.4),
                    ],
                  ),
                  border: Border.all(
                    color: GColors.violet.withValues(alpha: 0.5),
                  ),
                ),
                child: const Icon(
                  Icons.theater_comedy_rounded,
                  size: 16,
                  color: GColors.text,
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name.isEmpty ? '未命名角色' : name,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        color: GColors.text,
                        height: 1.3,
                      ),
                    ),
                    if (detail.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(
                        detail,
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: GColors.textSoft,
                          height: 1.5,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 6),
              PillBadge(roleStatusLabel(status), color: sc, dense: true),
            ],
          ),
          if (cue.isNotEmpty) ...[
            const SizedBox(height: 7),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.bolt_rounded,
                    size: 12,
                    color: GColors.amber,
                  ),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    '触发线索：$cue',
                    style: const TextStyle(
                      fontSize: 11,
                      color: GColors.muted,
                      height: 1.45,
                    ),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 7),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              if (threadId.isNotEmpty)
                Text(
                  '会话 ${threadId.length > 14 ? '${threadId.substring(0, 14)}…' : threadId}',
                  style: const TextStyle(fontSize: 10, color: GColors.muted),
                ),
              Text(
                '设定 $promotedAt',
                style: const TextStyle(fontSize: 10, color: GColors.muted),
              ),
              if (id.isNotEmpty)
                Text(
                  'ID $id',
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
}

String roleStatusLabel(String status) {
  switch (status) {
    case 'active':
      return '长期生效';
    case 'pending':
      return '待确认';
    case 'rolled_back':
      return '已回滚';
    default:
      return statusLabel(status);
  }
}

class _HistoryCard extends StatelessWidget {
  final Map<String, dynamic> item;
  final bool busy;
  final VoidCallback onRollback;

  const _HistoryCard({
    required this.item,
    required this.busy,
    required this.onRollback,
  });

  @override
  Widget build(BuildContext context) {
    final version = asInt(item['version'], 0);
    final group = asStr(item['group'], 'all');
    final field = asStr(item['field']);
    final oldValue = item['old_value'];
    final newValue = item['new_value'];
    final reason = asStr(item['reason']);
    final mode = asStr(item['mode']);
    final by = asStr(item['changed_by']);
    final at = fmtDateTime(item['changed_at']);
    final isRollback = group == 'all' || field == 'rollback';
    final isSnapshotRestore = mode == 'rollback';

    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.03),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: GColors.cyan.withValues(alpha: 0.16)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                decoration: BoxDecoration(
                  color: GColors.cyan.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(7),
                  border: Border.all(
                    color: GColors.cyan.withValues(alpha: 0.32),
                  ),
                ),
                child: Text(
                  'v$version',
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    color: GColors.cyan,
                    fontFamily: 'Consolas',
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      isRollback
                          ? '全量快照回滚'
                          : '${personaGroupTitle(group)} · ${personaFieldLabel(group, field)}',
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: GColors.text,
                        height: 1.3,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '$at${by.isNotEmpty ? ' · $by' : ''}${mode.isNotEmpty ? ' · $mode' : ''}${isSnapshotRestore ? ' · 由回滚生成' : ''}',
                      style: const TextStyle(
                        fontSize: 10,
                        color: GColors.muted,
                        height: 1.4,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _ValueBox(
                  label: isRollback ? '回滚前配置' : '变更前',
                  value: isRollback
                      ? '完整人格配置快照'
                      : formatPersonaValue(oldValue, maxLen: 110),
                  color: GColors.muted,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _ValueBox(
                  label: isRollback ? '恢复的快照' : '变更后',
                  value: isRollback
                      ? '恢复为历史版本配置'
                      : formatPersonaValue(newValue, maxLen: 110),
                  color: GColors.cyan,
                ),
              ),
            ],
          ),
          if (reason.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              '理由：$reason',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 10.5,
                color: GColors.muted,
                height: 1.45,
              ),
            ),
          ],
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: Text(
                  '回滚将恢复到 v$version 变更前的快照并生成新版本',
                  style: const TextStyle(
                    fontSize: 10,
                    color: GColors.muted,
                    height: 1.4,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              GradientButton(
                key: Key('persona_rollback_$version'),
                label: busy ? '回滚中…' : '回滚到此版本前',
                icon: busy ? null : Icons.undo_rounded,
                accent: GColors.amber,
                compact: true,
                onPressed: busy ? null : onRollback,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _RoleDialog extends StatefulWidget {
  const _RoleDialog();

  @override
  State<_RoleDialog> createState() => _RoleDialogState();
}

class _RoleDialogState extends State<_RoleDialog> {
  final _name = TextEditingController();
  final _detail = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _detail.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _error = '请填写角色名称');
      return;
    }
    Navigator.of(context).pop({'name': name, 'detail': _detail.text.trim()});
  }

  @override
  Widget build(BuildContext context) {
    return GalaxyDialog(
      title: '新建长期角色',
      subtitle: 'Promote Role · 确认后会同步人格核心 identity 并写入版本历史',
      icon: Icons.theater_comedy_rounded,
      accent: GColors.violet,
      width: 560,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          style: TextButton.styleFrom(foregroundColor: GColors.textSoft),
          child: const Text('取消'),
        ),
        GradientButton(
          key: const Key('persona_role_submit'),
          label: '下一步：确认设定',
          icon: Icons.arrow_forward_rounded,
          primary: true,
          accent: GColors.violet,
          onPressed: _submit,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LabeledField(
            label: '角色名称 name',
            required: true,
            hint: '≤80 字符，会成为核心身份',
            child: TextField(
              key: const Key('persona_role_name'),
              controller: _name,
              autofocus: true,
              maxLength: 80,
              style: const TextStyle(color: GColors.text, fontSize: 13.5),
              decoration: const InputDecoration(
                hintText: '例如：星图向导 / 深夜树洞',
                counterText: '',
              ),
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
              onSubmitted: (_) => _submit(),
            ),
          ),
          const SizedBox(height: 12),
          LabeledField(
            label: '角色说明 detail',
            hint: '可选，≤150 字符',
            child: TextField(
              key: const Key('persona_role_detail'),
              controller: _detail,
              maxLines: 3,
              maxLength: 150,
              style: const TextStyle(color: GColors.text, fontSize: 13),
              decoration: const InputDecoration(
                hintText: '说明这个角色在什么场景下出现、如何说话',
                counterText: '',
              ),
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 6),
            Text(
              _error!,
              style: const TextStyle(fontSize: 12, color: GColors.coral),
            ),
          ],
          const SizedBox(height: 8),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: GColors.amber.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: GColors.amber.withValues(alpha: 0.25)),
            ),
            child: const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.info_outline_rounded,
                  size: 14,
                  color: GColors.amber,
                ),
                SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '下一步会再次确认：设为长期角色会把人格核心 identity 更新为角色名，并生成版本历史；可在「版本历史」中回滚。',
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
        ],
      ),
    );
  }
}
