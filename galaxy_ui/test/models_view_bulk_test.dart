import 'package:flutter_test/flutter_test.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/ui/features/models/models_view.dart';
import 'package:material_ui/material_ui.dart';

import 'models_test_support.dart';

Future<RecordingAppController> _pumpModelsView(
  WidgetTester tester,
  ModelsFakeRepo repo, {
  Size size = const Size(1600, 1000),
}) async {
  final app = RecordingAppController(repository: repo);
  await pumpGalaxyWidget(
    tester,
    app: app,
    home: const ModelsView(),
    size: size,
  );
  return app;
}

Future<void> _pickBulkModel(WidgetTester tester, String key) async {
  await tester.tap(find.byKey(const Key('models_bulk_model')));
  await tester.pumpAndSettle();
  await tester.tap(find.text(key).last);
  await tester.pumpAndSettle();
}

Future<void> _pickBulkEffort(WidgetTester tester, String label) async {
  await tester.tap(find.byKey(const Key('models_bulk_effort')));
  await tester.pumpAndSettle();
  await tester.tap(find.text(label).last);
  await tester.pumpAndSettle();
}

List<String> _renderedText(WidgetTester tester) {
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
    'ModelsView one-click set: button opens dialog, applies main+11 agents, reloads, updates counters and keeps only-assigned filter',
    (tester) async {
      final provider = sampleProvider(
        configured: true,
        masked: '••••••••abcd',
        source: 'stored',
      );
      final bundle = sampleModelsBundle(
        main: {
          'provider': 'opendesign',
          'model': 'deepseek-v4-flash',
          'mode': 'model',
          'reasoning_effort': 'low',
        },
        providers: [provider],
      );
      final repo = ModelsFakeRepo(
        bundle: bundle,
        available: {
          'data': [
            {
              'id': 'opendesign::deepseek-v4-flash',
              'provider': 'opendesign',
              'model': 'deepseek-v4-flash',
              'galaxy_main': true,
            },
            {
              'id': 'opendesign::deepseek-v4-pro',
              'provider': 'opendesign',
              'model': 'deepseek-v4-pro',
            },
            {'id': 'local::qwen3-32b', 'provider': 'local', 'model': 'qwen3-32b'},
          ],
        },
      );
      final app = await _pumpModelsView(tester, repo);

      // Initial state: bulk button present in matrix header, no env wording, counter 0/10.
      expect(find.byKey(const Key('models_view')), findsOneWidget);
      expect(find.byKey(const Key('models_bulk_set')), findsOneWidget);
      expect(find.text('一键设置全部'), findsOneWidget);
      expect(find.text('已分配 0 / 11 代理'), findsOneWidget);
      expect(find.text('密钥已配置 · ••••••••abcd'), findsOneWidget);
      expect(find.textContaining('api_key_env'), findsNothing);
      expect(find.textContaining('环境变量'), findsNothing);
      // Existing single-row save controls and the chat test panel keys remain.
      expect(find.byKey(const Key('models_save')), findsOneWidget);
      expect(find.byKey(const Key('models_save_bottom')), findsOneWidget);
      expect(find.byKey(const Key('models_effort_main')), findsOneWidget);
      expect(find.byKey(const Key('models_effort_planner')), findsOneWidget);
      expect(find.byKey(const Key('models_chat_input')), findsOneWidget);
      expect(find.byKey(const Key('models_chat_send')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Turn on "仅显示已分配": with no explicit agents the empty hint shows.
      await tester.ensureVisible(find.byKey(const Key('models_only_assigned')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('models_only_assigned')));
      await tester.pumpAndSettle();
      expect(find.textContaining('当前没有代理被显式分配模型'), findsOneWidget);
      expect(find.byKey(const Key('models_route_planner')), findsNothing);

      // Open the bulk dialog.
      await tester.ensureVisible(find.byKey(const Key('models_bulk_set')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('models_bulk_set')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('models_bulk_dialog')), findsOneWidget);
      expect(find.text('一键设置全部模型'), findsOneWidget);

      // Pick a model + high effort; all scope is the default.
      await _pickBulkModel(tester, 'opendesign::deepseek-v4-pro');
      await _pickBulkEffort(tester, 'high');
      expect(
        find.textContaining(
          '将把 主模型 + 11 个代理 设为 opendesign::deepseek-v4-pro · 思考强度 high',
        ),
        findsOneWidget,
      );

      // Apply: one request with explicit main + explicit 10-agent map.
      await tester.tap(find.byKey(const Key('models_bulk_apply')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('models_bulk_dialog')), findsNothing);
      expect(repo.savedAssignmentPatches, hasLength(1));
      final patch = repo.savedAssignmentPatches.single;
      expect(patch.keys.toSet(), {'main', 'agents'});
      expect(patch['main'], {
        'provider': 'opendesign',
        'model': 'deepseek-v4-pro',
        'mode': 'model',
        'reasoning_effort': 'high',
      });
      final agents = patch['agents'] as Map<String, dynamic>;
      expect(agents.keys.toList(), kTestAgentNames);
      expect(agents.containsKey('*'), isFalse);
      for (final name in kTestAgentNames) {
        expect(agents[name], {
          'provider': 'opendesign',
          'model': 'deepseek-v4-pro',
          'reasoning_effort': 'high',
        });
      }

      // Success toast matches the example wording.
      expect(
        app.toastTexts,
        contains('已设置 主模型 + 11 个代理：opendesign::deepseek-v4-pro · high'),
      );
      expect(
        app.recordedToasts.last.kind,
        ToastKind.success,
      );

      // Reload happened; counters and hero reflect the new explicit assignments.
      expect(repo.fetchBundleCount, greaterThanOrEqualTo(2));
      expect(find.text('已分配 11 / 11 代理'), findsOneWidget);
      expect(find.text('11 / 11'), findsOneWidget);
      expect(find.text('推理强度 high'), findsOneWidget);
      // Dirty indicators reset after reload.
      expect(find.textContaining('项待保存'), findsNothing);
      expect(find.text('保存路由'), findsWidgets);

      // "仅显示已分配" was kept on; after the bulk apply every agent is
      // explicit so all 10 rows show and the empty hint is gone.
      expect(find.textContaining('当前没有代理被显式分配模型'), findsNothing);
      for (final name in kTestAgentNames) {
        expect(
          find.byKey(Key('models_route_$name')),
          findsOneWidget,
          reason: 'row for $name should be visible under only-assigned filter',
        );
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ModelsView one-click set (unassigned scope): only empty agents are written, main and assigned agents stay untouched',
    (tester) async {
      final bundle = sampleModelsBundle(
        main: {
          'provider': 'opendesign',
          'model': 'deepseek-v4-flash',
          'mode': 'model',
          'reasoning_effort': '',
        },
        agents: {
          'manager': {
            'provider': 'opendesign',
            'model': 'deepseek-v4-pro',
            'reasoning_effort': 'high',
          },
          'planner': {
            'provider': 'local',
            'model': 'qwen3-32b',
            'reasoning_effort': 'low',
          },
        },
        providers: [sampleProvider()],
      );
      final repo = ModelsFakeRepo(
        bundle: bundle,
        available: {
          'data': [
            {
              'id': 'opendesign::deepseek-v4-flash',
              'provider': 'opendesign',
              'model': 'deepseek-v4-flash',
              'galaxy_main': true,
            },
          ],
        },
      );
      final app = await _pumpModelsView(tester, repo);
      expect(find.text('已分配 2 / 11 代理'), findsOneWidget);

      await tester.ensureVisible(find.byKey(const Key('models_bulk_set')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('models_bulk_set')));
      await tester.pumpAndSettle();

      await _pickBulkModel(tester, 'opendesign::deepseek-v4-flash');
      await tester.tap(find.byKey(const Key('models_bulk_scope_unassigned')));
      await tester.pumpAndSettle();
      expect(
        find.textContaining(
          '仅将 9 个未指定代理 设为 opendesign::deepseek-v4-flash · 思考强度 默认（空）；主模型与已分配代理保持不变',
        ),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('models_bulk_apply')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('models_bulk_dialog')), findsNothing);
      expect(repo.savedAssignmentPatches, hasLength(1));
      final patch = repo.savedAssignmentPatches.single;
      expect(patch.containsKey('main'), isFalse);
      expect(patch.keys.toSet(), {'agents'});
      final agents = patch['agents'] as Map<String, dynamic>;
      expect(agents.keys.toList(), [
        'context_curator',
        'kb_ingestion',
        'l4_curator',
        'mind_curator',
        'world_narrator',
        'reviewer_evidence',
        'reviewer_logic',
        'reviewer_safety',
        'executor_archivist',
      ]);
      // manager and planner were already assigned -> untouched.
      expect(agents.containsKey('manager'), isFalse);
      expect(agents.containsKey('planner'), isFalse);
      expect(agents.length, 9);
      for (final v in agents.values) {
        expect(v, {
          'provider': 'opendesign',
          'model': 'deepseek-v4-flash',
          'reasoning_effort': '',
        });
      }

      // Main model route is unchanged; all 11 agents now assigned.
      expect(
        app.toastTexts,
        contains('已设置 9 个未指定代理：opendesign::deepseek-v4-flash · 默认（空）'),
      );
      expect(find.text('已分配 11 / 11 代理'), findsOneWidget);
      expect(find.text('11 / 11'), findsOneWidget);
      expect(
        find.text('route key  opendesign::deepseek-v4-flash'),
        findsOneWidget,
      );
      expect(find.text('推理强度 默认'), findsOneWidget);
      expect(
        find.text('推理强度 high'),
        findsNothing,
        reason: 'main effort must not be overwritten by the unassigned scope',
      );
    },
  );

  testWidgets(
    'Provider catalog + editor on ModelsView: masked card status, direct key overwrite, refreshed card after save, no env/plaintext anywhere',
    (tester) async {
      final opendesign = sampleProvider(
        configured: true,
        masked: '••••••••abcd',
        source: 'stored',
      );
      final unconfigured = sampleProvider(
        id: 'no-key',
        displayName: 'No Key Provider',
        baseUrl: 'https://api.nokey.example/v1',
        apiKeyEnv: '',
        configured: false,
        masked: '',
        source: 'none',
        models: [
          {'id': 'm1'},
        ],
      );
      final local = sampleProvider(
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
        bundle: sampleModelsBundle(
          main: {
            'provider': 'opendesign',
            'model': 'deepseek-v4-flash',
            'mode': 'model',
            'reasoning_effort': 'high',
          },
          providers: [opendesign, unconfigured, local],
        ),
        available: {
          'data': [
            {
              'id': 'opendesign::deepseek-v4-flash',
              'provider': 'opendesign',
              'model': 'deepseek-v4-flash',
              'galaxy_main': true,
            },
          ],
        },
      );
      var saved = false;
      repo.onSaveProviders = (body) async {
        saved = true;
        final updated = sampleProvider(
          id: 'opendesign',
          displayName: asStr(body['display_name'], 'OpenDesign 直连'),
          configured: true,
          masked: '••••••••wxyz',
          source: 'stored',
        );
        repo.bundle = sampleModelsBundle(
          main: {
            'provider': 'opendesign',
            'model': 'deepseek-v4-flash',
            'mode': 'model',
            'reasoning_effort': 'high',
          },
          providers: [updated, unconfigured, local],
        );
        return <String, dynamic>{
          'ok': true,
          'providers': [updated],
          'updated': 1,
        };
      };
      final app = await _pumpModelsView(tester, repo);

      // Scroll to the provider catalog.
      await tester.ensureVisible(
        find.byKey(const Key('models_provider_opendesign')),
      );
      await tester.pumpAndSettle();

      // Provider cards show display-safe status derived from server fields.
      expect(find.text('密钥已配置 · ••••••••abcd'), findsOneWidget);
      expect(find.text('未配置'), findsOneWidget);
      expect(find.text('本机免密钥'), findsOneWidget);
      expect(find.textContaining('本地直连 · 无需密钥'), findsNothing);
      expect(find.textContaining('api_key_env'), findsNothing);
      expect(find.textContaining('环境变量'), findsNothing);
      expect(find.textContaining('密钥只通过服务端环境变量提供'), findsNothing);
      expect(find.textContaining('脱敏展示'), findsWidgets);
      expect(find.textContaining('扫描模型'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Open the editor from the card.
      await tester.tap(find.byKey(const Key('models_edit_provider_opendesign')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('provider_editor_dialog')), findsOneWidget);
      expect(find.text('已配置（••••••••abcd）· 留空保持不变，输入新值即覆盖'), findsOneWidget);
      expect(find.text('安全约束：界面只维护环境变量名'), findsNothing);
      expect(find.byKey(const Key('provider_api_key_env_input')), findsNothing);

      // Overwrite display name and key; stored key is never prefilled.
      final keyField = tester.widget<TextField>(
        find.byKey(const Key('provider_api_key_input')),
      );
      expect(keyField.obscureText, isTrue);
      expect(keyField.controller?.text, isEmpty);
      await tester.enterText(
        find.byKey(const Key('provider_display_name_input')),
        'OpenDesign 直连（新）',
      );
      await tester.enterText(
        find.byKey(const Key('provider_api_key_input')),
        'sk-overwrite-1234',
      );
      await tester.tap(find.byKey(const Key('models_save_provider')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('provider_editor_dialog')), findsNothing);
      expect(saved, isTrue);
      final body = repo.savedProviderBodies.single;
      expect(body['api_key'], 'sk-overwrite-1234');
      expect(body['api_key_env'], 'GALAXY_PROVIDER_OPENDESIGN_KEY');
      expect(body.containsKey('clear_api_key'), isFalse);
      expect(body['display_name'], 'OpenDesign 直连（新）');
      expect(body['models'], [
        {
          'id': 'deepseek-v4-flash',
          'reasoning_efforts': ['low', 'medium', 'high'],
          'default_effort': 'high',
        },
        {'id': 'deepseek-v4-pro'},
      ]);

      // Page reloaded from the fake bundle: masked status refreshed.
      expect(repo.fetchBundleCount, greaterThanOrEqualTo(2));
      expect(find.text('密钥已配置 · ••••••••wxyz'), findsOneWidget);
      expect(find.text('密钥已配置 · ••••••••abcd'), findsNothing);
      expect(find.text('OpenDesign 直连（新）'), findsOneWidget);
      expect(
        app.toastTexts,
        contains('Provider「opendesign」已更新'),
      );
      // The typed key never appears in any rendered page text.
      final rendered = _renderedText(tester);
      expect(rendered.any((t) => t.contains('sk-overwrite-1234')), isFalse);
      expect(rendered.any((t) => t.contains('api_key_env')), isFalse);
      expect(rendered.any((t) => t.contains('GALAXY_PROVIDER_OPENDESIGN_KEY')), isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ModelsView clear saved key: providers-map body with hidden env, editor status refreshes, cancel still reloads so card shows 未配置',
    (tester) async {
      final configured = sampleProvider(
        configured: true,
        masked: '••••••••abcd',
        source: 'stored',
      );
      final unconfigured = sampleProvider(
        configured: false,
        masked: '',
        source: 'none',
      );
      final repo = ModelsFakeRepo(
        bundle: sampleModelsBundle(
          main: {
            'provider': 'opendesign',
            'model': 'deepseek-v4-flash',
            'mode': 'model',
            'reasoning_effort': 'high',
          },
          providers: [configured],
        ),
        available: {
          'data': [
            {
              'id': 'opendesign::deepseek-v4-flash',
              'provider': 'opendesign',
              'model': 'deepseek-v4-flash',
              'galaxy_main': true,
            },
          ],
        },
      );
      var saveCalls = 0;
      repo.onSaveProviders = (body) async {
        saveCalls++;
        repo.bundle = sampleModelsBundle(
          main: {
            'provider': 'opendesign',
            'model': 'deepseek-v4-flash',
            'mode': 'model',
            'reasoning_effort': 'high',
          },
          providers: [unconfigured],
        );
        return <String, dynamic>{
          'ok': true,
          'providers': [unconfigured],
          'updated': 1,
        };
      };
      final app = await _pumpModelsView(tester, repo);
      await tester.ensureVisible(
        find.byKey(const Key('models_provider_opendesign')),
      );
      await tester.pumpAndSettle();
      expect(find.text('密钥已配置 · ••••••••abcd'), findsOneWidget);
      final loadsBefore = repo.fetchBundleCount;

      await tester.tap(
        find.byKey(const Key('models_edit_provider_opendesign')),
      );
      await tester.pumpAndSettle();
      expect(find.text('已配置 · ••••••••abcd'), findsOneWidget);

      await tester.tap(find.byKey(const Key('provider_clear_key_btn')));
      await tester.pumpAndSettle();
      expect(find.text('清除已保存的 API Key？'), findsOneWidget);
      await tester.tap(find.text('清除密钥'));
      await tester.pumpAndSettle();

      expect(saveCalls, 1);
      final body = repo.savedProviderBodies.single;
      final entry = (body['providers'] as Map<String, dynamic>)['opendesign']
          as Map<String, dynamic>;
      expect(entry['clear_api_key'], isTrue);
      expect(entry.containsKey('api_key'), isFalse);
      expect(entry['api_key_env'], 'GALAXY_PROVIDER_OPENDESIGN_KEY');

      // Editor stays open and its masked status refreshes from the response.
      expect(find.byKey(const Key('provider_editor_dialog')), findsOneWidget);
      expect(find.text('未配置'), findsOneWidget);
      expect(find.byKey(const Key('provider_clear_key_btn')), findsNothing);

      // Cancel still reports "changed" so ModelsView reloads the catalog.
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('provider_editor_dialog')), findsNothing);
      expect(repo.fetchBundleCount, greaterThan(loadsBefore));
      await tester.ensureVisible(
        find.byKey(const Key('models_provider_opendesign')),
      );
      await tester.pumpAndSettle();
      expect(find.text('未配置'), findsOneWidget);
      expect(find.text('密钥已配置 · ••••••••abcd'), findsNothing);
      expect(app.toastTexts, contains('已清除已保存的 API Key'));
      expect(tester.takeException(), isNull);
    },
  );
}
