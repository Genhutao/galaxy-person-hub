import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:galaxy_ui/data/repositories/galaxy_repository.dart';
import 'package:galaxy_ui/data/services/api_client.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/features/qq/qq_view.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

// 1x1 transparent PNG used as the dedicated login QR payload.
const String _kPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

http.Response _jsonResp(Map<String, dynamic> body, [int status = 200]) {
  return http.Response.bytes(
    utf8.encode(jsonEncode(body)),
    status,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );
}

Map<String, dynamic> _legacyStatus() {
  return <String, dynamic>{
    'ok': true,
    'service': 'galaxy-qq-bridge',
    'version': '1.0.0',
    'qq': <String, dynamic>{
      'installed': true,
      'installed_version': '9.9.20',
      'latest_version': '9.9.38',
      'update_available': true,
      'running': false,
      'qq_pids': <int>[],
    },
    'neronet': <String, dynamic>{
      'installed': true,
      'install_dir': 'C:/galaxy/neronet',
      'installed_version': '2.3.3',
      'latest_version': '2.3.3',
      'latest_error': '',
      'update_available': false,
      'update_state': <String, dynamic>{},
      'bridge_running': false,
      'owned_processes': <dynamic>[],
      'webui_port': 15099,
      'webui_url': '',
      'webui_reachable': false,
      'readiness': <String, dynamic>{'node': true, 'installed': true},
      'onebot_http': <String, dynamic>{
        'reachable': false,
        'online': false,
        'authenticated': false,
        'code': 'account_not_bound',
      },
      'onebot_configured': false,
      'onebot_http_port': 13010,
      'onebot_ws_port': 13011,
      'onebot_post_url': '',
      'node': <String, dynamic>{'ok': true, 'version': 'v22.11.0'},
      'node_ok': true,
      'note': '',
    },
    'running': <String, dynamic>{'qq': false, 'bridge': false},
    'onebot': <String, dynamic>{
      'configured': false,
      'http_port': 13010,
      'ws_port': 13011,
      'probe': <String, dynamic>{},
    },
    'forward': <String, dynamic>{'ingest_url': '', 'hub_url': ''},
    'admin_key_required': false,
    'post_token_required': false,
  };
}

Map<String, dynamic> _isoPayload({
  bool prepared = true,
  bool preparing = false,
  String prepareState = 'idle',
  int progress = 0,
  bool running = false,
  bool loggedIn = false,
  String uin = '',
  bool updateAvailable = false,
  String dedicatedVersion = '9.9.38-55539',
  String sourceVersion = '9.9.38-55539',
  List<int> pids = const <int>[],
  List<int> mainPids = const <int>[32296],
  int personalCount = 3,
  bool loginWindow = false,
  String bridgeState = 'stopped',
  bool bridgeReady = false,
  bool onebotHttpOk = false,
  String bridgeError = '',
}) {
  return <String, dynamic>{
    'ok': true,
    'isolated': <String, dynamic>{
      'enabled': true,
      'dir': 'C:/Users/PC/.galaxy-qq-bridge/isolated',
      'prepared': prepared,
      'preparing': preparing,
      'prepare_state': <String, dynamic>{
        'state': prepareState,
        'progress': progress,
        'message': '',
        'error': '',
      },
      'qq_exe': prepared
          ? 'C:/Users/PC/.galaxy-qq-bridge/isolated/QQ/QQ.exe'
          : '',
      'qq_dir': prepared ? 'C:/Users/PC/.galaxy-qq-bridge/isolated/QQ' : '',
      'profile_dir': prepared
          ? 'C:/Users/PC/.galaxy-qq-bridge/isolated/profile'
          : '',
      'dedicated_version': dedicatedVersion,
      'source_path': 'E:/QQ/QQ.exe',
      'source_version': sourceVersion,
      'update_available': updateAvailable,
      'running': running,
      'pids': pids,
      'main_pids': mainPids,
      'personal_count': personalCount,
      'login_window': loginWindow
          ? <String, dynamic>{
              'hwnd': 1052712,
              'title': 'QQ',
              'w': 320,
              'h': 460,
            }
          : null,
      'logged_in': loggedIn,
      'account_uin': uin,
      'account_source': loggedIn ? 'cmdline' : 'none',
      'bound_uin': '',
      'auto_bridge': true,
      'launched_at': running ? 1798000000.0 : 0.0,
      'last_error': '',
    },
    'bridge': <String, dynamic>{
      'auto': true,
      'state': bridgeState,
      'ready': bridgeReady,
      'uin': uin,
      'pid': bridgeState == 'stopped' ? 0 : 5555,
      'bot_pid': running && pids.isNotEmpty ? pids.first : 0,
      'admin_pid': mainPids.isNotEmpty ? mainPids.first : 0,
      'mode': 'isolated_auto',
      'onebot_http_ok': onebotHttpOk,
      'onebot_http_port': 13010,
      'onebot_ws_port': 13011,
      'webui_port': 15099,
      'message': '',
      'error': bridgeError,
      'last_action': '',
    },
  };
}

/// In-memory fake of the QQ bridge HTTP surface (only the isolated endpoints
/// reach MockClient; legacy fetch methods are overridden on the repository).
class _Backend {
  Map<String, dynamic> legacyStatus;
  Map<String, dynamic>? iso;
  Map<String, dynamic>? qr;
  Map<String, dynamic> Function(String path, Map<String, dynamic> body)? onPost;

  int statusCalls = 0;
  int isoStatusCalls = 0;
  int qrCalls = 0;
  final List<Map<String, dynamic>> posts = <Map<String, dynamic>>[];

  _Backend({required this.legacyStatus, this.iso, this.qr});

  Future<http.Response> handle(http.Request req) async {
    final tail = req.url.path.replaceFirst('/gateway/qq', '');
    if (req.method == 'GET') {
      if (tail == '/qq/isolated/status') {
        isoStatusCalls++;
        final cur = iso;
        if (cur == null) {
          return _jsonResp(<String, dynamic>{
            'ok': false,
            'code': 'http_404',
            'error': '请求失败（HTTP 404）',
          }, 404);
        }
        return _jsonResp(cur);
      }
      if (tail == '/qq/isolated/qr') {
        qrCalls++;
        final cur = qr;
        if (cur == null) {
          return _jsonResp(<String, dynamic>{
            'ok': false,
            'code': 'qq_window_not_found',
            'message': '未检测到专属 QQ 登录窗口',
          });
        }
        return _jsonResp(cur);
      }
      return _jsonResp(<String, dynamic>{
        'ok': false,
        'code': 'not_found',
        'error': 'not found',
      }, 404);
    }
    Map<String, dynamic> body = <String, dynamic>{};
    try {
      final decoded = jsonDecode(req.body);
      if (decoded is Map) body = Map<String, dynamic>.from(decoded);
    } catch (_) {
      // ignore malformed body
    }
    posts.add(<String, dynamic>{'path': tail, 'body': body});
    final custom = onPost;
    if (custom != null) return _jsonResp(custom(tail, body));
    return _jsonResp(<String, dynamic>{'ok': true});
  }
}

class _FakeQqRepo extends GalaxyRepository {
  final _Backend backend;

  _FakeQqRepo(this.backend)
    : super(
        api: ApiClient(
          client: MockClient(backend.handle),
          gatewayOrigin: 'http://127.0.0.1:1',
        ),
      );

  @override
  Future<Map<String, dynamic>> fetchQqBridgeStatus() async {
    backend.statusCalls++;
    return Map<String, dynamic>.from(backend.legacyStatus);
  }

  @override
  Future<Map<String, dynamic>> fetchPhoneQqStatus() async =>
      <String, dynamic>{};

  @override
  Future<Map<String, dynamic>> fetchOutbox({String status = ''}) async =>
      <String, dynamic>{};

  @override
  Future<Map<String, dynamic>> fetchQqQr({int? hwnd}) async =>
      <String, dynamic>{
        'ok': false,
        'code': 'qq_window_not_found',
        'message': '未检测到 QQ 登录窗口',
      };
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

Future<void> _pumpQqPage(
  WidgetTester tester, {
  required _FakeQqRepo repo,
  Size size = const Size(1600, 1000),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final app = AppController(repository: repo);
  await tester.pumpWidget(
    AppScope(
      controller: app,
      child: MaterialApp(
        theme: buildGalaxyTheme(),
        home: const Scaffold(body: QqBridgeView()),
      ),
    ),
  );
  // Post-frame callbacks trigger _load(); repeating pulse animations make
  // pumpAndSettle unsuitable, so pump fixed frames instead.
  await _settle(tester);
  expect(tester.takeException(), isNull);
}

Future<void> _disposeQqPage(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  // Let AppController toast auto-dismiss timers fire before the test invariant check.
  await tester.pump(const Duration(seconds: 8));
  await tester.pump(const Duration(milliseconds: 30));
  expect(tester.takeException(), isNull);
}

bool _enabled(WidgetTester tester, Key key) {
  final dynamic widget = tester.widget(find.byKey(key));
  return widget.onPressed != null;
}

Future<void> _tapKey(WidgetTester tester, Key key) async {
  final finder = find.byKey(key);
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await _settle(tester);
}

String _statusText(WidgetTester tester) {
  return tester.widget<Text>(find.byKey(const Key('qq_iso_status_text'))).data ?? '';
}

List<String> _toastTexts(WidgetTester tester) {
  final app = AppScope.of(
    tester.element(find.byType(QqBridgeView)),
    listen: false,
  );
  return app.toasts.map((t) => t.text).toList();
}

void main() {
  testWidgets('404 isolated status degrades gracefully to legacy bridge view', (
    tester,
  ) async {
    final backend = _Backend(legacyStatus: _legacyStatus(), iso: null);
    final repo = _FakeQqRepo(backend);
    await _pumpQqPage(tester, repo: repo, size: const Size(1280, 720));

    expect(backend.isoStatusCalls, greaterThanOrEqualTo(1));
    expect(_statusText(tester), '专属 QQ 后端未就绪/旧版桥');
    expect(
      find.textContaining('专属 QQ 后端未就绪/旧版桥'),
      findsWidgets,
    );
    expect(find.text('专属 QQ 运行总览'), findsOneWidget);
    expect(find.text('专属 QQ'), findsOneWidget);
    expect(find.text('专属登录'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Old manual/legacy controls are gone from the main UI.
    expect(find.textContaining('安全待命启动'), findsNothing);
    expect(find.textContaining('受控注入'), findsNothing);
    expect(find.textContaining('打开官方 QQ'), findsNothing);
    expect(find.textContaining('配置 OneBot 接入'), findsNothing);
    expect(find.textContaining('只读探测 OneBot'), findsNothing);
    expect(find.text('扫码登录'), findsNothing);
    expect(find.textContaining('安装包列表'), findsNothing);
    expect(find.byKey(const Key('qq_install_btn')), findsNothing);

    // Legacy status/outbox panels still render against an old bridge.
    expect(find.text('OneBot 与消息投递'), findsOneWidget);
    expect(find.text('QQ 渠道 Outbox'), findsOneWidget);
    expect(find.text('NeroNet 桥'), findsOneWidget);

    // Isolated actions stay disabled while the endpoint is unavailable.
    expect(_enabled(tester, const Key('qq_iso_launch')), isFalse);
    expect(_enabled(tester, const Key('qq_iso_stop')), isFalse);
    expect(_enabled(tester, const Key('qq_iso_prepare')), isFalse);
    expect(_enabled(tester, const Key('qq_iso_update')), isFalse);
    expect(_enabled(tester, const Key('qq_iso_restart_bridge')), isFalse);
    expect(find.byKey(const Key('qq_iso_qr_refresh')), findsOneWidget);

    // Isolated status is polled every ~2s while mounted.
    final before = backend.isoStatusCalls;
    await tester.pump(const Duration(seconds: 2));
    await _settle(tester);
    expect(backend.isoStatusCalls, greaterThan(before));
    expect(tester.takeException(), isNull);

    // Manual refresh button still works.
    final statusBefore = backend.statusCalls;
    await _tapKey(tester, const Key('qq_refresh_btn'));
    expect(backend.statusCalls, greaterThan(statusBefore));
    expect(_toastTexts(tester).join('\n'), contains('QQ 桥接状态已刷新'));
    expect(tester.takeException(), isNull);

    await _disposeQqPage(tester);
  });

  testWidgets('prepared isolated instance shows status, facts and action states', (
    tester,
  ) async {
    final backend = _Backend(
      legacyStatus: _legacyStatus(),
      iso: _isoPayload(
        prepared: true,
        pids: const <int>[],
        mainPids: const <int>[32296, 40120],
        personalCount: 4,
        dedicatedVersion: '9.9.38-55539',
        sourceVersion: '9.9.38-55539',
      ),
    );
    final repo = _FakeQqRepo(backend);
    await _pumpQqPage(tester, repo: repo);

    expect(_statusText(tester), '已就绪');
    expect(find.text('专属 QQ 运行总览'), findsOneWidget);
    expect(find.text('专属 QQ'), findsOneWidget);
    expect(find.text('专属登录'), findsOneWidget);
    expect(find.text('专属 QQ 已停止'), findsOneWidget);
    expect(find.text('专属账号 未登录'), findsOneWidget);
    expect(find.textContaining('未桥接'), findsWidgets);

    // Isolation facts.
    expect(find.textContaining('专属进程 0 · 主 QQ 4 个不受影响'), findsOneWidget);
    expect(
      find.text('C:/Users/PC/.galaxy-qq-bridge/isolated/QQ/QQ.exe'),
      findsOneWidget,
    );
    expect(
      find.text('C:/Users/PC/.galaxy-qq-bridge/isolated/profile'),
      findsOneWidget,
    );
    expect(find.text('E:/QQ/QQ.exe'), findsOneWidget);
    expect(find.text('9.9.38-55539'), findsWidgets);
    expect(
      find.textContaining('只操作专属副本/profile，不启动/注入/结束主 QQ'),
      findsOneWidget,
    );
    expect(find.textContaining('与官方源版本一致'), findsOneWidget);

    // Action enablement: launch/update enabled; stop/prepare/restart disabled.
    expect(_enabled(tester, const Key('qq_iso_launch')), isTrue);
    expect(_enabled(tester, const Key('qq_iso_stop')), isFalse);
    expect(_enabled(tester, const Key('qq_iso_prepare')), isFalse);
    expect(_enabled(tester, const Key('qq_iso_update')), isTrue);
    expect(_enabled(tester, const Key('qq_iso_restart_bridge')), isFalse);
    expect(find.byKey(const Key('qq_iso_qr_refresh')), findsOneWidget);
    expect(_enabled(tester, const Key('qq_iso_qr_refresh')), isFalse);
    expect(find.text('一键接入'), findsWidgets);
    expect(find.text('停止专属 QQ'), findsWidgets);
    expect(find.text('准备专属 QQ'), findsOneWidget);
    expect(find.text('更新专属 QQ'), findsOneWidget);
    expect(find.text('重新桥接'), findsWidgets);

    // Login panel explains the dedicated login window and main-QQ safety.
    expect(find.text('专属登录窗口尚未打开'), findsOneWidget);
    expect(
      find.textContaining('主 QQ 不受影响，也不会自动登录主 QQ 账号'),
      findsWidgets,
    );
    // No QR polling while not running.
    expect(backend.qrCalls, 0);
    expect(find.byKey(const Key('qq_iso_qr_image')), findsNothing);
    expect(tester.takeException(), isNull);

    await _disposeQqPage(tester);
  });

  testWidgets('launch auto-prepares, then polls dedicated QR and auto-bridges after login', (
    tester,
  ) async {
    final backend = _Backend(
      legacyStatus: _legacyStatus(),
      iso: _isoPayload(prepared: false, prepareState: 'idle'),
      qr: null,
    );
    backend.onPost = (path, body) {
      if (path == '/qq/isolated/connect') {
        backend.iso = _isoPayload(
          prepared: false,
          preparing: true,
          prepareState: 'copying',
          progress: 42,
        );
        return <String, dynamic>{
          'ok': true,
          'preparing': true,
          'launch_pending': true,
          'message': '正在准备专属 QQ（复制安装），完成后自动弹出专属登录页',
        };
      }
      return <String, dynamic>{'ok': true};
    };
    final repo = _FakeQqRepo(backend);
    await _pumpQqPage(tester, repo: repo);
    expect(_statusText(tester), '未准备');
    expect(_enabled(tester, const Key('qq_iso_launch')), isTrue);
    expect(_enabled(tester, const Key('qq_iso_prepare')), isTrue);

    await _tapKey(tester, const Key('qq_iso_launch'));
    final launchPost = backend.posts.firstWhere(
      (p) => p['path'] == '/qq/isolated/connect',
    );
    expect(launchPost['body'], isEmpty);
    expect(
      _toastTexts(tester).join('\n'),
      contains('正在准备专属 QQ（复制安装），完成后自动弹出登录页'),
    );
    expect(_statusText(tester), '复制中 42%');
    expect(
      find.textContaining('正在准备专属 QQ（复制安装），完成后自动弹出登录页'),
      findsWidgets,
    );
    expect(_enabled(tester, const Key('qq_iso_launch')), isFalse);
    expect(_enabled(tester, const Key('qq_iso_prepare')), isFalse);
    expect(find.byKey(const Key('qq_iso_qr_image')), findsNothing);

    // Copy completes; dedicated QQ pops its login window; QR becomes available.
    backend.iso = _isoPayload(
      prepared: true,
      running: true,
      pids: const <int>[4242],
      mainPids: const <int>[32296],
      personalCount: 3,
      loginWindow: true,
    );
    backend.qr = <String, dynamic>{
      'ok': true,
      'logged_in': false,
      'hwnd': 1052712,
      'width': 320,
      'height': 460,
      'qr_image_data_url': 'data:image/png;base64,$_kPngBase64',
    };
    await tester.pump(const Duration(seconds: 2));
    await _settle(tester);

    expect(_statusText(tester), '登录页已打开');
    expect(find.byKey(const Key('qq_iso_qr_image')), findsOneWidget);
    expect(
      find.text('请用手机 QQ 扫码登录专属实例；不会自动登录主 QQ 账号'),
      findsOneWidget,
    );
    expect(find.textContaining('专属登录窗口'), findsWidgets);
    expect(_enabled(tester, const Key('qq_iso_stop')), isTrue);
    expect(_enabled(tester, const Key('qq_iso_restart_bridge')), isTrue);
    expect(_enabled(tester, const Key('qq_iso_qr_refresh')), isTrue);
    expect(tester.takeException(), isNull);

    final qrCalls = backend.qrCalls;
    expect(qrCalls, greaterThanOrEqualTo(1));
    // Polls the dedicated login window QR about every 1.8s.
    await tester.pump(const Duration(milliseconds: 1900));
    await _settle(tester);
    expect(backend.qrCalls, greaterThan(qrCalls));

    // Manual QR refresh works too.
    final beforeManual = backend.qrCalls;
    await _tapKey(tester, const Key('qq_iso_qr_refresh'));
    expect(backend.qrCalls, greaterThan(beforeManual));
    expect(
      _toastTexts(tester).join('\n'),
      contains('已刷新专属 QQ 登录二维码'),
    );

    // Login detected: success state + automatic bridging (starting).
    backend.iso = _isoPayload(
      prepared: true,
      running: true,
      loggedIn: true,
      uin: '123456789',
      pids: const <int>[4242],
      mainPids: const <int>[32296],
      personalCount: 3,
      loginWindow: false,
      bridgeState: 'starting',
      bridgeReady: false,
    );
    backend.qr = null;
    await tester.pump(const Duration(seconds: 2));
    await _settle(tester);

    expect(_statusText(tester), '已登录');
    expect(find.text('专属 QQ 已登录：123456789'), findsOneWidget);
    expect(find.text('正在自动桥接 OneBot + NeroNet…'), findsOneWidget);
    expect(find.text('专属账号 123456789'), findsWidgets);
    expect(find.textContaining('自动桥接中'), findsWidgets);
    expect(find.byKey(const Key('qq_iso_qr_image')), findsNothing);
    expect(_enabled(tester, const Key('qq_iso_qr_refresh')), isFalse);
    expect(tester.takeException(), isNull);

    // No more QR polling once logged in.
    final afterLogin = backend.qrCalls;
    await tester.pump(const Duration(milliseconds: 2200));
    await _settle(tester);
    expect(backend.qrCalls, afterLogin);

    // Bridge becomes ready.
    backend.iso = _isoPayload(
      prepared: true,
      running: true,
      loggedIn: true,
      uin: '123456789',
      pids: const <int>[4242],
      mainPids: const <int>[32296],
      personalCount: 3,
      bridgeState: 'ready',
      bridgeReady: true,
      onebotHttpOk: true,
    );
    await tester.pump(const Duration(seconds: 2));
    await _settle(tester);

    expect(find.text('桥接已就绪'), findsOneWidget);
    expect(find.text('OneBot 已就绪'), findsWidgets);
    expect(find.text('OneBot HTTP'), findsWidgets);
    expect(find.text('可达'), findsWidgets);
    expect(find.text('123456789'), findsWidgets);
    expect(tester.takeException(), isNull);

    await _disposeQqPage(tester);
  });

  testWidgets('QR errors and missing login window are handled gracefully', (
    tester,
  ) async {
    final backend = _Backend(
      legacyStatus: _legacyStatus(),
      iso: _isoPayload(
        prepared: true,
        running: true,
        pids: const <int>[4242],
        loginWindow: true,
      ),
      qr: <String, dynamic>{
        'ok': false,
        'code': 'qq_window_not_found',
        'message': '未检测到专属 QQ 登录窗口',
      },
    );
    final repo = _FakeQqRepo(backend);
    await _pumpQqPage(tester, repo: repo);

    await tester.pump(const Duration(seconds: 2));
    await _settle(tester);
    expect(backend.qrCalls, greaterThanOrEqualTo(1));
    expect(find.byKey(const Key('qq_iso_qr_image')), findsNothing);
    expect(
      find.text('未检测到专属登录窗口，点「一键接入」'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    // Running without a visible login window: same actionable hint, no polling.
    backend.iso = _isoPayload(
      prepared: true,
      running: true,
      pids: const <int>[4242],
      loginWindow: false,
    );
    backend.qr = null;
    await tester.pump(const Duration(seconds: 2));
    await _settle(tester);
    final calls = backend.qrCalls;
    await tester.pump(const Duration(milliseconds: 2200));
    await _settle(tester);
    expect(backend.qrCalls, calls);
    expect(
      find.text('未检测到专属登录窗口，点「一键接入」'),
      findsOneWidget,
    );
    expect(find.textContaining('主 QQ 不受影响'), findsWidgets);
    expect(tester.takeException(), isNull);

    await _disposeQqPage(tester);
  });

  testWidgets('prepare, update, restart bridge and stop post the isolated endpoints', (
    tester,
  ) async {
    final backend = _Backend(
      legacyStatus: _legacyStatus(),
      iso: _isoPayload(prepared: false, prepareState: 'idle'),
    );
    backend.onPost = (path, body) {
      if (path == '/qq/isolated/prepare') {
        backend.iso = _isoPayload(
          prepared: false,
          preparing: true,
          prepareState: 'copying',
          progress: 10,
        );
        return <String, dynamic>{
          'ok': true,
          'started': true,
          'preparing': true,
        };
      }
      return <String, dynamic>{'ok': true};
    };
    final repo = _FakeQqRepo(backend);
    await _pumpQqPage(tester, repo: repo);

    // Prepare when not prepared.
    await _tapKey(tester, const Key('qq_iso_prepare'));
    var post = backend.posts.last;
    expect(post['path'], '/qq/isolated/prepare');
    expect(post['body'], <String, dynamic>{'force': false});
    expect(_statusText(tester), '复制中 10%');
    expect(find.textContaining('正在准备专属 QQ（复制安装）'), findsWidgets);
    expect(_enabled(tester, const Key('qq_iso_prepare')), isFalse);

    // Prepared + running + logged in + update available + bridge ready.
    backend.iso = _isoPayload(
      prepared: true,
      running: true,
      loggedIn: true,
      uin: '123456789',
      updateAvailable: true,
      dedicatedVersion: '9.9.33-55539',
      sourceVersion: '9.9.38-55539',
      pids: const <int>[4242],
      mainPids: const <int>[32296],
      personalCount: 5,
      bridgeState: 'ready',
      bridgeReady: true,
      onebotHttpOk: true,
    );
    await tester.pump(const Duration(seconds: 2));
    await _settle(tester);
    expect(_statusText(tester), '已登录');
    expect(find.textContaining('官方源有更新版本'), findsOneWidget);
    expect(find.text('9.9.33-55539'), findsWidgets);
    expect(find.text('9.9.38-55539'), findsWidgets);
    expect(_enabled(tester, const Key('qq_iso_update')), isTrue);
    expect(_enabled(tester, const Key('qq_iso_restart_bridge')), isTrue);
    expect(_enabled(tester, const Key('qq_iso_stop')), isTrue);

    backend.onPost = (path, body) {
      if (path == '/qq/isolated/update') {
        backend.iso = _isoPayload(
          prepared: true,
          preparing: true,
          prepareState: 'copying',
          progress: 30,
          running: false,
          loggedIn: false,
          updateAvailable: true,
          dedicatedVersion: '9.9.33-55539',
          sourceVersion: '9.9.38-55539',
        );
        return <String, dynamic>{
          'ok': true,
          'started': true,
          'state': 'copying',
          'relaunch': true,
        };
      }
      if (path == '/qq/isolated/bridge/restart') {
        return <String, dynamic>{
          'ok': true,
          'started': true,
          'message': '已触发重新自动桥接',
        };
      }
      if (path == '/qq/isolated/stop') {
        backend.iso = _isoPayload(
          prepared: true,
          running: false,
          loggedIn: false,
          updateAvailable: false,
        );
        return <String, dynamic>{
          'ok': true,
          'stopped_pids': <int>[4242],
          'bridge_stopped': <int>[5555],
          'personal_untouched': true,
          'personal_count': 5,
        };
      }
      return <String, dynamic>{'ok': true};
    };

    // Update -> background copying, relaunch requested because it was running.
    await _tapKey(tester, const Key('qq_iso_update'));
    post = backend.posts.last;
    expect(post['path'], '/qq/isolated/update');
    expect(post['body'], <String, dynamic>{'relaunch': true});
    expect(
      _toastTexts(tester).join('\n'),
      contains('已开始更新专属 QQ（同步官方源）'),
    );
    expect(_statusText(tester), '复制中 30%');
    expect(
      find.textContaining('正在更新专属 QQ（同步官方源），完成后自动重启专属实例'),
      findsWidgets,
    );
    expect(_enabled(tester, const Key('qq_iso_update')), isFalse);
    expect(_enabled(tester, const Key('qq_iso_launch')), isFalse);

    // Back to running/ready: restart bridge.
    backend.iso = _isoPayload(
      prepared: true,
      running: true,
      loggedIn: true,
      uin: '123456789',
      pids: const <int>[4242],
      mainPids: const <int>[32296],
      personalCount: 5,
      bridgeState: 'ready',
      bridgeReady: true,
      onebotHttpOk: true,
    );
    await tester.pump(const Duration(seconds: 2));
    await _settle(tester);
    await _tapKey(tester, const Key('qq_iso_restart_bridge'));
    post = backend.posts.last;
    expect(post['path'], '/qq/isolated/bridge/restart');
    expect(post['body'], isEmpty);
    expect(_toastTexts(tester).join('\n'), contains('已触发重新自动桥接'));

    // Stop dedicated QQ only.
    await _tapKey(tester, const Key('qq_iso_stop'));
    post = backend.posts.last;
    expect(post['path'], '/qq/isolated/stop');
    expect(post['body'], isEmpty);
    expect(
      _toastTexts(tester).join('\n'),
      contains('已停止专属进程 1 个 + 本桥自有进程 1 个；主 QQ 5 个进程不受影响'),
    );
    expect(_statusText(tester), '已就绪');
    expect(find.text('专属 QQ 已停止'), findsOneWidget);
    expect(_enabled(tester, const Key('qq_iso_stop')), isFalse);
    expect(tester.takeException(), isNull);

    await _disposeQqPage(tester);
  });

  testWidgets('isolated page stays calm at 1280x720 (compact desktop viewport)', (
    tester,
  ) async {
    final backend = _Backend(
      legacyStatus: _legacyStatus(),
      iso: _isoPayload(
        prepared: true,
        running: true,
        loggedIn: true,
        uin: '123456789',
        bridgeState: 'ready',
        bridgeReady: true,
        onebotHttpOk: true,
        pids: const <int>[4242, 4310],
        mainPids: const <int>[4242],
        personalCount: 8,
      ),
    );
    final repo = _FakeQqRepo(backend);
    await _pumpQqPage(tester, repo: repo, size: const Size(1280, 720));

    expect(find.text('专属 QQ 运行总览'), findsOneWidget);
    expect(find.text('专属 QQ 已登录：123456789'), findsOneWidget);
    expect(find.text('桥接已就绪'), findsOneWidget);
    expect(find.text('专属进程 2 · 主 QQ 8 个不受影响'), findsOneWidget);
    expect(find.text('专属主进程 PID 4242'), findsOneWidget);
    expect(find.text('专属 PID 4310'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await _disposeQqPage(tester);
  });

  testWidgets('dedicated process auto-binds without candidate windows and one-click heals bridge', (
    tester,
  ) async {
    final backend = _Backend(
      legacyStatus: _legacyStatus(),
      iso: _isoPayload(
        prepared: true,
        running: true,
        loggedIn: true,
        uin: '3423343950',
        pids: const <int>[30780],
        mainPids: const <int>[30780],
        bridgeState: 'error',
        bridgeReady: false,
        onebotHttpOk: false,
        bridgeError: '模拟桥异常',
      ),
    );
    backend.onPost = (path, body) {
      if (path == '/qq/isolated/connect') {
        backend.iso = _isoPayload(
          prepared: true,
          running: true,
          loggedIn: true,
          uin: '3423343950',
          pids: const <int>[30780],
          mainPids: const <int>[30780],
          bridgeState: 'ready',
          bridgeReady: true,
          onebotHttpOk: true,
        );
        return <String, dynamic>{
          'ok': true,
          'action': 'ready',
          'logged_in': true,
          'account_uin': '3423343950',
        };
      }
      return <String, dynamic>{'ok': true};
    };
    final repo = _FakeQqRepo(backend);
    await _pumpQqPage(tester, repo: repo);

    // No candidate window UI or raw window handles anywhere.
    expect(find.textContaining('候选窗口'), findsNothing);
    expect(find.textContaining('hwnd '), findsNothing);

    // Even with dedicated QQ running, hero one-click button remains enabled until bridged.
    final heroBtn = find.byKey(const Key('qq_hero_connect'));
    expect(heroBtn, findsOneWidget);
    expect(_enabled(tester, const Key('qq_hero_connect')), isTrue);
    expect(_enabled(tester, const Key('qq_iso_launch')), isTrue);
    expect(find.text('一键接入'), findsWidgets);

    await _tapKey(tester, const Key('qq_hero_connect'));
    expect(
      backend.posts.where((p) => p['path'] == '/qq/isolated/connect').length,
      1,
    );
    expect(find.text('已自动接入'), findsWidgets);
    expect(_enabled(tester, const Key('qq_iso_launch')), isFalse);

    await _disposeQqPage(tester);
  });
}
