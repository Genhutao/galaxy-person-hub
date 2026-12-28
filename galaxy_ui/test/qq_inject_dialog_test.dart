import 'package:flutter_test/flutter_test.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/features/qq/qq_inject_dialog.dart';
import 'package:material_ui/material_ui.dart';

class _Host extends StatefulWidget {
  const _Host();

  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  int? result;
  bool opened = false;

  Future<void> open() async {
    setState(() => opened = true);
    final r = await showDialog<int>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const QqInjectDialog(
        qqPids: [9352, 14656, 19240],
        suggestedPid: 9352,
        ownedPids: [],
      ),
    );
    if (mounted) setState(() => result = r);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ElevatedButton(key: const Key('open_inject'), onPressed: open, child: const Text('open')),
            Text('result=$result', key: const Key('result_text')),
          ],
        ),
      ),
    );
  }
}

bool _enabled(WidgetTester tester, Key key) {
  final btn = tester.widget<GradientButton>(find.byKey(key));
  return btn.onPressed != null;
}

void main() {
  testWidgets('QQ inject dialog requires PID + dedicated-QQ ack + typed INJECT before enabling', (tester) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(MaterialApp(theme: buildGalaxyTheme(), home: const _Host()));
    await tester.tap(find.byKey(const Key('open_inject')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('qq_inject_dialog')), findsOneWidget);
    expect(find.text('受控注入确认'), findsOneWidget);

    // 1) Nothing selected yet -> confirm disabled.
    expect(_enabled(tester, const Key('qq_inject_confirm')), isFalse);

    // 2) Select a non-personal PID -> still disabled until ack + phrase.
    final pidTile = find.byKey(const Key('qq_inject_pid_14656'));
    await tester.ensureVisible(pidTile);
    await tester.tap(pidTile);
    await tester.pumpAndSettle();
    expect(_enabled(tester, const Key('qq_inject_confirm')), isFalse);

    // 3) Acknowledge dedicated bot QQ only -> still disabled until INJECT typed.
    final ack = find.byKey(const Key('qq_inject_ack'));
    await tester.ensureVisible(ack);
    await tester.tap(ack);
    await tester.pumpAndSettle();
    expect(_enabled(tester, const Key('qq_inject_confirm')), isFalse);

    // 4) Wrong phrase keeps it disabled.
    final phrase = find.byKey(const Key('qq_inject_phrase'));
    await tester.ensureVisible(phrase);
    await tester.enterText(phrase, 'inject');
    await tester.pumpAndSettle();
    expect(_enabled(tester, const Key('qq_inject_confirm')), isFalse);

    // 5) Exact phrase enables the destructive action.
    await tester.enterText(phrase, 'INJECT');
    await tester.pumpAndSettle();
    expect(_enabled(tester, const Key('qq_inject_confirm')), isTrue);

    // 6) Confirm returns the chosen PID (the caller is the only place that sends it).
    final confirm = find.byKey(const Key('qq_inject_confirm'));
    await tester.ensureVisible(confirm);
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('qq_inject_dialog')), findsNothing);
    expect(find.text('result=14656'), findsOneWidget);
  });

  testWidgets('QQ inject dialog cancel returns null and never enables confirm', (tester) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(MaterialApp(theme: buildGalaxyTheme(), home: const _Host()));
    await tester.tap(find.byKey(const Key('open_inject')));
    await tester.pumpAndSettle();
    expect(_enabled(tester, const Key('qq_inject_confirm')), isFalse);
    await tester.tap(find.byKey(const Key('qq_inject_cancel')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('qq_inject_dialog')), findsNothing);
    expect(find.text('result=null'), findsOneWidget);
  });
}
