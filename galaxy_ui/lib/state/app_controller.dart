import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/data/repositories/galaxy_repository.dart';

enum ToastKind { info, success, warning, error }

class ToastMessage {
  final String id;
  final String text;
  final ToastKind kind;
  final String? actionLabel;
  final VoidCallback? onAction;
  final DateTime createdAt;

  ToastMessage({
    required this.id,
    required this.text,
    required this.kind,
    this.actionLabel,
    this.onAction,
  }) : createdAt = DateTime.now();
}

class NavDestination {
  final String id;
  final String label;
  final String caption;
  final IconData icon;
  final String shortcut;

  const NavDestination({
    required this.id,
    required this.label,
    required this.caption,
    required this.icon,
    required this.shortcut,
  });
}

/// Global UI state shared across all feature views:
/// navigation, live service health, toasts, layout persistence and refresh.
class AppController extends ChangeNotifier {
  final GalaxyRepository repo;

  AppController({GalaxyRepository? repository}) : repo = repository ?? GalaxyRepository();

  static const List<NavDestination> destinations = [
    NavDestination(id: 'overview', label: '总览', caption: 'Overview', icon: Icons.grid_view_rounded, shortcut: '1'),
    NavDestination(id: 'users', label: '用户管理', caption: 'People & Relations', icon: Icons.people_alt_rounded, shortcut: '2'),
    NavDestination(id: 'memory', label: '记忆与知识', caption: 'Memory & Knowledge', icon: Icons.auto_awesome_mosaic_rounded, shortcut: '3'),
    NavDestination(id: 'persona', label: '人格与心智', caption: 'Persona & Mind', icon: Icons.fingerprint_rounded, shortcut: '4'),
    NavDestination(id: 'world', label: '世界与手机', caption: 'World & Phone', icon: Icons.smartphone_rounded, shortcut: '5'),
    NavDestination(id: 'qq', label: 'QQ 桥接', caption: 'QQ Bridge', icon: Icons.forum_rounded, shortcut: '6'),
    NavDestination(id: 'models', label: '模型与代理', caption: 'Models & Agents', icon: Icons.hub_rounded, shortcut: '7'),
    NavDestination(id: 'system', label: '系统与事件', caption: 'System & Events', icon: Icons.monitor_heart_rounded, shortcut: '8'),
  ];

  int _tabIndex = 0;
  String? _focusUserKey;
  String? _globalQuery;
  bool _sidebarCollapsed = false;
  bool _commandPaletteOpen = false;
  bool _started = false;
  bool _refreshing = false;
  int _refreshTick = 0;
  int _layoutResetTick = 0;
  static const String newUserSignal = '__new_user__';

  Map<String, dynamic> _status = const {};
  bool _statusLoading = true;
  bool _statusError = false;
  String _statusErrorText = '';
  DateTime? _lastStatusAt;

  final List<ToastMessage> _toasts = [];
  Timer? _healthTimer;
  int _toastSeq = 0;

  // ------------------------------------------------------------------ getters
  int get tabIndex => _tabIndex;
  String get tabId => destinations[_tabIndex.clamp(0, destinations.length - 1)].id;
  NavDestination get destination => destinations[_tabIndex.clamp(0, destinations.length - 1)];
  String? get focusUserKey => _focusUserKey;
  String? get globalQuery => _globalQuery;
  bool get sidebarCollapsed => _sidebarCollapsed;
  bool get commandPaletteOpen => _commandPaletteOpen;
  bool get refreshing => _refreshing;
  int get refreshTick => _refreshTick;
  int get layoutResetTick => _layoutResetTick;
  Map<String, dynamic> get status => _status;
  bool get statusLoading => _statusLoading;
  bool get statusError => _statusError;
  String get statusErrorText => _statusErrorText;
  DateTime? get lastStatusAt => _lastStatusAt;
  List<ToastMessage> get toasts => List.unmodifiable(_toasts);

  bool get hubHealthy => _serviceHealthy('hub');
  bool get phoneHealthy => _serviceHealthy('phone_runtime');
  bool get qqHealthy => _serviceHealthy('qq_bridge');
  bool get gatewayHealthy => _status.isNotEmpty && !_statusError;

  bool _serviceHealthy(String key) {
    final svc = _status[key];
    return svc is Map && svc['healthy'] == true;
  }

  Map<String, dynamic> get hubInfo => _status['hub'] is Map ? Map<String, dynamic>.from(_status['hub'] as Map) : const {};
  Map<String, dynamic> get phoneInfo =>
      _status['phone_runtime'] is Map ? Map<String, dynamic>.from(_status['phone_runtime'] as Map) : const {};
  Map<String, dynamic> get qqInfo =>
      _status['qq_bridge'] is Map ? Map<String, dynamic>.from(_status['qq_bridge'] as Map) : const {};

  // ------------------------------------------------------------------ lifecycle
  void start() {
    if (_started) return;
    _started = true;
    refreshStatus();
    _healthTimer = Timer.periodic(const Duration(seconds: 8), (_) => refreshStatus(silent: true));
  }

  @override
  void dispose() {
    _healthTimer?.cancel();
    repo.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------------ navigation
  void selectTab(int index) {
    final clamped = index.clamp(0, destinations.length - 1);
    if (clamped == _tabIndex) return;
    _tabIndex = clamped;
    _focusUserKey = null;
    notifyListeners();
  }

  void selectTabById(String id) {
    final idx = destinations.indexWhere((d) => d.id == id);
    if (idx >= 0) selectTab(idx);
  }

  void openUser(String profileKey) {
    _focusUserKey = profileKey;
    _tabIndex = 1;
    notifyListeners();
  }

  void searchUsers(String query) {
    final q = query.trim();
    _globalQuery = q.isEmpty ? null : q;
    _tabIndex = 1;
    _focusUserKey = null;
    notifyListeners();
  }

  void resetLayouts() {
    _layoutResetTick++;
    notifyListeners();
    toast('已重置界面布局（拖拽位置与卡片顺序）', kind: ToastKind.success);
  }

  void clearFocusUser() {
    if (_focusUserKey == null) return;
    _focusUserKey = null;
    notifyListeners();
  }

  void setGlobalQuery(String? q) {
    final next = (q == null || q.trim().isEmpty) ? null : q.trim();
    if (next == _globalQuery) return;
    _globalQuery = next;
    notifyListeners();
  }

  void toggleSidebar() {
    _sidebarCollapsed = !_sidebarCollapsed;
    notifyListeners();
  }

  void setCommandPaletteOpen(bool open) {
    if (_commandPaletteOpen == open) return;
    _commandPaletteOpen = open;
    notifyListeners();
  }

  // ------------------------------------------------------------------ health / refresh
  Future<void> refreshStatus({bool silent = false}) async {
    try {
      final s = await repo.fetchStandaloneStatus();
      _status = s;
      _statusError = false;
      _statusErrorText = '';
      _lastStatusAt = DateTime.now();
    } catch (e) {
      if (!silent || _status.isEmpty) {
        _statusError = true;
        _statusErrorText = e.toString();
      }
    }
    _statusLoading = false;
    notifyListeners();
  }

  Future<void> refreshAll() async {
    if (_refreshing) return;
    _refreshing = true;
    notifyListeners();
    _refreshTick++;
    try {
      await refreshStatus();
    } finally {
      _refreshing = false;
      notifyListeners();
    }
  }

  // ------------------------------------------------------------------ layout persistence
  Future<Map<String, dynamic>> loadLayout(String id) async {
    try {
      return await repo.loadLayout(id);
    } catch (_) {
      return const {};
    }
  }

  Future<void> saveLayout(String id, Map<String, dynamic> data) async {
    try {
      await repo.saveLayout(id, data);
    } catch (_) {
      // Layout persistence is best-effort; local state still works this session.
    }
  }

  // ------------------------------------------------------------------ toasts
  void toast(
    String text, {
    ToastKind kind = ToastKind.info,
    String? actionLabel,
    VoidCallback? onAction,
    Duration duration = const Duration(milliseconds: 4200),
  }) {
    final msg = ToastMessage(
      id: 'toast_${_toastSeq++}',
      text: text,
      kind: kind,
      actionLabel: actionLabel,
      onAction: onAction,
    );
    _toasts.add(msg);
    if (_toasts.length > 4) _toasts.removeAt(0);
    notifyListeners();
    Timer(duration, () => dismissToast(msg.id));
  }

  void dismissToast(String id) {
    final before = _toasts.length;
    _toasts.removeWhere((t) => t.id == id);
    if (_toasts.length != before) notifyListeners();
  }
}
