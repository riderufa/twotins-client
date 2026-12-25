import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/messenger.dart';

import 'support/signal_party.dart';

/// A contact replaced their phone while this device was offline (Б-18): the
/// server queued a `key_change` entry. The client re-reads the contact, pauses
/// sending with the key warning, and ACKs only after that.
void main() {
  late Directory tmp;
  late Party alice; // the contact who replaced the phone
  late Party alicePhone2; // alice's new device (new identity key)
  late Party bob; // this device

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('key_change_test');
    alice = Party('alice', 'dev-alice', tmp.path);
    alicePhone2 = Party('alice', 'dev-alice-2', '${tmp.path}/2');
    await Directory('${tmp.path}/2').create();
    bob = Party('bob', 'dev-bob', tmp.path);
    await alice.init();
    await alicePhone2.init();
    await bob.init();
    await bob.addContact(alice);
  });

  tearDown(() async {
    await alice.close();
    await alicePhone2.close();
    await bob.close();
    await tmp.delete(recursive: true);
  });

  Map<String, dynamic> newDevice() => {
        'device_id': alicePhone2.deviceId,
        'identity_key': base64Encode(alicePhone2.keys.identityPublicKey),
        'created_at': DateTime.now().toUtc().toIso8601String(),
      };

  Map<String, dynamic> keyChangeEntry() => {
        'envelope_id': 'env-kc-1',
        'kind': 'key_change',
        'message_id': 'kc-1',
        'sender_user_id': alice.userId,
        'sender_device_id': alicePhone2.deviceId,
        'version': 0,
        'ciphertext': '',
        'accepted_at': DateTime.now().toUtc().toIso8601String(),
        'key_change': {
          'user_id': alice.userId,
          'devices': [newDevice()],
        },
      };

  /// A fake server: the inbox holds [entries] until ACKed; the first
  /// [lostAcks] ACKs are applied by nobody (the response is lost).
  ({ApiClient api, List<String> acked, List<String> contactReads}) server(
      List<Map<String, dynamic>> entries,
      {int lostAcks = 0}) {
    final acked = <String>[];
    final contactReads = <String>[];
    var toLose = lostAcks;
    final api = ApiClient(
      baseUrl: 'https://api.example.test',
      onTokens: (_) async {},
      httpClient: MockClient((req) async {
        if (req.method == 'GET' && req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.method == 'GET' && req.url.path == '/v1/inbox') {
          final pending =
              entries.where((e) => !acked.contains(e['envelope_id'])).toList();
          return http.Response(
              jsonEncode(
                  {'envelopes': pending, 'next_cursor': 's1', 'has_more': false}),
              200);
        }
        if (req.method == 'POST' && req.url.path == '/v1/inbox/ack') {
          if (toLose > 0) {
            toLose--;
            throw const SocketException('connection reset');
          }
          final ids = (jsonDecode(req.body)['envelope_ids'] as List).cast<String>();
          acked.addAll(ids);
          return http.Response(jsonEncode({'acked': ids.length}), 200);
        }
        if (req.method == 'GET' && req.url.path == '/v1/contacts/alice') {
          contactReads.add('alice');
          return http.Response(
              jsonEncode({
                'user_id': 'alice',
                'display_name': 'alice',
                'devices': [newDevice()],
                'since': DateTime.now().toUtc().toIso8601String(),
              }),
              200);
        }
        return http.Response('{"error":{"code":"not_found","message":""}}', 404);
      }),
    )..restore(SessionTokens(
        accessToken: 'tok',
        accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
        refreshToken: 'ref',
        refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
        userId: 'bob',
        deviceId: 'dev-bob',
      ));
    return (api: api, acked: acked, contactReads: contactReads);
  }

  Messenger messenger(ApiClient api) {
    final m = Messenger(
      api: api,
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(m.dispose);
    return m;
  }

  test('key_change pauses sending, shows the warning and is ACKed', () async {
    final s = server([keyChangeEntry()]);
    final m = messenger(s.api);

    expect((await bob.repo.contact('alice'))!.keyChanged, isFalse);
    expect(await m.fetchInbox(), 0);

    final c = (await bob.repo.contact('alice'))!;
    expect(c.keyChanged, isTrue, reason: 'warning shown');
    expect(c.deviceId, alicePhone2.deviceId);
    expect(s.contactReads, ['alice']);
    expect(s.acked, ['env-kc-1']);
    // Not parked as an unknown kind and not a chat message.
    expect(await bob.db.db.query('pending_envelopes'), isEmpty);
    expect(await bob.db.db.query('messages'), isEmpty);

    // Sending is paused until the user confirms the new key.
    final id = await m.sendText('alice', 'hi');
    final held = await bob.repo.blocked(Conversation.directId('alice'));
    expect(held.map((e) => e.id), [id]);
    expect(held.single.status, MessageStatus.blocked);
  });

  test('a repeat after a lost ACK does not warn again', () async {
    final s = server([keyChangeEntry()], lostAcks: 1);
    final m = messenger(s.api);

    // The ACK is lost: the fetch fails after the contact was updated.
    await expectLater(m.fetchInbox(), throwsA(isA<NetworkException>()));
    expect((await bob.repo.contact('alice'))!.keyChanged, isTrue);
    expect(s.acked, isEmpty);

    // The user accepts the new key before the entry comes again.
    await m.confirmKeyChange('alice',
        seen: (await bob.repo.contact('alice'))!);
    expect((await bob.repo.contact('alice'))!.keyChanged, isFalse);

    // The same entry is delivered again: no second warning, now ACKed.
    expect(await m.fetchInbox(), 0);
    expect((await bob.repo.contact('alice'))!.keyChanged, isFalse);
    expect(s.acked, ['env-kc-1']);
    expect(s.contactReads, ['alice', 'alice']);
  });
}
