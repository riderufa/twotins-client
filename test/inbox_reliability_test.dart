import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/signal_party.dart';

Future<String> _encryptFrom(Party sender, Party recipient, String rawJson) async =>
    base64Encode(await sender.encryptFor(recipient, rawJson));

ApiClient _mockInboxApi({
  required List<Map<String, dynamic>> envelopes,
  required List<String> ackedIds,
}) {
  return ApiClient(
    baseUrl: 'https://api.example.test',
    httpClient: MockClient((req) async {
      if (req.method == 'GET' && req.url.path == '/v1/blocks') {
        return http.Response('{"blocks":[]}', 200);
      }
      if (req.method == 'GET' && req.url.path == '/v1/inbox') {
        final pending = envelopes
            .where((e) => !ackedIds.contains(e['envelope_id']))
            .toList();
        return http.Response(
          jsonEncode({'envelopes': pending, 'next_cursor': 's1', 'has_more': false}),
          200,
        );
      }
      if (req.method == 'POST' && req.url.path == '/v1/inbox/ack') {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        ackedIds.addAll((body['envelope_ids'] as List).cast<String>());
        return http.Response(jsonEncode({'acked': ackedIds.length}), 200);
      }
      return http.Response('{"error":{"code":"not_found"}}', 404);
    }),
    onTokens: (_) async {},
  )..restore(SessionTokens(
      accessToken: 'tok',
      accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
      refreshToken: 'ref',
      refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
      userId: 'bob',
      deviceId: 'dev-bob',
    ));
}

class _TypeErrorPersistRepo extends ChatRepository {
  _TypeErrorPersistRepo(super.db);

  @override
  Future<int> markOutgoingRead(
    ChatWriter w,
    String conversationId,
    List<String> ids,
    DateTime at,
  ) async {
    // Trigger a genuine Dart TypeError inside store.unit's persist callback.
    final dynamic bad = 'not-an-int';
    return bad as int;
  }
}

void main() {
  late Directory tmp;
  late Party alice;
  late Party bob;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('inbox_reliability_test');
    alice = Party('alice', 'dev-alice', tmp.path);
    bob = Party('bob', 'dev-bob', tmp.path);
    await alice.init();
    await bob.init();
    await alice.addContact(bob);
    await bob.addContact(alice);
  });

  tearDown(() async {
    await alice.close();
    await bob.close();
    await tmp.delete(recursive: true);
  });

  test('parks unknown envelope kinds in pending_envelopes and ACKs them',
      () async {
    final unknownEnv = {
      'envelope_id': 'env-unk-1',
      'kind': 'future_kind',
      'sender_user_id': alice.userId,
      'sender_device_id': alice.deviceId,
      'version': 2,
      'ciphertext': base64Encode([1, 2, 3]),
      'accepted_at': DateTime.now().toUtc().toIso8601String(),
      'group_id': 'grp-1',
    };
    final acked = <String>[];
    final m = Messenger(
      api: _mockInboxApi(envelopes: [unknownEnv], ackedIds: acked),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(m.dispose);

    expect(await m.fetchInbox(), 0);
    expect(acked, ['env-unk-1']);

    final rows = await bob.db.db.query('pending_envelopes');
    expect(rows.length, 1);
    expect(rows.single['envelope_id'], 'env-unk-1');
    expect(rows.single['kind'], 'future_kind');
    expect(jsonDecode(rows.single['raw_json'] as String)['group_id'], 'grp-1');
  });

  test('applies a group_event (membership change, no ciphertext) and ACKs it',
      () async {
    await bob.repo.write((w) => bob.repo.upsertGroupSnapshot(w, {
          'group_id': 'grp-1',
          'version': 1,
          'owner_id': alice.userId,
          'closed': false,
          'my_role': 'member',
          'my_joined_version': 1,
          'members': [
            {
              'user_id': alice.userId,
              'display_name': 'Alice',
              'role': 'owner',
              'joined_version': 0,
              'devices': [],
            },
            {
              'user_id': bob.userId,
              'display_name': 'Bob',
              'role': 'member',
              'joined_version': 1,
              'devices': [],
            },
          ],
        }));
    final eventEnv = {
      'envelope_id': 'env-grp-ev-1',
      'kind': 'group_event',
      'message_id': 'ev-1',
      'sender_user_id': alice.userId,
      'sender_device_id': alice.deviceId,
      'version': 0, // group_event: no ciphertext
      'ciphertext': '',
      'accepted_at': DateTime.now().toUtc().toIso8601String(),
      'group_id': 'grp-1',
      'group_version': 2,
      'event': {
        'kind': 'remove',
        'actor_user_id': alice.userId,
        'target_user_id': bob.userId,
      },
    };
    final acked = <String>[];
    final m = Messenger(
      api: _mockInboxApi(envelopes: [eventEnv], ackedIds: acked),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(m.dispose);

    expect(await m.fetchInbox(), 0);
    expect(acked, ['env-grp-ev-1']);

    expect(await bob.db.db.query('pending_envelopes'), isEmpty);
    final g = (await bob.repo.group('grp-1'))!;
    expect(g.version, 2);
    expect(g.myRole, isNull);
    expect(await bob.db.db.query('messages'), isEmpty);
  });

  test('saves unknown type and unsupported version as unsupported with raw JSON and ACKs',
      () async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final unknownTypeJson = jsonEncode({
      'v': 1,
      'type': 'sticker',
      'id': 'msg-sticker-1',
      'pack': 'cats',
      'ts': nowMs,
    });
    final futureVersionJson = jsonEncode({
      'v': 2,
      'type': 'text',
      'id': 'msg-v2-1',
      'body': 'from the future',
      'ts': nowMs + 1,
    });

    final ct1 = await _encryptFrom(alice, bob, unknownTypeJson);
    final ct2 = await _encryptFrom(alice, bob, futureVersionJson);
    final acked = <String>[];
    final m = Messenger(
      api: _mockInboxApi(
        envelopes: [
          {
            'envelope_id': 'env-u1',
            'kind': 'direct',
            'sender_user_id': alice.userId,
            'sender_device_id': alice.deviceId,
            'version': 2,
            'ciphertext': ct1,
            'accepted_at': DateTime.now().toUtc().toIso8601String(),
          },
          {
            'envelope_id': 'env-u2',
            'kind': 'direct',
            'sender_user_id': alice.userId,
            'sender_device_id': alice.deviceId,
            'version': 2,
            'ciphertext': ct2,
            'accepted_at': DateTime.now().toUtc().toIso8601String(),
          },
        ],
        ackedIds: acked,
      ),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(m.dispose);

    expect(await m.fetchInbox(), 2);
    expect(acked, ['env-u1', 'env-u2']);

    final m1 = (await bob.repo.message('msg-sticker-1'))!;
    expect(m1.status, MessageStatus.unsupported);
    expect(m1.body, unknownTypeJson);

    final m2 = (await bob.repo.message('msg-v2-1'))!;
    expect(m2.status, MessageStatus.unsupported);
    expect(m2.body, futureVersionJson);
  });

  test('records protocol error as undecryptable and ACKs', () async {
    final acked = <String>[];
    final m = Messenger(
      api: _mockInboxApi(
        envelopes: [
          {
            'envelope_id': 'env-bad-1',
            'kind': 'direct',
            'sender_user_id': alice.userId,
            'sender_device_id': alice.deviceId,
            'version': 2,
            'ciphertext': base64Encode([3, 0, 1, 2, 3]), // invalid PreKeySignalMessage
            'accepted_at': DateTime.now().toUtc().toIso8601String(),
          },
        ],
        ackedIds: acked,
      ),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(m.dispose);

    expect(await m.fetchInbox(), 1);
    expect(acked, ['env-bad-1']);
    final stored = (await bob.repo.message('env-bad-1'))!;
    expect(stored.status, MessageStatus.undecryptable);
    // A bad message (not a fault of this device) is not kept for a retry.
    expect(await bob.db.db.query('pending_envelopes'), isEmpty);
  });

  test('Internal error keeps the raw envelope as direct_failed, ACKs, shows undecryptable, session untouched',
      () async {
    // A working session first.
    final first = await alice.encryptFor(bob, 'hello');
    expect(await bob.decryptFrom(alice, first), 'hello');
    // Then Bob's stored session becomes unreadable (corrupt state on this device).
    final corrupt = Uint8List.fromList([1, 2, 3]);
    expect(await bob.db.db.update('sessions', {'record': corrupt}), 1);
    final pendingBefore =
        await bob.db.db.query('pending_envelopes', where: "kind = 'direct_failed'");
    expect(pendingBefore, isEmpty);

    final env = {
      'envelope_id': 'env-internal-1',
      'kind': 'direct',
      'sender_user_id': alice.userId,
      'sender_device_id': alice.deviceId,
      'version': 2,
      'ciphertext': await _encryptFrom(
          alice,
          bob,
          jsonEncode({
            'v': 1,
            'type': 'text',
            'id': 'msg-internal-1',
            'body': 'second',
            'ts': DateTime.now().millisecondsSinceEpoch,
          })),
      'accepted_at': DateTime.now().toUtc().toIso8601String(),
    };
    final acked = <String>[];
    final m = Messenger(
      api: _mockInboxApi(envelopes: [env], ackedIds: acked),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(m.dispose);

    expect(await m.fetchInbox(), 1);
    expect(acked, ['env-internal-1']);
    expect((await bob.repo.message('env-internal-1'))!.status,
        MessageStatus.undecryptable);
    expect(await bob.repo.message('msg-internal-1'), isNull);

    final parked = await bob.db.db.query('pending_envelopes',
        where: 'envelope_id = ?', whereArgs: ['env-internal-1']);
    expect(parked, hasLength(1));
    expect(parked.single['kind'], 'direct_failed');
    final raw = jsonDecode(parked.single['raw_json'] as String) as Map<String, dynamic>;
    expect(raw['error'], 'internal');
    expect(raw['error_message'], isA<String>());
    expect(raw['envelope'], env);

    // The failed decrypt wrote no protocol state: the stored session is as before.
    expect(await bob.store.rawSession(alice.deviceId), corrupt);
  });

  test('storage error aborts fetchInbox WITHOUT sending ACK or recording undecryptable',
      () async {
    final validJson = jsonEncode({
      'v': 1,
      'type': 'text',
      'id': 'msg-db-err-1',
      'body': 'important',
      'ts': DateTime.now().millisecondsSinceEpoch,
    });
    final ct = await _encryptFrom(alice, bob, validJson);

    // Force a SQLite DatabaseException on insert into messages.
    await bob.db.db.execute('''
      CREATE TRIGGER fail_messages_insert
      BEFORE INSERT ON messages
      BEGIN
        SELECT RAISE(ABORT, 'simulated sqlite storage failure');
      END;
    ''');

    final acked = <String>[];
    final m = Messenger(
      api: _mockInboxApi(
        envelopes: [
          {
            'envelope_id': 'env-db-err-1',
            'kind': 'direct',
            'sender_user_id': alice.userId,
            'sender_device_id': alice.deviceId,
            'version': 2,
            'ciphertext': ct,
            'accepted_at': DateTime.now().toUtc().toIso8601String(),
          },
        ],
        ackedIds: acked,
      ),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(m.dispose);

    await expectLater(m.fetchInbox(), throwsA(isA<DatabaseException>()));
    // Critical: envelope was NOT ACKed and NOT marked seen or undecryptable.
    expect(acked, isEmpty);
    expect(await bob.repo.message('msg-db-err-1'), isNull);
    expect(await bob.repo.message('env-db-err-1'), isNull);
    expect(await bob.db.db.query('seen_envelopes'), isEmpty);

    // Recovery: remove the trigger, call fetchInbox() again -> saved and ACKed.
    await bob.db.db.execute('DROP TRIGGER fail_messages_insert');
    expect(await m.fetchInbox(), 1);
    expect(acked, ['env-db-err-1']);
    final recovered = (await bob.repo.message('msg-db-err-1'))!;
    expect(recovered.status, MessageStatus.received);
    expect(recovered.body, 'important');
  });

  test('TypeError inside persist does not ACK and does not record undecryptable',
      () async {
    final readJson = jsonEncode({
      'v': 1,
      'type': 'read',
      'ids': ['some-msg-id'],
      'ts': DateTime.now().millisecondsSinceEpoch,
    });
    final ct = await _encryptFrom(alice, bob, readJson);
    final acked = <String>[];
    final throwingRepo = _TypeErrorPersistRepo(bob.db.db);
    addTearDown(throwingRepo.dispose);

    final m = Messenger(
      api: _mockInboxApi(
        envelopes: [
          {
            'envelope_id': 'env-type-err-1',
            'kind': 'direct',
            'sender_user_id': alice.userId,
            'sender_device_id': alice.deviceId,
            'version': 2,
            'ciphertext': ct,
            'accepted_at': DateTime.now().toUtc().toIso8601String(),
          },
        ],
        ackedIds: acked,
      ),
      repo: throwingRepo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(m.dispose);

    await expectLater(m.fetchInbox(), throwsA(isA<TypeError>()));
    expect(acked, isEmpty);
    expect(await bob.repo.message('env-type-err-1'), isNull);
    expect(await bob.db.db.query('seen_envelopes'), isEmpty);
  });

  test('read receipt with v: 2 does not create a message and is ACKed',
      () async {
    final readV2Json = jsonEncode({
      'v': 2,
      'type': 'read',
      'ids': ['m1'],
      'ts': DateTime.now().millisecondsSinceEpoch,
    });
    final ct = await _encryptFrom(alice, bob, readV2Json);
    final acked = <String>[];
    final m = Messenger(
      api: _mockInboxApi(
        envelopes: [
          {
            'envelope_id': 'env-read-v2',
            'kind': 'direct',
            'sender_user_id': alice.userId,
            'sender_device_id': alice.deviceId,
            'version': 2,
            'ciphertext': ct,
            'accepted_at': DateTime.now().toUtc().toIso8601String(),
          },
        ],
        ackedIds: acked,
      ),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(m.dispose);

    expect(await m.fetchInbox(), 0);
    expect(acked, ['env-read-v2']);
    expect(await bob.repo.messages('direct:${alice.userId}'), isEmpty);
    expect(await bob.db.db.query('pending_envelopes'), isEmpty);
  });

  test('unknown type with hidden: true is saved in pending_envelopes and hidden from messages and chats',
      () async {
    final hiddenJson = jsonEncode({
      'v': 1,
      'type': 'typing_v2',
      'hidden': true,
      'ts': DateTime.now().millisecondsSinceEpoch,
    });
    final ct = await _encryptFrom(alice, bob, hiddenJson);
    final acked = <String>[];
    final m = Messenger(
      api: _mockInboxApi(
        envelopes: [
          {
            'envelope_id': 'env-hidden-1',
            'kind': 'direct',
            'sender_user_id': alice.userId,
            'sender_device_id': alice.deviceId,
            'version': 2,
            'ciphertext': ct,
            'accepted_at': DateTime.now().toUtc().toIso8601String(),
          },
        ],
        ackedIds: acked,
      ),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(m.dispose);

    expect(await m.fetchInbox(), 0);
    expect(acked, ['env-hidden-1']);
    expect(await bob.repo.messages('direct:${alice.userId}'), isEmpty);
    final chats = await bob.repo.chats();
    expect(chats.single.last, isNull);

    final pending = await bob.db.db.query('pending_envelopes');
    expect(pending.length, 1);
    expect(pending.single['envelope_id'], 'env-hidden-1');
    expect(pending.single['kind'], 'direct_hidden');
    final stored =
        jsonDecode(pending.single['raw_json'] as String) as Map<String, dynamic>;
    expect(stored['sender_user_id'], alice.userId);
    expect(stored['payload'], hiddenJson);
  });

  test('partial-page failure ACKs committed envelope, notifies UI, does not ACK failed one',
      () async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final ct1 = await _encryptFrom(
        alice,
        bob,
        jsonEncode({
          'v': 1,
          'type': 'text',
          'id': 'msg-ok-1',
          'body': 'first ok',
          'ts': nowMs,
        }));
    final ct2 = await _encryptFrom(
        alice,
        bob,
        jsonEncode({
          'v': 1,
          'type': 'text',
          'id': 'msg-fail-2',
          'body': 'second fails',
          'ts': nowMs + 1,
        }));

    await bob.db.db.execute('''
      CREATE TRIGGER fail_second_message
      BEFORE INSERT ON messages
      WHEN NEW.id = 'msg-fail-2'
      BEGIN
        SELECT RAISE(ABORT, 'simulated failure on second envelope');
      END;
    ''');

    var notified = 0;
    final sub = bob.repo.changes.listen((_) => notified++);
    addTearDown(sub.cancel);

    final acked = <String>[];
    final m = Messenger(
      api: _mockInboxApi(
        envelopes: [
          {
            'envelope_id': 'env-ok-1',
            'kind': 'direct',
            'sender_user_id': alice.userId,
            'sender_device_id': alice.deviceId,
            'version': 2,
            'ciphertext': ct1,
            'accepted_at': DateTime.now().toUtc().toIso8601String(),
          },
          {
            'envelope_id': 'env-fail-2',
            'kind': 'direct',
            'sender_user_id': alice.userId,
            'sender_device_id': alice.deviceId,
            'version': 2,
            'ciphertext': ct2,
            'accepted_at': DateTime.now().toUtc().toIso8601String(),
          },
        ],
        ackedIds: acked,
      ),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(m.dispose);

    await expectLater(m.fetchInbox(), throwsA(isA<DatabaseException>()));
    expect(acked, ['env-ok-1']);
    expect((await bob.repo.message('msg-ok-1'))?.body, 'first ok');
    expect(await bob.repo.message('msg-fail-2'), isNull);
    expect(notified, greaterThan(0));
  });

  test('envelope version 1 (old X3DH format) is recorded as undecryptable and ACKed',
      () async {
    final ct = await _encryptFrom(
        alice,
        bob,
        jsonEncode({
          'v': 1,
          'type': 'text',
          'id': 'msg-v1-envelope',
          'body': 'old format',
          'ts': DateTime.now().millisecondsSinceEpoch,
        }));
    final acked = <String>[];
    final m = Messenger(
      api: _mockInboxApi(
        envelopes: [
          {
            'envelope_id': 'env-v1',
            'kind': 'direct',
            'sender_user_id': alice.userId,
            'sender_device_id': alice.deviceId,
            'version': 1,
            'ciphertext': ct,
            'accepted_at': DateTime.now().toUtc().toIso8601String(),
          },
        ],
        ackedIds: acked,
      ),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(m.dispose);

    expect(await m.fetchInbox(), 1);
    expect(acked, ['env-v1']);
    expect((await bob.repo.message('env-v1'))!.status, MessageStatus.undecryptable);
    expect(await bob.repo.message('msg-v1-envelope'), isNull);
    // Nothing was decrypted: no session, prekeys untouched.
    expect(await bob.store.hasSession(alice.deviceId), isFalse);
  });

  test('identity key other than the contact key: kept unopened, ACKed, contact '
      'shows "key changed", sending is held; rejected it is undecryptable',
      () async {
    // Mallory registered Alice's device id with the server but has her own key.
    final mallory = Party('mallory', alice.deviceId, tmp.path);
    await mallory.init();
    addTearDown(mallory.close);
    await mallory.addContact(bob);
    final ct = await _encryptFrom(
        mallory,
        bob,
        jsonEncode({
          'v': 1,
          'type': 'text',
          'id': 'msg-mitm',
          'body': 'it is me, Alice',
          'ts': DateTime.now().millisecondsSinceEpoch,
        }));
    final acked = <String>[];
    final m = Messenger(
      api: _mockInboxApi(
        envelopes: [
          {
            'envelope_id': 'env-mitm',
            'kind': 'direct',
            'sender_user_id': alice.userId,
            'sender_device_id': alice.deviceId,
            'version': 2,
            'ciphertext': ct,
            'accepted_at': DateTime.now().toUtc().toIso8601String(),
          },
        ],
        ackedIds: acked,
      ),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(m.dispose);

    expect(await m.fetchInbox(), 0);
    expect(acked, ['env-mitm']);
    // Kept whole for the user's decision, not opened and not shown.
    expect(await bob.repo.message('env-mitm'), isNull);
    expect(await bob.repo.message('msg-mitm'), isNull);
    expect(await bob.store.hasSession(alice.deviceId), isFalse);
    expect((await bob.repo.chat('direct:${alice.userId}'))!.deferredCount, 1);

    final contact = (await bob.repo.contact(alice.userId))!;
    expect(contact.keyChanged, isTrue);
    expect(contact.identityKey, mallory.keys.identityPublicKey);
    expect(contact.verifiedKey, alice.keys.identityPublicKey);

    // Sending to Alice is held until Bob confirms.
    final id = await m.sendText(alice.userId, 'are you there?');
    expect((await bob.repo.message(id))!.status, MessageStatus.blocked);
    expect(await bob.repo.outbox(), isEmpty);

    // Bob does not trust it: the kept envelope is undecryptable.
    expect(await m.rejectKeyChange(alice.userId, seen: contact), isTrue);
    expect((await bob.repo.message('env-mitm'))!.status,
        MessageStatus.undecryptable);
    expect(await bob.repo.message('msg-mitm'), isNull);
    expect((await bob.repo.chat('direct:${alice.userId}'))!.deferredCount, 0);
    expect(await bob.store.hasSession(alice.deviceId), isFalse);
  });
}
