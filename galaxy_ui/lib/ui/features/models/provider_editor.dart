import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/dialogs.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';

/// Opens the provider add/edit dialog. Returns true when the provider catalog
/// was updated successfully. The dialog never reads or submits any literal
/// API key: only `api_key_env` (environment variable name) is editable.
Future<bool> showProviderEditor(
  BuildContext context, {
  Map<String, dynamic>? existing,
  List<String> existingIds = const [],
}) async {
  final saved = await showDialog<bool>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.62),
    builder: (ctx) =>
        _ProviderEditorDialog(existing: existing, existingIds: existingIds),
  );
  return saved ?? false;
}

class _ProviderEditorDialog extends StatefulWidget {
  final Map<String, dynamic>? existing;
  final List<String> existingIds;

  const _ProviderEditorDialog({this.existing, this.existingIds = const []});

  @override
  State<_ProviderEditorDialog> createState() => _ProviderEditorDialogState();
}

class _ProviderEditorDialogState extends State<_ProviderEditorDialog> {
  late final TextEditingController _id;
  late final TextEditingController _displayName;
  late final TextEditingController _baseUrl;
  late final TextEditingController _apiKeyEnv;
  late final TextEditingController _models;

  bool _saving = false;
  String? _error;

  bool get _isEdit => widget.existing != null;

  @override
  void initState() {
    super.initState();
    final e = widget.existing ?? const <String, dynamic>{};
    _id = TextEditingController(text: asStr(e['id']));
    _displayName = TextEditingController(text: asStr(e['display_name']));
    _baseUrl = TextEditingController(text: asStr(e['base_url']));
    _apiKeyEnv = TextEditingController(text: asStr(e['api_key_env']));
    _models = TextEditingController(
      text: asMapList(e['models'])
          .map((m) => asStr(m['id']))
          .where((s) => s.isNotEmpty)
          .join(', '),
    );
  }

  @override
  void dispose() {
    _id.dispose();
    _displayName.dispose();
    _baseUrl.dispose();
    _apiKeyEnv.dispose();
    _models.dispose();
    super.dispose();
  }

  String _friendlyError(Object e) =>
      e.toString().replaceFirst('Exception: ', '');

  List<String> _parseModels() {
    final seen = <String>{};
    final out = <String>[];
    for (final raw in _models.text.split(RegExp(r'[,，\n]'))) {
      final id = raw.trim();
      if (id.isNotEmpty && seen.add(id)) out.add(id);
    }
    return out;
  }

  String? _validate() {
    final id = _id.text.trim();
    final base = _baseUrl.text.trim();
    final env = _apiKeyEnv.text.trim();
    if (id.isEmpty) return 'Provider ID 不能为空';
    if (!RegExp(r'^[A-Za-z0-9_.-]{1,40}$').hasMatch(id)) {
      return 'Provider ID 只能包含字母、数字、下划线、连字符与点，长度 1–40';
    }
    if (!_isEdit && widget.existingIds.contains(id)) {
      return 'Provider ID「$id」已存在，请直接编辑该 Provider 或更换 ID';
    }
    if (base.isEmpty) return 'Base URL 不能为空';
    if (!base.startsWith('http://') && !base.startsWith('https://')) {
      return 'Base URL 必须以 http:// 或 https:// 开头';
    }
    if (env.isNotEmpty && !RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(env)) {
      return 'api_key_env 必须是合法的环境变量名（字母/数字/下划线，且不以数字开头）';
    }
    return null;
  }

  Future<void> _submit() async {
    if (_saving) return;
    final app = AppScope.of(context, listen: false);
    final invalid = _validate();
    if (invalid != null) {
      setState(() => _error = invalid);
      return;
    }
    final id = _id.text.trim();
    final display = _displayName.text.trim();
    final body = <String, dynamic>{
      'id': id,
      'display_name': display.isEmpty ? id : display,
      'base_url': _baseUrl.text.trim(),
      'api_key_env': _apiKeyEnv.text.trim(),
      'models': [
        for (final m in _parseModels()) {'id': m},
      ],
      // Intentionally never sends api_key / api_key_value: the Hub rejects
      // literal keys and only stores the environment variable name.
    };
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final res = await app.repo.saveModelProviders(body);
      if (!mounted) return;
      if (res['ok'] == false) {
        final msg = asStr(res['error'], '服务端拒绝了该 Provider 配置');
        setState(() {
          _saving = false;
          _error = msg;
        });
        app.toast('保存 Provider 失败：$msg', kind: ToastKind.error);
        return;
      }
      app.toast(
        _isEdit ? 'Provider「$id」已更新' : 'Provider「$id」已添加',
        kind: ToastKind.success,
      );
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      final msg = _friendlyError(e);
      setState(() {
        _saving = false;
        _error = msg;
      });
      app.toast('保存 Provider 失败：$msg', kind: ToastKind.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final e = widget.existing ?? const <String, dynamic>{};
    final configured = asBool(e['api_key_configured']);
    final localNoKey = asBool(e['local_no_key']);
    final env = asStr(e['api_key_env']);
    return GalaxyDialog(
      title: _isEdit ? '编辑 Provider' : '新增 Provider',
      subtitle: '直连 Provider 目录 · 仅维护 base_url、api_key_env 与模型清单',
      icon: Icons.dns_rounded,
      accent: GColors.amber,
      width: 620,
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          style: TextButton.styleFrom(foregroundColor: GColors.textSoft),
          child: const Text('取消'),
        ),
        GradientButton(
          key: const Key('models_save_provider'),
          label: _saving ? '保存中…' : (_isEdit ? '保存修改' : '添加 Provider'),
          icon: _saving ? null : Icons.save_rounded,
          primary: true,
          accent: GColors.amber,
          onPressed: _saving ? null : _submit,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
            decoration: BoxDecoration(
              color: GColors.amber.withValues(alpha: 0.07),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: GColors.amber.withValues(alpha: 0.24)),
            ),
            child: const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.shield_outlined, size: 16, color: GColors.amber),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '安全约束：界面只维护环境变量名 api_key_env，不读取、不展示、不提交任何明文 API Key。密钥需由 Hub 服务端进程环境变量提供，Hub 只保存变量名。',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: GColors.textSoft,
                      height: 1.5,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (_isEdit) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Text(
                  '当前服务端密钥状态',
                  style: TextStyle(fontSize: 11.5, color: GColors.muted),
                ),
                if (localNoKey)
                  const PillBadge(
                    '本地直连 · 无需密钥',
                    color: GColors.sky,
                    icon: Icons.lan_rounded,
                    dense: true,
                  )
                else if (configured)
                  PillBadge(
                    '已配置${env.isEmpty ? '' : ' · $env'}',
                    color: GColors.mint,
                    icon: Icons.verified_user_rounded,
                    dense: true,
                  )
                else
                  PillBadge(
                    '未配置${env.isEmpty ? ' · 未指定环境变量' : ' · $env'}',
                    color: GColors.amber,
                    icon: Icons.key_off_rounded,
                    dense: true,
                  ),
              ],
            ),
          ],
          const SizedBox(height: 14),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: LabeledField(
                  label: 'Provider ID',
                  required: true,
                  hint: _isEdit ? '创建后不可修改' : '如 opendesign',
                  child: TextField(
                    key: const Key('provider_id_input'),
                    controller: _id,
                    enabled: !_isEdit && !_saving,
                    textInputAction: TextInputAction.next,
                    decoration: InputDecoration(
                      hintText: 'provider-id',
                      hintStyle: const TextStyle(
                        color: GColors.muted,
                        fontSize: 13,
                      ),
                      suffixIcon: _isEdit
                          ? const Icon(
                              Icons.lock_outline_rounded,
                              size: 16,
                              color: GColors.muted,
                            )
                          : null,
                    ),
                    style: const TextStyle(
                      color: GColors.text,
                      fontSize: 13.5,
                      fontFamily: 'Consolas',
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: LabeledField(
                  label: '显示名称',
                  hint: '用于界面展示',
                  child: TextField(
                    key: const Key('provider_display_name_input'),
                    controller: _displayName,
                    enabled: !_saving,
                    textInputAction: TextInputAction.next,
                    decoration: const InputDecoration(
                      hintText: '如 OpenDesign 直连',
                    ),
                    style: const TextStyle(color: GColors.text, fontSize: 13.5),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          LabeledField(
            label: 'Base URL',
            required: true,
            hint: 'OpenAI 兼容端点，如 https://api.example.com/v1',
            child: TextField(
              key: const Key('provider_base_url_input'),
              controller: _baseUrl,
              enabled: !_saving,
              textInputAction: TextInputAction.next,
              decoration: const InputDecoration(hintText: 'https://host/v1'),
              style: const TextStyle(
                color: GColors.text,
                fontSize: 13,
                fontFamily: 'Consolas',
              ),
            ),
          ),
          const SizedBox(height: 12),
          LabeledField(
            label: 'api_key_env',
            hint: 'Hub 服务端保存密钥的环境变量名（可留空：本地回环 / 免密钥端点）',
            child: TextField(
              key: const Key('provider_api_key_env_input'),
              controller: _apiKeyEnv,
              enabled: !_saving,
              textInputAction: TextInputAction.next,
              decoration: const InputDecoration(
                hintText: '如 GALAXY_PROVIDER_OPENDESIGN_KEY',
              ),
              style: const TextStyle(
                color: GColors.text,
                fontSize: 13,
                fontFamily: 'Consolas',
              ),
            ),
          ),
          const SizedBox(height: 5),
          const Text(
            '修改 api_key_env 名称后，请确认 Hub 服务端环境变量中已提供对应密钥；否则调用会返回 api_key_env_missing。界面上不存在密钥输入框。',
            style: TextStyle(
              fontSize: 10.5,
              color: GColors.muted,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 12),
          LabeledField(
            label: '模型清单',
            hint: '逗号分隔，可含 provider::model 中的 model 部分',
            child: TextField(
              key: const Key('provider_models_input'),
              controller: _models,
              enabled: !_saving,
              minLines: 2,
              maxLines: 4,
              decoration: const InputDecoration(
                hintText: 'deepseek-v4-flash, deepseek-v4-pro',
              ),
              style: const TextStyle(
                color: GColors.text,
                fontSize: 13,
                fontFamily: 'Consolas',
                height: 1.5,
              ),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final m in _parseModels())
                PillBadge(
                  m,
                  color: GColors.amber,
                  icon: Icons.view_in_ar_rounded,
                  dense: true,
                ),
            ],
          ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Container(
              key: const Key('provider_error_banner'),
              padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
              decoration: BoxDecoration(
                color: GColors.coral.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(11),
                border: Border.all(color: GColors.coral.withValues(alpha: 0.4)),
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
    );
  }
}
