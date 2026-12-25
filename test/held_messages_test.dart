import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/codec/payload_codec.dart';
import 'package:messenger/chat/messenger.dart';

import 'support/signal_party.dart';

/// Messages held before encryption (Ф-29): `unreachable` (no usable device,
/// no key change) is queued again after the contact is re-read, in order and
/// before newer messages; `blocked` (the user must confirm a changed key)
/// never goes out without the confirmation.
void main() {
  late Directory tmp;
  late Party alice, bob, bob2;
  late Messenger m;

  // The fake server's view of Bob.
  late Party? bobDevice; // null: no active device
  late bool claimEmpty;
  late int mismatchesLeft;
  late int claims;
  late List<Map<String, dynamic>> sent;
  late List<Map<String, dynamic>> inbox;
  late bool offline;
  late int posts;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('held_messages_test');
    await Directory('${tmp.path}/2').create();
    alice = Party('alice', 'dev-alice', tmp.path);
    bob = Party('bob', 'dev-bob', tmp.path);
    bob2 = Party('bob', 'dev-bob-2', '${tmp.path}/2');
    await alice.init();
    await bob.init();
    await bob2.init();
    await alice.addContact(bob);
    await bob.addContact(alice);
    await bob2.addContact(alice);
    bobDevice = bob;
    claimEmpty = false;
    mismatchesLeft = 0;
    claims = 0;
    sent = [];
    inbox = [];
    offline = false;
    posts = 0;
    final api = ApiClient(
      baseUrl: 'https://api.example.test',
      onTokens: (_) async {},
      httpClient: MockClient((req) async {
        if (offline) throw const SocketException('offline');
        switch (req.url.path) {
          case '/v1/keys/claim':
            claims++;
            final d = bobDevice;
            return http.Response(
                jsonEncode(claimEmpty || d == null
                    ? {'user_id': 'bob', 'devices': []}
                    : d.claimResponse()),
                200);
          case '/v1/envelopes':
            posts++;
            final body = jsonDecode(req.body) as Map<String, dynamic>;
            if (mismatchesLeft > 0) {
              mismatchesLeft--;
              return http.Response(
                  jsonEncode({
                    'error': {
                      'code': 'mismatched_devices',
                      'message': 'devices differ',
                      'details': {'user_id': 'bob'},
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
                  'envelopes': [],
                }),
                201);
          case '/v1/contacts/bob':
            final d = bobDevice;
            return http.Response(
                jsonEncode({
                  'user_id': 'bob',
                  'display_name': 'bob',
                  'since': DateTime.now().toUtc().toIso8601String(),
                  'devices': [
                    if (d != null)
                      {
                        'device_id': d.deviceId,
                        'identity_key': base64Encode(d.keys.identityPublicKey),
                      },
                  ],
                }),
                200);
          case '/v1/blocks':
            return http.Response('{"blocks":[]}', 200);
          case '/v1/inbox':
            final batch = List<Map<String, dynamic>>.from(inbox);
            inbox.clear();
            return http.Response(
                jsonEncode({'envelopes': batch, 'has_more': false}), 200);
          case '/v1/inbox/ack':
            return http.Response(jsonEncode({'acked': 1}), 200);
          case '/v1/groups':
            return http.Response(jsonEncode({'groups': []}), 200);
          case '/v1/groups/g1/messages':
            return http.Response(
                jsonEncode({
                  'error': {'code': 'mismatched_devices', 'message': 'x'}
                }),
                409);
        }
        return http.Response('{"error":{"code":"not_found"}}', 404);
      }),
    )..restore(SessionTokens(
        accessToken: 'tok',
        accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
        refreshToken: 'ref',
        refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
        userId: 'alice',
        deviceId: 'dev-alice',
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
    await bob2.close();
    await tmp.delete(recursive: true);
  });

  Future<MessageStatus> status(String id) async =>
      (await alice.repo.message(id))!.status;

  /// The bodies [to] reads from everything sent, in order.
  Future<List<String>> read(Party to) async => [
        for (final e in sent)
          (jsonDecode(await to.decryptFrom(
              alice,
              base64Decode(((e['messages'] as List).single
                  as Map)['ciphertext'] as String))) as Map)['body'] as String,
      ];

  test('no device from the server: held as unreachable, sent after the contact '
      'is re-read, before newer messages', () async {
    claimEmpty = true;
    final first = await m.sendText('bob', 'first');
    await m.flushOutbox();
    expect(await status(first), MessageStatus.unreachable);
    expect(await alice.repo.outbox(), isEmpty);

    // Bob is back: the next message re-sends the held one first.
    claimEmpty = false;
    final second = await m.sendText('bob', 'second');
    await m.flushOutbox();
    expect(await status(first), MessageStatus.sent);
    expect(await status(second), MessageStatus.sent);
    expect(await read(bob), ['first', 'second']);
  });

  test('unreachable messages are retried without a new message (start, back on '
      'screen, incoming messages)', () async {
    claimEmpty = true;
    final a = await m.sendText('bob', 'a');
    final b = await m.sendText('bob', 'b');
    expect(await status(a), MessageStatus.unreachable);
    expect(await status(b), MessageStatus.unreachable);

    // Still unreachable: a retry keeps both held, in place.
    await m.retryHeld();
    expect(await status(a), MessageStatus.unreachable);
    expect(await status(b), MessageStatus.unreachable);

    // An incoming message from Bob triggers the retry.
    claimEmpty = false;
    final ct = await bob.encryptFor(
        alice, utf8.decode(PayloadCodec.text('in-1', 'hi', DateTime.now())));
    inbox.add({
      'envelope_id': 'env-in-1',
      'kind': 'direct',
      'sender_user_id': 'bob',
      'sender_device_id': bob.deviceId,
      'version': 2,
      'ciphertext': base64Encode(ct),
      'accepted_at': DateTime.now().toUtc().toIso8601String(),
    });
    expect(await m.fetchInbox(), 1);
    await m.flushOutbox();
    expect(await status(a), MessageStatus.sent);
    expect(await status(b), MessageStatus.sent);
    expect(await read(bob), ['a', 'b']);
  });

  test('offline with a held message: a new message is kept behind it, not lost',
      () async {
    claimEmpty = true;
    final first = await m.sendText('bob', 'first');
    expect(await status(first), MessageStatus.unreachable);

    offline = true;
    final second = await m.sendText('bob', 'second');
    expect(await status(first), MessageStatus.unreachable);
    expect(await status(second), MessageStatus.unreachable);
    await m.retryHeld(); // offline: nothing changes, no error
    expect(await status(second), MessageStatus.unreachable);

    offline = false;
    claimEmpty = false;
    await m.retryHeld();
    await m.flushOutbox();
    expect(await read(bob), ['first', 'second']);
  });

  test('contact without a known device: held, re-read on the next message and '
      'sent in order', () async {
    // The server listed no device when Bob became a contact.
    await alice.repo.write((w) => w.t.update('contacts',
        {'device_id': null, 'identity_key': null, 'verified_key': null},
        where: 'user_id = ?', whereArgs: ['bob']));
    bobDevice = null;
    final first = await m.sendText('bob', 'first');
    expect(await status(first), MessageStatus.unreachable);
    expect(claims, 0);

    bobDevice = bob;
    final second = await m.sendText('bob', 'second');
    await m.flushOutbox();
    expect((await alice.repo.contact('bob'))!.deviceId, bob.deviceId);
    expect(await status(first), MessageStatus.sent);
    expect(await status(second), MessageStatus.sent);
    expect(await read(bob), ['first', 'second']);
  });

  test('mismatched_devices without a key change: every queued message is held '
      'as unreachable in order and queued again later', () async {
    final first = await m.sendText('bob', 'first');
    await m.flushOutbox();
    expect(await status(first), MessageStatus.sent);

    // Two more are queued before the next flush (not started yet); the
    // server refuses the device set once (e.g. a device list that briefly
    // changed). The third is not sent from the stale snapshot.
    final second = await m.messages.sendText('bob', 'second');
    final third = await m.messages.sendText('bob', 'third');
    expect(await alice.repo.outbox(), hasLength(2));
    mismatchesLeft = 1;
    posts = 0;
    await m.flushOutbox();
    expect(posts, 1);
    expect(await status(second), MessageStatus.unreachable);
    expect(await status(third), MessageStatus.unreachable);
    expect(await alice.repo.outbox(), isEmpty);
    expect((await alice.repo.contact('bob'))!.needsConfirmation, isFalse);

    await m.retryHeld();
    await m.flushOutbox();
    expect(await status(second), MessageStatus.sent);
    expect(await status(third), MessageStatus.sent);
    expect(await read(bob), ['first', 'second', 'third']);
  });

  test('a message held for a key change is not sent without the confirmation',
      () async {
    // Bob moved to a new phone with a new key.
    bobDevice = bob2;
    await m.refreshContact('bob');
    expect((await alice.repo.contact('bob'))!.keyChanged, isTrue);

    final first = await m.sendText('bob', 'first');
    expect(await status(first), MessageStatus.blocked);

    // None of the automatic retries, a new message or "send again" sends it.
    await m.retryHeld();
    final second = await m.sendText('bob', 'second');
    await m.sendAgain('bob');
    await m.flushOutbox();
    expect(await status(first), MessageStatus.blocked);
    expect(await status(second), MessageStatus.blocked);
    expect(sent, isEmpty);
    expect(claims, 0);

    // The user confirms: both go to the new phone, in order.
    await m.confirmKeyChange('bob', seen: (await alice.repo.contact('bob'))!);
    await m.flushOutbox();
    expect(await status(first), MessageStatus.sent);
    expect(await status(second), MessageStatus.sent);
    expect(await read(bob2), ['first', 'second']);
  });

  test('mismatched_devices with a key change holds as blocked', () async {
    final first = await m.sendText('bob', 'first');
    await m.flushOutbox();
    bobDevice = bob2;
    mismatchesLeft = 1;
    final held = await m.sendText('bob', 'held');
    await m.flushOutbox();
    expect(await status(first), MessageStatus.sent);
    expect(await status(held), MessageStatus.blocked);
    await m.retryHeld();
    expect(await status(held), MessageStatus.blocked);
  });

  test('a blocked message without a pending key change waits for "send again", '
      'and newer messages wait behind it', () async {
    // E.g. the server reported Bob's old key again after a change.
    final held = ChatMessage(
      id: 'held-1',
      conversationId: Conversation.directId('bob'),
      outgoing: true,
      body: 'held',
      sentAt: DateTime.now(),
      status: MessageStatus.blocked,
    );
    await alice.repo.storeOutgoing(held);
    final next = await m.sendText('bob', 'next');
    await m.retryHeld();
    expect(await status('held-1'), MessageStatus.blocked);
    expect(await status(next), MessageStatus.blocked);
    expect(sent, isEmpty);

    await m.sendAgain('bob');
    await m.flushOutbox();
    expect(await status('held-1'), MessageStatus.sent);
    expect(await status(next), MessageStatus.sent);
    expect(await read(bob), ['held', 'next']);
  });

  test('confirming a key offline: the messages are retried automatically '
      'afterwards, not left blocked', () async {
    bobDevice = bob2;
    await m.refreshContact('bob');
    final first = await m.sendText('bob', 'first');
    expect(await status(first), MessageStatus.blocked);

    offline = true;
    expect(
        await m.confirmKeyChange('bob',
            seen: (await alice.repo.contact('bob'))!),
        isTrue);
    expect(await status(first), MessageStatus.unreachable);
    // A new message waits behind it, also retried automatically.
    final second = await m.sendText('bob', 'second');
    expect(await status(second), MessageStatus.unreachable);

    offline = false;
    await m.retryHeld();
    await m.flushOutbox();
    expect(await read(bob2), ['first', 'second']);
  });

  test('a group message refused with mismatched_devices fails instead of '
      'staying "sending"', () async {
    final msg = ChatMessage(
      id: 'gm-1',
      conversationId: Conversation.groupConversationId('g1'),
      outgoing: true,
      body: 'to the group',
      sentAt: DateTime.now(),
      status: MessageStatus.pending,
    );
    await alice.repo.write((w) async {
      await alice.repo.ensureGroupConversation(w, 'g1');
      await alice.repo.saveOutgoing(w, msg);
      await alice.repo.enqueue(
          w,
          OutboxEntry.group(
            clientMessageId: 'cm-g1',
            messageId: 'gm-1',
            groupId: 'g1',
            groupVersion: 1,
            ciphertext: Uint8List.fromList([1, 2, 3]),
          ));
    });
    await m.flushOutbox();
    expect(await status('gm-1'), MessageStatus.failed);
    expect(await alice.repo.outbox(), isEmpty);
  });
}
