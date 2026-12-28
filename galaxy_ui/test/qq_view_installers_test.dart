import 'package:flutter_test/flutter_test.dart';
import 'package:galaxy_ui/data/repositories/galaxy_repository.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/features/qq/qq_view.dart';
import 'package:material_ui/material_ui.dart';

const String _kCurrentId = 'QQ_9.9.33_260813_x64_01.exe';
const String _kOtherId = 'QQ_9.9.38_win-x64.exe';

Map<String, dynamic> _status({
  bool running = false,
  List<int> pids = const [],
  String installed = '9.9.20',
  Map<String, dynamic>? lastInstall,
}) {
  return <String, dynamic>{
    'ok': true,
    'service': 'galaxy-qq-bridge',
    'version': '1.0.0',
    'qq': <String, dynamic>{
      'ok': true,
      'installed': true,
      'path': 'C:/Program Files/Tencent/QQNT/QQ.exe',
      'source': 'registry',
      'version': installed,
      'installed_version': installed,
      'raw_version': '$installed.12345',
      'version_error': '',
      'latest_version': '9.9.38',
      'latest_update_date': '2026-12-16',
      'latest': <String, dynamic>{'version': '9.9.38'},
      'latest_error': '',
      'latest_stale': false,
      'download_source': '',
      'selected_version': '',
      'official_download_unavailable': false,
      'update_available': installed != '9.9.38',
      'running': running,
      'qq_pids': pids,
      'download': <String, dynamic>{},
      'last_install': lastInstall ?? <String, dynamic>{},
      // Backend note is deliberately present in the payload but must not render.
      'note': '本桥只读检测 QQ，不会启动/关闭/注入任何 QQ 进程；安装仅在无 QQ 运行时自动进行。',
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
      'readiness': <String, dynamic>{
        'node': true,
        'installed': true,
        'bridge': false,
      },
      'onebot_http': <String, dynamic>{
        'reachable': false,
        'online': false,
        'authenticated': false,
        'code': 'onebot_token_missing',
      },
      'onebot_configured': false,
      'onebot_http_port': 13010,
      'onebot_ws_port': 13011,
      'onebot_post_url': '',
      'node': <String, dynamic>{'ok': true, 'version': 'v22.11.0'},
      'node_ok': true,
      'node_error': '',
      'download': <String, dynamic>{},
      'paths': <String, dynamic>{},
      // native_facts must not be rendered as a "安全约束" card.
      'native_facts': <String, dynamic>{
        'stop_only_owned': '停止仅作用于本桥自有进程',
        'never_kill_qq': '绝不结束任何 QQ 进程',
      },
      'note': '',
    },
    'running': <String, dynamic>{'qq': running, 'bridge': false},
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

Map<String, dynamic> _installerRow({
  required String id,
  required String version,
  required int bytes,
  required num downloadedAt,
  required String source,
  required String sha,
  required bool current,
  dynamic authOk,
  String authStatus = '',
  bool reused = false,
}) {
  return <String, dynamic>{
    'id': id,
    'filename': id,
    'version': version,
    'bytes': bytes,
    'downloaded_at': downloadedAt,
    'source': source,
    'sha256': sha,
    'auth_ok': authOk,
    'auth_status': authStatus,
    'current': current,
    'reused': reused,
    'ready': true,
  };
}

Map<String, dynamic> _installers({
  bool running = false,
  List<int> pids = const [],
  List<Map<String, dynamic>>? rows,
  String installed = '9.9.20',
}) {
  return <String, dynamic>{
    'ok': true,
    'downloads_dir': 'C:/Users/PC/.galaxy-qq-bridge/downloads',
    'running': running,
    'qq_pids': pids,
    'current_installer_id': rows == null || rows.isEmpty ? '' : _kCurrentId,
    'installed_version': installed,
    'latest_version': '9.9.38',
    'installers': rows ??
        <Map<String, dynamic>>[
          _installerRow(
            id: _kCurrentId,
            version: '9.9.33',
            bytes: 314572800,
            downloadedAt: 1798000000,
            source: 'github_mirror',
            sha: '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
            current: true,
            authOk: true,
            authStatus: 'Valid',
          ),
          _installerRow(
            id: _kOtherId,
            version: '9.9.38',
            bytes: 157286400,
            downloadedAt: 1797000000,
            source: 'official',
            sha: 'fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210',
            current: false,
            authOk: null,
          ),
        ],
  };
}

class _FakeQqRepo extends GalaxyRepository {
  Map<String, dynamic> status;
  Map<String, dynamic> installers;
  Map<String, dynamic>? installResult;
  final List<Map<String, dynamic>> installCalls = <Map<String, dynamic>>[];
  int fetchInstallersCount = 0;

  _FakeQqRepo({
    required this.status,
    required this.installers,
    this.installResult,
  });

  @override
  Future<Map<String, dynamic>> fetchQqBridgeStatus() async =>
      Map<String, dynamic>.from(status);

  @override
  Future<Map<String, dynamic>> fetchPhoneQqStatus() async =>
      <String, dynamic>{};

  @override
  Future<Map<String, dynamic>> fetchOutbox({String status = ''}) async =>
      <String, dynamic>{};

  @override
  Future<Map<String, dynamic>> fetchQqQr({int? hwnd}) async => <String, dynamic>{
    'ok': false,
    'code': 'qq_window_not_found',
    'message': '未检测到 QQ 登录窗口',
  };

  @override
  Future<Map<String, dynamic>> fetchQqInstallers() async {
    fetchInstallersCount++;
    return Map<String, dynamic>.from(installers);
  }

  @override
  Future<Map<String, dynamic>> installQqInstaller({
    String? installerId,
    String? path,
    bool update = false,
  }) async {
    installCalls.add(<String, dynamic>{
      'installer_id': installerId,
      'path': path,
      'update': update,
    });
    final res = Map<String, dynamic>.from(
      installResult ??
          <String, dynamic>{
            'ok': false,
            'code': 'not_configured',
            'error': 'no fake install result',
          },
    );
    if (res['ok'] == true) {
      final nextStatus = Map<String, dynamic>.from(status);
      final qq = Map<String, dynamic>.from(nextStatus['qq'] as Map);
      final installedVer = res['installed_version'] ?? qq['installed_version'];
      qq['installed'] = true;
      qq['installed_version'] = installedVer;
      qq['version'] = installedVer;
      qq['update_available'] = installedVer != qq['latest_version'];
      qq['last_install'] = <String, dynamic>{
        'ok': true,
        'detected_version': installedVer,
        'installed_version': installedVer,
        'exe_filename': res['filename'],
        'installer_id': res['installer_id'],
        'finished_at': res['finished_at'],
      };
      nextStatus['qq'] = qq;
      status = nextStatus;
    }
    return res;
  }
}

Future<void> _pumpQqPage(
  WidgetTester tester, {
  required _FakeQqRepo repo,
  required Size size,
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
  // Post-frame callbacks trigger _load()/_refreshQr(); repeating pulse animations
  // make pumpAndSettle unsuitable, so pump fixed frames instead.
  await tester.pump();
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
  expect(tester.takeException(), isNull);
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

Future<void> _disposeQqPage(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  // Let AppController toast auto-dismiss timers fire before the test invariant check.
  await tester.pump(const Duration(seconds: 8));
  await tester.pump(const Duration(milliseconds: 30));
  expect(tester.takeException(), isNull);
}

void main() {
  testWidgets('QQ page strips safety lectures, lists installers and installs a row', (
    tester,
  ) async {
    final repo = _FakeQqRepo(
      status: _status(),
      installers: _installers(),
      installResult: <String, dynamic>{
        'ok': true,
        'action': 'installed',
        'installer_id': _kCurrentId,
        'filename': _kCurrentId,
        'used_cached': true,
        'selected_version': '9.9.33',
        'installed': true,
        'installed_version': '9.9.33',
        'finished_at': 1798000100.0,
        'message': '已安装 QQ 9.9.33（缓存安装包 $_kCurrentId）。',
      },
    );
    await _pumpQqPage(tester, repo: repo, size: const Size(1600, 1000));

    // Safety lecture blocks are gone (even though the payload still carries them).
    expect(find.textContaining('仅管理独立桥接程序'), findsNothing);
    expect(find.textContaining('桥接安全约束'), findsNothing);
    expect(find.textContaining('native_facts'), findsNothing);
    expect(find.textContaining('停止仅作用于本桥自有进程'), findsNothing);
    expect(find.textContaining('绝不结束任何 QQ 进程'), findsNothing);
    expect(find.textContaining('本桥只读检测 QQ'), findsNothing);
    expect(find.textContaining('属于你的个人 QQ'), findsNothing);
    expect(find.textContaining('安全待命只发送'), findsNothing);
    expect(find.textContaining('安装仅在 QQ 未运行时执行'), findsNothing);
    expect(find.textContaining('只读检测 + 受控桥接操作'), findsNothing);

    // Simplified functional header/service subtitles remain.
    expect(find.text('本地桥接 · 安装包、待命与受控注入'), findsOneWidget);
    expect(find.textContaining('本地桥接服务与运行状态'), findsOneWidget);

    // Installer list section is expanded by default with both cached packages.
    expect(find.byKey(const Key('qq_installers_section')), findsOneWidget);
    expect(find.byKey(const Key('qq_installers_toggle')), findsOneWidget);
    expect(find.text('安装包列表（2）'), findsOneWidget);
    final currentRow = find.byKey(const Key('qq_installer_row_$_kCurrentId'));
    final otherRow = find.byKey(const Key('qq_installer_row_$_kOtherId'));
    expect(currentRow, findsOneWidget);
    expect(otherRow, findsOneWidget);
    expect(find.text('QQ 9.9.33'), findsOneWidget);
    expect(find.text('QQ 9.9.38'), findsOneWidget);
    expect(find.textContaining('300.0 MB'), findsOneWidget);
    expect(find.textContaining('GitHub 镜像'), findsWidgets);
    expect(find.textContaining('SHA-256 0123456789ab…'), findsOneWidget);
    expect(find.text('当前就绪'), findsOneWidget);
    expect(find.text('Authenticode 通过'), findsOneWidget);
    expect(find.text('未校验'), findsOneWidget);

    // Toggle collapses and re-expands the list.
    final toggle = find.byKey(const Key('qq_installers_toggle'));
    await tester.ensureVisible(toggle);
    await tester.pump();
    await tester.tap(toggle);
    await tester.pump();
    expect(currentRow, findsNothing);
    expect(otherRow, findsNothing);
    await tester.tap(toggle);
    await tester.pump();
    expect(currentRow, findsOneWidget);

    // Row install calls the repository with installerId and streams success state.
    final installBtn = find.byKey(
      const Key('qq_installer_install_$_kCurrentId'),
    );
    await tester.ensureVisible(installBtn);
    await tester.pump();
    final dynamic before = tester.widget(installBtn);
    expect(before.onPressed, isNotNull);
    await tester.tap(installBtn);
    await _settle(tester);
    expect(repo.installCalls, hasLength(1));
    expect(repo.installCalls.single['installer_id'], _kCurrentId);
    expect(repo.installCalls.single['update'], isFalse);

    final app = AppScope.of(tester.element(find.byType(QqBridgeView)), listen: false);
    expect(
      app.toasts.map((t) => t.text).join('\n'),
      contains('已安装 QQ 9.9.33'),
    );
    // The "最近安装" row reflects the local/status last_install state.
    expect(find.textContaining('成功 → 9.9.33'), findsOneWidget);
    expect(find.text('最近已安装'), findsOneWidget);
    // Status + installer list were refreshed after the install.
    expect(repo.fetchInstallersCount, greaterThanOrEqualTo(2));
    expect(tester.takeException(), isNull);

    await _disposeQqPage(tester);
  });

  testWidgets('QQ page disables row installs and shows compact running notice (1280x720)', (
    tester,
  ) async {
    final longRows = <Map<String, dynamic>>[
      ...(_installers()['installers'] as List<Map<String, dynamic>>),
      _installerRow(
        id: 'QQ_9.9.38_260813_x64_01_extra_long_cache_name_for_wrap.exe',
        version: '9.9.38',
        bytes: 322122547,
        downloadedAt: 1796000000,
        source: 'github_mirror',
        sha: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        current: false,
        authOk: false,
        authStatus: 'HashMismatch',
      ),
    ];
    final repo = _FakeQqRepo(
      status: _status(running: true, pids: const [9352, 14656, 19240]),
      installers: _installers(
        running: true,
        pids: const [9352, 14656, 19240],
        rows: longRows,
      ),
    );
    await _pumpQqPage(tester, repo: repo, size: const Size(1280, 720));

    // Compact functional status + PID chips; old safety sentence is gone.
    expect(find.text('QQ 运行中 · 3 个进程'), findsOneWidget);
    expect(find.textContaining('属于你的个人 QQ'), findsNothing);
    expect(find.textContaining('不会关闭、结束或注入'), findsNothing);
    expect(find.textContaining('安装更新需先自行退出 QQ'), findsNothing);
    expect(find.text('PID 9352'), findsWidgets);
    expect(find.text('PID 14656'), findsWidgets);
    expect(find.text('PID 19240'), findsWidgets);

    // Short functional hints near the list and the top-level install button.
    expect(find.text('QQ 运行中，请先退出 QQ'), findsOneWidget);
    expect(find.text('QQ 运行中，安装前请先退出 QQ'), findsOneWidget);
    expect(find.text('安装包列表（3）'), findsOneWidget);
    expect(find.text('Authenticode 未通过'), findsOneWidget);
    expect(find.textContaining('307.2 MB'), findsOneWidget); // 322122547 B
    expect(tester.takeException(), isNull);

    // Disabled while QQ is running: tapping the row control must not call install.
    final installBtn = find.byKey(
      const Key('qq_installer_install_$_kCurrentId'),
    );
    await tester.ensureVisible(installBtn);
    await tester.pump();
    final dynamic btn = tester.widget(installBtn);
    expect(btn.onPressed, isNull);
    expect(repo.installCalls, isEmpty);
    expect(tester.takeException(), isNull);

    await _disposeQqPage(tester);
  });

  testWidgets('QQ page shows compact empty list and reports pending/error toasts', (
    tester,
  ) async {
    final emptyRepo = _FakeQqRepo(
      status: _status(),
      installers: _installers(rows: <Map<String, dynamic>>[]),
    );
    await _pumpQqPage(tester, repo: emptyRepo, size: const Size(1280, 720));
    expect(find.text('安装包列表（0）'), findsOneWidget);
    expect(find.text('暂无已下载的安装包；点击「下载安装包」获取。'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _disposeQqPage(tester);

    // Pending install (QQ started just before click) -> friendly warning toast.
    final pendingRepo = _FakeQqRepo(
      status: _status(),
      installers: _installers(),
      installResult: <String, dynamic>{
        'ok': false,
        'code': 'pending_install',
        'pending_install': true,
        'action': 'pending_install',
        'reason': 'qq_running',
        'installer_id': _kCurrentId,
        'message': 'QQ 正在运行，请先退出 QQ 后再安装。',
      },
    );
    await _pumpQqPage(tester, repo: pendingRepo, size: const Size(1280, 720));
    final installBtn = find.byKey(
      const Key('qq_installer_install_$_kCurrentId'),
    );
    await tester.ensureVisible(installBtn);
    await tester.pump();
    await tester.tap(installBtn);
    await _settle(tester);
    expect(pendingRepo.installCalls, hasLength(1));
    var app = AppScope.of(tester.element(find.byType(QqBridgeView)), listen: false);
    expect(
      app.toasts.map((t) => t.text).join('\n'),
      contains('QQ 正在运行，请先退出 QQ 后再安装'),
    );
    expect(tester.takeException(), isNull);

    // Other errors surface the server message.
    pendingRepo.installResult = <String, dynamic>{
      'ok': false,
      'code': 'qq_signature_invalid',
      'error': '拒绝安装：Authenticode 校验失败',
      'action': 'signature_rejected',
    };
    await tester.tap(installBtn);
    await _settle(tester);
    app = AppScope.of(tester.element(find.byType(QqBridgeView)), listen: false);
    expect(
      app.toasts.map((t) => t.text).join('\n'),
      contains('拒绝安装：Authenticode 校验失败'),
    );
    expect(tester.takeException(), isNull);

    await _disposeQqPage(tester);
  });
}
