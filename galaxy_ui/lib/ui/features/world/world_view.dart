import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/domain/models/galaxy_snapshots.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';
import 'package:galaxy_ui/ui/features/world/world_phone.dart';

/// World & Phone view: layered environment, body state and the simulated phone
/// operated through the Phone Runtime observer channel.
class WorldView extends StatefulWidget {
  const WorldView({super.key});

  @override
  State<WorldView> createState() => _WorldViewState();
}

class _WorldViewState extends State<WorldView> {
  Timer? _pollTimer;
  bool _loading = true;
  bool _refreshing = false;
  bool _polling = false;
  String? _error;
  String? _pollError;
  WorldBundle? _bundle;
  Map<String, dynamic> _phone = const {};
  Map<String, dynamic> _phoneApps = const {};
  DateTime? _updatedAt;
  int _lastTick = 0;
  String? _busy;

  @override
  void initState() {
    super.initState();
    _pollTimer = Timer.periodic(const Duration(seconds: 5), (_) => _poll());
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
      if (_bundle != null || _error != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _load(silent: true);
        });
      }
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  // ------------------------------------------------------------------ data
  Map<String, dynamic> get _env => asMap(_bundle?.environment);
  Map<String, dynamic> get _world => asMap(_bundle?.world);
  Map<String, dynamic> get _phoneData =>
      _phone.isNotEmpty ? _phone : asMap(_bundle?.phone);
  Map<String, dynamic> get _appsData =>
      _phoneApps.isNotEmpty ? _phoneApps : asMap(_bundle?.phoneApps);

  bool get _phoneHeld {
    final phone = _phoneData;
    if (phone.isNotEmpty) return asBool(phone['held']);
    final envPhone = asMap(asMap(_env['dynamic'])['phone']);
    return asBool(envPhone['held']) || asBool(_appsData['phone_held']);
  }

  String? get _frameBusy {
    final b = _busy;
    if (b == null || !b.startsWith('phone:')) return null;
    return b.substring('phone:'.length);
  }

  Future<void> _load({bool silent = false, bool manual = false}) async {
    if (_refreshing) return;
    final app = AppScope.of(context, listen: false);
    if (mounted) {
      setState(() {
        _refreshing = true;
        if (_bundle == null) _loading = true;
      });
    }
    try {
      final bundle = await app.repo.fetchWorldBundle();
      if (!mounted) return;
      setState(() {
        _bundle = bundle;
        _phone = Map<String, dynamic>.from(bundle.phone);
        _phoneApps = Map<String, dynamic>.from(bundle.phoneApps);
        _loading = false;
        _error = null;
        _pollError = null;
        _updatedAt = DateTime.now();
      });
      if (manual) app.toast('世界与手机状态已刷新', kind: ToastKind.success);
    } catch (e) {
      if (!mounted) return;
      final msg = _errText(e);
      setState(() {
        _loading = false;
        _pollError = msg;
        if (_bundle == null) _error = msg;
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

  Future<void> _poll() async {
    if (_polling ||
        _refreshing ||
        _loading ||
        _busy != null ||
        !mounted ||
        _bundle == null) {
      return;
    }
    _polling = true;
    final app = AppScope.of(context, listen: false);
    try {
      final res = await Future.wait([
        app.repo.api.getMap('phone', '/apps'),
        app.repo.api.getMap('hub', '/api/phone'),
      ]);
      if (!mounted) return;
      setState(() {
        _phoneApps = Map<String, dynamic>.from(res[0]);
        _phone = Map<String, dynamic>.from(res[1]);
        _pollError = null;
        _updatedAt = DateTime.now();
      });
    } catch (e) {
      if (mounted) setState(() => _pollError = _errText(e));
    } finally {
      _polling = false;
    }
  }

  Future<void> _phoneAct(
    String action,
    Map<String, dynamic> params, {
    required String busyKey,
    required String successText,
  }) async {
    if (_busy != null) return;
    final app = AppScope.of(context, listen: false);
    setState(() => _busy = busyKey);
    try {
      final res = await app.repo.phoneRuntimeAct(
        action,
        params: params,
        actor: 'human',
      );
      if (!mounted) return;
      if (asBool(res['ok'])) {
        await _load(silent: true);
        if (!mounted) return;
        final title = asStr(res['title']);
        app.toast(
          action == 'open_app' && title.isNotEmpty
              ? '$successText · $title'
              : successText,
          kind: ToastKind.success,
        );
      } else {
        app.toast(
          '$successText失败：${asStr(res['error'], asStr(res['message'], '手机运行时未接受该操作'))}',
          kind: ToastKind.error,
        );
      }
    } catch (e) {
      if (mounted) {
        app.toast('$successText失败：${_errText(e)}', kind: ToastKind.error);
      }
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _worldAct(
    String intent,
    String target, {
    required String busyKey,
    required String label,
    Map<String, dynamic>? params,
  }) async {
    if (_busy != null) return;
    final app = AppScope.of(context, listen: false);
    setState(() => _busy = busyKey);
    try {
      final res = await app.repo.worldAct(intent, target, params: params);
      if (!mounted) return;
      if (asBool(res['ok'])) {
        final obs = asStr(res['observation']);
        await _load(silent: true);
        if (!mounted) return;
        app.toast(obs.isNotEmpty ? obs : '$label完成', kind: ToastKind.success);
      } else {
        app.toast(
          '$label失败：${asStr(res['error'], asStr(res['message'], '世界动作未执行'))}',
          kind: ToastKind.error,
        );
      }
    } catch (e) {
      if (mounted) app.toast('$label失败：${_errText(e)}', kind: ToastKind.error);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _refreshWeather() async {
    if (_busy != null) return;
    final app = AppScope.of(context, listen: false);
    setState(() => _busy = 'world:weather');
    try {
      final res = await app.repo.refreshWeather();
      if (!mounted) return;
      final w = asMap(res['weather']);
      if (asBool(res['ok'])) {
        final cond = asStr(w['condition'], '已同步');
        final temp = w['temp_c'] is num
            ? '${asDouble(w['temp_c']).toStringAsFixed(1)}℃'
            : '';
        await _load(silent: true);
        if (!mounted) return;
        app.toast(
          '天气已刷新：${asStr(w['city'], '本地')} $cond $temp',
          kind: ToastKind.success,
        );
      } else {
        app.toast(
          '天气刷新失败：${asStr(w['error'], asStr(res['error'], '天气服务暂不可用'))}',
          kind: ToastKind.error,
        );
      }
    } catch (e) {
      if (mounted) app.toast('天气刷新失败：${_errText(e)}', kind: ToastKind.error);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  // ------------------------------------------------------------------ build
  @override
  Widget build(BuildContext context) {
    return Padding(
      key: const Key('world_view'),
      padding: const EdgeInsets.fromLTRB(24, 18, 24, 20),
      child: _buildContent(),
    );
  }

  Widget _buildContent() {
    if (_loading && _bundle == null) {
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
    if (_bundle == null) {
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
            children: [Entrance(delayMs: 70, child: _buildPhonePanel())],
          );
          final right = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Entrance(delayMs: 120, child: _buildBodyCard()),
              const SizedBox(height: 14),
              Entrance(delayMs: 180, child: _buildRecentCard()),
              const SizedBox(height: 14),
              Entrance(delayMs: 240, child: _buildWorldCard()),
              const SizedBox(height: 14),
              Entrance(delayMs: 300, child: _buildPropsCard()),
            ],
          );
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildHeader(online: _pollError == null),
              const SizedBox(height: 12),
              if (_pollError != null && _bundle != null) ...[
                _buildSyncNotice(),
                const SizedBox(height: 10),
              ],
              Entrance(child: _buildHero()),
              const SizedBox(height: 16),
              if (wide)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(flex: 5, child: left),
                    const SizedBox(width: 16),
                    Expanded(flex: 6, child: right),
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
    return Row(
      children: [
        Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            gradient: LinearGradient(
              colors: [
                GColors.mint.withValues(alpha: 0.24),
                GColors.cyan.withValues(alpha: 0.1),
              ],
            ),
            border: Border.all(color: GColors.mint.withValues(alpha: 0.4)),
            boxShadow: [
              BoxShadow(
                color: GColors.mint.withValues(alpha: 0.18),
                blurRadius: 18,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: const Icon(
            Icons.public_rounded,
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
                      '世界与手机',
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
                        color: GColors.mint.withValues(alpha: 0.3),
                      ),
                    ),
                    child: const Text(
                      'LIVE',
                      style: TextStyle(
                        fontSize: 8.5,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 1.4,
                        color: GColors.mint,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              const Text(
                'WORLD & PHONE · 环境感知 · 身体状态 · 模拟手机',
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
        _PulseDot(color: online ? GColors.mint : GColors.amber),
        const SizedBox(width: 6),
        Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Text(
              online ? '每 5 秒同步' : '同步中断',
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
          key: const Key('world_refresh_btn'),
          icon: Icons.refresh_rounded,
          tooltip: '刷新世界与手机数据',
          accent: GColors.mint,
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
              '实时轮询暂时失败，当前展示上次数据：$_pollError',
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

  Future<void> _syncWorldTime() async {
    if (_busy != null) return;
    final app = AppScope.of(context, listen: false);
    setState(() => _busy = 'world:sync-time');
    try {
      final res = await app.repo.syncWorldTime();
      if (!mounted) return;
      if (asBool(res['ok'])) {
        final now = asStr(asMap(res['time'])['now']);
        await _load(silent: true);
        if (!mounted) return;
        app.toast(
          '世界时间已同步到现实时间${now.isNotEmpty ? '：$now' : ''}',
          kind: ToastKind.success,
        );
      } else {
        app.toast(
          '同步现实时间失败：${asStr(res['error'], '服务端未接受请求')}',
          kind: ToastKind.error,
        );
      }
    } catch (e) {
      if (mounted) app.toast('同步现实时间失败：${_errText(e)}', kind: ToastKind.error);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  // ------------------------------------------------------------------ hero
  Widget _buildHero() {
    final env = _env;
    final pos = asMap(env['position']);
    final time = asMap(env['time']);
    final weather = asMap(env['weather']);
    final sleep = asMap(env['sleep']);
    final today = asMap(env['today']);
    final standby = env['standby'];
    final place = asStr(pos['place'], '未知位置');
    final sceneName = asStr(pos['scene_name'], '世界');
    final loc = asStr(pos['location']);
    final timeBrief = asStr(time['brief'], asStr(time['now'], '—'));
    final period = asStr(time['period']);
    final timeSource = asStr(time['source']);
    final timeSourceLabel = timeSource == 'system'
        ? '实时时间'
        : (timeSource == 'manual'
              ? '手动设定'
              : (timeSource == 'config' ? '配置起始' : timeSource));
    final timezone = asStr(time['timezone']);
    final summary = asStr(env['summary']);
    final held = _phoneHeld;
    final standbyOn = standby is Map && standby.isNotEmpty;

    final leftInfo = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    GColors.mint.withValues(alpha: 0.32),
                    GColors.cyan.withValues(alpha: 0.12),
                  ],
                ),
                border: Border.all(color: GColors.mint.withValues(alpha: 0.42)),
                boxShadow: [
                  BoxShadow(
                    color: GColors.mint.withValues(alpha: 0.2),
                    blurRadius: 20,
                    offset: const Offset(0, 5),
                  ),
                ],
              ),
              child: Icon(_sceneIcon(loc), color: GColors.mint, size: 25),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          place,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 23,
                            fontWeight: FontWeight.w800,
                            color: GColors.text,
                            height: 1.15,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      PillBadge(
                        sceneName,
                        icon: Icons.cottage_rounded,
                        color: GColors.mint,
                        dense: true,
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '当前场景 ${asStr(pos['scene'], '—')} · 位置 $loc',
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
          ],
        ),
        const SizedBox(height: 12),
        Text(
          timeBrief,
          style: const TextStyle(
            fontSize: 14.5,
            fontWeight: FontWeight.w700,
            color: GColors.text,
            height: 1.35,
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 7,
          runSpacing: 7,
          children: [
            if (timeSource.isNotEmpty)
              PillBadge(
                timeSourceLabel,
                icon: timeSource == 'system'
                    ? Icons.access_time_filled_rounded
                    : Icons.lock_clock_rounded,
                color: timeSource == 'system' ? GColors.cyan : GColors.amber,
                dense: true,
              ),
            if (timezone.isNotEmpty)
              PillBadge(
                timezone,
                icon: Icons.public_rounded,
                color: GColors.muted,
                dense: true,
              ),
            PillBadge(
              asBool(sleep['asleep'])
                  ? '睡眠中'
                  : (asBool(sleep['in_bed']) ? '已上床' : '醒着'),
              icon: asBool(sleep['asleep'])
                  ? Icons.nightlight_round
                  : Icons.wb_sunny_rounded,
              color: asBool(sleep['asleep']) ? GColors.violet : GColors.mint,
              dense: true,
            ),
            if (period.isNotEmpty)
              PillBadge(
                period,
                icon: Icons.schedule_rounded,
                color: GColors.cyan,
                dense: true,
              ),
            if (asStr(sleep['brief']).isNotEmpty)
              PillBadge(
                asStr(sleep['brief']),
                icon: Icons.hotel_rounded,
                color: GColors.violet,
                dense: true,
              ),
            if (asBool(sleep['in_bed']))
              PillBadge(
                '在床',
                icon: Icons.king_bed_rounded,
                color: GColors.violet,
                dense: true,
              ),
            if (standbyOn)
              const PillBadge(
                '待机中',
                icon: Icons.pause_circle_outline_rounded,
                color: GColors.amber,
                dense: true,
              ),
            PillBadge(
              held ? '手机在手上' : '手机在$place',
              icon: held ? Icons.back_hand_rounded : Icons.smartphone_rounded,
              color: held ? GColors.mint : GColors.sky,
              dense: true,
            ),
            if (asStr(today['summary']).isNotEmpty &&
                asStr(today['summary']) != '还没做什么特别的事')
              PillBadge(
                asStr(today['summary']),
                icon: Icons.today_rounded,
                color: GColors.sky,
                dense: true,
              ),
          ],
        ),
        if (summary.isNotEmpty) ...[
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.18),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.white.withValues(alpha: 0.07)),
            ),
            child: Text(
              summary,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 11.8,
                color: GColors.textSoft,
                height: 1.6,
              ),
            ),
          ),
        ],
      ],
    );

    final actions = Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        _SoftButton(
          key: const Key('world_sync_time_btn'),
          label: '同步现实时间',
          icon: Icons.sync_rounded,
          accent: GColors.cyan,
          loading: _busy == 'world:sync-time',
          onPressed: _busy == null ? _syncWorldTime : null,
          tooltip: 'POST /api/maintenance/time · sync_real=true：让世界时间跟随本机现实时间（清除手动/推进偏移）',
        ),
        _SoftButton(
          key: const Key('world_weather_refresh'),
          label: '刷新天气',
          icon: Icons.cloud_download_rounded,
          accent: GColors.amber,
          loading: _busy == 'world:weather',
          onPressed: _busy == null ? _refreshWeather : null,
          tooltip: 'POST /api/weather/refresh · 同步网络天气到环境层',
        ),
        _SoftButton(
          key: const Key('world_look_btn'),
          label: '环顾四周',
          icon: Icons.visibility_rounded,
          accent: GColors.mint,
          loading: _busy == 'world:look',
          onPressed: _busy == null
              ? () => _worldAct(
                  'look',
                  'room',
                  busyKey: 'world:look',
                  label: '环顾四周',
                )
              : null,
          tooltip: 'POST /api/world/act · intent=look target=room（仅感知，不改变物件）',
        ),
        if (held)
          _SoftButton(
            key: const Key('world_put_phone'),
            label: '放回书桌',
            icon: Icons.smartphone_rounded,
            accent: GColors.sky,
            loading: _busy == 'world:put',
            onPressed: _busy == null
                ? () => _worldAct(
                    'put',
                    'phone',
                    busyKey: 'world:put',
                    label: '放回书桌',
                    params: {'container': 'desk'},
                  )
                : null,
            tooltip: 'POST /api/world/act · put phone → desk（手机熄屏；外部消息重新排队）',
          )
        else
          _SoftButton(
            key: const Key('world_take_phone'),
            label: '拿起手机',
            icon: Icons.back_hand_rounded,
            accent: GColors.mint,
            loading: _busy == 'world:take',
            onPressed: _busy == null
                ? () => _worldAct(
                    'take',
                    'phone',
                    busyKey: 'world:take',
                    label: '拿起手机',
                  )
                : null,
            tooltip: 'POST /api/world/act · take phone（手机进入手持；待投递消息会送达）',
          ),
      ],
    );

    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(22),
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF0D2B33), Color(0xFF0E1E3D), Color(0xFF0B1128)],
        ),
        border: Border.all(color: GColors.mint.withValues(alpha: 0.28)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.28),
            blurRadius: 26,
            offset: const Offset(0, 12),
          ),
          BoxShadow(
            color: GColors.mint.withValues(alpha: 0.1),
            blurRadius: 36,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: LayoutBuilder(
        builder: (context, c) {
          final wideHero = c.maxWidth >= 780;
          final weatherBox = _buildWeatherBox(weather);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (wideHero)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(flex: 7, child: leftInfo),
                    const SizedBox(width: 18),
                    Expanded(flex: 4, child: weatherBox),
                  ],
                )
              else ...[
                leftInfo,
                const SizedBox(height: 14),
                weatherBox,
              ],
              const SizedBox(height: 14),
              actions,
            ],
          );
        },
      ),
    );
  }

  Widget _buildWeatherBox(Map<String, dynamic> weather) {
    final ok = asBool(weather['ok']);
    final synced = asBool(weather['synced']);
    final stale = asBool(weather['stale']);
    final city = asStr(weather['city'], '本地');
    final cond = asStr(weather['condition'], ok ? '未知' : '离线');
    final hasTemp = weather['temp_c'] is num;
    final tempText = hasTemp
        ? '${asDouble(weather['temp_c']).toStringAsFixed(1)}°'
        : '—';
    final range = (weather['temp_min'] is num && weather['temp_max'] is num)
        ? '${asDouble(weather['temp_min']).round()}~${asDouble(weather['temp_max']).round()}℃'
        : '';
    final feels = weather['feels_like_c'] is num
        ? '${asDouble(weather['feels_like_c']).round()}℃'
        : '—';
    final humidity = weather['humidity'] is num
        ? '${asDouble(weather['humidity']).round()}%'
        : '—';
    final wind = weather['wind_kmh'] is num
        ? '${asDouble(weather['wind_kmh']).toStringAsFixed(1)} km/h'
        : '—';
    final precip = weather['precip_prob'] is num
        ? '${asDouble(weather['precip_prob']).round()}%'
        : '—';
    final fetched = asStr(weather['fetched_local']);
    final source = asStr(weather['source']);
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.045),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white.withValues(alpha: 0.09)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.wb_sunny_rounded,
                size: 14,
                color: GColors.amber,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '环境天气 · $city',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: GColors.textSoft,
                  ),
                ),
              ),
              PillBadge(
                ok && synced ? (stale ? '缓存数据' : '已同步') : '离线',
                color: ok && synced
                    ? (stale ? GColors.amber : GColors.mint)
                    : GColors.coral,
                dense: true,
                icon: ok && synced
                    ? Icons.cloud_done_rounded
                    : Icons.cloud_off_rounded,
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                tempText,
                style: const TextStyle(
                  fontSize: 33,
                  fontWeight: FontWeight.w800,
                  color: GColors.text,
                  height: 1.0,
                ),
              ),
              const SizedBox(width: 10),
              Padding(
                padding: const EdgeInsets.only(bottom: 3),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      cond,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        color: GColors.text,
                      ),
                    ),
                    if (range.isNotEmpty)
                      Text(
                        range,
                        style: const TextStyle(
                          fontSize: 11,
                          color: GColors.muted,
                        ),
                      ),
                  ],
                ),
              ),
              const Spacer(),
              Icon(
                _weatherIcon(cond),
                size: 30,
                color: ok ? GColors.amber : GColors.muted,
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              _MiniStat(
                icon: Icons.thermostat_rounded,
                label: '体感',
                value: feels,
              ),
              _MiniStat(
                icon: Icons.water_drop_rounded,
                label: '湿度',
                value: humidity,
              ),
              _MiniStat(icon: Icons.air_rounded, label: '风速', value: wind),
              _MiniStat(
                icon: Icons.umbrella_rounded,
                label: '降水',
                value: precip,
              ),
            ],
          ),
          if (fetched.isNotEmpty || source.isNotEmpty) ...[
            const SizedBox(height: 9),
            Text(
              [
                if (fetched.isNotEmpty) '同步 $fetched',
                if (source.isNotEmpty) source,
              ].join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 10.3, color: GColors.muted),
            ),
          ],
          if (!ok || stale) ...[
            const SizedBox(height: 6),
            Text(
              !ok ? '天气暂不可用；可点击「刷新天气」重试。' : '当前为缓存天气，点击「刷新天气」可重新同步。',
              style: const TextStyle(
                fontSize: 10.8,
                color: GColors.amber,
                height: 1.4,
              ),
            ),
          ],
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ phone
  Widget _buildPhonePanel() {
    final apps = _appsData;
    final phone = _phoneData;
    final env = _env;
    final envPhone = asMap(asMap(env['dynamic'])['phone']);
    final held = _phoneHeld;
    final screenModel = asMap(apps['screen_model']);
    final phoneState = asMap(phone['state']);
    final appId = asStr(screenModel['app'], asStr(phoneState['app']));
    final view = asStr(
      screenModel['view'],
      asStr(phoneState['screen'], 'home'),
    );
    final title = asStr(
      screenModel['title'],
      asStr(phoneState['screen_title'], '手机桌面'),
    );
    var lines = asStringList(screenModel['screen_lines']);
    if (lines.isEmpty) lines = asStringList(phoneState['screen_lines']);
    final statusBar = asMap(apps['status_bar']);
    final vmApps = asMapList(asMap(apps['view_model'])['apps']);
    final List<Map<String, dynamic>> appsList = vmApps.isNotEmpty
        ? vmApps
        : [
            for (final a in asMapList(apps['apps']))
              {
                'id': asStr(a['id']),
                'name': asStr(a['name'], phoneAppLabel(asStr(a['id']))),
                'badge': 0,
              },
          ];
    final screen = WorldPhoneScreen(
      app: appId,
      view: view,
      title: title,
      lines: lines,
      time: asStr(
        statusBar['time'],
        asStr(asMap(env['time'])['time'], '--:--'),
      ),
      battery: asInt(statusBar['battery'], 78),
      wifi: asBool(statusBar['wifi'], true),
      held: held,
      apps: appsList,
      badges: asMap(apps['badges']),
    );
    final popups = asMapList(apps['popups']);
    final messages = asMapList(phone['messages']);
    final pending = asInt(phone['pending']);
    final unanswered = asInt(phone['unanswered']);
    final total = asInt(phone['total']);
    final phoneLoc = _locLabel(
      asStr(phone['location'], asStr(envPhone['location'], 'desk')),
    );

    return FeaturePanel(
      accent: GColors.mint,
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            '实时手机',
            subtitle: 'Phone Runtime · /apps · /api/phone',
            icon: Icons.smartphone_rounded,
            accent: GColors.mint,
            trailing: _PulseDot(color: held ? GColors.mint : GColors.sky),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 7,
            runSpacing: 7,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              PillBadge(
                held ? 'AI 手持中' : '在桌上 · $phoneLoc',
                icon: held
                    ? Icons.back_hand_rounded
                    : Icons.table_restaurant_rounded,
                color: held ? GColors.mint : GColors.sky,
                dense: true,
              ),
              _unreadBadge('qq', 'QQ'),
              _unreadBadge('bilibili', '哔哩哔哩'),
              _unreadBadge('browser', '浏览器'),
              if (pending > 0)
                PillBadge(
                  '待送达 $pending',
                  icon: Icons.mark_email_unread_rounded,
                  color: GColors.amber,
                  dense: true,
                ),
            ],
          ),
          const SizedBox(height: 14),
          Center(
            child: WorldPhoneFrame(
              key: const Key('world_phone_frame'),
              screen: screen,
              busyAction: _frameBusy,
              backKey: const Key('phone_back_btn'),
              homeKey: const Key('phone_nav_home'),
              onOpenApp: (id) {
                if (_busy != null) return;
                if (id != 'qq' && id != 'bilibili' && id != 'browser') return;
                _phoneAct(
                  'open_app',
                  {'app': id},
                  busyKey: 'phone:open_app:$id',
                  successText: '已打开 ${phoneAppLabel(id)}',
                );
              },
              onBack: () {
                if (_busy != null) return;
                _phoneAct(
                  'back',
                  const {},
                  busyKey: 'phone:back',
                  successText: '已返回上一级',
                );
              },
              onHome: () {
                if (_busy != null) return;
                _phoneAct(
                  'home',
                  const {},
                  busyKey: 'phone:home',
                  successText: '已返回手机桌面',
                );
              },
            ),
          ),
          const SizedBox(height: 14),
          if (popups.isNotEmpty) ...[
            for (final p in popups.take(4))
              _PopupCard(
                popup: p,
                busy: _busy != null,
                onDismiss: _dismissPopup,
              ),
            const SizedBox(height: 4),
          ],
          _buildDock(),
          const SizedBox(height: 16),
          Container(height: 1, color: Colors.white.withValues(alpha: 0.07)),
          const SizedBox(height: 14),
          const SectionHeader(
            '手机收件箱',
            subtitle: '外部消息先落在手机上 · 最多展示 8 条',
            icon: Icons.inbox_rounded,
            accent: GColors.sky,
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 7,
            runSpacing: 7,
            children: [
              PillBadge(
                '待送达 $pending',
                icon: Icons.schedule_send_rounded,
                color: pending > 0 ? GColors.amber : GColors.muted,
                dense: true,
              ),
              PillBadge(
                '待回复 $unanswered',
                icon: Icons.reply_rounded,
                color: unanswered > 0 ? GColors.mint : GColors.muted,
                dense: true,
              ),
              PillBadge(
                '累计 $total',
                icon: Icons.inbox_rounded,
                color: GColors.sky,
                dense: true,
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (messages.isEmpty)
            const EmptyStateView(
              icon: Icons.mark_email_unread_rounded,
              title: '收件箱为空',
              hint: '外部消息先落在手机上；AI 拿起手机（take phone / phone_look）后才会看到内容并回复。',
              accent: GColors.sky,
            )
          else
            Column(
              children: [
                for (final m in messages.take(8))
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: _MessageTile(message: m),
                  ),
              ],
            ),
          const SizedBox(height: 4),
          Text(
            asStr(phone['note'], '外部平台的消息先落在手机上；只有 AI 拿到手机后才会看到内容并触发回复。'),
            style: const TextStyle(
              fontSize: 10.8,
              color: GColors.muted,
              height: 1.5,
            ),
          ),
        ],
      ),
    );
  }

  Widget _unreadBadge(String id, String label) {
    final b = asMap(asMap(_appsData['badges'])[id]);
    final unread = asInt(b['unread']);
    final atMe = asInt(b['at_me']);
    final text = asStr(b['badge_text']);
    final hasNew = asBool(b['has_new']) || asBool(b['highlight']);
    final on = unread > 0 || atMe > 0 || text.isNotEmpty || hasNew;
    final color = on ? phoneAppColor(id) : GColors.muted;
    final suffix = [
      if (unread > 0) '$unread',
      if (atMe > 0) '@我 $atMe',
      if (text.isNotEmpty) text,
    ].join(' · ');
    return PillBadge(
      suffix.isEmpty ? '$label 0' : '$label $suffix',
      icon: phoneAppIcon(id),
      color: color,
      dense: true,
    );
  }

  Widget _buildDock() {
    final enabled = _busy == null;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Row(
          children: [
            Expanded(
              child: _DockButton(
                key: const Key('phone_home'),
                icon: Icons.home_rounded,
                label: '桌面',
                color: GColors.mint,
                loading: _busy == 'phone:home',
                onTap: enabled
                    ? () => _phoneAct(
                        'home',
                        const {},
                        busyKey: 'phone:home',
                        successText: '已返回手机桌面',
                      )
                    : null,
              ),
            ),
            Expanded(
              child: _DockButton(
                key: const Key('phone_open_qq'),
                icon: Icons.forum_rounded,
                label: 'QQ',
                color: GColors.sky,
                loading: _busy == 'phone:open_app:qq',
                onTap: enabled
                    ? () => _phoneAct(
                        'open_app',
                        {'app': 'qq'},
                        busyKey: 'phone:open_app:qq',
                        successText: '已打开 QQ',
                      )
                    : null,
              ),
            ),
            Expanded(
              child: _DockButton(
                key: const Key('phone_open_bilibili'),
                icon: Icons.live_tv_rounded,
                label: '哔哩哔哩',
                color: GColors.pink,
                loading: _busy == 'phone:open_app:bilibili',
                onTap: enabled
                    ? () => _phoneAct(
                        'open_app',
                        {'app': 'bilibili'},
                        busyKey: 'phone:open_app:bilibili',
                        successText: '已打开哔哩哔哩',
                      )
                    : null,
              ),
            ),
            Expanded(
              child: _DockButton(
                key: const Key('phone_open_browser'),
                icon: Icons.public_rounded,
                label: '浏览器',
                color: GColors.cyan,
                loading: _busy == 'phone:open_app:browser',
                onTap: enabled
                    ? () => _phoneAct(
                        'open_app',
                        {'app': 'browser'},
                        busyKey: 'phone:open_app:browser',
                        successText: '已打开手机浏览器',
                      )
                    : null,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _dismissPopup(Map<String, dynamic> popup) async {
    final id = asStr(popup['id']);
    if (id.isEmpty) return;
    await _phoneAct(
      'popup_dismiss',
      {'id': id},
      busyKey: 'phone:popup:$id',
      successText: '已忽略弹窗',
    );
  }

  // ------------------------------------------------------------------ body
  Widget _buildBodyCard() {
    final env = _env;
    final dyn = asMap(env['dynamic']);
    final body = asMap(dyn['body']);
    final nearby = asMapList(dyn['nearby']);
    final sleep = asMap(env['sleep']);
    final today = asMap(env['today']);
    final counts = asMap(today['counts']);
    final updated = asStr(body['updated_at']);
    final holding = asStr(body['holding']);
    final awake = asStr(body['awake_reason']);
    final lastTool = asStr(body['last_tool']);
    final phoneScreen = asStr(body['phone_screen'], 'home');
    final flags = <_BodyFlag>[
      _BodyFlag(
        '在床',
        asBool(body['in_bed']),
        Icons.king_bed_rounded,
        GColors.violet,
      ),
      _BodyFlag(
        '睡着',
        asBool(body['asleep']),
        Icons.nightlight_round,
        GColors.purple,
      ),
      _BodyFlag(
        '刷牙',
        asBool(body['teeth_brushed']),
        Icons.cleaning_services_rounded,
        GColors.sky,
      ),
      _BodyFlag(
        '洗脸',
        asBool(body['face_washed']),
        Icons.face_retouching_natural_rounded,
        GColors.cyan,
      ),
      _BodyFlag(
        '穿鞋',
        asBool(body['shoes_on']),
        Icons.checkroom_rounded,
        GColors.amber,
      ),
      _BodyFlag(
        '门开',
        asBool(body['door_open']),
        Icons.door_front_door_rounded,
        GColors.coral,
      ),
      _BodyFlag(
        '吃饭',
        asBool(body['ate']),
        Icons.restaurant_rounded,
        GColors.mint,
      ),
      _BodyFlag(
        holding.isEmpty ? '空手' : '手持 $holding',
        holding.isNotEmpty,
        Icons.back_hand_rounded,
        GColors.pink,
      ),
    ];
    return FeaturePanel(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            '身体与环境',
            subtitle: 'dynamic.body · 实时身体状态（亮起 = 当前成立）',
            icon: Icons.self_improvement_rounded,
            accent: GColors.mint,
            trailing: updated.isNotEmpty
                ? Text(
                    '更新 ${_fmtWhen(updated)}',
                    style: const TextStyle(
                      fontSize: 10.5,
                      color: GColors.muted,
                    ),
                  )
                : null,
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 7,
            runSpacing: 7,
            children: [for (final f in flags) _BodyChip(flag: f)],
          ),
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(12, 9, 12, 9),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.035),
              borderRadius: BorderRadius.circular(13),
              border: Border.all(color: Colors.white.withValues(alpha: 0.06)),
            ),
            child: Column(
              children: [
                WorldKeyValueHint(
                  icon: Icons.smartphone_rounded,
                  label: '手机屏幕',
                  value: _locLabel(phoneScreen),
                  accent: GColors.sky,
                ),
                const SizedBox(height: 6),
                WorldKeyValueHint(
                  icon: Icons.build_circle_rounded,
                  label: '最近工具',
                  value: lastTool.isEmpty ? '无' : lastTool,
                  accent: GColors.amber,
                ),
                const SizedBox(height: 6),
                WorldKeyValueHint(
                  icon: Icons.bolt_rounded,
                  label: '醒着原因',
                  value: awake.isEmpty ? '无（自然清醒）' : awake,
                  accent: GColors.cyan,
                ),
                const SizedBox(height: 6),
                WorldKeyValueHint(
                  icon: Icons.hotel_rounded,
                  label: '睡眠摘要',
                  value: asStr(sleep['brief'], '暂无记录'),
                  accent: GColors.violet,
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              const Icon(Icons.today_rounded, size: 14, color: GColors.mint),
              const SizedBox(width: 6),
              const Text(
                '今日活动',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: GColors.text,
                ),
              ),
              const SizedBox(width: 6),
              PillBadge(
                '第 ${asInt(today['day'], 1)} 天',
                color: GColors.mint,
                dense: true,
              ),
              const Spacer(),
              Text(
                _fmtDate(
                  asStr(today['date'], asStr(asMap(env['time'])['date'])),
                ),
                style: const TextStyle(fontSize: 10.3, color: GColors.muted),
              ),
            ],
          ),
          const SizedBox(height: 8),
          _ActivityBars(counts: counts),
          const SizedBox(height: 14),
          Row(
            children: [
              const Icon(
                Icons.location_on_rounded,
                size: 14,
                color: GColors.mint,
              ),
              const SizedBox(width: 6),
              const Text(
                '身边可见',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: GColors.text,
                ),
              ),
              const SizedBox(width: 6),
              PillBadge('${nearby.length} 项', color: GColors.mint, dense: true),
              const Spacer(),
              const Text(
                '动态 nearby',
                style: TextStyle(fontSize: 10.3, color: GColors.muted),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (nearby.isEmpty)
            const EmptyStateView(
              icon: Icons.location_off_rounded,
              title: '身边暂无物件',
              hint: '维护层同步后，附近可见的家具与道具会出现在这里。',
              accent: GColors.mint,
            )
          else
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final n in nearby)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: GColors.mint.withValues(alpha: 0.07),
                      borderRadius: BorderRadius.circular(9),
                      border: Border.all(
                        color: GColors.mint.withValues(alpha: 0.18),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _propIcon(asStr(n['kind'])),
                          size: 12,
                          color: GColors.mint.withValues(alpha: 0.9),
                        ),
                        const SizedBox(width: 5),
                        Text(
                          asStr(n['name'], asStr(n['id'])),
                          style: const TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: GColors.textSoft,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          _locLabel(asStr(n['location'])),
                          style: const TextStyle(
                            fontSize: 10,
                            color: GColors.muted,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ recent changes
  Widget _buildRecentCard() {
    final recent = asMapList(asMap(_env['dynamic'])['recent_changes']);
    return FeaturePanel(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            '最近变化',
            subtitle: 'dynamic.recent_changes · 环境与行动时间线',
            icon: Icons.history_rounded,
            accent: GColors.amber,
            trailing: PillBadge(
              '${recent.length} 条',
              color: GColors.amber,
              dense: true,
            ),
          ),
          const SizedBox(height: 10),
          if (recent.isEmpty)
            const EmptyStateView(
              icon: Icons.history_toggle_off_rounded,
              title: '暂无最近变化',
              hint: '世界动作或维护层更新后会出现在这里；当前环境保持平稳。',
              accent: GColors.amber,
            )
          else
            Column(
              children: [
                for (var i = 0; i < recent.length; i++)
                  _TimelineRow(item: recent[i], isLast: i == recent.length - 1),
              ],
            ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ world
  Widget _buildWorldCard() {
    final world = _world;
    final objects = asMapList(world['objects']);
    final observations = asMapList(world['observations']);
    final scene = asStr(world['scene'], asStr(_env['scene'], 'home'));
    return FeaturePanel(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            '世界物件与观察',
            subtitle: 'world.objects · world.observations · scene $scene',
            icon: Icons.inventory_2_rounded,
            accent: GColors.violet,
            trailing: Wrap(
              spacing: 6,
              children: [
                PillBadge(
                  '${objects.length} 物件',
                  color: GColors.violet,
                  dense: true,
                ),
                PillBadge(
                  '${observations.length} 观察',
                  color: GColors.cyan,
                  dense: true,
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          if (objects.isEmpty)
            const EmptyStateView(
              icon: Icons.category_outlined,
              title: '暂无世界物件',
              hint: '世界存储尚未同步物件清单。',
              accent: GColors.violet,
            )
          else
            LayoutBuilder(
              builder: (context, c) {
                final cols = c.maxWidth >= 520
                    ? 3
                    : (c.maxWidth >= 330 ? 2 : 1);
                final tileW = (c.maxWidth - 8 * (cols - 1)) / cols;
                return Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final o in objects)
                      SizedBox(
                        width: tileW,
                        child: _ObjectTile(object: o),
                      ),
                  ],
                );
              },
            ),
          const SizedBox(height: 16),
          Row(
            children: [
              const Icon(
                Icons.visibility_rounded,
                size: 14,
                color: GColors.cyan,
              ),
              const SizedBox(width: 6),
              const Text(
                '观察记录',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: GColors.text,
                ),
              ),
              const SizedBox(width: 6),
              const Text(
                'noticed = 已被注意',
                style: TextStyle(fontSize: 10.3, color: GColors.muted),
              ),
              const Spacer(),
              if (observations.length > 5)
                PillBadge(
                  '最近 5 / ${observations.length}',
                  color: GColors.cyan,
                  dense: true,
                ),
            ],
          ),
          const SizedBox(height: 8),
          if (observations.isEmpty)
            const EmptyStateView(
              icon: Icons.visibility_off_rounded,
              title: '暂无观察记录',
              hint: '环顾四周或执行世界动作后，观察会记录在这里。',
              accent: GColors.cyan,
            )
          else
            Column(
              children: [
                for (final o in observations.take(5))
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: _ObsRow(observation: o),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ props
  Widget _buildPropsCard() {
    final env = _env;
    final props = asMapList(env['props']);
    final fixed = asMap(env['fixed']);
    final anchors = asMapList(fixed['anchors']);
    final layout = asStr(fixed['layout']);
    return FeaturePanel(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            '环境道具与锚点',
            subtitle: 'environment.props · fixed.anchors · 固定锚点不随行动移动',
            icon: Icons.chair_rounded,
            accent: GColors.cyan,
            trailing: Wrap(
              spacing: 6,
              children: [
                PillBadge(
                  '${props.length} 道具',
                  color: GColors.cyan,
                  dense: true,
                ),
                PillBadge(
                  '${anchors.length} 锚点',
                  color: GColors.mint,
                  dense: true,
                ),
              ],
            ),
          ),
          if (layout.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
              decoration: BoxDecoration(
                color: GColors.mint.withValues(alpha: 0.055),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: GColors.mint.withValues(alpha: 0.16)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.only(top: 1),
                    child: Icon(
                      Icons.explore_rounded,
                      size: 14,
                      color: GColors.mint,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      layout,
                      style: const TextStyle(
                        fontSize: 11.3,
                        color: GColors.textSoft,
                        height: 1.55,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          if (props.isEmpty)
            const EmptyStateView(
              icon: Icons.chair_alt_rounded,
              title: '暂无道具数据',
              hint: '环境道具会在维护层同步后出现在这里。',
              accent: GColors.cyan,
            )
          else
            LayoutBuilder(
              builder: (context, c) {
                final cols = c.maxWidth >= 520
                    ? 3
                    : (c.maxWidth >= 320 ? 2 : 1);
                final tileW = (c.maxWidth - 8 * (cols - 1)) / cols;
                return Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final p in props)
                      SizedBox(
                        width: tileW,
                        child: _PropTile(prop: p),
                      ),
                  ],
                );
              },
            ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Small shared widgets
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
    this.accent = GColors.cyan,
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
          boxShadow: enabled && _hover
              ? [
                  BoxShadow(
                    color: accent.withValues(alpha: 0.18),
                    blurRadius: 16,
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

class _DockButton extends StatefulWidget {
  final IconData icon;
  final String label;
  final Color color;
  final bool loading;
  final VoidCallback? onTap;

  const _DockButton({
    super.key,
    required this.icon,
    required this.label,
    required this.color,
    this.loading = false,
    this.onTap,
  });

  @override
  State<_DockButton> createState() => _DockButtonState();
}

class _DockButtonState extends State<_DockButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null && !widget.loading;
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? widget.onTap : null,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 180),
              width: 46,
              height: 46,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: widget.color.withValues(
                  alpha: enabled ? (_hover ? 0.26 : 0.14) : 0.05,
                ),
                border: Border.all(
                  color: widget.color.withValues(
                    alpha: enabled ? (_hover ? 0.85 : 0.42) : 0.14,
                  ),
                ),
                boxShadow: enabled && _hover
                    ? [
                        BoxShadow(
                          color: widget.color.withValues(alpha: 0.36),
                          blurRadius: 16,
                          offset: const Offset(0, 4),
                        ),
                      ]
                    : null,
              ),
              child: widget.loading
                  ? Center(
                      child: SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: widget.color,
                        ),
                      ),
                    )
                  : Icon(
                      widget.icon,
                      size: 20,
                      color: enabled ? widget.color : GColors.muted,
                    ),
            ),
            const SizedBox(height: 6),
            Text(
              widget.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10.8,
                fontWeight: FontWeight.w600,
                color: enabled
                    ? (_hover ? GColors.text : GColors.textSoft)
                    : GColors.muted,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MiniStat extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;

  const _MiniStat({
    required this.icon,
    required this.label,
    required this.value,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: Colors.white.withValues(alpha: 0.07)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 11, color: GColors.textSoft.withValues(alpha: 0.8)),
          const SizedBox(width: 4),
          Text(
            '$label ',
            style: const TextStyle(fontSize: 10.3, color: GColors.muted),
          ),
          Text(
            value,
            style: const TextStyle(
              fontSize: 10.6,
              fontWeight: FontWeight.w700,
              color: GColors.textSoft,
            ),
          ),
        ],
      ),
    );
  }
}

class _ActivityBars extends StatelessWidget {
  final Map<String, dynamic> counts;

  const _ActivityBars({required this.counts});

  @override
  Widget build(BuildContext context) {
    final entries = <MapEntry<String, int>>[
      MapEntry('用餐', asInt(counts['meals'])),
      MapEntry('小憩', asInt(counts['naps'])),
      MapEntry('外出', asInt(counts['outings'])),
      MapEntry('用手机', asInt(counts['phone_uses'])),
      MapEntry('睡眠', asInt(counts['sleeps'])),
      MapEntry('深夜手机', asInt(counts['late_phone'])),
    ];
    var maxV = 1;
    for (final e in entries) {
      if (e.value > maxV) maxV = e.value;
    }
    return LayoutBuilder(
      builder: (context, c) {
        final cols = c.maxWidth >= 320 ? 2 : 1;
        final w = (c.maxWidth - 12 * (cols - 1)) / cols;
        return Wrap(
          spacing: 12,
          runSpacing: 8,
          children: [
            for (final e in entries)
              SizedBox(
                width: w,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          e.key,
                          style: const TextStyle(
                            fontSize: 10.8,
                            color: GColors.textSoft,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        const Spacer(),
                        Text(
                          '${e.value}',
                          style: TextStyle(
                            fontSize: 10.8,
                            fontWeight: FontWeight.w700,
                            color: e.value > 0 ? GColors.mint : GColors.muted,
                            fontFamily: 'Consolas',
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: TweenAnimationBuilder<double>(
                        tween: Tween<double>(begin: 0, end: e.value / maxV),
                        duration: const Duration(milliseconds: 650),
                        curve: Curves.easeOutCubic,
                        builder: (context, v, _) => LinearProgressIndicator(
                          value: v.clamp(0.0, 1.0),
                          minHeight: 5,
                          backgroundColor: Colors.white.withValues(
                            alpha: 0.065,
                          ),
                          valueColor: AlwaysStoppedAnimation<Color>(
                            e.value > 0
                                ? GColors.mint
                                : Colors.white.withValues(alpha: 0.12),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }
}

class _BodyFlag {
  final String label;
  final bool on;
  final IconData icon;
  final Color color;

  const _BodyFlag(this.label, this.on, this.icon, this.color);
}

class _BodyChip extends StatelessWidget {
  final _BodyFlag flag;

  const _BodyChip({required this.flag});

  @override
  Widget build(BuildContext context) {
    final c = flag.color;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 220),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: flag.on
            ? c.withValues(alpha: 0.16)
            : Colors.white.withValues(alpha: 0.028),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(
          color: flag.on
              ? c.withValues(alpha: 0.5)
              : Colors.white.withValues(alpha: 0.07),
        ),
        boxShadow: flag.on
            ? [
                BoxShadow(
                  color: c.withValues(alpha: 0.16),
                  blurRadius: 12,
                  offset: const Offset(0, 3),
                ),
              ]
            : null,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            flag.icon,
            size: 14,
            color: flag.on ? c : GColors.muted.withValues(alpha: 0.75),
          ),
          const SizedBox(width: 6),
          Text(
            flag.label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: flag.on ? GColors.text : GColors.muted,
            ),
          ),
          const SizedBox(width: 5),
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: flag.on ? c : Colors.white.withValues(alpha: 0.16),
            ),
          ),
        ],
      ),
    );
  }
}

class _PopupCard extends StatelessWidget {
  final Map<String, dynamic> popup;
  final bool busy;
  final void Function(Map<String, dynamic>) onDismiss;

  const _PopupCard({
    required this.popup,
    required this.busy,
    required this.onDismiss,
  });

  @override
  Widget build(BuildContext context) {
    final appId = asStr(popup['app'], 'qq');
    final color = phoneAppColor(appId);
    final id = asStr(popup['id']);
    final count = asInt(popup['count'], 1);
    final type = asStr(popup['type']);
    final typeLabel = switch (type) {
      'at_me' => '@我',
      'private' => '私聊',
      'group' => '群聊',
      'system' => '系统',
      _ => type.isEmpty ? '提醒' : type,
    };
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(10, 9, 6, 9),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            color.withValues(alpha: 0.16),
            Colors.white.withValues(alpha: 0.035),
          ],
        ),
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: color.withValues(alpha: 0.34)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.2),
              borderRadius: BorderRadius.circular(9),
              border: Border.all(color: color.withValues(alpha: 0.4)),
            ),
            child: Icon(phoneAppIcon(appId), size: 15, color: color),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        asStr(popup['title'], '应用提醒'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12.2,
                          fontWeight: FontWeight.w700,
                          color: GColors.text,
                        ),
                      ),
                    ),
                    if (count > 1) ...[
                      const SizedBox(width: 5),
                      PillBadge('×$count', color: color, dense: true),
                    ],
                    const SizedBox(width: 5),
                    PillBadge(typeLabel, color: color, dense: true),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  asStr(popup['body'], ''),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11.3,
                    color: GColors.textSoft,
                    height: 1.45,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  _fmtWhen(popup['created_at']),
                  style: const TextStyle(fontSize: 10, color: GColors.muted),
                ),
              ],
            ),
          ),
          Tooltip(
            message: '忽略该弹窗（popup_dismiss）',
            child: IconButton(
              key: id.isEmpty ? null : Key('phone_popup_dismiss_$id'),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 28, height: 28),
              onPressed: busy || id.isEmpty ? null : () => onDismiss(popup),
              icon: Icon(
                Icons.close_rounded,
                size: 15,
                color: GColors.muted.withValues(alpha: 0.85),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MessageTile extends StatelessWidget {
  final Map<String, dynamic> message;

  const _MessageTile({required this.message});

  @override
  Widget build(BuildContext context) {
    final platform = asStr(message['platform'], 'phone');
    final color = _platformColor(platform);
    final sender = asStr(message['sender'], asStr(message['user_id'], '未知发送者'));
    final content = asStr(message['content'], '（无内容）');
    final status = asStr(message['status'], 'pending');
    final statusColor = switch (status) {
      'pending' => GColors.amber,
      'delivered' => GColors.mint,
      'read' => GColors.sky,
      'answered' || 'replied' => GColors.cyan,
      'failed' => GColors.coral,
      _ => GColors.muted,
    };
    final statusLabel = switch (status) {
      'pending' => '待送达',
      'delivered' => '已送达',
      'read' => '已读',
      'answered' || 'replied' => '已回复',
      'failed' => '失败',
      _ => status,
    };
    final kind = asStr(message['kind']);
    return Container(
      padding: const EdgeInsets.fromLTRB(11, 9, 11, 10),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.035),
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: Colors.white.withValues(alpha: 0.065)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 5,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Container(
                width: 26,
                height: 26,
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: color.withValues(alpha: 0.35)),
                ),
                child: Icon(_platformIcon(platform), size: 13, color: color),
              ),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 190),
                child: Text(
                  sender,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12.3,
                    fontWeight: FontWeight.w700,
                    color: GColors.text,
                  ),
                ),
              ),
              PillBadge(_platformLabel(platform), color: color, dense: true),
              if (kind == 'notification')
                const PillBadge('通知', color: GColors.violet, dense: true),
              PillBadge(statusLabel, color: statusColor, dense: true),
            ],
          ),
          const SizedBox(height: 7),
          Text(
            content,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 12.3,
              color: GColors.textSoft,
              height: 1.5,
            ),
          ),
          const SizedBox(height: 5),
          Row(
            children: [
              Icon(
                Icons.schedule_rounded,
                size: 11,
                color: GColors.muted.withValues(alpha: 0.85),
              ),
              const SizedBox(width: 4),
              Text(
                _fmtWhen(message['received_at']),
                style: const TextStyle(fontSize: 10, color: GColors.muted),
              ),
              if (asStr(message['channel']).isNotEmpty) ...[
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    '渠道 ${asStr(message['channel'])}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 10, color: GColors.muted),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

class _ObjectTile extends StatelessWidget {
  final Map<String, dynamic> object;

  const _ObjectTile({required this.object});

  @override
  Widget build(BuildContext context) {
    final name = asStr(object['name'], asStr(object['id'], '未命名'));
    final type = asStr(object['type'], asStr(object['kind'], 'object'));
    final location = asStr(object['location'], 'unknown');
    final held = location == 'held';
    final stateText = _objectStateText(asMap(object['state']));
    final color = held
        ? GColors.mint
        : _propIcon(type) == Icons.restaurant_rounded
        ? GColors.amber
        : GColors.violet;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 9, 10, 9),
      decoration: BoxDecoration(
        color: held
            ? GColors.mint.withValues(alpha: 0.09)
            : Colors.white.withValues(alpha: 0.035),
        borderRadius: BorderRadius.circular(13),
        border: Border.all(
          color: held
              ? GColors.mint.withValues(alpha: 0.32)
              : Colors.white.withValues(alpha: 0.065),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(color: color.withValues(alpha: 0.32)),
                ),
                child: Icon(_objectIcon(type), size: 14, color: color),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12.2,
                        fontWeight: FontWeight.w700,
                        color: GColors.text,
                      ),
                    ),
                    Text(
                      '${_objectTypeLabel(type)} · ${held ? 'AI 手持' : _locLabel(location)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 10,
                        color: GColors.muted,
                      ),
                    ),
                  ],
                ),
              ),
              if (held) const PillBadge('手持', color: GColors.mint, dense: true),
            ],
          ),
          if (stateText.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              stateText,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 10.2,
                color: GColors.textSoft,
                height: 1.35,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ObsRow extends StatelessWidget {
  final Map<String, dynamic> observation;

  const _ObsRow({required this.observation});

  @override
  Widget build(BuildContext context) {
    final noticed = asBool(observation['noticed']);
    final source = asStr(observation['source'], 'world');
    final color = noticed ? GColors.cyan : GColors.muted;
    return Container(
      padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.032),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white.withValues(alpha: 0.06)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Icon(
              noticed ? Icons.visibility_rounded : Icons.visibility_off_rounded,
              size: 14,
              color: color,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  asStr(observation['text'], '（无描述）'),
                  style: const TextStyle(
                    fontSize: 12,
                    color: GColors.textSoft,
                    height: 1.5,
                  ),
                ),
                const SizedBox(height: 5),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    PillBadge(
                      _sourceLabel(source),
                      color: GColors.cyan,
                      dense: true,
                    ),
                    PillBadge(
                      noticed ? '已注意' : '未注意',
                      color: noticed ? GColors.mint : GColors.muted,
                      dense: true,
                    ),
                    if (observation['salience'] is num)
                      Text(
                        '显著度 ${asDouble(observation['salience']).toStringAsFixed(2)}',
                        style: const TextStyle(
                          fontSize: 10,
                          color: GColors.muted,
                        ),
                      ),
                    Text(
                      _fmtWhen(observation['created_at']),
                      style: const TextStyle(
                        fontSize: 10,
                        color: GColors.muted,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _TimelineRow extends StatelessWidget {
  final Map<String, dynamic> item;
  final bool isLast;

  const _TimelineRow({required this.item, required this.isLast});

  @override
  Widget build(BuildContext context) {
    final topic = asStr(item['topic']);
    final summary = asStr(item['summary'], '（无摘要）');
    final color = _topicColor(topic);
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 20,
            child: Column(
              children: [
                Container(
                  width: 9,
                  height: 9,
                  margin: const EdgeInsets.only(top: 4),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: color,
                    boxShadow: [
                      BoxShadow(
                        color: color.withValues(alpha: 0.55),
                        blurRadius: 8,
                      ),
                    ],
                  ),
                ),
                if (!isLast)
                  Expanded(
                    child: Container(
                      width: 1.5,
                      margin: const EdgeInsets.symmetric(vertical: 3),
                      color: color.withValues(alpha: 0.22),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(bottom: isLast ? 0 : 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      PillBadge(_topicLabel(topic), color: color, dense: true),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          _fmtWhen(item['at']),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 10.3,
                            color: GColors.muted,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  Text(
                    summary,
                    style: const TextStyle(
                      fontSize: 12.2,
                      color: GColors.textSoft,
                      height: 1.5,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PropTile extends StatelessWidget {
  final Map<String, dynamic> prop;

  const _PropTile({required this.prop});

  @override
  Widget build(BuildContext context) {
    final name = asStr(prop['name'], asStr(prop['id'], '未命名'));
    final kind = asStr(prop['kind'], 'prop');
    final location = asStr(prop['location'], '');
    final fixed = asBool(prop['fixed']);
    final color = _propColor(kind);
    return Container(
      padding: const EdgeInsets.fromLTRB(9, 8, 9, 8),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.032),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white.withValues(alpha: 0.06)),
      ),
      child: Row(
        children: [
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(9),
              border: Border.all(color: color.withValues(alpha: 0.3)),
            ),
            child: Icon(_propIcon(kind), size: 15, color: color),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: GColors.text,
                        ),
                      ),
                    ),
                    if (fixed) ...[
                      const SizedBox(width: 4),
                      const Icon(
                        Icons.push_pin_rounded,
                        size: 11,
                        color: GColors.muted,
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  '${_propKindLabel(kind)} · ${_locLabel(location)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 10, color: GColors.muted),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Pure helpers
// ---------------------------------------------------------------------------

String _errText(Object e) {
  final s = e.toString();
  return s.startsWith('Exception: ') ? s.substring(11) : s;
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

String _fmtDate(String date) {
  final parts = date.split('-');
  if (parts.length == 3) {
    return '${parts[0]} 年 ${int.tryParse(parts[1]) ?? parts[1]} 月 ${int.tryParse(parts[2]) ?? parts[2]} 日';
  }
  return date;
}

IconData _sceneIcon(String location) {
  switch (location) {
    case 'kitchen':
      return Icons.kitchen_rounded;
    case 'bedroom':
      return Icons.king_bed_rounded;
    case 'bathroom':
      return Icons.water_drop_rounded;
    case 'door':
      return Icons.door_front_door_rounded;
    case 'desk':
      return Icons.table_restaurant_rounded;
    case 'room':
      return Icons.chair_rounded;
    default:
      return Icons.home_rounded;
  }
}

IconData _weatherIcon(String condition) {
  if (condition.contains('雷')) return Icons.thunderstorm_rounded;
  if (condition.contains('雪')) return Icons.ac_unit_rounded;
  if (condition.contains('雨')) return Icons.water_drop_rounded;
  if (condition.contains('云') || condition.contains('阴')) {
    return Icons.wb_cloudy_rounded;
  }
  if (condition.contains('晴')) return Icons.wb_sunny_rounded;
  return Icons.cloud_rounded;
}

IconData _propIcon(String kind) {
  switch (kind) {
    case 'furniture':
      return Icons.chair_rounded;
    case 'fixture':
      return Icons.lightbulb_outline_rounded;
    case 'door':
      return Icons.door_front_door_rounded;
    case 'food':
      return Icons.restaurant_rounded;
    case 'object':
      return Icons.inventory_2_rounded;
    default:
      return Icons.category_rounded;
  }
}

Color _propColor(String kind) {
  switch (kind) {
    case 'furniture':
      return GColors.violet;
    case 'fixture':
      return GColors.cyan;
    case 'door':
      return GColors.coral;
    case 'food':
      return GColors.amber;
    case 'object':
      return GColors.sky;
    default:
      return GColors.mint;
  }
}

String _propKindLabel(String kind) {
  switch (kind) {
    case 'furniture':
      return '家具';
    case 'fixture':
      return '设施';
    case 'door':
      return '门';
    case 'food':
      return '食物';
    case 'object':
      return '物件';
    case 'container':
      return '容器';
    case 'prop':
      return '道具';
    default:
      return kind;
  }
}

IconData _objectIcon(String type) => _propIcon(type);

String _objectTypeLabel(String type) {
  switch (type) {
    case 'furniture':
      return '家具';
    case 'object':
      return '物件';
    case 'food':
      return '食物';
    case 'container':
      return '容器';
    default:
      return _propKindLabel(type);
  }
}

String _objectStateText(Map<String, dynamic> state) {
  if (state.isEmpty) return '';
  final out = <String>[];
  if (state.containsKey('made')) out.add(asBool(state['made']) ? '已铺好' : '未铺');
  if (state.containsKey('open')) out.add(asBool(state['open']) ? '翻开' : '合上');
  if (state.containsKey('clean')) {
    out.add(asBool(state['clean']) ? '干净' : '待清理');
  }
  if (state.containsKey('fresh')) {
    out.add(asBool(state['fresh']) ? '新鲜' : '不新鲜');
  }
  if (asBool(state['cooking'])) out.add('烹饪中');
  if (asBool(state['rested'])) out.add('已休息');
  final contents = state['contents'];
  if (contents is List && contents.isNotEmpty) {
    out.add('内含 ${contents.join('、')}');
  }
  return out.join(' · ');
}

String _locLabel(String loc) {
  switch (loc) {
    case 'room':
      return '房间';
    case 'kitchen':
      return '厨房';
    case 'bedroom':
      return '卧室';
    case 'bathroom':
      return '洗手间';
    case 'door':
      return '玄关';
    case 'desk':
      return '书桌';
    case 'held':
      return 'AI 手持';
    case 'fridge':
      return '冰箱';
    case 'pot':
      return '锅';
    case 'home':
      return '桌面';
    case 'app':
      return '应用前台';
    case 'chat':
      return '聊天界面';
    case 'on':
      return '亮屏';
    case '':
      return '—';
    default:
      return loc;
  }
}

Color _platformColor(String platform) {
  switch (platform.toLowerCase()) {
    case 'qq':
      return GColors.sky;
    case 'bilibili':
      return GColors.pink;
    case 'wechat':
      return GColors.mint;
    case 'telegram':
      return GColors.cyan;
    case 'discord':
      return GColors.violet;
    case 'sms':
      return GColors.amber;
    default:
      return GColors.sky;
  }
}

IconData _platformIcon(String platform) {
  switch (platform.toLowerCase()) {
    case 'qq':
      return Icons.forum_rounded;
    case 'bilibili':
      return Icons.live_tv_rounded;
    case 'wechat':
      return Icons.chat_bubble_rounded;
    case 'telegram':
      return Icons.send_rounded;
    case 'discord':
      return Icons.forum_rounded;
    case 'sms':
      return Icons.sms_rounded;
    default:
      return Icons.chat_bubble_outline_rounded;
  }
}

String _platformLabel(String platform) {
  switch (platform.toLowerCase()) {
    case 'qq':
      return 'QQ';
    case 'bilibili':
      return '哔哩哔哩';
    case 'wechat':
      return '微信';
    case 'telegram':
      return 'Telegram';
    case 'discord':
      return 'Discord';
    case 'sms':
      return '短信';
    default:
      return platform;
  }
}

String _sourceLabel(String source) {
  switch (source) {
    case 'world_executed':
      return '世界执行';
    case 'ext_world':
      return '外部世界';
    case 'maintenance':
      return '维护层';
    case 'phone':
      return '手机';
    default:
      return source;
  }
}

Color _topicColor(String topic) {
  switch (topic) {
    case 'world_action':
      return GColors.mint;
    case 'maintenance_result':
      return GColors.violet;
    case 'prop_registered':
      return GColors.amber;
    case 'maintenance_action':
      return GColors.cyan;
    default:
      return GColors.sky;
  }
}

String _topicLabel(String topic) {
  switch (topic) {
    case 'world_action':
      return '世界动作';
    case 'maintenance_result':
      return '环境变化';
    case 'prop_registered':
      return '道具注册';
    case 'maintenance_action':
      return '维护动作';
    default:
      return topic.isEmpty ? '变化' : topic;
  }
}
