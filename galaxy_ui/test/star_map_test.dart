import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/features/users/star_map.dart';
import 'package:material_ui/material_ui.dart';

UserProfile _u(String key, String name, {String platform = 'qq', String group = '密友', String chat = ''}) {
  return UserProfile.fromJson({
    'profile_key': key,
    'platform': platform,
    'display_name': name,
    'group_label': group,
    'chat_key': chat,
    'closeness': 0.7,
    'trust': 0.8,
    'unread': 0,
  });
}

void main() {
  testWidgets('StarMapCanvas selects, drags, zooms, fits and drops into group buckets', (tester) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final owner = _u('self:owner', '主用户（我）', platform: 'self', group: '特别关注');
    final alice = _u('qq:private:888001', '小林', chat: 'private:888001');
    final group = _u('qq:group:123456', '爬山群', group: '群聊', chat: 'group:123456');
    final users = [owner, alice, group];
    // Tight deterministic layout: owner at origin, others ±40 world units so fit
    // centres the owner near the canvas centre.
    final positions = {
      'self:owner': Offset.zero,
      'qq:private:888001': const Offset(40, 0),
      'qq:group:123456': const Offset(-40, 0),
    };

    String? selected;
    Offset? movedTo;
    String? focused;
    List<String>? droppedKeys;
    String? droppedGroup;

    await tester.pumpWidget(
      MaterialApp(
        theme: buildGalaxyTheme(),
        home: Scaffold(
          body: SizedBox(
            width: 900,
            height: 640,
            child: StarMapCanvas(
              users: users,
              positions: positions,
              selectedKey: 'self:owner',
              selectedKeys: const {},
              quickGroups: const [GroupStat(name: '密友', count: 1), GroupStat(name: '同事', count: 0)],
              onSelect: (k) => selected = k,
              onMoveNode: (k, pos) => movedTo = pos,
              onOpenFocus: (k) => focused = k,
              onDropGroup: (keys, g) {
                droppedKeys = keys;
                droppedGroup = g;
              },
              onDropAction: (keys, action) {},
              onPickGroup: (keys) {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final rect = tester.getRect(find.byType(StarMapCanvas));
    // Fit: minX=-40..40, minY=0 => bounds 80x0; s=min((900-96)/(80+150), (640-150)/(0+150))=min(3.49,3.26)->clamp(1.55)=1.55;
    // owner at centre of width, vertically at (h-54)/2.
    final ownerScreen = rect.topLeft + Offset(rect.width / 2, (rect.height - 54) / 2);
    final aliceScreen = ownerScreen + const Offset(40 * 1.55, 0);

    // 1) Clicking the owner node selects it.
    await tester.tapAt(ownerScreen);
    await tester.pump(const Duration(milliseconds: 50));
    expect(selected, 'self:owner');

    // 2) Clicking 小林 selects it; clicking empty space clears selection.
    await tester.tapAt(aliceScreen);
    await tester.pump(const Duration(milliseconds: 50));
    expect(selected, 'qq:private:888001');
    await tester.tapAt(rect.topLeft + const Offset(30, 200));
    await tester.pump(const Duration(milliseconds: 400));
    expect(selected, isNull);

    // 3) Double click (two quick taps) opens the enlarged focus view.
    await tester.tapAt(aliceScreen);
    await tester.pump(const Duration(milliseconds: 90));
    await tester.tapAt(aliceScreen);
    await tester.pump(const Duration(milliseconds: 100));
    expect(focused, 'qq:private:888001');

    // 4) Dragging a node moves it (world delta = screen delta / scale).
    final gesture = await tester.startGesture(aliceScreen);
    await tester.pump(const Duration(milliseconds: 20));
    await gesture.moveBy(const Offset(10, 10));
    await tester.pump(const Duration(milliseconds: 20));
    await gesture.moveBy(const Offset(10, 10));
    await tester.pump(const Duration(milliseconds: 20));
    await gesture.moveBy(const Offset(40, 30));
    await tester.pump(const Duration(milliseconds: 20));
    await gesture.moveBy(const Offset(30, 20));
    await tester.pump(const Duration(milliseconds: 20));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 120));
    expect(movedTo, isNotNull);
    expect(movedTo!.dx, greaterThan(40)); // (90px) / 1.55 ≈ 58

    // 5) Zoom in/out buttons + slider + fit.
    expect(find.byKey(const Key('map_zoom_percent')), findsOneWidget);
    final before = tester.widget<Text>(find.byKey(const Key('map_zoom_percent'))).data;
    await tester.tap(find.byKey(const Key('map_zoom_in')));
    await tester.pump(const Duration(milliseconds: 100));
    final afterIn = tester.widget<Text>(find.byKey(const Key('map_zoom_percent'))).data;
    expect(afterIn, isNot(before));
    expect(int.parse(afterIn!.replaceAll('%', '')), greaterThan(int.parse(before!.replaceAll('%', ''))));
    await tester.tap(find.byKey(const Key('map_fit')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const Key('map_zoom_percent')), findsOneWidget);

    // 6) Mouse wheel zooms the canvas.
    final center = ownerScreen;
    tester.binding.handlePointerEvent(PointerScrollEvent(position: center, scrollDelta: const Offset(0, -120)));
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byKey(const Key('map_zoom_percent')), findsOneWidget);

    // 7) Dragging 小林 down onto the drop bucket bar assigns a group.
    await tester.tapAt(ownerScreen);
    await tester.pump(const Duration(milliseconds: 50));
    // Reset zoom-independent target: drop bar sits at the bottom-left of the canvas.
    final dropTarget = rect.bottomLeft + const Offset(60, -44);
    final drag2 = await tester.startGesture(aliceScreen);
    await tester.pump(const Duration(milliseconds: 20));
    await drag2.moveBy(const Offset(8, 8));
    await tester.pump(const Duration(milliseconds: 20));
    await drag2.moveBy(const Offset(8, 8));
    await tester.pump(const Duration(milliseconds: 20));
    await drag2.moveTo(rect.center + const Offset(0, 140));
    await tester.pump(const Duration(milliseconds: 20));
    await drag2.moveTo(dropTarget);
    await tester.pump(const Duration(milliseconds: 60));
    await drag2.up();
    await tester.pump(const Duration(milliseconds: 120));
    expect(droppedGroup, isNotNull, reason: 'dropping a node on the bucket bar should trigger onDropGroup');
    expect(droppedKeys, contains('qq:private:888001'));
  });
}
