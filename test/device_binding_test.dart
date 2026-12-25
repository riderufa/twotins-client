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

/// Failures of binding devices to people are visible to the user (Ф-29): a
/// device recorded for someone else becomes a "device conflict" that only the
/// user can resolve; a wrong key on a contact's old device, a new key for the
/// same device and a different key for a former group member all warn.
void main() {
  late Directory tmp;
  late Party alice, bob, bob2;
  late Messenger m;

  // What the fake server says about Bob.
  late List<Map<String, dynamic>> bobDevices;
  late Party bobClaim;
  late List<Map<String, dynamic>> inbox;
  late List<Map<String, dynamic>> sent;

  Map<String, dynamic> device(Party p, {Uint8List? key}) => {
        'device_id': p.deviceId,
        'identity_key': base64Encode(key ?? p.keys.identityPublicKey),
        'created_at': '2026-12-01T00:00:00Z',
      };

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('device_binding_test');
    await Directory('${tmp.path}/2').create();
    alice = Party('alice', 'dev-alice', tmp.path);
    bob = Party('bob', 'dev-bob', tmp.path);
    bob2 = Party('bob', 'dev-bob-2', '${tmp.path}/2');
    await alice.init();
    await bob.init();
    await bob2.init();
    await bob.addContact(alice);
    await bob2.addContact(alice);
    bobDevices = [device(bob)];
    bobClaim = bob;
    inbox = [];
    sent = [];
    final api = ApiClient(
      baseUrl: 'https://api.example.test',
      onTokens: (_) async {},
      httpClient: MockClient((req) async {
        switch (req.url.path) {
          case '/v1/contacts/bob':
            return http.Response(
                jsonEncode({
                  'user_id': 'bob',
                  'display_name': 'Bob',
                  'devices': bobDevices,
                  'since': '2026-12-01T00:00:00Z',
                }),
                200);
          case '/v1/keys/claim':
            return http.Response(jsonEncode(bobClaim.claimResponse()), 200);
          case '/v1/envelopes':
            sent.add(jsonDecode(req.body) as Map<String, dynamic>);
            return http.Response(
                jsonEncode({
                  'message_id': 'msg-${sent.length}',
                  'accepted_at': DateTime.now().toUtc().toIso8601String(),
                  'status': 'accepted',
                  'envelopes': [],
                }),
                201);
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

  /// A direct envelope from [from] carrying a text.
  Future<Map<String, dynamic>> textFrom(Party from, String id, String body) async {
    final ct = await from.encryptFor(
        alice, utf8.decode(PayloadCodec.text(id, body, DateTime.now())));
    return {
      'envelope_id': 'env-$id',
      'kind': 'direct',
      'sender_user_id': from.userId,
      'sender_device_id': from.deviceId,
      'version': 2,
      'ciphertext': base64Encode(ct),
      'accepted_at': DateTime.now().toUtc().toIso8601String(),
    };
  }

  Future<String?> owner(String deviceId) async {
    final r = await alice.db.db.query('device_owners',
        where: 'device_id = ?', whereArgs: [deviceId]);
    return r.isEmpty ? null : r.first['user_id'] as String;
  }

  /// The server first lists Bob's new device under "mallory" in a group.
  Future<void> poisonOwner(Party device) =>
      alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
            'group_id': 'grp-poison',
            'version': 1,
            'owner_id': 'mallory',
            'closed': false,
            'my_role': 'member',
            'my_joined_version': 1,
            'members': [
              {
                'user_id': 'mallory',
                'display_name': 'Mallory',
                'role': 'owner',
                'devices': [
                  {
                    'device_id': device.deviceId,
                    'identity_key':
                        base64Encode(device.keys.identityPublicKey),
                  }
                ],
              },
            ],
          }, name: 'Trap'));

  group('poisoned device_owners', () {
    setUp(() async {
      await alice.addContact(bob);
      await poisonOwner(bob2);
      expect(await owner(bob2.deviceId), 'mallory');
      // Bob really moved to bob2.
      bobDevices = [device(bob2)];
      bobClaim = bob2;
    });

    test('the conflict is shown and sending is held', () async {
      final c = (await m.refreshContact('bob'))!;
      expect(c.deviceConflict, isTrue);
      expect(c.conflictDeviceId, bob2.deviceId);
      expect(c.needsConfirmation, isTrue);
      // The device is not taken over: Bob keeps his old one for now.
      expect(c.deviceId, bob.deviceId);
      expect(await owner(bob2.deviceId), 'mallory');
      // The chat list row carries the state.
      final summary = (await alice.repo.chat('direct:bob'))!;
      expect(summary.contact!.deviceConflict, isTrue);

      final id = await m.sendText('bob', 'hi');
      expect((await alice.repo.message(id))!.status, MessageStatus.blocked);
      expect(sent, isEmpty);

      // A message from the conflicting device is not shown as Bob's text.
      inbox.add(await textFrom(bob2, 'from-bob2', 'hello'));
      await m.fetchInbox();
      expect(await alice.repo.message('from-bob2'), isNull);
    });

    test('the server cannot resolve the conflict by itself', () async {
      await m.refreshContact('bob');
      final id = await m.sendText('bob', 'hi');
      // Reported again, withdrawn, reported again; retries and "send again".
      await m.refreshContact('bob');
      bobDevices = [];
      await m.refreshContact('bob');
      bobDevices = [device(bob2)];
      await m.syncContacts().catchError((_) {});
      await m.refreshContact('bob');
      await m.retryHeld();
      await m.sendAgain('bob');
      await m.flushOutbox();
      expect(await owner(bob2.deviceId), 'mallory');
      final c = (await alice.repo.contact('bob'))!;
      expect(c.deviceConflict, isTrue);
      expect(c.deviceId, bob.deviceId);
      expect((await alice.repo.message(id))!.status, MessageStatus.blocked);
      expect(sent, isEmpty);
    });

    test('a recorded conflict stays until the user acts, also when the '
        'server then reports another device', () async {
      // A contact seen for the first time with a conflicting device: no
      // trusted key yet.
      await alice.db.db.delete('contacts');
      await m.refreshContact('bob');
      var c = (await alice.repo.contact('bob'))!;
      expect(c.deviceConflict, isTrue);
      expect(c.verifiedKey, isNull);

      // The server switches to a device nobody owns: not trusted on first
      // use after a conflict; the warning stays and sending waits.
      final bob3 = Party('bob', 'dev-bob-3', '${tmp.path}/3');
      await Directory('${tmp.path}/3').create();
      await bob3.init();
      addTearDown(bob3.close);
      bobDevices = [device(bob3)];
      c = (await m.refreshContact('bob'))!;
      expect(c.needsConfirmation, isTrue);
      expect(c.verifiedKey, isNull);
      expect(c.conflictDeviceId, bob3.deviceId);
      expect(await owner(bob3.deviceId), isNull);
      // Nothing reported: still waiting.
      bobDevices = [];
      c = (await m.refreshContact('bob'))!;
      expect(c.needsConfirmation, isTrue);
      final id = await m.sendText('bob', 'x');
      expect((await alice.repo.message(id))!.status, MessageStatus.blocked);
      expect(sent, isEmpty);

      // The user's confirmation takes the device shown.
      bobDevices = [device(bob3)];
      c = (await m.refreshContact('bob'))!;
      expect(await m.confirmKeyChange('bob', seen: c), isTrue);
      c = (await alice.repo.contact('bob'))!;
      expect(c.needsConfirmation, isFalse);
      expect(c.deviceId, bob3.deviceId);
      expect(c.verifiedKey, bob3.keys.identityPublicKey);
      expect(await owner(bob3.deviceId), 'bob');
    });

    test('only the user moves the device; held messages then go to it',
        () async {
      await m.refreshContact('bob');
      // This account sent its sender key of the trap group to the device.
      await alice.db.db.update('groups', {'my_distribution_id': 'dist-1'},
          where: 'group_id = ?', whereArgs: ['grp-poison']);
      await alice.db.db.insert('group_skdm_sent', {
        'group_id': 'grp-poison',
        'distribution_id': 'dist-1',
        'recipient_user_id': 'mallory',
        'recipient_device_id': bob2.deviceId,
      });
      // Another group of Mallory's with no trace of the device (the server
      // may have reported its sender key delivery as failed).
      await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
            'group_id': 'grp-mallory',
            'version': 1,
            'owner_id': 'mallory',
            'closed': false,
            'my_role': 'member',
            'my_joined_version': 1,
            'members': [
              {
                'user_id': 'mallory',
                'display_name': 'Mallory',
                'role': 'owner',
                'devices': <Map<String, dynamic>>[],
              },
            ],
          }, name: 'Other'));
      await alice.db.db.update('groups', {'my_distribution_id': 'dist-2'},
          where: 'group_id = ?', whereArgs: ['grp-mallory']);
      final id = await m.sendText('bob', 'после проверки');

      await m.confirmKeyChange('bob', seen: (await alice.repo.contact('bob'))!);
      await m.flushOutbox();

      expect(await owner(bob2.deviceId), 'bob');
      final c = (await alice.repo.contact('bob'))!;
      expect(c.deviceConflict, isFalse);
      expect(c.keyChanged, isFalse);
      expect(c.deviceId, bob2.deviceId);
      // Mallory's group device row for it is gone.
      expect(
          await alice.db.db.query('group_member_devices',
              where: 'device_id = ?', whereArgs: [bob2.deviceId]),
          isEmpty);
      expect(await alice.repo.groupMembers('grp-poison'), hasLength(1));
      // The device may hold this account's sender key of that group (as
      // Mallory's): it is rotated, and redistributed on the next send.
      final g = (await alice.db.db.query('groups',
              where: 'group_id = ?', whereArgs: ['grp-poison']))
          .single;
      expect(g['my_distribution_id'], isNull);
      final g2 = (await alice.db.db.query('groups',
              where: 'group_id = ?', whereArgs: ['grp-mallory']))
          .single;
      expect(g2['my_distribution_id'], isNull);
      expect(
          await alice.db.db.query('group_skdm_sent',
              where: 'group_id = ?', whereArgs: ['grp-poison']),
          isEmpty);
      expect((await alice.repo.message(id))!.status, MessageStatus.sent);
      final ct = base64Decode(
          ((sent.single['messages'] as List).single as Map)['ciphertext']
              as String);
      final payload = jsonDecode(await bob2.decryptFrom(alice, ct)) as Map;
      expect(payload['body'], 'после проверки');

      // Messages from the device are now Bob's.
      inbox.add(await textFrom(bob2, 'from-bob2', 'hello'));
      expect(await m.fetchInbox(), 1);
      expect((await alice.repo.message('from-bob2'))!.body, 'hello');
    });
  });

  test('confirming acts only on what the user saw', () async {
    await alice.addContact(bob);
    await poisonOwner(bob2);
    bobDevices = [device(bob2)];
    await m.refreshContact('bob');
    final seen = (await alice.repo.contact('bob'))!;
    expect(seen.deviceConflict, isTrue);

    // While the dialog is open the server reports another key for the
    // conflicting device: the user's tap does not confirm it.
    final other = Uint8List.fromList(List.filled(33, 8));
    bobDevices = [device(bob2, key: other)];
    await m.refreshContact('bob');
    expect(await m.confirmKeyChange('bob', seen: seen), isFalse);
    expect(await owner(bob2.deviceId), 'mallory');
    expect((await alice.repo.contact('bob'))!.deviceConflict, isTrue);

    // A "key changed" confirmation does not move a conflict that appeared
    // after the banner was shown.
    final key = Party('bob', 'dev-bob-3', '${tmp.path}/2');
    await key.init();
    addTearDown(key.close);
    bobDevices = [device(key)];
    await m.refreshContact('bob');
    final keyChange = (await alice.repo.contact('bob'))!;
    expect(keyChange.keyChanged, isTrue);
    expect(keyChange.deviceConflict, isFalse);
    bobDevices = [device(bob2)];
    await m.refreshContact('bob');
    expect(await m.confirmKeyChange('bob', seen: keyChange), isFalse);
    expect(await owner(bob2.deviceId), 'mallory');

    // Confirming the current state works.
    final now = (await alice.repo.contact('bob'))!;
    expect(await m.confirmKeyChange('bob', seen: now), isTrue);
    expect(await owner(bob2.deviceId), 'bob');
  });

  test('a wrong key on a contact\'s previous device: undecryptable and a '
      'warning in the chat', () async {
    await alice.addContact(bob);
    // A session with Bob's first phone.
    inbox.add(await textFrom(bob, 'first', 'hi'));
    expect(await m.fetchInbox(), 1);
    // Bob moves to bob2 and the user confirms.
    bobDevices = [device(bob2)];
    await m.refreshContact('bob');
    await m.confirmKeyChange('bob', seen: (await alice.repo.contact('bob'))!);
    expect((await alice.repo.contact('bob'))!.deviceId, bob2.deviceId);

    // The old phone's history row does not match the key in the protocol
    // store (it was recorded with another key).
    await alice.db.db.update('contact_devices',
        {'identity_key': Uint8List.fromList(List.filled(33, 7))},
        where: 'user_id = ? AND device_id = ?',
        whereArgs: ['bob', bob.deviceId]);
    inbox.add(await textFrom(bob, 'late', 'from the old phone'));
    expect(await m.fetchInbox(), 1);

    expect(await alice.repo.message('late'), isNull);
    expect((await alice.repo.message('env-late'))!.status,
        MessageStatus.undecryptable);
    final notices = (await alice.repo.messages('direct:bob'))
        .where((x) => x.id.startsWith('sys:device-key:bob:${bob.deviceId}:'));
    final notice = notices.single;
    expect(notice.status, MessageStatus.system);
    expect(notice.body, ChatRepository.deviceKeyMismatchNotice);
    expect(notice.conversationId, 'direct:bob');
    expect((await alice.repo.chat('direct:bob'))!.conversation.unreadCount, 2);
  });

  test('a new key for the same device in /v1/contacts warns; the session is '
      'kept and its messages still open', () async {
    await alice.addContact(bob);
    inbox.add(await textFrom(bob, 'first', 'hi'));
    expect(await m.fetchInbox(), 1);
    expect(await alice.store.hasSession(bob.deviceId), isTrue);

    final fake = Uint8List.fromList(List.filled(33, 5));
    bobDevices = [device(bob, key: fake)];
    final c = (await m.refreshContact('bob'))!;
    expect(c.keyChanged, isTrue, reason: 'warning shown');
    expect(c.deviceId, bob.deviceId);
    expect(c.identityKey, fake);
    expect(c.verifiedKey, bob.keys.identityPublicKey);
    // The session is not touched.
    expect(await alice.store.hasSession(bob.deviceId), isTrue);

    // Sending waits for the user.
    final id = await m.sendText('bob', 'x');
    expect((await alice.repo.message(id))!.status, MessageStatus.blocked);
    // Bob's next message on the trusted session still opens.
    inbox.add(await textFrom(bob, 'second', 'still me'));
    expect(await m.fetchInbox(), 1);
    expect((await alice.repo.message('second'))!.body, 'still me');
  });

  group('a former group member becomes a contact', () {
    setUp(() async {
      // Bob was a group member: his device and key were accepted on first
      // use (a session and an owner record).
      await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
            'group_id': 'grp-old',
            'version': 1,
            'owner_id': 'alice',
            'closed': false,
            'my_role': 'owner',
            'my_joined_version': 0,
            'members': [
              {
                'user_id': 'bob',
                'display_name': 'Bob',
                'role': 'member',
                'devices': [device(bob)],
              },
            ],
          }, name: 'Old'));
      await alice.decryptFrom(bob, await bob.encryptFor(alice, 'skdm'));
      expect(await alice.store.hasSession(bob.deviceId), isTrue);
    });

    test('with the key accepted earlier: no warning', () async {
      final c = (await m.refreshContact('bob'))!;
      expect(c.deviceId, bob.deviceId);
      expect(c.keyChanged, isFalse);
      expect(c.deviceConflict, isFalse);
    });

    test('with another key: the device is kept and "key changed" is shown',
        () async {
      final fake = Uint8List.fromList(List.filled(33, 6));
      bobDevices = [device(bob, key: fake)];
      final c = (await m.refreshContact('bob'))!;
      expect(c.deviceId, bob.deviceId);
      expect(c.keyChanged, isTrue);
      expect(c.verifiedKey, bob.keys.identityPublicKey,
          reason: 'trust stays with the key accepted on first use');
      final id = await m.sendText('bob', 'x');
      expect((await alice.repo.message(id))!.status, MessageStatus.blocked);
    });
  });

  group('a session on a key the user did not confirm', () {
    late Party bobK2; // Bob's device id with another identity key

    setUp(() async {
      await Directory('${tmp.path}/3').create();
      bobK2 = Party('bob', bob.deviceId, '${tmp.path}/3');
      await bobK2.init();
      await bobK2.addContact(alice);
      // K1 on D1 is confirmed for Bob; no session yet.
      await alice.addContact(bob);
      expect(await alice.store.hasSession(bob.deviceId), isFalse);
      // Without a device history row, the key check relies only on the
      // contact row.
      await alice.db.db.delete('contact_devices');
    });
    tearDown(() => bobK2.close());

    /// A session on K2 that was accepted before Ф-18 (when a PreKey message
    /// under the server's current key was opened before the user
    /// confirmed): K2 is in the protocol store, the user trusts K1.
    Future<void> acceptK2Session() async {
      // A PreKey message under K2 is now kept unopened, and no session
      // under K2 is created.
      inbox.add(await textFrom(bobK2, 'k2-1', 'one'));
      await m.fetchInbox();
      expect(await alice.repo.message('k2-1'), isNull);
      expect(await alice.store.hasSession(bob.deviceId), isFalse);
      expect((await alice.repo.contact('bob'))!.keyChanged, isTrue);
      // The old rule (trust the server's current key) in place for one
      // message, as a database from before Ф-18 may hold it.
      await alice.db.db.update(
          'contacts', {'verified_key': bobK2.keys.identityPublicKey},
          where: 'user_id = ?', whereArgs: ['bob']);
      await alice.decryptFrom(bobK2, await bobK2.encryptFor(alice, 'two'));
      await alice.db.db.update(
          'contacts', {'verified_key': bob.keys.identityPublicKey},
          where: 'user_id = ?', whereArgs: ['bob']);
      expect(await alice.store.hasSession(bob.deviceId), isTrue);
    }

    test('the server cannot remove the warning by reporting the old key; '
        'nothing goes out over the session', () async {
      await acceptK2Session();
      // A message that waits to be retried automatically.
      await alice.repo.storeOutgoing(ChatMessage(
        id: 'queued',
        conversationId: 'direct:bob',
        outgoing: true,
        body: 'retry me',
        sentAt: DateTime.now(),
        status: MessageStatus.unreachable,
      ));

      // The server reports "D1 with K1" again.
      bobDevices = [device(bob)];
      final c = (await m.refreshContact('bob'))!;
      expect(c.keyChanged, isTrue, reason: 'the warning stays');
      expect(c.identityKey, bobK2.keys.identityPublicKey);
      expect(c.verifiedKey, bob.keys.identityPublicKey);

      final id = await m.sendText('bob', 'secret');
      await m.retryHeld();
      await m.sendAgain('bob');
      await m.flushOutbox();
      expect((await alice.repo.message(id))!.status, MessageStatus.blocked);
      expect(sent, isEmpty);
      expect((await alice.repo.contact('bob'))!.keyChanged, isTrue);

      // A third key reported while K2 has a kept envelope waits its turn.
      final k3 = Uint8List.fromList(List.filled(33, 9));
      bobDevices = [device(bob, key: k3)];
      expect((await m.refreshContact('bob'))!.identityKey,
          bobK2.keys.identityPublicKey);
      // Once that envelope is given up (too old), the third key is shown as
      // reported; confirming it drops the K2 identity and session, so
      // nothing goes out to K2.
      await alice.db.db.update('deferred_envelopes', {'created_at': 0});
      await m.fetchInbox();
      final c3 = (await m.refreshContact('bob'))!;
      expect(c3.identityKey, k3);
      expect(c3.keyChanged, isTrue);
      expect(await m.confirmKeyChange('bob', seen: c3), isTrue);
      expect(await alice.store.hasSession(bob.deviceId), isFalse);
      expect(await alice.repo.storedIdentityKey(alice.db.db, bob.deviceId),
          isNull);
    });

    test('an existing session is used only for the confirmed key', () async {
      await acceptK2Session();
      // Even if the contact row says the key is confirmed (it was the only
      // defense before), the session's key decides.
      await alice.db.db.update(
          'contacts', {'identity_key': bob.keys.identityPublicKey},
          where: 'user_id = ?', whereArgs: ['bob']);
      await alice.repo.storeOutgoing(ChatMessage(
        id: 'queued',
        conversationId: 'direct:bob',
        outgoing: true,
        body: 'retry me',
        sentAt: DateTime.now(),
        status: MessageStatus.unreachable,
      ));
      await m.retryHeld();
      await m.flushOutbox();
      expect(sent, isEmpty);
      expect((await alice.repo.message('queued'))!.status,
          MessageStatus.blocked);
      final c = (await alice.repo.contact('bob'))!;
      expect(c.keyChanged, isTrue);
      expect(c.identityKey, bobK2.keys.identityPublicKey);

      // Nor does this account's group sender key go to that session.
      await alice.db.db.update(
          'contacts', {'identity_key': bob.keys.identityPublicKey},
          where: 'user_id = ?', whereArgs: ['bob']);
      await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
            'group_id': 'grp-k2',
            'version': 1,
            'owner_id': 'alice',
            'closed': false,
            'my_role': 'owner',
            'my_joined_version': 0,
            'members': [
              {
                'user_id': 'bob',
                'display_name': 'Bob',
                'role': 'member',
                'devices': [device(bob)],
              },
            ],
          }, name: 'K2'));
      await m.groups.ensureSenderKeyDistributed('grp-k2');
      await m.flushOutbox();
      expect(sent, isEmpty);
      expect(await alice.db.db.query('group_skdm_sent'), isEmpty);
      expect((await alice.repo.contact('bob'))!.keyChanged, isTrue);

      // After the user confirms K2 the messages go over that session.
      expect(await m.confirmKeyChange('bob', seen: c), isTrue);
      await m.flushOutbox();
      expect((await alice.repo.message('queued'))!.status, MessageStatus.sent);
    });
  });
}
