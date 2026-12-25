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
import 'package:messenger/crypto/signal_errors.dart';
import 'package:uuid/uuid.dart';

import 'support/signal_party.dart';

void main() {
  late Directory tmp;
  late Party alice, bob, carol;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('groups_test');
    alice = Party('alice', 'dev-alice', tmp.path);
    bob = Party('bob', 'dev-bob', tmp.path);
    carol = Party('carol', 'dev-carol', tmp.path);
    await alice.init();
    await bob.init();
    await carol.init();
    await alice.addContact(bob);
    await alice.addContact(carol);
    await bob.addContact(alice);
    await carol.addContact(alice);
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

  Map<String, dynamic> claimBundle(Party p) => p.claimResponse();

  test('applies membership events in order and rotates sender key on remove',
      () async {
    const gid = 'grp-1';
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
          'group_id': gid,
          'version': 2,
          'owner_id': alice.userId,
          'closed': false,
          'my_role': 'owner',
          'my_joined_version': 0,
          'members': [
            memberJson(alice, 'Alice', 'owner'),
            memberJson(bob, 'Bob', 'member', joined: 1),
            memberJson(carol, 'Carol', 'member', joined: 2),
          ],
        }, name: 'Team'));

    final sentEnvelopes = <Map<String, dynamic>>[];
    final sentGroupMsgs = <Map<String, dynamic>>[];
    final inbox = <Map<String, dynamic>>[];

    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/keys/claim') {
          final uid = (jsonDecode(req.body) as Map)['user_id'] as String;
          final target = uid == bob.userId ? bob : carol;
          return http.Response(jsonEncode(claimBundle(target)), 200);
        }
        if (req.url.path == '/v1/envelopes') {
          sentEnvelopes.add(jsonDecode(req.body) as Map<String, dynamic>);
          return http.Response(
              jsonEncode({
                'message_id': const Uuid().v4(),
                'accepted_at': nowIso,
                'status': 'accepted',
                'envelopes': [],
              }),
              201);
        }
        if (req.url.path == '/v1/groups/$gid/messages') {
          sentGroupMsgs.add(jsonDecode(req.body) as Map<String, dynamic>);
          return http.Response(
              jsonEncode({
                'message_id': const Uuid().v4(),
                'accepted_at': nowIso,
                'status': 'accepted',
                'group_version':
                    (jsonDecode(req.body) as Map)['group_version'],
                'recipients': 2,
                'undelivered_user_ids': [],
              }),
              201);
        }
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          final batch = List<Map<String, dynamic>>.from(inbox);
          inbox.clear();
          return http.Response(
              jsonEncode({'envelopes': batch, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
          return http.Response(jsonEncode({'acked': 1}), 200);
        }
        return http.Response('{}', 404);
      }),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mA.dispose);

    // Send first message: creates sender key D1 and sends SKDM to Bob and Carol.
    await mA.sendGroupText(gid, 'before remove');
    await mA.flushOutbox();
    final dist1 = (await alice.repo.group(gid))!.myDistributionId!;
    expect(sentEnvelopes, hasLength(2));
    expect(sentEnvelopes.every((e) => e['silent'] == true), isTrue);
    expect(sentGroupMsgs, hasLength(1));

    // Deliver Carol's SKDM so Carol has D1.
    final carolSkdmEnv = sentEnvelopes
        .firstWhere((e) => e['recipient_user_id'] == carol.userId);
    final carolSkdmCt = base64Decode(
        ((carolSkdmEnv['messages'] as List).single as Map)['ciphertext']
            as String);
    final carolPlain = await carol.decryptFrom(alice, carolSkdmCt);
    final carolPayload =
        PayloadCodec.decode(Uint8List.fromList(utf8.encode(carolPlain)))
            as SkdmPayload;
    expect(carolPayload.distributionId, dist1);
    await carol.store.unit<void>((u) => u.processSenderKeyDistribution(
        alice.deviceId, dist1, carolPayload.skdm));

    // Carol can decrypt the message sent before removal.
    final ct1 = base64Decode(sentGroupMsgs.first['ciphertext'] as String);
    final plain1 = await carol.store
        .unit((u) => u.decryptGroup(alice.deviceId, dist1, ct1));
    expect((PayloadCodec.decode(plain1) as GroupTextPayload).body,
        'before remove');

    // Now a group_event removes Carol (version 3) and another transfers owner (version 4).
    inbox.addAll([
      {
        'envelope_id': 'ev-3',
        'kind': 'group_event',
        'group_id': gid,
        'group_version': 3,
        'sender_user_id': alice.userId,
        'sender_device_id': alice.deviceId,
        'version': 0,
        'ciphertext': '',
        'accepted_at': nowIso,
        'event': {
          'kind': 'remove',
          'actor_user_id': alice.userId,
          'target_user_id': carol.userId,
        },
      },
      {
        'envelope_id': 'ev-4',
        'kind': 'group_event',
        'group_id': gid,
        'group_version': 4,
        'sender_user_id': alice.userId,
        'sender_device_id': alice.deviceId,
        'version': 0,
        'ciphertext': '',
        'accepted_at': nowIso,
        'event': {
          'kind': 'transfer_owner',
          'actor_user_id': alice.userId,
          'target_user_id': bob.userId,
        },
      },
    ]);
    await mA.fetchInbox();
    final afterEvents = (await alice.repo.group(gid))!;
    expect(afterEvents.version, 4);
    expect(afterEvents.ownerId, bob.userId);
    expect(afterEvents.myRole, GroupRole.member);
    // Sender key was invalidated by the remove event.
    expect(afterEvents.myDistributionId, isNull);
    expect((await alice.repo.groupMembers(gid)).map((m) => m.userId),
        unorderedEquals([alice.userId, bob.userId]));

    // Next send rotates to a NEW distribution id D2 and sends SKDM only to Bob.
    sentEnvelopes.clear();
    await mA.sendGroupText(gid, 'after remove');
    await mA.flushOutbox();
    final dist2 = (await alice.repo.group(gid))!.myDistributionId!;
    expect(dist2, isNot(dist1));
    expect(sentEnvelopes, hasLength(1));
    expect(sentEnvelopes.single['recipient_user_id'], bob.userId);

    // Carol CANNOT decrypt the new ciphertext (encrypted under D2, not D1).
    final ct2 = base64Decode(sentGroupMsgs.last['ciphertext'] as String);
    await expectLater(
      carol.store.unit((u) => u.decryptGroup(alice.deviceId, dist1, ct2)),
      throwsA(isA<AddressMismatchException>()),
    );
  });

  test('group message arriving before SKDM is deferred and decrypted in order',
      () async {
    const gid = 'grp-defer';
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await bob.repo.write((w) => bob.repo.upsertGroupSnapshot(w, {
          'group_id': gid,
          'version': 1,
          'owner_id': alice.userId,
          'closed': false,
          'my_role': 'member',
          'my_joined_version': 1,
          'members': [
            memberJson(alice, 'Alice', 'owner'),
            memberJson(bob, 'Bob', 'member', joined: 1),
          ],
        }, name: 'Defer'));

    final distId = const Uuid().v4();
    late Uint8List skdmBytes, ct1, ct2;
    await alice.store.unit<void>((u) async {
      skdmBytes = await u.createSenderKeyDistribution(distId);
      ct1 = await u.encryptGroup(
          distId, PayloadCodec.groupText('m-1', 'first', DateTime.now()));
      ct2 = await u.encryptGroup(
          distId, PayloadCodec.groupText('m-2', 'second', DateTime.now()));
    });

    final inbox = <Map<String, dynamic>>[
      {
        'envelope_id': 'env-m1',
        'kind': 'group_message',
        'group_id': gid,
        'group_version': 1,
        'message_id': 'm-1',
        'sender_user_id': alice.userId,
        'sender_device_id': alice.deviceId,
        'version': 2,
        'ciphertext': base64Encode(ct1),
        'accepted_at': nowIso,
      },
      {
        'envelope_id': 'env-m2',
        'kind': 'group_message',
        'group_id': gid,
        'group_version': 1,
        'message_id': 'm-2',
        'sender_user_id': alice.userId,
        'sender_device_id': alice.deviceId,
        'version': 2,
        'ciphertext': base64Encode(ct2),
        'accepted_at': nowIso,
      },
    ];
    final acked = <String>[];

    final mB = Messenger(
      api: apiFor(bob, (req) async {
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          final batch = List<Map<String, dynamic>>.from(inbox);
          inbox.clear();
          return http.Response(
              jsonEncode({'envelopes': batch, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
          acked.addAll(
              ((jsonDecode(req.body) as Map)['envelope_ids'] as List).cast());
          return http.Response(jsonEncode({'acked': acked.length}), 200);
        }
        return http.Response('{}', 404);
      }),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(mB.dispose);

    // Messages arrive before SKDM: deferred, ACKed, NOT undecryptable.
    expect(await mB.fetchInbox(), 0);
    expect(acked, ['env-m1', 'env-m2']);
    expect(await bob.repo.messages(Conversation.groupConversationId(gid)),
        isEmpty);
    expect(await bob.repo.pendingGroupMessages(gid, alice.deviceId),
        hasLength(2));

    // Now Alice's SKDM arrives as a 1:1 envelope.
    final skdmPlain = utf8.decode(PayloadCodec.skdm(gid, distId, skdmBytes));
    final skdmEnvCt = await alice.encryptFor(bob, skdmPlain);
    inbox.add({
      'envelope_id': 'env-skdm',
      'kind': 'direct',
      'sender_user_id': alice.userId,
      'sender_device_id': alice.deviceId,
      'version': 2,
      'ciphertext': base64Encode(skdmEnvCt),
      'accepted_at': nowIso,
    });

    expect(await mB.fetchInbox(), 1);
    expect(await bob.repo.pendingGroupMessages(gid, alice.deviceId), isEmpty);
    final msgs = await bob.repo.messages(Conversation.groupConversationId(gid));
    // messages() returns newest first; 'first' was stored before 'second'.
    expect(msgs.map((m) => m.body).toList(), ['second', 'first']);
    expect(msgs.every((m) => m.status == MessageStatus.received), isTrue);
  });

  test('stale_group_version syncs /state, rotates key and retries with new client_message_id',
      () async {
    const gid = 'grp-stale';
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
          'group_id': gid,
          'version': 2,
          'owner_id': alice.userId,
          'closed': false,
          'my_role': 'owner',
          'my_joined_version': 0,
          'members': [
            memberJson(alice, 'Alice', 'owner'),
            memberJson(bob, 'Bob', 'member', joined: 1),
            memberJson(carol, 'Carol', 'member', joined: 2),
          ],
        }, name: 'Stale'));

    final attempts = <Map<String, dynamic>>[];
    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/keys/claim') {
          final uid = (jsonDecode(req.body) as Map)['user_id'] as String;
          final target = uid == bob.userId ? bob : carol;
          return http.Response(jsonEncode(claimBundle(target)), 200);
        }
        if (req.url.path == '/v1/envelopes') {
          return http.Response(
              jsonEncode({
                'message_id': const Uuid().v4(),
                'accepted_at': nowIso,
                'status': 'accepted',
                'envelopes': [],
              }),
              201);
        }
        if (req.url.path == '/v1/groups/$gid/messages') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          attempts.add(body);
          if (body['group_version'] == 2) {
            return http.Response(
                jsonEncode({
                  'error': {
                    'code': 'stale_group_version',
                    'details': {'current_version': 3},
                  },
                }),
                409);
          }
          return http.Response(
              jsonEncode({
                'message_id': const Uuid().v4(),
                'accepted_at': nowIso,
                'status': 'accepted',
                'group_version': 3,
                'recipients': 1,
                'undelivered_user_ids': [bob.userId],
              }),
              201);
        }
        if (req.url.path == '/v1/groups/$gid/state') {
          return http.Response(
              jsonEncode({
                'group': {
                  'group_id': gid,
                  'version': 3,
                  'owner_id': alice.userId,
                  'closed': false,
                  'my_role': 'owner',
                  'my_joined_version': 0,
                  'members': [
                    memberJson(alice, 'Alice', 'owner'),
                    memberJson(bob, 'Bob', 'member', joined: 1),
                  ],
                },
                'events': [
                  {
                    'event_id': 'ev-3',
                    'version': 3,
                    'kind': 'leave',
                    'actor_user_id': carol.userId,
                    'created_at': nowIso,
                  },
                ],
                'has_more': false,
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

    final msgId = await mA.sendGroupText(gid, 'hello stale');
    final distBefore = (await alice.repo.group(gid))!.myDistributionId!;
    await mA.flushOutbox();

    expect(attempts, hasLength(2));
    expect(attempts[0]['group_version'], 2);
    expect(attempts[1]['group_version'], 3);
    // New ciphertext must use a new client_message_id.
    expect(attempts[1]['client_message_id'],
        isNot(attempts[0]['client_message_id']));
    expect(attempts[1]['ciphertext'], isNot(attempts[0]['ciphertext']));
    // Sender key rotated because Carol left at version 3.
    expect((await alice.repo.group(gid))!.myDistributionId, isNot(distBefore));
    // UI message kept its id, is sent, and records undelivered_user_ids count.
    final stored = (await alice.repo.message(msgId))!;
    expect(stored.status, MessageStatus.sent);
    expect(stored.undeliveredCount, 1);
  });

  test('rename from non-owner is ignored; rename from owner updates group name',
      () async {
    const gid = 'grp-rename';
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await bob.repo.write((w) => bob.repo.upsertGroupSnapshot(w, {
          'group_id': gid,
          'version': 2,
          'owner_id': alice.userId,
          'closed': false,
          'my_role': 'member',
          'my_joined_version': 1,
          'members': [
            memberJson(alice, 'Alice', 'owner'),
            memberJson(bob, 'Bob', 'member', joined: 1),
            memberJson(carol, 'Carol', 'member', joined: 2),
          ],
        }, name: 'Original'));

    final distAlice = const Uuid().v4();
    final distCarol = const Uuid().v4();
    late Uint8List aliceRenameCt, carolRenameCt;
    await alice.store.unit<void>((u) async {
      final skdm = await u.createSenderKeyDistribution(distAlice);
      await bob.store.unit<void>((bu) async {
        await bu.processSenderKeyDistribution(alice.deviceId, distAlice, skdm);
        await bob.repo.recordRemoteSenderKey(
            bu.transaction, gid, alice.userId, alice.deviceId, distAlice);
      });
      aliceRenameCt = await u.encryptGroup(
        distAlice,
        PayloadCodec.rename('ren-owner', 'Renamed by Owner', DateTime.now()),
      );
    });
    await carol.store.unit<void>((u) async {
      final skdm = await u.createSenderKeyDistribution(distCarol);
      await bob.store.unit<void>((bu) async {
        await bu.processSenderKeyDistribution(carol.deviceId, distCarol, skdm);
        await bob.repo.recordRemoteSenderKey(
            bu.transaction, gid, carol.userId, carol.deviceId, distCarol);
      });
      carolRenameCt = await u.encryptGroup(
        distCarol,
        PayloadCodec.rename('ren-carol', 'Hacked Name', DateTime.now()),
      );
    });

    final inbox = <Map<String, dynamic>>[
      {
        'envelope_id': 'env-ren-carol',
        'kind': 'group_message',
        'group_id': gid,
        'group_version': 2,
        'message_id': 'ren-carol',
        'sender_user_id': carol.userId,
        'sender_device_id': carol.deviceId,
        'version': 2,
        'ciphertext': base64Encode(carolRenameCt),
        'accepted_at': nowIso,
      },
    ];
    final mB = Messenger(
      api: apiFor(bob, (req) async {
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          final batch = List<Map<String, dynamic>>.from(inbox);
          inbox.clear();
          return http.Response(
              jsonEncode({'envelopes': batch, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
          return http.Response(jsonEncode({'acked': 1}), 200);
        }
        return http.Response('{}', 404);
      }),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(mB.dispose);

    // Carol (member, not owner) tries to rename → ignored.
    await mB.fetchInbox();
    expect((await bob.repo.group(gid))!.name, 'Original');
    expect(await bob.repo.message('ren-carol'), isNull);

    // Alice (owner) renames → accepted.
    inbox.add({
      'envelope_id': 'env-ren-alice',
      'kind': 'group_message',
      'group_id': gid,
      'group_version': 2,
      'message_id': 'ren-owner',
      'sender_user_id': alice.userId,
      'sender_device_id': alice.deviceId,
      'version': 2,
      'ciphertext': base64Encode(aliceRenameCt),
      'accepted_at': nowIso,
    });
    await mB.fetchInbox();
    expect((await bob.repo.group(gid))!.name, 'Renamed by Owner');
    final sys = (await bob.repo.message('ren-owner'))!;
    expect(sys.status, MessageStatus.system);
    expect(sys.body, 'renamed:Renamed by Owner');
  });

  test('server returns wrong device/key for contact → SKDM not sent, key warning shown',
      () async {
    const gid = 'grp-mitm';
    final nowIso = DateTime.now().toUtc().toIso8601String();
    final attacker = Party('attacker', 'dev-attacker', tmp.path);
    await attacker.init();
    addTearDown(attacker.close);

    await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
          'group_id': gid,
          'version': 1,
          'owner_id': alice.userId,
          'closed': false,
          'my_role': 'owner',
          'my_joined_version': 0,
          'members': [
            memberJson(alice, 'Alice', 'owner'),
            memberJson(bob, 'Bob', 'member', joined: 1),
          ],
        }, name: 'Secret'));

    final sentEnvelopes = <Map<String, dynamic>>[];
    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/keys/claim') {
          // Malicious server returns attacker's device/key for Bob!
          return http.Response(jsonEncode(claimBundle(attacker)), 200);
        }
        if (req.url.path == '/v1/contacts/${bob.userId}') {
          // Even if /contacts still reports Bob's old device (or reports new key):
          return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'display_name': 'Bob',
                'devices': [
                  {
                    'device_id': attacker.deviceId,
                    'identity_key': base64Encode(attacker.keys.identityPublicKey),
                    'created_at': nowIso,
                  },
                ],
                'since': nowIso,
              }),
              200);
        }
        if (req.url.path == '/v1/envelopes') {
          sentEnvelopes.add(jsonDecode(req.body) as Map<String, dynamic>);
          return http.Response(
              jsonEncode({
                'message_id': const Uuid().v4(),
                'accepted_at': nowIso,
                'status': 'accepted',
                'envelopes': [],
              }),
              201);
        }
        if (req.url.path == '/v1/groups/$gid/messages') {
          return http.Response(
              jsonEncode({
                'message_id': const Uuid().v4(),
                'accepted_at': nowIso,
                'status': 'accepted',
                'group_version': 1,
                'recipients': 0,
                'undelivered_user_ids': [],
              }),
              201);
        }
        return http.Response('{}', 404);
      }),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mA.dispose);

    await mA.sendGroupText(gid, 'top secret');
    await mA.flushOutbox();

    // SKDM must NOT have been sent to the attacker's device.
    expect(sentEnvelopes, isEmpty);
    // Key-change warning is now active on Bob's contact.
    expect((await alice.repo.contact(bob.userId))!.keyChanged, isTrue);
  });

  test('SKDM from a user who is not a member of the group is rejected',
      () async {
    const gid = 'grp-only-ab';
    final nowIso = DateTime.now().toUtc().toIso8601String();
    // Group has only Alice and Bob (Carol is a contact of Alice, NOT in grp-only-ab).
    await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
          'group_id': gid,
          'version': 1,
          'owner_id': alice.userId,
          'closed': false,
          'my_role': 'owner',
          'my_joined_version': 0,
          'members': [
            memberJson(alice, 'Alice', 'owner'),
            memberJson(bob, 'Bob', 'member', joined: 1),
          ],
        }, name: 'AB Only'));

    final distCarol = const Uuid().v4();
    late Uint8List carolSkdmBytes;
    await carol.store.unit<void>((u) async {
      carolSkdmBytes = await u.createSenderKeyDistribution(distCarol);
    });
    final skdmPlain = utf8.decode(PayloadCodec.skdm(gid, distCarol, carolSkdmBytes));
    final skdmEnvCt = await carol.encryptFor(alice, skdmPlain);

    final inbox = <Map<String, dynamic>>[
      {
        'envelope_id': 'env-skdm-outsider',
        'kind': 'direct',
        'sender_user_id': carol.userId,
        'sender_device_id': carol.deviceId,
        'version': 2,
        'ciphertext': base64Encode(skdmEnvCt),
        'accepted_at': nowIso,
      },
    ];
    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          final batch = List<Map<String, dynamic>>.from(inbox);
          inbox.clear();
          return http.Response(
              jsonEncode({'envelopes': batch, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
          return http.Response(jsonEncode({'acked': 1}), 200);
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
    // Carol's SKDM for grp-only-ab must NOT be recorded.
    expect(
      await alice.repo.remoteSenderKeys(
          alice.db.db, gid, carol.userId, carol.deviceId),
      isEmpty,
    );
  });

  test('group message with spoofed sender_user_id is rejected', () async {
    const gid = 'grp-spoof';
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await bob.repo.write((w) => bob.repo.upsertGroupSnapshot(w, {
          'group_id': gid,
          'version': 2,
          'owner_id': alice.userId,
          'closed': false,
          'my_role': 'member',
          'my_joined_version': 1,
          'members': [
            memberJson(alice, 'Alice', 'owner'),
            memberJson(bob, 'Bob', 'member', joined: 1),
            memberJson(carol, 'Carol', 'member', joined: 2),
          ],
        }, name: 'Spoof Check'));

    // Carol distributes her sender key to Bob, then encrypts a message.
    final distCarol = const Uuid().v4();
    late Uint8List carolCt;
    await carol.store.unit<void>((u) async {
      final skdm = await u.createSenderKeyDistribution(distCarol);
      await bob.store.unit<void>((bu) async {
        await bu.processSenderKeyDistribution(carol.deviceId, distCarol, skdm);
        await bob.repo.recordRemoteSenderKey(
            bu.transaction, gid, carol.userId, carol.deviceId, distCarol);
      });
      carolCt = await u.encryptGroup(
        distCarol,
        PayloadCodec.groupText('spoof-1', 'i am alice', DateTime.now()),
      );
    });

    // Server spoofs sender_user_id = alice while keeping Carol's device & ciphertext.
    final inbox = <Map<String, dynamic>>[
      {
        'envelope_id': 'env-spoof-1',
        'kind': 'group_message',
        'group_id': gid,
        'group_version': 2,
        'message_id': 'spoof-1',
        'sender_user_id': alice.userId,
        'sender_device_id': carol.deviceId,
        'version': 2,
        'ciphertext': base64Encode(carolCt),
        'accepted_at': nowIso,
      },
    ];
    final mB = Messenger(
      api: apiFor(bob, (req) async {
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          final batch = List<Map<String, dynamic>>.from(inbox);
          inbox.clear();
          return http.Response(
              jsonEncode({'envelopes': batch, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
          return http.Response(jsonEncode({'acked': 1}), 200);
        }
        return http.Response('{}', 404);
      }),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(mB.dispose);

    expect(await mB.fetchInbox(), 0);
    expect(await bob.repo.message('spoof-1'), isNull);
    expect(await bob.repo.pendingGroupMessages(gid, carol.deviceId), isEmpty);
  });

  test('remove applied between ensureSenderKeyDistributed and encryption rotates to new key',
      () async {
    const gid = 'grp-race';
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
          'group_id': gid,
          'version': 2,
          'owner_id': alice.userId,
          'closed': false,
          'my_role': 'owner',
          'my_joined_version': 0,
          'members': [
            memberJson(alice, 'Alice', 'owner'),
            memberJson(bob, 'Bob', 'member', joined: 1),
            memberJson(carol, 'Carol', 'member', joined: 2),
          ],
        }, name: 'Race'));

    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/keys/claim') {
          final uid = (jsonDecode(req.body) as Map)['user_id'] as String;
          final target = uid == bob.userId ? bob : carol;
          return http.Response(jsonEncode(claimBundle(target)), 200);
        }
        return http.Response('{}', 404);
      }),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mA.dispose);

    // Inject a concurrent `remove` of Carol right after the first
    // ensureSenderKeyDistributed and before the encrypt transaction opens.
    var injected = false;
    String? distBeforeRace;
    mA.groups.onBeforeEncrypt = () async {
      if (injected) return;
      injected = true;
      distBeforeRace = (await alice.repo.group(gid))!.myDistributionId;
      await mA.groups.handleGroupEvent({
        'envelope_id': 'ev-race-remove',
        'kind': 'group_event',
        'group_id': gid,
        'group_version': 3,
        'sender_user_id': alice.userId,
        'sender_device_id': alice.deviceId,
        'version': 0,
        'ciphertext': '',
        'accepted_at': nowIso,
        'event': {
          'kind': 'remove',
          'actor_user_id': alice.userId,
          'target_user_id': carol.userId,
        },
      }, ChatChanges());
    };

    await mA.sendGroupText(gid, 'must use new key');
    final distAfterRace = (await alice.repo.group(gid))!.myDistributionId!;
    expect(distBeforeRace, isNotNull);
    expect(distAfterRace, isNot(distBeforeRace));

    // The queued group outbox entry must carry version 3 (not 2) and decrypt
    // only under distAfterRace, NOT under distBeforeRace.
    final out = (await alice.repo.outbox()).where((e) => e.isGroup).single;
    expect(out.groupVersion, 3);
    await expectLater(
      alice.store.unit(
          (u) => u.decryptGroup(alice.deviceId, distBeforeRace!, out.ciphertext)),
      throwsA(isA<AddressMismatchException>()),
    );
  });

  test('re-joining a group after removal uses a new distribution id', () async {
    const gid = 'grp-rejoin';
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await bob.repo.write((w) => bob.repo.upsertGroupSnapshot(w, {
          'group_id': gid,
          'version': 1,
          'owner_id': alice.userId,
          'closed': false,
          'my_role': 'member',
          'my_joined_version': 1,
          'members': [
            memberJson(alice, 'Alice', 'owner'),
            memberJson(bob, 'Bob', 'member', joined: 1),
          ],
        }, name: 'Rejoin'));

    final mB = Messenger(
      api: apiFor(bob, (req) async {
        if (req.url.path == '/v1/keys/claim') {
          return http.Response(jsonEncode(claimBundle(alice)), 200);
        }
        if (req.url.path == '/v1/group-invites/inv-rejoin/respond') {
          return http.Response(
              jsonEncode({
                'invite': {'invite_id': 'inv-rejoin', 'status': 'accepted'},
                'group': {
                  'group_id': gid,
                  'version': 3,
                  'owner_id': alice.userId,
                  'closed': false,
                  'my_role': 'member',
                  'my_joined_version': 3,
                  'members': [
                    memberJson(alice, 'Alice', 'owner'),
                    memberJson(bob, 'Bob', 'member', joined: 3),
                  ],
                },
              }),
              200);
        }
        return http.Response('{}', 404);
      }),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(mB.dispose);

    await mB.sendGroupText(gid, 'before kicked');
    final dist1 = (await bob.repo.group(gid))!.myDistributionId!;

    // Bob is removed from the group.
    await mB.groups.handleGroupEvent({
      'envelope_id': 'ev-kick-bob',
      'kind': 'group_event',
      'group_id': gid,
      'group_version': 2,
      'sender_user_id': alice.userId,
      'sender_device_id': alice.deviceId,
      'version': 0,
      'ciphertext': '',
      'accepted_at': nowIso,
      'event': {
        'kind': 'remove',
        'actor_user_id': alice.userId,
        'target_user_id': bob.userId,
      },
    }, ChatChanges());
    expect((await bob.repo.group(gid))!.myDistributionId, isNull);

    // Bob re-joins via a new invite and sends again → brand new distribution id.
    await mB.respondGroupInvite('inv-rejoin', accept: true);
    expect((await bob.repo.group(gid))!.myDistributionId, isNull);
    await mB.sendGroupText(gid, 'after rejoin');
    final dist2 = (await bob.repo.group(gid))!.myDistributionId!;
    expect(dist2, isNot(dist1));
  });

  test('mismatched_devices on SKDM clears group_skdm_sent so SKDM is re-sent',
      () async {
    const gid = 'grp-skdm-retry';
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
          'group_id': gid,
          'version': 1,
          'owner_id': alice.userId,
          'closed': false,
          'my_role': 'owner',
          'my_joined_version': 0,
          'members': [
            memberJson(alice, 'Alice', 'owner'),
            memberJson(bob, 'Bob', 'member', joined: 1),
          ],
        }, name: 'Retry SKDM'));

    var envCalls = 0;
    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/keys/claim') {
          return http.Response(jsonEncode(claimBundle(bob)), 200);
        }
        if (req.url.path == '/v1/contacts/${bob.userId}') {
          return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'display_name': 'Bob',
                'devices': [
                  {
                    'device_id': bob.deviceId,
                    'identity_key': base64Encode(bob.keys.identityPublicKey),
                    'created_at': nowIso,
                  },
                ],
                'since': nowIso,
              }),
              200);
        }
        if (req.url.path == '/v1/envelopes') {
          envCalls++;
          if (envCalls == 1) {
            return http.Response(
                jsonEncode({
                  'error': {
                    'code': 'mismatched_devices',
                    'details': {'missing_device_ids': [], 'extra_device_ids': []},
                  },
                }),
                409);
          }
          return http.Response(
              jsonEncode({
                'message_id': const Uuid().v4(),
                'accepted_at': nowIso,
                'status': 'accepted',
                'envelopes': [],
              }),
              201);
        }
        if (req.url.path == '/v1/groups/$gid/messages') {
          return http.Response(
              jsonEncode({
                'message_id': const Uuid().v4(),
                'accepted_at': nowIso,
                'status': 'accepted',
                'group_version': 1,
                'recipients': 1,
                'undelivered_user_ids': [],
              }),
              201);
        }
        return http.Response('{}', 404);
      }),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mA.dispose);

    await mA.sendGroupText(gid, 'msg 1');
    final distId = (await alice.repo.group(gid))!.myDistributionId!;
    expect(await alice.repo.skdmSentDevices(gid, distId), contains(bob.deviceId));

    // Flush hits mismatched_devices on SKDM → group_skdm_sent is cleared!
    await mA.flushOutbox();
    expect(envCalls, 1);
    expect(await alice.repo.skdmSentDevices(gid, distId), isEmpty);

    // Next send re-sends SKDM to Bob.
    await mA.sendGroupText(gid, 'msg 2');
    await mA.flushOutbox();
    expect(envCalls, 2);
    expect(await alice.repo.skdmSentDevices(gid, distId), contains(bob.deviceId));
  });

  test('deferred group message is drained on next fetchInbox after a failure',
      () async {
    const gid = 'grp-drain-all';
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await bob.repo.write((w) => bob.repo.upsertGroupSnapshot(w, {
          'group_id': gid,
          'version': 1,
          'owner_id': alice.userId,
          'closed': false,
          'my_role': 'member',
          'my_joined_version': 1,
          'members': [
            memberJson(alice, 'Alice', 'owner'),
            memberJson(bob, 'Bob', 'member', joined: 1),
          ],
        }, name: 'Drain'));

    // Alice creates sender key & encrypts a message.
    final distId = const Uuid().v4();
    late Uint8List skdmBytes, ct;
    await alice.store.unit<void>((u) async {
      skdmBytes = await u.createSenderKeyDistribution(distId);
      ct = await u.encryptGroup(
          distId, PayloadCodec.groupText('stuck-1', 'recovered', DateTime.now()));
    });

    // Simulate a crash right after SKDM was stored while the message remained
    // in group_pending_messages (never drained by the SKDM callback).
    await bob.store.unit<void>((u) async {
      await u.processSenderKeyDistribution(alice.deviceId, distId, skdmBytes);
      await bob.repo.recordRemoteSenderKey(
          u.transaction, gid, alice.userId, alice.deviceId, distId);
      await bob.repo.deferGroupMessage(
        u.transaction,
        envelopeId: 'env-stuck-1',
        groupId: gid,
        groupVersion: 1,
        senderUserId: alice.userId,
        senderDeviceId: alice.deviceId,
        messageId: 'stuck-1',
        version: 2,
        ciphertext: ct,
        acceptedAt: nowIso,
      );
    });

    final mB = Messenger(
      api: apiFor(bob, (req) async {
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          return http.Response(
              jsonEncode({'envelopes': [], 'has_more': false}), 200);
        }
        return http.Response('{}', 404);
      }),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(mB.dispose);

    // Even with an empty server inbox, fetchInbox drains deferred messages.
    expect(await mB.fetchInbox(), 1);
    expect((await bob.repo.message('stuck-1'))!.body, 'recovered');
    expect(await bob.repo.allPendingGroupMessages(), isEmpty);
  });

  test('network error in stale_group_version handler schedules retry instead of throwing',
      () async {
    const gid = 'grp-stale-net';
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
          'group_id': gid,
          'version': 1,
          'owner_id': alice.userId,
          'closed': false,
          'my_role': 'owner',
          'my_joined_version': 0,
          'members': [
            memberJson(alice, 'Alice', 'owner'),
            memberJson(bob, 'Bob', 'member', joined: 1),
          ],
        }, name: 'NetErr'));

    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/keys/claim') {
          return http.Response(jsonEncode(claimBundle(bob)), 200);
        }
        if (req.url.path == '/v1/envelopes') {
          return http.Response(
              jsonEncode({
                'message_id': const Uuid().v4(),
                'accepted_at': nowIso,
                'status': 'accepted',
                'envelopes': [],
              }),
              201);
        }
        if (req.url.path == '/v1/groups/$gid/messages') {
          return http.Response(
              jsonEncode({
                'error': {
                  'code': 'stale_group_version',
                  'details': {'current_version': 2},
                },
              }),
              409);
        }
        if (req.url.path == '/v1/groups/$gid/state') {
          throw http.ClientException('offline');
        }
        return http.Response('{}', 404);
      }),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mA.dispose);

    final msgId = await mA.sendGroupText(gid, 'will retry');
    // Must not throw; must schedule an automatic retry.
    await mA.flushOutbox();
    expect(mA.outbox.retryScheduled, isTrue);
    expect((await alice.repo.message(msgId))!.status, MessageStatus.pending);
  });

  test('old rename from former owner below latest owner change version is ignored',
      () async {
    const gid = 'grp-old-rename';
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await bob.repo.write((w) async {
      await bob.repo.upsertGroupSnapshot(w, {
        'group_id': gid,
        'version': 2,
        'owner_id': bob.userId,
        'closed': false,
        'my_role': 'owner',
        'my_joined_version': 1,
        'members': [
          memberJson(alice, 'Alice', 'member'),
          memberJson(bob, 'Bob', 'owner', joined: 1),
        ],
      }, name: 'Current');
      await bob.repo.recordOwnerHistory(w.t, gid, 0, alice.userId);
      await bob.repo.recordOwnerHistory(w.t, gid, 2, bob.userId);
    });

    final distAlice = const Uuid().v4();
    late Uint8List oldRenameCt;
    await alice.store.unit<void>((u) async {
      final skdm = await u.createSenderKeyDistribution(distAlice);
      await bob.store.unit<void>((bu) async {
        await bu.processSenderKeyDistribution(alice.deviceId, distAlice, skdm);
        await bob.repo.recordRemoteSenderKey(
            bu.transaction, gid, alice.userId, alice.deviceId, distAlice);
      });
      oldRenameCt = await u.encryptGroup(
        distAlice,
        PayloadCodec.rename('ren-old', 'Old Owner Name', DateTime.now()),
      );
    });

    final inbox = <Map<String, dynamic>>[
      {
        'envelope_id': 'env-ren-old',
        'kind': 'group_message',
        'group_id': gid,
        'group_version': 1, // below latest owner change version 2!
        'message_id': 'ren-old',
        'sender_user_id': alice.userId,
        'sender_device_id': alice.deviceId,
        'version': 2,
        'ciphertext': base64Encode(oldRenameCt),
        'accepted_at': nowIso,
      },
    ];
    final mB = Messenger(
      api: apiFor(bob, (req) async {
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          final batch = List<Map<String, dynamic>>.from(inbox);
          inbox.clear();
          return http.Response(
              jsonEncode({'envelopes': batch, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
          return http.Response(jsonEncode({'acked': 1}), 200);
        }
        return http.Response('{}', 404);
      }),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(mB.dispose);

    await mB.fetchInbox();
    expect((await bob.repo.group(gid))!.name, 'Current');
    expect(await bob.repo.message('ren-old'), isNull);
  });

  test('1:1 message from contact old device arriving after phone replacement is decrypted',
      () async {
    final nowIso = DateTime.now().toUtc().toIso8601String();
    // Establish a 1:1 session between Alice and Bob's old device.
    final firstCt = await bob.encryptFor(
        alice, utf8.decode(PayloadCodec.text('dm-0', 'hi', DateTime.now())));
    expect(
        (PayloadCodec.decode(
                    Uint8List.fromList(utf8.encode(await alice.decryptFrom(bob, firstCt))))
                as TextPayload)
            .body,
        'hi');

    // Bob encrypts a delayed message on his old device BEFORE replacing his phone.
    final delayedCt = await bob.encryptFor(
        alice,
        utf8.decode(
            PayloadCodec.text('dm-old', 'from old phone', DateTime.now())));

    // Bob moves to a new phone (different device_id and key) on the server.
    final bobNew = Party('bob-new', 'dev-bob-new', tmp.path);
    await bobNew.init();
    addTearDown(bobNew.close);

    final inbox = <Map<String, dynamic>>[
      {
        'envelope_id': 'env-dm-old',
        'kind': 'direct',
        'sender_user_id': bob.userId,
        'sender_device_id': bob.deviceId,
        'version': 2,
        'ciphertext': base64Encode(delayedCt),
        'accepted_at': nowIso,
      },
    ];
    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/contacts/${bob.userId}') {
          return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'display_name': 'Bob',
                'devices': [
                  {
                    'device_id': bobNew.deviceId,
                    'identity_key': base64Encode(bobNew.keys.identityPublicKey),
                    'created_at': nowIso,
                  },
                ],
                'since': nowIso,
              }),
              200);
        }
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          final batch = List<Map<String, dynamic>>.from(inbox);
          inbox.clear();
          return http.Response(
              jsonEncode({'envelopes': batch, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
          return http.Response(jsonEncode({'acked': 1}), 200);
        }
        return http.Response('{}', 404);
      }),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mA.dispose);

    // Delayed message from Bob's old device must still decrypt and be shown.
    expect(await mA.fetchInbox(), 1);
    final stored = (await alice.repo.message('dm-old'))!;
    expect(stored.body, 'from old phone');
    expect(stored.status, MessageStatus.received);
  });

  test('contact with two claimed devices: SKDM sent to matching device with no warning',
      () async {
    const gid = 'grp-multidev-contact';
    final nowIso = DateTime.now().toUtc().toIso8601String();
    final extraDev = Party('bob-extra', 'dev-bob-extra', tmp.path);
    await extraDev.init();
    addTearDown(extraDev.close);

    await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
          'group_id': gid,
          'version': 1,
          'owner_id': alice.userId,
          'closed': false,
          'my_role': 'owner',
          'my_joined_version': 0,
          'members': [
            memberJson(alice, 'Alice', 'owner'),
            memberJson(bob, 'Bob', 'member', joined: 1),
          ],
        }, name: 'MultiDev'));

    final sentEnvelopes = <Map<String, dynamic>>[];
    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/keys/claim') {
          return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'devices': [bob.claim(), extraDev.claim()],
              }),
              200);
        }
        if (req.url.path == '/v1/envelopes') {
          sentEnvelopes.add(jsonDecode(req.body) as Map<String, dynamic>);
          return http.Response(
              jsonEncode({
                'message_id': const Uuid().v4(),
                'accepted_at': nowIso,
                'status': 'accepted',
                'envelopes': [],
              }),
              201);
        }
        if (req.url.path == '/v1/groups/$gid/messages') {
          return http.Response(
              jsonEncode({
                'message_id': const Uuid().v4(),
                'accepted_at': nowIso,
                'status': 'accepted',
                'group_version': 1,
                'recipients': 1,
                'undelivered_user_ids': [],
              }),
              201);
        }
        return http.Response('{}', 404);
      }),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mA.dispose);

    await mA.sendGroupText(gid, 'hello bob');
    await mA.flushOutbox();

    expect(sentEnvelopes, hasLength(1));
    final msgs = (sentEnvelopes.single['messages'] as List).cast<Map>();
    expect(msgs, hasLength(1));
    expect(msgs.single['device_id'], bob.deviceId);
    expect((await alice.repo.contact(bob.userId))!.keyChanged, isFalse);
  });

  test('finishOutbox(failed) on SKDM clears group_skdm_sent so SKDM is re-sent',
      () async {
    const gid = 'grp-skdm-fail';
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
          'group_id': gid,
          'version': 1,
          'owner_id': alice.userId,
          'closed': false,
          'my_role': 'owner',
          'my_joined_version': 0,
          'members': [
            memberJson(alice, 'Alice', 'owner'),
            memberJson(bob, 'Bob', 'member', joined: 1),
          ],
        }, name: 'Fail SKDM'));

    var envCalls = 0;
    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/keys/claim') {
          return http.Response(jsonEncode(claimBundle(bob)), 200);
        }
        if (req.url.path == '/v1/envelopes') {
          envCalls++;
          if (envCalls == 1) {
            // Permanent error → OutboxSender calls finishOutbox(e, failed).
            return http.Response(
                jsonEncode({
                  'error': {'code': 'bad_request'},
                }),
                400);
          }
          return http.Response(
              jsonEncode({
                'message_id': const Uuid().v4(),
                'accepted_at': nowIso,
                'status': 'accepted',
                'envelopes': [],
              }),
              201);
        }
        if (req.url.path == '/v1/groups/$gid/messages') {
          return http.Response(
              jsonEncode({
                'message_id': const Uuid().v4(),
                'accepted_at': nowIso,
                'status': 'accepted',
                'group_version': 1,
                'recipients': 1,
                'undelivered_user_ids': [],
              }),
              201);
        }
        return http.Response('{}', 404);
      }),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mA.dispose);

    await mA.sendGroupText(gid, 'msg 1');
    final distId = (await alice.repo.group(gid))!.myDistributionId!;
    expect(await alice.repo.skdmSentDevices(gid, distId), contains(bob.deviceId));

    await mA.flushOutbox();
    expect(envCalls, 1);
    expect(await alice.repo.skdmSentDevices(gid, distId), isEmpty);

    await mA.sendGroupText(gid, 'msg 2');
    await mA.flushOutbox();
    expect(envCalls, 2);
    expect(await alice.repo.skdmSentDevices(gid, distId), contains(bob.deviceId));
  });

  test('sendGroupText saves message as failed when encrypt retries are exhausted',
      () async {
    const gid = 'grp-exhaust';
    await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
          'group_id': gid,
          'version': 1,
          'owner_id': alice.userId,
          'closed': false,
          'my_role': 'owner',
          'my_joined_version': 0,
          'members': [
            memberJson(alice, 'Alice', 'owner'),
            memberJson(bob, 'Bob', 'member', joined: 1),
          ],
        }, name: 'Exhaust'));

    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/keys/claim') {
          return http.Response(jsonEncode(claimBundle(bob)), 200);
        }
        return http.Response('{}', 404);
      }),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mA.dispose);

    // Every time before encrypt, bump local version so _encryptAndQueueGroup
    // exhausts all 5 retries.
    var ver = 1;
    mA.groups.onBeforeEncrypt = () async {
      ver++;
      await alice.repo.db.update('groups', {'version': ver},
          where: 'group_id = ?', whereArgs: [gid]);
      await alice.repo.db.transaction(
          (t) => alice.repo.invalidateOwnSenderKey(t, gid));
    };

    final msgId = await mA.sendGroupText(gid, 'never lost');
    final stored = (await alice.repo.message(msgId))!;
    expect(stored.body, 'never lost');
    expect(stored.status, MessageStatus.failed);
    expect((await alice.repo.outbox()).where((e) => e.isGroup), isEmpty);
  });

  test('Carol old device spoofed as Bob 1:1 message is rejected and not shown as Bob',
      () async {
    final nowIso = DateTime.now().toUtc().toIso8601String();
    // Establish a real 1:1 session between Alice and Carol's old device.
    final initCt = await carol.encryptFor(
        alice, utf8.decode(PayloadCodec.text('c-init', 'hi', DateTime.now())));
    await alice.decryptFrom(carol, initCt);

    // Carol moves to a new phone so `carol.deviceId` is no longer in `contacts.device_id`.
    final carolNew = Party('carol-new', 'dev-carol-new', tmp.path);
    await carolNew.init();
    addTearDown(carolNew.close);
    await alice.repo.upsertContact({
      'user_id': carol.userId,
      'display_name': 'Carol',
      'devices': [
        {
          'device_id': carolNew.deviceId,
          'identity_key': base64Encode(carolNew.keys.identityPublicKey),
          'created_at': nowIso,
        },
      ],
      'since': nowIso,
    });

    // Carol encrypts a message on her old device; malicious server labels it
    // with sender_user_id = Bob!
    final spoofCt = await carol.encryptFor(
        alice,
        utf8.decode(
            PayloadCodec.text('spoof-c-as-b', 'impersonating bob', DateTime.now())));
    final inbox = <Map<String, dynamic>>[
      {
        'envelope_id': 'env-spoof-c-as-b',
        'kind': 'direct',
        'sender_user_id': bob.userId,
        'sender_device_id': carol.deviceId,
        'version': 2,
        'ciphertext': base64Encode(spoofCt),
        'accepted_at': nowIso,
      },
    ];
    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/contacts/${bob.userId}') {
          return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'display_name': 'Bob',
                'devices': [
                  {
                    'device_id': bob.deviceId,
                    'identity_key': base64Encode(bob.keys.identityPublicKey),
                    'created_at': nowIso,
                  },
                ],
                'since': nowIso,
              }),
              200);
        }
        if (req.url.path == '/v1/groups') {
          return http.Response(jsonEncode({'groups': []}), 200);
        }
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          final batch = List<Map<String, dynamic>>.from(inbox);
          inbox.clear();
          return http.Response(
              jsonEncode({'envelopes': batch, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
          return http.Response(jsonEncode({'acked': 1}), 200);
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
    // Carol's spoofed plaintext must NEVER appear in Bob's chat.
    expect(await alice.repo.message('spoof-c-as-b'), isNull);
    final bobMsgs = await alice.repo.messages(Conversation.directId(bob.userId));
    expect(bobMsgs.where((m) => m.body == 'impersonating bob'), isEmpty);
    expect(bobMsgs.single.status, MessageStatus.undecryptable);
  });

  test('device known only from group_member_devices of former member grants no 1:1 rights',
      () async {
    final nowIso = DateTime.now().toUtc().toIso8601String();
    final mallory = Party('mallory', 'dev-mallory', tmp.path);
    await mallory.init();
    addTearDown(mallory.close);
    // Mallory knows Alice's key so Mallory can encrypt to Alice; Alice does NOT
    // have Mallory in `contacts` (only in `group_member_devices` temporarily).
    await mallory.addContact(alice);

    // Mallory is NOT a contact of Alice; she was in a group with Alice, so
    // Alice had a 1:1 session/identity with dev-mallory (e.g. from SKDM).
    await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
          'group_id': 'grp-mal',
          'version': 1,
          'owner_id': alice.userId,
          'closed': false,
          'my_role': 'owner',
          'my_joined_version': 0,
          'members': [
            memberJson(alice, 'Alice', 'owner'),
            memberJson(mallory, 'Mallory', 'member', joined: 1),
          ],
        }, name: 'Temp'));
    final skdmInit = await mallory.encryptFor(
        alice, utf8.decode(PayloadCodec.text('m-init', 'x', DateTime.now())));
    await alice.decryptFrom(mallory, skdmInit);

    // Mallory is removed from the group (her group_member_devices row is gone,
    // while sessions/identities still have dev-mallory.1).
    await alice.repo.db.delete('group_member_devices',
        where: 'user_id = ?', whereArgs: [mallory.userId]);
    await alice.repo.db.delete('group_members',
        where: 'user_id = ?', whereArgs: [mallory.userId]);

    // Malicious server sends Mallory's 1:1 ciphertext labeled as Bob.
    final spoofCt = await mallory.encryptFor(
        alice,
        utf8.decode(
            PayloadCodec.text('spoof-m-as-b', 'mallory text', DateTime.now())));
    final inbox = <Map<String, dynamic>>[
      {
        'envelope_id': 'env-spoof-m-as-b',
        'kind': 'direct',
        'sender_user_id': bob.userId,
        'sender_device_id': mallory.deviceId,
        'version': 2,
        'ciphertext': base64Encode(spoofCt),
        'accepted_at': nowIso,
      },
    ];
    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/contacts/${bob.userId}') {
          return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'display_name': 'Bob',
                'devices': [
                  {
                    'device_id': bob.deviceId,
                    'identity_key': base64Encode(bob.keys.identityPublicKey),
                    'created_at': nowIso,
                  },
                ],
                'since': nowIso,
              }),
              200);
        }
        if (req.url.path == '/v1/groups') {
          return http.Response(jsonEncode({'groups': []}), 200);
        }
        if (req.url.path == '/v1/groups/grp-mal/state') {
          return http.Response(
              jsonEncode({
                'error': {'code': 'group_not_found'},
              }),
              404);
        }
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          final batch = List<Map<String, dynamic>>.from(inbox);
          inbox.clear();
          return http.Response(
              jsonEncode({'envelopes': batch, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
          return http.Response(jsonEncode({'acked': 1}), 200);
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
    expect(await alice.repo.message('spoof-m-as-b'), isNull);
    final bobMsgs = await alice.repo.messages(Conversation.directId(bob.userId));
    expect(bobMsgs.where((m) => m.body == 'mallory text'), isEmpty);
    expect(bobMsgs.single.status, MessageStatus.undecryptable);
  });

  test('unknown device of a contact with no session is recorded as undecryptable',
      () async {
    final nowIso = DateTime.now().toUtc().toIso8601String();
    final inbox = <Map<String, dynamic>>[
      {
        'envelope_id': 'env-unk-contact-dev',
        'kind': 'direct',
        'sender_user_id': bob.userId,
        'sender_device_id': 'dev-never-seen',
        'version': 2,
        'ciphertext': base64Encode([3, 1, 2, 3]),
        'accepted_at': nowIso,
      },
    ];
    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/contacts/${bob.userId}') {
          return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'display_name': 'Bob',
                'devices': [
                  {
                    'device_id': bob.deviceId,
                    'identity_key': base64Encode(bob.keys.identityPublicKey),
                    'created_at': nowIso,
                  },
                ],
                'since': nowIso,
              }),
              200);
        }
        if (req.url.path == '/v1/groups') {
          return http.Response(jsonEncode({'groups': []}), 200);
        }
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          final batch = List<Map<String, dynamic>>.from(inbox);
          inbox.clear();
          return http.Response(
              jsonEncode({'envelopes': batch, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
          return http.Response(jsonEncode({'acked': 1}), 200);
        }
        return http.Response('{}', 404);
      }),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mA.dispose);

    expect(await mA.fetchInbox(), 1);
    final stored = (await alice.repo.message('env-unk-contact-dev'))!;
    expect(stored.conversationId, Conversation.directId(bob.userId));
    expect(stored.status, MessageStatus.undecryptable);
  });

  test('Carol current device spoofed as Bob 1:1 message is rejected and not shown as Bob',
      () async {
    final nowIso = DateTime.now().toUtc().toIso8601String();
    // Establish a 1:1 session between Alice and Carol's CURRENT device.
    final initCt = await carol.encryptFor(
        alice, utf8.decode(PayloadCodec.text('c-cur-init', 'hi', DateTime.now())));
    await alice.decryptFrom(carol, initCt);

    // Carol encrypts a message on her CURRENT device; malicious server replaces
    // sender_user_id with Bob while leaving Carol's current device_id intact.
    final spoofCt = await carol.encryptFor(
        alice,
        utf8.decode(PayloadCodec.text(
            'spoof-cur-c-as-b', 'from carol current dev', DateTime.now())));
    final inbox = <Map<String, dynamic>>[
      {
        'envelope_id': 'env-spoof-cur-c-as-b',
        'kind': 'direct',
        'sender_user_id': bob.userId,
        'sender_device_id': carol.deviceId,
        'version': 2,
        'ciphertext': base64Encode(spoofCt),
        'accepted_at': nowIso,
      },
    ];
    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/contacts/${bob.userId}') {
          return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'display_name': 'Bob',
                'devices': [
                  {
                    'device_id': bob.deviceId,
                    'identity_key': base64Encode(bob.keys.identityPublicKey),
                    'created_at': nowIso,
                  },
                ],
                'since': nowIso,
              }),
              200);
        }
        if (req.url.path == '/v1/groups') {
          return http.Response(jsonEncode({'groups': []}), 200);
        }
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          final batch = List<Map<String, dynamic>>.from(inbox);
          inbox.clear();
          return http.Response(
              jsonEncode({'envelopes': batch, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
          return http.Response(jsonEncode({'acked': 1}), 200);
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
    expect(await alice.repo.message('spoof-cur-c-as-b'), isNull);
    final bobMsgs = await alice.repo.messages(Conversation.directId(bob.userId));
    expect(bobMsgs.where((m) => m.body == 'from carol current dev'), isEmpty);
    expect(bobMsgs.single.status, MessageStatus.undecryptable);
  });

  test('server lies in /v1/contacts/{bob} (returns D_C with Bob key) → Carol message not shown as Bob',
      () async {
    final nowIso = DateTime.now().toUtc().toIso8601String();
    // Establish a 1:1 session between Alice and Carol (identities['dev-carol.1'] = K_C).
    final initCt = await carol.encryptFor(
        alice, utf8.decode(PayloadCodec.text('c-lie-init', 'hi', DateTime.now())));
    await alice.decryptFrom(carol, initCt);

    // Carol encrypts a message on dev-carol; malicious server sends it as Bob
    // AND lies on GET /v1/contacts/bob by returning dev-carol with Bob's real key K_B!
    final spoofCt = await carol.encryptFor(
        alice,
        utf8.decode(PayloadCodec.text(
            'lie-dm-1', 'carol pretending to be bob', DateTime.now())));
    final inbox = <Map<String, dynamic>>[
      {
        'envelope_id': 'env-lie-dm-1',
        'kind': 'direct',
        'sender_user_id': bob.userId,
        'sender_device_id': carol.deviceId,
        'version': 2,
        'ciphertext': base64Encode(spoofCt),
        'accepted_at': nowIso,
      },
    ];
    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/contacts/${bob.userId}') {
          return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'display_name': 'Bob',
                'devices': [
                  {
                    'device_id': carol.deviceId, // LIES: Carol's device_id!
                    'identity_key': base64Encode(bob.keys.identityPublicKey), // Bob's real verified key!
                    'created_at': nowIso,
                  },
                ],
                'since': nowIso,
              }),
              200);
        }
        if (req.url.path == '/v1/groups') {
          return http.Response(jsonEncode({'groups': []}), 200);
        }
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          final batch = List<Map<String, dynamic>>.from(inbox);
          inbox.clear();
          return http.Response(
              jsonEncode({'envelopes': batch, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
          return http.Response(jsonEncode({'acked': 1}), 200);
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
    // Bob's device_id must NOT be overwritten with Carol's device_id.
    expect((await alice.repo.contact(bob.userId))!.deviceId, bob.deviceId);
    expect(await alice.repo.message('lie-dm-1'), isNull);
    final bobMsgs = await alice.repo.messages(Conversation.directId(bob.userId));
    expect(bobMsgs.where((m) => m.body == 'carol pretending to be bob'), isEmpty);
  });

  test('server lies in /state (assigns D_C to Bob) → Carol SKDM and group messages not attributed to Bob',
      () async {
    const gid = 'grp-state-lie';
    final nowIso = DateTime.now().toUtc().toIso8601String();
    // Establish a 1:1 session between Alice and Carol.
    final initCt = await carol.encryptFor(
        alice, utf8.decode(PayloadCodec.text('c-grp-init', 'hi', DateTime.now())));
    await alice.decryptFrom(carol, initCt);

    // Carol prepares an SKDM and a group message on dev-carol.
    final distCarol = const Uuid().v4();
    late Uint8List carolSkdmBytes, carolGroupCt;
    await carol.store.unit<void>((u) async {
      carolSkdmBytes = await u.createSenderKeyDistribution(distCarol);
      carolGroupCt = await u.encryptGroup(
        distCarol,
        PayloadCodec.groupText('lie-gm-1', 'carol as bob in group', DateTime.now()),
      );
    });
    final skdmEnvCt = await carol.encryptFor(
        alice, utf8.decode(PayloadCodec.skdm(gid, distCarol, carolSkdmBytes)));

    // Malicious server returns /state where Bob is assigned dev-carol!
    final inbox = <Map<String, dynamic>>[
      {
        'envelope_id': 'env-lie-skdm',
        'kind': 'direct',
        'sender_user_id': bob.userId,
        'sender_device_id': carol.deviceId,
        'version': 2,
        'ciphertext': base64Encode(skdmEnvCt),
        'accepted_at': nowIso,
      },
      {
        'envelope_id': 'env-lie-gm',
        'kind': 'group_message',
        'group_id': gid,
        'group_version': 1,
        'message_id': 'lie-gm-1',
        'sender_user_id': bob.userId,
        'sender_device_id': carol.deviceId,
        'version': 2,
        'ciphertext': base64Encode(carolGroupCt),
        'accepted_at': nowIso,
      },
    ];
    final mA = Messenger(
      api: apiFor(alice, (req) async {
        if (req.url.path == '/v1/contacts/${bob.userId}') {
          return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'display_name': 'Bob',
                'devices': [
                  {
                    'device_id': bob.deviceId,
                    'identity_key': base64Encode(bob.keys.identityPublicKey),
                    'created_at': nowIso,
                  },
                ],
                'since': nowIso,
              }),
              200);
        }
        if (req.url.path == '/v1/groups') {
          return http.Response(jsonEncode({'groups': []}), 200);
        }
        if (req.url.path == '/v1/groups/$gid/state') {
          return http.Response(
              jsonEncode({
                'group': {
                  'group_id': gid,
                  'version': 1,
                  'owner_id': alice.userId,
                  'closed': false,
                  'my_role': 'owner',
                  'my_joined_version': 0,
                  'members': [
                    memberJson(alice, 'Alice', 'owner'),
                    {
                      'user_id': bob.userId,
                      'display_name': 'Bob',
                      'role': 'member',
                      'joined_version': 1,
                      'devices': [
                        {
                          'device_id': carol.deviceId, // LIES: Carol's device!
                          'identity_key':
                              base64Encode(carol.keys.identityPublicKey),
                          'created_at': nowIso,
                        },
                      ],
                    },
                  ],
                },
                'events': [],
                'has_more': false,
              }),
              200);
        }
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          final batch = List<Map<String, dynamic>>.from(inbox);
          inbox.clear();
          return http.Response(
              jsonEncode({'envelopes': batch, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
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

    await mA.syncGroupState(gid);
    // dev-carol must NOT be registered under Bob in group_member_devices.
    expect(
      await alice.repo.isMemberDevice(alice.db.db, gid, bob.userId, carol.deviceId),
      isFalse,
    );

    await mA.fetchInbox();
    // Carol's SKDM must NOT be stored under Bob, and group message must NOT appear.
    expect(
      await alice.repo.remoteSenderKeys(alice.db.db, gid, bob.userId, carol.deviceId),
      isEmpty,
    );
    expect(await alice.repo.message('lie-gm-1'), isNull);
  });

  test('server lies in /state (assigns Carol\'s current device to non-contact '
      'Dave) → member flagged, no per-send state reads, Carol\'s SKDM and '
      'group messages not attributed to Dave', () async {
    const gid = 'grp-state-lie-noncontact';
    final nowIso = DateTime.now().toUtc().toIso8601String();
    final dave = Party('dave', 'dev-dave', tmp.path);
    await dave.init();
    addTearDown(dave.close);
    // A 1:1 session between Alice and Carol (a contact): dev-carol is Carol's.
    await alice.decryptFrom(
        carol,
        await carol.encryptFor(alice,
            utf8.decode(PayloadCodec.text('c-init', 'hi', DateTime.now()))));

    final distCarol = const Uuid().v4();
    late Uint8List carolSkdmBytes, carolGroupCt;
    await carol.store.unit<void>((u) async {
      carolSkdmBytes = await u.createSenderKeyDistribution(distCarol);
      carolGroupCt = await u.encryptGroup(
        distCarol,
        PayloadCodec.groupText('dave-gm-1', 'carol as dave', DateTime.now()),
      );
    });
    final skdmEnvCt = await carol.encryptFor(
        alice, utf8.decode(PayloadCodec.skdm(gid, distCarol, carolSkdmBytes)));

    var stateReads = 0;
    var claims = 0;
    final groupSends = <Map<String, dynamic>>[];
    final inbox = <Map<String, dynamic>>[];
    final mA = Messenger(
      api: apiFor(alice, (req) async {
        final path = req.url.path;
        if (path == '/v1/groups/$gid/state') {
          stateReads++;
          return http.Response(
              jsonEncode({
                'group': {
                  'group_id': gid,
                  'version': 1,
                  'owner_id': alice.userId,
                  'closed': false,
                  'my_role': 'owner',
                  'my_joined_version': 0,
                  'members': [
                    memberJson(alice, 'Alice', 'owner'),
                    {
                      'user_id': dave.userId,
                      'display_name': 'Dave',
                      'role': 'member',
                      'joined_version': 1,
                      'devices': [
                        {
                          'device_id': carol.deviceId, // LIES
                          'identity_key':
                              base64Encode(carol.keys.identityPublicKey),
                          'created_at': nowIso,
                        },
                      ],
                    },
                  ],
                },
                'events': [],
                'has_more': false,
              }),
              200);
        }
        if (path == '/v1/keys/claim') {
          claims++;
          return http.Response(jsonEncode(claimBundle(carol)), 200);
        }
        if (path == '/v1/groups/$gid/messages') {
          groupSends.add(jsonDecode(req.body) as Map<String, dynamic>);
          return http.Response(
              jsonEncode({
                'message_id': const Uuid().v4(),
                'accepted_at': nowIso,
                'status': 'accepted',
                'group_version': 1,
                'recipients': 1,
                'undelivered_user_ids': [],
              }),
              201);
        }
        if (path == '/v1/contacts/${dave.userId}') {
          return http.Response(
              '{"error":{"code":"not_a_contact","message":""}}', 404);
        }
        if (path == '/v1/groups') {
          return http.Response(jsonEncode({'groups': []}), 200);
        }
        if (path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (path == '/v1/inbox') {
          final batch = List<Map<String, dynamic>>.from(inbox);
          inbox.clear();
          return http.Response(
              jsonEncode({'envelopes': batch, 'has_more': false}), 200);
        }
        if (path == '/v1/inbox/ack') {
          return http.Response(jsonEncode({'acked': 1}), 200);
        }
        return http.Response('{}', 404);
      }),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mA.dispose);

    await mA.syncGroupState(gid);
    expect(stateReads, 1);
    expect(
        await alice.repo
            .isMemberDevice(alice.db.db, gid, dave.userId, carol.deviceId),
        isFalse);
    // Visible on the group screen: Dave's device could not be verified.
    final daveMember = (await alice.repo.groupMembers(gid))
        .singleWhere((x) => x.userId == dave.userId);
    expect(daveMember.hasDeviceProblem, isTrue);
    expect(daveMember.rejectedDevices, 1);
    expect(
        (await alice.repo.groupMembers(gid))
            .singleWhere((x) => x.userId == alice.userId)
            .hasDeviceProblem,
        isFalse);

    // Sending does not re-read the state for Dave every time, and no key
    // goes to the device the server attributed to him.
    await mA.sendGroupText(gid, 'one');
    await mA.flushOutbox();
    await mA.sendGroupText(gid, 'two');
    await mA.flushOutbox();
    expect(stateReads, 1);
    expect(claims, 0);
    expect(groupSends, hasLength(2));

    // Carol's SKDM and group message under Dave's name are not accepted.
    inbox.addAll([
      {
        'envelope_id': 'env-dave-skdm',
        'kind': 'direct',
        'sender_user_id': dave.userId,
        'sender_device_id': carol.deviceId,
        'version': 2,
        'ciphertext': base64Encode(skdmEnvCt),
        'accepted_at': nowIso,
      },
      {
        'envelope_id': 'env-dave-gm',
        'kind': 'group_message',
        'group_id': gid,
        'group_version': 1,
        'message_id': 'dave-gm-1',
        'sender_user_id': dave.userId,
        'sender_device_id': carol.deviceId,
        'version': 2,
        'ciphertext': base64Encode(carolGroupCt),
        'accepted_at': nowIso,
      },
    ]);
    await mA.fetchInbox();
    expect(
        await alice.repo
            .remoteSenderKeys(alice.db.db, gid, dave.userId, carol.deviceId),
        isEmpty);
    expect(
        await alice.repo
            .remoteSenderKeys(alice.db.db, gid, carol.userId, carol.deviceId),
        isEmpty);
    expect(await alice.repo.message('dave-gm-1'), isNull);
    final groupMsgs = await alice.repo
        .messages(Conversation.groupConversationId(gid));
    expect(groupMsgs.where((x) => x.body == 'carol as dave'), isEmpty);
    // Nothing shown in a chat with Dave either (not a contact).
    expect(
        await alice.repo.messages(Conversation.directId(dave.userId)), isEmpty);
  });

  test('drains parked group_event and group_message rows from pending_envelopes',
      () async {
    const gid = 'grp-parked';
    final distId = const Uuid().v4();
    late Uint8List skdmBytes;
    late Uint8List groupCt;
    await alice.store.unit<void>((u) async {
      skdmBytes = await u.createSenderKeyDistribution(distId);
      groupCt = await u.encryptGroup(
        distId,
        PayloadCodec.groupText('gmsg-parked-1', 'parked hello', DateTime.now()),
      );
    });

    final t0 = DateTime(2026, 12, 10, 12).millisecondsSinceEpoch;
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await bob.db.db.insert('pending_envelopes', {
      'envelope_id': 'parked-ev-1',
      'kind': 'group_event',
      'raw_json': jsonEncode({
        'envelope_id': 'parked-ev-1',
        'kind': 'group_event',
        'group_id': gid,
        'group_version': 1,
        'sender_user_id': alice.userId,
        'sender_device_id': alice.deviceId,
        'version': 0,
        'ciphertext': '',
        'accepted_at': nowIso,
        'event': {
          'kind': 'add',
          'actor_user_id': bob.userId,
          'target_user_id': bob.userId,
        },
      }),
      'received_at': t0 + 1,
    });
    await bob.db.db.insert('pending_envelopes', {
      'envelope_id': 'parked-msg-1',
      'kind': 'group_message',
      'raw_json': jsonEncode({
        'envelope_id': 'parked-msg-1',
        'kind': 'group_message',
        'group_id': gid,
        'group_version': 1,
        'message_id': 'gmsg-parked-1',
        'sender_user_id': alice.userId,
        'sender_device_id': alice.deviceId,
        'version': 2,
        'ciphertext': base64Encode(groupCt),
        'accepted_at': nowIso,
      }),
      'received_at': t0 + 2,
    });
    expect(await bob.repo.parkedGroupEnvelopes(), hasLength(2));

    await bob.store.unit<void>((u) async {
      await u.processSenderKeyDistribution(alice.deviceId, distId, skdmBytes);
      await bob.repo.recordRemoteSenderKey(
          u.transaction, gid, alice.userId, alice.deviceId, distId);
    });

    final mB = Messenger(
      api: apiFor(bob, (req) async {
        if (req.url.path == '/v1/groups/$gid/state') {
          return http.Response(
              jsonEncode({
                'group': {
                  'group_id': gid,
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
                      'devices': [
                        {
                          'device_id': alice.deviceId,
                          'identity_key':
                              base64Encode(alice.keys.identityPublicKey),
                          'created_at': '2026-12-01T00:00:00Z',
                        },
                      ],
                    },
                    {
                      'user_id': bob.userId,
                      'display_name': 'Bob',
                      'role': 'member',
                      'joined_version': 1,
                      'devices': [],
                    },
                  ],
                },
                'events': [],
                'has_more': false,
              }),
              200);
        }
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          return http.Response(
              jsonEncode({'envelopes': [], 'has_more': false}), 200);
        }
        return http.Response('{}', 404);
      }),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(mB.dispose);

    expect(await mB.fetchInbox(), 1);
    expect(await bob.repo.parkedGroupEnvelopes(), isEmpty);
    final g = (await bob.repo.group(gid))!;
    expect(g.version, 1);
    final gmsg = (await bob.repo.message('gmsg-parked-1'))!;
    expect(gmsg.body, 'parked hello');
    expect(gmsg.senderUserId, alice.userId);
  });

  test('non-contact group member SKDM does not call GET /v1/contacts/{user_id}',
      () async {
    // Carol is in the same group as Bob, but Carol is NOT Bob's contact.
    final nowIso = DateTime.now().toUtc().toIso8601String();
    const gid = 'g-noncontact-skdm';
    await bob.repo.write((w) => bob.repo.upsertGroupSnapshot(
          w,
          {
            'group_id': gid,
            'version': 1,
            'owner_id': alice.userId,
            'closed': false,
            'my_role': 'member',
            'my_joined_version': 0,
            'members': [
              {
                'user_id': alice.userId,
                'display_name': 'Alice',
                'role': 'owner',
                'joined_version': 0,
                'devices': [
                  {
                    'device_id': alice.deviceId,
                    'identity_key': base64Encode(alice.keys.identityPublicKey),
                  }
                ],
              },
              {
                'user_id': bob.userId,
                'display_name': 'Bob',
                'role': 'member',
                'joined_version': 0,
                'devices': [
                  {
                    'device_id': bob.deviceId,
                    'identity_key': base64Encode(bob.keys.identityPublicKey),
                  }
                ],
              },
              {
                'user_id': carol.userId,
                'display_name': 'Carol',
                'role': 'member',
                'joined_version': 1,
                'devices': [
                  {
                    'device_id': carol.deviceId,
                    'identity_key': base64Encode(carol.keys.identityPublicKey),
                  }
                ],
              },
            ],
          },
          name: 'Shared Group',
        ));
    expect(await bob.repo.contact(carol.userId), isNull);

    // Carol knows Bob via the group (not a contact on Bob's side) and sends
    // him her SKDM + a group text.
    await carol.addContact(bob);
    const distId = '00000000-0000-4000-8000-000000000099';
    final skdmBytes = await carol.store
        .unit<Uint8List>((u) => u.createSenderKeyDistribution(distId));
    final skdmPayload = utf8.decode(PayloadCodec.skdm(gid, distId, skdmBytes));
    final skdmCt = await carol.encryptFor(bob, skdmPayload);
    final msgPayload =
        PayloadCodec.groupText('gmsg-carol-1', 'hi from carol', DateTime.now());
    final msgCt = await carol.store
        .unit<Uint8List>((u) => u.encryptGroup(distId, msgPayload));

    final inbox = <Map<String, dynamic>>[
      {
        'envelope_id': 'env-carol-skdm',
        'kind': 'direct',
        'sender_user_id': carol.userId,
        'sender_device_id': carol.deviceId,
        'version': 2,
        'ciphertext': base64Encode(skdmCt),
        'accepted_at': nowIso,
      },
      {
        'envelope_id': 'env-carol-gmsg',
        'kind': 'group_message',
        'group_id': gid,
        'group_version': 1,
        'sender_user_id': carol.userId,
        'sender_device_id': carol.deviceId,
        'message_id': 'gmsg-carol-1',
        'version': 2,
        'ciphertext': base64Encode(msgCt),
        'accepted_at': nowIso,
      },
    ];

    final contactRequests = <String>[];
    final mB = Messenger(
      api: apiFor(bob, (req) async {
        if (req.url.path.startsWith('/v1/contacts/')) {
          contactRequests.add(req.url.path);
          return http.Response(
              jsonEncode({
                'error': {
                  'code': 'not_a_contact',
                  'message': 'user is not your contact',
                }
              }),
              403);
        }
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          final batch = List<Map<String, dynamic>>.from(inbox);
          inbox.clear();
          return http.Response(
              jsonEncode({'envelopes': batch, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
          return http.Response(jsonEncode({'acked': 2}), 200);
        }
        return http.Response('{}', 404);
      }),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(mB.dispose);

    expect(await mB.fetchInbox(), 1);
    expect(contactRequests, isEmpty);
    final got = (await bob.repo.message('gmsg-carol-1'))!;
    expect(got.body, 'hi from carol');
    expect(got.senderUserId, carol.userId);
  });

  test('non-contact group member who becomes a 1:1 contact and sends a direct '
      'text before syncContacts is refreshed and message is not lost',
      () async {
    final nowIso = DateTime.now().toUtc().toIso8601String();
    const gid = 'g-promote-contact';
    await bob.repo.write((w) => bob.repo.upsertGroupSnapshot(
          w,
          {
            'group_id': gid,
            'version': 1,
            'owner_id': alice.userId,
            'closed': false,
            'my_role': 'member',
            'my_joined_version': 0,
            'members': [
              {
                'user_id': alice.userId,
                'display_name': 'Alice',
                'role': 'owner',
                'joined_version': 0,
                'devices': [
                  {
                    'device_id': alice.deviceId,
                    'identity_key': base64Encode(alice.keys.identityPublicKey),
                  }
                ],
              },
              {
                'user_id': bob.userId,
                'display_name': 'Bob',
                'role': 'member',
                'joined_version': 0,
                'devices': [
                  {
                    'device_id': bob.deviceId,
                    'identity_key': base64Encode(bob.keys.identityPublicKey),
                  }
                ],
              },
              {
                'user_id': carol.userId,
                'display_name': 'Carol',
                'role': 'member',
                'joined_version': 1,
                'devices': [
                  {
                    'device_id': carol.deviceId,
                    'identity_key': base64Encode(carol.keys.identityPublicKey),
                  }
                ],
              },
            ],
          },
          name: 'Shared Group',
        ));
    expect(await bob.repo.contact(carol.userId), isNull);

    // Carol becomes a 1:1 contact on the server and sends a 1:1 text before
    // Bob runs syncContacts().
    await carol.addContact(bob);
    final dmPayload = utf8.decode(
        PayloadCodec.text('dm-carol-1', 'hello in dm', DateTime.now()));
    final dmCt = await carol.encryptFor(bob, dmPayload);
    final inbox = <Map<String, dynamic>>[
      {
        'envelope_id': 'env-carol-dm',
        'kind': 'direct',
        'sender_user_id': carol.userId,
        'sender_device_id': carol.deviceId,
        'version': 2,
        'ciphertext': base64Encode(dmCt),
        'accepted_at': nowIso,
      },
    ];
    var contactRefreshes = 0;
    final mB = Messenger(
      api: apiFor(bob, (req) async {
        if (req.url.path == '/v1/contacts/${carol.userId}') {
          contactRefreshes++;
          return http.Response(
              jsonEncode({
                'user_id': carol.userId,
                'display_name': 'Carol',
                'since': nowIso,
                'devices': [
                  {
                    'device_id': carol.deviceId,
                    'identity_key': base64Encode(carol.keys.identityPublicKey),
                    'created_at': nowIso,
                  }
                ],
              }),
              200);
        }
        if (req.url.path == '/v1/blocks') {
          return http.Response('{"blocks":[]}', 200);
        }
        if (req.url.path == '/v1/inbox') {
          final batch = List<Map<String, dynamic>>.from(inbox);
          inbox.clear();
          return http.Response(
              jsonEncode({'envelopes': batch, 'has_more': false}), 200);
        }
        if (req.url.path == '/v1/inbox/ack') {
          return http.Response(jsonEncode({'acked': 1}), 200);
        }
        return http.Response('{}', 404);
      }),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(mB.dispose);

    expect(await mB.fetchInbox(), 1);
    expect(contactRefreshes, 1);
    final got = (await bob.repo.message('dm-carol-1'))!;
    expect(got.body, 'hello in dm');
    expect(got.senderUserId, carol.userId);
    expect(await bob.repo.contact(carol.userId), isNotNull);
  });
}
