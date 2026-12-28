import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/dialogs.dart';
import 'package:galaxy_ui/ui/features/models/models_payloads.dart';

/// One selectable route (`provider::model`) shown in the bulk-set dialog.
///
/// Mirrors the option universe of the page's route selects (`/v1/models` +
/// Provider model catalog + existing non-empty routes), already deduped and
/// sorted by the caller.
class BulkModelOption {
  final String key;
  final String provider;
  final String model;
  final bool isMain;
  final List<String> roles;
  final String source;

  const BulkModelOption({
    required this.key,
    required this.provider,
    required this.model,
    this.isMain = false,
    this.roles = const [],
    this.source = 'gateway',
  });
}

/// Scope of the one-click bulk assignment.
enum BulkSetScope {
  /// Main model + every agent (overwrites existing agent assignments).
  all,

  /// Only agents whose current model is empty; main and assigned agents stay.
  unassigned,
}

/// Confirmed selection handed to the page after a successful bulk apply.
class BulkSetRequest {
  final String provider;
  final String model;

  /// `provider::model` (or bare model when the provider is empty).
  final String routeKey;

  /// Normalized reasoning effort; `''` means "default".
  final String effort;
  final BulkSetScope scope;

  /// Agents the patch should cover (all agents, or only unassigned ones).
  final List<String> targetAgentNames;

  const BulkSetRequest({
    required this.provider,
    required this.model,
    required this.routeKey,
    required this.effort,
    required this.scope,
    required this.targetAgentNames,
  });
}

/// Saves the bulk selection. Returns `null` on success, or a user-facing error
/// message on failure (shown inline in the dialog; the dialog stays open).
typedef BulkSetSaver = Future<String?> Function(BulkSetRequest request);

/// Opens the "一键设置全部模型" dialog. Resolves to the applied [BulkSetRequest]
/// when the save succeeded and the dialog closed; `null` when cancelled.
Future<BulkSetRequest?> showBulkSetDialog(
  BuildContext context, {
  required List<BulkModelOption> options,
  required List<String> agentNames,
  required Map<String, String> currentAgentModels,
  required BulkSetSaver onApply,
}) {
  return showDialog<BulkSetRequest>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.62),
    builder: (ctx) => BulkSetDialog(
      options: options,
      agentNames: agentNames,
      currentAgentModels: currentAgentModels,
      onApply: onApply,
    ),
  );
}

class BulkSetDialog extends StatefulWidget {
  final List<BulkModelOption> options;
  final List<String> agentNames;

  /// Agent name -> current model (empty string = unassigned / fallback rules).
  final Map<String, String> currentAgentModels;
  final BulkSetSaver onApply;

  const BulkSetDialog({
    super.key,
    required this.options,
    required this.agentNames,
    required this.currentAgentModels,
    required this.onApply,
  });

  @override
  State<BulkSetDialog> createState() => _BulkSetDialogState();
}

class _BulkSetDialogState extends State<BulkSetDialog> {
  late final List<String> _names;
  late final List<String> _unassigned;

  String _modelKey = '';
  String _effort = '';
  BulkSetScope _scope = BulkSetScope.all;
  bool _applying = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _names = uniqueAgentNames(widget.agentNames);
    _unassigned = unassignedAgentNames(
      agentNames: _names,
      currentAgentModels: widget.currentAgentModels,
    );
  }

  BulkModelOption? get _selected {
    for (final o in widget.options) {
      if (o.key == _modelKey) return o;
    }
    return null;
  }

  bool get _canApply {
    if (_applying) return false;
    if (_selected == null) return false;
    if (_scope == BulkSetScope.unassigned && _unassigned.isEmpty) return false;
    return true;
  }

  /// Preview sentence for the current selection; kept deterministic so the
  /// user sees exactly what the patch will write.
  String get _previewText {
    final sel = _selected;
    if (sel == null) {
      return widget.options.isEmpty
          ? '暂无可选模型：请先配置 Provider 或刷新页面后重试'
          : '请选择要应用的模型';
    }
    final effortLabel = reasoningEffortLabel(_effort, bulk: true);
    if (_scope == BulkSetScope.unassigned) {
      if (_unassigned.isEmpty) return '没有未指定的代理，无需应用';
      return '仅将 ${_unassigned.length} 个未指定代理 设为 ${sel.key} · 思考强度 $effortLabel；主模型与已分配代理保持不变';
    }
    return '将把 主模型 + ${_names.length} 个代理 设为 ${sel.key} · 思考强度 $effortLabel';
  }

  Future<void> _apply() async {
    if (!_canApply) return;
    final sel = _selected!;
    final targets = _scope == BulkSetScope.all
        ? List<String>.from(_names)
        : List<String>.from(_unassigned);
    final request = BulkSetRequest(
      provider: sel.provider,
      model: sel.model,
      routeKey: sel.key,
      effort: normalizeReasoningEffort(_effort),
      scope: _scope,
      targetAgentNames: targets,
    );
    setState(() {
      _applying = true;
      _error = null;
    });
    String? failure;
    try {
      failure = await widget.onApply(request);
    } catch (e) {
      final msg = e.toString().replaceFirst('Exception: ', '').trim();
      failure = msg.isEmpty ? '应用失败，请稍后重试' : msg;
    }
    if (!mounted) return;
    if (failure != null && failure.isNotEmpty) {
      setState(() {
        _applying = false;
        _error = failure;
      });
      return;
    }
    Navigator.of(context).pop(request);
  }

  @override
  Widget build(BuildContext context) {
    final selected = _selected;
    final canApply = _canApply;
    final previewColor = canApply ? GColors.amber : GColors.muted;
    return PopScope(
      canPop: !_applying,
      child: GalaxyDialog(
        key: const Key('models_bulk_dialog'),
        title: '一键设置全部模型',
        subtitle:
            '一次请求写入主模型与代理路由（POST /api/model-assignments）· 应用后自动重新加载配置，未保存的单行修改会被覆盖',
        icon: Icons.auto_awesome_rounded,
        accent: GColors.amber,
        width: 600,
        actions: [
          TextButton(
            key: const Key('models_bulk_cancel'),
            onPressed: _applying ? null : () => Navigator.of(context).pop(),
            style: TextButton.styleFrom(foregroundColor: GColors.textSoft),
            child: const Text('取消'),
          ),
          GradientButton(
            key: const Key('models_bulk_apply'),
            label: _applying ? '应用中…' : '应用到全部',
            icon: _applying ? null : Icons.auto_awesome_rounded,
            primary: true,
            accent: GColors.amber,
            onPressed: canApply ? _apply : null,
          ),
        ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: _FieldLabel(
                    label: '选择模型',
                    hint: '来自 /v1/models、Provider 目录与当前路由',
                  ),
                ),
                const SizedBox(width: 12),
                const SizedBox(width: 138, child: _FieldLabel(label: '思考强度')),
              ],
            ),
            const SizedBox(height: 7),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: _BulkModelDropdown(
                    fieldKey: const Key('models_bulk_model'),
                    value: _modelKey,
                    options: widget.options,
                    enabled: !_applying,
                    onChanged: (v) => setState(() {
                      _modelKey = v;
                      _error = null;
                    }),
                  ),
                ),
                const SizedBox(width: 12),
                SizedBox(
                  width: 138,
                  child: _BulkEffortDropdown(
                    fieldKey: const Key('models_bulk_effort'),
                    value: _effort,
                    enabled: !_applying,
                    onChanged: (v) => setState(() {
                      _effort = v;
                      _error = null;
                    }),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            const _FieldLabel(label: '应用范围'),
            const SizedBox(height: 7),
            _ScopeTile(
              key: const Key('models_bulk_scope_all'),
              selected: _scope == BulkSetScope.all,
              icon: Icons.auto_awesome_rounded,
              title: '全部：主模型 + ${_names.length} 个代理',
              subtitle: _names.isEmpty
                  ? '写入主模型；当前没有可分配的代理'
                  : '主模型与全部 ${_names.length} 个代理统一设为所选模型与思考强度（覆盖现有分配）',
              enabled: !_applying,
              onTap: () => setState(() {
                _scope = BulkSetScope.all;
                _error = null;
              }),
            ),
            const SizedBox(height: 7),
            _ScopeTile(
              key: const Key('models_bulk_scope_unassigned'),
              selected: _scope == BulkSetScope.unassigned,
              icon: Icons.filter_alt_rounded,
              title: '仅未指定的代理（保留已分配）',
              subtitle: _unassigned.isEmpty
                  ? '当前没有未指定的代理；主模型与已分配代理保持不变'
                  : '只设置 ${_unassigned.length} 个未指定代理；主模型与已分配代理保持不变',
              enabled: !_applying,
              onTap: () => setState(() {
                _scope = BulkSetScope.unassigned;
                _error = null;
              }),
            ),
            const SizedBox(height: 14),
            Container(
              key: const Key('models_bulk_preview'),
              padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
              decoration: BoxDecoration(
                color: previewColor.withValues(alpha: 0.07),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: previewColor.withValues(alpha: 0.26),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.preview_rounded, size: 15, color: previewColor),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _previewText,
                          key: const Key('models_bulk_preview_text'),
                          style: TextStyle(
                            fontSize: 12,
                            color: canApply ? GColors.text : GColors.muted,
                            height: 1.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (selected != null) ...[
                          const SizedBox(height: 3),
                          Text(
                            _scope == BulkSetScope.unassigned
                                ? '仅提交未指定代理的 agents 字段；主模型不写入本次请求。'
                                : '提交 main（mode=model）+ 全部代理的显式 agents 映射，一次写入。',
                            style: const TextStyle(
                              fontSize: 10.5,
                              color: GColors.muted,
                              height: 1.45,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Container(
                key: const Key('models_bulk_error'),
                padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
                decoration: BoxDecoration(
                  color: GColors.coral.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(11),
                  border: Border.all(
                    color: GColors.coral.withValues(alpha: 0.4),
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(
                      Icons.error_outline_rounded,
                      size: 16,
                      color: GColors.coral,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _error!,
                        style: const TextStyle(
                          fontSize: 12,
                          color: GColors.coral,
                          height: 1.5,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _FieldLabel extends StatelessWidget {
  final String label;
  final String? hint;

  const _FieldLabel({required this.label, this.hint});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Text(
          label,
          style: const TextStyle(
            fontSize: 12.5,
            color: GColors.textSoft,
            fontWeight: FontWeight.w600,
          ),
        ),
        if (hint != null) ...[
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              hint!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 10.5, color: GColors.muted),
            ),
          ),
        ],
      ],
    );
  }
}

class _BulkModelDropdown extends StatelessWidget {
  final Key? fieldKey;
  final String value;
  final List<BulkModelOption> options;
  final bool enabled;
  final ValueChanged<String> onChanged;

  const _BulkModelDropdown({
    this.fieldKey,
    required this.value,
    required this.options,
    required this.enabled,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final selected = options.any((o) => o.key == value) ? value : '';
    return Container(
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: (kDesktopMinimal ? const Color(0xFF17191D) : const Color(0xFF101A36)).withValues(alpha: 0.9),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: selected.isEmpty
              ? GColors.amber.withValues(alpha: 0.26)
              : GColors.amber.withValues(alpha: 0.46),
        ),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          key: fieldKey,
          value: selected,
          isExpanded: true,
          isDense: true,
          dropdownColor: kDesktopMinimal ? const Color(0xFF17191D) : const Color(0xFF101A36),
          borderRadius: BorderRadius.circular(12),
          menuMaxHeight: 320,
          icon: Icon(
            Icons.expand_more_rounded,
            size: 18,
            color: GColors.amber.withValues(alpha: enabled ? 0.9 : 0.4),
          ),
          style: const TextStyle(
            fontSize: 12.5,
            color: GColors.text,
            fontFamily: 'Consolas',
            fontWeight: FontWeight.w600,
          ),
          selectedItemBuilder: (context) => [
            const Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '请选择模型',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: GColors.muted,
                  fontFamily: 'Microsoft YaHei',
                ),
              ),
            ),
            for (final o in options)
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  o.key,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontFamily: 'Consolas',
                    fontWeight: FontWeight.w700,
                    color: o.isMain ? GColors.amber : GColors.text,
                  ),
                ),
              ),
          ],
          items: [
            const DropdownMenuItem<String>(
              value: '',
              child: Text(
                '请选择模型',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: GColors.muted,
                  fontFamily: 'Microsoft YaHei',
                ),
              ),
            ),
            for (final o in options)
              DropdownMenuItem<String>(
                value: o.key,
                child: Row(
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: o.isMain
                            ? GColors.amber
                            : (o.source == 'assignment'
                                  ? GColors.coral
                                  : GColors.cyan),
                      ),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        o.key,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontFamily: 'Consolas',
                          fontWeight: FontWeight.w600,
                          color: o.isMain ? GColors.amber : GColors.text,
                        ),
                      ),
                    ),
                    if (o.isMain) ...[
                      const SizedBox(width: 4),
                      const PillBadge(
                        'MAIN',
                        color: GColors.amber,
                        dense: true,
                      ),
                    ],
                    if (o.roles.any((r) => r.startsWith('agent:'))) ...[
                      const SizedBox(width: 4),
                      const PillBadge(
                        'agent',
                        color: GColors.violet,
                        dense: true,
                      ),
                    ],
                  ],
                ),
              ),
          ],
          onChanged: enabled ? (v) => onChanged(v ?? '') : null,
        ),
      ),
    );
  }
}

class _BulkEffortDropdown extends StatelessWidget {
  final Key? fieldKey;
  final String value;
  final bool enabled;
  final ValueChanged<String> onChanged;

  const _BulkEffortDropdown({
    this.fieldKey,
    required this.value,
    required this.enabled,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final keys = kReasoningEffortValues;
    final selected = keys.contains(value) ? value : '';
    return Container(
      height: 40,
      padding: const EdgeInsets.only(left: 9, right: 2),
      decoration: BoxDecoration(
        color: (kDesktopMinimal ? const Color(0xFF17191D) : const Color(0xFF101A36)).withValues(alpha: 0.9),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          key: fieldKey,
          value: selected,
          isExpanded: true,
          isDense: true,
          dropdownColor: kDesktopMinimal ? const Color(0xFF17191D) : const Color(0xFF101A36),
          borderRadius: BorderRadius.circular(12),
          icon: const Icon(
            Icons.expand_more_rounded,
            size: 16,
            color: GColors.muted,
          ),
          style: const TextStyle(
            fontSize: 11.5,
            color: GColors.text,
            fontFamily: 'Consolas',
            fontWeight: FontWeight.w600,
          ),
          selectedItemBuilder: (context) => [
            for (final k in keys)
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  kBulkReasoningEffortLabels[k] ?? k,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: k.isEmpty ? GColors.textSoft : GColors.amber,
                    fontFamily: k.isEmpty ? 'Microsoft YaHei' : 'Consolas',
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
          ],
          items: [
            for (final k in keys)
              DropdownMenuItem<String>(
                value: k,
                child: Row(
                  children: [
                    Icon(
                      k.isEmpty
                          ? Icons.bolt_rounded
                          : Icons.psychology_alt_rounded,
                      size: 12,
                      color: k.isEmpty ? GColors.muted : GColors.amber,
                    ),
                    const SizedBox(width: 5),
                    Text(
                      kBulkReasoningEffortLabels[k] ?? k,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: k.isEmpty ? GColors.textSoft : GColors.amber,
                        fontFamily: k.isEmpty ? 'Microsoft YaHei' : 'Consolas',
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
          ],
          onChanged: enabled ? (v) => onChanged(v ?? '') : null,
        ),
      ),
    );
  }
}

class _ScopeTile extends StatelessWidget {
  final bool selected;
  final IconData icon;
  final String title;
  final String subtitle;
  final bool enabled;
  final VoidCallback onTap;

  const _ScopeTile({
    super.key,
    required this.selected,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.enabled,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final accent = selected ? GColors.amber : GColors.muted;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: enabled ? onTap : null,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
        decoration: BoxDecoration(
          color: selected
              ? GColors.amber.withValues(alpha: 0.09)
              : Colors.white.withValues(alpha: 0.025),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected
                ? GColors.amber.withValues(alpha: 0.46)
                : Colors.white.withValues(alpha: 0.09),
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Container(
                width: 16,
                height: 16,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: selected ? GColors.amber : GColors.muted,
                    width: 1.6,
                  ),
                ),
                child: selected
                    ? Center(
                        child: Container(
                          width: 8,
                          height: 8,
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            color: GColors.amber,
                          ),
                        ),
                      )
                    : null,
              ),
            ),
            const SizedBox(width: 9),
            Icon(icon, size: 15, color: accent),
            const SizedBox(width: 7),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: selected ? GColors.text : GColors.textSoft,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: const TextStyle(
                      fontSize: 10.5,
                      color: GColors.muted,
                      height: 1.45,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
