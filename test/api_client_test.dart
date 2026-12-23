import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/config.dart';

SessionTokens tokens(String n, {DateTime? accessExpires}) => SessionTokens(
      accessToken: 'access-$n',
      accessExpiresAt: accessExpires ?? DateTime.utc(2030),
      refreshToken: 'refresh-$n',
      refreshExpiresAt: DateTime.utc(2030),
      userId: 'u1',
      deviceId: 'd1',
    );

http.Response json(int status, Object body, {Map<String, String>? headers}) =>
    http.Response(jsonEncode(body), status,
        headers: {'content-type': 'application/json', ...?headers});

http.Response error(int status, String code, {Map<String, dynamic>? details}) =>
    json(status, {
      'error': {'code': code, 'message': code, 'details': ?details},
    });

void main() {
  test('sends the app version on every request', () async {
    final seen = <String?>[];
    final api = ApiClient(
      baseUrl: 'http://x',
      onTokens: (_) async {},
      httpClient: MockClient((req) async {
        seen.add(req.headers[clientVersionHeader]);
        return json(200, {});
      }),
    )..restore(tokens('1'));
    await api.post('/v1/signup/email/start', {'email': 'a@b.c'});
    await api.authGet('/v1/me');
    expect(seen, [appVersion, appVersion]);
  });

  test('appVersion matches pubspec.yaml', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final m = RegExp(r'^version:\s*([0-9]+\.[0-9]+\.[0-9]+)', multiLine: true)
        .firstMatch(pubspec);
    expect(m?.group(1), appVersion);
  });

  test('client_update_required is reported once per response and thrown',
      () async {
    var calls = 0;
    final api = ApiClient(
      baseUrl: 'http://x',
      onTokens: (_) async {},
      onUpdateRequired: () => calls++,
      httpClient: MockClient((_) async =>
          error(426, 'client_update_required', details: {'min_version': '2.0.0'})),
    )..restore(tokens('1'));
    await expectLater(
      api.authGet('/v1/me'),
      throwsA(isA<ApiException>()
          .having((e) => e.isUpdateRequired, 'isUpdateRequired', true)
          .having((e) => e.details['min_version'], 'min_version', '2.0.0')),
    );
    expect(calls, 1);
  });

  test('parses the error envelope and Retry-After', () async {
    final api = ApiClient(
      baseUrl: 'http://x',
      onTokens: (_) async {},
      httpClient: MockClient((_) async => json(429, {
            'error': {'code': 'rate_limited', 'message': 'slow down'},
          }, headers: {'retry-after': '120'})),
    );
    await expectLater(
      api.post('/v1/signup/email/start', {'email': 'a@b.c'}),
      throwsA(isA<ApiException>()
          .having((e) => e.code, 'code', 'rate_limited')
          .having((e) => e.retryAfter, 'retryAfter',
              const Duration(seconds: 120))),
    );
  });

  test('refreshes on session_expired, persists before retrying', () async {
    final persisted = <String?>[];
    final seenAuth = <String?>[];
    final api = ApiClient(
      baseUrl: 'http://x',
      onTokens: (t) async => persisted.add(t?.refreshToken),
      httpClient: MockClient((req) async {
        if (req.url.path == '/v1/session/refresh') {
          expect(jsonDecode(req.body)['refresh_token'], 'refresh-1');
          // The new refresh token must not be persisted yet at this point.
          expect(persisted, isEmpty);
          return json(200, tokens('2').toJson());
        }
        seenAuth.add(req.headers['Authorization']);
        if (req.headers['Authorization'] == 'Bearer access-1') {
          return error(401, 'session_expired');
        }
        return json(200, {'ok': true});
      }),
    );
    api.restore(tokens('1'));

    expect(await api.authGet('/v1/me'), {'ok': true});
    expect(seenAuth, ['Bearer access-1', 'Bearer access-2']);
    expect(persisted, ['refresh-2']);
    expect(api.tokens!.refreshToken, 'refresh-2');
  });

  test('concurrent refreshes are coalesced into one request', () async {
    var refreshCalls = 0;
    final gate = Completer<void>();
    final api = ApiClient(
      baseUrl: 'http://x',
      onTokens: (_) async {},
      httpClient: MockClient((req) async {
        if (req.url.path == '/v1/session/refresh') {
          refreshCalls++;
          await gate.future;
          return json(200, tokens('2').toJson());
        }
        return json(200, {});
      }),
    );
    // Access token already expired: both calls refresh proactively.
    api.restore(tokens('1', accessExpires: DateTime.utc(2000)));

    final a = api.authGet('/v1/me');
    final b = api.authGet('/v1/contacts');
    gate.complete();
    await Future.wait([a, b]);
    expect(refreshCalls, 1);
  });

  test('refresh_reused clears the session', () async {
    final persisted = <SessionTokens?>[];
    final api = ApiClient(
      baseUrl: 'http://x',
      onTokens: (t) async => persisted.add(t),
      httpClient: MockClient((req) async => error(401, 'refresh_reused')),
    );
    api.restore(tokens('1', accessExpires: DateTime.utc(2000)));

    await expectLater(
      api.authGet('/v1/me'),
      throwsA(isA<ApiException>()
          .having((e) => e.isSessionTerminal, 'terminal', isTrue)),
    );
    expect(api.tokens, isNull);
    expect(persisted, [null]);
  });

  test('network failure becomes NetworkException', () async {
    final api = ApiClient(
      baseUrl: 'http://x',
      onTokens: (_) async {},
      httpClient: MockClient((_) async => throw http.ClientException('down')),
    );
    await expectLater(api.post('/v1/passkeys/login/options'),
        throwsA(isA<NetworkException>()));
  });
}
