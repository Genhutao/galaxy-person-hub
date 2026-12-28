import 'package:flutter_test/flutter_test.dart';
import 'package:galaxy_ui/data/repositories/galaxy_repository.dart';
import 'package:galaxy_ui/domain/models/galaxy_snapshots.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:material_ui/material_ui.dart';

/// Agent names in the same order the Hub reports them.
const List<String> kTestAgentNames = <String>[
  'manager',
  'context_curator',
  'kb_ingestion',
  'l4_curator',
  'mind_curator',
  'world_narrator',
  'reviewer_evidence',
  'reviewer_logic',
  'reviewer_safety',
  'executor_archivist',
  'planner',
];

typedef SaveProvidersHandler =
    Future<Map<String, dynamic>> Function(Map<String, dynamic> body);
typedef DiscoverHandler =
    Future<Map<String, dynamic>> Function(Map<String, dynamic> body);
typedef SaveAssignmentsHandler =
    Future<Map<String, dynamic>> Function(Map<String, dynamic> patch);

/// In-memory [GalaxyRepository] fake: no network, records every request body,
/// and applies model-assignment patches to the in-memory bundle so the page's
/// post-save `_load()` observes the new assignments.
class ModelsFakeRepo extends GalaxyRepository {
  ModelsBundle bundle;
  Map<String, dynamic> available;

  final List<Map<String, dynamic>> savedProviderBodies = [];
  final List<Map<String, dynamic>> discoverBodies = [];
  final List<Map<String, dynamic>> savedAssignmentPatches = [];

  int fetchBundleCount = 0;
  int fetchAvailableCount = 0;
  Object? fetchBundleError;

  SaveProvidersHandler? onSaveProviders;
  DiscoverHandler? onDiscover;
  SaveAssignmentsHandler? onSaveAssignments;

  ModelsFakeRepo({
    required this.bundle,
    Map<String, dynamic>? available,
  }) : available = available ?? <String, dynamic>{'data': <dynamic>[]};

  @override
  Future<ModelsBundle> fetchModelsBundle() async {
    fetchBundleCount++;
    final err = fetchBundleError;
    if (err != null) throw err;
    return bundle;
  }

  @override
  Future<Map<String, dynamic>> fetchAvailableModels() async {
    fetchAvailableCount++;
    return available;
  }

  @override
  Future<Map<String, dynamic>> discoverProviderModels(
    Map<String, dynamic> body,
  ) async {
    discoverBodies.add(Map<String, dynamic>.from(body));
    final handler = onDiscover;
    if (handler != null) return handler(body);
    return <String, dynamic>{
      'ok': false,
      'code': 'discover_failed',
      'error': 'fake repo has no discover handler',
      'models': <dynamic>[],
      'count': 0,
    };
  }

  @override
  Future<Map<String, dynamic>> saveModelProviders(
    Map<String, dynamic> body,
  ) async {
    savedProviderBodies.add(Map<String, dynamic>.from(body));
    final handler = onSaveProviders;
    if (handler != null) return handler(body);
    return <String, dynamic>{'ok': true, 'providers': <dynamic>[], 'updated': 1};
  }

  @override
  Future<Map<String, dynamic>> saveModelAssignments(
    Map<String, dynamic> patch,
  ) async {
    savedAssignmentPatches.add(Map<String, dynamic>.from(patch));
    final handler = onSaveAssignments;
    if (handler != null) return handler(patch);
    _applyPatchToBundle(patch);
    return <String, dynamic>{'ok': true};
  }

  void _applyPatchToBundle(Map<String, dynamic> patch) {
    final assignments = Map<String, dynamic>.from(bundle.assignments);
    final main = Map<String, dynamic>.from(asMap(assignments['main']));
    final patchMain = asMap(patch['main']);
    if (patchMain.isNotEmpty) {
      main.addAll(patchMain);
      _syncKey(main);
    }
    assignments['main'] = main;
    final agents = <String, dynamic>{
      for (final e in asMap(assignments['agents']).entries)
        e.key: Map<String, dynamic>.from(asMap(e.value)),
    };
    final patchAgents = asMap(patch['agents']);
    for (final e in patchAgents.entries) {
      final next = <String, dynamic>{...asMap(agents[e.key]), ...asMap(e.value)};
      _syncKey(next);
      agents[e.key] = next;
    }
    assignments['agents'] = agents;
    bundle = ModelsBundle(
      assignments: assignments,
      agentNames: bundle.agentNames,
      providers: bundle.providers,
      upstream: bundle.upstream,
      agentRuntime: bundle.agentRuntime,
    );
  }

  static void _syncKey(Map<String, dynamic> route) {
    final model = asStr(route['model']).trim();
    final provider = asStr(route['provider']).trim();
    route['key'] = model.isEmpty
        ? ''
        : (provider.isEmpty ? model : '$provider::$model');
  }
}

/// [AppController] that records toasts instead of scheduling dismissal timers,
/// keeping widget tests free of pending timers.
class RecordingAppController extends AppController {
  final List<ToastMessage> recordedToasts = [];

  RecordingAppController({super.repository});

  @override
  void toast(
    String text, {
    ToastKind kind = ToastKind.info,
    String? actionLabel,
    VoidCallback? onAction,
    Duration duration = const Duration(milliseconds: 4200),
  }) {
    recordedToasts.add(
      ToastMessage(
        id: 'recorded_${recordedToasts.length}',
        text: text,
        kind: kind,
      ),
    );
  }

  List<String> get toastTexts =>
      recordedToasts.map((t) => t.text).toList(growable: false);
}

/// Builds a models bundle with all agents present (empty unless overridden).
ModelsBundle sampleModelsBundle({
  Map<String, dynamic>? main,
  Map<String, Map<String, dynamic>>? agents,
  List<Map<String, dynamic>>? providers,
  List<Map<String, dynamic>>? agentRuntime,
}) {
  final agentMap = <String, dynamic>{
    for (final n in kTestAgentNames)
      n: <String, dynamic>{
        'provider': '',
        'model': '',
        'key': '',
        'reasoning_effort': '',
      },
  };
  if (agents != null) {
    for (final e in agents.entries) {
      final next = <String, dynamic>{
        ...asMap(agentMap[e.key]),
        ...e.value,
      };
      ModelsFakeRepo._syncKey(next);
      agentMap[e.key] = next;
    }
  }
  final mainMap = <String, dynamic>{
    'mode': 'auto',
    'provider': '',
    'model': '',
    'key': '',
    'reasoning_effort': '',
    ...?main,
  };
  ModelsFakeRepo._syncKey(mainMap);
  return ModelsBundle(
    assignments: <String, dynamic>{
      'main': mainMap,
      'agents': agentMap,
      'bridge': <String, dynamic>{'enabled': false, 'base_url': ''},
    },
    agentNames: List<String>.from(kTestAgentNames),
    providers: providers ?? const <Map<String, dynamic>>[],
    upstream: const <String, dynamic>{},
    agentRuntime: agentRuntime ??
        <Map<String, dynamic>>[
          for (final n in kTestAgentNames)
            <String, dynamic>{
              'agent': n,
              'role': '测试角色 $n',
              'runs': 0,
              'experiences': 0,
              'permissions': <String>[],
            },
        ],
  );
}

/// Sample provider entry in the GET /api/model-providers shape.
Map<String, dynamic> sampleProvider({
  String id = 'opendesign',
  String displayName = 'OpenDesign 直连',
  String baseUrl = 'https://api.opendesign.example/v1',
  String apiKeyEnv = 'GALAXY_PROVIDER_OPENDESIGN_KEY',
  bool configured = true,
  bool localNoKey = false,
  String masked = '••••••••abcd',
  String source = 'stored',
  List<Map<String, dynamic>>? models,
}) {
  return <String, dynamic>{
    'id': id,
    'display_name': displayName,
    'base_url': baseUrl,
    'api_key_env': apiKeyEnv,
    'api_key_configured': configured,
    'api_key_source': source,
    'api_key_masked': masked,
    'local_no_key': localNoKey,
    'models': models ??
        <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'deepseek-v4-flash',
            'reasoning_efforts': <String>['low', 'medium', 'high'],
            'default_effort': 'high',
          },
          <String, dynamic>{'id': 'deepseek-v4-pro'},
        ],
  };
}

/// Pumps a single widget inside the Galaxy theme + AppScope.
Future<void> pumpGalaxyWidget(
  WidgetTester tester, {
  required AppController app,
  required Widget home,
  Size size = const Size(1600, 1000),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    AppScope(
      controller: app,
      child: MaterialApp(
        theme: buildGalaxyTheme(),
        home: Scaffold(body: home),
      ),
    ),
  );
  await tester.pumpAndSettle();
}
