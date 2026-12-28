import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/dialogs.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';
import 'package:galaxy_ui/ui/features/qq/qq_inject_dialog.dart';
import 'package:material_ui/material_ui.dart';

/// QQ Bridge view: read-only official QQ / NeroNet / OneBot status, QR login
/// preview (captured login-window pixels only) and human-gated bridge controls.
///
/// Safety invariants kept by this UI:
///  • no token is ever displayed or echoed;
///  • QQ is never launched, closed, restarted or injected automatically;
///  • `/qq/start` is sent as safe standby with `confirm_inject: false` unless the
///    operator completes the three-step dialog (ack + target PID + `INJECT`);
///  • `/qq/stop` only targets bridge-owned processes.
class QqBridgeView extends StatefulWidget {
  const QqBridgeView({super.key});

  @override
  State<QqBridgeView> createState() => _QqBridgeViewState();
}

class _QqBridgeViewState extends State<QqBridgeView> {
  Timer? _pollTimer;
  Timer? _qrTimer;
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
  String? _onebotResult;

  // Cached QQ installer packages (GET /qq/installers) + per-row install state.
  Map<String, dynamic> _installers = const {};
  bool? _installersExpanded;
  String? _installingId;
  String? _lastInstalledInstallerId;
  Map<String, dynamic> _recentInstall = const {};

  // QR login preview state (read-only window capture).
  Map<String, dynamic>? _qr;
  bool _qrLoading = true;
  bool _qrInFlight = false;
  String? _qrError;
  int? _qrHwnd;
  Uint8List? _qrBytes;
  DateTime? _qrAt;

  @override
  void initState() {
    super.initState();
    _pollTimer = Timer.periodic(const Duration(seconds: 4), (_) => _poll());
    _qrTimer = Timer.periodic(const Duration(seconds: 3), (_) => _refreshQr());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _lastTick = AppScope.of(context, listen: false).refreshTick;
      _load();
      _refreshQr();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.of(context);
    if (_lastTick != app.refreshTick) {
      _lastTick = app.refreshTick;
      if (_status.isNotEmpty || _error != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _load(silent: true);
        });
      }
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _qrTimer?.cancel();
    super.dispose();
  }

  // ------------------------------------------------------------------ derived
  Map<String, dynamic> get _qq => asMap(_status['qq']);
  Map<String, dynamic> get _ner => asMap(_status['neronet']);
  Map<String, dynamic> get _onebot => asMap(_status['onebot']);
  Map<String, dynamic> get _probe => asMap(_onebot['probe']);
  Map<String, dynamic> get _qqHttp => asMap(_ner['onebot_http']);
  Map<String, dynamic> get _forward => asMap(_status['forward']);

  List<int> get _qqPids => _pidList(_qq['qq_pids']);
  List<Map<String, dynamic>> get _owned => asMapList(_ner['owned_processes']);
  List<Map<String, dynamic>> get _ownedAlive => [
    for (final o in _owned)
      if (asBool(o['alive']) && asBool(o['verified'])) o,
  ];
  List<int> get _ownedPids => _pidList([for (final o in _ownedAlive) o['pid']]);
  bool get _qqInstalled => asBool(_qq['installed']);
  bool get _qqRunning => asBool(_qq['running']) || _qqPids.isNotEmpty;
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
  int get _adminSuggestion => asInt(_phoneQq['admin_pid_suggestion']);
  List<Map<String, dynamic>> get _qqProcesses =>
      asMapList(_phoneQq['qq_processes']);

  List<Map<String, dynamic>> get _installerRows =>
      asMapList(_installers['installers']);
  bool get _installerRunning =>
      _qqRunning || asBool(_installers['running']);
  String get _currentInstallerId => asStr(_installers['current_installer_id']);
  bool get _installersExpandedNow =>
      _installersExpanded ?? _installerRows.isNotEmpty;

  /// Most recent install info: local result immediately after an install, otherwise
  /// the status endpoint's `last_install` summary (the "最近安装" row).
  Map<String, dynamic> get _lastInstallInfo {
    final statusInstall = asMap(_qq['last_install']);
    final local = _recentInstall;
    if (local.isEmpty) return statusInstall;
    if (statusInstall.isEmpty) return local;
    return asInt(local['finished_at']) >= asInt(statusInstall['finished_at'])
        ? local
        : statusInstall;
  }

  void _applyInstallers(Map<String, dynamic> res) {
    if (res.isEmpty) return;
    if (!asBool(res['ok']) && res['installers'] is! List) return;
    _installers = res;
  }

  // ------------------------------------------------------------------ data
  Future<void> _load({bool silent = false, bool manual = false}) async {
    if (_refreshing) return;
    final app = AppScope.of(context, listen: false);
    if (mounted) {
      setState(() {
        _refreshing = true;
        if (_status.isEmpty) _loading = true;
      });
    }
    try {
      final res = await Future.wait([
        app.repo.fetchQqBridgeStatus(),
        _soft(app.repo.fetchPhoneQqStatus()),
        _soft(app.repo.fetchOutbox()),
        _soft(app.repo.fetchQqInstallers()),
      ]);
      if (!mounted) return;
      setState(() {
        _status = res[0];
        if (res[1].isNotEmpty) _phoneQq = res[1];
        if (res[2].isNotEmpty) _outbox = res[2];
        _applyInstallers(res[3]);
        _loading = false;
        _error = null;
        _syncIssue = null;
        _updatedAt = DateTime.now();
      });
      if (manual) {
        app.toast('QQ 桥接状态已刷新', kind: ToastKind.success);
        _refreshQr(manual: true);
      }
    } catch (e) {
      if (!mounted) return;
      final msg = _errText(e);
      setState(() {
        _loading = false;
        _syncIssue = msg;
        if (_status.isEmpty) _error = msg;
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
      final res = await Future.wait([
        app.repo.fetchQqBridgeStatus(),
        _soft(app.repo.fetchPhoneQqStatus()),
        _soft(app.repo.fetchOutbox()),
        _soft(app.repo.fetchQqInstallers()),
      ]);
      if (!mounted) return;
      setState(() {
        _status = res[0];
        if (res[1].isNotEmpty) _phoneQq = res[1];
        if (res[2].isNotEmpty) _outbox = res[2];
        _applyInstallers(res[3]);
        _updatedAt = DateTime.now();
        _syncIssue = null;
      });
    } catch (_) {
      // Keep the last good snapshot; the 4s poll will retry.
    }
  }

  Future<void> _poll() async {
    if (_polling ||
        _refreshing ||
        _loading ||
        _busy != null ||
        !mounted ||
        _status.isEmpty) {
      return;
    }
    _polling = true;
    final app = AppScope.of(context, listen: false);
    try {
      final res = await Future.wait([
        app.repo.fetchQqBridgeStatus(),
        _soft(app.repo.fetchPhoneQqStatus()),
        _soft(app.repo.fetchOutbox()),
        _soft(app.repo.fetchQqInstallers()),
      ]);
      if (!mounted) return;
      setState(() {
        _status = res[0];
        if (res[1].isNotEmpty) _phoneQq = res[1];
        if (res[2].isNotEmpty) _outbox = res[2];
        _applyInstallers(res[3]);
        _updatedAt = DateTime.now();
        _syncIssue = null;
      });
    } catch (e) {
      if (mounted) setState(() => _syncIssue = _errText(e));
    } finally {
      _polling = false;
    }
  }

  void _scheduleReload([int ms = 1600]) {
    Timer(Duration(milliseconds: ms), () {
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

  // ------------------------------------------------------------------ QR
  Future<void> _refreshQr({
    int? hwnd,
    bool clearHwnd = false,
    bool manual = false,
  }) async {
    if (_qrInFlight) return;
    if (hwnd != null) _qrHwnd = hwnd;
    if (clearHwnd) _qrHwnd = null;
    _qrInFlight = true;
    if (manual && mounted) {
      setState(() {
        _qrLoading = true;
        _qrError = null;
      });
    }
    final app = AppScope.of(context, listen: false);
    Map<String, dynamic>? res;
    String? error;
    try {
      res = await app.repo.fetchQqQr(hwnd: _qrHwnd);
    } catch (e) {
      error = _errText(e);
    }
    _qrInFlight = false;
    if (!mounted) return;
    Uint8List? bytes;
    String? imgErr;
    if (res != null && asBool(res['ok'])) {
      final dataUrl = asStr(
        res['qr_image_data_url'],
        asStr(res['image_data_url'], asStr(res['data_url'])),
      );
      if (dataUrl.isNotEmpty) {
        try {
          final idx = dataUrl.indexOf('base64,');
          bytes = base64Decode(
            (idx >= 0 ? dataUrl.substring(idx + 7) : dataUrl).trim(),
          );
          if (bytes.isEmpty) imgErr = '二维码图像为空';
        } catch (_) {
          imgErr = '二维码图像解码失败';
        }
      } else {
        imgErr = '服务端未返回二维码图像';
      }
    }
    setState(() {
      _qrLoading = false;
      if (res != null) {
        _qr = res;
        _qrBytes = bytes;
        _qrError = imgErr;
      } else {
        _qrError = error ?? '二维码检测请求失败';
      }
      _qrAt = DateTime.now();
    });
    if (manual) {
      final okNow = res != null && asBool(res['ok']) && bytes != null;
      if (okNow) {
        app.toast('已捕获 QQ 登录窗口图像，请用手机 QQ 扫码', kind: ToastKind.success);
      } else if (error != null) {
        app.toast('二维码检测失败：$error', kind: ToastKind.error);
      } else if (res != null && !asBool(res['ok'])) {
        app.toast(asStr(res['message'], '未检测到 QQ 登录窗口'), kind: ToastKind.info);
      } else if (imgErr != null) {
        app.toast(imgErr, kind: ToastKind.warning);
      }
    }
  }

  // ------------------------------------------------------------------ QQ actions
  Future<void> _ensure() async {
    await _runAction(
      busyKey: 'ensure',
      label: '检查更新',
      call: (app) => app.repo.qqBridgePost(
        '/ensure',
        body: const {'no_install': true},
        timeout: const Duration(seconds: 180),
      ),
      isOk: (res) => asBool(res['ok']),
      message: (res) {
        if (!asBool(res['ok'])) return '检查更新失败：${_resError(res, '桥接未返回结果')}';
        final qq = asMap(res['qq']);
        final ner = asMap(res['neronet']);
        final parts = <String>[];
        if (qq.isNotEmpty) {
          parts.add('QQ ${_actionLabel(asStr(qq['action']), '已检查')}');
        }
        if (ner.isNotEmpty) {
          parts.add('NeroNet ${_actionLabel(asStr(ner['action']), '已检查')}');
        }
        return '检查更新完成：${parts.isEmpty ? '桥接已同步' : parts.join('，')}（no_install=true，仅检查/预下载校验，未安装）';
      },
    );
  }

  Future<void> _downloadQq() async {
    await _runAction(
      busyKey: 'download',
      label: '下载 QQ 更新',
      call: (app) => app.repo.qqBridgePost(
        '/qq/download',
        body: const {},
        timeout: const Duration(seconds: 180),
      ),
      isOk: (res) => asBool(res['ok']),
      message: (res) {
        if (!asBool(res['ok'])) return '下载失败：${_resError(res, '桥接未返回下载结果')}';
        final ver = asStr(res['version'], asStr(res['selected_version'], ''));
        final src = _srcLabel(
          asStr(res['source'], asStr(res['download_source'], 'official')),
        );
        final bytes = asInt(res['bytes']);
        final size = bytes > 0 ? ' · ${_fmtBytes(bytes)}' : '';
        return 'QQ $ver 安装包已${asBool(res['reused']) ? '复用缓存' : '下载'}并校验$size（来源 $src）${asBool(res['official_download_unavailable']) ? '；官方源不可用，已回退镜像' : ''}';
      },
    );
  }

  Future<void> _installQq() async {
    if (_busy != null) return;
    final confirmed = await showGalaxyConfirm(
      context,
      title: '安装 QQ 更新',
      message: '将尝试静默安装已下载的 QQ 更新包。\n\n• 仅当 QQ 未运行时才会执行安装；检测到 QQ 运行中时安装会暂缓。\n• 本桥不会关闭、结束或重启任何 QQ 进程，也不会自动启动 QQ。\n• 安装完成后可在状态中查看新版本号。',
      confirmLabel: '确认安装',
      icon: Icons.system_update_alt_rounded,
    );
    if (!confirmed || !mounted) return;
    await _runAction(
      busyKey: 'install',
      label: '安装 QQ 更新',
      call: (app) => app.repo.qqBridgePost(
        '/qq/install',
        body: const {},
        timeout: const Duration(seconds: 180),
      ),
      isOk: (res) => asBool(res['ok']),
      kindOf: (res) {
        if (!asBool(res['ok'])) return ToastKind.error;
        if (asBool(res['pending_install']) ||
            asStr(res['action']) == 'pending_install') {
          return ToastKind.warning;
        }
        return ToastKind.success;
      },
      message: (res) {
        final action = asStr(res['action']);
        if (asBool(res['pending_install']) ||
            action == 'pending_install' ||
            asStr(res['reason']) == 'qq_running') {
          return 'QQ 正在运行，安装已暂缓；请先退出 QQ 后重试。';
        }
        if (asBool(res['ok']) && action == 'installed') {
          return '已安装 QQ ${asStr(res['installed_version'], asStr(res['selected_version'], ''))}${asStr(res['warning']).isNotEmpty ? '（${asStr(res['warning'])}）' : ''}';
        }
        if (asBool(res['ok']) && action == 'up_to_date') {
          return asStr(res['message'], '已是最新版本，无需安装');
        }
        if (!asBool(res['ok'])) return '安装失败：${_resError(res, '桥接未返回安装结果')}';
        return asStr(res['message'], '安装请求已完成');
      },
      catchHint: '若 QQ 正在运行，请先退出后重试',
    );
  }

  /// Installs one cached installer package from the list (POST /qq/install with
  /// `installer_id`), with per-row loading and toast feedback.
  Future<void> _installCachedInstaller(Map<String, dynamic> row) async {
    if (_busy != null || _installingId != null) return;
    final id = asStr(row['id'], asStr(row['filename']));
    if (id.isEmpty) return;
    final app = AppScope.of(context, listen: false);
    if (_installerRunning) {
      app.toast('QQ 运行中，请先退出 QQ', kind: ToastKind.warning);
      return;
    }
    final filename = asStr(row['filename'], id);
    final rowVersion = asStr(row['version']);
    setState(() {
      _busy = 'install:$id';
      _installingId = id;
    });
    try {
      final res = await app.repo.installQqInstaller(installerId: id);
      if (!mounted) return;
      // Pending wins even if a backend/fake reports ok:true alongside pending_install.
      if (asBool(res['pending_install']) ||
          asStr(res['code']) == 'pending_install' ||
          asStr(res['action']) == 'pending_install') {
        await _reloadStatus();
        if (!mounted) return;
        app.toast(
          'QQ 正在运行，请先退出 QQ 后再安装',
          kind: ToastKind.warning,
          duration: const Duration(milliseconds: 5600),
        );
      } else if (asBool(res['ok'])) {
        final installedVer = asStr(res['installed_version'], rowVersion);
        final usedFile = asStr(res['filename'], filename);
        setState(() {
          _lastInstalledInstallerId = id;
          _recentInstall = {
            'ok': true,
            'installed_version': installedVer,
            'detected_version': installedVer,
            'exe_filename': usedFile,
            'installer_id': asStr(res['installer_id'], id),
            'used_cached': true,
            'finished_at':
                res['finished_at'] ??
                DateTime.now().millisecondsSinceEpoch / 1000,
          };
        });
        await _reloadStatus();
        if (!mounted) return;
        app.toast(
          '已安装 QQ ${installedVer.isNotEmpty ? installedVer : '安装包'}（$usedFile）',
          kind: ToastKind.success,
          duration: const Duration(milliseconds: 5600),
        );
      } else {
        await _reloadStatus();
        if (!mounted) return;
        final msg = _resError(res, '安装失败');
        app.toast(
          '安装失败：$msg',
          kind: ToastKind.error,
          duration: const Duration(milliseconds: 6200),
        );
      }
    } catch (e) {
      if (!mounted) return;
      app.toast(
        '安装失败：${_errText(e)}',
        kind: ToastKind.error,
        duration: const Duration(milliseconds: 6200),
      );
    } finally {
      if (mounted) {
        setState(() {
          _installingId = null;
          _busy = null;
        });
      }
    }
  }

  // ------------------------------------------------------------------ NeroNet actions
  Future<void> _standbyStart() async {
    await _runAction(
      busyKey: 'standby',
      label: '安全待命启动',
      call: (app) => app.repo.qqBridgePost(
        '/qq/start',
        body: const {'confirm_inject': false},
        timeout: const Duration(seconds: 60),
      ),
      isOk: (res) => asBool(res['ok']),
      message: (res) {
        if (!asBool(res['ok'])) {
          return '安全待命启动失败：${_resError(res, '桥接未返回启动结果')}';
        }
        if (asBool(res['already_running'])) {
          return '本桥已在运行（mode=${asStr(res['mode'], 'owned')} · PID ${res['pid'] ?? '—'}），未重复启动，也未触碰外部进程';
        }
        final mode = asStr(res['mode'], 'standby');
        final admin = res['admin_pid'];
        final modeText = switch (mode) {
          'standby_admin_excluded' => '安全待命，已排除现有 QQ 进程 PID $admin',
          'standby' => '安全待命，未注入任何 QQ 进程',
          'confirmed_bot_pid' => '已确认注入模式',
          _ => mode,
        };
        return '已启动 NeroNet 桥：$modeText · 桥 PID ${res['pid'] ?? '—'} · 未注入任何 QQ';
      },
      after: (res) {
        if (asBool(res['ok']) && !asBool(res['already_running'])) {
          _scheduleReload(1800);
        }
      },
    );
  }

  Future<void> _openInjectDialog() async {
    if (_busy != null) return;
    final pid = await showDialog<int>(
      context: context,
      barrierDismissible: false,
      barrierColor: Colors.black.withValues(alpha: 0.68),
      builder: (_) => QqInjectDialog(
        qqPids: _qqPids,
        qqProcesses: _qqProcesses,
        suggestedPid: _adminSuggestion > 0 ? _adminSuggestion : null,
        ownedPids: _ownedPids,
      ),
    );
    if (pid == null || pid <= 0 || !mounted) return;
    await _doInject(pid);
  }

  /// Sends `{confirm_inject: true, bot_pid}` ONLY after the three-step dialog
  /// returned a validated PID. Never called from anywhere else.
  Future<void> _doInject(int pid) async {
    await _runAction(
      busyKey: 'inject',
      label: '受控注入',
      call: (app) => app.repo.qqBridgePost(
        '/qq/start',
        body: {'confirm_inject': true, 'bot_pid': pid},
        timeout: const Duration(seconds: 60),
      ),
      isOk: (res) => asBool(res['ok']),
      message: (res) {
        if (!asBool(res['ok'])) return '受控注入失败：${_resError(res, '桥接未返回启动结果')}';
        if (asBool(res['already_running'])) {
          return '本桥已在运行（mode=${asStr(res['mode'], 'owned')}），未重复启动；如需切换注入目标请先停止本桥自有进程';
        }
        return '已按显式确认参数启动：注入 PID $pid（mode=${asStr(res['mode'], 'confirmed_bot_pid')}）· 桥 PID ${res['pid'] ?? '—'}；未触碰其他 QQ 进程';
      },
      after: (res) {
        if (asBool(res['ok']) && !asBool(res['already_running'])) {
          _scheduleReload(1800);
        }
      },
      catchHint: '未关闭或重启任何 QQ，可查看桥接状态后重试',
    );
  }

  Future<void> _stopBridge() async {
    if (_busy != null) return;
    final confirmed = await showGalaxyConfirm(
      context,
      title: '停止本桥自有进程',
      message: '将停止本桥启动的 NeroNet 后台进程（owned_processes）。\n\n• 仅停止本桥自有的进程\n• 不会关闭、结束或重启任何 QQ 进程\n• 不会触碰外部或手动启动的 NeroNet 实例',
      confirmLabel: '停止本桥',
      danger: true,
      icon: Icons.stop_circle_rounded,
    );
    if (!confirmed || !mounted) return;
    await _runAction(
      busyKey: 'stop',
      label: '停止桥接',
      call: (app) => app.repo.qqBridgePost(
        '/qq/stop',
        body: const {},
        timeout: const Duration(seconds: 30),
      ),
      isOk: (res) => asBool(res['ok']),
      message: (res) {
        if (!asBool(res['ok'])) return '停止桥接失败：${_resError(res, '桥接未返回停止结果')}';
        final stopped = (res['stopped'] as List?)?.length ?? 0;
        final failed = (res['failed'] as List?)?.length ?? 0;
        if (stopped == 0 && failed == 0) {
          return '没有需要停止的本桥自有进程（未触碰任何 QQ 或外部 NeroNet）';
        }
        if (failed > 0) return '已停止 $stopped 个本桥自有进程，$failed 个未能停止（未触碰任何 QQ）';
        return '已停止 $stopped 个本桥自有进程（仅 owned_processes，未触碰任何 QQ）';
      },
      after: (res) => _scheduleReload(900),
    );
  }

  Future<void> _updateNeronet() async {
    if (_busy != null) return;
    final confirmed = await showGalaxyConfirm(
      context,
      title: '更新 NeroNet',
      message: '将后台下载并校验 NeroNet 最新版本（保留现有 data 与配置）。\n\n• 仅更新 NeroNet 桥程序，不会关闭或重启任何 QQ\n• 更新进度会在卡片内实时显示，完成后自动刷新\n• 如桥正在运行，更新后可能需要手动停止并重新启动本桥',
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

  Future<void> _configureOnebot() async {
    if (_busy != null) return;
    final confirmed = await showGalaxyConfirm(
      context,
      title: '配置 OneBot 接入',
      message: '将为已绑定的 QQ 账号写入 OneBot HTTP 服务与事件回传配置（端口来自桥接配置，默认 13010 / 13011）。\n\n• 访问令牌只写入私有配置文件，本页不会显示或回显\n• 不会重启正在运行的桥（restart: false）；如桥已运行，请在停止后重新启动使其生效\n• 不会修改、关闭或重启你的 QQ',
      confirmLabel: '写入配置',
      icon: Icons.tune_rounded,
    );
    if (!confirmed || !mounted) return;
    await _runAction(
      busyKey: 'configure',
      label: '配置 OneBot',
      call: (app) => app.repo.qqBridgePost(
        '/qq/configure',
        body: const {'restart': false},
        timeout: const Duration(seconds: 30),
      ),
      isOk: (res) => asBool(res['ok']),
      kindOf: (res) =>
          asBool(res['ok']) ? ToastKind.success : ToastKind.warning,
      message: (res) {
        if (asBool(res['ok'])) {
          return asStr(res['message'], 'OneBot 配置已写入（令牌仅保存在私有文件，不回显）');
        }
        return _resError(res, 'OneBot 配置未写入');
      },
    );
  }

  Future<void> _callOnebot() async {
    await _runAction(
      busyKey: 'onebot_test',
      label: 'OneBot 只读探测',
      call: (app) => app.repo.qqBridgePost(
        '/onebot/call',
        body: const {'action': 'get_status', 'params': <String, dynamic>{}},
        timeout: const Duration(seconds: 15),
      ),
      isOk: (res) => asBool(res['ok']),
      message: (res) {
        final data = res['data'];
        String txt;
        try {
          txt = _clip(jsonEncode(data ?? res), 900);
        } catch (_) {
          txt = _clip(res.toString(), 900);
        }
        _onebotResult = txt;
        if (asBool(res['ok'])) return 'OneBot 只读探测成功（get_status）';
        return 'OneBot 探测失败：${_resError(res, 'OneBot 未响应')}';
      },
    );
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
    if (_loading && _status.isEmpty) {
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
    if (_status.isEmpty) {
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
    return SingleChildScrollView(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= 1100;
          final left = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Entrance(delayMs: 80, child: _buildQqCard()),
              const SizedBox(height: 14),
              Entrance(delayMs: 200, child: _buildQrCard()),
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
              _buildHeader(online: _syncIssue == null),
              const SizedBox(height: 12),
              if (_syncIssue != null) ...[
                _buildSyncNotice(),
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
    if (kDesktopMinimal) {
      return MinimalPageHeader(
        title: 'QQ 桥接',
        subtitle: '官方 QQ / NeroNet · 安装包、安全待命与受控注入',
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(online ? '每 4 秒同步' : '同步中断',
                    style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: online ? GColors.textSoft : GColors.amber)),
                const SizedBox(height: 1),
                Text(_updatedAt == null ? '尚未同步' : '更新 ${_fmtWhen(_updatedAt!.toIso8601String())}',
                    style: const TextStyle(fontSize: 10.2, color: GColors.muted)),
              ],
            ),
            const SizedBox(width: 8),
            MinimalIconButton(
              key: const Key('qq_refresh_btn'),
              icon: Icons.refresh_rounded,
              tooltip: '刷新 QQ 桥接状态（GET /status 等）',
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
                GColors.sky.withValues(alpha: 0.26),
                GColors.amber.withValues(alpha: 0.1),
              ],
            ),
            border: Border.all(color: GColors.sky.withValues(alpha: 0.42)),
            boxShadow: [
              BoxShadow(
                color: GColors.sky.withValues(alpha: 0.2),
                blurRadius: 18,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: const Icon(Icons.forum_rounded, color: GColors.sky, size: 22),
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
                      color: GColors.amber.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: GColors.amber.withValues(alpha: 0.32),
                      ),
                    ),
                    child: const Text(
                      'SAFE BRIDGE',
                      style: TextStyle(
                        fontSize: 8.5,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 1.2,
                        color: GColors.amber,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              const Text(
                '本地桥接 · 安装包、待命与受控注入',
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
              online ? '每 4 秒同步' : '同步中断',
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: online ? GColors.textSoft : GColors.amber,
              ),
            ),
            const SizedBox(height: 1),
            Text(
              _updatedAt == null
                  ? '尚未同步'
                  : '更新 ${_fmtWhen(_updatedAt!.toIso8601String())}',
              style: const TextStyle(fontSize: 10.5, color: GColors.muted),
            ),
          ],
        ),
        const SizedBox(width: 10),
        _IconAction(
          key: const Key('qq_refresh_btn'),
          icon: Icons.refresh_rounded,
          tooltip: '刷新 QQ 桥接状态（GET /status 等）',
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

  // ------------------------------------------------------------------ hero
  Widget _buildHero() {
    final ok = asBool(_status['ok']);
    final service = asStr(_status['service'], 'galaxy-qq-bridge');
    final version = asStr(_status['version'], '—');
    final pids = _qqPids;
    final adminRequired = asBool(_status['admin_key_required']);
    final tokenRequired = asBool(_status['post_token_required']);
    final qq = _qq;
    final latest = asStr(qq['latest_version']);
    final instVer = asStr(qq['installed_version'], asStr(qq['version'], ''));
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: kDesktopMinimal
          ? BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xFF16181C), Color(0xFF111316)]),
              border: Border.all(color: const Color(0x12FFFFFF)),
              boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.28), blurRadius: 24, offset: const Offset(0, 10))],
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
                  borderRadius: BorderRadius.circular(kDesktopMinimal ? 14 : 15),
                  gradient: kDesktopMinimal
                      ? const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xFF1D2328), Color(0xFF15181C)])
                      : LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [
                            GColors.sky.withValues(alpha: 0.3),
                            GColors.amber.withValues(alpha: 0.12),
                          ],
                        ),
                  border: Border.all(color: GColors.sky.withValues(alpha: kDesktopMinimal ? 0.16 : 0.42)),
                  boxShadow: kDesktopMinimal
                      ? null
                      : [
                          BoxShadow(
                            color: GColors.sky.withValues(alpha: 0.2),
                            blurRadius: 20,
                            offset: const Offset(0, 5),
                          ),
                        ],
                ),
                child: Icon(Icons.shield_rounded, color: kDesktopMinimal ? GColors.accent : GColors.sky, size: 23),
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
                            '桥接运行总览',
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
                      '$service · v$version · 本地桥接服务与运行状态',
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
              _SoftButton(
                key: const Key('qq_ensure_btn'),
                label: _busy == 'ensure' ? '正在检查更新…' : '检查更新',
                icon: Icons.sync_rounded,
                primary: true,
                accent: GColors.sky,
                loading: _busy == 'ensure',
                onPressed: _busy == null ? _ensure : null,
                tooltip: 'POST /ensure · no_install=true：检查 QQ 与 NeroNet 最新版本，必要时预下载并校验安装包，不执行安装',
              ),
            ],
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 7,
            runSpacing: 7,
            children: [
              PillBadge(
                _qqRunning
                    ? 'QQ 运行中 · ${pids.length} 进程'
                    : (_qqInstalled ? 'QQ 已安装 · 未运行' : 'QQ 未安装'),
                icon: Icons.forum_rounded,
                color: _qqRunning
                    ? GColors.amber
                    : (_qqInstalled ? GColors.sky : GColors.coral),
                dense: true,
              ),
              if (_qqInstalled && instVer.isNotEmpty)
                PillBadge(
                  'QQ $instVer${latest.isNotEmpty && instVer != latest ? ' → $latest' : ''}',
                  icon: Icons.sell_rounded,
                  color: asBool(qq['update_available'])
                      ? GColors.amber
                      : GColors.mint,
                  dense: true,
                ),
              PillBadge(
                _bridgeRunning ? 'NeroNet 桥运行中' : 'NeroNet 桥未运行',
                icon: Icons.hub_rounded,
                color: _bridgeRunning ? GColors.mint : GColors.muted,
                dense: true,
              ),
              PillBadge(
                _onebotOnline
                    ? 'OneBot 在线'
                    : (_onebotConfigured ? 'OneBot 已配置 · 离线' : 'OneBot 未配置'),
                icon: Icons.send_rounded,
                color: _onebotOnline
                    ? GColors.mint
                    : (_onebotConfigured ? GColors.amber : GColors.muted),
                dense: true,
              ),
              PillBadge(
                _onebotAuthenticated ? 'OneBot 已认证' : 'OneBot 未认证',
                icon: Icons.lock_rounded,
                color: _onebotAuthenticated ? GColors.mint : GColors.muted,
                dense: true,
              ),
              PillBadge(
                adminRequired || tokenRequired
                    ? '管理密钥 / 回传令牌已启用'
                    : '回环访问 · 免管理密钥',
                icon: Icons.security_rounded,
                color: adminRequired || tokenRequired
                    ? GColors.violet
                    : GColors.sky,
                dense: true,
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 7,
            runSpacing: 7,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              PillBadge(
                '检查更新 → 预下载校验（不安装）',
                icon: Icons.download_for_offline_rounded,
                color: GColors.sky,
                dense: true,
              ),
              PillBadge(
                '安装仅限 QQ 未运行',
                icon: Icons.system_update_alt_rounded,
                color: GColors.mint,
                dense: true,
              ),
              PillBadge(
                '启动桥不启动 QQ',
                icon: Icons.power_settings_new_rounded,
                color: GColors.amber,
                dense: true,
              ),
              PillBadge(
                'Windows 官方 QQ 需自行扫码',
                icon: Icons.qr_code_2_rounded,
                color: GColors.violet,
                dense: true,
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ official QQ card
  Widget _buildQqCard() {
    final qq = _qq;
    final installed = asBool(qq['installed']);
    final version = asStr(qq['installed_version'], asStr(qq['version'], ''));
    final rawVer = asStr(qq['raw_version']);
    final latest = asStr(qq['latest_version']);
    final latestDate = asStr(qq['latest_update_date']);
    final latestErr = asStr(qq['latest_error']);
    final updateAvail = asBool(qq['update_available']);
    final path = asStr(qq['path']);
    final running = _qqRunning;
    final pids = _qqPids;
    final dl = asMap(qq['download']);
    final lastInstall = _lastInstallInfo;
    final installingBusy =
        _busy == 'install' || (_busy?.startsWith('install:') ?? false);
    final dlOk = asBool(dl['ok']);
    final dlVer = asStr(dl['version'], asStr(dl['selected_version'], ''));
    final dlSource = asStr(dl['source'], asStr(dl['download_source'], ''));
    final dlBytes = asInt(dl['bytes']);
    final dlErr = asStr(dl['error'], asStr(dl['code'], ''));
    final dlWarn = asStr(dl['warning']);
    final dlAuth = asMap(dl['authenticode']);
    final latestStale = asBool(qq['latest_stale']);
    final officialUnavailable = asBool(qq['official_download_unavailable']);
    final selectedVer = asStr(qq['selected_version']);
    final downloadSource = asStr(qq['download_source']);
    final busy = _busy != null;
    final installEnabled =
        !busy &&
        !running &&
        (updateAvail || !installed || (dlOk && dlVer.isNotEmpty));
    final downloadLabel = updateAvail
        ? '下载更新${latest.isNotEmpty ? ' $latest' : ''}'
        : (installed ? '重新下载安装包' : '下载安装包');
    final installLabel = running
        ? '安装更新（QQ 运行中）'
        : (updateAvail
              ? '安装更新${latest.isNotEmpty ? ' $latest' : ''}'
              : (installed ? '重新安装' : '安装 QQ'));

    return FeaturePanel(
      accent: GColors.sky,
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            '官方 QQ',
            subtitle: '安装包与版本状态',
            icon: Icons.forum_rounded,
            accent: GColors.sky,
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
                  running ? '运行中' : '未运行',
                  icon: running
                      ? Icons.fiber_manual_record_rounded
                      : Icons.radio_button_unchecked_rounded,
                  color: running ? GColors.amber : GColors.muted,
                  dense: true,
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          _VersionCompare(
            leftLabel: installed ? '已安装版本' : '安装状态',
            leftValue: installed ? (version.isEmpty ? '未知' : version) : '未安装',
            leftSub: rawVer.isNotEmpty && rawVer != version
                ? '原始版本 $rawVer'
                : (installed ? '${qq['source'] ?? 'detect'}' : '未检测到 QQ.exe'),
            rightLabel: updateAvail ? '最新版本 · 可更新' : '最新版本',
            rightValue: latest.isNotEmpty ? latest : '—',
            rightSub: latestDate.isNotEmpty
                ? '发布日期 $latestDate'
                : (latestErr.isNotEmpty ? '版本信息获取失败' : ''),
            accent: GColors.sky,
            highlight: updateAvail,
          ),
          if (latestErr.isNotEmpty ||
              latestStale ||
              officialUnavailable ||
              selectedVer.isNotEmpty ||
              downloadSource.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                if (latestErr.isNotEmpty)
                  PillBadge(
                    '最新版本查询失败：$latestErr',
                    icon: Icons.error_outline_rounded,
                    color: GColors.coral,
                    dense: true,
                  ),
                if (latestStale)
                  const PillBadge(
                    '版本信息来自缓存',
                    icon: Icons.history_rounded,
                    color: GColors.amber,
                    dense: true,
                  ),
                if (officialUnavailable)
                  const PillBadge(
                    '官方下载不可用 · 可能回退镜像',
                    icon: Icons.cloud_off_rounded,
                    color: GColors.amber,
                    dense: true,
                  ),
                if (downloadSource.isNotEmpty)
                  PillBadge(
                    '已选下载源 ${_srcLabel(downloadSource)}',
                    icon: Icons.cloud_download_rounded,
                    color: GColors.sky,
                    dense: true,
                  ),
                if (selectedVer.isNotEmpty)
                  PillBadge(
                    '已选版本 $selectedVer',
                    icon: Icons.sell_rounded,
                    color: GColors.sky,
                    dense: true,
                  ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          _InfoRow(
            label: '安装路径',
            value: path.isEmpty ? '未检测到（可在桥接配置 qq_path 指定）' : path,
            icon: Icons.folder_open_rounded,
          ),
          const SizedBox(height: 7),
          _InfoRow(
            label: '下载状态',
            value: dl.isEmpty
                ? '尚未下载安装包'
                : (dlOk
                      ? '已下载${dlVer.isNotEmpty ? ' QQ $dlVer' : ''}${dlBytes > 0 ? ' · ${_fmtBytes(dlBytes)}' : ''}${dlSource.isNotEmpty ? ' · ${_srcLabel(dlSource)}' : ''}'
                      : '上次下载失败${dlErr.isNotEmpty ? '：$dlErr' : ''}'),
            icon: Icons.download_rounded,
            valueColor: dlOk
                ? GColors.mint
                : (dl.isEmpty ? GColors.muted : GColors.coral),
          ),
          const SizedBox(height: 7),
          _InfoRow(
            label: '最近安装',
            value: lastInstall.isEmpty
                ? '本次桥接运行期间尚未安装'
                : (asBool(lastInstall['ok'])
                      ? '成功${asStr(lastInstall['detected_version'], asStr(lastInstall['installed_version'], '')).isNotEmpty ? ' → ${asStr(lastInstall['detected_version'], asStr(lastInstall['installed_version'], ''))}' : ''}${asStr(lastInstall['finished_at']).isNotEmpty ? ' · ${_fmtWhen(lastInstall['finished_at'])}' : ''}'
                      : '失败：${asStr(lastInstall['error'], asStr(lastInstall['code'], '未知原因'))}'),
            icon: Icons.install_desktop_rounded,
            valueColor: lastInstall.isEmpty
                ? GColors.muted
                : (asBool(lastInstall['ok']) ? GColors.mint : GColors.coral),
          ),
          if (running) ...[
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(11, 9, 11, 10),
              decoration: BoxDecoration(
                color: GColors.amber.withValues(alpha: 0.075),
                borderRadius: BorderRadius.circular(13),
                border: Border.all(color: GColors.amber.withValues(alpha: 0.3)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(
                        Icons.fiber_manual_record_rounded,
                        size: 11,
                        color: GColors.amber,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          'QQ 运行中 · ${pids.length} 个进程',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: GColors.amber,
                            height: 1.45,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 5,
                    runSpacing: 5,
                    children: [
                      for (final pid in pids.take(12))
                        _PidChip(
                          pid: pid,
                          color: GColors.amber,
                          highlight: pid == _adminSuggestion,
                        ),
                    ],
                  ),
                  if (pids.length > 12) ...[
                    const SizedBox(height: 4),
                    Text(
                      '另有 ${pids.length - 12} 个进程未展开',
                      style: const TextStyle(
                        fontSize: 10.3,
                        color: GColors.muted,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
          if (_busy == 'download' ||
              _busy == 'ensure' ||
              (installingBusy && !running)) ...[
            const SizedBox(height: 12),
            Container(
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
                          _busy == 'ensure'
                              ? '正在检查版本并预下载 QQ 安装包…'
                              : (installingBusy
                                    ? '正在静默安装 QQ…'
                                    : '正在下载 QQ 安装包并校验…'),
                          style: const TextStyle(
                            fontSize: 12.2,
                            fontWeight: FontWeight.w700,
                            color: GColors.text,
                          ),
                        ),
                      ),
                      const PillBadge(
                        '进行中',
                        icon: Icons.sync_rounded,
                        color: GColors.sky,
                        dense: true,
                      ),
                    ],
                  ),
                  const SizedBox(height: 9),
                  _progressBar(null, GColors.sky),
                  const SizedBox(height: 7),
                  const Text(
                    '页面每 4 秒自动刷新状态，完成后更新。',
                    style: TextStyle(
                      fontSize: 10.6,
                      color: GColors.muted,
                      height: 1.45,
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (dl.isNotEmpty) ...[
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(11, 9, 11, 10),
              decoration: BoxDecoration(
                color: (dlOk ? GColors.mint : GColors.coral).withValues(
                  alpha: 0.065,
                ),
                borderRadius: BorderRadius.circular(13),
                border: Border.all(
                  color: (dlOk ? GColors.mint : GColors.coral).withValues(
                    alpha: 0.26,
                  ),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        dlOk
                            ? Icons.download_done_rounded
                            : Icons.error_outline_rounded,
                        size: 15,
                        color: dlOk ? GColors.mint : GColors.coral,
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          dlOk
                              ? '安装包就绪${dlVer.isNotEmpty ? '：QQ $dlVer' : ''}${dlBytes > 0 ? ' · ${_fmtBytes(dlBytes)}' : ''}${dlSource.isNotEmpty ? ' · ${_srcLabel(dlSource)}' : ''}${asBool(dl['reused']) ? ' · 复用缓存' : ''}'
                              : '上次下载失败${dlErr.isNotEmpty ? '：$dlErr' : ''}',
                          style: TextStyle(
                            fontSize: 11.8,
                            fontWeight: FontWeight.w600,
                            color: dlOk ? GColors.mint : GColors.coral,
                            height: 1.45,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 5,
                    children: [
                      if (dlAuth.isNotEmpty)
                        PillBadge(
                          asBool(dlAuth['ok'])
                              ? 'Authenticode 校验通过'
                              : 'Authenticode 未通过',
                          icon: asBool(dlAuth['ok'])
                              ? Icons.verified_rounded
                              : Icons.gpp_bad_rounded,
                          color: asBool(dlAuth['ok'])
                              ? GColors.mint
                              : GColors.amber,
                          dense: true,
                        ),
                      if (asStr(dl['sha256']).isNotEmpty)
                        PillBadge(
                          'SHA-256 ${asStr(dl['sha256']).substring(0, asStr(dl['sha256']).length.clamp(0, 12))}…',
                          icon: Icons.fingerprint_rounded,
                          color: GColors.sky,
                          dense: true,
                        ),
                      if (asStr(dl['downloaded_at']).isNotEmpty)
                        PillBadge(
                          '下载于 ${_fmtWhen(dl['downloaded_at'])}',
                          icon: Icons.schedule_rounded,
                          color: GColors.muted,
                          dense: true,
                        ),
                    ],
                  ),
                  if (dlWarn.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      '提示：$dlWarn',
                      style: const TextStyle(
                        fontSize: 10.8,
                        color: GColors.amber,
                        height: 1.45,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          _buildInstallersSection(),
          if (asStr(qq['version_error']).isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              '版本读取提示：${asStr(qq['version_error'])}',
              style: const TextStyle(
                fontSize: 10.8,
                color: GColors.amber,
                height: 1.45,
              ),
            ),
          ],
          const SizedBox(height: 14),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _SoftButton(
                key: const Key('qq_download_btn'),
                label: downloadLabel,
                icon: Icons.download_rounded,
                accent: GColors.sky,
                loading: _busy == 'download',
                onPressed: !busy ? _downloadQq : null,
                tooltip: '下载安装包（不安装、不关闭 QQ）',
              ),
              _SoftButton(
                key: const Key('qq_install_btn'),
                label: installLabel,
                icon: Icons.system_update_alt_rounded,
                primary: installEnabled,
                accent: GColors.mint,
                loading: _busy == 'install',
                onPressed: installEnabled ? _installQq : null,
                tooltip: running
                    ? 'QQ 运行中，请先退出 QQ'
                    : (!installed
                          ? '安装 QQ 安装包'
                          : (updateAvail
                                ? '安装更新到 $latest'
                                : (installEnabled ? '重新安装当前版本' : '已是最新版本，无需安装'))),
              ),
            ],
          ),
          if (running) ...[
            const SizedBox(height: 8),
            const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.info_outline_rounded,
                    size: 13,
                    color: GColors.muted,
                  ),
                ),
                SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'QQ 运行中，安装前请先退出 QQ',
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

  // ------------------------------------------------------------------ cached installers
  Widget _buildInstallersSection() {
    final rows = _installerRows;
    final expanded = _installersExpandedNow;
    final running = _installerRunning;
    final dl = asMap(_qq['download']);
    final dlOk = asBool(dl['ok']);
    final dlFile = asStr(dl['filename'], asStr(dl['file'], ''));
    final currentId = _currentInstallerId;
    final lastInfo = _lastInstallInfo;
    final lastOk = asBool(lastInfo['ok']);
    final lastId = asStr(
      lastInfo['installer_id'],
      asStr(lastInfo['exe_filename']),
    );
    return Container(
      key: const Key('qq_installers_section'),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: Colors.white.withValues(alpha: 0.07)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            key: const Key('qq_installers_toggle'),
            borderRadius: BorderRadius.circular(13),
            onTap: () =>
                setState(() => _installersExpanded = !expanded),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 9, 9, 9),
              child: Row(
                children: [
                  const Icon(
                    Icons.inventory_2_rounded,
                    size: 15,
                    color: GColors.sky,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      '安装包列表（${rows.length}）',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12.2,
                        fontWeight: FontWeight.w700,
                        color: GColors.text,
                      ),
                    ),
                  ),
                  if (rows.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: Text(
                        running ? 'QQ 运行中' : '点击安装',
                        style: TextStyle(
                          fontSize: 10.2,
                          color: running ? GColors.amber : GColors.muted,
                        ),
                      ),
                    ),
                  Icon(
                    expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 18,
                    color: GColors.muted,
                  ),
                ],
              ),
            ),
          ),
          if (expanded || rows.isEmpty) ...[
            Container(height: 1, color: Colors.white.withValues(alpha: 0.06)),
            if (rows.isEmpty)
              const Padding(
                padding: EdgeInsets.fromLTRB(11, 10, 11, 11),
                child: Row(
                  children: [
                    Icon(
                      Icons.download_for_offline_outlined,
                      size: 14,
                      color: GColors.muted,
                    ),
                    SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '暂无已下载的安装包；点击「下载安装包」获取。',
                        style: TextStyle(
                          fontSize: 11.2,
                          color: GColors.muted,
                          height: 1.45,
                        ),
                      ),
                    ),
                  ],
                ),
              )
            else ...[
              if (running)
                const Padding(
                  padding: EdgeInsets.fromLTRB(10, 8, 10, 0),
                  child: Row(
                    children: [
                      Icon(
                        Icons.info_outline_rounded,
                        size: 13,
                        color: GColors.amber,
                      ),
                      SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          'QQ 运行中，请先退出 QQ',
                          style: TextStyle(
                            fontSize: 10.8,
                            color: GColors.amber,
                            height: 1.45,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 8, 8, 2),
                child: Column(
                  children: [
                    for (final row in rows)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 7),
                        child: _buildInstallerRow(
                          row,
                          running: running,
                          busy: _busy != null || _installingId != null,
                          dlCurrent: dlOk ? dlFile : '',
                          currentId: currentId,
                          installedHere:
                              _lastInstalledInstallerId == asStr(row['id']) ||
                              (lastOk &&
                                  (lastId == asStr(row['id']) ||
                                      lastId == asStr(row['filename']))),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildInstallerRow(
    Map<String, dynamic> row, {
    required bool running,
    required bool busy,
    required String dlCurrent,
    required String currentId,
    required bool installedHere,
  }) {
    final id = asStr(row['id'], asStr(row['filename']));
    final filename = asStr(row['filename'], id);
    final version = asStr(row['version']);
    final bytes = asInt(row['bytes']);
    final source = asStr(row['source']);
    final sha = asStr(row['sha256']);
    final authOk = row['auth_ok'];
    final authStatus = asStr(row['auth_status']);
    final current =
        asBool(row['current']) ||
        (dlCurrent.isNotEmpty && id == dlCurrent) ||
        (currentId.isNotEmpty && id == currentId);
    final reused = asBool(row['reused']);
    final installing = _installingId == id;
    final canInstall = !running && !busy && !installing;
    final title = version.isNotEmpty ? 'QQ $version' : filename;
    final shortSha = sha.isEmpty
        ? ''
        : (sha.length > 12 ? '${sha.substring(0, 12)}…' : sha);
    final authChip = authOk == true
        ? const PillBadge(
            'Authenticode 通过',
            icon: Icons.verified_rounded,
            color: GColors.mint,
            dense: true,
          )
        : (authOk == false
              ? const PillBadge(
                  'Authenticode 未通过',
                  icon: Icons.gpp_bad_rounded,
                  color: GColors.coral,
                  dense: true,
                )
              : const PillBadge(
                  '未校验',
                  icon: Icons.gpp_maybe_rounded,
                  color: GColors.muted,
                  dense: true,
                ));
    final meta = <String>[
      if (bytes > 0) _fmtBytes(bytes),
      if (source.isNotEmpty) _srcLabel(source),
      '下载于 ${_fmtWhen(row['downloaded_at'])}',
      if (shortSha.isNotEmpty) 'SHA-256 $shortSha',
    ];
    return Container(
      key: Key('qq_installer_row_$id'),
      padding: const EdgeInsets.fromLTRB(10, 8, 9, 8),
      decoration: BoxDecoration(
        color: current
            ? GColors.mint.withValues(alpha: 0.055)
            : Colors.white.withValues(alpha: 0.03),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: current
              ? GColors.mint.withValues(alpha: 0.28)
              : Colors.white.withValues(alpha: 0.07),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 5,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        fontSize: 12.4,
                        fontWeight: FontWeight.w700,
                        color: GColors.text,
                        height: 1.3,
                      ),
                    ),
                    if (current)
                      const PillBadge(
                        '当前就绪',
                        icon: Icons.download_done_rounded,
                        color: GColors.mint,
                        dense: true,
                      ),
                    if (reused)
                      const PillBadge(
                        '复用缓存',
                        icon: Icons.replay_rounded,
                        color: GColors.sky,
                        dense: true,
                      ),
                    if (installedHere)
                      const PillBadge(
                        '最近已安装',
                        icon: Icons.check_circle_rounded,
                        color: GColors.mint,
                        dense: true,
                      ),
                    Tooltip(
                      message: authStatus.isEmpty
                          ? '尚未校验 Authenticode 签名'
                          : 'Authenticode 状态：$authStatus',
                      child: authChip,
                    ),
                  ],
                ),
                if (version.isNotEmpty && filename.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    filename,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 10.4,
                      color: GColors.textSoft,
                      fontFamily: 'Consolas',
                      height: 1.35,
                    ),
                  ),
                ],
                const SizedBox(height: 4),
                Wrap(
                  spacing: 8,
                  runSpacing: 2,
                  children: [
                    for (final part in meta)
                      Text(
                        part,
                        style: const TextStyle(
                          fontSize: 10.2,
                          color: GColors.muted,
                          height: 1.35,
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          _SoftButton(
            key: Key('qq_installer_install_$id'),
            label: installing ? '安装中…' : '安装',
            icon: Icons.system_update_alt_rounded,
            primary: canInstall,
            accent: GColors.mint,
            loading: installing,
            onPressed: canInstall ? () => _installCachedInstaller(row) : null,
            tooltip: running
                ? 'QQ 运行中，请先退出 QQ'
                : (installing
                      ? '正在安装 $filename'
                      : (busy ? '正在处理其他操作' : '安装缓存安装包 $filename')),
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ NeroNet card
  Widget _buildNeronetCard() {
    final ner = _ner;
    final installed = asBool(ner['installed']);
    final version = asStr(ner['installed_version']);
    final latest = asStr(ner['latest_version']);
    final latestErr = asStr(ner['latest_error']);
    final updateAvail = asBool(ner['update_available']);
    final upd = asMap(ner['update_state']);
    final bridgeRunning = _bridgeRunning;
    final owned = _owned;
    final ownedAlive = _ownedAlive;
    final webuiPort = asInt(ner['webui_port']);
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
    final canStandby = !busy && installed && !bridgeRunning;
    final canInject = !busy && installed && !bridgeRunning;
    final canStop = !busy && (bridgeRunning || owned.isNotEmpty);
    final canUpdate = !busy && installed && updateAvail;
    final standbyTip = bridgeRunning
        ? '本桥自有 NeroNet 已在运行；如需切换模式请先停止本桥自有进程'
        : (!installed
              ? 'NeroNet 未安装，请先安装/更新'
              : 'POST /qq/start {confirm_inject:false} · 以 -AdminPid 排除现有 QQ 待机启动，不注入任何 QQ');
    final injectTip = bridgeRunning
        ? '本桥已在运行；如需切换注入目标请先停止本桥自有进程（不会关闭 QQ）'
        : (!installed
              ? 'NeroNet 未安装，无法注入'
              : '打开三步确认对话框；仅在完成确认后发送 {confirm_inject:true, bot_pid}，绝不自动注入');

    final checks = <MapEntry<String, bool>>[];
    if (readiness.isNotEmpty) {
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

    return FeaturePanel(
      accent: GColors.amber,
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            'NeroNet 桥',
            subtitle: '独立无头 Node 进程 · 仅管理本桥自有实例',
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
                  bridgeRunning ? '桥运行中' : '桥未运行',
                  icon: Icons.fiber_manual_record_rounded,
                  color: bridgeRunning ? GColors.mint : GColors.muted,
                  dense: true,
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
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
              value: bridgeRunning ? '运行中' : '未运行',
              color: bridgeRunning ? GColors.mint : GColors.muted,
            ),
            _InfoSpec(
              icon: Icons.memory_rounded,
              label: '自有进程',
              value: '${owned.length} 个',
              color: owned.isNotEmpty ? GColors.sky : GColors.muted,
            ),
            _InfoSpec(
              icon: Icons.dns_rounded,
              label: 'WebUI 端口',
              value: webuiPort > 0 ? '$webuiPort' : '—',
              color: GColors.sky,
            ),
            _InfoSpec(
              icon: Icons.wifi_tethering_rounded,
              label: 'WebUI 可达',
              value: webuiReachable ? '可达' : '不可达',
              color: webuiReachable ? GColors.mint : GColors.muted,
            ),
            _InfoSpec(
              icon: Icons.tune_rounded,
              label: 'OneBot 配置',
              value: _onebotConfigured ? '已配置' : '未配置',
              color: _onebotConfigured ? GColors.mint : GColors.amber,
            ),
            _InfoSpec(
              icon: Icons.sensors_rounded,
              label: 'OneBot 在线',
              value: _onebotOnline ? '在线' : '离线',
              color: _onebotOnline ? GColors.mint : GColors.muted,
            ),
          ]),
          const SizedBox(height: 10),
          _InfoRow(
            label: '安装目录',
            value: installDir.isEmpty ? '—' : installDir,
            icon: Icons.folder_open_rounded,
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
              value: webuiUrl,
              icon: Icons.link_rounded,
              mono: true,
            ),
          ],
          if (ownedAlive.isNotEmpty) ...[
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
                  '停止仅作用于这些进程',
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
                readiness.isNotEmpty ? 'readiness' : '由状态派生',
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
                key: const Key('qq_standby_btn'),
                label: _busy == 'standby' ? '正在启动待命…' : '安全待命启动',
                icon: Icons.play_arrow_rounded,
                primary: canStandby,
                accent: GColors.mint,
                loading: _busy == 'standby',
                onPressed: canStandby ? _standbyStart : null,
                tooltip: standbyTip,
              ),
              _SoftButton(
                key: const Key('qq_inject_btn'),
                label: '受控注入（需确认）',
                icon: Icons.bolt_rounded,
                accent: GColors.coral,
                loading: _busy == 'inject',
                onPressed: canInject ? _openInjectDialog : null,
                tooltip: injectTip,
              ),
              _SoftButton(
                key: const Key('qq_stop_btn'),
                label: _busy == 'stop' ? '正在停止…' : '停止本桥进程',
                icon: Icons.stop_circle_rounded,
                accent: GColors.coral,
                loading: _busy == 'stop',
                onPressed: canStop ? _stopBridge : null,
                tooltip: canStop
                    ? 'POST /qq/stop · 仅停止本桥 owned_processes；不会关闭任何 QQ 或外部 NeroNet'
                    : (_bridgeRunning ? '正在停止…' : '没有本桥自有的运行中进程'),
              ),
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
                    ? 'POST /qq/neronet/update {background:true} · 后台下载并升级 NeroNet（保留 data）'
                    : '当前已是最新版本',
              ),
            ],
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

  // ------------------------------------------------------------------ QR card
  Widget _buildQrCard() {
    final qr = _qr;
    final likely = qr != null && asBool(qr['likely_logged_in']);
    final code = asStr(qr?['code']);
    final message = asStr(qr?['message']);
    final candidates = asMapList(qr?['candidate_windows']);
    final qrPids = _pidList(qr?['qq_pids']);
    final qrExe = asStr(qr?['qq_executable']);
    final hasImage = _qrBytes != null && _qrBytes!.isNotEmpty;
    final qrAccent = likely && !hasImage ? GColors.amber : GColors.sky;

    Widget body;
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
                  color: GColors.sky.withValues(alpha: 0.28),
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
                  _qrBytes!,
                  key: const Key('qq_qr_image'),
                  fit: BoxFit.contain,
                  gaplessPlayback: true,
                  filterQuality: FilterQuality.medium,
                  errorBuilder: (context, error, stack) => const SizedBox(
                    width: 180,
                    height: 120,
                    child: Center(
                      child: Text(
                        '图像解码失败，请点击重新检测',
                        style: TextStyle(fontSize: 11.5, color: GColors.coral),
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
                '已捕获登录窗口',
                icon: Icons.qr_code_scanner_rounded,
                color: GColors.mint,
                dense: true,
              ),
              if (likely)
                const PillBadge(
                  '可能已登录主界面',
                  icon: Icons.warning_amber_rounded,
                  color: GColors.amber,
                  dense: true,
                ),
              if (qr?['hwnd'] != null)
                PillBadge(
                  'hwnd ${qr!['hwnd']}',
                  icon: Icons.window_rounded,
                  color: GColors.sky,
                  dense: true,
                ),
              if (qr?['width'] != null && qr?['height'] != null)
                PillBadge(
                  '${qr?['width']}×${qr?['height']}',
                  icon: Icons.aspect_ratio_rounded,
                  color: GColors.muted,
                  dense: true,
                ),
              if (asBool(qr?['explicit_hwnd']))
                const PillBadge(
                  '手动指定窗口',
                  icon: Icons.touch_app_rounded,
                  color: GColors.violet,
                  dense: true,
                ),
            ],
          ),
          const SizedBox(height: 10),
          const Text(
            '请用手机 QQ 扫描上方二维码并在手机上确认登录。本页只截取登录窗口像素位图，不读取聊天内容、不自动点击、不操作 QQ 窗口。',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 11.5,
              color: GColors.textSoft,
              height: 1.55,
            ),
          ),
          if (asStr(qr?['note']).isNotEmpty) ...[
            const SizedBox(height: 5),
            Text(
              asStr(qr?['note']),
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 10.6,
                color: GColors.muted,
                height: 1.45,
              ),
            ),
          ],
        ],
      );
    } else if (qr == null && (_qrLoading || _qrInFlight)) {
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
              Text(
                _qrError ?? '正在只读检测 QQ 登录窗口…',
                style: const TextStyle(fontSize: 12, color: GColors.textSoft),
              ),
              const SizedBox(height: 4),
              const Text(
                'GET /qq/qr · 仅匹配标题为 QQ 的小尺寸登录窗口',
                style: TextStyle(fontSize: 10.5, color: GColors.muted),
              ),
            ],
          ),
        ),
      );
    } else {
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_qrError != null) ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: GColors.coral.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(11),
                border: Border.all(color: GColors.coral.withValues(alpha: 0.3)),
              ),
              child: Text(
                '二维码检测异常：$_qrError',
                style: const TextStyle(
                  fontSize: 11.5,
                  color: GColors.coral,
                  height: 1.45,
                ),
              ),
            ),
            const SizedBox(height: 10),
          ],
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
            decoration: BoxDecoration(
              color: qrAccent.withValues(alpha: 0.055),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: qrAccent.withValues(alpha: 0.24)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 42,
                      height: 42,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: qrAccent.withValues(alpha: 0.14),
                        border: Border.all(
                          color: qrAccent.withValues(alpha: 0.4),
                        ),
                      ),
                      child: Icon(
                        likely
                            ? Icons.verified_user_rounded
                            : Icons.qr_code_2_rounded,
                        size: 21,
                        color: qrAccent,
                      ),
                    ),
                    const SizedBox(width: 11),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            likely ? '可能已登录 QQ 主界面，暂无需扫码' : '未检测到 QQ 登录窗口',
                            style: const TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w700,
                              color: GColors.text,
                              height: 1.35,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            message.isNotEmpty
                                ? message
                                : '请先在电脑上打开官方 QQ 登录界面并保持可见，然后点击「重新检测」或等待自动刷新。',
                            style: const TextStyle(
                              fontSize: 11.6,
                              color: GColors.textSoft,
                              height: 1.55,
                            ),
                          ),
                          const SizedBox(height: 7),
                          Wrap(
                            spacing: 6,
                            runSpacing: 5,
                            children: [
                              if (code.isNotEmpty)
                                PillBadge(
                                  code,
                                  icon: Icons.info_outline_rounded,
                                  color: qrAccent,
                                  dense: true,
                                ),
                              PillBadge(
                                likely ? '启发式判断：可能已登录' : '等待官方 QQ 登录窗口',
                                icon: Icons.visibility_rounded,
                                color: qrAccent,
                                dense: true,
                              ),
                              if (qrExe.isNotEmpty)
                                PillBadge(
                                  'QQ.exe 已检测',
                                  icon: Icons.check_circle_rounded,
                                  color: GColors.mint,
                                  dense: true,
                                ),
                              if (qrPids.isNotEmpty)
                                PillBadge(
                                  '${qrPids.length} 个 QQ 进程运行中',
                                  icon: Icons.forum_rounded,
                                  color: GColors.amber,
                                  dense: true,
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 11),
                if (!likely) ...[
                  const _QrStep(
                    index: 1,
                    text: '在电脑上打开官方 QQ 登录界面（由你自行操作，本页不会启动或点击 QQ）。',
                  ),
                  const _QrStep(
                    index: 2,
                    text: '保持登录窗口可见；Windows 官方 QQ 为图形进程，需在官方窗口自行扫码。',
                  ),
                  const _QrStep(
                    index: 3,
                    text: '点击本卡片「重新检测」，或等待每 3 秒自动刷新；识别到登录窗口后在此展示窗口位图。',
                  ),
                ] else ...[
                  const _QrStep(index: 1, text: '检测到较大的 QQ 窗口，可能已经登录主界面；无需扫码。'),
                  const _QrStep(
                    index: 2,
                    text: '可直接进行 OneBot 配置与启动桥；如需切换账号，请自行在 QQ 中退出后重新打开登录窗口。',
                  ),
                ],
                const SizedBox(height: 8),
                const Text(
                  '仅只读列出 QQ 窗口元数据并尝试截取匹配的登录窗口；不会截取聊天窗口，也不会操作或关闭任何 QQ 窗口。窗口匹配为启发式（标题 QQ 且尺寸约 260–560 × 480–760）。',
                  style: TextStyle(
                    fontSize: 10.6,
                    color: GColors.muted,
                    height: 1.5,
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }

    return FeaturePanel(
      accent: GColors.sky,
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            '扫码登录',
            subtitle: '只读截取官方 QQ 登录窗口 · 你自行用手机 QQ 扫码',
            icon: Icons.qr_code_2_rounded,
            accent: GColors.sky,
            trailing: _SoftButton(
              key: const Key('qq_qr_retry_btn'),
              label: '重新检测',
              icon: Icons.refresh_rounded,
              accent: GColors.sky,
              loading: _qrLoading,
              onPressed: _qrLoading
                  ? null
                  : () => _refreshQr(clearHwnd: true, manual: true),
              tooltip: 'GET /qq/qr · 重新检测 QQ 登录窗口（清空手动指定的 hwnd）',
            ),
          ),
          const SizedBox(height: 12),
          body,
          if (hasImage || candidates.isNotEmpty || _qrHwnd != null) ...[
            const SizedBox(height: 12),
            Container(height: 1, color: Colors.white.withValues(alpha: 0.07)),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Icon(Icons.window_rounded, size: 14, color: GColors.sky),
                const Text(
                  '候选窗口',
                  style: TextStyle(
                    fontSize: 12.2,
                    fontWeight: FontWeight.w700,
                    color: GColors.text,
                  ),
                ),
                PillBadge(
                  '${candidates.length} 个',
                  color: GColors.sky,
                  dense: true,
                ),
                if (_qrHwnd != null)
                  _SoftButton(
                    key: const Key('qq_qr_auto_btn'),
                    label: '自动检测',
                    icon: Icons.auto_awesome_rounded,
                    accent: GColors.sky,
                    loading: _qrLoading,
                    onPressed: _qrLoading
                        ? null
                        : () => _refreshQr(clearHwnd: true, manual: true),
                    tooltip: '清除手动指定的 hwnd，恢复自动匹配登录窗口',
                  ),
              ],
            ),
            const SizedBox(height: 8),
            if (candidates.isEmpty)
              Text(
                _qrHwnd != null
                    ? '当前指定 hwnd $_qrHwnd 未出现在候选列表中；可点击「自动检测」恢复。'
                    : '当前没有标题为 QQ 的可见窗口。请在官方 QQ 登录界面打开后重试。',
                style: const TextStyle(
                  fontSize: 11,
                  color: GColors.muted,
                  height: 1.45,
                ),
              )
            else
              Wrap(
                spacing: 7,
                runSpacing: 7,
                children: [
                  for (final w in candidates)
                    _QrCandidateChip(
                      key: Key('qq_qr_candidate_${w['hwnd']}'),
                      hwnd: asInt(w['hwnd']),
                      title: asStr(w['title'], 'QQ'),
                      width: asInt(w['w']),
                      height: asInt(w['h']),
                      selected: _qrHwnd != null && _qrHwnd == asInt(w['hwnd']),
                      enabled: !_qrLoading,
                      onTap: () =>
                          _refreshQr(hwnd: asInt(w['hwnd']), manual: true),
                    ),
                ],
              ),
            const SizedBox(height: 7),
            Text(
              _qrHwnd != null
                  ? '已手动指定 hwnd $_qrHwnd；每 3 秒自动刷新当前窗口位图。点击「自动检测」可恢复启发式匹配。'
                  : '每 3 秒自动刷新；若未自动命中登录窗口，可点击上方候选窗口手动指定截取（仍只读，不操作窗口）。',
              style: const TextStyle(
                fontSize: 10.5,
                color: GColors.muted,
                height: 1.45,
              ),
            ),
          ],
          const SizedBox(height: 10),
          Row(
            children: [
              _PulseDot(color: _qrError != null ? GColors.amber : GColors.sky),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  _qrAt == null
                      ? '等待首次检测…'
                      : '每 3 秒自动刷新 · 最近检测 ${_fmtWhen(_qrAt!.toIso8601String())}${_qrHwnd != null ? ' · 指定 hwnd $_qrHwnd' : ''}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 10.5, color: GColors.muted),
                ),
              ),
              if (_qrLoading)
                const Padding(
                  padding: EdgeInsets.only(left: 8),
                  child: SizedBox(
                    width: 11,
                    height: 11,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.6,
                      color: GColors.sky,
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ OneBot & delivery card
  Widget _buildOnebotCard() {
    final configured = _onebotConfigured;
    final online = _onebotOnline;
    final reachable = _onebotReachable;
    final authenticated = _onebotAuthenticated;
    final httpPort = asInt(
      _ner['onebot_http_port'],
      asInt(_onebot['http_port'], asInt(_qqHttp['http_port'], 13010)),
    );
    final wsPort = asInt(
      _ner['onebot_ws_port'],
      asInt(_onebot['ws_port'], 13011),
    );
    final webuiPort = asInt(_ner['webui_port']);
    final webuiUrl = asStr(_ner['webui_url']);
    final webuiReachable = asBool(_ner['webui_reachable']);
    final postUrl = asStr(
      _ner['onebot_post_url'],
      asStr(_onebot['post_url'], asStr(_forward['ingest_url'], '')),
    );
    final ingest = asStr(_forward['ingest_url']);
    final hub = asStr(_forward['hub_url']);
    final code = _onebotCode;
    final err = _onebotError;
    final selfId = asStr(_qqHttp['self_id'], asStr(_probe['self_id'], ''));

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
    final busy = _busy != null;

    return FeaturePanel(
      accent: GColors.amber,
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            'OneBot 与消息投递',
            subtitle: 'OneBot 接入 · QQ 渠道 Outbox · 手机内 QQ 应用',
            icon: Icons.send_rounded,
            accent: GColors.amber,
            trailing: PillBadge(
              online ? 'OneBot 在线' : (configured ? '已配置 · 离线' : '未配置'),
              icon: Icons.sensors_rounded,
              color: online
                  ? GColors.mint
                  : (configured ? GColors.amber : GColors.muted),
              dense: true,
            ),
          ),
          const SizedBox(height: 12),
          _infoGrid([
            _InfoSpec(
              icon: Icons.tune_rounded,
              label: '配置状态',
              value: configured ? '已配置' : '未配置',
              color: configured ? GColors.mint : GColors.amber,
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
              icon: Icons.lock_rounded,
              label: '事件认证',
              value: authenticated ? '已认证' : '未认证',
              color: authenticated ? GColors.mint : GColors.amber,
            ),
          ]),
          if (code.isNotEmpty || err.isNotEmpty || selfId.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
              decoration: BoxDecoration(
                color: (online ? GColors.mint : GColors.amber).withValues(
                  alpha: 0.06,
                ),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: (online ? GColors.mint : GColors.amber).withValues(
                    alpha: 0.24,
                  ),
                ),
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
                              : Icons.info_outline_rounded,
                          size: 15,
                          color: online ? GColors.mint : GColors.amber,
                        ),
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          online
                              ? 'OneBot HTTP 已在线${authenticated ? '且认证通过' : '，等待事件认证'}${selfId.isNotEmpty ? ' · 账号 $selfId' : ''}。'
                              : _onebotCodeHint(code, err),
                          style: TextStyle(
                            fontSize: 11.6,
                            color: online ? GColors.mint : GColors.amber,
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
                        PillBadge(
                          'GET /qq/status · onebot_http',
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
          ],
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
                key: const Key('qq_configure_btn'),
                label: _busy == 'configure' ? '正在写入配置…' : '配置 OneBot 接入',
                icon: Icons.tune_rounded,
                accent: GColors.amber,
                loading: _busy == 'configure',
                onPressed: !busy ? _configureOnebot : null,
                tooltip: 'POST /qq/configure {restart:false} · 写入 OneBot HTTP 与事件回传配置；令牌只写私有文件，不显示/不回显',
              ),
              _SoftButton(
                key: const Key('qq_onebot_test_btn'),
                label: _busy == 'onebot_test' ? '正在探测…' : '只读探测 OneBot',
                icon: Icons.network_check_rounded,
                accent: GColors.mint,
                loading: _busy == 'onebot_test',
                onPressed: (!busy && online) ? _callOnebot : null,
                tooltip: online
                    ? 'POST /onebot/call · action=get_status（只读，不发送消息）'
                    : 'OneBot 未在线：请先配置 OneBot、启动桥并完成扫码登录',
              ),
            ],
          ),
          const SizedBox(height: 7),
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
                  '不显示任何 token；OneBot 访问令牌只写入私有配置并在服务端使用。配置写入后需停止并重新启动桥使新配置生效；只读探测仅在 OneBot 在线时可用。',
                  style: TextStyle(
                    fontSize: 10.8,
                    color: GColors.muted,
                    height: 1.5,
                  ),
                ),
              ),
            ],
          ),
          if (_onebotResult != null) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 9),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.24),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: GColors.mint.withValues(alpha: 0.24)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(
                        Icons.data_object_rounded,
                        size: 13,
                        color: GColors.mint,
                      ),
                      const SizedBox(width: 5),
                      const Expanded(
                        child: Text(
                          '最近一次只读探测（get_status）',
                          style: TextStyle(
                            fontSize: 10.8,
                            fontWeight: FontWeight.w700,
                            color: GColors.textSoft,
                          ),
                        ),
                      ),
                      InkWell(
                        key: const Key('qq_onebot_result_clear'),
                        onTap: () => setState(() => _onebotResult = null),
                        borderRadius: BorderRadius.circular(6),
                        child: const Padding(
                          padding: EdgeInsets.all(2),
                          child: Icon(
                            Icons.close_rounded,
                            size: 13,
                            color: GColors.muted,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 150),
                    child: SingleChildScrollView(
                      child: SelectableText(
                        _onebotResult!,
                        style: const TextStyle(
                          fontSize: 10.2,
                          height: 1.45,
                          color: GColors.textSoft,
                          fontFamily: 'Consolas',
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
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
  final bool primary;
  final Color accent;
  final bool loading;
  final String? tooltip;

  const _SoftButton({
    super.key,
    required this.label,
    this.icon,
    this.onPressed,
    this.primary = false,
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
    final fg = widget.primary && enabled
        ? const Color(0xFF06121F)
        : (enabled ? GColors.text : GColors.muted);
    final Widget button = MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          gradient: widget.primary && enabled
              ? LinearGradient(
                  colors: [accent, Color.lerp(accent, GColors.violet, 0.42)!],
                )
              : null,
          color: widget.primary && enabled
              ? null
              : (enabled
                    ? Colors.white.withValues(alpha: _hover ? 0.1 : 0.055)
                    : Colors.white.withValues(alpha: 0.028)),
          border: Border.all(
            color: enabled
                ? accent.withValues(alpha: _hover ? 0.82 : 0.36)
                : Colors.white.withValues(alpha: 0.09),
          ),
          boxShadow: widget.primary && enabled
              ? [
                  BoxShadow(
                    color: accent.withValues(alpha: _hover ? 0.38 : 0.22),
                    blurRadius: _hover ? 20 : 12,
                    offset: const Offset(0, 4),
                  ),
                ]
              : null,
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
                          color: widget.primary
                              ? const Color(0xFF06121F)
                              : accent,
                        ),
                      ),
                    )
                  else if (widget.icon != null) ...[
                    Icon(
                      widget.icon,
                      size: 15,
                      color: widget.primary && enabled
                          ? const Color(0xFF06121F)
                          : (enabled ? accent : GColors.muted),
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
            child: Icon(highlight ? Icons.arrow_forward_rounded : Icons.sync_alt_rounded, size: 16, color: highlight ? GColors.accent : GColors.muted),
          ),
          Expanded(
            child: _VersionBox(
              label: rightLabel,
              value: rightValue,
              sub: rightSub,
              color: highlight ? GColors.accent : GColors.text,
              accent: highlight ? GColors.accent : GColors.muted,
              borderColor: highlight ? GColors.accent.withValues(alpha: 0.24) : const Color(0x10FFFFFF),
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
          width: 78,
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
  final bool highlight;
  final String? label;

  const _PidChip({
    required this.pid,
    required this.color,
    this.highlight = false,
    this.label,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: highlight ? 0.16 : 0.07),
        borderRadius: BorderRadius.circular(7),
        border: Border.all(
          color: color.withValues(alpha: highlight ? 0.5 : 0.22),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (highlight) ...[
            Icon(Icons.window_rounded, size: 10, color: color),
            const SizedBox(width: 3),
          ],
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

class _QrStep extends StatelessWidget {
  final int index;
  final String text;

  const _QrStep({required this.index, required this.text});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 17,
            height: 17,
            margin: const EdgeInsets.only(top: 1),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: GColors.sky.withValues(alpha: 0.13),
              border: Border.all(color: GColors.sky.withValues(alpha: 0.35)),
            ),
            child: Text(
              '$index',
              style: const TextStyle(
                fontSize: 9.5,
                fontWeight: FontWeight.w800,
                color: GColors.sky,
              ),
            ),
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                fontSize: 11.2,
                color: GColors.textSoft,
                height: 1.5,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _QrCandidateChip extends StatefulWidget {
  final int hwnd;
  final String title;
  final int width;
  final int height;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  const _QrCandidateChip({
    super.key,
    required this.hwnd,
    required this.title,
    required this.width,
    required this.height,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  @override
  State<_QrCandidateChip> createState() => _QrCandidateChipState();
}

class _QrCandidateChipState extends State<_QrCandidateChip> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final active = widget.selected || _hover;
    return MouseRegion(
      cursor: widget.enabled
          ? SystemMouseCursors.click
          : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.enabled ? widget.onTap : null,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 170),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          decoration: BoxDecoration(
            color: widget.selected
                ? GColors.sky.withValues(alpha: 0.15)
                : (_hover
                      ? Colors.white.withValues(alpha: 0.075)
                      : Colors.white.withValues(alpha: 0.035)),
            borderRadius: BorderRadius.circular(9),
            border: Border.all(
              color: widget.selected
                  ? GColors.sky.withValues(alpha: 0.65)
                  : (active
                        ? GColors.sky.withValues(alpha: 0.4)
                        : Colors.white.withValues(alpha: 0.08)),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                widget.selected
                    ? Icons.check_circle_rounded
                    : Icons.window_rounded,
                size: 12,
                color: widget.selected ? GColors.sky : GColors.muted,
              ),
              const SizedBox(width: 5),
              Text(
                'hwnd ${widget.hwnd} · ${widget.title.isEmpty ? 'QQ' : widget.title} · ${widget.width}×${widget.height}',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                  color: widget.selected ? GColors.text : GColors.textSoft,
                  fontFamily: 'Consolas',
                ),
              ),
            ],
          ),
        ),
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

String _actionLabel(String action, String fallback) {
  switch (action) {
    case 'up_to_date':
      return '已是最新';
    case 'downloaded':
      return '已下载并校验';
    case 'installed':
      return '已安装';
    case 'upgraded':
      return '已更新';
    case 'pending_install':
      return '已下载（待安装）';
    case 'download_failed':
      return '下载失败';
    case 'signature_rejected':
      return '签名校验未通过';
    case 'latest_unavailable':
      return '版本信息不可用';
    case 'download_only':
      return '已下载';
    case 'install_failed':
      return '安装失败';
    case '':
      return fallback;
    default:
      return action;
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

String _srcLabel(String source) {
  switch (source) {
    case 'official':
      return '官方源';
    case 'mirror':
    case 'github_mirror':
      return 'GitHub 镜像';
    case 'none':
      return '无可用源';
    case '':
      return '未知';
    default:
      return source;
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
    return 'OneBot 访问令牌尚未配置（onebot_token_missing）。请先完成 QQ 扫码绑定账号，再点击「配置 OneBot 接入」写入配置并启动桥。';
  }
  if (code == 'account_not_bound') {
    return 'QQ 账号尚未绑定，OneBot 配置需在专用 QQ 登录后生成。';
  }
  if (error.isNotEmpty) {
    return 'OneBot 当前不可用：$error${code.isNotEmpty ? '（$code）' : ''}';
  }
  if (code.isNotEmpty) return 'OneBot 当前不可用（$code）；请检查配置、桥运行状态与 OneBot 端口。';
  return 'OneBot 当前不在线；请先配置 OneBot、启动桥并完成扫码登录。';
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

String _fmtBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

String _clip(String s, int max) =>
    s.length <= max ? s : '${s.substring(0, max)}…';

String _fileName(String path) {
  final norm = path.replaceAll('\\', '/');
  final idx = norm.lastIndexOf('/');
  return idx >= 0 && idx < norm.length - 1 ? norm.substring(idx + 1) : norm;
}
