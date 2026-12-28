import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/features/models/models_bulk_dialog.dart';
import 'package:material_ui/material_ui.dart';

import 'models_test_support.dart';

const List<BulkModelOption> _options = <BulkModelOption>[
  BulkModelOption(
    key: 'opendesign::deepseek-v4-flash',
    provider: 'opendesign',
    model: 'deepseek-v4-flash',
    isMain: true,
    source: 'gateway',
  ),
  BulkModelOption(
    key: 'opendesign::deepseek-v4-pro',
    provider: 'opendesign',
    model: 'deepseek-v4-pro',
    roles: <String>['agent:planner'],
    source: 'provider',
  ),
  BulkModelOption(
    key: 'local::qwen3-32b',
    provider: 'local',
    model: 'qwen3-32b',
    source: 'provider',
  ),
];

class _BulkHost extends StatefulWidget {
  final List<BulkModelOption> options;
  final List<String> agentNames;
  final Map<String, String> currentAgentModels;
  final BulkSetSaver onApply;

  const _BulkHost({
    required this.options,
    required this.agentNames,
    required this.currentAgentModels,
    required this.onApply,
  });

  @override
  State<_BulkHost> createState() => _BulkHostState();
}

class _BulkHostState extends State<_BulkHost> {
  BulkSetRequest? result;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ElevatedButton(
        key: const Key('open_bulk_dialog'),
        onPressed: () async {
          final r = await showBulkSetDialog(
            context,
            options: widget.options,
            agentNames: widget.agentNames,
            currentAgentModels: widget.currentAgentModels,
            onApply: widget.onApply,
          );
          if (mounted) setState(() => result = r);
        },
        child: const Text('open bulk dialog'),
      ),
    );
  }
}

Future<_BulkHostState> _openDialog(
  WidgetTester tester, {
  List<BulkModelOption> options = _options,
  List<String> agentNames = kTestAgentNames,
  Map<String, String> currentAgentModels = const {},
  required BulkSetSaver onApply,
  Size size = const Size(1600, 1000),
}) async {
  final app = RecordingAppController(
    repository: ModelsFakeRepo(bundle: sampleModelsBundle()),
  );
  await pumpGalaxyWidget(
    tester,
    app: app,
    home: _BulkHost(
      options: options,
      agentNames: agentNames,
      currentAgentModels: currentAgentModels,
      onApply: onApply,
    ),
    size: size,
  );
  await tester.tap(find.byKey(const Key('open_bulk_dialog')));
  await tester.pumpAndSettle();
  return tester.state<_BulkHostState>(find.byType(_BulkHost));
}

String _previewText(WidgetTester tester) {
  final text = tester.widget<Text>(
    find.byKey(const Key('models_bulk_preview_text')),
  );
  return text.data ?? '';
}

Future<void> _pickModel(WidgetTester tester, String key) async {
  await tester.tap(find.byKey(const Key('models_bulk_model')));
  await tester.pumpAndSettle();
  await tester.tap(find.text(key).last);
  await tester.pumpAndSettle();
}

Future<void> _pickEffort(WidgetTester tester, String label) async {
  await tester.tap(find.byKey(const Key('models_bulk_effort')));
  await tester.pumpAndSettle();
  await tester.tap(find.text(label).last);
  await tester.pumpAndSettle();
}

bool _applyEnabled(WidgetTester tester) {
  final btn = tester.widget<GradientButton>(
    find.byKey(const Key('models_bulk_apply')),
  );
  return btn.onPressed != null;
}

void main() {
  testWidgets(
    'all scope: initial state disables apply, selection updates preview, apply returns main+11 agents selection',
    (tester) async {
      final applied = <BulkSetRequest>[];
      final host = await _openDialog(
        tester,
        onApply: (req) async {
          applied.add(req);
          return null;
        },
      );

      // Title / subtitle / controls.
      expect(find.byKey(const Key('models_bulk_dialog')), findsOneWidget);
      expect(find.text('一键设置全部模型'), findsOneWidget);
      expect(find.textContaining('POST /api/model-assignments'), findsOneWidget);
      expect(find.byKey(const Key('models_bulk_model')), findsOneWidget);
      expect(find.byKey(const Key('models_bulk_effort')), findsOneWidget);
      expect(find.byKey(const Key('models_bulk_scope_all')), findsOneWidget);
      expect(find.byKey(const Key('models_bulk_scope_unassigned')), findsOneWidget);
      expect(find.text('全部：主模型 + 11 个代理'), findsOneWidget);
      expect(find.text('仅未指定的代理（保留已分配）'), findsOneWidget);
      expect(find.text('应用到全部'), findsOneWidget);
      expect(find.text('取消'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Initial: no model selected -> apply disabled, prompt shown, default effort.
      expect(_applyEnabled(tester), isFalse);
      expect(_previewText(tester), '请选择要应用的模型');

      // Pick model -> preview shows all scope with default effort; apply enabled.
      await _pickModel(tester, 'opendesign::deepseek-v4-pro');
      expect(_applyEnabled(tester), isTrue);
      expect(
        _previewText(tester),
        '将把 主模型 + 11 个代理 设为 opendesign::deepseek-v4-pro · 思考强度 默认（空）',
      );

      // Pick high effort -> preview updates.
      await _pickEffort(tester, 'high');
      expect(
        _previewText(tester),
        '将把 主模型 + 11 个代理 设为 opendesign::deepseek-v4-pro · 思考强度 high',
      );

      // Apply -> onApply called once with scope=all and all 11 agents, then closes.
      await tester.tap(find.byKey(const Key('models_bulk_apply')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('models_bulk_dialog')), findsNothing);
      expect(applied, hasLength(1));
      final req = applied.single;
      expect(req.provider, 'opendesign');
      expect(req.model, 'deepseek-v4-pro');
      expect(req.routeKey, 'opendesign::deepseek-v4-pro');
      expect(req.effort, 'high');
      expect(req.scope, BulkSetScope.all);
      expect(req.targetAgentNames, kTestAgentNames);
      expect(host.result, same(req));
    },
  );

  testWidgets(
    'unassigned scope: preview counts only empty-model agents and request targets only those',
    (tester) async {
      final current = <String, String>{
        'manager': 'opendesign::deepseek-v4-pro',
        'reviewer_logic': 'local::qwen3-32b',
      };
      final applied = <BulkSetRequest>[];
      final host = await _openDialog(
        tester,
        currentAgentModels: current,
        onApply: (req) async {
          applied.add(req);
          return null;
        },
      );

      // Default scope copy reflects unassigned status in the tile subtitle.
      expect(
        find.text('只设置 9 个未指定代理；主模型与已分配代理保持不变'),
        findsOneWidget,
      );

      await _pickModel(tester, 'local::qwen3-32b');
      await tester.tap(find.byKey(const Key('models_bulk_scope_unassigned')));
      await tester.pumpAndSettle();
      expect(
        _previewText(tester),
        '仅将 9 个未指定代理 设为 local::qwen3-32b · 思考强度 默认（空）；主模型与已分配代理保持不变',
      );
      expect(_applyEnabled(tester), isTrue);

      await tester.tap(find.byKey(const Key('models_bulk_apply')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('models_bulk_dialog')), findsNothing);
      expect(applied, hasLength(1));
      final req = applied.single;
      expect(req.scope, BulkSetScope.unassigned);
      expect(req.effort, '');
      expect(req.targetAgentNames, [
        'context_curator',
        'kb_ingestion',
        'l4_curator',
        'mind_curator',
        'world_narrator',
        'reviewer_evidence',
        'reviewer_safety',
        'executor_archivist',
        'planner',
      ]);
      expect(req.targetAgentNames, isNot(contains('manager')));
      expect(req.targetAgentNames, isNot(contains('reviewer_logic')));
      expect(host.result, same(req));
    },
  );

  testWidgets(
    'unassigned scope with nothing left disables apply with a clear hint; switching back to all re-enables',
    (tester) async {
      final allAssigned = <String, String>{
        for (final n in kTestAgentNames) n: 'opendesign::deepseek-v4-flash',
      };
      await _openDialog(
        tester,
        currentAgentModels: allAssigned,
        onApply: (req) async => null,
      );

      expect(
        find.text('当前没有未指定的代理；主模型与已分配代理保持不变'),
        findsOneWidget,
      );

      await _pickModel(tester, 'opendesign::deepseek-v4-flash');
      expect(_applyEnabled(tester), isTrue);

      await tester.tap(find.byKey(const Key('models_bulk_scope_unassigned')));
      await tester.pumpAndSettle();
      expect(_previewText(tester), '没有未指定的代理，无需应用');
      expect(_applyEnabled(tester), isFalse);

      // Back to all: 11 agents covered again, apply enabled.
      await tester.tap(find.byKey(const Key('models_bulk_scope_all')));
      await tester.pumpAndSettle();
      expect(
        _previewText(tester),
        '将把 主模型 + 11 个代理 设为 opendesign::deepseek-v4-flash · 思考强度 默认（空）',
      );
      expect(_applyEnabled(tester), isTrue);
    },
  );

  testWidgets(
    'error from saver shows inline error, keeps dialog open and re-enables apply; retry (throw then ok) works',
    (tester) async {
      var phase = 0;
      final applied = <BulkSetRequest>[];
      final host = await _openDialog(
        tester,
        onApply: (req) async {
          if (phase == 0) return '服务端拒绝：boom';
          if (phase == 1) {
            phase = 2;
            throw Exception('网络中断');
          }
          applied.add(req);
          return null;
        },
      );
      await _pickModel(tester, 'opendesign::deepseek-v4-flash');
      await _pickEffort(tester, 'medium');

      // Failure 1: plain error string.
      await tester.tap(find.byKey(const Key('models_bulk_apply')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('models_bulk_dialog')), findsOneWidget);
      expect(find.byKey(const Key('models_bulk_error')), findsOneWidget);
      expect(find.text('服务端拒绝：boom'), findsOneWidget);
      expect(_applyEnabled(tester), isTrue);
      expect(host.result, isNull);
      // Selection is preserved after failure.
      expect(
        _previewText(tester),
        '将把 主模型 + 11 个代理 设为 opendesign::deepseek-v4-flash · 思考强度 medium',
      );

      // Failure 2: thrown exception is surfaced inline too.
      phase = 1;
      await tester.tap(find.byKey(const Key('models_bulk_apply')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('models_bulk_dialog')), findsOneWidget);
      expect(find.text('网络中断'), findsOneWidget);
      expect(_applyEnabled(tester), isTrue);

      // Retry succeeds -> closes and returns request; error cleared on retry start.
      await tester.tap(find.byKey(const Key('models_bulk_apply')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('models_bulk_dialog')), findsNothing);
      expect(applied, hasLength(1));
      expect(host.result, same(applied.single));
    },
  );

  testWidgets(
    'loading state disables apply and ignores double taps until the saver completes',
    (tester) async {
      final completer = Completer<String?>();
      var calls = 0;
      final host = await _openDialog(
        tester,
        onApply: (req) {
          calls++;
          return completer.future;
        },
      );
      await _pickModel(tester, 'opendesign::deepseek-v4-flash');

      await tester.tap(find.byKey(const Key('models_bulk_apply')));
      await tester.pump();
      expect(find.text('应用中…'), findsOneWidget);
      expect(find.text('应用到全部'), findsNothing);
      expect(_applyEnabled(tester), isFalse);
      expect(find.byKey(const Key('models_bulk_dialog')), findsOneWidget);

      // Second tap while in-flight must not start another save.
      await tester.tap(
        find.byKey(const Key('models_bulk_apply')),
        warnIfMissed: false,
      );
      await tester.pump();
      expect(calls, 1);

      completer.complete(null);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('models_bulk_dialog')), findsNothing);
      expect(host.result, isNotNull);
    },
  );

  testWidgets('empty option universe: prompt explains and apply stays disabled', (tester) async {
    await _openDialog(
      tester,
      options: const <BulkModelOption>[],
      onApply: (req) async => null,
    );
    expect(
      _previewText(tester),
      '暂无可选模型：请先配置 Provider 或刷新页面后重试',
    );
    expect(_applyEnabled(tester), isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'dialog stays readable at 1280x720 and 1600x1000 without overflow and actions stay on-screen',
    (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      for (final size in const <Size>[Size(1280, 720), Size(1600, 1000)]) {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        final app = RecordingAppController(
          repository: ModelsFakeRepo(bundle: sampleModelsBundle()),
        );
        await pumpGalaxyWidget(
          tester,
          app: app,
          home: _BulkHost(
            options: _options,
            agentNames: kTestAgentNames,
            currentAgentModels: const {},
            onApply: (req) async => null,
          ),
          size: size,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('open_bulk_dialog')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'open at $size');

        await _pickModel(tester, 'opendesign::deepseek-v4-flash');
        await _pickEffort(tester, 'high');
        await tester.tap(find.byKey(const Key('models_bulk_scope_unassigned')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'selected at $size');

        final applyRect = tester.getRect(
          find.byKey(const Key('models_bulk_apply')),
        );
        expect(applyRect.bottom, lessThanOrEqualTo(size.height));
        expect(applyRect.right, lessThanOrEqualTo(size.width));
        final previewRect = tester.getRect(
          find.byKey(const Key('models_bulk_preview')),
        );
        expect(previewRect.width, lessThanOrEqualTo(600));
        expect(previewRect.width, greaterThan(400));
        expect(previewRect.left, greaterThanOrEqualTo(0));
        expect(previewRect.right, lessThanOrEqualTo(size.width));

        // Close for the next iteration.
        await tester.tap(find.byKey(const Key('models_bulk_cancel')));
        await tester.pumpAndSettle();
      }
    },
  );
}
