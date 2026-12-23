import 'package:flutter/widgets.dart';
import 'package:messenger/chat/lifecycle.dart';

/// [appLifecycleProvider] driven by hand, for tests without a widgets
/// binding: `appLifecycleProvider.overrideWith(ManualLifecycle.new)`.
class ManualLifecycle extends AppLifecycle {
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;

  void set(AppLifecycleState next) => state = next;
}
