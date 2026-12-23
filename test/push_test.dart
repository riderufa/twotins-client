import 'dart:async';
import 'dart:convert';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/auth/auth_controller.dart';
import 'package:messenger/chat/chat_providers.dart';
import 'package:messenger/chat/push.dart';
import 'package:messenger/l10n/strings.dart';
import 'package:messenger/providers.dart';
import 'package:messenger/storage/secure_store.dart';
import 'package:messenger/ui/settings_screen.dart';

class _FakePushGateway extends PushGateway {
  _FakePushGateway(
    this.initial, {
    this.permissionGranted = true,
    this.throwOnRequestPermission = false,
    this.permissionGate,
  });

  final PushToken? initial;
  final bool permissionGranted;
  final bool throwOnRequestPermission;
  final Completer<void>? permissionGate;
  int requestPermissionCalls = 0;
  final autoInitChanges = <bool>[];
  final refreshes = StreamController<PushToken>.broadcast();
  final signals = StreamController<void>.broadcast();

  @override
  Future<PushToken?> getToken() async => initial;

  @override
  Stream<PushToken> get onTokenRefresh => refreshes.stream;

  @override
  Stream<void> get onInboxSignal => signals.stream;

  @override
  Future<bool> requestPermission() async {
    requestPermissionCalls++;
    await permissionGate?.future;
    if (throwOnRequestPermission) throw StateError('permission failed');
    return permissionGranted;
  }

  @override
  Future<bool> areNotificationsEnabled() async => permissionGranted;

  @override
  Future<void> setAutoInitEnabled(bool enabled) async {
    autoInitChanges.add(enabled);
  }

  Future<void> close() async {
    await refreshes.close();
    await signals.close();
  }
}

class _FakeFcmClient implements FcmClient {
  String? token;
  bool throwOnGetToken = false;
  bool throwOnSetAutoInit = false;
  final autoInitChanges = <bool>[];
  Map<String, dynamic>? initialMessage;
  int initialMessageCalls = 0;
  AuthorizationStatus permissionResult = AuthorizationStatus.authorized;
  AuthorizationStatus currentStatus = AuthorizationStatus.authorized;
  bool throwOnPermission = false;

  final tokenRefresh = StreamController<String>.broadcast();
  final messages = StreamController<Map<String, dynamic>>.broadcast();
  final openedApp = StreamController<Map<String, dynamic>>.broadcast();

  @override
  Future<String?> getToken() async {
    if (throwOnGetToken) throw StateError('play services unavailable');
    return token;
  }

  @override
  Future<void> setAutoInitEnabled(bool enabled) async {
    autoInitChanges.add(enabled);
    if (throwOnSetAutoInit) throw StateError('auto-init error');
  }

  @override
  Stream<String> get onTokenRefresh => tokenRefresh.stream;

  @override
  Stream<Map<String, dynamic>> get onMessage => messages.stream;

  @override
  Stream<Map<String, dynamic>> get onMessageOpenedApp => openedApp.stream;

  @override
  Future<Map<String, dynamic>?> getInitialMessage() async {
    initialMessageCalls++;
    return initialMessage;
  }

  @override
  Future<AuthorizationStatus> requestPermission() async {
    if (throwOnPermission) throw StateError('permission error');
    return permissionResult;
  }

  @override
  Future<AuthorizationStatus> getAuthorizationStatus() async {
    if (throwOnPermission) throw StateError('settings error');
    return currentStatus;
  }

  Future<void> close() async {
    await tokenRefresh.close();
    await messages.close();
    await openedApp.close();
  }
}

void main() {
  test('registers initial token, updates on refresh, wakes inbox on signal',
      () async {
    final requests = <(String, String, Map<String, dynamic>?)>[];
    final client = MockClient((req) async {
      final body = req.body.isEmpty
          ? null
          : jsonDecode(req.body) as Map<String, dynamic>;
      requests.add((req.method, req.url.path, body));
      if (req.method == 'DELETE') return http.Response('', 204);
      return http.Response('{"status":"ok"}', 200);
    });
    final api = ApiClient(
      baseUrl: 'https://api.example.test',
      httpClient: client,
      onTokens: (_) async {},
    )..restore(SessionTokens(
        accessToken: 'tok',
        accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
        refreshToken: 'ref',
        refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
        userId: 'u1',
        deviceId: 'd1',
      ));

    final gw = _FakePushGateway(const PushToken('fcm', 'tok-1'));
    addTearDown(gw.close);
    var woke = 0;
    final mgr = PushManager(
      api: api,
      gateway: gw,
      onInboxSignal: () async => woke++,
    );

    await mgr.start();
    expect(gw.requestPermissionCalls, 1);
    expect(requests.length, 1);
    expect(requests.first.$1, 'PUT');
    expect(requests.first.$2, '/v1/devices/push-token');
    expect(requests.first.$3, {'platform': 'fcm', 'token': 'tok-1'});

    // Duplicate token is ignored.
    gw.refreshes.add(const PushToken('fcm', 'tok-1'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(requests.length, 1);

    // New token triggers PUT.
    gw.refreshes.add(const PushToken('fcm', 'tok-2'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(requests.length, 2);
    expect(requests.last.$1, 'PUT');
    expect(requests.last.$2, '/v1/devices/push-token');
    expect(requests.last.$3, {'platform': 'fcm', 'token': 'tok-2'});

    // Push signal wakes up inbox sync.
    gw.signals.add(null);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(woke, 1);

    await mgr.unregister();
    expect(requests.last.$1, 'DELETE');
    expect(requests.last.$2, '/v1/devices/push-token');
    expect(gw.autoInitChanges, [true]);

    // After unregister, ensureRegistered does not re-register.
    final countAfterUnregister = requests.length;
    await mgr.ensureRegistered();
    expect(requests.length, countAfterUnregister);

    await mgr.stop();
  });

  test('denied or throwing notification permission does not break start',
      () async {
    final puts = <String>[];
    final client = MockClient((req) async {
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      puts.add(body['token'] as String);
      return http.Response('{"status":"ok"}', 200);
    });
    final api = _authedApi(client);
    final gw = _FakePushGateway(
      const PushToken('fcm', 'tok-denied'),
      permissionGranted: false,
      throwOnRequestPermission: true,
    );
    addTearDown(gw.close);
    final mgr = PushManager(
      api: api,
      gateway: gw,
      onInboxSignal: () async {},
    );

    await mgr.start();
    expect(gw.requestPermissionCalls, 1);
    expect(puts, ['tok-denied']);
    await mgr.stop();
  });

  test('legacy push permission marker does not suppress iOS prompt', () async {
    final settings = SettingsStore(MemoryStore());
    await settings.markPushPermissionAsked();
    expect(await settings.iosPushPermissionAsked(), isFalse);
    await settings.markIosPushPermissionAsked();
    expect(await settings.iosPushPermissionAsked(), isTrue);
  });

  test('notification permission is requested only once per installation',
      () async {
    final client = MockClient((_) async => http.Response('{"status":"ok"}', 200));
    final api = _authedApi(client);
    final settings = SettingsStore(MemoryStore());
    final gw = _FakePushGateway(const PushToken('fcm', 'tok-1'));
    addTearDown(gw.close);

    final mgr1 = PushManager(
      api: api,
      gateway: gw,
      onInboxSignal: () async {},
      wasPermissionAsked: settings.pushPermissionAsked,
      markPermissionAsked: settings.markPushPermissionAsked,
    );
    await mgr1.start();
    expect(gw.requestPermissionCalls, 1);
    await mgr1.stop();

    // Second start (e.g. cold restart or re-login) does not prompt again.
    final mgr2 = PushManager(
      api: api,
      gateway: gw,
      onInboxSignal: () async {},
      wasPermissionAsked: settings.pushPermissionAsked,
      markPermissionAsked: settings.markPushPermissionAsked,
    );
    await mgr2.start();
    expect(gw.requestPermissionCalls, 1);
    await mgr2.stop();
  });

  test('permission marker is written only after the prompt returns',
      () async {
    final client = MockClient((_) async => http.Response('{"status":"ok"}', 200));
    final api = _authedApi(client);
    final settings = SettingsStore(MemoryStore());
    final gate = Completer<void>();
    final gw = _FakePushGateway(const PushToken('fcm', 'tok-1'),
        permissionGate: gate);
    addTearDown(gw.close);

    final mgr = PushManager(
      api: api,
      gateway: gw,
      onInboxSignal: () async {},
      wasPermissionAsked: settings.pushPermissionAsked,
      markPermissionAsked: settings.markPushPermissionAsked,
    );
    final started = mgr.start();
    await pumpEventQueue();
    // The system dialog is still open (app could be killed now): not marked.
    expect(gw.requestPermissionCalls, 1);
    expect(await settings.pushPermissionAsked(), isFalse);

    gate.complete();
    await started;
    expect(await settings.pushPermissionAsked(), isTrue);
    await mgr.stop();
  });

  test('permission marker is written when the prompt throws', () async {
    final client = MockClient((_) async => http.Response('{"status":"ok"}', 200));
    final api = _authedApi(client);
    final settings = SettingsStore(MemoryStore());
    final gw = _FakePushGateway(const PushToken('fcm', 'tok-1'),
        throwOnRequestPermission: true);
    addTearDown(gw.close);

    final mgr = PushManager(
      api: api,
      gateway: gw,
      onInboxSignal: () async {},
      wasPermissionAsked: settings.pushPermissionAsked,
      markPermissionAsked: settings.markPushPermissionAsked,
    );
    await mgr.start();
    expect(gw.requestPermissionCalls, 1);
    expect(await settings.pushPermissionAsked(), isTrue);
    await mgr.stop();
  });

  test('concurrent ensureRegistered and register issue one PUT per token',
      () async {
    final putGate = Completer<void>();
    final puts = <String>[];
    final client = MockClient((req) async {
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      puts.add(body['token'] as String);
      await putGate.future;
      return http.Response('{"status":"ok"}', 200);
    });
    final api = _authedApi(client);
    final gw = _FakePushGateway(const PushToken('fcm', 'tok-1'));
    addTearDown(gw.close);
    final mgr = PushManager(
      api: api,
      gateway: gw,
      onInboxSignal: () async {},
    );

    final f1 = mgr.ensureRegistered();
    final f2 = mgr.register(const PushToken('fcm', 'tok-1'));
    final f3 = mgr.ensureRegistered();
    putGate.complete();
    await Future.wait([f1, f2, f3]);

    expect(puts, ['tok-1']);
    await mgr.stop();
  });

  test('token refresh during in-flight PUT triggers second PUT with new token',
      () async {
    final firstPutStarted = Completer<void>();
    final releaseFirstPut = Completer<void>();
    final puts = <String>[];
    final client = MockClient((req) async {
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      final tok = body['token'] as String;
      puts.add(tok);
      if (tok == 'tok-1') {
        firstPutStarted.complete();
        await releaseFirstPut.future;
      }
      return http.Response('{"status":"ok"}', 200);
    });
    final api = _authedApi(client);
    final gw = _FakePushGateway(const PushToken('fcm', 'tok-1'));
    addTearDown(gw.close);
    final mgr = PushManager(
      api: api,
      gateway: gw,
      onInboxSignal: () async {},
    );

    final startFuture = mgr.start();
    await firstPutStarted.future;
    gw.refreshes.add(const PushToken('fcm', 'tok-2'));
    releaseFirstPut.complete();
    await startFuture;
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(puts, ['tok-1', 'tok-2']);
    await mgr.stop();
  });

  test(
      'unregister waits for in-flight PUT before DELETE and prevents re-register',
      () async {
    final putStarted = Completer<void>();
    final releasePut = Completer<void>();
    final order = <String>[];
    final client = MockClient((req) async {
      if (req.method == 'PUT') {
        order.add('PUT:start');
        putStarted.complete();
        await releasePut.future;
        order.add('PUT:end');
        return http.Response('{"status":"ok"}', 200);
      }
      order.add('DELETE');
      return http.Response('', 204);
    });
    final api = _authedApi(client);
    final gw = _FakePushGateway(const PushToken('fcm', 'tok-1'));
    addTearDown(gw.close);
    final mgr = PushManager(
      api: api,
      gateway: gw,
      onInboxSignal: () async {},
    );

    final regFuture = mgr.ensureRegistered();
    await putStarted.future;
    final unregFuture = mgr.unregister();
    // DELETE must not fire while PUT is still in flight.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(order, ['PUT:start']);

    releasePut.complete();
    await Future.wait([regFuture, unregFuture]);
    expect(order, ['PUT:start', 'PUT:end', 'DELETE']);

    // ensureRegistered after unregister must be a no-op.
    await mgr.ensureRegistered();
    expect(order, ['PUT:start', 'PUT:end', 'DELETE']);
    await mgr.stop();
  });

  group('FcmPushGateway', () {
    test('getToken maps non-empty token to fcm and handles empty/error',
        () async {
      final fcm = _FakeFcmClient()..token = 'fcm-abc';
      final gw = FcmPushGateway(client: fcm);
      addTearDown(() async {
        await gw.dispose();
        await fcm.close();
      });

      expect(await gw.getToken(), const PushToken('fcm', 'fcm-abc'));

      fcm.token = '';
      expect(await gw.getToken(), isNull);

      fcm.token = null;
      expect(await gw.getToken(), isNull);

      fcm.throwOnGetToken = true;
      expect(await gw.getToken(), isNull);
    });

    test('onTokenRefresh forwards non-empty tokens and ignores empty ones',
        () async {
      final fcm = _FakeFcmClient();
      final gw = FcmPushGateway(client: fcm);
      addTearDown(() async {
        await gw.dispose();
        await fcm.close();
      });

      final seen = <PushToken>[];
      final sub = gw.onTokenRefresh.listen(seen.add);
      addTearDown(sub.cancel);

      fcm.tokenRefresh.add('');
      fcm.tokenRefresh.add('tok-new-1');
      fcm.tokenRefresh.add('tok-new-2');
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(seen, [
        const PushToken('fcm', 'tok-new-1'),
        const PushToken('fcm', 'tok-new-2'),
      ]);
    });

    test(
        'onInboxSignal emits for inbox onMessage, onMessageOpenedApp, and '
        'cold-start getInitialMessage, ignoring non-inbox payloads', () async {
      final fcm = _FakeFcmClient()..initialMessage = {'type': 'inbox'};
      final gw = FcmPushGateway(client: fcm);
      addTearDown(() async {
        await gw.dispose();
        await fcm.close();
      });

      var signals = 0;
      final sub = gw.onInboxSignal.listen((_) => signals++);
      addTearDown(sub.cancel);

      // Cold-start initial message triggers one signal.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(fcm.initialMessageCalls, 1);
      expect(signals, 1);

      // Foreground message: only type == 'inbox' triggers a signal.
      fcm.messages.add({'type': 'other'});
      fcm.messages.add(<String, dynamic>{});
      fcm.messages.add({'type': 'inbox'});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(signals, 2);

      // Notification tap from background: only type == 'inbox' triggers.
      fcm.openedApp.add({'type': 'promo'});
      fcm.openedApp.add({'type': 'inbox'});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(signals, 3);

      // Re-subscribing does not re-read getInitialMessage.
      await sub.cancel();
      final sub2 = gw.onInboxSignal.listen((_) => signals++);
      addTearDown(sub2.cancel);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(fcm.initialMessageCalls, 1);
      expect(signals, 3);
    });

    test('permission helpers map AuthorizationStatus and handle errors',
        () async {
      final fcm = _FakeFcmClient();
      final gw = FcmPushGateway(client: fcm);
      addTearDown(() async {
        await gw.dispose();
        await fcm.close();
      });

      fcm.permissionResult = AuthorizationStatus.authorized;
      expect(await gw.requestPermission(), isTrue);

      fcm.permissionResult = AuthorizationStatus.provisional;
      expect(await gw.requestPermission(), isTrue);

      fcm.permissionResult = AuthorizationStatus.denied;
      expect(await gw.requestPermission(), isFalse);

      fcm.currentStatus = AuthorizationStatus.denied;
      expect(await gw.areNotificationsEnabled(), isFalse);

      fcm.currentStatus = AuthorizationStatus.authorized;
      expect(await gw.areNotificationsEnabled(), isTrue);

      fcm.throwOnPermission = true;
      expect(await gw.requestPermission(), isFalse);
      expect(await gw.areNotificationsEnabled(), isTrue);
    });

    test('setAutoInitEnabled delegates to FcmClient and swallows errors',
        () async {
      final fcm = _FakeFcmClient();
      final gw = FcmPushGateway(client: fcm);
      addTearDown(() async {
        await gw.dispose();
        await fcm.close();
      });

      await gw.setAutoInitEnabled(true);
      await gw.setAutoInitEnabled(false);
      expect(fcm.autoInitChanges, [true, false]);

      fcm.throwOnSetAutoInit = true;
      await gw.setAutoInitEnabled(false);
      expect(fcm.autoInitChanges, [true, false, false]);
    });

    test('stream errors from FcmClient are swallowed without crashing',
        () async {
      final fcm = _FakeFcmClient();
      final gw = FcmPushGateway(client: fcm);
      addTearDown(() async {
        await gw.dispose();
        await fcm.close();
      });

      final signals = <void>[];
      final refreshes = <PushToken>[];
      final s1 = gw.onInboxSignal.listen(signals.add);
      final s2 = gw.onTokenRefresh.listen(refreshes.add);
      addTearDown(s1.cancel);
      addTearDown(s2.cancel);

      fcm.messages.addError(StateError('msg channel error'));
      fcm.openedApp.addError(StateError('opened channel error'));
      fcm.tokenRefresh.addError(StateError('token channel error'));
      fcm.messages.add({'type': 'inbox'});
      fcm.tokenRefresh.add('tok-after-err');
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(signals.length, 1);
      expect(refreshes, [const PushToken('fcm', 'tok-after-err')]);
    });
  });

  test('iOS permission methods use channel and handle failures', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('test.ios.push');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var enabled = true;
    var fail = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (fail) throw PlatformException(code: 'unavailable');
      return enabled;
    });
    final gateway = PlatformPushGateway(channel);
    addTearDown(() async {
      await gateway.dispose();
      messenger.setMockMethodCallHandler(channel, null);
    });
    expect(await gateway.requestPermission(), isTrue);
    expect(await gateway.areNotificationsEnabled(), isTrue);
    enabled = false;
    expect(await gateway.requestPermission(), isFalse);
    expect(await gateway.areNotificationsEnabled(), isFalse);
    fail = true;
    expect(await gateway.requestPermission(), isFalse);
    expect(await gateway.areNotificationsEnabled(), isTrue);
  });

  test('createPushGateway selects gateway by platform', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final fcm = _FakeFcmClient();
    addTearDown(fcm.close);

    final android = createPushGateway(
      platform: TargetPlatform.android,
      fcmClient: fcm,
    );
    expect(android, isA<FcmPushGateway>());
    await android.dispose();

    final ios = createPushGateway(platform: TargetPlatform.iOS);
    expect(ios, isA<PlatformPushGateway>());
    await ios.dispose();

    expect(
      createPushGateway(platform: TargetPlatform.linux),
      isA<NoopPushGateway>(),
    );
    expect(
      createPushGateway(platform: TargetPlatform.macOS),
      isA<NoopPushGateway>(),
    );
    expect(
      createPushGateway(platform: TargetPlatform.android, isWeb: true),
      isA<NoopPushGateway>(),
    );
  });

  testWidgets('SettingsScreen shows notice only when notifications are off',
      (tester) async {
    Future<void> pumpSettings(bool enabled) async {
      final gw = _FakePushGateway(null, permissionGranted: enabled);
      addTearDown(gw.close);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pushGatewayProvider.overrideWithValue(gw),
            readReceiptsProvider.overrideWith((_) => Stream.value(true)),
          ],
          child: MaterialApp(
            localizationsDelegates: S.delegates,
            supportedLocales: S.supportedLocales,
            locale: const Locale('en'),
            home: const SettingsScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await pumpSettings(false);
    expect(find.text('Notifications are off'), findsOneWidget);

    await pumpSettings(true);
    expect(find.text('Notifications are off'), findsNothing);
  });

  group('SignOutHook & AuthController.signOut', () {
    test('SignOutHook.clear removes registered closure and run bounds timeout',
        () async {
      final hook = SignOutHook(timeout: const Duration(milliseconds: 30));
      var calls = 0;
      Future<void> fn() async => calls++;
      hook.register(fn);
      hook.clear(fn);
      await hook.run();
      expect(calls, 0);

      // Hanging hook times out cleanly without throwing.
      final neverCompletes = Completer<void>();
      hook.register(() => neverCompletes.future);
      await hook.run();
    });

    test('signOut runs unregister before logout, ignores concurrent double '
        'call, and does not hang on hook timeout', () async {
      final order = <String>[];
      final logoutGate = Completer<void>();
      var logoutCalls = 0;
      final client = MockClient((req) async {
        if (req.url.path == '/v1/session/logout') {
          logoutCalls++;
          order.add('logout');
          await logoutGate.future;
          return http.Response('', 204);
        }
        return http.Response('{"status":"ok"}', 200);
      });
      final store = MemoryStore();
      final gw = _FakePushGateway(const PushToken('fcm', 'tok-1'));
      addTearDown(gw.close);
      final hook = SignOutHook(timeout: const Duration(milliseconds: 40));
      var hookCalls = 0;
      hook.register(() async {
        hookCalls++;
        order.add('unregister');
      });

      final container = ProviderContainer(overrides: [
        keyValueStoreProvider.overrideWithValue(store),
        httpClientProvider.overrideWithValue(client),
        pushGatewayProvider.overrideWithValue(gw),
        signOutHookProvider.overrideWithValue(hook),
      ]);
      addTearDown(container.dispose);

      // Let the controller finish its initial signed-out bootstrap before
      // seeding a session, so it cannot race sign-out with device setup.
      final ctrl = container.read(authProvider.notifier);
      while (container.read(authProvider).stage == AuthStage.starting) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      // Seed an active session so _api.logout() sends POST /v1/session/logout.
      await container.read(apiClientProvider).setSession(SessionTokens(
            accessToken: 'tok',
            accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
            refreshToken: 'ref',
            refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
            userId: 'u1',
            deviceId: 'd1',
          ));

      // Concurrent double signOut triggers hook and logout only once.
      final f1 = ctrl.signOut();
      final f2 = ctrl.signOut();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      logoutGate.complete();
      await Future.wait([f1, f2]);

      expect(hookCalls, 1);
      expect(logoutCalls, 1);
      expect(order, ['unregister', 'logout']);
      expect(gw.autoInitChanges, isEmpty);
      expect(container.read(authProvider).stage, AuthStage.signedOut);

      // Hanging hook times out and signOut still completes and calls logout.
      await container.read(apiClientProvider).setSession(SessionTokens(
            accessToken: 'tok2',
            accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
            refreshToken: 'ref2',
            refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
            userId: 'u1',
            deviceId: 'd1',
          ));
      hook.register(() => Completer<void>().future);
      await ctrl.signOut();
      expect(logoutCalls, 2);
      expect(container.read(authProvider).stage, AuthStage.signedOut);
    });

    test('in-flight refresh completing after signOut does not resurrect session',
        () async {
      final refreshStarted = Completer<void>();
      final releaseRefresh = Completer<void>();
      final client = MockClient((req) async {
        if (req.url.path == '/v1/session/refresh') {
          refreshStarted.complete();
          await releaseRefresh.future;
          return http.Response(
            jsonEncode(SessionTokens(
              accessToken: 'access-new',
              accessExpiresAt: DateTime.utc(2030),
              refreshToken: 'refresh-new',
              refreshExpiresAt: DateTime.utc(2030),
              userId: 'u1',
              deviceId: 'd1',
            ).toJson()),
            200,
          );
        }
        if (req.url.path == '/v1/session/logout') {
          return http.Response('{"error":{"code":"session_expired"}}', 401);
        }
        return http.Response('', 204);
      });
      final store = MemoryStore();
      final gw = _FakePushGateway(const PushToken('fcm', 'tok-1'));
      addTearDown(gw.close);
      final hook = SignOutHook(timeout: const Duration(milliseconds: 40));

      final container = ProviderContainer(overrides: [
        keyValueStoreProvider.overrideWithValue(store),
        httpClientProvider.overrideWithValue(client),
        pushGatewayProvider.overrideWithValue(gw),
        signOutHookProvider.overrideWithValue(hook),
      ]);
      addTearDown(container.dispose);

      final api = container.read(apiClientProvider);
      container.read(authProvider.notifier);
      while (container.read(authProvider).stage == AuthStage.starting) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      // Expired access token: DELETE /v1/devices/push-token triggers refresh.
      await api.setSession(SessionTokens(
            accessToken: 'access-old',
            accessExpiresAt: DateTime.utc(2000),
            refreshToken: 'refresh-old',
            refreshExpiresAt: DateTime.utc(2030),
            userId: 'u1',
            deviceId: 'd1',
          ));

      final mgr = PushManager(
        api: api,
        gateway: gw,
        onInboxSignal: () async {},
      );
      hook.register(mgr.unregister);

      // signOut starts hook (which hangs on refresh), times out, and logs out.
      await container.read(authProvider.notifier).signOut();
      await refreshStarted.future;
      expect(api.tokens, isNull);
      expect(await container.read(authStoreProvider).loadSession(), isNull);

      // Delayed refresh finally returns 200: must not restore or persist tokens.
      releaseRefresh.complete();
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(api.tokens, isNull);
      expect(await container.read(authStoreProvider).loadSession(), isNull);
      expect(store.data.containsKey('auth.session'), isFalse);
      await mgr.stop();
    });
  });
}

ApiClient _authedApi(http.Client client) => ApiClient(
      baseUrl: 'https://api.example.test',
      httpClient: client,
      onTokens: (_) async {},
    )..restore(SessionTokens(
        accessToken: 'tok',
        accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
        refreshToken: 'ref',
        refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
        userId: 'u1',
        deviceId: 'd1',
      ));
