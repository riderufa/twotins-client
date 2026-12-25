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
  String? nextUserHandle = 'dTEtaGFuZGxl'; // base64url("u1-handle")

  @override
  Future<Map<String, dynamic>> create(Map<String, dynamic> options) async =>
      {'id': 'cred', 'type': 'public-key', 'response': {}};

  @override
  Future<Map<String, dynamic>> get(Map<String, dynamic> options) async {
    final f = failNext;
    failNext = null;
    if (f != null) throw PasskeyException(f);
    gets++;
    return {
      'id': 'cred',
      'type': 'public-key',
      'response': {
        if (nextUserHandle != null) 'userHandle': nextUserHandle,
      },
    };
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
  DateTime? accessExpiresOverride;
  final loggedOutTokens = <String>[];

  List<Map<String, dynamic>> bodies(String path) => [
        for (final r in requests)
          if (r.url.path == path)
            r.body.isEmpty ? {} : jsonDecode(r.body) as Map<String, dynamic>,
      ];

  Map<String, dynamic> _session(String userId, String? deviceId) =>
      SessionTokens(
        accessToken: 'access-$userId-${++_sessionCounter}',
        accessExpiresAt:
            (accessExpiresOverride ?? _clock().add(const Duration(hours: 1)))
                .toUtc(),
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

class _FakePeriodicTimer implements Timer {
  _FakePeriodicTimer(this.callback);
  final void Function(Timer) callback;
  bool _active = true;

  @override
  bool get isActive => _active;

  @override
  int get tick => _ticks;
  int _ticks = 0;

  void fire() {
    if (!_active) return;
    _ticks++;
    callback(this);
  }

  @override
  void cancel() {
    _active = false;
  }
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
      sessionId: 'sess-$userId',
    ));
    await store.saveDevice(DeviceCredentials(userId, deviceId, secret));
    await store.savePasskeyHandle(
        base64Url.encode(utf8.encode('$userId-handle')).replaceAll('=', ''),
        userId);
    final keys = DeviceKeyStore(kv, userId);
    final mat = await keys.pendingOrGenerate();
    await keys.activate(mat);
    await keys.pendingOrGenerate();
    await kv.write('db.key.$userId', 'secret-db-key-$userId');
    await SettingsStore(kv).setReadReceiptsEnabled(userId, false);
    await _seedAccountFiles(tmp, userId);
  }

  ProviderContainer makeContainer({
    Future<void> Function(String step)? onWipeStep,
    List<_FakePeriodicTimer>? timers,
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
      if (timers != null)
        reconcileTimerProvider.overrideWithValue((_, cb) {
          final t = _FakePeriodicTimer(cb);
          timers.add(t);
          return t;
        }),
      if (onWipeStep != null)
        accountWiperProvider.overrideWith((ref) {
          final api = ref.watch(apiClientProvider);
          return AccountWiper(
            kv: kv,
            authStore: ref.watch(authStoreProvider),
            deviceKeysFor: (uid) => ref.read(deviceKeyStoreProvider(uid)),
            settings: ref.watch(settingsStoreProvider),
            shutdownMessenger: () =>
                ref.read(messengerShutdownProvider).shutdown(),
            waitForMessengerClose: (uid) =>
                ref.read(messengerShutdownProvider).waitForClose(uid),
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
    expect(await AuthStore(kv).loadDevice('u1'), isNull);
    expect(await AuthStore(kv).loadPendingDeletion(), isNull);
    expect(await DeviceKeyStore(kv, 'u1').active(), isNull);
    expect(await kv.read(DeviceKeyStore.pendingKeyFor('u1')), isNull);
    expect(
        await AuthStore(kv).findUserIdByPasskeyHandle('dTEtaGFuZGxl'), isNull);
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

    test('401 unauthorized alone followed by successful refresh (parallel '
        'rotation) proves account is alive and does NOT wipe', () async {
      await seedReadyAccount('u1');
      await AuthStore(kv).savePendingDeletion(PendingDeletion(
        'u1',
        now.subtract(const Duration(hours: 1)),
        id: 'm1',
        sessionId: 'sess-u1',
      ));
      server.onMe = (_) async => _DeleteServer._err(401, 'unauthorized');
      // Refresh succeeds -> live account!
      server.onRefresh = null;

      final c = makeContainer();
      final st = await waitForStage(c, AuthStage.ready);
      expect(st.userId, 'u1');
      expect(server.bodies('/v1/session/refresh'), hasLength(1));
      expect(await AuthStore(kv).loadPendingDeletion(), isNull);
      expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
    });

    test('401 unauthorized followed by server 401 refresh_invalid within 24h '
        '-> wipes account and shows accountDeleted', () async {
      await seedReadyAccount('u1');
      await AuthStore(kv).savePendingDeletion(PendingDeletion(
        'u1',
        now.subtract(const Duration(hours: 23)),
        id: 'm1',
        sessionId: 'sess-u1',
      ));
      server.onMe = (_) async => _DeleteServer._err(401, 'unauthorized');
      server.onRefresh = (_) async =>
          _DeleteServer._err(401, 'refresh_invalid');

      final c = makeContainer();
      final st = await waitForStage(c, AuthStage.signedOut);
      expect(st.signedOutReason, SignedOutReason.accountDeleted);
      expect(server.bodies('/v1/session/refresh'), hasLength(1));
      expect(_anyAccountFilesExist(tmp, 'u1'), isFalse);
      expect(await AuthStore(kv).loadPendingDeletion(), isNull);
      expect(await AuthStore(kv).loadDevice('u1'), isNull);
    });

    test('401 unauthorized followed by refresh_reused (lost refresh response) '
        '-> unproven, does NOT wipe', () async {
      await seedReadyAccount('u1');
      await AuthStore(kv).savePendingDeletion(PendingDeletion(
        'u1',
        now.subtract(const Duration(minutes: 10)),
        id: 'm1',
        sessionId: 'sess-u1',
      ));
      server.onMe = (_) async => _DeleteServer._err(401, 'unauthorized');
      server.onRefresh = (_) async => _DeleteServer._err(401, 'refresh_reused');

      final c = makeContainer();
      final st = await waitForStage(c, AuthStage.signedOut);
      expect(st.signedOutReason, SignedOutReason.sessionEnded);
      expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
      expect(await AuthStore(kv).loadPendingDeletion(), isNull);
    });

    test('401 unauthorized followed by offline refresh -> keeps marker and '
        'schedules retry timer without wiping', () async {
      await seedReadyAccount('u1');
      await AuthStore(kv).savePendingDeletion(PendingDeletion(
        'u1',
        now.subtract(const Duration(minutes: 10)),
        id: 'm1',
        sessionId: 'sess-u1',
      ));
      server.onMe = (_) async => _DeleteServer._err(401, 'unauthorized');
      server.onRefresh = (_) async => throw const SocketException('offline');

      final timers = <_FakePeriodicTimer>[];
      final c = makeContainer(timers: timers);
      final st = await waitForStage(c, AuthStage.ready);
      expect(st.userId, 'u1');
      expect(await AuthStore(kv).loadPendingDeletion(), isNotNull);
      expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
      expect(c.read(authProvider.notifier).hasReconcileTimer, isTrue);
    });

    test('401 refresh_invalid within 24h -> wipes account and shows accountDeleted',
        () async {
      await seedReadyAccount('u1', expiredAccess: true);
      await AuthStore(kv).savePendingDeletion(PendingDeletion(
        'u1',
        now.subtract(const Duration(hours: 1)),
        id: 'm1',
        sessionId: 'sess-u1',
      ));
      server.onRefresh = (_) async =>
          _DeleteServer._err(401, 'refresh_invalid');

      final c = makeContainer();
      final st = await waitForStage(c, AuthStage.signedOut);
      expect(st.signedOutReason, SignedOutReason.accountDeleted);
      expect(_anyAccountFilesExist(tmp, 'u1'), isFalse);
      expect(await AuthStore(kv).loadPendingDeletion(), isNull);
    });

    test('401 refresh_invalid after 24h -> unproven, does NOT wipe data',
        () async {
      await seedReadyAccount('u1');
      await AuthStore(kv).savePendingDeletion(PendingDeletion(
        'u1',
        now.subtract(const Duration(hours: 25)),
        id: 'm1',
        sessionId: 'sess-u1',
      ));
      server.onMe = (_) async => _DeleteServer._err(401, 'unauthorized');
      server.onRefresh = (_) async =>
          _DeleteServer._err(401, 'refresh_invalid');

      final c = makeContainer();
      final st = await waitForStage(c, AuthStage.signedOut);
      expect(st.signedOutReason, SignedOutReason.sessionEnded);
      expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
      expect(await kv.read('db.key.u1'), isNotNull);
      expect(await AuthStore(kv).loadDevice('u1'), isNotNull);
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
      expect(await AuthStore(kv).loadDevice('u1'), isNotNull);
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
    expect(await AuthStore(kv).loadDevice('u1'), isNotNull);
    expect(await DeviceKeyStore(kv, 'u1').active(), isNotNull);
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
      await store.savePasskeyHandle('dTEtaGFuZGxl', 'u1');
      final keys = DeviceKeyStore(stepKv, 'u1');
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
      expect(await store.loadDevice('u1'), isNull);
      expect(await keys.active(), isNull);
      expect(await stepKv.read(DeviceKeyStore.pendingKeyFor('u1')), isNull);
      expect(await store.findUserIdByPasskeyHandle('dTEtaGFuZGxl'), isNull);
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
      final keys = DeviceKeyStore(kv, 'u2');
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
      expect(await kv.read(DeviceKeyStore.pendingKeyFor('u1')), isNotNull);

      expect(await c.read(authProvider.notifier).deleteAccount(), isTrue);

      // Login did NOT send u2's device credentials.
      final loginBody = server.bodies('/v1/passkeys/login/finish').single;
      expect(loginBody.containsKey('device_id'), isFalse);
      expect(loginBody.containsKey('device_secret'), isFalse);

      // u1's session and pending keys are gone; u2's device, active keys, and
      // files are untouched!
      expect(await store.loadSession(), isNull);
      expect(await kv.read(DeviceKeyStore.pendingKeyFor('u1')), isNull);
      expect((await store.loadDevice('u2'))?.userId, 'u2');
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
      expect(await kv.read(DeviceKeyStore.pendingKeyFor('u1')), isNotNull);

      expect(await c.read(authProvider.notifier).deleteAccount(), isTrue);
      expect(c.read(authProvider).stage, AuthStage.signedOut);
      expect(
          c.read(authProvider).signedOutReason, SignedOutReason.accountDeleted);
      expect(await store.loadSession(), isNull);
      expect(await store.loadDevice('u1'), isNull);
      expect(await kv.read(DeviceKeyStore.pendingKeyFor('u1')), isNull);
      expect(await DeviceKeyStore(kv, 'u1').active(), isNull);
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
      expect(await store.loadDevice('u1'), isNull);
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
      await AuthStore(kv).savePendingDeletion(PendingDeletion(
        'u1',
        now.add(const Duration(hours: 2)),
        id: 'm1',
        sessionId: 'sess-u1',
      ));
      server.onMe = (_) async => _DeleteServer._err(401, 'unauthorized');
      server.onRefresh = (_) async =>
          _DeleteServer._err(401, 'refresh_invalid');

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

  group('fix round 1 invariants', () {
    test('local ApiClient 401 when old refresh is in flight and clock is ahead '
        'does NOT join old refresh and does NOT wipe live account', () async {
      await seedReadyAccount('u1');
      final c = makeContainer();
      await waitForStage(c, AuthStage.ready);

      // Background refresh of old session starts and hangs.
      final oldRefreshStarted = Completer<void>();
      final finishOldRefresh = Completer<void>();
      var refreshCalls = 0;
      server.onRefresh = (req) async {
        refreshCalls++;
        if (refreshCalls == 1) {
          oldRefreshStarted.complete();
          await finishOldRefresh.future;
          return _DeleteServer._err(401, 'refresh_invalid');
        }
        return _DeleteServer._json(200, {
          'access_token': 'refreshed-new',
          'access_expires_at':
              now.add(const Duration(hours: 4)).toUtc().toIso8601String(),
          'refresh_token': 'refreshed-new-rt',
          'refresh_expires_at':
              now.add(const Duration(days: 30)).toUtc().toIso8601String(),
          'user_id': 'u1',
          'device_id': 'd1',
        });
      };

      final oldRefreshFuture = c.read(apiClientProvider).refresh();
      final oldRefreshCheck = expectLater(
        oldRefreshFuture,
        throwsA(isA<SessionReplacedException>()
            .having((e) => e.hasSession, 'hasSession', isTrue)),
      );
      await oldRefreshStarted.future;

      // Simulate clock ahead by >1h: fresh passkey tokens have accessExpiresAt
      // already in the past relative to `now`, so authPost('/v1/me/delete')
      // calls _fresh() -> refresh() while oldRefreshFuture is still in flight.
      // It MUST start its own refresh (refreshCalls == 2) instead of joining
      // the old session's _refreshing.
      server.accessExpiresOverride = now.subtract(const Duration(minutes: 10));
      server.onDelete = (_) async {
        if (!finishOldRefresh.isCompleted) finishOldRefresh.complete();
        return _DeleteServer._err(503, 'internal');
      };
      server.onMe = (_) async =>
          _DeleteServer._json(200, {'user_id': 'u1', 'display_name': 'Alice'});

      await expectLater(
        c.read(authProvider.notifier).deleteAccount(),
        throwsA(isA<ApiException>().having((e) => e.status, 'status', 503)),
      );
      expect(refreshCalls, 2);
      await oldRefreshCheck;
      expect(c.read(authProvider).stage, AuthStage.ready);
      expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
    });

    test('signOut during in-flight reconciliation aborts without wiping data',
        () async {
      await seedReadyAccount('u1');
      final c = makeContainer();
      await waitForStage(c, AuthStage.ready);

      await AuthStore(kv).savePendingDeletion(PendingDeletion(
        'u1',
        now,
        id: 'm1',
        sessionId: 'sess-u1',
      ));

      final refreshStarted = Completer<void>();
      final finishRefresh = Completer<void>();
      server.onMe = (_) async => _DeleteServer._err(401, 'unauthorized');
      server.onRefresh = (_) async {
        refreshStarted.complete();
        await finishRefresh.future;
        return _DeleteServer._err(401, 'refresh_invalid');
      };

      final reconciling =
          c.read(authProvider.notifier).reconcilePendingDeletion();
      await refreshStarted.future;

      // User taps Sign out while reconciliation refresh is in flight.
      await c.read(authProvider.notifier).signOut();
      finishRefresh.complete();
      await reconciling;

      // Data MUST NOT be wiped and reason is normal signOut, not accountDeleted.
      expect(c.read(authProvider).stage, AuthStage.signedOut);
      expect(c.read(authProvider).signedOutReason, isNull);
      expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
      expect(await kv.read('db.key.u1'), isNotNull);
      expect(await AuthStore(kv).loadDevice('u1'), isNotNull);
    });

    test('refresh_invalid on a different session than pending.sessionId '
        'does NOT wipe', () async {
      await seedReadyAccount('u1', expiredAccess: true);
      await AuthStore(kv).savePendingDeletion(PendingDeletion(
        'u1',
        now.subtract(const Duration(minutes: 5)),
        id: 'm1',
        sessionId: 'some-older-session-id',
      ));
      server.onRefresh = (_) async =>
          _DeleteServer._err(401, 'refresh_invalid');

      final c = makeContainer();
      final st = await waitForStage(c, AuthStage.ready);
      expect(st.userId, 'u1');
      expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
      expect(await AuthStore(kv).loadPendingDeletion(), isNull);
    });

    test('deleteAccount resolves existing marker before prompting passkey: '
        'already deleted -> wipes without passkey; offline -> error without passkey',
        () async {
      await seedReadyAccount('u1');
      final timers = <_FakePeriodicTimer>[];
      final c = makeContainer(timers: timers);
      await waitForStage(c, AuthStage.ready);

      // Step 1: offline marker exists, still offline -> throws NetworkException,
      // does NOT open passkey prompt.
      await AuthStore(kv).savePendingDeletion(PendingDeletion(
        'u1',
        now,
        id: 'm1',
        sessionId: 'sess-u1',
      ));
      server.onMe = (_) async => throw const SocketException('offline');

      await expectLater(
        c.read(authProvider.notifier).deleteAccount(),
        throwsA(isA<NetworkException>()),
      );
      expect(passkeys.gets, 0);
      expect(c.read(authProvider.notifier).hasReconcileTimer, isTrue);

      // Step 2: network returns and server says account is deleted -> tapping
      // delete resolves it immediately without asking for passkey!
      server.onMe = (_) async => _DeleteServer._err(401, 'unauthorized');
      server.onRefresh = (_) async =>
          _DeleteServer._err(401, 'refresh_invalid');

      expect(await c.read(authProvider.notifier).deleteAccount(), isTrue);
      expect(passkeys.gets, 0);
      expect(c.read(authProvider).stage, AuthStage.signedOut);
      expect(
          c.read(authProvider).signedOutReason, SignedOutReason.accountDeleted);
      expect(c.read(authProvider.notifier).hasReconcileTimer, isFalse);
      expect(_anyAccountFilesExist(tmp, 'u1'), isFalse);
    });

    test('periodic reconcile timer retries while offline and stops once resolved',
        () async {
      await seedReadyAccount('u1');
      await AuthStore(kv).savePendingDeletion(PendingDeletion(
        'u1',
        now,
        id: 'm1',
        sessionId: 'sess-u1',
      ));
      server.onMe = (_) async => throw const SocketException('offline');

      final timers = <_FakePeriodicTimer>[];
      final c = makeContainer(timers: timers);
      await waitForStage(c, AuthStage.ready);
      expect(timers, hasLength(1));
      expect(c.read(authProvider.notifier).hasReconcileTimer, isTrue);

      // Network returns and account is deleted -> timer tick reconciles & stops.
      server.onMe = (_) async => _DeleteServer._err(401, 'unauthorized');
      server.onRefresh = (_) async =>
          _DeleteServer._err(401, 'refresh_invalid');

      timers.single.fire();
      final st = await waitForStage(c, AuthStage.signedOut);
      expect(st.signedOutReason, SignedOutReason.accountDeleted);
      expect(c.read(authProvider.notifier).hasReconcileTimer, isFalse);
      expect(_anyAccountFilesExist(tmp, 'u1'), isFalse);
    });

    test('confirmed leftover wipe of A during reconcilePendingDeletion and '
        'onSessionLost does NOT touch B screen, session, messenger, or pending keys',
        () async {
      await _seedAccountFiles(tmp, 'u1');
      await kv.write('db.key.u1', 'k1');
      await seedReadyAccount('u2', deviceId: 'd2', secret: 'sec2');
      final c = makeContainer();
      await waitForStage(c, AuthStage.ready);
      expect(c.read(authProvider).userId, 'u2');

      // Leftover confirmed marker for u1 appears (e.g. partial wipe retry).
      await AuthStore(kv).saveDevice(const DeviceCredentials('u1', 'd1', 's1'));
      await AuthStore(kv).savePasskeyHandle('dTEtaGFuZGxl', 'u1');
      final u1Keys = DeviceKeyStore(kv, 'u1');
      await u1Keys.activate(await u1Keys.pendingOrGenerate());
      await u1Keys.pendingOrGenerate();
      await AuthStore(kv).savePendingDeletion(
          PendingDeletion('u1', now, id: 'old-u1', confirmed: true));
      final bPendingBefore = await kv.read(DeviceKeyStore.pendingKeyFor('u2'));
      expect(bPendingBefore, isNotNull);

      await c.read(authProvider.notifier).reconcilePendingDeletion();
      // u1 is wiped (including its pending keys and passkey handle); u2 is completely untouched!
      expect(_anyAccountFilesExist(tmp, 'u1'), isFalse);
      expect(await kv.read('db.key.u1'), isNull);
      expect(await AuthStore(kv).loadDevice('u1'), isNull);
      expect(await u1Keys.active(), isNull);
      expect(await kv.read(DeviceKeyStore.pendingKeyFor('u1')), isNull);
      expect(await AuthStore(kv).findUserIdByPasskeyHandle('dTEtaGFuZGxl'),
          isNull);
      expect(await AuthStore(kv).loadPendingDeletion(), isNull);
      expect(c.read(authProvider).stage, AuthStage.ready);
      expect(c.read(authProvider).userId, 'u2');
      expect(shutdownCalls, 0);
      expect(push.clearedNotifications, 0);
      expect(await kv.read(DeviceKeyStore.pendingKeyFor('u2')), bPendingBefore);
      expect(await AuthStore(kv).loadDevice('u2'), isNotNull);
      expect(await DeviceKeyStore(kv, 'u2').active(), isNotNull);
      expect((await AuthStore(kv).loadSession())?.userId, 'u2');

      // Also verify onSessionLost for u2 with confirmed leftover marker for u1:
      // finishes wiping u1 and signs u2 out with sessionEnded (NOT accountDeleted).
      await _seedAccountFiles(tmp, 'u1');
      await AuthStore(kv).savePendingDeletion(
          PendingDeletion('u1', now, id: 'old-u1-2', confirmed: true));
      await c.read(authProvider.notifier).onSessionLost();
      expect(_anyAccountFilesExist(tmp, 'u1'), isFalse);
      expect(c.read(authProvider).stage, AuthStage.signedOut);
      expect(c.read(authProvider).signedOutReason, SignedOutReason.sessionEnded);
      expect(File(p.join(tmp.path, 'messenger_u2.db')).existsSync(), isTrue);
    });

    test('stale reconciliation finishing alive does not clear a newer marker, '
        'and deleteAccount waits for in-flight reconciliation', () async {
      await seedReadyAccount('u1');
      final c = makeContainer();
      await waitForStage(c, AuthStage.ready);

      await AuthStore(kv).savePendingDeletion(PendingDeletion(
        'u1',
        now,
        id: 'marker-1',
        sessionId: 'sess-u1',
      ));

      final meStarted = Completer<void>();
      final finishMe = Completer<void>();
      server.onMe = (_) async {
        if (!meStarted.isCompleted) meStarted.complete();
        await finishMe.future;
        return _DeleteServer._json(200, {'user_id': 'u1', 'display_name': 'Alice'});
      };

      // Start reconciliation for marker-1.
      final rec = c.read(authProvider.notifier).reconcilePendingDeletion();
      await meStarted.future;

      // Case A: if a newer marker-2 is written while marker-1 is in flight,
      // marker-1 finishing "alive" must NOT clear marker-2.
      await AuthStore(kv).savePendingDeletion(PendingDeletion(
        'u1',
        now.add(const Duration(seconds: 5)),
        id: 'marker-2',
        sessionId: 'sess-u1',
      ));
      finishMe.complete();
      await rec;
      final afterRec = await AuthStore(kv).loadPendingDeletion();
      expect(afterRec?.id, 'marker-2');

      // Case B: deleteAccount waits for an in-flight reconciliation before
      // starting passkey/delete.
      final me2Started = Completer<void>();
      final finishMe2 = Completer<void>();
      server.onMe = (_) async {
        if (!me2Started.isCompleted) me2Started.complete();
        await finishMe2.future;
        return _DeleteServer._json(200, {'user_id': 'u1', 'display_name': 'Alice'});
      };

      final rec2 = c.read(authProvider.notifier).reconcilePendingDeletion();
      await me2Started.future;
      final del = c.read(authProvider.notifier).deleteAccount();
      // Passkey must NOT have been requested while rec2 is still running.
      await Future<void>.delayed(Duration.zero);
      expect(passkeys.gets, 0);

      finishMe2.complete();
      await rec2;
      expect(await del, isTrue);
      expect(passkeys.gets, 1);
    });
  });

  group('fix round 2 invariants', () {
    test('rotation between saving marker and sending delete (lost response): '
        'deleted account is wiped, live account stays intact', () async {
      // Part A: account was deleted on server after rotation, response lost.
      await seedReadyAccount('u1');
      final c1 = makeContainer();
      await waitForStage(c1, AuthStage.ready);

      // Fresh passkey token is already expired -> authPost('/v1/me/delete')
      // rotates the SAME session after PendingDeletion was already saved!
      server.accessExpiresOverride = now.subtract(const Duration(minutes: 5));
      var refreshCount = 0;
      server.onRefresh = (_) async {
        refreshCount++;
        if (refreshCount == 1) {
          return _DeleteServer._json(200, {
            'access_token': 'rotated-access',
            'access_expires_at':
                now.add(const Duration(hours: 1)).toUtc().toIso8601String(),
            'refresh_token': 'rotated-refresh',
            'refresh_expires_at':
                now.add(const Duration(days: 30)).toUtc().toIso8601String(),
            'user_id': 'u1',
            'device_id': 'd1',
          });
        }
        return _DeleteServer._err(401, 'refresh_invalid');
      };
      server.onDelete = (_) async => throw const SocketException('lost');
      server.onMe = (_) async => _DeleteServer._err(401, 'unauthorized');

      expect(await c1.read(authProvider.notifier).deleteAccount(), isTrue);
      expect(refreshCount, 2);
      expect(c1.read(authProvider).stage, AuthStage.signedOut);
      expect(c1.read(authProvider).signedOutReason,
          SignedOutReason.accountDeleted);
      expect(_anyAccountFilesExist(tmp, 'u1'), isFalse);

      // Part B: same rotation + lost response, but account is still alive.
      await seedReadyAccount('u1');
      final c2 = makeContainer();
      await waitForStage(c2, AuthStage.ready);

      var refreshCount2 = 0;
      server.onRefresh = (_) async {
        refreshCount2++;
        return _DeleteServer._json(200, {
          'access_token': 'rotated-access-2',
          'access_expires_at':
              now.add(const Duration(hours: 1)).toUtc().toIso8601String(),
          'refresh_token': 'rotated-refresh-2',
          'refresh_expires_at':
              now.add(const Duration(days: 30)).toUtc().toIso8601String(),
          'user_id': 'u1',
          'device_id': 'd1',
        });
      };
      server.onDelete = (_) async => throw const SocketException('lost');
      server.onMe = (_) async =>
          _DeleteServer._json(200, {'user_id': 'u1', 'display_name': 'Alice'});

      await expectLater(
        c2.read(authProvider.notifier).deleteAccount(),
        throwsA(isA<NetworkException>()),
      );
      expect(refreshCount2, 1);
      expect(c2.read(authProvider).stage, AuthStage.ready);
      expect(await AuthStore(kv).loadPendingDeletion(), isNull);
      expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
    });

    test('reconcilePendingDeletion during AuthStage.starting does NOT touch marker',
        () async {
      await seedReadyAccount('u1');
      await AuthStore(kv).savePendingDeletion(PendingDeletion(
        'u1',
        now,
        id: 'm-start',
        sessionId: 'sess-u1',
      ));
      // Hold /v1/me so startup stays in AuthStage.starting while we call
      // reconcilePendingDeletion().
      final meStarted = Completer<void>();
      final releaseMe = Completer<void>();
      server.onMe = (_) async {
        if (!meStarted.isCompleted) meStarted.complete();
        await releaseMe.future;
        return throw const SocketException('offline');
      };

      final c = makeContainer();
      expect(c.read(authProvider).stage, AuthStage.starting);
      // Calling reconcilePendingDeletion BEFORE _start even finishes loading
      // tokens must be a no-op and must NOT clear the marker.
      await c.read(authProvider.notifier).reconcilePendingDeletion();
      expect((await AuthStore(kv).loadPendingDeletion())?.id, 'm-start');

      await meStarted.future;
      releaseMe.complete();
      await waitForStage(c, AuthStage.ready);
      expect((await AuthStore(kv).loadPendingDeletion())?.id, 'm-start');
    });

    test('onSessionLost between setSession(fresh) and POST /v1/me/delete '
        'is ignored: nothing wiped and session stays intact on 5xx', () async {
      await seedReadyAccount('u1');

      // Hook into saveSession: when setSession(fresh) persists the fresh
      // session, fire onSessionLost() concurrently before POST /v1/me/delete.
      var fired = false;
      late final ProviderContainer c2;
      final wrappedApi = ApiClient(
        baseUrl: 'https://api.example.test',
        httpClient: server.client,
        clock: () => now,
        onTokens: (t) async {
          await AuthStore(kv).saveSession(t);
          if (!fired && t != null && t.accessToken != 'init-access-u1') {
            fired = true;
            unawaited(c2.read(authProvider.notifier).onSessionLost());
          }
        },
      );
      c2 = ProviderContainer(overrides: [
        keyValueStoreProvider.overrideWithValue(kv),
        httpClientProvider.overrideWithValue(server.client),
        apiClientProvider.overrideWithValue(wrappedApi),
        passkeyGatewayProvider.overrideWithValue(passkeys),
        pushGatewayProvider.overrideWithValue(push),
        dbDirectoryProvider.overrideWithValue(tmp.path),
        clockProvider.overrideWithValue(() => now),
      ]);
      addTearDown(c2.dispose);
      await waitForStage(c2, AuthStage.ready);

      server.onDelete = (_) async => _DeleteServer._err(503, 'internal');
      server.onMe = (_) async =>
          _DeleteServer._json(200, {'user_id': 'u1', 'display_name': 'Alice'});

      await expectLater(
        c2.read(authProvider.notifier).deleteAccount(),
        throwsA(isA<ApiException>().having((e) => e.status, 'status', 503)),
      );
      expect(fired, isTrue);
      expect(c2.read(authProvider).stage, AuthStage.ready);
      expect(wrappedApi.tokens, isNotNull);
      expect(wrappedApi.tokens!.userId, 'u1');
      expect(_anyAccountFilesExist(tmp, 'u1'), isTrue);
    });
  });
}
