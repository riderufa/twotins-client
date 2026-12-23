import 'dart:async';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:messenger/crypto/native/frb_generated.dart';

/// Loads the crypto core for every test file (Flutter picks this file up
/// automatically). `flutter test` runs on the host, so it needs the host
/// build of the Rust library: `MESSENGER_SIGNAL_LIB` if set, otherwise the
/// standard FRB location `native/target/release/` (`cargo build --release`
/// in `native/`).
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  final path = Platform.environment['MESSENGER_SIGNAL_LIB'];
  await SignalNative.init(
      externalLibrary: path == null ? null : ExternalLibrary.open(path));
  await testMain();
}
