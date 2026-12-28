import 'package:flutter/widgets.dart';
import 'package:galaxy_ui/state/app_controller.dart';

/// Provides the [AppController] to the widget tree and rebuilds dependents
/// whenever the controller notifies.
class AppScope extends InheritedNotifier<AppController> {
  const AppScope({super.key, required AppController controller, required super.child}) : super(notifier: controller);

  static AppController of(BuildContext context, {bool listen = true}) {
    if (listen) {
      final scope = context.dependOnInheritedWidgetOfExactType<AppScope>();
      assert(scope != null, 'AppScope missing above this widget');
      return scope!.notifier!;
    }
    final element = context.getElementForInheritedWidgetOfExactType<AppScope>();
    assert(element != null, 'AppScope missing above this widget');
    return (element!.widget as AppScope).notifier!;
  }
}

/// Convenience alias used by feature views.
AppController useApp(BuildContext context, {bool listen = true}) => AppScope.of(context, listen: listen);
