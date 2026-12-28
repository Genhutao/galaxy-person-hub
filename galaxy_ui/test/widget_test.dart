import 'package:flutter_test/flutter_test.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/ui/core/effects/glass_card.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/features/users/users_controller.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('design system building blocks render and react', (tester) async {
    var tapped = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildGalaxyTheme(),
        home: Scaffold(
          body: Column(
            children: [
              GlassCard(
                onTap: () => tapped++,
                child: const Text('玻璃卡片'),
              ),
              Entrance(
                delayMs: 10,
                child: GradientButton(label: '主按钮', icon: Icons.auto_awesome_rounded, primary: true, onPressed: () => tapped++),
              ),
              const PillBadge('在线', color: GColors.mint, icon: Icons.circle),
              const EmptyStateView(title: '暂无数据', hint: '稍后再试'),
            ],
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpAndSettle();

    expect(find.text('玻璃卡片'), findsOneWidget);
    expect(find.text('主按钮'), findsOneWidget);
    expect(find.text('在线'), findsOneWidget);
    expect(find.text('暂无数据'), findsOneWidget);

    await tester.tap(find.text('玻璃卡片'));
    await tester.tap(find.text('主按钮'));
    await tester.pump();
    expect(tapped, 2);
  });

  test('UserProfile parsing, labels and fallbacks are robust', () {
    final u = UserProfile.fromJson({
      'profile_key': 'qq:group:123456',
      'platform': 'qq',
      'external_id': '123456',
      'chat_key': 'group:123456',
      'display_name': '周末爬山小队',
      'group_label': '群聊',
      'tags': ['户外', '周末活动'],
      'closeness': 0.62,
      'trust': 0.7,
      'unread': 2,
      'message_count': 5,
      'pinned': 1,
      'archived': 0,
      'priority': 'high',
    });
    expect(u.profileKey, 'qq:group:123456');
    expect(u.isGroup, isTrue);
    expect(u.isQq, isTrue);
    expect(u.kindLabel, 'QQ 群');
    expect(u.pinned, isTrue);
    expect(u.closeness, closeTo(0.62, 1e-9));
    expect(u.paletteIndex, inInclusiveRange(0, 5));

    final owner = UserProfile.fromJson({'profile_key': 'self:owner', 'platform': 'self', 'display_name': '主用户（我）'});
    expect(owner.isSelf, isTrue);
    expect(owner.kindLabel, '主用户');
    expect(owner.initial, '我');

    final minimal = UserProfile.fromJson({'profile_key': 'custom:x'});
    expect(minimal.displayName, '未命名联系人');
    expect(minimal.groupLabel, '未分组');
    expect(minimal.unread, 0);
  });

  test('UsersController constellation layout is deterministic and owner-centred', () {
    final users = [
      UserProfile.fromJson({'profile_key': 'self:owner', 'platform': 'self', 'display_name': '我'}),
      UserProfile.fromJson({'profile_key': 'qq:private:1', 'platform': 'qq', 'display_name': '甲', 'group_label': '密友'}),
      UserProfile.fromJson({'profile_key': 'qq:private:2', 'platform': 'qq', 'display_name': '乙', 'group_label': '密友'}),
      UserProfile.fromJson({'profile_key': 'qq:private:3', 'platform': 'qq', 'display_name': '丙', 'group_label': '同事'}),
    ];
    final ownerPos = UsersController.defaultPositionFor(users[0], users);
    expect(ownerPos, Offset.zero);
    final p1a = UsersController.defaultPositionFor(users[1], users);
    final p1b = UsersController.defaultPositionFor(users[1], users);
    expect(p1a, p1b);
    final p2 = UsersController.defaultPositionFor(users[2], users);
    expect((p1a - p2).distance, greaterThan(10));
    expect(p1a.distance, greaterThan(100)); // clustered away from owner
  });
}
