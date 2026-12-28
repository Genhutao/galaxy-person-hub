import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/dialogs.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';
import 'package:galaxy_ui/ui/features/models/models_payloads.dart';

/// Opens the provider add/edit dialog. Returns true when the provider catalog
/// changed on the server (saved, or a stored key was cleared) so the caller
/// should reload the catalog.
///
/// The dialog never pre-fills or echoes a stored API key: the API Key field
/// always starts empty and is write-only (masked, with an explicit show/hide
/// toggle for what the user typed in this session). A legacy `api_key_env`
/// value is carried through unchanged as hidden data and is not shown in the UI.
Future<bool> showProviderEditor(
  BuildContext context, {
  Map<String, dynamic>? existing,
  List<String> existingIds = const [],
}) async {
  var changed = false;
  final saved = await showDialog<bool>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.62),
    builder: (ctx) => _ProviderEditorDialog(
      existing: existing,
      existingIds: existingIds,
      onChanged: () => changed = true,
    ),
  );
  return saved == true || changed;
}

class _ProviderEditorDialog extends StatefulWidget {
  final Map<String, dynamic>? existing;
  final List<String> existingIds;

  /// Invoked when a side action (clear stored key) mutated the server state
  /// while the dialog stayed open, so the caller still reloads on close.
  final VoidCallback? onChanged;

  const _ProviderEditorDialog({
    this.existing,
    this.existingIds = const [],
    this.onChanged,
  });

  @override
  State<_ProviderEditorDialog> createState() => _ProviderEditorDialogState();
}

class _ProviderEditorDialogState extends State<_ProviderEditorDialog> {
  late final TextEditingController _id;
  late final TextEditingController _displayName;
  late final TextEditingController _baseUrl;
  late final TextEditingController _apiKey;
  late final TextEditingController _models;

  /// Local mirror of the provider entry, initialized from [widget.existing]
  /// and refreshed from server save/clear responses so the masked key status
  /// updates without ever holding a plaintext key.
  late Map<String, dynamic> _current;

  /// Existing hidden `api_key_env` value; never edited or displayed, only sent
  /// back unchanged so legacy server-side environment fallback keeps working.
  late String _hiddenApiKeyEnv;

  bool _saving = false;
  bool _discovering = false;
  bool _clearing = false;
  bool _obscureKey = true;
  String? _error;
  String? _discoverError;

  bool get _isEdit => widget.existing != null;
  bool get _busy => _saving || _discovering || _clearing;

  @override
  void initState() {
    super.initState();
    final e = widget.existing ?? const <String, dynamic>{};
    _current = Map<String, dynamic>.from(e);
    _hiddenApiKeyEnv = asStr(e['api_key_env']);
    _id = TextEditingController(text: asStr(e['id']));
    _displayName = TextEditingController(text: asStr(e['display_name']));
    _baseUrl = TextEditingController(text: asStr(e['base_url']));
    // Always empty: a stored key is write-only and must never be prefilled.
    _apiKey = TextEditingController();
    _models = TextEditingController(
      text: asMapList(e['models'])
          .map((m) => asStr(m['id'] ?? m['model']))
          .where((s) => s.isNotEmpty)
          .join(', '),
    );
    _models.addListener(_onModelsChanged);
  }

  void _onModelsChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _models.removeListener(_onModelsChanged);
    _id.dispose();
    _displayName.dispose();
    _baseUrl.dispose();
    _apiKey.dispose();
    _models.dispose();
    super.dispose();
  }

  String _friendlyError(Object e) {
    final text = e.toString().replaceFirst('Exception: ', '').trim();
    return text.isEmpty ? '未知错误' : text;
  }

  List<String> _parseModels() => parseModelIdList(_models.text);

  String? _validate() {
    final id = _id.text.trim();
    final base = _baseUrl.text.trim();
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
    return null;
  }

  // ------------------------------------------------------------------ scan
  Future<void> _discoverModels() async {
    if (_busy) return;
    final app = AppScope.of(context, listen: false);
    final base = _baseUrl.text.trim();
    if (base.isEmpty) {
      setState(() => _discoverError = '请先填写 Base URL 再扫描模型');
      app.toast('请先填写 Base URL 再扫描模型', kind: ToastKind.warning);
      return;
    }
    if (!base.startsWith('http://') && !base.startsWith('https://')) {
      setState(() => _discoverError = 'Base URL 必须以 http:// 或 https:// 开头');
      app.toast('Base URL 必须以 http:// 或 https:// 开头', kind: ToastKind.warning);
      return;
    }
    final existingId = _isEdit ? asStr(widget.existing?['id']).trim() : '';
    final typedKey = _apiKey.text.trim();
    final body = <String, dynamic>{
      if (existingId.isNotEmpty) 'provider_id': existingId,
      'base_url': base,
      // Non-empty typed key overrides the stored key for this probe only and
      // is never saved or echoed by the scan request.
      if (typedKey.isNotEmpty) 'api_key': typedKey,
    };
    setState(() {
      _discovering = true;
      _discoverError = null;
      _error = null;
    });
    try {
      final res = await app.repo.discoverProviderModels(body);
      if (!mounted) return;
      if (res['ok'] == false) {
        final raw = asStr(res['error']).trim();
        final detail = raw.isEmpty ? '服务端未返回模型列表' : raw;
        setState(() {
          _discovering = false;
          _discoverError = '扫描失败：$detail';
        });
        app.toast('扫描模型失败：$detail', kind: ToastKind.error);
        return;
      }
      final discovered = <String>[];
      for (final m in asMapList(res['models'])) {
        final id = asStr(m['id'] ?? m['model']).trim();
        if (id.isNotEmpty) discovered.add(id);
      }
      final merged = mergeDiscoveredModelIds(
        existing: _parseModels(),
        discovered: discovered,
      );
      _models.text = merged.join(', ');
      setState(() {
        _discovering = false;
        _discoverError = null;
      });
      app.toast(
        '扫描到 ${discovered.length} 个模型',
        kind: discovered.isEmpty ? ToastKind.warning : ToastKind.success,
      );
    } catch (e) {
      if (!mounted) return;
      final msg = _friendlyError(e);
      setState(() {
        _discovering = false;
        _discoverError = '扫描失败：$msg';
      });
      app.toast('扫描模型失败：$msg', kind: ToastKind.error);
    }
  }

  // ------------------------------------------------------------------ clear stored key
  Future<void> _clearSavedKey() async {
    if (_busy || !_isEdit) return;
    final app = AppScope.of(context, listen: false);
    final confirmed = await showGalaxyConfirm(
      context,
      title: '清除已保存的 API Key？',
      message: '将从服务端删除该 Provider 已保存的 API Key；清除后再次调用需要重新填写密钥。界面不会回显任何已保存的密钥。',
      confirmLabel: '清除密钥',
      cancelLabel: '取消',
      danger: true,
      icon: Icons.key_off_rounded,
    );
    if (!confirmed || !mounted) return;
    final id = asStr(_current['id'], _id.text.trim()).trim();
    final body = buildProviderClearBody(_current);
    setState(() {
      _clearing = true;
      _error = null;
      _discoverError = null;
    });
    try {
      final res = await app.repo.saveModelProviders(body);
      if (!mounted) return;
      if (res['ok'] == false) {
        final msg = asStr(res['error'], '服务端拒绝了清除密钥请求');
        setState(() {
          _clearing = false;
          _error = msg;
        });
        app.toast('清除已保存密钥失败：$msg', kind: ToastKind.error);
        return;
      }
      final updated = findProviderInResponse(res, id);
      if (updated != null) {
        _current = {..._current, ...updated};
        final env = asStr(updated['api_key_env']);
        if (env.isNotEmpty) _hiddenApiKeyEnv = env;
      } else {
        // The server acknowledged the clear but omitted the provider entry:
        // reflect the new state locally until the catalog is reloaded.
        _current = {
          ..._current,
          'api_key_configured': false,
          'api_key_masked': '',
          'api_key_source': 'none',
        };
      }
      // The write-only field never carries the old key; drop any unsaved input
      // as well so the form stays consistent with the cleared server state.
      _apiKey.clear();
      widget.onChanged?.call();
      setState(() {
        _clearing = false;
        _discoverError = null;
      });
      app.toast('已清除已保存的 API Key', kind: ToastKind.success);
    } catch (e) {
      if (!mounted) return;
      final msg = _friendlyError(e);
      setState(() {
        _clearing = false;
        _error = msg;
      });
      app.toast('清除已保存密钥失败：$msg', kind: ToastKind.error);
    }
  }

  // ------------------------------------------------------------------ save
  Future<void> _submit() async {
    if (_busy) return;
    final app = AppScope.of(context, listen: false);
    final invalid = _validate();
    if (invalid != null) {
      setState(() {
        _error = invalid;
        _discoverError = null;
      });
      return;
    }
    final id = _id.text.trim();
    // Single-provider shorthand. `api_key` is only sent when the user typed a
    // new value; blank means "keep the stored key". `api_key_env` is the hidden
    // legacy value carried through unchanged. The key is never logged.
    final body = buildProviderPayload(
      id: id,
      displayName: _displayName.text,
      baseUrl: _baseUrl.text,
      models: _parseModels(),
      apiKeyEnv: _hiddenApiKeyEnv,
      apiKey: _apiKey.text,
      existingModels: providerModelsById(_current),
    );
    setState(() {
      _saving = true;
      _error = null;
      _discoverError = null;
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
      // Write-only key: clear the local field as soon as the server accepted it
      // and refresh local state from the response so the masked status matches.
      _apiKey.clear();
      final updated = findProviderInResponse(res, id);
      if (updated != null) {
        _current = {..._current, ...updated};
        final env = asStr(updated['api_key_env']);
        if (env.isNotEmpty) _hiddenApiKeyEnv = env;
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
    final keyStatus = resolveProviderKeyStatus(_isEdit ? _current : null);
    final showClearKey = _isEdit && keyStatus.canClearStored;
    final keyChipColor = keyStatus.effectiveConfigured
        ? GColors.mint
        : GColors.amber;
    final keyChipIcon = keyStatus.localNoKey && keyStatus.masked.isEmpty
        ? Icons.lan_rounded
        : (keyStatus.configured
              ? Icons.verified_user_rounded
              : (keyStatus.localNoKey
                    ? Icons.lan_rounded
                    : Icons.key_off_rounded));
    final keyHint = keyStatus.effectiveConfigured
        ? '留空保持不变，输入新值即覆盖'
        : 'sk-...（直接保存到服务端）';
    return GalaxyDialog(
      key: const Key('provider_editor_dialog'),
      title: _isEdit ? '编辑 Provider' : '新增 Provider',
      subtitle: '直连 Provider 目录 · 维护 Base URL、API Key 与模型清单',
      icon: Icons.dns_rounded,
      accent: GColors.amber,
      width: 620,
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(false),
          style: TextButton.styleFrom(foregroundColor: GColors.textSoft),
          child: const Text('取消'),
        ),
        GradientButton(
          key: const Key('models_save_provider'),
          label: _saving ? '保存中…' : (_isEdit ? '保存修改' : '添加 Provider'),
          icon: _saving ? null : Icons.save_rounded,
          primary: true,
          accent: GColors.amber,
          onPressed: _busy ? null : _submit,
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
                child: LabeledField(
                  label: 'Provider ID',
                  required: true,
                  hint: _isEdit ? '创建后不可修改' : '如 opendesign',
                  child: TextField(
                    key: const Key('provider_id_input'),
                    controller: _id,
                    enabled: !_isEdit && !_busy,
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
                    enabled: !_busy,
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
              enabled: !_busy,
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
          Row(
            children: [
              const Text(
                'API Key',
                style: TextStyle(
                  fontSize: 12.5,
                  color: GColors.textSoft,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: PillBadge(
                    keyStatus.chipLabel,
                    color: keyChipColor,
                    icon: keyChipIcon,
                    dense: true,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
          TextField(
            key: const Key('provider_api_key_input'),
            controller: _apiKey,
            enabled: !_busy,
            obscureText: _obscureKey,
            autocorrect: false,
            enableSuggestions: false,
            textInputAction: TextInputAction.next,
            decoration: InputDecoration(
              hintText: keyHint,
              prefixIcon: const Icon(
                Icons.key_rounded,
                size: 16,
                color: GColors.amber,
              ),
              prefixIconConstraints: const BoxConstraints(
                minWidth: 36,
                minHeight: 36,
              ),
              suffixIcon: IconButton(
                key: const Key('provider_api_key_toggle'),
                tooltip: _obscureKey ? '显示本次输入' : '隐藏输入',
                onPressed: _busy
                    ? null
                    : () => setState(() => _obscureKey = !_obscureKey),
                icon: Icon(
                  _obscureKey
                      ? Icons.visibility_rounded
                      : Icons.visibility_off_rounded,
                  size: 17,
                  color: GColors.muted,
                ),
              ),
            ),
            style: const TextStyle(
              color: GColors.text,
              fontSize: 13,
              fontFamily: 'Consolas',
            ),
          ),
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Text(
                  keyStatus.helperText,
                  key: const Key('provider_key_helper'),
                  style: const TextStyle(
                    fontSize: 10.5,
                    color: GColors.muted,
                    height: 1.45,
                  ),
                ),
              ),
              if (showClearKey) ...[
                const SizedBox(width: 8),
                TextButton(
                  key: const Key('provider_clear_key_btn'),
                  onPressed: _busy ? null : _clearSavedKey,
                  style: TextButton.styleFrom(
                    foregroundColor: GColors.coral,
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    minimumSize: const Size(0, 28),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: Text(
                    _clearing ? '清除中…' : '清除已保存密钥',
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              const Text(
                '模型清单',
                style: TextStyle(
                  fontSize: 12.5,
                  color: GColors.textSoft,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  '逗号分隔，可含 provider::model 中的 model 部分',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: GColors.muted),
                ),
              ),
              const SizedBox(width: 8),
              _DiscoverButton(
                loading: _discovering,
                enabled: !_saving && !_clearing,
                onTap: _discoverModels,
              ),
            ],
          ),
          const SizedBox(height: 7),
          TextField(
            key: const Key('provider_models_input'),
            controller: _models,
            enabled: !_busy,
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
          if (_discoverError != null) ...[
            const SizedBox(height: 7),
            Container(
              key: const Key('provider_discover_error'),
              padding: const EdgeInsets.fromLTRB(9, 7, 9, 7),
              decoration: BoxDecoration(
                color: GColors.coral.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(9),
                border: Border.all(color: GColors.coral.withValues(alpha: 0.32)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(
                    Icons.error_outline_rounded,
                    size: 14,
                    color: GColors.coral,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _discoverError!,
                      style: const TextStyle(
                        fontSize: 11.5,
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
          const SizedBox(height: 6),
          const Text(
            '扫描会请求当前 Base URL 的 /models 端点；如填写了新的 API Key，仅用于本次探测，不会因扫描而保存。',
            style: TextStyle(
              fontSize: 10.5,
              color: GColors.muted,
              height: 1.45,
            ),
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

class _DiscoverButton extends StatelessWidget {
  final bool loading;
  final bool enabled;
  final VoidCallback onTap;

  const _DiscoverButton({
    required this.loading,
    required this.enabled,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final active = enabled && !loading;
    final color = loading
        ? GColors.amber
        : (active ? GColors.amber : GColors.muted);
    return InkWell(
      key: const Key('provider_discover_btn'),
      borderRadius: BorderRadius.circular(9),
      onTap: active ? onTap : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(
          color: loading
              ? GColors.amber.withValues(alpha: 0.1)
              : Colors.white.withValues(alpha: active ? 0.045 : 0.02),
          borderRadius: BorderRadius.circular(9),
          border: Border.all(
            color: color.withValues(alpha: active || loading ? 0.36 : 0.14),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (loading)
              const SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: GColors.amber,
                ),
              )
            else
              Icon(Icons.radar_rounded, size: 14, color: color),
            const SizedBox(width: 5),
            Text(
              loading ? '扫描中…' : '扫描模型',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
