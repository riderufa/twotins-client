import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/auth/auth_controller.dart';
import 'package:messenger/auth/passkeys.dart';
import 'package:messenger/chat/push.dart';
import 'package:messenger/crypto/device_keys.dart';
import 'package:messenger/providers.dart';
import 'package:messenger/storage/account_wiper.dart';
import 'package:messenger/storage/secure_store.dart';
import 'package:path/path.dart' as p;

class _FakePasskeys implements PasskeyGateway {
  int gets = 0;
  PasskeyFailure? failNext;

  @override
  Future<Map<String, dynamic>> create(Map<String, dynamic> options) async =>
      {'id': 'cred', 'type': 'public-key', 'response': {}};

  @override
  Future<Map<String, dynamic>> get(Map<String, dynamic> options) async {
    final f = failNext;
    failNext = null;
    if (f != null) throw PasskeyException(f);
    gets++;
    return {'id': 'cred', 'type': 'public-key', 'response': {}};
  }
}

class _FakePushGateway extends PushGateway {
  int clearedNotifications = 0;

  @override
  Future<PushToken?> getToken() async => null;

  @override
  Stream<PushToken> get onTokenRefresh => const Stream.empty();

  @override
  Stream<void> get onInboxSignal => const Stream.empty();

  @override
  Future<void> clearNotifications() async {
    clearedNotifications++;
  }
}

class _DeleteServer {
  _DeleteServer(this._clock);
  final DateTime Function() _clock;
  final requests = <http.Request>[];
  String loginUserId = 'u1';
  bool bindMatchingDevice = true;
  int _sessionCounter = 0;

  Future<http.Response> Function(http.Request req)? onDelete;
  Future<http.Response> Function(http.Request req)? onMe;
  Future<http.Response> Function(http.Request req)? onRefresh;
  final loggedOutTokens = <String>[];

  List<Map<String, dynamic>> bodies(String path) => [
        for (final r in requests)
          if (r.url.path == path)
            r.body.isEmpty ? {} : jsonDecode(r.body) as Map<String, dynamic>,
      ];

  Map<String, dynamic> _session(String userId, String? deviceId) =>
      SessionTokens(
        accessToken: 'access-$userId-${++_sessionCounter}',
        accessExpiresAt: _clock().toUtc().add(const Duration(hours: 1)),
        refreshToken: 'refresh-$userId-$_sessionCounter',
        refreshExpiresAt: _clock().toUtc().add(const Duration(days: 30)),
        userId: userId,
        deviceId: deviceId,
      ).toJson();

  late final client = MockClient((req) async {
    requests.add(req);
    final body =
        req.body.isEmpty ? <String, dynamic>{} : jsonDecode(req.body) as Map;
    switch (req.url.path) {
      case '/v1/passkeys/login/options':
        return _json(200, {
          'ceremony_id': 'c1',
          'options': {'challenge': 'Y2hhbGxlbmdl', 'rpId': 'twotins.app'},
        });
      case '/v1/passkeys/login/finish':
        final matched = bindMatchingDevice &&
            loginUserId == 'u1' &&
            body['device_id'] == 'd1' &&
            body['device_secret'] == 'sec1';
        return _json(200, _session(loginUserId, matched ? 'd1' : null));
      case '/v1/session/logout':
        final auth = req.headers['Authorization'] ?? '';
        loggedOutTokens.add(auth.replaceFirst('Bearer ', ''));
        return http.Response('', 204);
      case '/v1/session/refresh':
        if (onRefresh != null) return onRefresh!(req);
        return _json(200, _session('u1', 'd1'));
      case '/v1/me':
        if (onMe != null) return onMe!(req);
        return _json(200, {'user_id': 'u1', 'display_name': 'Alice'});
      case '/v1/me/delete':
        if (onDelete != null) return onDelete!(req);
        return http.Response('', 204);
      case '/v1/devices':
        return _err(409, 'device_exists', {'active_device_id': 'd-remote'});
    }
    return _err(404, 'not_found');
  });

  static http.Response _json(int status, Object body) =>
      http.Response(jsonEncode(body), status);

  static http.Response _err(int status, String code,
          [Map<String, dynamic>? details]) =>
      _json(status, {
        'error': {'code': code, 'message': code, 'details': ?details},
      });
}

Future<void> _seedAccountFiles(Directory base, String userId) async {
  for (final suffix in AccountWiper.dbSidecarSuffixes) {
    final f = File(p.join(base.path, 'messenger_$userId.db$suffix'));
    await f.writeAsString('data-$userId$suffix');
  }
  final attDir = Directory(p.join(base.path, 'attachments', userId));
  await attDir.create(recursive: true);
  await File(p.join(attDir.path, 'file.enc')).writeAsString('cipher-$userId');
  final pvDir = Directory(p.join(base.path, 'cache', 'attachment_preview', userId));
  await pvDir.create(recursive: true);
  await File(p.join(pvDir.path, 'preview.jpg')).writeAsString('preview-$userId');
}

bool _anyAccountFilesExist(Directory base, String userId) {
  for (final suffix in AccountWiper.dbSidecarSuffixes) {
    if (File(p.join(base.path, 'messenger_$userId.db$suffix')).existsSync()) {
      return true;
    }
  }
  if (Directory(p.join(base.path, 'attachments', userId)).existsSync()) {
    return true;
  }
  if (Directory(p.join(base.path, 'cache', 'attachment_preview', userId))
      .existsSync()) {
    return true;
  }
  return false;
}

void main() {
  late Directory tmp;
  late MemoryStore kv;
  late _DeleteServer server;
  late _FakePasskeys passkeys;
  late _FakePushGateway push;
  late DateTime now;
  late int shutdownCalls;
  late int signOutHookCalls;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('account_deletion_test');
    kv = MemoryStore();
    now = DateTime.utc(2026, 12, 25, 12, 0);
    server = _DeleteServer(() => now);
    passkeys = _FakePasskeys();
    push = _FakePushGateway();
    shutdownCalls = 0;
    signOutHookCalls = 0;
  });

  tearDown(() async {
    await tmp.delete(recursive: true);
  });

  Future<void> seedReadyAccount(
    String userId, {
    String deviceId = 'd1',
    String secret = 'sec1',
    bool expiredAccess = false,
  }) async {
    final store = AuthStore(kv);
    await store.saveSession(SessionTokens(
      accessToken: 'init-access-$userId',
      accessExpiresAt: expiredAccess
          ? now.subtract(const Duration(minutes: 5))
          : now.add(const Duration(hours: 1)),
      refreshToken: 'init-refresh-$userId',
      refreshExpiresAt: now.add(const Duration(days: 30)),
      userId: userId,
      deviceId: deviceId,
    ));
    await store.saveDevice(DeviceCredentials(userId, deviceId, secret));
    final keys = DeviceKeyStore(kv);
    final mat = await keys.pendingOrGenerate();
    await keys.activate(mat);
    await keys.pendingOrGenerate();
    await kv.write('db.key.$userId', 'secret-db-key-$userId');
    await SettingsStore(kv).setReadReceiptsEnabled(userId, false);
    await _seedAccountFiles(tmp, userId);
  }

  ProviderContainer makeContainer({
    Future<void> Function(String step)? onWipeStep,
  }) {
    final signOutHook = SignOutHook()
      ..register(() async => signOutHookCalls++);
    final shutdown = MessengerShutdown()
      ..register(() async => shutdownCalls++);
    final c = ProviderContainer(overrides: [
      keyValueStoreProvider.overrideWithValue(kv),
      httpClientProvider.overrideWithValue(server.client),
      passkeyGatewayProvider.overrideWithValue(passkeys),
      pushGatewayProvider.overrideWithValue(push),
      dbDirectoryProvider.overrideWithValue(tmp.path),
      clockProvider.overrideWithValue(() => now),
      signOutHookProvider.overrideWithValue(signOutHook),
      messengerShutdownProvider.overrideWithValue(shutdown),
      if (onWipeStep != null)
        accountWiperProvider.overrideWith((ref) {
          final api = ref.watch(apiClientProvider);
          return AccountWiper(
            kv: kv,
            authStore: ref.watch(authStoreProvider),
            deviceKeys: ref.watch(deviceKeyStoreProvider),
            settings: ref.watch(settingsStoreProvider),
            shutdownMessenger: () =>
                ref.read(messengerShutdownProvider).shutdown(),
            clearNotifications: () =>
                ref.read(pushGatewayProvider).clearNotifications(),
            supportDirectory: () async => tmp,
            cacheDirectory: () async => Directory('${tmp.path}/cache'),
            clearInMemorySession: (uid) {
              if (api.tokens?.userId == uid) api.restore(null);
            },
            onStep: onWipeStep,
          );
        }),
    ]);
    addTearDown(c.dispose);
    return c;
  }

  Future<AuthState> waitForStage(ProviderContainer c, AuthStage stage) {
    final done = Completer<AuthState>();
    final sub = c.listen<AuthState>(authProvider, (_, next) {
      if (next.stage == stage && !next.busy && !done.isCompleted) {
        done.complete(next);
      }
    }, fireImmediately: true);
    return done.future
        .timeout(const Duration(seconds: 10))
        .whenComplete(sub.close);
  }

  test('successful deletion requests passkey, deletes on server, wipes data, '
      'and lands on signedOut(accountDeleted) without calling signOutHook',
      () async {
    await seedReadyAccount('u1');
    final c = makeContainer();
    await waitForStage(c, AuthStage.ready);

    final ok = await c.read(authProvider.notifier).deleteAccount();
    expect(ok, isTrue);
    expect(passkeys.gets, 1);
    expect(server.bodies('/v1/me/delete'), [
      {'user_id': 'u1'},
    ]);
    expect(signOutHookCalls, 0);
    expect(shutdownCalls, 1);
    expect(push.clearedNotifications, 1);

    final st = c.read(authProvider);
    expect(st.stage, AuthStage.signedOut);
    expect(st.signedOutReason, SignedOutReason.accountDeleted);

    expect(_anyAccountFilesExist(tmp, 'u1'), isFalse);
    expect(await kv.read('db.key.u1'), isNull);
    expect(await kv.read('pref.read_receipts.u1'), isNull);
    expect(await AuthStore(kv).loadSession(), isNull);
    expect(await AuthStore(kv).loadDevice(), isNull);
    expect(await AuthStore(kv).loadPendingDeletion(), isNull);
    expect(await DeviceKeyStore(kv).active(), isNull);
    expect(await kv.read('e2ee.keys.pending'), isNull);
  });

  test('cancelled passkey changes nothing', () async {
    await seedReadyAccount('u1');
    final c = makeContainer();
    await waitForStage(c, AuthStage.ready);
    final beforeTokens = c.read(apiClientProvider).tokens;

    passkeys.failNext = PasskeyFailure.cancelled;
    final ok = await c.read(authProvider.notifier).deleteAccount();
    expect(ok, isFalse);
    expect(server.bodies('/v1/me/delete'), isEmpty);
    expect(c.read(authProvider).stage, AuthStage.ready);
    expect(c.read(apiClientProvider).tokens, same(beforeTokens));
    expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
    expect(await AuthStore(kv).loadPendingDeletion(), isNull);
  });

  test('wrong account passkey keeps current session, logs out extra session, '
      'and deletes nothing', () async {
    await seedReadyAccount('u1');
    final c = makeContainer();
    await waitForStage(c, AuthStage.ready);
    final beforeTokens = c.read(apiClientProvider).tokens;

    server.loginUserId = 'u-other';
    await expectLater(
      c.read(authProvider.notifier).deleteAccount(),
      throwsA(isA<WrongAccountPasskeyException>()),
    );
    expect(server.bodies('/v1/me/delete'), isEmpty);
    expect(server.loggedOutTokens, [startsWith('access-u-other-')]);
    expect(c.read(authProvider).stage, AuthStage.ready);
    expect(c.read(apiClientProvider).tokens, same(beforeTokens));
    expect((await AuthStore(kv).loadSession())?.userId, 'u1');
    expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
  });

  test('fresh_auth_required clears marker and leaves account intact', () async {
    await seedReadyAccount('u1');
    final c = makeContainer();
    await waitForStage(c, AuthStage.ready);

    server.onDelete = (_) async =>
        _DeleteServer._err(403, 'fresh_auth_required');
    await expectLater(
      c.read(authProvider.notifier).deleteAccount(),
      throwsA(isA<ApiException>()
          .having((e) => e.code, 'code', 'fresh_auth_required')),
    );
    expect(c.read(authProvider).stage, AuthStage.ready);
    expect(c.read(apiClientProvider).tokens?.deviceId, 'd1');
    expect(await AuthStore(kv).loadPendingDeletion(), isNull);
    expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
  });

  test('network error before delete reaches server keeps marker while offline '
      'and keeps account bound to the same device', () async {
    await seedReadyAccount('u1');
    final c = makeContainer();
    await waitForStage(c, AuthStage.ready);

    server.onDelete = (_) async => throw const SocketException('offline');
    server.onMe = (_) async => throw const SocketException('offline');

    await expectLater(
      c.read(authProvider.notifier).deleteAccount(),
      throwsA(isA<NetworkException>()),
    );
    expect(c.read(authProvider).stage, AuthStage.ready);
    expect(c.read(apiClientProvider).tokens?.deviceId, 'd1');
    final marker = await AuthStore(kv).loadPendingDeletion();
    expect(marker, isNotNull);
    expect(marker!.confirmed, isFalse);
    expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
  });

  test('5xx on delete when account is still alive clears marker and stays ready',
      () async {
    await seedReadyAccount('u1');
    final c = makeContainer();
    await waitForStage(c, AuthStage.ready);

    server.onDelete = (_) async => _DeleteServer._err(503, 'internal');
    server.onMe = (_) async =>
        _DeleteServer._json(200, {'user_id': 'u1', 'display_name': 'Alice'});

    await expectLater(
      c.read(authProvider.notifier).deleteAccount(),
      throwsA(isA<ApiException>().having((e) => e.status, 'status', 503)),
    );
    expect(c.read(authProvider).stage, AuthStage.ready);
    expect(c.read(apiClientProvider).tokens?.deviceId, 'd1');
    expect(await AuthStore(kv).loadPendingDeletion(), isNull);
    expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
  });

  group('lost response reconciliation on startup', () {
    test('account alive -> clears marker and enters ready', () async {
      await seedReadyAccount('u1');
      await AuthStore(kv).savePendingDeletion(PendingDeletion('u1', now));
      server.onMe = (_) async =>
          _DeleteServer._json(200, {'user_id': 'u1', 'display_name': 'Alice'});

      final c = makeContainer();
      final st = await waitForStage(c, AuthStage.ready);
      expect(st.userId, 'u1');
      expect(await AuthStore(kv).loadPendingDeletion(), isNull);
      expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
    });

    test('401 unauthorized within 24h -> wipes account and shows accountDeleted',
        () async {
      await seedReadyAccount('u1');
      await AuthStore(kv).savePendingDeletion(
          PendingDeletion('u1', now.subtract(const Duration(hours: 23))));
      server.onMe = (_) async => _DeleteServer._err(401, 'unauthorized');

      final c = makeContainer();
      final st = await waitForStage(c, AuthStage.signedOut);
      expect(st.signedOutReason, SignedOutReason.accountDeleted);
      expect(_anyAccountFilesExist(tmp, 'u1'), isFalse);
      expect(await AuthStore(kv).loadPendingDeletion(), isNull);
      expect(await AuthStore(kv).loadDevice(), isNull);
    });

    test('401 refresh_invalid within 24h -> wipes account and shows accountDeleted',
        () async {
      await seedReadyAccount('u1', expiredAccess: true);
      await AuthStore(kv).savePendingDeletion(
          PendingDeletion('u1', now.subtract(const Duration(hours: 1))));
      server.onRefresh = (_) async =>
          _DeleteServer._err(401, 'refresh_invalid');

      final c = makeContainer();
      final st = await waitForStage(c, AuthStage.signedOut);
      expect(st.signedOutReason, SignedOutReason.accountDeleted);
      expect(_anyAccountFilesExist(tmp, 'u1'), isFalse);
      expect(await AuthStore(kv).loadPendingDeletion(), isNull);
    });

    test('401 unauthorized after 24h -> unproven, does NOT wipe data', () async {
      await seedReadyAccount('u1');
      await AuthStore(kv).savePendingDeletion(
          PendingDeletion('u1', now.subtract(const Duration(hours: 25))));
      server.onMe = (_) async => _DeleteServer._err(401, 'unauthorized');

      final c = makeContainer();
      final st = await waitForStage(c, AuthStage.signedOut);
      expect(st.signedOutReason, SignedOutReason.sessionEnded);
      expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
      expect(await kv.read('db.key.u1'), isNotNull);
      expect(await AuthStore(kv).loadDevice(), isNotNull);
      expect(await AuthStore(kv).loadPendingDeletion(), isNull);
    });

    test('401 session_revoked within 24h -> unproven, does NOT wipe data',
        () async {
      await seedReadyAccount('u1');
      await AuthStore(kv).savePendingDeletion(
          PendingDeletion('u1', now.subtract(const Duration(minutes: 5))));
      server.onMe = (_) async => _DeleteServer._err(401, 'session_revoked');

      final c = makeContainer();
      final st = await waitForStage(c, AuthStage.signedOut);
      expect(st.signedOutReason, SignedOutReason.sessionEnded);
      expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
      expect(await kv.read('db.key.u1'), isNotNull);
      expect(await AuthStore(kv).loadDevice(), isNotNull);
      expect(await AuthStore(kv).loadPendingDeletion(), isNull);
    });

    test('offline on startup -> keeps marker and enters ready without hanging',
        () async {
      await seedReadyAccount('u1');
      await AuthStore(kv).savePendingDeletion(PendingDeletion('u1', now));
      server.onMe = (_) async => throw const SocketException('offline');

      final c = makeContainer();
      final st = await waitForStage(c, AuthStage.ready);
      expect(st.userId, 'u1');
      expect(await AuthStore(kv).loadPendingDeletion(), isNotNull);
      expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
    });
  });

  test('401 without pending deletion marker NEVER wipes local data', () async {
    await seedReadyAccount('u1');
    final c = makeContainer();
    await waitForStage(c, AuthStage.ready);

    await c.read(authProvider.notifier).onSessionLost();
    final st = c.read(authProvider);
    expect(st.stage, AuthStage.signedOut);
    expect(st.signedOutReason, SignedOutReason.sessionEnded);
    expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
    expect(await kv.read('db.key.u1'), isNotNull);
    expect(await AuthStore(kv).loadDevice(), isNotNull);
    expect(await DeviceKeyStore(kv).active(), isNotNull);
  });

  test('background 401 and refresh 401 during in-flight deletion do not '
      'show sessionEnded or clear tokens prematurely', () async {
    await seedReadyAccount('u1');
    final c = makeContainer();
    await waitForStage(c, AuthStage.ready);

    final deleteStarted = Completer<void>();
    final finishDelete = Completer<void>();
    server.onDelete = (_) async {
      deleteStarted.complete();
      await finishDelete.future;
      return http.Response('', 204);
    };
    server.onRefresh = (_) async => _DeleteServer._err(401, 'refresh_invalid');

    final states = <AuthState>[];
    final sub = c.listen(authProvider, (_, next) => states.add(next));
    addTearDown(sub.close);

    final deleting = c.read(authProvider.notifier).deleteAccount();
    await deleteStarted.future;

    // Simulate background WebSocket/sync 401 and refresh 401 while /me/delete
    // is still waiting for its response.
    await expectLater(
      c.read(apiClientProvider).refresh(),
      throwsA(isA<ApiException>()
          .having((e) => e.code, 'code', 'refresh_invalid')),
    );
    expect(c.read(apiClientProvider).tokens, isNotNull);
    expect(await AuthStore(kv).loadSession(), isNotNull);

    await c.read(authProvider.notifier).onSessionLost();
    expect(c.read(authProvider).stage, AuthStage.ready);
    expect(
      states.any((s) => s.signedOutReason == SignedOutReason.sessionEnded),
      isFalse,
    );

    finishDelete.complete();
    expect(await deleting, isTrue);
    expect(c.read(authProvider).stage, AuthStage.signedOut);
    expect(c.read(authProvider).signedOutReason, SignedOutReason.accountDeleted);
  });

  test('interruption at every wipe step is resumed on next launch', () async {
    for (final failAtStep in AccountWiper.steps) {
      // Fresh environment per step.
      final stepDir = await Directory.systemTemp.createTemp('wipe_step_$failAtStep');
      addTearDown(() => stepDir.delete(recursive: true));
      final stepKv = MemoryStore();
      final store = AuthStore(stepKv);
      await store.saveSession(SessionTokens(
        accessToken: 'a',
        accessExpiresAt: now.add(const Duration(hours: 1)),
        refreshToken: 'r',
        refreshExpiresAt: now.add(const Duration(days: 30)),
        userId: 'u1',
        deviceId: 'd1',
      ));
      await store.saveDevice(const DeviceCredentials('u1', 'd1', 'sec1'));
      final keys = DeviceKeyStore(stepKv);
      await keys.activate(await keys.pendingOrGenerate());
      await keys.pendingOrGenerate();
      await stepKv.write('db.key.u1', 'k1');
      await SettingsStore(stepKv).setReadReceiptsEnabled('u1', false);
      await store.savePendingDeletion(
          PendingDeletion('u1', now, confirmed: true));
      await _seedAccountFiles(stepDir, 'u1');

      // First run: simulate process kill at failAtStep.
      final wiper1 = AccountWiper(
        kv: stepKv,
        authStore: store,
        deviceKeys: keys,
        settings: SettingsStore(stepKv),
        shutdownMessenger: () async {},
        clearNotifications: () async {},
        supportDirectory: () async => stepDir,
        cacheDirectory: () async => Directory('${stepDir.path}/cache'),
        onStep: (step) async {
          if (step == failAtStep) throw StateError('simulated crash at $step');
        },
      );
      await expectLater(wiper1.wipe('u1'), throwsStateError);
      // Marker MUST still be present because clearPendingDeletion has not run.
      expect(await store.loadPendingDeletion(), isNotNull,
          reason: 'marker lost before $failAtStep completed');

      // Next launch: resumes wipe without crash and cleans everything.
      final wiper2 = AccountWiper(
        kv: stepKv,
        authStore: store,
        deviceKeys: keys,
        settings: SettingsStore(stepKv),
        shutdownMessenger: () async {},
        clearNotifications: () async {},
        supportDirectory: () async => stepDir,
        cacheDirectory: () async => Directory('${stepDir.path}/cache'),
      );
      expect(await wiper2.wipe('u1'), isTrue, reason: 'retry after $failAtStep');
      expect(_anyAccountFilesExist(stepDir, 'u1'), isFalse);
      expect(await stepKv.read('db.key.u1'), isNull);
      expect(await stepKv.read('pref.read_receipts.u1'), isNull);
      expect(await store.loadSession(), isNull);
      expect(await store.loadDevice(), isNull);
      expect(await keys.active(), isNull);
      expect(await stepKv.read('e2ee.keys.pending'), isNull);
      expect(await store.loadPendingDeletion(), isNull);
    }
  });

  test('second account data on the same phone is untouched when u1 is deleted',
      () async {
    // Seed u2's files, db key, and settings alongside u1.
    await _seedAccountFiles(tmp, 'u2');
    await kv.write('db.key.u2', 'secret-db-key-u2');
    await SettingsStore(kv).setReadReceiptsEnabled('u2', false);

    await seedReadyAccount('u1');
    final c = makeContainer();
    await waitForStage(c, AuthStage.ready);

    expect(await c.read(authProvider.notifier).deleteAccount(), isTrue);

    // u1 is gone.
    expect(_anyAccountFilesExist(tmp, 'u1'), isFalse);
    expect(await kv.read('db.key.u1'), isNull);
    expect(await kv.read('pref.read_receipts.u1'), isNull);

    // u2 is completely intact.
    expect(File(p.join(tmp.path, 'messenger_u2.db')).existsSync(), isTrue);
    expect(File(p.join(tmp.path, 'attachments', 'u2', 'file.enc')).existsSync(),
        isTrue);
    expect(
      File(p.join(tmp.path, 'cache', 'attachment_preview', 'u2', 'preview.jpg'))
          .existsSync(),
      isTrue,
    );
    expect(await kv.read('db.key.u2'), 'secret-db-key-u2');
    expect(await SettingsStore(kv).readReceiptsEnabled('u2'), isFalse);
  });

  group('DeviceConflictScreen deletion', () {
    test('when another account owns auth.device and active keys, they stay intact',
        () async {
      // Account u2 was previously active on this phone.
      final store = AuthStore(kv);
      await store.saveDevice(const DeviceCredentials('u2', 'd2', 'sec2'));
      final keys = DeviceKeyStore(kv);
      final u2Active = await keys.pendingOrGenerate();
      await keys.activate(u2Active);
      await kv.write('db.key.u2', 'secret-db-key-u2');
      await _seedAccountFiles(tmp, 'u2');

      // Now u1 signs in on this phone and hits deviceConflict (u1 has another
      // phone).
      await store.saveSession(SessionTokens(
        accessToken: 'a-u1',
        accessExpiresAt: now.add(const Duration(hours: 1)),
        refreshToken: 'r-u1',
        refreshExpiresAt: now.add(const Duration(days: 30)),
        userId: 'u1',
        deviceId: null,
      ));
      server.loginUserId = 'u1';
      server.bindMatchingDevice = false;

      final c = makeContainer();
      await waitForStage(c, AuthStage.deviceConflict);
      // Pending keys were generated during _setupDevice for u1.
      expect(await kv.read('e2ee.keys.pending'), isNotNull);

      expect(await c.read(authProvider.notifier).deleteAccount(), isTrue);

      // Login did NOT send u2's device credentials.
      final loginBody = server.bodies('/v1/passkeys/login/finish').single;
      expect(loginBody.containsKey('device_id'), isFalse);
      expect(loginBody.containsKey('device_secret'), isFalse);

      // u1's session and pending keys are gone; u2's device, active keys, and
      // files are untouched!
      expect(await store.loadSession(), isNull);
      expect(await kv.read('e2ee.keys.pending'), isNull);
      expect((await store.loadDevice())?.userId, 'u2');
      expect((await keys.active())?.registrationId, u2Active.registrationId);
      expect(await kv.read('db.key.u2'), 'secret-db-key-u2');
      expect(File(p.join(tmp.path, 'messenger_u2.db')).existsSync(), isTrue);
    });

    test('when no other account owns auth.device, pending keys and session are wiped',
        () async {
      final store = AuthStore(kv);
      await store.saveSession(SessionTokens(
        accessToken: 'a-u1',
        accessExpiresAt: now.add(const Duration(hours: 1)),
        refreshToken: 'r-u1',
        refreshExpiresAt: now.add(const Duration(days: 30)),
        userId: 'u1',
        deviceId: null,
      ));
      server.loginUserId = 'u1';
      server.bindMatchingDevice = false;

      final c = makeContainer();
      await waitForStage(c, AuthStage.deviceConflict);
      expect(await kv.read('e2ee.keys.pending'), isNotNull);

      expect(await c.read(authProvider.notifier).deleteAccount(), isTrue);
      expect(c.read(authProvider).stage, AuthStage.signedOut);
      expect(
          c.read(authProvider).signedOutReason, SignedOutReason.accountDeleted);
      expect(await store.loadSession(), isNull);
      expect(await store.loadDevice(), isNull);
      expect(await kv.read('e2ee.keys.pending'), isNull);
      expect(await DeviceKeyStore(kv).active(), isNull);
    });
  });

  group('self-review edge cases', () {
    test('runtime error in one wipe step does not cancel remaining steps and '
        'keeps pending_deletion for retry', () async {
      await seedReadyAccount('u1');
      final store = AuthStore(kv);
      await store.savePendingDeletion(
          PendingDeletion('u1', now, confirmed: true));

      final wiper = AccountWiper(
        kv: kv,
        authStore: store,
        deviceKeys: DeviceKeyStore(kv),
        settings: SettingsStore(kv),
        shutdownMessenger: () async => throw StateError('shutdown boom'),
        clearNotifications: () => push.clearNotifications(),
        supportDirectory: () async => tmp,
        cacheDirectory: () async => Directory('${tmp.path}/cache'),
      );
      expect(await wiper.wipe('u1'), isFalse);
      expect(_anyAccountFilesExist(tmp, 'u1'), isFalse);
      expect(await kv.read('db.key.u1'), isNull);
      expect(await store.loadSession(), isNull);
      expect(await store.loadDevice(), isNull);
      expect(push.clearedNotifications, 1);
      expect(await store.loadPendingDeletion(), isNotNull);
    });

    test('refresh_reused and backward clock skew do NOT wipe local data',
        () async {
      await seedReadyAccount('u1', expiredAccess: true);
      await AuthStore(kv).savePendingDeletion(
          PendingDeletion('u1', now.subtract(const Duration(minutes: 5))));
      server.onRefresh = (_) async => _DeleteServer._err(401, 'refresh_reused');

      final c1 = makeContainer();
      final st1 = await waitForStage(c1, AuthStage.signedOut);
      expect(st1.signedOutReason, SignedOutReason.sessionEnded);
      expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);

      await seedReadyAccount('u1');
      await AuthStore(kv).savePendingDeletion(
          PendingDeletion('u1', now.add(const Duration(hours: 2))));
      server.onMe = (_) async => _DeleteServer._err(401, 'unauthorized');

      final c2 = makeContainer();
      final st2 = await waitForStage(c2, AuthStage.signedOut);
      expect(st2.signedOutReason, SignedOutReason.sessionEnded);
      expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
    });

    test('confirmed pending_deletion for u1 on startup finishes wiping u1 '
        'without signing out u2', () async {
      await _seedAccountFiles(tmp, 'u1');
      await kv.write('db.key.u1', 'k1');
      await seedReadyAccount('u2', deviceId: 'd2', secret: 'sec2');
      await AuthStore(kv).savePendingDeletion(
          PendingDeletion('u1', now, confirmed: true));

      final c = makeContainer();
      final st = await waitForStage(c, AuthStage.ready);
      expect(st.userId, 'u2');
      expect(_anyAccountFilesExist(tmp, 'u1'), isFalse);
      expect(await kv.read('db.key.u1'), isNull);
      expect(await AuthStore(kv).loadPendingDeletion(), isNull);
      expect(File(p.join(tmp.path, 'messenger_u2.db')).existsSync(), isTrue);
    });
  });
}
