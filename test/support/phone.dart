import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:messenger/api/api_client.dart';
import 'package:messenger/auth/auth_controller.dart';
import 'package:messenger/auth/dev_passkey.dart';
import 'package:messenger/chat/chat_providers.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/lifecycle.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:messenger/chat/push.dart';
import 'package:messenger/crypto/prekey_maintainer.dart';
import 'package:messenger/providers.dart';
import 'package:messenger/storage/secure_store.dart';

import 'lifecycle.dart';
import 'test_db.dart';

final env = Platform.environment;
final e2eBase = env['E2E_BASE_URL'];
final e2eMailDir = env['E2E_MAIL_DIR'] ?? './var/mail';
final e2eOrigin = env['E2E_ORIGIN'] ?? 'http://localhost:8080';

/// One phone against the real server: its own secure storage, database
/// directory and Riverpod container. [restart] simulates closing the app.
class Phone {
  Phone(this.passkey,
      {this.live = false,
      this.push = const NoopPushGateway(),
      this.prekeyPolicy = const PrekeyPolicy()})
      : kv = MemoryStore(),
        dir = Directory.systemTemp.createTempSync('phone') {
    _boot();
  }

  final DevPasskeyGateway passkey;
  final PushGateway push;
  final PrekeyPolicy prekeyPolicy;
  final MemoryStore kv;
  final Directory dir;

  /// Keep the WebSocket open (events) instead of fetching by hand.
  final bool live;

  /// When true, outgoing HTTP requests fail with [SocketException] to simulate
  /// airplane mode / offline state in end-to-end tests.
  bool offline = false;

  late ProviderContainer container;

  void _boot() {
    container = ProviderContainer(overrides: [
      keyValueStoreProvider.overrideWithValue(kv),
      passkeyGatewayProvider.overrideWithValue(passkey),
      pushGatewayProvider.overrideWithValue(push),
      httpClientProvider
          .overrideWith((ref) => _ToggleOfflineClient(() => offline)),
      apiClientProvider.overrideWith((ref) => ApiClient(
            baseUrl: e2eBase!,
            httpClient: ref.watch(httpClientProvider),
            onTokens: ref.watch(authStoreProvider).saveSession,
            onSessionLost: (userId, sessionId) {
              unawaited(
                ref
                    .read(authProvider.notifier)
                    .onSessionLost(
                      expectedUserId: userId,
                      expectedSessionId: sessionId,
                    )
                    .catchError((Object _) {}),
              );
            },
          )),
      dbOpenerProvider.overrideWithValue(ffiOpener),
      dbDirectoryProvider.overrideWithValue(dir.path),
      liveEventsProvider.overrideWithValue(live),
      prekeyPolicyProvider.overrideWithValue(prekeyPolicy),
      appLifecycleProvider.overrideWith(ManualLifecycle.new),
    ]);
  }

  AuthController get auth => container.read(authProvider.notifier);
  ApiClient get api => container.read(apiClientProvider);
  AuthState get state => container.read(authProvider);
  String get userId => state.userId!;

  Future<Messenger> messenger() async {
    final Messenger? m = await container.read(messengerProvider.future);
    return m!;
  }

  Future<AuthState> waitFor(AuthStage stage) {
    final done = Completer<AuthState>();
    final sub = container.listen<AuthState>(authProvider, (_, next) {
      if (next.stage == stage && !next.busy && !done.isCompleted) {
        done.complete(next);
      }
    }, fireImmediately: true);
    return done.future
        .timeout(const Duration(seconds: 20),
            onTimeout: () => throw StateError(
                'stage ${state.stage} (error ${state.error}), wanted $stage'))
        .whenComplete(sub.close);
  }

  /// Waits until the chat with [peer] has a message matching [test].
  Future<ChatMessage> waitForMessage(
      String peer, bool Function(ChatMessage m) test) {
    final done = Completer<ChatMessage>();
    final sub = container.listen<AsyncValue<List<ChatMessage>>>(
        messagesProvider(Conversation.directId(peer)), (_, next) {
      final hit = next.value?.where(test).firstOrNull;
      if (hit != null && !done.isCompleted) done.complete(hit);
    }, fireImmediately: true);
    return done.future
        .timeout(const Duration(seconds: 20),
            onTimeout: () => throw StateError('no matching message from $peer'))
        .whenComplete(sub.close);
  }

  Future<void> signUp(String email, String name) async {
    await waitFor(AuthStage.signedOut);
    final since = DateTime.now();
    final attempt = await auth.startEmail(email);
    final code = await readCode(email, since);
    final verified = await auth.verifyCode(attempt.attemptId, code);
    await auth.createAccount(verified.registrationToken, name);
    await waitFor(AuthStage.ready);
  }

  /// Closes the "app" and starts it again with the same storage.
  Future<void> restart({void Function()? beforeBoot}) async {
    container.dispose();
    // Let the disposed messenger close its database.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    beforeBoot?.call();
    _boot();
    await waitFor(AuthStage.ready);
  }

  void dispose() {
    container.dispose();
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // Already gone.
    }
  }
}

Future<String> readCode(String email, DateTime since) async {
  final re = RegExp(r'\b(\d{6})\b');
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (DateTime.now().isBefore(deadline)) {
    final files = Directory(e2eMailDir)
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.eml'))
        .where((f) => !f
            .statSync()
            .modified
            .isBefore(since.subtract(const Duration(seconds: 1))));
    for (final f in files) {
      final text = f.readAsStringSync();
      if (!text.contains('To: $email')) continue;
      final body = text.indexOf('\r\n\r\n');
      final m = re.firstMatch(body < 0 ? text : text.substring(body + 4));
      if (m != null) return m.group(1)!;
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  throw StateError('no verification mail for $email in $e2eMailDir');
}

String uniqueEmail(String who) =>
    'e2e-$who-${DateTime.now().microsecondsSinceEpoch}@example.com';

class _ToggleOfflineClient extends http.BaseClient {
  _ToggleOfflineClient(this._isOffline);
  final bool Function() _isOffline;
  final http.Client _inner = http.Client();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (_isOffline()) {
      return Future.error(const SocketException('simulated offline'));
    }
    return _inner.send(request);
  }

  @override
  void close() {
    _inner.close();
    super.close();
  }
}
