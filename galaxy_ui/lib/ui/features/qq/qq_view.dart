import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:galaxy_ui/data/services/api_client.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/dialogs.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';
import 'package:material_ui/material_ui.dart';

/// QQ Bridge view centred on the dedicated isolated QQ instance.
///
/// Safety invariants kept by this UI:
///  • every launch / stop / prepare / update / bridge action targets the
///    dedicated isolated copy (`<home>/isolated/QQ`) and dedicated profile
///    only — the personal official QQ (`E:\QQ`) is never started, injected,
///    ended or installed into;
///  • the login QR is captured from the dedicated login window only;
///  • no access token is ever displayed or echoed;
///  • bridge lifecycle is automatic (supervisor): the page only shows state
///    and offers restart / NeroNet self-update.
class QqBridgeView extends StatefulWidget {
  const QqBridgeView({super.key});

  @override
  State<QqBridgeView> createState() => _QqBridgeViewState();
}

class _QqBridgeViewState extends State<QqBridgeView> {
  Timer? _pollTimer;
  Timer? _isoTimer;
  Timer? _qrTimer;
  Timer? _reloadTimer;

  bool _loading = true;
  bool _refreshing = false;
  bool _polling = false;
  String? _error;
  String? _syncIssue;
  Map<String, dynamic> _status = const {};
  Map<String, dynamic> _phoneQq = const {};
  Map<String, dynamic> _outbox = const {};
  DateTime? _updatedAt;
  int _lastTick = 0;
  String? _busy;

  // Dedicated isolated QQ state (GET /qq/isolated/status).
  Map<String, dynamic> _isoStatus = const {};
  bool _isoInFlight = false;
  String? _isoError;

  // Dedicated login QR state (GET /qq/isolated/qr).
  Map<String, dynamic>? _isoQr;
  Uint8List? _isoQrBytes;
  bool _isoQrInFlight = false;
  String? _isoQrError;
  DateTime? _isoQrAt;

  @override
  void initState() {
    super.initState();
    _pollTimer = Timer.periodic(const Duration(seconds: 4), (_) => _poll());
    _isoTimer = Timer.periodic(const Duration(seconds: 2), (_) => _pollIsolated());
    _qrTimer = Timer.periodic(
      const Duration(milliseconds: 1800),
      (_) => _isoQrTick(),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _lastTick = AppScope.of(context, listen: false).refreshTick;
      _load();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.of(context);
    if (_lastTick != app.refreshTick) {
      _lastTick = app.refreshTick;
      if (_status.isNotEmpty || _isoStatus.isNotEmpty || _error != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _load(silent: true);
        });
      }
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _isoTimer?.cancel();
    _qrTimer?.cancel();
    _reloadTimer?.cancel();
    super.dispose();
  }

  // ------------------------------------------------------------------ derived
  Map<String, dynamic> get _ner => asMap(_status['neronet']);
  Map<String, dynamic> get _onebot => asMap(_status['onebot']);
  Map<String, dynamic> get _probe => asMap(_onebot['probe']);
  Map<String, dynamic> get _qqHttp => asMap(_ner['onebot_http']);
  Map<String, dynamic> get _forward => asMap(_status['forward']);

  List<Map<String, dynamic>> get _owned => asMapList(_ner['owned_processes']);
  List<Map<String, dynamic>> get _ownedAlive => [
    for (final o in _owned)
      if (asBool(o['alive']) && asBool(o['verified'])) o,
  ];
  bool get _bridgeRunning => asBool(_ner['bridge_running']);
  bool get _onebotConfigured =>
      asBool(_onebot['configured']) ||
      asBool(_qqHttp['configured']) ||
      asBool(_ner['onebot_configured']);
  bool get _onebotOnline =>
      asBool(_qqHttp['online']) || asBool(_probe['online']);
  bool get _onebotReachable =>
      asBool(_qqHttp['reachable']) || asBool(_probe['reachable']);
  bool get _onebotAuthenticated =>
      asBool(_qqHttp['authenticated']) || asBool(_probe['authenticated']);
  String get _onebotCode => asStr(_qqHttp['code'], asStr(_probe['code']));
  String get _onebotError => asStr(_qqHttp['error'], asStr(_probe['error']));

  // ------------------------------------------------------------ isolated QQ
  Map<String, dynamic> get _iso => asMap(_isoStatus['isolated']);
  Map<String, dynamic> get _isoBridge => asMap(_isoStatus['bridge']);
  bool get _isoAvailable => _iso.isNotEmpty || _isoBridge.isNotEmpty;
  bool get _isoEnabled => _iso['enabled'] != false;
  bool get _isoPrepared => asBool(_iso['prepared']);
  Map<String, dynamic> get _isoPrepare => asMap(_iso['prepare_state']);
  String get _isoPrepareState => asStr(_isoPrepare['state'], 'idle');
  int get _isoPrepareProgress => asInt(_isoPrepare['progress']).clamp(0, 100);
  bool get _isoPreparing =>
      asBool(_iso['preparing']) || _isoPrepareState == 'copying';
  bool get _isoPrepareError =>
      _isoPrepareState == 'error' || asStr(_isoPrepare['error']).isNotEmpty;
  bool get _isoRunning => asBool(_iso['running']);
  bool get _isoLoggedIn => asBool(_iso['logged_in']);
  String get _isoUin =>
      asStr(_iso['account_uin'], asStr(_iso['bound_uin'], ''));
  Map<String, dynamic> get _isoLoginWindow => asMap(_iso['login_window']);
  bool get _isoLoginWindowOpen =>
      _isoRunning && !_isoLoggedIn && _isoLoginWindow.isNotEmpty;
  bool get _isoUpdateAvailable => asBool(_iso['update_available']);
  List<int> get _isoPids => _pidList(_iso['pids']);
  List<int> get _isoMainPids => _pidList(_iso['main_pids']);
  /// Count of personal (non-dedicated) QQ processes; read-only, never touched.
  /// `main_pids` is the dedicated instance's main process, not the personal QQ.
  int get _isoPersonalCount => asInt(_iso['personal_count']);

  String get _isoBridgeState => asStr(_isoBridge['state'], 'stopped');
  bool get _isoBridgeReady =>
      asBool(_isoBridge['ready']) || _isoBridgeState == 'ready';
  bool get _isoBridgeAuto =>
      asBool(_isoBridge['auto'], asBool(_iso['auto_bridge'], true));
  bool get _isoBridgeOnebotOk => asBool(_isoBridge['onebot_http_ok']);
  bool get _isoBridgeActive =>
      _isoBridgeState == 'starting' ||
      _isoBridgeState == 'waiting_binding' ||
      _isoBridgeReady;
  bool get _isoBridgeAutoing =>
      _isoBridgeAuto &&
      !_isoBridgeReady &&
      _isoBridgeState != 'error' &&
      (_isoLoggedIn || _isoRunning || _isoBridgeState == 'starting');
  String get _isoBridgeUin => asStr(
    _isoBridge['uin'],
    asStr(_iso['account_uin'], asStr(_iso['bound_uin'], '')),
  );

  String get _isoBridgePillLabel {
    if (_isoBridgeReady) return 'OneBot 已就绪';
    if (_isoBridgeAutoing) return '自动桥接中';
    return '未桥接';
  }

  Color get _isoBridgePillColor {
    if (_isoBridgeReady) return GColors.mint;
    if (_isoBridgeAutoing) return GColors.amber;
    if (_isoBridgeState == 'error') return GColors.coral;
    return GColors.muted;
  }

  String get _isoInstanceLabel {
    if (!_isoEnabled) return '已禁用';
    if (_isoPreparing) return '复制中 $_isoPrepareProgress%';
    if (_isoPrepareError && !_isoPrepared) return '准备失败';
    if (_isoLoggedIn) return '已登录';
    if (_isoLoginWindowOpen) return '登录页已打开';
    if (_isoRunning) return '运行中';
    if (_isoPrepared) return '已就绪';
    return '未准备';
  }

  Color get _isoInstanceColor {
    if (!_isoEnabled) return GColors.coral;
    if (_isoPreparing) return GColors.sky;
    if (_isoPrepareError && !_isoPrepared) return GColors.coral;
    if (_isoLoggedIn) return GColors.mint;
    if (_isoRunning) return GColors.amber;
    if (_isoPrepared) return GColors.sky;
    return GColors.muted;
  }

  String get _isoStatusText =>
      _isoAvailable ? _isoInstanceLabel : '专属 QQ 后端未就绪/旧版桥';

  String get _isoProgressTitle => _isoPrepared
      ? '正在更新专属 QQ（同步官方源），完成后自动重启专属实例'
      : '正在准备专属 QQ（复制安装），完成后自动弹出登录页';

  String get _isoBridgeSummary {
    if (!_isoAvailable) return '等待专属 QQ 后端就绪';
    if (!_isoEnabled) return '专属隔离 QQ 已禁用（isolated_qq.enabled=false）';
    if (!_isoBridgeAuto && !_isoBridgeReady) {
      return '自动桥接已关闭（isolated_qq.auto_bridge=false）';
    }
    switch (_isoBridgeState) {
      case 'ready':
        return '自动桥接完成：OneBot 已就绪，仅接入专属 QQ';
      case 'starting':
        if (asStr(_isoBridge['code']) == 'installing_neronet') {
          return '正在自动安装 NeroNet 桥组件（后台下载/解压），完成后自动接入 OneBot…';
        }
        return '自动桥接中：正在启动本桥自有 NeroNet…';
      case 'waiting_binding':
        return '自动桥接中：等待 OneBot 绑定专属账号…';
      case 'error':
        return '自动桥接异常：${asStr(_isoBridge['error'], asStr(_isoBridge['message'], '请点击「重新桥接」重试'))}';
      case 'stopped':
      default:
        final backendMsg = asStr(_isoBridge['message']);
        if (backendMsg.isNotEmpty) return backendMsg;
        if (_isoLoggedIn) return '已登录专属 QQ，等待自动桥接启动…';
        return '未桥接：专属 QQ 登录后将自动启动 NeroNet 并接入专属 QQ';
    }
  }

  // ------------------------------------------------------------------ data
  void _applyIsoStatus(Map<String, dynamic> res) {
    _isoStatus = res;
    _isoError = null;
    final iso = asMap(res['isolated']);
    final running = asBool(iso['running']);
    final loggedIn = asBool(iso['logged_in']);
    // Never keep showing (or poll) a QR for a stopped or already logged-in
    // dedicated instance.
    if (!running || loggedIn) {
      _isoQr = null;
      _isoQrBytes = null;
      _isoQrError = null;
      _isoQrAt = null;
    }
  }

  Future<(Map<String, dynamic>?, String?)> _tryIsoStatus(
    AppController app,
  ) async {
    try {
      final res = await app.repo.api.getMap(
        'qq',
        '/qq/isolated/status',
        timeout: const Duration(seconds: 12),
      );
      if (!asBool(res['ok'])) return (null, _isoErrFromRes(res));
      return (res, null);
    } on ApiException catch (e) {
      return (null, _isoErrText(e));
    } catch (e) {
      return (null, _errText(e));
    }
  }

  Future<void> _load({bool silent = false, bool manual = false}) async {
    if (_refreshing) return;
    final app = AppScope.of(context, listen: false);
    if (mounted) {
      setState(() {
        _refreshing = true;
        if (_status.isEmpty && _isoStatus.isEmpty) _loading = true;
      });
    }
    try {
      final isoFuture = _tryIsoStatus(app);
      final res = await Future.wait([
        app.repo.fetchQqBridgeStatus(),
        _soft(app.repo.fetchPhoneQqStatus()),
        _soft(app.repo.fetchOutbox()),
      ]);
      final iso = await isoFuture;
      if (!mounted) return;
      setState(() {
        _status = res[0];
        if (res[1].isNotEmpty) _phoneQq = res[1];
        if (res[2].isNotEmpty) _outbox = res[2];
        if (iso.$1 != null) {
          _applyIsoStatus(iso.$1!);
        }
        _isoError = iso.$2;
        _loading = false;
        _error = null;
        _syncIssue = null;
        _updatedAt = DateTime.now();
      });
      if (_isoLoginWindowOpen && !_isoQrInFlight) {
        unawaited(_refreshIsoQr());
      }
      if (manual) {
        app.toast('QQ 桥接状态已刷新', kind: ToastKind.success);
      }
    } catch (e) {
      if (!mounted) return;
      final msg = _errText(e);
      setState(() {
        _loading = false;
        _syncIssue = msg;
        if (_status.isEmpty && !_isoAvailable) _error = msg;
      });
      if (manual) {
        app.toast('刷新失败：$msg', kind: ToastKind.error);
      } else if (!silent) {
        app.toast('加载失败：$msg', kind: ToastKind.error);
      }
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _reloadStatus() async {
    final app = AppScope.of(context, listen: false);
    try {
      final isoFuture = _tryIsoStatus(app);
      final res = await Future.wait([
        app.repo.fetchQqBridgeStatus(),
        _soft(app.repo.fetchPhoneQqStatus()),
        _soft(app.repo.fetchOutbox()),
      ]);
      final iso = await isoFuture;
      if (!mounted) return;
      setState(() {
        _status = res[0];
        if (res[1].isNotEmpty) _phoneQq = res[1];
        if (res[2].isNotEmpty) _outbox = res[2];
        if (iso.$1 != null) {
          _applyIsoStatus(iso.$1!);
        }
        _isoError = iso.$2;
        _updatedAt = DateTime.now();
        _syncIssue = null;
      });
    } catch (_) {
      // Keep the last good snapshot; the timers will retry.
    }
  }

  Future<void> _poll() async {
    if (_polling || _refreshing || _loading || _busy != null || !mounted) {
      return;
    }
    _polling = true;
    final app = AppScope.of(context, listen: false);
    try {
      final res = await Future.wait([
        app.repo.fetchQqBridgeStatus(),
        _soft(app.repo.fetchPhoneQqStatus()),
        _soft(app.repo.fetchOutbox()),
      ]);
      if (!mounted) return;
      setState(() {
        _status = res[0];
        if (res[1].isNotEmpty) _phoneQq = res[1];
        if (res[2].isNotEmpty) _outbox = res[2];
        _updatedAt = DateTime.now();
        _syncIssue = null;
      });
    } catch (e) {
      if (mounted) setState(() => _syncIssue = _errText(e));
    } finally {
      _polling = false;
    }
  }

  /// Polls `/qq/isolated/status` every 2 seconds while the page is mounted.
  Future<void> _pollIsolated() async {
    if (_isoInFlight || !mounted) return;
    _isoInFlight = true;
    final app = AppScope.of(context, listen: false);
    try {
      final res = await app.repo.api.getMap(
        'qq',
        '/qq/isolated/status',
        timeout: const Duration(seconds: 12),
      );
      if (!mounted) return;
      setState(() {
        if (asBool(res['ok'])) {
          _applyIsoStatus(res);
        } else {
          _isoError = _isoErrFromRes(res);
        }
        _updatedAt = DateTime.now();
      });
      if (_isoLoginWindowOpen && _isoQrBytes == null && !_isoQrInFlight) {
        unawaited(_refreshIsoQr());
      }
    } on ApiException catch (e) {
      if (mounted) setState(() => _isoError = _isoErrText(e));
    } catch (e) {
      if (mounted) setState(() => _isoError = _errText(e));
    } finally {
      _isoInFlight = false;
    }
  }

  void _scheduleReload([int ms = 1600]) {
    _reloadTimer?.cancel();
    _reloadTimer = Timer(Duration(milliseconds: ms), () {
      if (mounted) _reloadStatus();
    });
  }

  /// Runs one bridge write with unified loading, status refresh and toast.
  Future<void> _runAction({
    required String busyKey,
    required String label,
    required Future<Map<String, dynamic>> Function(AppController app) call,
    required bool Function(Map<String, dynamic> res) isOk,
    required String Function(Map<String, dynamic> res) message,
    ToastKind Function(Map<String, dynamic> res)? kindOf,
    void Function(Map<String, dynamic> res)? after,
    String? catchHint,
  }) async {
    if (_busy != null) return;
    final app = AppScope.of(context, listen: false);
    setState(() => _busy = busyKey);
    try {
      final res = await call(app);
      if (!mounted) return;
      await _reloadStatus();
      if (!mounted) return;
      final ok = isOk(res);
      final kind = kindOf != null
          ? kindOf(res)
          : (ok ? ToastKind.success : ToastKind.error);
      final text = message(res);
      app.toast(
        text.isEmpty ? '$label${ok ? '完成' : '失败'}' : text,
        kind: kind,
        duration: const Duration(milliseconds: 5600),
      );
      if (after != null) after(res);
    } catch (e) {
      if (!mounted) return;
      final err = _errText(e);
      final hint = catchHint;
      app.toast(
        '$label失败：$err${hint != null && hint.isNotEmpty ? '（$hint）' : ''}',
        kind: ToastKind.error,
        duration: const Duration(milliseconds: 6200),
      );
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  // ------------------------------------------------------- isolated actions
  Future<void> _launchIsolated() async {
    if (_busy != null) return;
    await _runAction(
      busyKey: 'iso_launch',
      label: '一键接入',
      call: (app) => app.repo.qqBridgePost(
        '/qq/isolated/connect',
        body: const <String, dynamic>{},
        timeout: const Duration(seconds: 40),
      ),
      isOk: (res) => asBool(res['ok']),
      kindOf: (res) {
        if (!asBool(res['ok'])) return ToastKind.error;
        final action = asStr(res['action']);
        if (action == 'ready') return ToastKind.success;
        if (action == 'preparing' || action == 'bridging' || action == 'awaiting_login') {
          return ToastKind.info;
        }
        if (asBool(res['preparing']) || asBool(res['already_running'])) {
          return ToastKind.info;
        }
        return ToastKind.success;
      },
      message: (res) {
        if (!asBool(res['ok'])) {
          return '一键接入失败：${_resError(res, '后端未返回结果')}';
        }
        final action = asStr(res['action']);
        if (action == 'preparing') {
          return '正在准备专属 QQ（复制安装），完成后自动弹出专属登录页';
        }
        if (action == 'launching' || action == 'awaiting_login') {
          return '专属 QQ 登录页已打开：请用专属 QQ 账号扫码；登录后自动绑定并接入 OneBot + NeroNet';
        }
        if (action == 'bridging') {
          if (asStr(asMap(res['bridge'])['code']) == 'installing_neronet') {
            return '正在后台自动安装 NeroNet 桥组件，完成后自动配置 OneBot 并接入专属 QQ';
          }
          return '专属 QQ 已登录，正在自动绑定账号并接入 OneBot + NeroNet…';
        }
        if (action == 'ready') {
          return '专属 QQ 已自动绑定，OneBot + NeroNet 已就绪';
        }
        if (asBool(res['already_running'])) {
          return '专属 QQ 已在运行；登录后会自动绑定并接入 OneBot + NeroNet';
        }
        if (asBool(res['preparing']) || asBool(res['launch_pending'])) {
          return '正在准备专属 QQ（复制安装），完成后自动弹出登录页';
        }
        return '专属 QQ 已启动，请在弹出的专属登录窗口扫码；登录后自动绑定并接入 OneBot + NeroNet';
      },
      catchHint: '一键接入只操作专属副本/profile；未对主 QQ 执行任何操作',
    );
    if (!mounted) return;
    await _pollIsolated();
    if (mounted && _isoLoginWindowOpen && !_isoQrInFlight) {
      unawaited(_refreshIsoQr());
    }
  }

  Future<void> _stopIsolated() async {
    if (_busy != null) return;
    await _runAction(
      busyKey: 'iso_stop',
      label: '停止专属 QQ',
      call: (app) => app.repo.qqBridgePost(
        '/qq/isolated/stop',
        body: const <String, dynamic>{},
        timeout: const Duration(seconds: 30),
      ),
      isOk: (res) => asBool(res['ok']),
      message: (res) {
        if (!asBool(res['ok'])) {
          final failedRaw = res['failed_pids'];
          if (failedRaw is List && failedRaw.isNotEmpty) {
            return '停止专属 QQ 未完全成功：${failedRaw.length} 个专属进程未能结束（主 QQ 未受影响），可稍后重试';
          }
          return '停止专属 QQ 失败：${_resError(res, '后端未返回结果')}';
        }
        final stopped = _pidList(res['stopped_pids']);
        final bridgeStopped = _pidList(res['bridge_stopped']);
        final personal = asInt(res['personal_count']);
        final personalText = personal > 0
            ? '主 QQ $personal 个进程不受影响'
            : '主 QQ 不受影响';
        if (stopped.isEmpty && bridgeStopped.isEmpty) {
          return '没有需要停止的专属进程；$personalText';
        }
        final parts = <String>[
          if (stopped.isNotEmpty) '专属进程 ${stopped.length} 个',
          if (bridgeStopped.isNotEmpty) '本桥自有进程 ${bridgeStopped.length} 个',
        ];
        return '已停止${parts.join(' + ')}；$personalText';
      },
    );
    if (!mounted) return;
    setState(() {
      _isoQr = null;
      _isoQrBytes = null;
      _isoQrError = null;
      _isoQrAt = null;
    });
    await _pollIsolated();
  }

  Future<void> _prepareIsolated() async {
    if (_busy != null) return;
    await _runAction(
      busyKey: 'iso_prepare',
      label: '准备专属 QQ',
      call: (app) => app.repo.qqBridgePost(
        '/qq/isolated/prepare',
        body: const <String, dynamic>{'force': false},
        timeout: const Duration(seconds: 40),
      ),
      isOk: (res) => asBool(res['ok']),
      kindOf: (res) {
        if (!asBool(res['ok'])) return ToastKind.error;
        if (asBool(res['started'])) return ToastKind.info;
        return ToastKind.success;
      },
      message: (res) {
        if (!asBool(res['ok'])) {
          return '准备专属 QQ 失败：${_resError(res, '后端未返回结果')}';
        }
        if (asBool(res['prepared']) && !asBool(res['started'])) {
          return '专属 QQ 已准备就绪，可点击「一键接入」';
        }
        return '已开始准备专属 QQ（复制官方安装到专属目录）；完成后可启动专属登录';
      },
      catchHint: '仅复制到专属目录，不会修改主 QQ',
    );
    if (mounted) await _pollIsolated();
  }

  Future<void> _updateIsolated() async {
    if (_busy != null) return;
    final wasRunning = _isoRunning;
    final reSync = !_isoUpdateAvailable;
    await _runAction(
      busyKey: 'iso_update',
      label: '更新专属 QQ',
      call: (app) => app.repo.qqBridgePost(
        '/qq/isolated/update',
        body: <String, dynamic>{
          if (reSync) 'force': true,
          'relaunch': wasRunning,
        },
        timeout: const Duration(seconds: 40),
      ),
      isOk: (res) => asBool(res['ok']),
      kindOf: (res) {
        if (!asBool(res['ok'])) return ToastKind.error;
        if (asBool(res['up_to_date']) && !asBool(res['started'])) {
          return ToastKind.info;
        }
        return ToastKind.success;
      },
      message: (res) {
        if (!asBool(res['ok'])) {
          return '更新专属 QQ 失败：${_resError(res, '后端未返回结果')}';
        }
        if (asBool(res['up_to_date']) && !asBool(res['started'])) {
          return '专属 QQ 已是最新版本（与官方源一致）';
        }
        if (asBool(res['started'])) {
          return wasRunning
              ? '已开始更新专属 QQ（同步官方源）；完成后自动重启专属实例并恢复自动桥接'
              : '已开始更新专属 QQ（同步官方源）；完成后自动刷新';
        }
        return '专属 QQ 更新已提交';
      },
      catchHint: '仅同步专属副本，不会改动主 QQ 安装',
    );
    if (mounted) await _pollIsolated();
  }

  Future<void> _restartIsolatedBridge() async {
    if (_busy != null) return;
    await _runAction(
      busyKey: 'iso_bridge_restart',
      label: '重新桥接',
      call: (app) => app.repo.qqBridgePost(
        '/qq/isolated/bridge/restart',
        body: const <String, dynamic>{},
        timeout: const Duration(seconds: 30),
      ),
      isOk: (res) => asBool(res['ok']),
      message: (res) {
        if (!asBool(res['ok'])) {
          return '重新桥接失败：${_resError(res, '后端未返回结果')}';
        }
        final msg = asStr(res['message']);
        return msg.isNotEmpty
            ? msg
            : '已请求重新桥接：将停止本桥自有 NeroNet 并重新自动桥接专属 QQ';
      },
    );
    if (mounted) await _pollIsolated();
  }

  Future<void> _updateNeronet() async {
    if (_busy != null) return;
    final confirmed = await showGalaxyConfirm(
      context,
      title: '更新 NeroNet',
      message: '将后台下载并校验 NeroNet 最新版本（保留现有 data 与配置）。\n\n• 仅更新 NeroNet 桥程序，不会关闭、启动或重启任何 QQ\n• 更新进度会在卡片内实时显示，完成后自动刷新\n• 如桥正在运行，更新完成后可点击「重新桥接」使其生效',
      confirmLabel: '开始更新',
      icon: Icons.system_update_alt_rounded,
    );
    if (!confirmed || !mounted) return;
    await _runAction(
      busyKey: 'neronet_update',
      label: '更新 NeroNet',
      call: (app) => app.repo.qqBridgePost(
        '/qq/neronet/update',
        body: const {'background': true},
        timeout: const Duration(seconds: 30),
      ),
      isOk: (res) => asBool(res['ok']),
      message: (res) {
        if (!asBool(res['ok'])) {
          return '更新 NeroNet 失败：${_resError(res, '桥接未返回更新结果')}';
        }
        final upd = asMap(res['update']);
        return asBool(res['started'])
            ? '已开始后台更新 NeroNet：${asStr(upd['message'], '正在下载并校验')}；进度见更新状态'
            : 'NeroNet 已是最新或无需更新';
      },
      after: (res) {
        if (asBool(res['ok'])) _scheduleReload(1500);
      },
    );
  }

  // ------------------------------------------------------------- login QR
  void _isoQrTick() {
    if (!mounted || _isoQrInFlight || _busy != null) return;
    if (!_isoEnabled) return;
    if (!(_isoRunning && !_isoLoggedIn && _isoLoginWindowOpen)) return;
    unawaited(_refreshIsoQr());
  }

  /// Polls `GET /qq/isolated/qr` for the dedicated login window only.
  Future<void> _refreshIsoQr({bool manual = false}) async {
    if (_isoQrInFlight || !mounted) return;
    final app = AppScope.of(context, listen: false);
    if (!_isoAvailable) {
      if (manual && mounted) {
        setState(() => _isoQrError = '专属 QQ 后端未就绪/旧版桥');
        app.toast('专属 QQ 后端未就绪/旧版桥', kind: ToastKind.info);
      }
      return;
    }
    _isoQrInFlight = true;
    Map<String, dynamic>? res;
    String? error;
    try {
      res = await app.repo.api.getMap(
        'qq',
        '/qq/isolated/qr',
        timeout: const Duration(seconds: 12),
      );
    } on ApiException catch (e) {
      error = e.status == 404
          ? '专属 QQ 后端未就绪/旧版桥'
          : (e.message.isNotEmpty ? e.message : 'HTTP ${e.status}');
    } catch (e) {
      error = _errText(e);
    }
    _isoQrInFlight = false;
    if (!mounted) return;

    Uint8List? bytes;
    String? imgErr;
    String? errText;
    var loggedInFromQr = false;
    if (res != null) {
      if (asBool(res['ok'])) {
        if (asBool(res['logged_in'])) {
          loggedInFromQr = true;
        } else {
          final dataUrl = asStr(
            res['qr_image_data_url'],
            asStr(res['image_data_url'], asStr(res['data_url'], '')),
          );
          if (dataUrl.isNotEmpty) {
            bytes = _decodeBase64Image(dataUrl);
            if (bytes == null) imgErr = '二维码图像解码失败，请点击「刷新二维码」重试';
          } else {
            imgErr = '服务端未返回专属登录二维码图像';
          }
        }
      } else {
        final code = asStr(res['code']);
        if (code == 'qq_window_not_found') {
          errText = '未检测到专属登录窗口，点「一键接入」';
        } else if (code == 'isolated_not_running') {
          errText = '专属 QQ 未运行，点「一键接入」';
        } else {
          errText = asStr(
            res['message'],
            _resError(res, '未检测到专属登录窗口，点「一键接入」'),
          );
        }
      }
    }

    setState(() {
      _isoQrAt = DateTime.now();
      if (res != null) {
        _isoQr = res;
        if (loggedInFromQr) {
          _isoQrBytes = null;
          _isoQrError = null;
        } else if (asBool(res['ok'])) {
          _isoQrBytes = bytes;
          _isoQrError = imgErr;
        } else {
          _isoQrBytes = null;
          _isoQrError = errText ?? '未检测到专属登录窗口，点「一键接入」';
        }
      } else {
        // Transport failure: keep the last captured QR (if any) and surface the issue.
        _isoQrError = error ?? '读取专属登录二维码失败';
      }
    });

    if (loggedInFromQr) {
      await _pollIsolated();
      if (mounted) _scheduleReload(300);
    }
    if (manual) {
      if (loggedInFromQr) {
        app.toast('专属 QQ 已登录，正在自动桥接 OneBot + NeroNet…', kind: ToastKind.success);
      } else if (res != null && asBool(res['ok']) && bytes != null) {
        app.toast('已刷新专属 QQ 登录二维码，请用手机 QQ 扫码登录专属实例', kind: ToastKind.success);
      } else if (res != null && !asBool(res['ok'])) {
        app.toast(
          _isoQrError ?? '未检测到专属登录窗口，点「一键接入」',
          kind: ToastKind.info,
        );
      } else if (error != null) {
        app.toast('专属二维码读取失败：$error', kind: ToastKind.error);
      } else if (imgErr != null) {
        app.toast(imgErr, kind: ToastKind.warning);
      }
    }
  }

  // ------------------------------------------------------------------ build
  @override
  Widget build(BuildContext context) {
    return Padding(
      key: const Key('qq_view'),
      padding: const EdgeInsets.fromLTRB(24, 18, 24, 20),
      child: _buildContent(),
    );
  }

  Widget _buildContent() {
    if (_loading && _status.isEmpty && _isoStatus.isEmpty) {
      return SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildHeader(online: true),
            const SizedBox(height: 14),
            const FeaturePanel(child: SkeletonPanel(rows: 6)),
          ],
        ),
      );
    }
    if (_status.isEmpty && _isoStatus.isEmpty) {
      return SingleChildScrollView(
        child: Column(
          children: [
            _buildHeader(online: false),
            const SizedBox(height: 28),
            ErrorRetryView(message: _error ?? '未知错误', onRetry: () => _load()),
          ],
        ),
      );
    }
    final online = _syncIssue == null && !(_isoError != null && _isoAvailable);
    final showIsoNotice = _isoError != null;
    return SingleChildScrollView(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= 1100;
          final left = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Entrance(delayMs: 80, child: _buildIsolatedCard()),
              const SizedBox(height: 14),
              Entrance(delayMs: 200, child: _buildIsolatedLoginCard()),
            ],
          );
          final right = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Entrance(delayMs: 140, child: _buildNeronetCard()),
              const SizedBox(height: 14),
              Entrance(delayMs: 260, child: _buildOnebotCard()),
            ],
          );
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildHeader(online: online),
              const SizedBox(height: 12),
              if (_syncIssue != null) ...[
                _buildSyncNotice(),
                const SizedBox(height: 10),
              ],
              if (showIsoNotice) ...[
                _buildIsoNotice(),
                const SizedBox(height: 10),
              ],
              Entrance(child: _buildHero()),
              const SizedBox(height: 16),
              if (wide)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: left),
                    const SizedBox(width: 16),
                    Expanded(child: right),
                  ],
                )
              else ...[
                left,
                const SizedBox(height: 14),
                right,
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _buildHeader({required bool online}) {
    final statusText = online ? '每 2 秒同步' : '同步中断';
    final updatedText = _updatedAt == null
        ? '尚未同步'
        : '更新 ${_fmtWhen(_updatedAt!.toIso8601String())}';
    if (kDesktopMinimal) {
      return MinimalPageHeader(
        title: 'QQ 桥接',
        subtitle: '专属 QQ 隔离实例 · 自动 OneBot / NeroNet 桥接',
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  statusText,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: online ? GColors.textSoft : GColors.amber,
                  ),
                ),
                const SizedBox(height: 1),
                Text(
                  updatedText,
                  style: const TextStyle(fontSize: 10.2, color: GColors.muted),
                ),
              ],
            ),
            const SizedBox(width: 8),
            MinimalIconButton(
              key: const Key('qq_refresh_btn'),
              icon: Icons.refresh_rounded,
              tooltip: '刷新 QQ 桥接状态（GET /status 与 /qq/isolated/status）',
              loading: _refreshing,
              onTap: _refreshing ? null : () => _load(manual: true),
            ),
          ],
        ),
      );
    }
    return Row(
      children: [
        Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            gradient: LinearGradient(
              colors: [
                GColors.mint.withValues(alpha: 0.26),
                GColors.sky.withValues(alpha: 0.1),
              ],
            ),
            border: Border.all(color: GColors.mint.withValues(alpha: 0.42)),
            boxShadow: [
              BoxShadow(
                color: GColors.mint.withValues(alpha: 0.2),
                blurRadius: 18,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: const Icon(
            Icons.forum_rounded,
            color: GColors.mint,
            size: 22,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Flexible(
                    child: Text(
                      'QQ 桥接',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w800,
                        color: GColors.text,
                        letterSpacing: 0.4,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: GColors.mint.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: GColors.mint.withValues(alpha: 0.32),
                      ),
                    ),
                    child: const Text(
                      'ISOLATED QQ',
                      style: TextStyle(
                        fontSize: 8.5,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 1.2,
                        color: GColors.mint,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              const Text(
                '专属 QQ 隔离实例 · 自动 OneBot / NeroNet 桥接',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  color: GColors.muted,
                  letterSpacing: 0.2,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        _PulseDot(color: online ? GColors.sky : GColors.amber),
        const SizedBox(width: 6),
        Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Text(
              statusText,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: online ? GColors.textSoft : GColors.amber,
              ),
            ),
            const SizedBox(height: 1),
            Text(
              updatedText,
              style: const TextStyle(fontSize: 10.5, color: GColors.muted),
            ),
          ],
        ),
        const SizedBox(width: 10),
        _IconAction(
          key: const Key('qq_refresh_btn'),
          icon: Icons.refresh_rounded,
          tooltip: '刷新 QQ 桥接状态（GET /status 与 /qq/isolated/status）',
          accent: GColors.sky,
          loading: _refreshing,
          onTap: _refreshing ? null : () => _load(manual: true),
        ),
      ],
    );
  }

  Widget _buildSyncNotice() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: GColors.amber.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: GColors.amber.withValues(alpha: 0.28)),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.sync_problem_rounded,
            size: 15,
            color: GColors.amber,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '定时同步暂时失败，当前展示上次数据：$_syncIssue',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 11.5,
                color: GColors.amber,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildIsoNotice() {
    final unavailable = !_isoAvailable;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: GColors.amber.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: GColors.amber.withValues(alpha: 0.28)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              unavailable
                  ? Icons.hourglass_bottom_rounded
                  : Icons.sync_problem_rounded,
              size: 15,
              color: GColors.amber,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  unavailable ? '专属 QQ 状态暂不可用' : '专属 QQ 状态同步暂时失败，当前展示上次数据',
                  style: const TextStyle(
                    fontSize: 11.8,
                    fontWeight: FontWeight.w700,
                    color: GColors.amber,
                    height: 1.4,
                  ),
                ),
                if (_isoError != null && _isoError!.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    unavailable
                        ? '$_isoError；页面每 2 秒自动重试，旧版桥接信息与 Outbox 仍可查看。'
                        : _isoError!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 11,
                      color: GColors.amber,
                      height: 1.45,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ hero
  Widget _buildHero() {
    final ok = asBool(_status['ok']) || _isoAvailable;
    final service = asStr(_status['service'], 'galaxy-qq-bridge');
    final version = asStr(_status['version'], '—');
    final busy = _busy != null;
    final running = _isoRunning;
    final uin = _isoBridgeUin;
    final heroAutoReady = running && _isoLoggedIn && _isoBridgeReady;
    final canLaunchHero =
        _isoAvailable &&
        _isoEnabled &&
        !busy &&
        !_isoPreparing &&
        !heroAutoReady;
    final canStopHero = _isoAvailable && !busy && running;
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: kDesktopMinimal
          ? BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color(0xFF16181C), Color(0xFF111316)],
              ),
              border: Border.all(color: const Color(0x12FFFFFF)),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.28),
                  blurRadius: 24,
                  offset: const Offset(0, 10),
                ),
              ],
            )
          : BoxDecoration(
              borderRadius: BorderRadius.circular(22),
              gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color(0xFF0C2440), Color(0xFF101B3C), Color(0xFF1A152B)],
              ),
              border: Border.all(color: GColors.sky.withValues(alpha: 0.3)),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.28),
                  blurRadius: 26,
                  offset: const Offset(0, 12),
                ),
                BoxShadow(
                  color: GColors.sky.withValues(alpha: 0.1),
                  blurRadius: 36,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(
                    kDesktopMinimal ? 14 : 15,
                  ),
                  gradient: kDesktopMinimal
                      ? const LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [Color(0xFF1D2328), Color(0xFF15181C)],
                        )
                      : LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [
                            GColors.mint.withValues(alpha: 0.3),
                            GColors.sky.withValues(alpha: 0.12),
                          ],
                        ),
                  border: Border.all(
                    color: GColors.mint.withValues(
                      alpha: kDesktopMinimal ? 0.16 : 0.42,
                    ),
                  ),
                  boxShadow: kDesktopMinimal
                      ? null
                      : [
                          BoxShadow(
                            color: GColors.mint.withValues(alpha: 0.2),
                            blurRadius: 20,
                            offset: const Offset(0, 5),
                          ),
                        ],
                ),
                child: Icon(
                  Icons.shield_rounded,
                  color: kDesktopMinimal ? GColors.accent : GColors.mint,
                  size: 23,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Flexible(
                          child: Text(
                            '专属 QQ 运行总览',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 19,
                              fontWeight: FontWeight.w800,
                              color: GColors.text,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        PillBadge(
                          ok ? '服务在线' : '服务异常',
                          icon: ok
                              ? Icons.verified_user_rounded
                              : Icons.error_outline_rounded,
                          color: ok ? GColors.mint : GColors.coral,
                          dense: true,
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '$service · v$version · 专属进程直接自动绑定 · OneBot + NeroNet 一键接入',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: GColors.muted,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  alignment: WrapAlignment.end,
                  children: [
                    GradientButton(
                      key: const Key('qq_hero_connect'),
                      label: heroAutoReady ? '已自动接入' : '一键接入',
                      icon: heroAutoReady ? Icons.verified_rounded : Icons.bolt_rounded,
                      primary: true,
                      accent: GColors.mint,
                      onPressed: canLaunchHero ? _launchIsolated : null,
                    ),
                    if (running)
                      _SoftButton(
                        key: const Key('qq_hero_stop'),
                        label: '停止专属 QQ',
                        icon: Icons.stop_circle_rounded,
                        accent: GColors.coral,
                        onPressed: canStopHero ? _stopIsolated : null,
                      ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 7,
            runSpacing: 7,
            children: [
              PillBadge(
                _isoInstanceLabel,
                icon: Icons.shield_rounded,
                color: _isoInstanceColor,
                dense: true,
              ),
              PillBadge(
                running
                    ? '专属 QQ 运行中'
                    : (_isoAvailable ? '专属 QQ 已停止' : '专属 QQ 未就绪'),
                icon: Icons.forum_rounded,
                color: running ? GColors.amber : GColors.muted,
                dense: true,
              ),
              PillBadge(
                _isoLoggedIn
                    ? '专属账号 ${uin.isEmpty ? '已登录' : uin}'
                    : '专属账号 未登录',
                icon: Icons.person_rounded,
                color: _isoLoggedIn ? GColors.mint : GColors.muted,
                dense: true,
              ),
              PillBadge(
                _isoBridgePillLabel,
                icon: Icons.hub_rounded,
                color: _isoBridgePillColor,
                dense: true,
              ),
            ],
          ),
          const SizedBox(height: 10),
          const Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: EdgeInsets.only(top: 1),
                child: Icon(
                  Icons.lock_rounded,
                  size: 13,
                  color: GColors.muted,
                ),
              ),
              SizedBox(width: 6),
              Expanded(
                child: Text(
                  '只操作专属副本与专属 profile；主 QQ（官方安装）不受影响，不会被启动、注入、结束或安装。',
                  style: TextStyle(
                    fontSize: 10.8,
                    color: GColors.muted,
                    height: 1.45,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------- isolated QQ card
  Widget _buildIsolatedCard() {
    final available = _isoAvailable;
    final busy = _busy != null;
    final preparing = _isoPreparing;
    final running = _isoRunning;
    final loggedIn = _isoLoggedIn;
    final prepared = _isoPrepared;
    final uin = _isoUin;
    final qqExe = asStr(_iso['qq_exe']);
    final qqDir = asStr(_iso['qq_dir']);
    final profileDir = asStr(_iso['profile_dir']);
    final dedicatedVersion = asStr(_iso['dedicated_version']);
    final sourcePath = asStr(_iso['source_path']);
    final sourceVersion = asStr(_iso['source_version']);
    final updateAvail = _isoUpdateAvailable;
    final prep = _isoPrepare;
    final prepMsg = asStr(prep['message']);
    final prepErr = asStr(
      prep['error'],
      asStr(_iso['last_error']),
    );
    final pids = _isoPids;
    final mainPids = _isoMainPids;
    final personal = _isoPersonalCount;
    final statusColor = available
        ? _isoInstanceColor
        : GColors.amber;

    final enabled = _isoEnabled;
    final bridgeReady = _isoBridgeReady;
    final autoReady = loggedIn && bridgeReady;
    final canLaunch =
        available && enabled && !busy && !preparing && !autoReady;
    final canStop = available && !busy && running;
    final canPrepare =
        available && enabled && !busy && !preparing && !prepared && !running;
    final canUpdate =
        available &&
        enabled &&
        !busy &&
        !preparing &&
        (prepared || updateAvail);
    final canRestartBridge = available && !busy && running && !preparing;

    return FeaturePanel(
      accent: GColors.mint,
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            '专属 QQ',
            subtitle: '独立进程 · 登录后直接自动绑定账号，无需选择窗口，不触碰主 QQ',
            icon: Icons.shield_rounded,
            accent: GColors.mint,
            trailing: Wrap(
              spacing: 6,
              runSpacing: 5,
              children: [
                const PillBadge(
                  '隔离实例',
                  icon: Icons.layers_rounded,
                  color: GColors.sky,
                  dense: true,
                ),
                PillBadge(
                  available ? _isoInstanceLabel : '后端未就绪',
                  icon: available
                      ? Icons.shield_rounded
                      : Icons.hourglass_bottom_rounded,
                  color: statusColor,
                  dense: true,
                ),
                PillBadge(
                  _isoBridgePillLabel,
                  icon: Icons.hub_rounded,
                  color: _isoBridgePillColor,
                  dense: true,
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              _PulseDot(color: statusColor),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  _isoStatusText,
                  key: const Key('qq_iso_status_text'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.8,
                    fontWeight: FontWeight.w700,
                    color: statusColor == GColors.muted
                        ? GColors.textSoft
                        : statusColor,
                  ),
                ),
              ),
              if (available && loggedIn && uin.isNotEmpty) ...[
                const SizedBox(width: 6),
                PillBadge(
                  '专属账号 $uin',
                  icon: Icons.person_rounded,
                  color: GColors.mint,
                  dense: true,
                ),
              ],
            ],
          ),
          if (!available) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(12, 11, 12, 12),
              decoration: BoxDecoration(
                color: GColors.amber.withValues(alpha: 0.07),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: GColors.amber.withValues(alpha: 0.28)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Icon(
                        Icons.hourglass_bottom_rounded,
                        size: 15,
                        color: GColors.amber,
                      ),
                      SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          '专属 QQ 后端未就绪/旧版桥',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: GColors.amber,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '${_isoError ?? 'GET /qq/isolated/status 不可用'}。当前 QQ 桥接后端可能仍是旧版，页面每 2 秒自动重试；旧版桥接状态与 Outbox 仍可查看，不会影响主 QQ。',
                    style: const TextStyle(
                      fontSize: 11.6,
                      color: GColors.textSoft,
                      height: 1.5,
                    ),
                  ),
                  const SizedBox(height: 10),
                  _SoftButton(
                    key: const Key('qq_iso_retry'),
                    label: '重试',
                    icon: Icons.refresh_rounded,
                    accent: GColors.amber,
                    loading: _isoInFlight,
                    onPressed: busy || _isoInFlight ? null : () => _pollIsolated(),
                    tooltip: 'GET /qq/isolated/status · 立即重试',
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.lock_rounded,
                    size: 13,
                    color: GColors.muted,
                  ),
                ),
                SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '只操作专属副本/profile，不启动/注入/结束主 QQ。',
                    style: TextStyle(
                      fontSize: 10.8,
                      color: GColors.muted,
                      height: 1.45,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            _buildIsoActionButtons(
              canLaunch: false,
              canStop: false,
              canPrepare: false,
              canUpdate: false,
              canRestartBridge: false,
            ),
          ] else ...[
            if (preparing) ...[
              const SizedBox(height: 12),
              _buildIsoProgress(prepMsg),
            ],
            if (!preparing && prepErr.isNotEmpty) ...[
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.fromLTRB(11, 9, 11, 10),
                decoration: BoxDecoration(
                  color: GColors.coral.withValues(alpha: 0.075),
                  borderRadius: BorderRadius.circular(13),
                  border: Border.all(color: GColors.coral.withValues(alpha: 0.3)),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Padding(
                      padding: EdgeInsets.only(top: 1),
                      child: Icon(
                        Icons.error_outline_rounded,
                        size: 15,
                        color: GColors.coral,
                      ),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        '专属 QQ 准备/更新未完成：$prepErr',
                        style: const TextStyle(
                          fontSize: 11.6,
                          fontWeight: FontWeight.w600,
                          color: GColors.coral,
                          height: 1.45,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 14),
            _VersionCompare(
              leftLabel: prepared ? '专属版本' : '专属版本 · 未准备',
              leftValue: prepared
                  ? (dedicatedVersion.isEmpty ? '未知' : dedicatedVersion)
                  : '未准备',
              leftSub: prepared
                  ? (qqExe.isNotEmpty
                        ? _fileName(qqExe)
                        : '专属副本已就绪')
                  : '点「准备专属 QQ」复制官方安装',
              rightLabel: updateAvail ? '官方源版本 · 可更新' : '官方源版本',
              rightValue: sourceVersion.isEmpty ? '—' : sourceVersion,
              rightSub: sourcePath.isNotEmpty
                  ? _fileName(sourcePath)
                  : (_isoEnabled ? '未检测到官方安装源' : '专属 QQ 已禁用'),
              accent: GColors.mint,
              highlight: updateAvail,
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                if (updateAvail)
                  const PillBadge(
                    '官方源有更新版本 · 可点「更新专属 QQ」',
                    icon: Icons.system_update_alt_rounded,
                    color: GColors.amber,
                    dense: true,
                  )
                else if (prepared)
                  const PillBadge(
                    '与官方源版本一致 · 可重新同步',
                    icon: Icons.check_circle_rounded,
                    color: GColors.mint,
                    dense: true,
                  ),
                if (!_isoEnabled)
                  const PillBadge(
                    '配置中已禁用专属 QQ（isolated_qq.enabled=false）',
                    icon: Icons.block_rounded,
                    color: GColors.coral,
                    dense: true,
                  ),
                if (asStr(_iso['launched_at']).isNotEmpty &&
                    asStr(_iso['launched_at']) != '0')
                  PillBadge(
                    '专属启动于 ${_fmtWhen(_iso['launched_at'])}',
                    icon: Icons.schedule_rounded,
                    color: GColors.muted,
                    dense: true,
                  ),
              ],
            ),
            const SizedBox(height: 12),
            _InfoRow(
              label: '专属安装路径',
              value: qqExe.isNotEmpty
                  ? (prepared ? qqExe : '$qqExe（尚未准备）')
                  : (qqDir.isNotEmpty
                        ? (prepared ? qqDir : '$qqDir（尚未准备）')
                        : '—（尚未准备专属副本）'),
              icon: Icons.folder_open_rounded,
              mono: qqExe.isNotEmpty || qqDir.isNotEmpty,
            ),
            const SizedBox(height: 7),
            _InfoRow(
              label: '专属 profile',
              value: profileDir.isEmpty
                  ? '—（尚未准备专属 profile）'
                  : (prepared ? profileDir : '$profileDir（尚未准备）'),
              icon: Icons.person_outline_rounded,
              mono: profileDir.isNotEmpty,
            ),
            const SizedBox(height: 7),
            _InfoRow(
              label: '官方安装源',
              value: sourcePath.isEmpty ? '—（未检测到官方安装源）' : sourcePath,
              icon: Icons.source_rounded,
              mono: sourcePath.isNotEmpty,
              valueColor: sourcePath.isEmpty ? GColors.muted : null,
            ),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(11, 9, 11, 10),
              decoration: BoxDecoration(
                color: GColors.sky.withValues(alpha: 0.05),
                borderRadius: BorderRadius.circular(13),
                border: Border.all(color: GColors.sky.withValues(alpha: 0.2)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(
                        Icons.memory_rounded,
                        size: 14,
                        color: GColors.sky,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '专属进程 ${pids.length} · 主 QQ $personal 个不受影响',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: GColors.text,
                            height: 1.4,
                          ),
                        ),
                      ),
                      const PillBadge(
                        '进程隔离',
                        icon: Icons.verified_user_rounded,
                        color: GColors.sky,
                        dense: true,
                      ),
                    ],
                  ),
                  if (pids.isNotEmpty || mainPids.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 5,
                      runSpacing: 5,
                      children: [
                        for (final pid in pids.take(10))
                          _PidChip(
                            pid: pid,
                            color: mainPids.contains(pid)
                                ? GColors.mint
                                : GColors.sky,
                            label: mainPids.contains(pid)
                                ? '专属主进程 PID $pid'
                                : '专属 PID $pid',
                          ),
                        if (pids.isEmpty && mainPids.isNotEmpty)
                          for (final pid in mainPids.take(4))
                            _PidChip(
                              pid: pid,
                              color: GColors.mint,
                              label: '专属主进程 PID $pid',
                            ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),
            _buildIsoActionButtons(
              canLaunch: canLaunch,
              canStop: canStop,
              canPrepare: canPrepare,
              canUpdate: canUpdate,
              canRestartBridge: canRestartBridge,
            ),
            const SizedBox(height: 9),
            const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.lock_rounded,
                    size: 13,
                    color: GColors.muted,
                  ),
                ),
                SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '只操作专属副本/profile，不启动/注入/结束主 QQ。专属 QQ 使用独立安装副本、独立 profile 与独立 NeroNet 数据目录，永不被主 QQ 影响，也不影响主 QQ。',
                    style: TextStyle(
                      fontSize: 10.8,
                      color: GColors.muted,
                      height: 1.5,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildIsoActionButtons({
    required bool canLaunch,
    required bool canStop,
    required bool canPrepare,
    required bool canUpdate,
    required bool canRestartBridge,
  }) {
    final running = _isoRunning;
    final prepared = _isoPrepared;
    final updateAvail = _isoUpdateAvailable;
    final autoReady = _isoLoggedIn && _isoBridgeReady;
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        GradientButton(
          key: const Key('qq_iso_launch'),
          label: autoReady ? '已自动接入' : '一键接入',
          icon: autoReady ? Icons.verified_rounded : Icons.bolt_rounded,
          primary: true,
          accent: GColors.mint,
          onPressed: canLaunch ? _launchIsolated : null,
        ),
        _SoftButton(
          key: const Key('qq_iso_stop'),
          label: '停止专属 QQ',
          icon: Icons.stop_circle_rounded,
          accent: GColors.coral,
          loading: _busy == 'iso_stop',
          onPressed: canStop ? _stopIsolated : null,
          tooltip: running
              ? 'POST /qq/isolated/stop · 只结束专属 exe 的进程与本桥自有 node；主 QQ 不受影响'
              : '专属 QQ 当前未运行',
        ),
        _SoftButton(
          key: const Key('qq_iso_prepare'),
          label: '准备专属 QQ',
          icon: Icons.download_for_offline_rounded,
          accent: GColors.sky,
          loading: _busy == 'iso_prepare',
          onPressed: canPrepare ? _prepareIsolated : null,
          tooltip: prepared
              ? '专属副本已准备好；如需重新复制请用「更新专属 QQ」'
              : (running
                    ? '专属 QQ 运行中，如需重新复制请先停止或直接「更新专属 QQ」'
                    : 'POST /qq/isolated/prepare · 复制官方安装到专属目录（不安装到主 QQ）'),
        ),
        _SoftButton(
          key: const Key('qq_iso_update'),
          label: '更新专属 QQ',
          icon: Icons.system_update_alt_rounded,
          accent: GColors.amber,
          loading: _busy == 'iso_update',
          onPressed: canUpdate ? _updateIsolated : null,
          tooltip: updateAvail
              ? 'POST /qq/isolated/update · 从官方源同步到专属副本（必要时重启专属 QQ，不触碰主 QQ）'
              : (prepared
                    ? '专属版本已与官方源一致；点击可强制重新同步专属副本（不触碰主 QQ）'
                    : '请先准备专属 QQ'),
        ),
        _SoftButton(
          key: const Key('qq_iso_restart_bridge'),
          label: '重新桥接',
          icon: Icons.sync_rounded,
          accent: GColors.mint,
          loading: _busy == 'iso_bridge_restart',
          onPressed: canRestartBridge ? _restartIsolatedBridge : null,
          tooltip: running
              ? 'POST /qq/isolated/bridge/restart · 停止本桥自有 NeroNet 并重新自动桥接专属 QQ'
              : '专属 QQ 运行并登录后自动桥接；如需重试请先启动专属 QQ',
        ),
      ],
    );
  }

  Widget _buildIsoProgress(String message) {
    final pct = _isoPrepareProgress;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 11),
      decoration: BoxDecoration(
        color: GColors.sky.withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: GColors.sky.withValues(alpha: 0.28)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const SizedBox(
                width: 13,
                height: 13,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: GColors.sky,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _isoProgressTitle,
                  style: const TextStyle(
                    fontSize: 12.2,
                    fontWeight: FontWeight.w700,
                    color: GColors.text,
                    height: 1.4,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              PillBadge(
                '复制中 $pct%',
                icon: Icons.sync_rounded,
                color: GColors.sky,
                dense: true,
              ),
            ],
          ),
          const SizedBox(height: 9),
          _progressBar(pct > 0 ? pct / 100.0 : null, GColors.sky),
          if (message.isNotEmpty) ...[
            const SizedBox(height: 7),
            Text(
              message,
              style: const TextStyle(
                fontSize: 11.4,
                color: GColors.textSoft,
                height: 1.45,
              ),
            ),
          ],
          const SizedBox(height: 7),
          Text(
            _isoPrepared
                ? '页面每 2 秒自动刷新进度；同步完成后自动重启专属实例并恢复自动桥接。'
                : '页面每 2 秒自动刷新进度；复制完成后自动弹出专属登录页，不会自动登录主 QQ 账号。',
            style: const TextStyle(
              fontSize: 10.6,
              color: GColors.muted,
              height: 1.45,
            ),
          ),
        ],
      ),
    );
  }

  // ----------------------------------------------------------- NeroNet card
  Widget _buildNeronetCard() {
    final ner = _ner;
    final bridgeState = _isoBridgeState;
    final bridgeReady = _isoBridgeReady;
    final bridgeAuto = _isoBridgeAuto;
    final bridgeOnebotOk = _isoBridgeOnebotOk;
    final bridgeRunning =
        bridgeReady ||
        bridgeState == 'starting' ||
        bridgeState == 'waiting_binding' ||
        _bridgeRunning;
    final bridgeColor = bridgeReady
        ? GColors.mint
        : (bridgeState == 'error'
              ? GColors.coral
              : (bridgeRunning ? GColors.sky : GColors.muted));
    final installed =
        asBool(ner['installed']) || bridgeReady || _isoBridgeActive;
    final version = asStr(ner['installed_version']);
    final latest = asStr(ner['latest_version']);
    final latestErr = asStr(ner['latest_error']);
    final updateAvail = asBool(ner['update_available']);
    final upd = asMap(ner['update_state']);
    final owned = _owned;
    final ownedAlive = _ownedAlive;
    final bridgePid = asInt(_isoBridge['pid']);
    final mode = asStr(_isoBridge['mode']);
    final bHttp = asInt(_isoBridge['onebot_http_port']);
    final bWebui = asInt(_isoBridge['webui_port']);
    final webuiPort = bWebui > 0 ? bWebui : asInt(ner['webui_port']);
    final httpPort = bHttp > 0
        ? bHttp
        : asInt(ner['onebot_http_port'], asInt(_onebot['http_port'], 13010));
    final webuiUrl = asStr(ner['webui_url']);
    final webuiReachable = asBool(ner['webui_reachable']);
    final node = asMap(ner['node']);
    final nodeOk = asBool(node['ok'], asBool(ner['node_ok'], true));
    final nodeVer = asStr(node['version'], asStr(ner['node'], ''));
    final installDir = asStr(
      ner['install_dir'],
      asStr(asMap(ner['paths'])['install_dir'], ''),
    );
    final readiness = asMap(ner['readiness']);
    final busy = _busy != null;
    final canUpdate = !busy && installed && updateAvail;
    final canRestartBridge = _isoAvailable && !busy && _isoRunning;

    final checks = <MapEntry<String, bool>>[];
    if (_isoAvailable) {
      checks.addAll([
        MapEntry('专属 QQ 运行中', _isoRunning),
        MapEntry('专属 QQ 已登录', _isoLoggedIn),
        MapEntry(
          '桥进程运行中',
          bridgeRunning ||
              bridgeState == 'starting' ||
              bridgeState == 'waiting_binding',
        ),
        MapEntry('OneBot HTTP 可达', bridgeOnebotOk || _onebotOnline),
        MapEntry('整体就绪', bridgeReady),
      ]);
    } else if (readiness.isNotEmpty) {
      for (final e in readiness.entries) {
        final v = e.value;
        final ok = v is bool
            ? v
            : (v is Map
                  ? asBool(v['ok'])
                  : v.toString().toLowerCase() == 'true');
        checks.add(MapEntry(_readinessLabel(e.key), ok));
      }
    } else {
      checks.addAll([
        MapEntry('Node.js 可用', nodeOk),
        MapEntry('NeroNet 已安装', installed),
        MapEntry('桥进程运行中', bridgeRunning),
        MapEntry('OneBot 已配置', _onebotConfigured),
        MapEntry('OneBot 在线', _onebotOnline),
        MapEntry('OneBot 认证通过', _onebotAuthenticated),
      ]);
    }
    final bridgeMsg = asStr(_isoBridge['message']);
    final bridgeErr = asStr(_isoBridge['error']);
    final lastAction = asStr(_isoBridge['last_action']);

    return FeaturePanel(
      accent: GColors.amber,
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            'NeroNet 桥',
            subtitle: '自动桥接 · 独立数据目录，仅接入专属 QQ',
            icon: Icons.hub_rounded,
            accent: GColors.amber,
            trailing: Wrap(
              spacing: 6,
              children: [
                PillBadge(
                  installed ? '已安装' : '未安装',
                  icon: installed
                      ? Icons.check_circle_rounded
                      : Icons.error_outline_rounded,
                  color: installed ? GColors.mint : GColors.coral,
                  dense: true,
                ),
                PillBadge(
                  _isoAvailable
                      ? _isoBridgePillLabel
                      : (bridgeRunning ? '桥运行中' : '桥未运行'),
                  icon: Icons.fiber_manual_record_rounded,
                  color: _isoAvailable
                      ? _isoBridgePillColor
                      : (bridgeRunning ? GColors.mint : GColors.muted),
                  dense: true,
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(11, 9, 11, 10),
            decoration: BoxDecoration(
              color: bridgeColor.withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(13),
              border: Border.all(color: bridgeColor.withValues(alpha: 0.26)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: _PulseDot(color: bridgeColor),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        _isoBridgeSummary,
                        style: TextStyle(
                          fontSize: 12.2,
                          fontWeight: FontWeight.w700,
                          color: bridgeReady
                              ? GColors.mint
                              : (bridgeState == 'error'
                                    ? GColors.coral
                                    : GColors.text),
                          height: 1.45,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    PillBadge(
                      _bridgeStateLabel(bridgeState),
                      color: bridgeColor,
                      dense: true,
                    ),
                  ],
                ),
                if (bridgeMsg.isNotEmpty && bridgeMsg != bridgeErr) ...[
                  const SizedBox(height: 6),
                  Text(
                    bridgeMsg,
                    style: const TextStyle(
                      fontSize: 11.2,
                      color: GColors.textSoft,
                      height: 1.45,
                    ),
                  ),
                ],
                if (bridgeErr.isNotEmpty) ...[
                  const SizedBox(height: 5),
                  Text(
                    '错误：$bridgeErr',
                    style: const TextStyle(
                      fontSize: 11,
                      color: GColors.coral,
                      height: 1.45,
                    ),
                  ),
                ],
                if (lastAction.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    '最近动作：$lastAction',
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
          const SizedBox(height: 12),
          _VersionCompare(
            leftLabel: '已安装版本',
            leftValue: installed ? (version.isEmpty ? '未知' : version) : '未安装',
            leftSub: installDir.isNotEmpty
                ? _fileName(installDir)
                : 'NeroNet 安装目录',
            rightLabel: updateAvail ? '最新版本 · 可更新' : '最新版本',
            rightValue: latest.isNotEmpty ? latest : '—',
            rightSub: latestErr.isNotEmpty
                ? '版本信息获取失败'
                : (updateAvail ? '可点击「更新 NeroNet」后台升级' : '与已安装版本一致'),
            accent: GColors.amber,
            highlight: updateAvail,
          ),
          if (latestErr.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              'NeroNet 最新版本查询失败：$latestErr',
              style: const TextStyle(
                fontSize: 10.8,
                color: GColors.coral,
                height: 1.45,
              ),
            ),
          ],
          if (upd.isNotEmpty) ...[
            const SizedBox(height: 12),
            _buildUpdateState(upd),
          ],
          const SizedBox(height: 12),
          _infoGrid([
            _InfoSpec(
              icon: Icons.hub_rounded,
              label: '桥接状态',
              value: _bridgeStateLabel(bridgeState),
              color: bridgeColor,
            ),
            _InfoSpec(
              icon: Icons.autorenew_rounded,
              label: '自动桥接',
              value: bridgeAuto ? '已开启' : '已关闭',
              color: bridgeAuto ? GColors.mint : GColors.amber,
            ),
            _InfoSpec(
              icon: Icons.sensors_rounded,
              label: 'OneBot HTTP',
              value: bridgeOnebotOk || _onebotOnline ? '可达' : '未就绪',
              color: bridgeOnebotOk || _onebotOnline
                  ? GColors.mint
                  : GColors.muted,
            ),
            _InfoSpec(
              icon: Icons.memory_rounded,
              label: '桥接进程',
              value: bridgePid > 0
                  ? 'PID $bridgePid'
                  : (ownedAlive.isNotEmpty ? '${ownedAlive.length} 个' : '—'),
              color: bridgePid > 0 || ownedAlive.isNotEmpty
                  ? GColors.sky
                  : GColors.muted,
            ),
            _InfoSpec(
              icon: Icons.settings_ethernet_rounded,
              label: 'HTTP 端口',
              value: '$httpPort',
              color: GColors.sky,
            ),
            _InfoSpec(
              icon: Icons.dashboard_rounded,
              label: 'WebUI 端口',
              value: webuiPort > 0 ? '$webuiPort' : '—',
              color: GColors.sky,
            ),
          ]),
          const SizedBox(height: 10),
          _InfoRow(
            label: '桥接模式',
            value: mode.isEmpty
                ? '专属自动桥接（登录后自动启动 NeroNet，仅接入专属 QQ）'
                : (mode == 'isolated_auto'
                      ? '专属自动桥接（isolated_auto）'
                      : mode),
            icon: Icons.alt_route_rounded,
          ),
          const SizedBox(height: 7),
          _InfoRow(
            label: '安装目录',
            value: installDir.isEmpty ? '—' : installDir,
            icon: Icons.folder_open_rounded,
            mono: installDir.isNotEmpty,
          ),
          const SizedBox(height: 7),
          _InfoRow(
            label: 'Node.js',
            value: nodeOk
                ? (nodeVer.isEmpty ? '可用' : '$nodeVer · 可用')
                : '不可用（NeroNet 需要 Node.js 24+）',
            icon: Icons.terminal_rounded,
            valueColor: nodeOk ? GColors.textSoft : GColors.coral,
          ),
          if (webuiUrl.isNotEmpty) ...[
            const SizedBox(height: 7),
            _InfoRow(
              label: 'WebUI 地址',
              value: '$webuiUrl${webuiReachable ? ' · 可达' : ' · 不可达'}',
              icon: Icons.link_rounded,
              mono: true,
            ),
          ],
          if (owned.isNotEmpty) ...[
            const SizedBox(height: 9),
            Row(
              children: [
                const Icon(Icons.memory_rounded, size: 13, color: GColors.sky),
                const SizedBox(width: 6),
                const Text(
                  '本桥自有进程（owned_processes）',
                  style: TextStyle(
                    fontSize: 11.3,
                    color: GColors.textSoft,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                Text(
                  '重新桥接 / 停止专属 QQ 仅作用于这些进程',
                  style: TextStyle(fontSize: 10.3, color: GColors.muted),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 5,
              runSpacing: 5,
              children: [
                for (final o in owned)
                  _PidChip(
                    pid: asInt(o['pid']),
                    color: GColors.sky,
                    label:
                        'PID ${o['pid']}${asStr(o['mode']).isNotEmpty ? ' · ${asStr(o['mode'])}' : ''}',
                  ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              const Icon(
                Icons.fact_check_rounded,
                size: 14,
                color: GColors.amber,
              ),
              const SizedBox(width: 6),
              const Text(
                '就绪检查',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: GColors.text,
                ),
              ),
              const SizedBox(width: 6),
              PillBadge(
                _isoAvailable ? 'isolated bridge' : '由状态派生',
                color: GColors.amber,
                dense: true,
              ),
              const Spacer(),
              Text(
                '${checks.where((c) => c.value).length}/${checks.length} 就绪',
                style: const TextStyle(fontSize: 10.5, color: GColors.muted),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final c in checks)
                PillBadge(
                  c.key,
                  icon: c.value
                      ? Icons.check_circle_rounded
                      : Icons.cancel_rounded,
                  color: c.value ? GColors.mint : GColors.muted,
                  dense: true,
                ),
            ],
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _SoftButton(
                key: const Key('qq_neronet_update_btn'),
                label: updateAvail
                    ? '更新 NeroNet${latest.isNotEmpty ? ' $latest' : ''}'
                    : 'NeroNet 已是最新',
                icon: Icons.system_update_alt_rounded,
                accent: GColors.amber,
                loading: _busy == 'neronet_update',
                onPressed: canUpdate ? _updateNeronet : null,
                tooltip: updateAvail
                    ? 'POST /qq/neronet/update {background:true} · 后台下载并升级 NeroNet（保留 data，仅更新桥程序）'
                    : '当前已是最新版本',
              ),
              _SoftButton(
                label: '重新桥接',
                icon: Icons.sync_rounded,
                accent: GColors.mint,
                loading: _busy == 'iso_bridge_restart',
                onPressed: canRestartBridge ? _restartIsolatedBridge : null,
                tooltip: _isoRunning
                    ? 'POST /qq/isolated/bridge/restart · 停止本桥自有 NeroNet 并重新自动桥接专属 QQ'
                    : '专属 QQ 运行并登录后自动桥接；如需重试请先启动专属 QQ',
              ),
            ],
          ),
          const SizedBox(height: 8),
          const Text(
            '桥接生命周期由后台 supervisor 自动管理：专属 QQ 登录后自动预写 OneBot 配置并启动 NeroNet（仅接入专属 QQ 可执行文件）；专属 QQ 退出后自动停止本桥自有 NeroNet。专属桥接使用独立数据目录，不会接入主 QQ。',
            style: TextStyle(
              fontSize: 10.6,
              color: GColors.muted,
              height: 1.5,
            ),
          ),
          if (asStr(ner['note']).isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              asStr(ner['note']),
              style: const TextStyle(
                fontSize: 10.6,
                color: GColors.muted,
                height: 1.45,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildUpdateState(Map<String, dynamic> upd) {
    final state = asStr(upd['state'], 'idle');
    final progress = asInt(upd['progress']).clamp(0, 100);
    final message = asStr(upd['message']);
    final logs = asStringList(upd['log_tail']);
    final updated = upd['updated_at'];
    final active =
        state == 'downloading' ||
        state == 'verifying' ||
        state == 'extracting' ||
        state == 'installing';
    final failed = state == 'failed' || state == 'error';
    final done = state == 'done';
    final color = failed
        ? GColors.coral
        : (done ? GColors.mint : (active ? GColors.amber : GColors.muted));
    final label = _nerStateLabel(state);
    final barValue = done
        ? 1.0
        : ((active && progress > 0) ? progress / 100.0 : null);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(11, 9, 11, 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: color.withValues(alpha: 0.26)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                done
                    ? Icons.check_circle_rounded
                    : (failed
                          ? Icons.error_outline_rounded
                          : (active
                                ? Icons.sync_rounded
                                : Icons.history_rounded)),
                size: 15,
                color: color,
              ),
              const SizedBox(width: 7),
              Text(
                'NeroNet 更新状态',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: GColors.textSoft,
                ),
              ),
              const SizedBox(width: 7),
              PillBadge(label, color: color, dense: true),
              const Spacer(),
              if (active || done)
                Text(
                  '$progress%',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                    color: color,
                    fontFamily: 'Consolas',
                  ),
                ),
            ],
          ),
          if (active || (progress > 0 && !failed)) ...[
            const SizedBox(height: 8),
            _progressBar(barValue, color),
          ],
          if (message.isNotEmpty) ...[
            const SizedBox(height: 7),
            Text(
              message,
              style: TextStyle(
                fontSize: 11.6,
                color: failed ? GColors.coral : GColors.textSoft,
                height: 1.45,
              ),
            ),
          ],
          if (logs.isNotEmpty) ...[
            const SizedBox(height: 6),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.24),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                logs.skip(logs.length > 3 ? logs.length - 3 : 0).join('\n'),
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 9.9,
                  color: GColors.muted,
                  height: 1.45,
                  fontFamily: 'Consolas',
                ),
              ),
            ),
          ],
          if (updated != null) ...[
            const SizedBox(height: 5),
            Text(
              '更新于 ${_fmtWhen(updated)}',
              style: const TextStyle(fontSize: 10.2, color: GColors.muted),
            ),
          ],
        ],
      ),
    );
  }

  // ------------------------------------------------------ dedicated login card
  Widget _buildIsolatedLoginCard() {
    final available = _isoAvailable;
    final running = _isoRunning;
    final loggedIn = _isoLoggedIn;
    final windowOpen = _isoLoginWindowOpen;
    final preparing = _isoPreparing;
    final busy = _busy != null;
    final uin = _isoBridgeUin.isNotEmpty ? _isoBridgeUin : _isoUin;
    final bridgeState = _isoBridgeState;
    final bridgeReady = _isoBridgeReady;
    final bridgeAuto = _isoBridgeAuto;
    final bridgeOnebotOk = _isoBridgeOnebotOk;
    final bridgePid = asInt(_isoBridge['pid']);
    final bridgeErr = asStr(_isoBridge['error']);
    final bridgeMsg = asStr(_isoBridge['message']);
    final lastAction = asStr(_isoBridge['last_action']);
    final bHttp = asInt(_isoBridge['onebot_http_port']);
    final bWs = asInt(_isoBridge['onebot_ws_port']);
    final bWebui = asInt(_isoBridge['webui_port']);
    final httpPort = bHttp > 0 ? bHttp : 13010;
    final wsPort = bWs > 0 ? bWs : 13011;
    final webuiPort = bWebui > 0 ? bWebui : 0;
    final hasImage = _isoQrBytes != null && _isoQrBytes!.isNotEmpty;
    final qr = _isoQr;
    final qrW = asInt(qr?['width'], asInt(_isoLoginWindow['w']));
    final qrH = asInt(qr?['height'], asInt(_isoLoginWindow['h']));
    final canRefreshQr =
        available &&
        _isoEnabled &&
        running &&
        !loggedIn &&
        !busy &&
        !_isoQrInFlight;
    final bridgeTone = bridgeReady
        ? GColors.mint
        : (bridgeState == 'error' ? GColors.coral : GColors.sky);
    final bridgeLine = bridgeReady
        ? '桥接已就绪'
        : (!bridgeAuto
              ? '自动桥接已关闭（isolated_qq.auto_bridge=false）：开启配置或点击「重新桥接」'
              : (bridgeState == 'error'
                    ? '自动桥接异常：${bridgeErr.isNotEmpty ? bridgeErr : (bridgeMsg.isNotEmpty ? bridgeMsg : '请点击「重新桥接」重试')}'
                    : '正在自动桥接 OneBot + NeroNet…'));

    Widget body;
    if (!available) {
      body = EmptyStateView(
        icon: Icons.hourglass_bottom_rounded,
        title: '专属 QQ 后端未就绪/旧版桥',
        hint: '无法读取 /qq/isolated/status；后端就绪后本页会自动恢复，主 QQ 不受影响。',
        accent: GColors.amber,
      );
    } else if (!_isoEnabled) {
      body = const EmptyStateView(
        icon: Icons.block_rounded,
        title: '专属 QQ 已禁用',
        hint: '配置 isolated_qq.enabled=false；启用后专属登录与自动桥接会自动恢复，主 QQ 不受影响。',
        accent: GColors.coral,
      );
    } else if (loggedIn) {
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(12, 11, 12, 12),
            decoration: BoxDecoration(
              color: bridgeTone.withValues(alpha: 0.07),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: bridgeTone.withValues(alpha: 0.3)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: bridgeTone.withValues(alpha: 0.14),
                    border: Border.all(color: bridgeTone.withValues(alpha: 0.4)),
                  ),
                  child: Icon(
                    bridgeReady
                        ? Icons.verified_user_rounded
                        : (bridgeState == 'error'
                              ? Icons.error_outline_rounded
                              : Icons.sync_rounded),
                    size: 20,
                    color: bridgeTone,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '专属 QQ 已登录：${uin.isEmpty ? '已登录' : uin}',
                        key: const Key('qq_iso_account_text'),
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w800,
                          color: GColors.text,
                          height: 1.35,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        bridgeLine,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: bridgeTone,
                          height: 1.45,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          PillBadge(
                            _isoBridgePillLabel,
                            icon: Icons.hub_rounded,
                            color: _isoBridgePillColor,
                            dense: true,
                          ),
                          PillBadge(
                            '桥接状态 ${_bridgeStateLabel(bridgeState)}',
                            icon: Icons.fiber_manual_record_rounded,
                            color: bridgeTone,
                            dense: true,
                          ),
                          PillBadge(
                            '自动桥接 ${bridgeAuto ? '已开启' : '已关闭'}',
                            icon: Icons.autorenew_rounded,
                            color: bridgeAuto ? GColors.mint : GColors.amber,
                            dense: true,
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _infoGrid([
            _InfoSpec(
              icon: Icons.hub_rounded,
              label: '桥接状态',
              value: _bridgeStateLabel(bridgeState),
              color: bridgeTone,
            ),
            _InfoSpec(
              icon: Icons.sensors_rounded,
              label: 'OneBot HTTP',
              value: bridgeOnebotOk ? '可达' : '未就绪',
              color: bridgeOnebotOk ? GColors.mint : GColors.amber,
            ),
            _InfoSpec(
              icon: Icons.settings_ethernet_rounded,
              label: 'OneBot 端口',
              value: '$httpPort / $wsPort',
              color: GColors.sky,
            ),
            _InfoSpec(
              icon: Icons.person_rounded,
              label: '桥接账号',
              value: uin.isEmpty ? '—' : uin,
              color: uin.isEmpty ? GColors.muted : GColors.mint,
            ),
            _InfoSpec(
              icon: Icons.memory_rounded,
              label: '桥接进程',
              value: bridgePid > 0 ? 'PID $bridgePid' : '—',
              color: bridgePid > 0 ? GColors.sky : GColors.muted,
            ),
            _InfoSpec(
              icon: Icons.dashboard_rounded,
              label: 'WebUI 端口',
              value: webuiPort > 0 ? '$webuiPort' : '—',
              color: GColors.sky,
            ),
          ]),
          if (bridgeMsg.isNotEmpty && bridgeMsg != bridgeErr) ...[
            const SizedBox(height: 8),
            _InfoRow(
              label: '桥接信息',
              value: bridgeMsg,
              icon: Icons.info_outline_rounded,
            ),
          ],
          if (bridgeErr.isNotEmpty) ...[
            const SizedBox(height: 7),
            _InfoRow(
              label: '桥接错误',
              value: bridgeErr,
              icon: Icons.error_outline_rounded,
              valueColor: GColors.coral,
            ),
          ],
          if (lastAction.isNotEmpty) ...[
            const SizedBox(height: 7),
            _InfoRow(
              label: '最近动作',
              value: lastAction,
              icon: Icons.history_rounded,
            ),
          ],
          const SizedBox(height: 10),
          Text(
            bridgeReady
                ? '专属 QQ 已登录且 OneBot 已就绪：消息投递与事件回传由独立 NeroNet 桥自动完成，仅接入专属 QQ；主 QQ 不受影响。'
                : '登录成功后桥接自动预写 OneBot 配置（HTTP $httpPort / WS $wsPort）并启动独立 NeroNet；无需扫码、无需手动配置。页面每 2 秒自动刷新桥接进度。',
            style: const TextStyle(
              fontSize: 11,
              color: GColors.muted,
              height: 1.5,
            ),
          ),
        ],
      );
    } else if (running) {
      if (windowOpen) {
        if (hasImage) {
          body = Column(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.all(9),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(18),
                  boxShadow: [
                    BoxShadow(
                      color: GColors.mint.withValues(alpha: 0.26),
                      blurRadius: 26,
                      offset: const Offset(0, 6),
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(11),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxWidth: 232,
                      maxHeight: 232,
                    ),
                    child: Image.memory(
                      _isoQrBytes!,
                      key: const Key('qq_iso_qr_image'),
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                      filterQuality: FilterQuality.medium,
                      errorBuilder: (context, error, stack) => const SizedBox(
                        width: 180,
                        height: 120,
                        child: Center(
                          child: Text(
                            '二维码图像解码失败，请点击「刷新二维码」重试',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: GColors.coral,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 6,
                runSpacing: 6,
                children: [
                  const PillBadge(
                    '专属登录窗口',
                    icon: Icons.qr_code_scanner_rounded,
                    color: GColors.mint,
                    dense: true,
                  ),
                  const PillBadge(
                    '专属进程自动绑定 · 无需选窗口',
                    icon: Icons.auto_awesome_rounded,
                    color: GColors.sky,
                    dense: true,
                  ),
                  if (qrW > 0 && qrH > 0)
                    PillBadge(
                      '$qrW×$qrH',
                      icon: Icons.aspect_ratio_rounded,
                      color: GColors.muted,
                      dense: true,
                    ),
                  const PillBadge(
                    '每 1.8 秒刷新',
                    icon: Icons.sync_rounded,
                    color: GColors.sky,
                    dense: true,
                  ),
                ],
              ),
              const SizedBox(height: 10),
              const Text(
                '请用手机 QQ 扫码登录专属实例；不会自动登录主 QQ 账号',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: GColors.textSoft,
                  height: 1.55,
                ),
              ),
              if (_isoQrError != null) ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: GColors.amber.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(11),
                    border: Border.all(
                      color: GColors.amber.withValues(alpha: 0.3),
                    ),
                  ),
                  child: Text(
                    _isoQrError!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 11.2,
                      color: GColors.amber,
                      height: 1.45,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 6),
              Text(
                _isoQrAt == null
                    ? '等待首次读取…'
                    : '最近刷新 ${_fmtWhen(_isoQrAt!.toIso8601String())} · GET /qq/isolated/qr 仅截取专属登录窗口',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 10.4,
                  color: GColors.muted,
                  height: 1.45,
                ),
              ),
            ],
          );
        } else if (_isoQrError != null) {
          body = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: double.infinity,
                padding: const EdgeInsets.fromLTRB(11, 10, 11, 10),
                decoration: BoxDecoration(
                  color: GColors.coral.withValues(alpha: 0.075),
                  borderRadius: BorderRadius.circular(13),
                  border: Border.all(
                    color: GColors.coral.withValues(alpha: 0.3),
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Padding(
                      padding: EdgeInsets.only(top: 1),
                      child: Icon(
                        Icons.error_outline_rounded,
                        size: 15,
                        color: GColors.coral,
                      ),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        _isoQrError!,
                        style: const TextStyle(
                          fontSize: 11.8,
                          fontWeight: FontWeight.w600,
                          color: GColors.coral,
                          height: 1.45,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                '若专属 QQ 已在运行但登录窗口未出现，可先点「停止专属 QQ」再重新启动；主 QQ 不受影响。',
                style: TextStyle(
                  fontSize: 10.8,
                  color: GColors.muted,
                  height: 1.5,
                ),
              ),
            ],
          );
        } else {
          body = SizedBox(
            height: 168,
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(
                    width: 26,
                    height: 26,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.4,
                      color: GColors.sky,
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    '正在读取专属登录窗口二维码…',
                    style: TextStyle(fontSize: 12, color: GColors.textSoft),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    'GET /qq/isolated/qr · 仅截取专属进程的登录窗口',
                    style: TextStyle(fontSize: 10.5, color: GColors.muted),
                  ),
                ],
              ),
            ),
          );
        }
      } else {
        body = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
              decoration: BoxDecoration(
                color: GColors.amber.withValues(alpha: 0.06),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: GColors.amber.withValues(alpha: 0.26)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 42,
                    height: 42,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: GColors.amber.withValues(alpha: 0.14),
                      border: Border.all(
                        color: GColors.amber.withValues(alpha: 0.4),
                      ),
                    ),
                    child: const Icon(
                      Icons.window_rounded,
                      size: 21,
                      color: GColors.amber,
                    ),
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          '未检测到专属登录窗口，点「一键接入」',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: GColors.text,
                            height: 1.4,
                          ),
                        ),
                        if (_isoQrError != null &&
                            _isoQrError != '未检测到专属登录窗口，点「一键接入」') ...[
                          const SizedBox(height: 3),
                          Text(
                            '最近一次检测：$_isoQrError',
                            style: const TextStyle(
                              fontSize: 10.8,
                              color: GColors.amber,
                              height: 1.45,
                            ),
                          ),
                        ],
                        const SizedBox(height: 4),
                        const Text(
                          '专属 QQ 正在运行，但尚未发现可见的登录窗口。若登录窗口刚弹出，页面会自动检测并显示二维码；若窗口被关闭，可先点「停止专属 QQ」再重新启动以弹出专属登录页。主 QQ 不受影响。',
                          style: TextStyle(
                            fontSize: 11.4,
                            color: GColors.textSoft,
                            height: 1.55,
                          ),
                        ),
                        const SizedBox(height: 7),
                        Wrap(
                          spacing: 6,
                          runSpacing: 5,
                          children: [
                            const PillBadge(
                              '专属 QQ 运行中 · 未登录',
                              icon: Icons.forum_rounded,
                              color: GColors.amber,
                              dense: true,
                            ),
                            if (_isoPids.isNotEmpty)
                              PillBadge(
                                '专属进程 ${_isoPids.length} 个',
                                icon: Icons.memory_rounded,
                                color: GColors.sky,
                                dense: true,
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              '本页只截取专属进程的登录窗口，永不截取主 QQ 窗口；仅登录成功后桥接才会自动启动。',
              style: TextStyle(
                fontSize: 10.6,
                color: GColors.muted,
                height: 1.5,
              ),
            ),
          ],
        );
      }
    } else if (preparing) {
      body = SizedBox(
        height: 168,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 26,
                height: 26,
                child: CircularProgressIndicator(
                  strokeWidth: 2.4,
                  color: GColors.sky,
                ),
              ),
              const SizedBox(height: 12),
              const Text(
                '正在准备专属 QQ（复制安装），完成后自动弹出登录页…',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12.2, color: GColors.textSoft),
              ),
              const SizedBox(height: 4),
              const Text(
                '无需操作；主 QQ 不受影响',
                style: TextStyle(fontSize: 10.5, color: GColors.muted),
              ),
            ],
          ),
        ),
      );
    } else {
      final prepared = _isoPrepared;
      final prepErr = asStr(
        _isoPrepare['error'],
        asStr(_iso['last_error']),
      );
      body = EmptyStateView(
        icon: Icons.qr_code_2_rounded,
        title: '专属登录窗口尚未打开',
        hint: prepared
            ? '点击「一键接入」会弹出专属 QQ 登录窗口（空 profile）；主 QQ 不受影响，也不会自动登录主 QQ 账号。'
            : '点击「一键接入」会先复制专属副本，再弹出专属 QQ 登录窗口；主 QQ 不受影响，也不会自动登录主 QQ 账号。',
        action: prepErr.isNotEmpty && !preparing
            ? Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 11,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: GColors.coral.withValues(alpha: 0.07),
                  borderRadius: BorderRadius.circular(11),
                  border: Border.all(color: GColors.coral.withValues(alpha: 0.28)),
                ),
                child: Text(
                  '上次准备未完成：$prepErr',
                  style: const TextStyle(
                    fontSize: 11.2,
                    color: GColors.coral,
                    height: 1.45,
                  ),
                ),
              )
            : null,
        accent: GColors.mint,
      );
    }

    return FeaturePanel(
      accent: GColors.mint,
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            '专属登录',
            subtitle: '仅截取专属登录窗口 · 扫码后自动桥接 OneBot / NeroNet',
            icon: Icons.qr_code_2_rounded,
            accent: GColors.mint,
            trailing: _SoftButton(
              key: const Key('qq_iso_qr_refresh'),
              label: '刷新二维码',
              icon: Icons.refresh_rounded,
              accent: GColors.sky,
              loading: _isoQrInFlight,
              onPressed: canRefreshQr
                  ? () => _refreshIsoQr(manual: true)
                  : null,
              tooltip: canRefreshQr
                  ? 'GET /qq/isolated/qr · 重新读取专属 QQ 登录窗口二维码'
                  : (loggedIn
                        ? '专属 QQ 已登录，无需扫码'
                        : (running
                              ? '正在处理中，稍后自动刷新'
                              : '专属 QQ 未运行；一键接入后自动刷新二维码')),
            ),
          ),
          const SizedBox(height: 12),
          body,
        ],
      ),
    );
  }

  // -------------------------------------------- OneBot & delivery card
  Widget _buildOnebotCard() {
    final bridgeReady = _isoBridgeReady;
    final bridgeOnebotOk = _isoBridgeOnebotOk;
    final bridgeAutoing = _isoBridgeAutoing;
    final configured = _onebotConfigured || bridgeReady || bridgeOnebotOk;
    final online = bridgeReady || bridgeOnebotOk || _onebotOnline;
    final reachable = bridgeOnebotOk || _onebotReachable;
    final authenticated = _onebotAuthenticated;
    final bHttp = asInt(_isoBridge['onebot_http_port']);
    final bWs = asInt(_isoBridge['onebot_ws_port']);
    final bWebui = asInt(_isoBridge['webui_port']);
    final httpPort = bHttp > 0
        ? bHttp
        : asInt(_ner['onebot_http_port'], asInt(_onebot['http_port'], 13010));
    final wsPort = bWs > 0
        ? bWs
        : asInt(_ner['onebot_ws_port'], asInt(_onebot['ws_port'], 13011));
    final webuiPort = bWebui > 0 ? bWebui : asInt(_ner['webui_port']);
    final webuiUrl = asStr(_ner['webui_url']);
    final webuiReachable = asBool(_ner['webui_reachable']);
    final postUrl = asStr(
      _ner['onebot_post_url'],
      asStr(_onebot['post_url'], asStr(_forward['ingest_url'], '')),
    );
    final ingest = asStr(_forward['ingest_url']);
    final hub = asStr(_forward['hub_url']);
    final code = _onebotCode.isNotEmpty
        ? _onebotCode
        : (_isoBridgeState == 'error' ? asStr(_isoBridge['code']) : '');
    final err = _onebotError.isNotEmpty
        ? _onebotError
        : asStr(_isoBridge['error']);
    final selfId = asStr(_qqHttp['self_id'], asStr(_probe['self_id'], ''));
    final bridgeUin = _isoBridgeUin.isNotEmpty ? _isoBridgeUin : selfId;
    final bannerColor = online
        ? GColors.mint
        : (bridgeAutoing ? GColors.sky : GColors.amber);
    final bannerText = online
        ? 'OneBot 已由专属桥接自动配置并在线${authenticated ? '且事件认证通过' : ''}${bridgeUin.isNotEmpty ? ' · 账号 $bridgeUin' : ''}。无需手动写入配置或额外探测。'
        : (bridgeAutoing
              ? '正在自动桥接 OneBot + NeroNet… 登录专属 QQ 后桥接会自动预写 OneBot 配置并启动，无需手动配置。'
              : _onebotCodeHint(code, err));
    final configLabel = (bridgeReady || configured)
        ? '自动已配置'
        : (bridgeAutoing ? '自动配置中' : '未配置');
    final configColor = (bridgeReady || configured)
        ? GColors.mint
        : (bridgeAutoing ? GColors.sky : GColors.amber);

    final items = asMapList(_outbox['items']);
    final qqItems = [
      for (final it in items)
        if (asStr(asMap(it['target'])['channel']).toLowerCase() == 'qq') it,
    ];
    final pending = qqItems
        .where((it) => asStr(it['status']) == 'pending')
        .length;
    final sent = qqItems.where((it) => asStr(it['status']) == 'sent').length;
    final failed = qqItems
        .where(
          (it) =>
              asStr(it['status']) == 'failed' || asStr(it['status']) == 'dead',
        )
        .length;
    final outboxOk = _outbox.isEmpty || asBool(_outbox['ok'], true);
    final sorted = [...qqItems]
      ..sort((a, b) {
        final pa = asStr(a['status']) == 'pending' ? 0 : 1;
        final pb = asStr(b['status']) == 'pending' ? 0 : 1;
        if (pa != pb) return pa.compareTo(pb);
        return asStr(b['created_at']).compareTo(asStr(a['created_at']));
      });

    final phoneQq = asMap(_phoneQq['qq']);
    final phoneStats = asMap(phoneQq['stats']);
    final hasPhoneQq = phoneQq.isNotEmpty;

    return FeaturePanel(
      accent: GColors.amber,
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            'OneBot 与消息投递',
            subtitle: 'OneBot 自动配置 · 事件回传 · QQ 渠道 Outbox',
            icon: Icons.send_rounded,
            accent: GColors.amber,
            trailing: PillBadge(
              online
                  ? 'OneBot 已就绪'
                  : (bridgeAutoing
                        ? '自动配置中'
                        : (configured ? '已配置 · 离线' : '未配置')),
              icon: Icons.sensors_rounded,
              color: online
                  ? GColors.mint
                  : (configured || bridgeAutoing ? GColors.amber : GColors.muted),
              dense: true,
            ),
          ),
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(11, 9, 11, 10),
            decoration: BoxDecoration(
              color: bannerColor.withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(13),
              border: Border.all(color: bannerColor.withValues(alpha: 0.26)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Icon(
                        online
                            ? Icons.check_circle_rounded
                            : (bridgeAutoing
                                  ? Icons.sync_rounded
                                  : Icons.info_outline_rounded),
                        size: 15,
                        color: bannerColor,
                      ),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        bannerText,
                        style: TextStyle(
                          fontSize: 11.8,
                          fontWeight: online ? FontWeight.w600 : FontWeight.w500,
                          color: online ? GColors.mint : bannerColor,
                          height: 1.5,
                        ),
                      ),
                    ),
                  ],
                ),
                if (code.isNotEmpty && !online) ...[
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 5,
                    runSpacing: 5,
                    children: [
                      PillBadge(
                        code,
                        icon: Icons.code_rounded,
                        color: GColors.amber,
                        dense: true,
                      ),
                      const PillBadge(
                        'GET /qq/isolated/status · bridge',
                        icon: Icons.link_rounded,
                        color: GColors.muted,
                        dense: true,
                      ),
                    ],
                  ),
                ],
                if (err.isNotEmpty && online) ...[
                  const SizedBox(height: 4),
                  Text(
                    '提示：$err',
                    style: const TextStyle(
                      fontSize: 10.8,
                      color: GColors.muted,
                      height: 1.45,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 10),
          _infoGrid([
            _InfoSpec(
              icon: Icons.tune_rounded,
              label: '配置状态',
              value: configLabel,
              color: configColor,
            ),
            _InfoSpec(
              icon: Icons.settings_ethernet_rounded,
              label: 'HTTP 端口',
              value: '$httpPort',
              color: GColors.sky,
            ),
            _InfoSpec(
              icon: Icons.swap_horiz_rounded,
              label: 'WS 端口',
              value: '$wsPort',
              color: GColors.sky,
            ),
            _InfoSpec(
              icon: Icons.wifi_tethering_rounded,
              label: 'HTTP 可达',
              value: reachable ? '可达' : '不可达',
              color: reachable ? GColors.mint : GColors.muted,
            ),
            _InfoSpec(
              icon: Icons.sensors_rounded,
              label: 'OneBot 在线',
              value: online ? '在线' : '离线',
              color: online ? GColors.mint : GColors.muted,
            ),
            _InfoSpec(
              icon: Icons.person_rounded,
              label: '桥接账号',
              value: bridgeUin.isEmpty ? '—' : bridgeUin,
              color: bridgeUin.isEmpty ? GColors.muted : GColors.mint,
            ),
          ]),
          const SizedBox(height: 10),
          _InfoRow(
            label: '事件回传',
            value: postUrl.isEmpty ? '—（未配置）' : postUrl,
            icon: Icons.call_received_rounded,
            mono: true,
          ),
          const SizedBox(height: 7),
          _InfoRow(
            label: '桥接转发',
            value:
                [
                  if (ingest.isNotEmpty) 'ingest → $ingest',
                  if (hub.isNotEmpty) 'hub → $hub',
                ].join(' · ').isEmpty
                ? '—'
                : [
                    if (ingest.isNotEmpty) 'ingest → $ingest',
                    if (hub.isNotEmpty) 'hub → $hub',
                  ].join(' · '),
            icon: Icons.alt_route_rounded,
            mono: true,
          ),
          const SizedBox(height: 7),
          _InfoRow(
            label: 'WebUI',
            value: webuiPort > 0
                ? '端口 $webuiPort${webuiUrl.isNotEmpty ? ' · $webuiUrl' : ''}${webuiReachable ? ' · 可达' : ' · 不可达'}'
                : '—',
            icon: Icons.dashboard_rounded,
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _SoftButton(
                key: const Key('qq_onebot_connect'),
                label: (online && bridgeReady)
                    ? 'OneBot 已自动接入'
                    : '一键自动接入 OneBot / NeroNet',
                icon: (online && bridgeReady)
                    ? Icons.verified_rounded
                    : Icons.bolt_rounded,
                accent: GColors.mint,
                loading: _busy == 'iso_launch',
                onPressed: (_busy == null && _isoAvailable && _isoEnabled && !(online && bridgeReady))
                    ? _launchIsolated
                    : null,
                tooltip: 'POST /qq/isolated/connect · 自动绑定专属账号并配置/恢复 NeroNet + OneBot',
              ),
              Text(
                '无需手动写配置或填令牌；桥接异常时点击会自动修复重连',
                style: TextStyle(fontSize: 10.8, color: GColors.muted),
              ),
            ],
          ),
          const SizedBox(height: 8),
          const Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: EdgeInsets.only(top: 1),
                child: Icon(Icons.lock_rounded, size: 13, color: GColors.muted),
              ),
              SizedBox(width: 6),
              Expanded(
                child: Text(
                  'OneBot 访问令牌由专属桥接自动生成，只写入私有配置并在服务端使用，本页不显示、不回显；无需手动配置或探测。',
                  style: TextStyle(
                    fontSize: 10.8,
                    color: GColors.muted,
                    height: 1.5,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Container(height: 1, color: Colors.white.withValues(alpha: 0.07)),
          const SizedBox(height: 12),
          Row(
            children: [
              const Icon(Icons.outbox_rounded, size: 15, color: GColors.amber),
              const SizedBox(width: 6),
              const Text(
                'QQ 渠道 Outbox',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: GColors.text,
                ),
              ),
              const SizedBox(width: 6),
              const Text(
                'channel = qq',
                style: TextStyle(
                  fontSize: 10.5,
                  color: GColors.muted,
                  fontFamily: 'Consolas',
                ),
              ),
              const Spacer(),
              if (pending > 0)
                PillBadge(
                  '待投递 $pending',
                  icon: Icons.schedule_send_rounded,
                  color: GColors.amber,
                  dense: true,
                ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              PillBadge(
                '待投递 $pending',
                icon: Icons.schedule_send_rounded,
                color: pending > 0 ? GColors.amber : GColors.muted,
                dense: true,
              ),
              PillBadge(
                '已发送 $sent',
                icon: Icons.task_alt_rounded,
                color: sent > 0 ? GColors.mint : GColors.muted,
                dense: true,
              ),
              PillBadge(
                '失败/死信 $failed',
                icon: Icons.error_outline_rounded,
                color: failed > 0 ? GColors.coral : GColors.muted,
                dense: true,
              ),
              PillBadge(
                'QQ 渠道共 ${qqItems.length} 条',
                icon: Icons.inbox_rounded,
                color: GColors.sky,
                dense: true,
              ),
              if (!outboxOk)
                const PillBadge(
                  'Outbox 读取异常',
                  icon: Icons.sync_problem_rounded,
                  color: GColors.coral,
                  dense: true,
                ),
            ],
          ),
          const SizedBox(height: 8),
          if (sorted.isEmpty)
            const EmptyStateView(
              icon: Icons.outbox_rounded,
              title: '暂无 QQ 投递任务',
              hint:
                  'QQ 渠道（channel=qq）的回复与主动消息会先进入 Outbox 待投递；外部 QQ 消息则先落在手机收件箱。',
              accent: GColors.amber,
            )
          else
            Column(
              children: [
                for (final it in sorted.take(4))
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: _OutboxTile(item: it),
                  ),
              ],
            ),
          if (hasPhoneQq) ...[
            const SizedBox(height: 6),
            Container(height: 1, color: Colors.white.withValues(alpha: 0.07)),
            const SizedBox(height: 12),
            Row(
              children: [
                const Icon(
                  Icons.phone_android_rounded,
                  size: 15,
                  color: GColors.sky,
                ),
                const SizedBox(width: 6),
                const Text(
                  '手机内 QQ 应用',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: GColors.text,
                  ),
                ),
                const SizedBox(width: 6),
                const PillBadge(
                  '模拟运行 · 非真实 QQ',
                  icon: Icons.science_rounded,
                  color: GColors.sky,
                  dense: true,
                ),
                const Spacer(),
                if (asStr(phoneQq['self_id']).isNotEmpty)
                  Text(
                    'self_id ${asStr(phoneQq['self_id'])}',
                    style: const TextStyle(
                      fontSize: 10.3,
                      color: GColors.muted,
                      fontFamily: 'Consolas',
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            _infoGrid([
              _InfoSpec(
                icon: Icons.chat_bubble_rounded,
                label: '会话数',
                value: '${asInt(phoneQq['chat_count'])}',
                color: GColors.sky,
              ),
              _InfoSpec(
                icon: Icons.mark_email_unread_rounded,
                label: '未读消息',
                value: '${asInt(phoneQq['unread_total'])}',
                color: asInt(phoneQq['unread_total']) > 0
                    ? GColors.amber
                    : GColors.muted,
              ),
              _InfoSpec(
                icon: Icons.alternate_email_rounded,
                label: '@我',
                value: '${asInt(phoneQq['at_me_total'])}',
                color: asInt(phoneQq['at_me_total']) > 0
                    ? GColors.coral
                    : GColors.muted,
              ),
              _InfoSpec(
                icon: Icons.call_received_rounded,
                label: '已收消息',
                value: '${asInt(phoneStats['received_messages'])}',
                color: GColors.sky,
              ),
              _InfoSpec(
                icon: Icons.forward_to_inbox_rounded,
                label: '已转发 Hub',
                value: '${asInt(phoneStats['forwarded_to_hub'])}',
                color: GColors.mint,
              ),
              _InfoSpec(
                icon: Icons.send_rounded,
                label: '已发 Outbox',
                value: '${asInt(phoneStats['sent_via_outbox'])}',
                color: GColors.amber,
              ),
            ]),
            if (asInt(phoneStats['deliver_failed']) > 0) ...[
              const SizedBox(height: 6),
              Text(
                '手机 QQ 投递失败 ${asInt(phoneStats['deliver_failed'])} 次；可查看桥接日志与 Outbox 状态。',
                style: const TextStyle(
                  fontSize: 10.8,
                  color: GColors.coral,
                  height: 1.45,
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ layout helpers
  Widget _infoGrid(List<_InfoSpec> items) {
    return LayoutBuilder(
      builder: (context, c) {
        final cols = c.maxWidth >= 360 ? 3 : 2;
        final tileW = (c.maxWidth - 8 * (cols - 1)) / cols;
        return Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final it in items)
              SizedBox(
                width: tileW,
                child: _InfoTile(spec: it),
              ),
          ],
        );
      },
    );
  }

  Widget _progressBar(double? value, Color color) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(5),
      child: LinearProgressIndicator(
        value: value,
        minHeight: 6,
        backgroundColor: Colors.white.withValues(alpha: 0.08),
        valueColor: AlwaysStoppedAnimation<Color>(color),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Widgets
// ---------------------------------------------------------------------------

class _PulseDot extends StatefulWidget {
  final Color color;

  const _PulseDot({required this.color});

  @override
  State<_PulseDot> createState() => _PulseDotState();
}

class _PulseDotState extends State<_PulseDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c;

  @override
  void initState() {
    super.initState();
    _c = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) {
        final t = Curves.easeInOut.transform(_c.value);
        return SizedBox(
          width: 16,
          height: 16,
          child: Center(
            child: Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: widget.color,
                boxShadow: [
                  BoxShadow(
                    color: widget.color.withValues(alpha: 0.35 + t * 0.45),
                    blurRadius: 5 + t * 7,
                    spreadRadius: 1 + t * 2,
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _IconAction extends StatefulWidget {
  final IconData icon;
  final String tooltip;
  final Color accent;
  final VoidCallback? onTap;
  final bool loading;

  const _IconAction({
    super.key,
    required this.icon,
    required this.tooltip,
    this.accent = GColors.cyan,
    this.onTap,
    this.loading = false,
  });

  @override
  State<_IconAction> createState() => _IconActionState();
}

class _IconActionState extends State<_IconAction> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null && !widget.loading;
    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? widget.onTap : null,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: _hover && enabled
                  ? widget.accent.withValues(alpha: 0.16)
                  : Colors.white.withValues(alpha: 0.05),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: enabled
                    ? widget.accent.withValues(alpha: _hover ? 0.6 : 0.28)
                    : Colors.white.withValues(alpha: 0.08),
              ),
            ),
            child: widget.loading
                ? Center(
                    child: SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: widget.accent,
                      ),
                    ),
                  )
                : Icon(
                    widget.icon,
                    size: 18,
                    color: enabled ? widget.accent : GColors.muted,
                  ),
          ),
        ),
      ),
    );
  }
}

class _SoftButton extends StatefulWidget {
  final String label;
  final IconData? icon;
  final VoidCallback? onPressed;
  final Color accent;
  final bool loading;
  final String? tooltip;

  const _SoftButton({
    super.key,
    required this.label,
    this.icon,
    this.onPressed,
    this.accent = GColors.sky,
    this.loading = false,
    this.tooltip,
  });

  @override
  State<_SoftButton> createState() => _SoftButtonState();
}

class _SoftButtonState extends State<_SoftButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null && !widget.loading;
    final accent = widget.accent;
    final fg = enabled ? GColors.text : GColors.muted;
    final Widget button = MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          color: enabled
              ? Colors.white.withValues(alpha: _hover ? 0.1 : 0.055)
              : Colors.white.withValues(alpha: 0.028),
          border: Border.all(
            color: enabled
                ? accent.withValues(alpha: _hover ? 0.82 : 0.36)
                : Colors.white.withValues(alpha: 0.09),
          ),
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: enabled ? widget.onPressed : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.loading)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: SizedBox(
                        width: 13,
                        height: 13,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: accent,
                        ),
                      ),
                    )
                  else if (widget.icon != null) ...[
                    Icon(
                      widget.icon,
                      size: 15,
                      color: enabled ? accent : GColors.muted,
                    ),
                    const SizedBox(width: 6),
                  ],
                  Text(
                    widget.label,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: fg,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    if (widget.tooltip == null || widget.tooltip!.isEmpty) return button;
    return Tooltip(message: widget.tooltip!, child: button);
  }
}

class _VersionCompare extends StatelessWidget {
  final String leftLabel;
  final String leftValue;
  final String leftSub;
  final String rightLabel;
  final String rightValue;
  final String rightSub;
  final Color accent;
  final bool highlight;

  const _VersionCompare({
    required this.leftLabel,
    required this.leftValue,
    required this.leftSub,
    required this.rightLabel,
    required this.rightValue,
    required this.rightSub,
    required this.accent,
    this.highlight = false,
  });

  @override
  Widget build(BuildContext context) {
    if (kDesktopMinimal) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: _VersionBox(
              label: leftLabel,
              value: leftValue,
              sub: leftSub,
              color: GColors.text,
              accent: GColors.muted,
              borderColor: const Color(0x10FFFFFF),
              background: const Color(0xFF15171B),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Icon(
              highlight ? Icons.arrow_forward_rounded : Icons.sync_alt_rounded,
              size: 16,
              color: highlight ? GColors.accent : GColors.muted,
            ),
          ),
          Expanded(
            child: _VersionBox(
              label: rightLabel,
              value: rightValue,
              sub: rightSub,
              color: highlight ? GColors.accent : GColors.text,
              accent: highlight ? GColors.accent : GColors.muted,
              borderColor: highlight
                  ? GColors.accent.withValues(alpha: 0.24)
                  : const Color(0x10FFFFFF),
              background: const Color(0xFF15171B),
            ),
          ),
        ],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: _VersionBox(
            label: leftLabel,
            value: leftValue,
            sub: leftSub,
            color: GColors.text,
            accent: accent,
            borderColor: Colors.white.withValues(alpha: 0.08),
            background: Colors.white.withValues(alpha: 0.035),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Icon(
            highlight ? Icons.arrow_forward_rounded : Icons.sync_alt_rounded,
            size: 17,
            color: highlight ? GColors.amber : GColors.muted,
          ),
        ),
        Expanded(
          child: _VersionBox(
            label: rightLabel,
            value: rightValue,
            sub: rightSub,
            color: highlight ? GColors.amber : GColors.mint,
            accent: highlight ? GColors.amber : GColors.mint,
            borderColor: (highlight ? GColors.amber : accent).withValues(
              alpha: highlight ? 0.4 : 0.2,
            ),
            background: (highlight ? GColors.amber : accent).withValues(
              alpha: highlight ? 0.085 : 0.05,
            ),
          ),
        ),
      ],
    );
  }
}

class _VersionBox extends StatelessWidget {
  final String label;
  final String value;
  final String sub;
  final Color color;
  final Color accent;
  final Color borderColor;
  final Color background;

  const _VersionBox({
    required this.label,
    required this.value,
    required this.sub,
    required this.color,
    required this.accent,
    required this.borderColor,
    required this.background,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: accent,
                ),
              ),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: accent,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 23,
              fontWeight: FontWeight.w800,
              color: color,
              height: 1.1,
              letterSpacing: 0.2,
            ),
          ),
          if (sub.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              sub,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 10.3, color: GColors.muted),
            ),
          ],
        ],
      ),
    );
  }
}

class _InfoTile extends StatelessWidget {
  final _InfoSpec spec;

  const _InfoTile({required this.spec});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(9, 8, 9, 8),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.032),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: Colors.white.withValues(alpha: 0.06)),
      ),
      child: Row(
        children: [
          Container(
            width: 26,
            height: 26,
            decoration: BoxDecoration(
              color: spec.color.withValues(alpha: 0.13),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: spec.color.withValues(alpha: 0.28)),
            ),
            child: Icon(spec.icon, size: 13, color: spec.color),
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  spec.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 9.8, color: GColors.muted),
                ),
                const SizedBox(height: 1),
                Text(
                  spec.value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: spec.color == GColors.muted
                        ? GColors.textSoft
                        : spec.color,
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

class _InfoSpec {
  final IconData icon;
  final String label;
  final String value;
  final Color color;

  const _InfoSpec({
    required this.icon,
    required this.label,
    required this.value,
    required this.color,
  });
}

class _InfoRow extends StatelessWidget {
  final String label;
  final String value;
  final IconData? icon;
  final bool mono;
  final Color? valueColor;

  const _InfoRow({
    required this.label,
    required this.value,
    this.icon,
    this.mono = false,
    this.valueColor,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 90,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (icon != null) ...[
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(icon, size: 12.5, color: GColors.muted),
                ),
                const SizedBox(width: 5),
              ],
              Expanded(
                child: Text(
                  label,
                  style: const TextStyle(
                    fontSize: 11,
                    color: GColors.muted,
                    height: 1.45,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 4),
        Expanded(
          child: Text(
            value,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.6,
              color: valueColor ?? GColors.textSoft,
              height: 1.45,
              fontFamily: mono ? 'Consolas' : null,
            ),
          ),
        ),
      ],
    );
  }
}

class _PidChip extends StatelessWidget {
  final int pid;
  final Color color;
  final String? label;

  const _PidChip({
    required this.pid,
    required this.color,
    this.label,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: color.withValues(alpha: 0.22)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label ?? 'PID $pid',
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w700,
              color: color,
              fontFamily: 'Consolas',
              height: 1.25,
            ),
          ),
        ],
      ),
    );
  }
}

class _OutboxTile extends StatelessWidget {
  final Map<String, dynamic> item;

  const _OutboxTile({required this.item});

  @override
  Widget build(BuildContext context) {
    final target = asMap(item['target']);
    final status = asStr(item['status'], 'pending');
    final color = switch (status) {
      'pending' => GColors.amber,
      'sent' => GColors.mint,
      'failed' || 'dead' => GColors.coral,
      _ => GColors.muted,
    };
    final label = switch (status) {
      'pending' => '待投递',
      'sent' => '已发送',
      'failed' => '发送失败',
      'dead' => '死信',
      _ => status,
    };
    final to = asStr(
      target['to'],
      asStr(
        target['sender'],
        asStr(target['chat_key'], asStr(target['group_id'], '')),
      ),
    );
    final kind = asStr(item['kind'], 'reply');
    final err = asStr(item['error']);
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 9),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.045),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.2)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.send_rounded, size: 13, color: color),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'to ${to.isEmpty ? '—' : to}${kind.isNotEmpty ? ' · $kind' : ''}${asStr(item['id']).isNotEmpty ? ' · ${asStr(item['id'])}' : ''}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 10.8,
                    color: GColors.textSoft,
                    fontWeight: FontWeight.w600,
                    fontFamily: 'Consolas',
                  ),
                ),
              ),
              const SizedBox(width: 6),
              PillBadge(label, color: color, dense: true),
            ],
          ),
          const SizedBox(height: 5),
          Text(
            asStr(item['content'], '（空内容）'),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 12,
              color: GColors.textSoft,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              Icon(
                Icons.schedule_rounded,
                size: 10.5,
                color: GColors.muted.withValues(alpha: 0.85),
              ),
              const SizedBox(width: 4),
              Text(
                _fmtWhen(item['created_at']),
                style: const TextStyle(fontSize: 10, color: GColors.muted),
              ),
              const SizedBox(width: 8),
              if (asInt(item['retry_count']) > 0)
                Text(
                  '重试 ${asInt(item['retry_count'])} 次',
                  style: const TextStyle(fontSize: 10, color: GColors.amber),
                ),
            ],
          ),
          if (err.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              '错误：$err',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 10.5,
                color: GColors.coral,
                height: 1.4,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Pure helpers
// ---------------------------------------------------------------------------

Future<Map<String, dynamic>> _soft(Future<Map<String, dynamic>> future) async {
  try {
    return await future;
  } catch (_) {
    return const <String, dynamic>{};
  }
}

String _errText(Object e) {
  final s = e.toString();
  return s.startsWith('Exception: ') ? s.substring(11) : s;
}

String _isoErrText(Object e) {
  if (e is ApiException) {
    if (e.status == 404 ||
        e.status == 405 ||
        e.code == 'http_404' ||
        e.code == 'not_found') {
      return '专属 QQ 后端未就绪/旧版桥（GET /qq/isolated/status 不可用）';
    }
    return e.message.isNotEmpty ? e.message : 'HTTP ${e.status}';
  }
  return _errText(e);
}

String _isoErrFromRes(Map<String, dynamic> res) {
  final code = asStr(res['code']);
  if (code == 'not_found' ||
      code == 'http_404' ||
      code == 'unknown_route' ||
      code == 'unknown_proxy_target') {
    return '专属 QQ 后端未就绪/旧版桥（GET /qq/isolated/status 不可用）';
  }
  return _resError(res, '专属 QQ 后端未就绪/旧版桥');
}

String _resError(Map<String, dynamic> res, String fallback) {
  final err = asStr(res['error']);
  final msg = asStr(res['message']);
  final code = asStr(res['code']);
  final qq = asMap(res['qq']);
  final ner = asMap(res['neronet']);
  final sub = asStr(qq['error']).isNotEmpty
      ? asStr(qq['error'])
      : asStr(ner['error']);
  final base = [
    err,
    msg,
    sub,
  ].firstWhere((s) => s.isNotEmpty, orElse: () => fallback);
  return code.isNotEmpty && !base.contains(code) ? '$base（$code）' : base;
}

String _bridgeStateLabel(String state) {
  switch (state) {
    case 'stopped':
      return '未桥接';
    case 'starting':
      return '启动中';
    case 'waiting_binding':
      return '等待绑定';
    case 'ready':
      return '已就绪';
    case 'error':
      return '异常';
    case '':
      return '未桥接';
    default:
      return state;
  }
}

String _nerStateLabel(String state) {
  switch (state) {
    case 'idle':
      return '空闲';
    case 'downloading':
      return '下载中';
    case 'verifying':
      return '校验中';
    case 'extracting':
      return '解压中';
    case 'installing':
      return '安装中';
    case 'done':
      return '完成';
    case 'failed':
    case 'error':
      return '失败';
    default:
      return state.isEmpty ? '未知' : state;
  }
}

String _readinessLabel(String key) {
  switch (key) {
    case 'node':
    case 'node_ok':
      return 'Node.js 可用';
    case 'installed':
    case 'neronet':
      return 'NeroNet 已安装';
    case 'bridge':
    case 'bridge_running':
      return '桥进程运行中';
    case 'onebot':
    case 'onebot_configured':
      return 'OneBot 已配置';
    case 'onebot_online':
      return 'OneBot 在线';
    case 'onebot_authenticated':
    case 'authenticated':
      return 'OneBot 认证通过';
    case 'webui':
    case 'webui_reachable':
      return 'WebUI 可达';
    case 'ready':
      return '整体就绪';
    default:
      return key;
  }
}

String _onebotCodeHint(String code, String error) {
  if (code == 'onebot_token_missing') {
    return 'OneBot 访问令牌尚未生成：登录专属 QQ 后桥接会自动预写 OneBot 配置并启动，无需手动配置。';
  }
  if (code == 'account_not_bound') {
    return '专属 QQ 账号尚未绑定；登录专属 QQ 后会自动写入 OneBot 配置并桥接，无需手动操作。';
  }
  if (error.isNotEmpty) {
    return 'OneBot 当前不可用：$error${code.isNotEmpty ? '（$code）' : ''}';
  }
  if (code.isNotEmpty) {
    return 'OneBot 当前不可用（$code）；登录专属 QQ 后会自动桥接，也可查看 NeroNet 桥状态或点击「重新桥接」。';
  }
  return 'OneBot 尚未就绪；登录专属 QQ 后将自动配置并启动桥接，无需手动操作。';
}

Uint8List? _decodeBase64Image(String dataUrl) {
  try {
    final idx = dataUrl.indexOf('base64,');
    final raw = (idx >= 0 ? dataUrl.substring(idx + 7) : dataUrl).trim();
    if (raw.isEmpty) return null;
    final bytes = base64Decode(raw);
    return bytes.isEmpty ? null : bytes;
  } catch (_) {
    return null;
  }
}

List<int> _pidList(dynamic raw) {
  if (raw is! List) return const [];
  final out = <int>[];
  for (final v in raw) {
    final pid = asInt(v);
    if (pid > 0 && !out.contains(pid)) out.add(pid);
  }
  return out;
}

String _two(int n) => n.toString().padLeft(2, '0');

String _fmtWhen(dynamic v) {
  if (v == null) return '—';
  DateTime? dt;
  if (v is num) {
    final n = v.toDouble();
    if (n <= 0) return '—';
    dt = DateTime.fromMillisecondsSinceEpoch(
      n > 1e12 ? n.round() : (n * 1000).round(),
    );
  } else if (v is String) {
    if (v.trim().isEmpty) return '—';
    dt = DateTime.tryParse(v.trim());
  }
  if (dt == null) return v.toString();
  final l = dt.toLocal();
  final now = DateTime.now();
  final hm = '${_two(l.hour)}:${_two(l.minute)}';
  if (l.year == now.year && l.month == now.month && l.day == now.day) return hm;
  return '${_two(l.month)}-${_two(l.day)} $hm';
}

String _fileName(String path) {
  final norm = path.replaceAll('\\', '/');
  final idx = norm.lastIndexOf('/');
  return idx >= 0 && idx < norm.length - 1 ? norm.substring(idx + 1) : norm;
}

