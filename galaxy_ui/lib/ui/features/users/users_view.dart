import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/dialogs.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';
import 'package:galaxy_ui/ui/features/users/star_map.dart';
import 'package:galaxy_ui/ui/features/users/user_detail_panel.dart';
import 'package:galaxy_ui/ui/features/users/user_editor_dialog.dart';
import 'package:galaxy_ui/ui/features/users/user_widgets.dart';
import 'package:galaxy_ui/ui/features/users/users_controller.dart';

class UsersView extends StatefulWidget {
  const UsersView({super.key});

  @override
  State<UsersView> createState() => _UsersViewState();
}

class _UsersViewState extends State<UsersView> {
  UsersController? _c;
  final TextEditingController _search = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  final FocusNode _pageFocus = FocusNode(debugLabel: 'users_page');

  int _lastRefreshTick = -1;
  int _lastResetTick = -1;
  String? _lastGlobalQuery;
  bool _openingDialog = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.of(context, listen: false);
    if (_c == null) {
      _c = UsersController(app: app)..addListener(_onControllerChanged);
      _lastRefreshTick = app.refreshTick;
      _lastResetTick = app.layoutResetTick;
      _lastGlobalQuery = app.globalQuery;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _c?.init();
        _applySignals(app);
      });
    } else {
      _applySignals(app);
    }
  }

  void _onControllerChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _applySignals(AppController app) {
    final c = _c;
    if (c == null || !mounted) return;
    if (app.refreshTick != _lastRefreshTick) {
      _lastRefreshTick = app.refreshTick;
      c.refresh();
    }
    if (app.layoutResetTick != _lastResetTick) {
      _lastResetTick = app.layoutResetTick;
      c.resetLayout();
    }
    if (app.globalQuery != _lastGlobalQuery) {
      _lastGlobalQuery = app.globalQuery;
      final q = app.globalQuery ?? '';
      if (_search.text != q) _search.text = q;
      if (c.query != q) c.setQuery(q);
    }
    final focus = app.focusUserKey;
    if (focus != null && !_openingDialog) {
      _openingDialog = true;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        if (focus == AppController.newUserSignal) {
          app.clearFocusUser();
          await _openEditor(null);
        } else {
          final key = c.resolveKey(focus) ?? focus;
          c.select(key);
          app.clearFocusUser();
        }
        _openingDialog = false;
      });
    }
  }

  @override
  void dispose() {
    _c?.removeListener(_onControllerChanged);
    _c?.disposeController();
    _c?.dispose();
    _search.dispose();
    _searchFocus.dispose();
    _pageFocus.dispose();
    super.dispose();
  }

  bool _isTyping() {
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx == null) return false;
    return ctx.widget is EditableText || ctx.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final c = _c;
    if (c == null) return KeyEventResult.ignored;
    final k = event.logicalKey;
    if (k == LogicalKeyboardKey.escape) {
      if (_isTyping()) {
        _searchFocus.unfocus();
        return KeyEventResult.handled;
      }
      if (c.selectedKeys.isNotEmpty) {
        c.clearMultiSelection();
        return KeyEventResult.handled;
      }
      if (c.selectedKey != null) {
        c.select(null);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (_isTyping()) return KeyEventResult.ignored;
    if (k == LogicalKeyboardKey.keyN) {
      _openEditor(null);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.slash) {
      _searchFocus.requestFocus();
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.keyG) {
      final order = ['map', 'cards', 'list'];
      final idx = order.indexOf(c.viewMode);
      c.setViewMode(order[(idx + 1) % order.length]);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _openEditor(UserProfile? existing) async {
    final c = _c;
    if (c == null) return;
    final saved = await showUserEditorDialog(context, c, existing: existing);
    if (saved == true && mounted) {
      _pageFocus.requestFocus();
    }
  }

  Future<void> _openFocus() async {
    final c = _c;
    if (c == null || c.selectedKey == null) return;
    await showUserFocusModal(context, c);
  }

  Future<void> _pickGroupFor(List<String> keys) async {
    final c = _c;
    if (c == null) return;
    final g = await showGalaxyPrompt(
      context,
      title: '移动到分组',
      message: '为选中的 ${keys.length} 位用户指定分组（可输入新分组名）',
      hint: '例如：项目组 / 家人 / 游戏搭子',
      initialValue: c.quickGroups.isNotEmpty ? '' : '',
      confirmLabel: '移动',
    );
    if (g != null && g.trim().isNotEmpty) {
      await c.moveToGroup(keys, g.trim());
    }
  }

  Future<void> _promptTag({required bool add}) async {
    final c = _c!;
    final tag = await showGalaxyPrompt(
      context,
      title: add ? '批量添加标签' : '批量移除标签',
      message: add ? '为已选的 ${c.selectedKeys.length} 位用户添加同一个标签' : '从已选的 ${c.selectedKeys.length} 位用户移除指定标签',
      hint: '输入标签名，例如：游戏搭子',
      confirmLabel: add ? '添加标签' : '移除标签',
    );
    if (tag != null && tag.trim().isNotEmpty) {
      await c.runBatch(add ? 'tag' : 'untag', tag: tag.trim());
    }
  }

  Future<void> _archiveSelected() async {
    final c = _c!;
    final n = c.selectedKeys.length;
    final ok = await showGalaxyConfirm(
      context,
      title: '归档 $n 位用户？',
      message: '归档后这些用户会从默认列表中隐藏，历史消息与资料不变；可在左侧「显示已归档」中查看或取消归档。',
      confirmLabel: '归档',
      icon: Icons.archive_rounded,
    );
    if (ok) await c.runBatch('archive');
  }

  @override
  Widget build(BuildContext context) {
    final c = _c;
    if (c == null) {
      return const Padding(padding: EdgeInsets.all(24), child: SkeletonPanel(rows: 6));
    }
    final size = MediaQuery.sizeOf(context);
    final panelWidth = size.width >= 1600 ? 412.0 : (size.width >= 1320 ? 380.0 : 336.0);

    return Focus(
      focusNode: _pageFocus,
      autofocus: true,
      onKeyEvent: _onKey,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            UsersSidebar(controller: c, onNewUser: () => _openEditor(null)),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _UsersToolbar(
                    controller: c,
                    searchController: _search,
                    searchFocus: _searchFocus,
                    onRefresh: () async {
                      await c.refresh();
                      if (mounted) {
                        AppScope.of(context, listen: false).toast('用户目录已刷新', kind: ToastKind.success);
                      }
                    },
                    onNew: () => _openEditor(null),
                  ),
                  if (c.selectedKeys.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    _SelectionBar(
                      controller: c,
                      onMove: () {
                        final keys = c.selectedKeys.toList();
                        showDialog<void>(
                          context: context,
                          builder: (ctx) => _MoveGroupDialog(
                            groups: c.quickGroups.map((g) => g.name).toList(),
                            count: keys.length,
                            onPick: (g) async {
                              Navigator.of(ctx).pop();
                              await c.runBatch('set_group', keys: keys, groupLabel: g);
                            },
                          ),
                        );
                      },
                      onAddTag: () => _promptTag(add: true),
                      onRemoveTag: () => _promptTag(add: false),
                      onStar: () => c.runBatch('star'),
                      onPin: () => c.runBatch('pin'),
                      onArchive: _archiveSelected,
                      onClear: c.clearMultiSelection,
                      onSelectAll: c.selectAllVisible,
                    ),
                  ],
                  const SizedBox(height: 10),
                  Expanded(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(child: _buildMain(c)),
                        if (c.selectedKey != null) ...[
                          const SizedBox(width: 12),
                          SizedBox(
                            width: panelWidth,
                            child: UserDetailPanel(
                              controller: c,
                              onClose: () => c.select(null),
                              onEdit: () => _openEditor(c.selectedDetailUser ?? c.selectedUser),
                              onOpenFocus: _openFocus,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMain(UsersController c) {
    if (c.loading && c.items.isEmpty) {
      return Container(
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(borderRadius: BorderRadius.circular(20), color: kDesktopMinimal ? const Color(0xCC0E1013) : const Color(0x660D1730), border: Border.all(color: Colors.white.withValues(alpha: kDesktopMinimal ? 0.06 : 0.06))),
        child: const SingleChildScrollView(child: SkeletonPanel(rows: 6, rowHeight: 72)),
      );
    }
    if (c.error != null && c.items.isEmpty) {
      return ErrorRetryView(
        title: '用户目录加载失败',
        message: '${c.error}\n\n请确认星核 Hub（:18093）与独立网关是否正在运行。',
        onRetry: () => c.load(initial: true),
      );
    }
    if (c.items.isEmpty) {
      return EmptyStateView(
        icon: c.hasActiveFilters ? Icons.search_off_rounded : Icons.people_outline_rounded,
        title: c.hasActiveFilters ? '没有匹配的用户' : '还没有用户档案',
        hint: c.hasActiveFilters ? '试试调整搜索关键词、分组、平台或标签筛选条件。' : '点击「新建用户档案」添加第一位联系人；QQ 消息接入后会自动发现好友与群聊。',
        action: c.hasActiveFilters
            ? GradientButton(label: '清除全部筛选', icon: Icons.filter_alt_off_rounded, primary: true, onPressed: c.clearFilters)
            : GradientButton(label: '新建用户档案', icon: Icons.person_add_alt_1_rounded, primary: true, onPressed: () => _openEditor(null)),
      );
    }

    final filterKey = '${c.viewMode}_${c.groupFilter}_${c.platformFilter}_${c.tagFilter}_${c.query}_${c.showArchived}';

    Widget content;
    switch (c.viewMode) {
      case 'cards':
        content = _buildCards(c);
        break;
      case 'list':
        content = _buildList(c);
        break;
      default:
        content = StarMapCanvas(
          key: ValueKey('star_map_$filterKey'),
          users: c.items,
          positions: c.positions,
          selectedKey: c.selectedKey,
          selectedKeys: c.selectedKeys,
          quickGroups: c.quickGroups,
          onSelect: c.select,
          onMoveNode: c.moveNode,
          onOpenFocus: (key) {
            c.select(key);
            _openFocus();
          },
          onDropGroup: (keys, group) => c.moveToGroup(keys, group),
          onDropAction: (keys, action) {
            if (action == 'star') c.runBatch('star', keys: keys);
            if (action == 'pin') c.runBatch('pin', keys: keys);
          },
          onPickGroup: _pickGroupFor,
        );
    }

    return ClipRRect(
      borderRadius: BorderRadius.circular(20),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: Colors.white.withValues(alpha: 0.07)),
          color: kDesktopMinimal ? const Color(0xCC0E1013) : const Color(0x590A1126),
        ),
        child: Stack(
          children: [
            Positioned.fill(child: content),
            Positioned(
              left: 12,
              top: 12,
              child: IgnorePointer(
                child: _CountBadge(total: c.items.length, unread: c.unreadTotal, loading: c.saving),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCards(UsersController c) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        final cols = (w / 285).floor().clamp(1, 5);
        const gap = 12.0;
        final cardW = (w - 32 - gap * (cols - 1)) / cols;
        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 44, 16, 16),
          child: Wrap(
            spacing: gap,
            runSpacing: gap,
            children: [
              for (final u in c.items)
                SizedBox(
                  width: cardW,
                  child: UserCard(
                    key: Key('user_card_${u.profileKey}'),
                    user: u,
                    selected: c.selectedKey == u.profileKey,
                    multiSelected: c.isMultiSelected(u.profileKey),
                    dragKeys: c.isMultiSelected(u.profileKey) && c.selectedKeys.length > 1 ? c.selectedKeys.toList() : [u.profileKey],
                    onTap: () => c.select(u.profileKey),
                    onDoubleTap: () {
                      c.select(u.profileKey);
                      _openFocus();
                    },
                    onToggleSelect: () => c.toggleMultiSelect(u.profileKey),
                    onToggleFlag: (field, value) => c.toggleFlag(u.profileKey, field, value),
                    onOpenFocus: () {
                      c.select(u.profileKey);
                      _openFocus();
                    },
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildList(UsersController c) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 44, 18, 6),
          child: Row(
            children: const [
              SizedBox(width: 32),
              SizedBox(width: 26),
              Text('用户', style: TextStyle(fontSize: 10, color: GColors.muted, fontWeight: FontWeight.w600)),
              Spacer(),
              Text('拖拽手柄排序 · 双击行放大 · 勾选多选后拖到左侧分组/标签', style: TextStyle(fontSize: 9.5, color: GColors.muted)),
            ],
          ),
        ),
        Expanded(
          child: ReorderableListView.builder(
            padding: const EdgeInsets.fromLTRB(12, 2, 12, 14),
            buildDefaultDragHandles: false,
            itemCount: c.items.length,
            onReorder: c.reorderVisible,
            proxyDecorator: (child, index, animation) {
              return AnimatedBuilder(
                animation: animation,
                builder: (context, _) {
                  final t = Curves.easeOutCubic.transform(animation.value);
                  return Transform.scale(
                    scale: 1 + 0.012 * t,
                    child: Material(
                      color: Colors.transparent,
                      elevation: 8 * t,
                      shadowColor: Colors.black,
                      child: child,
                    ),
                  );
                },
              );
            },
            itemBuilder: (context, index) {
              final u = c.items[index];
              return UserListRow(
                key: ValueKey('list_${u.profileKey}'),
                index: index,
                user: u,
                selected: c.selectedKey == u.profileKey,
                multiSelected: c.isMultiSelected(u.profileKey),
                onTap: () => c.select(u.profileKey),
                onDoubleTap: () {
                  c.select(u.profileKey);
                  _openFocus();
                },
                onToggleSelect: () => c.toggleMultiSelect(u.profileKey),
                onToggleFlag: (field, value) => c.toggleFlag(u.profileKey, field, value),
                onOpenFocus: () {
                  c.select(u.profileKey);
                  _openFocus();
                },
              );
            },
          ),
        ),
      ],
    );
  }
}

class _CountBadge extends StatelessWidget {
  final int total;
  final int unread;
  final bool loading;
  const _CountBadge({required this.total, required this.unread, required this.loading});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: kDesktopMinimal ? const Color(0xE614161A) : const Color(0xCC0C152D),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white.withValues(alpha: 0.09)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (loading)
            const Padding(
              padding: EdgeInsets.only(right: 6),
              child: SizedBox(width: 9, height: 9, child: CircularProgressIndicator(strokeWidth: 1.4, color: GColors.cyan)),
            )
          else
            Container(width: 5, height: 5, margin: const EdgeInsets.only(right: 6), decoration: BoxDecoration(shape: BoxShape.circle, color: GColors.cyan, boxShadow: [BoxShadow(color: GColors.cyan.withValues(alpha: 0.8), blurRadius: 6)])),
          Text('$total 位用户', style: const TextStyle(fontSize: 10.5, color: GColors.textSoft, fontWeight: FontWeight.w600)),
          if (unread > 0) ...[
            const SizedBox(width: 7),
            Container(width: 1, height: 10, color: Colors.white.withValues(alpha: 0.14)),
            const SizedBox(width: 7),
            Text('$unread 未读', style: const TextStyle(fontSize: 10.5, color: GColors.coral, fontWeight: FontWeight.w700)),
          ],
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Toolbar
// ---------------------------------------------------------------------------

class _UsersToolbar extends StatelessWidget {
  final UsersController controller;
  final TextEditingController searchController;
  final FocusNode searchFocus;
  final Future<void> Function() onRefresh;
  final VoidCallback onNew;

  const _UsersToolbar({
    required this.controller,
    required this.searchController,
    required this.searchFocus,
    required this.onRefresh,
    required this.onNew,
  });

  @override
  Widget build(BuildContext context) {
    final c = controller;
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 920;
        final search = _SearchField(controller: c, textController: searchController, focusNode: searchFocus, width: wide ? 300 : null);
        final platformChips = SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (final p in const [('', '全部平台'), ('qq', 'QQ'), ('self', '主用户'), ('web', 'Web'), ('custom', '自定义')])
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: _ToolbarChip(
                    label: p.$2,
                    selected: c.platformFilter == p.$1,
                    color: p.$1 == 'qq' ? GColors.mint : (p.$1 == 'self' ? GColors.cyan : (p.$1 == 'web' ? GColors.sky : GColors.amber)),
                    onTap: () => c.setPlatformFilter(p.$1),
                  ),
                ),
            ],
          ),
        );
        final controls = Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _SortButton(controller: c),
            const SizedBox(width: 8),
            _ViewSwitcher(controller: c),
            const SizedBox(width: 8),
            Tooltip(
              message: '刷新用户目录',
              child: InkWell(
                key: const Key('users_refresh'),
                borderRadius: BorderRadius.circular(10),
                onTap: () => onRefresh(),
                child: Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    color: Colors.white.withValues(alpha: 0.04),
                    border: Border.all(color: Colors.white.withValues(alpha: 0.09)),
                  ),
                  child: AnimatedRotation(
                    turns: c.loading ? 0.5 : 0,
                    duration: const Duration(milliseconds: 500),
                    child: Icon(Icons.refresh_rounded, size: 17, color: c.loading ? GColors.cyan : GColors.textSoft),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            GradientButton(
              key: const Key('users_new_btn'),
              label: '新建用户',
              icon: Icons.person_add_alt_1_rounded,
              primary: true,
              onPressed: onNew,
              compact: !wide,
            ),
          ],
        );
        if (wide) {
          return Row(
            children: [
              search,
              const SizedBox(width: 10),
              Flexible(child: platformChips),
              const SizedBox(width: 8),
              const Spacer(),
              controls,
            ],
          );
        }
        return Column(
          children: [
            Row(children: [Expanded(child: search), const SizedBox(width: 8), controls]),
            const SizedBox(height: 8),
            Row(children: [Expanded(child: platformChips)]),
          ],
        );
      },
    );
  }
}

class _SearchField extends StatelessWidget {
  final UsersController controller;
  final TextEditingController textController;
  final FocusNode focusNode;
  final double? width;

  const _SearchField({required this.controller, required this.textController, required this.focusNode, this.width});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: width,
      height: 38,
      child: TextField(
        key: const Key('users_search'),
        controller: textController,
        focusNode: focusNode,
        onChanged: controller.setQuery,
        onSubmitted: (_) => controller.setQuery(textController.text),
        style: const TextStyle(fontSize: 12.5, color: GColors.text),
        decoration: InputDecoration(
          hintText: '搜索姓名 / QQ 号 / 标签 / 备注 / 最近消息…  ( / )',
          hintStyle: const TextStyle(fontSize: 11.5, color: GColors.muted),
          prefixIcon: const Icon(Icons.search_rounded, size: 16, color: GColors.muted),
          prefixIconConstraints: const BoxConstraints(minWidth: 36),
          suffixIcon: textController.text.isEmpty
              ? (controller.loading
                  ? const Padding(padding: EdgeInsets.all(11), child: SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 1.5, color: GColors.cyan)))
                  : null)
              : IconButton(
                  key: const Key('users_search_clear'),
                  icon: const Icon(Icons.close_rounded, size: 15, color: GColors.muted),
                  onPressed: () {
                    textController.clear();
                    controller.setQuery('');
                    focusNode.requestFocus();
                  },
                ),
          contentPadding: const EdgeInsets.symmetric(vertical: 8, horizontal: 10),
          filled: true,
          fillColor: Colors.white.withValues(alpha: 0.04),
          enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(11), borderSide: BorderSide(color: Colors.white.withValues(alpha: 0.09))),
          focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(11), borderSide: BorderSide(color: GColors.cyan.withValues(alpha: 0.7))),
        ),
      ),
    );
  }
}

class _ToolbarChip extends StatelessWidget {
  final String label;
  final bool selected;
  final Color color;
  final VoidCallback onTap;

  const _ToolbarChip({required this.label, required this.selected, required this.color, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 11),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            color: selected ? (kDesktopMinimal ? GColors.accent.withValues(alpha: 0.09) : color.withValues(alpha: 0.18)) : Colors.white.withValues(alpha: 0.032),
            border: Border.all(color: selected ? (kDesktopMinimal ? GColors.accent.withValues(alpha: 0.24) : color.withValues(alpha: 0.65)) : Colors.white.withValues(alpha: 0.075)),
            boxShadow: selected && !kDesktopMinimal ? [BoxShadow(color: color.withValues(alpha: 0.2), blurRadius: 12)] : null,
          ),
          child: Text(label, style: TextStyle(fontSize: 11, fontWeight: selected ? FontWeight.w700 : FontWeight.w500, color: selected ? GColors.text : GColors.textSoft)),
        ),
      ),
    );
  }
}

class _SortButton extends StatelessWidget {
  final UsersController controller;
  const _SortButton({required this.controller});

  static const _options = [
    ('updated', '最近活跃', Icons.schedule_rounded),
    ('closeness', '亲密度', Icons.favorite_rounded),
    ('unread', '未读优先', Icons.mark_chat_unread_rounded),
    ('name', '名称', Icons.sort_by_alpha_rounded),
    ('order', '自定义顺序', Icons.drag_indicator_rounded),
  ];

  @override
  Widget build(BuildContext context) {
    final current = _options.firstWhere((o) => o.$1 == controller.sort, orElse: () => _options.first);
    return PopupMenuButton<String>(
      key: const Key('users_sort'),
      tooltip: '排序方式',
      color: kDesktopMinimal ? const Color(0xFA17191D) : const Color(0xF2142042),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14), side: BorderSide(color: kDesktopMinimal ? Colors.white.withValues(alpha: 0.09) : GColors.cyan.withValues(alpha: 0.3))),
      onSelected: controller.setSort,
      itemBuilder: (context) => [
        for (final o in _options)
          PopupMenuItem<String>(
            value: o.$1,
            height: 38,
            child: Row(
              children: [
                Icon(o.$3, size: 14, color: controller.sort == o.$1 ? GColors.cyan : GColors.textSoft),
                const SizedBox(width: 8),
                Text(o.$2, style: TextStyle(fontSize: 12, color: controller.sort == o.$1 ? GColors.text : GColors.textSoft, fontWeight: controller.sort == o.$1 ? FontWeight.w700 : FontWeight.w500)),
                if (controller.sort == o.$1) ...[const Spacer(), const Icon(Icons.check_rounded, size: 14, color: GColors.cyan)],
              ],
            ),
          ),
      ],
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          color: Colors.white.withValues(alpha: 0.04),
          border: Border.all(color: Colors.white.withValues(alpha: 0.09)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.swap_vert_rounded, size: 15, color: GColors.textSoft),
            const SizedBox(width: 4),
            Text(current.$2, style: const TextStyle(fontSize: 11.5, color: GColors.textSoft, fontWeight: FontWeight.w600)),
            const SizedBox(width: 3),
            const Icon(Icons.expand_more_rounded, size: 15, color: GColors.muted),
          ],
        ),
      ),
    );
  }
}

class _ViewSwitcher extends StatelessWidget {
  final UsersController controller;
  const _ViewSwitcher({required this.controller});

  @override
  Widget build(BuildContext context) {
    const items = [
      ('map', '星图', Icons.scatter_plot_rounded),
      ('cards', '卡片', Icons.grid_view_rounded),
      ('list', '列表', Icons.view_list_rounded),
    ];
    return Container(
      height: 36,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(11),
        color: Colors.white.withValues(alpha: 0.035),
        border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final it in items)
            Padding(
              padding: const EdgeInsets.only(right: 2),
              child: InkWell(
                key: Key('users_view_${it.$1}'),
                borderRadius: BorderRadius.circular(8),
                onTap: () => controller.setViewMode(it.$1),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 170),
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(8),
                    gradient: controller.viewMode == it.$1 ? LinearGradient(colors: kDesktopMinimal ? [GColors.accent.withValues(alpha: 0.12), GColors.accent.withValues(alpha: 0.08)] : [GColors.cyan.withValues(alpha: 0.26), GColors.violet.withValues(alpha: 0.2)]) : null,
                    border: Border.all(color: controller.viewMode == it.$1 ? (kDesktopMinimal ? GColors.accent.withValues(alpha: 0.24) : GColors.cyan.withValues(alpha: 0.55)) : Colors.transparent),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(it.$3, size: 13, color: controller.viewMode == it.$1 ? GColors.text : GColors.muted),
                      const SizedBox(width: 4),
                      Text(it.$2, style: TextStyle(fontSize: 11, fontWeight: controller.viewMode == it.$1 ? FontWeight.w700 : FontWeight.w500, color: controller.viewMode == it.$1 ? GColors.text : GColors.muted)),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Multi-select bar
// ---------------------------------------------------------------------------

class _SelectionBar extends StatelessWidget {
  final UsersController controller;
  final VoidCallback onMove;
  final VoidCallback onAddTag;
  final VoidCallback onRemoveTag;
  final VoidCallback onStar;
  final VoidCallback onPin;
  final VoidCallback onArchive;
  final VoidCallback onClear;
  final VoidCallback onSelectAll;

  const _SelectionBar({
    required this.controller,
    required this.onMove,
    required this.onAddTag,
    required this.onRemoveTag,
    required this.onStar,
    required this.onPin,
    required this.onArchive,
    required this.onClear,
    required this.onSelectAll,
  });

  @override
  Widget build(BuildContext context) {
    final n = controller.selectedKeys.length;
    return Container(
      key: const Key('users_selection_bar'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(13),
        gradient: LinearGradient(colors: [GColors.cyan.withValues(alpha: 0.14), GColors.violet.withValues(alpha: 0.10)]),
        border: Border.all(color: GColors.cyan.withValues(alpha: 0.42)),
        boxShadow: [BoxShadow(color: GColors.cyan.withValues(alpha: 0.12), blurRadius: 20, offset: const Offset(0, 6))],
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(color: GColors.cyan.withValues(alpha: 0.2), borderRadius: BorderRadius.circular(8), border: Border.all(color: GColors.cyan.withValues(alpha: 0.5))),
            child: Text('已选 $n 位', style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: GColors.text)),
          ),
          const SizedBox(width: 8),
          _BarBtn(key: const Key('users_batch_group'), icon: Icons.drive_file_move_rounded, label: '移动到分组', onTap: onMove),
          _BarBtn(key: const Key('users_batch_add_tag'), icon: Icons.label_rounded, label: '加标签', onTap: onAddTag),
          _BarBtn(key: const Key('users_batch_remove_tag'), icon: Icons.label_off_rounded, label: '移除标签', onTap: onRemoveTag),
          _BarBtn(key: const Key('users_batch_star'), icon: Icons.star_rounded, label: '星标', color: GColors.amber, onTap: onStar),
          _BarBtn(key: const Key('users_batch_pin'), icon: Icons.push_pin_rounded, label: '置顶', onTap: onPin),
          _BarBtn(key: const Key('users_batch_archive'), icon: Icons.archive_rounded, label: '归档', color: GColors.coral, onTap: onArchive),
          const Spacer(),
          _BarBtn(icon: Icons.select_all_rounded, label: '全选', onTap: onSelectAll),
          _BarBtn(key: const Key('users_batch_clear'), icon: Icons.close_rounded, label: '取消', onTap: onClear),
        ],
      ),
    );
  }
}

class _BarBtn extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final Color? color;

  const _BarBtn({super.key, required this.icon, required this.label, required this.onTap, this.color});

  @override
  Widget build(BuildContext context) {
    final c = kDesktopMinimal ? (color == GColors.coral ? GColors.coral : GColors.textSoft) : (color ?? GColors.cyan);
    return Tooltip(
      message: label,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 13, color: c),
              const SizedBox(width: 3),
              Text(label, style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: kDesktopMinimal ? GColors.textSoft : (c == GColors.cyan ? GColors.textSoft : c))),
            ],
          ),
        ),
      ),
    );
  }
}

class _MoveGroupDialog extends StatelessWidget {
  final List<String> groups;
  final int count;
  final ValueChanged<String> onPick;

  const _MoveGroupDialog({required this.groups, required this.count, required this.onPick});

  static const _presets = ['特别关注', '密友', '家人', '同事', '同学', '群聊', '未分组'];

  @override
  Widget build(BuildContext context) {
    final all = <String>[...groups, ..._presets.where((p) => !groups.contains(p))];
    return GalaxyDialog(
      title: '移动 $count 位用户到分组',
      subtitle: '选择目标分组，或输入新的分组名称',
      icon: Icons.drive_file_move_rounded,
      width: 460,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final g in all)
                _GroupOption(
                  label: g,
                  onTap: () => onPick(g),
                ),
            ],
          ),
          const SizedBox(height: 14),
          TextField(
            key: const Key('move_group_custom'),
            decoration: const InputDecoration(hintText: '输入新分组名后按回车…', prefixIcon: Icon(Icons.create_new_folder_rounded, size: 16, color: GColors.muted)),
            style: const TextStyle(fontSize: 12.5, color: GColors.text),
            onSubmitted: (v) {
              final g = v.trim();
              if (g.isNotEmpty) onPick(g);
            },
          ),
        ],
      ),
    );
  }
}

class _GroupOption extends StatelessWidget {
  final String label;
  final VoidCallback onTap;

  const _GroupOption({required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            color: GColors.cyan.withValues(alpha: 0.09),
            border: Border.all(color: GColors.cyan.withValues(alpha: 0.3)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.folder_rounded, size: 14, color: GColors.cyan),
              const SizedBox(width: 6),
              Text(label, style: const TextStyle(fontSize: 12, color: GColors.text, fontWeight: FontWeight.w600)),
            ],
          ),
        ),
      ),
    );
  }
}
