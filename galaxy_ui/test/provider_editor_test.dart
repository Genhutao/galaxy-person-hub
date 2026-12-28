import 'package:flutter_test/flutter_test.dart';
import 'package:galaxy_ui/ui/features/models/provider_editor.dart';
import 'package:material_ui/material_ui.dart';

import 'models_test_support.dart';

class _EditorHost extends StatefulWidget {
  final Map<String, dynamic>? existing;
  final List<String> existingIds;

  const _EditorHost({this.existing, this.existingIds = const []});

  @override
  State<_EditorHost> createState() => _EditorHostState();
}

class _EditorHostState extends State<_EditorHost> {
  bool? result;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ElevatedButton(
        key: const Key('open_provider_editor'),
        onPressed: () async {
          final r = await showProviderEditor(
            context,
            existing: widget.existing,
            existingIds: widget.existingIds,
          );
          if (mounted) setState(() => result = r);
        },
        child: const Text('open provider editor'),
      ),
    );
  }
}

Future<_EditorHostState> _openEditor(
  WidgetTester tester, {
  required RecordingAppController app,
  Map<String, dynamic>? existing,
  List<String> existingIds = const [],
}) async {
  await pumpGalaxyWidget(
    tester,
    app: app,
    home: _EditorHost(existing: existing, existingIds: existingIds),
  );
  await tester.tap(find.byKey(const Key('open_provider_editor')));
  await tester.pumpAndSettle();
  return tester.state<_EditorHostState>(find.byType(_EditorHost));
}

String _editableText(WidgetTester tester, Key key) {
  final textField = tester.widget<TextField>(find.byKey(key));
  return textField.controller?.text ?? '';
}

/// Collects every visible string in the dialog so tests can assert that no
/// legacy env name or plaintext key is rendered.
List<String> _allRenderedText(WidgetTester tester) {
  final out = <String>[];
  for (final w in tester.widgetList<Text>(find.byType(Text))) {
    if (w.data != null) out.add(w.data!);
    if (w.textSpan != null) out.add(w.textSpan!.toPlainText());
  }
  for (final w in tester.widgetList<EditableText>(find.byType(EditableText))) {
    out.add(w.controller.text);
  }
  return out;
}

void main() {
  testWidgets(
    'editing a configured provider: no env/security UI, key field write-only & empty, blank key keeps stored key + hidden env',
    (tester) async {
      final existing = sampleProvider(
        configured: true,
        masked: '••••••••abcd',
        source: 'stored',
      );
      final repo = ModelsFakeRepo(
        bundle: sampleModelsBundle(providers: [existing]),
      );
      repo.onSaveProviders = (body) async => <String, dynamic>{
            'ok': true,
            'providers': [
              sampleProvider(
                id: 'opendesign',
                displayName: 'OpenDesign 改名',
                configured: true,
                masked: '••••••••abcd',
                source: 'stored',
              ),
            ],
            'updated': 1,
          };
      final app = RecordingAppController(repository: repo);

      final host = await _openEditor(tester, app: app, existing: existing);

      // No safety-constraint box, no env-var field or env wording anywhere.
      expect(find.textContaining('安全约束'), findsNothing);
      expect(find.textContaining('api_key_env'), findsNothing);
      expect(find.textContaining('环境变量'), findsNothing);
      expect(find.byKey(const Key('provider_api_key_env_input')), findsNothing);
      expect(tester.takeException(), isNull);

      // API Key field: present, obscured, and always starts empty.
      expect(find.text('API Key'), findsOneWidget);
      expect(find.byKey(const Key('provider_api_key_input')), findsOneWidget);
      final keyField = tester.widget<TextField>(
        find.byKey(const Key('provider_api_key_input')),
      );
      expect(keyField.obscureText, isTrue);
      expect(keyField.controller?.text, isEmpty);
      expect(keyField.enabled, isTrue);
      expect(find.byKey(const Key('provider_api_key_toggle')), findsOneWidget);

      // Masked status chip + helper + clear action.
      expect(find.text('已配置 · ••••••••abcd'), findsOneWidget);
      expect(
        find.text('已配置（••••••••abcd）· 留空保持不变，输入新值即覆盖'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('provider_clear_key_btn')), findsOneWidget);
      expect(find.text('清除已保存密钥'), findsOneWidget);

      // No rendered string leaks a key or the hidden env name.
      final rendered = _allRenderedText(tester);
      expect(rendered.any((t) => t.contains('GALAXY_PROVIDER_OPENDESIGN_KEY')), isFalse);
      expect(rendered.any((t) => t.contains('api_key_env')), isFalse);

      // Edit only the display name, leave the key blank, then save.
      await tester.enterText(
        find.byKey(const Key('provider_display_name_input')),
        'OpenDesign 改名',
      );
      await tester.tap(find.byKey(const Key('models_save_provider')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('provider_editor_dialog')), findsNothing);
      expect(host.result, isTrue);
      expect(repo.savedProviderBodies, hasLength(1));
      final body = repo.savedProviderBodies.single;
      expect(body['id'], 'opendesign');
      expect(body['display_name'], 'OpenDesign 改名');
      expect(body['base_url'], 'https://api.opendesign.example/v1');
      expect(body['api_key_env'], 'GALAXY_PROVIDER_OPENDESIGN_KEY');
      expect(body.containsKey('api_key'), isFalse);
      expect(body.containsKey('clear_api_key'), isFalse);
      expect(body['models'], [
        {
          'id': 'deepseek-v4-flash',
          'reasoning_efforts': ['low', 'medium', 'high'],
          'default_effort': 'high',
        },
        {'id': 'deepseek-v4-pro'},
      ]);
      expect(app.toastTexts, contains('Provider「opendesign」已更新'));
    },
  );

  testWidgets(
    'typing a new key: eye toggle reveals only the typed input; save sends api_key and never logs/echoes it',
    (tester) async {
      final existing = sampleProvider(configured: true, masked: '••••••••abcd');
      final repo = ModelsFakeRepo(
        bundle: sampleModelsBundle(providers: [existing]),
      );
      repo.onSaveProviders = (body) async => <String, dynamic>{
            'ok': true,
            'providers': [
              sampleProvider(configured: true, masked: '••••••••1234'),
            ],
            'updated': 1,
          };
      final app = RecordingAppController(repository: repo);
      final host = await _openEditor(tester, app: app, existing: existing);

      // Toggle eye: only the (currently empty) typed input is revealed.
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('provider_api_key_input')))
            .obscureText,
        isTrue,
      );
      await tester.tap(find.byKey(const Key('provider_api_key_toggle')));
      await tester.pump();
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('provider_api_key_input')))
            .obscureText,
        isFalse,
      );
      await tester.enterText(
        find.byKey(const Key('provider_api_key_input')),
        'sk-typed-secret-1234',
      );
      await tester.pump();
      expect(_editableText(tester, const Key('provider_api_key_input')), 'sk-typed-secret-1234');

      // Toggle back to masked before saving.
      await tester.tap(find.byKey(const Key('provider_api_key_toggle')));
      await tester.pump();
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('provider_api_key_input')))
            .obscureText,
        isTrue,
      );

      await tester.tap(find.byKey(const Key('models_save_provider')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('provider_editor_dialog')), findsNothing);
      expect(host.result, isTrue);
      final body = repo.savedProviderBodies.single;
      expect(body['api_key'], 'sk-typed-secret-1234');
      expect(body.containsKey('clear_api_key'), isFalse);
      expect(body['api_key_env'], 'GALAXY_PROVIDER_OPENDESIGN_KEY');
      // The typed key is only in the request, never in a toast.
      expect(app.toastTexts.any((t) => t.contains('sk-typed-secret-1234')), isFalse);
    },
  );

  testWidgets(
    'save error keeps dialog open, shows inline error + toast, and preserves the typed key for retry',
    (tester) async {
      final existing = sampleProvider(configured: true);
      final repo = ModelsFakeRepo(
        bundle: sampleModelsBundle(providers: [existing]),
      );
      var fail = true;
      repo.onSaveProviders = (body) async {
        if (fail) {
          return <String, dynamic>{'ok': false, 'error': 'invalid_base_url'};
        }
        return <String, dynamic>{
          'ok': true,
          'providers': [sampleProvider(configured: true, masked: '••••••••retry')],
          'updated': 1,
        };
      };
      final app = RecordingAppController(repository: repo);
      await _openEditor(tester, app: app, existing: existing);

      await tester.enterText(
        find.byKey(const Key('provider_api_key_input')),
        'sk-retry-key',
      );
      await tester.tap(find.byKey(const Key('models_save_provider')));
      await tester.pumpAndSettle();

      // Dialog stays open with inline error and toast; key not cleared on failure.
      expect(find.byKey(const Key('provider_editor_dialog')), findsOneWidget);
      expect(find.byKey(const Key('provider_error_banner')), findsOneWidget);
      expect(find.text('invalid_base_url'), findsOneWidget);
      expect(app.toastTexts, contains('保存 Provider 失败：invalid_base_url'));
      expect(_editableText(tester, const Key('provider_api_key_input')), 'sk-retry-key');

      fail = false;
      await tester.tap(find.byKey(const Key('models_save_provider')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('provider_editor_dialog')), findsNothing);
      expect(repo.savedProviderBodies, hasLength(2));
      expect(repo.savedProviderBodies.last['api_key'], 'sk-retry-key');
    },
  );

  testWidgets(
    'new provider: scan validates Base URL, merges discovered models deterministically, sends typed key',
    (tester) async {
      final repo = ModelsFakeRepo(bundle: sampleModelsBundle());
      repo.onDiscover = (body) async => <String, dynamic>{
            'ok': true,
            'provider_id': '',
            'base_url': body['base_url'],
            'models': <dynamic>[
              {'id': 'beta'},
              {'id': 'gamma'},
              {'id': 'delta'},
            ],
            'count': 3,
            'latency_ms': 12,
          };
      repo.onSaveProviders = (body) async => <String, dynamic>{
            'ok': true,
            'providers': [
              sampleProvider(
                id: 'newprov',
                displayName: 'New Provider',
                baseUrl: 'https://api.new.example/v1',
                apiKeyEnv: '',
                configured: true,
                masked: '••••••••key1',
                source: 'stored',
                models: [
                  {'id': 'alpha'},
                  {'id': 'beta'},
                  {'id': 'gamma'},
                  {'id': 'delta'},
                ],
              ),
            ],
            'updated': 1,
          };
      final app = RecordingAppController(repository: repo);
      final host = await _openEditor(
        tester,
        app: app,
        existingIds: const ['opendesign'],
      );

      // Add mode: unconfigured chip + fill-in helper, clear button hidden.
      expect(find.text('未配置'), findsOneWidget);
      expect(
        find.text('填写 API Key（直接保存到服务端，不在界面回显）'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('provider_clear_key_btn')), findsNothing);

      // Scan with empty Base URL -> inline error, no network call.
      await tester.tap(find.byKey(const Key('provider_discover_btn')));
      await tester.pumpAndSettle();
      expect(repo.discoverBodies, isEmpty);
      expect(find.byKey(const Key('provider_discover_error')), findsOneWidget);
      expect(find.text('请先填写 Base URL 再扫描模型'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.enterText(find.byKey(const Key('provider_id_input')), 'newprov');
      await tester.enterText(
        find.byKey(const Key('provider_display_name_input')),
        'New Provider',
      );
      await tester.enterText(
        find.byKey(const Key('provider_base_url_input')),
        'https://api.new.example/v1',
      );
      await tester.enterText(
        find.byKey(const Key('provider_models_input')),
        'alpha, beta',
      );
      await tester.enterText(
        find.byKey(const Key('provider_api_key_input')),
        'sk-scan-key',
      );
      await tester.pump();

      await tester.tap(find.byKey(const Key('provider_discover_btn')));
      await tester.pumpAndSettle();

      // Discovery request: new provider -> no provider_id; typed key forwarded
      // for this probe only; base_url is current text.
      expect(repo.discoverBodies, hasLength(1));
      final probe = repo.discoverBodies.single;
      expect(probe.containsKey('provider_id'), isFalse);
      expect(probe['base_url'], 'https://api.new.example/v1');
      expect(probe['api_key'], 'sk-scan-key');

      // Merged: existing order first, discovered order appended, deduped.
      expect(
        _editableText(tester, const Key('provider_models_input')),
        'alpha, beta, gamma, delta',
      );
      expect(find.byKey(const Key('provider_discover_error')), findsNothing);
      expect(find.text('alpha'), findsOneWidget); // chip
      expect(find.text('gamma'), findsOneWidget); // chip
      expect(app.toastTexts, contains('扫描到 3 个模型'));
      // Scanning alone never persists anything.
      expect(repo.savedProviderBodies, isEmpty);

      // Save: typed key goes into api_key, scans are not saved by themselves.
      await tester.tap(find.byKey(const Key('models_save_provider')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('provider_editor_dialog')), findsNothing);
      expect(host.result, isTrue);
      final body = repo.savedProviderBodies.single;
      expect(body['id'], 'newprov');
      expect(body['display_name'], 'New Provider');
      expect(body['base_url'], 'https://api.new.example/v1');
      expect(body['api_key'], 'sk-scan-key');
      expect(body['api_key_env'], '');
      expect(body.containsKey('clear_api_key'), isFalse);
      expect(body['models'], [
        {'id': 'alpha'},
        {'id': 'beta'},
        {'id': 'gamma'},
        {'id': 'delta'},
      ]);
      expect(app.toastTexts, contains('Provider「newprov」已添加'));
    },
  );

  testWidgets(
    'existing provider: scan sends provider_id + base_url (+ key override), failure is inline + toast, retry preserves reasoning metadata',
    (tester) async {
      final existing = sampleProvider(
        configured: true,
        masked: '••••••••abcd',
        source: 'stored',
      );
      final repo = ModelsFakeRepo(
        bundle: sampleModelsBundle(providers: [existing]),
      );
      var mode = 'fail';
      repo.onDiscover = (body) async {
        if (mode == 'fail') {
          return <String, dynamic>{
            'ok': false,
            'code': 'discover_failed',
            'error': 'HTTP 401 未授权',
            'models': <dynamic>[],
            'count': 0,
          };
        }
        if (mode == 'throw') {
          throw Exception('连接超时');
        }
        return <String, dynamic>{
          'ok': true,
          'provider_id': 'opendesign',
          'base_url': body['base_url'],
          'models': <dynamic>[
            {'id': 'deepseek-v4-flash'},
            {'id': 'new-model'},
          ],
          'count': 2,
          'latency_ms': 15,
        };
      };
      repo.onSaveProviders = (body) async => <String, dynamic>{
            'ok': true,
            'providers': [sampleProvider(configured: true, masked: '••••••••abcd')],
            'updated': 1,
          };
      final app = RecordingAppController(repository: repo);
      final host = await _openEditor(tester, app: app, existing: existing);

      // First scan (no typed key): provider_id + base_url, key omitted.
      await tester.tap(find.byKey(const Key('provider_discover_btn')));
      await tester.pumpAndSettle();
      expect(repo.discoverBodies, hasLength(1));
      expect(repo.discoverBodies.first['provider_id'], 'opendesign');
      expect(repo.discoverBodies.first['base_url'], 'https://api.opendesign.example/v1');
      expect(repo.discoverBodies.first.containsKey('api_key'), isFalse);

      // Server-side failure -> inline coral error + error toast, dialog stays open.
      expect(find.byKey(const Key('provider_discover_error')), findsOneWidget);
      expect(find.text('扫描失败：HTTP 401 未授权'), findsOneWidget);
      expect(app.toastTexts, contains('扫描模型失败：HTTP 401 未授权'));
      expect(find.byKey(const Key('provider_editor_dialog')), findsOneWidget);

      // Thrown transport error -> inline + toast, dialog stays open.
      mode = 'throw';
      await tester.tap(find.byKey(const Key('provider_discover_btn')));
      await tester.pumpAndSettle();
      expect(find.text('扫描失败：连接超时'), findsOneWidget);
      expect(app.toastTexts, contains('扫描模型失败：连接超时'));

      // Retry success with a typed key override.
      mode = 'ok';
      await tester.enterText(
        find.byKey(const Key('provider_api_key_input')),
        'sk-probe-override',
      );
      await tester.tap(find.byKey(const Key('provider_discover_btn')));
      await tester.pumpAndSettle();
      expect(repo.discoverBodies, hasLength(3));
      final overrideProbe = repo.discoverBodies.last;
      expect(overrideProbe['provider_id'], 'opendesign');
      expect(overrideProbe['base_url'], 'https://api.opendesign.example/v1');
      expect(overrideProbe['api_key'], 'sk-probe-override');
      expect(find.byKey(const Key('provider_discover_error')), findsNothing);
      expect(
        _editableText(tester, const Key('provider_models_input')),
        'deepseek-v4-flash, deepseek-v4-pro, new-model',
      );
      expect(app.toastTexts, contains('扫描到 2 个模型'));

      // Drop the probe-only key and save: no api_key sent, reasonings preserved.
      await tester.enterText(find.byKey(const Key('provider_api_key_input')), '');
      await tester.pump();
      await tester.tap(find.byKey(const Key('models_save_provider')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('provider_editor_dialog')), findsNothing);
      expect(host.result, isTrue);
      final body = repo.savedProviderBodies.single;
      expect(body.containsKey('api_key'), isFalse);
      expect(body['api_key_env'], 'GALAXY_PROVIDER_OPENDESIGN_KEY');
      expect(body['models'], [
        {
          'id': 'deepseek-v4-flash',
          'reasoning_efforts': ['low', 'medium', 'high'],
          'default_effort': 'high',
        },
        {'id': 'deepseek-v4-pro'},
        {'id': 'new-model'},
      ]);
    },
  );

  testWidgets(
    'clear stored key: confirm dialog, providers-map body with clear_api_key + hidden env, local masked status refreshes',
    (tester) async {
      final existing = sampleProvider(
        configured: true,
        masked: '••••••••abcd',
        source: 'stored',
      );
      final repo = ModelsFakeRepo(
        bundle: sampleModelsBundle(providers: [existing]),
      );
      repo.onSaveProviders = (body) async => <String, dynamic>{
            'ok': true,
            'providers': [
              sampleProvider(
                configured: false,
                masked: '',
                source: 'none',
                models: [
                  {
                    'id': 'deepseek-v4-flash',
                    'reasoning_efforts': ['low', 'medium', 'high'],
                    'default_effort': 'high',
                  },
                  {'id': 'deepseek-v4-pro'},
                ],
              ),
            ],
            'updated': 1,
          };
      final app = RecordingAppController(repository: repo);
      final host = await _openEditor(tester, app: app, existing: existing);

      // Type something first to prove clear never sends or keeps it.
      await tester.enterText(
        find.byKey(const Key('provider_api_key_input')),
        'sk-unsaved-typed',
      );
      await tester.pump();

      await tester.tap(find.byKey(const Key('provider_clear_key_btn')));
      await tester.pumpAndSettle();
      // Confirmation dialog protects the destructive action.
      expect(find.text('清除已保存的 API Key？'), findsOneWidget);
      expect(find.text('清除密钥'), findsOneWidget);
      await tester.tap(find.text('清除密钥'));
      await tester.pumpAndSettle();

      // Request body: providers map with clear_api_key + hidden env, no api_key.
      expect(repo.savedProviderBodies, hasLength(1));
      final body = repo.savedProviderBodies.single;
      expect(body.keys.toList(), ['providers']);
      final entry = (body['providers'] as Map<String, dynamic>)['opendesign']
          as Map<String, dynamic>;
      expect(entry['clear_api_key'], isTrue);
      expect(entry.containsKey('api_key'), isFalse);
      expect(entry['api_key_env'], 'GALAXY_PROVIDER_OPENDESIGN_KEY');
      expect(entry['base_url'], 'https://api.opendesign.example/v1');
      expect(entry['display_name'], 'OpenDesign 直连');
      expect(entry['models'], [
        {
          'id': 'deepseek-v4-flash',
          'reasoning_efforts': ['low', 'medium', 'high'],
          'default_effort': 'high',
        },
        {'id': 'deepseek-v4-pro'},
      ]);

      // Dialog stays open and local status refreshes from the response.
      expect(find.byKey(const Key('provider_editor_dialog')), findsOneWidget);
      expect(find.text('未配置'), findsOneWidget);
      expect(
        find.text('填写 API Key（直接保存到服务端，不在界面回显）'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('provider_clear_key_btn')), findsNothing);
      // Typed field cleared as part of clearing the key status.
      expect(_editableText(tester, const Key('provider_api_key_input')), isEmpty);
      expect(app.toastTexts, contains('已清除已保存的 API Key'));

      // Cancel closes the dialog but reports "changed" so the page reloads.
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('provider_editor_dialog')), findsNothing);
      expect(host.result, isTrue);
    },
  );

  testWidgets(
    'clear stored key failure shows inline error + toast, keeps dialog open and status unchanged',
    (tester) async {
      final existing = sampleProvider(configured: true, masked: '••••••••abcd');
      final repo = ModelsFakeRepo(
        bundle: sampleModelsBundle(providers: [existing]),
      );
      repo.onSaveProviders = (body) async => <String, dynamic>{
            'ok': false,
            'code': 'clear_failed',
            'error': 'store_unavailable',
          };
      final app = RecordingAppController(repository: repo);
      await _openEditor(tester, app: app, existing: existing);

      await tester.tap(find.byKey(const Key('provider_clear_key_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('清除密钥'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('provider_editor_dialog')), findsOneWidget);
      expect(find.byKey(const Key('provider_error_banner')), findsOneWidget);
      expect(find.text('store_unavailable'), findsOneWidget);
      expect(app.toastTexts, contains('清除已保存密钥失败：store_unavailable'));
      // Status unchanged: still configured, clear action still offered.
      expect(find.text('已配置 · ••••••••abcd'), findsOneWidget);
      expect(find.byKey(const Key('provider_clear_key_btn')), findsOneWidget);
    },
  );

  testWidgets(
    'loopback provider shows 本机免密钥 (no clear action) and dialog fits 1280x720 without overflow',
    (tester) async {
      final existing = sampleProvider(
        id: 'local-vllm',
        displayName: 'Local vLLM',
        baseUrl: 'http://127.0.0.1:18080/v1',
        apiKeyEnv: '',
        configured: false,
        localNoKey: true,
        masked: '',
        source: 'loopback',
        models: [
          {'id': 'qwen3-32b'},
        ],
      );
      final repo = ModelsFakeRepo(
        bundle: sampleModelsBundle(providers: [existing]),
      );
      final app = RecordingAppController(repository: repo);
      await pumpGalaxyWidget(
        tester,
        app: app,
        home: _EditorHost(
          existing: existing,
          existingIds: const ['local-vllm'],
        ),
        size: const Size(1280, 720),
      );
      await tester.tap(find.byKey(const Key('open_provider_editor')));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('本机免密钥'), findsOneWidget);
      expect(find.byKey(const Key('provider_clear_key_btn')), findsNothing);
      expect(find.byKey(const Key('provider_api_key_input')), findsOneWidget);
      expect(find.byKey(const Key('provider_discover_btn')), findsOneWidget);
      expect(find.byKey(const Key('models_save_provider')), findsOneWidget);
    },
  );
}
