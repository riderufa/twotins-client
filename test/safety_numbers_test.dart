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
import 'package:messenger/crypto/signal_store.dart' show SignalStore;
import 'package:messenger/l10n/strings_en.dart';
import 'package:messenger/l10n/strings_ru.dart';
import 'package:messenger/ui/chat_screen.dart' show keyBannerText;

import 'support/signal_party.dart';

/// Ф-18: a key the server reports for a contact is never trusted without the
/// user. Envelopes under an unconfirmed key are kept and opened in their
/// places once the user confirms; the user can compare safety numbers
/// (digits / QR), mark a key verified, or reject a key.
void main() {
  late Directory tmp;
  late Party alice; // this device
  late Party bob; // Bob's trusted device D1 with K1
  late Party bob2; // Bob's new phone D2 with K2
  late Party bobK2; // D1 with another key
  late Party carol; // a group member who is not a contact
  late Messenger m;

  late List<Map<String, dynamic>> bobDevices;
  late Party bobClaim;
  late List<Map<String, dynamic>> inbox;
  late List<Map<String, dynamic>> sent;
  late List<String> acked;

  Map<String, dynamic> device(Party p) => {
        'device_id': p.deviceId,
        'identity_key': base64Encode(p.keys.identityPublicKey),
        'created_at': '2026-12-01T00:00:00Z',
      };

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('safety_numbers_test');
    for (final d in ['2', '3', '4', '5']) {
      await Directory('${tmp.path}/$d').create();
    }
    alice = Party('11111111-1111-4111-8111-111111111111', 'dev-alice', tmp.path);
    const bobId = '22222222-2222-4222-8222-222222222222';
    bob = Party(bobId, 'dev-bob', tmp.path);
    bob2 = Party(bobId, 'dev-bob-2', '${tmp.path}/2');
    bobK2 = Party(bobId, 'dev-bob', '${tmp.path}/3');
    carol = Party('33333333-3333-4333-8333-333333333333', 'dev-carol',
        '${tmp.path}/4');
    for (final p in [alice, bob, bob2, bobK2, carol]) {
      await p.init();
    }
    for (final p in [bob, bob2, bobK2, carol]) {
      await p.addContact(alice);
    }
    bobDevices = [device(bob)];
    bobClaim = bob;
    inbox = [];
    sent = [];
    acked = [];
    final api = ApiClient(
      baseUrl: 'https://api.example.test',
      onTokens: (_) async {},
      httpClient: MockClient((req) async {
        switch (req.url.path) {
          case final p when p == '/v1/contacts/${bob.userId}':
            return http.Response(
                jsonEncode({
                  'user_id': bob.userId,
                  'display_name': 'Bob',
                  'devices': bobDevices,
                  'since': '2026-12-01T00:00:00Z',
                }),
                200);
          case '/v1/keys/claim':
            final who = (jsonDecode(req.body) as Map)['user_id'];
            final p = who == carol.userId ? carol : bobClaim;
            return http.Response(jsonEncode(p.claimResponse()), 200);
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
            acked.addAll(((jsonDecode(req.body) as Map)['envelope_ids'] as List)
                .cast<String>());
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
    await alice.addContact(bob);
  });

  tearDown(() async {
    m.dispose();
    for (final p in [alice, bob, bob2, bobK2, carol]) {
      await p.close();
    }
    await tmp.delete(recursive: true);
  });

  final bobConv = 'direct:22222222-2222-4222-8222-222222222222';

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

  Future<Contact> contact() async => (await alice.repo.contact(bob.userId))!;
  Future<int> deferred() async =>
      (await alice.repo.chat(bobConv))!.deferredCount;
  Future<List<String>> history() async => [
        for (final x in (await alice.repo.messages(bobConv)).reversed) x.id,
      ];

  group('envelopes under a new key', () {
    test('are kept and ACKed, then opened in their places after the user '
        'confirms the key', () async {
      inbox.add(await textFrom(bob, 'm1', 'from the old phone'));
      expect(await m.fetchInbox(), 1);

      // Bob moves to a new phone; the server reports it.
      bobDevices = [device(bob2)];
      bobClaim = bob2;
      inbox
        ..add(await textFrom(bob2, 'n1', 'new phone 1'))
        ..add(await textFrom(bob2, 'n2', 'new phone 2'));
      expect(await m.fetchInbox(), 0);
      expect(acked, containsAll(['env-n1', 'env-n2']));
      expect(await alice.repo.message('n1'), isNull);
      expect(await alice.store.hasSession(bob2.deviceId), isFalse,
          reason: 'no session under the unconfirmed key');
      expect(await deferred(), 2);
      final c = await contact();
      expect(c.keyChanged, isTrue);
      expect(c.verifiedKey, bob.keys.identityPublicKey);
      expect(await history(), ['m1'], reason: 'placeholders are not shown');

      // A message written after them (held: the key is not confirmed).
      final out = await m.sendText(bob.userId, 'are you there?');
      expect((await alice.repo.message(out))!.status, MessageStatus.blocked);

      expect(await m.confirmKeyChange(bob.userId, seen: c), isTrue);
      expect(await deferred(), 0);
      expect((await alice.repo.message('n1'))!.body, 'new phone 1');
      expect((await alice.repo.message('n2'))!.body, 'new phone 2');
      expect(await history(), ['m1', 'n1', 'n2', out],
          reason: 'opened in their places, before the later message');
      // The held message goes to the confirmed new phone.
      await m.flushOutbox();
      expect((await alice.repo.message(out))!.status, MessageStatus.sent);
      final plain = jsonDecode(await bob2.decryptFrom(
          alice, base64Decode(_ciphertext(sent.last)!))) as Map<String, dynamic>;
      expect(plain['body'], 'are you there?');
    });

    test('"Don\'t trust": kept envelopes become undecryptable in their places',
        () async {
      inbox.add(await textFrom(bob, 'm1', 'hi'));
      await m.fetchInbox();
      bobDevices = [device(bob2)];
      inbox.add(await textFrom(bob2, 'n1', 'swapped?'));
      await m.fetchInbox();
      final out = await m.sendText(bob.userId, 'later');

      expect(await m.rejectKeyChange(bob.userId, seen: await contact()), isTrue);
      expect(await deferred(), 0);
      expect((await alice.repo.message('env-n1'))!.status,
          MessageStatus.undecryptable);
      expect(await alice.repo.message('n1'), isNull);
      expect(await history(), ['m1', 'env-n1', out]);
      final c = await contact();
      expect(c.keyRejected, isTrue);
      expect(c.deviceId, bob.deviceId, reason: 'back to the trusted device');
      expect(c.identityKey, bob.keys.identityPublicKey);
      expect(c.needsConfirmation, isTrue);
      expect(keyBannerText(StringsEn(), c), StringsEn().keyRejectedBanner('Bob'));
    });

    test('kept envelopes of another key are the next question after the user '
        'confirms one; undecryptable once rejected', () async {
      await Directory('${tmp.path}/5').create(recursive: true);
      final bobK3 = Party(bob.userId, bob.deviceId, '${tmp.path}/5');
      await bobK3.init();
      addTearDown(bobK3.close);
      await bobK3.addContact(alice);

      inbox.add(await textFrom(bobK2, 'x2', 'key two'));
      await m.fetchInbox();
      inbox.add(await textFrom(bobK3, 'x3', 'key three'));
      await m.fetchInbox();
      expect(await deferred(), 2);
      // The earlier pair stays the question; K3 waits its turn.
      final c = await contact();
      expect(c.identityKey, bobK2.keys.identityPublicKey);

      expect(await m.confirmKeyChange(bob.userId, seen: c), isTrue);
      expect((await alice.repo.message('x2'))!.body, 'key two');
      // K3 is still kept: it is the next question, not given up silently.
      final next = await contact();
      expect(next.keyChanged, isTrue);
      expect(next.identityKey, bobK3.keys.identityPublicKey);
      expect(next.verifiedKey, bobK2.keys.identityPublicKey);
      expect(await deferred(), 1);

      expect(await m.rejectKeyChange(bob.userId, seen: next), isTrue);
      expect((await alice.repo.message('env-x3'))!.status,
          MessageStatus.undecryptable);
      expect(await history(), ['x2', 'env-x3']);
      expect(await deferred(), 0);
    });

    test('a server report of a third key does not replace a pending key '
        'change with kept envelopes', () async {
      await Directory('${tmp.path}/5').create(recursive: true);
      final bobK3 = Party(bob.userId, bob.deviceId, '${tmp.path}/5');
      await bobK3.init();
      addTearDown(bobK3.close);
      await bobK3.addContact(alice);

      inbox.add(await textFrom(bobK2, 'x2', 'key two'));
      await m.fetchInbox();
      expect((await contact()).identityKey, bobK2.keys.identityPublicKey);
      // The server reports K3 for the same device.
      bobDevices = [device(bobK3)];
      final c = (await m.refreshContact(bob.userId))!;
      expect(c.identityKey, bobK2.keys.identityPublicKey,
          reason: 'K2 with its kept envelope stays the question');

      expect(await m.confirmKeyChange(bob.userId, seen: c), isTrue);
      expect((await alice.repo.message('x2'))!.body, 'key two');
      // The next report asks about K3.
      final next = (await m.refreshContact(bob.userId))!;
      expect(next.keyChanged, isTrue);
      expect(next.identityKey, bobK3.keys.identityPublicKey);
    });

    test('at most ${ChatRepository.maxDeferredPerContact} are kept per '
        'contact; later ones are undecryptable at once', () async {
      await alice.repo.write((w) async {
        // As if that many had come under K2 (the key is pending).
        await alice.repo.markKeyMismatch(
            w, bob.userId, bob.deviceId, bobK2.keys.identityPublicKey);
        for (var i = 0; i < ChatRepository.maxDeferredPerContact; i++) {
          await alice.repo.deferEnvelope(w,
              userId: bob.userId,
              deviceId: bob.deviceId,
              key: bobK2.keys.identityPublicKey,
              env: {'envelope_id': 'fake-$i'},
              acceptedAt: DateTime.now());
        }
      });
      inbox.add(await textFrom(bobK2, 'over', 'one too many'));
      expect(await m.fetchInbox(), 1);
      expect(acked, contains('env-over'));
      expect((await alice.repo.message('env-over'))!.status,
          MessageStatus.undecryptable);
      expect(await deferred(), ChatRepository.maxDeferredPerContact);
      expect((await contact()).keyChanged, isTrue);
    });

    test('the server reports K2 while K1 is trusted: a PreKey message under '
        'K2 opens nothing and creates no session before the user confirms',
        () async {
      bobDevices = [device(bobK2)];
      final c = (await m.refreshContact(bob.userId))!;
      expect(c.identityKey, bobK2.keys.identityPublicKey);
      expect(c.verifiedKey, bob.keys.identityPublicKey);

      inbox.add(await textFrom(bobK2, 'k2', 'hello'));
      expect(await m.fetchInbox(), 0);
      expect(await alice.repo.message('k2'), isNull);
      expect(await alice.store.hasSession(bob.deviceId), isFalse);
      expect(await alice.repo.storedIdentityKey(alice.db.db, bob.deviceId),
          isNull);
      expect(await deferred(), 1);

      expect(await m.confirmKeyChange(bob.userId, seen: await contact()),
          isTrue);
      expect((await alice.repo.message('k2'))!.body, 'hello');
      expect(await alice.repo.storedIdentityKey(alice.db.db, bob.deviceId),
          bobK2.keys.identityPublicKey);
    });

    test('an SKDM under the new key is kept too, not accepted silently',
        () async {
      bobDevices = [device(bob2)];
      final ct = await bob2.encryptFor(
          alice,
          utf8.decode(PayloadCodec.skdm('grp-x',
              '0190d9a4-1c2b-4e6f-8a9b-0c1d2e3f4a5b', Uint8List(8))));
      inbox.add({
        'envelope_id': 'env-skdm',
        'kind': 'direct',
        'sender_user_id': bob.userId,
        'sender_device_id': bob2.deviceId,
        'version': 2,
        'ciphertext': base64Encode(ct),
        'accepted_at': DateTime.now().toUtc().toIso8601String(),
      });
      await m.fetchInbox();
      expect(await deferred(), 1);
      expect(await alice.db.db.query('group_remote_sender_keys'), isEmpty);
      expect(await alice.db.db.query('sender_keys'), isEmpty);
    });
  });

  group('kept envelopes: only the user ends a decision (review)', () {
    test('the server reporting the trusted key again does not end a key '
        'change seen in kept envelopes; a rejected key stays rejected after '
        'the trusted key is reported again', () async {
      inbox.add(await textFrom(bobK2, 'a', 'under K2'));
      await m.fetchInbox();
      expect(await deferred(), 1);
      var c = (await m.refreshContact(bob.userId))!;
      expect(c.keyChanged, isTrue,
          reason: 'the server reports K1 again; K2 waits for the user');
      await m.fetchInbox();
      expect(await deferred(), 1, reason: 'not given up without the user');

      expect(await m.rejectKeyChange(bob.userId, seen: c), isTrue);
      c = await contact();
      expect(c.needsConfirmation, isFalse,
          reason: 'the refresh reports the trusted key: normal state');
      expect(c.rejectedKey, bobK2.keys.identityPublicKey,
          reason: 'the rejected key stays remembered');
      // K2 presented again: not kept, no new question.
      inbox.add(await textFrom(bobK2, 'b', 'K2 again'));
      await m.fetchInbox();
      expect(await deferred(), 0);
      expect((await alice.repo.message('env-b'))!.status,
          MessageStatus.undecryptable);
      expect((await contact()).needsConfirmation, isFalse);
    });

    test('envelopes under a confirmed key open even if a newer key is '
        'pending again meanwhile', () async {
      inbox.add(await textFrom(bobK2, 'a', 'under K2'));
      await m.fetchInbox();
      // Confirmed without the drain that follows in the app, then a third
      // key turns up before it runs.
      expect(await alice.repo.confirmKey(bob.userId, seen: await contact()),
          isTrue);
      await alice.repo.write((w) => alice.repo.markKeyMismatch(
          w, bob.userId, bob.deviceId, Uint8List.fromList(List.filled(33, 9))));
      expect((await contact()).keyChanged, isTrue);
      await m.fetchInbox();
      expect((await alice.repo.message('a'))!.body, 'under K2');
      expect(await deferred(), 0);
    });

    test('rejecting a conflicting device keeps envelopes under a changed key '
        'that still waits', () async {
      inbox.add(await textFrom(bobK2, 'a', 'under K2'));
      await m.fetchInbox();
      await alice.repo.recordDeviceOwner(alice.db.db, bob2.deviceId, 'mallory');
      bobDevices = [device(bob2)];
      var c = (await m.refreshContact(bob.userId))!;
      expect(c.deviceConflict, isTrue);
      expect(c.keyChanged, isTrue);

      expect(await m.rejectKeyChange(bob.userId, seen: c), isTrue);
      c = await contact();
      expect(c.deviceConflict, isFalse);
      expect(c.keyChanged, isTrue);
      expect(await deferred(), 1, reason: 'K2 still waits for the user');

      expect(await m.confirmKeyChange(bob.userId, seen: c), isTrue);
      expect((await alice.repo.message('a'))!.body, 'under K2');
    });

    test('the server reporting the old device again after messages from a '
        'new phone keeps the question and the kept envelopes', () async {
      bobDevices = [device(bob2)];
      inbox.add(await textFrom(bob2, 'n1', 'new phone'));
      await m.fetchInbox();
      expect(await deferred(), 1);
      // The server reports D1 / K1 again.
      bobDevices = [device(bob)];
      var c = (await m.refreshContact(bob.userId))!;
      expect(c.keyChanged, isTrue);
      expect(c.deviceId, bob2.deviceId);
      expect(c.identityKey, bob2.keys.identityPublicKey);
      await m.fetchInbox();
      expect(await deferred(), 1, reason: 'not given up without the user');
      expect(await alice.repo.message('env-n1'), isNull);

      expect(await m.confirmKeyChange(bob.userId, seen: c), isTrue);
      expect((await alice.repo.message('n1'))!.body, 'new phone');
      c = await contact();
      expect(c.deviceId, bob2.deviceId);
      expect(c.needsConfirmation, isFalse);
    });

    test('an ordinary report after envelopes kept under a conflict keeps the '
        'conflict and its envelopes', () async {
      await alice.repo.recordDeviceOwner(alice.db.db, bob2.deviceId, 'mallory');
      bobDevices = [device(bob2)];
      var c = (await m.refreshContact(bob.userId))!;
      expect(c.deviceConflict, isTrue);
      inbox.add(await textFrom(bob2, 'n1', 'from the conflict device'));
      await m.fetchInbox();
      expect(await deferred(), 1);

      bobDevices = [device(bob)];
      c = (await m.refreshContact(bob.userId))!;
      expect(c.deviceConflict, isTrue);
      expect(c.conflictDeviceId, bob2.deviceId);
      await m.fetchInbox();
      expect(await deferred(), 1);

      expect(await m.rejectKeyChange(bob.userId, seen: c), isTrue);
      expect((await alice.repo.message('env-n1'))!.status,
          MessageStatus.undecryptable);
      expect((await contact()).needsConfirmation, isFalse);
    });

    test('a confirmation committed between the decision to keep an envelope '
        'and its transaction: the envelope opens in the same run', () async {
      bobDevices = [device(bob2)];
      final c = (await m.refreshContact(bob.userId))!;
      var once = true;
      m.incoming.beforeDefer = () async {
        if (!once) return;
        once = false;
        expect(await alice.repo.confirmKey(bob.userId, seen: c), isTrue);
      };
      inbox.add(await textFrom(bob2, 'n1', 'raced'));
      await m.fetchInbox();
      expect(once, isFalse);
      expect((await alice.repo.message('n1'))!.body, 'raced');
      expect(await deferred(), 0);
    });

    test('a rejection committed in between: the envelope is undecryptable in '
        'the same run', () async {
      bobDevices = [device(bob2)];
      final c = (await m.refreshContact(bob.userId))!;
      var once = true;
      m.incoming.beforeDefer = () async {
        if (!once) return;
        once = false;
        expect(await alice.repo.rejectKey(bob.userId, seen: c), isTrue);
      };
      inbox.add(await textFrom(bob2, 'n1', 'raced'));
      await m.fetchInbox();
      expect(once, isFalse);
      expect((await alice.repo.message('env-n1'))!.status,
          MessageStatus.undecryptable);
      expect(await deferred(), 0);
    });

    test('a sender cannot take the placeholder id of a future kept envelope '
        'in advance', () async {
      // Bob (trusted) sends a message whose id is what a placeholder id for
      // the next envelope would have been if derived from it.
      inbox.add(await textFrom(bob, 'deferred:env-n1', 'squatter'));
      await m.fetchInbox();
      expect((await alice.repo.message('deferred:env-n1'))!.body, 'squatter');
      bobDevices = [device(bob2)];
      inbox.add(await textFrom(bob2, 'n1', 'real'));
      await m.fetchInbox();
      expect(await deferred(), 1);
      final row = (await alice.db.db.query('deferred_envelopes')).single;
      expect(row['envelope_id'], 'env-n1');
      expect(row['message_id'], isNot('deferred:env-n1'));
      // Redelivered: still one.
      inbox.add(await textFrom(bob2, 'n1', 'real'));
      inbox.last['envelope_id'] = 'env-n1';
      await m.fetchInbox();
      expect(await deferred(), 1);

      expect(await m.confirmKeyChange(bob.userId, seen: await contact()),
          isTrue);
      expect((await alice.repo.message('n1'))!.body, 'real');
    });
  });

  test('a kept envelope from another device under the trusted key is asked '
      'about as a device, the contact keeps its device', () async {
    await alice.repo.write((w) async {
      await alice.repo.deferEnvelope(w,
          userId: bob.userId,
          deviceId: bob2.deviceId,
          key: bob.keys.identityPublicKey,
          env: {'envelope_id': 'same-key'},
          acceptedAt: DateTime.now());
      await alice.repo.holdKeptQuestion(w, bob.userId);
    });
    final c = await contact();
    expect(c.deviceId, bob.deviceId);
    expect(c.keyChanged, isFalse);
    expect(c.deviceConflict, isTrue);
    expect(c.conflictDeviceId, bob2.deviceId);
    expect(c.conflictOtherUser, isFalse);
    expect(c.conflictKind, Contact.conflictSameKey);
    // Its own text: the contact has a trusted key, just not this device.
    for (final s in [StringsEn(), StringsRu()]) {
      expect(keyBannerText(s, c), s.deviceSameKeyBanner(c.displayName));
      expect(keyBannerText(s, c),
          isNot(s.deviceUnverifiedBanner(c.displayName)));
    }
  });

  group('prekeys of kept envelopes', () {
    final later = DateTime.now().add(const Duration(days: 1));
    Future<List<int>> ids(String table) async => [
          for (final r in await alice.db.db.query(table, columns: ['id']))
            r['id'] as int,
        ];

    test('a fresh kept envelope cannot hold a prekey retired long ago; it is '
        'undecryptable when opened', () async {
      inbox.add(await textFrom(bobK2, 'a', 'under K2'));
      await m.fetchInbox();
      final kept = (await alice.db.db.query('deferred_envelopes')).single;
      final signed = kept['signed_prekey_id'] as int;
      // Retired long before the grace period and the maximum age.
      await alice.db.db.rawUpdate(
          'UPDATE signed_prekeys SET retired_at = ? WHERE id = ?', [
        DateTime.now().subtract(const Duration(days: 400)).millisecondsSinceEpoch,
        signed,
      ]);
      await alice.store.deleteRetiredKeys(
          DateTime.now().subtract(const Duration(days: 30)));
      expect(await ids('signed_prekeys'), isNot(contains(signed)));

      expect(await m.confirmKeyChange(bob.userId, seen: await contact()),
          isTrue);
      expect(await alice.repo.message('a'), isNull);
      expect((await alice.repo.message('env-a'))!.status,
          MessageStatus.undecryptable);
      expect(await deferred(), 0);
    });

    test('only prekeys named by a kept PreKey message are kept; after the '
        'maximum age it is undecryptable and they go', () async {
      inbox.add(await textFrom(bobK2, 'a', 'under K2'));
      await m.fetchInbox();
      final kept = (await alice.db.db.query('deferred_envelopes')).single;
      final signed = kept['signed_prekey_id'] as int;
      final kyber = kept['kyber_prekey_id'] as int;
      // Every prekey retired recently (a genuine kept envelope names one of
      // those), plus one more signed prekey that nothing names (there are
      // several Kyber prekeys already).
      final recently =
          DateTime.now().subtract(const Duration(days: 1)).millisecondsSinceEpoch;
      await alice.db.db.insert('signed_prekeys',
          {'id': 900001, 'record': Uint8List(8), 'retired_at': recently});
      await alice.db.db
          .rawUpdate('UPDATE signed_prekeys SET retired_at = ?', [recently]);
      await alice.db.db
          .rawUpdate('UPDATE kyber_prekeys SET retired_at = ?', [recently]);
      expect((await ids('kyber_prekeys')).length, greaterThan(1));

      await alice.store.deleteRetiredKeys(later);
      expect(await ids('signed_prekeys'), [signed]);
      expect(await ids('kyber_prekeys'), [kyber]);

      // Not opened within the maximum age (local time of receipt).
      await alice.db.db.rawUpdate(
          'UPDATE deferred_envelopes SET created_at = ?', [
        DateTime.now()
            .subtract(SignalStore.keptEnvelopeMaxAge)
            .subtract(const Duration(minutes: 1))
            .millisecondsSinceEpoch
      ]);
      await m.fetchInbox();
      expect(await deferred(), 0);
      expect((await alice.repo.message('env-a'))!.status,
          MessageStatus.undecryptable);
      await alice.store.deleteRetiredKeys(later);
      expect(await ids('signed_prekeys'), isEmpty);
      expect(await ids('kyber_prekeys'), isEmpty);
    });

    test('a kept envelope past the maximum age no longer holds prekeys even '
        'before it is given up', () async {
      inbox.add(await textFrom(bobK2, 'a', 'under K2'));
      await m.fetchInbox();
      // Retired recently: only the envelope's age lets it go.
      await alice.db.db.rawUpdate('UPDATE signed_prekeys SET retired_at = ?', [
        DateTime.now().subtract(const Duration(days: 1)).millisecondsSinceEpoch
      ]);
      await alice.store.deleteRetiredKeys(later,
          now: DateTime.now().add(SignalStore.keptEnvelopeMaxAge * 2));
      expect(await ids('signed_prekeys'), isEmpty);
    });
  });

  group('the UI contact (from the conversation query)', () {
    Future<Contact> uiContact() async => (await alice.repo.chat(bobConv))!.contact!;

    test('carries the whole trust state', () async {
      bobDevices = [device(bob2)];
      await m.refreshContact(bob.userId);
      expect((await uiContact()).sameTrustState(await contact()), isTrue);
      expect(await m.rejectKeyChange(bob.userId, seen: await uiContact()),
          isTrue);
      final ui = await uiContact();
      expect(ui.keyRejected, isTrue);
      expect(ui.needsConfirmation, isTrue);
      expect(ui.shownKey, bob2.keys.identityPublicKey);
      expect(ui.sameTrustState(await contact()), isTrue);
      expect(keyBannerText(StringsEn(), ui), StringsEn().keyRejectedBanner('Bob'));
    });

    test('a key change confirmed with the contact the chat shows', () async {
      bobDevices = [device(bob2)];
      await m.refreshContact(bob.userId);
      expect(await m.confirmKeyChange(bob.userId, seen: await uiContact()),
          isTrue);
      expect((await contact()).verifiedKey, bob2.keys.identityPublicKey);
    });

    test('a rejected key verified with the contact the chat shows', () async {
      bobDevices = [device(bob2)];
      await m.refreshContact(bob.userId);
      expect(await m.rejectKeyChange(bob.userId, seen: await uiContact()),
          isTrue);
      final ui = await uiContact();
      final scanned = SafetyCode.encode(_numberFor(bob2, alice).scannable);
      expect(await m.verifyScanned(ui, scanned), ScanResult.verified);
      final c = await contact();
      expect(c.verifiedKey, bob2.keys.identityPublicKey);
      expect(c.isVerified, isTrue);
      expect(c.keyRejected, isFalse);
    });

    test('a rejected conflict with a key change still pending: confirm, '
        'reject and verify work with the contact the chat shows', () async {
      inbox.add(await textFrom(bobK2, 'a', 'under K2'));
      await m.fetchInbox();
      await alice.repo.recordDeviceOwner(alice.db.db, bob2.deviceId, 'mallory');
      bobDevices = [device(bob2)];
      await m.refreshContact(bob.userId);
      expect(await m.rejectKeyChange(bob.userId, seen: await uiContact()),
          isTrue);
      var ui = await uiContact();
      expect(ui.keyChanged, isTrue);
      expect(ui.rejectedHeld, isTrue);
      expect(ui.sameTrustState(await contact()), isTrue);
      expect(ui.shownKey, bobK2.keys.identityPublicKey);

      // Marking it verified (the safety-number screen) works on this state.
      expect(await m.verifyContact(bob.userId, seen: ui), isTrue);
      expect((await alice.repo.message('a'))!.body, 'under K2');
      final c = await contact();
      expect(c.verifiedKey, bobK2.keys.identityPublicKey);
      expect(c.isVerified, isTrue);

      // And "Don't trust" on a new change, from the chat's contact.
      bobDevices = [device(bob)];
      await alice.repo.write((w) => alice.repo.markKeyMismatch(
          w, bob.userId, bob.deviceId, bob.keys.identityPublicKey));
      ui = await uiContact();
      expect(ui.keyChanged, isTrue);
      expect(await m.rejectKeyChange(bob.userId, seen: ui), isTrue);
    });
  });

  group('safety numbers', () {
    test('the same digits on both phones; codes match only for the same keys',
        () async {
      final c = await contact();
      final mine = m.safetyNumber(c)!;
      expect(mine.digits, hasLength(60));
      expect(SafetyCode.groups(mine.digits), hasLength(12));
      // What Bob's phone computes for Alice.
      final theirs = _numberFor(bob, alice);
      expect(theirs.digits, mine.digits);
      expect(Messenger.compareSafetyNumber(mine, theirs.scannable), isTrue);
      expect(SafetyCode.decode(SafetyCode.encode(mine.scannable)),
          mine.scannable);
      expect(SafetyCode.decode('msgr:invite'), isNull);
    });

    test('a scanned match confirms exactly the key shown and marks it '
        'verified', () async {
      bobDevices = [device(bob2)];
      final seen = (await m.refreshContact(bob.userId))!;
      expect(seen.keyChanged, isTrue);
      expect(seen.shownKey, bob2.keys.identityPublicKey,
          reason: 'the pending key is shown');
      final scanned = SafetyCode.encode(_numberFor(bob2, alice).scannable);

      expect(await m.verifyScanned(seen, scanned), ScanResult.verified);
      final c = await contact();
      expect(c.verifiedKey, bob2.keys.identityPublicKey);
      expect(c.deviceId, bob2.deviceId);
      expect(c.keyChanged, isFalse);
      expect(c.isVerified, isTrue);
    });

    test('a scanned mismatch changes nothing', () async {
      bobDevices = [device(bob2)];
      final seen = (await m.refreshContact(bob.userId))!;
      // The code on the screen of someone holding another key.
      final scanned = SafetyCode.encode(_numberFor(bobK2, alice).scannable);
      expect(await m.verifyScanned(seen, scanned), ScanResult.mismatch);
      expect(await m.verifyScanned(seen, 'not a code'), ScanResult.badCode);
      expect(await m.verifyScanned(seen, 'msgr-sn:AAAA'), ScanResult.badCode);
      final c = await contact();
      expect(c.sameTrustState(seen), isTrue);
      expect(c.isVerified, isFalse);
    });

    test('a stale screen confirms nothing', () async {
      bobDevices = [device(bob2)];
      final seen = (await m.refreshContact(bob.userId))!;
      final scanned = SafetyCode.encode(_numberFor(bob2, alice).scannable);
      // The server reports yet another key while the screen is open.
      bobDevices = [device(bobK2)];
      await m.refreshContact(bob.userId);
      expect(await m.verifyScanned(seen, scanned), ScanResult.changed);
      expect(await m.verifyContact(bob.userId, seen: seen), isFalse);
      final c = await contact();
      expect(c.verifiedKey, bob.keys.identityPublicKey);
      expect(c.identityKey, bobK2.keys.identityPublicKey);
      expect(c.isVerified, isFalse);
    });

    test('"verified" is cleared whenever the trusted key changes', () async {
      Future<void> markVerified() async {
        expect(await m.verifyContact(bob.userId, seen: await contact()), isTrue);
        expect((await contact()).isVerified, isTrue);
      }

      // Verifying the trusted key with nothing pending.
      await markVerified();
      // A pending key change keeps the mark (the banner says so) ...
      bobDevices = [device(bob2)];
      final changed = (await m.refreshContact(bob.userId))!;
      expect(changed.isVerified, isTrue);
      expect(keyBannerText(StringsEn(), changed),
          StringsEn().verifiedKeyChangedBanner('Bob'));
      expect(keyBannerText(StringsRu(), changed),
          StringsRu().verifiedKeyChangedBanner('Bob'));
      // ... confirming it without comparing clears it.
      expect(await m.confirmKeyChange(bob.userId, seen: changed), isTrue);
      expect((await contact()).isVerified, isFalse);

      // Moving a conflicting device (recorded for mallory).
      await markVerified();
      await alice.repo.recordDeviceOwner(alice.db.db, carol.deviceId, 'mallory');
      bobDevices = [device(carol)];
      final conflict = (await m.refreshContact(bob.userId))!;
      expect(conflict.deviceConflict, isTrue);
      expect(conflict.isVerified, isTrue);
      expect(await m.confirmKeyChange(bob.userId, seen: conflict), isTrue);
      expect((await contact()).verifiedKey, carol.keys.identityPublicKey);
      expect((await contact()).isVerified, isFalse);

      // Any direct change of the column (the database trigger).
      await markVerified();
      await alice.db.db.update(
          'contacts', {'verified_key': Uint8List.fromList(List.filled(33, 7))},
          where: 'user_id = ?', whereArgs: [bob.userId]);
      expect((await contact()).isVerified, isFalse);
      // Other updates keep it.
      await alice.db.db.update('contacts',
          {'verified_at': 1, 'display_name': 'Robert'},
          where: 'user_id = ?', whereArgs: [bob.userId]);
      expect((await contact()).isVerified, isTrue);
    });
  });

  group('"Don\'t trust"', () {
    late Contact rejected;

    setUp(() async {
      bobDevices = [device(bob2)];
      bobClaim = bob2;
      final c = (await m.refreshContact(bob.userId))!;
      expect(c.keyChanged, isTrue);
      expect(await m.rejectKeyChange(bob.userId, seen: c), isTrue);
      rejected = await contact();
    });

    test('the server reporting the rejected key again asks nothing',
        () async {
      expect(rejected.keyRejected, isTrue);
      expect(rejected.keyChanged, isFalse);
      final again = (await m.refreshContact(bob.userId))!;
      expect(again.sameTrustState(rejected), isTrue);
      expect(again.keyChanged, isFalse);
      // A message under it is not kept for a decision and asks nothing.
      inbox.add(await textFrom(bob2, 'r1', 'rejected key'));
      await m.fetchInbox();
      expect((await alice.repo.message('env-r1'))!.status,
          MessageStatus.undecryptable);
      expect(await deferred(), 0);
      expect((await contact()).sameTrustState(rejected), isTrue);
      // Sending stays held.
      final id = await m.sendText(bob.userId, 'x');
      await m.flushOutbox();
      expect((await alice.repo.message(id))!.status, MessageStatus.blocked);
      expect(sent, isEmpty);
    });

    test('a third key asks again', () async {
      bobDevices = [device(bobK2)];
      final c = (await m.refreshContact(bob.userId))!;
      expect(c.keyRejected, isFalse);
      expect(c.keyChanged, isTrue);
      expect(c.identityKey, bobK2.keys.identityPublicKey);
    });

    test('the trusted key back: normal, held messages go out', () async {
      final id = await m.sendText(bob.userId, 'held');
      expect((await alice.repo.message(id))!.status, MessageStatus.blocked);
      bobDevices = [device(bob)];
      bobClaim = bob;
      final c = (await m.refreshContact(bob.userId))!;
      expect(c.needsConfirmation, isFalse);
      // Held messages are queued by the background trust work; the outbox
      // run then sends them.
      await m.trustWorkDone;
      await m.flushOutbox();
      expect((await alice.repo.message(id))!.status, MessageStatus.sent);
      final plain = jsonDecode(await bob.decryptFrom(alice,
          base64Decode(_ciphertext(sent.single)!))) as Map<String, dynamic>;
      expect(plain['body'], 'held');
    });

    test('the rejected key can still be verified later', () async {
      final scanned = SafetyCode.encode(_numberFor(bob2, alice).scannable);
      expect(rejected.shownKey, bob2.keys.identityPublicKey);
      expect(await m.verifyScanned(rejected, scanned), ScanResult.verified);
      final c = await contact();
      expect(c.keyRejected, isFalse);
      expect(c.deviceId, bob2.deviceId);
      expect(c.verifiedKey, bob2.keys.identityPublicKey);
      expect(c.isVerified, isTrue);
    });
  });

  group('device conflict texts (S2)', () {
    test('a device recorded for another person', () async {
      await alice.repo.recordDeviceOwner(alice.db.db, bob2.deviceId, 'mallory');
      bobDevices = [device(bob2)];
      final c = (await m.refreshContact(bob.userId))!;
      expect(c.deviceConflict, isTrue);
      expect(c.conflictOtherUser, isTrue);
      expect(keyBannerText(StringsEn(), c), StringsEn().deviceConflictBanner('Bob'));

      // "Don't trust device": the previous device stays, and the same
      // report later asks nothing.
      expect(await m.rejectKeyChange(bob.userId, seen: c), isTrue);
      final after = await contact();
      expect(after.deviceConflict, isFalse);
      expect(after.deviceId, bob.deviceId);
      expect(after.keyRejected, isTrue);
      expect((await m.refreshContact(bob.userId))!.deviceConflict, isFalse);
    });

    test('a new unverified device of a contact without a trusted key',
        () async {
      // Carol was first seen with a device recorded for someone else: no
      // trusted key yet.
      await alice.repo.recordDeviceOwner(alice.db.db, 'dev-x', 'mallory');
      await alice.repo.upsertContact({
        'user_id': carol.userId,
        'display_name': 'Carol',
        'devices': [
          {'device_id': 'dev-x', 'identity_key': base64Encode(List.filled(33, 4))}
        ],
      });
      var c = (await alice.repo.contact(carol.userId))!;
      expect(c.verifiedKey, isNull);
      expect(c.conflictOtherUser, isTrue);
      // Then the server reports another device for her.
      await alice.repo.upsertContact({
        'user_id': carol.userId,
        'display_name': 'Carol',
        'devices': [device(carol)],
      });
      c = (await alice.repo.contact(carol.userId))!;
      expect(c.deviceConflict, isTrue);
      expect(c.conflictOtherUser, isFalse);
      expect(c.verifiedKey, isNull, reason: 'not trusted on first use');
      expect(keyBannerText(StringsEn(), c),
          StringsEn().deviceUnverifiedBanner('Carol'));
      expect(keyBannerText(StringsRu(), c),
          StringsRu().deviceUnverifiedBanner('Carol'));
      expect(StringsEn().deviceUnverifiedBanner('Carol'),
          isNot(StringsEn().deviceConflictBanner('Carol')));

      // Meanwhile recorded for someone else (a group sync): confirming the
      // milder "one more device" text confirms nothing.
      await alice.repo.recordDeviceOwner(alice.db.db, carol.deviceId, 'mallory');
      expect(await alice.repo.confirmKey(carol.userId, seen: c), isFalse);
      final now = (await alice.repo.contact(carol.userId))!;
      expect(now.conflictOtherUser, isTrue);
      expect(now.verifiedKey, isNull);
      expect(keyBannerText(StringsEn(), now),
          StringsEn().deviceConflictBanner('Carol'));
      await alice.db.db.delete('device_owners',
          where: 'device_id = ?', whereArgs: [carol.deviceId]);
      c = now;

      // Rejected, a further device is still not trusted on first use.
      expect(await alice.repo.rejectKey(carol.userId, seen: c), isTrue);
      await alice.repo.upsertContact({
        'user_id': carol.userId,
        'display_name': 'Carol',
        'devices': [
          {'device_id': 'dev-y', 'identity_key': base64Encode(List.filled(33, 5))}
        ],
      });
      c = (await alice.repo.contact(carol.userId))!;
      expect(c.verifiedKey, isNull);
      expect(c.deviceConflict, isTrue);
      expect(c.conflictDeviceId, 'dev-y');
    });
  });

  group('a stored session on a key other than the trusted one (Ф-29 guard)',
      () {
    /// Puts a session under K2 for D1 into the store while the user trusts
    /// K1 (as a database from before Ф-18 may hold it); the contact row
    /// shows no warning.
    Future<void> sessionOnK2() async {
      await alice.db.db.update(
          'contacts', {'verified_key': bobK2.keys.identityPublicKey},
          where: 'user_id = ?', whereArgs: [bob.userId]);
      await alice.decryptFrom(bobK2, await bobK2.encryptFor(alice, 'x'));
      await alice.db.db.update(
          'contacts',
          {
            'verified_key': bob.keys.identityPublicKey,
            'identity_key': bob.keys.identityPublicKey,
          },
          where: 'user_id = ?',
          whereArgs: [bob.userId]);
      expect(await alice.store.hasSession(bob.deviceId), isTrue);
      expect((await contact()).keyChanged, isFalse);
    }

    test('a read receipt is not encrypted for the stored key', () async {
      await sessionOnK2();
      await alice.repo.write((w) => alice.repo.insertIncoming(
          w,
          ChatMessage(
            id: 'in-1',
            conversationId: bobConv,
            senderUserId: bob.userId,
            outgoing: false,
            body: 'hi',
            sentAt: DateTime.now(),
            status: MessageStatus.received,
          )));
      await m.markRead(bob.userId);
      await m.flushOutbox();
      expect(sent, isEmpty);
      expect(await alice.repo.outbox(), isEmpty);
      expect((await alice.repo.message('in-1'))!.readAt, isNotNull,
          reason: 'read locally');
      final c = await contact();
      expect(c.keyChanged, isTrue);
      expect(c.identityKey, bobK2.keys.identityPublicKey);
    });

    test('a group invite and the sender key skip the contact; other members '
        'get the sender key', () async {
      await sessionOnK2();
      await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
            'group_id': 'grp-1',
            'version': 1,
            'owner_id': alice.userId,
            'closed': false,
            'my_role': 'owner',
            'my_joined_version': 0,
            'members': [
              {
                'user_id': alice.userId,
                'display_name': 'Alice',
                'role': 'owner',
                'devices': [device(alice)],
              },
              {
                'user_id': bob.userId,
                'display_name': 'Bob',
                'role': 'member',
                'devices': [device(bob)],
              },
              {
                'user_id': carol.userId,
                'display_name': 'Carol',
                'role': 'member',
                'devices': [device(carol)],
              },
            ],
          }, name: 'G'));

      await expectLater(m.inviteToGroup('grp-1', bob.userId),
          throwsA(isA<SendBlocked>()));
      expect((await contact()).keyChanged, isTrue);

      // Back to "no warning" in the row: the stored session still decides.
      await alice.db.db.update(
          'contacts', {'identity_key': bob.keys.identityPublicKey},
          where: 'user_id = ?', whereArgs: [bob.userId]);
      await m.groups.ensureSenderKeyDistributed('grp-1');
      final outbox = await alice.repo.outbox();
      expect(outbox.map((e) => e.peer), [carol.userId]);
      final skdmSent = await alice.db.db.query('group_skdm_sent');
      expect(skdmSent.map((r) => r['recipient_user_id']), [carol.userId]);
      expect((await contact()).keyChanged, isTrue);
    });

    test('left over from a crash (old K1 stored, K2 trusted): '
        '"Don\'t trust" drops K1 and its session, the next message uses a '
        'fresh K2 bundle', () async {
      // An old session under K1, then K2 confirmed but the crash left K1
      // and its session in the store.
      inbox.add(await textFrom(bob, 'old', 'old session'));
      await m.fetchInbox();
      expect(await alice.store.hasSession(bob.deviceId), isTrue);
      await alice.db.db.update(
          'contacts',
          {
            'identity_key': bobK2.keys.identityPublicKey,
            'verified_key': bobK2.keys.identityPublicKey,
          },
          where: 'user_id = ?',
          whereArgs: [bob.userId]);
      await alice.db.db.update(
          'contact_devices', {'identity_key': bobK2.keys.identityPublicKey},
          where: 'user_id = ?', whereArgs: [bob.userId]);
      bobDevices = [device(bobK2)];
      bobClaim = bobK2;

      // Sending finds the stale K1 session: held, "key changed" with K1.
      final id = await m.sendText(bob.userId, 'to K2');
      expect((await alice.repo.message(id))!.status, MessageStatus.blocked);
      final c = await contact();
      expect(c.keyChanged, isTrue);
      expect(c.identityKey, bob.keys.identityPublicKey);

      expect(await m.rejectKeyChange(bob.userId, seen: c), isTrue);
      // K1 and its session are gone: the held message already started a
      // new session from a K2 bundle.
      expect(await alice.repo.storedIdentityKey(alice.db.db, bob.deviceId),
          bobK2.keys.identityPublicKey);
      final after = await contact();
      expect(after.needsConfirmation, isFalse,
          reason: 'the server reports the trusted K2');
      await m.flushOutbox();
      expect((await alice.repo.message(id))!.status, MessageStatus.sent);
      final plain = jsonDecode(await bobK2.decryptFrom(alice,
          base64Decode(_ciphertext(sent.single)!))) as Map<String, dynamic>;
      expect(plain['body'], 'to K2');
      expect(await alice.repo.storedIdentityKey(alice.db.db, bob.deviceId),
          bobK2.keys.identityPublicKey);
    });
  });
}

/// The safety number [self]'s phone computes for [peer].
SafetyNumber _numberFor(Party self, Party peer) => Messenger(
      api: ApiClient(baseUrl: 'https://x.test', onTokens: (_) async {}),
      repo: self.repo,
      store: self.store,
      userId: self.userId,
      deviceId: self.deviceId,
    ).safetyNumber(Contact(
      userId: peer.userId,
      displayName: '',
      deviceId: peer.deviceId,
      identityKey: peer.keys.identityPublicKey,
      verifiedKey: peer.keys.identityPublicKey,
    ))!;

/// The ciphertext of a `POST /v1/envelopes` body (one device copy).
String? _ciphertext(Map<String, dynamic> body) =>
    ((body['messages'] as List).first as Map)['ciphertext'] as String?;
