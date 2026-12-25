import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:uuid/uuid.dart';

import 'support/signal_party.dart';

const _nilUuid = '00000000-0000-0000-0000-000000000000';

void main() {
  late Directory tmp;
  late Party alice, bob, carol;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('peer_account_deleted_test');
    alice = Party('alice', 'dev-alice', tmp.path);
    bob = Party('bob', 'dev-bob', tmp.path);
    carol = Party('carol', 'dev-carol', tmp.path);
    await alice.init();
    await bob.init();
    await carol.init();
    await alice.addContact(bob);
    await alice.addContact(carol);
    await bob.addContact(alice);
  });

  tearDown(() async {
    await alice.close();
    await bob.close();
    await carol.close();
    await tmp.delete(recursive: true);
  });

  ApiClient apiFor(
      Party p, Future<http.Response> Function(http.Request) handler) {
    final api = ApiClient(
      baseUrl: 'http://test',
      onTokens: (_) async {},
      httpClient: MockClient(handler),
    );
    api.restore(SessionTokens(
      accessToken: 'a',
      accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
      refreshToken: 'r',
      refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
      userId: p.userId,
      deviceId: p.deviceId,
    ));
    return api;
  }

  Map<String, dynamic> accountDeletedEnvelope(
    String userId, {
    String? envelopeId,
    String senderDeviceId = _nilUuid,
  }) =>
      {
        'envelope_id': envelopeId ?? const Uuid().v4(),
        'kind': 'account_deleted',
        'sender_user_id': userId,
        'sender_device_id': senderDeviceId,
        'version': 0,
        'ciphertext': '',
        'accepted_at': DateTime.now().toUtc().toIso8601String(),
        'account_deleted': {'user_id': userId},
      };

  test('account_deleted marks contact deleted, fails queued outbox messages, '
      'keeps history, handles nil sender_device_id, and ACKs', () async {
    final acked = <String>[];
    final inbox = <Map<String, dynamic>>[];

    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/keys/claim') {
          return http.Response(jsonEncode(bob.claimResponse()), 200);
        }
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          return http.Response(
              jsonEncode({'envelopes': inbox, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
          final ids =
              ((jsonDecode(req.body) as Map)['envelope_ids'] as List).cast<String>();
          acked.addAll(ids);
          inbox.removeWhere((e) => ids.contains(e['envelope_id']));
          return http.Response(jsonEncode({'acked': ids.length}), 200);
        }
        return http.Response('{}', 404);
      }),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mA.dispose);

    // Seed an already-sent history message and a queued pending message.
    final convId = Conversation.directId(bob.userId);
    await alice.repo.storeOutgoing(ChatMessage(
      id: 'm-sent',
      conversationId: convId,
      outgoing: true,
      body: 'earlier message',
      sentAt: DateTime.now(),
      status: MessageStatus.sent,
    ));
    final pendingId = await mA.sendText(bob.userId, 'waiting in outbox');
    expect(await alice.repo.outbox(), isNotEmpty);

    // Deliver account_deleted with nil sender_device_id.
    final envId = const Uuid().v4();
    inbox.add(accountDeletedEnvelope(bob.userId, envelopeId: envId));
    expect(await mA.fetchInbox(), 0);
    expect(acked, [envId]);

    // Contact is marked deleted; history stays; outbox cleared & pending failed.
    final c = (await alice.repo.contact(bob.userId))!;
    expect(c.isDeleted, isTrue);
    expect(c.needsConfirmation, isFalse);
    expect(await alice.repo.outbox(), isEmpty);
    expect((await alice.repo.message('m-sent'))!.status, MessageStatus.sent);
    expect((await alice.repo.message(pendingId))!.status, MessageStatus.failed);
    // Not parked in pending_envelopes.
    expect(await alice.db.db.query('pending_envelopes'), isEmpty);

    // Sending to a deleted contact is blocked.
    await expectLater(
      mA.sendText(bob.userId, 'after deletion'),
      throwsA(isA<SendBlocked>()
          .having((e) => e.reason, 'reason', 'account_deleted')),
    );

    // Duplicate account_deleted is idempotent and ACKed.
    final envId2 = const Uuid().v4();
    inbox.add(accountDeletedEnvelope(bob.userId, envelopeId: envId2));
    expect(await mA.fetchInbox(), 0);
    expect(acked, [envId, envId2]);
    expect((await alice.repo.contact(bob.userId))!.isDeleted, isTrue);
  });

  test('account_deleted for an unknown user_id is simply ACKed', () async {
    final acked = <String>[];
    final envId = const Uuid().v4();
    final inbox = [accountDeletedEnvelope('stranger-id', envelopeId: envId)];

    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          return http.Response(
              jsonEncode({'envelopes': inbox, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
          final ids =
              ((jsonDecode(req.body) as Map)['envelope_ids'] as List).cast<String>();
          acked.addAll(ids);
          inbox.clear();
          return http.Response(jsonEncode({'acked': ids.length}), 200);
        }
        return http.Response('{}', 404);
      }),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mA.dispose);

    expect(await mA.fetchInbox(), 0);
    expect(acked, [envId]);
    expect(await alice.repo.contact('stranger-id'), isNull);
  });

  test('stale syncContacts, key_change, and late direct messages do not '
      'resurrect a deleted contact', () async {
    final envId = const Uuid().v4();
    final keyChangeEnvId = const Uuid().v4();
    final lateDirectId = const Uuid().v4();
    final inbox = <Map<String, dynamic>>[
      accountDeletedEnvelope(bob.userId, envelopeId: envId),
    ];

    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          return http.Response(
              jsonEncode({'envelopes': inbox, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
          final ids =
              ((jsonDecode(req.body) as Map)['envelope_ids'] as List).cast<String>();
          inbox.removeWhere((e) => ids.contains(e['envelope_id']));
          return http.Response(jsonEncode({'acked': ids.length}), 200);
        }
        if (req.url.path == '/v1/contacts') {
          return http.Response(
              jsonEncode({
                'contacts': [
                  {
                    'user_id': bob.userId,
                    'display_name': 'Bob',
                    'since': '2026-12-01T00:00:00Z',
                    'devices': [
                      {
                        'device_id': bob.deviceId,
                        'identity_key': base64Encode(bob.keys.identityPublicKey),
                        'created_at': '2026-12-01T00:00:00Z',
                      },
                    ],
                  },
                ],
              }),
              200);
        }
        if (req.url.path == '/v1/contacts/${bob.userId}') {
          return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'display_name': 'Bob',
                'since': '2026-12-01T00:00:00Z',
                'devices': [
                  {
                    'device_id': 'dev-bob-new',
                    'identity_key': base64Encode(carol.keys.identityPublicKey),
                    'created_at': '2026-12-02T00:00:00Z',
                  },
                ],
              }),
              200);
        }
        return http.Response('{}', 404);
      }),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mA.dispose);

    await mA.fetchInbox();
    expect((await alice.repo.contact(bob.userId))!.isDeleted, isTrue);

    // Stale syncContacts returns Bob as active.
    await mA.syncContacts();
    expect((await alice.repo.contact(bob.userId))!.isDeleted, isTrue);
    expect((await alice.repo.contact(bob.userId))!.needsConfirmation, isFalse);

    // Stale key_change + late direct envelope.
    inbox.addAll([
      {
        'envelope_id': keyChangeEnvId,
        'kind': 'key_change',
        'sender_user_id': bob.userId,
        'sender_device_id': 'dev-bob-new',
        'version': 0,
        'ciphertext': '',
        'accepted_at': DateTime.now().toUtc().toIso8601String(),
        'key_change': {'user_id': bob.userId, 'devices': []},
      },
      {
        'envelope_id': lateDirectId,
        'kind': 'direct',
        'sender_user_id': bob.userId,
        'sender_device_id': bob.deviceId,
        'version': 2,
        'ciphertext': base64Encode([1, 2, 3]),
        'accepted_at': DateTime.now().toUtc().toIso8601String(),
      },
    ]);
    await mA.fetchInbox();
    final c = (await alice.repo.contact(bob.userId))!;
    expect(c.isDeleted, isTrue);
    expect(c.deviceId, isNull);
    expect(c.needsConfirmation, isFalse);
  });

  test('not_a_contact when sending before account_deleted arrives marks '
      'message failed without retrying', () async {
    var envelopePosts = 0;
    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/keys/claim') {
          return http.Response(jsonEncode(bob.claimResponse()), 200);
        }
        if (req.url.path == '/v1/envelopes') {
          envelopePosts++;
          return http.Response(
              jsonEncode({
                'error': {'code': 'not_a_contact', 'message': 'not a contact'},
              }),
              403);
        }
        return http.Response('{}', 404);
      }),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mA.dispose);

    final id = await mA.sendText(bob.userId, 'hello?');
    await mA.flushOutbox();
    expect(envelopePosts, 1);
    expect((await alice.repo.message(id))!.status, MessageStatus.failed);
    expect(await alice.repo.outbox(), isEmpty);
    expect(mA.outbox.retryScheduled, isFalse);
  });

  group('group events from deleted owner', () {
    Map<String, dynamic> memberJson(Party p, String name, String role,
            {int joined = 0}) =>
        {
          'user_id': p.userId,
          'display_name': name,
          'role': role,
          'joined_version': joined,
          'devices': [
            {
              'device_id': p.deviceId,
              'identity_key': base64Encode(p.keys.identityPublicKey),
              'created_at': '2026-12-01T00:00:00Z',
            },
          ],
        };

    test('consecutive transfer_owner (v+1) and leave (v+2) transfer ownership '
        'to this user and remove deleted owner', () async {
      const gid = 'grp-transfer';
      await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
            'group_id': gid,
            'version': 2,
            'owner_id': bob.userId,
            'closed': false,
            'my_role': 'member',
            'my_joined_version': 1,
            'members': [
              memberJson(bob, 'Bob', 'owner', joined: 0),
              memberJson(alice, 'Alice', 'member', joined: 1),
              memberJson(carol, 'Carol', 'member', joined: 2),
            ],
          }, name: 'Friends'));

      final nowIso = DateTime.now().toUtc().toIso8601String();
      final inbox = <Map<String, dynamic>>[
        {
          'envelope_id': const Uuid().v4(),
          'kind': 'group_event',
          'group_id': gid,
          'group_version': 3,
          'sender_user_id': bob.userId,
          'sender_device_id': _nilUuid,
          'version': 0,
          'ciphertext': '',
          'accepted_at': nowIso,
          'event': {
            'kind': 'transfer_owner',
            'actor_user_id': bob.userId,
            'target_user_id': alice.userId,
          },
        },
        {
          'envelope_id': const Uuid().v4(),
          'kind': 'group_event',
          'group_id': gid,
          'group_version': 4,
          'sender_user_id': bob.userId,
          'sender_device_id': _nilUuid,
          'version': 0,
          'ciphertext': '',
          'accepted_at': nowIso,
          'event': {
            'kind': 'leave',
            'actor_user_id': bob.userId,
          },
        },
      ];

      final mA = Messenger(
        api: apiFor(alice, (req) async {
          if (req.url.path == '/v1/blocks') {
            return http.Response('{"blocks":[]}', 200);
          }
          if (req.url.path == '/v1/inbox') {
            return http.Response(
                jsonEncode({'envelopes': inbox, 'has_more': false}), 200);
          }
          if (req.url.path == '/v1/inbox/ack') {
            inbox.clear();
            return http.Response(jsonEncode({'acked': 2}), 200);
          }
          return http.Response('{}', 404);
        }),
        repo: alice.repo,
        store: alice.store,
        userId: alice.userId,
        deviceId: alice.deviceId,
      );
      addTearDown(mA.dispose);

      await mA.fetchInbox();
      final g = (await alice.repo.group(gid))!;
      expect(g.version, 4);
      expect(g.ownerId, alice.userId);
      expect(g.myRole, GroupRole.owner);
      expect(g.isOwner, isTrue);
      expect(g.closed, isFalse);

      final members = await alice.repo.groupMembers(gid);
      expect(members.map((m) => m.userId), unorderedEquals([alice.userId, carol.userId]));
      expect(
        members.firstWhere((m) => m.userId == alice.userId).role,
        GroupRole.owner,
      );
    });

    test('closed group with nil owner_id is stored and read cleanly', () async {
      const gid = 'grp-closed-nil';
      await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
            'group_id': gid,
            'version': 5,
            'owner_id': _nilUuid,
            'closed': true,
            'my_role': null,
            'my_joined_version': 1,
          }, name: 'Solo'));

      final g = (await alice.repo.group(gid))!;
      expect(g.closed, isTrue);
      expect(g.ownerId, _nilUuid);
      expect(g.isActiveMember, isFalse);
      expect(g.isOwner, isFalse);
    });
  });
}
