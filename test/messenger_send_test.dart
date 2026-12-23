import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/messenger.dart';

import 'support/messages.dart';
import 'support/signal_party.dart';

/// Sending through a fake server: `/v1/keys/claim` answers with Bob's keys
/// (with or without a Kyber prekey), `/v1/envelopes` records what was sent.
void main() {
  late Directory tmp;
  late Party alice, bob;
  late bool bobHasPqKeys;
  late List<Map<String, dynamic>> sent;
  late int claims;
  late bool bobMoved;
  late int mismatches;
  late String? bobKemType;
  late String? bobOtkType;
  late String? bobSpkType;
  late bool updateRequired;
  late Messenger m;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('messenger_send_test');
    alice = Party('alice', 'dev-alice', tmp.path);
    bob = Party('bob', 'dev-bob', tmp.path);
    await alice.init();
    await bob.init();
    await alice.addContact(bob);
    await bob.addContact(alice);
    bobHasPqKeys = true;
    sent = [];
    claims = 0;
    bobMoved = false;
    mismatches = 0;
    bobKemType = null;
    bobOtkType = null;
    bobSpkType = null;
    updateRequired = false;
    final api = ApiClient(
      baseUrl: 'https://api.example.test',
      httpClient: MockClient((req) async {
        switch (req.url.path) {
          case '/v1/keys/claim':
            claims++;
            final claim = bob.claimResponse(pq: bobHasPqKeys);
            for (final d in (claim['devices'] as List).cast<Map>()) {
              if (bobKemType != null) {
                (d['pq_prekey'] as Map)['key_type'] = bobKemType;
              }
              if (bobOtkType != null) {
                (d['one_time_prekey'] as Map)['key_type'] = bobOtkType;
              }
              if (bobSpkType != null) {
                (d['signed_prekey'] as Map)['key_type'] = bobSpkType;
              }
            }
            return http.Response(jsonEncode(claim), 200);
          case '/v1/envelopes':
            final body = jsonDecode(req.body) as Map<String, dynamic>;
            final copies = (body['messages'] as List).cast<Map>();
            if (updateRequired) {
              return http.Response(
                  jsonEncode({
                    'error': {
                      'code': 'client_update_required',
                      'message': 'update',
                      'details': {'min_version': '9.0.0'},
                    }
                  }),
                  426);
            }
            if (bobMoved) {
              // Bob replaced the phone: the old device is no longer active.
              mismatches++;
              return http.Response(
                  jsonEncode({
                    'error': {
                      'code': 'mismatched_devices',
                      'message': 'devices differ',
                      'details': {
                        'user_id': bob.userId,
                        'missing_device_ids': ['dev-bob-2'],
                        'extra_device_ids': [
                          for (final c in copies) c['device_id'],
                        ],
                      },
                    }
                  }),
                  409);
            }
            sent.add(body);
            return http.Response(
                jsonEncode({
                  'message_id': 'msg-${sent.length}',
                  'accepted_at': DateTime.now().toUtc().toIso8601String(),
                  'status': 'accepted',
                  'envelopes': [
                    for (final c in copies)
                      {'device_id': c['device_id'], 'envelope_id': 'env-${sent.length}'},
                  ],
                }),
                201);
          case final p when p == '/v1/contacts/${bob.userId}':
            return http.Response(
                jsonEncode({
                  'user_id': bob.userId,
                  'display_name': bob.userId,
                  'since': DateTime.now().toUtc().toIso8601String(),
                  'devices': [
                    {
                      'device_id': bobMoved ? 'dev-bob-2' : bob.deviceId,
                      'identity_key': base64Encode(bobMoved
                          ? List.filled(33, 9)
                          : bob.keys.identityPublicKey),
                      'created_at': DateTime.now().toUtc().toIso8601String(),
                    }
                  ],
                }),
                200);
        }
        return http.Response('{"error":{"code":"not_found"}}', 404);
      }),
      onTokens: (_) async {},
    )..restore(SessionTokens(
        accessToken: 'tok',
        accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
        refreshToken: 'ref',
        refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
        userId: alice.userId,
        deviceId: alice.deviceId,
      ));
    m = Messenger(
      api: api,
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
  });

  tearDown(() async {
    m.dispose();
    await alice.close();
    await bob.close();
    await tmp.delete(recursive: true);
  });

  Future<String> bobReads(Map<String, dynamic> envelope) => bob.decryptFrom(
      alice,
      base64Decode(((envelope['messages'] as List).single
          as Map)['ciphertext'] as String));

  test('sends envelope version 2 that the recipient decrypts (PQXDH)', () async {
    final id = await m.sendText(bob.userId, 'привет');
    await m.flushOutbox();
    expect((await alice.repo.message(id))!.status, MessageStatus.sent);
    expect(sent.single['version'], 2);
    expect(sent.single['recipient_user_id'], bob.userId);
    final copy = (sent.single['messages'] as List).single as Map;
    expect(copy['device_id'], bob.deviceId);
    final ct = base64Decode(copy['ciphertext'] as String);
    expect(ct[0], 3); // PreKey message
    final payload = jsonDecode(await bobReads(sent.single)) as Map<String, dynamic>;
    expect(payload['body'], 'привет');
    expect(payload['id'], id);
  });

  test('contact without a Kyber prekey: message is not sent, kept with an error status, retried with the next message',
      () async {
    bobHasPqKeys = false;
    final first = await m.sendText(bob.userId, 'first');
    await m.flushOutbox();
    expect((await alice.repo.message(first))!.status, MessageStatus.noPqKeys);
    expect(await alice.repo.outbox(), isEmpty);
    expect(sent, isEmpty);
    expect(await alice.store.hasSession(bob.deviceId), isFalse);

    // Still no PQ keys: the next message waits behind the first one.
    final second = await m.sendText(bob.userId, 'second');
    expect((await alice.repo.message(second))!.status, MessageStatus.noPqKeys);
    expect(claims, 2);

    // Bob publishes Kyber prekeys: both go out in order.
    bobHasPqKeys = true;
    final third = await m.sendText(bob.userId, 'third');
    await m.flushOutbox();
    for (final id in [first, second, third]) {
      expect((await alice.repo.message(id))!.status, MessageStatus.sent);
    }
    final bodies = [
      for (final e in sent) (jsonDecode(await bobReads(e)) as Map)['body'],
    ];
    expect(bodies, ['first', 'second', 'third']);
  });

  test('client_update_required keeps the message queued, not failed', () async {
    updateRequired = true;
    final id = await m.sendText(bob.userId, 'later');
    await m.flushOutbox();
    expect((await alice.repo.message(id))!.status, MessageStatus.pending);
    expect(await alice.repo.outbox(), hasLength(1));

    // After the update the same encrypted message goes out.
    updateRequired = false;
    await m.flushOutbox();
    expect((await alice.repo.message(id))!.status, MessageStatus.sent);
    expect(sent, hasLength(1));
  });

  test('a bundle of an unknown key type starts no session (Б-15)', () async {
    bobKemType = 'mlkem2048';
    final id = await m.sendText(bob.userId, 'x');
    await m.flushOutbox();
    expect((await alice.repo.message(id))!.status, MessageStatus.noPqKeys);
    expect(sent, isEmpty);
    expect(await alice.store.hasSession(bob.deviceId), isFalse);
  });

  test('a one-time prekey of an unknown type is left out: the session starts '
      'without it and the message goes out', () async {
    bobOtkType = 'x448';
    final id = await m.sendText(bob.userId, 'без одноразового ключа');
    await m.flushOutbox();
    expect((await alice.repo.message(id))!.status, MessageStatus.sent);
    expect(claims, 1);
    final payload =
        jsonDecode(await bobReads(sent.single)) as Map<String, dynamic>;
    expect(payload['body'], 'без одноразового ключа');
  });

  test('a signed prekey of an unknown type still rejects the bundle', () async {
    bobSpkType = 'x448';
    final id = await m.sendText(bob.userId, 'x');
    await m.flushOutbox();
    expect((await alice.repo.message(id))!.status, MessageStatus.noPqKeys);
    expect(sent, isEmpty);
    expect(await alice.store.hasSession(bob.deviceId), isFalse);
  });

  test('read receipt to a contact without a Kyber prekey is skipped, messages are read locally',
      () async {
    bobHasPqKeys = false;
    await addMessage(alice.repo, peer: bob.userId, id: 'in-1', body: 'hi');
    await m.markRead(bob.userId);
    expect((await alice.repo.message('in-1'))!.readAt, isNotNull);
    expect(await alice.repo.outbox(), isEmpty);
    expect(sent, isEmpty);
  });

  test('mismatched_devices: a text message is held and the contact refreshed',
      () async {
    // A session with Bob's old phone exists, so nothing is claimed before sending.
    final first = await m.sendText(bob.userId, 'до переезда');
    await m.flushOutbox();
    expect((await alice.repo.message(first))!.status, MessageStatus.sent);

    bobMoved = true;
    final held = await m.sendText(bob.userId, 'ты где?');
    await m.flushOutbox();

    expect(mismatches, 1);
    expect((await alice.repo.message(held))!.status, MessageStatus.blocked);
    expect(await alice.repo.outbox(), isEmpty);
    final c = (await alice.repo.contact(bob.userId))!;
    expect(c.deviceId, 'dev-bob-2');
    expect(c.keyChanged, isTrue);
    expect(sent, hasLength(1));
  });

  test('mismatched_devices: a read receipt is dropped', () async {
    await m.sendText(bob.userId, 'до переезда');
    await m.flushOutbox();
    await addMessage(alice.repo, peer: bob.userId, id: 'in-1', body: 'hi');
    bobMoved = true;
    await m.markRead(bob.userId);
    await m.flushOutbox();

    expect(mismatches, 1);
    expect(await alice.repo.outbox(), isEmpty);
    expect((await alice.repo.message('in-1'))!.readAt, isNotNull);
    expect((await alice.repo.contact(bob.userId))!.deviceId, 'dev-bob-2');
  });
}
