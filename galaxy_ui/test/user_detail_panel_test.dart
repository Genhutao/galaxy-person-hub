import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/features/users/user_detail_panel.dart';
import 'package:galaxy_ui/ui/features/users/users_controller.dart';

Map<String, dynamic> _sampleUserJson() => {
      'id': 'up_test1',
      'profile_key': 'qq:private:888001',
      'platform': 'qq',
      'external_id': '888001',
      'chat_key': 'private:888001',
      'display_name': '小林（密友）',
      'group_label': '密友',
      'tags': ['游戏搭子', '拉面同好'],
      'notes': '大学室友，喜欢探店和独立游戏。',
      'closeness': 0.86,
      'trust': 0.92,
      'priority': 'high',
      'pinned': true,
      'starred': true,
      'muted': false,
      'archived': false,
      'order_index': 0,
      'source': 'manual',
      'saved': true,
      'unread': 2,
      'message_count': 2,
      'thread_ids': ['thr_qq_abc'],
      'last_message': '周末的展要一起去吗',
      'last_message_at': '2026-12-28T04:50:59.975Z',
      'role_name': '',
      'extra': {},
    };

void main() {
  testWidgets('UserDetailPanel renders profile, metrics, messages and composer', (tester) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final app = AppController();
    final c = UsersController(app: app);
    final u = UserProfile.fromJson(_sampleUserJson());
    c.items = [u];
    c.selectedKey = u.profileKey;
    c.detail = {
      'ok': true,
      'user': u.toJson(),
      'related_threads': [
        {'id': 'thr_qq_abc', 'title': 'qq/888001', 'kind': 'platform', 'status': 'active'},
      ],
      'recent_messages': [
        {'id': 'm1', 'text': '晚上一起吃饭吗？', 'sender': '小林', 'at': '2026-12-28T04:50:59.975Z', 'direction': 'in'},
        {'id': 'm2', 'text': '好呀，周六爬山结束一起去吃拉面！', 'sender': '我', 'at': '2026-12-28T05:10:00.000Z', 'direction': 'out'},
      ],
      'memories': [
        {'id': 'mem1', 'gist': '小林（QQ 888001）是大学室友，喜欢独立游戏和拉面', 'kind': 'preference', 'updated_at': '2026-12-28T05:00:00.000Z'},
      ],
      'outbox_recent': [
        {'id': 'out_1', 'content': '好呀，周六爬山结束一起去吃拉面！', 'status': 'pending', 'target': {'channel': 'qq', 'to': '888001'}},
      ],
      'actions_recent': [],
      'persona_relationship': {'closeness_need': 0.5, 'trust_default': 0.5},
    };

    await tester.pumpWidget(
      AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildGalaxyTheme(),
          home: Scaffold(
            body: Row(
              children: [
                SizedBox(
                  width: 380,
                  height: 900,
                  child: UserDetailPanel(controller: c, onClose: () {}, onEdit: () {}, onOpenFocus: () {}),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    expect(tester.takeException(), isNull);
    expect(find.text('小林（密友）'), findsOneWidget);
    expect(find.text('关系维度'), findsOneWidget);
    expect(find.byKey(const Key('user_msg_input')), findsOneWidget);
    expect(find.text('最近消息'), findsOneWidget);
    expect(find.textContaining('大学室友'), findsWidgets);
  });
}
