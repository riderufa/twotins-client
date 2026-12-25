import 'dart:async' show Timer, unawaited;
import 'dart:io' show Directory;

import 'package:flutter/foundation.dart'
    show debugPrint, defaultTargetPlatform, kDebugMode, kIsWeb;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'api/api_client.dart';
import 'auth/dev_passkey.dart';
import 'auth/passkeys.dart';
import 'chat/push.dart';
import 'config.dart';
import 'crypto/device_keys.dart';
import 'storage/account_wiper.dart';
import 'storage/secure_store.dart';

/// Infrastructure. Tests override these with fakes via `ProviderScope(overrides: …)`.
final keyValueStoreProvider =
    Provider<KeyValueStore>((ref) => PlatformSecureStore());

final httpClientProvider = Provider<http.Client>((ref) {
  final c = http.Client();
  ref.onDispose(c.close);
  return c;
});

final passkeyGatewayProvider = Provider<PasskeyGateway>((ref) {
  resolveDevPasskey(isDebug: kDebugMode, flag: devPasskeyFlag);
  if (devPasskeyEnabled) {
    return DevPasskeyGateway(
      origin: devPasskeyOrigin,
      store: ref.watch(keyValueStoreProvider),
    );
  }
  return PlatformPasskeyGateway();
});

final pushGatewayProvider = Provider<PushGateway>((ref) {
  final gateway = createPushGateway(
    platform: defaultTargetPlatform,
    isWeb: kIsWeb,
  );
  ref.onDispose(() => unawaited(gateway.dispose()));
  return gateway;
});

/// Pre-logout cleanup hook so [AuthController.signOut] can stop and unregister
/// push tokens before revoking the session, bounded by [timeout].
class SignOutHook {
  SignOutHook({this.timeout = defaultTimeout});

  static const defaultTimeout = Duration(seconds: 5);

  final Duration timeout;
  Future<void> Function()? _fn;

  void register(Future<void> Function() fn) => _fn = fn;

  void clear(Future<void> Function() fn) {
    if (_fn == fn) _fn = null;
  }

  Future<void> run() async {
    final fn = _fn;
    if (fn == null) return;
    try {
      await fn().timeout(timeout);
    } on Object catch (e) {
      // Best-effort; sign-out must always proceed without hanging.
      if (kDebugMode) debugPrint('SignOutHook.run failed: $e');
    }
  }
}

final signOutHookProvider = Provider<SignOutHook>((ref) => SignOutHook());

/// Awaitable shutdown hook registered by `messengerProvider` so account
/// deletion can stop background tasks and wait for the SQLCipher database to
/// close before deleting database files.
class MessengerShutdown {
  Future<void> Function()? _fn;

  void register(Future<void> Function() fn) => _fn = fn;

  void clear(Future<void> Function() fn) {
    if (_fn == fn) _fn = null;
  }

  Future<void> shutdown() async {
    final fn = _fn;
    if (fn == null) return;
    await fn();
  }
}

final messengerShutdownProvider =
    Provider<MessengerShutdown>((ref) => MessengerShutdown());

/// Directory for database and attachment files; null = the app support
/// directory. Overridden in tests.
final dbDirectoryProvider = Provider<String?>((ref) => null);

/// Clock provider for deterministic time checks in tests.
final clockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// Periodic timer factory for retrying pending-deletion reconciliation while
/// offline (overridden in tests for deterministic timing).
final reconcileTimerProvider = Provider<
    Timer Function(Duration duration, void Function(Timer) callback)>(
  (ref) => Timer.periodic,
);

final authStoreProvider =
    Provider<AuthStore>((ref) => AuthStore(ref.watch(keyValueStoreProvider)));

final settingsStoreProvider = Provider<SettingsStore>(
    (ref) => SettingsStore(ref.watch(keyValueStoreProvider)));

final deviceKeyStoreProvider = Provider<DeviceKeyStore>(
    (ref) => DeviceKeyStore(ref.watch(keyValueStoreProvider)));

final accountWiperProvider = Provider<AccountWiper>((ref) {
  final dbDir = ref.watch(dbDirectoryProvider);
  final api = ref.watch(apiClientProvider);
  return AccountWiper(
    kv: ref.watch(keyValueStoreProvider),
    authStore: ref.watch(authStoreProvider),
    deviceKeys: ref.watch(deviceKeyStoreProvider),
    settings: ref.watch(settingsStoreProvider),
    shutdownMessenger: () => ref.read(messengerShutdownProvider).shutdown(),
    clearNotifications: () => ref.read(pushGatewayProvider).clearNotifications(),
    supportDirectory: dbDir == null
        ? getApplicationSupportDirectory
        : () async => Directory(dbDir),
    cacheDirectory: dbDir == null
        ? getTemporaryDirectory
        : () async => Directory('$dbDir/cache'),
    clearInMemorySession: (userId) {
      if (api.tokens?.userId == userId) api.restore(null);
    },
  );
});

final apiClientProvider = Provider<ApiClient>((ref) {
  final store = ref.watch(authStoreProvider);
  return ApiClient(
    baseUrl: apiBaseUrl,
    httpClient: ref.watch(httpClientProvider),
    onTokens: store.saveSession,
    clock: ref.watch(clockProvider),
    onUpdateRequired: () =>
        ref.read(updateRequiredProvider.notifier).markRequired(),
  );
});

/// True once the server answered `client_update_required`: this app version
/// is no longer supported and the app shows only "update the app".
class UpdateRequired extends Notifier<bool> {
  @override
  bool build() => false;

  void markRequired() => state = true;
}

final updateRequiredProvider =
    NotifierProvider<UpdateRequired, bool>(UpdateRequired.new);
