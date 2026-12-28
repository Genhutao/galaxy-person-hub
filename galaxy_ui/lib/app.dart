import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/state/app_controller.dart';
import 'package:galaxy_ui/state/app_scope.dart';
import 'package:galaxy_ui/ui/core/shell/app_shell.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';

class GalaxyApp extends StatefulWidget {
  const GalaxyApp({super.key});

  @override
  State<GalaxyApp> createState() => _GalaxyAppState();
}

class _GalaxyAppState extends State<GalaxyApp> {
  late final AppController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AppController();
    _controller.start();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AppScope(
      controller: _controller,
      child: MaterialApp(
        title: 'Galaxy Person Hub',
        debugShowCheckedModeBanner: false,
        theme: buildGalaxyTheme(),
        home: const AppShell(),
      ),
    );
  }
}
