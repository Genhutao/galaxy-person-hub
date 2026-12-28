import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/features/users/user_detail_panel.dart';
import 'package:galaxy_ui/ui/features/users/users_controller.dart';

void main() {
  testWidgets('UserDetailPanel renders captured real Hub detail JSON', (tester) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final raw = jsonDecode(File('test/fixtures/detail_qq_user.json').readAsStringSync()) as Map<String, dynamic>;
    final user = UserProfile.fromJson(asMap(raw['user']));

    final app = AppController();
    final c = UsersController(app: app);
    c.items = [user];
    c.selectedKey = user.profileKey;
    c.detailLoading = true;

    Widget wrap() => AppScope(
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
        );

    await tester.pumpWidget(wrap());
    await tester.pump(const Duration(milliseconds: 150));
    expect(tester.takeException(), isNull, reason: 'skeleton state must not throw');

    c.detailLoading = false;
    c.detail = raw;
    await tester.pumpWidget(wrap());
    await tester.pump(const Duration(milliseconds: 200));
    final err = tester.takeException();
    expect(err, isNull, reason: 'real detail state must not throw: $err');
    expect(find.text('小林（密友）'), findsWidgets);
    expect(find.byKey(const Key('user_msg_input')), findsOneWidget);
  });
}
