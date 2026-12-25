import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/auth/auth_controller.dart';
import 'package:messenger/auth/passkeys.dart';
import 'package:messenger/crypto/device_keys.dart';
import 'package:messenger/providers.dart';
import 'package:messenger/storage/secure_store.dart';

class FakePasskeys implements PasskeyGateway {
  int creates = 0, gets = 0;
  PasskeyFailure? failNext;
  String? nextUserHandle = 'dTEtaGFuZGxl'; // base64url("u1-handle")

  @override
  Future<Map<String, dynamic>> create(Map<String, dynamic> options) async {
    _maybeFail();
    creates++;
    return {'id': 'cred', 'type': 'public-key', 'response': {}};
  }

  @override
  Future<Map<String, dynamic>> get(Map<String, dynamic> options) async {
    _maybeFail();
    gets++;
    return {
      'id': 'cred',
      'type': 'public-key',
      'response': {
        if (nextUserHandle != null) 'userHandle': nextUserHandle,
      },
    };
  }

  void _maybeFail() {
    final f = failNext;
    failNext = null;
    if (f != null) throw PasskeyException(f);
  }
}

/// In-memory stand-in for the parts of the API used by sign-up and sign-in.
class FakeServer {
  final requests = <http.Request>[];
  bool accountHasOtherDevice = false;
  bool replaceNeedsFreshAuth = false;
  bool emailInUse = false;
  int _sessions = 0;

  List<Map<String, dynamic>> bodies(String path) => [
        for (final r in requests)
          if (r.url.path == path)
            r.body.isEmpty ? {} : jsonDecode(r.body) as Map<String, dynamic>,
      ];

  Map<String, dynamic> _session(String? deviceId) => SessionTokens(
        accessToken: 'access-${++_sessions}',
        accessExpiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
        refreshToken: 'refresh-$_sessions',
        refreshExpiresAt: DateTime.now().toUtc().add(const Duration(days: 30)),
        userId: 'u1',
        deviceId: deviceId,
      ).toJson();

  late final client = MockClient((req) async {
    requests.add(req);
    final body =
        req.body.isEmpty ? <String, dynamic>{} : jsonDecode(req.body) as Map;
    switch (req.url.path) {
      case '/v1/signup/email/start':
        return _json(200, {
          'attempt_id': 'a1',
          'expires_at': '2030-01-01T00:00:00Z',
        });
      case '/v1/signup/email/verify':
        if (body['code'] != '123456') {
          return _err(400, 'code_invalid', {'attempts_left': 4});
        }
        return _json(200, {
          'registration_token': 'rt',
          'expires_at': '2030-01-01T00:00:00Z',
          'email_in_use': emailInUse,
        });
      case '/v1/passkeys/register/options':
        return _json(200, {
          'ceremony_id': 'c1',
          'options': {
            'challenge': 'Y2hhbGxlbmdl',
            'rpId': 'messenger.test',
            'user': {'id': 'dTEtaGFuZGxl'},
          },
        });
      case '/v1/passkeys/login/options':
        return _json(200, {
          'ceremony_id': 'c1',
          'options': {'challenge': 'Y2hhbGxlbmdl', 'rpId': 'messenger.test'},
        });
      case '/v1/passkeys/register/finish':
        return _json(201, _session(null));
      case '/v1/passkeys/login/finish':
        final bound = body['device_id'] == 'd-same' &&
            body['device_secret'] == 'secret-same';
        return _json(200, _session(bound ? 'd-same' : null));
      case '/v1/devices':
        if (accountHasOtherDevice) {
          return _err(409, 'device_exists', {'active_device_id': 'd-old'});
        }
        return _json(201, {'device_id': 'd-new', 'device_secret': 'secret'});
      case '/v1/devices/replace':
        if (replaceNeedsFreshAuth) {
          replaceNeedsFreshAuth = false;
          return _err(403, 'fresh_auth_required');
        }
        return _json(201, {
          'device_id': 'd-new',
          'device_secret': 'secret',
          'replaced_device_id': 'd-old',
        });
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

void main() {
  late MemoryStore kv;
  late FakeServer server;
  late FakePasskeys passkeys;

  setUp(() {
    kv = MemoryStore();
    server = FakeServer();
    passkeys = FakePasskeys();
  });

  ProviderContainer makeContainer() {
    final c = ProviderContainer(overrides: [
      keyValueStoreProvider.overrideWithValue(kv),
      httpClientProvider.overrideWithValue(server.client),
      passkeyGatewayProvider.overrideWithValue(passkeys),
    ]);
    addTearDown(c.dispose);
    return c;
  }

  Future<AuthState> waitFor(ProviderContainer c, AuthStage stage) {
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

  test('sign-up: email, code, passkey, then the device is registered',
      () async {
    final c = makeContainer();
    await waitFor(c, AuthStage.signedOut);
    final auth = c.read(authProvider.notifier);

    final attempt = await auth.startEmail('alice@example.com');
    await expectLater(
      auth.verifyCode(attempt.attemptId, '000000'),
      throwsA(isA<ApiException>()
          .having((e) => e.details['attempts_left'], 'left', 4)),
    );
    final verified = await auth.verifyCode(attempt.attemptId, '123456');
    expect(verified.emailInUse, isFalse);
    await auth.createAccount(verified.registrationToken, 'Alice');

    final s = await waitFor(c, AuthStage.ready);
    expect(s.deviceId, 'd-new');
    expect(server.bodies('/v1/passkeys/register/options').single,
        {'registration_token': 'rt', 'display_name': 'Alice'});

    final keys = server.bodies('/v1/devices').single;
    expect(base64Decode(keys['identity_key'] as String), hasLength(33));
    expect(keys['one_time_prekeys'],
        hasLength(DeviceKeyStore.oneTimePrekeyCount));
    // PQXDH: 100 one-time Kyber-1024 prekeys and a last-resort one, all signed.
    final pq = (keys['pq_one_time_prekeys'] as List).cast<Map<String, dynamic>>();
    expect(pq, hasLength(DeviceKeyStore.kyberPrekeyCount));
    final lastResort = keys['pq_last_resort_prekey'] as Map<String, dynamic>;
    for (final k in [...pq, lastResort]) {
      // Kyber-1024 public key with its type byte, under the server's 2048 limit.
      expect(base64Decode(k['public_key'] as String), hasLength(1569));
      expect(base64Decode(k['signature'] as String), hasLength(64));
    }
    final kyberIds = {for (final k in pq) k['key_id'], lastResort['key_id']};
    expect(kyberIds, hasLength(DeviceKeyStore.kyberPrekeyCount + 1));
    expect(lastResort['key_id'], DeviceKeyStore.kyberLastResortId);
    final spk = keys['signed_prekey'] as Map<String, dynamic>;
    expect(spk.keys, containsAll(['key_id', 'public_key', 'signature']));

    final device = await AuthStore(kv).loadDevice('u1');
    expect(device?.deviceId, 'd-new');
    expect(device?.deviceSecret, 'secret');
    expect((await AuthStore(kv).loadSession())?.deviceId, 'd-new');
    expect(await DeviceKeyStore(kv, 'u1').active(), isNotNull);
    expect(
        await AuthStore(kv).findUserIdByPasskeyHandle('dTEtaGFuZGxl'), 'u1');
  });

  test('a used email gives a token for a new account and says so', () async {
    server.emailInUse = true;
    final c = makeContainer();
    await waitFor(c, AuthStage.signedOut);
    final auth = c.read(authProvider.notifier);

    final attempt = await auth.startEmail('alice@example.com');
    final verified = await auth.verifyCode(attempt.attemptId, '123456');
    expect(verified.emailInUse, isTrue);
    expect(verified.registrationToken, 'rt');
    // Nothing signs in until the user confirms and creates the new account.
    expect(c.read(authProvider).stage, AuthStage.signedOut);
    expect(server.bodies('/v1/passkeys/login/finish'), isEmpty);

    // Confirmed: the consent goes with the registration options.
    await auth.createAccount(verified.registrationToken, 'Alice',
        moveEmail: true);
    await waitFor(c, AuthStage.ready);
    expect(server.bodies('/v1/passkeys/register/options').single, {
      'registration_token': 'rt',
      'display_name': 'Alice',
      'move_email': true,
    });
  });

  test('cancelled passkey dialog can be retried with the same token',
      () async {
    final c = makeContainer();
    await waitFor(c, AuthStage.signedOut);
    final auth = c.read(authProvider.notifier);

    passkeys.failNext = PasskeyFailure.cancelled;
    await expectLater(auth.createAccount('rt', 'Alice'),
        throwsA(isA<PasskeyException>()));
    expect(c.read(authProvider).stage, AuthStage.signedOut);

    await auth.createAccount('rt', 'Alice');
    await waitFor(c, AuthStage.ready);
  });

  test('new phone: device conflict, replace asks for a fresh passkey',
      () async {
    server
      ..accountHasOtherDevice = true
      ..replaceNeedsFreshAuth = true;
    final c = makeContainer();
    await waitFor(c, AuthStage.signedOut);

    await c.read(authProvider.notifier).signIn();
    await waitFor(c, AuthStage.deviceConflict);

    await c.read(authProvider.notifier).replaceDevice();
    final s = await waitFor(c, AuthStage.ready);
    expect(s.deviceId, 'd-new');
    expect(passkeys.gets, 2);
    // Same pending keys were offered to /devices and both /replace calls.
    final identities = {
      for (final b in [
        ...server.bodies('/v1/devices'),
        ...server.bodies('/v1/devices/replace'),
      ])
        b['identity_key'],
    };
    expect(identities, hasLength(1));
  });

  test('same phone: sign-in sends device credentials and binds at once',
      () async {
    final store = AuthStore(kv);
    await store
        .saveDevice(const DeviceCredentials('u1', 'd-same', 'secret-same'));
    await store.savePasskeyHandle('dTEtaGFuZGxl', 'u1');
    final keys = DeviceKeyStore(kv, 'u1');
    await keys.activate(await keys.pendingOrGenerate());

    final c = makeContainer();
    await waitFor(c, AuthStage.signedOut);
    await c.read(authProvider.notifier).signIn();

    final s = await waitFor(c, AuthStage.ready);
    expect(s.deviceId, 'd-same');
    final finish = server.bodies('/v1/passkeys/login/finish').single;
    expect(finish['device_id'], 'd-same');
    expect(finish['device_secret'], 'secret-same');
    expect(server.bodies('/v1/devices'), isEmpty);
  });

  test('restart with a bound session goes straight to ready, offline',
      () async {
    await AuthStore(kv)
        .saveDevice(const DeviceCredentials('u1', 'd1', 'secret'));
    await AuthStore(kv).saveSession(SessionTokens(
      accessToken: 'a',
      accessExpiresAt: DateTime.utc(2000),
      refreshToken: 'r',
      refreshExpiresAt: DateTime.utc(2030),
      userId: 'u1',
      deviceId: 'd1',
    ));
    final keys = DeviceKeyStore(kv, 'u1');
    await keys.activate(await keys.pendingOrGenerate());

    final c = makeContainer();
    await waitFor(c, AuthStage.ready);
    expect(server.requests, isEmpty);
  });
}
