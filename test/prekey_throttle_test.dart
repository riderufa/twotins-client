import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:messenger/crypto/device_keys.dart';
import 'package:messenger/crypto/prekey_maintainer.dart';

import 'support/key_server.dart';
import 'support/signal_party.dart';

/// Ф-22: a burst of PreKey messages (everything a new contact sends until
/// this device replies) checks the key count at most once per window, and
/// the reason is not lost.
void main() {
  late Directory tmp;
  late Party alice, bob;
  late FakeKeyServer keys;
  late List<Map<String, dynamic>> inbox;
  late List<String> acked;
  late PrekeyMaintainer prekeys;
  late Messenger m;
  var n = 0;

  void build(PrekeyPolicy policy) {
    final api = ApiClient(
      baseUrl: 'https://api.example.test',
      httpClient: MockClient((req) async {
        if (req.url.path.startsWith('/v1/keys/')) return keys.handle(req);
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          final page =
              inbox.where((e) => !acked.contains(e['envelope_id'])).toList();
          return http.Response(
              jsonEncode({'envelopes': page, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
          acked.addAll(((jsonDecode(req.body) as Map)['envelope_ids'] as List)
              .cast<String>());
          return http.Response('{}', 200);
        }
        return http.Response('{"error":{"code":"not_found"}}', 404);
      }),
      onTokens: (_) async {},
    )..restore(SessionTokens(
        accessToken: 'tok',
        accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
        refreshToken: 'ref',
        refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
        userId: bob.userId,
        deviceId: bob.deviceId,
      ));
    prekeys = PrekeyMaintainer(
        api: api,
        store: bob.store,
        keys: DeviceKeyStore(bob.kv, bob.userId),
        policy: policy);
    m = Messenger(
      api: api,
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
      prekeys: prekeys,
    );
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('prekey_throttle_test');
    alice = Party('alice', 'dev-alice', tmp.path);
    bob = Party('bob', 'dev-bob', tmp.path);
    await alice.init();
    await bob.init();
    await alice.addContact(bob);
    await bob.addContact(alice);
    keys = FakeKeyServer(bob.keys);
    inbox = [];
    acked = [];
  });

  tearDown(() async {
    m.dispose();
    await prekeys.dispose();
    await alice.close();
    await bob.close();
    await tmp.delete(recursive: true);
  });

  /// One more message from Alice; Bob never replies, so each is a PreKey
  /// message.
  Future<void> preKeyMessage() async {
    final id = 'env-${++n}';
    final ct = await alice.encryptFor(
        bob,
        jsonEncode({
          'v': 1,
          'type': 'text',
          'id': 'msg-$id',
          'body': 'hi $n',
          'ts': DateTime.now().millisecondsSinceEpoch,
        }));
    expect(ct[0], 3); // PreKey message
    inbox.add({
      'envelope_id': id,
      'kind': 'direct',
      'sender_user_id': alice.userId,
      'sender_device_id': alice.deviceId,
      'version': 2,
      'ciphertext': base64Encode(ct),
      'accepted_at': DateTime.now().toUtc().toIso8601String(),
    });
    expect(await m.fetchInbox(), 1);
  }

  Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

  Future<void> eventually(bool Function() check, {int seconds = 5}) async {
    final end = DateTime.now().add(Duration(seconds: seconds));
    while (!check()) {
      if (DateTime.now().isAfter(end)) fail('condition not met');
      await wait(20);
    }
  }

  test('five PreKey messages within a minute: one count request', () async {
    // Nothing checks keys on its own here (no catchUp): the first PreKey
    // message makes the first check.
    build(const PrekeyPolicy()); // one minute
    for (var i = 0; i < 5; i++) {
      await preKeyMessage();
    }
    await wait(300);
    expect(acked, hasLength(5));
    expect(keys.countRequests, 1);
  });

  test('the burst is checked once at the end of the window', () async {
    build(const PrekeyPolicy(preKeyCheckInterval: Duration(seconds: 3)));
    for (var i = 0; i < 5; i++) {
      await preKeyMessage();
    }
    await wait(100);
    expect(keys.countRequests, 1);
    // The deferred check at the end of the window: the reason is not lost.
    await eventually(() => keys.countRequests == 2, seconds: 6);
    await wait(500);
    expect(keys.countRequests, 2); // and no more
  });

  test('a check for another reason covers a deferred PreKey check', () async {
    build(const PrekeyPolicy(preKeyCheckInterval: Duration(seconds: 2)));
    await preKeyMessage(); // checks at once
    await preKeyMessage(); // deferred
    await wait(100);
    expect(keys.countRequests, 1);
    await prekeys.refresh(); // e.g. back on screen
    expect(keys.countRequests, 2);
    await wait(2500);
    expect(keys.countRequests, 2);
  });
}
