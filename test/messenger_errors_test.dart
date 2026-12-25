import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/messenger.dart';

import 'support/messages.dart';
import 'support/signal_party.dart';

http.Response _json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status);

http.Response _error(String code, int status) =>
    _json({'error': {'code': code, 'message': code}}, status);

/// Error branches of the messenger layers against a scripted server.
/// [envelopes] answers each `POST /v1/envelopes` (default: accepted);
/// Alice sends, Bob is the contact.
void main() {
  late Directory tmp;
  late Party alice, bob;
  late List<Map<String, dynamic>> posts;
  late http.Response Function(Map<String, dynamic> body)? envelopes;
  late List<Map<String, dynamic>> inbox;
  late List<String> acked;
  late int claims;
  late bool bobMoved;
  late int sessionLost;
  late Messenger m;

  http.Response accepted(Map<String, dynamic> body) => _json({
        'message_id': 'm-${posts.length}',
        'accepted_at': DateTime.now().toUtc().toIso8601String(),
        'status': 'accepted',
        'envelopes': [
          {'device_id': bob.deviceId, 'envelope_id': 'env-${posts.length}'}
        ],
      }, 201);

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('messenger_errors_test');
    alice = Party('alice', 'dev-alice', tmp.path);
    bob = Party('bob', 'dev-bob', tmp.path);
    await alice.init();
    await bob.init();
    await alice.addContact(bob);
    await bob.addContact(alice);
    posts = [];
    envelopes = null;
    inbox = [];
    acked = [];
    claims = 0;
    bobMoved = false;
    sessionLost = 0;
    final api = ApiClient(
      baseUrl: 'https://api.example.test',
      httpClient: MockClient((req) async {
        switch (req.url.path) {
          case '/v1/keys/claim':
            claims++;
            return _json(bob.claimResponse());
          case '/v1/envelopes':
            final body = jsonDecode(req.body) as Map<String, dynamic>;
            posts.add(body);
            return (envelopes ?? accepted)(body);
          case '/v1/blocks':
            return http.Response('{"blocks":[]}', 200);
          case '/v1/inbox':
            return _json({
              'envelopes': [
                for (final e in inbox)
                  if (!acked.contains(e['envelope_id'])) e
              ],
              'has_more': false,
            });
          case '/v1/inbox/ack':
            acked.addAll(((jsonDecode(req.body) as Map)['envelope_ids'] as List)
                .cast<String>());
            return _json({'acked': acked.length});
          case final p when p == '/v1/contacts/${bob.userId}':
            return _json({
              'user_id': bob.userId,
              'display_name': 'Bob',
              'devices': [
                {
                  'device_id': bobMoved ? 'dev-bob-2' : bob.deviceId,
                  'identity_key': base64Encode(
                      bobMoved ? List.filled(33, 9) : bob.keys.identityPublicKey),
                }
              ],
            });
        }
        return _error('not_found', 404);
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
      onSessionLost: () async => sessionLost++,
    );
  });

  tearDown(() async {
    m.dispose();
    await alice.close();
    await bob.close();
    await tmp.delete(recursive: true);
  });

  Future<MessageStatus> status(String id) async =>
      (await alice.repo.message(id))!.status;

  Map<String, dynamic> copy(Map<String, dynamic> body) =>
      (body['messages'] as List).single as Map<String, dynamic>;

  group('sending', () {
    test('network error: the message stays pending and the retry sends the '
        'same bytes with the same client_message_id', () async {
      envelopes = (_) => throw const SocketException('offline');
      final id = await m.sendText(bob.userId, 'привет');
      await m.flushOutbox();
      expect(await status(id), MessageStatus.pending);
      expect(await alice.repo.outbox(), hasLength(1));
      expect(m.outbox.retryScheduled, isTrue);

      envelopes = null;
      await m.flushOutbox();
      expect(await status(id), MessageStatus.sent);
      expect(await alice.repo.outbox(), isEmpty);
      expect(posts.length, greaterThanOrEqualTo(2));
      expect(posts.map((p) => p['client_message_id']).toSet(), hasLength(1));
      expect(posts.map((p) => copy(p)['ciphertext']).toSet(), hasLength(1));
      // Bob reads what finally went out.
      final payload = jsonDecode(await bob.decryptFrom(
          alice, base64Decode(copy(posts.last)['ciphertext'] as String)));
      expect(payload['body'], 'привет');
    });

    test('server busy (internal, rate_limited): retried with the same bytes, '
        'later messages wait in order', () async {
      final answers = [_error('internal', 500), _error('rate_limited', 429)];
      envelopes = (b) => answers.isEmpty ? accepted(b) : answers.removeAt(0);
      final first = await m.sendText(bob.userId, 'one');
      final second = await m.sendText(bob.userId, 'two');
      await m.flushOutbox();
      expect(await status(first), MessageStatus.pending);
      expect(await status(second), MessageStatus.pending);
      await m.flushOutbox();
      await m.flushOutbox();
      expect(await status(first), MessageStatus.sent);
      expect(await status(second), MessageStatus.sent);
      final firstPosts = posts.where((p) =>
          p['client_message_id'] == posts.first['client_message_id']);
      expect(firstPosts.map((p) => copy(p)['ciphertext']).toSet(), hasLength(1));
      // The second message was never sent before the first.
      final order = posts.map((p) => p['client_message_id']).toList();
      expect(order.lastIndexOf(order.first) < order.indexOf(order.last), isTrue);
    });

    test('refused for good: failed, out of the outbox, not retried', () async {
      envelopes = (_) => _error('envelope_too_large', 413);
      final id = await m.sendText(bob.userId, 'big');
      await m.flushOutbox();
      expect(await status(id), MessageStatus.failed);
      expect(await alice.repo.outbox(), isEmpty);
      expect(m.outbox.retryScheduled, isFalse);
    });

    test('session revoked while sending: signs out, keeps the envelope',
        () async {
      envelopes = (_) => _error('session_revoked', 403);
      final id = await m.sendText(bob.userId, 'hi');
      await m.flushOutbox();
      expect(sessionLost, 1);
      expect(await status(id), MessageStatus.pending);
      expect(await alice.repo.outbox(), hasLength(1));
    });

    test('409 mismatched_devices in one run: the text is held, the receipt '
        'dropped, the contact refreshed', () async {
      // A session exists, so nothing is claimed for the next envelopes.
      await m.sendText(bob.userId, 'before');
      await m.flushOutbox();
      await addMessage(alice.repo, peer: bob.userId, id: 'in-1');
      envelopes = (_) => _error('mismatched_devices', 409);
      bobMoved = true;
      final held = await m.sendText(bob.userId, 'after');
      await m.markRead(bob.userId);
      await m.flushOutbox();
      expect(await status(held), MessageStatus.blocked);
      expect(await alice.repo.outbox(), isEmpty);
      expect((await alice.repo.message('in-1'))!.readAt, isNotNull);
      final c = (await alice.repo.contact(bob.userId))!;
      expect(c.deviceId, 'dev-bob-2');
      expect(c.keyChanged, isTrue);
    });

    test('key changed: nothing is claimed or queued until the user confirms; '
        'then the held messages go out in order and keep their place',
        () async {
      await alice.addContact(bob, identityKey: Uint8List.fromList(List.filled(33, 4)));
      expect((await alice.repo.contact(bob.userId))!.keyChanged, isTrue);
      final first = await m.sendText(bob.userId, 'one');
      final second = await m.sendText(bob.userId, 'two');
      await m.flushOutbox();
      expect(await status(first), MessageStatus.blocked);
      expect(await status(second), MessageStatus.blocked);
      expect(claims, 0);
      expect(posts, isEmpty);
      // Read receipts are not sent to an unconfirmed key either.
      await addMessage(alice.repo, peer: bob.userId, id: 'in-1');
      await m.markRead(bob.userId);
      expect(await alice.repo.outbox(), isEmpty);

      // The server reports Bob's real key again and the user confirms it.
      await alice.addContact(bob);
      await m.confirmKeyChange(bob.userId,
          seen: (await alice.repo.contact(bob.userId))!);
      await m.flushOutbox();
      expect(await status(first), MessageStatus.sent);
      expect(await status(second), MessageStatus.sent);
      final bodies = [
        for (final p in posts)
          (jsonDecode(await bob.decryptFrom(
              alice, base64Decode(copy(p)['ciphertext'] as String))) as Map)['body'],
      ];
      expect(bodies, ['one', 'two']);
      final history = await alice.repo.messages('direct:${bob.userId}');
      expect(history.map((x) => x.id), ['in-1', second, first]);
    });

    test('text and read receipt take the same path: one session, the receipt '
        'silent and readable by the contact', () async {
      final id = await m.sendText(bob.userId, 'hi');
      await addMessage(alice.repo, peer: bob.userId, id: 'in-1');
      await m.markRead(bob.userId);
      await m.flushOutbox();
      expect(await status(id), MessageStatus.sent);
      expect(claims, 1); // the receipt reused the session of the text
      expect(posts, hasLength(2));
      expect(posts[0]['silent'], isNull);
      expect(posts[1]['silent'], isTrue);
      expect(posts[1]['version'], 2);
      final texts = [
        for (final p in posts)
          jsonDecode(await bob.decryptFrom(
              alice, base64Decode(copy(p)['ciphertext'] as String))) as Map,
      ];
      expect(texts[0]['type'], 'text');
      expect(texts[1]['type'], 'read');
      expect(texts[1]['ids'], ['in-1']);
    });
  });

  group('receiving', () {
    Map<String, dynamic> envelope(String id, Object ciphertext,
            {int version = 2}) =>
        {
          'envelope_id': id,
          'kind': 'direct',
          'sender_user_id': bob.userId,
          'sender_device_id': bob.deviceId,
          'version': version,
          'ciphertext': ciphertext is String
              ? ciphertext
              : base64Encode(ciphertext as List<int>),
          'accepted_at': DateTime.now().toUtc().toIso8601String(),
        };

    test('a message that does not decrypt is shown once as undecryptable and '
        'ACKed, also when it is delivered again', () async {
      inbox.add(envelope('env-garbage', [3, 1, 2, 3, 4]));
      expect(await m.fetchInbox(), 1);
      expect(acked, ['env-garbage']);
      expect(await status('env-garbage'), MessageStatus.undecryptable);
      final chat = (await alice.repo.chat('direct:${bob.userId}'))!;
      expect(chat.last!.id, 'env-garbage');
      expect(chat.conversation.unreadCount, 1, reason: 'counted as unread');

      // The ACK was lost: the same envelope comes again.
      acked.clear();
      expect(await m.fetchInbox(), 0);
      expect(acked, ['env-garbage']);
      expect(await alice.repo.messages('direct:${bob.userId}'), hasLength(1));
    });

    test('unknown payload type: shown as unsupported with the raw JSON',
        () async {
      final raw = jsonEncode({'v': 1, 'type': 'poll', 'id': 'poll-1', 'q': '?'});
      inbox.add(envelope('env-poll', await bob.encryptFor(alice, raw)));
      expect(await m.fetchInbox(), 1);
      final msg = (await alice.repo.message('poll-1'))!;
      expect(msg.status, MessageStatus.unsupported);
      expect(msg.body, raw);
      expect(msg.conversationId, 'direct:${bob.userId}');
    });

    test('a decrypted payload that is not a JSON object is undecryptable',
        () async {
      inbox.add(envelope('env-list', await bob.encryptFor(alice, '[1,2]')));
      expect(await m.fetchInbox(), 1);
      expect(await status('env-list'), MessageStatus.undecryptable);
    });
  });
}
